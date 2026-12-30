"""Restore a stopped SQLite backup with hosted processing excluded from restored state.

An older backup must not resurrect erased hosted enrollments, payloads or keys, and must never dispatch a job that
may already have been sent before the backup. Hosted state is therefore not restored: the snapshot is copied to a
new database, hosted tables and isolated storage scopes are removed, the epoch rotates, and only then does the copy
replace the live database. The old live database is checkpointed and kept under a dated name beside it. Ordinary
Recap data stays as backed up.
"""
from datetime import datetime, timezone
import os
import sqlite3
import stat
import tempfile
from pathlib import Path
from urllib.parse import quote

from . import clock as clocks, db, deletion, epoch, storage
from .config import Config


class RestoreError(ValueError):
    """The backup or restore refused; the live database was left in place."""


def _columns(conn, table):
    return {row[1] for row in conn.execute(f'PRAGMA table_info({table})')}


def discard_hosted(conn, *, now_ms):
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
    if 'hosted_spend_total' in tables:
        # No hosted jobs remain to hold an unresolved send; keep anonymous already-spent cost as backed up.
        conn.execute('UPDATE hosted_spend_total SET reserved_microusd=0 WHERE one=1')
    for scope in sorted(scopes):
        if conn.execute('SELECT 1 FROM account WHERE id=?', (scope,)).fetchone() is not None:
            deletion._delete(conn, scope, now_ms, record=False)
    return sorted(scopes)


def _fsync_dir(directory):
    fd = os.open(directory, os.O_RDONLY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def _open_holders(paths):
    """Best-effort Linux check: PIDs with any of these files open, excluding this restore process."""
    proc = Path('/proc')
    if not proc.is_dir():
        return []
    targets = {str(path.resolve(strict=False)) for path in paths}
    holders = []
    for entry in proc.iterdir():
        if not entry.name.isdigit() or int(entry.name) == os.getpid():
            continue
        try:
            fds = list((entry / 'fd').iterdir())
        except OSError:
            continue
        for fd in fds:
            try:
                if os.readlink(fd) in targets:
                    holders.append(int(entry.name))
                    break
            except OSError:
                continue
    return sorted(set(holders))


def _checkpoint(live):
    """Merge any committed WAL frames into the live file. True if clean; False when damaged so it must move unchanged.
    A busy checkpoint (the server is still running) refuses."""
    conn = None
    try:
        conn = sqlite3.connect(str(live))
        mode = conn.execute('PRAGMA journal_mode').fetchone()
        if mode is not None and str(mode[0]).lower() == 'wal':
            busy, _log, _done = conn.execute('PRAGMA wal_checkpoint(TRUNCATE)').fetchone()
            if busy:
                raise RestoreError('live database is busy at checkpoint; stop the server first')
        return True
    except RestoreError:
        raise
    except sqlite3.OperationalError as error:
        message = str(error).lower()
        if 'locked' in message or 'busy' in message:
            raise RestoreError('live database is busy at checkpoint; stop the server first') from None
        return False
    except (sqlite3.DatabaseError, OSError):
        return False
    finally:
        if conn is not None:
            conn.close()


def _aside_path(live):
    stamp = datetime.now(timezone.utc).strftime('%Y%m%dT%H%M%SZ')
    candidate = live.with_name(live.name + '.before-' + stamp)
    counter = 1
    while any(Path(str(candidate) + suffix).exists() for suffix in ('', '-wal', '-shm')):
        candidate = live.with_name(live.name + '.before-' + stamp + '-' + str(counter))
        counter += 1
    return candidate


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


def discard_staged(directory, *, now_ms=None):
    """Discard hosted rows and local files from a staged restore directory; does not rotate its epoch."""
    config = Config(data_dir=Path(directory))
    if not config.database_path.is_file():
        raise RestoreError('staged directory has no database')
    now = clocks.SYSTEM.now_ms() if now_ms is None else now_ms
    with db.transaction(config.database_path, busy_timeout_ms=config.busy_timeout_ms) as conn:
        scopes = discard_hosted(conn, now_ms=now)
    _cleanup_scopes(config, scopes, now_ms=now)
    return scopes


def restore_backup(config, backup, *, now_ms=None, store=None):
    """Replace the live database from `backup`; the server must be stopped. Returns the saved old database path."""
    backup = Path(backup)
    live = config.database_path
    if not backup.is_file():
        raise RestoreError('backup file not found')
    if backup.resolve() == live.resolve():
        raise RestoreError('backup must be a separate file from the live database')
    now = clocks.SYSTEM.now_ms() if now_ms is None else now_ms
    fd, name = tempfile.mkstemp(prefix='.restore-', suffix='.sqlite', dir=config.data_dir)
    os.close(fd)
    temp = Path(name)
    aside = None
    moved_aside = False
    try:
        try:
            old_mode = stat.S_IMODE(live.stat().st_mode) if live.exists() else 0o600
            source = sqlite3.connect(f'file:{quote(str(backup.resolve()), safe="/")}?mode=ro', uri=True)
            target = sqlite3.connect(temp)
            try:
                source.backup(target)
                target.execute('PRAGMA foreign_keys=ON')
                target.execute('BEGIN IMMEDIATE')
                try:
                    if not target.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='server'").fetchone():
                        raise RestoreError('backup is not a Recap database')
                    if target.execute('SELECT 1 FROM server WHERE one=1').fetchone() is None:
                        raise RestoreError('backup is not a Recap database')
                    scopes = discard_hosted(target, now_ms=now)
                    epoch.rotate(target, now_ms=now)
                    target.execute('COMMIT')
                except BaseException:
                    if target.in_transaction:
                        target.execute('ROLLBACK')
                    raise
            finally:
                target.close()
                source.close()
        except RestoreError:
            raise
        except (OSError, sqlite3.DatabaseError):
            raise RestoreError('backup is not a usable SQLite Recap database') from None
        with open(temp, 'rb') as handle:
            os.fsync(handle.fileno())
        os.chmod(temp, old_mode)

        # Never discard the old copy. Refuse if another process has the live DB open, checkpoint WAL, move aside.
        holders = _open_holders((live, Path(str(live) + '-wal'), Path(str(live) + '-shm')))
        if holders:
            raise RestoreError('live database is open by another process; stop the server first')
        checkpointed = True
        old_files = [live] + [Path(str(live) + suffix) for suffix in ('-wal', '-shm')]
        moved = []
        if any(path.exists() for path in old_files):
            aside = _aside_path(live)
            try:
                if live.exists():
                    try:
                        with open(live, 'rb') as handle:
                            sqlite_header = handle.read(16) == b'SQLite format 3\x00'
                    except OSError:
                        sqlite_header = False
                    checkpointed = _checkpoint(live) if sqlite_header else False
                    os.replace(live, aside)
                    moved.append((live, aside))
                else:
                    checkpointed = False
                for suffix in ('-wal', '-shm'):
                    sidecar = Path(str(live) + suffix)
                    if sidecar.exists():
                        saved = Path(str(aside) + suffix)
                        os.replace(sidecar, saved)
                        moved.append((sidecar, saved))
            except OSError as error:
                for original, saved in reversed(moved):
                    try:
                        if not original.exists():
                            os.replace(saved, original)
                    except OSError:
                        pass
                raise RestoreError('could not move the previous database aside; previous database kept') from error
        try:
            os.replace(temp, live)
            temp = None
        except OSError as error:
            for original, saved in reversed(moved):
                try:
                    if not original.exists():
                        os.replace(saved, original)
                except OSError:
                    pass
            raise RestoreError('could not replace the live database; previous database kept') from error
        _fsync_dir(live.parent)
        _cleanup_scopes(config, scopes, now_ms=now, store=store)
        return aside, checkpointed
    finally:
        if temp is not None and temp.exists():
            temp.unlink(missing_ok=True)
