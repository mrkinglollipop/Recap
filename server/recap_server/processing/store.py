"""The encrypted processing store (contract 5.1, 5.3, 6): account directories, `.rcp` files and the purge runner.

Layout, under `config.processing_dir` (`/srv/recap/processing/`, owner 10001, 0700, not in the nightly backup)::

    <account_id>/incoming/<upload_id>/<index>.rcp
    <account_id>/audio/<segment_uid>/<generation>/<index>.rcp
    <account_id>/voices/enrollments/<enrollment_id>.rcp

Every file path the store hands out or accepts is *relative to the account directory* (`audio/<uid>/0/3.rcp`): the
value of `processing_chunk.file` and `processing_enrollment.file`. Purge rows follow 1.4's tiering (PR 415): a local
purge's path is `<account_id>/<file>` (relative to the processing root; `<account_id>/` is the whole account directory),
a remote purge's path is the object key, `processing-audio/<account_id>/<file>` in the processing audio bucket (its
own R2 bucket with a token limited to it, separate from backups; the ciphertext is unchanged). Every remote object
is deleted by key, from its own row (`location = 'remote'`, or a segment in tier `moving`) or a purge row.

An `.rcp` file is one Fernet token under the account's data key whose plaintext is `RCPF`, a u32LE header length, a
JSON header and the bytes. The header is the file's stable logical id, never its path:
`{"v": 1, "account_id", "kind": "audio", "segment_uid", "generation", "index", "sha256"}` for a chunk of a segment's
audio, `{"v": 1, "account_id", "kind": "enrollment", "enrollment_id", "sha256"}` for enrollment PCM. Opening checks the
id the caller expects and the sha256 against the bytes, so a file copied to another account, segment, generation or
index does not open, while moving a chunk from `incoming/<upload_id>/` to `audio/<segment_uid>/<generation>/` is a
plain rename (`Store.move`): no re-encryption, nothing to re-validate. Files are written to a temporary name, fsynced
and renamed, like storage.py; no plaintext touches disk.

Audio is removed only through `queue_purge` (a user's Forget, conversation delete, a new version replacing an old one,
or Delete Account) and `run_purges`. Nothing here deletes by age.
"""
import hashlib
import importlib
import json
import logging
import os
import re
import secrets
import shutil
import struct
import uuid
from dataclasses import dataclass, field
from pathlib import Path

from cryptography.fernet import InvalidToken

from .. import clock as clocks
from .. import db

LOG = logging.getLogger(__name__)
MAGIC = b'RCPF'
FORMAT = 1
TEMP_PREFIX = '.tmp-'
WHOLE = '.'
REMOTE_PREFIX = 'processing-audio/'  # tiering.PREFIX (1.4)
ENROLLMENT_SEGMENT = 'enrollment:'  # how a forget names an enrollment (forget.ENROLLMENT)
_ID = r'[A-Za-z0-9][A-Za-z0-9_-]{0,63}'
# An enrollment's file may carry a random part (`<enrollment_id>.<16 hex>.rcp`, 1.5): each stored copy gets its own
# name, so a purge queued for one copy can never unlink a later one. Its logical id is the enrollment id alone.
COPY = r'(?:\.[0-9a-f]{16})?'
RELATIVE = re.compile(rf'(?:incoming/{_ID}/\d{{1,6}}|audio/{_ID}/\d{{1,9}}/\d{{1,6}}|voices/enrollments/{_ID}{COPY}'
                      rf'|first-recap-requests/{_ID}/\d{{1,2}}\.[0-9a-f]{{16}})\.rcp',
                      re.ASCII)


class Unreadable(Exception):
    """A stored file that does not open as what it claims to be. Carries no content."""


def account_id_checked(account_id):
    if not isinstance(account_id, str) or str(uuid.UUID(account_id)) != account_id:
        raise ValueError('account id must be a lowercase UUID')
    return account_id


def relative_checked(relative):
    if not isinstance(relative, str) or not RELATIVE.fullmatch(relative):
        raise ValueError('not a processing store path')
    return relative


def incoming_path(upload_id, index):
    return relative_checked(f'incoming/{upload_id}/{index}.rcp')


def audio_path(segment_uid, generation, index):
    return relative_checked(f'audio/{segment_uid}/{generation}/{index}.rcp')


def enrollment_path(enrollment_id):
    return relative_checked(f'voices/enrollments/{enrollment_id}.rcp')


def remote_key(account_id, relative):
    """The object key of a file in object storage (tiering.object_key, 1.4)."""
    return f'{REMOTE_PREFIX}{account_id_checked(account_id)}/{relative_checked(relative)}'


def remote_client(config):
    """1.4's object-storage client (`tiering.S3ObjectStore` from `RECAP_PROCESSING_OBJECT_STORE_FILE`), or None while
    tiering is off or not built. What this module uses: `get(key) -> bytes | None` and `delete(key)` (an absent object
    is not an error); any other failure raises."""
    try:
        tiering = importlib.import_module(__package__ + '.tiering')
    except ModuleNotFoundError as error:
        if error.name == __package__ + '.tiering':
            return None
        raise
    settings = tiering.ObjectStoreConfig.from_env()
    return tiering.S3ObjectStore(settings) if settings is not None else None


def remote_configured(env=None):
    """Whether a bucket is set up (the setting names a readable file), without making a client."""
    env = os.environ if env is None else env
    path = env.get('RECAP_PROCESSING_OBJECT_STORE_FILE')
    return bool(path) and Path(path).is_file()


def audio_ident(account_id, segment_uid, generation, index):
    """The logical id of one chunk of a segment's audio, wherever its file sits (incoming, audio, object storage)."""
    if not isinstance(segment_uid, str) or not re.fullmatch(_ID, segment_uid, re.ASCII):
        raise ValueError('segment uid')
    if type(generation) is not int or type(index) is not int or generation < 0 or index < 0:
        raise ValueError('generation or index')
    return {'v': FORMAT, 'account_id': account_id_checked(account_id), 'kind': 'audio', 'segment_uid': segment_uid,
            'generation': generation, 'index': index}


def ident_for(account_id, relative):
    """The logical id a stored file at `audio/` or `voices/enrollments/` holds (an `incoming/` file's id is the one its
    upload chose, so callers name it themselves)."""
    parts = relative_checked(relative)[:-len('.rcp')].split('/')
    if parts[0] == 'audio':
        return audio_ident(account_id, parts[1], int(parts[2]), int(parts[3]))
    if parts[0] == 'voices':
        return enrollment_ident(account_id, parts[2].split('.')[0])
    raise ValueError('an incoming file has no id in its path')


def enrollment_ident(account_id, enrollment):
    if not isinstance(enrollment, str) or not re.fullmatch(_ID, enrollment, re.ASCII):
        raise ValueError('enrollment id')
    return {'v': FORMAT, 'account_id': account_id_checked(account_id), 'kind': 'enrollment', 'enrollment_id': enrollment}


def seal(cipher, ident, data):
    """The token for `data` under its logical id `ident` (also exactly what object storage holds)."""
    header = json.dumps({**ident, 'sha256': hashlib.sha256(data).hexdigest()}, separators=(',', ':')).encode()
    return cipher.encrypt(MAGIC + struct.pack('<I', len(header)) + header + bytes(data))


def open_sealed(cipher, ident, token):
    """The bytes of a token expected to hold `ident`. Raises Unreadable on any mismatch."""
    try:
        plain = cipher.decrypt(token)
    except (InvalidToken, TypeError):
        raise Unreadable('the file does not open with this account key') from None
    if len(plain) < 8 or plain[:4] != MAGIC:
        raise Unreadable('not an RCPF file')
    (length,) = struct.unpack('<I', plain[4:8])
    try:
        header = json.loads(plain[8:8 + length])
    except (ValueError, UnicodeError):
        raise Unreadable('bad RCPF header') from None
    data = plain[8 + length:]
    if not isinstance(header, dict) or {k: v for k, v in header.items() if k != 'sha256'} != ident:
        raise Unreadable('the file is not the one expected here')
    if header.get('sha256') != hashlib.sha256(data).hexdigest():
        raise Unreadable('the file does not match its own digest')
    return data


class Store:
    """The account directories under `config.processing_dir`. Every method takes the account id; none reads another
    account's directory."""

    def __init__(self, config):
        self.config = config
        self.root = Path(config.processing_dir)

    def account_dir(self, account_id):
        return self.root / account_id_checked(account_id)

    def path(self, account_id, relative):
        return self.account_dir(account_id) / relative_checked(relative)

    def _directories(self, account_id, relative):
        """Make (0700) each missing directory from the root down to the file's, and return the file's directory."""
        target = self.path(account_id, relative).parent
        for directory in reversed([target, *target.parents]):
            if directory != self.root and not directory.is_relative_to(self.root):
                continue
            try:
                os.mkdir(directory, 0o700)
            except FileExistsError:
                continue
            _fsync_dir(directory.parent)
        return target

    def write(self, cipher, ident, relative, data):
        """Seal `data` under `ident` and store it at `relative` of ident's account, atomically.
        Returns (cipher_bytes, cipher_sha256)."""
        token = seal(cipher, ident, data)
        self.write_token(ident['account_id'], relative, token)
        return len(token), hashlib.sha256(token).hexdigest()

    def write_token(self, account_id, relative, token):
        directory = self._directories(account_id, relative)
        temporary = directory / (TEMP_PREFIX + secrets.token_hex(16))
        fd = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        try:
            with os.fdopen(fd, 'wb') as file:
                file.write(token)
                file.flush()
                os.fsync(file.fileno())
            os.replace(temporary, self.path(account_id, relative))
            _fsync_dir(directory)
        except BaseException:
            temporary.unlink(missing_ok=True)
            raise

    def read_token(self, account_id, relative):
        return self.path(account_id, relative).read_bytes()

    def read(self, cipher, ident, relative):
        """The plaintext of a local file, in memory only."""
        return open_sealed(cipher, ident, self.read_token(ident['account_id'], relative))

    def move(self, account_id, source, target):
        """Rename a file within the account (`incoming/` to `audio/` at upload complete). The token is unchanged, and it
        still opens because its id is logical. The target must not exist; both directories are fsynced."""
        source_path, target_path = self.path(account_id, source), self.path(account_id, target)
        directory = self._directories(account_id, target)
        if target_path.exists():
            raise FileExistsError('target exists')
        os.rename(source_path, target_path)
        _fsync_dir(directory)
        _fsync_dir(source_path.parent)
        _prune_empty(source_path.parent, self.account_dir(account_id))

    def unlink(self, account_id, relative):
        """Remove one local file now (a file this transaction wrote and is rolling back). Absent is fine."""
        path = self.path(account_id, relative)
        try:
            path.unlink()
        except FileNotFoundError:
            return False
        _fsync_dir(path.parent)
        _prune_empty(path.parent, self.account_dir(account_id))
        return True

    def size(self, account_id, relative):
        """A local file's stored (encrypted) size, or None when it is not here."""
        try:
            return self.path(account_id, relative).stat().st_size
        except FileNotFoundError:
            return None

    def files(self, account_id):
        """Every regular file under the account directory, as relative paths (temporary files included)."""
        base = self.account_dir(account_id)
        if not base.is_dir():
            return []
        return sorted(str(p.relative_to(base)) for p in base.rglob('*') if p.is_file())


# -- What the worker (1.4, PR 415, `worker.ModuleBackend.STORE`) calls. ---------------------------------------------

@dataclass(frozen=True)
class ChunkRef:
    index: int
    file: str  # relative to the account directory
    location: str  # 'local' or 'remote'
    cipher_bytes: int
    cipher_sha256: str


@dataclass(repr=False)
class SegmentInput:
    """What one job needs to know about its audio (the same fields as `worker.SegmentInput`). `forgotten` holds wall-ms
    `(start, end)` ranges: the upload manifest's plus the server's tombstones for this segment. `private` holds the
    wall-ms ranges the phone marked "No cloud AI" (any level): never sent to a cloud transcriber."""
    start_ms: int
    end_ms: int
    sha256: str
    bytes: int
    forget_revision: int
    forgotten: list = field(default_factory=list)
    chunks: list = field(default_factory=list)
    private: list = field(default_factory=list)


class StaleGeneration(Exception):
    """The job names a generation the segment no longer has (a forget rewrote it and recreated the job)."""


def account_key(conn, config, account_id):
    """The account's data key for one job. A job exists only after an upload made the key, so none is created here."""
    from . import keys
    cipher = keys.account_key(conn, config, account_id, create=False)
    if cipher is None:
        raise keys.Unavailable('the account has no data key')
    return cipher


def job_segment(conn, key, account_id, segment_uid, generation):
    row = conn.execute('SELECT start_ms, end_ms, generation, sha256, bytes, upload_id, private FROM processing_segment '
                       'WHERE account_id = ? AND segment_uid = ?', (account_id, segment_uid)).fetchone()
    if row is None or row[2] != generation:
        raise StaleGeneration()
    start_ms, end_ms, _generation, sha256, size, upload_id, sealed_private = row
    manifest = conn.execute('SELECT manifest FROM processing_upload WHERE account_id = ? AND upload_id = ?',
                            (account_id, upload_id)).fetchone()
    manifest = json.loads(key.decrypt(manifest[0])) if manifest is not None else {}
    forgotten = [(int(r['start_ms']), int(r['end_ms'])) for r in manifest.get('forgotten') or []]
    forgotten += [tuple(r) for r in conn.execute('SELECT start_ms, end_ms FROM processing_forget WHERE account_id = ? '
                                                 'AND segment_uid = ? ORDER BY start_ms, end_ms',
                                                 (account_id, segment_uid))]
    chunks = [ChunkRef(*r) for r in conn.execute(
        'SELECT idx, file, location, cipher_bytes, cipher_sha256 FROM processing_chunk WHERE account_id = ? '
        'AND segment_uid = ? AND generation = ? ORDER BY idx', (account_id, segment_uid, generation))]
    # Private ranges: the segment's own (sealed at complete) and the upload manifest's, both kept. Unreadable ones fail
    # the job (the decrypt raises) rather than letting it run as if nothing were private.
    private = {(int(r['start_ms']), int(r['end_ms'])) for r in json.loads(key.decrypt(sealed_private))}
    private |= {(int(r['start_ms']), int(r['end_ms'])) for r in manifest.get('private') or []}
    return SegmentInput(start_ms, end_ms, sha256, size, int(manifest.get('forget_revision') or 0), forgotten, chunks,
                        sorted(private))


def read_file(config, key, account_id, relative):
    """A local `audio/` or `voices/` file, opened in memory."""
    return Store(config).read(key, ident_for(account_id, relative), relative)


def open_token(key, account_id, relative, token):
    """A token read back from object storage, opened in memory against the id its path names."""
    return open_sealed(key, ident_for(account_id, relative), token)


def hydrate_remote(config, remote, *, now_ms=None, busy_timeout_ms=db.BUSY_TIMEOUT_MS, capacity=None):
    """Restore remote segments needed by a runnable job or pending Forget to checked local ciphertext. Each segment
    first reserves its bytes and files against the disk floors (`capacity`, the API's when it runs this, so uploads in
    flight count); once one does not fit, it and the rest wait for a later pass."""
    if remote is None:
        return 0
    from ..capacity import data_volume
    from ..errors import Failure
    from . import queue, tiering
    capacity = capacity if capacity is not None else data_volume(config)
    conn = db.connect(config.database_path, busy_timeout_ms=busy_timeout_ms)
    try:
        segments = conn.execute(
            "SELECT DISTINCT s.account_id, s.segment_uid, s.generation, s.tier FROM processing_segment s "
            "WHERE (s.tier IN ('moving', 'remote') OR (s.tier = 'hot' AND s.remote_at IS NOT NULL)) AND (EXISTS (SELECT 1 FROM processing_job j WHERE j.account_id = s.account_id "
            "AND j.segment_uid = s.segment_uid AND j.state IN ('queued', 'retry_wait')) OR EXISTS (SELECT 1 FROM "
            "processing_forget f WHERE f.account_id = s.account_id AND f.segment_uid = s.segment_uid "
            "AND f.state = 'pending')) ORDER BY s.account_id, s.segment_uid").fetchall()
    finally:
        conn.close()
    hydrated = 0
    now = clocks.SYSTEM.now_ms() if now_ms is None else now_ms
    local = Store(config)
    for account_id, segment_uid, generation, tier in segments:
        conn = db.connect(config.database_path, busy_timeout_ms=busy_timeout_ms)
        try:
            cipher = account_key(conn, config, account_id)
            rows = conn.execute('SELECT idx, file, cipher_bytes, cipher_sha256, location FROM processing_chunk WHERE account_id = ? '
                                'AND segment_uid = ? AND generation = ? ORDER BY idx',
                                (account_id, segment_uid, generation)).fetchall()
            expected = conn.execute('SELECT bytes, sha256 FROM processing_segment WHERE account_id = ? AND segment_uid = ?',
                                    (account_id, segment_uid)).fetchone()
        finally:
            conn.close()
        # A hot segment with a kept bucket copy is read back only for the files its disk has lost (a restore).
        fetched = [r for r in rows if r[4] != 'local' or (tier == 'hot' and not _present(local, account_id, r[1], r[2]))]
        if tier == 'hot' and not fetched:
            continue
        refetch = {r[1] for r in fetched}
        try:
            # The token's framing is a few bytes over its ciphertext; each file may also make a directory.
            reservation = capacity.reserve(sum(r[2] for r in fetched) + 4096 * len(fetched), 2 * len(fetched))
        except Failure:
            LOG.warning('processing hydrate deferred: the disk is at its floor')
            break
        try:
            written, digest, size = [], hashlib.sha256(), 0
            try:
                for idx, relative, cipher_bytes, cipher_sha256, location in rows:
                    token = (local.read_token(account_id, relative) if relative not in refetch else
                             tiering.fetch(remote, account_id, relative, expected_sha256=cipher_sha256,
                                           expected_bytes=cipher_bytes))
                    plain = open_sealed(cipher, audio_ident(account_id, segment_uid, generation, idx), token)
                    digest.update(plain)
                    size += len(plain)
                    if relative in refetch:
                        local.write_token(account_id, relative, token)
                        written.append(relative)
                if expected is None or (size, digest.hexdigest()) != tuple(expected):
                    raise Unreadable('the hydrated segment does not match its digest')
            except (tiering.VerifyFailed, Unreadable) as error:
                for relative in written:
                    local.unlink(account_id, relative)
                with db.transaction(config.database_path, busy_timeout_ms=busy_timeout_ms) as charge:
                    for (job_id,) in charge.execute("SELECT job_id FROM processing_job WHERE account_id = ? AND segment_uid = ? "
                                                    "AND state IN ('queued', 'retry_wait')", (account_id, segment_uid)):
                        queue.charge_audio_open(charge, account_id, job_id, 'audio-unreadable', now)
                LOG.warning('processing hydrate: unreadable %s/%s: %s', account_id, segment_uid, type(error).__name__)
                continue
            except tiering.TieringError as error:
                for relative in written:
                    local.unlink(account_id, relative)
                if str(error) != 'object missing':
                    LOG.warning('processing hydrate deferred %s/%s: %s', account_id, segment_uid, type(error).__name__)
                    continue
                with db.transaction(config.database_path, busy_timeout_ms=busy_timeout_ms) as charge:
                    for (job_id,) in charge.execute("SELECT job_id FROM processing_job WHERE account_id = ? AND segment_uid = ? "
                                                    "AND state IN ('queued', 'retry_wait')", (account_id, segment_uid)):
                        queue.charge_audio_open(charge, account_id, job_id, 'audio-unreadable', now)
                continue
            except Exception as error:  # noqa: BLE001 - one unavailable object must not starve later segments.
                for relative in written:
                    local.unlink(account_id, relative)
                LOG.warning('processing hydrate deferred %s/%s: %s', account_id, segment_uid, type(error).__name__)
                continue
            with db.transaction(config.database_path, busy_timeout_ms=busy_timeout_ms) as mark:
                current = mark.execute("SELECT 1 FROM processing_segment WHERE account_id = ? AND segment_uid = ? "
                                       "AND generation = ? AND (tier IN ('moving', 'remote') OR (tier = 'hot' AND remote_at IS NOT NULL))",
                                       (account_id, segment_uid, generation)).fetchone()
                # A local purge still queued from the segment's move (or any purge) may have removed a file written
                # above before this lock was taken: `_named` saw a remote chunk then. Under this lock no purge runs, so
                # every file is checked here; one gone leaves the segment remote for a later pass, its objects kept.
                if current and not all(_present(local, account_id, relative, size)
                                       for _idx, relative, size, _sha, _location in rows if relative in refetch):
                    LOG.warning('processing hydrate deferred %s/%s: a restored file went before it was marked',
                                account_id, segment_uid)
                    current = None
                if current:
                    mark.execute("UPDATE processing_chunk SET location = 'local' WHERE account_id = ? AND segment_uid = ? "
                                 "AND generation = ?", (account_id, segment_uid, generation))
                    # The bucket copy stays: until the next tiering pass checks it again, a disk loss must not take the
                    # only copy of the audio. `remote_at` set on a hot segment is the mark that objects may exist, so
                    # a delete or forget still purges them (`object_tier`).
                    mark.execute("UPDATE processing_segment SET tier = 'hot', remote_at = COALESCE(remote_at, ?), "
                                 "updated_at = ? WHERE account_id = ? AND segment_uid = ?",
                                 (now, now, account_id, segment_uid))
                    hydrated += 1
                else:
                    for relative in written:
                        local.unlink(account_id, relative)
        finally:
            reservation.release()
    return hydrated


def seal_result(key, account_id, job_id, body):
    """`processing_result.body`: the format-1 JSON bytes under the account's key (forget.py reopens it to filter)."""
    account_id_checked(account_id)
    return key.encrypt(bytes(body))


def save_speech(conn, key, account_id, job_id, fingerprint, body, now_ms):
    """Saves a job's speech stage (`processing_speech`, migration 034) under the account's key, only while the job is
    still `running` (a job released or cancelled meanwhile keeps nothing). Replaces an earlier one."""
    account_id_checked(account_id)
    conn.execute('INSERT OR REPLACE INTO processing_speech(job_id, account_id, segment_uid, fingerprint, body, '
                 'created_at) SELECT job_id, account_id, segment_uid, ?, ?, ? FROM processing_job '
                 "WHERE account_id = ? AND job_id = ? AND state = 'running'",
                 (fingerprint, key.encrypt(bytes(body)), now_ms, account_id, job_id))


def load_speech(conn, key, account_id, job_id, fingerprint):
    """The speech stage saved for this job under this fingerprint, opened, or None."""
    account_id_checked(account_id)
    row = conn.execute('SELECT fingerprint, body FROM processing_speech WHERE account_id = ? AND job_id = ?',
                       (account_id, job_id)).fetchone()
    if row is None or row[0] != fingerprint:
        return None
    try:
        return key.decrypt(row[1])
    except (InvalidToken, TypeError):
        return None


# -- What 1.5's voices module (`voices.default_vault`) calls. --------------------------------------------------------

class Vault:
    """The account's data key and `.rcp` files, as track 1.5 uses them: `seal`/`unseal` a document, `write_file`/
    `read_file` one enrollment's PCM, `queue_purge` a file. Every call names the account; the key is unwrapped for
    that call only. Made only while the master key is installed (`vault` raises `keys.Unavailable` otherwise, which
    voices treats as unavailable)."""

    def __init__(self, config):
        from . import keys
        keys.master(config)
        self.config = config
        self.store = Store(config)

    def _key(self, conn, account_id, *, create):
        from . import keys
        cipher = keys.account_key(conn, self.config, account_id, create=create)
        if cipher is None:
            raise keys.Unavailable('the account has no data key')
        return cipher

    def seal(self, conn, account_id, plaintext):
        return self._key(conn, account_id, create=True).encrypt(bytes(plaintext))

    def unseal(self, conn, account_id, token):
        return self._key(conn, account_id, create=False).decrypt(bytes(token))

    def write_file(self, conn, account_id, path, data):
        cipher = self._key(conn, account_id, create=True)
        return self.store.write(cipher, ident_for(account_id, path), path, data)

    def read_file(self, conn, account_id, path):
        return self.store.read(self._key(conn, account_id, create=False), ident_for(account_id, path), path)

    def queue_purge(self, conn, account_id, location, path, *, now_ms=None):
        """Every copy of the file: the local one, and the object once tiering has started (`moving`, `remote`)."""
        now = clocks.SYSTEM.now_ms() if now_ms is None else now_ms
        queued = [queue_purge(conn, account_id, 'local', path, now)]
        if location in ('moving', 'remote'):
            queued.append(queue_purge(conn, account_id, 'remote', path, now))
        return queued


def vault(config):
    return Vault(config)


def _fsync_dir(directory):
    fd = os.open(directory, os.O_RDONLY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def _prune_empty(directory, stop):
    """Remove now-empty directories from `directory` up to, not including, `stop`."""
    directory, stop = Path(directory), Path(stop)
    while directory != stop and directory.is_relative_to(stop):
        try:
            directory.rmdir()
        except OSError:
            return
        _fsync_dir(directory.parent)
        directory = directory.parent


# -- The purge queue (contract 6). -----------------------------------------------------------------------------------

def queue_purge(conn, account_id, location, relative, now_ms, *, tag=None):
    """In the transaction that removes the rows naming it: a local file or a remote object to delete after commit,
    named by its account-relative path (`WHOLE` for the whole local account directory). `tag` (a forget id) lets the
    caller ask later whether everything it queued is gone. Returns the purge id."""
    account_id_checked(account_id)
    if location == 'local':
        path = f'{account_id}/' if relative == WHOLE else f'{account_id}/{relative_checked(relative)}'
    elif location == 'remote':
        path = remote_key(account_id, relative)
    else:
        raise ValueError('location')
    purge_id = (f'{tag_prefix(tag)}{uuid.uuid4()}' if tag is not None else str(uuid.uuid4()))
    conn.execute('INSERT INTO processing_purge(id, account_id, location, path, queued_at) VALUES (?, ?, ?, ?, ?)',
                 (purge_id, account_id, location, path, now_ms))
    return purge_id


def object_tier(tier, remote_at):
    """The tier to pass `queue_chunk`: a hot segment brought back from the bucket keeps its objects (`remote_at` set),
    so its chunks' objects are purged with the rest."""
    return 'remote' if tier == 'hot' and remote_at is not None else tier


def queue_chunk(conn, account_id, file, location, tier, now_ms, *, tag=None):
    """Purges for one `processing_chunk` row that is going away: its local file and, once tiering has touched the
    segment (`moving` or `remote`), its object too (an upload may have reached the bucket before the row was marked).
    Returns the purge ids."""
    queued = []
    if location in ('incoming', 'local') or tier == 'moving':
        queued.append(queue_purge(conn, account_id, 'local', file, now_ms, tag=tag))
    if location == 'remote' or tier in ('moving', 'remote'):
        queued.append(queue_purge(conn, account_id, 'remote', file, now_ms, tag=tag))
    return queued


def tag_prefix(tag):
    return f't:{len(tag)}:{tag}:'


def pending_for(conn, account_id, tag):
    """How many purges queued with `tag` for this account are not yet confirmed."""
    prefix = tag_prefix(tag)
    return conn.execute('SELECT count(*) FROM processing_purge WHERE account_id = ? AND substr(id, 1, ?) = ?',
                        (account_id, len(prefix), prefix)).fetchone()[0]


def remote_pending_for_segment(conn, account_id, segment_uid):
    """How many remote deletions of what a forget's `segment_uid` names are not yet confirmed: a segment's audio (any
    generation), or for `enrollment:<id>` that enrollment's audio (any copy suffix). Whoever queued them."""
    base = f'{REMOTE_PREFIX}{account_id_checked(account_id)}/'
    if segment_uid.startswith(ENROLLMENT_SEGMENT):  # forget.ENROLLMENT
        prefix = f'{base}voices/enrollments/{segment_uid[len(ENROLLMENT_SEGMENT):]}'
        exact = re.compile(re.escape(prefix) + COPY + r'\.rcp')
    else:
        prefix, exact = f'{base}audio/{segment_uid}/', None
    paths = conn.execute("SELECT path FROM processing_purge WHERE account_id = ? AND location = 'remote' "
                         'AND substr(path, 1, ?) = ?', (account_id, len(prefix), prefix)).fetchall()
    return sum(1 for (path,) in paths if exact is None or exact.fullmatch(path))


def _present(local, account_id, relative, size):
    try:
        return local.path(account_id, relative).stat().st_size == size
    except FileNotFoundError:
        return False


def _named(conn, account_id, relative):
    """Whether a live row still names this local file (a purge never removes a file something still uses)."""
    return conn.execute(
        "SELECT 1 FROM processing_chunk WHERE account_id = ? AND file = ? AND location IN ('incoming', 'local') "
        "UNION ALL SELECT 1 FROM processing_enrollment WHERE account_id = ? AND file = ? AND location IN ('local', 'moving') "
        'UNION ALL SELECT 1 FROM first_recap_request WHERE account_id = ? AND file = ? '
        'LIMIT 1',
        (account_id, relative, account_id, relative, account_id, relative)).fetchone() is not None


def _named_remote(conn, account_id, relative):
    """Whether a live row names this object: a remote chunk or enrollment, or one of a generation or enrollment being
    moved (its upload and read-back run outside any lock, so an older purge of the same key must not delete it then)."""
    return conn.execute(
        "SELECT 1 FROM processing_chunk WHERE account_id = ? AND file = ? AND location = 'remote' "
        "UNION ALL SELECT 1 FROM processing_chunk c JOIN processing_segment s ON s.account_id = c.account_id "
        "AND s.segment_uid = c.segment_uid AND s.generation = c.generation "
        "WHERE c.account_id = ? AND c.file = ? AND (s.tier = 'moving' OR s.remote_at IS NOT NULL) "
        "UNION ALL SELECT 1 FROM processing_enrollment WHERE account_id = ? AND file = ? AND location IN ('remote', 'moving') "
        'LIMIT 1',
        (account_id, relative, account_id, relative, account_id, relative)).fetchone() is not None


def purge_one(conn, store, remote, purge_id, now_ms):
    """Inside the caller's BEGIN IMMEDIATE. Returns True when the row is done and gone, False when it stays queued."""
    row = conn.execute('SELECT account_id, location, path FROM processing_purge WHERE id = ?', (purge_id,)).fetchone()
    if row is None:
        return True
    account_id, location, path = row
    try:
        if location == 'local':
            if path == f'{account_id}/':
                if conn.execute('SELECT 1 FROM account WHERE id = ?', (account_id,)).fetchone() is not None:
                    LOG.error('processing purge: refusing to remove a live account directory (purge %s)', purge_id)
                    raise RuntimeError('live account')
                directory = store.account_dir(account_id)
                if directory.exists():
                    shutil.rmtree(directory)
                    _fsync_dir(directory.parent)
            else:
                if not path.startswith(f'{account_id}/'):
                    raise ValueError('purge path outside its account')
                relative = relative_checked(path[len(account_id) + 1:])
                if not _named(conn, account_id, relative):
                    store.unlink(account_id, relative)
        else:
            if not path.startswith(f'{REMOTE_PREFIX}{account_id}/'):
                raise ValueError('purge key outside its account')
            relative = path[len(REMOTE_PREFIX) + len(account_id) + 1:]
            if _named_remote(conn, account_id, relative):
                LOG.warning('processing purge %s: a row still names the object; kept', purge_id)
            else:
                if remote is None:
                    return False  # Tiering is off here; the object waits for a configured client. Never dropped.
                remote.delete(path)
    except Exception as error:  # noqa: BLE001 - the row stays queued and is retried; only the class is logged.
        LOG.warning('processing purge %s failed: %s', purge_id, type(error).__name__)
        conn.execute('UPDATE processing_purge SET attempts = attempts + 1, last_attempt_at = ? WHERE id = ?',
                     (now_ms, purge_id))
        return False
    conn.execute('DELETE FROM processing_purge WHERE id = ?', (purge_id,))
    return True


def run_purges(config, *, remote=None, now_ms=None, ids=None, busy_timeout_ms=db.BUSY_TIMEOUT_MS, account_id=None,
               location=None, settle=True):
    """Each pending purge (or only `ids`, or only `account_id`'s, or only one `location`'s) in its own BEGIN
    IMMEDIATE. `remote` defaults to 1.4's client. Then, with `settle`, forgets whose purges are all confirmed become
    `done` (only `account_id`'s, when given). Returns (done, still_pending).

    The object-store token lives in the API service; its maintenance pass performs remote purges and settling."""
    store = Store(config)
    now = clocks.SYSTEM.now_ms() if now_ms is None else now_ms
    if remote is None:
        remote = remote_client(config)
    conn = db.connect(config.database_path, busy_timeout_ms=busy_timeout_ms)
    try:
        if ids is None:
            where, args = [], []
            if account_id is not None:
                where.append('account_id = ?')
                args.append(account_id_checked(account_id))
            if location is not None:
                where.append('location = ?')
                args.append(location)
            ids = [i for (i,) in conn.execute('SELECT id FROM processing_purge' +
                                              (' WHERE ' + ' AND '.join(where) if where else '') +
                                              ' ORDER BY queued_at, id', args)]
    finally:
        conn.close()
    done = waiting = 0
    for purge_id in ids:
        with db.transaction(config.database_path, busy_timeout_ms=busy_timeout_ms) as conn:
            if purge_one(conn, store, remote, purge_id, now):
                done += 1
            else:
                waiting += 1
    if settle:
        conn = db.connect(config.database_path, busy_timeout_ms=busy_timeout_ms)
        try:
            args = () if account_id is None else (account_id,)
            clause = '' if account_id is None else ' AND account_id = ?'
            segments = conn.execute("SELECT DISTINCT account_id, segment_uid FROM processing_forget WHERE state = 'pending'" +
                                    clause + ' ORDER BY account_id, segment_uid', args).fetchall()
        finally:
            conn.close()
        from . import forget
        for settle_account, segment_uid in segments:
            with db.transaction(config.database_path, busy_timeout_ms=busy_timeout_ms) as conn:
                forget.settle(conn, config, now_ms=now, remote=remote, account_id=settle_account,
                              segment_uid=segment_uid)
        # A partial Forget's enforcement creates a replacement generation and queues the old generation here. Finish
        # those per-file purges in this maintenance pass, then perform the idempotent final done check per segment.
        conn = db.connect(config.database_path, busy_timeout_ms=busy_timeout_ms)
        try:
            new_ids = [i for (i,) in conn.execute('SELECT id FROM processing_purge' +
                                                   ('' if account_id is None else ' WHERE account_id = ?'),
                                                   () if account_id is None else (account_id,)) if i not in ids]
        finally:
            conn.close()
        extra_done, extra_waiting = run_purges(config, remote=remote, now_ms=now, ids=new_ids,
                                               busy_timeout_ms=busy_timeout_ms, account_id=account_id, settle=False)
        done += extra_done
        waiting += extra_waiting
        for settle_account, segment_uid in segments:
            with db.transaction(config.database_path, busy_timeout_ms=busy_timeout_ms) as conn:
                forget.settle(conn, config, now_ms=now, remote=remote, account_id=settle_account,
                              segment_uid=segment_uid)
    return done, waiting
