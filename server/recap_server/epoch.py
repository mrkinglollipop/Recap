"""The server epoch (addendum 4.2): a random id made when the database is created (migration 001), returned by
`GET /v1/me`. A phone that sees it change re-seeds the server. Restoring the database file from a backup keeps the old
id, so the restore runbook (SV5) calls `rotate` through `recap-server rotate-epoch`."""
import secrets

from . import clock as clocks


def current(conn):
    return conn.execute('SELECT epoch FROM server WHERE one = 1').fetchone()[0]


def rotate(conn, *, now_ms=None):
    """A new epoch, different from the old one. The caller holds the write lock (a `BEGIN IMMEDIATE` transaction)."""
    old = current(conn)
    new = old
    while new == old:
        new = secrets.token_hex(16)
    now = clocks.SYSTEM.now_ms() if now_ms is None else now_ms
    conn.execute('UPDATE server SET epoch = ?, epoch_created_at = ? WHERE one = 1', (new, now))
    return new
