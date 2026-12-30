"""The objects API (addendum 4.2) and its rules: allowed key shapes, caps, the quota, the free-disk floor, no overwrite,
the writer role and the lock rules with daily anchors (4.4).

**Isolation.** The account is always the calling session's, never anything in the path, the query, the body or a
header. Every lookup is `WHERE account_id = <the session's> AND key = ?`, so another account's object answers exactly
as a missing one does: the same status, body and headers (apart from `date`), for GET, HEAD and DELETE. LIST compares
the prefix with `substr` and a key range, never LIKE or GLOB, so `%` and `_` are only characters.

**No validated parameters.** The routes take only `Request` and read the path, headers and query by hand. A declared
`Header()`, `Query()` or body would let FastAPI answer 422 before the route runs, out of the order below.

**PUT, in order:** auth (401) · key shape (422 bad-key) · writer (409 not-writer, before any other header is read) ·
the account's in-flight count (429 slowed) · Content-Length (411) · `If-None-Match: *` (428) · `X-Recap-SHA256` and
`X-Recap-Key-Id` (422 invalid) · the kind's cap (413) · the size minimum (422 too-small) · the registry (409 unknown-key, key-superseded) · an existing row (412) · the
quota (507 quota) · the floor, by reserving the PUT's free bytes and inodes against every other PUT in flight
(507 disk-low, capacity.py). Then the body streams to a temp file while hashed, with the floor checked again every
`floor_recheck_bytes`, and an idle read ending it (408). Then length (400 length-mismatch) and digest
(400 digest-mismatch). Then, in one `BEGIN IMMEDIATE`: the session is still live and still the writer, the registry key is still usable, the row is
still absent, the quota and the floor still hold; rename to this PUT's own file name, fsync the directory, insert the
row (choosing the day's anchor), anchor the registry key, COMMIT. Only once that transaction has ended, committed or not, does a failed PUT
remove its renamed file, and only when no row names it (SV1 fix 2).

A refusal before the body was read drains it for a bounded time and answers with `Connection: close`, so the phone
hears why instead of a reset. Every refusal after the body started removes the temp file and closes too. A client that
disconnects mid-body gets nothing; its temp file is removed. The reservation is released on every one of these ways
out.
"""
import asyncio
import functools
import logging
import os
import re

from fastapi import Request
from fastapi.responses import JSONResponse, Response, StreamingResponse
from starlette.concurrency import run_in_threadpool
from starlette.convertors import Convertor, register_url_convertor

from . import db, registry, sessions, writers
from . import storage as storages
from .config import DAY_MS
from .errors import Failure, bad_key, invalid, not_found, not_writer, signed_out, slowed

LOG = logging.getLogger(__name__)
KEY_MAX = 200  # Refused before the shapes: their `\d+` has no upper bound. An addition to the addendum.
PIECE = 64 * 1024  # GET streams the file in pieces this size.
LIST_MAX = 1000
LIST_TEXT_MAX = 200

# Addendum 4.2's five shapes. re.ASCII: Python's \d would otherwise match any Unicode digit. Always fullmatch.
SHAPES = (
    ('journal', re.compile(r'journal/\d{4}/\d{2}/\d{2}/\d{8}T\d{6}Z-\d+-\d+\.rcj', re.ASCII)),
    ('db', re.compile(r'db/\d{4}/\d{2}/\d{8}T\d{6}Z-[a-z0-9-]+\.rcdb', re.ASCII)),
    ('meta', re.compile(r'meta/profile\.rcp', re.ASCII)),
    ('meta', re.compile(r'meta/keycheck-\d+\.rcp', re.ASCII)),
    ('meta', re.compile(r'meta/stores/\d{8}T\d{6}Z\.rcs', re.ASCII)),
)
HEX64 = re.compile(r'[0-9a-f]{64}', re.ASCII)
HEX32 = re.compile(r'[0-9a-f]{32}', re.ASCII)
DIGITS = re.compile(r'[0-9]{1,19}', re.ASCII)
LIMIT_TEXT = re.compile(r'[0-9]{1,4}', re.ASCII)


class ObjectKeyConvertor(Convertor):
    """The rest of the path, every character included. Starlette's own `path` convertor is `.*` inside `^…$`: it
    stops at a newline and `$` matches before a trailing one, so `<key>%0A` would reach the route as `<key>`, a
    different, valid key. This one matches newlines too, so the shape check sees exactly what was sent."""
    regex = r'[\s\S]*'

    def convert(self, value):
        return value

    def to_string(self, value):
        return value


register_url_convertor('objectkey', ObjectKeyConvertor())
ROUTE = '/v1/objects/{key:objectkey}'


def kind_of(key):
    """'journal', 'db' or 'meta' for an allowed key; anything else (including every `audio/` key) is 422 bad-key."""
    if not isinstance(key, str) or len(key) > KEY_MAX:
        raise bad_key()
    for kind, pattern in SHAPES:
        if pattern.fullmatch(key):
            return kind
    raise bad_key()


def check_key_id(conn, account_id, key_id):
    """Check the account registry before receiving bytes and again under the commit lock."""
    return registry.usable_key(conn, account_id, key_id)


def deletable(conn, row, now_ms, config):
    """Addendum 4.4. "Deletable after" means now >= stored_at + duration. `journal/` and `meta/` never; a day's
    anchor at 35 days; an interim snapshot at 48 hours, and only while the account holds another `db/` object stored
    later (ties in the same millisecond go by row id)."""
    object_id, key, stored_at, is_anchor, account_id = row
    if kind_of(key) != 'db':
        return False
    if is_anchor:
        return now_ms >= stored_at + config.anchor_lock_ms
    if now_ms < stored_at + config.interim_lock_ms:
        return False
    newer = conn.execute("SELECT 1 FROM object WHERE account_id = ? AND substr(key, 1, 3) = 'db/' "
                         'AND (stored_at > ? OR (stored_at = ? AND id > ?)) LIMIT 1',
                         (account_id, stored_at, stored_at, object_id)).fetchone()
    return newer is not None


class PutState:
    """What one PUT holds: its last worker, and what that worker acquired (each written by the worker itself, so the
    cleanup finds it even when the request was cancelled before the worker returned), and its in-flight count."""
    worker = None
    reservation = None
    upload = None
    account = None


async def settled(state, work):
    """`work()` in a worker thread, recorded as the PUT's last worker. A worker thread cannot be stopped, so a
    cancellation of the request does not wait for it: `shield` keeps the worker running and the cancellation goes on at
    once. The PUT's handler then hands its cleanup to the app's supervisor (supervisor.py), and `finish` waits for this
    worker there before it releases anything (SV1 fix 4). `work` records what it acquires on `state` itself, since a
    cancellation loses the return value."""
    worker = asyncio.ensure_future(run_in_threadpool(work))
    state.worker = worker
    return await asyncio.shield(worker)


async def _outlast(worker):
    """Waits for a worker without taking on its outcome: the request it served has already handled that, or has gone."""
    if worker is None:
        return
    if not worker.done():
        await asyncio.wait({worker})
    if not worker.cancelled():
        worker.exception()  # marked retrieved


async def finish(ctx, state):
    """Everything a PUT holds, released: its last worker waited for, then its temp file removed, then its reservation
    and its in-flight count given back. Run by the request itself, or by the supervisor for a cancelled request.
    Idempotent, and resumable where a cancelled run of it stopped."""
    await _outlast(state.worker)
    if state.upload is not None:
        upload, state.upload = state.upload, None
        state.worker = asyncio.ensure_future(run_in_threadpool(upload.discard))
        await _outlast(state.worker)
        if not state.worker.cancelled() and state.worker.exception() is not None:
            LOG.error('cleanup failed: %s', type(state.worker.exception()).__name__)
    if state.reservation is not None:
        state.reservation.release()
        state.reservation = None
    if state.account is not None:
        account, state.account = state.account, None
        ctx.inflight[account] -= 1
        if not ctx.inflight[account]:
            del ctx.inflight[account]


class ClientGone(Exception):
    """The phone hung up mid-body. It hears nothing; its temp file goes."""


class Nothing(Response):
    """An answer that sends nothing, for a client that has gone."""

    def __init__(self):
        super().__init__(status_code=499)

    async def __call__(self, scope, receive, send):
        return None


def refusal(failure, *, head=False, close=False):
    """A refusal's answer. HEAD gets exactly the headers GET would, and no body."""
    headers = {}
    if failure.status == 503:
        headers['retry-after'] = '5'
    if close:
        headers['connection'] = 'close'
    full = JSONResponse(failure.body(), status_code=failure.status, headers=headers or None)
    if not head:
        return full
    return Response(content=b'', status_code=failure.status,
                    headers={**headers, 'content-type': 'application/json', 'content-length': str(len(full.body))})


async def drain(receive, seconds, limit):
    """Reads a body keeping none of it, for a little while. Closing on a body still arriving can
    reset the connection and lose the answer on its way."""
    seen = 0
    try:
        async with asyncio.timeout(seconds):
            while True:
                message = await receive()
                seen += len(message.get('body', b''))
                if message['type'] != 'http.request' or not message.get('more_body') or seen > limit:
                    return
    except TimeoutError:
        pass


def _one(request, name):
    """(present, value). A header given twice counts as malformed."""
    values = request.headers.getlist(name)
    if not values:
        return False, None
    return True, values[0] if len(values) == 1 else None


def put_headers(request):
    """Content-Length (411), If-None-Match (428), then the digest and key id (422 invalid with fields)."""
    present, length = _one(request, 'content-length')
    if not present:
        raise Failure(411, 'length-required')
    if length is None or not DIGITS.fullmatch(length):
        raise invalid('content-length')
    present, match = _one(request, 'if-none-match')
    if not present or match is None or match.strip() != '*':
        raise Failure(428, 'precondition-required')
    _, sha = _one(request, 'x-recap-sha256')
    _, key_id = _one(request, 'x-recap-key-id')
    bad = [name for name, value, shape in (('X-Recap-SHA256', sha, HEX64), ('X-Recap-Key-Id', key_id, HEX32))
           if value is None or not shape.fullmatch(value)]
    if bad:
        raise invalid(*bad)
    return int(length), sha, bytes.fromhex(key_id)


def _row(conn, account_id, key):
    return conn.execute('SELECT id, key, stored_at, is_anchor, account_id, size, sha256, file FROM object '
                        'WHERE account_id = ? AND key = ?', (account_id, key)).fetchone()


INODES_PER_PUT = 3  # The object's file, and at most two new directories (the account's and the shard's).
DIRECTORIES_PER_PUT = 2


def reservation_for(config, size):
    """(bytes, inodes) a PUT of `size` reserves before its body: the object's footprint (whole blocks plus the
    per-object overhead, which covers its row) and a block for each directory it may have to make."""
    return config.footprint(size) + DIRECTORIES_PER_PUT * config.block_bytes, INODES_PER_PUT


def _usage(conn, account_id, config):
    """(bytes charged, stored item count), including MCP6s encrypted audio manifests and chunks.
    Each item costs whole blocks plus overhead; sealed-object and audio admissions use the same sum."""
    block = config.block_bytes
    return tuple(conn.execute(
        'SELECT coalesce(sum(((max(size, 1) + ? - 1) / ?) * ? + ?), 0), count(*) FROM '
        '(SELECT size FROM object WHERE account_id = ? UNION ALL '
        'SELECT length(metadata) FROM mirror_audio WHERE account_id = ? UNION ALL '
        'SELECT length(data) + length(bounds) FROM mirror_audio_chunks WHERE account_id = ?)',
        (block, block, block, config.object_overhead_bytes, account_id, account_id, account_id)).fetchone())


def check_quota(conn, account_id, size, config):
    """507 quota when one more object of `size` would pass the account's object cap or its byte quota."""
    charged, count = _usage(conn, account_id, config)
    if count + 1 > config.max_objects or charged + config.footprint(size) > config.account_quota:
        raise Failure(507, 'quota')


def parse_list(request):
    """prefix (≤200), after (≤200), limit (1 to 1000, default 1000), order (asc or desc). Each at most once."""
    query = request.query_params
    bad, values = [], {}
    for name in ('prefix', 'after', 'limit', 'order'):
        given = query.getlist(name)
        if len(given) > 1:
            bad.append(name)
        values[name] = given[0] if len(given) == 1 else None
    prefix, after, limit, order = values['prefix'] or '', values['after'], values['limit'], values['order']
    if len(prefix) > LIST_TEXT_MAX:
        bad.append('prefix')
    if after is not None and len(after) > LIST_TEXT_MAX:
        bad.append('after')
    if limit is None:
        count = LIST_MAX
    elif LIMIT_TEXT.fullmatch(limit) and 1 <= int(limit) <= LIST_MAX:
        count = int(limit)
    else:
        bad.append('limit')
        count = None
    if order is None:
        order = 'asc'
    elif order not in ('asc', 'desc'):
        bad.append('order')
    if bad:
        raise invalid(*bad)
    return prefix, after, count, order


def list_rows(conn, account_id, prefix, after, count, order):
    """Keys in byte order. `after` is exclusive: above it ascending, below it descending."""
    sql = ('SELECT key, size, sha256 FROM object WHERE account_id = ? AND key >= ? AND substr(key, 1, ?) = ?')
    args = [account_id, prefix, len(prefix), prefix]
    if after is not None:
        sql += ' AND key > ?' if order == 'asc' else ' AND key < ?'
        args.append(after)
    sql += ' ORDER BY key ' + ('ASC' if order == 'asc' else 'DESC') + ' LIMIT ?'
    args.append(count + 1)
    rows = conn.execute(sql, args).fetchall()
    more = len(rows) > count
    rows = rows[:count]
    return {'items': [{'key': k, 'size': s, 'sha256': h} for k, s, h in rows],
            'next': rows[-1][0] if more else None}


def register(app, ctx):
    config, storage = ctx.config, ctx.storage

    def admit(header, key, *, write):
        """Auth, then shape, then (for a write) the writer role. Returns (session id, account id, kind)."""
        def work(conn):
            session_id, account_id = ctx.authenticate(conn, header)
            kind = kind_of(key)
            if write and not writers.is_writer(conn, account_id, session_id):
                raise not_writer()
            return session_id, account_id, kind
        return work

    # -- PUT ------------------------------------------------------------------------------------------------------------

    def room(account_id, key, declared, key_id):
        def work(conn):
            check_key_id(conn, account_id, key_id)
            if _row(conn, account_id, key) is not None:
                raise Failure(412, 'exists')
            check_quota(conn, account_id, declared, config)
        return work

    def finish_and_compare(upload, declared, sha):
        upload.finish()
        storage.checkpoint('streamed')
        if upload.size != declared:
            raise Failure(400, 'length-mismatch')
        if upload.hexdigest() != sha:
            raise Failure(400, 'digest-mismatch')
        storage.checkpoint('digest-checked')

    def remove_unless_named(location):
        """After a failed commit, once its transaction has ended: this PUT's renamed file goes unless a row names it.
        The name is this PUT's alone, so no other PUT can ever commit a row naming it, and the answer cannot change
        after this read. A row naming it means this PUT's own COMMIT landed although it reported a failure; the file
        then stays with its row. A file whose fate cannot be read stays for the startup sweep."""
        try:
            conn = db.connect(ctx.database, busy_timeout_ms=config.busy_timeout_ms)
            try:
                keep = storages.named(conn, location.name)
            finally:
                conn.close()
        except Exception as error:  # noqa: BLE001
            LOG.error('cleanup check failed: %s', type(error).__name__)
            return
        storage.checkpoint('cleanup-checked')
        if not keep:
            try:
                storage.unlink(location.path)
            except FileNotFoundError:
                pass

    def commit(session_id, account_id, key, kind, upload, key_id):
        """The final checks, the rename and the row, in one `BEGIN IMMEDIATE`, so neither the purge nor another PUT
        can run between them. The file is renamed to this PUT's own name, which no other PUT or version shares. If
        anything fails, from the checks to the COMMIT statement itself, the transaction ends first (rolled back by the
        context, or already by SQLite on its own) and only then is the renamed file removed (`remove_unless_named`)."""
        location = upload.location
        renamed = False
        try:
            try:
                with db.transaction(ctx.database, busy_timeout_ms=config.busy_timeout_ms) as conn:
                    now = ctx.now()
                    if not sessions.is_live(conn, session_id, account_id, now_ms=now):
                        raise signed_out()
                    if not writers.is_writer(conn, account_id, session_id):
                        raise not_writer()
                    check_key_id(conn, account_id, key_id)
                    if _row(conn, account_id, key) is not None:
                        raise Failure(412, 'exists')
                    check_quota(conn, account_id, upload.size, config)
                    ctx.capacity.check()
                    anchor = kind == 'db' and conn.execute(
                        'SELECT 1 FROM object WHERE account_id = ? AND is_anchor = 1 AND stored_at / ? = ?',
                        (account_id, DAY_MS, now // DAY_MS)).fetchone() is None
                    storage.rename(upload.temp, location.path)
                    renamed = True
                    storage.fsync_dir(location.dir)
                    storage.checkpoint('renamed')
                    conn.execute('INSERT INTO object(account_id, key, size, sha256, key_id, stored_at, is_anchor, file) '
                                 'VALUES (?, ?, ?, ?, ?, ?, ?, ?)',
                                 (account_id, key, upload.size, upload.hexdigest(), key_id, now, int(anchor),
                                  location.name))
                    registry.anchor(conn, account_id, key_id, now_ms=now)
                    storage.checkpoint('row-inserted')
                # Leaving the block ran COMMIT.
            except BaseException:
                if renamed:
                    remove_unless_named(location)
                raise
        except Failure:
            raise
        except Exception as error:  # noqa: BLE001
            if db.is_busy(error):
                raise Failure(503, 'busy') from None
            if db.is_full(error):
                raise Failure(507, 'disk-low') from None
            LOG.error('request failed: %s', type(error).__name__)
            raise Failure(500, 'server') from None
        storage.checkpoint('committed')
        return {'size': upload.size, 'sha256': upload.hexdigest()}

    @app.put(ROUTE)
    async def put_object(request: Request):
        key = request.path_params['key']
        header = sessions_header(request)
        receive = request.receive
        state = PutState()
        handed_over = False
        body_done = False
        idle = False
        try:
            try:
                session_id, account_id, kind = await run_in_threadpool(ctx.run, admit(header, key, write=True))
                if ctx.inflight.get(account_id, 0) >= config.puts_per_account:
                    raise slowed()
                ctx.inflight[account_id] = ctx.inflight.get(account_id, 0) + 1
                state.account = account_id
                declared, sha, key_id = put_headers(request)
                cap = config.cap_for(kind)
                if declared > cap:
                    raise Failure(413, 'too-large')
                if declared < config.min_object_bytes:
                    raise Failure(422, 'too-small')
                await run_in_threadpool(ctx.run, room(account_id, key, declared, key_id))

                def reserve():
                    state.reservation = ctx.capacity.reserve(*reservation_for(config, declared))
                await settled(state, reserve)

                def begin():
                    state.upload = storage.begin(storage.new_location(account_id))
                    state.reservation.inodes_taken()
                await settled(state, begin)
                reservation, upload = state.reservation, state.upload
                received = 0
                next_check = config.floor_recheck_bytes
                while True:
                    try:
                        async with asyncio.timeout(config.body_idle_seconds):
                            message = await receive()
                    except TimeoutError:
                        idle = True
                        raise Failure(408, 'too-slow') from None
                    if message['type'] == 'http.disconnect':
                        raise ClientGone()
                    chunk = message.get('body', b'')
                    more = message.get('more_body', False)
                    body_done = not more
                    received += len(chunk)
                    if received > declared or received > cap:
                        raise Failure(413, 'too-large')
                    if chunk:
                        await settled(state, functools.partial(upload.write, chunk))
                        reservation.written(len(chunk))
                    if received >= next_check:
                        next_check = received + config.floor_recheck_bytes
                        await settled(state, ctx.capacity.check)
                    if not more:
                        break
                await settled(state, functools.partial(finish_and_compare, upload, declared, sha))

                def store():
                    answer = commit(session_id, account_id, key, kind, upload, key_id)
                    state.upload = None  # Renamed into place and committed: nothing left to remove.
                    return answer
                return JSONResponse(await settled(state, store), status_code=201)
            except ClientGone:
                return Nothing()
            except Exception as error:  # noqa: BLE001 - every PUT refusal closes; only the class name is logged
                if isinstance(error, Failure):
                    failure = error
                elif db.is_full(error):
                    failure = Failure(507, 'disk-low')
                else:
                    LOG.error('request failed: %s', type(error).__name__)
                    failure = Failure(500, 'server')
                if not body_done and not idle:
                    await drain(receive, config.discard_seconds, config.discard_bytes)
                return refusal(failure, close=True)
        except asyncio.CancelledError:
            # Ends now. A worker may still be running; the supervisor waits for it and releases what it acquired.
            ctx.supervisor.adopt(finish(ctx, state))
            handed_over = True
            raise
        finally:
            if not handed_over:
                try:
                    await finish(ctx, state)
                except asyncio.CancelledError:
                    ctx.supervisor.adopt(finish(ctx, state))
                    raise

    # -- HEAD and GET ---------------------------------------------------------------------------------------------------

    def found(header, key, *, open_file):
        """The row, and its file checked inside the transaction (so a purge cannot unlink it between the lookup and
        the check). GET also opens the file there. A row whose file is missing or the wrong size is a 500 for HEAD
        and GET alike: HEAD is the phone's verification rule (addendum 4.2), so it must never vouch for a file that is
        not there, as after a database restored without its files."""
        def work(conn):
            _session_id, account_id = ctx.authenticate(conn, header)
            kind_of(key)
            row = _row(conn, account_id, key)
            if row is None:
                raise not_found()
            size, sha = row[5], row[6]
            path = storage.location_of(account_id, row[7]).path
            if not open_file:
                if os.stat(path).st_size != size:
                    raise RuntimeError('object file size differs from its row')
                return size, sha, None
            file = storage.open_read(path)
            try:
                if os.fstat(file.fileno()).st_size != size:
                    raise RuntimeError('object file size differs from its row')
            except BaseException:
                file.close()
                raise
            return size, sha, file
        return work

    def object_headers(size, sha):
        return {'content-length': str(size), 'content-type': 'application/octet-stream', 'x-recap-sha256': sha}

    @app.api_route(ROUTE, methods=['HEAD'])
    async def head_object(request: Request):
        key = request.path_params['key']
        try:
            size, sha, _ = await run_in_threadpool(ctx.run, found(sessions_header(request), key, open_file=False))
        except Failure as failure:
            return refusal(failure, head=True)
        return Response(content=b'', status_code=200, headers=object_headers(size, sha))

    @app.get(ROUTE)
    async def get_object(request: Request):
        key = request.path_params['key']
        try:
            size, sha, file = await run_in_threadpool(ctx.run, found(sessions_header(request), key, open_file=True))
        except Failure as failure:
            return refusal(failure)

        async def pieces():
            try:
                while True:
                    piece = await run_in_threadpool(file.read, PIECE)
                    if not piece:
                        return
                    yield piece
            finally:
                file.close()
        return StreamingResponse(pieces(), status_code=200, headers=object_headers(size, sha))

    # -- DELETE ---------------------------------------------------------------------------------------------------------

    @app.delete(ROUTE)
    async def delete_object(request: Request):
        """Auth · shape (422) · writer (409 not-writer, before any lookup, so a non-writer learns nothing about which
        keys exist, R128) · this account's row (404) · the lock (409 locked) · 204. The row goes and a purge row is
        written in one transaction; the file is unlinked after commit."""
        key = request.path_params['key']
        header = sessions_header(request)

        def work(conn):
            _session_id, account_id, _kind = admit(header, key, write=True)(conn)
            row = _row(conn, account_id, key)
            if row is None:
                raise not_found()
            now = ctx.now()
            if not deletable(conn, row[:5], now, config):
                raise Failure(409, 'locked')
            conn.execute('DELETE FROM object WHERE id = ?', (row[0],))
            return storages.queue_purge(conn, account_id, row[7], now)

        def after(purge_id):
            storage.checkpoint('delete-committed')
            try:
                with db.transaction(ctx.database, busy_timeout_ms=config.busy_timeout_ms) as conn:
                    storages.purge_one(conn, storage, purge_id)
            except Exception as error:  # noqa: BLE001 - startup runs the purge again
                LOG.error('purge failed: %s', type(error).__name__)

        try:
            purge_id = await run_in_threadpool(ctx.run, work)
        except Failure as failure:
            return refusal(failure)
        await run_in_threadpool(after, purge_id)
        return Response(status_code=204)

    # -- LIST -----------------------------------------------------------------------------------------------------------

    @app.get('/v1/objects')
    async def list_objects(request: Request):
        header = sessions_header(request)

        def work(conn):
            _session_id, account_id = ctx.authenticate(conn, header)
            prefix, after, count, order = parse_list(request)
            return list_rows(conn, account_id, prefix, after, count, order)
        try:
            return await run_in_threadpool(ctx.run, work)
        except Failure as failure:
            return refusal(failure)


def sessions_header(request):
    """The one Authorization header, or None. Two of them is not a session: the raw list is read, not one value."""
    values = request.headers.getlist('authorization')
    return values[0] if len(values) == 1 else None
