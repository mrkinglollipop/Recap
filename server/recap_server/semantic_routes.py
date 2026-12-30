"""Authenticated retrieval for the phone and MCP over the same mirrored transcript evidence."""
import asyncio
import logging

from fastapi import Request
from fastapi.responses import JSONResponse
from starlette.concurrency import run_in_threadpool

from . import mirror, registry
from .errors import invalid
from .objects import sessions_header

LOG = logging.getLogger(__name__)
DEFAULT_LIMIT = 8
MAX_LIMIT = 12
DEFAULT_CONTEXT = 2
MAX_CONTEXT = 5
QUERY_CHARS = 512
TEXT_BYTES = 32 * 1024
SEARCH_SECONDS = 5.0


def _text(value, field, maximum):
    if not isinstance(value, str) or not value.strip() or len(value) > maximum:
        raise invalid(field)
    try:
        value.encode('utf-8')
    except UnicodeError:
        raise invalid(field) from None
    return value


def _date(value, field):
    if value is not None:
        _text(value, field, 64)
        try:
            return mirror.timestamp(value)
        except ValueError:
            raise invalid(field) from None
    return None


def _unavailable(reason):
    return {'status': 'unavailable', 'reason': reason, 'passages': []}


def _line(line):
    speaker = line['speaker']
    return {'idx': line['idx'], 'speaker': speaker if speaker and len(speaker) <= 200 else None,
            'text': line['text']}


def _passages(rows, limit):
    """Returns (passages, truncated): truncated is True when the byte budget cut matches that were found."""
    passages, used = [], 0
    for row in rows[:limit]:
        text, speaker = row['text'], row['speaker']
        around = [line for side in ('before', 'after') for line in row.get(side, ())]
        used += len(text.encode('utf-8')) + sum(len(line['text'].encode('utf-8')) for line in around)
        if used > TEXT_BYTES:
            return passages, True
        passages.append({
            'conversation_id': row['conversation_id'],
            'started_at': row['conversation_started_at'],
            'start_idx': row['line_start_idx'],
            'end_idx': row['line_end_idx'],
            'start_ms': row['start_ms'],
            'end_ms': row['end_ms'],
            'transcript_timing': row['transcript_timing'],
            'text': text,
            'speaker': speaker if speaker and len(speaker) <= 200 else None,
            'score': row['score'],
            **({'before': [_line(line) for line in row['before']],
                'after': [_line(line) for line in row['after']]} if around else {}),
        })
    return passages, False


async def search(ctx, account_id, query, *, from_=None, to=None, person=None, topic=None,
                 conversation_id=None, limit=DEFAULT_LIMIT, context=DEFAULT_CONTEXT):
    query = _text(query, 'query', QUERY_CHARS).strip()
    first, last = _date(from_, 'from'), _date(to, 'to')
    if first is not None and last is not None and first > last:
        raise invalid('from', 'to')
    for field, value in (('person', person), ('topic', topic), ('conversation_id', conversation_id)):
        if value is not None:
            _text(value, field, 200)
    if type(limit) is not int or not 1 <= limit <= MAX_LIMIT:
        raise invalid('limit')
    if type(context) is not int or not 0 <= context <= MAX_CONTEXT:
        raise invalid('context')

    engine = ctx.semantic_engine
    if engine is None:
        return _unavailable('model')
    if ctx.semantic_slot.locked():
        return _unavailable('busy')
    await ctx.semantic_slot.acquire()

    async def retrieve():
        try:
            result = await run_in_threadpool(engine.search, account_id, query,
                                             from_=from_, to=to, person=person, topic=topic,
                                             conversation_id=conversation_id, limit=limit, context=context)
            status = result['status']
            if status in ('ready', 'partial'):
                passages, truncated = _passages(result['passages'], limit)
                return {'status': 'ok' if status == 'ready' else status, 'passages': passages,
                        **({'truncated': True} if truncated else {})}
            return _unavailable(status if status in ('busy', 'indexing') else 'model')
        except TimeoutError:
            return _unavailable('timeout')
        except Exception as error:  # A model/runtime failure must leave ordinary search available.
            LOG.warning('semantic retrieval failed: %s', type(error).__name__)
            return _unavailable('model')
        finally:
            ctx.semantic_slot.release()

    # A native model call may outlive its caller. Keep its slot held until that worker returns.
    worker = ctx.supervisor.adopt(retrieve())
    try:
        return await asyncio.wait_for(asyncio.shield(worker), timeout=SEARCH_SECONDS)
    except TimeoutError:
        return _unavailable('timeout')


def register(app, ctx):
    @app.post('/v1/mirror/search/semantic')
    async def search_mirror(request: Request):
        header = sessions_header(request)
        account_id = await run_in_threadpool(ctx.run, lambda conn: ctx.authenticate(conn, header)[1])
        body = registry.body(await request.body())
        if set(body) - {'query', 'from', 'to', 'person', 'topic', 'conversation_id', 'limit', 'context'}:
            raise invalid('body')
        result = await search(ctx, account_id, body.get('query'), from_=body.get('from'), to=body.get('to'),
                              person=body.get('person'), topic=body.get('topic'),
                              conversation_id=body.get('conversation_id'), limit=body.get('limit', DEFAULT_LIMIT),
                              context=body.get('context', DEFAULT_CONTEXT))
        return JSONResponse(result, headers={'Cache-Control': 'no-store'})
