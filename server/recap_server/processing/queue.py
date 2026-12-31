"""Cloud processing jobs: states, leases, the fair pick, retries and the job event feed (contract sections 2.1 to 2.5).

Every function runs inside its caller's `BEGIN IMMEDIATE` transaction (`ctx.run` in the API, the worker's own short
transactions in 1.4) and never commits. Every query on account data names `account_id`. Two reads span accounts on
purpose, and each says so in its SQL with `/* all accounts: ids only */`: the fair pick's scan for accounts with a
runnable job, `recover_running`'s scan for jobs left running, and `status`'s "is anything running". They return ids
only; the work that follows names the account. `processing_worker_state` holds no account data; the worker (1.4)
writes it, and this module writes only its `last_account` (the fair pick, 2.3 step 3).

Leases (2.2), exactly:
- at upload complete (K) a `process` job gets `lease_expires_at = K + 30 min` (`LEASE_AT_UPLOAD_MS`);
- `start` sets `max(lease_expires_at, now + 10 min)`; `renew_lease` sets `now + 10 min`, only while `running`;
- a queued job's lease is never renewed;
- `start` and `store_result` each check the state in their own transaction, so a job released meanwhile is never started
  and stores no result (its audio stays).
The phone's own rules (15 minutes unreachable, lease + 60 s, failed, mode change) end in `release`, which answers
`leased` only for a running job whose lease is still live by the server's clock when the reason is `lease-expired`.

States are the contract's (2.1) plus `retry_wait`: in Server only, a job that has
used its five non-audio attempts waits there, open and runnable again at `not_before` (at most an hour away), for as
long as it takes; `requeue` makes it runnable now, and `release` takes it back like any open job. Only an audio
failure is terminal, in every mode (and `clock-mismatch`, which 1.4 finds before any model runs).

"Result ready": the worker transitions return the job's new state; when it is `done` or `failed` the worker commits
and then wakes the phone with the existing silent push (`push.APNs`, a no-op until APNs is configured). Push is a
hint; the event feed is the truth.
"""
import json
import logging
import uuid

LOG = logging.getLogger(__name__)

MINUTE_MS = 60_000
LEASE_AT_UPLOAD_MS = 30 * MINUTE_MS
LEASE_RUNNING_MS = 10 * MINUTE_MS
HEARTBEAT_DEAD_MS = 3 * MINUTE_MS
AUDIO_ATTEMPTS = 3
OTHER_ATTEMPTS = 5
ESTIMATE_SAMPLE = 20

OPEN = ('queued', 'running', 'retry_wait')
RUNNABLE = ('queued', 'retry_wait')  # with `not_before <= now`
TERMINAL = ('done', 'failed', 'released', 'cancelled')
STATES = OPEN + TERMINAL
KINDS = ('process', 'improve')
RELEASE_REASONS = ('unreachable', 'lease-expired', 'failed', 'mode-change')
AUDIO_ERRORS = ('audio-unreadable', 'unsupported-codec')
ERRORS = AUDIO_ERRORS + ('stuck', 'cancelled', 'clock-mismatch', 'audio-too-long')  # additive codes

_JOB_COLUMNS = ('job_id, account_id, segment_uid, upload_id, generation, kind, state, error, attempts_audio, '
                'attempts_other, not_before, lease_expires_at, heartbeat_at, created_at, started_at, finished_at, '
                'hosted_pause_error, hosted_pause_reset_at')
_JOB_FIELDS = [name.strip() for name in _JOB_COLUMNS.split(',')]


def backoff_ms(n):
    """`min(2^n, 60)` minutes (2.4)."""
    return min(2 ** max(n, 0), 60) * MINUTE_MS


class JobRow(dict):
    """A job row whose fields read as keys or as attributes (1.4's worker reads `job.job_id`, `job.account_id`)."""

    def __getattr__(self, name):
        try:
            return self[name]
        except KeyError:
            raise AttributeError(name) from None


def _job(row):
    return None if row is None else JobRow(zip(_JOB_FIELDS, row))


def get(conn, account_id, job_id):
    return _job(conn.execute('SELECT ' + _JOB_COLUMNS + ' FROM processing_job WHERE account_id = ? AND job_id = ?',
                             (account_id, job_id)).fetchone())


def segment_jobs(conn, account_id, segment_uid):
    return [_job(row) for row in conn.execute(
        'SELECT ' + _JOB_COLUMNS + ' FROM processing_job WHERE account_id = ? AND segment_uid = ? '
        'ORDER BY created_at, job_id', (account_id, segment_uid))]


def open_jobs(conn, account_id, segment_uid):
    return [job for job in segment_jobs(conn, account_id, segment_uid) if job['state'] in OPEN]


def view(job):
    """The job as the phone sees it (2.5)."""
    out = {'job_id': job['job_id'], 'segment_uid': job['segment_uid'], 'kind': job['kind'], 'state': job['state'],
           'error': job['error'], 'lease_expires_at': job['lease_expires_at']}
    if job['state'] in RUNNABLE:
        out['retry_at'] = job['not_before'] if job['not_before'] else None
    if job['hosted_pause_error'] is not None:
        out['hosted_pause'] = {'error': job['hosted_pause_error'], 'reset_at_ms': job['hosted_pause_reset_at']}
    return out


def _event(conn, account_id, job_id, state, now_ms):
    """Appends `(account_id, seq)` for a state change, in the transaction that made it (5.4)."""
    seq = conn.execute('SELECT coalesce(max(seq), 0) + 1 FROM processing_job_event WHERE account_id = ?',
                       (account_id,)).fetchone()[0]
    conn.execute('INSERT INTO processing_job_event(account_id, seq, job_id, state, at) VALUES (?, ?, ?, ?, ?)',
                 (account_id, seq, job_id, state, now_ms))
    row = conn.execute('SELECT storage_account_id FROM hosted_enrollment WHERE account_id = ?',
                       (account_id,)).fetchone()
    if row is not None and row[0] is not None:
        scope = row[0]
        mirrored = conn.execute('SELECT coalesce(max(seq), 0) + 1 FROM processing_job_event WHERE account_id = ?',
                                (scope,)).fetchone()[0]
        conn.execute('INSERT INTO processing_job_event(account_id, seq, job_id, state, at) VALUES (?, ?, ?, ?, ?)',
                     (scope, mirrored, job_id, state, now_ms))
    return seq


def _move(conn, account_id, job_id, state, now_ms, *, expect=OPEN, error=None, finished=False, **columns):
    """One guarded state change and its event. False (and nothing written) when the job is not in `expect`."""
    sets = ['state = ?', 'error = ?'] + [name + ' = ?' for name in columns]
    values = [state, error] + list(columns.values())
    if state != 'retry_wait' or 'hosted_pause_error' not in columns:
        sets += ['hosted_pause_error = ?', 'hosted_pause_reset_at = ?']
        values += [None, None]
    if finished:
        sets.append('finished_at = ?')
        values.append(now_ms)
    marks = ', '.join('?' for _ in expect)
    changed = conn.execute('UPDATE processing_job SET ' + ', '.join(sets) +
                           ' WHERE account_id = ? AND job_id = ? AND state IN (' + marks + ')',
                           (*values, account_id, job_id, *expect)).rowcount
    if changed != 1:
        return False
    if state in TERMINAL:
        # Its saved speech (worker, migration 034) is reused only by a later run of the same job: none will come.
        conn.execute('DELETE FROM processing_speech WHERE account_id = ? AND job_id = ?', (account_id, job_id))
    _event(conn, account_id, job_id, state, now_ms)
    return True


def create(conn, account_id, segment_uid, upload_id, generation, kind, *, lease_expires_at, now_ms):
    """A new queued job. The caller has made sure no open job of this kind exists for the segment (the unique index
    `processing_job_one_open` would refuse a second)."""
    if kind not in KINDS:
        raise ValueError('unknown job kind')
    job_id = str(uuid.uuid4())
    conn.execute('INSERT INTO processing_job(job_id, account_id, segment_uid, upload_id, generation, kind, state, '
                 'not_before, lease_expires_at, created_at) VALUES (?, ?, ?, ?, ?, ?, ?, 0, ?, ?)',
                 (job_id, account_id, segment_uid, upload_id, generation, kind, 'queued', lease_expires_at, now_ms))
    _event(conn, account_id, job_id, 'queued', now_ms)
    return get(conn, account_id, job_id)


def cancel_open(conn, account_id, segment_uid, now_ms):
    """Every open job of the segment becomes `cancelled` (a new audio version, a whole-segment delete). Returns them
    as they were."""
    jobs = open_jobs(conn, account_id, segment_uid)
    for job in jobs:
        _move(conn, account_id, job['job_id'], 'cancelled', now_ms, error='cancelled', finished=True)
    return jobs


def replace_open(conn, account_id, segment_uid, upload_id, generation, now_ms, *, kinds=KINDS, lease_expires_at=None):
    """Cancels every open job of the segment and makes a queued one of the same kind on `generation` (1.4 step 3,
    6.1 step 3) for each kind in `kinds`. A replacement keeps the old job's lease unless `lease_expires_at` is given,
    so a server-side rewrite never extends the server's claim on the segment. Returns the new jobs."""
    made = []
    for job in cancel_open(conn, account_id, segment_uid, now_ms):
        if job['kind'] in kinds:
            lease = job['lease_expires_at'] if lease_expires_at is None else lease_expires_at
            made.append(create(conn, account_id, segment_uid, upload_id, generation, job['kind'],
                               lease_expires_at=lease, now_ms=now_ms))
    return made


def release(conn, account_id, job_id, reason, now_ms, *, hosted=False):
    """The phone takes the segment back (2.2). Returns `(outcome, job)`:
    - `not-found`: no such job in this account;
    - `done`: a result exists, the phone applies it instead (first finished wins);
    - `leased`: running, reason `lease-expired`, and the lease is still live by the server's clock (the worker renewed
      it); the phone waits for `lease_expires_at` and asks again;
    - `released`: the job is now `released` (or already was, or had already ended `failed` or `cancelled`: taking
      back a job the server no longer works on is a no-op). The worker can no longer start it or store its result.
    Any other reason (`unreachable`, `failed`, `mode-change`) releases a running job at once: the phone is already
    processing, or the owner chose This iPhone only. A `failed` release cannot take back a job held in a hosted pause:
    older fallback clients release every `retry_wait` job automatically, which must not abandon hosted audio."""
    if reason not in RELEASE_REASONS:
        raise ValueError('unknown release reason')
    job = get(conn, account_id, job_id)
    if job is None:
        return 'not-found', None
    if job['state'] == 'done':
        return 'done', job
    if hosted and reason == 'lease-expired' and (
            job['hosted_pause_error'] is not None or job['error'] == 'audio-too-long'):
        return 'leased', job
    if job['state'] in TERMINAL:
        return 'released', job
    if job['hosted_pause_error'] is not None and reason == 'failed':
        return 'leased', job
    if job['state'] == 'running' and reason == 'lease-expired' and job['lease_expires_at'] > now_ms:
        return 'leased', job
    _move(conn, account_id, job_id, 'released', now_ms, finished=True)
    return 'released', get(conn, account_id, job_id)


def release_all(conn, account_id, now_ms):
    """Mode This iPhone only (7.1): every open job of the account is released. Returns how many."""
    ids = [row[0] for row in conn.execute(
        "SELECT job_id FROM processing_job WHERE account_id = ? AND state IN ('queued', 'running', 'retry_wait') "
        'ORDER BY created_at, job_id', (account_id,))]
    for job_id in ids:
        _move(conn, account_id, job_id, 'released', now_ms, finished=True)
    return len(ids)


# -- The worker's side: exactly the names 1.4's `worker.ModuleBackend` calls. -------------------------------------
# Every transition acts only on a job still `running` and returns the job's state afterwards. None of them writes
# `processing_worker_state` (the worker owns it, except `last_account`, the fair pick's own step 3) or sends a push
# (the worker does, after commit, for `done` and `failed`).

def _worker_state(conn):
    row = conn.execute('SELECT last_account, heartbeat_at, paused_until, consecutive_failures '
                       'FROM processing_worker_state WHERE one = 1').fetchone()
    return dict(zip(('last_account', 'heartbeat_at', 'paused_until', 'consecutive_failures'), row))


def _next_in_account(conn, account_id, now_ms):
    """Within one account (2.3 step 2): `process` jobs before `improve`; then segment `start_ms`, oldest first, then
    `job_id`. Oldest first because the phone closes a conversation only once every recording before its end is
    transcribed. An older queued segment can hold up that conversation even if a newer one finishes first."""
    row = conn.execute(
        'SELECT j.job_id FROM processing_job j JOIN processing_segment s '
        'ON s.account_id = j.account_id AND s.segment_uid = j.segment_uid '
        "WHERE j.account_id = ? AND j.state IN ('queued', 'retry_wait') AND j.not_before <= ? AND s.tier = 'hot' "
        "ORDER BY CASE WHEN j.kind = 'improve' THEN 1 ELSE 0 END, s.start_ms, j.job_id "
        'LIMIT 1', (account_id, now_ms)).fetchone()
    return None if row is None else get(conn, account_id, row[0])


def pick(conn, now_ms):
    """The fair pick (2.3), in the caller's `BEGIN IMMEDIATE`: the accounts with a runnable job in `account_id` order,
    starting after `last_account` and wrapping, so one account's backlog delays the other by at most one segment.
    Sets `last_account`. Returns the job (not yet started) or None. A job whose segment row is gone is never runnable
    (a whole-segment delete cancels it in the same transaction)."""
    accounts = [row[0] for row in conn.execute(
        '/* all accounts: ids only */ SELECT DISTINCT j.account_id FROM processing_job j '
        "WHERE j.state IN ('queued', 'retry_wait') AND j.not_before <= ? AND EXISTS (SELECT 1 FROM processing_segment s "
        "WHERE s.account_id = j.account_id AND s.segment_uid = j.segment_uid AND s.tier = 'hot') "
        'ORDER BY j.account_id', (now_ms,))]
    if not accounts:
        return None
    last = _worker_state(conn)['last_account']
    after = [a for a in accounts if last is not None and a > last]
    for account_id in after + [a for a in accounts if a not in after]:
        job = _next_in_account(conn, account_id, now_ms)
        if job is not None:
            conn.execute('UPDATE processing_worker_state SET last_account = ? WHERE one = 1', (account_id,))
            return job
    return None


def start(conn, account_id, job_id, now_ms):
    """`queued` (or a due `retry_wait`) to `running`: `lease_expires_at = max(lease, now + 10 min)`, heartbeat now.
    False when the job is not runnable any more (released, cancelled): the worker never starts it."""
    job = get(conn, account_id, job_id)
    if job is None or job['state'] not in RUNNABLE or job['not_before'] > now_ms:
        return False
    return _move(conn, account_id, job_id, 'running', now_ms, expect=RUNNABLE, started_at=now_ms,
                 heartbeat_at=now_ms, lease_expires_at=max(job['lease_expires_at'], now_ms + LEASE_RUNNING_MS))


def claim_next(conn, now_ms):
    """Pick and start in one transaction: the running job (fields read as keys or attributes), or None while nothing
    is runnable. The pause after worker failures is the worker's; a paused worker does not call this, and this also
    returns None before `paused_until`."""
    state = _worker_state(conn)
    if state['paused_until'] is not None and state['paused_until'] > now_ms:
        return None
    job = pick(conn, now_ms)
    if job is None or not start(conn, job['account_id'], job['job_id'], now_ms):
        return None
    return get(conn, job['account_id'], job['job_id'])


def renew_lease(conn, account_id, job_id, now_ms):
    """Every 60 s while running: `lease_expires_at = now + 10 min` and the job's heartbeat. Returns the state: not
    `running` means the phone released it (or it was cancelled), and the worker stores nothing."""
    conn.execute("UPDATE processing_job SET lease_expires_at = ?, heartbeat_at = ? "
                 "WHERE account_id = ? AND job_id = ? AND state = 'running'",
                 (now_ms + LEASE_RUNNING_MS, now_ms, account_id, job_id))
    job = get(conn, account_id, job_id)
    return None if job is None else job['state']


def store_result(conn, account_id, job_id, sealed_body, now_ms, *, result_format=1, config=None):
    """Stores a sealed result body and marks the job `done`, only if it is still `running` in this transaction (2.2:
    a job released meanwhile stores nothing; its audio stays). True when stored. No push: the worker sends it."""
    job = get(conn, account_id, job_id)
    if job is None or job['state'] != 'running':
        return False
    if config is not None:
        # A Forget can commit after the worker read the segment but before this transaction. Reapply every current
        # tombstone at the last possible point, so a late result can never resurrect forgotten turns.
        from . import forget, keys
        cipher = keys.account_key(conn, config, account_id, create=False)
        ranges = conn.execute('SELECT start_ms, end_ms FROM processing_forget WHERE account_id = ? AND segment_uid = ?',
                              (account_id, job['segment_uid'])).fetchall()
        if cipher is not None and ranges:
            body, _changed = forget.filter_result(json.loads(cipher.decrypt(sealed_body)), [tuple(r) for r in ranges])
            sealed_body = cipher.encrypt(json.dumps(body, separators=(',', ':')).encode())
    conn.execute('INSERT INTO processing_result(job_id, account_id, segment_uid, format, body, created_at) '
                 'VALUES (?, ?, ?, ?, ?, ?)', (job_id, account_id, job['segment_uid'], result_format, sealed_body,
                                               now_ms))
    return _move(conn, account_id, job_id, 'done', now_ms, expect=('running',), finished=True)


def _state(conn, account_id, job_id):
    job = get(conn, account_id, job_id)
    return None if job is None else job['state']


def charge_audio(conn, account_id, job_id, code, now_ms):
    """The segment's own bytes could not be read (2.4 row 1): charged to `attempts_audio`, retried at once, `failed`
    with `code` (an audio code, `audio-unreadable` or `unsupported-codec`) at the third, in every mode."""
    if code not in AUDIO_ERRORS:
        raise ValueError('not an audio error code')
    job = get(conn, account_id, job_id)
    if job is None or job['state'] != 'running':
        return _state(conn, account_id, job_id)
    attempts = job['attempts_audio'] + 1
    if attempts >= AUDIO_ATTEMPTS:
        _move(conn, account_id, job_id, 'failed', now_ms, expect=('running',), error=code, finished=True,
              attempts_audio=attempts)
    else:
        _move(conn, account_id, job_id, 'queued', now_ms, expect=('running',), attempts_audio=attempts,
              not_before=now_ms, heartbeat_at=None)
    return _state(conn, account_id, job_id)


def charge_audio_open(conn, account_id, job_id, code, now_ms):
    """Charge unreadable audio discovered by API hydration before the job can be claimed."""
    if code not in AUDIO_ERRORS:
        raise ValueError('not an audio error code')
    job = get(conn, account_id, job_id)
    if job is None or job['state'] not in RUNNABLE:
        return _state(conn, account_id, job_id)
    attempts = job['attempts_audio'] + 1
    if attempts >= AUDIO_ATTEMPTS:
        _move(conn, account_id, job_id, 'failed', now_ms, expect=RUNNABLE, error=code, finished=True,
              attempts_audio=attempts)
    else:
        conn.execute('UPDATE processing_job SET attempts_audio = ?, not_before = ? WHERE account_id = ? AND job_id = ?',
                     (attempts, now_ms, account_id, job_id))
    return _state(conn, account_id, job_id)


def mode(conn, account_id):
    """The account's "Where Recap does its work" as the phone mirrored it (7.1); `iphone` until it has."""
    row = conn.execute('SELECT mode FROM processing_settings WHERE account_id = ?', (account_id,)).fetchone()
    return 'iphone' if row is None else row[0]


def charge_other(conn, account_id, job_id, now_ms):
    """A dead heartbeat, the 30-minute wall limit, or anything else raised inside one job after the models loaded
    (2.4 rows 3 and 4): charged to `attempts_other`, back to queued with `not_before = now + min(2^n, 60) min`.
    At the fifth: in Server only, a non-audio failure is never terminal, so the job
    goes to `retry_wait` with the same backoff, capped at an hour, and is retried for as long as it takes (the phone
    can ask for it now with `requeue`); in any other mode it is `failed` with `stuck` and the phone takes it back."""
    job = get(conn, account_id, job_id)
    if job is None or job['state'] != 'running':
        return _state(conn, account_id, job_id)
    attempts = job['attempts_other'] + 1
    if attempts < OTHER_ATTEMPTS:
        _move(conn, account_id, job_id, 'queued', now_ms, expect=('running',), attempts_other=attempts,
              not_before=now_ms + backoff_ms(attempts), heartbeat_at=None)
    elif mode(conn, account_id) == 'server_only':
        _move(conn, account_id, job_id, 'retry_wait', now_ms, expect=('running',), error='stuck',
              attempts_other=attempts, not_before=now_ms + backoff_ms(attempts), heartbeat_at=None)
    else:
        _move(conn, account_id, job_id, 'failed', now_ms, expect=('running',), error='stuck', finished=True,
              attempts_other=attempts)
    return _state(conn, account_id, job_id)


HOSTED_PAUSE_ERRORS = ('quota-exceeded', 'hosted-disabled', 'spending-paused')
HOSTED_RECHECK_MS = 5 * MINUTE_MS


def hosted_pause(conn, account_id, job_id, error, reset_at_ms, now_ms):
    """A hosted audio stop moves a running job to retry_wait with additive pause metadata; audio stays intact."""
    if error not in HOSTED_PAUSE_ERRORS:
        raise ValueError('unknown hosted pause code')
    job = get(conn, account_id, job_id)
    if job is None or job['state'] != 'running':
        return _state(conn, account_id, job_id)
    if reset_at_ms is not None and type(reset_at_ms) is not int:
        raise ValueError('reset_at_ms')
    wait = reset_at_ms if reset_at_ms is not None else now_ms + HOSTED_RECHECK_MS
    _move(conn, account_id, job_id, 'retry_wait', now_ms, expect=('running',), error=error,
          not_before=max(now_ms, wait), heartbeat_at=None, hosted_pause_error=error,
          hosted_pause_reset_at=reset_at_ms)
    return _state(conn, account_id, job_id)


def fail_job(conn, account_id, job_id, code, now_ms):
    """`failed` at once with `code` (`clock-mismatch`: the reader's span differs from the upload manifest, found
    before any model ran)."""
    if code not in ERRORS:
        raise ValueError('unknown error code')
    _move(conn, account_id, job_id, 'failed', now_ms, expect=('running',), error=code, finished=True)
    return _state(conn, account_id, job_id)


def recover_running(conn, now_ms, *, charge):
    """Every job left `running` (one worker only, so its runner is gone): with `charge`, at the worker's start (a
    dead heartbeat, 2.4 row 3), through `charge_other`; without, after a worker failure or shutdown (2.4 row 2), back
    to queued uncharged. Returns their job ids."""
    rows = conn.execute("/* all accounts: ids only */ SELECT account_id, job_id FROM processing_job "
                        "WHERE state = 'running' ORDER BY account_id, job_id").fetchall()
    for account_id, job_id in rows:
        if charge:
            charge_other(conn, account_id, job_id, now_ms)
        else:
            _move(conn, account_id, job_id, 'queued', now_ms, expect=('running',), heartbeat_at=None)
    return [job_id for _, job_id in rows]


def requeue(conn, account_id, job_id, now_ms):
    """The phone asks for a waiting job to be tried now: `retry_wait` (or a queued job held by its backoff) becomes
    `queued` with `not_before = now`. Returns `(outcome, job)`: `requeued`, `running` (already being worked on,
    unchanged), `done`, `ended` (failed, released or cancelled: nothing to retry) or `not-found`."""
    job = get(conn, account_id, job_id)
    if job is None:
        return 'not-found', None
    if job['state'] == 'running':
        return 'running', job
    if job['state'] == 'done':
        return 'done', job
    if job['state'] not in RUNNABLE:
        return 'ended', job
    if job['hosted_pause_error'] is not None and job['hosted_pause_reset_at'] is not None \
            and job['hosted_pause_reset_at'] > now_ms:
        return 'requeued', job  # cannot run before the pause resets
    _move(conn, account_id, job_id, 'queued', now_ms, expect=RUNNABLE, not_before=now_ms)
    return 'requeued', get(conn, account_id, job_id)


# -- What the phone reads (2.5). -----------------------------------------------------------------------------------

def events(conn, account_id, after, limit, *, fallback_account=None):
    """`(jobs, cursor, more)`: the account's jobs that changed after `after`, one entry per job at its last change in
    this page, with its current state. `cursor` is the last `seq` read."""
    rows = conn.execute('SELECT seq, job_id FROM processing_job_event WHERE account_id = ? AND seq > ? '
                        'ORDER BY seq LIMIT ?', (account_id, after, limit + 1)).fetchall()
    more = len(rows) > limit
    rows = rows[:limit]
    last_seq = {}
    for seq, job_id in rows:
        last_seq[job_id] = seq
    jobs = []
    for job_id, seq in sorted(last_seq.items(), key=lambda item: item[1]):
        job = get(conn, account_id, job_id)
        if job is None and fallback_account is not None:
            job = get(conn, fallback_account, job_id)
        if job is not None:
            jobs.append({**view(job), 'seq': seq})
    return jobs, (rows[-1][0] if rows else after), more


def status(conn, account_id, now_ms):
    """`{worker, waiting, retrying, reason, estimated_wait_ms}` (2.5). Only this account's numbers: `waiting` is its
    jobs not yet started (`queued` and `retry_wait`), `retrying` those in `retry_wait`, and the estimate its own recent
    mean job time times its own queue. `reason` says why its work waits: `worker-down`, `paused`, `retrying` (a job
    failed and waits for its next try), `queued`, or null when nothing waits. The worker's state is shared and names
    no account."""
    state = _worker_state(conn)
    if state['heartbeat_at'] is None or now_ms - state['heartbeat_at'] > HEARTBEAT_DEAD_MS:
        worker = 'down'
    elif state['paused_until'] is not None and state['paused_until'] > now_ms:
        worker = 'paused'
    elif conn.execute("/* all accounts: ids only */ SELECT 1 FROM processing_job WHERE state = 'running' "
                      'LIMIT 1').fetchone() is not None:
        worker = 'running'
    else:
        worker = 'idle'
    waiting, retrying = conn.execute(
        "SELECT count(*), coalesce(sum(state = 'retry_wait'), 0) FROM processing_job WHERE account_id = ? "
        "AND state IN ('queued', 'retry_wait')", (account_id,)).fetchone()
    running = conn.execute("SELECT count(*) FROM processing_job WHERE account_id = ? AND state = 'running'",
                           (account_id,)).fetchone()[0]
    durations = [row[0] for row in conn.execute(
        "SELECT finished_at - started_at FROM processing_job WHERE account_id = ? AND state = 'done' "
        'AND started_at IS NOT NULL AND finished_at IS NOT NULL ORDER BY finished_at DESC LIMIT ?',
        (account_id, ESTIMATE_SAMPLE))]
    estimate = None
    if durations and waiting:
        estimate = int(sum(durations) / len(durations) * (waiting + running))
    reason = None
    if waiting or running:
        reason = {'down': 'worker-down', 'paused': 'paused'}.get(worker) or ('retrying' if retrying else 'queued')
    return {'worker': worker, 'waiting': waiting, 'retrying': retrying, 'reason': reason, 'estimated_wait_ms': estimate}
