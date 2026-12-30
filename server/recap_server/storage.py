"""Object files, the purge and the startup sweep (addendum 4.1, decision 9; SV1 fix 2).

Every stored version of an object is its own file, `objects/<account id>/<aa>/<file>`: `file` is 32 random hex
characters the PUT chose when it began, recorded in the object's row, and `aa` its first two. No two PUTs ever share a
final path, whatever key they write, so a PUT that fails removes only the file it made, without asking who holds the
database's write lock (SQLite may roll a transaction back on its own and release the lock, SQLITE_FULL among others).
The account id always comes from the caller's session, never from the request, and is checked to be a UUID before it
becomes part of a path. A body is written to `.tmp-<random>` in the same directory, then renamed into place, so a
reader never sees half a file.

Every file system step goes through a method of `Storage`, so a test can record their order or fail one. `checkpoint`
does nothing in production; the PUT and DELETE paths call it at the named points the kill tests need, always from a
worker thread, never on the event loop:

- `streamed`: the body is all on disk and fsynced, before its length and digest are compared;
- `digest-checked`: the digest matched, before the commit transaction starts;
- `renamed`: inside the commit transaction, after the rename and the directory fsync, before the row is inserted;
- `row-inserted`: inside the commit transaction, after the insert, before COMMIT;
- `committed`: after COMMIT, before the answer;
- `cleanup-checked`: after a failed commit's transaction ended and its row check ran, before its file is unlinked;
- `delete-committed`: after a DELETE's COMMIT, before its file is unlinked.

A final file that no row names is not an object: GET, HEAD, LIST and the quota go by rows only. It may be one that
never committed (a kill between the rename and the commit, or a cleanup that could not finish), or one that did commit
and whose row a restored older database no longer has. The server cannot tell which, so it never deletes such a file
(R132): the startup sweep moves it to `quarantine/<account id>/<UTC date>/<file>`, beside `objects/` on the same file
system, and logs counts only. Nothing in the server deletes quarantine; SV5's runbook says when the owner may. A
quarantined file counts against the disk floors (free space is measured on that file system) and against no quota
(the quota is the account's rows). What the server does delete: a temp file at startup (it was never renamed into
place, so it never committed), a file a failed PUT in this process renamed into place and no row names (this process
saw it fail), and a file whose row's delete committed (the purge).
"""
import errno
import hashlib
import logging
import os
import re
import secrets
import time
import uuid
from dataclasses import dataclass
from pathlib import Path

from . import clock as clocks
from . import db
from .config import QUARANTINE_NAME

LOG = logging.getLogger(__name__)
TEMP_PREFIX = '.tmp-'
FILE_NAME = re.compile(r'[0-9a-f]{32}', re.ASCII)


@dataclass(frozen=True)
class Location:
    account_dir: Path
    dir: Path
    name: str

    @property
    def path(self) -> Path:
        return self.dir / self.name


def _account_part(account_id):
    """The account id as a path part, only if it is exactly a canonical UUID."""
    if not isinstance(account_id, str) or len(account_id) != 36:
        raise ValueError('not an account id')
    if str(uuid.UUID(account_id)) != account_id:
        raise ValueError('not an account id')
    return account_id


def _is_account_part(name):
    try:
        _account_part(name)
    except ValueError:
        return False
    return True


def _file_part(name):
    if not isinstance(name, str) or not FILE_NAME.fullmatch(name):
        raise ValueError('not an object file name')
    return name


def new_file_name():
    """A stored version's file name: 128 random bits, so no two PUTs ever pick the same one (and the row's UNIQUE
    constraint refuses it if they ever did)."""
    return secrets.token_hex(16)


class Storage:
    def __init__(self, objects_dir):
        self.root = Path(objects_dir)
        self.quarantine = self.root.parent / QUARANTINE_NAME

    # -- The seam: every file system step, so a test can record or fail it. -------------------------------------------

    def checkpoint(self, name):
        """Nothing in production. Tests replace it to record order, pause, or end the process."""

    def mkdir(self, path):
        os.mkdir(path, 0o700)

    def open_temp(self, directory):
        path = Path(directory) / (TEMP_PREFIX + secrets.token_hex(16))
        fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        return path, os.fdopen(fd, 'wb', buffering=0)

    def write(self, file, data):
        view = memoryview(data)
        while view:
            written = file.write(view)
            view = view[written:]

    def fsync(self, file):
        os.fsync(file.fileno())

    def close(self, file):
        file.close()

    def rename(self, source, target):
        os.replace(source, target)

    def fsync_dir(self, directory):
        fd = os.open(directory, os.O_RDONLY)
        try:
            os.fsync(fd)
        finally:
            os.close(fd)

    def unlink(self, path):
        os.unlink(path)

    def open_read(self, path):
        return open(path, 'rb', buffering=0)

    # -- Paths. ---------------------------------------------------------------------------------------------------------

    def location_of(self, account_id, file):
        account_dir = self.root / _account_part(account_id)
        name = _file_part(file)
        return Location(account_dir, account_dir / name[:2], name)

    def new_location(self, account_id):
        return self.location_of(account_id, new_file_name())

    def ensure_root(self):
        if not self.root.is_dir():
            self.mkdir(self.root)
            self.fsync_dir(self.root.parent)

    def ensure_dirs(self, location):
        """The objects root, the account and the shard directories exist, and each one's entry is fsynced in its parent
        by this PUT itself, whoever made the directory. Another PUT may have made one a moment ago and not fsynced its
        parent yet; a PUT that saw the directory and skipped the fsync could answer 201 for a file whose path a power
        loss could still undo (SV1 fix 2). Three directory fsyncs per PUT, the cost of not sharing that state."""
        for directory in (self.root, location.account_dir, location.dir):
            if not directory.is_dir():
                try:
                    self.mkdir(directory)
                except FileExistsError:
                    pass
            self.fsync_dir(directory.parent)

    # -- Writing a body. ------------------------------------------------------------------------------------------------

    def begin(self, location):
        self.ensure_dirs(location)
        return Upload(self, location)


class Upload:
    """A body on its way to disk: written to a temp file while hashed."""

    def __init__(self, storage, location):
        self.storage = storage
        self.location = location
        self.temp, self.file = storage.open_temp(location.dir)
        self.size = 0
        self._hash = hashlib.sha256()

    def write(self, data):
        self.storage.write(self.file, data)
        self._hash.update(data)
        self.size += len(data)

    def finish(self):
        """fsync and close. The bytes are now on disk under the temp name."""
        self.storage.fsync(self.file)
        self.storage.close(self.file)
        self.file = None

    def hexdigest(self):
        return self._hash.hexdigest()

    def discard(self):
        """Close and remove the temp file, if it is still there."""
        if self.file is not None:
            try:
                self.storage.close(self.file)
            except OSError:
                pass
            self.file = None
        try:
            self.storage.unlink(self.temp)
        except FileNotFoundError:
            pass


def named(conn, file):
    """Whether an `object` row names this file."""
    return conn.execute('SELECT 1 FROM object WHERE file = ?', (file,)).fetchone() is not None


# -- The purge. -----------------------------------------------------------------------------------------------------------

def queue_purge(conn, account_id, file, now_ms):
    """In the transaction that deletes the row: the file to unlink after commit. Returns the purge row's id."""
    return conn.execute('INSERT INTO file_purge(account_id, file, queued_at) VALUES (?, ?, ?) RETURNING id',
                        (account_id, file, now_ms)).fetchone()[0]


def purge_one(conn, storage, purge_id):
    """Inside the caller's `BEGIN IMMEDIATE`: unlink the file the purge row names unless an `object` row names it, then
    drop the purge row. A file already gone is fine."""
    row = conn.execute('SELECT account_id, file FROM file_purge WHERE id = ?', (purge_id,)).fetchone()
    if row is None:
        return False
    account_id, file = row
    location = storage.location_of(account_id, file)
    unlinked = False
    if not named(conn, file):
        try:
            storage.unlink(location.path)
            unlinked = True
        except FileNotFoundError:
            pass
        if unlinked:
            storage.fsync_dir(location.dir)
    conn.execute('DELETE FROM file_purge WHERE id = ?', (purge_id,))
    return unlinked


def run_purges(database_path, storage, ids=None, *, busy_timeout_ms=db.BUSY_TIMEOUT_MS):
    """Each pending purge (or only `ids`) in its own `BEGIN IMMEDIATE`, so a PUT and a purge never interleave."""
    conn = db.connect(database_path, busy_timeout_ms=busy_timeout_ms)
    try:
        if ids is None:
            ids = [i for (i,) in conn.execute('SELECT id FROM file_purge ORDER BY id')]
    finally:
        conn.close()
    count = 0
    for purge_id in ids:
        with db.transaction(database_path, busy_timeout_ms=busy_timeout_ms) as conn:
            purge_one(conn, storage, purge_id)
            count += 1
    return count


# -- Startup. -------------------------------------------------------------------------------------------------------------

def _object_dirs(root):
    if not root.is_dir():
        return
    for account_dir in root.iterdir():
        if account_dir.is_dir():
            for shard_dir in account_dir.iterdir():
                if shard_dir.is_dir():
                    yield account_dir, shard_dir


class SweepFailed(RuntimeError):
    """A startup sweep that could not finish. Its message names the step and the error's errno name or class, never a
    path, an account id or a file name: the web server logs a failed startup's exception, and every path under the
    data directory carries an account id (SV1 fix 4). Raised `from None`, so no original exception is chained in."""


def _reason(error):
    code = getattr(error, 'errno', None)
    if isinstance(code, int) and code in errno.errorcode:
        return errno.errorcode[code]
    return type(error).__name__


def _utc_day(now_ms):
    return time.strftime('%Y-%m-%d', time.gmtime(now_ms // 1000))


class _Quarantine:
    """Moves files into `quarantine/<account>/<day>/`, making and fsyncing each directory once per sweep. Never
    overwrites: a name already there gets a numeric suffix (a file moved, then copied back by hand, then moved
    again)."""

    def __init__(self, storage, day):
        self.storage = storage
        self.day = day
        self.ready = set()

    def _dir(self, path):
        if path in self.ready:
            return
        if not path.is_dir():
            try:
                self.storage.mkdir(path)
            except FileExistsError:
                pass
        self.storage.fsync_dir(path.parent)
        self.ready.add(path)

    def move(self, entry, account):
        root = self.storage.quarantine
        target_dir = root / account / self.day
        for directory in (root, root / account, target_dir):
            self._dir(directory)
        target = target_dir / entry.name
        n = 0
        while os.path.lexists(target):
            n += 1
            target = target_dir / f'{entry.name}.{n}'
        self.storage.rename(entry, target)
        self.storage.fsync_dir(target_dir)


def sweep(database_path, storage, *, now_ms=None):
    """Before the server takes requests (no PUT is running yet): remove every temp file, run the pending purges, then
    move every object file no row names to quarantine (R132). Anything that is not an object file where one belongs
    (another name, or one outside an account directory or its own shard) is counted and left. One log line, counts
    only, no names."""
    now_ms = clocks.SYSTEM.now_ms() if now_ms is None else now_ms
    try:
        temps, purged = _clear_temps_and_purges(database_path, storage)
    except Exception as error:  # noqa: BLE001 - its text may name a path; only the step and the errno name leave
        raise SweepFailed(f'startup sweep could not clear temp files and purges: {_reason(error)}') from None
    try:
        moved, left = _quarantine_rowless(database_path, storage, _Quarantine(storage, _utc_day(now_ms)))
    except Exception as error:  # noqa: BLE001 - directory setup, every fsync and the move: none may leak a path
        raise SweepFailed(f'startup sweep could not move a file to quarantine: {_reason(error)}') from None
    LOG.info('startup: %d temp files removed, %d purges run, %d files with no row moved to quarantine, '
             '%d other files left', temps, purged, moved, left)
    return {'temps': temps, 'purges': purged, 'quarantined': moved, 'left': left}


def _clear_temps_and_purges(database_path, storage):
    storage.ensure_root()
    temps = 0
    for _account_dir, shard_dir in _object_dirs(storage.root):
        removed_here = 0
        for entry in list(shard_dir.iterdir()):
            if entry.name.startswith(TEMP_PREFIX) and entry.is_file():
                try:
                    storage.unlink(entry)
                    removed_here += 1
                except FileNotFoundError:
                    pass
        if removed_here:
            storage.fsync_dir(shard_dir)
        temps += removed_here
    return temps, run_purges(database_path, storage)


def _quarantine_rowless(database_path, storage, quarantine):
    moved = left = 0
    conn = db.connect(database_path)
    try:
        for account_dir, shard_dir in _object_dirs(storage.root):
            account = account_dir.name
            moved_here = 0
            for entry in list(shard_dir.iterdir()):
                ours = (_is_account_part(account) and entry.is_file() and not entry.is_symlink()
                        and FILE_NAME.fullmatch(entry.name) is not None and entry.name[:2] == shard_dir.name)
                if not ours:
                    left += 1
                    continue
                if named(conn, entry.name):
                    continue
                quarantine.move(entry, account)
                moved_here += 1
            if moved_here:
                storage.fsync_dir(shard_dir)
            moved += moved_here
    finally:
        conn.close()
    return moved, left
