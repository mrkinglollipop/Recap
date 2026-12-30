"""Durable first-recap job metadata and result delivery. The phone owns inputs and final application.

All state changes run in a short caller-owned transaction. The worker lease fences other workers.
The sending transition is a separate commit ahead of any billable call. An expired send is
uncertain and may receive its original result, but the queue never claims it for another send.
"""
import asyncio
import json
import uuid

from fastapi import Request
from fastapi.responses import JSONResponse, Response
from starlette.concurrency import run_in_threadpool

from .. import db, writers
from ..errors import Failure, conflict, invalid, not_found
from ..objects import sessions_header
from . import first_recap_requests, keys, routes, store, wake

PREFIX = routes.PREFIX + '/first-recaps'
JOB = PREFIX + '/{job_id}'
LEASE_MS = 20 * 60_000
RECONCILE_MS = 24 * 60 * 60_000
BATCH_RECONCILE_MS = 2 * RECONCILE_MS
BATCH_KEY_LIMIT_MS = 3 * RECONCILE_MS
EVENT_RETENTION_MS = 7 * 24 * 60 * 60_000
MAX_RESULT_BYTES = 1024 * 1024

_CURRENT_WRITER = """
  EXISTS (SELECT 1 FROM writer w JOIN session s ON s.id=w.session_id AND s.ended_at IS NULL
          WHERE w.account_id=j.account_id AND w.session_id=j.writer_session AND w.claimed_at=j.writer_claimed_at)
"""
_JOB_COLUMNS = 'job_id,library_id,conversation_id,input_sha256,state,resolution,request_parts,cancelled_before_send,provider_refused'
_HAS_REPLY = ('EXISTS (SELECT 1 FROM first_recap_reply r '
              'WHERE r.account_id=j.account_id AND r.job_id=j.job_id)')
_PASSED_SEND = f"(state IN ('sending','uncertain','ready') OR {_HAS_REPLY})"


def _event(conn, account, job_id, now):
    # The cursor carries changes to a job's current state. Keep only the latest event for each job.
    conn.execute('DELETE FROM first_recap_event WHERE account_id=? AND job_id=?', (account, job_id))
    conn.execute('INSERT INTO first_recap_event(account_id,job_id,at) VALUES(?,?,?)', (account, job_id, now))


def _job(conn, account, job_id):
    # The route has already verified this account's current writer. Receipts follow
    # the account across a writer change. Uploads and provider sends keep the old lease fence.
    return conn.execute(f'SELECT {_JOB_COLUMNS} FROM first_recap_job WHERE account_id=? AND job_id=?',
                        (account, job_id)).fetchone()


def _view(row, conn=None, account=None):
    job = dict(zip(_JOB_COLUMNS.split(','), row))
    if job['cancelled_before_send'] is not None:
        job['cancelled_before_send'] = bool(job['cancelled_before_send'])
    if job['provider_refused']:
        job['provider_refused'] = True
    else:
        del job['provider_refused']
    if conn is not None and job['state'] == 'queued':
        pending = conn.execute("SELECT part,json_array_length(account_failures),approved_attempt FROM first_recap_request "
                               "WHERE account_id=? AND job_id=? ORDER BY part LIMIT 1", (account, job['job_id'])).fetchone()
        if pending and pending[1] > pending[2]:
            job['account_approval'] = {'part': pending[0], 'attempt': pending[1]}
    return job


def submit(conn, account, writer, job_id, identity, now, check_capacity):
    """Idempotent for the writer and the same immutable input. Cancel can arrive before submit."""
    old = _job(conn, account, job_id)
    if old is not None:
        if old[1] is not None and old[1:4] != identity:
            raise conflict()
        if old[4] in ('queued', 'claimed') and conn.execute(
            'SELECT writer_session,writer_claimed_at FROM first_recap_job WHERE account_id=? AND job_id=?',
            (account, job_id),
        ).fetchone() != writer:
            return cancel(conn, account, job_id, writer, now)
        return _view(old, conn, account)
    # An old writer can no longer send or deliver these results. Release its conversation reservations.
    retired = conn.execute(
        "UPDATE first_recap_job AS j SET state='cancelled',result=NULL,lease_token=NULL,lease_until=NULL,"
        f"resolution=CASE WHEN {_PASSED_SEND} THEN 'send_unconfirmed' END "
        "WHERE account_id=? AND (writer_session!=? OR writer_claimed_at!=?) AND state IN ('queued','claimed') "
        'RETURNING job_id', (account, *writer)).fetchall()
    for (retired_id,) in retired:
        _event(conn, account, retired_id, now)
    if conn.execute("SELECT 1 FROM first_recap_job WHERE account_id=? AND library_id=? AND conversation_id=? "
                    "AND (state IN ('queued','claimed','sending','uncertain','ready') OR "
                    "resolution='send_unconfirmed' OR (input_sha256=? AND state='applied' AND provider_refused=0))",
                    (account, *identity)).fetchone():
        raise conflict()
    check_capacity()
    conn.execute('INSERT INTO first_recap_job(account_id,job_id,writer_session,writer_claimed_at,'
                 'library_id,conversation_id,input_sha256,state,created_at) VALUES(?,?,?,?,?,?,?,\'queued\',?)',
                 (account, job_id, *writer, *identity, now))
    _event(conn, account, job_id, now)
    return _view(_job(conn, account, job_id))


def purge_uncertain_live_requests(conn, account, job_id):
    # Uncertain live calls have no provider lookup. Only the read-only batch
    # reconciliation path has a use for the original credential after a send.
    conn.execute("DELETE FROM first_recap_request WHERE account_id=? AND job_id=? AND batch_started_at IS NULL",
                 (account, job_id))


def settle_expired_sends(conn, now):
    """Give the original send time to reconcile. With no proof, finish for review and never buy it again."""
    expired = conn.execute("UPDATE first_recap_job AS j SET state='uncertain' WHERE state='sending' AND lease_until<=? "
                           'AND NOT EXISTS(SELECT 1 FROM first_recap_received r WHERE r.account_id=j.account_id AND r.job_id=j.job_id) '
                           'RETURNING account_id,job_id', (now,)).fetchall()
    for account, job_id in expired:
        purge_uncertain_live_requests(conn, account, job_id)
        _event(conn, account, job_id, now)
        wake.enqueue(conn, account, now)
    unresolved = conn.execute(
        "UPDATE first_recap_job AS j SET state='cancelled',resolution='send_unconfirmed',lease_token=NULL,lease_until=NULL "
        "WHERE state='uncertain' AND lease_until<=? "
        "AND NOT EXISTS(SELECT 1 FROM first_recap_received r WHERE r.account_id=j.account_id AND r.job_id=j.job_id) "
        "AND (lease_until<=? OR NOT EXISTS("
        "SELECT 1 FROM first_recap_request r WHERE r.account_id=j.account_id AND r.job_id=j.job_id "
        "AND r.batch_started_at IS NOT NULL AND (lease_until>? OR COALESCE(r.batch_checked_at,0)<lease_until+?)"
        ")) RETURNING account_id,job_id",
        (now - RECONCILE_MS, now - BATCH_KEY_LIMIT_MS, now - BATCH_RECONCILE_MS, RECONCILE_MS)).fetchall()
    for account, job_id in unresolved:
        _event(conn, account, job_id, now)
        wake.enqueue(conn, account, now)


def expire_queued_jobs(conn, now):
    """Retire unstarted work and journal removal of its encrypted requests through the cancellation trigger."""
    expired = conn.execute(
        "UPDATE first_recap_job AS j SET state='cancelled',lease_token=NULL,lease_until=NULL,"
        f"resolution=CASE WHEN {_HAS_REPLY} THEN 'send_unconfirmed' END,"
        f"cancelled_before_send=NOT {_HAS_REPLY} "
        "WHERE state IN ('queued','claimed') AND created_at<=? RETURNING account_id,job_id",
        (now - first_recap_requests.MAX_QUEUE_AGE_MS,)).fetchall()
    for account, job_id in expired:
        _event(conn, account, job_id, now)
        wake.enqueue(conn, account, now)


def reconcile_not_sent(conn, account, job_id, token, now):
    """Only use after definitive provider evidence that the original send was never accepted."""
    changed = conn.execute(
        "UPDATE first_recap_job AS j SET state='queued',lease_token=NULL,lease_until=NULL "
        "WHERE account_id=? AND job_id=? AND state='uncertain' AND lease_token=? AND " + _CURRENT_WRITER,
        (account, job_id, token)).rowcount
    if changed:
        _event(conn, account, job_id, now)
    return bool(changed)


def _split(value):
    return tuple(part.strip() for part in (value or '').split(',') if part.strip())


ALL_ACCOUNTS = '*'


def pilot_accounts(config):
    """Accounts with server first recaps. RECAP_FIRST_RECAP_PILOT_ACCOUNT holds one ID or several, comma-separated,
    or `*` for every account (a self-hosted server turns it on for everyone that way). Unset: off for everyone."""
    accounts = _split(config.first_recap_pilot_account)
    return (ALL_ACCOUNTS,) if ALL_ACCOUNTS in accounts else accounts


def in_pilot(config, account):
    accounts = pilot_accounts(config)
    return ALL_ACCOUNTS in accounts or account in accounts


def pilot_sql(column):
    """SQL for `column` being a pilot account; binds the JSON list from `pilot_json` twice."""
    return f"(? IN (SELECT value FROM json_each(?)) OR {column} IN (SELECT value FROM json_each(?)))"


def pilot_args(config):
    listed = json.dumps(list(pilot_accounts(config)))
    return (ALL_ACCOUNTS, listed, listed)


def pilot_scope(config):
    """The pilot accounts as the sends gate records them (comma-separated, or `*`), or None when none is listed.

    Admission is per account: whichever session is the account's current writer (`writer` table) may send.
    After a phone switch, the new writer can send without a configuration change. Every send still checks
    the job's writer is the account's current writer (`_CURRENT_WRITER`). RECAP_FIRST_RECAP_PILOT_SESSION is
    accepted and ignored. The gate's `pilot_session` column holds this account list: a worker or API still on the
    session-pinned release reads it as an unknown session list and sends nothing, so a mixed deploy fails safe."""
    accounts = pilot_accounts(config)
    return ','.join(accounts) if accounts else None


def announce_sends(conn, config, now):
    """The API records the sends switch it answers with; the worker reads it before claiming and before sending."""
    on = int(bool(config.first_recap_dispatch_enabled and pilot_scope(config) is not None))
    scope = pilot_scope(config) if on else None
    if conn.execute('SELECT sends,pilot_session FROM first_recap_sends_gate WHERE id=1').fetchone() != (on, scope):
        conn.execute('INSERT INTO first_recap_sends_gate(id,sends,pilot_session,updated_at) VALUES(1,?,?,?) '
                     'ON CONFLICT(id) DO UPDATE SET sends=excluded.sends,pilot_session=excluded.pilot_session,'
                     'updated_at=excluded.updated_at', (on, scope, now))


def sends_announced(conn, scope):
    """True only while the API last said sends are on for this same pilot account list. No row is off."""
    return scope is not None and conn.execute(
        'SELECT 1 FROM first_recap_sends_gate WHERE id=1 AND sends=1 AND pilot_session=?', (scope,)).fetchone() is not None


def maintain(config, now, *, startup=False):
    with db.transaction(config.database_path, busy_timeout_ms=config.busy_timeout_ms) as conn:
        if startup:
            local = store.Store(config)
            active = conn.execute(
                "SELECT j.account_id,j.job_id,r.file FROM first_recap_job j JOIN first_recap_request r USING(account_id,job_id) "
                "WHERE j.state IN ('queued','claimed') AND j.request_parts IS NOT NULL").fetchall()
            for account, job_id in {(account, job_id) for account, job_id, file in active
                                    if not (local.account_dir(account) / file).is_file()}:
                conn.execute("UPDATE first_recap_job SET state='cancelled',resolution='send_unconfirmed',"
                             "cancelled_before_send=0,lease_token=NULL,lease_until=NULL WHERE account_id=? AND job_id=?",
                             (account, job_id))
                _event(conn, account, job_id, now)
                wake.enqueue(conn, account, now)
        settle_expired_sends(conn, now)
        expire_queued_jobs(conn, now)
        # Preserve every unacknowledged result and its poll event, however long the phone stays away.
        conn.execute(
            "DELETE FROM first_recap_event AS e WHERE at<? AND EXISTS ("
            "SELECT 1 FROM first_recap_job j WHERE j.account_id=e.account_id AND j.job_id=e.job_id "
            "AND j.state IN ('applied','cancelled'))", (now - EVENT_RETENTION_MS,))


def claim(conn, now, *, require_requests=False, accounts=None):
    """Select a single job. It does not wait for audio: a send is one network call at the lowest CPU priority, and a
    steady stream of pendant audio would otherwise delay recaps until recording stops.

    The production runner also checks the disk floor before calling this.
    The UUID fences a worker whose lease expired before it had permission to send.
    `accounts` limits the claim to the pilot accounts; the job's writer must still be its account's current writer.
    """
    settle_expired_sends(conn, now)
    expire_queued_jobs(conn, now)
    pilot_json = None if accounts is None or ALL_ACCOUNTS in accounts else json.dumps(list(accounts))
    if conn.execute("SELECT 1 FROM first_recap_job WHERE state IN ('claimed','sending') AND lease_until>? LIMIT 1",
                    (now,)).fetchone():
        return None
    row = conn.execute("SELECT j.account_id,j.job_id FROM first_recap_job j "
                       "WHERE (j.state='queued' OR (j.state='claimed' AND j.lease_until<=?)) "
                       'AND j.not_before<=? AND (?=0 OR j.request_parts IS NOT NULL) '
                       'AND NOT EXISTS(SELECT 1 FROM first_recap_request r WHERE r.account_id=j.account_id AND r.job_id=j.job_id '
                       'AND r.part=(SELECT MIN(part) FROM first_recap_request WHERE account_id=j.account_id AND job_id=j.job_id) '
                       'AND json_array_length(r.account_failures)>r.approved_attempt) '
                       'AND (? IS NULL OR j.account_id IN (SELECT value FROM json_each(?))) AND j.stop_requested=0 AND '
                       + _CURRENT_WRITER + ' ORDER BY j.created_at,j.job_id LIMIT 1',
                       (now, now, require_requests, pilot_json, pilot_json)).fetchone()
    if row is None:
        return None
    token = str(uuid.uuid4())
    conn.execute("UPDATE first_recap_job SET state='claimed',lease_token=?,lease_until=? WHERE account_id=? AND job_id=?",
                 (token, now + LEASE_MS, *row))
    _event(conn, *row, now)
    return (*row, token)


def start_send(conn, account, job_id, token, now, *, scope=None):
    """The one atomic send claim. Commit this before sending; losing the worker after it requires reconciliation.

    It fails unless, in this same statement, the job is still claimed under this lease, not cancelled, not expired,
    and the API's sends gate is on and names this job's account among the pilot's (its writer must be the account's
    current writer). Switching sends off writes that gate, so off and a send
    claim are serialized by SQLite: a claim committed first is in flight (`draining` in the pilot answer until it
    resolves or its deadline, `lease_until`, passes: the worker starts no call after that); a claim after off fails
    and nothing is sent."""
    changed = conn.execute("UPDATE first_recap_job AS j SET state='sending',lease_until=? "
                           "WHERE account_id=? AND job_id=? AND state='claimed' AND lease_token=? AND lease_until>? "
                           "AND created_at>? AND stop_requested=0 AND " + _CURRENT_WRITER + " AND EXISTS("
                           "SELECT 1 FROM first_recap_sends_gate g WHERE g.id=1 AND g.sends=1 "
                           "AND g.pilot_session=COALESCE(?,g.pilot_session) "
                           # The job's account must be one of the pilot accounts the API last announced (or all: `*`).
                           "AND (g.pilot_session='*' OR instr(','||g.pilot_session||',', ','||j.account_id||',')>0))",
                           (now + LEASE_MS, account, job_id, token, now, now - first_recap_requests.MAX_QUEUE_AGE_MS,
                            scope)).rowcount
    if changed:
        conn.execute('UPDATE first_recap_request SET batch_started_at=? WHERE account_id=? AND job_id=? AND batch_create=1',
                     (now, account, job_id))
        _event(conn, account, job_id, now)
    return bool(changed)


def approve_account(conn, account, job_id, writer, part, attempt, now):
    """An earlier account was definitively refused. Only the phone can confirm its current route."""
    changed = conn.execute(
        "UPDATE first_recap_request AS r SET approved_attempt=? WHERE account_id=? AND job_id=? AND part=? "
        "AND part=(SELECT MIN(part) FROM first_recap_request WHERE account_id=r.account_id AND job_id=r.job_id) "
        "AND json_array_length(account_failures)=? AND EXISTS(SELECT 1 FROM first_recap_job j "
        "WHERE j.account_id=r.account_id AND j.job_id=r.job_id AND j.state='queued' AND j.stop_requested=0 "
        "AND j.request_parts IS NOT NULL AND j.writer_session=? AND j.writer_claimed_at=? AND j.created_at>?)",
        (attempt, account, job_id, part, attempt, *writer, now - first_recap_requests.MAX_QUEUE_AGE_MS)).rowcount
    if not changed:
        raise conflict()


def cancel_claim_refused_before_send(conn, account, job_id, token, now):
    """A claimed request the server will not send (it carries a picture): cancelled before this send.
    A reply already stored from an earlier send keeps the job's purchase record."""
    changed = conn.execute(
        "UPDATE first_recap_job AS j SET state='cancelled',lease_token=NULL,lease_until=NULL,"
        f"resolution=CASE WHEN {_HAS_REPLY} THEN 'send_unconfirmed' END,cancelled_before_send=NOT {_HAS_REPLY} "
        "WHERE account_id=? AND job_id=? AND lease_token=? AND state='claimed'",
        (account, job_id, token)).rowcount
    if changed:
        _event(conn, account, job_id, now)
        wake.enqueue(conn, account, now)


def cancel_claim_for_missing_request(conn, account, job_id, token, now):
    changed = conn.execute(
        "UPDATE first_recap_job AS j SET state='cancelled',lease_token=NULL,lease_until=NULL,"
        "resolution='send_unconfirmed',cancelled_before_send=0 "
        "WHERE account_id=? AND job_id=? AND lease_token=? AND state='claimed'",
        (account, job_id, token)).rowcount
    if changed:
        _event(conn, account, job_id, now)
        wake.enqueue(conn, account, now)


def _result_id(account, job_id):
    return {'v': 1, 'account_id': account, 'kind': 'first_recap_result', 'job_id': job_id}


def complete(conn, config, account, job_id, token, body, now):
    """Commit the first reply. A cancellation, stale writer or duplicate reply cannot replace it."""
    if not 0 < len(body) <= MAX_RESULT_BYTES:
        raise ValueError('invalid first-recap result size')
    active = "account_id=? AND job_id=? AND state IN ('sending','uncertain') AND lease_token=?"
    args = (account, job_id, token)
    if conn.execute('SELECT 1 FROM first_recap_job j WHERE ' + active, args).fetchone() is None:
        return False
    cipher = keys.account_key(conn, config, account, now_ms=now)
    result = store.seal(cipher, _result_id(account, job_id), body)
    conn.execute("UPDATE first_recap_job AS j SET state='ready',result=?,lease_token=NULL,lease_until=NULL WHERE "
                 + active, (result, *args))
    _event(conn, account, job_id, now)
    wake.enqueue(conn, account, now)
    return True


def result(conn, config, account, job_id, writer):
    row = conn.execute("SELECT result FROM first_recap_job WHERE account_id=? AND job_id=? AND state='ready'",
                       (account, job_id)).fetchone()
    if row is None:
        raise not_found()
    cipher = keys.account_key(conn, config, account, create=False)
    if cipher is None:
        raise routes.unavailable()
    return store.open_sealed(cipher, _result_id(account, job_id), row[0])


def acknowledge(conn, account, job_id, writer, now):
    """The phone only acknowledges after its own durable apply. Keep the id, discard the reply."""
    old = _job(conn, account, job_id)
    if old is None:
        raise not_found()
    if old[4] == 'applied':
        return _view(old)
    if old[4] != 'ready':
        raise conflict()
    conn.execute("UPDATE first_recap_job SET state='applied',result=NULL WHERE account_id=? AND job_id=?", (account, job_id))
    _event(conn, account, job_id, now)
    return _view(_job(conn, account, job_id))


def cancel(conn, account, job_id, writer, now):
    """Keep a cancellation tombstone so a delayed submission cannot bring the job back."""
    old = conn.execute('SELECT state FROM first_recap_job '
                       'WHERE account_id=? AND job_id=?', (account, job_id)).fetchone()
    if old is None:
        conn.execute('INSERT INTO first_recap_job(account_id,job_id,writer_session,writer_claimed_at,state,created_at,'
                     "cancelled_before_send) VALUES(?,?,?,?,'cancelled',?,1)", (account, job_id, *writer, now))
        _event(conn, account, job_id, now)
    elif old[0] in ('sending', 'uncertain'):
        # The current call may be paid. Keep its lease and accept its reply even
        # if the owner has stopped future sends or has replaced the writer.
        conn.execute("UPDATE first_recap_job SET stop_requested=1,cancelled_before_send=0 WHERE account_id=? AND job_id=?",
                     (account, job_id))
    elif old[0] in ('queued', 'claimed'):
        conn.execute("UPDATE first_recap_job AS j SET state='cancelled',result=NULL,lease_token=NULL,lease_until=NULL,"
                     f"resolution=CASE WHEN {_PASSED_SEND} THEN 'send_unconfirmed' END,"
                     f"cancelled_before_send=NOT {_PASSED_SEND} "
                     'WHERE account_id=? AND job_id=?', (account, job_id))
        _event(conn, account, job_id, now)
    return _view(_job(conn, account, job_id))


def poll(conn, account, writer, after, limit):
    rows = conn.execute('SELECT e.seq,' + ','.join(f'j.{column}' for column in _JOB_COLUMNS.split(',')) + ' '
                        'FROM first_recap_event e JOIN first_recap_job j USING(account_id,job_id) '
                        'WHERE e.account_id=? AND e.seq>? AND ((j.writer_session=? AND j.writer_claimed_at=?) '
                        "OR j.state IN ('sending','uncertain','ready','applied','cancelled')) "
                        'ORDER BY e.seq LIMIT ?', (account, after, *writer, limit + 1)).fetchall()
    page = rows[:limit]
    return {'jobs': [_view(row[1:]) for row in page], 'cursor': page[-1][0] if page else after, 'more': len(rows) > limit}


def purchased(conn, account, conversation_id, library_id=None):
    """Whether the server ever took a first recap for this conversation past a proven not-sent cancel.

    A job that is open, sent, uncertain, ready or applied, one with a send_unconfirmed resolution, a stored
    reply or a received row may have been bought. Only a cancel the server proved came before any send is not.
    Without a library the answer covers every library of the account (a restored phone's earlier namespace).
    """
    sql = ("SELECT EXISTS(SELECT 1 FROM first_recap_job j WHERE j.account_id=? AND j.conversation_id=? "
           "AND (? IS NULL OR j.library_id=?) AND NOT (j.state='cancelled' AND j.cancelled_before_send IS 1 "
           f"AND j.resolution IS NULL AND NOT {_HAS_REPLY} AND NOT EXISTS(SELECT 1 FROM first_recap_received v "
           "WHERE v.account_id=j.account_id AND v.job_id=j.job_id)))")
    return conn.execute(sql, (account, conversation_id, library_id, library_id)).fetchone()[0] == 1


def register(app, ctx):
    upload_slot = asyncio.Semaphore(1)

    def part_number(request):
        raw = request.path_params['part']
        if not raw.isascii() or not raw.isdecimal() or len(raw) > 2:
            raise invalid('part')
        return routes._int(int(raw), 'part', minimum=1, maximum=first_recap_requests.MAX_PARTS)

    def authorized(request, work):
        def transaction(conn):
            account = routes._account(ctx, conn, request)
            if not pilot_accounts(ctx.config):
                raise Failure(503, 'first-recap-off')
            if not in_pilot(ctx.config, account):
                raise Failure(403, 'first-recap-pilot-only')
            routes._ready(ctx)
            writer = conn.execute('SELECT session_id,claimed_at FROM writer WHERE account_id=?', (account,)).fetchone()
            return work(conn, account, writer)
        return ctx.run(transaction)

    def run(request, work):
        return run_in_threadpool(authorized, request, work)

    def sends_on():
        return ctx.config.first_recap_dispatch_enabled and pilot_scope(ctx.config) is not None

    def admitted(conn, account, session):
        # Per account: the account's current writer, whichever phone that is (a new phone after a switch included).
        return (sends_on() and in_pilot(ctx.config, account) and session is not None
                and writers.is_writer(conn, account, session))

    def sending_enabled(conn, account, writer):
        announce_sends(conn, ctx.config, ctx.now())
        if not sends_on():
            raise Failure(503, 'first-recap-off')
        if writer is None or not admitted(conn, account, writer[0]):
            raise Failure(403, 'first-recap-pilot-writer-only')

    @app.get(PREFIX + '/pilot')
    async def first_recap_pilot(request: Request):
        def work(conn):
            session, account = ctx.authenticate(conn, sessions_header(request))
            routes._api(request)
            announce_sends(conn, ctx.config, ctx.now())
            enabled = admitted(conn, account, session) and keys.available(ctx.config)
            # Sends claimed before off that may still be in flight: off is complete only once this is false. A
            # worker starts no call after its claim's deadline.
            draining = conn.execute("SELECT EXISTS(SELECT 1 FROM first_recap_job WHERE account_id=? AND state='sending' "
                                    "AND lease_until>?)", (account, ctx.now())).fetchone()[0] == 1
            return routes._answer(ctx, {'enabled': enabled, 'draining': draining})
        body = await run_in_threadpool(ctx.run, work)
        return JSONResponse(body, headers={'Cache-Control': 'no-store'})

    @app.get(PREFIX + '/purchases')
    async def first_recap_purchases(request: Request):
        """Read-only proof for the phone's purchase fence. Not limited to the pilot: an account outside it
        has no first-recap job, and that answer is what lets a phone retry a recap it wrote itself."""
        def work(conn):
            account = routes._account(ctx, conn, request, writer=False)
            raw = request.query_params.get('conversation_id', '')
            if not raw.isascii() or not raw.isdecimal() or len(raw) > 18:
                raise invalid('conversation_id')
            library = request.query_params.get('library_id')
            if library is not None:
                routes._uid(library, 'library_id')
            return routes._answer(ctx, {'purchased': purchased(conn, account, int(raw), library)})
        body = await run_in_threadpool(ctx.run, work)
        return JSONResponse(body, headers={'Cache-Control': 'no-store'})

    @app.get(JOB)
    async def lookup_first_recap(request: Request):
        def work(conn, account, writer):
            job_id = routes._path_uid(request, 'job_id')
            job = _job(conn, account, job_id)
            if job is None:
                raise not_found()
            changed_writer = conn.execute(
                'SELECT writer_session,writer_claimed_at FROM first_recap_job WHERE account_id=? AND job_id=?',
                (account, job_id),
            ).fetchone() != writer
            if changed_writer and job[4] in ('queued', 'claimed'):
                view = cancel(conn, account, job_id, writer, ctx.now())
            else:
                view = _view(job, conn, account)
            if changed_writer and view['state'] == 'cancelled' and view['cancelled_before_send'] is True:
                view['writer_changed_before_send'] = True
            return account, view
        account, view = await run(request, work)
        if view.get('writer_changed_before_send'):
            await run_in_threadpool(first_recap_requests.purge_terminal, ctx.config, ctx.now(), account, view['job_id'])
        return routes._answer(ctx, {'job': view})

    @app.put(JOB)
    async def submit_first_recap(request: Request):
        await run(request, sending_enabled)
        raw = await first_recap_requests.read_envelope(request, ctx.config.small_body_seconds, limit=ctx.config.small_body)

        def work(conn, account, writer):
            job_id = routes._path_uid(request, 'job_id')
            value = routes._object(raw)
            if set(value) != {'library_id', 'conversation_id', 'input_sha256'}:
                raise invalid('job')
            digest = value['input_sha256']
            if not isinstance(digest, str) or not routes.SHA.fullmatch(digest):
                raise invalid('input_sha256')
            identity = (routes._uid(value['library_id'], 'library_id'),
                        routes._int(value['conversation_id'], 'conversation_id', minimum=1, maximum=2 ** 63 - 1),
                        digest)
            job = submit(conn, account, writer, job_id, identity, ctx.now(), ctx.capacity.check)
            return routes._answer(ctx, {'job': job})
        return await run(request, work)

    @app.put(JOB + '/requests/{part}')
    async def put_first_recap_request(request: Request):
        def check(conn, account, writer):
            sending_enabled(conn, account, writer)
            job, part = routes._path_uid(request, 'job_id'), part_number(request)
            first_recap_requests.check_part_upload(conn, account, writer, job, part, ctx.now())
            return job, part

        job, part = await run(request, check)
        if upload_slot.locked():
            raise Failure(503, 'busy')
        async with upload_slot:
            envelope = await first_recap_requests.read_envelope(request, first_recap_requests.PART_SECONDS,
                                                                idle_seconds=ctx.config.body_idle_seconds)
            await run_in_threadpool(first_recap_requests.upload, ctx, lambda work: authorized(request, work), job, part, envelope)
        return routes._answer(ctx, {'stored': True})

    @app.post(JOB + '/requests/complete')
    async def finish_first_recap_upload(request: Request):
        await run(request, sending_enabled)
        raw = await first_recap_requests.read_envelope(request, ctx.config.small_body_seconds, limit=ctx.config.small_body)

        def work(conn, account, writer):
            value = routes._object(raw)
            if set(value) != {'parts'}:
                raise invalid('parts')
            parts = routes._int(value['parts'], 'parts', minimum=1, maximum=first_recap_requests.MAX_PARTS)
            first_recap_requests.finish_upload(conn, account, writer, routes._path_uid(request, 'job_id'), parts, ctx.now())
            return routes._answer(ctx, {'parts': parts})
        return await run(request, work)

    @app.post(JOB + '/accounts/approve')
    async def approve_first_recap_account(request: Request):
        await run(request, sending_enabled)
        raw = await first_recap_requests.read_envelope(request, ctx.config.small_body_seconds, limit=ctx.config.small_body)

        def work(conn, account, writer):
            value = routes._object(raw)
            if set(value) != {'part', 'attempt'}:
                raise invalid('approval')
            part = routes._int(value['part'], 'part', minimum=1, maximum=first_recap_requests.MAX_PARTS)
            attempt = routes._int(value['attempt'], 'attempt', minimum=1, maximum=4096)
            approve_account(conn, account, routes._path_uid(request, 'job_id'), writer, part, attempt, ctx.now())
            return routes._answer(ctx, {'approved': True})
        return await run(request, work)

    @app.get(PREFIX)
    async def poll_first_recaps(request: Request):
        def work(conn, account, writer):
            after, limit = routes._job_page(request)
            return routes._answer(ctx, poll(conn, account, writer, after, limit))
        return await run(request, work)

    @app.get(JOB + '/result')
    async def first_recap_result(request: Request):
        body = await run(request, lambda conn, account, writer: result(
            conn, ctx.config, account, routes._path_uid(request, 'job_id'), writer))
        return Response(body, media_type='application/octet-stream', headers={'Cache-Control': 'no-store'})

    @app.get(JOB + '/result/{part}')
    async def first_recap_result_part(request: Request):
        def work(conn, account, writer):
            body = first_recap_requests.result_part(conn, ctx.config, account, routes._path_uid(request, 'job_id'),
                                                    writer, part_number(request))
            if body is None:
                raise not_found()
            return body
        body = await run(request, work)
        return Response(body, media_type='application/json', headers={'Cache-Control': 'no-store'})

    @app.post(JOB + '/ack')
    async def ack_first_recap(request: Request):
        def work(conn, account, writer):
            job = acknowledge(conn, account, routes._path_uid(request, 'job_id'), writer, ctx.now())
            return routes._answer(ctx, {'job': job})
        return await run(request, work)

    @app.delete(JOB)
    async def cancel_first_recap(request: Request):
        def work(conn, account, writer):
            job = cancel(conn, account, routes._path_uid(request, 'job_id'), writer, ctx.now())
            return account, job
        account, job = await run(request, work)
        await run_in_threadpool(first_recap_requests.purge_terminal, ctx.config, ctx.now(), account, job['job_id'])
        return routes._answer(ctx, {'job': job})
