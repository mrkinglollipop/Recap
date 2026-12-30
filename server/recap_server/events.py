"""Account notices and each phone's acknowledgement (addendum 3.3, c13).

Callers hold the write transaction. Own actions are hidden; newly started sessions begin at the account's high water.
"""


def record(conn, account_id, kind, *, now_ms, session_id=None, device_label='', method=None):
    conn.execute('INSERT INTO account_event(account_id, kind, at, device_label, method, session_id) '
                 'VALUES (?, ?, ?, ?, ?, ?)', (account_id, kind, now_ms, device_label, method, session_id))


def unseen(conn, account_id, session_id, *, limit):
    rows = conn.execute('SELECT id, kind, at, device_label, method FROM account_event WHERE account_id = ? '
                        'AND id > (SELECT events_seen FROM session WHERE id = ? AND account_id = ?) '
                        'AND session_id IS NOT ? ORDER BY id LIMIT ?',
                        (account_id, session_id, account_id, session_id, limit)).fetchall()
    return [{'id': i, 'kind': k, 'at': at, 'deviceLabel': label, 'method': method}
            for i, k, at, label, method in rows]


def ack(conn, account_id, session_id, up_to):
    conn.execute('UPDATE session SET events_seen = max(events_seen, min(?, '
                 '(SELECT coalesce(max(id), 0) FROM account_event WHERE account_id = ?))) '
                 'WHERE account_id = ? AND id = ?', (up_to, account_id, account_id, session_id))
