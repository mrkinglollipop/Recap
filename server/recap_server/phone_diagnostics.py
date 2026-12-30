"""Send diagnostics: Claude asks through the connector, the owner's own iPhone uploads a copy of its database.

The copy is the same one Settings › Privacy & Data › Share a Copy of My Data makes (voice data stripped on the phone).
Nothing happens unless the phone's "Let Claude Request Diagnostics" switch is on, and the phone says so here itself
(`PUT /v1/diagnostics/consent`), so a request for an account whose phone never turned it on is refused at once and
nothing is queued. Every route and tool is bound to the authenticated account: one account can never request, upload
or read another's.

The phone sends raw 512 KiB slices, each DEFLATE-compressed on its own (Apple's `.zlib` is raw DEFLATE). Each slice is
decompressed with a hard output bound, sealed with the account's mirror cipher and stored as one file. A finished
copy is checked against the SHA-256 the phone declared. It is readable through `query_diagnostics` for RETENTION_MS,
then the maintenance pass deletes it. Only the newest finished copy is kept. A query opens the copy in a private file
that exists only while that query runs.
"""
import base64
import hashlib
import logging
import os
import re
import shutil
import sqlite3
import threading
import time
import uuid
import zlib
from pathlib import Path

from cryptography.fernet import InvalidToken
from fastapi import Request
from fastapi.responses import Response
from starlette.concurrency import run_in_threadpool

from . import mirror, registry, writers
from .errors import Failure, conflict, invalid, not_found, not_writer
from .objects import sessions_header

LOG = logging.getLogger(__name__)

HOUR_MS = 60 * 60 * 1000
# 512 KiB slices keep every compressed part under the 1 MB cap Caddy puts on /v1/* (a 4 MiB slice of a dense database
# compresses to more than that, so Caddy refused it with 413 and the phone's silent retry never got past part one).
CHUNK_BYTES = 512 * 1024
STALL_MS = 10 * 60 * 1000  # A waiting request with no progress for this long is replaced by a new ask.
MAX_BYTES = 512 * 1024 * 1024
# A compressed slice of incompressible data is slightly larger than the slice.
CHUNK_BODY_BYTES = CHUNK_BYTES + 64 * 1024
RETENTION_MS = 72 * HOUR_MS
REQUEST_MS = 72 * HOUR_MS
SQL_ROW_LIMIT = 1000
SQL_SECONDS = 10
SQL_RESULT_BYTES = 8 * 1024 * 1024
SQLITE_HEADER = b'SQLite format 3\x00'
CHUNK_ROUTE = re.compile(r'/v1/diagnostics/requests/[0-9]{1,19}/chunks/[0-9]{1,6}')

WAITING = ('Requested. iOS decides when Recap wakes, so the upload may start in a few minutes or wait until Recap is '
           'next opened. Check with diagnostics_status.')
OFF = ('Diagnostics are off on this account\'s iPhone. Nothing was requested. The owner can turn on Settings › '
       'Privacy & Data › Let Claude Request Diagnostics.')
NEVER = ('This account\'s iPhone has not turned on diagnostics (or runs a Recap build without it). Nothing was '
         'requested. The owner can turn on Settings › Privacy & Data › Let Claude Request Diagnostics.')

WORK = 'work'  # Query copies, kept apart from request folders so the sweep never removes a running query's file.
_query_slot = threading.Semaphore(1)  # One decrypted copy on disk at a time.


def root(config):
    return Path(config.data_dir) / 'diagnostics'


def request_dir(config, request_id):
    return root(config) / str(int(request_id))


def _private(path):
    path.mkdir(mode=0o700, parents=True, exist_ok=True)
    os.chmod(path, 0o700)
    return path


def _remove(config, request_id):
    shutil.rmtree(request_dir(config, request_id), ignore_errors=True)


def _iso(milliseconds):
    if milliseconds is None:
        return None
    return time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime(milliseconds / 1000))


def _row(conn, account_id, request_id):
    row = conn.execute('SELECT id,state,reason,created_at,bytes,sha256,chunks,next_index,started_at,ready_at,'
                       'expires_at FROM diagnostic_request WHERE account_id=? AND id=?',
                       (account_id, request_id)).fetchone()
    if row is None:
        return None
    keys = ('id', 'state', 'reason', 'created_at', 'bytes', 'sha256', 'chunks', 'next_index', 'started_at',
            'ready_at', 'expires_at')
    return dict(zip(keys, row))


def _last_activity(config, row):
    """When this request last moved: its newest stored part, else when it started or was asked for (ms)."""
    latest = row['started_at'] or row['created_at']
    try:
        for entry in request_dir(config, row['id']).iterdir():
            latest = max(latest, int(entry.stat().st_mtime * 1000))
    except OSError:
        pass
    return latest


def consent(conn, account_id):
    row = conn.execute('SELECT enabled, updated_at FROM diagnostic_consent WHERE account_id=?',
                       (account_id,)).fetchone()
    return None if row is None else {'enabled': bool(row[0]), 'updated_at': row[1]}


def expire(conn, config, now_ms, account_id=None):
    """Mark overdue requests and copies expired; returns the request IDs whose files must go."""
    where, args = ("state IN ('pending','uploading','ready') AND expires_at<=?", [now_ms])
    if account_id is not None:
        where, args = where + ' AND account_id=?', args + [account_id]
    ids = [r[0] for r in conn.execute(f'SELECT id FROM diagnostic_request WHERE {where}', args)]
    for request_id in ids:
        conn.execute("UPDATE diagnostic_request SET state='expired', reason='Deleted after its fixed time' "
                     "WHERE id=?", (request_id,))
    # Finished, declined and expired rows are kept for a while as a record (no data), then dropped.
    conn.execute("DELETE FROM diagnostic_request WHERE state IN ('declined','expired') AND created_at<?",
                 (now_ms - 30 * 24 * HOUR_MS,))
    return ids


def sweep(config, now_ms):
    """Maintenance: expire overdue copies, then delete every folder that no live request owns (an expired copy, a
    deleted account's copy, a crash's leftover, a query's decrypted file)."""
    from . import db
    base = root(config)
    conn = db.connect(config.database_path)
    try:
        conn.execute('BEGIN IMMEDIATE')
        expire(conn, config, now_ms)
        live = {str(r[0]) for r in conn.execute(
            "SELECT id FROM diagnostic_request WHERE state IN ('pending','uploading','ready')")}
        conn.execute('COMMIT')
    finally:
        conn.close()
    if not base.is_dir():
        return
    for entry in base.iterdir():
        if entry.name == WORK:
            continue
        if entry.name not in live:
            shutil.rmtree(entry, ignore_errors=True) if entry.is_dir() else entry.unlink(missing_ok=True)
    # A query's decrypted file lives only while its query runs (10 seconds at most); anything older is a crash's
    # leftover. A running query's folder is never touched.
    work = base / WORK
    if work.is_dir():
        for entry in work.iterdir():
            try:
                stale = time.time() - entry.stat().st_mtime > 10 * 60
            except OSError:
                continue
            if stale:
                shutil.rmtree(entry, ignore_errors=True)


def status(conn, config, account_id, now_ms):
    expire(conn, config, now_ms, account_id)
    agreed = consent(conn, account_id)
    latest = conn.execute('SELECT id FROM diagnostic_request WHERE account_id=? ORDER BY id DESC LIMIT 1',
                          (account_id,)).fetchone()
    ready = conn.execute("SELECT id FROM diagnostic_request WHERE account_id=? AND state='ready' "
                         'ORDER BY id DESC LIMIT 1', (account_id,)).fetchone()
    return {'switch': None if agreed is None else ('on' if agreed['enabled'] else 'off'),
            'latest': _describe(_row(conn, account_id, latest[0])) if latest else None,
            'ready': _describe(_row(conn, account_id, ready[0])) if ready else None}


def _describe(row):
    if row is None:
        return None
    described = {'id': row['id'], 'state': row['state'], 'requested_at': _iso(row['created_at'])}
    if row['state'] == 'uploading':
        described['progress'] = f"{row['next_index']} of {row['chunks']} parts received"
        described['upload_started_at'] = _iso(row['started_at'])
    if row['state'] == 'ready':
        described.update(ready_at=_iso(row['ready_at']), deleted_after=_iso(row['expires_at']),
                         size_bytes=row['bytes'])
    if row['state'] in ('pending', 'uploading'):
        described['gives_up_at'] = _iso(row['expires_at'])
    if row['reason']:
        described['reason'] = row['reason']
    return described


def request(conn, config, account_id, now_ms):
    """Queue one request, or return the one already waiting. Returns (described, created)."""
    expire(conn, config, now_ms, account_id)
    agreed = consent(conn, account_id)
    if agreed is None or not agreed['enabled']:
        return {'state': 'off', 'message': NEVER if agreed is None else OFF}, False
    waiting = conn.execute("SELECT id FROM diagnostic_request WHERE account_id=? AND state IN ('pending','uploading') "
                           'ORDER BY id DESC LIMIT 1', (account_id,)).fetchone()
    if waiting is not None:
        row = _row(conn, account_id, waiting[0])
        if now_ms - _last_activity(config, row) < STALL_MS:
            return {**_describe(row), 'message': WAITING}, False
        # No part has arrived for a while: stuck, so a new ask supersedes it (its parts are removed by the next sweep).
        conn.execute("UPDATE diagnostic_request SET state='expired', reason='Replaced by a newer request after it "
                     "stopped making progress' WHERE id=?", (row['id'],))
        _remove(config, row['id'])
    cursor = conn.execute("INSERT INTO diagnostic_request(account_id,state,created_at,next_index,expires_at) "
                          "VALUES(?,'pending',?,0,?)", (account_id, now_ms, now_ms + REQUEST_MS))
    return {**_describe(_row(conn, account_id, cursor.lastrowid)), 'message': WAITING}, True


def _decrypted_copy(config, cipher, row, target=None):
    """The copy's SHA-256, writing the plain copy to `target` when one is given."""
    digest = hashlib.sha256()
    out = open(target, 'wb') if target is not None else None
    try:
        for index in range(row['chunks']):
            raw = zlib.decompress(cipher.decrypt((request_dir(config, row['id']) / f'{index:06d}').read_bytes()), -15)
            digest.update(raw)
            if out is not None:
                out.write(raw)
    finally:
        if out is not None:
            out.close()
    return digest.hexdigest()


def query(config, cipher, row, sql, capacity=None):
    """One read-only SELECT/WITH over the finished copy: at most 1000 rows, 8 MiB of values, 10 seconds."""
    if not isinstance(sql, str) or not sql.strip():
        raise ValueError('Expected a SELECT query')
    if not _query_slot.acquire(timeout=SQL_SECONDS):
        raise ValueError('Another diagnostics query is running; try again')
    work = root(config) / WORK / uuid.uuid4().hex
    reservation = None
    try:
        if capacity is not None:  # The decrypted copy is the whole database: hold its space like an upload does.
            try:
                reservation = capacity.reserve(row['bytes'], 1)
            except Failure:
                raise ValueError('The server is low on disk space; try again later') from None
        path = _private(work) / 'copy.sqlite'
        try:
            _decrypted_copy(config, cipher, row, path)
        except (OSError, zlib.error, InvalidToken):
            raise ValueError('The diagnostics copy could not be opened; request a new one') from None
        deadline = time.monotonic() + SQL_SECONDS
        allowed = {sqlite3.SQLITE_SELECT, sqlite3.SQLITE_READ, sqlite3.SQLITE_FUNCTION, sqlite3.SQLITE_RECURSIVE}

        def authorize(action, arg1, arg2, database, source):
            if action not in allowed or (action == sqlite3.SQLITE_FUNCTION and (arg2 or '').lower() == 'load_extension'):
                return sqlite3.SQLITE_DENY
            return sqlite3.SQLITE_OK
        conn = sqlite3.connect(f'file:{path}?mode=ro&immutable=1', uri=True, isolation_level=None)
        try:
            conn.execute('PRAGMA temp_store=FILE')
            conn.setlimit(sqlite3.SQLITE_LIMIT_SQL_LENGTH, 64 * 1024)
            conn.setlimit(sqlite3.SQLITE_LIMIT_LENGTH, SQL_RESULT_BYTES)
            conn.set_authorizer(authorize)
            conn.set_progress_handler(lambda: int(time.monotonic() >= deadline), 1000)
            try:
                cursor = conn.execute(sql)
                if cursor.description is None:
                    raise ValueError('Expected a SELECT query')
                rows, size, truncated = [], 0, False
                while (found := cursor.fetchone()) is not None:
                    size += sum(len(v) if isinstance(v, (str, bytes)) else 8 for v in found)
                    if len(rows) == SQL_ROW_LIMIT or size > SQL_RESULT_BYTES:
                        truncated = True
                        break
                    rows.append([{'base64': base64.b64encode(v).decode()} if isinstance(v, bytes) else v
                                 for v in found])
                return {'columns': [c[0] for c in cursor.description], 'rows': rows, 'truncated': truncated}
            except sqlite3.Error:
                raise ValueError('SQL query refused, invalid, or exceeded its limits') from None
        finally:
            conn.close()
    finally:
        shutil.rmtree(work, ignore_errors=True)
        if reservation is not None:
            reservation.release()
        _query_slot.release()


def register(app, ctx):
    config = ctx.config

    def writer(conn, header):
        session_id, account_id = ctx.authenticate(conn, header)
        if not writers.is_writer(conn, account_id, session_id):
            raise not_writer()
        return account_id

    def request_id(request):
        value = request.path_params['id']
        if not re.fullmatch(r'[0-9]{1,19}', value) or not 0 < int(value) <= 2**63 - 1:
            raise invalid('id')
        return int(value)

    def live(conn, account_id, ident, *states):
        row = _row(conn, account_id, ident)
        if row is None:
            raise not_found()
        if row['state'] not in states:
            raise Failure(410, 'gone', message=row['state'])
        return row

    @app.put('/v1/diagnostics/consent', status_code=204)
    async def put_consent(request: Request):
        header, raw = sessions_header(request), await request.body()

        def work(conn):
            account_id = writer(conn, header)
            body = registry.body(raw)
            registry.exact_fields(body, ('enabled',))
            if type(body['enabled']) is not bool:
                raise invalid('enabled')
            now = ctx.now()
            conn.execute('INSERT INTO diagnostic_consent(account_id,enabled,updated_at) VALUES(?,?,?) '
                         'ON CONFLICT(account_id) DO UPDATE SET enabled=excluded.enabled, updated_at=excluded.updated_at',
                         (account_id, int(body['enabled']), now))
            gone = []
            if not body['enabled']:
                # Turning the switch off withdraws everything: waiting requests and any finished copy.
                for (ident,) in conn.execute("SELECT id FROM diagnostic_request WHERE account_id=? "
                                             "AND state IN ('pending','uploading','ready')", (account_id,)).fetchall():
                    conn.execute("UPDATE diagnostic_request SET state='declined', reason='Turned off on the iPhone' "
                                 'WHERE id=?', (ident,))
                    gone.append(ident)
            return gone
        for ident in await run_in_threadpool(ctx.run, work):
            _remove(config, ident)
        return Response(status_code=204)

    @app.get('/v1/diagnostics/request')
    async def pending(request: Request):
        header = sessions_header(request)

        def work(conn):
            account_id = writer(conn, header)
            gone = expire(conn, config, ctx.now(), account_id)
            row = conn.execute("SELECT id FROM diagnostic_request WHERE account_id=? AND state IN ('pending','uploading') "
                               'ORDER BY id DESC LIMIT 1', (account_id,)).fetchone()
            found = _row(conn, account_id, row[0]) if row else None
            return gone, None if found is None else {
                'id': found['id'], 'state': found['state'], 'created_at': found['created_at'],
                'bytes': found['bytes'], 'sha256': found['sha256'], 'next_index': found['next_index'],
                'chunk_bytes': CHUNK_BYTES, 'max_bytes': MAX_BYTES}
        gone, found = await run_in_threadpool(ctx.run, work)
        for ident in gone:
            _remove(config, ident)
        return {'request': found}

    @app.post('/v1/diagnostics/requests/{id}/start')
    async def start(request: Request):
        header, raw = sessions_header(request), await request.body()

        def work(conn):
            account_id = writer(conn, header)
            ident = request_id(request)
            body = registry.body(raw)
            registry.exact_fields(body, ('bytes', 'sha256'))
            size, sha = body['bytes'], body['sha256']
            if type(size) is not int or not len(SQLITE_HEADER) <= size:
                raise invalid('bytes')
            if size > MAX_BYTES:
                raise Failure(413, 'too-large')
            if not isinstance(sha, str) or not re.fullmatch(r'[0-9a-f]{64}', sha):
                raise invalid('sha256')
            row = live(conn, account_id, ident, 'pending', 'uploading')
            if (row['state'] == 'uploading' and row['bytes'] == size and row['sha256'] == sha
                    and row['chunks'] == -(-size // CHUNK_BYTES)):
                return False, row['next_index']
            # A new copy (or the first): earlier parts no longer belong to it.
            conn.execute("UPDATE diagnostic_request SET state='uploading', bytes=?, sha256=?, chunks=?, next_index=0, "
                         'started_at=? WHERE id=?', (size, sha, -(-size // CHUNK_BYTES), ctx.now(), ident))
            return True, 0
        reset, next_index = await run_in_threadpool(ctx.run, work)
        if reset:
            ident = int(request.path_params['id'])
            _remove(config, ident)
        return {'next_index': next_index, 'chunk_bytes': CHUNK_BYTES}

    @app.put('/v1/diagnostics/requests/{id}/chunks/{index}')
    async def put_chunk(request: Request):
        header, body = sessions_header(request), await request.body()

        def admit(conn):
            account_id = writer(conn, header)
            ident = request_id(request)
            if not re.fullmatch(r'[0-9]{1,6}', request.path_params['index']):
                raise invalid('index')
            index = int(request.path_params['index'])
            row = live(conn, account_id, ident, 'uploading')
            if index >= row['chunks']:
                raise invalid('index')
            if index < row['next_index']:
                return row, index, None  # A retried part that is already stored.
            if index > row['next_index']:
                raise conflict()
            return row, index, mirror.account_cipher(conn, config, account_id, create=True)
        row, index, cipher = await run_in_threadpool(ctx.run, admit)
        if cipher is None:
            return {'next_index': row['next_index'], 'state': 'uploading'}
        expected = min(CHUNK_BYTES, row['bytes'] - index * CHUNK_BYTES)

        def seal():
            decompressor = zlib.decompressobj(-15)
            try:
                raw = decompressor.decompress(body, expected + 1)
            except zlib.error:
                raise invalid('body') from None
            if len(raw) != expected or decompressor.unconsumed_tail or not decompressor.eof:
                raise invalid('body')
            if index == 0 and not raw.startswith(SQLITE_HEADER):
                raise invalid('body')
            sealed = cipher.encrypt(body)  # Stored as sent: compressed, then sealed.
            folder = _private(request_dir(config, row['id']))
            reservation = ctx.capacity.reserve(len(sealed), 1)
            try:
                temporary = folder / f'.{index:06d}.{uuid.uuid4().hex}'
                temporary.write_bytes(sealed)
                os.replace(temporary, folder / f'{index:06d}')
            finally:
                reservation.release()
        await run_in_threadpool(seal)
        finished = index + 1 == row['chunks']

        def verify():
            # The whole copy must be the file the phone described before anyone can read it.
            try:
                return _decrypted_copy(config, cipher, row)
            except (OSError, zlib.error, InvalidToken):
                return None
        digest = await run_in_threadpool(verify) if finished else None

        def commit(conn):
            account_id = writer(conn, header)
            current = live(conn, account_id, row['id'], 'uploading')
            if current['sha256'] != row['sha256'] or current['next_index'] != index:
                return current['next_index'], 'uploading', []
            if not finished:
                conn.execute('UPDATE diagnostic_request SET next_index=? WHERE id=?', (index + 1, row['id']))
                return index + 1, 'uploading', []
            if digest != row['sha256']:
                conn.execute("UPDATE diagnostic_request SET next_index=0 WHERE id=?", (row['id'],))
                return 0, 'uploading', [row['id']]
            now = ctx.now()
            conn.execute("UPDATE diagnostic_request SET state='ready', next_index=?, ready_at=?, expires_at=? "
                         'WHERE id=?', (row['chunks'], now, now + RETENTION_MS, row['id']))
            older = [r[0] for r in conn.execute("SELECT id FROM diagnostic_request WHERE account_id=? AND state='ready' "
                                                'AND id<?', (account_id, row['id']))]
            for ident in older:
                conn.execute("UPDATE diagnostic_request SET state='expired', reason='Replaced by a newer copy' "
                             'WHERE id=?', (ident,))
            return row['chunks'], 'ready', older
        next_index, state, gone = await run_in_threadpool(ctx.run, commit)
        for ident in gone:
            _remove(config, ident)
        if state == 'uploading' and finished and next_index == 0:
            raise Failure(422, 'invalid', ['sha256'])
        return {'next_index': next_index, 'state': state}

    @app.post('/v1/diagnostics/requests/{id}/decline')
    async def decline(request: Request):
        header, raw = sessions_header(request), await request.body()

        def work(conn):
            account_id = writer(conn, header)
            ident = request_id(request)
            body = registry.body(raw)
            registry.exact_fields(body, ('reason',))
            reason = body['reason']
            if not isinstance(reason, str) or not reason.strip() or len(reason) > 500:
                raise invalid('reason')
            row = _row(conn, account_id, ident)
            if row is None:
                raise not_found()
            if row['state'] in ('pending', 'uploading'):
                conn.execute("UPDATE diagnostic_request SET state='declined', reason=? WHERE id=?", (reason, ident))
            return ident
        _remove(config, await run_in_threadpool(ctx.run, work))
        return {'state': 'declined'}


def register_mcp(server, ctx, annotations):
    from mcp.server.mcpserver.exceptions import ToolError
    from mcp.types import ToolAnnotations
    from typing import Any
    from . import push
    from .mcp_endpoint import _account
    asking = ToolAnnotations(readOnlyHint=False, destructiveHint=False, idempotentHint=True, openWorldHint=False)

    @server.tool(annotations=asking)
    async def request_diagnostics() -> dict[str, Any]:
        """Ask your iPhone to send Claude a diagnostics copy of Recap's on-phone database, to debug a problem.

        The copy matches Settings › Privacy & Data › Share a Copy of My Data: transcripts, recaps, people, settings,
        queues and processing state, without audio or voice data. It goes only to your own Recap server and only
        this account can read it, with query_diagnostics. Works only while the phone's "Let Claude Request
        Diagnostics" switch is on; otherwise nothing is queued and the reply says so. iOS decides when Recap wakes,
        so the upload can take minutes or wait until Recap is next opened: call diagnostics_status later rather than
        repeating the request. A request already waiting is returned instead of a new one. The copy is deleted 72
        hours after it arrives; only the newest is kept.
        """
        account_id = _account()
        described, created = await run_in_threadpool(
            ctx.run, lambda conn: request(conn, ctx.config, account_id, ctx.now()))
        if created:
            ctx.supervisor.adopt(push.notify(ctx, account_id))
        return described

    @server.tool(annotations=annotations)
    async def diagnostics_status() -> dict[str, Any]:
        """Show this account's diagnostics switch (on, off, or null if the phone never set it), the latest request
        (pending, uploading with progress, ready, declined with the phone's reason, or expired) and the newest copy
        that query_diagnostics can read, with when it arrived and when it will be deleted. Times are UTC."""
        account_id = _account()
        return await run_in_threadpool(ctx.run, lambda conn: status(conn, ctx.config, account_id, ctx.now()))

    @server.tool(annotations=annotations)
    async def query_diagnostics(sql: str) -> dict[str, Any]:
        """Run one read-only SQLite SELECT/WITH over the newest diagnostics copy from your iPhone (its whole Recap
        database). Start with SELECT name, sql FROM sqlite_master to see the tables. Dates are usually Unix
        milliseconds. Returns columns and row arrays, truncated at 1000 rows or 8 MiB, with a 10-second limit; BLOB
        cells become {"base64": ...}. Only this authenticated account's copy is visible. Fails if no copy is ready."""
        account_id = _account()

        def find(conn):
            expire(conn, ctx.config, ctx.now(), account_id)
            ready = conn.execute("SELECT id FROM diagnostic_request WHERE account_id=? AND state='ready' "
                                 'ORDER BY id DESC LIMIT 1', (account_id,)).fetchone()
            if ready is None:
                return None, None
            return _row(conn, account_id, ready[0]), mirror.account_cipher(conn, ctx.config, account_id)
        row, cipher = await run_in_threadpool(ctx.run, find)
        if row is None:
            raise ToolError('No diagnostics copy is ready. Call request_diagnostics, then diagnostics_status.')
        try:
            return await run_in_threadpool(query, ctx.config, cipher, row, sql, ctx.capacity)
        except ValueError as error:
            raise ToolError(str(error)) from None
