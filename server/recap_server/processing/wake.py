"""Processing-done wakes: an outbox between the worker and the API (migration 025).

The worker runs with `network_mode: none` and no APNs settings, so it cannot push. When a job ends (`done` or
`failed`) it calls `enqueue` inside the same transaction that ends the job, so the wake is recorded exactly when the
outcome is. The API process, which has APNs, calls `drain` every `Config.wake_seconds`: it sends each due wake
through `push.APNs` and marks it sent.

- Dedupe: one row per account. Wakes asked for while one is pending, or while it is being sent, become one more
  push at most, never one each; and an account is woken at most once per `SPACING_MS`.
- Retry: a send that fails for a reason that can pass (a network error, APNs 429 or 5xx) is retried after
  `BACKOFF_MS`; one APNs refuses for this token (400, 403, 404, 410) is not retried.
- Cap: `MAX_ATTEMPTS` sends per wake, `MAX_AGE_MS` for a wake to get out, `BATCH` wakes per pass. A wake past its
  cap is dropped, which is safe: a push is only a hint, and the phone's poll cursor is the truth.

Nothing here touches the network itself; `drain` is given the sender. Logs carry counts only.
"""
import logging

from .. import db

LOG = logging.getLogger(__name__)

SPACING_MS = 10_000
BACKOFF_MS = (30_000, 120_000, 600_000, 1_800_000)
MAX_ATTEMPTS = len(BACKOFF_MS) + 1
MAX_AGE_MS = 6 * 3_600_000
BATCH = 50
PERMANENT_STATUSES = frozenset({400, 403, 404, 405, 410, 413})


def enqueue(conn, account_id, now_ms):
    """Records a wake for the account in the caller's open transaction. A failure here never undoes the caller's
    work: it is confined to a savepoint and logged, because the job's outcome matters and the push does not."""
    conn.execute('SAVEPOINT wake')
    try:
        # In an upsert, every column named on the right of SET is the row's value before the update.
        conn.execute(
            'INSERT INTO processing_wake(account_id, wanted, sent, queued_at, attempts, next_at) '
            'VALUES (?, 1, 0, ?, 0, ?) '
            'ON CONFLICT(account_id) DO UPDATE SET wanted = wanted + 1, '
            'queued_at = CASE WHEN wanted > sent THEN queued_at ELSE excluded.queued_at END, '
            'attempts = CASE WHEN wanted > sent THEN attempts ELSE 0 END, '
            'next_at = CASE WHEN wanted > sent THEN next_at '
            'ELSE MAX(excluded.next_at, COALESCE(sent_at, 0) + ?) END',
            (account_id, now_ms, now_ms, SPACING_MS))
    except Exception as error:
        if not conn.in_transaction:
            raise  # SQLite ended the caller's whole transaction (disk full, I/O): its own work is not saved either
        conn.execute('ROLLBACK TO wake')
        conn.execute('RELEASE wake')
        LOG.warning('wake not recorded: %s', type(error).__name__)
        return False
    conn.execute('RELEASE wake')
    return True


def _permanent(error):
    response = getattr(error, 'response', None)
    status = getattr(response, 'status_code', None)
    return status in PERMANENT_STATUSES


def drain(db_path, send, clock, *, busy_timeout_ms=db.BUSY_TIMEOUT_MS, limit=BATCH):
    """Sends the due wakes, oldest first, at most `limit`. `send(account_id)` raises on failure. Returns counts:
    sent, retry (will be tried again), dropped (past a cap or refused for good). The clock is read again after each
    send, so a slow batch never backdates a later account's spacing or backoff."""
    now_ms = clock.now_ms()
    conn = db.connect(db_path, busy_timeout_ms=busy_timeout_ms)
    try:
        due = conn.execute('SELECT account_id, wanted, attempts, queued_at FROM processing_wake '
                           'WHERE wanted > sent AND next_at <= ? ORDER BY next_at, account_id LIMIT ?',
                           (now_ms, limit)).fetchall()
    finally:
        conn.close()
    counts = {'sent': 0, 'retry': 0, 'dropped': 0}
    for account_id, wanted, attempts, queued_at in due:
        if now_ms - queued_at > MAX_AGE_MS:
            _settle(db_path, account_id, wanted, now_ms, busy_timeout_ms, sent=False)
            counts['dropped'] += 1
            continue
        try:
            send(account_id)
        except Exception as error:
            now_ms = clock.now_ms()
            attempts += 1
            if _permanent(error) or attempts >= MAX_ATTEMPTS:
                _settle(db_path, account_id, wanted, now_ms, busy_timeout_ms, sent=False)
                counts['dropped'] += 1
            else:
                with db.transaction(db_path, busy_timeout_ms=busy_timeout_ms) as tx:
                    tx.execute('UPDATE processing_wake SET attempts = ?, next_at = ? WHERE account_id = ?',
                               (attempts, now_ms + BACKOFF_MS[attempts - 1], account_id))
                counts['retry'] += 1
            LOG.warning('wake push failed: %s', type(error).__name__)
            continue
        now_ms = clock.now_ms()
        _settle(db_path, account_id, wanted, now_ms, busy_timeout_ms, sent=True)
        counts['sent'] += 1
    if any(counts.values()):
        LOG.info('wakes: %d sent, %d to retry, %d dropped', counts['sent'], counts['retry'], counts['dropped'])
    return counts


def _settle(db_path, account_id, wanted, now_ms, busy_timeout_ms, *, sent):
    """Marks the wakes up to `wanted` (the count read before sending) as handled. A wake asked for meanwhile stays
    pending, due no sooner than `SPACING_MS` after this one, with a fresh attempt count and age."""
    with db.transaction(db_path, busy_timeout_ms=busy_timeout_ms) as tx:
        tx.execute('UPDATE processing_wake SET sent = MAX(sent, ?), attempts = 0, queued_at = ?, next_at = ?, '
                   'sent_at = CASE WHEN ? THEN ? ELSE sent_at END WHERE account_id = ?',
                   (wanted, now_ms, now_ms + SPACING_MS, 1 if sent else 0, now_ms, account_id))
