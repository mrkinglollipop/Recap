"""Audio tiering (contract 5.5): kept audio goes into a dedicated R2 bucket under `processing-audio/<account_id>/`
with a token limited to that bucket. Backup sync and retention cannot see these objects.

Real SQLite (migration 024) and real files; the object store is faked (or an httpx MockTransport for the S3 client).
"""
import datetime
import hashlib
import json
import uuid
from pathlib import Path

import httpx
import pytest
from cryptography.fernet import Fernet

from recap_server import db
from recap_server.migrate import migrate
from recap_server.processing import tiering

DAY = 24 * 3600 * 1000
NOW = 1_768_006_800_000
ACCOUNT = str(uuid.UUID(int=7))
ROOT = Path(__file__).resolve().parents[2]

class Clock:
    def __init__(self, now=NOW):
        self.now = now

    def now_ms(self):
        return self.now


class FakeObjects:
    """An S3 bucket in memory. `fail_put`, `corrupt` and `on_put` inject the failures tiering must survive."""

    def __init__(self):
        self.objects = {}
        self.fail_put = False
        self.corrupt = False
        self.on_put = None

    def put(self, key, data):
        tiering._check_key(key)
        if self.fail_put:
            raise tiering.TieringError('put 500')
        self.objects[key] = bytes(data)
        if self.on_put:
            self.on_put(key)

    def get(self, key):
        tiering._check_key(key)
        data = self.objects.get(key)
        if data is not None and self.corrupt:
            return data[:-1] + bytes([data[-1] ^ 1])
        return data


@pytest.fixture
def env(tmp_path):
    path = tmp_path / 'recap-server.sqlite'
    migrate(path)  # The real tables (migration 024), with the account row they reference.
    conn = db.connect(path)
    conn.execute('INSERT INTO account(id, created_at) VALUES (?, 0)', (ACCOUNT,))
    conn.close()
    return path, tmp_path / 'processing', Fernet(Fernet.generate_key())


def add_segment(env, *, account=ACCOUNT, start_ms=NOW - 31 * DAY, chunks=2, generation=0, plaintext=False):
    path, root, fernet = env
    uid = str(uuid.uuid4())
    conn = db.connect(path)
    files = []
    for idx in range(chunks):
        data = b'audio bytes %d' % idx * 50
        token = data if plaintext else fernet.encrypt(data)
        rel = 'audio/%s/%d/%d.rcp' % (uid, generation, idx)
        target = root / account / rel
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes(token)
        conn.execute('INSERT INTO processing_chunk VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)',
                     (account, uid, generation, idx, 'u', rel, len(token), hashlib.sha256(token).hexdigest(), 'local'))
        files.append((rel, token))
    conn.execute("INSERT INTO processing_segment(account_id, segment_uid, start_ms, end_ms, codec, generation, bytes, "
                 "sha256, phone_sha256, upload_id, chunk_count, private, process, created_at, updated_at) "
                 "VALUES (?, ?, ?, ?, 21, ?, 1, 'x', 'x', 'u', ?, x'', 1, ?, ?)",
                 (account, uid, start_ms, start_ms + 600_000, generation, chunks, start_ms, start_ms))
    conn.close()
    return uid, files


def hosted_scope(env):
    owner, scope = str(uuid.uuid4()), str(uuid.uuid4())
    conn = db.connect(env[0])
    conn.execute('INSERT INTO account(id, created_at) VALUES (?, 0)', (owner,))
    conn.execute('INSERT INTO account(id, created_at) VALUES (?, 0)', (scope,))
    conn.execute('INSERT INTO hosted_enrollment(account_id, enrolled_at, storage_account_id) VALUES (?, ?, ?)',
                 (owner, NOW, scope))
    conn.close()
    return owner, scope


def add_enrollment(env, account, enrollment_id='e1'):
    rel = 'voices/enrollments/%s.rcp' % enrollment_id
    token = env[2].encrypt(b'pcm' * 100)
    target = env[1] / account / rel
    target.parent.mkdir(parents=True, exist_ok=True)
    target.write_bytes(token)
    conn = db.connect(env[0])
    conn.execute("INSERT INTO processing_enrollment VALUES (?, ?, 'lib', ?, 'x', 'local', ?)",
                 (account, enrollment_id, rel, NOW - 31 * DAY))
    conn.close()
    return rel, token


def rows(env, sql, *args):
    conn = db.connect(env[0])
    try:
        return conn.execute(sql, args).fetchall()
    finally:
        conn.close()


def run(env, store, **kwargs):
    return tiering.run(env[0], env[1], store, Clock(), **kwargs)


def test_tiering_is_off_until_a_config_exists(env, tmp_path):
    assert tiering.ObjectStoreConfig.from_env({}) is None
    assert tiering.ObjectStoreConfig.from_env({tiering.CONFIG_ENV: str(tmp_path / 'missing.json')}) is None
    uid, files = add_segment(env)
    assert run(env, None) == {'segments': 0, 'enrollments': 0, 'failed': 0, 'more': False}
    assert rows(env, 'SELECT tier FROM processing_segment') == [('hot',)]
    config = tmp_path / 'store.json'
    config.write_text(json.dumps({'endpoint': 'https://acct.r2.cloudflarestorage.com', 'bucket': 'recap-audio',
                                  'access_key_id': 'id', 'secret_access_key': 'secret'}))
    loaded = tiering.ObjectStoreConfig.from_env({tiering.CONFIG_ENV: str(config)})
    assert (loaded.endpoint, loaded.bucket, loaded.region) == ('acct.r2.cloudflarestorage.com', 'recap-audio', 'auto')
    assert 'secret' not in repr(loaded)
    # The four lines the bucket's credentials are kept in, as they are.
    lines = tmp_path / 'store.txt'
    lines.write_text('bucket=recap-audio\nendpoint=https://acct.r2.cloudflarestorage.com\naccess_key_id=id\n'
                     'secret_access_key=secret\n')
    assert tiering.ObjectStoreConfig.load(lines) == loaded
    # No default bucket: a file without one is refused, never pointed anywhere.
    lines.write_text('endpoint=https://acct.r2.cloudflarestorage.com\naccess_key_id=id\nsecret_access_key=secret\n')
    with pytest.raises(tiering.TieringError, match='bucket'):
        tiering.ObjectStoreConfig.load(lines)


def test_old_audio_moves_verified_then_its_local_copy_is_only_queued_for_purge(env):
    store = FakeObjects()
    uid, files = add_segment(env)
    young, _ = add_segment(env, start_ms=NOW - 6 * DAY)
    assert run(env, store)['segments'] == 1
    for rel, token in files:
        assert store.objects['processing-audio/%s/%s' % (ACCOUNT, rel)] == token, 'ciphertext, byte for byte'
        assert (env[1] / ACCOUNT / rel).read_bytes() == token, 'tiering never unlinks; the purge runner does'
    assert sorted(rows(env, 'SELECT segment_uid, tier, remote_at FROM processing_segment')) == sorted([
        (uid, 'remote', NOW), (young, 'hot', None)])
    assert rows(env, "SELECT location FROM processing_chunk WHERE segment_uid = ?", uid) == [('remote',), ('remote',)]
    assert sorted(rows(env, 'SELECT account_id, location, path FROM processing_purge')) == sorted(
        (ACCOUNT, 'local', ACCOUNT + '/' + rel) for rel, _ in files)
    assert all(not k.startswith('processing-audio/%s/audio/%s' % (ACCOUNT, young)) for k in store.objects)


def test_a_failed_upload_or_a_bad_read_back_leaves_everything_local(env):
    store = FakeObjects()
    uid, files = add_segment(env)
    store.fail_put = True
    assert run(env, store)['failed'] == 1
    store.fail_put, store.corrupt = False, True
    assert run(env, store)['failed'] == 1
    assert rows(env, 'SELECT location FROM processing_chunk') == [('local',), ('local',)]
    assert rows(env, 'SELECT count(*) FROM processing_purge') == [(0,)]
    assert all((env[1] / ACCOUNT / rel).exists() for rel, _ in files)
    store.corrupt = False
    assert run(env, store)['segments'] == 1, 'a later pass finishes the move'
    assert rows(env, 'SELECT tier FROM processing_segment') == [('remote',)]


def test_plaintext_or_a_file_that_differs_from_its_row_is_never_uploaded(env):
    store = FakeObjects()
    add_segment(env, plaintext=True)
    _, files = add_segment(env)
    (env[1] / ACCOUNT / files[0][0]).write_bytes(Fernet(Fernet.generate_key()).encrypt(b'other'))
    assert run(env, store) == {'segments': 0, 'enrollments': 0, 'failed': 1, 'more': False}
    assert store.objects == {}
    assert rows(env, 'SELECT count(*) FROM processing_purge') == [(0,)]


def test_audio_deleted_while_it_uploads_leaves_no_orphan_object(env):
    store = FakeObjects()
    uid, files = add_segment(env)

    def forget_whole_segment(key):  # what track 1.2's forget does in the API meanwhile
        conn = db.connect(env[0])
        conn.execute('DELETE FROM processing_chunk WHERE account_id = ? AND segment_uid = ?', (ACCOUNT, uid))
        conn.execute('DELETE FROM processing_segment WHERE account_id = ? AND segment_uid = ?', (ACCOUNT, uid))
        conn.close()
        store.on_put = None
    store.on_put = forget_whole_segment
    assert run(env, store)['segments'] == 0
    assert sorted(rows(env, 'SELECT location, path FROM processing_purge')) == [
        ('remote', 'processing-audio/%s/%s' % (ACCOUNT, rel)) for rel, _ in files], 'uploaded objects queued for purge'


def test_enrollment_audio_moves_the_same_way(env):
    path, root, fernet = env
    store = FakeObjects()
    rel = 'voices/enrollments/e1.rcp'
    token = fernet.encrypt(b'pcm' * 100)
    (root / ACCOUNT / rel).parent.mkdir(parents=True)
    (root / ACCOUNT / rel).write_bytes(token)
    conn = db.connect(path)
    conn.execute("INSERT INTO processing_enrollment VALUES (?, 'e1', 'lib', ?, 'x', 'local', ?)", (ACCOUNT, rel, NOW - 31 * DAY))
    conn.close()
    assert run(env, store)['enrollments'] == 1
    assert store.objects['processing-audio/%s/%s' % (ACCOUNT, rel)] == token
    assert rows(env, 'SELECT location FROM processing_enrollment') == [('remote',)]
    assert rows(env, 'SELECT location, path FROM processing_purge') == [('local', ACCOUNT + '/' + rel)]


def test_enrollment_audio_stays_here_for_30_days_while_recordings_move_after_7(env):
    # The voiceprint rebuild reads enrollment audio from local disk only.
    path, root, fernet = env
    rel = 'voices/enrollments/e1.rcp'
    (root / ACCOUNT / rel).parent.mkdir(parents=True)
    (root / ACCOUNT / rel).write_bytes(fernet.encrypt(b'pcm' * 100))
    conn = db.connect(path)
    conn.execute("INSERT INTO processing_enrollment VALUES (?, 'e1', 'lib', ?, 'x', 'local', ?)", (ACCOUNT, rel, NOW - 10 * DAY))
    conn.close()
    add_segment(env, start_ms=NOW - 8 * DAY)
    moved = run(env, FakeObjects())
    assert (moved['segments'], moved['enrollments']) == (1, 0)
    assert rows(env, 'SELECT location FROM processing_enrollment') == [('local',)]


def test_an_enrollment_is_marked_moving_before_its_upload(env):
    """A deletion that commits while the upload runs sees `moving` and queues the object's purge (deletion.py,
    forget.py); tiering then finds the row gone and queues the object too, so nothing is left in the bucket."""
    path, root, fernet = env
    rel = 'voices/enrollments/e2.rcp'
    (root / ACCOUNT / rel).parent.mkdir(parents=True)
    (root / ACCOUNT / rel).write_bytes(fernet.encrypt(b'pcm' * 100))
    conn = db.connect(path)
    conn.execute("INSERT INTO processing_enrollment VALUES (?, 'e2', 'lib', ?, 'x', 'local', ?)", (ACCOUNT, rel, NOW - 31 * DAY))
    conn.close()
    store = FakeObjects()
    seen = []

    def deleted_meanwhile(key):
        seen.append(rows(env, "SELECT location FROM processing_enrollment WHERE enrollment_id = 'e2'"))
        conn = db.connect(path)
        conn.execute("DELETE FROM processing_enrollment WHERE enrollment_id = 'e2'")
        conn.close()
    store.on_put = deleted_meanwhile
    assert run(env, store)['enrollments'] == 0
    assert seen == [[('moving',)]]
    assert rows(env, 'SELECT location, path FROM processing_purge') == [
        ('remote', 'processing-audio/%s/%s' % (ACCOUNT, rel))]


def test_read_back_is_in_memory_and_checked(env):
    store = FakeObjects()
    uid, files = add_segment(env, chunks=1)
    run(env, store)
    rel, token = files[0]
    digest = hashlib.sha256(token).hexdigest()
    assert tiering.fetch(store, ACCOUNT, rel, expected_sha256=digest, expected_bytes=len(token)) == token
    store.corrupt = True
    with pytest.raises(tiering.VerifyFailed):
        tiering.fetch(store, ACCOUNT, rel, expected_sha256=digest)


def test_keys_are_only_ever_under_processing_audio():
    assert tiering.object_key(ACCOUNT, 'audio/%s/0/3.rcp' % uuid.UUID(int=9)).startswith('processing-audio/' + ACCOUNT)
    for bad in ('../recap/db.sqlite.gpg', 'audio/x/0/0.rcp', '/audio/a/0/0.rcp', 'objects/a'):
        with pytest.raises(ValueError):
            tiering.object_key(ACCOUNT, bad)
    with pytest.raises(ValueError):
        tiering.object_key('not-an-account', 'voices/enrollments/e.rcp')
    for bad in ('recap/db-20260101T000000000000Z.sqlite.gpg', 'recap/objects/x', 'processing-audio/../recap/x'):
        with pytest.raises(ValueError):
            tiering._check_key(bad)


def test_the_s3_client_signs_path_style_requests_and_refuses_other_prefixes():
    seen = []

    def handler(request):
        seen.append(request)
        return httpx.Response(200, content=b'gAAAAAback') if request.method == 'GET' else httpx.Response(200)
    config = tiering.ObjectStoreConfig('acct.r2.example', 'recap-audio', 'AKID', 'SECRET')
    client = tiering.S3ObjectStore(config, transport=httpx.MockTransport(handler))
    key = 'processing-audio/%s/voices/enrollments/e.rcp' % ACCOUNT
    client.put(key, b'gAAAAAdata')
    assert client.get(key) == b'gAAAAAback'
    put = seen[0]
    assert put.url.host == 'acct.r2.example' and put.url.path == '/recap-audio/' + key
    assert put.headers['x-amz-content-sha256'] == hashlib.sha256(b'gAAAAAdata').hexdigest()
    assert put.headers['authorization'].startswith('AWS4-HMAC-SHA256 Credential=AKID/')
    assert '/auto/s3/aws4_request' in put.headers['authorization']
    with pytest.raises(ValueError):
        client.delete('recap/db-20260101T000000000000Z.sqlite.gpg')
    assert len(seen) == 2, 'refused before any request'


def test_sigv4_matches_the_aws_example():
    # "Example: GET Object" in Amazon S3's Signature Version 4 documentation.
    headers = tiering.sign(method='GET', host='examplebucket.s3.amazonaws.com', path='/test.txt',
                           headers={'Range': 'bytes=0-9'},
                           payload_sha256='e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855',
                           access_key_id='AKIAIOSFODNN7EXAMPLE',
                           secret_access_key='wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY', region='us-east-1',
                           when=datetime.datetime(2013, 5, 24, tzinfo=datetime.timezone.utc))
    assert headers['authorization'].endswith(
        'SignedHeaders=host;range;x-amz-content-sha256;x-amz-date, '
        'Signature=f0e8bdb87c964420e857bd35b5d6ed310bd44f0170aba48dd91039c6036bdb41')

def test_hosted_recording_and_enrollment_stay_local_while_ordinary_audio_moves(env):
    store = FakeObjects()
    owner, scope = hosted_scope(env)
    ordinary_uid, ordinary_files = add_segment(env, account=owner)
    hosted_uid, _ = add_segment(env, account=scope)
    add_enrollment(env, scope, 'e-hosted')
    assert run(env, store) == {'segments': 1, 'enrollments': 0, 'failed': 0, 'more': False}
    assert rows(env, 'SELECT tier FROM processing_segment WHERE account_id=? AND segment_uid=?',
                owner, ordinary_uid) == [('remote',)]
    assert rows(env, 'SELECT tier FROM processing_segment WHERE account_id=? AND segment_uid=?',
                scope, hosted_uid) == [('hot',)]
    assert rows(env, 'SELECT location FROM processing_chunk WHERE account_id=?', scope) == [('local',), ('local',)]
    assert rows(env, 'SELECT location FROM processing_enrollment WHERE account_id=?', scope) == [('local',)]
    assert set(store.objects) == {'processing-audio/%s/%s' % (owner, rel) for rel, _ in ordinary_files}
    assert sorted(rows(env, 'SELECT account_id FROM processing_purge')) == [(owner,), (owner,)]


def test_direct_move_rechecks_hosted_scope_before_uploading_any_audio(env):
    store = FakeObjects()
    _, scope = hosted_scope(env)
    uid, _ = add_segment(env, account=scope)
    add_enrollment(env, scope, 'e-direct')
    assert tiering.move_segment(env[0], env[1], store, Clock(), scope, uid, 0) is False
    assert tiering.move_enrollment(env[0], env[1], store, Clock(), scope, 'e-direct') is False
    assert store.objects == {}
    assert rows(env, 'SELECT tier FROM processing_segment WHERE account_id=?', scope) == [('hot',)]
    assert rows(env, 'SELECT location FROM processing_chunk WHERE account_id=?', scope) == [('local',), ('local',)]
    assert rows(env, 'SELECT location FROM processing_enrollment WHERE account_id=?', scope) == [('local',)]
    assert rows(env, 'SELECT count(*) FROM processing_purge') == [(0,)]
