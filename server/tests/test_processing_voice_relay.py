"""Voice relay (processing/voice_relay.py): use the relay Mac when it returns a valid result.
Otherwise the server runs the voice stage locally."""
import base64
import hashlib
import json

import pytest
from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PrivateKey

from recap_server import db
from recap_server.processing import cloud_asr, diarize, relay, voice_relay
from recap_server.processing.result import DiarizationStamp
from test_processing_relay import MIGRATIONS, TOKEN, Clock, relay_file
from test_processing_worker import T0, FakeBackend, Models, runner
from test_processing_worker import db_path  # noqa: F401  (the fixture)

SHA = 'ba9876543210'
LOCAL = DiarizationStamp('recap-worker', 'pyannote-segmentation-3.0', diarize.EMBEDDING_MODEL,
                         'sherpa-onnx 1.13.8; model sha256:' + SHA)


@pytest.fixture(autouse=True)
def fresh_process():
    relay.reset()
    yield
    relay.reset()


@pytest.fixture
def relay_db(db_path):
    conn = db.connect(db_path)
    for migration in MIGRATIONS:
        conn.executescript(migration.read_text())
    conn.close()
    return db_path


class RelayVoiceModel:
    """The worker's fake voice model with a stamp from the relay runtime."""

    def __init__(self, db_path, version='sherpa-onnx 1.13.9 (mac); model sha256:' + SHA):
        self.inner = Models(db_path).voices()()
        self.stamp = DiarizationStamp(LOCAL.pipeline, LOCAL.segmentation, LOCAL.embedding_model, version)
        self.calls = 0

    def turns(self, samples):
        self.calls += 1
        return self.inner.turns(samples)

    def embeddings(self, samples, spans):
        return self.inner.embeddings(samples, spans)


class VoiceAgent:
    """A voice relay agent stepped by hand."""

    def __init__(self, db_path, clock, model, *, answer='voices'):
        self.name = 'mac-voices'
        self.db_path, self.clock, self.model, self.answer = db_path, clock, model, answer
        self.ready = True
        self.private = X25519PrivateKey.generate()
        self.requests = []

    def agent(self):
        return relay.Agent(self.name, hashlib.sha256((TOKEN + self.name).encode()).hexdigest(),
                           relay.raw_public(self.private), (relay.VOICES,))

    def poll(self):
        with db.transaction(self.db_path) as conn:
            return relay.claim(conn, self.clock.wall(), 'recap-worker-voices', 1, mark_seen=True, agent=self.name,
                               ready=self.ready)

    def step(self):
        if self.answer == 'silent':
            return
        for task in self.poll():
            if self.answer == 'claims_only':
                continue
            data = relay.open_sealed(self.private, base64.b64decode(task['sealed']), b'voices', task['id'].encode())
            self.requests.append(voice_relay.decode_request(data))
            if self.answer == 'fails':
                blob = None
            else:
                reply = voice_relay.answer(self.model, data)
                if self.answer == 'tampered':
                    root = json.loads(reply)
                    root['batches'][0]['batch_start_ms'] -= 20
                    reply = json.dumps(root).encode()
                blob = relay.seal(base64.b64decode(task['reply_key']), reply, b'reply', task['id'].encode())
            with db.transaction(self.db_path) as conn:
                relay.finish(conn, self.clock.wall(), task['id'], blob, self.name)


def remote(db_path, mac, clock):
    def sleep(seconds):
        clock.now += seconds
        mac.step()
    settings = relay.RelaySettings(agents=(mac.agent(),))
    client = relay.RelayClient(db_path, settings, agent=settings.voice_agents[0], clock=clock, wall_ms=clock.wall,
                               sleep=sleep, kind=relay.VOICES)
    return voice_relay.RemoteVoices([client], lambda: LOCAL)


def run_job(db_path, voice_remote=None, **segment):
    backend, models = FakeBackend(db_path), Models(db_path)
    job = backend.add_job(**segment)
    assert runner(db_path, backend, models, voice_remote=voice_remote).run_one() == 'done'
    body = json.loads(backend.sealed[job.job_id][len(b'sealed:'):])
    return body, models


def test_the_relay_mac_does_the_voices_and_the_result_is_the_servers_own(relay_db):
    clock = Clock()
    mac = VoiceAgent(relay_db, clock, RelayVoiceModel(relay_db))
    mac.poll()  # it asked for work just now
    body, models = run_job(relay_db, remote(relay_db, mac, clock))
    alone, _ = run_job(relay_db)
    assert 'load voices' not in models.events, 'the server loaded no voice model'
    assert mac.model.calls == 1
    assert body['batches'] == alone['batches'], 'turns, labels, fingerprints, loudness and mixed are the same'
    assert body['diarization'] == LOCAL.as_json(), "the server's own stamp, whichever machine did the work"
    assert rows(relay_db, 'SELECT count(*) FROM stt_relay_task') == [(0,)]


def test_forgotten_ranges_and_the_segment_clock_reach_the_relay_mac(relay_db):
    clock = Clock()
    mac = VoiceAgent(relay_db, clock, RelayVoiceModel(relay_db))
    mac.poll()
    body, _ = run_job(relay_db, remote(relay_db, mac, clock))
    [(audio, forgotten, start_ms, end_ms)] = mac.requests
    assert audio.startswith(b'RCAPOPUS') and start_ms == body['start_ms'] and end_ms == body['consumed_through_ms']
    assert forgotten == []


@pytest.mark.parametrize('answer', ['silent', 'fails', 'tampered'])
def test_a_relay_mac_that_cannot_answer_leaves_the_voices_to_the_server(relay_db, answer):
    clock = Clock()
    mac = VoiceAgent(relay_db, clock, RelayVoiceModel(relay_db), answer=answer)
    mac.poll()
    body, models = run_job(relay_db, remote(relay_db, mac, clock))
    alone, _ = run_job(relay_db)
    assert 'load voices' in models.events
    assert body['batches'] == alone['batches']
    waited = clock.now - 1000.0
    assert waited <= relay.DOWN_S + 1, 'the worker skips a dead relay within DOWN_S'
    if answer != 'silent':
        assert relay.paused(clock, mac.name), 'a failing voice relay pauses, just like a speech relay'


def test_a_relay_mac_that_has_not_asked_lately_is_skipped_without_waiting(relay_db):
    clock = Clock()
    mac = VoiceAgent(relay_db, clock, RelayVoiceModel(relay_db))
    mac.poll()
    clock.now += relay.SEEN_FRESH_MS / 1000 + 1
    body, models = run_job(relay_db, remote(relay_db, mac, clock))
    assert 'load voices' in models.events and mac.requests == []
    assert rows(relay_db, 'SELECT count(*) FROM stt_relay_task') == [(0,)]


def test_a_relay_mac_without_room_is_skipped_with_no_wait(relay_db):
    clock = Clock()
    mac = VoiceAgent(relay_db, clock, RelayVoiceModel(relay_db))
    mac.ready = False
    mac.poll()
    started = clock.now
    _, models = run_job(relay_db, remote(relay_db, mac, clock))
    assert 'load voices' in models.events and clock.now == started


def test_another_fingerprint_model_is_never_taken(relay_db):
    clock = Clock()
    mac = VoiceAgent(relay_db, clock, RelayVoiceModel(relay_db, version='sherpa-onnx 1.13.8; model sha256:000000000000'))
    mac.poll()
    _, models = run_job(relay_db, remote(relay_db, mac, clock))
    assert 'load voices' in models.events, 'fingerprints from other weights would not match his voice profiles'


def test_a_relay_mac_working_on_a_long_segment_is_not_taken_for_dead(relay_db):
    clock = Clock()
    mac = VoiceAgent(relay_db, clock, RelayVoiceModel(relay_db), answer='claims_only')
    mac.poll()
    client = remote(relay_db, mac, clock).clients[0]
    beats = []

    def sleep(seconds):  # claimed, then a heartbeat peek every 30 s, then the answer after 5 min
        clock.now += seconds
        mac.step()
        if clock.now - 1000.0 >= 300:
            mac.answer = 'voices'
            with db.transaction(relay_db) as conn:
                conn.execute('UPDATE stt_relay_task SET claimed_at = NULL')
            mac.step()
        elif int(clock.now) % 30 == 0 and int(clock.now) not in beats:
            beats.append(int(clock.now))
            with db.transaction(relay_db) as conn:
                relay.claim(conn, clock.wall(), 'recap-worker-voices', 0, mark_seen=True, agent=mac.name)
    client.sleep = sleep
    _, models = run_job(relay_db, voice_relay.RemoteVoices([client], lambda: LOCAL))
    assert 'load voices' not in models.events and clock.now - 1000.0 >= 300


def test_no_cloud_ai_stretches_never_leave_the_server(relay_db):
    clock = Clock()
    mac = VoiceAgent(relay_db, clock, RelayVoiceModel(relay_db))
    mac.poll()
    _, models = run_job(relay_db, remote(relay_db, mac, clock), private=[[T0, T0 + 1000]])
    assert 'load voices' in models.events and mac.requests == []


def test_a_turn_over_a_forgotten_frame_is_never_taken():
    from types import SimpleNamespace

    from recap_server.processing.opuslog import Range
    from recap_server.processing.result import Batch, Turn
    walls = [T0 + 20 * i for i in range(150)]
    decoded = SimpleNamespace(walls=walls)
    turn = Turn(start_ms=T0, end_ms=T0 + 2000, label='S1', embedding=None, loudness_db=-30.0)
    reply = voice_relay.encode_reply(LOCAL, [Batch(T0, T0 + 3000, [turn])])
    assert voice_relay.parse_reply(reply, local=LOCAL, decoded=decoded, forgotten=[Range(T0 + 2000, T0 + 2500)])
    with pytest.raises(ValueError, match='forgotten'):
        voice_relay.parse_reply(reply, local=LOCAL, decoded=decoded, forgotten=[Range(T0 + 1000, T0 + 1100)])
    off_grid = reply.replace(b'[%d,' % T0, b'[%d,' % (T0 + 1981))
    with pytest.raises(ValueError, match='forgotten'):  # starts inside the forgotten frame at T0 + 1980
        voice_relay.parse_reply(off_grid, local=LOCAL, decoded=decoded, forgotten=[Range(T0 + 1980, T0 + 2000)])
    sneaky = reply.replace(b'"S1"', b'"S1\\n"')
    with pytest.raises(ValueError, match='label'):
        voice_relay.parse_reply(sneaky, local=LOCAL, decoded=decoded)


def test_a_voices_only_relay_file_leaves_speech_exactly_as_it_was(tmp_path, monkeypatch):
    from recap_server.processing import worker
    path = tmp_path / 'stt-relay.json'
    path.write_text(json.dumps({'agents': [
        {'name': 'mac-voices', 'token_sha256': 'b' * 64, 'public_key': base64.b64encode(b'\x02' * 32).decode(),
         'kinds': ['voices']}]}))
    key = tmp_path / 'openrouter.key'
    key.write_text('sk-or-test\n')
    settings = worker.Settings.from_env({'RECAP_DATA_DIR': str(tmp_path), worker.MODELS_ENV: str(tmp_path),
                                         cloud_asr.SWITCH_ENV: cloud_asr.OPENROUTER, cloud_asr.KEY_FILE_ENV: str(key),
                                         relay.SWITCH_ENV: 'on', relay.FILE_ENV: str(path)})
    monkeypatch.setattr(cloud_asr, 'CloudSpeech', lambda local, s, **kw: kw['relay'])
    monkeypatch.setattr(cloud_asr, 'LazyLocal', lambda load, stamps: None)
    assert settings.speech_loader()() is None, 'no relay chain in front of Grok'


def test_the_answer_wait_leaves_the_server_time_within_the_jobs_wall_limit():
    from recap_server.processing import worker
    assert relay.voice_result_wait(3 * 3600) == relay.VOICE_RESULT_MAX_S
    assert relay.VOICE_CLAIM_WAIT_S + relay.VOICE_RESULT_MAX_S < worker.JOB_WALL_MS / 1000 / 2


def test_a_segment_too_big_to_send_is_done_on_the_server(relay_db, monkeypatch):
    monkeypatch.setattr(voice_relay, 'MAX_AUDIO', 10)
    clock = Clock()
    mac = VoiceAgent(relay_db, clock, RelayVoiceModel(relay_db))
    mac.poll()
    _, models = run_job(relay_db, remote(relay_db, mac, clock))
    assert 'load voices' in models.events and mac.requests == []


def test_the_relay_file_lists_the_voices_agent_apart_from_the_speech_macs(tmp_path):
    def entry(name, token, key, **more):
        return {'name': name, 'token_sha256': hashlib.sha256(token.encode()).hexdigest(),
                'public_key': base64.b64encode(key).decode(), **more}
    path = tmp_path / 'stt-relay.json'
    path.write_text(json.dumps({'agents': [entry('mac-a', 'a', b'\x01' * 32),
                                           entry('mac-voices', 'b', b'\x02' * 32, kinds=['voices'])]}))
    settings = relay.RelaySettings.from_file(path)
    assert [a.name for a in settings.speech_agents] == ['mac-a']
    assert [a.name for a in settings.voice_agents] == ['mac-voices']
    assert settings.token_sha256 == settings.agents[0].token_sha256
    for bad in ([], ['sing'], 'voices', ['voices', 'voices'], ['stt', 'voices']):
        path.write_text(json.dumps({'agents': [entry('mac-a', 'a', b'\x01' * 32, kinds=bad)]}))
        with pytest.raises(ValueError):
            relay.RelaySettings.from_file(path)


def test_the_worker_builds_speech_clients_only_for_speech_macs_and_voices_only_for_the_relay_mac(tmp_path, monkeypatch):
    from recap_server.processing import worker
    path = tmp_path / 'stt-relay.json'
    path.write_text(json.dumps({'agents': [
        {'name': 'mac-a', 'token_sha256': 'a' * 64, 'public_key': base64.b64encode(b'\x01' * 32).decode()},
        {'name': 'mac-voices', 'token_sha256': 'b' * 64, 'public_key': base64.b64encode(b'\x02' * 32).decode(),
         'kinds': ['voices']}]}))
    key = tmp_path / 'openrouter.key'
    key.write_text('sk-or-test\n')
    settings = worker.Settings.from_env({'RECAP_DATA_DIR': str(tmp_path), worker.MODELS_ENV: str(tmp_path),
                                         cloud_asr.SWITCH_ENV: cloud_asr.OPENROUTER, cloud_asr.KEY_FILE_ENV: str(key),
                                         relay.SWITCH_ENV: 'on', relay.FILE_ENV: str(path)})
    voices = settings.voice_remote()
    assert [c.name for c in voices.clients] == ['mac-voices'] and voices.clients[0].kind == relay.VOICES
    monkeypatch.setattr(cloud_asr, 'CloudSpeech', lambda local, s, **kw: kw['relay'])
    monkeypatch.setattr(cloud_asr, 'LazyLocal', lambda load, stamps: None)
    assert [c.name for c in settings.speech_loader()()] == ['mac-a']
    path.write_text(json.dumps({'agents': [
        {'name': 'mac-a', 'token_sha256': 'a' * 64, 'public_key': base64.b64encode(b'\x01' * 32).decode()}]}))
    assert worker.Settings.from_env({'RECAP_DATA_DIR': str(tmp_path), worker.MODELS_ENV: str(tmp_path),
                                     cloud_asr.SWITCH_ENV: cloud_asr.OPENROUTER, cloud_asr.KEY_FILE_ENV: str(key),
                                     relay.SWITCH_ENV: 'on', relay.FILE_ENV: str(path)}).voice_remote() is None


def test_the_voices_agent_posts_a_full_segments_answer_over_http_but_a_speech_mac_cannot(harness, monkeypatch,
                                                                                          tmp_path):
    voice_key = X25519PrivateKey.generate()
    path = relay_file(tmp_path, b'\x01' * 32)
    speech_config = json.loads(path.read_text())
    path.write_text(json.dumps({'agents': [
        {'name': 'mac-a', **speech_config},
        {'name': 'mac-voices', 'token_sha256': hashlib.sha256(b'voice-relay-token').hexdigest(),
         'public_key': base64.b64encode(relay.raw_public(voice_key)).decode(), 'kinds': ['voices']}]}))
    monkeypatch.setenv('RECAP_STT_RELAY_FILE', str(path))
    reply_key = X25519PrivateKey.generate()
    with db.transaction(harness.config.database_path) as conn:
        conn.execute('INSERT INTO stt_relay_task(task_id, created_at, seconds, sealed, reply_key, agent) '
                     'VALUES (?,?,?,?,?,?)', ('d' * 32, harness.clock.now_ms(), 600.0,
                                              relay.seal(relay.raw_public(voice_key), b'{}\nRCAPOPUS', b'voices',
                                                         b'd' * 32),
                                              relay.raw_public(reply_key), 'mac-voices'))
    big = base64.b64encode(b'v' * (2 * relay.RESULT_BODY)).decode()  # a long segment's fingerprints
    with harness.client() as client:
        speech_try = client.post('/v1/stt-relay/claim', json={'model': 'm', 'wait': 0},
                             headers={'Authorization': 'Bearer ' + TOKEN})
        assert speech_try.json() == {'tasks': []}, 'a speech Mac never sees a voices request'
        r = client.post('/v1/stt-relay/claim', json={'model': 'recap-worker-voices', 'wait': 0},
                        headers={'Authorization': 'Bearer voice-relay-token'})
        [task] = r.json()['tasks']
        assert relay.open_sealed(voice_key, base64.b64decode(task['sealed']), b'voices', b'd' * 32) == b'{}\nRCAPOPUS'
        refused = client.post('/v1/stt-relay/result', json={'id': task['id'], 'sealed': big},
                              headers={'Authorization': 'Bearer ' + TOKEN})
        assert refused.status_code == 413, "a speech Mac keeps the speech reply's cap"
        done = client.post('/v1/stt-relay/result', json={'id': task['id'], 'sealed': big},
                           headers={'Authorization': 'Bearer voice-relay-token'})
        assert done.status_code == 204


def test_a_job_whose_words_came_back_timed_never_loads_parakeet_after_the_first():
    loads = []

    class Local:
        stamp = 'parakeet stamp'

        def transcribe(self, samples):
            raise AssertionError('not needed')

        def release(self):
            pass

    def load_local():
        loads.append(1)
        return Local()
    make = cloud_asr.loader(load_local, cloud_asr.Settings())
    for job in range(3):
        speech = make()
        assert (speech.local.model is None) == (job > 0), 'the first job loads it up front, later ones only on need'
        assert speech.local.stamp == 'parakeet stamp'
        speech.release()
    assert loads == [1], 'loaded once, up front, and never again for a job that does not need it'


def test_parakeet_that_will_not_load_when_needed_is_a_worker_failure(db_path):
    from recap_server.processing import worker

    def load_local():
        raise RuntimeError('cannot load')
    backend, models = FakeBackend(db_path), Models(db_path)
    r = runner(db_path, backend, models)
    first = cloud_asr.loader(load_local, cloud_asr.Settings())
    with pytest.raises(worker.WorkerFailure, match='model load: RuntimeError'):
        r._stage('speech', first, lambda m: m.transcribe(None))  # the first job: before any paid call
    later = cloud_asr.LazyLocal(load_local, ['stamp from an earlier load'])
    with pytest.raises(worker.WorkerFailure, match='model load: RuntimeError'):
        r._stage('speech', lambda: later, lambda m: m.transcribe(None))  # later: when a span first needs it


def rows(db_path, sql):
    conn = db.connect(db_path)
    try:
        return conn.execute(sql).fetchall()
    finally:
        conn.close()


def test_voice_relay_works_with_cloud_transcripts_off_and_answers(relay_db, tmp_path, monkeypatch):
    from recap_server.processing import worker
    monkeypatch.setattr(worker.diarize, 'package_stamp', lambda models: LOCAL)
    clock = Clock()
    mac = VoiceAgent(relay_db, clock, RelayVoiceModel(relay_db))
    mac.poll()
    path = tmp_path / 'stt-relay.json'
    path.write_text(json.dumps({'agents': [
        {'name': 'mac-voices', 'token_sha256': hashlib.sha256(b'voice-token').hexdigest(),
         'public_key': base64.b64encode(relay.raw_public(mac.private)).decode(), 'kinds': ['voices']}]}))
    settings = worker.Settings.from_env({'RECAP_DATA_DIR': str(relay_db.parent), worker.MODELS_ENV: str(tmp_path),
                                         relay.SWITCH_ENV: 'on', relay.FILE_ENV: str(path)})
    assert settings.cloud is None and settings.relay is not None
    voices = settings.voice_remote()
    assert voices is not None and [c.name for c in voices.clients] == ['mac-voices']
    client = voices.clients[0]

    def sleep(seconds):
        clock.now += seconds
        mac.step()
    client.clock = clock
    client.wall_ms = clock.wall
    client.sleep = sleep
    body, models = run_job(relay_db, voices)
    assert 'load voices' not in models.events and mac.model.calls == 1
    assert body['diarization'] == LOCAL.as_json()
    assert rows(relay_db, 'SELECT count(*) FROM stt_relay_task') == [(0,)]
