"""STT relay (processing/relay.py): Macs in priority order, then Grok, then local Parakeet.
The worker skips an unavailable relay and no span is left without words."""
import base64
import hashlib
import json
from pathlib import Path

import pytest
from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PrivateKey

from recap_server import db
from recap_server.processing import cloud_asr, relay, worker
from test_processing_cloud_asr import KEY, Post, Ticker, run, verbose
from test_processing_worker import Models
from test_processing_worker import db_path  # noqa: F401  (the fixture)

MIGRATIONS = [Path(relay.__file__).resolve().parents[1] / 'migrations' / name
              for name in ('035_stt_relay.sql', '036_stt_relay_agents.sql', '061_stt_relay_hosted_ownership.sql')]
TOKEN = 'mac-a-token-' + 'a' * 40
RELAY_MODEL = 'mlx-community/cohere-transcribe-2.0-8bit'
RELAY_TEXT = 'We should go to dinner, Mark.'


@pytest.fixture(autouse=True)
def fresh_process():
    cloud_asr.reset()
    relay.reset()
    yield
    cloud_asr.reset()
    relay.reset()


@pytest.fixture
def relay_db(db_path):
    conn = db.connect(db_path)
    for migration in MIGRATIONS:
        conn.executescript(migration.read_text())
    conn.close()
    return db_path


class MacAgent:
    """A test relay agent: each `step` claims waiting work and answers according to `answer`."""

    def __init__(self, db_path, clock, *, answer='text', words=None, name='mac-a'):
        self.name = name
        self.ready = True
        self.db_path = db_path
        self.clock = clock
        self.private = X25519PrivateKey.generate()
        self.public = relay.raw_public(self.private)
        self.answer = answer
        self.words = words
        self.heard = []  # the WAV bytes each claimed span opened to

    def settings(self):
        return relay.RelaySettings(agents=(self.agent(),))

    def agent(self):
        return relay.Agent(self.name, hashlib.sha256((TOKEN + self.name).encode()).hexdigest(), self.public)

    def poll(self, *, limit=relay.MAX_CLAIM):
        with db.transaction(self.db_path) as conn:
            return relay.claim(conn, self.clock.wall(), RELAY_MODEL, limit, mark_seen=True, agent=self.name,
                               ready=self.ready)

    def step(self):
        if self.answer == 'silent':
            return
        tasks = [] if self.answer == 'never_claims' else self.poll()
        for task in tasks:
            if self.answer == 'claims_only':
                continue
            audio = relay.open_sealed(self.private, base64.b64decode(task['sealed']), b'audio', task['id'].encode())
            self.heard.append(audio)
            with db.transaction(self.db_path) as conn:
                if self.answer == 'fails':
                    relay.finish(conn, self.clock.wall(), task['id'], None, self.name)
                    continue
                reply = {'text': RELAY_TEXT, 'model': RELAY_MODEL, 'words': self.words}
                if self.answer == 'garbage':
                    blob = b'x' * 80
                else:
                    blob = relay.seal(base64.b64decode(task['reply_key']), json.dumps(reply).encode(), b'reply',
                                      task['id'].encode())
                relay.finish(conn, self.clock.wall(), task['id'], blob, self.name)


class Clock(Ticker):
    def wall(self):
        return int(self.now * 1000)


def chain(db_path, mac_a, clock, post=None):
    """The worker's speech loader with the relay in front of a fake OpenRouter."""
    def sleep(seconds):
        clock.now += seconds
        mac_a.step()

    def load():
        client = cloud_asr.OpenRouter(KEY, cloud_asr.DEFAULT_MODEL, post=post or Post(verbose()))
        relay_client = relay.RelayClient(db_path, mac_a.settings(), clock=clock, wall_ms=clock.wall, sleep=sleep)
        return cloud_asr.CloudSpeech(Models(db_path).speech()(), cloud_asr.Settings(), client=client,
                                     prepare=lambda s: cloud_asr.wav(s.tobytes()), clock=clock, relay=relay_client)
    return load


def chain_of(db_path, macs, clock, post=None):
    """The worker's speech loader with several Macs in order in front of a fake OpenRouter."""
    def sleep(seconds):
        clock.now += seconds
        for mac in macs:
            mac.step()

    def load():
        client = cloud_asr.OpenRouter(KEY, cloud_asr.DEFAULT_MODEL, post=post or Post(verbose()))
        settings = relay.RelaySettings(agents=tuple(mac.agent() for mac in macs))
        clients = [relay.RelayClient(db_path, settings, agent=agent, clock=clock, wall_ms=clock.wall, sleep=sleep)
                   for agent in settings.agents]
        return cloud_asr.CloudSpeech(Models(db_path).speech()(), cloud_asr.Settings(), client=client,
                                     prepare=lambda s: cloud_asr.wav(s.tobytes()), clock=clock, relay=clients)
    return load


def rows(db_path, sql):
    conn = db.connect(db_path)
    try:
        return conn.execute(sql).fetchall()
    finally:
        conn.close()


def text_of(body):
    return ' '.join(w['text'] if isinstance(w, dict) else w for w in body.get('words', [])) or json.dumps(body)


# --- sealing --------------------------------------------------------------------------------------------------------


def test_a_sealed_box_opens_only_for_its_key_purpose_and_task():
    key = X25519PrivateKey.generate()
    box = relay.seal(relay.raw_public(key), b'audio bytes', b'audio', b'task-1')
    assert relay.open_sealed(key, box, b'audio', b'task-1') == b'audio bytes'
    for private, purpose, aad in ((X25519PrivateKey.generate(), b'audio', b'task-1'), (key, b'reply', b'task-1'),
                                  (key, b'audio', b'task-2')):
        with pytest.raises(ValueError):
            relay.open_sealed(private, box, purpose, aad)


def test_settings_come_from_one_file_and_are_off_by_default(tmp_path):
    assert relay.RelaySettings.from_env({}) is None
    assert relay.RelaySettings.from_env({'RECAP_STT_RELAY': 'off'}) is None
    path = tmp_path / 'stt-relay.json'
    public = relay.raw_public(X25519PrivateKey.generate())
    path.write_text(json.dumps({'token_sha256': hashlib.sha256(TOKEN.encode()).hexdigest(),
                                'public_key': base64.b64encode(public).decode()}))
    settings = relay.RelaySettings.from_env({'RECAP_STT_RELAY': 'on', 'RECAP_STT_RELAY_FILE': str(path)})
    assert settings.public_key == public and settings.token_ok(TOKEN) and not settings.token_ok(TOKEN + 'x')
    path.write_text('{"token_sha256": "nope", "public_key": ""}')
    with pytest.raises(ValueError):
        relay.RelaySettings.from_env({'RECAP_STT_RELAY': 'on', 'RECAP_STT_RELAY_FILE': str(path)})


def test_the_worker_allows_the_relay_without_cloud_transcripts(tmp_path):
    path = tmp_path / 'stt-relay.json'
    path.write_text(json.dumps({'token_sha256': 'b' * 64,
                                'public_key': base64.b64encode(b'\x01' * 32).decode()}))
    base = {'RECAP_DATA_DIR': str(tmp_path), 'RECAP_WORKER_MODELS': '/models', 'RECAP_STT_RELAY': 'on',
            'RECAP_STT_RELAY_FILE': str(path)}
    relay_only = worker.Settings.from_env(base)
    assert relay_only.relay is not None and relay_only.cloud is None
    settings = worker.Settings.from_env({**base, 'RECAP_WORKER_CLOUD_ASR': 'openrouter'})
    assert settings.relay is not None and settings.cloud is not None


# --- the first relay answers ---------------------------------------------------------------------------------------


def test_the_first_relay_answers_and_grok_is_never_asked(relay_db):
    clock = Clock()
    mac_a = MacAgent(relay_db, clock, words=[[0.2, 0.4, 'We'], [0.4, 0.7, 'should'], [0.7, 0.8, 'go'], [0.8, 0.9, 'to'],
                                     [0.9, 1.1, 'dinner,'], [1.1, 1.3, 'Mark.']])
    mac_a.poll()  # the relay has asked for work recently
    post = Post(verbose())
    body = run(relay_db, chain(relay_db, mac_a, clock, post))
    assert post.requests == [], 'Grok is the backup only'
    assert len(mac_a.heard) == 1 and mac_a.heard[0][:4] == b'RIFF', 'the relay opened the span as WAV'
    assert 'dinner' in json.dumps(body)
    assert body['stt']['model'] == RELAY_MODEL and body['stt']['quantization'] == 'mlx'
    assert body['stt']['rank'] == 20
    assert body['stt']['version'].startswith('stt relay v1 (his Macs);'), 'serialized stamp stays compatible with the phone'
    assert rows(relay_db, 'SELECT count(*) FROM stt_relay_task') == [(0,)], 'the sealed span is gone'


def test_the_database_holds_only_ciphertext(relay_db):
    clock = Clock()
    mac_a = MacAgent(relay_db, clock, answer='claims_only')
    mac_a.poll()
    seen = []
    original = mac_a.step

    def peek():
        seen.extend(rows(relay_db, 'SELECT sealed, reply_key, result FROM stt_relay_task'))
        original()
    mac_a.step = peek
    run(relay_db, chain(relay_db, mac_a, clock))
    assert seen
    for sealed, reply_key, result in seen:
        assert b'RIFF' not in sealed and b'WAVE' not in sealed and len(reply_key) == 32 and result is None


# --- fallback -------------------------------------------------------------------------------------------------------


def test_a_relay_that_has_not_asked_lately_is_skipped_without_waiting(relay_db):
    clock = Clock()
    mac_a = MacAgent(relay_db, clock)
    mac_a.poll()
    clock.now += relay.SEEN_FRESH_MS / 1000 + 1  # the relay went quiet
    mac_a.answer = 'silent'
    post = Post(verbose())
    started = clock.now
    body = run(relay_db, chain(relay_db, mac_a, clock, post))
    assert len(post.requests) == 1 and clock.now == started, 'straight to Grok, no wait'
    assert body['stt']['model'] == 'x-ai/grok-stt-2.0'
    assert rows(relay_db, 'SELECT count(*) FROM stt_relay_task') == [(0,)]


@pytest.mark.parametrize('answer, kind', [('claims_only', 'no_answer'),
                                          ('fails', 'm1_failed'), ('garbage', 'bad_reply')])
def test_a_relay_that_cannot_answer_hands_the_span_to_grok_and_pauses(relay_db, answer, kind, caplog):
    clock = Clock()
    mac_a = MacAgent(relay_db, clock, answer=answer)
    mac_a.poll()
    post = Post(verbose())
    body = run(relay_db, chain(relay_db, mac_a, clock, post))
    assert len(post.requests) == 1, 'the span went to Grok'
    assert body['stt']['model'] == 'x-ai/grok-stt-2.0'
    assert relay.paused(clock, mac_a.name), 'the relay rests so the next spans go straight to Grok'
    assert kind in caplog.text
    assert rows(relay_db, 'SELECT count(*) FROM stt_relay_task') == [(0,)]
    assert TOKEN not in caplog.text and RELAY_TEXT not in caplog.text


def test_relay_and_grok_failures_keep_parakeets_words_without_pausing_the_relay(relay_db):
    clock = Clock()
    mac_a = MacAgent(relay_db, clock, answer='silent')
    post = Post((402, {'error': 'credit'}))
    parakeet = run(relay_db, Models(relay_db).speech())
    body = run(relay_db, chain(relay_db, mac_a, clock, post))
    assert len(post.requests) == 1
    assert body['stt'] == parakeet['stt'], "Parakeet's words and stamp"
    assert clock.now >= cloud_asr._paused_until[0], 'a Grok refusal never pauses the relay'
    mac_a.answer = 'text'
    mac_a.poll()
    again = run(relay_db, chain(relay_db, mac_a, clock, post))
    assert again['stt']['model'] == RELAY_MODEL, 'the relay answers while Grok is out of credit'


# --- the second relay ----------------------------------------------------------------------------------------------


def test_the_second_relay_answers_when_the_first_is_down_and_grok_is_never_asked(relay_db):
    clock = Clock()
    mac_a, mac_b = MacAgent(relay_db, clock, answer='silent'), MacAgent(relay_db, clock, name='mac-b')
    mac_b.poll()
    post = Post(verbose())
    body = run(relay_db, chain_of(relay_db, [mac_a, mac_b], clock, post))
    assert post.requests == [] and mac_a.heard == [] and len(mac_b.heard) == 1
    assert body['stt']['model'] == RELAY_MODEL
    assert rows(relay_db, 'SELECT count(*) FROM stt_relay_task') == [(0,)]


def test_the_first_relay_answers_when_both_are_up(relay_db):
    clock = Clock()
    mac_a, mac_b = MacAgent(relay_db, clock), MacAgent(relay_db, clock, name='mac-b')
    mac_a.poll()
    mac_b.poll()
    run(relay_db, chain_of(relay_db, [mac_a, mac_b], clock))
    assert len(mac_a.heard) == 1 and mac_b.heard == []


def test_a_quiet_first_relay_hands_the_span_to_the_second_and_is_skipped_until_it_polls_again(relay_db):
    clock = Clock()
    mac_a, mac_b = MacAgent(relay_db, clock, answer='never_claims'), MacAgent(relay_db, clock, name='mac-b')
    mac_a.poll()
    mac_b.poll()
    post = Post(verbose())
    body = run(relay_db, chain_of(relay_db, [mac_a, mac_b], clock, post))
    assert post.requests == [] and len(mac_b.heard) == 1 and body['stt']['model'] == RELAY_MODEL
    assert not relay.paused(clock, 'mac-b')
    quiet = relay.RelayClient(relay_db, relay.RelaySettings(agents=(mac_a.agent(),)), clock=clock, wall_ms=clock.wall)
    assert not quiet.available(), 'a Mac that stopped polling is skipped until it polls again'


def test_a_second_relay_without_room_is_skipped_with_no_wait(relay_db):
    clock = Clock()
    mac_a, mac_b = MacAgent(relay_db, clock, answer='silent'), MacAgent(relay_db, clock, name='mac-b')
    mac_b.ready = False
    mac_b.poll()  # it asked, and said it cannot take work now
    post = Post(verbose())
    started = clock.now
    body = run(relay_db, chain_of(relay_db, [mac_a, mac_b], clock, post))
    assert len(post.requests) == 1 and clock.now == started and mac_b.heard == []
    assert body['stt']['model'] == 'x-ai/grok-stt-2.0'
    assert not relay.paused(clock, 'mac-b'), 'declining is not a failure: it is asked again once it has room'


def test_a_second_relay_that_declines_while_a_span_waits_moves_it_on_at_once(relay_db, caplog):
    clock = Clock()
    caplog.set_level('INFO', logger=relay.LOG.name)
    mac_b = MacAgent(relay_db, clock, name='mac-b', answer='never_claims')
    mac_b.poll()
    original = mac_b.step

    def decline():  # spans arrive, then memory runs short: the poller says it is not ready
        mac_b.ready = False
        mac_b.poll()
        original()
    mac_b.step = decline
    post = Post(verbose())
    started = clock.now
    body = run(relay_db, chain_of(relay_db, [mac_b], clock, post))
    assert len(post.requests) == 1 and body['stt']['model'] == 'x-ai/grok-stt-2.0'
    assert clock.now - started <= 2 * relay.POLL_S, 'no 30 s wait for a claim that will not come'
    assert 'mac-b declined' in caplog.text and not relay.paused(clock, 'mac-b')
    assert rows(relay_db, 'SELECT count(*) FROM stt_relay_task') == [(0,)]


def test_a_mac_claims_and_answers_only_spans_sealed_to_it(relay_db):
    with db.transaction(relay_db) as conn:
        conn.execute("INSERT INTO stt_relay_task(task_id, created_at, seconds, sealed, reply_key, agent) "
                     "VALUES (?, 0, 1.0, ?, ?, 'mac-b')", ('f' * 32, b's' * 80, b'k' * 32))
        assert relay.claim(conn, 1, RELAY_MODEL, 4, mark_seen=True, agent='mac-a') == []
        assert relay.claim(conn, 1, RELAY_MODEL, 4, mark_seen=True, agent='mac-b', ready=False) == []
        assert [t['id'] for t in relay.claim(conn, 1, RELAY_MODEL, 4, mark_seen=True, agent='mac-b')] == ['f' * 32]
        assert not relay.finish(conn, 2, 'f' * 32, b'r' * 80, 'mac-a'), "the first relay cannot answer the second relay's span"
        assert relay.finish(conn, 2, 'f' * 32, b'r' * 80, 'mac-b')


def test_the_relay_file_lists_each_mac_with_its_own_token_and_key(tmp_path):
    def entry(name, token, key):
        return {'name': name, 'token_sha256': hashlib.sha256(token.encode()).hexdigest(),
                'public_key': base64.b64encode(key).decode()}
    path = tmp_path / 'stt-relay.json'
    path.write_text(json.dumps({'agents': [entry('mac-a', 't1', b'\x01' * 32), entry('mac-b', 't5', b'\x05' * 32)]}))
    settings = relay.RelaySettings.from_file(path)
    assert [a.name for a in settings.agents] == ['mac-a', 'mac-b']
    assert settings.agent_for('t5').name == 'mac-b' and settings.agent_for('t1').name == 'mac-a'
    assert settings.agent_for('nope') is None and settings.public_key == b'\x01' * 32
    for bad in ([entry('mac-a', 't1', b'\x01' * 32), entry('mac-b', 't1', b'\x05' * 32)],   # shared token
                [entry('mac-a', 't1', b'\x01' * 32), entry('mac-a', 't5', b'\x05' * 32)],   # same name
                [entry('mac-a', 't1', b'\x01' * 32), entry('mac-b', 't5', b'\x01' * 32)],   # shared key
                [entry('Mac-B!', 't5', b'\x05' * 32)], []):
        path.write_text(json.dumps({'agents': bad}))
        with pytest.raises(ValueError):
            relay.RelaySettings.from_file(path)


# --- the API --------------------------------------------------------------------------------------------------------


def relay_file(tmp_path, public):
    path = tmp_path / 'stt-relay.json'
    path.write_text(json.dumps({'token_sha256': hashlib.sha256(TOKEN.encode()).hexdigest(),
                                'public_key': base64.b64encode(public).decode()}))
    return path


def test_the_routes_are_absent_without_the_relay_file(harness, monkeypatch, tmp_path):
    monkeypatch.setenv('RECAP_STT_RELAY_FILE', str(tmp_path / 'missing.json'))
    with harness.client() as client:
        r = client.post('/v1/stt-relay/claim', json={'model': RELAY_MODEL, 'wait': 0},
                        headers={'Authorization': 'Bearer ' + TOKEN})
        assert r.status_code == 404


def test_the_legacy_single_relay_claims_and_answers_over_http_with_its_token(harness, monkeypatch, tmp_path):
    mac_a_key = X25519PrivateKey.generate()
    monkeypatch.setenv('RECAP_STT_RELAY_FILE', str(relay_file(tmp_path, relay.raw_public(mac_a_key))))
    path = harness.config.database_path
    reply_key = X25519PrivateKey.generate()
    with db.transaction(path) as conn:
        conn.execute('INSERT INTO stt_relay_task(task_id, created_at, seconds, sealed, reply_key) VALUES (?,?,?,?,?)',
                     ('c' * 32, harness.clock.now_ms(), 2.0,
                      relay.seal(relay.raw_public(mac_a_key), b'RIFFwav', b'audio', b'c' * 32),
                      relay.raw_public(reply_key)))
    with harness.client() as client:
        bad = client.post('/v1/stt-relay/claim', json={'model': RELAY_MODEL, 'wait': 0},
                          headers={'Authorization': 'Bearer wrong'})
        assert bad.status_code == 401
        r = client.post('/v1/stt-relay/claim', json={'model': RELAY_MODEL, 'max': 4, 'wait': 0},
                        headers={'Authorization': 'Bearer ' + TOKEN})
        assert r.status_code == 200
        [task] = r.json()['tasks']
        assert relay.open_sealed(mac_a_key, base64.b64decode(task['sealed']), b'audio', task['id'].encode()) == b'RIFFwav'
        assert harness.rows('SELECT name, model, ready FROM stt_relay_agent') == [(relay.FIRST, RELAY_MODEL, 1)]
        again = client.post('/v1/stt-relay/claim', json={'model': RELAY_MODEL, 'wait': 0},
                            headers={'Authorization': 'Bearer ' + TOKEN})
        assert again.json() == {'tasks': []}, 'a claimed span is never handed out twice'
        # Long-span replies carry word times and can exceed the regular 4 KiB request cap.
        # The result route accepts them up to its own cap.
        words = [[i * 0.25, i * 0.25 + 0.2, f'word{i}'] for i in range(relay.MAX_WORDS)]
        reply = json.dumps({'text': ' '.join(w[2] for w in words), 'model': 'm', 'words': words}).encode()
        sealed = relay.seal(base64.b64decode(task['reply_key']), reply, b'reply', task['id'].encode())
        assert 4 * 1024 < len(base64.b64encode(sealed)) < relay.RESULT_BODY
        too_big = client.post('/v1/stt-relay/result', json={'id': task['id'], 'sealed': 'A' * relay.RESULT_BODY},
                              headers={'Authorization': 'Bearer ' + TOKEN})
        assert too_big.status_code == 413
        done = client.post('/v1/stt-relay/result', json={'id': task['id'], 'sealed': base64.b64encode(sealed).decode()},
                           headers={'Authorization': 'Bearer ' + TOKEN})
        assert done.status_code == 204
        twice = client.post('/v1/stt-relay/result', json={'id': task['id'], 'failed': True},
                            headers={'Authorization': 'Bearer ' + TOKEN})
        assert twice.status_code == 404, 'one answer per span'
    [(result,)] = harness.rows('SELECT result FROM stt_relay_task')
    assert relay.open_sealed(reply_key, result, b'reply', b'c' * 32) == reply


def test_old_rows_are_swept_when_the_relay_asks(harness, monkeypatch, tmp_path):
    monkeypatch.setenv('RECAP_STT_RELAY_FILE', str(relay_file(tmp_path, b'\x02' * 32)))
    with db.transaction(harness.config.database_path) as conn:
        conn.execute('INSERT INTO stt_relay_task(task_id, created_at, seconds, sealed, reply_key) VALUES (?,?,?,?,?)',
                     ('d' * 32, harness.clock.now_ms() - relay.SWEEP_MS - 1, 1.0, b's' * 80, b'k' * 32))
    with harness.client() as client:
        r = client.post('/v1/stt-relay/claim', json={'model': RELAY_MODEL, 'wait': 0},
                        headers={'Authorization': 'Bearer ' + TOKEN})
        assert r.json() == {'tasks': []}
    assert harness.rows('SELECT count(*) FROM stt_relay_task') == [(0,)]


def test_the_second_relay_peeks_and_declines_over_http_with_its_own_token(harness, monkeypatch, tmp_path):
    mac_a_key, mac_b_key = X25519PrivateKey.generate(), X25519PrivateKey.generate()
    path = tmp_path / 'stt-relay.json'
    path.write_text(json.dumps({'agents': [
        {'name': n, 'token_sha256': hashlib.sha256(t.encode()).hexdigest(),
         'public_key': base64.b64encode(relay.raw_public(k)).decode()}
        for n, t, k in (('mac-a', TOKEN, mac_a_key), ('mac-b', 'mac-b-token', mac_b_key))]}))
    monkeypatch.setenv('RECAP_STT_RELAY_FILE', str(path))
    mac_b = {'Authorization': 'Bearer mac-b-token'}
    with db.transaction(harness.config.database_path) as conn:
        conn.execute("INSERT INTO stt_relay_task(task_id, created_at, seconds, sealed, reply_key, agent) "
                     "VALUES (?, ?, 2.0, ?, ?, 'mac-b')", ('a' * 32, harness.clock.now_ms(), b's' * 80, b'k' * 32))
    with harness.client() as client:
        peek = client.post('/v1/stt-relay/claim', json={'model': RELAY_MODEL, 'wait': 0, 'peek': True}, headers=mac_b)
        assert peek.json() == {'tasks': [], 'waiting': 1}, 'a peek counts and claims nothing'
        assert harness.rows('SELECT claimed_at FROM stt_relay_task') == [(None,)]
        no = client.post('/v1/stt-relay/claim', json={'model': RELAY_MODEL, 'wait': 0, 'ready': False}, headers=mac_b)
        assert no.json() == {'tasks': []}
        assert harness.rows("SELECT ready FROM stt_relay_agent WHERE name = 'mac-b'") == [(0,)]
        mac_a = client.post('/v1/stt-relay/claim', json={'model': RELAY_MODEL, 'wait': 0},
                         headers={'Authorization': 'Bearer ' + TOKEN})
        assert mac_a.json() == {'tasks': []}, "the first relay never sees the second relay's spans"
        got = client.post('/v1/stt-relay/claim', json={'model': RELAY_MODEL, 'wait': 0}, headers=mac_b)
        assert [t['id'] for t in got.json()['tasks']] == ['a' * 32]
        assert harness.rows("SELECT ready FROM stt_relay_agent WHERE name = 'mac-b'") == [(1,)]
        wrong = client.post('/v1/stt-relay/result', json={'id': 'a' * 32, 'failed': True},
                            headers={'Authorization': 'Bearer ' + TOKEN})
        assert wrong.status_code == 404
        assert client.post('/v1/stt-relay/claim', json={'model': RELAY_MODEL, 'wait': 0, 'peek': 'yes'},
                           headers=mac_b).status_code == 422


def test_a_pause_never_throws_away_a_span_the_mac_is_already_working_on(relay_db):
    clock = Clock()
    mac_b = MacAgent(relay_db, clock, name='mac-b')
    mac_b.poll()
    held = []

    def step():  # first round: claims, then another of its spans fails (the Mac rests); next round: answers
        if not held:
            held.extend(mac_b.poll())
            relay.pause(clock, agent='mac-b')
            return
        task = held.pop()
        reply = json.dumps({'text': RELAY_TEXT, 'model': RELAY_MODEL}).encode()
        with db.transaction(relay_db) as conn:
            relay.finish(conn, clock.wall(), task['id'], relay.seal(base64.b64decode(task['reply_key']), reply,
                                                                    b'reply', task['id'].encode()), 'mac-b')
    settings = relay.RelaySettings(agents=(mac_b.agent(),))
    client = relay.RelayClient(relay_db, settings, agent=settings.agents[0], clock=clock, wall_ms=clock.wall,
                               sleep=lambda s: (setattr(clock, 'now', clock.now + s), step()))
    text, _, model = client.transcribe(b'RIFF' + b'\0' * 40, 2.0)
    assert text == RELAY_TEXT and model == RELAY_MODEL and relay.paused(clock, 'mac-b')


def test_a_span_handed_back_for_lack_of_room_moves_on_without_resting_the_mac(relay_db):
    clock = Clock()
    mac_b = MacAgent(relay_db, clock, name='mac-b', answer='never_claims')
    mac_b.poll()

    def hand_back():  # claims, finds no room, says not ready, releases
        with db.transaction(relay_db) as conn:
            [task] = relay.claim(conn, clock.wall(), RELAY_MODEL, 4, mark_seen=True, agent='mac-b')
            relay.claim(conn, clock.wall(), RELAY_MODEL, 0, mark_seen=True, agent='mac-b', ready=False)
            assert relay.release(conn, task['id'], 'mac-b') and not relay.release(conn, task['id'], 'mac-a')
    mac_b.step = hand_back
    post = Post(verbose())
    body = run(relay_db, chain_of(relay_db, [mac_b], clock, post))
    assert body['stt']['model'] == 'x-ai/grok-stt-2.0' and not relay.paused(clock, 'mac-b')
