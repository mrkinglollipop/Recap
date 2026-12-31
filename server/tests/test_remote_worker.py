"""The multi-server worker against fake servers and made-up audio: order, outages, keys, restarts, isolation."""
import base64
import hashlib
import json
import logging
import re
import socket
import threading
import time
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

import pytest

from recap_server.processing import opuslog as o
from recap_server.processing import remote_worker as rw
from recap_server.processing import worker as local
from recap_server.processing.asr import Token
from recap_server.processing.result import DiarizationStamp, SttStamp
from test_processing_opuslog import PACKETS

T0 = 1_763_820_000_000
FIRST_KEY = 'a1' * 16
SECOND_KEY = 'b2' * 16


def opuslog_bytes(frames=150, start=T0):
    records = [o.Record(start + i * 20, i, i, 1, o.SOURCE_LIVE, PACKETS[i % len(PACKETS)]) for i in range(frames)]
    return o.encode_file(start, records)


class FakeRecapServer:
    """A tiny in-memory server speaking the worker API, recording every request and key it receives."""

    def __init__(self, key, name='server'):
        self.key = key
        self.name = name
        self.jobs = {}
        self.order = []
        self.requests = []
        self.results = {}
        self.speech = {}
        self.paused = False
        self.claim_delay = 0.0
        self.claim_then_delay = 0.0
        self.input_error_code = None
        self.cancelled = set()
        self.recover_charged = 0
        self.lock = threading.Lock()
        self.httpd = ThreadingHTTPServer(('127.0.0.1', 0), _Handler)
        self.httpd.owner = self
        self.thread = threading.Thread(target=self.httpd.serve_forever, daemon=True)

    @property
    def url(self):
        return f'http://127.0.0.1:{self.httpd.server_address[1]}'

    def __enter__(self):
        self.thread.start()
        return self

    def __exit__(self, *exc):
        self.httpd.shutdown()
        self.httpd.server_close()

    def add_job(self, frames=150, start=T0, account_id=None, segment_uid=None, audio=None):
        job_id = str(uuid.uuid4())
        audio = opuslog_bytes(frames, start) if audio is None else audio
        job = {'job_id': job_id, 'account_id': account_id or str(uuid.uuid4()),
               'segment_uid': segment_uid or str(uuid.uuid4()), 'upload_id': str(uuid.uuid4()),
               'generation': 0, 'kind': 'process', 'state': 'queued', 'audio': audio,
               'frames': frames, 'end_ms': start + frames * 20}
        with self.lock:
            self.jobs[job_id] = job
            self.order.append(job_id)
        return job

    def record(self, method, path, headers, body):
        with self.lock:
            self.requests.append({'method': method, 'path': path, 'authorization': headers.get('authorization'),
                                  'body': body})

    def handle(self, method, path, headers, raw):
        self.record(method, path, headers, raw)
        if headers.get('authorization') != 'Bearer ' + self.key:
            return 401, {'error': 'unauthorized'}
        try:
            value = json.loads(raw or b'{}')
        except ValueError:
            value = {}
        if path == '/v1/worker/state':
            action = value.get('action')
            with self.lock:
                if action == 'start':
                    changed = [j for j in self.jobs.values() if j['state'] == 'running']
                    for job in changed:
                        job['state'] = 'queued'
                    self.recover_charged += len(changed)
                    return 200, {'recovered': len(changed)}
                if action in ('stop', 'recover'):
                    changed = [j for j in self.jobs.values() if j['state'] == 'running']
                    for job in changed:
                        job['state'] = 'queued'
                    return 200, {'recovered': len(changed)}
                if action == 'failed':
                    self.paused = True
                    return 200, {'paused_until': 1}
                if action == 'healthy':
                    self.paused = False
                    return 200, {}
                return 200, {}
        if path == '/v1/worker/claim':
            if self.claim_delay:
                time.sleep(self.claim_delay)
            selected = None
            with self.lock:
                if self.paused:
                    return 200, {'job': None}
                for job_id in self.order:
                    job = self.jobs[job_id]
                    if job['state'] == 'queued':
                        job['state'] = 'running'
                        selected = {key: job[key] for key in
                                    ('job_id', 'account_id', 'segment_uid', 'upload_id', 'generation', 'kind')}
                        break
            if selected is None:
                return 200, {'job': None}
            if self.claim_then_delay:
                time.sleep(self.claim_then_delay)
            return 200, {'job': selected}
        match = re.fullmatch(r'/v1/worker/jobs/([0-9a-f-]{36})/(input|audio|renew|speech|complete|fail)', path)
        if match:
            job_id, action = match.groups()
            with self.lock:
                job = self.jobs.get(job_id)
            if job is None:
                return 404, {'error': 'not-found'}
            if job['account_id'] != value.get('account_id'):
                return 404, {'error': 'not-found'}
            if action == 'renew':
                with self.lock:
                    state = job['state'] if job_id not in self.cancelled else 'cancelled'
                return 200, {'state': state}
            if action == 'input':
                with self.lock:
                    state = job['state']
                if self.input_error_code:
                    return 422, {'error': self.input_error_code}
                if state != 'running':
                    return 200, {'job': {key: job[key] for key in
                                         ('job_id', 'account_id', 'segment_uid', 'upload_id', 'generation', 'kind')},
                                 'state': state, 'segment': None}
                data = job['audio']
                return 200, {'job': {key: job[key] for key in
                                     ('job_id', 'account_id', 'segment_uid', 'upload_id', 'generation', 'kind')},
                             'state': 'running', 'segment': {
                                 'start_ms': T0, 'end_ms': job['end_ms'],
                                 'sha256': hashlib.sha256(data).hexdigest(), 'bytes': len(data),
                                 'forget_revision': 0, 'forgotten': [], 'private': []}}
            if action == 'audio':
                with self.lock:
                    state = job['state']
                if state != 'running':
                    return 409, {'error': 'not-running'}
                return 200, job['audio'], 'application/octet-stream'
            if action == 'speech':
                if value.get('action') == 'load':
                    saved = self.speech.get((job_id, value.get('fingerprint')))
                    return 200, {'body': None if saved is None else base64.b64encode(saved).decode()}
                self.speech[(job_id, value.get('fingerprint'))] = base64.b64decode(value.get('body') or '')
                return 200, {'saved': True}
            if action == 'complete':
                with self.lock:
                    if job['state'] != 'running':
                        return 200, {'stored': False, 'state': job['state']}
                    self.results[job_id] = value.get('body')
                    job['state'] = 'done'
                return 200, {'stored': True, 'state': 'done'}
            if action == 'fail':
                with self.lock:
                    kind = value.get('kind')
                    job['state'] = 'queued' if kind in ('audio', 'other') else 'failed'
                return 200, {'state': job['state']}
        return 404, {'error': 'not-found'}


class _Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        owner = self.server.owner
        length = int(self.headers.get('content-length') or 0)
        raw = self.rfile.read(length) if length else b''
        status, payload, *kind = owner.handle('POST', self.path, self.headers, raw)
        if isinstance(payload, bytes):
            body = payload
            content_type = kind[0] if kind else 'application/octet-stream'
        else:
            body = json.dumps(payload).encode()
            content_type = 'application/json'
        self.send_response(status)
        self.send_header('content-type', content_type)
        self.send_header('content-length', str(len(body)))
        self.end_headers()
        try:
            self.wfile.write(body)
        except BrokenPipeError:
            pass


def key_file(directory, name, key):
    path = Path(directory) / name
    path.write_text(key + '\n', encoding='ascii')
    return path


def settings_for(tmp_path, servers, timeout=0.3):
    entries = []
    for name, url, key in servers:
        entries.append(rw.ServerEntry(name, url, key_file(tmp_path, name + '.key', key)))
    return rw.RemoteSettings(tmp_path / 'state', tmp_path / 'models', tuple(entries), timeout=timeout)


class FakeSpeech:
    stamp = SttStamp('recap-server', 'parakeet-tdt-0.6b-v2', 'int8', 'fake speech')

    def __init__(self, calls):
        self.calls = calls

    def transcribe(self, samples):
        self.calls.append(len(samples))
        return [Token(' n%d' % len(samples), 0.1, 0.2)]

    def release(self):
        pass


class FakeVoice:
    stamp = DiarizationStamp('recap-worker', 'pyannote-segmentation-3.0', 'wespeaker', 'fake voice')

    def turns(self, samples):
        return [('S1', 0.0, 1.2)]

    def embeddings(self, samples, spans):
        return [[1.0] + [0.0] * 255 for _ in spans]

    def release(self):
        pass


def runner(settings, calls):
    return rw.RemoteRunner(settings, speech_loader=lambda: FakeSpeech(calls), voice_loader=lambda: FakeVoice(),
                           clock=lambda: 1000.0)


def run_all_available(runner):
    outcomes = []
    for _ in range(20):
        found = runner.claim_next()
        if found is None:
            break
        server, job = found
        outcomes.append((server.name, job.job_id, runner.run_job(server, job)))
    return outcomes


def test_priority_order_first_server_first_and_nothing_mixes(tmp_path):
    with FakeRecapServer(FIRST_KEY, 'first') as first, FakeRecapServer(SECOND_KEY, 'second') as second:
        a1 = first.add_job(frames=150)
        a2 = first.add_job(frames=160)
        b1 = second.add_job(frames=250)
        settings = settings_for(tmp_path, [('first', first.url, FIRST_KEY), ('second', second.url, SECOND_KEY)])
        calls = []
        outcomes = run_all_available(runner(settings, calls))
        assert [(name, outcome) for name, _, outcome in outcomes] == [
            ('first', 'done'), ('first', 'done'), ('second', 'done')]
        assert [outcomes[0][1], outcomes[1][1], outcomes[2][1]] == [a1['job_id'], a2['job_id'], b1['job_id']]
        # Each server got only its own jobs, keys, audio and results.
        first_paths = [r['path'] for r in first.requests]
        second_paths = [r['path'] for r in second.requests]
        assert all(a1['job_id'] in p or a2['job_id'] in p for p in first_paths if '/jobs/' in p)
        assert all(b1['job_id'] in p for p in second_paths if '/jobs/' in p)
        assert all(r['authorization'] == 'Bearer ' + FIRST_KEY for r in first.requests)
        assert all(r['authorization'] == 'Bearer ' + SECOND_KEY for r in second.requests)
        assert set(first.results) == {a1['job_id'], a2['job_id']}
        assert set(second.results) == {b1['job_id']}
        # The fake speech model names the sample count it heard, so the stored results show which audio each heard.
        first_text = ' '.join(p['text'] for body in first.results.values() for p in body['pieces'])
        second_text = ' '.join(p['text'] for body in second.results.values() for p in body['pieces'])
        assert f'n{150 * 320}' in first_text and f'n{160 * 320}' in first_text
        assert f'n{250 * 320}' in second_text
        assert f'n{250 * 320}' not in first_text and f'n{150 * 320}' not in second_text


def test_unreachable_first_server_lets_the_second_work(tmp_path):
    with FakeRecapServer(SECOND_KEY, 'second') as second:
        job = second.add_job(frames=150)
        with socket.socket() as sock:
            sock.bind(('127.0.0.1', 0))
            closed_port = sock.getsockname()[1]
        settings = settings_for(tmp_path, [('first', f'http://127.0.0.1:{closed_port}', FIRST_KEY),
                                           ('second', second.url, SECOND_KEY)], timeout=0.2)
        calls = []
        outcomes = run_all_available(runner(settings, calls))
        assert outcomes == [('second', job['job_id'], 'done')]
        assert set(second.results) == {job['job_id']}


def test_unreachable_second_server_does_not_delay_the_first(tmp_path):
    with FakeRecapServer(FIRST_KEY, 'first') as first:
        job = first.add_job(frames=150)
        with socket.socket() as sock:
            sock.bind(('127.0.0.1', 0))
            closed_port = sock.getsockname()[1]
        settings = settings_for(tmp_path, [('first', first.url, FIRST_KEY),
                                           ('second', f'http://127.0.0.1:{closed_port}', SECOND_KEY)], timeout=0.2)
        calls = []
        outcomes = run_all_available(runner(settings, calls))
        assert outcomes == [('first', job['job_id'], 'done')]
        assert set(first.results) == {job['job_id']}


def test_slow_first_server_times_out_and_the_second_works(tmp_path):
    with FakeRecapServer(FIRST_KEY, 'first') as first, FakeRecapServer(SECOND_KEY, 'second') as second:
        first.claim_delay = 0.6
        first.add_job(frames=150)
        job = second.add_job(frames=160)
        settings = settings_for(tmp_path, [('first', first.url, FIRST_KEY), ('second', second.url, SECOND_KEY)],
                                timeout=0.15)
        calls = []
        outcomes = run_all_available(runner(settings, calls))
        assert outcomes[0][:2] == ('second', job['job_id'])
        assert set(second.results) == {job['job_id']}
        assert first.results == {}


def test_refused_key_on_first_server_does_not_block_or_leak(tmp_path):
    with FakeRecapServer(FIRST_KEY, 'first') as first, FakeRecapServer(SECOND_KEY, 'second') as second:
        a = first.add_job(frames=150)
        b = second.add_job(frames=160)
        entries = [rw.ServerEntry('first', first.url, key_file(tmp_path, 'first.key', 'ff' * 16)),
                   rw.ServerEntry('second', second.url, key_file(tmp_path, 'second.key', SECOND_KEY))]
        settings = rw.RemoteSettings(tmp_path / 'state', tmp_path / 'models', tuple(entries), timeout=0.3)
        calls = []
        r = rw.RemoteRunner(settings, speech_loader=lambda: FakeSpeech(calls), voice_loader=lambda: FakeVoice(),
                            clock=lambda: 1000.0)
        found = r.claim_next()
        assert found is not None and found[0].name == 'second' and found[1].job_id == b['job_id']
        assert r.run_job(*found) == 'done'
        # The refused key was the first server's own wrong key; the second's key never went to the first.
        assert all(req['authorization'] == 'Bearer ' + SECOND_KEY for req in second.requests)
        assert all(req['authorization'] == 'Bearer ' + ('ff' * 16) for req in first.requests)
        # Fix the key: the first server's job is still there and goes next.
        (tmp_path / 'first.key').write_text(FIRST_KEY + '\n', encoding='ascii')
        r._down_until['first'] = 0.0
        found = r.claim_next()
        assert found is not None and found[0].name == 'first' and found[1].job_id == a['job_id']
        assert r.run_job(*found) == 'done'
        assert set(first.results) == {a['job_id']}
        assert set(second.results) == {b['job_id']}
        # No request to either server carried the other server's key.
        assert all(req['authorization'] != 'Bearer ' + SECOND_KEY for req in first.requests)
        assert all(req['authorization'] != 'Bearer ' + FIRST_KEY for req in second.requests)


def test_restart_midway_recovers_the_same_jobs_on_the_same_server(tmp_path):
    with FakeRecapServer(FIRST_KEY, 'first') as first, FakeRecapServer(SECOND_KEY, 'second') as second:
        a = first.add_job(frames=150)
        b = second.add_job(frames=160)
        settings = settings_for(tmp_path, [('first', first.url, FIRST_KEY), ('second', second.url, SECOND_KEY)])
        calls = []
        crashed = runner(settings, calls)
        found = crashed.claim_next()
        assert found is not None and found[0].name == 'first' and found[1].job_id == a['job_id']
        # The worker dies after claiming, before returning a result (the job stays running on the server).
        assert first.jobs[a['job_id']]['state'] == 'running'
        restarted = runner(settings, calls)
        outcomes = run_all_available(restarted)
        assert outcomes == [('first', a['job_id'], 'done'), ('second', b['job_id'], 'done')]
        assert first.recover_charged == 1
        assert set(first.results) == {a['job_id']}
        assert set(second.results) == {b['job_id']}
        assert b['job_id'] not in first.results and a['job_id'] not in second.results


def test_logs_are_per_server_and_never_hold_keys_or_recording_text(tmp_path, caplog):
    with FakeRecapServer(FIRST_KEY, 'first') as first, FakeRecapServer(SECOND_KEY, 'second') as second:
        a = first.add_job(frames=150)
        b = second.add_job(frames=160)
        settings = settings_for(tmp_path, [('first', first.url, FIRST_KEY), ('second', second.url, SECOND_KEY)])
        rw.setup_logging(settings)
        try:
            calls = []
            outcomes = run_all_available(runner(settings, calls))
            assert [o[0] for o in outcomes] == ['first', 'second']
            # Recorded log files hold only their own server's lines, and no key or transcript.
            first_log = (settings.state_dir / 'first' / 'logs' / 'worker.log').read_text()
            second_log = (settings.state_dir / 'second' / 'logs' / 'worker.log').read_text()
            assert a['job_id'] in first_log and b['job_id'] not in first_log
            assert b['job_id'] in second_log and a['job_id'] not in second_log
            text = first_log + second_log
            for secret in (FIRST_KEY, SECOND_KEY, f'n{150 * 320}', f'n{160 * 320}', a['segment_uid'], b['segment_uid']):
                assert secret not in text, secret
            # Per-server state folders are separate.
            assert (settings.state_dir / 'first' / 'tmp').is_dir()
            assert (settings.state_dir / 'second' / 'tmp').is_dir()
            assert (settings.state_dir / 'first' / 'voices').is_dir()
        finally:
            logging.getLogger().handlers = [h for h in logging.getLogger().handlers
                                            if not getattr(h, '_recap_worker_log', False)]


def test_single_server_settings_and_legacy_path_unchanged(tmp_path, monkeypatch):
    assert rw.RemoteSettings.from_env({'RECAP_WORKER_MODELS': '/models'}) is None
    assert local.Settings.from_env({'RECAP_DATA_DIR': str(tmp_path), 'RECAP_WORKER_MODELS': '/models'})
    path = tmp_path / 'servers.json'
    path.write_text(json.dumps({'servers': [
        {'name': 'only', 'url': 'https://recap.example.com', 'key_file': 'only.key'}]}))
    settings = rw.RemoteSettings.from_env({
        'RECAP_WORKER_SERVERS_FILE': str(path), 'RECAP_WORKER_MODELS': '/models',
        'RECAP_WORKER_ASR_MODEL': 'parakeet-v3', 'RECAP_WORKER_SPEECH_GATE': 'silero',
        'RECAP_WORKER_HTTP_TIMEOUT': '2.5', 'RECAP_WORKER_STATE_DIR': str(tmp_path / 'state')})
    assert len(settings.servers) == 1
    assert settings.servers[0].name == 'only' and settings.servers[0].url == 'https://recap.example.com'
    assert settings.servers[0].key_file == tmp_path / 'only.key'
    assert (settings.speech.asr_model, settings.speech.speech_gate) == ('parakeet-v3', 'silero')
    assert settings.timeout == 2.5 and settings.state_dir == tmp_path / 'state'
    # Without the servers file, worker.main keeps its existing local path (and Settings.from_env).
    monkeypatch.delenv('RECAP_WORKER_SERVERS_FILE', raising=False)
    assert rw.RemoteSettings.from_env({}) is None
    # With one server configured, the worker claims and finishes that server's job as before.
    with FakeRecapServer(FIRST_KEY, 'only') as only:
        job = only.add_job(frames=150)
        only_settings = settings_for(tmp_path, [('only', only.url, FIRST_KEY)])
        calls = []
        outcomes = run_all_available(runner(only_settings, calls))
        assert outcomes == [('only', job['job_id'], 'done')]


def test_bad_server_config_is_refused(tmp_path):
    cases = [
        {'servers': []},
        {'servers': [{'name': 'a', 'url': 'ftp://x', 'key_file': 'k'}]},
        {'servers': [{'name': 'a', 'url': 'https://x', 'key_file': 'k'},
                     {'name': 'a', 'url': 'https://y', 'key_file': 'k'}]},
        {'servers': [{'name': 'a', 'url': 'https://x', 'key_file': 'k'},
                     {'name': 'b', 'url': 'https://x', 'key_file': 'k'}]},
        {'servers': [{'name': 'a', 'url': 'https://user:pw@x', 'key_file': 'k'}]},
        {'servers': [{'name': 'a', 'url': 'https://x', 'key_file': ''}]},
        {'other': []},
    ]
    for index, value in enumerate(cases):
        path = tmp_path / f'bad-{index}.json'
        path.write_text(json.dumps(value))
        with pytest.raises(SystemExit):
            rw.RemoteSettings.from_env({'RECAP_WORKER_SERVERS_FILE': str(path), 'RECAP_WORKER_MODELS': '/models'})
    missing = tmp_path / 'missing.json'
    with pytest.raises(SystemExit):
        rw.RemoteSettings.from_env({'RECAP_WORKER_SERVERS_FILE': str(missing), 'RECAP_WORKER_MODELS': '/models'})
    path = tmp_path / 'ok.json'
    path.write_text(json.dumps({'servers': [{'name': 'only', 'url': 'https://recap.example.com', 'key_file': 'k'}]}))
    with pytest.raises(SystemExit):
        rw.RemoteSettings.from_env({'RECAP_WORKER_SERVERS_FILE': str(path), 'RECAP_WORKER_MODELS': '/models',
                                    'RECAP_WORKER_HTTP_TIMEOUT': 'nope'})

class ScriptedChild:
    def __init__(self):
        self.pending = []
        self.running = True
        self.code = None
        self.killed = False

    def messages(self):
        out, self.pending = self.pending, []
        return out

    def alive(self):
        return self.running

    @property
    def exitcode(self):
        return self.code

    def kill(self):
        self.killed = True
        self.running = False
        self.code = -9


class FakeClock:
    def __init__(self, now=1_000_000):
        self.now = now

    def now_ms(self):
        return self.now


@pytest.fixture(autouse=True)
def stable_logging():
    root = logging.getLogger()
    before = list(root.handlers)
    yield
    for handler in list(root.handlers):
        if handler not in before and getattr(handler, '_recap_worker_log', False):
            root.removeHandler(handler)
            handler.close()


def test_supervisor_worker_failure_recovers_and_pauses_only_that_server(tmp_path):
    with FakeRecapServer(FIRST_KEY, 'first') as first, FakeRecapServer(SECOND_KEY, 'second') as second:
        job = first.add_job(frames=150)
        first.jobs[job['job_id']]['state'] = 'running'
        settings = settings_for(tmp_path, [('first', first.url, FIRST_KEY), ('second', second.url, SECOND_KEY)])
        clock = FakeClock()
        child1, child2 = ScriptedChild(), ScriptedChild()
        child1.pending = [('job', 'first', job['account_id'], job['job_id'])]
        queue = [child1, child2]
        supervisor = rw.RemoteSupervisor(settings, spawn=lambda: queue.pop(0), clock=clock)
        try:
            supervisor.tick()  # child 1 reports its job
            assert supervisor.job == ('first', job['account_id'], job['job_id'])
            child1.pending = [('worker-failure', 'first', 'memory')]
            child1.running = False
            child1.code = rw.EXIT_WORKER_FAILURE
            supervisor.tick()  # child 1 exits with a worker failure
            assert supervisor.child is None
            assert first.jobs[job['job_id']]['state'] == 'queued'  # recovered uncharged
            assert first.paused is True
            assert second.paused is False
            assert supervisor.paused_servers == {'first'}
            # The next child runs while the failed server is paused; the healthy server is not paused.
            supervisor.tick()
            assert supervisor.child is child2
            assert second.paused is False and first.paused is True
        finally:
            supervisor.close()


def test_supervisor_wall_limit_charges_the_job_on_its_own_server(tmp_path):
    with FakeRecapServer(FIRST_KEY, 'first') as first, FakeRecapServer(SECOND_KEY, 'second') as second:
        job = second.add_job(frames=150)
        second.jobs[job['job_id']]['state'] = 'running'
        settings = settings_for(tmp_path, [('first', first.url, FIRST_KEY), ('second', second.url, SECOND_KEY)])
        clock = FakeClock()
        child = ScriptedChild()
        child.pending = [('job', 'second', job['account_id'], job['job_id'])]
        supervisor = rw.RemoteSupervisor(settings, spawn=lambda: child, clock=clock)
        try:
            supervisor.tick()
            clock.now += rw.JOB_WALL_MS
            supervisor.tick()
            assert child.killed
            assert second.jobs[job['job_id']]['state'] == 'queued'  # other_failure charged and requeued
            assert first.jobs.get(job['job_id']) is None
            assert all(job['job_id'] not in req['path'] for req in first.requests if '/jobs/' in req['path'])
        finally:
            supervisor.close()


def test_supervisor_renew_stops_a_cancelled_job_without_touching_the_other_server(tmp_path):
    with FakeRecapServer(FIRST_KEY, 'first') as first, FakeRecapServer(SECOND_KEY, 'second') as second:
        job = second.add_job(frames=150)
        second.jobs[job['job_id']]['state'] = 'running'
        settings = settings_for(tmp_path, [('first', first.url, FIRST_KEY), ('second', second.url, SECOND_KEY)])
        clock = FakeClock()
        child = ScriptedChild()
        child.pending = [('job', 'second', job['account_id'], job['job_id'])]
        supervisor = rw.RemoteSupervisor(settings, spawn=lambda: child, clock=clock)
        try:
            supervisor.tick()
            second.cancelled.add(job['job_id'])
            clock.now += rw.HEARTBEAT_MS
            supervisor.tick()
            assert child.killed
            assert second.jobs[job['job_id']]['state'] == 'queued'
            assert first.jobs == {}
        finally:
            supervisor.close()


def test_worker_main_selects_remote_mode_only_when_configured(monkeypatch):
    called = {}
    monkeypatch.setattr(rw, 'main', lambda argv=None: called.setdefault('called', True) and 0)
    monkeypatch.setenv('RECAP_WORKER_SERVERS_FILE', '/some/servers.json')
    assert local.main([]) == 0 and called.get('called') is True


def test_remote_runner_serve_reports_flat_messages_and_runs_one_job(tmp_path):
    with FakeRecapServer(FIRST_KEY, 'first') as first, FakeRecapServer(SECOND_KEY, 'second') as second:
        job = first.add_job(frames=150)
        settings = settings_for(tmp_path, [('first', first.url, FIRST_KEY), ('second', second.url, SECOND_KEY)])
        calls, messages = [], []
        r = rw.RemoteRunner(settings, speech_loader=lambda: FakeSpeech(calls), voice_loader=lambda: FakeVoice(),
                            clock=lambda: 1000.0, report=messages.append)
        try:
            assert r.serve(should_stop=lambda: len(messages) >= 2) == 0
        finally:
            r.close()
        assert messages == [('job', 'first', job['account_id'], job['job_id']), ('end', 'first', job['job_id'], 'done')]


def test_child_main_sends_each_message_to_the_pipe_as_one_tuple(tmp_path, monkeypatch):
    class Channel:
        def __init__(self):
            self.sent = []

        def send(self, message):
            self.sent.append(message)

    class FakeRunner:
        def __init__(self, settings, *, report):
            self.report = report

        def serve(self):
            self.report(('job', 'first', 'account', 'job'))
            return 0

    settings = rw.RemoteSettings(tmp_path / 'state', tmp_path / 'models', ())
    monkeypatch.setattr(rw, 'RemoteRunner', FakeRunner)
    monkeypatch.setattr(rw, 'setup_logging', lambda *args, **kwargs: None)
    monkeypatch.setattr(rw, 'child_setup', lambda *args, **kwargs: None)
    channel = Channel()
    with pytest.raises(SystemExit) as stopped:
        rw._child_main(settings, channel)
    assert stopped.value.code == 0
    assert channel.sent == [('job', 'first', 'account', 'job')]


def test_backoff_never_overflows_after_many_failures(tmp_path):
    settings = settings_for(tmp_path, [('first', 'http://127.0.0.1:1', FIRST_KEY)])
    r = rw.RemoteRunner(settings, speech_loader=lambda: FakeSpeech([]), voice_loader=lambda: FakeVoice(),
                        clock=lambda: 1000.0)
    try:
        server = r.servers[0]
        for _ in range(5000):
            r._down(server, rw.ServerError('unreachable'))
        assert r._down_until['first'] == 1000.0 + rw.DOWN_MAX_S
    finally:
        r.close()


def test_supervisor_heartbeats_other_servers_while_a_job_runs(tmp_path):
    with FakeRecapServer(FIRST_KEY, 'first') as first, FakeRecapServer(SECOND_KEY, 'second') as second:
        job = first.add_job(frames=150)
        first.jobs[job['job_id']]['state'] = 'running'
        settings = settings_for(tmp_path, [('first', first.url, FIRST_KEY), ('second', second.url, SECOND_KEY)])
        clock = FakeClock()
        child = ScriptedChild()
        child.pending = [('job', 'first', job['account_id'], job['job_id'])]
        supervisor = rw.RemoteSupervisor(settings, spawn=lambda: child, clock=clock)
        try:
            supervisor.tick()
            clock.now += rw.HEARTBEAT_MS
            supervisor.tick()
            heartbeats = [r for r in second.requests
                          if r['path'] == '/v1/worker/state' and b'"heartbeat"' in r['body']]
            assert len(heartbeats) >= 2
            assert all(r['path'] != '/v1/worker/state' for r in first.requests
                       if b'"heartbeat"' in r['body'])  # the job's own server was renewed instead
            assert any(r['path'].endswith('/renew') for r in first.requests)
        finally:
            supervisor.close()


def test_lost_claim_reply_is_recovered_before_polling_again(tmp_path):
    with FakeRecapServer(FIRST_KEY, 'first') as first, FakeRecapServer(SECOND_KEY, 'second') as second:
        job = first.add_job(frames=150)
        first.claim_then_delay = 0.4
        settings = settings_for(tmp_path, [('first', first.url, FIRST_KEY), ('second', second.url, SECOND_KEY)],
                                timeout=0.15)
        calls = []
        r = rw.RemoteRunner(settings, speech_loader=lambda: FakeSpeech(calls), voice_loader=lambda: FakeVoice(),
                            clock=lambda: 1000.0)
        try:
            assert r.claim_next() is None  # first's claim reply timed out; its commit is still running
            assert first.jobs[job['job_id']]['state'] == 'running'
            assert (settings.state_dir / 'first' / 'recover').is_file()
            first.claim_then_delay = 0.0
            r._down_until['first'] = 0.0
            found = r.claim_next()
            assert found is not None and found[0].name == 'first' and found[1].job_id == job['job_id']
            assert r.run_job(*found) == 'done'
            assert set(first.results) == {job['job_id']}
        finally:
            r.close()


def test_unreadable_segment_input_is_charged_not_recovered_forever(tmp_path):
    with FakeRecapServer(FIRST_KEY, 'first') as first:
        first.input_error_code = 'segment-unreadable'
        job = first.add_job(frames=150)
        settings = settings_for(tmp_path, [('first', first.url, FIRST_KEY)])
        calls = []
        r = rw.RemoteRunner(settings, speech_loader=lambda: FakeSpeech(calls), voice_loader=lambda: FakeVoice(),
                            clock=lambda: 1000.0)
        try:
            found = r.claim_next()
            assert found is not None and found[1].job_id == job['job_id']
            assert r.run_job(*found) == 'other'
            fails = [json.loads(req['body']) for req in first.requests
                     if req['path'].endswith('/fail')]
            assert fails == [{'account_id': job['account_id'], 'kind': 'other'}]
            assert first.jobs[job['job_id']]['state'] == 'queued'
        finally:
            r.close()
