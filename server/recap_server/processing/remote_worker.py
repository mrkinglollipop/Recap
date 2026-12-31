"""One processing worker for several Recap servers (a Mac mini serving two servers, first server first).

Enabled by `RECAP_WORKER_SERVERS_FILE`: a JSON file naming the servers in priority order, each with its own address
and its own worker key file (the key the server checks on `/v1/worker/*`; `worker_api.py`). Without that setting the
existing single-server worker (`worker.py`, local SQLite and files) runs exactly as before, with every setting it had.

- One worker process (one tiny supervisor and one model-running child, as the local worker) and one job at a time,
  so only one copy of the speech or voice models is ever loaded. The speech model is released before the voice
  models load, and a job whose stage pushes resident memory past 2.7 GiB finishes and its child exits so the next
  job starts fresh, exactly as the local worker's contract 8 does.
- Before every claim it asks the first server; only when that has nothing waiting does it ask the next one. A job
  already running finishes first. The per-job wall limit stays 30 minutes (contract 8.5), so a job claimed from a
  later server can make the first server wait at most 30 minutes (plus one HTTP timeout and supervisor tick when a
  server is slow or down).
- A server that is unreachable, slow (HTTP timeout, `RECAP_WORKER_HTTP_TIMEOUT`, default 10 s) or refuses its key
  (401/403) is rested with exponential backoff (5 s up to 60 s) while the other servers are still asked and served
  normally. Its jobs wait; a job it was running is requeued uncharged when it answers again (a `recover` marker in
  that server's own state folder), never delivered to another server.
- Servers never share anything: each has its own address, key file, client, state folder (`<state dir>/<name>/`:
  `tmp/`, `cache/`, `voices/`, `logs/worker.log`, and a `recover` marker), and log lines are tagged with its name.
  Audio fetched from one server and the result built from it go back only to that server; keys, audio, results,
  voice data and temporary files never cross. Account keys stay on the servers; the worker sees plaintext audio for
  one job and returns the result JSON, which that server names and seals. Logs carry counts, timings, job ids,
  server names and condition names only: never recording contents or keys.
- Logs go to stderr with `server=<name>` tags and to each server's own `logs/worker.log`; the parent and child both
  write there. Nothing names a configured address or key.
"""
from __future__ import annotations

import base64
import binascii
import contextlib
import contextvars
import gc
import hashlib
import json
import logging
import math
import os
import re
import signal
import sys
import tempfile
import time
import urllib.parse
from dataclasses import dataclass, field
from pathlib import Path

import httpx

from ..config import GIB, MINUTE_MS
from . import asr, cloud_asr, diarize, opuslog, result

LOG = logging.getLogger(__name__)

SERVERS_ENV = 'RECAP_WORKER_SERVERS_FILE'
MODELS_ENV = 'RECAP_WORKER_MODELS'
STATE_ENV = 'RECAP_WORKER_STATE_DIR'
TIMEOUT_ENV = 'RECAP_WORKER_HTTP_TIMEOUT'
DEFAULT_STATE_DIR = '/tmp/recap-worker'
DEFAULT_TIMEOUT_S = 10.0
TICK_SECONDS = 1.0
IDLE_POLL_SECONDS = 5.0
JOB_WALL_MS = 30 * MINUTE_MS
HEARTBEAT_MS = 60 * 1000
RSS_RESTART_BYTES = int(2.7 * GIB)
EXIT_RESTART = 75
EXIT_WORKER_FAILURE = 70
NICE = 19
DOWN_FIRST_S = 5.0
DOWN_MAX_S = 60.0
NAME = re.compile(r'[a-z0-9][a-z0-9-]{0,19}\Z')
UID = re.compile(r'[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\Z')
HEX64 = re.compile(r'[0-9a-f]{64}\Z')
SAFE_CODE = re.compile(r'[a-z0-9-]{1,40}\Z')
STOP_STATES = ('cancelled', 'released', None)

SERVER_CONTEXT = contextvars.ContextVar('recap_worker_server', default=None)


class WorkerFailure(Exception):
    """The worker itself failed (models, memory, a key unavailable server-side): the job waits for a fresh child."""

    def __init__(self, kind):
        super().__init__(kind)
        self.kind = kind


class ServerError(Exception):
    """A server call did not answer usably. `kind` and `code` are safe condition names, never bodies or keys."""

    def __init__(self, kind, *, status=None, code=None):
        super().__init__(kind)
        self.kind = kind
        self.status = status
        self.code = code


@dataclass(frozen=True)
class ServerEntry:
    name: str
    url: str
    key_file: Path = field(repr=False)


def _url(value):
    if not isinstance(value, str) or not value or any(ch.isspace() for ch in value):
        raise ValueError('each server needs an http or https url')
    parts = urllib.parse.urlsplit(value)
    if (parts.scheme not in ('http', 'https') or not parts.hostname or parts.username or parts.password
            or parts.query or parts.fragment or parts.path not in ('', '/')):
        raise ValueError('each server needs an http or https url with a host and no path')
    try:
        parts.port
    except ValueError:
        raise ValueError('each server url has an invalid port') from None
    return f'{parts.scheme}://{parts.netloc}'


def load_servers(path):
    try:
        raw = json.loads(Path(path).read_text('utf-8'))
    except FileNotFoundError:
        raise ValueError('the worker servers file is missing') from None
    except (OSError, UnicodeError, ValueError):
        raise ValueError('the worker servers file is not readable JSON') from None
    if not isinstance(raw, dict) or set(raw) != {'servers'}:
        raise ValueError('the worker servers file must be {"servers": [...]}')
    rows = raw['servers']
    if not isinstance(rows, list) or not 1 <= len(rows) <= 8:
        raise ValueError('servers must list 1 to 8 servers')
    entries, names, urls = [], set(), set()
    for row in rows:
        if not isinstance(row, dict) or set(row) != {'name', 'url', 'key_file'}:
            raise ValueError('each server needs name, url and key_file')
        name, url, key_file = row['name'], _url(row['url']), row['key_file']
        if not isinstance(name, str) or not NAME.match(name):
            raise ValueError('a server name must be 1 to 20 of a-z, 0-9 and -')
        if name in names or url in urls:
            raise ValueError('each server needs its own name and address')
        if not isinstance(key_file, str) or not key_file:
            raise ValueError('each server needs a key_file')
        key_path = Path(key_file)
        if not key_path.is_absolute():
            key_path = Path(path).parent / key_path
        entries.append(ServerEntry(name, url, key_path))
        names.add(name)
        urls.add(url)
    return tuple(entries)


@dataclass(frozen=True)
class RemoteSettings:
    state_dir: Path
    models_dir: Path
    servers: tuple
    speech: asr.Choice = field(default_factory=asr.Choice)
    cloud: cloud_asr.Settings | None = None
    timeout: float = DEFAULT_TIMEOUT_S
    idle_seconds: float = IDLE_POLL_SECONDS

    @classmethod
    def from_env(cls, env=None):
        env = os.environ if env is None else env
        path = env.get(SERVERS_ENV)
        if not path:
            return None
        if not env.get(MODELS_ENV):
            raise SystemExit('Missing settings: ' + MODELS_ENV)
        try:
            servers = load_servers(path)
            speech = asr.Choice.from_env(env)
            cloud = cloud_asr.Settings.from_env(env)
            relay = (env.get('RECAP_STT_RELAY') or 'off').strip().lower()
            if relay not in ('', 'off'):
                raise ValueError('RECAP_STT_RELAY is not supported with ' + SERVERS_ENV)
            timeout = DEFAULT_TIMEOUT_S
            if env.get(TIMEOUT_ENV):
                timeout = float(env[TIMEOUT_ENV])
                if not math.isfinite(timeout) or not 0 < timeout <= 600:
                    raise ValueError(TIMEOUT_ENV + ' must be a number of seconds from 0 to 600')
        except (OSError, ValueError) as error:
            raise SystemExit('Bad settings: %s' % error) from None
        return cls(Path(env.get(STATE_ENV) or DEFAULT_STATE_DIR), Path(env[MODELS_ENV]), servers,
                   speech, cloud, timeout, IDLE_POLL_SECONDS)


class _TagFilter(logging.Filter):
    def filter(self, record):
        if not hasattr(record, 'server'):
            record.server = SERVER_CONTEXT.get() or '-'
        return True


class _OnlyServerFilter(logging.Filter):
    def __init__(self, name):
        super().__init__()
        self.server_name = name

    def filter(self, record):
        if not hasattr(record, 'server'):
            record.server = SERVER_CONTEXT.get() or '-'
        return record.server == self.server_name


def setup_logging(settings, *, files=True):
    root = logging.getLogger()
    root.setLevel(logging.INFO)
    for handler in list(root.handlers):
        if getattr(handler, '_recap_worker_log', False):
            root.removeHandler(handler)
            handler.close()
    formatter = logging.Formatter('%(levelname)s %(name)s server=%(server)s %(message)s')
    stream = logging.StreamHandler()
    stream.setFormatter(formatter)
    stream.addFilter(_TagFilter())
    stream._recap_worker_log = True
    root.addHandler(stream)
    if files:
        for entry in settings.servers:
            directory = Path(settings.state_dir) / entry.name / 'logs'
            directory.mkdir(parents=True, exist_ok=True, mode=0o700)
            handler = logging.FileHandler(directory / 'worker.log', encoding='utf-8')
            handler.setFormatter(formatter)
            handler.addFilter(_TagFilter())
            handler.addFilter(_OnlyServerFilter(entry.name))
            handler._recap_worker_log = True
            root.addHandler(handler)


@dataclass(frozen=True)
class RemoteJob:
    job_id: str
    account_id: str
    segment_uid: str = ''
    upload_id: str = ''
    generation: int = 0
    kind: str = 'process'


@dataclass(frozen=True)
class RemoteSegment:
    start_ms: int
    end_ms: int
    sha256: str
    bytes: int
    forget_revision: int
    forgotten: tuple = ()
    private: tuple = ()
    chunks: tuple = ()


def _job_from(value):
    if not isinstance(value, dict):
        raise ServerError('malformed')
    job_id, account_id = value.get('job_id'), value.get('account_id')
    segment_uid, upload_id = value.get('segment_uid'), value.get('upload_id')
    generation, kind = value.get('generation'), value.get('kind')
    if (not isinstance(job_id, str) or not UID.match(job_id) or not isinstance(account_id, str) or not UID.match(account_id)
            or not isinstance(segment_uid, str) or not segment_uid or len(segment_uid) > 128
            or not isinstance(upload_id, str) or not upload_id or len(upload_id) > 128
            or type(generation) is not int or generation < 0 or kind not in ('process', 'improve')):
        raise ServerError('malformed')
    return RemoteJob(job_id, account_id, segment_uid, upload_id, generation, kind)


def _segment_from(value):
    if not isinstance(value, dict):
        raise ServerError('malformed')
    try:
        start_ms, end_ms = value['start_ms'], value['end_ms']
        digest, size, revision = value['sha256'], value['bytes'], value['forget_revision']
        forgotten, private = value['forgotten'], value['private']
    except KeyError:
        raise ServerError('malformed') from None
    if (type(start_ms) is not int or type(end_ms) is not int or start_ms > end_ms
            or not isinstance(digest, str) or not HEX64.match(digest)
            or type(size) is not int or size < 0 or type(revision) is not int):
        raise ServerError('malformed')
    if not isinstance(forgotten, list) or not isinstance(private, list):
        raise ServerError('malformed')
    def ranges(rows):
        out = []
        for row in rows:
            if (not isinstance(row, list) or len(row) != 2 or type(row[0]) is not int or type(row[1]) is not int
                    or row[0] > row[1]):
                raise ServerError('malformed')
            out.append((row[0], row[1]))
        return tuple(out)
    return RemoteSegment(start_ms, end_ms, digest, size, revision, ranges(forgotten), ranges(private))


class RemoteServer:
    """One configured server: its own address, key file, HTTP client and state folder. Nothing is shared."""

    def __init__(self, entry, state_dir, timeout):
        self.name = entry.name
        self._base_url = entry.url
        self._key_file = Path(entry.key_file)
        self._timeout = timeout
        root = Path(state_dir) / entry.name
        self.root = root
        self.tmp = root / 'tmp'
        self.cache = root / 'cache'
        self.voices = root / 'voices'
        self.logs = root / 'logs'
        self.hf = self.cache / 'hf'
        for directory in (root, self.tmp, self.cache, self.voices, self.logs, self.hf):
            directory.mkdir(parents=True, exist_ok=True, mode=0o700)
        self._client = httpx.Client(base_url=entry.url, timeout=httpx.Timeout(timeout),
                                    follow_redirects=False, trust_env=False)

    def close(self):
        self._client.close()

    def __repr__(self):
        return f'RemoteServer({self.name!r})'

    def _read_key(self):
        try:
            value = self._key_file.read_text('ascii').strip()
        except (OSError, UnicodeError):
            raise ServerError('unavailable') from None
        if not value or any(ch.isspace() for ch in value):
            raise ServerError('unavailable')
        return value

    def _code(self, response):
        try:
            value = response.json()
        except ValueError:
            return None
        code = value.get('error') if isinstance(value, dict) else None
        return code if isinstance(code, str) and SAFE_CODE.match(code) else None

    def _request(self, method, path, *, payload=None, expected=(200,)):
        headers = {'Authorization': 'Bearer ' + self._read_key(), 'Accept': 'application/json'}
        try:
            response = self._client.request(method, path, json=payload, headers=headers)
        except httpx.TimeoutException:
            raise ServerError('slow') from None
        except httpx.HTTPError:
            raise ServerError('unreachable') from None
        status = response.status_code
        if status in (401, 403):
            raise ServerError('unauthorized', status=status)
        if status == 404:
            raise ServerError('not-found', status=404, code=self._code(response))
        if status >= 500:
            raise ServerError('server', status=status, code=self._code(response))
        if status not in expected:
            raise ServerError('refused', status=status, code=self._code(response))
        return response

    def _json(self, response):
        try:
            return response.json()
        except ValueError:
            raise ServerError('malformed') from None

    def _job_path(self, job, leaf):
        return '/v1/worker/jobs/' + urllib.parse.quote(job.job_id, safe='') + '/' + leaf

    def state(self, action):
        data = self._json(self._request('POST', '/v1/worker/state', payload={'action': action}))
        if not isinstance(data, dict):
            raise ServerError('malformed')
        return data

    def claim(self):
        data = self._json(self._request('POST', '/v1/worker/claim', payload={}))
        if not isinstance(data, dict) or 'job' not in data:
            raise ServerError('malformed')
        return None if data['job'] is None else _job_from(data['job'])

    def input(self, job):
        data = self._json(self._request('POST', self._job_path(job, 'input'), payload={'account_id': job.account_id}))
        if not isinstance(data, dict) or not isinstance(data.get('state'), str):
            raise ServerError('malformed')
        state = data['state']
        if state != 'running':
            return state, None
        return state, _segment_from(data.get('segment'))

    def audio(self, job):
        response = self._request('POST', self._job_path(job, 'audio'), payload={'account_id': job.account_id})
        return response.content

    def renew(self, job):
        data = self._json(self._request('POST', self._job_path(job, 'renew'), payload={'account_id': job.account_id}))
        if not isinstance(data, dict) or 'state' not in data:
            raise ServerError('malformed')
        state = data['state']
        if state is not None and not isinstance(state, str):
            raise ServerError('malformed')
        return state

    def load_speech(self, job, fingerprint):
        data = self._json(self._request('POST', self._job_path(job, 'speech'),
                                        payload={'account_id': job.account_id, 'action': 'load', 'fingerprint': fingerprint}))
        if not isinstance(data, dict) or 'body' not in data:
            raise ServerError('malformed')
        if data['body'] is None:
            return None
        if not isinstance(data['body'], str):
            raise ServerError('malformed')
        try:
            return base64.b64decode(data['body'], validate=True)
        except (ValueError, binascii.Error):
            raise ServerError('malformed') from None

    def save_speech(self, job, fingerprint, body):
        self._request('POST', self._job_path(job, 'speech'),
                      payload={'account_id': job.account_id, 'action': 'save', 'fingerprint': fingerprint,
                               'body': base64.b64encode(body).decode('ascii')})

    def complete(self, job, body):
        data = self._json(self._request('POST', self._job_path(job, 'complete'),
                                        payload={'account_id': job.account_id, 'body': body}))
        if not isinstance(data, dict) or not isinstance(data.get('stored'), bool):
            raise ServerError('malformed')
        return data['stored']

    def fail(self, job, kind, code=None):
        payload = {'account_id': job.account_id, 'kind': kind}
        if code is not None:
            payload['code'] = code
        self._request('POST', self._job_path(job, 'fail'), payload=payload)

    def needs_recover(self):
        return (self.root / 'recover').is_file()

    def mark_recover(self):
        try:
            (self.root / 'recover').write_text('', encoding='ascii')
        except OSError:
            pass

    def clear_recover(self):
        try:
            (self.root / 'recover').unlink()
        except OSError:
            pass

    @contextlib.contextmanager
    def log_context(self):
        token = SERVER_CONTEXT.set(self.name)
        try:
            yield
        finally:
            SERVER_CONTEXT.reset(token)

    @contextlib.contextmanager
    def scratch(self):
        saved = {name: os.environ.get(name) for name in ('TMPDIR', 'XDG_CACHE_HOME', 'HF_HOME')}
        previous_tempdir = tempfile.tempdir
        os.environ['TMPDIR'] = str(self.tmp)
        os.environ['XDG_CACHE_HOME'] = str(self.cache)
        os.environ['HF_HOME'] = str(self.hf)
        tempfile.tempdir = str(self.tmp)
        try:
            yield
        finally:
            tempfile.tempdir = previous_tempdir
            for name, value in saved.items():
                if value is None:
                    os.environ.pop(name, None)
                else:
                    os.environ[name] = value


def _rss_bytes():
    try:
        with open('/proc/self/status') as f:
            for line in f:
                if line.startswith('VmRSS:'):
                    return int(line.split()[1]) * 1024
    except OSError:
        pass
    return 0


class RemoteRunner:
    """The child-side loop: claims in priority order and runs one job at a time against its own server."""

    def __init__(self, settings, *, servers=None, speech_loader=None, voice_loader=None, clock=time.monotonic,
                 sleep=time.sleep, rss=_rss_bytes, report=None):
        self.settings = settings
        self.servers = tuple(servers) if servers is not None else tuple(
            RemoteServer(entry, settings.state_dir, settings.timeout) for entry in settings.servers)
        self.clock = clock
        self.sleep = sleep
        self.rss = rss
        self.report = report or (lambda *message: None)
        self.speech_loader = speech_loader or self._default_speech_loader()
        self.voice_loader = voice_loader or (lambda: diarize.load(settings.models_dir))
        self.restart_requested = False
        self.stage_rss = {}
        self._started = {server.name: False for server in self.servers}
        self._down_until = {}
        self._failures = {}
        self._condition = {}

    def close(self):
        for server in self.servers:
            server.close()

    def _default_speech_loader(self):
        def load_local():
            return asr.load(self.settings.models_dir, self.settings.speech)
        if self.settings.cloud is None:
            return load_local
        return cloud_asr.loader(load_local, self.settings.cloud, data_dir=None)

    def _down(self, server, error):
        name = server.name
        condition = 'refused the key' if error.kind == 'unauthorized' else error.kind
        if self._condition.get(name) != condition:
            LOG.warning('server %s unavailable (%s); asking the next server', name, condition)
            self._condition[name] = condition
        self._failures[name] = self._failures.get(name, 0) + 1
        delay = min(DOWN_FIRST_S * (2 ** min(self._failures[name] - 1, 10)), DOWN_MAX_S)
        self._down_until[name] = self.clock() + delay

    def _up(self, server):
        name = server.name
        if self._condition.get(name) is not None:
            LOG.info('server %s is available again', name)
        self._condition[name] = None
        self._failures[name] = 0
        self._down_until[name] = 0.0

    def claim_next(self):
        now = self.clock()
        for server in self.servers:
            if now < self._down_until.get(server.name, 0.0):
                continue
            with server.log_context():
                try:
                    if server.needs_recover():
                        server.state('recover')
                        server.clear_recover()
                    if not self._started[server.name]:
                        server.state('start')
                        self._started[server.name] = True
                    try:
                        job = server.claim()
                    except ServerError:
                        # The claim may have committed before its reply was lost; recover it when the server answers.
                        server.mark_recover()
                        raise
                except ServerError as error:
                    self._down(server, error)
                    continue
                self._up(server)
                if job is not None:
                    return server, job
        return None

    def _fail(self, server, job, kind, code=None):
        outcome = {'audio': 'audio', 'fail': 'clock-mismatch', 'other': 'other'}[kind]
        try:
            server.fail(job, kind, code)
        except ServerError as error:
            LOG.warning('server %s: failure for job %s not stored (%s)', server.name, job.job_id, error.kind)
            server.mark_recover()
            self._down(server, error)
            return 'lost'
        return outcome

    def _server_problem(self, server, job, error):
        if error.kind == 'not-found':
            return 'dropped'
        if error.kind == 'refused' and error.code == 'not-running':
            return 'dropped'
        if error.kind == 'refused' and error.code in ('stale-generation', 'segment-unreadable'):
            return self._fail(server, job, 'other')
        if error.kind == 'server' and error.code == 'key-unavailable':
            raise WorkerFailure('key unavailable')
        LOG.warning('server %s: job %s lost its reply (%s); will recover the job when the server answers',
                    server.name, job.job_id, error.kind)
        self._down(server, error)
        server.mark_recover()
        return 'lost'

    def _stage(self, name, loader, use):
        try:
            model = loader()
        except MemoryError:
            raise WorkerFailure('memory') from None
        except Exception as error:
            kind = error.kind if isinstance(error, cloud_asr.LocalLoadFailed) else type(error).__name__
            raise WorkerFailure('model load: ' + kind) from None
        try:
            try:
                out = use(model)
                return model.stamp, out
            except opuslog.AudioError:
                raise
            except MemoryError:
                raise WorkerFailure('memory') from None
            except cloud_asr.LocalLoadFailed as error:
                raise WorkerFailure('model load: ' + error.kind) from None
        finally:
            model.release()
            del model
            gc.collect()
            self._check_rss(name)

    def _check_rss(self, stage):
        value = self.rss()
        self.stage_rss[stage] = value
        if value > RSS_RESTART_BYTES:
            self.restart_requested = True

    def _speech(self, server, job, segment, decoded, forgotten, private):
        from . import worker
        fingerprint = worker.speech_fingerprint(segment)
        saved = server.load_speech(job, fingerprint)
        if saved is not None:
            out = worker.decode_speech(saved)
            if out is not None:
                LOG.info('job %s: speech reused from an earlier run', job.job_id)
                return out
        stt, pieces = self._stage('speech', self.speech_loader,
                                  lambda model: asr.transcribe(model, decoded, forgotten, private=private))
        try:
            server.save_speech(job, fingerprint, worker.encode_speech(stt, pieces))
        except ServerError as error:
            LOG.warning('job %s: speech not saved (%s)', job.job_id, error.kind)
        return stt, pieces

    def _process(self, server, job):
        compute_started = time.monotonic()
        try:
            state, segment = server.input(job)
        except ServerError as error:
            return self._server_problem(server, job, error)
        if state != 'running' or segment is None:
            return 'dropped'
        try:
            audio = server.audio(job)
        except ServerError as error:
            if error.kind == 'refused' and error.code in ('audio-unreadable', 'audio-too-large'):
                return self._fail(server, job, 'audio', 'audio-unreadable')
            return self._server_problem(server, job, error)
        if len(audio) != segment.bytes or hashlib.sha256(audio).hexdigest() != segment.sha256:
            return self._fail(server, job, 'audio', 'audio-unreadable')
        forgotten = [opuslog.Range(int(a), int(b)) for a, b in segment.forgotten]
        private = [opuslog.Range(int(a), int(b)) for a, b in segment.private]
        try:
            decoded = opuslog.decode(audio, forgotten=forgotten, start_ms=segment.start_ms, end_ms=segment.end_ms)
            del audio
            self._check_rss('decode')
            result.check_clock(decoded, start_ms=segment.start_ms, end_ms=segment.end_ms)
        except opuslog.AudioError as error:
            return self._fail(server, job, 'audio', getattr(error, 'code', 'audio-unreadable'))
        except result.ClockMismatch:
            return self._fail(server, job, 'fail', 'clock-mismatch')
        except opuslog.SpanExceeded:
            return self._fail(server, job, 'fail', 'clock-mismatch')
        except MemoryError:
            raise WorkerFailure('memory') from None
        try:
            stt, pieces = self._speech(server, job, segment, decoded, forgotten, private)
        except ServerError as error:
            return self._server_problem(server, job, error)
        voices, batches = self._stage('voices', self.voice_loader,
                                      lambda model: diarize.diarize(model, decoded, forgotten))
        body = result.build(job=job, segment=segment, decoded=decoded, stt=stt, pieces=pieces,
                            diarization=voices, batches=batches, naming=None,
                            compute_seconds=time.monotonic() - compute_started,
                            server_time_ms=int(time.time() * 1000))
        decoded = None
        result.validate(body)
        try:
            stored = server.complete(job, body)
        except ServerError as error:
            if error.kind == 'refused' and error.code == 'invalid':
                return self._fail(server, job, 'other')
            return self._server_problem(server, job, error)
        return 'done' if stored else 'dropped'

    def run_job(self, server, job):
        with server.log_context():
            started = time.monotonic()
            with server.scratch():
                try:
                    outcome = self._process(server, job)
                except WorkerFailure:
                    raise
                except MemoryError:
                    raise WorkerFailure('memory') from None
                except Exception as error:
                    LOG.warning('job %s failed: %s', job.job_id, type(error).__name__)
                    outcome = self._fail(server, job, 'other')
            LOG.info('job %s: %s in %.1f s', job.job_id, outcome, time.monotonic() - started)
            return outcome

    def serve(self, *, should_stop=lambda: False):
        while not should_stop():
            if self.restart_requested:
                return EXIT_RESTART
            try:
                found = self.claim_next()
            except Exception as error:  # noqa: BLE001 - a client bug must not spin or lose the loop
                LOG.warning('claim failed: %s', type(error).__name__)
                found = None
                self.sleep(self.settings.idle_seconds)
                continue
            if found is None:
                self.sleep(self.settings.idle_seconds)
                continue
            server, job = found
            with server.log_context():
                self.report(('job', server.name, job.account_id, job.job_id))
                try:
                    outcome = self.run_job(server, job)
                except WorkerFailure as error:
                    LOG.warning('worker failure on job %s: %s', job.job_id, error.kind)
                    self.report(('worker-failure', server.name, error.kind))
                    return EXIT_WORKER_FAILURE
                finally:
                    gc.collect()
                self.report(('end', server.name, job.job_id, outcome))
        return 0


def child_setup(*, nice=os.nice, environ=os.environ):
    threads = str(asr.INTRA_OP_THREADS)
    for name in ('OMP_NUM_THREADS', 'OPENBLAS_NUM_THREADS', 'MKL_NUM_THREADS',
                 'ORT_INTRA_OP_NUM_THREADS', 'ORT_INTER_OP_NUM_THREADS'):
        environ[name] = threads if name != 'ORT_INTER_OP_NUM_THREADS' else '1'
    current = nice(0)
    if current < NICE:
        nice(NICE - current)


class ProcessChild:
    def __init__(self, settings):
        import multiprocessing
        context = multiprocessing.get_context('spawn')
        self._parent, child = context.Pipe(duplex=False)
        self._process = context.Process(target=_child_main, args=(settings, child), daemon=True)
        self._process.start()
        child.close()

    def messages(self):
        out = []
        try:
            while self._parent.poll():
                out.append(self._parent.recv())
        except (EOFError, OSError):
            pass
        return out

    def alive(self):
        return self._process.is_alive()

    @property
    def exitcode(self):
        return self._process.exitcode

    def kill(self):
        self._process.kill()
        self._process.join(10)


def _child_main(settings, channel):
    child_setup()
    setup_logging(settings)
    runner = RemoteRunner(settings, report=channel.send)
    sys.exit(runner.serve())


class RemoteSupervisor:
    """Parent process: no models. Watches the job runner, renews its lease, restarts it and records failures."""

    def __init__(self, settings, *, spawn, clock, clients=None, wall_ms=JOB_WALL_MS, heartbeat_ms=HEARTBEAT_MS):
        self.settings = settings
        self.order = [entry.name for entry in settings.servers]
        self.clients = clients if clients is not None else {
            entry.name: RemoteServer(entry, settings.state_dir, settings.timeout) for entry in settings.servers}
        self.spawn = spawn
        self.clock = clock
        self.wall_ms = wall_ms
        self.heartbeat_ms = heartbeat_ms
        self.child = None
        self.job = None  # (server_name, account_id, job_id)
        self.job_started = None
        self.last_heartbeat = None
        self.deaths = {}
        self.failure = None
        self.paused_servers = set()
        self._heartbeat_conditions = {}

    def close(self):
        for client in self.clients.values():
            client.close()

    def start(self):
        pass

    def _recover(self, name, action='stop'):
        client = self.clients[name]
        with client.log_context():
            try:
                client.state(action)
                if action == 'recover':
                    client.clear_recover()
            except ServerError as error:
                LOG.warning('server %s: recovery not completed (%s)', name, error.kind)
                client.mark_recover()

    def _fail_job(self, server, account_id, job_id, kind, code=None):
        client = self.clients[server]
        with client.log_context():
            try:
                client.fail(RemoteJob(job_id=job_id, account_id=account_id), kind, code)
            except ServerError as error:
                LOG.warning('server %s: failure for job %s not stored (%s)', server, job_id, error.kind)
                client.mark_recover()

    def _healthy(self, name):
        client = self.clients[name]
        with client.log_context():
            try:
                client.state('healthy')
            except ServerError as error:
                LOG.warning('server %s: healthy not recorded (%s)', name, error.kind)
        self.paused_servers.discard(name)

    def _message(self, message):
        kind = message[0] if message else None
        if kind == 'job' and len(message) == 4:
            _, server, account_id, job_id = message
            self.job = (server, account_id, job_id)
            self.job_started = self.clock.now_ms()
        elif kind == 'end' and len(message) == 4:
            _, server, job_id, outcome = message
            if self.job is not None and self.job[2] == job_id:
                self.job = self.job_started = None
            self.deaths.pop((server, job_id), None)
            if server in self.paused_servers:
                self._healthy(server)
        elif kind == 'worker-failure' and len(message) == 3:
            _, server, failure = message
            self.failure = (server, failure)

    def _child_gone(self, code):
        held, failure = self.job, self.failure
        worker_failure = code not in (0, EXIT_RESTART)
        signal_death = code is not None and code < 0
        server = failure[0] if failure else (held[0] if held else None)
        if held is not None and signal_death:
            key = (held[0], held[2])
            self.deaths[key] = self.deaths.get(key, 0) + 1
            if self.deaths[key] >= 2:
                LOG.warning('job %s: the runner died under it again; charged', held[2])
                self._fail_job(held[0], held[1], held[2], 'other')
        elif held is not None:
            self.deaths.pop((held[0], held[2]), None)
        self.child = None
        self.job = self.job_started = None
        self.failure = None
        self.last_heartbeat = None
        if held is not None:
            self._recover(held[0], 'stop')
        elif worker_failure:
            for name in self.order:
                self.clients[name].mark_recover()
        if worker_failure:
            targets = [server] if server is not None else list(self.order)
            for name in targets:
                client = self.clients[name]
                with client.log_context():
                    try:
                        client.state('failed')
                        self.paused_servers.add(name)
                    except ServerError as error:
                        LOG.warning('server %s: worker failure not recorded (%s)', name, error.kind)

    def _heartbeat(self):
        now = self.clock.now_ms()
        self.last_heartbeat = now
        active = self.job
        skip = None
        if active is not None:
            server, account_id, job_id = active
            skip = server
            client = self.clients[server]
            with client.log_context():
                try:
                    state = client.renew(RemoteJob(job_id=job_id, account_id=account_id))
                except ServerError as error:
                    LOG.warning('server %s did not renew job %s (%s); runner stopped', server, job_id, error.kind)
                    client.mark_recover()
                    if self.child is not None:
                        self.child.kill()
                        self.child = None
                    self.job = self.job_started = None
                    active = None
                else:
                    if state in STOP_STATES:
                        LOG.info('job %s is %s; runner stopped', job_id, state or 'gone')
                        if self.child is not None:
                            self.child.kill()
                            self.child = None
                        self.job = self.job_started = None
                        active = None
                        self.deaths.pop((server, job_id), None)
                        self._recover(server, 'stop')
        for name in self.order:
            if name == skip:
                continue
            client = self.clients[name]
            with client.log_context():
                try:
                    client.state('heartbeat')
                except ServerError as error:
                    if self._heartbeat_conditions.get(name) != error.kind:
                        LOG.warning('server %s: heartbeat not recorded (%s)', name, error.kind)
                        self._heartbeat_conditions[name] = error.kind
                else:
                    self._heartbeat_conditions.pop(name, None)

    def tick(self):
        if self.child is None:
            self.child = self.spawn()
        if self.child is not None:
            for message in self.child.messages():
                self._message(message)
            if not self.child.alive():
                self._child_gone(self.child.exitcode)
            elif self.job is not None and self.clock.now_ms() - self.job_started >= self.wall_ms:
                server, account_id, job_id = self.job
                self.child.kill()
                self.child = None
                self.job = self.job_started = None
                self.last_heartbeat = None
                LOG.warning('job %s passed the wall limit; runner killed', job_id)
                self._fail_job(server, account_id, job_id, 'other')
                self.deaths.pop((server, job_id), None)
            elif self.last_heartbeat is None or self.clock.now_ms() - self.last_heartbeat >= self.heartbeat_ms:
                self._heartbeat()

    def shutdown(self):
        if self.child is not None:
            self.child.kill()
            self.child = None
        self.job = self.job_started = None
        self.last_heartbeat = None
        for name in self.order:
            client = self.clients[name]
            with client.log_context():
                try:
                    client.state('stop')
                    client.clear_recover()
                except ServerError as error:
                    LOG.warning('server %s: shutdown recovery not completed (%s)', name, error.kind)
                    client.mark_recover()


def main(argv=None):
    settings = RemoteSettings.from_env()
    if settings is None:
        raise SystemExit('Bad settings: missing ' + SERVERS_ENV)
    setup_logging(settings)
    from ..clock import SYSTEM
    supervisor = RemoteSupervisor(settings, spawn=lambda: ProcessChild(settings), clock=SYSTEM)
    stopping = []
    for sig in (signal.SIGTERM, signal.SIGINT):
        signal.signal(sig, lambda *_: stopping.append(True))
    supervisor.start()
    try:
        while not stopping:
            supervisor.tick()
            time.sleep(TICK_SECONDS)
    finally:
        supervisor.shutdown()
        supervisor.close()
    return 0