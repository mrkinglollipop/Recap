"""Low-priority first-recap worker. The phone supplies every call, and applies the replies.

Provider credentials exist only in the opened request during a send. The caller controls the
proxy and never gets to supply a network destination outside the phone endpoint allow-list.
"""
import base64
import json
import logging
import os
import signal
import time

from .. import capacity, clock as clocks, db
from ..config import Config
from ..errors import Failure
from . import first_recap_batch_recovery as batches
from . import first_recap_requests as requests
from . import first_recaps as jobs
from . import keys, store, wake

LOG = logging.getLogger(__name__)
BACKOFF_MS = 60_000
BATCH_PROBE_MS = 10 * BACKOFF_MS


def _tx(config):
    return db.transaction(config.database_path, busy_timeout_ms=config.busy_timeout_ms)


def _work(config, ticket, now):
    account, job, token = ticket
    conn = db.connect(config.database_path, busy_timeout_ms=config.busy_timeout_ms)
    try:
        row = conn.execute('SELECT part,account_failures FROM first_recap_request WHERE account_id=? AND job_id=? '
                           'ORDER BY part LIMIT 1', (account, job)).fetchone()
        if row is None:
            return None, None, []
        part, failures = row
        return part, requests.load(conn, config, account, job, token, part, now), json.loads(failures)
    finally:
        conn.close()


# A worker starts no call later than this before its send claim's deadline (`lease_until`), so `draining` turns false
# only once no call of the claim can still start.
SEND_MARGIN_MS = 60_000


def _defer(conn, ticket, now, state):
    account, job, token = ticket
    changed = conn.execute(
        "UPDATE first_recap_job AS j SET state=CASE WHEN stop_requested=1 THEN 'cancelled' ELSE 'queued' END,"
        "cancelled_before_send=CASE WHEN stop_requested=1 THEN NOT "
        + jobs._HAS_REPLY + " ELSE cancelled_before_send END,resolution=CASE WHEN stop_requested=1 AND "
        + jobs._HAS_REPLY + " THEN 'send_unconfirmed' ELSE resolution END,not_before=?,lease_token=NULL,lease_until=NULL "
        'WHERE account_id=? AND job_id=? AND lease_token=? AND state=?',
        (now + BACKOFF_MS, account, job, token, state)).rowcount
    if changed:
        if state == 'sending':
            conn.execute('UPDATE first_recap_request SET approved_attempt=MAX(0,json_array_length(account_failures)-1) '
                         'WHERE account_id=? AND job_id=?', (account, job))
        jobs._event(conn, account, job, now)


def _lost(conn, ticket, now):
    account, job, token = ticket
    if conn.execute(
        "UPDATE first_recap_job SET state='uncertain',lease_until=? "
        "WHERE account_id=? AND job_id=? AND lease_token=? AND state='sending'",
        (now, account, job, token)).rowcount:
        jobs.purge_uncertain_live_requests(conn, account, job)
        jobs._event(conn, account, job, now)
        wake.enqueue(conn, account, now)


def _settle_reply(conn, config, ticket, part, reply, now, failures, refused):
    account, job, token = ticket
    eligible = conn.execute(
        "SELECT request_parts,stop_requested FROM first_recap_job j WHERE account_id=? AND job_id=? AND lease_token=? "
        "AND state IN ('sending','uncertain')", ticket).fetchone()
    if eligible is None:
        return
    headers = dict(reply.headers)
    if failures:
        headers['X-Recap-Previous-Accounts'] = json.dumps(failures, separators=(',', ':'))
    packed = json.dumps({'status': reply.status, 'headers': headers,
                         'body': base64.b64encode(reply.body).decode('ascii')}, separators=(',', ':')).encode()
    cipher = keys.account_key(conn, config, account, now_ms=now)
    conn.execute('INSERT INTO first_recap_reply(account_id,job_id,part,result,provider_refused) VALUES(?,?,?,?,?)',
                 (account, job, part, store.seal(cipher, requests._reply_id(account, job, part), packed), int(refused)))
    conn.execute('DELETE FROM first_recap_request WHERE account_id=? AND job_id=? AND part=?', (account, job, part))
    count = conn.execute('SELECT COUNT(*) FROM first_recap_reply WHERE account_id=? AND job_id=?', (account, job)).fetchone()[0]
    if count == eligible[0]:
        refused_count = conn.execute('SELECT COUNT(*) FROM first_recap_reply WHERE account_id=? AND job_id=? '
                                     'AND provider_refused=1', (account, job)).fetchone()[0]
        if refused_count == eligible[0]:
            conn.execute('UPDATE first_recap_job SET provider_refused=1 WHERE account_id=? AND job_id=?', (account, job))
        manifest = json.dumps({'parts': eligible[0]}).encode()
        if not jobs.complete(conn, config, account, job, token, manifest, now):
            raise RuntimeError('first recap did not commit')
    elif eligible[1] or conn.execute('SELECT 1 FROM first_recap_job j WHERE account_id=? AND job_id=? AND '
                                    + jobs._CURRENT_WRITER, (account, job)).fetchone() is None:
        conn.execute("UPDATE first_recap_job SET state='cancelled',resolution='send_unconfirmed',"
                     "cancelled_before_send=0,lease_token=NULL,lease_until=NULL WHERE account_id=? AND job_id=?",
                     (account, job))
        jobs._event(conn, account, job, now)
        wake.enqueue(conn, account, now)
    else:
        conn.execute("UPDATE first_recap_job SET state='queued',lease_token=NULL,lease_until=NULL WHERE account_id=? AND job_id=?",
                     (account, job))
        jobs._event(conn, account, job, now)
        wake.enqueue(conn, account, now)


def _recover_batch(config, clock, client):
    now = clock.now_ms()
    with _tx(config) as conn:
        jobs.settle_expired_sends(conn, now)
        row = conn.execute(
            "SELECT j.account_id,j.job_id,j.lease_token,r.batch_started_at FROM first_recap_job j "
            "JOIN first_recap_request r USING(account_id,job_id) WHERE j.state='uncertain' "
            "AND j.not_before<=? AND r.batch_started_at IS NOT NULL AND " + jobs.pilot_sql('j.account_id') + " "
            'ORDER BY j.not_before,j.created_at LIMIT 1', (now, *jobs.pilot_args(config))).fetchone()
        if row is None:
            return False
        account, job, token, started_at = row
        conn.execute('UPDATE first_recap_job SET not_before=? WHERE account_id=? AND job_id=?',
                     (now + BATCH_PROBE_MS, account, job))

    conn = db.connect(config.database_path, busy_timeout_ms=config.busy_timeout_ms)
    try:
        prepared = requests.load(conn, config, account, job, token, 1, now, recovery=True)
    except (FileNotFoundError, store.Unreadable):
        return True
    finally:
        conn.close()
    if prepared is None:
        return True
    reply = batches.find(client, prepared, started_at)
    if reply is not None:
        with _tx(config) as conn:
            _settle_reply(conn, config, (account, job, token), 1, reply, clock.now_ms(), [], False)
        requests.purge_terminal(config, clock.now_ms(), account, job)
    else:
        with _tx(config) as conn:
            conn.execute("UPDATE first_recap_request SET batch_checked_at=? WHERE account_id=? AND job_id=? AND part=1",
                         (clock.now_ms(), account, job))
    return True


def _received_id(account, job, part):
    return {**requests._reply_id(account, job, part), 'kind': 'first_recap_received'}


def _record_received(conn, config, ticket, part, reply, now, *, provider, batch, named, has_next, failures):
    account, job, token = ticket
    row = conn.execute("SELECT 1 FROM first_recap_job WHERE account_id=? AND job_id=? AND lease_token=? "
                       "AND state IN ('sending','uncertain')", ticket).fetchone()
    if row is None:
        return False
    packed = json.dumps({'provider': provider, 'batch': batch, 'named': named, 'has_next': has_next, 'failures': failures,
                         'status': reply.status, 'headers': reply.headers, 'body': base64.b64encode(reply.body).decode('ascii')},
                        separators=(',', ':')).encode()
    cipher = keys.account_key(conn, config, account, now_ms=now)
    conn.execute('INSERT INTO first_recap_received(account_id,job_id,part,result,received_at) VALUES(?,?,?,?,?)',
                 (account, job, part, store.seal(cipher, _received_id(account, job, part), packed), now))
    return True


def _finish_received(config, clock):
    with _tx(config) as conn:
        row = conn.execute("SELECT r.account_id,r.job_id,j.lease_token,r.part,r.result FROM first_recap_received r "
                           "JOIN first_recap_job j USING(account_id,job_id) WHERE " + jobs.pilot_sql('r.account_id') + " "
                           "ORDER BY r.received_at,r.job_id LIMIT 1", jobs.pilot_args(config)).fetchone()
        if row is None:
            return None
        account, job, token, part, sealed = row
        ticket = (account, job, token)
        now = clock.now_ms()
        cipher = keys.account_key(conn, config, account, create=False)
        saved = json.loads(store.open_sealed(cipher, _received_id(account, job, part), sealed))
        reply = requests.Reply(saved['status'], saved['headers'], base64.b64decode(saved['body']))
        if saved['batch'] and not batches.received_creation(reply):
            _lost(conn, ticket, now)
        else:
            failure = requests.account_failure(saved['provider'], reply) if saved['named'] else None
            refused_create = saved['batch'] and 400 <= reply.status < 500
            if failure and saved['has_next']:
                moved = conn.execute("UPDATE first_recap_job AS j SET state='queued',lease_token=NULL,lease_until=NULL "
                                     "WHERE account_id=? AND job_id=? AND lease_token=? AND state='sending' AND stop_requested=0 AND "
                                     + jobs._CURRENT_WRITER, ticket).rowcount
                if moved:
                    failures = saved['failures'] + [[reply.headers['X-Recap-Account'], failure]]
                    conn.execute('UPDATE first_recap_request SET account_failures=? WHERE account_id=? AND job_id=? AND part=?',
                                 (json.dumps(failures), account, job, part))
                    jobs._event(conn, account, job, now)
                else:
                    _settle_reply(conn, config, ticket, part, reply, now, saved['failures'], True)
            else:
                _settle_reply(conn, config, ticket, part, reply, now, saved['failures'], failure is not None or refused_create)
        conn.execute('DELETE FROM first_recap_received WHERE account_id=? AND job_id=?', (account, job))
        return account, job


def run_one(config, clock, client, disk, *, checkpoint=lambda _: None):
    """Run at most one pre-approved part."""
    if not jobs.pilot_accounts(config):
        return False
    received = _finish_received(config, clock)
    if received is not None:
        requests.purge_terminal(config, clock.now_ms(), *received)
        return True
    try:
        disk.check()
    except Failure:
        return False
    if _recover_batch(config, clock, client):
        return True
    scope = jobs.pilot_scope(config)
    if not config.first_recap_dispatch_enabled or scope is None:
        return False
    with _tx(config) as conn:
        if not jobs.sends_announced(conn, scope):
            return False
        ticket = jobs.claim(conn, clock.now_ms(), require_requests=True, accounts=jobs.pilot_accounts(config))
    if ticket is None:
        return False
    checkpoint('claimed')
    try:
        part, prepared, failures = _work(config, ticket, clock.now_ms())
    except (FileNotFoundError, store.Unreadable):
        prepared = None
    if prepared is None:
        # A server Restore intentionally omits request files. Never send a different body in their place.
        with _tx(config) as conn:
            jobs.cancel_claim_for_missing_request(conn, *ticket, clock.now_ms())
        requests.purge_terminal(config, clock.now_ms(), *ticket[:2])
        return True
    if not requests.transcript_only(prepared.body):
        # Stored by an older server before only transcripts were accepted at upload: never sent.
        with _tx(config) as conn:
            jobs.cancel_claim_refused_before_send(conn, *ticket, clock.now_ms())
        requests.purge_terminal(config, clock.now_ms(), *ticket[:2])
        return True
    with _tx(config) as conn:
        try:
            disk.check()
        except Failure:
            _defer(conn, ticket, clock.now_ms(), 'claimed')
            return True
        now = clock.now_ms()
        if not jobs.start_send(conn, *ticket, now, scope=scope):
            # Off, cancelled, expired or no longer this lease's: back to the queue unsent (or cancelled before send).
            _defer(conn, ticket, now, 'claimed')
            return True
        deadline = conn.execute('SELECT lease_until FROM first_recap_job WHERE account_id=? AND job_id=?',
                                ticket[:2]).fetchone()[0] - SEND_MARGIN_MS
    checkpoint('send_started')
    try:
        attempt = prepared.for_attempt(len(failures))
        if clock.now_ms() >= deadline:
            # This process stalled after its claim (suspended, starved) past the claim's deadline: nothing is sent.
            raise requests.NotSent()
        reply = requests.send(client, attempt)
    except requests.NotSent:
        with _tx(config) as conn:
            _defer(conn, ticket, clock.now_ms(), 'sending')
    except requests.SendUnconfirmed:
        with _tx(config) as conn:
            _lost(conn, ticket, clock.now_ms())
    else:
        checkpoint('provider_replied')
        with _tx(config) as conn:
            recorded = _record_received(conn, config, ticket, part, reply, clock.now_ms(),
                                        provider=prepared.provider, batch=prepared.endpoint == requests.ANTHROPIC_BATCH_CREATE,
                                        named=attempt.account is not None, has_next=len(failures) < len(prepared.alternates),
                                        failures=failures)
        if recorded:
            checkpoint('reply_received')
            _finish_received(config, clock)
            checkpoint('reply_settled')
    requests.purge_terminal(config, clock.now_ms(), *ticket[:2])
    return True


def main():
    # Run as its own process on the internal proxy network. No direct outbound connection is available.
    config = Config.from_env()
    proxy = os.environ.get('RECAP_FIRST_RECAP_EGRESS')
    disk = capacity.data_volume(config)
    os.nice(19)
    stopping = False

    def stop(_signum, _frame):
        nonlocal stopping
        stopping = True

    signal.signal(signal.SIGTERM, stop)
    signal.signal(signal.SIGINT, stop)
    jobs.maintain(config, clocks.SYSTEM.now_ms(), startup=True)
    requests.maintain(config, clocks.SYSTEM.now_ms())
    with requests.provider_client(proxy) as client:
        while not stopping:
            try:
                if run_one(config, clocks.SYSTEM, client, disk):
                    continue
            except Exception as error:  # A failed turn never prints provider content, URLs or credentials.
                LOG.error('first-recap worker turn failed: %s', type(error).__name__)
            if not stopping:
                time.sleep(2)


if __name__ == '__main__':
    main()
