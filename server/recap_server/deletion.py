"""Seven-day owner deletion, thirty-day no-method deletion and restore reconciliation (addendum 3.7).

Account rows and the file-purge queue change atomically. Unlinking follows commit; the deletion log also retains
an account-directory cleanup intent, so rowless files and quarantine copies are removed after a restart.
SV5 exports deletion_log separately from the database backup and feeds it to reconcile before reopening.
"""
import logging
import shutil
import uuid
from pathlib import Path

from fastapi import Request
from fastapi.responses import Response
from starlette.concurrency import run_in_threadpool

from . import accounts, apple, apple_tokens, clock as clocks, db, events, sessions, storage
from .auth import sign_in_fields
from .config import DAY_MS
from .errors import apple_refused, apple_unavailable, invalid, proof_needed
from .objects import sessions_header
from .processing import keys as processing_keys
from .processing import relay as processing_relay
from .processing import store as processing_store
from .processing import tiering as processing_tiering

OWNER_DELAY = 7 * DAY_MS
NO_METHOD_DELAY = 30 * DAY_MS
LOG_KEEP = 8 * DAY_MS
LOG = logging.getLogger(__name__)


def state(conn, account_id):
    requested, no_method = conn.execute('SELECT deletion_requested_at, no_method_since FROM account WHERE id = ?',
                                       (account_id,)).fetchone()
    return {'requestedAt': requested, 'scheduledFor': requested + OWNER_DELAY if requested is not None else
            no_method + NO_METHOD_DELAY if no_method is not None else None,
            'reason': 'requested' if requested is not None else 'no-method' if no_method is not None else None}


def _delete_processing(conn, account_id, now):
    """Contract 6.3, in the deletion's transaction: queue the account's whole processing directory and every object
    it has in object storage for purge, then crypto-shred its data key. Objects are named one by one (1.4's client
    has no listing): each chunk row marked remote, each enrollment `moving` or `remote`, and every chunk of a segment in
    tier `moving` or `remote` (an upload may have reached the bucket before its row was marked). Objects whose rows went earlier were
    queued then. The account cascade removes every processing row; `cleanup` and the purge runner remove the files and
    objects after commit and retry hourly until done."""
    # The relay has its own queue, outside the account cascade. Remove it before erasure can be acknowledged.
    processing_relay.purge_tasks(conn, account_id)
    processing_store.queue_purge(conn, account_id, 'local', processing_store.WHOLE, now)
    remote = conn.execute(
        "SELECT c.file FROM processing_chunk c JOIN processing_segment s ON s.account_id = c.account_id "
        "AND s.segment_uid = c.segment_uid WHERE c.account_id = ? AND (c.location = 'remote' OR s.tier != 'hot' OR s.remote_at IS NOT NULL) "
        "UNION SELECT file FROM processing_chunk WHERE account_id = ? AND location = 'remote' "
        "UNION SELECT file FROM processing_enrollment WHERE account_id = ? AND location IN ('moving', 'remote') "
        'ORDER BY 1',
        (account_id, account_id, account_id)).fetchall()
    for (file,) in remote:
        processing_store.queue_purge(conn, account_id, 'remote', file, now)
    processing_keys.forget_account_key(conn, account_id)


def _delete(conn, account_id, now, *, record=True):
    from . import hosted_ask, hosted_jobs

    # If this ordinary account used hosted storage, erase that isolated scope as well. The scope has no Apple identity.
    row = conn.execute('SELECT storage_account_id FROM hosted_enrollment WHERE account_id=?', (account_id,)).fetchone()
    if row is not None:
        hosted_jobs.release_unsent(conn, account_id)
        hosted_ask.release_unsent(conn, account_id)
        if row[0] is not None:
            _delete(conn, row[0], now, record=record)
    _delete_processing(conn, account_id, now)
    for (file,) in conn.execute('SELECT file FROM object WHERE account_id = ?', (account_id,)).fetchall():
        storage.queue_purge(conn, account_id, file, now)
    for sub, sealed in conn.execute('SELECT sub, refresh_token_sealed FROM apple_identity WHERE account_id = ?',
                                    (account_id,)).fetchall():
        apple_tokens.queue(conn, sub, sealed, now)
    clients = conn.execute('SELECT client_id FROM oauth_connection WHERE account_id = ? UNION '
                           'SELECT client_id FROM oauth_request WHERE account_id = ?',
                           (account_id, account_id)).fetchall()
    # Account cascades remove mirror rows (including FTS through its trigger), OAuth grants and tokens.
    conn.execute('DELETE FROM account WHERE id = ?', (account_id,))
    # A registered OAuth client can serve several accounts or a pending browser flow. Keep those clients.
    for (client_id,) in clients:
        conn.execute('DELETE FROM oauth_client WHERE id = ? '
                     'AND NOT EXISTS (SELECT 1 FROM oauth_connection WHERE client_id = oauth_client.id) '
                     'AND NOT EXISTS (SELECT 1 FROM oauth_request WHERE client_id = oauth_client.id)', (client_id,))
    if record:
        conn.execute('INSERT INTO deletion_log(account_id, deleted_at) VALUES (?, ?) '
                     'ON CONFLICT(account_id) DO UPDATE SET deleted_at = max(deleted_at, excluded.deleted_at)',
                     (account_id, now))


class _At:
    """The pass's own time, so tiering ages audio by the same clock as the rest of the pass (run_due's now_ms)."""

    def __init__(self, now_ms):
        self._now = now_ms

    def now_ms(self):
        return self._now


def _purge_account_dirs(conn, config, store, account_id):
    # Refuse to remove any live account's directory, even for an imported stale deletion record.
    if conn.execute('SELECT 1 FROM account WHERE id = ?', (account_id,)).fetchone():
        return
    # Include processing files that were in flight when the account's deletion committed.
    for root in (store.root, store.quarantine, config.processing_dir):
        directory = root / account_id
        if directory.exists():
            shutil.rmtree(directory)
            store.fsync_dir(root)


def purge_local_processing(config, account_id, *, now_ms):
    """Run only this erased scope's local processing purges; remote work stays with maintenance."""
    processing_store.run_purges(config, remote=False, location='local', account_id=account_id,
                                now_ms=now_ms, busy_timeout_ms=config.busy_timeout_ms, settle=False)


def cleanup(config, store, *, object_store=True, now_ms=None, capacity=None):
    now = clocks.SYSTEM.now_ms() if now_ms is None else now_ms
    storage.run_purges(config.database_path, store)
    remote = None
    if object_store:
        try:
            remote = processing_store.remote_client(config)
        except Exception as error:  # noqa: BLE001
            LOG.error('processing object-store setup failed: %s', type(error).__name__)
    if object_store and remote is not None:
        try:
            processing_tiering.run(config.database_path, Path(config.processing_dir), remote, _At(now))
        except Exception as error:  # noqa: BLE001
            LOG.error('processing tiering failed: %s', type(error).__name__)
        try:  # Mirror audio: deleted objects leave the bucket, and a bounded share of the rest moves there.
            from . import mirror_audio_bucket
            mirror_audio_bucket.maintain(config, remote, now_ms=now)
        except Exception as error:  # noqa: BLE001
            LOG.error('mirror audio bucket pass failed: %s', type(error).__name__)
        try:
            processing_store.hydrate_remote(config, remote, now_ms=now, busy_timeout_ms=config.busy_timeout_ms,
                                            capacity=capacity)
        except Exception as error:  # noqa: BLE001
            LOG.error('processing hydration failed: %s', type(error).__name__)
    try:  # An upload left receiving for 7 days is abandoned here too, not only when its account begins another.
        from .processing import routes as processing_routes
        with db.transaction(config.database_path, busy_timeout_ms=config.busy_timeout_ms) as conn:
            processing_routes.abandon_stale_uploads(conn, now)
    except Exception as error:  # noqa: BLE001
        LOG.error('processing stale uploads failed: %s', type(error).__name__)
    try:  # Enrollment audio no voiceprint names goes an hour after it arrived, request or none.
        from .processing import voices as processing_voices
        processing_voices.sweep_all_orphans(config, now_ms=now, busy_timeout_ms=config.busy_timeout_ms)
    except Exception as error:  # noqa: BLE001
        LOG.error('processing orphan sweep failed: %s', type(error).__name__)
    try:  # Purges, including local and Delete Account work, always get their own attempt.
        processing_store.run_purges(config, remote=remote if remote is not None else False,
                                    location=None if remote is not None else 'local', settle=True,
                                    now_ms=now, busy_timeout_ms=config.busy_timeout_ms)
    except Exception as error:  # noqa: BLE001
        LOG.error('processing purges failed: %s', type(error).__name__)
    with db.transaction(config.database_path) as conn:
        ids = [i for (i,) in conn.execute('SELECT account_id FROM deletion_log')]
        for aid in ids:
            _purge_account_dirs(conn, config, store, aid)
        from . import hosted_delete
        hosted_delete.finish_purged(conn, config, store, now)


def run_due(config, store, *, now_ms, object_store=True, capacity=None):
    with db.transaction(config.database_path, busy_timeout_ms=config.busy_timeout_ms) as conn:
        # Replayed records also take effect before startup opens the service.
        replay = conn.execute('SELECT d.account_id, d.deleted_at FROM deletion_log d JOIN account a ON a.id = d.account_id').fetchall()
        for aid, at in replay:
            _delete(conn, aid, at)
        # A returning method rescues automatic deletion, including one restored with an older pending marker.
        conn.execute('UPDATE account SET no_method_since = NULL WHERE no_method_since IS NOT NULL AND '
                     '(EXISTS (SELECT 1 FROM passkey WHERE account_id = account.id) OR '
                     'EXISTS (SELECT 1 FROM apple_identity WHERE account_id = account.id AND revoked_at IS NULL))')
        ids = [i for (i,) in conn.execute(
            'SELECT id FROM account WHERE deletion_requested_at <= ? OR '
            '(deletion_requested_at IS NULL AND no_method_since <= ?)',
            (now_ms - OWNER_DELAY, now_ms - NO_METHOD_DELAY))]
        for aid in ids:
            _delete(conn, aid, now_ms)
    cleanup(config, store, object_store=object_store, now_ms=now_ms, capacity=capacity)
    with db.transaction(config.database_path) as conn:
        conn.execute('DELETE FROM deletion_log WHERE deleted_at < ?', (now_ms - LOG_KEEP,))
        conn.execute('DELETE FROM apple_notification WHERE received_at < ?', (now_ms - LOG_KEEP,))
    _rewrap_mirror(config, now_ms)
    return len(ids)


def _rewrap_mirror(config, now_ms):
    """Startup and every maintenance pass (this is the hook both already call): move a bounded share of mirror rows
    from the shared mirror key to their account's data key (mirror.rewrap, contract 5.2). Resumable and lossless:
    rows not moved yet stay readable with the shared key. Skipped while processing keys are unavailable."""
    from . import mirror
    if not config.mirror_account_keys:
        return  # RECAP_MIRROR_ACCOUNT_KEYS off: rows stay on the shared key, so an older release can still read them.
    try:
        mirror.rewrap(config, now_ms=now_ms)
    except processing_keys.Unavailable as error:
        LOG.info('mirror rewrap waits: %s', error.reason)
    except Exception as error:  # noqa: BLE001 - never block deletions; the next pass resumes
        LOG.error('mirror rewrap failed: %s', type(error).__name__)


def reconcile(config, store, records, *, now_ms):
    """Replay deletion records exported separately before a database restore. All input is validated first."""
    if not isinstance(records, list):
        raise ValueError('invalid deletion records')
    checked = []
    for row in records:
        if not isinstance(row, dict) or set(row) != {'accountId', 'deletedAt'}:
            raise ValueError('invalid deletion records')
        aid, at = row['accountId'], row['deletedAt']
        if str(uuid.UUID(aid)) != aid or type(at) is not int or not 0 <= at <= now_ms:
            raise ValueError('invalid deletion records')
        checked.append((aid, at))
    with db.transaction(config.database_path) as conn:
        for aid, at in checked:
            _delete(conn, aid, at)
    cleanup(config, store, now_ms=now_ms)
    return len(checked)


def exported(config):
    conn = db.connect(config.database_path)
    try:
        return [{'accountId': a, 'deletedAt': t} for a, t in conn.execute(
            'SELECT account_id, deleted_at FROM deletion_log ORDER BY deleted_at, account_id')]
    finally:
        conn.close()


def register(app, ctx):
    @app.post('/v1/me/deletion')
    async def request_deletion(request: Request):
        header = sessions_header(request)
        def admission(conn):
            sid, aid = ctx.authenticate(conn, header)
            sessions.require_fresh_proof(conn, sid, now_ms=ctx.now())
            # A revoked identity has no Apple tokens left to revoke, and `/v1/me` reports it as no Apple method, so
            # the app sends no Apple confirmation for it (release review #821).
            linked = conn.execute('SELECT sub FROM apple_identity WHERE account_id = ? AND revoked_at IS NULL',
                                  (aid,)).fetchone()
            return sid, aid, linked[0] if linked else None
        sid, aid, sub = await run_in_threadpool(ctx.run, admission)
        sealed = None
        if sub is not None:
            token, nonce, user, code, _label = sign_in_fields(await request.body())
            if not code:
                raise invalid('authorizationCode')
            try:
                identity = await run_in_threadpool(lambda: apple.verify_identity_token(token, nonce,
                    keys=ctx.apple_keys, audience=ctx.config.apple_audience, now_ms=ctx.now(), config=ctx.config))
            except apple.AppleUnavailable:
                raise apple_unavailable() from None
            except apple.Refused:
                raise apple_refused(403) from None
            if identity.sub != sub or (user is not None and user != sub):
                raise apple_refused(403)
            def proof(conn):
                current_sid, current_aid = ctx.authenticate(conn, header)
                accounts.prove_with_apple(conn, current_sid, current_aid, identity, nonce, now_ms=ctx.now())
            await run_in_threadpool(ctx.run, proof)
            try:
                sealed = await run_in_threadpool(ctx.apple_tokens.exchange, code, sub)
            except Exception:
                raise apple_unavailable() from None
        def work(conn):
            current_sid, current_aid = ctx.authenticate(conn, header)
            now = ctx.now()
            sessions.require_fresh_proof(conn, current_sid, now_ms=now)
            linked = conn.execute('SELECT sub FROM apple_identity WHERE account_id = ? AND revoked_at IS NULL',
                                  (current_aid,)).fetchone()
            if (linked[0] if linked else None) != sub:
                raise proof_needed()
            if sealed is not None:
                conn.execute('UPDATE apple_identity SET refresh_token_sealed = ? WHERE account_id = ? AND sub = ?',
                             (sealed, current_aid, sub))
            conn.execute('UPDATE account SET deletion_requested_at = coalesce(deletion_requested_at, ?) WHERE id = ?',
                         (now, current_aid))
            label = conn.execute('SELECT device_label FROM session WHERE id = ?', (current_sid,)).fetchone()[0]
            events.record(conn, current_aid, 'deletion-requested', now_ms=now, session_id=current_sid, device_label=label)
            conn.execute('UPDATE session SET proved_at = NULL WHERE id = ?', (current_sid,))
            sessions.end(conn, current_sid, now_ms=now)
            return state(conn, current_aid)
        return await run_in_threadpool(ctx.run, work)

    @app.delete('/v1/me/deletion')
    async def cancel_deletion(request: Request):
        header = sessions_header(request)
        def work(conn):
            sid, aid = ctx.authenticate(conn, header)
            now = ctx.now()
            sessions.require_fresh_proof(conn, sid, now_ms=now)
            requested = conn.execute('SELECT deletion_requested_at FROM account WHERE id = ?', (aid,)).fetchone()[0]
            if requested is not None:
                conn.execute('UPDATE account SET deletion_requested_at = NULL WHERE id = ?', (aid,))
                label = conn.execute('SELECT device_label FROM session WHERE id = ?', (sid,)).fetchone()[0]
                events.record(conn, aid, 'deletion-cancelled', now_ms=now, session_id=sid, device_label=label)
        await run_in_threadpool(ctx.run, work)
        return Response(status_code=204)
