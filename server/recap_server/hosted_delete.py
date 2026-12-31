"""Erase hosted enrollment data without deleting the ordinary account or its sessions."""
from fastapi import Request
from fastapi.responses import JSONResponse
from starlette.concurrency import run_in_threadpool

from . import db, mirror_audio_bucket, registry, sessions, tokens
from .config import DAY_MS
from .errors import Failure, invalid, not_found
from .objects import sessions_header
from .storage import run_purges

RECEIPT_MS = 7 * DAY_MS
NO_STORE = {'Cache-Control': 'no-store'}


def storage_account(conn, account, *, now_ms):
    """Under the write lock, resolve a hosted-only key and media scope; never write under the sign-in account."""
    row = conn.execute('SELECT storage_account_id FROM hosted_enrollment WHERE account_id=?', (account,)).fetchone()
    if row is None:
        raise not_found()
    if row[0] is not None:
        return row[0]
    from . import accounts

    scope = accounts.new_account_row(conn, now_ms=now_ms)
    conn.execute('UPDATE hosted_enrollment SET storage_account_id=? WHERE account_id=?', (scope, account))
    return scope


def processing_scope(conn, account):
    """The hosted processing scope already assigned to this sign-in account, else itself (read-only)."""
    row = conn.execute('SELECT storage_account_id FROM hosted_enrollment WHERE account_id=?', (account,)).fetchone()
    return row[0] if row is not None and row[0] is not None else account


def processing_account(conn, account, *, now_ms):
    """Where this account's /v1/processing data lives: its isolated hosted scope while enrolled, else itself."""
    if conn.execute('SELECT 1 FROM hosted_enrollment WHERE account_id=?', (account,)).fetchone() is None:
        return account
    scope = storage_account(conn, account, now_ms=now_ms)
    if conn.execute('SELECT 1 FROM processing_job_event WHERE account_id=? LIMIT 1', (scope,)).fetchone() is None:
        conn.execute('INSERT INTO processing_job_event(account_id,seq,job_id,state,at) '
                     'SELECT ?,seq,job_id,state,at FROM processing_job_event WHERE account_id=?',
                     (scope, account))
        conn.execute('INSERT OR IGNORE INTO processing_forget(account_id,forget_id,segment_uid,start_ms,end_ms,whole,'
                     'state,received_at,done_at) SELECT ?,forget_id,segment_uid,start_ms,end_ms,whole,state,'
                     'received_at,done_at FROM processing_forget WHERE account_id=?', (scope, account))
        conn.execute('INSERT OR IGNORE INTO processing_settings(account_id,mode,library_id,updated_at) '
                     'SELECT ?,mode,library_id,updated_at FROM processing_settings WHERE account_id=?',
                     (scope, account))
    return scope


def in_progress(conn, account):
    return conn.execute('SELECT 1 FROM hosted_deletion_active WHERE account_id=?', (account,)).fetchone() is not None


def _read(conn, secret, now_ms):
    if not tokens.well_formed(secret):
        raise not_found()
    row = conn.execute('SELECT finished_at FROM hosted_deletion_receipt WHERE receipt_hash=? '
                       'AND (finished_at IS NULL OR finished_at>?)',
                       (tokens.hash_token(secret), now_ms - RECEIPT_MS)).fetchone()
    if row is None:
        raise not_found()
    finished = row[0]
    return {'state': 'deleting' if finished is None else 'deleted', 'finished_at_ms': finished}


def _accept(conn, session, account, receipt, *, now_ms):
    from . import deletion, hosted_ask, hosted_jobs

    digest = tokens.hash_token(receipt)
    active = conn.execute('SELECT receipt_hash FROM hosted_deletion_active WHERE account_id=?', (account,)).fetchone()
    if active is not None and active[0] != digest:
        raise Failure(409, 'deletion-in-progress')
    prior = conn.execute('SELECT 1 FROM hosted_deletion_receipt WHERE receipt_hash=?', (digest,)).fetchone()
    if prior is not None:
        return _read(conn, receipt, now_ms), False, None
    sessions.require_fresh_proof(conn, session, now_ms=now_ms)
    row = conn.execute('SELECT storage_account_id FROM hosted_enrollment WHERE account_id=?', (account,)).fetchone()
    if row is None:
        raise not_found()
    scope = row[0]
    conn.execute('INSERT INTO hosted_deletion_receipt(receipt_hash,storage_account_id) VALUES (?,?)', (digest, scope))
    conn.execute('INSERT INTO hosted_deletion_active(account_id,receipt_hash) VALUES (?,?)', (account, digest))
    if scope is not None:
        high = conn.execute('SELECT coalesce(max(seq),0) FROM processing_job_event WHERE account_id=?',
                            (scope,)).fetchone()[0]
        own = conn.execute('SELECT coalesce(max(seq),0) FROM processing_job_event WHERE account_id=?',
                           (account,)).fetchone()[0]
        if high > own:
            conn.execute('INSERT INTO processing_job_event(account_id,seq,job_id,state,at) VALUES (?,?,?,?,?)',
                         (account, high, '', 'boundary', now_ms))
    hosted_jobs.release_unsent(conn, account)
    hosted_ask.release_unsent(conn, account)
    if scope is not None:
        # The scope has its own keys, objects and jobs, and no Apple identity. Never purge the sign-in account here.
        deletion._delete(conn, scope, now_ms, record=False)
    conn.execute('DELETE FROM hosted_enrollment WHERE account_id=?', (account,))
    conn.execute('UPDATE session SET proved_at=NULL WHERE id=?', (session,))
    return {'state': 'deleting', 'finished_at_ms': None}, True, scope


def finish_purged(conn, config, store, now_ms):
    """The scope is gone only when the shared local and remote purge queues are empty for it."""
    from . import deletion

    pending = conn.execute('SELECT receipt_hash,storage_account_id FROM hosted_deletion_receipt '
                           'WHERE finished_at IS NULL').fetchall()
    for digest, scope in pending:
        if scope is not None:
            prefix = mirror_audio_bucket.PREFIX + scope + '/'
            waiting = conn.execute(
                'SELECT EXISTS(SELECT 1 FROM account WHERE id=?) '
                'OR EXISTS(SELECT 1 FROM file_purge WHERE account_id=?) '
                'OR EXISTS(SELECT 1 FROM processing_purge WHERE account_id=?) '
                'OR EXISTS(SELECT 1 FROM mirror_audio_purge WHERE substr(object,1,?)=?)',
                (scope, scope, scope, len(prefix), prefix),
            ).fetchone()[0]
            if waiting:
                continue
            deletion._purge_account_dirs(conn, config, store, scope)
        conn.execute('UPDATE hosted_deletion_receipt SET finished_at=?, storage_account_id=NULL WHERE receipt_hash=?',
                     (now_ms, digest))
        conn.execute('DELETE FROM hosted_deletion_active WHERE receipt_hash=?', (digest,))
    conn.execute('DELETE FROM hosted_deletion_receipt WHERE finished_at<=?', (now_ms - RECEIPT_MS,))


def _purge_local(config, store, scope, now_ms):
    from . import deletion

    if scope is not None:
        with db.transaction(config.database_path, busy_timeout_ms=config.busy_timeout_ms) as conn:
            file_ids = [row[0] for row in conn.execute('SELECT id FROM file_purge WHERE account_id=?', (scope,))]
        run_purges(config.database_path, store, file_ids, busy_timeout_ms=config.busy_timeout_ms)
        deletion.purge_local_processing(config, scope, now_ms=now_ms)
    with db.transaction(config.database_path, busy_timeout_ms=config.busy_timeout_ms) as conn:
        finish_purged(conn, config, store, now_ms)


def register(app, ctx):
    @app.put('/v1/hosted/deletion')
    async def remove(request: Request):
        raw = await request.body()

        def work(conn):
            session, account = ctx.authenticate(conn, sessions_header(request))
            payload = registry.body(raw)
            if set(payload) != {'receipt'} or not tokens.well_formed(payload['receipt']):
                raise invalid('receipt')
            return _accept(conn, session, account, payload['receipt'], now_ms=ctx.now())
        result, started, scope = await run_in_threadpool(ctx.run, work)
        if started:
            ctx.supervisor.adopt(run_in_threadpool(_purge_local, ctx.config, ctx.storage, scope, ctx.now()))
        return JSONResponse(result, status_code=202 if result['state'] == 'deleting' else 200, headers=NO_STORE)

    @app.get('/v1/hosted/deletion')
    async def status(request: Request):
        receipt = sessions.bearer(sessions_header(request))
        result = await run_in_threadpool(ctx.run, lambda conn: _read(conn, receipt, ctx.now()))
        return JSONResponse(result, headers=NO_STORE)
