"""The worker (contract 2.4, 3 and 8): real SQLite file and real `BEGIN IMMEDIATE` transactions, real `.opuslog`
bytes decoded with libopus; fakes for tracks 1.2/1.3 (queue and store), the models, the clock and the child process.
"""
import ast
import base64
import gc
import hashlib
import re
import sqlite3
import uuid
import weakref
from dataclasses import replace
from pathlib import Path

import pytest

from recap_server import db
from recap_server.config import MIB, MINUTE_MS
from recap_server.processing import opuslog as o
from recap_server.processing import asr, diarize, result, tiering, worker
from recap_server.processing.asr import Token
from recap_server.processing.result import DiarizationStamp, SttStamp
from test_processing_opuslog import PACKETS

T0 = 1_763_820_000_000
ACCOUNT = str(uuid.UUID(int=1))
OTHER = str(uuid.UUID(int=2))
PACKAGE = Path(worker.__file__).resolve().parent


class Clock:
    def __init__(self, now=T0 + 3_600_000):
        self.now = now

    def now_ms(self):
        return self.now

    def advance(self, ms):
        self.now += ms


@pytest.fixture
def db_path(tmp_path):
    path = tmp_path / 'recap-server.sqlite'
    conn = db.connect(path, create=True)
    conn.execute('CREATE TABLE processing_worker_state (one INTEGER PRIMARY KEY CHECK (one = 1), last_account TEXT, '
                 'heartbeat_at INTEGER, paused_until INTEGER, consecutive_failures INTEGER NOT NULL DEFAULT 0) STRICT')
    conn.execute('INSERT INTO processing_worker_state(one) VALUES (1)')
    conn.close()
    return path


def write_lock_free(path):
    """True when no transaction holds the database's write lock (a second writer gets it at once)."""
    conn = sqlite3.connect(path, timeout=0, isolation_level=None)
    try:
        conn.execute('BEGIN IMMEDIATE')
        conn.execute('ROLLBACK')
        return True
    except sqlite3.OperationalError:
        return False
    finally:
        conn.close()


def opuslog_bytes(frames=150, start=T0):
    records = [o.Record(start + i * 20, i, i, 1, o.SOURCE_LIVE, PACKETS[i % len(PACKETS)]) for i in range(frames)]
    return o.encode_file(start, records)


class Key:
    """Stands in for an account's data key, so a test can see it is dropped after the job."""

    def __init__(self, account_id):
        self.account_id = account_id


class FakeBackend(worker.Backend):
    """Tracks 1.3 and 1.2 as the worker sees them. Every queue call must run inside a BEGIN IMMEDIATE transaction."""

    def __init__(self, db_path, audio=None, chunk_bytes=1 * MIB):
        self.db_path = db_path
        self.jobs = {}
        self.calls = []
        self.audio = {}
        self.segments = {}
        self.sealed = {}
        self.chunk_bytes = chunk_bytes
        self.complete_answer = True
        self.keys = []
        self.speech = {}  # job_id -> (fingerprint, sealed speech stage), what processing_speech holds

    def add_job(self, account_id=ACCOUNT, data=None, kind='process', **segment):
        data = opuslog_bytes() if data is None else data
        job = worker.Job(str(uuid.uuid4()), account_id, str(uuid.uuid4()), str(uuid.uuid4()), 0, kind)
        self.jobs[job.job_id] = {'job': job, 'state': 'queued'}
        chunks = []
        for index in range(0, max(1, -(-len(data) // self.chunk_bytes))):
            piece = data[index * self.chunk_bytes:(index + 1) * self.chunk_bytes]
            file = 'audio/%s/0/%d.rcp' % (job.segment_uid, index)
            self.audio[(account_id, file)] = piece
            chunks.append(worker.ChunkRef(index, file, 'local', len(piece), hashlib.sha256(piece).hexdigest()))
        try:
            seg = o.decode(data)
        except o.AudioError:
            seg = None
        values = dict(start_ms=T0, end_ms=seg.consumed_through_ms if seg else T0 + 20, sha256=hashlib.sha256(data).hexdigest(),
                      bytes=len(data), forget_revision=3, forgotten=[], chunks=chunks)
        values.update(segment)
        self.segments[(account_id, job.segment_uid)] = worker.SegmentInput(**values)
        return job

    def _txn(self, conn, name):
        assert conn.in_transaction, name + ' outside a transaction'
        assert not write_lock_free(self.db_path), name + ' without the write lock (BEGIN IMMEDIATE)'
        self.calls.append(name)

    def state(self, job):
        return self.jobs[job.job_id]['state']

    def claim(self, conn, now):
        self._txn(conn, 'claim')
        for entry in self.jobs.values():
            if entry['state'] == 'queued':
                entry['state'] = 'running'
                return entry['job']
        return None

    def renew(self, conn, account_id, job_id, now):
        self._txn(conn, 'renew')
        assert self.jobs[job_id]['job'].account_id == account_id
        self.jobs[job_id]['renewed'] = now
        return self.jobs[job_id]['state']  # as queue.renew_lease: the job's state after the renewal

    def complete(self, conn, account_id, job_id, sealed_body, now):
        self._txn(conn, 'complete')
        entry = self.jobs[job_id]
        assert entry['job'].account_id == account_id
        if not self.complete_answer or entry['state'] != 'running':
            return False
        entry['state'] = 'done'
        self.sealed[job_id] = sealed_body
        self.speech.pop(job_id, None)  # store_result: the job's end drops its saved speech (queue._move)
        return True

    def audio_failure(self, conn, account_id, job_id, code, now):
        self._txn(conn, 'audio_failure:' + code)
        self.jobs[job_id]['state'] = 'retry'  # queued again, with not_before later
        return 'queued'

    def other_failure(self, conn, account_id, job_id, now):
        self._txn(conn, 'other_failure')
        self.jobs[job_id]['state'] = 'retry'  # queued again, with not_before later
        return 'queued'

    def fail(self, conn, account_id, job_id, code, now):
        self._txn(conn, 'fail:' + code)
        self.jobs[job_id]['state'] = 'failed'
        return 'failed'

    def recover_running(self, conn, now, *, charge):
        self._txn(conn, 'recover:%s' % charge)
        out = []
        for entry in self.jobs.values():
            if entry['state'] == 'running':
                entry['state'] = 'queued'
                out.append(entry['job'].job_id)
        return out

    def account_key(self, conn, account_id):
        key = Key(account_id)
        self.keys.append(weakref.ref(key))
        return key

    def segment_input(self, conn, key, account_id, segment_uid, generation):
        assert key.account_id == account_id
        return self.segments[(account_id, segment_uid)]

    def read_chunk(self, key, account_id, relative):
        assert key.account_id == account_id
        self.calls.append('read')
        return self.audio[(account_id, relative)]

    def open_chunk(self, key, account_id, relative, token):
        assert key.account_id == account_id
        self.calls.append('open')
        return base64.b64decode(token[len(b'gAAAAA'):])

    def seal_result(self, key, account_id, job_id, body):
        assert key.account_id == account_id
        return b'sealed:' + body

    def save_speech(self, conn, key, account_id, job_id, fingerprint, body, now):
        self._txn(conn, 'save_speech')
        assert key.account_id == account_id and self.jobs[job_id]['job'].account_id == account_id
        if self.jobs[job_id]['state'] == 'running':
            self.speech[job_id] = (fingerprint, b'sealed:' + body)

    def load_speech(self, conn, key, account_id, job_id, fingerprint):
        assert key.account_id == account_id
        saved = self.speech.get(job_id)
        if saved is None or saved[0] != fingerprint:
            return None
        return saved[1][len(b'sealed:'):]


class Models:
    """Fake models that check the worker's hard rules while they run."""

    def __init__(self, db_path, *, speech_tokens=None, turns=None, fail_load=None, fail_use=None):
        self.db_path = db_path
        self.windows = []  # samples per model call: one call per phone span
        self.loaded = 0
        self.max_loaded = 0
        self.events = []
        self.speech_tokens = speech_tokens if speech_tokens is not None else [
            Token(' We', 0.20, 0.40), Token(' sho', 0.40, 0.60), Token('uld', 0.60, 0.80), Token(' go.', 0.80, 1.10)]
        self.turns = turns if turns is not None else [('S1', 0.0, 2.0), ('S2', 1.9, 3.0)]
        self.fail_load = fail_load
        self.fail_use = fail_use

    def _work(self, name):
        assert write_lock_free(self.db_path), name + ' ran inside a database transaction'
        if self.fail_use == name:
            raise RuntimeError('model blew up')

    def _loader(self, name, make):
        def load():
            if self.fail_load == name:
                raise RuntimeError('cannot load')
            assert self.loaded == 0, 'two models loaded at once'
            self.loaded += 1
            self.max_loaded = max(self.max_loaded, self.loaded)
            self.events.append('load ' + name)
            return make()
        return load

    def speech(self):
        models = self

        class Speech:
            stamp = SttStamp('recap-server', 'parakeet-tdt-0.6b-v2', 'int8',
                             'sherpa-onnx 1.13.8; model sha256:92a10bd9c239; phone front end v1 '
                             '(TranscriptionAudio, FluidAudio 0.18.3 windows), no gate')

            def transcribe(self, samples):
                models.windows.append(len(samples))
                models._work('speech')
                assert samples.typecode == 'h' and len(samples) <= 1500 * 320, 'one phone span: at most 30 s'
                return list(models.speech_tokens)

            def release(self):
                models.loaded -= 1
                models.events.append('release speech')
        return self._loader('speech', Speech)

    def voices(self):
        models = self

        class Voices:
            stamp = DiarizationStamp('sherpa-onnx-offline', 'pyannote-segmentation-3.0',
                                     'wespeaker-resnet34-lm, phone front end v1 (FluidAudio 0.18.3 embedSpans)',
                                     'sherpa-onnx 1.13.8; model sha256:ba9876543210')

            def turns(self, samples):
                models._work('voices')
                return list(models.turns)

            def embeddings(self, samples, spans):
                models._work('voices')
                return [[1.0 if i == k else 0.0 for i in range(256)] for k, _ in enumerate(spans)]

            def release(self):
                models.loaded -= 1
                models.events.append('release voices')
        return self._loader('voices', Voices)


def runner(db_path, backend, models, clock=None, **kwargs):
    kwargs.setdefault('namer', lambda *args, **kwargs: None)
    return worker.JobRunner(db_path, backend, clock or Clock(), speech_loader=models.speech(),
                            voice_loader=models.voices(), **kwargs)


def wakes(notified):
    """A `notify` that records each wake, and whether it was asked for inside the transaction that ended the job."""
    return lambda conn, account_id, now_ms: notified.append((account_id, conn.in_transaction))


def test_a_job_produces_format_1_exactly_and_the_phone_would_apply_it(db_path):
    backend, models = FakeBackend(db_path), Models(db_path)
    job = backend.add_job()
    notified = []
    r = runner(db_path, backend, models, notify=wakes(notified))
    assert r.run_one() == 'done'
    assert backend.state(job) == 'done' and notified == [(ACCOUNT, True)]
    sealed = backend.sealed[job.job_id]
    assert sealed.startswith(b'sealed:')
    body = __import__('json').loads(sealed[len(b'sealed:'):])
    assert set(body) == {'server_time_ms', 'format', 'job_id', 'kind', 'segment_uid', 'generation', 'audio_sha256',
                         'forget_revision', 'start_ms', 'consumed_through_ms', 'frames', 'stt', 'pieces',
                         'diarization', 'batches', 'naming', 'activity', 'timing'}
    seg = backend.segments[(ACCOUNT, job.segment_uid)]
    assert body['format'] == 1 and body['job_id'] == job.job_id and body['kind'] == 'process'
    assert (body['audio_sha256'], body['forget_revision']) == (seg.sha256, 3)
    assert (body['start_ms'], body['consumed_through_ms'], body['frames']) == (T0, T0 + 150 * 20, 150)
    assert body['stt'] == {'engine': 'recap-server', 'model': 'parakeet-tdt-0.6b-v2', 'quantization': 'int8',
                           'version': 'sherpa-onnx 1.13.8; model sha256:92a10bd9c239; phone front end v1 '
                                      '(TranscriptionAudio, FluidAudio 0.18.3 windows), no gate', 'rank': 20}
    assert body['pieces'] == [{'start_ms': T0 + 200, 'end_ms': T0 + 1100, 'text': 'We should go.',
                               'words': [[T0 + 200, T0 + 400, 'We'], [T0 + 400, T0 + 800, 'should'],
                                         [T0 + 800, T0 + 1100, 'go.']]}]
    assert body['diarization']['embedding_model'] == \
        'wespeaker-resnet34-lm, phone front end v1 (FluidAudio 0.18.3 embedSpans)'
    assert body['naming'] is None
    [batch] = body['batches']
    assert (batch['batch_start_ms'], batch['through_ms']) == (T0, T0 + 3000)
    s1, s2 = batch['turns']
    assert (s1['label'], s1['start_ms'], s1['end_ms'], s1['mixed']) == ('S1', T0, T0 + 2000, False)
    assert (s2['label'], s2['start_ms'], s2['end_ms'], s2['mixed']) == ('S2', T0 + 1900, T0 + 3000, False)
    assert len(base64.b64decode(s1['embedding'])) == 512
    assert result.decode_embedding(s1['embedding'])[0] == 1.0
    assert s1['loudness_db'] < 0
    assert result.phone_check(body, upload_sha256=seg.sha256, forget_revision=3,
                              local=(T0 + 150 * 20, 150)) is None


def test_a_result_stamped_by_v3_with_silero_still_passes_every_check(db_path):
    """Results made before the v2 default (and by the v3 option) keep the same format: the stamp is provenance only
    (contract 3.3, 9), so the phone's checks and this builder's own pass them unchanged."""
    backend, models = FakeBackend(db_path), Models(db_path)
    job = backend.add_job()
    runner(db_path, backend, models).run_one()
    body = __import__('json').loads(backend.sealed[job.job_id][len(b'sealed:'):])
    old = {**body, 'stt': {'engine': 'recap-server', 'model': 'parakeet-tdt-0.6b-v3', 'quantization': 'int8',
                           'version': 'sherpa-onnx 1.13.8; model sha256:1afbe69c1ffd', 'rank': 20}}
    sha = backend.segments[(ACCOUNT, job.segment_uid)].sha256
    for b in (body, old):
        result.validate(b)
        assert result.phone_check(b, upload_sha256=sha, forget_revision=3,
                                  local=(b['consumed_through_ms'], b['frames'])) is None
    assert body['format'] == old['format'] == 1 and body['stt']['rank'] == old['stt']['rank'] == result.RANK


def test_the_phone_check_names_each_rejection(db_path):
    backend, models = FakeBackend(db_path), Models(db_path)
    job = backend.add_job()
    runner(db_path, backend, models).run_one()
    body = __import__('json').loads(backend.sealed[job.job_id][len(b'sealed:'):])
    sha = backend.segments[(ACCOUNT, job.segment_uid)].sha256
    local = (body['consumed_through_ms'], body['frames'])

    def check(b, **kw):
        args = dict(upload_sha256=sha, forget_revision=3, local=local)
        args.update(kw)
        return result.phone_check(b, **args)
    assert check({**body, 'format': 2}) == 'format-unknown'
    assert check(body, upload_sha256='0' * 64) == 'sha-mismatch'
    assert check(body, forget_revision=4) == 'forget-changed'
    assert check({**body, 'consumed_through_ms': body['consumed_through_ms'] + 20}) == 'clock-mismatch'
    assert check(body, local=(local[0], local[1] - 1)) == 'clock-mismatch'
    shifted = {**body, 'pieces': [{**body['pieces'][0], 'end_ms': body['consumed_through_ms'] + 1}]}
    assert check(shifted) == 'out-of-span'
    assert check(body, local=None) is None


def test_the_server_refuses_to_build_a_result_its_clock_disagrees_with(db_path):
    backend, models = FakeBackend(db_path), Models(db_path)
    job = backend.add_job(end_ms=T0 + 150 * 20 + 20)  # the phone's end says one more frame than this reader saw
    assert runner(db_path, backend, models).run_one() == 'clock-mismatch'
    assert backend.state(job) == 'failed'
    assert 'fail:clock-mismatch' in backend.calls
    assert models.events == [], 'no model runs for a result the phone would refuse'
    other = backend.add_job(start_ms=T0 - 1000)
    runner(db_path, backend, models).run_one()
    assert backend.state(other) == 'failed'


def test_models_load_one_after_another_and_are_released_between_stages(db_path):
    backend, models = FakeBackend(db_path), Models(db_path)
    backend.add_job()
    r = runner(db_path, backend, models)
    r.run_one()
    assert models.events == ['load speech', 'release speech', 'load voices', 'release voices']
    assert models.max_loaded == 1 and models.loaded == 0
    assert set(r.stage_rss) == {'decode', 'speech', 'voices'}


def test_every_transaction_is_short_and_immediate_and_none_wraps_model_work(db_path):
    backend, models = FakeBackend(db_path), Models(db_path)
    backend.add_job()
    runner(db_path, backend, models).run_one()
    # The fakes assert the write lock is held for every queue call and free during every model call.
    assert backend.calls[0] == 'claim' and backend.calls[-1] == 'complete'
    assert write_lock_free(db_path)


def test_memory_above_the_limit_finishes_the_job_then_restarts_before_the_next(db_path):
    backend, models = FakeBackend(db_path), Models(db_path)
    first, second = backend.add_job(), backend.add_job()
    readings = iter([100 * MIB, 2900 * MIB, 900 * MIB])
    r = runner(db_path, backend, models, rss=lambda: next(readings))
    code = r.serve(sleep=lambda s: None)
    assert code == worker.EXIT_RESTART
    assert backend.state(first) == 'done'
    assert backend.state(second) == 'queued', 'the next job waits for a fresh process'
    assert worker.RSS_RESTART_BYTES == int(2.7 * 1024 ** 3)


def test_audio_is_read_one_segment_at_a_time_under_the_64_mib_cap(db_path):
    backend, models = FakeBackend(db_path, chunk_bytes=4096), Models(db_path)
    big = backend.add_job(bytes=worker.MAX_AUDIO_BYTES + 1)
    assert runner(db_path, backend, models).run_one() == 'audio'
    assert 'audio_failure:audio-unreadable' in backend.calls and 'read' not in backend.calls
    # A manifest that understates its size still stops at the cap, chunk by chunk.
    backend.jobs[big.job_id]['state'] = 'done'
    sneaky = backend.add_job()
    seg = backend.segments[(ACCOUNT, sneaky.segment_uid)]
    huge = replace(seg.chunks[0], file='audio/%s/0/huge.rcp' % sneaky.segment_uid)
    backend.audio[(ACCOUNT, huge.file)] = b'\0' * (worker.MAX_AUDIO_BYTES + 1)
    backend.segments[(ACCOUNT, sneaky.segment_uid)] = replace(seg, chunks=[huge])
    assert runner(db_path, backend, models).run_one() == 'audio'
    assert models.events == []


def test_audio_that_does_not_match_its_sha256_is_an_audio_failure(db_path):
    backend, models = FakeBackend(db_path), Models(db_path)
    backend.add_job(sha256='0' * 64)
    assert runner(db_path, backend, models).run_one() == 'audio'
    assert backend.calls[-1] == 'audio_failure:audio-unreadable'


def test_bad_bytes_are_charged_to_the_audio_with_their_code(db_path):
    backend, models = FakeBackend(db_path), Models(db_path)
    data = opuslog_bytes()
    backend.add_job(data=b'NOTOPUS!' + data[8:])
    other_codec = bytearray(data)
    other_codec[10] = 22
    backend.add_job(data=bytes(other_codec))
    r = runner(db_path, backend, models)
    assert r.run_one() == 'audio' and r.run_one() == 'audio'
    assert [c for c in backend.calls if c.startswith('audio_failure')] == [
        'audio_failure:audio-unreadable', 'audio_failure:unsupported-codec']
    assert models.events == []


def test_a_job_waits_out_the_nightly_backups_write_lock_instead_of_failing(db_path):
    """The backup holds BEGIN IMMEDIATE for its snapshot (deploy/backup/tasks.py); at the web's 5 s the worker
    crash-looped under it, so the worker waits the lock out."""
    import threading
    import time
    from types import SimpleNamespace
    backend, models = FakeBackend(db_path), Models(db_path)
    job = backend.add_job()
    locked = threading.Event()

    def nightly_backup():
        with db.transaction(db_path):
            locked.set()
            time.sleep(0.5)

    backup = threading.Thread(target=nightly_backup)
    backup.start()
    locked.wait()
    try:
        assert runner(db_path, backend, models, busy_timeout_ms=30_000).run_one() == 'done'
    finally:
        backup.join()
    assert backend.state(job) == 'done'
    assert worker.worker_busy_timeout_ms(SimpleNamespace(busy_timeout_ms=5000)) == 10 * 60 * 1000
    assert worker.worker_busy_timeout_ms(SimpleNamespace(busy_timeout_ms=20 * 60 * 1000)) == 20 * 60 * 1000


def test_a_model_that_will_not_load_is_a_worker_failure_not_the_jobs(db_path):
    backend, models = FakeBackend(db_path), Models(db_path, fail_load='voices')
    job = backend.add_job()
    assert runner(db_path, backend, models).serve(sleep=lambda s: None) == worker.EXIT_WORKER_FAILURE
    assert backend.state(job) == 'running', 'left for the supervisor, which returns it uncharged'
    assert not [c for c in backend.calls if 'failure' in c or c.startswith('fail')]
    assert models.loaded == 0


def test_a_model_runtime_error_is_charged_to_the_job(db_path):
    backend, models = FakeBackend(db_path), Models(db_path, fail_use='speech')
    job = backend.add_job()
    assert runner(db_path, backend, models).run_one() == 'other'
    assert backend.state(job) == 'retry' and 'other_failure' in backend.calls
    assert models.loaded == 0, 'the model is released even when it fails'


def test_a_job_released_meanwhile_stores_nothing(db_path):
    backend, models = FakeBackend(db_path), Models(db_path)
    job = backend.add_job()
    backend.complete_answer = False
    notified = []
    assert runner(db_path, backend, models, notify=wakes(notified)).run_one() == 'dropped'
    assert job.job_id not in backend.sealed and notified == []


def test_the_account_key_lives_only_for_its_job(db_path):
    backend, models = FakeBackend(db_path), Models(db_path)
    backend.add_job()
    backend.add_job(account_id=OTHER)
    r = runner(db_path, backend, models)
    r.run_one()
    r.run_one()
    gc.collect()
    assert len(backend.keys) == 2 and all(ref() is None for ref in backend.keys)


def test_naming_is_null_until_track_1_5_and_its_hook_gets_only_this_account(db_path, monkeypatch):
    import importlib.util
    real = importlib.util.find_spec
    monkeypatch.setattr(importlib.util, 'find_spec',
                        lambda name, *a: None if name.endswith('processing.voices') else real(name, *a))
    assert worker.default_namer(db_path, ACCOUNT, []) is None
    seen = []

    def namer(path, account_id, batches, **kwargs):
        seen.append((account_id, len(batches)))
        return {'rule': 'match-v1', 'voices_revision': 1, 'turns': []}
    backend, models = FakeBackend(db_path), Models(db_path)
    job = backend.add_job(account_id=OTHER)
    runner(db_path, backend, models, namer=namer).run_one()
    assert seen == [(OTHER, 1)]
    assert __import__('json').loads(backend.sealed[job.job_id][7:])['naming']['rule'] == 'match-v1'


class FakeObjects:
    def __init__(self):
        self.objects = {}
        self.gets = []

    def put(self, key, data):
        self.objects[key] = bytes(data)

    def get(self, key):
        self.gets.append(key)
        return self.objects.get(key)


def test_worker_rejects_remote_audio_without_network_access(db_path):
    backend, models = FakeBackend(db_path), Models(db_path)
    job = backend.add_job()
    seg = backend.segments[(ACCOUNT, job.segment_uid)]
    chunks = []
    for chunk in seg.chunks:
        chunks.append(replace(chunk, location='remote'))
    backend.segments[(ACCOUNT, job.segment_uid)] = replace(seg, chunks=chunks)
    assert runner(db_path, backend, models).run_one() == 'audio'
    assert 'audio_failure:audio-unreadable' in backend.calls


def test_forgotten_ranges_reach_both_models_as_zeros_and_no_turn_inside_them(db_path):
    backend = FakeBackend(db_path)
    models = Models(db_path, turns=[('S1', 0.0, 3.0)])
    job = backend.add_job(forgotten=[(T0 + 1000, T0 + 2000)])
    runner(db_path, backend, models).run_one()
    body = __import__('json').loads(backend.sealed[job.job_id][7:])
    spans = [(t['start_ms'], t['end_ms']) for t in body['batches'][0]['turns']]
    assert spans == [(T0, T0 + 1000), (T0 + 2000, T0 + 3000)]


def test_child_setup_sets_thread_counts_and_nice_19():
    calls, env = [], {}

    def nice(increment):
        calls.append(increment)
        return 0
    worker.child_setup(nice=nice, environ=env)
    assert calls == [0, 19]
    threads = str(asr.INTRA_OP_THREADS)
    assert env['OMP_NUM_THREADS'] == threads and env['ORT_INTRA_OP_NUM_THREADS'] == threads
    assert env['ORT_INTER_OP_NUM_THREADS'] == '1'


def test_worker_threads_follow_compose_within_one_to_four():
    assert diarize.worker_threads({}) == 2
    assert diarize.worker_threads({'RECAP_WORKER_THREADS': '4'}) == 4
    assert diarize.worker_threads({'RECAP_WORKER_THREADS': '16'}) == 4
    assert diarize.worker_threads({'RECAP_WORKER_THREADS': '0'}) == 1
    assert diarize.worker_threads({'RECAP_WORKER_THREADS': 'many'}) == 2


# --- supervisor -----------------------------------------------------------------------------------------------------


class FakeChild:
    def __init__(self):
        self.inbox = []
        self.exit = None
        self.killed = False

    def messages(self):
        out, self.inbox = self.inbox, []
        return out

    def alive(self):
        return self.exit is None and not self.killed

    @property
    def exitcode(self):
        return self.exit

    def kill(self):
        self.killed = True


def worker_state(db_path):
    conn = db.connect(db_path)
    try:
        return conn.execute('SELECT heartbeat_at, paused_until, consecutive_failures FROM processing_worker_state').fetchone()
    finally:
        conn.close()


def supervisor(db_path, backend, clock):
    children = []

    def spawn():
        children.append(FakeChild())
        return children[-1]
    return worker.Supervisor(db_path, backend, clock, spawn), children


def test_heartbeat_every_60_s_renews_the_running_jobs_lease(db_path):
    backend, clock = FakeBackend(db_path), Clock()
    job = backend.add_job()
    backend.jobs[job.job_id]['state'] = 'running'
    sup, children = supervisor(db_path, backend, clock)
    sup.start()
    assert backend.calls == ['recover:True'], 'a job running at startup belongs to a dead worker: charged'
    assert worker_state(db_path)[0] == clock.now
    sup.tick()
    children[0].inbox.append(('job', ACCOUNT, job.job_id))
    clock.advance(59_999)
    sup.tick()
    assert 'renewed' not in backend.jobs[job.job_id]
    clock.advance(1)
    sup.tick()
    assert backend.jobs[job.job_id]['renewed'] == clock.now
    assert worker_state(db_path)[0] == clock.now


def test_the_wall_limit_kills_the_runner_and_charges_the_job(db_path):
    backend, clock = FakeBackend(db_path), Clock()
    job = backend.add_job()
    backend.jobs[job.job_id]['state'] = 'running'
    sup, children = supervisor(db_path, backend, clock)
    sup.tick()
    children[0].inbox.append(('job', ACCOUNT, job.job_id))
    sup.tick()
    clock.advance(30 * MINUTE_MS - 1)
    sup.tick()
    assert not children[0].killed
    clock.advance(1)
    sup.tick()
    assert children[0].killed and backend.calls.count('other_failure') == 1
    sup.tick()
    assert len(children) == 2, 'a fresh runner for the next job, no pause'
    assert worker_state(db_path)[2] == 0


@pytest.mark.parametrize('state', ['cancelled', 'released', None])
def test_a_job_cancelled_under_the_runner_stops_it_at_the_next_heartbeat(db_path, state):
    """A Forget cancels the job (or the phone releases it, or its account goes): the runner is killed at the next
    heartbeat, so no more of its audio goes to a cloud transcriber or a voices relay, and it writes no result."""
    backend, clock = FakeBackend(db_path), Clock()
    job = backend.add_job()
    sup, children = supervisor(db_path, backend, clock)
    sup.start()
    sup.tick()
    backend.jobs[job.job_id]['state'] = 'running'
    children[0].inbox.append(('job', ACCOUNT, job.job_id))
    sup.tick()
    add_relay_rows(db_path, claimed=(None, clock.now))  # what the runner's RelayClient left mid-request
    if state is None:
        backend.renew = lambda conn, account_id, job_id, now: None  # the job row is gone
    else:
        backend.jobs[job.job_id]['state'] = state
    clock.advance(59_999)
    sup.tick()
    assert not children[0].killed, 'only a heartbeat reads the job state'
    clock.advance(1)
    sup.tick()
    assert children[0].killed, 'the runner is stopped at once, not left to finish the job'
    assert 'other_failure' not in backend.calls and job.job_id not in backend.sealed, 'nothing charged or stored'
    assert backend.calls[-1] == 'recover:False', 'a job the runner claimed meanwhile goes back uncharged'
    assert relay_rows(db_path) == 0, 'the killed runner\'s sealed relay spans are gone: no Mac can claim them'
    clock.advance(1)
    sup.tick()
    assert len(children) == 2, 'a fresh runner for the next job, no pause'
    assert worker_state(db_path)[2] == 0


RELAY_MIGRATIONS = [PACKAGE.parent / 'migrations' / name for name in ('035_stt_relay.sql', '036_stt_relay_agents.sql')]


def add_relay_rows(db_path, claimed):
    conn = db.connect(db_path)
    try:
        if not conn.execute("SELECT 1 FROM sqlite_master WHERE name = 'stt_relay_task'").fetchone():
            for path in RELAY_MIGRATIONS:
                conn.executescript(path.read_text())
        for index, at in enumerate(claimed):
            conn.execute('INSERT INTO stt_relay_task(task_id, created_at, seconds, sealed, reply_key, claimed_at) '
                         'VALUES (?, ?, 1.0, ?, ?, ?)', ('t%d' % index, T0, b'sealed', b'key', at))
    finally:
        conn.close()


def relay_rows(db_path):
    conn = db.connect(db_path)
    try:
        return conn.execute('SELECT count(*) FROM stt_relay_task').fetchone()[0]
    finally:
        conn.close()


def test_a_finished_job_does_not_stop_its_runner_at_the_heartbeat(db_path):
    backend, clock = FakeBackend(db_path), Clock()
    job = backend.add_job()
    sup, children = supervisor(db_path, backend, clock)
    sup.tick()
    children[0].inbox.append(('job', ACCOUNT, job.job_id))
    sup.tick()
    backend.jobs[job.job_id]['state'] = 'done'  # stored; the runner's `end` is not read yet
    clock.advance(60_000)
    sup.tick()
    assert not children[0].killed


class EndingBackend(FakeBackend):
    """A job charged past its last attempt ends `failed`."""

    def other_failure(self, conn, account_id, job_id, now):
        self._txn(conn, 'other_failure')
        self.jobs[job_id]['state'] = 'failed'
        return 'failed'


def test_a_job_that_fails_asks_for_a_wake_inside_its_transaction_and_a_retry_does_not(db_path):
    backend, models = FakeBackend(db_path), Models(db_path)
    backend.add_job(end_ms=T0 + 150 * 20 + 20)
    notified = []
    assert runner(db_path, backend, models, notify=wakes(notified)).run_one() == 'clock-mismatch'
    assert notified == [(ACCOUNT, True)]
    retry = FakeBackend(db_path)
    retry.add_job()
    notified.clear()
    assert runner(db_path, retry, Models(db_path, fail_use='speech'), notify=wakes(notified)).run_one() == 'other'
    assert notified == [], 'a job queued again is not finished: no wake'


def test_a_wake_that_cannot_be_recorded_never_undoes_the_job(db_path):
    backend, models = FakeBackend(db_path), Models(db_path)
    job = backend.add_job()

    def broken(conn, account_id, now_ms):
        raise sqlite3.OperationalError('no such table: processing_wake')
    assert runner(db_path, backend, models, notify=broken).run_one() == 'done'
    assert backend.state(job) == 'done' and job.job_id in backend.sealed


def test_a_wake_error_that_ended_the_transaction_is_not_reported_as_done(db_path):
    backend, models = FakeBackend(db_path), Models(db_path)
    backend.add_job()

    def disk_full(conn, account_id, now_ms):
        conn.execute('ROLLBACK')  # what SQLite does to the whole transaction on SQLITE_FULL
        raise sqlite3.OperationalError('database or disk is full')
    assert runner(db_path, backend, models, notify=disk_full).run_one() == 'other'
    assert 'other_failure' in backend.calls, 'the job is charged and retried, not left looking finished'


def test_the_wall_limit_wakes_the_phone_when_it_ends_the_job(db_path):
    backend, clock = EndingBackend(db_path), Clock()
    job = backend.add_job()
    backend.jobs[job.job_id]['state'] = 'running'
    notified, children = [], []

    def spawn():
        children.append(FakeChild())
        return children[-1]
    sup = worker.Supervisor(db_path, backend, clock, spawn, notify=wakes(notified))
    sup.tick()
    children[0].inbox.append(('job', ACCOUNT, job.job_id))
    sup.tick()
    clock.advance(30 * MINUTE_MS)
    sup.tick()
    assert children[0].killed and backend.state(job) == 'failed'
    assert notified == [(ACCOUNT, True)]


def test_a_dying_runner_returns_its_job_uncharged_and_pauses_the_worker(db_path):
    backend, clock = FakeBackend(db_path), Clock()
    sup, children = supervisor(db_path, backend, clock)
    sup.tick()
    children[0].exit = worker.EXIT_WORKER_FAILURE
    sup.tick()
    assert 'recover:False' in backend.calls
    assert worker_state(db_path)[1:] == (clock.now + 2 * MINUTE_MS, 1)
    clock.advance(2 * MINUTE_MS - 1)
    sup.tick()
    assert len(children) == 1, 'paused'
    clock.advance(1)
    sup.tick()
    children[1].exit = -9  # killed (out of memory)
    sup.tick()
    assert worker_state(db_path)[1:] == (clock.now + 4 * MINUTE_MS, 2)
    clock.advance(4 * MINUTE_MS)
    sup.tick()
    children[2].inbox += [('job', ACCOUNT, 'j'), ('end', 'j', 'done')]
    sup.tick()
    assert worker_state(db_path)[1:] == (None, 0)
    assert worker.pause_ms(9) == 60 * MINUTE_MS


def test_a_restart_for_memory_is_immediate_and_charges_nobody(db_path):
    backend, clock = FakeBackend(db_path), Clock()
    sup, children = supervisor(db_path, backend, clock)
    sup.tick()
    children[0].exit = worker.EXIT_RESTART
    sup.tick()
    sup.tick()
    assert len(children) == 2
    assert worker_state(db_path)[1:] == (None, 0)
    assert not [c for c in backend.calls if 'failure' in c]


def test_shutdown_returns_the_job_uncharged(db_path):
    backend, clock = FakeBackend(db_path), Clock()
    sup, children = supervisor(db_path, backend, clock)
    sup.tick()
    sup.shutdown()
    assert children[0].killed and backend.calls[-1] == 'recover:False'


# --- structure (contract 8.8) ---------------------------------------------------------------------------------------

ACCOUNT_TABLES = re.compile(r'\bprocessing_(segment|chunk|enrollment|job|result|upload|forget|voice_profile)\b')
CROSS_ACCOUNT = {('tiering.py', 'due_segments'), ('tiering.py', 'due_enrollments')}


def test_every_query_on_account_data_names_the_account():
    for name in ('worker.py', 'tiering.py', 'asr.py', 'diarize.py', 'result.py', 'opuslog.py'):
        tree = ast.parse((PACKAGE / name).read_text())
        for fn in [n for n in ast.walk(tree) if isinstance(n, ast.FunctionDef)]:
            for node in ast.walk(fn):
                if isinstance(node, ast.Constant) and isinstance(node.value, str) and ACCOUNT_TABLES.search(node.value):
                    if (name, fn.name) in CROSS_ACCOUNT:
                        assert 'SELECT account_id' in node.value, (name, fn.name)  # ids only, to pick work
                    else:
                        assert 'account_id = ?' in node.value, (name, fn.name, node.value)


def test_every_function_that_takes_account_data_takes_the_account():
    data_args = {'key', 'segment_uid', 'enrollment_id', 'job_id', 'relative', 'sealed_body', 'token'}
    for name in ('worker.py', 'tiering.py'):
        tree = ast.parse((PACKAGE / name).read_text())
        for fn in [n for n in ast.walk(tree) if isinstance(n, ast.FunctionDef)]:
            args = {a.arg for a in fn.args.args + fn.args.kwonlyargs}
            if args & data_args and fn.name not in ('_check_key', '_request', 'put', 'get', 'delete', 'upload_verified'):
                assert 'account_id' in args or 'job' in args, (name, fn.name)


# --- piece and batch logic ------------------------------------------------------------------------------------------


def test_speech_spans_are_the_phones_30_s_batches_cut_at_forgotten_frames():
    """`SegmentBatcher.nextBatch` (30 s, a gap over 2 s, a backwards step) and `SegmentBatcher.transcribe` (a span ends
    at every forgotten frame, and where a forgotten range lies in a clock gap)."""
    from recap_server.processing import asr
    walls = [i * 20 for i in range(2000)]  # 40 s back to back
    assert list(asr.spans(walls)) == [(0, 1500), (1500, 2000)], 'at most 30 s, never a 15 s piece'
    joined = [i * 20 for i in range(100)] + [99 * 20 + 1_500 + i * 20 for i in range(100)]
    assert list(asr.spans(joined)) == [(0, 200)], 'a gap of up to 2 s stays in the span, as on the phone'
    apart = [i * 20 for i in range(100)] + [99 * 20 + 2_020 + i * 20 for i in range(100)] + [500]
    assert list(asr.spans(apart)) == [(0, 100), (100, 200), (200, 201)], 'a gap over 2 s and a backwards step'
    assert list(asr.spans(walls[:300], [(1_000, 1_050)])) == [(0, 50), (53, 300)], 'forgotten frames are not sent'
    assert list(asr.spans(joined, [(2_500, 3_000)])) == [(0, 100), (100, 200)], 'a forget inside the gap cuts too'
    assert all(b - a <= asr.BATCH_FRAMES for a, b in asr.spans([i * 20 for i in range(30_000)]))


def test_word_times_map_onto_the_walls_of_their_span():
    from recap_server.processing import asr
    walls = [i * 20 for i in range(100)] + [99 * 20 + 1_500 + i * 20 for i in range(100)]
    assert asr.wall_at(walls, 0, 200, 0.5) == 500
    assert asr.wall_at(walls, 0, 200, 2.01) == walls[100] + 10, 'past the joined gap: the frame the model heard'
    assert asr.wall_at(walls, 0, 200, 4.0) == walls[199] + 20 and asr.wall_at(walls, 0, 200, 9.0) == walls[199] + 20
    assert asr.wall_at(walls, 100, 200, 0.0) == walls[100]
    # A word that ends exactly where the gap was joined ends before it (`SegmentBatcher.map`, `wall(_:end:)`); a word
    # that starts there starts after it.
    assert asr.wall_at(walls, 0, 200, 2.0, end=True) == 2_000 and asr.wall_at(walls, 0, 200, 2.0) == walls[100]
    assert asr.wall_at(walls, 0, 200, 1.0, end=True) == asr.wall_at(walls, 0, 200, 1.0) == 1_000  # no gap there


def test_a_word_ending_at_a_joined_gap_does_not_stretch_its_piece_across_it(db_path):
    records = [o.Record(T0 + i * 20, i, i, 1, o.SOURCE_LIVE, PACKETS[i % len(PACKETS)]) for i in range(100)]
    records += [o.Record(T0 + 1_980 + 1_500 + i * 20, 100 + i, 100 + i, 1, o.SOURCE_LIVE,
                         PACKETS[i % len(PACKETS)]) for i in range(100)]
    backend = FakeBackend(db_path)
    models = Models(db_path, speech_tokens=[Token(' before', 1.8, 2.0), Token(' after', 2.0, 2.4)])
    job = backend.add_job(data=o.encode_file(T0, records))
    assert runner(db_path, backend, models).run_one() == 'done'
    assert models.windows == [200 * 320], 'a gap of 1.5 s is joined into one span'
    body = __import__('json').loads(backend.sealed[job.job_id][len(b'sealed:'):])
    assert body['pieces'][0]['words'] == [[T0 + 1_800, T0 + 2_000, 'before'], [T0 + 3_480, T0 + 3_880, 'after']]


def test_voice_batches_follow_the_phone():
    from recap_server.processing import diarize
    walls = [i * 20 for i in range(100)]  # one run
    walls += [walls[-1] + 2_020 + i * 20 for i in range(5)]  # a gap over 2 s
    walls += [walls[-1] - 100]  # a backwards step
    assert list(diarize.batches(walls)) == [(0, 100), (100, 105), (105, 106)]
    assert list(diarize.batches([i * 20 for i in range(30_001)])) == [(0, 30_000), (30_000, 30_001)]
    exactly = [i * 20 for i in range(99)] + [98 * 20 + 2_000]
    assert list(diarize.batches(exactly)) == [(0, 100)], 'a gap of exactly 2 s stays in the batch'


def test_mixed_is_a_quarter_overlap_summed_over_other_labels():
    from recap_server.processing.result import Turn, mark_mixed
    long = Turn(0, 4000, 'S1', None, -30)
    short = Turn(1000, 1999, 'S2', None, -30)
    mark_mixed([long, short])
    assert (long.mixed, short.mixed) == (False, True)
    a, b = Turn(0, 1000, 'S1', None, -30), Turn(750, 2000, 'S2', None, -30)
    mark_mixed([a, b])
    assert (a.mixed, b.mixed) == (True, False)


def test_loudness_and_embedding_encoding_match_voicemath():
    import math
    from array import array
    from recap_server.processing.result import encode_embedding, loudness
    assert loudness(array('h')) == -100 and loudness(array('h', [0] * 320)) == -100
    assert abs(loudness(array('h', [16384] * 320)) - 20 * math.log10(0.5)) < 1e-9
    assert encode_embedding([0.0] * 256) is None
    raw = base64.b64decode(encode_embedding([3.0, 4.0] + [0.0] * 254))
    assert raw[:4] == bytes.fromhex('cd38663a')  # 0.6 and 0.8 as little-endian IEEE half floats


# --- review fixes (PR 415): 1.1's package API, the frame budget, repeated deaths, object-store outages -------------


def sparse_hostile_file(start=T0, records=60):
    """Tiny 1-byte packets about 2 s apart with packet ids far apart: each record conceals about 98 frames."""
    recs = [o.Record(start + i * 1_980, i * 1000, i * 1000, 1, o.SOURCE_LIVE, b'\x08') for i in range(records)]
    return o.encode_file(start, recs)


def test_the_frame_budget_stops_a_decode_before_the_pcm_grows():
    data = sparse_hostile_file()
    assert len(data) < 2_000
    whole = o.decode(data)  # unbounded, for comparison: it conceals far past its size
    assert whole.frames > 50 * 60
    with pytest.raises(o.SpanExceeded):
        o.decode(data, start_ms=T0, end_ms=T0 + 2_000)  # a wall past the declared end
    assert o.decode(data, start_ms=T0, end_ms=whole.consumed_through_ms - 20).frames == whole.frames
    assert o.frame_budget(T0, T0 + 1_000) == 150


def test_a_file_that_decodes_past_its_span_fails_clock_mismatch_without_running_a_model(db_path):
    backend, models = FakeBackend(db_path), Models(db_path)
    job = backend.add_job(data=sparse_hostile_file(), end_ms=T0 + 2_000)
    assert runner(db_path, backend, models).run_one() == 'clock-mismatch'
    assert 'fail:clock-mismatch' in backend.calls and models.events == []


def test_each_phone_span_is_one_model_call_and_one_piece(db_path):
    backend, models = FakeBackend(db_path), Models(db_path)
    forgotten = [(T0 + 1_000, T0 + 1_100)]  # frames 50 to 54
    job = backend.add_job(data=opuslog_bytes(frames=2_000), forgotten=forgotten)
    assert runner(db_path, backend, models).run_one() == 'done'
    assert models.windows == [50 * 320, 1_445 * 320, 500 * 320], 'cut at the forget, then at 30 s; nothing forgotten'
    body = __import__('json').loads(backend.sealed[job.job_id][len(b'sealed:'):])
    assert [p['start_ms'] for p in body['pieces']] == [T0 + 200, T0 + 1_100 + 200, T0 + 30_000 + 200]
    assert all(not (p['start_ms'] < T0 + 1_100 and p['end_ms'] > T0 + 1_000) for p in body['pieces'])


class FakePackageModels:
    """`recap_worker.models` exactly as track 1.1 (PR 419) has it: names, arguments and what each returns."""

    def __init__(self):
        self.calls = []
        package = self

        class SpeechModel:
            stamps = {}

            @classmethod
            def load(cls, root, threads=2, verify=True, speech_gate='none', vad_threshold=0.35,
                     vad_min_silence=0.5, asr_model='parakeet-v2'):  # 1.1's signature and defaults since #456
                package.calls.append(('speech.load', threads, asr_model, speech_gate))
                model = cls()
                pinned = {'parakeet-v2': '92a10bd9c23936ea', 'parakeet-v3': '1afbe69c1ffdabee'}[asr_model]
                model.stamps = {'asr': __import__('types').SimpleNamespace(name=asr_model, sha256=pinned + '0' * 48)}
                return model

            def speech_regions(self, samples):
                return [(0.0, len(samples) / 16000)]

            def transcribe(self, samples):
                return [__import__('types').SimpleNamespace(text=' hi', start=0.1, duration=0.2)]

            def close(self):
                package.calls.append('speech.close')

        class VoiceModel:
            stamps = {}

            @classmethod
            def load(cls, root, threads=2, cluster_threshold=0.7, verify=True):
                package.calls.append(('voice.load', threads, cluster_threshold))
                return cls()

            def turns(self, samples):
                return [(0.0, 1.0, 0)]

            def embed(self, samples):
                return [0.5] * 256

            def close(self):
                package.calls.append('voice.close')
        self.SpeechModel, self.VoiceModel = SpeechModel, VoiceModel


def fake_package(monkeypatch):
    """`recap_worker` with `models` (FakePackageModels) and a `pipeline` whose `window_words` records what it was given
    and returns the engine's tokens as words: numpy is the worker image's, not the API's. The real `window_words` runs
    in the worker suite (`worker/tests/test_server_asr.py`)."""
    import sys
    import types

    from recap_server.processing import asr, diarize
    fake = FakePackageModels()
    package = types.ModuleType('recap_worker')
    package.models = types.ModuleType('recap_worker.models')
    package.models.SpeechModel, package.models.VoiceModel = fake.SpeechModel, fake.VoiceModel
    package.pipeline = types.ModuleType('recap_worker.pipeline')

    def speech_config(gate=None, threshold=None, min_silence=None, asr_model=None):
        return types.SimpleNamespace(speech_gate=gate, asr_model=asr_model)

    def window_words(samples, start, speech, cfg):
        fake.calls.append(('window_words', start, cfg.asr_model, cfg.speech_gate))
        return [types.SimpleNamespace(text=t.text, start=t.start, end=t.start + t.duration)
                for t in speech.transcribe(samples)], len(samples) / 16000
    package.pipeline.speech_config, package.pipeline.window_words = speech_config, window_words
    for name in ('', '.models', '.pipeline'):
        monkeypatch.setitem(sys.modules, 'recap_worker' + name, getattr(package, name[1:]) if name else package)
    monkeypatch.setattr(asr, 'runtime', lambda: 'sherpa-onnx 1.13.8')
    monkeypatch.setattr(asr, '_float32', lambda samples: samples)
    monkeypatch.setattr(diarize, '_float32', lambda samples: samples)
    monkeypatch.setattr(diarize, 'model_version', lambda root: 'v')
    monkeypatch.delenv(asr.BACKEND_ENV, raising=False)
    return fake


def test_the_package_backend_binds_to_track_1_1s_models_and_release_closes_them(monkeypatch, tmp_path):
    from array import array

    from recap_server.processing import asr, diarize
    fake = fake_package(monkeypatch)
    speech = asr.load(tmp_path)  # The default is the package, never the unverified fallback.
    assert isinstance(speech, asr.PackageSpeech)
    samples = array('h', [100] * 16000)
    assert speech.transcribe(samples) == [asr.Token(' hi', 0.1, 0.1 + 0.2)]
    speech.release()
    with pytest.raises(RuntimeError):
        speech.transcribe(samples)
    voices = diarize.load(tmp_path)
    assert voices.turns(samples) == [('S1', 0.0, 1.0)] and len(voices.embeddings(samples, [(0.0, 1.0)])[0]) == 256
    voices.release()
    assert fake.calls == [('speech.load', 2, 'parakeet-v2', 'none'), ('window_words', 0.0, 'parakeet-v2', 'none'),
                          'speech.close', ('voice.load', 2, 0.7), 'voice.close']
    monkeypatch.setenv(asr.BACKEND_ENV, 'auto')
    with pytest.raises(ValueError):
        asr.load(tmp_path)  # Only `package` or `sherpa`, by name.


def test_the_processing_default_is_parakeet_v2_with_no_speech_gate(monkeypatch, tmp_path):
    """The server uses the worker's default speech settings and records them in the result."""
    from recap_server.processing import asr
    fake = fake_package(monkeypatch)
    for name in (asr.ASR_MODEL_ENV, asr.SPEECH_GATE_ENV):
        monkeypatch.delenv(name, raising=False)
    assert asr.Choice() == asr.Choice.from_env({}) == asr.Choice('parakeet-v2', 'none')
    settings = worker.Settings.from_env({'RECAP_DATA_DIR': '/nonexistent/recap', 'RECAP_WORKER_MODELS': '/models'})
    assert settings.speech == asr.Choice('parakeet-v2', 'none')
    speech = asr.load(tmp_path, settings.speech)
    assert fake.calls[0] == ('speech.load', 2, 'parakeet-v2', 'none')
    assert speech.stamp == SttStamp('recap-server', 'parakeet-tdt-0.6b-v2', 'int8',
                                    'sherpa-onnx 1.13.8; model sha256:92a10bd9c239; phone front end v1 '
                                    '(TranscriptionAudio, FluidAudio 0.18.3 windows), no gate')
    speech.transcribe(__import__('array').array('h', [1] * 320))
    assert fake.calls[1] == ('window_words', 0.0, 'parakeet-v2', 'none')
    speech.release()


def test_v3_with_silero_is_an_explicit_option_only(monkeypatch, tmp_path):
    from recap_server.processing import asr
    fake = fake_package(monkeypatch)
    env = {'RECAP_DATA_DIR': '/d', 'RECAP_WORKER_MODELS': '/m', asr.ASR_MODEL_ENV: 'parakeet-v3',
           asr.SPEECH_GATE_ENV: 'silero'}
    settings = worker.Settings.from_env(env)
    assert settings.speech == asr.Choice('parakeet-v3', 'silero')
    speech = asr.load(tmp_path, settings.speech)
    assert fake.calls == [('speech.load', 2, 'parakeet-v3', 'silero')]
    assert (speech.stamp.model, speech.stamp.version) == (
        'parakeet-tdt-0.6b-v3', 'sherpa-onnx 1.13.8; model sha256:1afbe69c1ffd; phone front end v1 '
        '(TranscriptionAudio, FluidAudio 0.18.3 windows), silero-vad 0.35')
    for bad in ({asr.ASR_MODEL_ENV: 'parakeet-v4'}, {asr.SPEECH_GATE_ENV: 'webrtc'}):
        with pytest.raises(SystemExit, match='Bad settings'):
            worker.Settings.from_env({'RECAP_DATA_DIR': '/d', 'RECAP_WORKER_MODELS': '/m', **bad})


def test_the_sherpa_fallback_stamps_the_chosen_models_own_manifest_role(tmp_path):
    import json

    from recap_server.processing import asr
    (tmp_path / 'manifest.json').write_text(json.dumps({'models': {
        'asr': {'files': {'encoder.int8.onnx': 'aa' * 32}}, 'asr-v2': {'files': {'encoder.int8.onnx': 'bb' * 32}}}}))
    assert asr.encoder_sha256(tmp_path, asr.Choice()) == 'bb' * 32
    assert asr.encoder_sha256(tmp_path, asr.Choice('parakeet-v3', 'silero')) == 'aa' * 32
    with pytest.raises(ValueError):
        asr.SherpaSpeech(tmp_path, asr.Choice('parakeet-v2', 'silero'), 'sherpa-onnx 1.13.8')  # no VAD there


def test_the_package_adapters_name_only_what_track_1_1s_models_module_defines():
    """The names the adapters call, against 1.1's own source (`worker/recap_worker`) and against the fake above, which
    copies that module's signatures; the model names, folders, roles and gates against that module's own tables."""
    from recap_server.processing import asr, diarize
    for cls, required in ((FakePackageModels().SpeechModel, asr.PackageSpeech.REQUIRED),
                          (FakePackageModels().VoiceModel, diarize.PackageVoices.REQUIRED)):
        assert all(callable(getattr(cls, name, None)) for name in required), cls
    worker_dir = PACKAGE.parents[2] / 'worker' / 'recap_worker'
    source = worker_dir / 'models.py'
    tree = ast.parse(source.read_text())
    classes = {n.name: {f.name for f in n.body if isinstance(f, ast.FunctionDef)}
               for n in ast.walk(tree) if isinstance(n, ast.ClassDef)}
    assert set(asr.PackageSpeech.REQUIRED) <= classes['SpeechModel']
    assert set(diarize.PackageVoices.REQUIRED) <= classes['VoiceModel']
    (load,) = [f for n in ast.walk(tree) if isinstance(n, ast.ClassDef) and n.name == 'SpeechModel'
               for f in n.body if isinstance(f, ast.FunctionDef) and f.name == 'load']
    assert {'asr_model', 'speech_gate'} <= {a.arg for a in load.args.args + load.args.kwonlyargs}
    tables = {t.id: ast.literal_eval(n.value) for n in tree.body if isinstance(n, ast.Assign)
              for t in n.targets if isinstance(t, ast.Name) and t.id in ('LAYOUT', 'SPEECH_GATES', 'ASR_MODELS')}
    assert set(asr.SPEECH_GATES) == set(tables['SPEECH_GATES'])
    assert {name: role for name, (_, _, role) in asr.ASR_MODELS.items()} == tables['ASR_MODELS']
    assert all(tables['LAYOUT'][role][0] == folder for _, folder, role in asr.ASR_MODELS.values())
    assert tuple(tables['LAYOUT']['asr-v2'][1]) == asr.FILES
    # The worker's own defaults are the server's: one decision, two places that must not drift.
    pipeline = ast.parse((worker_dir / 'pipeline.py').read_text())
    (config,) = [n for n in pipeline.body if isinstance(n, ast.ClassDef) and n.name == 'Config']
    defaults = {s.target.id: ast.literal_eval(s.value) for s in config.body
                if isinstance(s, ast.AnnAssign) and s.target.id in ('asr_model', 'speech_gate')}
    assert defaults == {'asr_model': asr.DEFAULT_ASR_MODEL, 'speech_gate': asr.DEFAULT_SPEECH_GATE}


def test_the_worker_reads_its_models_folder_from_recap_worker_models():
    settings = worker.Settings.from_env({'RECAP_DATA_DIR': '/nonexistent/recap', 'RECAP_WORKER_MODELS': '/models'})
    assert settings.models_dir == '/models'
    with pytest.raises(SystemExit, match='RECAP_WORKER_MODELS'):
        worker.Settings.from_env({'RECAP_DATA_DIR': '/nonexistent/recap', 'RECAP_WORKER_MODELS_DIR': '/models'})


def test_an_unavailable_master_key_is_a_worker_failure_and_charges_no_job(db_path):
    backend, models = FakeBackend(db_path), Models(db_path)
    backend.add_job()
    backend.account_key = lambda conn, account_id: (_ for _ in ()).throw(worker.keys.Unavailable('no key'))
    with pytest.raises(worker.WorkerFailure):
        runner(db_path, backend, models).run_one()
    assert not [c for c in backend.calls if 'failure' in c]


def test_a_job_that_kills_its_runner_twice_in_a_row_is_charged_from_the_second_death(db_path):
    backend, clock = FakeBackend(db_path), Clock()
    j, k = backend.add_job().job_id, backend.add_job().job_id
    sup, children = supervisor(db_path, backend, clock)
    sup.tick()
    children[0].inbox.append(('job', ACCOUNT, j))
    sup.tick()
    children[0].exit = -9  # out of memory, under the job
    sup.tick()
    assert 'other_failure' not in backend.calls, 'the first death is the worker\'s'
    clock.advance(60 * MINUTE_MS)
    sup.tick()
    children[1].inbox.append(('job', ACCOUNT, j))
    sup.tick()
    children[1].exit = -11  # a native crash, the same job
    sup.tick()
    assert backend.calls.count('other_failure') == 1
    clock.advance(60 * MINUTE_MS)
    sup.tick()
    children[2].inbox += [('job', ACCOUNT, k), ('end', k, 'done')]
    sup.tick()
    children[2].inbox.append(('job', ACCOUNT, j))
    sup.tick()
    children[2].exit = worker.EXIT_WORKER_FAILURE  # not a signal: uncharged, and the count starts again
    sup.tick()
    assert backend.calls.count('other_failure') == 1


def test_two_jobs_that_kill_the_runner_in_turn_are_each_charged_from_their_second_death(db_path):
    backend, clock = FakeBackend(db_path), Clock()
    j, k = backend.add_job().job_id, backend.add_job().job_id
    charged = []
    real = backend.other_failure

    def recording(conn, account_id, job_id, now):
        charged.append(job_id)
        return real(conn, account_id, job_id, now)
    backend.other_failure = recording
    sup, children = supervisor(db_path, backend, clock)
    sup.tick()
    for n, job in enumerate((j, k, j, k)):  # each death under the other job's turn between
        children[n].inbox.append(('job', ACCOUNT, job))
        sup.tick()
        children[n].exit = -9
        sup.tick()
        clock.advance(60 * MINUTE_MS)
        sup.tick()
    assert charged == [j, k]


# --- paid speech is bought once per job (issue #800, item 1) ----------------------------------------------------------


def _speech_calls(models):
    return len(models.windows)


def test_a_voice_model_that_will_not_load_after_paid_speech_never_buys_the_speech_again(db_path):
    """The voice stage fails to load after the speech stage (paid cloud transcription) answered: a worker failure,
    so the supervisor puts the job back uncharged. The next runner reuses the saved speech instead of sending the
    same audio to the cloud again."""
    backend = FakeBackend(db_path)
    job = backend.add_job()
    first = Models(db_path, fail_load='voices')
    assert runner(db_path, backend, first).serve(sleep=lambda s: None) == worker.EXIT_WORKER_FAILURE
    assert _speech_calls(first) > 0
    with db.transaction(db_path) as conn:
        backend.recover_running(conn, 0, charge=False)  # what the supervisor does after a worker failure
    second = Models(db_path)
    assert runner(db_path, backend, second).run_one() == 'done'
    assert _speech_calls(second) == 0, 'the same audio was sent for transcription again'
    assert second.events == ['load voices', 'release voices']
    body = __import__('json').loads(backend.sealed[job.job_id][7:])
    assert body['pieces'][0]['text'] == 'We should go.'
    assert body['stt']['model'] == 'parakeet-tdt-0.6b-v2'
    assert job.job_id not in backend.speech, 'the saved speech ends with the job'


def test_a_restart_during_diarization_reuses_the_saved_speech(db_path):
    """A shutdown or a crash while the voice models run (the runner is killed; the job goes back to the queue)."""
    backend = FakeBackend(db_path)
    job = backend.add_job()
    first = Models(db_path)

    class Killed(BaseException):
        pass

    def killed(*args, **kwargs):
        raise Killed()

    first_runner = runner(db_path, backend, first)
    first_runner.voice_loader = killed
    with pytest.raises(Killed):
        first_runner.run_one()
    with db.transaction(db_path) as conn:
        backend.recover_running(conn, 0, charge=False)
    second = Models(db_path)
    assert runner(db_path, backend, second).run_one() == 'done'
    assert _speech_calls(second) == 0
    assert backend.state(job) == 'done'


def test_a_voice_stage_error_charged_to_the_job_does_not_buy_the_speech_again_on_retry(db_path):
    backend = FakeBackend(db_path)
    job = backend.add_job()
    first = Models(db_path, fail_use='voices')
    assert runner(db_path, backend, first).run_one() == 'other'
    backend.jobs[job.job_id]['state'] = 'queued'  # its backoff passed
    second = Models(db_path)
    assert runner(db_path, backend, second).run_one() == 'done'
    assert _speech_calls(second) == 0


def test_saved_speech_is_not_reused_once_the_forgotten_or_private_ranges_change(db_path):
    """Words heard before a Forget, or sent to the cloud before a span was marked No cloud AI, never come back."""
    for change in ({'forgotten': [(T0 + 1000, T0 + 2000)]}, {'private': [(T0, T0 + 3000)]}):
        backend = FakeBackend(db_path)
        job = backend.add_job()
        first = Models(db_path, fail_load='voices')
        runner(db_path, backend, first).serve(sleep=lambda s: None)
        with db.transaction(db_path) as conn:
            backend.recover_running(conn, 0, charge=False)
        seg = backend.segments[(ACCOUNT, job.segment_uid)]
        backend.segments[(ACCOUNT, job.segment_uid)] = replace(seg, **change)
        second = Models(db_path)
        assert runner(db_path, backend, second).run_one() == 'done'
        assert _speech_calls(second) > 0, change


def test_saved_speech_that_will_not_open_is_heard_again_not_a_failure(db_path):
    backend = FakeBackend(db_path)
    job = backend.add_job()
    runner(db_path, backend, Models(db_path, fail_load='voices')).serve(sleep=lambda s: None)
    with db.transaction(db_path) as conn:
        backend.recover_running(conn, 0, charge=False)
    fingerprint, _ = backend.speech[job.job_id]
    backend.speech[job.job_id] = (fingerprint, b'sealed:not json')
    second = Models(db_path)
    assert runner(db_path, backend, second).run_one() == 'done'
    assert _speech_calls(second) > 0
