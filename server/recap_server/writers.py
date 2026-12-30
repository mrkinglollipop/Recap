"""The writer role (addendum 0 item 8): one session per account may add and delete objects. The row is replaced on
assign. Accounts assign a created account's first session; me.py assigns on a claim behind fresh proof
(`POST /v1/me/writer`).

The check compares the calling session's id with the row. Nothing a request carries (a header, a query string, a body)
is ever read here, so no request can name itself the writer."""
from . import clock as clocks


def assign(conn, account_id, session_id, *, now_ms=None):
    """Makes `session_id` the account's writer. The session must belong to the account and not have ended; the
    two-column foreign key on `writer` holds the first rule whatever the caller does."""
    row = conn.execute('SELECT 1 FROM session WHERE id = ? AND account_id = ? AND ended_at IS NULL',
                       (session_id, account_id)).fetchone()
    if row is None:
        raise ValueError('not a live session of this account')
    now = clocks.SYSTEM.now_ms() if now_ms is None else now_ms
    conn.execute('INSERT INTO writer(account_id, session_id, claimed_at) VALUES (?, ?, ?) '
                 'ON CONFLICT(account_id) DO UPDATE SET session_id = excluded.session_id, claimed_at = excluded.claimed_at',
                 (account_id, session_id, now))


def is_writer(conn, account_id, session_id):
    """True only when the account has a writer row and it names this session. No row: nobody is the writer."""
    row = conn.execute('SELECT session_id FROM writer WHERE account_id = ?', (account_id,)).fetchone()
    return row is not None and row[0] == session_id
