"""Apply the numbered SQL migrations (`001_….sql`, no gaps). SQLite has no roles or grants, so there is nothing else.

Each file applies whole or not at all. `executescript` would commit any open transaction first, so it is never used:
the file is split into statements with `sqlite3.complete_statement` (which knows about triggers, strings and comments),
and they run one by one inside one `BEGIN IMMEDIATE`, followed by the file's record in `schema_migrations`, then COMMIT.

A migration that needs the time reads it from `temp.migration_clock(now_ms)`, filled from the injected clock, so the
clock stays the only wall-clock source.
"""
import re
import sqlite3
from pathlib import Path

from . import clock as clocks
from . import db

MIGRATIONS = Path(__file__).parent / 'migrations'
NAME = re.compile(r'(\d{3})_[a-z0-9_]+\.sql\Z', re.ASCII)
# The deploy stops the service before migrating, but the processing worker can still hold the write lock.
# Migration waits for that lock rather than failing after the API's 5 s request timeout.
MIGRATE_BUSY_TIMEOUT_MS = 2 * 60 * 1000
LEDGER = ('CREATE TABLE IF NOT EXISTS schema_migrations ('
          'name TEXT PRIMARY KEY NOT NULL, applied_at INTEGER NOT NULL) STRICT')
# A file renumbered after it reached main keeps its identity: a ledger row under the old name means the database has
# already run it, so the new name counts as applied and the file never runs twice. The text must stay unchanged.
# 017_processing.sql (#414, #421) became 024 when the connector migrations (#374) took 017 to 023.
RENAMED = {'017_processing.sql': '024_processing.sql'}


class MigrationError(RuntimeError):
    pass


def migration_files(directory=MIGRATIONS):
    directory = Path(directory)
    files = sorted(p for p in directory.iterdir() if NAME.match(p.name))
    numbers = [int(NAME.match(p.name)[1]) for p in files]
    if numbers != list(range(1, len(files) + 1)):
        raise MigrationError('Migrations must be numbered 001, 002, … with no gaps.')
    return files


def _only_comments(text):
    return all(not line.strip() or line.strip().startswith('--') for line in text.splitlines())


def statements(text):
    """The file's statements in order. Text left after the last semicolon must be only comments."""
    found, buffer = [], ''
    for line in text.splitlines(keepends=True):
        buffer += line
        if sqlite3.complete_statement(buffer):
            if not _only_comments(buffer):
                found.append(buffer.strip())
            buffer = ''
    if not _only_comments(buffer):
        raise MigrationError('A migration ends with an unfinished statement.')
    return found


def applied(conn):
    exists = conn.execute("SELECT 1 FROM sqlite_schema WHERE type = 'table' AND name = 'schema_migrations'").fetchone()
    if exists is None:
        return set()
    return {RENAMED.get(name, name) for (name,) in conn.execute('SELECT name FROM schema_migrations')}


def pending(path, directory=MIGRATIONS):
    """Names not yet applied to the database at `path` (which must exist)."""
    conn = db.connect(path)
    try:
        done = applied(conn)
    finally:
        conn.close()
    return [p.name for p in migration_files(directory) if p.name not in done]


def migrate(path, *, directory=MIGRATIONS, clock=None, busy_timeout_ms=MIGRATE_BUSY_TIMEOUT_MS):
    """Creates the database file if it is missing. Returns the names applied this run."""
    db.check_version()
    clock = clock or clocks.SYSTEM
    files = migration_files(directory)
    done_now = []
    conn = db.connect(path, create=True, busy_timeout_ms=busy_timeout_ms)
    try:
        for migration in files:
            text = migration.read_text(encoding='utf-8')
            parts = statements(text)
            conn.execute('BEGIN IMMEDIATE')
            try:
                conn.execute(LEDGER)
                if migration.name in applied(conn):
                    conn.execute('ROLLBACK')
                    continue
                now = clock.now_ms()
                conn.execute('CREATE TEMP TABLE IF NOT EXISTS migration_clock(now_ms INTEGER NOT NULL)')
                conn.execute('DELETE FROM temp.migration_clock')
                conn.execute('INSERT INTO temp.migration_clock(now_ms) VALUES (?)', (now,))
                for statement in parts:
                    conn.execute(statement)
                conn.execute('INSERT INTO schema_migrations(name, applied_at) VALUES (?, ?)', (migration.name, now))
                conn.execute('DROP TABLE temp.migration_clock')
                conn.execute('COMMIT')
            except BaseException:
                if conn.in_transaction:
                    conn.execute('ROLLBACK')
                raise
            done_now.append(migration.name)
    finally:
        conn.close()
    return done_now
