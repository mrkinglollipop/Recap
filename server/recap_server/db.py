"""Connections. One short SQLite connection per use, opened in the worker thread that uses it (the default
`check_same_thread` stays on, so a connection can never wander to another thread or onto the event loop).

`isolation_level=None` leaves the library out of transactions: every write runs under an explicit `BEGIN IMMEDIATE`,
which takes the database's one write lock at once. That lock is what serializes writers here, in place of row
locks (addendum 4.1). A wait longer than the busy timeout raises `database is locked`, which the app answers 503 busy.

`synchronous=FULL`: a committed row is the "verified" answer the phone acts on (R4a: one verified snapshot turns on
local deletion), so a commit must survive a power loss, not only a crash.
"""
import errno
import sqlite3
from contextlib import contextmanager
from pathlib import Path
from urllib.parse import quote

from .config import BUSY_TIMEOUT_MS

# STRICT tables need 3.37 (RETURNING needs 3.35). This raises the addendum's 3.35 floor (R128).
MIN_SQLITE = (3, 37, 0)


class SQLiteTooOld(RuntimeError):
    pass


def check_version(info=None):
    info = sqlite3.sqlite_version_info if info is None else tuple(info)
    if tuple(info) < MIN_SQLITE:
        raise SQLiteTooOld('SQLite %s or later is required; this one is %s.'
                           % ('.'.join(map(str, MIN_SQLITE)), '.'.join(map(str, info))))


def connect(path, *, create=False, busy_timeout_ms=BUSY_TIMEOUT_MS):
    """A connection with the server's pragmas. Without `create` a missing database file is an error, never a new empty
    database: a server pointed at an empty mount must not start serving from nothing."""
    uri = 'file:' + quote(str(Path(path)), safe='/') + ('?mode=rwc' if create else '?mode=rw')
    conn = sqlite3.connect(uri, uri=True, isolation_level=None, timeout=busy_timeout_ms / 1000)
    try:
        conn.execute('PRAGMA busy_timeout = %d' % int(busy_timeout_ms))
        conn.execute('PRAGMA foreign_keys = ON')
        conn.execute('PRAGMA journal_mode = WAL')
        conn.execute('PRAGMA synchronous = FULL')
    except BaseException:
        conn.close()
        raise
    return conn


def is_busy(error):
    return isinstance(error, sqlite3.OperationalError) and (
        (getattr(error, 'sqlite_errorcode', 0) & 0xFF) in (sqlite3.SQLITE_BUSY, sqlite3.SQLITE_LOCKED)
        or 'database is locked' in str(error))


def is_full(error):
    """The disk (or the database file's filesystem) is full: an OSError with ENOSPC or EDQUOT, or SQLite's
    SQLITE_FULL. Answered 507 disk-low, never 500."""
    if isinstance(error, OSError):
        return error.errno in (errno.ENOSPC, errno.EDQUOT)
    return isinstance(error, sqlite3.OperationalError) and (
        (getattr(error, 'sqlite_errorcode', 0) & 0xFF) == sqlite3.SQLITE_FULL)


@contextmanager
def transaction(path, *, busy_timeout_ms=BUSY_TIMEOUT_MS):
    """One `BEGIN IMMEDIATE` transaction that commits only on success, on a connection closed afterwards."""
    conn = connect(path, busy_timeout_ms=busy_timeout_ms)
    try:
        conn.execute('BEGIN IMMEDIATE')
        yield conn
        if conn.in_transaction:
            conn.execute('COMMIT')
    except BaseException:
        if conn.in_transaction:
            conn.execute('ROLLBACK')
        raise
    finally:
        conn.close()
