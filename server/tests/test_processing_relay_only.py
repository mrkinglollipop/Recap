"""STT relay without cloud transcripts: Mac relays answer, Parakeet is the only fallback, no provider is asked."""
import base64
import hashlib
import json
import os
import subprocess
from pathlib import Path

import pytest
from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PrivateKey

from recap_server import db
from recap_server.processing import asr, cloud_asr, relay, worker
from test_processing_cloud_asr import Post, run, verbose
from test_processing_relay import (MIGRATIONS, RELAY_MODEL, RELAY_TEXT, MacAgent, Clock, chain, relay_file)
from test_processing_worker import Models
from test_processing_worker import db_path  # noqa: F401  (the fixture)

DEPLOY = Path(__file__).resolve().parents[2] / 'deploy'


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


def rows(db_path, sql):
    conn = db.connect(db_path)
    try:
        return conn.execute(sql).fetchall()
    finally:
        conn.close()


def no_provider(monkeypatch):
    def forbidden(*args, **kwargs):
        raise AssertionError('no paid provider may be asked in relay-only mode')
    monkeypatch.setattr(cloud_asr, 'OpenRouter', forbidden)
    monkeypatch.setattr(cloud_asr, 'read_key', forbidden)


def relay_only_speech(db_path, mac_a, clock):
    def sleep(seconds):
        clock.now += seconds
        mac_a.step()

    def load():
        settings = relay.RelaySettings(agents=(mac_a.agent(),))
        client = relay.RelayClient(db_path, settings, agent=settings.agents[0], clock=clock,
                                   wall_ms=clock.wall, sleep=sleep)
        return cloud_asr.relay_only_loader(Models(db_path).speech(), lambda: [client],
                                           prepare=lambda samples: cloud_asr.wav(samples.tobytes()), clock=clock)()
    return load


def test_relay_only_settings_allow_cloud_off_for_speech_and_voices(tmp_path, monkeypatch):
    path = tmp_path / 'stt-relay.json'
    path.write_text(json.dumps({'agents': [
        {'name': 'mac-a', 'token_sha256': 'a' * 64,
         'public_key': base64.b64encode(b'\x01' * 32).decode()},
        {'name': 'mac-voices', 'token_sha256': 'b' * 64,
         'public_key': base64.b64encode(b'\x02' * 32).decode(), 'kinds': ['voices']}]}))
    base = {'RECAP_DATA_DIR': str(tmp_path), worker.MODELS_ENV: str(tmp_path),
            relay.SWITCH_ENV: 'on', relay.FILE_ENV: str(path)}
    no_provider(monkeypatch)
    monkeypatch.setattr(asr, 'load', lambda models_dir, choice: Models(tmp_path / 'unused.sqlite').speech()())
    settings = worker.Settings.from_env(base)
    assert settings.cloud is None and settings.relay is not None
    speech = settings.speech_loader()()
    assert isinstance(speech, cloud_asr.CloudSpeech) and speech.relay_only
    assert speech._client.secondary is None
    speech.release()
    voices = settings.voice_remote()
    assert voices is not None and [c.name for c in voices.clients] == ['mac-voices']
    # A voices-only relay file still writes speech locally, without a relay wrapper.
    path.write_text(json.dumps({'agents': [
        {'name': 'mac-voices', 'token_sha256': 'b' * 64,
         'public_key': base64.b64encode(b'\x02' * 32).decode(), 'kinds': ['voices']}]}))
    settings = worker.Settings.from_env(base)
    sentinel = object()
    monkeypatch.setattr(asr, 'load', lambda models_dir, choice: sentinel)
    assert settings.speech_loader()() is sentinel
    assert settings.voice_remote() is not None


def test_relay_only_speech_relay_answers_without_any_provider_call(relay_db, monkeypatch):
    no_provider(monkeypatch)
    clock = Clock()
    words = [[0.2, 0.4, 'We'], [0.4, 0.7, 'should'], [0.7, 0.8, 'go'], [0.8, 0.9, 'to'],
             [0.9, 1.1, 'dinner,'], [1.1, 1.3, 'Mark.']]
    mac = MacAgent(relay_db, clock, words=words)
    mac.poll()
    body = run(relay_db, relay_only_speech(relay_db, mac, clock))
    assert len(mac.heard) == 1 and mac.heard[0][:4] == b'RIFF'
    assert 'dinner' in json.dumps(body)
    assert body['stt']['model'] == RELAY_MODEL and body['stt']['quantization'] == 'mlx'
    assert body['stt']['version'].startswith('stt relay v1 (his Macs);')
    assert rows(relay_db, 'SELECT count(*) FROM stt_relay_task') == [(0,)]


def test_relay_only_when_the_mini_is_away_parakeet_does_it_with_no_wait(relay_db, monkeypatch):
    no_provider(monkeypatch)
    clock = Clock()
    mac = MacAgent(relay_db, clock, answer='silent')
    mac.poll()
    clock.now += relay.SEEN_FRESH_MS / 1000 + 1
    parakeet = run(relay_db, Models(relay_db).speech())
    started = clock.now
    body = run(relay_db, relay_only_speech(relay_db, mac, clock))
    assert mac.heard == []
    assert clock.now == started
    assert body['stt'] == parakeet['stt']
    assert body['pieces'] == parakeet['pieces'] and body['batches'] == parakeet['batches']


@pytest.mark.parametrize('answer, kind', [('claims_only', 'no_answer'), ('fails', 'm1_failed'),
                                          ('garbage', 'bad_reply')])
def test_relay_only_relay_failing_midway_falls_back_to_parakeet_and_pauses_relay(relay_db, answer, kind, monkeypatch, caplog):
    no_provider(monkeypatch)
    clock = Clock()
    mac = MacAgent(relay_db, clock, answer=answer)
    mac.poll()
    parakeet = run(relay_db, Models(relay_db).speech())
    caplog.set_level('INFO', logger=relay.LOG.name)
    body = run(relay_db, relay_only_speech(relay_db, mac, clock))
    assert body['stt'] == parakeet['stt']
    assert kind in caplog.text and relay.paused(clock, mac.name)
    assert rows(relay_db, 'SELECT count(*) FROM stt_relay_task') == [(0,)]


def test_relay_only_one_span_answered_then_failure_keeps_local_words_for_rest(monkeypatch):
    no_provider(monkeypatch)
    from array import array
    from recap_server.processing import asr as asr_module
    from recap_server.processing.result import SttStamp

    class Local:
        stamp = SttStamp('parakeet', 'parakeet-tdt-0.6b-v2', 'int8', 'local')

        def __init__(self):
            self.calls = 0

        def transcribe(self, samples):
            self.calls += 1
            return [asr_module.Token(' local%d' % self.calls, 0.1, 0.2)]

        def release(self):
            pass

    class Flaky:
        name = 'flaky-mac'
        calls = 0

        def available(self):
            return not relay.paused(self.clock, self.name)

        def transcribe(self, audio, seconds):
            self.calls += 1
            if self.calls == 1:
                return 'relay first', [[0.1, 0.2, 'relay'], [0.2, 0.3, 'first']], 'mlx-community/cohere'
            raise relay.RelayFailure('m1_failed')

    local = Local()
    flaky = Flaky()
    flaky.clock = lambda: 1000.0
    speech = cloud_asr.CloudSpeech(local, relay=[flaky], relay_only=True, prepare=lambda s: b'wav', clock=lambda: 1000.0)
    samples = array('h', [1] * (16_000 * 2))
    first, second = speech.transcribe_spans([(samples, False), (samples, False)])
    assert [t.text.strip() for t in first] == ['relay', 'first']
    assert [t.text.strip() for t in second] == ['local1'] or [t.text.strip() for t in second] == ['local2']
    assert speech.stamp.model == 'mlx-community/cohere'
    assert local.calls >= 1
    speech.release()


def test_relay_only_speech_loader_never_creates_a_provider_client(tmp_path, monkeypatch):
    path = tmp_path / 'stt-relay.json'
    path.write_text(json.dumps({'agents': [
        {'name': 'mac-a', 'token_sha256': 'a' * 64,
         'public_key': base64.b64encode(b'\x01' * 32).decode()}]}))
    env = {'RECAP_DATA_DIR': str(tmp_path), worker.MODELS_ENV: str(tmp_path),
           relay.SWITCH_ENV: 'on', relay.FILE_ENV: str(path),
           'RECAP_OPENROUTER_KEY_FILE': str(tmp_path / 'missing.key'),
           cloud_asr.SWITCH_ENV: 'off'}
    no_provider(monkeypatch)
    settings = worker.Settings.from_env(env)
    assert settings.cloud is None and settings.speech_loader() is not None
    local = Models(tmp_path / 'unused.sqlite').speech()
    monkeypatch.setattr(asr, 'load', lambda models_dir, choice: local())
    speech = settings.speech_loader()()
    assert speech.relay_only and speech._client.secondary is None
    speech.release()


def test_cloud_mode_still_goes_relay_then_provider_unchanged(relay_db):
    clock = Clock()
    mac = MacAgent(relay_db, clock, answer='silent')
    mac.poll()
    clock.now += relay.SEEN_FRESH_MS / 1000 + 1
    post = Post(verbose())
    body = run(relay_db, chain(relay_db, mac, clock, post))
    assert len(post.requests) == 1 and body['stt']['model'] == cloud_asr.DEFAULT_MODEL


def _fake_start_worker(tmp_path, *, cloud, relay_setting):
    env_file = tmp_path / 'recap.env'
    secrets = tmp_path / 'secrets'
    secrets.mkdir()
    models = tmp_path / 'models'
    models.mkdir()
    (models / 'manifest.json').write_text('{}')
    src = tmp_path / 'src'
    (src / 'deploy').mkdir(parents=True)
    (src / 'deploy' / 'pins.env').write_text('')
    env_file.write_text(
        'RECAP_RELEASE=' + 'a' * 40 + '\n'
        'RECAP_PUBLIC_URL=https://recap.example.com\n'
        'RECAP_WORKER_CLOUD_ASR=' + cloud + '\n'
        'RECAP_STT_RELAY=' + relay_setting + '\n'
        'RECAP_SECRETS_PATH=' + str(secrets) + '\n')
    if relay_setting == 'on':
        (secrets / 'stt-relay.json').write_text('{}')
    if cloud == 'openrouter':
        key = secrets / 'openrouter.key'
        key.write_text('synthetic-key\n')
        key.chmod(0o400)
    script = (DEPLOY / 'start-worker.sh').read_text()
    script = script.replace('/' + 'etc/recap/recap.env', str(env_file))
    script = script.replace('/' + 'etc/recap/secrets', str(secrets))
    script = script.replace('/' + 'srv/recap-models', str(models))
    script_path = tmp_path / 'start-worker.sh'
    script_path.write_text(script)
    script_path.chmod(0o755)
    fakebin = tmp_path / 'bin'
    fakebin.mkdir()
    log = tmp_path / 'docker.log'
    tools = {
        'docker': '''#!/bin/bash
echo "$@" >> "$FAKE_DOCKER_LOG"
case "$*" in
  *"image inspect"*) case "$*" in *"{{.Size}}"*) echo 123456 ;; esac; exit 0 ;;
  *"inspect -f"*) if [[ "$*" == *"{{.State.Status}} {{.RestartCount}}"* ]]; then echo "running 0"; else echo "running restarts=0 oom=false image=x user=10001 net=none mem=3221225472 swap=3221225472 cpus=4000000000 ro=true"; fi; exit 0 ;;
  *"exec -i"*) cat >/dev/null 2>&1 || true; exit 0 ;;
  *"logs "*) echo "worker log line"; exit 0 ;;
  *"stats "*) exit 0 ;;
  *"up -d"*|*"build -q"*|*"network rm"*|*"rm -f"*) exit 0 ;;
  *) exit 0 ;;
esac
''',
        'stat': '#!/bin/bash\necho "10001 400"\n',
        'sleep': '#!/bin/bash\nexit 0\n',
        'curl': '#!/bin/bash\necho \'{"ok":true}\'\n',
        'free': '#!/bin/bash\nprintf "              total        used        free      shared  buff/cache   available\\nMem: 8192 1000 1000 0 0 7192\\n"\n',
        'df': '#!/bin/bash\nprintf "Filesystem      Size  Used Avail Use%% Mounted on\\noverlay 100G 10G 90G 10%% /\\n"\n',
        'python3': '#!/bin/bash\ncat >/dev/null 2>&1\necho "jobs by state: {}"\necho "heartbeat age s: 0 paused: False failures: 0"\n',
    }
    for name, text in tools.items():
        path = fakebin / name
        path.write_text(text)
        path.chmod(0o755)
    env = {**os.environ, 'RECAP_SRC': str(src), 'FAKE_DOCKER_LOG': str(log),
           'PATH': str(fakebin) + ':' + os.environ['PATH']}
    result = subprocess.run(['bash', str(script_path)], env=env, capture_output=True, text=True, timeout=30)
    return result, log.read_text() if log.exists() else ''


def test_start_worker_relay_only_needs_no_key_and_no_cloud_overlay(tmp_path):
    result, log = _fake_start_worker(tmp_path, cloud='off', relay_setting='on')
    assert result.returncode == 0, result.stdout + result.stderr
    assert 'deploy/compose.stt-relay.yaml' in log
    assert 'deploy/compose.cloud-asr.yaml' not in log
    assert 'up -d --no-deps --no-build worker' in log
    assert 'stt-egress worker' not in log and 'openrouter.key' not in log


def test_start_worker_cloud_mode_unchanged_still_adds_egress_and_key_check(tmp_path):
    result, log = _fake_start_worker(tmp_path, cloud='openrouter', relay_setting='on')
    assert result.returncode == 0, result.stdout + result.stderr
    assert 'deploy/compose.cloud-asr.yaml' in log and 'deploy/compose.stt-relay.yaml' in log
    assert 'up -d --no-deps --no-build stt-egress worker' in log


def test_start_worker_without_relay_is_unchanged(tmp_path):
    result, log = _fake_start_worker(tmp_path, cloud='off', relay_setting='off')
    assert result.returncode == 0, result.stdout + result.stderr
    assert 'deploy/compose.stt-relay.yaml' not in log and 'deploy/compose.cloud-asr.yaml' not in log


def test_relay_only_stops_dispatching_to_relays_after_the_job_budget(monkeypatch):
    no_provider(monkeypatch)
    from array import array
    from recap_server.processing import asr as asr_module
    from recap_server.processing.result import SttStamp
    now = [1000.0]

    class Local:
        stamp = SttStamp('parakeet', 'parakeet-tdt-0.6b-v2', 'int8', 'local')

        def transcribe(self, samples):
            return [asr_module.Token(' local', 0.1, 0.2)]

        def release(self):
            pass

    class SlowRelay:
        name = 'slow-mac'
        calls = 0

        def available(self):
            return True

        def transcribe(self, audio, seconds):
            self.calls += 1
            now[0] += cloud_asr.JOB_BUDGET_S + 1
            return 'relay', [[0.1, 0.2, 'relay']], 'mlx-community/cohere'

    slow = SlowRelay()
    monkeypatch.setattr(cloud_asr, 'PARALLEL', 1)
    speech = cloud_asr.CloudSpeech(Local(), relay=[slow], relay_only=True, prepare=lambda s: b'wav',
                                   clock=lambda: now[0])
    samples = array('h', [1] * (16_000 * 2))
    first, second = speech.transcribe_spans([(samples, False), (samples, False)])
    assert [t.text.strip() for t in first] == ['relay']
    assert [t.text.strip() for t in second] == ['local']
    assert slow.calls == 1
    speech.release()

