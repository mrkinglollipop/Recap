"""Exclude hosted state from restored backups without resetting spending."""
from contextlib import closing
from dataclasses import dataclass
import sqlite3
from pathlib import Path
from urllib.parse import quote

from . import clock as clocks, db, deletion, migrate, storage
from .config import Config
from .restore import RestoreError, _sqlite_header


def _columns(conn, table):
    return {row[1] for row in conn.execute(f'PRAGMA table_info({table})')}


@dataclass(frozen=True)
class LiveSpending:
    spent: int
    uncertain: int
    confirmation_required: bool


def read_live_spending(live_database):
    """Read a stopped server's ledger, including committed WAL. None means the balance is unknown."""
    path = Path(live_database)
    try:
        # Even a read-only SQLite connection can rewrite a WAL shared-memory sidecar.
        if not _sqlite_header(path):
            return None
        with closing(sqlite3.connect(f'file:{quote(str(path.resolve()), safe="/")}?mode=ro', uri=True)) as conn:
            conn.execute('BEGIN')
            spent, reserved = conn.execute(
                'SELECT spent_microusd,reserved_microusd FROM hosted_spend_total WHERE one=1').fetchone() or (None, None)
            if spent is None:
                return None
            columns = _columns(conn, 'hosted_spend_total')
            paused = ('restore_confirmation_required' in columns and bool(conn.execute(
                'SELECT restore_confirmation_required FROM hosted_spend_total WHERE one=1').fetchone()[0]))
            # Subtract only holds we can prove never left. In particular the aggregate can include anonymous
            # holds for deleted accounts, and a recap claim is uncertain even if its charge row has expired.
            unsent = 0
            if _columns(conn, 'hosted_job_part'):
                unsent += conn.execute(
                    'SELECT coalesce(sum(s.ceiling_microusd),0) FROM hosted_job_part p '
                    'JOIN hosted_job j ON j.account_id=p.account_id AND j.id=p.job_id '
                    'JOIN hosted_spend_reservation s ON s.account_id=p.account_id AND s.operation_id=p.job_id '
                    'AND s.part=p.part AND s.feature=j.kind '
                    'WHERE p.request IS NOT NULL AND p.send_id IS NULL AND s.cost_microusd IS NULL').fetchone()[0]
            if _columns(conn, 'hosted_ask_round'):
                unsent += conn.execute(
                    'SELECT coalesce(sum(s.ceiling_microusd),0) FROM hosted_ask_round r '
                    'JOIN hosted_spend_reservation s ON s.account_id=r.account_id AND s.operation_id=r.exchange_id '
                    "AND s.part=r.round AND s.feature='ask' "
                    'WHERE r.sent_at IS NULL AND s.cost_microusd IS NULL').fetchone()[0]
            if unsent > reserved:
                return None
            return LiveSpending(spent, reserved - unsent, paused)
    except (sqlite3.DatabaseError, OSError):
        return None


def _carry_spending(conn, live):
    backup_spent = conn.execute('SELECT spent_microusd FROM hosted_spend_total WHERE one=1').fetchone()[0]
    spent = backup_spent if live is None else max(backup_spent, live.spent) + live.uncertain
    conn.execute('UPDATE hosted_spend_total SET spent_microusd=?,reserved_microusd=0,'
                 'restore_confirmation_required=? WHERE one=1',
                 (spent, int(live is None or live.confirmation_required)))


def discard_hosted(conn, *, now_ms, live_spending=None):
    """Remove all hosted-owned rows and isolated storage namespaces from a database being restored."""
    tables = {name for (name,) in conn.execute("SELECT name FROM sqlite_master WHERE type='table'")}
    scopes = set()
    for table, column in (('hosted_enrollment', 'storage_account_id'), ('hosted_job', 'scope_id'),
                          ('hosted_deletion_receipt', 'storage_account_id')):
        if table in tables and column in _columns(conn, table):
            scopes.update(row[0] for row in conn.execute(
                f'SELECT {column} FROM {table} WHERE {column} IS NOT NULL'))
    # Children first, independent of whether older backups carried all hosted migrations.
    for table in ('hosted_job_part', 'hosted_job_charge', 'hosted_job', 'hosted_deletion_active',
                  'hosted_deletion_receipt', 'hosted_spend_reservation', 'hosted_usage_reservation',
                  'hosted_enrollment', 'hosted_invite', 'hosted_ask_round', 'hosted_ask_exchange'):
        if table in tables:
            conn.execute(f'DELETE FROM {table}')
    _carry_spending(conn, live_spending)
    for scope in sorted(scopes):
        if conn.execute('SELECT 1 FROM account WHERE id=?', (scope,)).fetchone() is not None:
            deletion._delete(conn, scope, now_ms, record=False)
    return sorted(scopes)


def _cleanup_scopes(config, scopes, *, now_ms, store=None):
    if not scopes:
        return
    store = store if store is not None else storage.Storage(config.objects_dir)
    storage.run_purges(config.database_path, store)
    for scope in scopes:
        deletion.purge_local_processing(config, scope, now_ms=now_ms)
    with db.transaction(config.database_path, busy_timeout_ms=config.busy_timeout_ms) as conn:
        for scope in scopes:
            deletion._purge_account_dirs(conn, config, store, scope)


def discard_staged(directory, *, live_spending=None, live_database=None, now_ms=None):
    """Discard hosted state from a fresh staged backup copy without rotating the epoch.

    Pass a ledger read while live is stopped, or the stopped live database path. Without a readable ledger,
    only explicit operator confirmation can resume spend.
    """
    config = Config(data_dir=Path(directory))
    if not config.database_path.is_file():
        raise RestoreError('staged directory has no database')
    if live_database is not None:
        if live_spending is not None or Path(live_database).resolve() == config.database_path.resolve():
            raise RestoreError('supply one live spending source separate from the staged database')
        live_spending = read_live_spending(live_database)
    now = clocks.SYSTEM.now_ms() if now_ms is None else now_ms
    migrate.migrate(config.database_path)
    with db.transaction(config.database_path, busy_timeout_ms=config.busy_timeout_ms) as conn:
        scopes = discard_hosted(conn, now_ms=now, live_spending=live_spending)
    _cleanup_scopes(config, scopes, now_ms=now)
    return scopes
