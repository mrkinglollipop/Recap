"""Stage and replace a stopped server database, retaining the previous copy."""
from contextlib import closing
from datetime import datetime, timezone
import os
import sqlite3
import stat
import tempfile
from pathlib import Path
from urllib.parse import quote

from . import clock as clocks, db, epoch, migrate


class RestoreError(ValueError):
    """The backup or restore refused; the live database was left in place."""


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


def _sqlite_header(path):
    try:
        with open(path, 'rb') as handle:
            return handle.read(16) == b'SQLite format 3\x00'
    except OSError:
        return False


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


def restore_backup(config, backup, *, now_ms=None, store=None):
    """Replace the live database from `backup`; the server must be stopped. Returns the saved old database path."""
    from . import hosted_restore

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
    try:
        try:
            old_mode = stat.S_IMODE(live.stat().st_mode) if live.exists() else 0o600
            with closing(sqlite3.connect(f'file:{quote(str(backup.resolve()), safe="/")}?mode=ro', uri=True)) as source, \
                    closing(sqlite3.connect(temp)) as target:
                source.backup(target)
                if not target.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='server'").fetchone():
                    raise RestoreError('backup is not a Recap database')
                if target.execute('SELECT 1 FROM server WHERE one=1').fetchone() is None:
                    raise RestoreError('backup is not a Recap database')
            migrate.migrate(temp)
            # Refuse before opening the live ledger (including its WAL) if another process is serving it.
            live_paths = (live, Path(str(live) + '-wal'), Path(str(live) + '-shm'))
            if _open_holders(live_paths):
                raise RestoreError('live database is open by another process; stop the server first')
            live_spending = hosted_restore.read_live_spending(live)
            with db.transaction(temp, busy_timeout_ms=config.busy_timeout_ms) as target:
                scopes = hosted_restore.discard_hosted(target, now_ms=now, live_spending=live_spending)
                epoch.rotate(target, now_ms=now)
        except RestoreError:
            raise
        except (OSError, sqlite3.DatabaseError, migrate.MigrationError):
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
                    checkpointed = _checkpoint(live) if _sqlite_header(live) else False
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
        hosted_restore._cleanup_scopes(config, scopes, now_ms=now, store=store)
        return aside, checkpointed
    finally:
        if temp is not None and temp.exists():
            temp.unlink(missing_ok=True)
