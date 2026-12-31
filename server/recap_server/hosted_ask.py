"""Hosted Ask streaming: reserved exchanges, ordered rounds, SSE relay and send-once receipts."""
import asyncio
import hashlib
import json
import logging
import re
import threading
import time
import uuid
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass, field
from queue import Empty, Full, Queue

from fastapi import Request
from fastapi.responses import JSONResponse, Response, StreamingResponse
from starlette.concurrency import run_in_threadpool

from . import hosted_jobs, hosted_meter, hosted_provider, registry
from .config import DAY_MS
from .errors import Failure, busy, invalid, not_found
from .objects import sessions_header

PATH = '/v1/hosted/ask'
ROUNDS = 12
STREAMS = 8
STREAM_BUFFER = 32
STREAM_GRACE = 1.0
EXCHANGE_MS = 7 * DAY_MS
SEND_MS = (hosted_provider.SEND_SECONDS + 5 * 60) * 1000
NO_STORE = {'Cache-Control': 'no-store'}
TRANSPORT = None
_END = object()
LOG = logging.getLogger(__name__)


@dataclass(frozen=True)
class Dispatch:
    account: str
    exchange: str
    round: int
    send_id: str
    body: bytes = field(repr=False)


def _uuid(raw, name='exchange_id'):
    try:
        if str(uuid.UUID(raw)) == raw:
            return raw
    except (ValueError, AttributeError, TypeError):
        pass
    raise invalid(name)


def _round_number(raw):
    if not isinstance(raw, str) or not re.fullmatch(r'[0-9]{1,3}', raw):
        raise invalid('round')
    return int(raw)


def _gate(conn, ctx, request):
    session, account = ctx.authenticate(conn, sessions_header(request))
    row = conn.execute('SELECT admission_epoch FROM hosted_enrollment WHERE account_id=?', (account,)).fetchone()
    if row is None:
        raise not_found()
    return account, row[0]


def _usage_state(conn, account, exchange):
    row = conn.execute("SELECT state FROM hosted_usage_reservation WHERE account_id=? AND feature='ask' "
                       'AND operation_id=?', (account, exchange)).fetchone()
    return row[0] if row else None


def _refund_active(conn, account, exchange):
    if _usage_state(conn, account, exchange) == 'reserved':
        hosted_meter.settle_usage(conn, account, 'ask', exchange, applied=False)
    conn.execute("UPDATE hosted_ask_exchange SET state='released' WHERE account_id=? AND id=? AND state='active'",
                 (account, exchange))


def _release_unsent_charge(conn, account, exchange, number, send_id):
    charge = conn.execute('SELECT ceiling FROM hosted_job_charge WHERE id=?', (send_id,)).fetchone()
    spend = conn.execute("SELECT 1 FROM hosted_spend_reservation WHERE account_id=? AND feature='ask' "
                         'AND operation_id=? AND part=? AND cost_microusd IS NULL',
                         (account, exchange, number)).fetchone()
    if spend is not None:
        hosted_meter.settle_cost(conn, account, 'ask', exchange, number, cost_microusd=0)
    if charge is not None:
        conn.execute('DELETE FROM hosted_job_charge WHERE id=?', (send_id,))


def release_unsent(conn, account):
    """Before enrollment erasure, drop holds for rounds accepted but not yet marked as dispatched."""
    rows = conn.execute(
        'SELECT r.exchange_id,r.round,r.send_id FROM hosted_ask_round r '
        'JOIN hosted_job_charge c ON c.id=r.send_id WHERE r.account_id=? AND r.sent_at IS NULL',
        (account,),
    ).fetchall()
    for exchange, number, send_id in rows:
        _release_unsent_charge(conn, account, exchange, number, send_id)


def _sweep(conn, now):
    stale = conn.execute(
        'SELECT r.account_id,r.exchange_id,r.round,r.send_id,c.ceiling,r.sent_at '
        "FROM hosted_ask_round r LEFT JOIN hosted_job_charge c ON c.id=r.send_id WHERE r.state='sending' "
        'AND (c.id IS NULL OR c.deadline<=?)', (now,),
    ).fetchall()
    for account, exchange, number, send_id, _ceiling, sent_at in stale:
        if sent_at is None:
            _release_unsent_charge(conn, account, exchange, number, send_id)
            state, error = 'failed', 'provider-refused'
        else:
            state, error = 'uncertain', 'send-unconfirmed'
            conn.execute('DELETE FROM hosted_job_charge WHERE id=?', (send_id,))
        conn.execute('UPDATE hosted_ask_round SET state=?,finish_reason=NULL,error=? '
                     "WHERE account_id=? AND exchange_id=? AND round=? AND state='sending'",
                     (state, error, account, exchange, number))
        _refund_active(conn, account, exchange)
    for account, exchange in conn.execute(
            "SELECT account_id,id FROM hosted_ask_exchange WHERE state='active' AND expires_at<=?", (now,)).fetchall():
        _refund_active(conn, account, exchange)


def sweep(ctx):
    return ctx.run(lambda conn: _sweep(conn, ctx.now()))


def conn_exchange(conn, account, exchange, now):
    return conn.execute('SELECT state,outcome,expires_at FROM hosted_ask_exchange WHERE account_id=? AND id=?',
                        (account, exchange)).fetchone()


def _admit(conn, ctx, account, exchange, round_number, raw):
    now, config = ctx.now(), ctx.config
    _sweep(conn, now)
    digest = hashlib.sha256(raw).hexdigest()
    existing = conn.execute('SELECT digest FROM hosted_ask_round WHERE account_id=? AND exchange_id=? AND round=?',
                            (account, exchange, round_number)).fetchone()
    if existing is not None:
        if existing[0] != digest:
            raise Failure(409, 'idempotency-conflict')
        raise Failure(409, 'round-already-accepted')
    if round_number >= ROUNDS:
        raise Failure(409, 'round-limit')
    if not hosted_jobs.available(config):
        raise Failure(503, 'hosted-disabled')
    upstream = hosted_provider.configured(config)
    limits = hosted_provider.ask_limits_for(config)['ask']
    if len(raw) > limits['max_body_bytes']:
        raise Failure(413, 'too-large')
    payload = registry.body(raw)
    canonical, cap, reserve_tokens = hosted_provider.prepare_ask(payload, limits)
    exchange_row = conn_exchange(conn, account, exchange, now)
    if exchange_row is None:
        if round_number != 0:
            raise Failure(409, 'round-out-of-order')
    else:
        if exchange_row[0] != 'active':
            raise Failure(409, 'round-out-of-order')
        last = conn.execute('SELECT coalesce(max(round),-1) FROM hosted_ask_round WHERE account_id=? AND exchange_id=?',
                            (account, exchange)).fetchone()[0]
        if last + 1 >= ROUNDS:
            raise Failure(409, 'round-limit')
        if round_number != last + 1:
            raise Failure(409, 'round-out-of-order')
        previous = conn.execute('SELECT state,finish_reason FROM hosted_ask_round '
                                'WHERE account_id=? AND exchange_id=? AND round=?', (account, exchange, last)).fetchone()
        if previous is None or previous[0] != 'completed' or previous[1] != 'tool_calls':
            raise Failure(409, 'round-out-of-order')
    ceiling = upstream.cost(reserve_tokens, cap)
    conn.execute('SAVEPOINT hosted_ask_admission')
    try:
        reserved = hosted_meter.reserve_parts(conn, config, account, 'ask', exchange, units=1,
                                              costs={round_number: ceiling}, now_ms=now)
        if len(reserved) != 1:
            raise Failure(409, 'idempotency-conflict')
        if exchange_row is None:
            conn.execute("INSERT INTO hosted_ask_exchange(account_id,id,admitted_at,expires_at,state) "
                         "VALUES (?,?,?,?,'active')", (account, exchange, now, now + EXCHANGE_MS))
        send_id = str(uuid.uuid4())
        conn.execute('INSERT INTO hosted_job_charge(id,ceiling,deadline) VALUES (?,?,?)',
                     (send_id, ceiling, now + SEND_MS))
        conn.execute("INSERT INTO hosted_ask_round(account_id,exchange_id,round,digest,state,send_id,created_at) "
                     "VALUES (?,?,?,?,'sending',?,?)", (account, exchange, round_number, digest, send_id, now))
    except Exception:
        conn.execute('ROLLBACK TO hosted_ask_admission')
        raise
    finally:
        conn.execute('RELEASE hosted_ask_admission')
    return Dispatch(account, exchange, round_number, send_id, canonical)


def _mark_sent(conn, ctx, dispatch):
    now = ctx.now()
    found = conn.execute(
        'SELECT 1 FROM hosted_ask_exchange e JOIN hosted_ask_round r ON r.account_id=e.account_id '
        'AND r.exchange_id=e.id JOIN hosted_job_charge c ON c.id=r.send_id WHERE e.account_id=? AND e.id=? '
        "AND r.round=? AND e.state='active' AND r.state='sending' AND r.sent_at IS NULL AND r.send_id=? "
        'AND e.expires_at>? AND c.deadline>?',
        (dispatch.account, dispatch.exchange, dispatch.round, dispatch.send_id, now, now),
    ).fetchone()
    if found is None:
        return False
    put = conn.execute(
        'UPDATE hosted_ask_round SET sent_at=? WHERE account_id=? AND exchange_id=? AND round=? AND send_id=? '
        "AND sent_at IS NULL AND state='sending'",
        (now, dispatch.account, dispatch.exchange, dispatch.round, dispatch.send_id),
    )
    return put.rowcount == 1


def _finish_round(conn, ctx, dispatch, state, *, finish_reason=None, error=None, cost=None):
    account, exchange, number, send_id = dispatch.account, dispatch.exchange, dispatch.round, dispatch.send_id
    charge = conn.execute('SELECT ceiling FROM hosted_job_charge WHERE id=?', (send_id,)).fetchone()
    current = conn.execute(
        'SELECT 1 FROM hosted_ask_round WHERE account_id=? AND exchange_id=? AND round=? AND send_id=?',
        (account, exchange, number, send_id),
    ).fetchone() is not None
    if cost is not None:
        if current:
            hosted_meter.settle_cost(conn, account, 'ask', exchange, number, cost_microusd=cost)
        elif charge is not None:
            conn.execute('UPDATE hosted_spend_total SET spent_microusd=spent_microusd+?, '
                         'reserved_microusd=max(0,reserved_microusd-?) WHERE one=1', (cost, charge[0]))
    if charge is not None:
        conn.execute('DELETE FROM hosted_job_charge WHERE id=?', (send_id,))
    updated = False
    if current:
        put = conn.execute(
            'UPDATE hosted_ask_round SET state=?,finish_reason=?,error=? WHERE account_id=? AND exchange_id=? '
            "AND round=? AND send_id=? AND state='sending'",
            (state, finish_reason, error, account, exchange, number, send_id),
        )
        updated = put.rowcount == 1
        if state in ('failed', 'uncertain') or (state == 'completed' and finish_reason == 'length'):
            _refund_active(conn, account, exchange)
    return updated


def _receipt(conn, account, exchange, number, now):
    _sweep(conn, now)
    row = conn.execute('SELECT state,finish_reason,error FROM hosted_ask_round '
                       'WHERE account_id=? AND exchange_id=? AND round=?', (account, exchange, number)).fetchone()
    if row is None:
        raise not_found()
    return {'state': row[0], 'finish_reason': row[1], 'error': row[2]}


def _ack(conn, account, exchange, raw, now):
    payload = registry.body(raw)
    if payload.keys() != {'outcome'}:
        raise invalid('body')
    outcome = payload['outcome']
    if outcome not in ('applied', 'discarded'):
        raise invalid('outcome')
    _sweep(conn, now)
    row = conn.execute('SELECT state,outcome FROM hosted_ask_exchange WHERE account_id=? AND id=?',
                       (account, exchange)).fetchone()
    if row is None:
        raise not_found()
    state, prior = row
    if state == 'acknowledged':
        if prior == outcome:
            return
        raise Failure(409, 'idempotency-conflict')
    if state == 'released':
        if outcome == 'applied':
            conn.execute("UPDATE hosted_usage_reservation SET state='received' WHERE account_id=? AND feature='ask' "
                         "AND operation_id=? AND state='refunded'", (account, exchange))
        conn.execute("UPDATE hosted_ask_exchange SET state='acknowledged',outcome=? WHERE account_id=? AND id=?",
                     (outcome, account, exchange))
        return
    hosted_meter.settle_usage(conn, account, 'ask', exchange, applied=outcome == 'applied')
    conn.execute("UPDATE hosted_ask_exchange SET state='acknowledged',outcome=? WHERE account_id=? AND id=?",
                 (outcome, account, exchange))


def _retry_busy(ctx, work):
    for attempt in range(3):
        try:
            return ctx.run(work)
        except Failure as failure:
            if failure.code != 'busy' or attempt == 2:
                raise


def _start(ctx, dispatch):
    upstream = hosted_provider.configured(ctx.config) if ctx.config.hosted_enabled else None
    if upstream is None:
        raise Failure(503, 'hosted-disabled')
    sent = _retry_busy(ctx, lambda conn: _mark_sent(conn, ctx, dispatch))
    if not sent:
        raise not_found()
    try:
        return hosted_provider.open_stream(upstream, dispatch.body, transport=TRANSPORT)
    except hosted_provider.StreamError as problem:
        state = 'uncertain' if problem.code == 'send-unconfirmed' else 'failed'
        try:
            _retry_busy(ctx, lambda conn: _finish_round(conn, ctx, dispatch, state, error=problem.code,
                                                         cost=problem.cost))
        except Exception as error:  # noqa: BLE001
            LOG.error('hosted ask admission settlement failed: %s', type(error).__name__)
        raise Failure(503 if state == 'uncertain' else 502, problem.code) from None


def _body(ctx, dispatch, stream):
    finalized = False
    try:
        for frame in stream.events():
            data = {'choices': [{'index': 0, 'delta': frame['delta'], 'finish_reason': frame['finish_reason']}]}
            yield b'data: ' + hosted_provider.encode(data) + b'\n\n'
        try:
            persisted = _retry_busy(ctx, lambda conn: _finish_round(
                conn, ctx, dispatch, 'completed', finish_reason=stream.finish_reason, cost=stream.cost))
        except Exception as error:  # noqa: BLE001
            LOG.error('hosted ask completion failed: %s', type(error).__name__)
            persisted = False
        finalized = True
        if persisted:
            yield b'data: [DONE]\n\n'
    except hosted_provider.StreamError as problem:
        if not finalized:
            state = 'uncertain' if problem.code == 'send-unconfirmed' else 'failed'
            try:
                _retry_busy(ctx, lambda conn: _finish_round(conn, ctx, dispatch, state, error=problem.code,
                                                             cost=problem.cost))
            except Exception as error:  # noqa: BLE001
                LOG.error('hosted ask stream settlement failed: %s', type(error).__name__)
            finalized = True
        yield b'data: ' + hosted_provider.encode({'error': problem.code}) + b'\n\n'
    except Exception as error:  # noqa: BLE001
        LOG.error('hosted ask stream failed: %s', type(error).__name__)
        if not finalized:
            try:
                _retry_busy(ctx, lambda conn: _finish_round(
                    conn, ctx, dispatch, 'uncertain', error='send-unconfirmed', cost=stream.cost))
            except Exception as settle_error:  # noqa: BLE001
                LOG.error('hosted ask interruption settlement failed: %s', type(settle_error).__name__)
            finalized = True
        yield b'data: ' + hosted_provider.encode({'error': 'send-unconfirmed'}) + b'\n\n'
    finally:
        stream.close()
        if not finalized:
            try:
                _retry_busy(ctx, lambda conn: _finish_round(
                    conn, ctx, dispatch, 'uncertain', error='send-unconfirmed', cost=stream.cost))
            except Exception as error:  # noqa: BLE001
                LOG.error('hosted ask disconnect settlement failed: %s', type(error).__name__)


def register(app, ctx, *, read_envelope):
    uploads = asyncio.Semaphore(2)
    streams = asyncio.Semaphore(STREAMS)
    stream_executor = ThreadPoolExecutor(max_workers=STREAMS, thread_name_prefix='hosted-ask-stream')

    async def run(request, work=None, *, same_epoch=None):
        def tx(conn):
            account, epoch = _gate(conn, ctx, request)
            exchange = _uuid(request.path_params['exchange_id'])
            if same_epoch is not None and epoch != same_epoch:
                raise not_found()
            return epoch if work is None else work(conn, account, exchange)
        return await run_in_threadpool(ctx.run, tx)

    @app.put(PATH + '/{exchange_id}/rounds/{round}')
    async def ask(request: Request):
        epoch = await run(request)
        round_number = _round_number(request.path_params['round'])
        if uploads.locked():
            raise busy()
        async with uploads:
            body_limit = min(ctx.config.hosted_job_body_bytes, hosted_provider.MAX_BODY)
            raw = await read_envelope(request, 90, limit=body_limit, idle_seconds=15)
        if streams.locked():
            raise busy()
        await streams.acquire()
        try:
            dispatch = await run(request, lambda conn, account, exchange: _admit(
                conn, ctx, account, exchange, round_number, raw), same_epoch=epoch)
        except BaseException:
            streams.release()
            raise
        loop = asyncio.get_running_loop()
        try:
            stream = await loop.run_in_executor(stream_executor, _start, ctx, dispatch)
        except BaseException:
            streams.release()
            raise
        queue = Queue(maxsize=STREAM_BUFFER)
        ready = asyncio.Event()
        abandoned = threading.Event()
        deadline = getattr(stream, 'deadline', None)
        limit = None if deadline is None else deadline + STREAM_GRACE

        def wake():
            try:
                loop.call_soon_threadsafe(ready.set)
            except RuntimeError:
                pass

        def enqueue(item):
            while not abandoned.is_set():
                if limit is not None:
                    remaining = limit - time.monotonic()
                    if remaining <= 0:
                        return
                    wait = min(0.05, remaining)
                else:
                    wait = 0.05
                try:
                    queue.put(item, timeout=wait)
                    wake()
                    return
                except Full:
                    continue

        def pump():
            try:
                for chunk in _body(ctx, dispatch, stream):
                    enqueue(chunk)
            except BaseException as error:  # noqa: BLE001 - the producer thread must settle its round
                LOG.error('hosted ask stream pump failed: %s', type(error).__name__)
                enqueue(b'data: ' + hosted_provider.encode({'error': 'send-unconfirmed'}) + b'\n\n')
            finally:
                enqueue(_END)
                try:
                    loop.call_soon_threadsafe(streams.release)
                except RuntimeError:
                    pass

        future = loop.run_in_executor(stream_executor, pump)

        def pumped(done):
            try:
                done.result()
            except BaseException as error:  # noqa: BLE001 - already logged in the worker
                LOG.error('hosted ask stream worker failed: %s', type(error).__name__)

        future.add_done_callback(pumped)

        async def deliver():
            try:
                while True:
                    if limit is not None and time.monotonic() >= limit:
                        return
                    try:
                        item = queue.get_nowait()
                    except Empty:
                        ready.clear()
                        try:
                            item = queue.get_nowait()
                        except Empty:
                            if limit is None:
                                await ready.wait()
                                continue
                            remaining = limit - time.monotonic()
                            if remaining <= 0:
                                return
                            try:
                                await asyncio.wait_for(ready.wait(), timeout=remaining)
                            except asyncio.TimeoutError:
                                return
                            continue
                    if item is _END:
                        return
                    yield item
            finally:
                abandoned.set()

        return StreamingResponse(deliver(), media_type='text/event-stream', headers=NO_STORE)

    @app.get(PATH + '/{exchange_id}/rounds/{round}')
    async def receipt(request: Request):
        def work(conn, account, exchange):
            number = _round_number(request.path_params['round'])
            return _receipt(conn, account, exchange, number, ctx.now())
        body = await run(request, work)
        return JSONResponse(body, headers=NO_STORE)

    @app.post(PATH + '/{exchange_id}/ack')
    async def acknowledge(request: Request):
        raw = await request.body()
        await run(request, lambda conn, account, exchange: _ack(conn, account, exchange, raw, ctx.now()))
        return Response(status_code=204, headers=NO_STORE)
