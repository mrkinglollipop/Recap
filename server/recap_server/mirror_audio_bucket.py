"""Mirror audio in the bucket: copy, verify, then free the server's local storage.

Phone-made audio copies (`mirror_audio_chunks`, MCP6s) can occupy much of a large database and its backups.
With SRVAUD1, phones no longer make these copies for new conversations, so the table only shrinks. Chunks move to
the processing audio bucket (`recap-audio`, using `processing/tiering.py`) under `mirror-audio/<account_id>/<random>`.
The row keeps its bounds, the object's key and the sha256 of the uploaded bytes; its `data` is emptied.

Rules:
- Ciphertext only. Each chunk is already one Fernet token under the account's mirror cipher. It is uploaded byte for
  byte, and anything that does not look like a Fernet token is refused (`tiering.upload_verified`).
- Never the only copy freed. Upload, read back and compare size and sha256, and only then, in one transaction that
  finds the row unchanged, empty its data. A failure at any point leaves the row as it was.
- Every key is new (random) and named by at most one row, so a purge never takes an object a live row names.
- Nothing is left that no row or purge names. A key is queued for purge (`mirror_audio_purge`, not before an hour from
  now) before its upload starts. The commit takes that entry back only while no purge pass has claimed it, so a crash
  or a failure mid-move is cleaned up by the purge pass, and a move that lost the race leaves the row local.
- Deletion: triggers (migration 053) queue the object of every row that goes, cascades included (conversation removed,
  audio replaced, Forget, Delete Account), and the maintenance pass deletes it from the bucket.
- Only complete uploads move. One still being uploaded stays on this host until its last chunk is in.
- Reads (Claude's download, family shares, a replayed chunk PUT) fetch into memory only and check the sha256 before
  the cipher opens it. No copy is written to this host.
- Backups keep the rows (keys and digests). The objects stay in the bucket, which backups do not copy and their
  retention never touches, so a restored database plays the audio again (`check`, run on a restored copy, proves it).
"""
from __future__ import annotations

import hashlib
import logging
import secrets
import time
import uuid
from dataclasses import dataclass

from . import db

LOG = logging.getLogger(__name__)

PREFIX = 'mirror-audio/'  # tiering.PREFIXES
HOLD_MS = 3600 * 1000  # how long a move's own purge entry waits before the purge pass may take it
MOVE_SECONDS = 40.0  # per maintenance pass; the bulk move runs from `recap-server mirror-audio-move`
PURGE_BATCH = 200


class Missing(Exception):
    """The bucket has no object for a moved chunk, or not the one its row names (size or sha256 differ)."""


@dataclass(frozen=True)
class Remote:
    """A moved chunk: the object's key and the sha256 of the ciphertext uploaded."""
    object: str
    sha256: str


def new_key(account_id: str) -> str:
    if str(uuid.UUID(account_id)) != account_id:
        raise ValueError('account id')
    return PREFIX + account_id + '/' + uuid.uuid4().hex


def client():
    """The processing audio bucket's client (closed with `close`), or None while no bucket is set up."""
    from .processing.store import remote_client
    return remote_client(config=None)


def close(remote):
    if remote is not None and hasattr(remote, 'close'):
        remote.close()


def _sha(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def read(where: Remote, remote=None) -> bytes:
    """The chunk's ciphertext from the bucket, checked against its row. Raises Missing when it cannot be had."""
    own = remote is None
    try:
        store = client() if own else remote
    except Exception as error:  # noqa: BLE001 - an unreadable bucket setting: the audio is unavailable, not a 500
        raise Missing() from error
    if store is None:
        raise Missing()
    try:
        data = store.get(where.object)
    except Exception as error:  # noqa: BLE001
        raise Missing() from error
    finally:
        if own:
            close(store)
    if data is None or _sha(data) != where.sha256:
        raise Missing()
    return data


def stored(row_data, row_object, row_sha256):
    """What a SELECT of (data, object, object_sha256) holds: the ciphertext itself, or where it is in the bucket."""
    return row_data if row_object is None else Remote(row_object, row_sha256)


def data_of(value, remote=None) -> bytes:
    """Ciphertext for `stored`'s answer, fetched from the bucket when moved (into memory only)."""
    return read(value, remote) if isinstance(value, Remote) else value


# --- moving ---------------------------------------------------------------------------------------------------------


def _complete_conversations(conn, config, limit):
    """(account_id, conversation_id) whose upload is complete and still has a chunk on this host."""
    from . import mirror, mirror_audio
    found = []
    candidates = conn.execute('SELECT DISTINCT account_id, conversation_id FROM mirror_audio_chunks '
                              'WHERE object IS NULL ORDER BY account_id, conversation_id').fetchall()
    for account_id, conversation_id in candidates:
        try:
            info = mirror_audio._status(conn, mirror.account_cipher(conn, config, account_id), account_id,
                                        conversation_id)
        except Exception as error:  # noqa: BLE001 - an unreadable manifest stays where it is
            LOG.warning('mirror audio move: manifest unreadable: %s', type(error).__name__)
            continue
        if info is not None and info['complete']:
            found.append((account_id, conversation_id))
            if len(found) >= limit:
                break
    return found


def move_chunk(config, store, account_id, conversation_id, index, *, now_ms) -> bool:
    """Move one chunk. True when its row now names the bucket's checked copy; False when there was nothing to move or
    the row changed meanwhile. Raises on an upload or read-back failure (the row is left as it was)."""
    key = new_key(account_id)
    pk = (account_id, conversation_id, index)
    with db.transaction(config.database_path, busy_timeout_ms=config.busy_timeout_ms) as conn:
        row = conn.execute('SELECT data FROM mirror_audio_chunks WHERE account_id = ? AND conversation_id = ? '
                           'AND idx = ? AND object IS NULL', pk).fetchone()
        if row is None:
            return False
        data = bytes(row[0])
        conn.execute('INSERT INTO mirror_audio_purge(object, not_before) VALUES (?, ?)', (key, now_ms + HOLD_MS))
    from .processing.tiering import upload_verified
    try:
        upload_verified(store, key, data)
        return _commit(config, key, pk, data)
    except BaseException:
        # Whatever landed goes, even if a purge pass already deleted before the put landed. Held, as before: a put
        # that timed out here may still be landing in the bucket.
        _requeue(config, key)
        raise


def _commit(config, key, pk, data) -> bool:
    with db.transaction(config.database_path, busy_timeout_ms=config.busy_timeout_ms) as conn:
        if conn.execute('DELETE FROM mirror_audio_purge WHERE object = ? AND claimed = 0', (key,)).rowcount != 1:
            # A purge pass took the entry first. Its delete may have run before this put landed, so queue the key
            # again, unclaimed, so that the claimed pass's own cleanup leaves it for the next pass. The row stays local.
            _queue(conn, key)
            return False
        changed = conn.execute(
            "UPDATE mirror_audio_chunks SET data = x'', object = ?, object_sha256 = ? "
            'WHERE account_id = ? AND conversation_id = ? AND idx = ? AND object IS NULL AND data = ?',
            (key, _sha(data), *pk, data)).rowcount
        if changed != 1:  # gone or replaced while uploading: nothing names the object any more
            _queue(conn, key)
            return False
    return True


def _queue(conn, key, not_before=0):
    conn.execute('INSERT OR REPLACE INTO mirror_audio_purge(object, not_before, claimed) VALUES (?, ?, 0)',
                 (key, not_before))


def _requeue(config, key):
    try:
        with db.transaction(config.database_path, busy_timeout_ms=config.busy_timeout_ms) as conn:
            _queue(conn, key, int(time.time() * 1000) + HOLD_MS)
    except Exception as error:  # noqa: BLE001 - the hold entry, if still there, purges it later anyway
        LOG.warning('mirror audio move: could not queue a failed upload\'s purge: %s', type(error).__name__)


def move(config, store, *, now_ms, seconds=MOVE_SECONDS, conversations=20) -> dict:
    """Move complete uploads' chunks for at most `seconds`. A failure leaves that chunk local and moves on."""
    result = {'moved': 0, 'failed': 0, 'more': False}
    if store is None:
        return result
    deadline = time.monotonic() + seconds
    conn = db.connect(config.database_path, busy_timeout_ms=config.busy_timeout_ms)
    try:
        due = _complete_conversations(conn, config, conversations)
        work = [(a, c, i) for a, c in due for (i,) in conn.execute(
            'SELECT idx FROM mirror_audio_chunks WHERE account_id = ? AND conversation_id = ? AND object IS NULL '
            'ORDER BY idx', (a, c))]
    finally:
        conn.close()
    for account_id, conversation_id, index in work:
        if time.monotonic() >= deadline:
            result['more'] = True
            return result
        try:
            result['moved'] += move_chunk(config, store, account_id, conversation_id, index, now_ms=now_ms)
        except Exception as error:  # noqa: BLE001
            result['failed'] += 1
            LOG.warning('mirror audio move: chunk left local: %s', type(error).__name__)
    result['more'] = len(due) == conversations
    return result


# --- purging --------------------------------------------------------------------------------------------------------


def purge(config, store, *, now_ms, limit=PURGE_BATCH) -> dict:
    """Delete queued objects from the bucket. An entry is claimed before its delete and removed after it, so a move
    that has not committed yet can no longer take it back (its row then stays local)."""
    result = {'purged': 0, 'failed': 0}
    if store is None:
        return result
    token = secrets.randbelow(2 ** 62) + 1  # this pass's claim; another pass's cleanup never matches it
    with db.transaction(config.database_path, busy_timeout_ms=config.busy_timeout_ms) as conn:
        keys = [k for (k,) in conn.execute('SELECT object FROM mirror_audio_purge WHERE not_before <= ? '
                                           'ORDER BY not_before, object LIMIT ?', (now_ms, limit))]
        for key in keys:
            conn.execute('UPDATE mirror_audio_purge SET claimed = ? WHERE object = ?', (token, key))
    for key in keys:
        try:
            with db.transaction(config.database_path, busy_timeout_ms=config.busy_timeout_ms) as conn:
                # Belt and braces: never delete an object a row still names (keys are random, so this never holds).
                if conn.execute('SELECT 1 FROM mirror_audio_chunks WHERE object = ?', (key,)).fetchone():
                    conn.execute('DELETE FROM mirror_audio_purge WHERE object = ?', (key,))
                    LOG.error('mirror audio purge: a row still names a queued object; kept')
                    continue
            store.delete(key)
            with db.transaction(config.database_path, busy_timeout_ms=config.busy_timeout_ms) as conn:
                conn.execute('DELETE FROM mirror_audio_purge WHERE object = ? AND claimed = ?', (key, token))
            result['purged'] += 1
        except Exception as error:  # noqa: BLE001 - stays claimed and queued; the next pass tries again
            result['failed'] += 1
            LOG.warning('mirror audio purge failed: %s', type(error).__name__)
    return result


def maintain(config, store, *, now_ms) -> dict:
    """The maintenance pass's share: purges first (deletions matter most), then a bounded move."""
    done = purge(config, store, now_ms=now_ms)
    done.update(move(config, store, now_ms=now_ms))
    return done


# --- checking ---------------------------------------------------------------------------------------------------------


def check(config, store, database_path) -> dict:
    """Counts only (never content): for every moved chunk in the database at `database_path` (the live one, or a
    restored copy), whether the bucket holds it with the right sha256 and the account's cipher opens it."""
    from . import mirror
    counts = {'local': 0, 'moved': 0, 'ok': 0, 'missing': 0, 'unopened': 0, 'queued_purges': 0}
    conn = db.connect(database_path, busy_timeout_ms=config.busy_timeout_ms)
    try:
        counts['local'] = conn.execute('SELECT count(*) FROM mirror_audio_chunks WHERE object IS NULL').fetchone()[0]
        counts['queued_purges'] = conn.execute('SELECT count(*) FROM mirror_audio_purge').fetchone()[0]
        ciphers = {}
        rows = conn.execute('SELECT account_id, object, object_sha256 FROM mirror_audio_chunks '
                            'WHERE object IS NOT NULL ORDER BY account_id, conversation_id, idx').fetchall()
        for account_id, key, digest in rows:
            counts['moved'] += 1
            try:
                data = read(Remote(key, digest), store)
            except Missing:
                counts['missing'] += 1
                continue
            if account_id not in ciphers:
                ciphers[account_id] = mirror.account_cipher(conn, config, account_id)
            try:
                ciphers[account_id].decrypt(data)
            except Exception:  # noqa: BLE001
                counts['unopened'] += 1
                continue
            counts['ok'] += 1
    finally:
        conn.close()
    return counts
