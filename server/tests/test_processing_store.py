"""Cloud processing track 1.2: keys, the encrypted store, purges and the server's half of Forget (contract 5, 6.1, 6.4).

Two accounts side by side throughout: everything done to one is checked to leave the other's rows, files and readable
contents exactly as they were. 1.3's routes and 1.4's object storage and 1.5's voice rebuild are faked here.
"""
import hashlib
import json
import os
import struct
import uuid

import pytest
from cryptography.fernet import Fernet

from conftest import Harness
from recap_server import db, deletion
from recap_server.config import DAY_MS, Config
from recap_server.processing import audit, forget, keys, queue, store as stores
from recap_server.processing import voice_quality as vq
from recap_server.processing import voices as real_voices

START = 1768006800000  # the segment's start, wall ms
RECORDS = 100          # 2 s of 20 ms frames
SOUND = bytes([0x08]) + bytes(range(1, 21))


# -- Helpers shared with test_processing_account_deletion.py. ---------------------------------------------------------

def master_harness(tmp_path, **overrides):
    secrets = tmp_path / 'secrets'
    secrets.mkdir(exist_ok=True)
    path = secrets / 'processing_master.key'
    if not path.exists():
        keys.generate(path)
    return Harness(tmp_path, processing_master_key_file=path, **overrides)


def capture(start=START, records=RECORDS, *, ring_from=None):
    """A pendant capture file (CaptureStore.swift): live records 20 ms apart, every one with sound."""
    out = bytearray(b'RCAPOPUS' + struct.pack('<HBQ', 1, 21, start))
    for i in range(records):
        source = 1 if ring_from is not None and i >= ring_from else 0
        out += struct.pack('<QHHQBI', start + 20 * i, i, i, 7, source, len(SOUND)) + SOUND
    return bytes(out)


def frames(data):
    """(arrival, opus) per record."""
    return [(arrival, opus) for _o, _e, arrival, _s, opus in forget._records(data)]


class FakeRemote:
    """1.4's object-storage client as this track uses it."""

    def __init__(self):
        self.objects, self.deleted, self.fail = {}, [], False

    def get(self, key):
        assert key.startswith('processing-audio/')  # tiering.PREFIX: never the backup's objects
        return self.objects.get(key)

    def put(self, key, data):
        assert key.startswith('processing-audio/')
        self.objects[key] = data

    def delete(self, key):
        assert key.startswith('processing-audio/')
        if self.fail:
            raise OSError('unreachable')
        self.deleted.append(key)
        self.objects.pop(key, None)


class SpyVoices:
    """1.5's real `voices.rebuild_after_forget`, called through: records the call and the documents as of the call."""

    def __init__(self):
        self.calls = []

    def rebuild_after_forget(self, conn, config, account_id, profile_keys, *, now_ms):
        cipher = keys.account_key(conn, config, account_id, create=False)
        bodies = {k: json.loads(cipher.decrypt(b)) for k, b in conn.execute(
            'SELECT profile_key, body FROM processing_voice_profile WHERE account_id = ?', (account_id,))}
        self.calls.append((account_id, list(profile_keys), bodies))
        return real_voices.rebuild_after_forget(conn, config, account_id, profile_keys, now_ms=now_ms)


@pytest.fixture
def voices(monkeypatch):
    spy = SpyVoices()
    monkeypatch.setattr(forget, 'voices_module', lambda: spy)
    return spy


def result_body(uid, start=START):
    return {'format': 1, 'segment_uid': uid, 'start_ms': start,
            'pieces': [{'start_ms': start + 0, 'end_ms': start + 150, 'text': 'kept before',
                        'words': [[start, start + 100, 'kept']]},
                       {'start_ms': start + 250, 'end_ms': start + 350, 'text': 'the forgotten words',
                        'words': [[start + 250, start + 300, 'forgotten']]},
                       {'start_ms': start + 1000, 'end_ms': start + 1500, 'text': 'kept after'}],
            'batches': [{'batch_start_ms': start, 'through_ms': start + 2000,
                         'turns': [{'start_ms': start, 'end_ms': start + 150, 'label': 'S1'},
                                   {'start_ms': start + 260, 'end_ms': start + 340, 'label': 'S2'},
                                   {'start_ms': start + 1000, 'end_ms': start + 1500, 'label': 'S1'}]}],
            'naming': {'rule': 'match-v1', 'turns': [
                {'batch_start_ms': start, 'start_ms': start + 260, 'person_key': '12', 'profile_key': '7'},
                {'batch_start_ms': start, 'start_ms': start + 1000, 'person_key': '12', 'profile_key': '7'}]}}


def voice(axis):
    vector = [0.0] * 256
    vector[axis] = 1.0
    return vq.encode_b64(vector)


def profile_body(uid, start=START, enrollment='e1'):
    """A voice document in 1.5's stored form (contract 4.1), so the real rebuild runs on it."""
    def sample(key, axis, turn, enrolled=None):
        return {'sample_key': key, 'kind': 'tagged', 'weight': 1.0, 'embedding': voice(axis), 'created_at': 1,
                'turn': turn, 'enrollment': enrolled}
    return {'library_id': 'lib', 'revision': 3, 'kind': 'person', 'person_key': '12', 'centroid': voice(0),
            'negatives': [],
            'samples': [sample('1', 0, {'segment_uid': uid, 'start_ms': start + 260, 'end_ms': start + 340}),
                        sample('2', 1, {'segment_uid': uid, 'start_ms': start + 1000, 'end_ms': start + 1500}),
                        sample('3', 2, None, {'enrollment_id': enrollment, 'seconds': 24.0})],
            'rejected_turns': [{'segment_uid': uid, 'start_ms': start + 300, 'end_ms': start + 320}]}


def seed(harness, person, uid=None, data=None, *, chunk_bytes=1024, enrollment='e1', remote=None, profile='7'):
    """What 1.3's upload complete and 1.4's worker would leave: a stored segment in several chunks, a done job and its
    result, a voice document and an enrollment's PCM. With `remote`, the audio sits in (fake) object storage."""
    uid = uid or str(uuid.uuid4())
    data = capture() if data is None else data
    config, store, now = harness.config, stores.Store(harness.config), harness.clock.now_ms()
    upload, job = str(uuid.uuid4()), str(uuid.uuid4())
    with db.transaction(config.database_path) as conn:
        cipher = keys.account_key(conn, config, person.account_id, now_ms=now)
        count = -(-len(data) // chunk_bytes)
        conn.execute("INSERT INTO processing_segment(account_id, segment_uid, start_ms, end_ms, codec, generation, bytes, "
                     "sha256, phone_sha256, upload_id, chunk_count, private, process, tier, created_at, updated_at) "
                     "VALUES (?, ?, ?, ?, 21, 0, ?, ?, ?, ?, ?, ?, 1, ?, ?, ?)",
                     (person.account_id, uid, START, START + 20 * RECORDS, len(data), hashlib.sha256(data).hexdigest(),
                      hashlib.sha256(data).hexdigest(), upload, count, cipher.encrypt(b'[]'),
                      'remote' if remote is not None else 'hot', now, now))
        conn.execute("INSERT INTO processing_upload(account_id, upload_id, segment_uid, manifest, state, created_at) "
                     "VALUES (?, ?, ?, ?, 'complete', ?)", (person.account_id, upload, uid, cipher.encrypt(b'{}'), now))
        for index in range(count):
            relative = stores.audio_path(uid, 0, index)
            ident = stores.audio_ident(person.account_id, uid, 0, index)
            piece = data[index * chunk_bytes:(index + 1) * chunk_bytes]
            if remote is not None:
                token = stores.seal(cipher, ident, piece)
                remote.objects[stores.remote_key(person.account_id, relative)] = token
                size, digest, location = len(token), hashlib.sha256(token).hexdigest(), 'remote'
            else:
                size, digest = store.write(cipher, ident, relative, piece)
                location = 'local'
            conn.execute('INSERT INTO processing_chunk VALUES (?, ?, 0, ?, ?, ?, ?, ?, ?)',
                         (person.account_id, uid, index, upload, relative, size, digest, location))
        conn.execute("INSERT INTO processing_job(job_id, account_id, segment_uid, upload_id, generation, kind, state, "
                     "lease_expires_at, created_at) VALUES (?, ?, ?, ?, 0, 'process', 'done', ?, ?)",
                     (job, person.account_id, uid, upload, now, now))
        conn.execute('INSERT INTO processing_result(job_id, account_id, segment_uid, format, body, created_at) '
                     'VALUES (?, ?, ?, 1, ?, ?)',
                     (job, person.account_id, uid, cipher.encrypt(json.dumps(result_body(uid)).encode()), now))
        conn.execute("INSERT INTO processing_voice_profile VALUES (?, ?, 'lib', 3, ?, ?)",
                     (person.account_id, profile, cipher.encrypt(json.dumps(profile_body(uid, enrollment=enrollment)).encode()), now))
        relative = stores.enrollment_path(enrollment)
        store.write(cipher, stores.enrollment_ident(person.account_id, enrollment), relative, b'\x01\x00' * 4000)
        conn.execute("INSERT INTO processing_enrollment VALUES (?, ?, 'lib', ?, ?, 'local', ?)",
                     (person.account_id, enrollment, relative, hashlib.sha256(b'\x01\x00' * 4000).hexdigest(), now))
    return uid


def stored_audio(harness, person, uid, remote=None):
    """The segment's current audio, decrypted and checked chunk by chunk."""
    with db.transaction(harness.config.database_path) as conn:
        cipher = keys.account_key(conn, harness.config, person.account_id, create=False)
        generation, sha256 = conn.execute('SELECT generation, sha256 FROM processing_segment WHERE account_id = ? '
                                          'AND segment_uid = ?', (person.account_id, uid)).fetchone()
        pieces = []
        for idx, file, location in conn.execute('SELECT idx, file, location FROM processing_chunk WHERE account_id = ? '
                                                'AND segment_uid = ? AND generation = ? ORDER BY idx',
                                                (person.account_id, uid, generation)):
            token = (remote.objects[stores.remote_key(person.account_id, file)] if location == 'remote'
                     else stores.Store(harness.config).read_token(person.account_id, file))
            pieces.append(stores.open_sealed(cipher, stores.audio_ident(person.account_id, uid, generation, idx), token))
    data = b''.join(pieces)
    assert hashlib.sha256(data).hexdigest() == sha256
    return generation, data


def decrypted(harness, person, table, where=''):
    with db.transaction(harness.config.database_path) as conn:
        cipher = keys.account_key(conn, harness.config, person.account_id, create=False)
        column = 'body'
        return [json.loads(cipher.decrypt(b)) for (b,) in conn.execute(
            f'SELECT {column} FROM {table} WHERE account_id = ? {where}', (person.account_id,))]


def apply(harness, person, forget_id, uid, start, end, remote=None):
    with db.transaction(harness.config.database_path) as conn:
        state = forget.apply(conn, harness.config, person.account_id,
                             {'forget_id': forget_id, 'segment_uid': uid, 'start_ms': start, 'end_ms': end},
                             now_ms=harness.clock.now_ms(), remote=remote)
    return state


def forget_state(harness, person, forget_id):
    return harness.rows('SELECT state, whole FROM processing_forget WHERE account_id = ? AND forget_id = ?',
                        (person.account_id, forget_id))[0]


def snapshot(harness, person):
    """Everything one account holds: rows (sealed values decrypted) and files (decrypted)."""
    report = audit.counts(harness.config, person.account_id)
    files = {}
    store = stores.Store(harness.config)
    for relative in store.files(person.account_id):
        files[relative] = hashlib.sha256(store.read_token(person.account_id, relative)).hexdigest()
    return report, files, decrypted(harness, person, 'processing_result'), \
        decrypted(harness, person, 'processing_voice_profile')


# -- Keys. -----------------------------------------------------------------------------------------------------------

def test_without_a_master_key_the_server_starts_and_processing_is_unavailable(tmp_path):
    harness = Harness(tmp_path)  # no RECAP_PROCESSING_MASTER_KEY_FILE
    assert not keys.available(harness.config)
    a = harness.account()
    with harness.client() as client:  # startup (deletion.run_due, the mirror rewrap) runs and serves
        assert client.get('/v1/me', headers=a.headers).status_code == 200
    with db.transaction(harness.config.database_path) as conn:
        with pytest.raises(keys.Unavailable) as raised:
            keys.account_key(conn, harness.config, a.account_id)
    assert raised.value.status == 503 and raised.value.code == 'processing-unavailable'
    assert harness.rows('SELECT count(*) FROM processing_account_key') == [(0,)]


def test_a_configured_but_missing_master_key_is_never_created(tmp_path):
    path = tmp_path / 'secrets' / 'processing_master.key'
    path.parent.mkdir()
    harness = Harness(tmp_path, processing_master_key_file=path)
    a = harness.account()
    with harness.client() as client:
        assert client.get('/v1/me', headers=a.headers).status_code == 200
    harness.clock.advance(8 * DAY_MS)
    deletion.run_due(harness.config, harness.storage, now_ms=harness.clock.now_ms())
    assert not path.exists() and list(path.parent.iterdir()) == []
    assert not keys.available(harness.config)


def test_a_master_key_inside_the_data_directory_is_refused(tmp_path):
    config = Config(data_dir=tmp_path, processing_master_key_file=tmp_path / 'processing_master.key')
    (tmp_path / 'processing_master.key').write_bytes(Fernet.generate_key())
    with pytest.raises(keys.Unavailable, match='inside RECAP_DATA_DIR'):
        keys.master(config)
    with pytest.raises(SystemExit, match='inside RECAP_DATA_DIR'):
        keys.generate(tmp_path / 'sub' / 'k', data_dir=tmp_path)


def test_generate_writes_once_0400_and_check_never_prints_the_key(tmp_path, capsys):
    out = tmp_path / 'processing_master.key'
    assert keys.main(['generate', '--out', str(out)]) == 0
    raw = out.read_bytes()
    Fernet(raw)
    assert out.stat().st_mode & 0o777 == 0o400
    with pytest.raises(SystemExit, match='already exists'):
        keys.main(['generate', '--out', str(out)])
    assert out.read_bytes() == raw
    assert keys.main(['check', str(out)]) == 0
    printed = capsys.readouterr().out
    assert raw.decode() not in printed and 'mode 0400' in printed and keys.fingerprint(raw) in printed
    assert Config.from_env({'RECAP_DATA_DIR': str(tmp_path / 'd'), 'RECAP_PROCESSING_MASTER_KEY_FILE': str(out)}
                           ).processing_master_key_file == out


def test_account_keys_are_separate_wrapped_and_never_replaced(tmp_path):
    harness = master_harness(tmp_path)
    a, b = harness.account(), harness.account()
    with db.transaction(harness.config.database_path) as conn:
        key_a = keys.account_key(conn, harness.config, a.account_id, now_ms=1)
        key_b = keys.account_key(conn, harness.config, b.account_id, now_ms=1)
        assert keys.account_key(conn, harness.config, a.account_id).decrypt(key_a.encrypt(b'x')) == b'x'
        sealed = key_a.encrypt(b'only a')
        with pytest.raises(Exception):
            key_b.decrypt(sealed)
    (wrapped_a,), (wrapped_b,) = harness.rows('SELECT wrapped FROM processing_account_key ORDER BY account_id = ?',
                                              (b.account_id,))
    for wrapped in (wrapped_a, wrapped_b):
        assert b'"key"' not in wrapped  # stored only wrapped
    # A's wrapped key copied onto B's row does not open as B's.
    with db.transaction(harness.config.database_path) as conn:
        conn.execute('UPDATE processing_account_key SET wrapped = ? WHERE account_id = ?', (wrapped_a, b.account_id))
        with pytest.raises(keys.Unavailable, match='another account'):
            keys.account_key(conn, harness.config, b.account_id)
        conn.execute('UPDATE processing_account_key SET wrapped = ? WHERE account_id = ?', (wrapped_b, b.account_id))
    # A different master key opens nothing and makes nothing new.
    harness.config.processing_master_key_file.chmod(0o600)
    harness.config.processing_master_key_file.write_bytes(Fernet.generate_key())
    with db.transaction(harness.config.database_path) as conn:
        with pytest.raises(keys.Unavailable, match='does not open'):
            keys.account_key(conn, harness.config, a.account_id)
    assert harness.rows('SELECT wrapped FROM processing_account_key WHERE account_id = ?', (a.account_id,)) == \
        [(wrapped_a,)]


# -- .rcp files. -------------------------------------------------------------------------------------------------------

def test_files_are_sealed_bound_to_their_logical_id_and_hold_no_plaintext(tmp_path):
    harness = master_harness(tmp_path)
    a, b = harness.account(), harness.account()
    store, uid, secret = stores.Store(harness.config), str(uuid.uuid4()), b'the words nobody else may read' * 10
    with db.transaction(harness.config.database_path) as conn:
        key_a = keys.account_key(conn, harness.config, a.account_id)
        key_b = keys.account_key(conn, harness.config, b.account_id)
    ident = stores.audio_ident(a.account_id, uid, 0, 0)
    store.write(key_a, ident, stores.audio_path(uid, 0, 0), secret)
    for path in harness.config.processing_dir.rglob('*'):
        if path.is_file():
            assert b'nobody else' not in path.read_bytes() and not path.name.startswith('.tmp-')
    assert store.read(key_a, ident, stores.audio_path(uid, 0, 0)) == secret
    token = store.read_token(a.account_id, stores.audio_path(uid, 0, 0))
    for wrong in (stores.audio_ident(a.account_id, uid, 1, 0), stores.audio_ident(a.account_id, uid, 0, 1),
                  stores.audio_ident(a.account_id, str(uuid.uuid4()), 0, 0),
                  stores.audio_ident(b.account_id, uid, 0, 0)):
        with pytest.raises(stores.Unreadable):
            stores.open_sealed(key_a, wrong, token)
    with pytest.raises(stores.Unreadable):
        stores.open_sealed(key_b, stores.audio_ident(b.account_id, uid, 0, 0), token)
    assert harness.config.processing_dir.stat().st_mode & 0o777 == 0o700
    with pytest.raises(ValueError):
        store.path(a.account_id, '../' + b.account_id + '/audio/x/0/0.rcp')


def test_a_chunk_written_at_incoming_validates_after_the_move_without_reencryption(tmp_path):
    harness = master_harness(tmp_path)
    a = harness.account()
    store, uid, upload = stores.Store(harness.config), str(uuid.uuid4()), str(uuid.uuid4())
    with db.transaction(harness.config.database_path) as conn:
        cipher = keys.account_key(conn, harness.config, a.account_id)
    ident = stores.audio_ident(a.account_id, uid, 0, 2)
    store.write(cipher, ident, stores.incoming_path(upload, 2), b'chunk two')
    before = store.read_token(a.account_id, stores.incoming_path(upload, 2))
    store.move(a.account_id, stores.incoming_path(upload, 2), stores.audio_path(uid, 0, 2))
    assert store.read_token(a.account_id, stores.audio_path(uid, 0, 2)) == before  # byte for byte
    assert store.read(cipher, ident, stores.audio_path(uid, 0, 2)) == b'chunk two'
    assert store.files(a.account_id) == [stores.audio_path(uid, 0, 2)]  # the emptied incoming directory went too


# -- Purges, and no deletion for any other reason. ----------------------------------------------------------------

def test_purges_remove_only_what_was_queued_and_remote_waits_for_a_client(tmp_path):
    harness = master_harness(tmp_path)
    a, b = harness.account(), harness.account()
    uid_a, uid_b = seed(harness, a), seed(harness, b)
    keep_b = snapshot(harness, b)
    first, second = stores.audio_path(uid_a, 0, 0), stores.audio_path(uid_a, 0, 1)
    with db.transaction(harness.config.database_path) as conn:
        conn.execute('DELETE FROM processing_chunk WHERE account_id = ? AND file = ?', (a.account_id, first))
        stores.queue_purge(conn, a.account_id, 'local', first, 1)
        stores.queue_purge(conn, a.account_id, 'local', second, 1)  # still named by a chunk row: kept
        stores.queue_purge(conn, a.account_id, 'remote', first, 1)
    assert stores.run_purges(harness.config, now_ms=2) == (2, 1)  # no tiering client: the remote row waits
    files = stores.Store(harness.config).files(a.account_id)
    assert first not in files and second in files
    remote = FakeRemote()
    remote.fail = True
    assert stores.run_purges(harness.config, remote=remote, now_ms=3) == (0, 1)
    assert harness.rows('SELECT attempts FROM processing_purge') == [(1,)]
    remote.fail = False
    assert stores.run_purges(harness.config, remote=remote, now_ms=4) == (1, 0)
    assert remote.deleted == [stores.remote_key(a.account_id, first)]
    assert snapshot(harness, b) == keep_b


def test_audio_is_never_deleted_by_age(tmp_path):
    harness = master_harness(tmp_path)
    a = harness.account()
    uid = seed(harness, a)
    before = snapshot(harness, a)
    for _ in range(3):
        harness.clock.advance(5 * 365 * DAY_MS)
        deletion.run_due(harness.config, harness.storage, now_ms=harness.clock.now_ms())
        stores.run_purges(harness.config, now_ms=harness.clock.now_ms())
    assert snapshot(harness, a) == before
    assert stored_audio(harness, a, uid)[1] == capture()


# -- Forget (6.1), two accounts side by side. --------------------------------------------------------------------------

def test_the_capture_rewrite_matches_the_phones_rule():
    data = capture()
    # Frames whose arrival is in [200, 400) or whose 20 ms overlaps it: walls 200..380 (record 9's wall 180 ends at 200).
    out = forget.silence(data, [(START + 200, START + 400)])
    assert len(frames(out)) == RECORDS and out[:19] == data[:19]
    for i, (arrival, opus) in enumerate(frames(out)):
        assert arrival == START + 20 * i
        assert opus == (forget.SILENCE if 10 <= i < 20 else SOUND), i
    assert forget.holds_sound(data, [(START + 200, START + 400)])
    assert not forget.holds_sound(out, [(START + 200, START + 400)])
    assert forget.silence(out, [(START + 200, START + 400)]) == out
    # A ring record after a live one keeps its own arrival as its wall (CaptureWallClock.map).
    mixed = capture(ring_from=50)
    assert [o for _a, o in frames(forget.silence(mixed, [(START + 1000, START + 1001)]))].count(forget.SILENCE) == 1
    # A truncated final record is dropped, as the phone's rewriter drops an unreadable remainder.
    assert len(frames(forget.silence(data[:-5], [(START, START + 20)]))) == RECORDS - 1


def test_a_partial_forget_rewrites_audio_results_and_voices_of_that_account_only(tmp_path, voices):
    harness = master_harness(tmp_path)
    a, b = harness.account(), harness.account()
    uid_a, uid_b = seed(harness, a), seed(harness, b)
    keep_b = snapshot(harness, b)
    old_files = set(stores.Store(harness.config).files(a.account_id))
    # A queued job on A's segment moves to the new generation.
    with db.transaction(harness.config.database_path) as conn:
        conn.execute("INSERT INTO processing_job(job_id, account_id, segment_uid, upload_id, generation, kind, state, "
                     "lease_expires_at, created_at) VALUES ('j-open', ?, ?, 'u', 0, 'improve', 'queued', 99, 1)",
                     (a.account_id, uid_a))

    assert apply(harness, a, 'fr-1', uid_a, START + 200, START + 400) == 'pending'  # purges not confirmed yet
    generation, audio = stored_audio(harness, a, uid_a)
    assert generation == 1
    assert [o for _a, o in frames(audio)] == [forget.SILENCE if 10 <= i < 20 else SOUND for i in range(RECORDS)]
    (body,) = decrypted(harness, a, 'processing_result')
    assert [p['text'] for p in body['pieces']] == ['kept before', 'kept after']
    assert 'forgotten' not in json.dumps(body)
    assert [t['label'] for t in body['batches'][0]['turns']] == ['S1', 'S1']
    assert [t['start_ms'] for t in body['naming']['turns']] == [START + 1000]
    (doc,) = decrypted(harness, a, 'processing_voice_profile')
    assert [s['sample_key'] for s in doc['samples']] == ['2', '3'] and doc['rejected_turns'] == []
    assert [(account, keys_) for account, keys_, _bodies in voices.calls] == [(a.account_id, ['7'])]
    assert [s['sample_key'] for s in voices.calls[0][2]['7']['samples']] == ['2', '3']  # rebuilt from what is left
    assert harness.rows("SELECT state, generation FROM processing_job WHERE account_id = ? AND kind = 'improve' "
                        'ORDER BY created_at, state', (a.account_id,)) == [('cancelled', 0), ('queued', 1)]

    stores.run_purges(harness.config, now_ms=harness.clock.now_ms())
    assert forget_state(harness, a, 'fr-1') == ('done', 0)
    files = set(stores.Store(harness.config).files(a.account_id))
    assert not (files & {f for f in old_files if f.startswith('audio/')})
    assert all(f.startswith(f'audio/{uid_a}/1/') or f.startswith('voices/') for f in files)
    assert snapshot(harness, b) == keep_b
    assert stored_audio(harness, b, uid_b)[1] == capture()
    # The same forget again changes nothing and stays done.
    assert apply(harness, a, 'fr-1', uid_a, START + 200, START + 400) == 'done'
    assert stored_audio(harness, a, uid_a)[0] == 1


def test_a_whole_segment_forget_deletes_its_audio_results_and_open_jobs(tmp_path, voices):
    harness = master_harness(tmp_path)
    a, b = harness.account(), harness.account()
    uid_a, uid_b = seed(harness, a), seed(harness, b)
    keep_b = snapshot(harness, b)
    with db.transaction(harness.config.database_path) as conn:
        conn.execute("INSERT INTO processing_job(job_id, account_id, segment_uid, upload_id, generation, kind, state, "
                     "lease_expires_at, created_at) VALUES ('j-open', ?, ?, 'u', 0, 'improve', 'running', 99, 1)",
                     (a.account_id, uid_a))
    apply(harness, a, 'fr-all', uid_a, START - 5, START + 20 * RECORDS + 5)
    stores.run_purges(harness.config, now_ms=harness.clock.now_ms())
    assert forget_state(harness, a, 'fr-all') == ('done', 1)
    report = audit.counts(harness.config, a.account_id)
    assert report['rows']['processing_segment'] == report['rows']['processing_chunk'] == 0
    assert report['rows']['processing_upload'] == report['rows']['processing_result'] == 0
    # Job ids and states are kept (6.4): the done job stays done, the open one is cancelled.
    assert sorted(harness.rows('SELECT state FROM processing_job WHERE account_id = ?', (a.account_id,))) == \
        [('cancelled',), ('done',)]
    assert not [f for f in stores.Store(harness.config).files(a.account_id) if f.startswith('audio/')]
    assert snapshot(harness, b) == keep_b


def test_a_forget_on_audio_in_object_storage_rewrites_it_and_deletes_the_old_objects(tmp_path, voices):
    harness = master_harness(tmp_path)
    a, b = harness.account(), harness.account()
    remote = FakeRemote()
    uid_a, uid_b = seed(harness, a, remote=remote), seed(harness, b, remote=remote)
    b_objects = {k: v for k, v in remote.objects.items() if b.account_id in k}
    assert apply(harness, a, 'fr-r', uid_a, START + 200, START + 400) == 'pending'  # no client given: left pending
    assert stored_audio(harness, a, uid_a, remote)[0] == 0
    assert apply(harness, a, 'fr-r', uid_a, START + 200, START + 400, remote=remote) == 'pending'
    assert stores.hydrate_remote(harness.config, remote, now_ms=harness.clock.now_ms()) == 1
    stores.run_purges(harness.config, remote=remote, now_ms=harness.clock.now_ms())
    generation, audio = stored_audio(harness, a, uid_a, remote)
    assert generation == 1 and not forget.holds_sound(audio, [(START + 200, START + 400)])
    assert forget_state(harness, a, 'fr-r') == ('done', 0)
    assert not [k for k in remote.objects if a.account_id in k]
    assert {k: v for k, v in remote.objects.items() if b.account_id in k} == b_objects


def test_an_enrollment_forget_removes_its_audio_and_samples(tmp_path, voices):
    harness = master_harness(tmp_path)
    a, b = harness.account(), harness.account()
    seed(harness, a, enrollment='e1'), seed(harness, b, enrollment='e1')
    keep_b = snapshot(harness, b)
    apply(harness, a, 'fr-e', 'enrollment:e1', 1, 2)
    stores.run_purges(harness.config, now_ms=harness.clock.now_ms())
    assert forget_state(harness, a, 'fr-e')[0] == 'done'
    assert audit.counts(harness.config, a.account_id)['rows']['processing_enrollment'] == 0
    assert not [f for f in stores.Store(harness.config).files(a.account_id) if f.startswith('voices/')]
    (doc,) = decrypted(harness, a, 'processing_voice_profile')
    assert [s['sample_key'] for s in doc['samples']] == ['1', '2']
    assert voices.calls and voices.calls[0][:2] == (a.account_id, ['7'])
    assert snapshot(harness, b) == keep_b


def test_a_forget_is_not_done_until_the_voice_rebuild_returns(tmp_path, monkeypatch):
    harness = master_harness(tmp_path)
    a = harness.account()
    uid = seed(harness, a)
    monkeypatch.setattr(forget, 'voices_module', lambda: None)  # 1.5 not deployed
    apply(harness, a, 'fr-v', uid, START + 200, START + 400)
    stores.run_purges(harness.config, now_ms=harness.clock.now_ms())
    assert forget_state(harness, a, 'fr-v')[0] == 'pending'
    (doc,) = decrypted(harness, a, 'processing_voice_profile')
    assert len(doc['samples']) == 3  # left whole until a rebuild can follow the change

    class Broken:
        def rebuild_after_forget(self, *args, **kwargs):
            raise RuntimeError('rebuild failed')
    monkeypatch.setattr(forget, 'voices_module', lambda: Broken())
    stores.run_purges(harness.config, now_ms=harness.clock.now_ms())
    assert forget_state(harness, a, 'fr-v')[0] == 'pending'
    assert len(decrypted(harness, a, 'processing_voice_profile')[0]['samples']) == 3

    monkeypatch.setattr(forget, 'voices_module', lambda: real_voices)  # 1.5 deployed: its real rebuild
    stores.run_purges(harness.config, now_ms=harness.clock.now_ms())  # the purge runner settles it
    assert forget_state(harness, a, 'fr-v')[0] == 'done'
    assert [s['sample_key'] for s in decrypted(harness, a, 'processing_voice_profile')[0]['samples']] == ['2', '3']


def test_a_tombstone_masks_a_later_upload_and_a_changed_forget_id_conflicts(tmp_path, voices):
    harness = master_harness(tmp_path)
    a = harness.account()
    uid = str(uuid.uuid4())
    assert apply(harness, a, 'fr-early', uid, START + 200, START + 400) == 'done'  # nothing stored yet
    seed(harness, a, uid)  # the upload completes later; 1.3's complete calls enforce_segment
    with db.transaction(harness.config.database_path) as conn:
        assert forget.enforce_segment(conn, harness.config, a.account_id, uid, now_ms=harness.clock.now_ms())
    assert not forget.holds_sound(stored_audio(harness, a, uid)[1], [(START + 200, START + 400)])
    with pytest.raises(Exception) as raised:
        apply(harness, a, 'fr-early', uid, START, START + 1)
    assert getattr(raised.value, 'code', None) == 'conflict'


def test_audit_prints_counts_and_ids_only(tmp_path, capsys, monkeypatch, voices):
    harness = master_harness(tmp_path)
    a = harness.account()
    seed(harness, a)
    monkeypatch.setenv('RECAP_DATA_DIR', str(harness.config.data_dir))
    assert audit.main([a.account_id]) == 0
    printed = capsys.readouterr().out
    report = json.loads(printed)
    assert report['rows']['processing_segment'] == 1 and report['data_key'] is True and report['files'] >= 2
    assert 'forgotten' not in printed and 'kept' not in printed
    assert os.path.basename(str(harness.config.processing_dir)) == 'processing'


# -- What 1.4's worker calls (worker.ModuleBackend.STORE, PR 415). -----------------------------------------------------

def test_the_worker_interface_reads_one_accounts_segment(tmp_path):
    harness = master_harness(tmp_path)
    a, b = harness.account(), harness.account()
    remote = FakeRemote()
    uid = seed(harness, a)
    far = seed(harness, a, remote=remote, enrollment='e2', profile='8')
    seed(harness, b, uid)  # the same segment uid in the other account
    with db.transaction(harness.config.database_path) as conn:
        cipher = keys.account_key(conn, harness.config, a.account_id, create=False)
        manifest = cipher.encrypt(json.dumps({'forget_revision': 4, 'forgotten': [
            {'start_ms': START + 40, 'end_ms': START + 60}]}).encode())
        conn.execute('UPDATE processing_upload SET manifest = ? WHERE account_id = ? AND segment_uid = ?',
                     (manifest, a.account_id, uid))
        conn.execute("INSERT INTO processing_forget VALUES (?, 'fr-w', ?, ?, ?, 0, 'pending', 1, NULL)",
                     (a.account_id, uid, START + 100, START + 120))
        key = stores.account_key(conn, harness.config, a.account_id)
        segment = stores.job_segment(conn, key, a.account_id, uid, 0)
        with pytest.raises(stores.StaleGeneration):
            stores.job_segment(conn, key, a.account_id, uid, 1)
        tiered = stores.job_segment(conn, key, a.account_id, far, 0)
    assert (segment.start_ms, segment.forget_revision, segment.bytes) == (START, 4, len(capture()))
    assert segment.forgotten == [(START + 40, START + 60), (START + 100, START + 120)]
    data = b''.join(stores.read_file(harness.config, key, a.account_id, c.file) for c in segment.chunks)
    assert data == capture() and hashlib.sha256(data).hexdigest() == segment.sha256
    assert {c.location for c in tiered.chunks} == {'remote'}
    tokens = [remote.get(stores.remote_key(a.account_id, c.file)) for c in tiered.chunks]
    assert b''.join(stores.open_token(key, a.account_id, c.file, t) for c, t in zip(tiered.chunks, tokens)) == capture()
    with pytest.raises(stores.Unreadable):  # B's file at the same path does not open with A's key
        stores.read_file(harness.config, key, b.account_id, segment.chunks[0].file)
    assert json.loads(key.decrypt(stores.seal_result(key, a.account_id, 'job', b'{"format":1}'))) == {'format': 1}


def test_delete_account_names_every_object_of_a_segment_left_moving(tmp_path, monkeypatch):
    harness = master_harness(tmp_path)
    a = harness.account()
    remote = FakeRemote()
    uid = seed(harness, a)
    relative = stores.audio_path(uid, 0, 0)
    # Tiering uploaded the first chunk and was stopped before it marked the row (tier 'moving').
    remote.objects[stores.remote_key(a.account_id, relative)] = stores.Store(harness.config).read_token(
        a.account_id, relative)
    with db.transaction(harness.config.database_path) as conn:
        conn.execute("UPDATE processing_segment SET tier = 'moving' WHERE account_id = ?", (a.account_id,))
        conn.execute('UPDATE account SET deletion_requested_at = 1 WHERE id = ?', (a.account_id,))
    monkeypatch.setattr(stores, 'remote_client', lambda config: remote)
    deletion.run_due(harness.config, harness.storage, now_ms=harness.clock.now_ms())
    assert remote.objects == {} and stores.remote_key(a.account_id, relative) in remote.deleted
    assert harness.rows('SELECT count(*) FROM processing_purge') == [(0,)]


# -- Security review of PR 420. -----------------------------------------------------------------------------------------

def test_a_wrong_but_valid_master_key_makes_no_new_account_key(tmp_path):
    harness = master_harness(tmp_path)
    a, b = harness.account(), harness.account()
    with db.transaction(harness.config.database_path) as conn:
        keys.account_key(conn, harness.config, a.account_id, now_ms=1)
    harness.config.processing_master_key_file.chmod(0o600)
    harness.config.processing_master_key_file.write_bytes(Fernet.generate_key())  # another file installed
    with db.transaction(harness.config.database_path) as conn:
        with pytest.raises(keys.Unavailable, match='does not match the stored keys'):
            keys.account_key(conn, harness.config, b.account_id, now_ms=2)
    assert harness.rows('SELECT account_id FROM processing_account_key') == [(a.account_id,)]


def test_an_enrollment_caught_mid_move_loses_its_object_to_a_forget_and_to_delete_account(tmp_path, voices,
                                                                                            monkeypatch):
    harness = master_harness(tmp_path)
    a, b = harness.account(), harness.account()
    seed(harness, a, enrollment='e1'), seed(harness, b, enrollment='e1')
    remote = FakeRemote()
    files = {}
    for person in (a, b):
        (file,) = harness.rows('SELECT file FROM processing_enrollment WHERE account_id = ?', (person.account_id,))[0]
        files[person.account_id] = file
        # Tiering marked it `moving` and its upload reached the bucket before the row was marked `remote`.
        remote.objects[stores.remote_key(person.account_id, file)] = b'gAAAAA-token'
        with db.transaction(harness.config.database_path) as conn:
            conn.execute("UPDATE processing_enrollment SET location = 'moving' WHERE account_id = ?",
                         (person.account_id,))
    apply(harness, a, 'fr-e', 'enrollment:e1', 1, 2)
    stores.run_purges(harness.config, remote=remote, now_ms=harness.clock.now_ms())
    assert stores.remote_key(a.account_id, files[a.account_id]) in remote.deleted
    assert stores.remote_key(b.account_id, files[b.account_id]) in remote.objects  # B untouched
    with db.transaction(harness.config.database_path) as conn:
        conn.execute('UPDATE account SET deletion_requested_at = 1 WHERE id = ?', (b.account_id,))
    monkeypatch.setattr(stores, 'remote_client', lambda config: remote)
    deletion.run_due(harness.config, harness.storage, now_ms=harness.clock.now_ms())
    assert remote.objects == {} and stores.remote_key(b.account_id, files[b.account_id]) in remote.deleted


def test_a_failing_processing_purge_never_stops_cleanup(tmp_path, monkeypatch):
    harness = master_harness(tmp_path)

    def broken(*args, **kwargs):
        raise OSError('disk')
    monkeypatch.setattr(stores, 'run_purges', broken)
    deletion.cleanup(harness.config, harness.storage)  # logs and returns


def test_cleanup_settles_local_forgets_without_object_store_credentials(tmp_path, monkeypatch):
    # No bucket (the deploy default until host step 3): the maintenance pass still finishes a local Forget.
    harness = master_harness(tmp_path)
    a = harness.account()
    uid = seed(harness, a)
    monkeypatch.setattr(stores, 'remote_client', lambda config: (_ for _ in ()).throw(OSError('not configured')))
    assert apply(harness, a, 'fr-local', uid, START + 200, START + 400) == 'pending'
    deletion.cleanup(harness.config, harness.storage, now_ms=harness.clock.now_ms())
    assert forget_state(harness, a, 'fr-local') == ('done', 0)
    assert harness.rows('SELECT count(*) FROM processing_purge') == [(0,)]
    generation, audio = stored_audio(harness, a, uid)
    assert generation == 1 and not forget.holds_sound(audio, [(START + 200, START + 400)])


def test_api_hydrates_remote_partial_forget_rewrites_and_purges_old_generation(tmp_path, voices):
    harness = master_harness(tmp_path)
    a = harness.account()
    remote = FakeRemote()
    uid = seed(harness, a, remote=remote)
    old = set(remote.objects)
    assert apply(harness, a, 'fr-remote', uid, START + 200, START + 400) == 'pending'
    assert stores.hydrate_remote(harness.config, remote, now_ms=harness.clock.now_ms()) == 1
    stores.run_purges(harness.config, remote=remote, now_ms=harness.clock.now_ms())
    generation, audio = stored_audio(harness, a, uid)
    assert generation == 1 and not forget.holds_sound(audio, [(START + 200, START + 400)])
    assert old <= set(remote.deleted) and forget_state(harness, a, 'fr-remote')[0] == 'done'


def test_a_hydrated_forget_stays_pending_until_the_buckets_old_audio_is_deleted(tmp_path, voices):
    harness = master_harness(tmp_path)
    a = harness.account()
    remote = FakeRemote()
    uid = seed(harness, a, remote=remote)
    old = set(remote.objects)
    assert apply(harness, a, 'fr-remote', uid, START + 200, START + 400) == 'pending'
    assert stores.hydrate_remote(harness.config, remote, now_ms=harness.clock.now_ms()) == 1
    remote.fail = True  # the bucket refuses the DELETEs; the local rewrite and its purges still succeed
    stores.run_purges(harness.config, remote=remote, now_ms=harness.clock.now_ms())
    generation, audio = stored_audio(harness, a, uid)
    assert generation == 1 and not forget.holds_sound(audio, [(START + 200, START + 400)])
    assert old <= set(remote.objects), 'the forgotten audio is still in the bucket'
    assert forget_state(harness, a, 'fr-remote')[0] == 'pending', 'so the forget is not done'
    remote.fail = False
    harness.clock.advance(3_600_000)
    stores.run_purges(harness.config, remote=remote, now_ms=harness.clock.now_ms())
    assert not old & set(remote.objects) and forget_state(harness, a, 'fr-remote')[0] == 'done'


def test_an_enrollment_forget_waits_for_an_earlier_untagged_delete_of_its_object(tmp_path, voices):
    harness = master_harness(tmp_path)
    a = harness.account()
    seed(harness, a, enrollment='e1')
    remote = FakeRemote()
    (file,) = harness.rows('SELECT file FROM processing_enrollment WHERE account_id = ?', (a.account_id,))[0]
    key = stores.remote_key(a.account_id, file)
    remote.objects[key] = b'gAAAAA-token'
    with db.transaction(harness.config.database_path) as conn:  # as a profile DELETE leaves it: no row, one purge
        conn.execute('DELETE FROM processing_enrollment WHERE account_id = ?', (a.account_id,))
        stores.queue_purge(conn, a.account_id, 'remote', file, harness.clock.now_ms())
        stores.queue_purge(conn, a.account_id, 'remote', 'voices/enrollments/e10.rcp', harness.clock.now_ms())
    remote.fail = True
    apply(harness, a, 'fr-e', 'enrollment:e1', 1, 2)
    stores.run_purges(harness.config, remote=remote, now_ms=harness.clock.now_ms())
    assert key in remote.objects and forget_state(harness, a, 'fr-e')[0] == 'pending'
    with db.transaction(harness.config.database_path) as conn:
        assert stores.remote_pending_for_segment(conn, a.account_id, 'enrollment:e1') == 1, 'e10 is not e1'
    remote.fail = False
    harness.clock.advance(3_600_000)
    stores.run_purges(harness.config, remote=remote, now_ms=harness.clock.now_ms())
    assert key not in remote.objects and forget_state(harness, a, 'fr-e')[0] == 'done'


def test_hydration_keeps_the_disk_floor_and_waits_for_room(tmp_path):
    from recap_server.capacity import Capacity
    harness = master_harness(tmp_path)
    a = harness.account()
    remote = FakeRemote()
    uid = seed(harness, a, remote=remote)
    with db.transaction(harness.config.database_path) as conn:
        conn.execute("UPDATE processing_job SET state = 'queued' WHERE account_id = ? AND segment_uid = ?",
                     (a.account_id, uid))
    floor = 10 * 1024 * 1024
    free = {'bytes': floor + 1024}  # a kilobyte over the floor: less than the segment's ciphertext
    capacity = Capacity(lambda: free['bytes'], lambda: 10 ** 9, floor, 0)
    before = harness.rows('SELECT count(*) FROM processing_purge')
    assert stores.hydrate_remote(harness.config, remote, now_ms=harness.clock.now_ms(), capacity=capacity) == 0
    assert harness.rows('SELECT tier FROM processing_segment WHERE account_id = ? AND segment_uid = ?',
                        (a.account_id, uid)) == [('remote',)]
    assert not list(stores.Store(harness.config).account_dir(a.account_id).glob('audio/**/*.rcp'))
    assert harness.rows('SELECT count(*) FROM processing_purge') == before and capacity.held() == 0
    free['bytes'] = floor + 64 * 1024 * 1024
    assert stores.hydrate_remote(harness.config, remote, now_ms=harness.clock.now_ms(), capacity=capacity) == 1
    assert capacity.held() == 0, 'the reservation is released once the segment is written'


def test_missing_remote_audio_is_charged_and_eventually_fails_instead_of_blocking_queue(tmp_path):
    harness = master_harness(tmp_path)
    a = harness.account()
    remote = FakeRemote()
    uid = seed(harness, a, remote=remote)
    remote.objects.clear()
    with db.transaction(harness.config.database_path) as conn:
        conn.execute("UPDATE processing_job SET state = 'queued' WHERE account_id = ? AND segment_uid = ?",
                     (a.account_id, uid))
    for _ in range(3):
        stores.hydrate_remote(harness.config, remote, now_ms=harness.clock.now_ms())
    assert harness.rows('SELECT state, error, attempts_audio FROM processing_job WHERE account_id = ?',
                        (a.account_id,)) == [('failed', 'audio-unreadable', 3)]


def test_a_queued_segment_interrupted_while_moving_is_hydrated_and_made_runnable(tmp_path):
    harness = master_harness(tmp_path)
    a = harness.account()
    remote = FakeRemote()
    uid = seed(harness, a, remote=remote)
    with db.transaction(harness.config.database_path) as conn:
        conn.execute("UPDATE processing_segment SET tier = 'moving' WHERE account_id = ? AND segment_uid = ?",
                     (a.account_id, uid))
        conn.execute("UPDATE processing_job SET state = 'queued' WHERE account_id = ? AND segment_uid = ?",
                     (a.account_id, uid))
    assert stores.hydrate_remote(harness.config, remote, now_ms=harness.clock.now_ms()) == 1
    assert harness.rows('SELECT tier FROM processing_segment WHERE account_id = ? AND segment_uid = ?',
                        (a.account_id, uid)) == [('hot',)]
    with db.transaction(harness.config.database_path) as conn:
        assert queue.pick(conn, harness.clock.now_ms())['segment_uid'] == uid


def _chunk_files(harness, person, uid):
    return [f for (f,) in harness.rows('SELECT file FROM processing_chunk WHERE account_id = ? AND segment_uid = ? '
                                       'ORDER BY idx', (person.account_id, uid))]


def test_an_older_remote_purge_never_deletes_an_object_of_a_generation_being_moved(tmp_path):
    from recap_server.processing import tiering
    harness = master_harness(tmp_path)
    a = harness.account()
    uid = seed(harness, a)  # hot, several chunks
    files = _chunk_files(harness, a, uid)
    assert len(files) > 1
    with db.transaction(harness.config.database_path) as conn:  # e.g. a hydration's delete that kept failing
        stores.queue_purge(conn, a.account_id, 'remote', files[0], harness.clock.now_ms())
    remote, ran = FakeRemote(), []
    real_put = remote.put

    def put(key, data):  # a request's purges run between this generation's uploads and tiering's final mark
        real_put(key, data)
        if key == stores.remote_key(a.account_id, files[1]) and not ran:
            ran.append(stores.run_purges(harness.config, remote=remote, now_ms=harness.clock.now_ms(),
                                         location='remote'))
    remote.put = put
    assert tiering.move_segment(harness.config.database_path, stores.Store(harness.config).root, remote, harness.clock,
                                a.account_id, uid, 0)
    assert ran and not remote.deleted, 'the object the move had just uploaded was kept'
    assert harness.rows('SELECT tier FROM processing_segment WHERE account_id = ? AND segment_uid = ?',
                        (a.account_id, uid)) == [('remote',)]
    stores.run_purges(harness.config, remote=remote, now_ms=harness.clock.now_ms())  # the move's local purges
    assert stored_audio(harness, a, uid, remote)[0] == 0


def test_a_local_purge_racing_hydration_leaves_the_segment_remote_and_its_objects_kept(tmp_path, monkeypatch):
    harness = master_harness(tmp_path)
    a = harness.account()
    remote = FakeRemote()
    uid = seed(harness, a, remote=remote)
    files = _chunk_files(harness, a, uid)
    with db.transaction(harness.config.database_path) as conn:
        conn.execute("UPDATE processing_job SET state = 'queued' WHERE account_id = ? AND segment_uid = ?",
                     (a.account_id, uid))
        stores.queue_purge(conn, a.account_id, 'local', files[0], harness.clock.now_ms())  # left by the move
    objects = dict(remote.objects)
    real_write, ran = stores.Store.write_token, []

    def write_token(self, account_id, relative, token):  # a request's purges run after the restore, before the mark
        real_write(self, account_id, relative, token)
        if relative == files[-1] and not ran:
            ran.append(stores.run_purges(harness.config, now_ms=harness.clock.now_ms(), location='local'))
    monkeypatch.setattr(stores.Store, 'write_token', write_token)
    assert stores.hydrate_remote(harness.config, remote, now_ms=harness.clock.now_ms()) == 0
    assert ran and harness.rows('SELECT tier FROM processing_segment WHERE account_id = ? AND segment_uid = ?',
                                (a.account_id, uid)) == [('remote',)]
    assert harness.rows("SELECT count(*) FROM processing_purge WHERE location = 'remote'") == [(0,)]
    assert remote.objects == objects
    assert not list(stores.Store(harness.config).account_dir(a.account_id).glob('audio/**/*.rcp'))
    assert stores.hydrate_remote(harness.config, remote, now_ms=harness.clock.now_ms()) == 1  # the next pass
    stores.run_purges(harness.config, remote=remote, now_ms=harness.clock.now_ms())
    assert stored_audio(harness, a, uid)[0] == 0 and remote.objects == objects  # the bucket copy stays


def _hydrated_with_kept_copy(tmp_path):
    harness = master_harness(tmp_path)
    a = harness.account()
    remote = FakeRemote()
    uid = seed(harness, a, remote=remote)
    objects = dict(remote.objects)
    with db.transaction(harness.config.database_path) as conn:
        conn.execute("UPDATE processing_job SET state = 'queued' WHERE segment_uid = ?", (uid,))
    assert stores.hydrate_remote(harness.config, remote, now_ms=harness.clock.now_ms()) == 1
    stores.run_purges(harness.config, remote=remote, now_ms=harness.clock.now_ms())
    return harness, a, uid, remote, objects


def test_hydrating_audio_for_a_job_keeps_the_bucket_copy(tmp_path, voices):
    harness, a, uid, remote, objects = _hydrated_with_kept_copy(tmp_path)
    assert remote.objects == objects and not remote.deleted
    assert harness.rows('SELECT tier, remote_at IS NOT NULL FROM processing_segment WHERE segment_uid = ?',
                        (uid,)) == [('hot', 1)]
    assert list(stores.Store(harness.config).account_dir(a.account_id).glob('audio/**/*.rcp'))


def test_tiering_a_hydrated_segment_again_checks_the_kept_copy_and_frees_the_disk(tmp_path, voices):
    from recap_server.processing import tiering
    harness, a, uid, remote, objects = _hydrated_with_kept_copy(tmp_path)
    puts = []
    real_put = remote.put
    remote.put = lambda key, data: (puts.append(key), real_put(key, data))
    root = stores.Store(harness.config).root
    assert tiering.move_segment(harness.config.database_path, root, remote, harness.clock, a.account_id, uid, 0)
    stores.run_purges(harness.config, remote=remote, now_ms=harness.clock.now_ms())
    assert not puts and remote.objects == objects and not remote.deleted
    assert harness.rows('SELECT tier FROM processing_segment WHERE segment_uid = ?', (uid,)) == [('remote',)]
    assert not list(stores.Store(harness.config).account_dir(a.account_id).glob('audio/**/*.rcp'))


def test_tiering_uploads_again_when_the_kept_copy_is_gone(tmp_path, voices):
    from recap_server.processing import tiering
    harness, a, uid, remote, objects = _hydrated_with_kept_copy(tmp_path)
    remote.objects.clear()
    root = stores.Store(harness.config).root
    assert tiering.move_segment(harness.config.database_path, root, remote, harness.clock, a.account_id, uid, 0)
    assert remote.objects == objects


def test_tiering_a_hydrated_segment_needs_no_local_file_when_the_kept_copy_is_good(tmp_path, voices):
    from recap_server.processing import tiering
    harness, a, uid, remote, objects = _hydrated_with_kept_copy(tmp_path)
    for f in stores.Store(harness.config).account_dir(a.account_id).glob('audio/**/*.rcp'):
        f.unlink()
    root = stores.Store(harness.config).root
    assert tiering.move_segment(harness.config.database_path, root, remote, harness.clock, a.account_id, uid, 0)
    assert remote.objects == objects


def test_a_hydrated_segment_whose_local_files_are_lost_is_read_back_from_the_kept_copy(tmp_path, voices):
    harness, a, uid, remote, objects = _hydrated_with_kept_copy(tmp_path)
    assert stores.hydrate_remote(harness.config, remote, now_ms=harness.clock.now_ms()) == 0  # files present: nothing
    files = list(stores.Store(harness.config).account_dir(a.account_id).glob('audio/**/*.rcp'))
    for f in files:
        f.unlink()  # a disk loss, then a restore of the database
    assert stores.hydrate_remote(harness.config, remote, now_ms=harness.clock.now_ms()) == 1
    assert sorted(files) == sorted(stores.Store(harness.config).account_dir(a.account_id).glob('audio/**/*.rcp'))
    assert remote.objects == objects and not remote.deleted


def test_a_whole_forget_of_a_hydrated_segment_deletes_the_kept_copy(tmp_path, voices):
    harness, a, uid, remote, objects = _hydrated_with_kept_copy(tmp_path)
    apply(harness, a, 'fr-kept', uid, START, START + 20 * RECORDS, remote=remote)
    stores.run_purges(harness.config, remote=remote, now_ms=harness.clock.now_ms())
    assert not remote.objects and set(objects) <= set(remote.deleted)


def test_a_partial_forget_of_a_hydrated_segment_deletes_the_kept_copy(tmp_path, voices):
    harness, a, uid, remote, objects = _hydrated_with_kept_copy(tmp_path)
    apply(harness, a, 'fr-kept2', uid, START + 200, START + 400, remote=remote)
    stores.run_purges(harness.config, remote=remote, now_ms=harness.clock.now_ms())
    assert not remote.objects and set(objects) <= set(remote.deleted)


def test_a_forget_during_a_failed_tier_upload_leaves_no_object_behind(tmp_path, voices):
    """The forget commits (and its remote purge runs) while the PUT is in flight; the PUT then lands but its read-back
    fails. The object it stored is queued for deletion, for a segment and for an enrollment."""
    from recap_server.processing import tiering
    harness = master_harness(tmp_path)
    a = harness.account()
    uid = seed(harness, a, chunk_bytes=1 << 20)
    remote, root = FakeRemote(), stores.Store(harness.config).root
    real_put = remote.put

    def put(key, data, *, forget_id, segment_uid, start, end):
        apply(harness, a, forget_id, segment_uid, start, end, remote=remote)
        stores.run_purges(harness.config, remote=remote, now_ms=harness.clock.now_ms())
        real_put(key, data)
    remote.get = lambda key: None  # the read-back fails
    remote.put = lambda key, data: put(key, data, forget_id='fr-seg', segment_uid=uid, start=START - 1,
                                       end=START + 10 ** 9)
    with pytest.raises(tiering.VerifyFailed):
        tiering.move_segment(harness.config.database_path, root, remote, harness.clock, a.account_id, uid, 0)
    assert remote.objects, 'the PUT landed after the forget\'s own purge'
    stores.run_purges(harness.config, remote=remote, now_ms=harness.clock.now_ms())
    assert remote.objects == {}
    remote.put = lambda key, data: put(key, data, forget_id='fr-e', segment_uid='enrollment:e1', start=1, end=2)
    with pytest.raises(tiering.VerifyFailed):
        tiering.move_enrollment(harness.config.database_path, root, remote, harness.clock, a.account_id, 'e1')
    assert remote.objects
    stores.run_purges(harness.config, remote=remote, now_ms=harness.clock.now_ms())
    assert remote.objects == {}
