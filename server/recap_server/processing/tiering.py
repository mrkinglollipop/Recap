"""Audio tiering (contract 5.5): the server moves kept audio to a dedicated R2 bucket under
`processing-audio/<account_id>/`. Its token has access to that bucket only, not to backups.

Rules:
- Off unless `RECAP_PROCESSING_OBJECT_STORE_FILE` names a readable config: `bucket`, `endpoint`, `access_key_id`,
  `secret_access_key` (and optionally `region`, `auto` by default as R2 requires), as JSON or as `name=value` lines.
  There is no default bucket; nothing moves without configuration.
- Ciphertext only. Every `.rcp` file is already one Fernet token under the account's data key (5.1); it is uploaded
  byte for byte, and anything that does not look like a Fernet token is refused, so the bucket never sees plaintext.
- Never the only copy deleted: upload, read the object back and compare size and sha256, then mark the row remote and
  only then queue the local file for purge (the purge runner, track 1.2's, unlinks it). Tiering itself never unlinks
  a local file and never deletes a remote object; an upload that lost its row meanwhile (forget, delete) is queued
  for remote purge in the same transaction that finds it gone. A segment is marked `moving` and an enrollment
  `moving` before its upload starts, so a deletion that commits mid-move queues the object's purge too.
- Every object key starts with `processing-audio/` (or `mirror-audio/`, `mirror_audio_bucket.py`); the client refuses
  any other key.
- Read-back (reprocess, improve, voiceprint rebuild) fetches into memory only.

Candidates: current-generation audio whose recording started more than 7 days ago, and enrollment audio received more
than 30 days ago. Tiering limits disk use on the server. Playback, reprocessing and client read-back fetch moved
segments on demand.
"""
from __future__ import annotations

import base64
import datetime
import hashlib
import hmac
import json
import logging
import os
import re
import uuid
from dataclasses import dataclass
from pathlib import Path
from urllib.parse import quote

from .. import db, hosted_invites

LOG = logging.getLogger(__name__)
logging.getLogger('httpx').setLevel(logging.WARNING)

PREFIX = 'processing-audio/'
# Phone-made mirror audio uses the same bucket token and rules (`mirror_audio_bucket.py`).
PREFIXES = (PREFIX, 'mirror-audio/')
AGE_MS = 7 * 24 * 3600 * 1000
# Enrollment audio stays 30 days: it is small, and the voiceprint rebuild (`voices.rebuild`) reads it from local disk
# only (`Vault.read_file`; `hydrate_remote` brings back segments, not enrollments).
ENROLLMENT_AGE_MS = 30 * 24 * 3600 * 1000
CONFIG_ENV = 'RECAP_PROCESSING_OBJECT_STORE_FILE'
_SCHEME = 'https' + '://'
_RELATIVE = re.compile(r'(?:audio/[0-9a-f-]{36}/\d+/\d+\.rcp|voices/enrollments/[A-Za-z0-9_-]{1,128}(?:\.[0-9a-f]{16})?\.rcp)')


class TieringError(Exception):
    pass


class VerifyFailed(TieringError):
    pass


@dataclass(frozen=True, repr=False)
class ObjectStoreConfig:
    endpoint: str  # host name only, e.g. "<account>.r2.cloudflarestorage.com"
    bucket: str
    access_key_id: str
    secret_access_key: str
    region: str = 'auto'

    @classmethod
    def load(cls, path):
        """None when tiering is not configured (no setting, or no file). The file is JSON or `name=value` lines (the
        form the bucket's credentials are kept in); `endpoint` may carry an https scheme, which is dropped."""
        if not path:
            return None
        path = Path(path)
        if not path.is_file():
            return None
        return cls.parse(path.read_text())

    @classmethod
    def parse(cls, text):
        text = text.strip()
        if text.startswith('{'):
            raw = json.loads(text)
        else:
            raw = {}
            for line in text.splitlines():
                line = line.strip()
                if line and not line.startswith('#'):
                    name, sep, value = line.partition('=')
                    if not sep:
                        raise TieringError('object store config: a line without "="')
                    raw[name.strip()] = value.strip()
        missing = [name for name in ('bucket', 'endpoint', 'access_key_id', 'secret_access_key') if not raw.get(name)]
        if missing:
            raise TieringError('object store config: missing ' + ', '.join(missing))
        endpoint = str(raw['endpoint']).removeprefix(_SCHEME).rstrip('/')
        if not endpoint or '/' in endpoint:
            raise TieringError('endpoint must be a host name')
        return cls(endpoint, str(raw['bucket']), str(raw['access_key_id']), str(raw['secret_access_key']),
                   str(raw.get('region') or 'auto'))

    @classmethod
    def from_env(cls, env=None):
        env = os.environ if env is None else env
        return cls.load(env.get(CONFIG_ENV))


def object_key(account_id: str, relative: str) -> str:
    """`processing-audio/<account_id>/<path relative to the account's directory>` (contract 5.1 layout)."""
    if str(uuid.UUID(account_id)) != account_id:
        raise ValueError('account id')
    if not _RELATIVE.fullmatch(relative):
        raise ValueError('relative path')
    return PREFIX + account_id + '/' + relative


def _check_key(key: str):
    if not key.startswith(PREFIXES) or '..' in key or '//' in key:
        raise ValueError('object key outside ' + ' and '.join(PREFIXES))


def looks_encrypted(data: bytes) -> bool:
    """A Fernet token: urlsafe base64 whose first decoded byte is the version 0x80."""
    if len(data) < 76 or not data.startswith(b'gAAAAA'):
        return False
    try:
        raw = base64.urlsafe_b64decode(data)
    except ValueError:
        return False
    return raw[:1] == b'\x80'


# --- S3 (R2) client, SigV4, no SDK --------------------------------------------------------------------------------


def _hmac(secret: bytes, text: str) -> bytes:
    return hmac.new(secret, text.encode('utf-8'), hashlib.sha256).digest()


def sign(*, method: str, host: str, path: str, headers: dict, payload_sha256: str, access_key_id: str,
         secret_access_key: str, region: str, when: datetime.datetime, query: str = '') -> dict:
    """AWS Signature Version 4 for S3. Returns the headers to send (the given ones plus x-amz-date,
    x-amz-content-sha256 and Authorization)."""
    amz_date = when.strftime('%Y%m%dT%H%M%SZ')
    day = amz_date[:8]
    out = {k.lower(): str(v).strip() for k, v in headers.items()}
    out['host'] = host
    out['x-amz-date'] = amz_date
    out['x-amz-content-sha256'] = payload_sha256
    names = sorted(out)
    canonical = '\n'.join([method, path, query, ''.join('%s:%s\n' % (n, out[n]) for n in names), ';'.join(names),
                           payload_sha256])
    scope = '%s/%s/s3/aws4_request' % (day, region)
    to_sign = '\n'.join(['AWS4-HMAC-SHA256', amz_date, scope, hashlib.sha256(canonical.encode()).hexdigest()])
    signing = _hmac(_hmac(_hmac(_hmac(('AWS4' + secret_access_key).encode(), day), region), 's3'), 'aws4_request')
    signature = hmac.new(signing, to_sign.encode(), hashlib.sha256).hexdigest()
    out['authorization'] = 'AWS4-HMAC-SHA256 Credential=%s/%s, SignedHeaders=%s, Signature=%s' % (
        access_key_id, scope, ';'.join(names), signature)
    del out['host']
    return out


class S3ObjectStore:
    """Path-style S3 on R2: put, get, delete. Every key must be under one of `PREFIXES`."""

    def __init__(self, config: ObjectStoreConfig, *, transport=None, timeout=60.0):
        import httpx
        self._config = config
        self._client = httpx.Client(base_url=_SCHEME + config.endpoint, transport=transport, timeout=timeout)

    def _request(self, method, key, body=b''):
        _check_key(key)
        path = '/' + quote(self._config.bucket, safe='') + '/' + quote(key, safe='/-_.~')
        headers = sign(method=method, host=self._config.endpoint, path=path, headers={},
                       payload_sha256=hashlib.sha256(body).hexdigest(), access_key_id=self._config.access_key_id,
                       secret_access_key=self._config.secret_access_key, region=self._config.region,
                       when=datetime.datetime.now(datetime.timezone.utc))
        return self._client.request(method, path, content=body or None, headers=headers)

    def put(self, key: str, data: bytes):
        response = self._request('PUT', key, data)
        if response.status_code != 200:
            raise TieringError('put %d' % response.status_code)

    def get(self, key: str) -> bytes | None:
        response = self._request('GET', key)
        if response.status_code == 404:
            return None
        if response.status_code != 200:
            raise TieringError('get %d' % response.status_code)
        return response.content

    def delete(self, key: str):
        response = self._request('DELETE', key)
        if response.status_code not in (200, 204, 404):
            raise TieringError('delete %d' % response.status_code)

    def close(self):
        self._client.close()


# --- moving files -------------------------------------------------------------------------------------------------


def _sha(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def upload_verified(store, key: str, data: bytes):
    """Upload, then read the object back and compare size and sha256. Raises VerifyFailed otherwise."""
    if not looks_encrypted(data):
        raise TieringError('refusing to upload bytes that are not a Fernet token')
    store.put(key, data)
    back = store.get(key)
    if back is None or len(back) != len(data) or _sha(back) != _sha(data):
        raise VerifyFailed()


def fetch(store, account_id: str, relative: str, *, expected_sha256: str | None = None, expected_bytes=None) -> bytes:
    """Read-back of one tiered file into memory (the ciphertext; the store opens it with the account's key)."""
    data = store.get(object_key(account_id, relative))
    if data is None:
        raise TieringError('object missing')
    if expected_bytes is not None and len(data) != expected_bytes:
        raise VerifyFailed()
    if expected_sha256 is not None and _sha(data) != expected_sha256:
        raise VerifyFailed()
    return data


def _queue_purge(conn, account_id, location, relative, now):
    """Track 1.2's purge queue (`store.queue_purge`), by the file's path relative to the account directory."""
    from . import store
    store.queue_purge(conn, account_id, location, relative, now)


def due_segments(conn, now, limit):
    """Ids and generations only (no content), across accounts: what is old enough to move."""
    return conn.execute(
        "SELECT account_id, segment_uid, generation FROM processing_segment "
        "WHERE tier IN ('hot', 'moving') AND start_ms <= ? AND NOT EXISTS (SELECT 1 FROM processing_job j WHERE "
        "j.account_id = processing_segment.account_id AND j.segment_uid = processing_segment.segment_uid AND "
        "j.state IN ('queued', 'running', 'retry_wait')) AND NOT EXISTS (SELECT 1 FROM processing_forget f WHERE "
        "f.account_id = processing_segment.account_id AND f.segment_uid = processing_segment.segment_uid AND "
        "f.state = 'pending') AND NOT EXISTS (SELECT 1 FROM hosted_enrollment h WHERE "
        "h.storage_account_id = processing_segment.account_id) "
        'ORDER BY start_ms, account_id, segment_uid LIMIT ?',
        (now - AGE_MS, limit)).fetchall()


def due_enrollments(conn, now, limit):
    return conn.execute(
        "SELECT account_id, enrollment_id FROM processing_enrollment "
        "WHERE location IN ('local', 'moving') AND created_at <= ? AND NOT EXISTS (SELECT 1 FROM hosted_enrollment h "
        "WHERE h.storage_account_id = processing_enrollment.account_id) "
        'ORDER BY created_at, account_id, enrollment_id LIMIT ?',
        (now - ENROLLMENT_AGE_MS, limit)).fetchall()


def _purge_if_gone(db_path, clock, account_id, files, still_sql, still_args):
    """An upload that failed (a read-back mismatch, a timeout) may still have stored its object. When the rows went
    meanwhile (a forget or a deletion, whose own remote purge may already have run before the object landed), queue
    each attempted object's deletion so nothing is left that no row or purge names. While the item is still being
    moved, its rows name the keys and whoever ends it queues their purge."""
    if not files:
        return
    try:
        with db.transaction(db_path) as conn:
            if conn.execute(still_sql, still_args).fetchone() is None:
                now = clock.now_ms()
                for file in files:
                    _queue_purge(conn, account_id, 'remote', file, now)
    except Exception as error:  # noqa: BLE001 - the upload's own failure is what the caller reports
        LOG.warning('tiering: could not queue the failed upload\'s purge: %s', type(error).__name__)


def _object_matches(store, account_id, file, size, digest) -> bool:
    try:
        fetch(store, account_id, file, expected_sha256=digest, expected_bytes=size)
        return True
    except Exception:  # noqa: BLE001 - anything unreadable is simply uploaded again
        return False


def move_segment(db_path, root: Path, store, clock, account_id, segment_uid, generation) -> bool:
    """Moves one segment's current generation. True when it is now remote."""
    with db.transaction(db_path) as conn:
        if hosted_invites.owner_for_storage(conn, account_id) is not None:
            return False
        # A segment brought back from the bucket still has its objects (`remote_at` set): checked, not uploaded again.
        retained = conn.execute('SELECT remote_at IS NOT NULL FROM processing_segment WHERE account_id = ? AND '
                                'segment_uid = ?', (account_id, segment_uid)).fetchone()
        retained = bool(retained and retained[0])
        changed = conn.execute(
            "UPDATE processing_segment SET tier = 'moving', updated_at = ? WHERE account_id = ? AND segment_uid = ? "
            "AND generation = ? AND tier IN ('hot', 'moving')", (clock.now_ms(), account_id, segment_uid, generation)).rowcount
        chunks = conn.execute(
            "SELECT idx, file, cipher_bytes, cipher_sha256, location FROM processing_chunk "
            "WHERE account_id = ? AND segment_uid = ? AND generation = ? ORDER BY idx",
            (account_id, segment_uid, generation)).fetchall()
    if not changed:
        return False
    uploaded, attempted = [], []
    try:
        for idx, file, size, digest, location in chunks:
            if location == 'remote':
                continue
            if location != 'local':
                return False  # an upload still open: leave it for a later pass
            key = object_key(account_id, file)  # checked before any audio is read
            if retained and _object_matches(store, account_id, file, size, digest):
                uploaded.append((idx, file, key))  # the kept copy is good; no local file needed (a restore may lack it)
                continue
            data = (root / account_id / file).read_bytes()
            if len(data) != size or _sha(data) != digest:
                LOG.warning('tiering: local chunk does not match its row; left local')
                return False
            attempted.append(file)
            upload_verified(store, key, data)
            uploaded.append((idx, file, key))
            del data
    except BaseException:
        _purge_if_gone(db_path, clock, account_id, attempted,
                       "SELECT 1 FROM processing_segment WHERE account_id = ? AND segment_uid = ? AND generation = ? "
                       "AND tier = 'moving'", (account_id, segment_uid, generation))
        raise
    now = clock.now_ms()
    with db.transaction(db_path) as conn:
        still = conn.execute("SELECT 1 FROM processing_segment WHERE account_id = ? AND segment_uid = ? "
                             "AND generation = ? AND tier = 'moving'", (account_id, segment_uid, generation)).fetchone()
        for idx, file, key in uploaded:
            marked = still and conn.execute(
                "UPDATE processing_chunk SET location = 'remote' WHERE account_id = ? AND segment_uid = ? "
                "AND generation = ? AND idx = ? AND file = ? AND location = 'local'",
                (account_id, segment_uid, generation, idx, file)).rowcount
            if marked:
                _queue_purge(conn, account_id, 'local', file, now)
            else:
                _queue_purge(conn, account_id, 'remote', file, now)  # its row went away meanwhile: no orphan object
        if not still:
            return False
        conn.execute("UPDATE processing_segment SET tier = 'remote', remote_at = ?, updated_at = ? "
                     "WHERE account_id = ? AND segment_uid = ? AND generation = ?",
                     (now, now, account_id, segment_uid, generation))
    return True


def move_enrollment(db_path, root: Path, store, clock, account_id, enrollment_id) -> bool:
    """Marks the enrollment `moving` before its upload (so a deletion committing meanwhile queues the object's purge
    too), uploads and verifies it, then marks it `remote` and queues the local file for purge."""
    with db.transaction(db_path) as conn:
        if hosted_invites.owner_for_storage(conn, account_id) is not None:
            return False
        row = conn.execute("SELECT file FROM processing_enrollment WHERE account_id = ? AND enrollment_id = ? "
                           "AND location IN ('local', 'moving')", (account_id, enrollment_id)).fetchone()
        if row is not None:
            conn.execute("UPDATE processing_enrollment SET location = 'moving' WHERE account_id = ? "
                         "AND enrollment_id = ? AND location = 'local'", (account_id, enrollment_id))
    if row is None:
        return False
    file = row[0]
    key = object_key(account_id, file)  # checked before any audio is read
    data = (root / account_id / file).read_bytes()
    try:
        upload_verified(store, key, data)
    except BaseException:
        _purge_if_gone(db_path, clock, account_id, [file],
                       "SELECT 1 FROM processing_enrollment WHERE account_id = ? AND enrollment_id = ? AND file = ? "
                       "AND location = 'moving'", (account_id, enrollment_id, file))
        raise
    del data
    now = clock.now_ms()
    with db.transaction(db_path) as conn:
        marked = conn.execute("UPDATE processing_enrollment SET location = 'remote' WHERE account_id = ? "
                              "AND enrollment_id = ? AND file = ? AND location = 'moving'",
                              (account_id, enrollment_id, file)).rowcount
        if marked:
            _queue_purge(conn, account_id, 'local', file, now)
        else:
            _queue_purge(conn, account_id, 'remote', file, now)
    return bool(marked)


def run(db_path, root: Path, store, clock, *, limit=50) -> dict:
    """One pass: at most `limit` segments and `limit` enrollments. A failure leaves that item local and moves on."""
    if store is None:
        return {'segments': 0, 'enrollments': 0, 'failed': 0, 'more': False}
    now = clock.now_ms()
    conn = db.connect(db_path)
    try:
        segments = due_segments(conn, now, limit)
        enrollments = due_enrollments(conn, now, limit)
    finally:
        conn.close()
    moved = {'segments': 0, 'enrollments': 0, 'failed': 0}
    for account_id, segment_uid, generation in segments:
        try:
            moved['segments'] += move_segment(db_path, root, store, clock, account_id, segment_uid, generation)
        except Exception as error:
            moved['failed'] += 1
            LOG.warning('tiering: segment left local: %s', type(error).__name__)
    for account_id, enrollment_id in enrollments:
        try:
            moved['enrollments'] += move_enrollment(db_path, root, store, clock, account_id, enrollment_id)
        except Exception as error:
            moved['failed'] += 1
            LOG.warning('tiering: enrollment left local: %s', type(error).__name__)
    moved['more'] = len(segments) == limit or len(enrollments) == limit
    return moved
