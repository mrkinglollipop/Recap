"""Footnote conversations: list recent Recap conversations and read one the user picks.

Two read-only tools on Footnote's endpoint (`footnote_voices.PATH`) support fact-checking a single conversation
without giving Footnote the full connector.

- `list_conversations`: recent conversations, newest first: id, title, when, how long, how many lines.
- `get_transcript`: one conversation by id, its transcript lines with speaker tags. One per call, no bulk export.
- Its own switch, `conversation_access` (`python -m recap_server.footnote_voices grant-conversations <connection_id>`),
  separate from `voice_access` and `claim_access`, so each can be turned off without the others. Off by default. Every
  read names the token's account; another account's conversations are never read.
- The same privacy line as check_claim (`footnote_claims.gather`): only conversations the phone lets cloud AI read
  (`semantic_search_allowed`, which leaves out anything a private recording rule covers), never one that overlaps a
  stretch the server holds as private, never a forgotten line, and a conversation a Forget touched gives no title.
  Only the `WINDOW_MS` before now. Text only: never audio, never a recap, nothing written.
- `RATE_CALLS` limits calls per connection to guard against runaway loops. There is no daily transcript cap.
"""
import json
import re
from typing import Annotated

from mcp.server.auth.middleware.auth_context import get_access_token
from mcp.server.mcpserver.exceptions import ToolError
from mcp.types import ToolAnnotations
from pydantic import BaseModel, Field
from starlette.concurrency import run_in_threadpool

from . import footnote_voices as fv
from . import mirror, semantic_search
from .footnote_claims import owner_local

RATE_CALLS, RATE_SECONDS = 300, 60.0
WINDOW_MS = 30 * 24 * 3600 * 1000
LIST_DEFAULT, LIST_MAX = 20, 50
MAX_LINES = 6000
LINE_CHARS = 2000
MAX_CHARS = 250_000
TITLE_CHARS = 100
SPEAKER_CHARS = 60
NOT_FOUND = 'no such conversation from the last 30 days that Footnote may read'

ConversationId = Annotated[str, Field(min_length=1, max_length=200)]


class Listed(BaseModel):
    conversation_id: str
    title: str
    started_at: str
    ended_at: str | None
    duration_seconds: int | None
    lines: int


class Conversations(BaseModel):
    conversations: list[Listed]
    next_before: str | None


class Line(BaseModel):
    when: str | None
    speaker: str | None
    text: str


class Transcript(BaseModel):
    conversation_id: str
    title: str
    started_at: str
    ended_at: str | None
    duration_seconds: int | None
    lines: list[Line]
    truncated: bool


def _open(cipher, value):
    return None if value is None else json.loads(cipher.decrypt(value))


def _flat(value):
    return ' '.join(value.split()) if isinstance(value, str) else ''


def _when(ms):
    return owner_local(ms).isoformat(timespec='seconds')


class _Reader:
    """One account's mirror, read with check_claim's privacy line. Use inside `mirror.Mirror(...)._source()`."""

    def __init__(self, source, config, account_id, now_ms):
        self.source, self.account_id = source, account_id
        self.low, self.high = now_ms - WINDOW_MS, now_ms
        self.cipher = mirror.account_cipher(source, config, account_id)
        self.policy = semantic_search._policy(source, account_id)
        self.private = self.policy.private_windows(self.cipher)

    def read(self, cid, row, *, count_only=False):
        """The conversation as Footnote may see it, or None. `row` is `(started_at, ended_at, title,
        semantic_search_allowed, transcript_timing)`. A line can run past the conversation's end, so each timed line is
        checked against the private and forgotten stretches too: one in a private stretch leaves the whole conversation
        out (as the conversation check does), a forgotten one is dropped and takes the title with it. `count_only`
        counts the lines without decrypting them when there is nothing private or forgotten to check them against;
        both ways count every line not dropped, so the count says nothing about private or forgotten stretches."""
        if row[3] is None or _open(self.cipher, row[3]) is not True:
            return None
        started = _open(self.cipher, row[0])
        if not isinstance(started, int) or not self.low <= started < self.high:
            return None
        if semantic_search._private(self.private, self.cipher, started, row[1]):
            return None
        ended = _open(self.cipher, row[1])
        ended = ended if isinstance(ended, int) and ended >= started else None
        timing = semantic_search._timing(self.cipher, row[4])
        forgotten = self.policy.forgotten
        touched = bool(forgotten.starts) and forgotten.overlaps(
            started, ended + 1 if ended is not None else semantic_search.NO_END)
        if touched and timing not in ('clock', 'offset'):
            return None  # Lines without times cannot be told apart from the forgotten stretch: none of it is read.
        found = {'started': started, 'ended': ended, 'row': row}
        if count_only and not forgotten.starts and not self.private.starts:
            found.update(touched=False, lines=None, count=self.source.execute(
                'SELECT count(*) FROM mirror_transcript_lines WHERE account_id = ? AND conversation_id = ?',
                (self.account_id, cid)).fetchone()[0])
            return found if found['count'] else None
        lines = []
        for start, end, speaker, text in self.source.execute(
                'SELECT start_ms, end_ms, speaker, text FROM mirror_transcript_lines WHERE account_id = ? '
                'AND conversation_id = ? ORDER BY idx', (self.account_id, cid)):
            # Every line is checked, however long the conversation: the cap applies only to what is returned.
            at = None
            offset, until = ((_open(self.cipher, start), _open(self.cipher, end)) if timing in ('clock', 'offset')
                             else (None, None))
            if isinstance(offset, int) and isinstance(until, int):
                # Line times are offsets from the start (semantic search's rule, as in check_claim).
                at, stop = started + offset, max(started + offset + 1, started + until)
                if self.private.starts and self.private.overlaps(at, stop):
                    return None
                if forgotten.starts and forgotten.overlaps(at, stop):
                    touched = True
                    continue
            elif touched:
                continue
            if count_only:
                lines.append(None)  # Counted the same way as the fast path: every line that is not dropped.
                continue
            line = _flat(_open(self.cipher, text))
            lines.append((at, _flat(_open(self.cipher, speaker))[:SPEAKER_CHARS] or None, line[:LINE_CHARS]))
        if not lines:
            return None
        found.update(touched=touched, lines=lines, count=len(lines))
        return found

    def title(self, found):
        # A title written before a Forget is about the whole conversation, so a touched one gives none.
        return '' if found['touched'] else _flat(_open(self.cipher, found['row'][2]))[:TITLE_CHARS]

    def rows(self, cid=None):
        sql = ('SELECT id, started_at, ended_at, title, semantic_search_allowed, transcript_timing '
               'FROM mirror_conversations WHERE account_id = ?')
        args = (self.account_id,)
        if cid is not None:
            sql, args = sql + ' AND id = ?', args + (cid,)
        for found in self.source.execute(sql, args).fetchall():
            yield found[0], found[1:]


def _times(found):
    started, ended = found['started'], found['ended']
    return {'started_at': _when(started), 'ended_at': None if ended is None else _when(ended),
            'duration_seconds': None if ended is None else (ended - started) // 1000}


def listing(config, account_id, now_ms, before_ms, limit):
    with mirror.Mirror(config, account_id)._source() as source:
        reader = _Reader(source, config, account_id, now_ms)
        candidates = []
        for cid, row in reader.rows():
            started = _open(reader.cipher, row[0])
            if isinstance(started, int) and reader.low <= started < reader.high and (
                    before_ms is None or started < before_ms):
                candidates.append((started, cid, row))
        candidates.sort(key=lambda item: (-item[0], item[1]))
        out, last, more = [], None, False
        for started, cid, row in candidates:
            found = reader.read(cid, row, count_only=True)
            if found is None:
                continue
            if len(out) == limit:
                more = True  # Something readable is older: only then is there a next page.
                break
            out.append({'conversation_id': cid, 'title': reader.title(found), **_times(found),
                        'lines': found['count']})
            last = started
        return {'conversations': out, 'next_before': (owner_local(last).isoformat(timespec='milliseconds') if more else None)}


def transcript(config, account_id, now_ms, cid):
    with mirror.Mirror(config, account_id)._source() as source:
        reader = _Reader(source, config, account_id, now_ms)
        for _cid, row in reader.rows(cid):
            found = reader.read(cid, row)
            if found is None:
                return None
            lines = found['lines']
            kept, total, truncated = [], 0, len(lines) > MAX_LINES
            for at, speaker, text in lines[:MAX_LINES]:
                total += len(text) + len(speaker or '')
                if total > MAX_CHARS:
                    truncated = True
                    break
                kept.append({'when': None if at is None else _when(at), 'speaker': speaker, 'text': text})
            return {'conversation_id': cid, 'title': reader.title(found), **_times(found),
                    'lines': kept, 'truncated': truncated}
    return None


def register(server, ctx):
    limiter = ctx.conversation_limiter = (getattr(ctx, 'conversation_limiter', None)
                                          or fv.Limiter(RATE_CALLS, RATE_SECONDS))

    def caller():
        access = get_access_token()
        if access is None:
            raise ToolError('Authentication required')
        claims = access.claims or {}
        if not claims.get('conversation_access'):
            raise ToolError('conversation tools are not switched on for this connection')
        key = claims.get('connection_id') or access.subject
        if not limiter.allow(key):
            raise ToolError('Too many conversation requests; wait a minute and try again')
        return access.subject

    reads = ToolAnnotations(readOnlyHint=True, destructiveHint=False, idempotentHint=True, openWorldHint=False)

    @server.tool(annotations=reads)
    async def list_conversations(before: str | None = None,
                                 limit: Annotated[int, Field(ge=1, le=LIST_MAX)] = LIST_DEFAULT) -> Conversations:
        """The owner's recent Recap conversations from the last 30 days, newest first, for the user to pick one to
        fact-check: conversation_id, title, started_at and ended_at (ISO 8601, in the owner's time zone), duration_seconds and
        lines (how many transcript lines). For the next page pass next_before as before. Text only; conversations
        kept private in Recap are never listed."""
        account_id = caller()
        before_ms = None
        if before is not None:
            try:
                before_ms = mirror.timestamp(before)
            except ValueError:
                raise ToolError('before must be an ISO 8601 date and time') from None
        found = await run_in_threadpool(listing, ctx.config, account_id, ctx.now(), before_ms, limit)
        return Conversations(**found)

    @server.tool(annotations=reads)
    async def get_transcript(conversation_id: ConversationId) -> Transcript:
        """One conversation the user picked (a conversation_id from list_conversations): its transcript lines in
        order, each with when (ISO 8601, in the owner's time zone), speaker (Recap's speaker tag, or null) and text. Text only,
        never audio. truncated is true when a very long conversation was cut short."""
        account_id = caller()
        if not re.fullmatch(r'[\x21-\x7e]+', conversation_id):
            raise ToolError(NOT_FOUND)
        found = await run_in_threadpool(transcript, ctx.config, account_id, ctx.now(), conversation_id)
        if found is None:
            raise ToolError(NOT_FOUND)
        return Transcript(**found)

