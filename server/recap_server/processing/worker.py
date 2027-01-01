"""The processing worker (contract 2 and 8): `python -m recap_server.processing.worker`.

Two processes in the `recap-worker` container:
- the **supervisor** (this module's `main`): no models, no account keys. It writes the heartbeat every 60 s into
  `processing_worker_state` and renews the running job's lease, kills the job runner past the 30-minute per-job wall
  limit, restarts it when it asks (memory) or dies, and pauses it after worker failures (`min(2^n, 60)` minutes);
- the **job runner** (a child process, `nice 19`, 2 intra-op / 1 inter-op threads): one job at a time. Audio is
  decrypted into memory one segment at a time (64 MiB cap); the speech model loads, runs and is released before the
  voice models load; resident memory is checked after every stage, and above 2.7 GB the runner finishes the job and
  exits so the supervisor starts a fresh one before the next job.

No model work ever runs inside a database transaction: every transaction here is a short `BEGIN IMMEDIATE` (claim,
renew, store, retry) or a short read. The runner holds an account's data key and voiceprints only while it runs that
account's job; every function that touches account data takes `account_id`.

The job states and their SQL are track 1.3's (`queue`), the encrypted files and keys track 1.2's (`store`); this
module reaches both through `Backend` (`ModuleBackend` binds the real modules by name), so tests run on fakes.
"""
from __future__ import annotations

import functools
import gc
import hashlib
import importlib
import importlib.util
import json
import logging
import math
import os
import signal
import sys
import time
from dataclasses import dataclass, field

from .. import db
from ..config import GIB, MIB, MINUTE_MS
from . import asr, cloud_asr, diarize, keys, opuslog, relay, result, store, voice_relay, wake

LOG = logging.getLogger(__name__)

JOB_WALL_MS = 30 * MINUTE_MS  # contract 8.5
HEARTBEAT_MS = 60 * 1000  # contract 8.7
# What `renew` answers for a job the runner must stop at once: cancelled, released by the phone, or gone (None).
STOP_STATES = ('cancelled', 'released', None)
RSS_RESTART_BYTES = int(2.7 * GIB)  # contract 8.3
MAX_AUDIO_BYTES = 64 * MIB  # contract 8.4
NICE = 19  # contract 8.2
_THREADS = str(asr.INTRA_OP_THREADS)
THREAD_ENV = {'OMP_NUM_THREADS': _THREADS, 'OPENBLAS_NUM_THREADS': _THREADS, 'MKL_NUM_THREADS': _THREADS,
              'ORT_INTRA_OP_NUM_THREADS': _THREADS, 'ORT_INTER_OP_NUM_THREADS': '1'}
MAX_PAUSE_MINUTES = 60
IDLE_POLL_SECONDS = 5.0
TICK_SECONDS = 1.0
# The nightly backup holds the write lock for its snapshot, which can take time on a large database.
# The worker has nobody waiting on an answer, so it waits the lock out instead of failing at the web's 5 s.
WORKER_BUSY_TIMEOUT_MS = 10 * 60 * 1000
EXIT_RESTART = 75  # the runner asks for a fresh process (memory); nobody is charged
EXIT_WORKER_FAILURE = 70  # models would not load, out of memory, disk: the job is back in the queue, uncharged
MODELS_ENV = 'RECAP_WORKER_MODELS'  # the name 1.1's compose, Dockerfile and README use


class WorkerFailure(Exception):
    """The worker itself failed (contract 2.4 row 2): nothing is charged; the job goes back to the queue."""


class AudioTooLarge(opuslog.AudioError):
    pass


class AudioDigestMismatch(opuslog.AudioError):
    pass


class HostedAudioPause(Exception):
    def __init__(self, error, reset_at_ms):
        super().__init__(error)
        self.error = error
        self.reset_at_ms = reset_at_ms


class HostedAudioTooLong(Exception):
    pass


@dataclass(frozen=True)
class Job:
    job_id: str
    account_id: str
    segment_uid: str
    upload_id: str
    generation: int
    kind: str


@dataclass(frozen=True)
class ChunkRef:
    index: int
    file: str  # relative to the account's directory: audio/<segment_uid>/<generation>/<index>.rcp
    location: str  # 'local' or 'remote'
    cipher_bytes: int
    cipher_sha256: str


@dataclass(repr=False)
class SegmentInput:
    """What one job needs to know about its audio. `forgotten` are wall-ms ranges: the upload manifest's plus the
    server's tombstones for this segment. `private` are the wall-ms ranges the phone marked "No cloud AI": a span that
    touches one is heard by the local model only, never sent to a cloud transcriber (`asr.transcribe`)."""

    start_ms: int
    end_ms: int
    sha256: str
    bytes: int
    forget_revision: int
    forgotten: list = field(default_factory=list)
    chunks: list = field(default_factory=list)
    private: list = field(default_factory=list)


class Backend:
    """What tracks 1.3 (`queue`) and 1.2 (`store`) provide to the worker. Every job transition applies only to a job
    still `running`; each returns the job's new state."""

    # queue (1.3)
    def claim(self, conn, now):  # fair pick (2.3), state running, lease max(lease, now + 10 min), started_at, event
        raise NotImplementedError

    def renew(self, conn, account_id, job_id, now):  # job heartbeat_at = now, lease = now + 10 min
        raise NotImplementedError

    def complete(self, conn, account_id, job_id, sealed_body, now) -> bool:  # result row + done + event; False if not running
        raise NotImplementedError

    def audio_failure(self, conn, account_id, job_id, code, now) -> str:  # attempts_audio; at 3 failed with `code`
        raise NotImplementedError

    def other_failure(self, conn, account_id, job_id, now) -> str:  # attempts_other, not_before backoff; at 5 'stuck'
        raise NotImplementedError

    def fail(self, conn, account_id, job_id, code, now) -> str:  # failed at once with `code`
        raise NotImplementedError

    def hosted_account(self, conn, account_id) -> bool:
        return False  # fakes are ordinary, unmetered accounts

    def hosted_audio(self, conn, account_id, job_id, units_ms, now, *, cloud=False, dispatched_ms=None):
        return None  # fakes/unmetered backends allow the speech stage

    def hosted_audio_cost(self, conn, account_id, job_id, part, cost_microusd, now):
        return None

    def hosted_pause(self, conn, account_id, job_id, error, reset_at_ms, now):
        return 'retry_wait'

    def recover_running(self, conn, now, *, charge: bool) -> list:  # every running job back to queued
        raise NotImplementedError

    # store (1.2)
    def account_key(self, conn, account_id):
        raise NotImplementedError

    def segment_input(self, conn, key, account_id, segment_uid, generation) -> SegmentInput:
        raise NotImplementedError

    def read_chunk(self, key, account_id, relative) -> bytes:  # a local .rcp file, opened in memory
        raise NotImplementedError

    def open_chunk(self, key, account_id, relative, token: bytes) -> bytes:  # ciphertext read back from the bucket
        raise NotImplementedError

    def seal_result(self, key, account_id, job_id, body: bytes) -> bytes:  # processing_result.body
        raise NotImplementedError

    # the speech stage saved as soon as it answers (processing_speech): paid cloud words are bought once per job
    def save_speech(self, conn, key, account_id, job_id, fingerprint: str, body: bytes, now):  # only while running
        raise NotImplementedError

    def load_speech(self, conn, key, account_id, job_id, fingerprint: str) -> bytes | None:
        raise NotImplementedError


class ModuleBackend(Backend):
    """Binds the real `queue` (1.3) and `store` (1.2) modules. The names below are the ones the worker needs; until
    both tracks merge, a missing one raises NotImplementedError naming it."""

    QUEUE = {'claim': 'claim_next', 'renew': 'renew_lease', 'complete': 'store_result',
             'audio_failure': 'charge_audio', 'other_failure': 'charge_other', 'fail': 'fail_job',
             'recover_running': 'recover_running'}
    STORE = {'account_key': 'account_key', 'segment_input': 'job_segment', 'read_chunk': 'read_file',
             'open_chunk': 'open_token', 'seal_result': 'seal_result', 'save_speech': 'save_speech',
             'load_speech': 'load_speech'}

    def __init__(self, config):
        self.config = config

    def _call(self, module, name, *args, **kwargs):
        mod = importlib.import_module('recap_server.processing.' + module)
        fn = getattr(mod, name, None)
        if fn is None:
            raise NotImplementedError('%s.%s' % (module, name))
        return fn(*args, **kwargs)

    def claim(self, conn, now):
        return self._call('queue', self.QUEUE['claim'], conn, now)

    def renew(self, conn, account_id, job_id, now):
        return self._call('queue', self.QUEUE['renew'], conn, account_id, job_id, now)

    def complete(self, conn, account_id, job_id, sealed_body, now):
        return self._call('queue', self.QUEUE['complete'], conn, account_id, job_id, sealed_body, now,
                          config=self.config)

    def audio_failure(self, conn, account_id, job_id, code, now):
        return self._call('queue', self.QUEUE['audio_failure'], conn, account_id, job_id, code, now)

    def other_failure(self, conn, account_id, job_id, now):
        return self._call('queue', self.QUEUE['other_failure'], conn, account_id, job_id, now)

    def fail(self, conn, account_id, job_id, code, now):
        return self._call('queue', self.QUEUE['fail'], conn, account_id, job_id, code, now)

    def hosted_account(self, conn, account_id):
        from .. import hosted_invites
        return hosted_invites.owner_for_storage(conn, account_id) is not None

    def hosted_audio(self, conn, account_id, job_id, units_ms, now, *, cloud=False, dispatched_ms=None):
        from .. import hosted_audio
        return hosted_audio.admit_job(conn, self.config, account_id, job_id, units_ms, now, cloud=cloud,
                                      dispatched_ms=dispatched_ms)

    def hosted_audio_cost(self, conn, account_id, job_id, part, cost_microusd, now):
        from .. import hosted_audio
        hosted_audio.settle_job_cost(conn, account_id, job_id, part, cost_microusd)

    def hosted_pause(self, conn, account_id, job_id, error, reset_at_ms, now):
        return self._call('queue', 'hosted_pause', conn, account_id, job_id, error, reset_at_ms, now)

    def recover_running(self, conn, now, *, charge):
        return self._call('queue', self.QUEUE['recover_running'], conn, now, charge=charge)

    def account_key(self, conn, account_id):
        return self._call('store', self.STORE['account_key'], conn, self.config, account_id)

    def segment_input(self, conn, key, account_id, segment_uid, generation):
        return self._call('store', self.STORE['segment_input'], conn, key, account_id, segment_uid, generation)

    def read_chunk(self, key, account_id, relative):
        return self._call('store', self.STORE['read_chunk'], self.config, key, account_id, relative)

    def open_chunk(self, key, account_id, relative, token):
        return self._call('store', self.STORE['open_chunk'], key, account_id, relative, token)

    def seal_result(self, key, account_id, job_id, body):
        return self._call('store', self.STORE['seal_result'], key, account_id, job_id, body)

    def save_speech(self, conn, key, account_id, job_id, fingerprint, body, now):
        return self._call('store', self.STORE['save_speech'], conn, key, account_id, job_id, fingerprint, body, now)

    def load_speech(self, conn, key, account_id, job_id, fingerprint):
        return self._call('store', self.STORE['load_speech'], conn, key, account_id, job_id, fingerprint)


# --- small helpers --------------------------------------------------------------------------------------------------


def drop_relay_rows(conn):
    """Every `stt_relay_task` row (sealed audio for a Mac relay). Only the job runner writes them, one job at a time,
    and it deletes each when its request ends; a runner that was killed or died skipped that, so once it is gone the
    rows are orphans a Mac could still claim. A job run again makes fresh rows. No table (relay never set up): none."""
    if conn.execute("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'stt_relay_task'").fetchone():
        conn.execute('DELETE FROM stt_relay_task')


def _wake(notify, conn, account_id, state, now_ms):
    """A job that ended (`done` or `failed`) asks for a wake inside the transaction that ended it. The worker has no
    network: `wake.enqueue` writes the outbox row the API process sends (processing/wake.py). A push is a hint;
    the poll cursor is the truth, so a wake that cannot be recorded never undoes the job."""
    if notify is None or state not in ('done', 'failed'):
        return
    try:
        notify(conn, account_id, now_ms)
    except Exception as error:
        if not conn.in_transaction:
            raise  # the job's own transaction is gone with it: never report an outcome that was not saved
        LOG.warning('wake not recorded: %s', type(error).__name__)


def speech_fingerprint(segment: SegmentInput) -> str:
    """What a job's words were heard from: the audio, and the forgotten and No cloud AI ranges. Saved speech is reused
    only under the same fingerprint, so a Forget or a new privacy mark is never answered with older words."""
    value = {'sha256': segment.sha256, 'bytes': segment.bytes, 'start_ms': segment.start_ms, 'end_ms': segment.end_ms,
             'forgotten': sorted([int(a), int(b)] for a, b in segment.forgotten),
             'private': sorted([int(a), int(b)] for a, b in segment.private)}
    return hashlib.sha256(json.dumps(value, separators=(',', ':'), sort_keys=True).encode()).hexdigest()


def encode_speech(stt: result.SttStamp, pieces) -> bytes:
    return json.dumps({'stt': [stt.engine, stt.model, stt.quantization, stt.version, stt.rank],
                       'pieces': [[p.start_ms, p.end_ms, p.text, p.words] for p in pieces]},
                      separators=(',', ':')).encode()


def decode_speech(body: bytes):
    """`(stt, pieces)` from `encode_speech`, or None when the body is not one (then the speech is heard again)."""
    try:
        value = json.loads(body)
        stt = result.SttStamp(*value['stt'])
        pieces = [result.Piece(int(a), int(b), str(text), words) for a, b, text, words in value['pieces']]
    except (ValueError, TypeError, KeyError, UnicodeError):
        return None
    return stt, pieces


def rss_bytes() -> int:
    """Current resident set of this process (Linux), 0 when unknown."""
    try:
        with open('/proc/self/status') as f:
            for line in f:
                if line.startswith('VmRSS:'):
                    return int(line.split()[1]) * 1024
    except OSError:
        pass
    return 0


def pause_ms(consecutive_failures: int) -> int:
    return min(2 ** consecutive_failures, MAX_PAUSE_MINUTES) * MINUTE_MS


def child_setup(*, nice=os.nice, environ=os.environ):
    """Before any model library is imported: thread counts (contract 8.2) and `nice 19`."""
    for name, value in THREAD_ENV.items():
        environ[name] = value
    current = nice(0)
    if current < NICE:
        nice(NICE - current)


class WorkerState:
    """`processing_worker_state`, the one row about the worker (no account data)."""

    @staticmethod
    def heartbeat(conn, now):
        conn.execute('UPDATE processing_worker_state SET heartbeat_at = ? WHERE one = 1', (now,))

    @staticmethod
    def paused_until(conn):
        row = conn.execute('SELECT paused_until FROM processing_worker_state WHERE one = 1').fetchone()
        return row[0] if row else None

    @staticmethod
    def failed(conn, now) -> int:
        n = conn.execute('UPDATE processing_worker_state SET consecutive_failures = consecutive_failures + 1 '
                         'WHERE one = 1 RETURNING consecutive_failures').fetchone()[0]
        until = now + pause_ms(n)
        conn.execute('UPDATE processing_worker_state SET paused_until = ? WHERE one = 1', (until,))
        return until

    @staticmethod
    def healthy(conn):
        conn.execute('UPDATE processing_worker_state SET consecutive_failures = 0, paused_until = NULL '
                     'WHERE one = 1 AND (consecutive_failures <> 0 OR paused_until IS NOT NULL)')


def default_namer(db_path, account_id, batches, *, config=None, segment_uid=None, embedding_model=None):
    """Track 1.5's `voices.name_turns`: this account's voiceprints only, opened through 1.2's vault for `config`.
    `naming: null` (None) without the voices module, without `config`, or while the store is unavailable. The
    voiceprints it loads live only inside that call."""
    if importlib.util.find_spec('recap_server.processing.voices') is None:
        return None
    voices = importlib.import_module('recap_server.processing.voices')
    if not hasattr(voices, 'name_turns'):
        return None
    conn = db.connect(db_path)
    try:
        return voices.name_turns(conn, account_id, batches, config=config, segment_uid=segment_uid,
                                 embedding_model=embedding_model)
    finally:
        conn.close()


# --- the job runner (child process) ---------------------------------------------------------------------------------


class JobRunner:
    def __init__(self, db_path, backend: Backend, clock, *, speech_loader, hosted_speech_loader=None, voice_loader,
                 rss=rss_bytes, report=None, namer=default_namer, notify=None, busy_timeout_ms=None,
                 voice_remote=None, cloud_asr=False):
        self.db_path = db_path
        self.backend = backend
        self.clock = clock
        self.speech_loader = speech_loader
        # Hosted processing jobs never use third-party cloud ASR, even when speech_loader has cloud transcripts on.
        self.hosted_speech_loader = hosted_speech_loader
        self.cloud_asr = cloud_asr
        self.voice_loader = voice_loader
        # `voice_relay.RemoteVoices` when a Mac is listed for voices: `(audio, segment, decoded, forgotten)` to
        # `(stamp, batches)`, or None and the voice stage runs here as before.
        self.voice_remote = voice_remote
        self.rss = rss
        self.report = report or (lambda *message: None)
        self.namer = namer
        self.notify = notify
        self.busy_timeout_ms = busy_timeout_ms
        self.restart_requested = False
        self.stage_rss = {}

    def _transaction(self):
        if self.busy_timeout_ms is None:
            return db.transaction(self.db_path)
        return db.transaction(self.db_path, busy_timeout_ms=self.busy_timeout_ms)

    def _check_rss(self, stage):
        value = self.rss()
        self.stage_rss[stage] = value
        if value > RSS_RESTART_BYTES:
            self.restart_requested = True

    def _notify(self, conn, account_id, state):
        _wake(self.notify, conn, account_id, state, self.clock.now_ms())

    def run_one(self):
        """Claims and runs at most one job. Returns None when nothing was runnable, else the outcome."""
        with self._transaction() as conn:
            job = self.backend.claim(conn, self.clock.now_ms())
        if job is None:
            return None
        self.report('job', job.account_id, job.job_id)
        started = time.monotonic()
        try:
            outcome = self._run(job)
        finally:
            gc.collect()
        LOG.info('job %s: %s in %.1f s', job.job_id, outcome, time.monotonic() - started)
        self.report('end', job.job_id, outcome)
        return outcome

    def _run(self, job: Job):
        account_id, job_id = job.account_id, job.job_id
        try:
            return self._process(job)
        except WorkerFailure:
            raise
        except MemoryError as error:
            raise WorkerFailure('memory') from error
        except (opuslog.AudioError, store.Unreadable) as error:
            with self._transaction() as conn:
                state = self.backend.audio_failure(conn, account_id, job_id,
                                                   getattr(error, 'code', 'audio-unreadable'), self.clock.now_ms())
                self._notify(conn, account_id, state)
            return 'audio'
        except (result.ClockMismatch, opuslog.SpanExceeded):
            with self._transaction() as conn:
                state = self.backend.fail(conn, account_id, job_id, result.CLOCK_MISMATCH, self.clock.now_ms())
                self._notify(conn, account_id, state)
            return 'clock-mismatch'
        except HostedAudioPause as pause:
            with self._transaction() as conn:
                state = self.backend.hosted_pause(conn, account_id, job_id, pause.error, pause.reset_at_ms,
                                                  self.clock.now_ms())
                self._notify(conn, account_id, state)
            return 'hosted-pause'
        except HostedAudioTooLong:
            with self._transaction() as conn:
                state = self.backend.fail(conn, account_id, job_id, 'audio-too-long', self.clock.now_ms())
                self._notify(conn, account_id, state)
            return 'audio-too-long'
        except Exception as error:
            LOG.warning('job %s failed: %s', job_id, type(error).__name__)
            with self._transaction() as conn:
                state = self.backend.other_failure(conn, account_id, job_id, self.clock.now_ms())
                self._notify(conn, account_id, state)
            return 'other'

    def _read_audio(self, key, account_id, segment: SegmentInput) -> bytes:
        """The whole segment in memory, chunk by chunk, never more than MAX_AUDIO_BYTES; checked against its sha256."""
        if segment.bytes > MAX_AUDIO_BYTES:
            raise AudioTooLarge()
        audio = bytearray()
        digest = hashlib.sha256()
        for chunk in sorted(segment.chunks, key=lambda c: c.index):
            if chunk.location == 'local':
                plain = self.backend.read_chunk(key, account_id, chunk.file)
            else:
                raise AudioDigestMismatch()
            if len(audio) + len(plain) > MAX_AUDIO_BYTES:
                raise AudioTooLarge()
            audio += plain
            digest.update(plain)
            del plain
        if len(audio) != segment.bytes or digest.hexdigest() != segment.sha256:
            raise AudioDigestMismatch()
        return bytes(audio)

    def _stage(self, name, loader, use, binding=None):
        """One model: load, use, release, then measure memory. The loaded model never outlives its stage."""
        try:
            model = loader()
        except MemoryError as error:
            raise WorkerFailure('memory') from error
        except Exception as error:
            kind = error.kind if isinstance(error, cloud_asr.LocalLoadFailed) else type(error).__name__
            raise WorkerFailure('model load: ' + kind) from error
        try:
            if binding is not None and hasattr(model, 'bind'):
                model.bind(binding)
            try:
                out = use(model)  # first: a stamp may say what the use did (cloud_asr.CloudSpeech)
                return model.stamp, out
            except opuslog.AudioError:
                raise
            except MemoryError as error:
                raise WorkerFailure('memory') from error
            except cloud_asr.LocalLoadFailed as error:  # Parakeet, loaded when a span first needed it
                raise WorkerFailure('model load: ' + error.kind) from error
        finally:
            if binding is not None and hasattr(model, 'bind'):
                model.bind(None)
            model.release()
            del model
            gc.collect()
            self._check_rss(name)

    def _process(self, job: Job):
        account_id = job.account_id
        compute_started = time.monotonic()
        key = None
        binding = None
        try:
            conn = db.connect(self.db_path, busy_timeout_ms=self.busy_timeout_ms or db.BUSY_TIMEOUT_MS)
            try:
                conn.execute('BEGIN')
                key = self.backend.account_key(conn, account_id)
                hosted = self.backend.hosted_account(conn, account_id)
                segment = self.backend.segment_input(conn, key, account_id, job.segment_uid, job.generation)
                binding = relay.Binding(account_id, job.job_id, job.segment_uid, job.generation) if hosted else None
                conn.execute('COMMIT')
            finally:
                conn.close()
            audio = self._read_audio(key, account_id, segment)
            forgotten = [opuslog.Range(int(a), int(b)) for a, b in segment.forgotten]
            decoded = opuslog.decode(audio, forgotten=forgotten, start_ms=segment.start_ms, end_ms=segment.end_ms)
            if self.voice_remote is None:
                del audio
                audio = None  # keep the Opus log only if it may go to a relay Mac for voice processing
            self._check_rss('decode')
            result.check_clock(decoded, start_ms=segment.start_ms, end_ms=segment.end_ms)
            private = [opuslog.Range(int(a), int(b)) for a, b in segment.private]
            stt, pieces = self._speech(job, key, segment, decoded, forgotten, private, hosted=hosted,
                                       binding=binding)
            voices, batches = self._voices(audio, segment, decoded, forgotten, binding=binding)
            audio = None
            body = result.build(job=job, segment=segment, decoded=decoded, stt=stt, pieces=pieces,
                                diarization=voices, batches=batches, naming=None,
                                compute_seconds=time.monotonic() - compute_started,
                                server_time_ms=self.clock.now_ms())
            decoded = None  # the PCM is not needed past the builder
            diarization = body.get('diarization') or {}
            body['naming'] = self.namer(self.db_path, account_id, body['batches'], segment_uid=job.segment_uid,
                                        embedding_model=diarization.get('embedding_model'))
            result.validate(body)
            sealed = self.backend.seal_result(key, account_id, job.job_id, result.encode(body))
            del body
            with self._transaction() as conn:
                stored = self.backend.complete(conn, account_id, job.job_id, sealed, self.clock.now_ms())
                if stored:
                    self._notify(conn, account_id, 'done')
            if not stored:
                return 'dropped'  # released or cancelled meanwhile: nothing stored, the audio stays
            return 'done'
        except keys.Unavailable as error:
            raise WorkerFailure('key unavailable') from error
        finally:
            key = None  # the account's key lives only for its job

    def _voices(self, audio, segment: SegmentInput, decoded, forgotten, *, binding=None):
        """Use the relay Mac for the voice stage when its result passes validation; otherwise run it on the server."""
        if self.voice_remote is not None and audio is not None:
            bound = binding is not None and hasattr(self.voice_remote, 'bind')
            if bound:
                self.voice_remote.bind(binding)
            try:
                remote = self.voice_remote(audio, segment, decoded, forgotten)
            except MemoryError as error:
                raise WorkerFailure('memory') from error
            except Exception as error:  # noqa: BLE001 - the stage runs here instead; nothing is lost
                LOG.warning('voices relay failed: %s; done here', type(error).__name__)
                remote = None
            finally:
                if bound:
                    self.voice_remote.bind(None)
            if remote is not None:
                return remote
        return self._stage('voices', self.voice_loader, lambda m: diarize.diarize(m, decoded, forgotten))

    def _speech(self, job: Job, key, segment: SegmentInput, decoded, forgotten, private, *, hosted=False,
                binding=None):
        """The speech stage, bought at most once per job. Cloud transcription is paid and the voice stage after it can
        fail (a model that will not load, a restart, a crash), which puts the job back in the queue uncharged; so the
        words are saved (sealed, `processing_speech`) the moment they come back, and any later run of the same job
        reuses them instead of sending the same audio again. Hosted jobs use the relay/local loader only: their audio
        never reaches third-party cloud ASR."""
        account_id, fingerprint = job.account_id, speech_fingerprint(segment)
        conn = db.connect(self.db_path, busy_timeout_ms=self.busy_timeout_ms or db.BUSY_TIMEOUT_MS)
        try:
            saved = self.backend.load_speech(conn, key, account_id, job.job_id, fingerprint)
        finally:
            conn.close()
        if saved is not None:
            out = decode_speech(saved)
            if out is not None:
                LOG.info('job %s: speech reused from an earlier run', job.job_id)
                return out
        cloud = self.cloud_asr and not hosted
        speech_loader = self.hosted_speech_loader if hosted else self.speech_loader
        if hosted and speech_loader is None:
            if self.cloud_asr:
                raise RuntimeError('hosted job needs a local speech loader')
            speech_loader = self.speech_loader
        part = self._hosted_audio(job, decoded, forgotten, private, cloud=cloud)
        loaded = []

        def load_speech():
            model = speech_loader()
            if cloud:
                loaded.append(model)
            return model

        stt, pieces = self._stage('speech', load_speech,
                                  lambda m: asr.transcribe(m, decoded, forgotten, private=private),
                                  binding=binding)
        if cloud and part is not None:
            self._hosted_speech_cost(job, loaded[0] if loaded else None, part)
        try:
            with self._transaction() as conn:
                self.backend.save_speech(conn, key, account_id, job.job_id, fingerprint, encode_speech(stt, pieces),
                                         self.clock.now_ms())
        except Exception as error:  # noqa: BLE001 - the words are in hand; this run goes on without the copy
            LOG.warning('job %s: speech not saved: %s', job.job_id, type(error).__name__)
        return stt, pieces

    def _hosted_audio(self, job: Job, decoded, forgotten, private=(), *, cloud=False):
        """Count retained sound frames from decoded samples after silence removal, before any transcription call."""
        units_ms = 0
        dispatched_ms = 0
        heard = False
        for a, b in asr.spans(decoded.walls, forgotten):
            samples = decoded.pcm[a * opuslog.FRAME_SAMPLES:b * opuslog.FRAME_SAMPLES]
            if any(samples):
                heard = True
                if not (cloud and asr.touches(decoded.walls, a, b, private)):
                    dispatched_ms += (b - a) * opuslog.FRAME_MS
                units_ms += round(cloud_asr.sound_seconds(samples) * 50) * opuslog.FRAME_MS
        if not heard:
            return None
        units_ms = max(units_ms, 1)  # signal below the silence floor is still dispatched, with a 1 ms floor
        with self._transaction() as conn:
            outcome = self.backend.hosted_audio(conn, job.account_id, job.job_id, units_ms, self.clock.now_ms(),
                                                cloud=cloud, dispatched_ms=dispatched_ms)
        if outcome == 'audio-too-long':
            raise HostedAudioTooLong()
        if isinstance(outcome, dict):
            raise HostedAudioPause(outcome['error'], outcome.get('reset_at_ms'))
        return outcome

    def _hosted_speech_cost(self, job: Job, model, part):
        known = getattr(model, 'cost_known', False)
        usd = getattr(model, 'cost_usd', None)
        cost = (math.ceil(usd * 1_000_000)
                if known and isinstance(usd, (int, float)) and not isinstance(usd, bool) and usd >= 0 else None)
        with self._transaction() as conn:
            self.backend.hosted_audio_cost(conn, job.account_id, job.job_id, part, cost, self.clock.now_ms())

    def serve(self, sleep=time.sleep, should_stop=lambda: False):
        """Jobs one at a time until a restart is needed. Returns the process exit code."""
        while not should_stop():
            if self.restart_requested:
                return EXIT_RESTART
            try:
                outcome = self.run_one()
            except WorkerFailure as error:
                LOG.warning('worker failure: %s', error)
                return EXIT_WORKER_FAILURE
            if outcome is None:
                sleep(IDLE_POLL_SECONDS)
        return 0


# --- the supervisor (parent process) --------------------------------------------------------------------------------


class Supervisor:
    """Owns the heartbeat, the wall limit, restarts and pauses. `spawn()` returns a child handle with `messages()`,
    `alive()`, `exitcode` and `kill()`."""

    def __init__(self, db_path, backend: Backend, clock, spawn, *, wall_ms=JOB_WALL_MS, heartbeat_ms=HEARTBEAT_MS,
                 busy_timeout_ms=None, notify=None):
        self.db_path = db_path
        self.notify = notify
        self.backend = backend
        self.clock = clock
        self.spawn = spawn
        self.wall_ms = wall_ms
        self.heartbeat_ms = heartbeat_ms
        self.busy_timeout_ms = busy_timeout_ms
        self.child = None
        self.job = None  # (account_id, job_id)
        self.job_started = None
        self.last_heartbeat = None
        self.deaths = {}  # job_id -> consecutive runner deaths by a signal while it held that job

    def _transaction(self):
        if self.busy_timeout_ms is None:
            return db.transaction(self.db_path)
        return db.transaction(self.db_path, busy_timeout_ms=self.busy_timeout_ms)

    def start(self):
        """A job left running belongs to a worker that died under it (one worker only): charged (2.4 row 3)."""
        with self._transaction() as conn:
            self.backend.recover_running(conn, self.clock.now_ms(), charge=True)
        self.heartbeat()

    def heartbeat(self):
        now = self.clock.now_ms()
        state = 'running'
        with self._transaction() as conn:
            WorkerState.heartbeat(conn, now)
            held = self.job
            if held is not None:
                state = self.backend.renew(conn, held[0], held[1], now)
        self.last_heartbeat = now
        if held is not None and state in STOP_STATES:
            self._stop_job(held, state)

    def _stop_job(self, held, state):
        """The job in hand was cancelled (a Forget, a new upload), released by the phone, or is gone (its account
        deleted): the runner is killed now, so no more of its audio goes to a cloud transcriber or a voices relay,
        and its result is never written (`complete` would refuse it anyway). Nothing is charged; a job the runner
        may have claimed since goes back to the queue uncharged, as when a runner ends by itself."""
        LOG.info('job %s is %s; runner stopped', held[1], state or 'gone')
        if self.child is not None:
            self.child.kill()
        self.child = None
        self.job = self.job_started = None
        self.deaths.pop(held[1], None)
        with self._transaction() as conn:
            drop_relay_rows(conn)
            self.backend.recover_running(conn, self.clock.now_ms(), charge=False)

    def _child_gone(self, *, worker_failure, signal_death=False):
        """The runner ended by itself. A job it held goes back to the queue uncharged (2.4 row 2), except that a job
        whose runner died by a signal (out of memory, a native crash) twice, with no clean end or non-signal exit
        under it between, is charged `attempts_other` from the second death on (other jobs may die between), so a
        job that reliably kills the runner ends (`stuck`, or waits in Server only) instead of retrying forever."""
        held = self.job
        self.child = None
        self.job = self.job_started = None
        charge = None
        if held is not None and signal_death:
            self.deaths[held[1]] = self.deaths.get(held[1], 0) + 1  # other jobs' counts kept: two poison jobs
            # taking turns still end
            if self.deaths[held[1]] >= 2:
                charge = held
        elif held is not None:
            self.deaths.pop(held[1], None)
        with self._transaction() as conn:
            drop_relay_rows(conn)
            now = self.clock.now_ms()
            if charge is not None:
                LOG.warning('job %s: the runner died under it again; charged', charge[1])
                state = self.backend.other_failure(conn, charge[0], charge[1], now)
                _wake(self.notify, conn, charge[0], state, now)
            self.backend.recover_running(conn, now, charge=False)
            if worker_failure:
                WorkerState.failed(conn, now)

    def tick(self):
        now = self.clock.now_ms()
        if self.child is None:
            conn = db.connect(self.db_path, busy_timeout_ms=self.busy_timeout_ms or db.BUSY_TIMEOUT_MS)
            try:
                paused = WorkerState.paused_until(conn)
            finally:
                conn.close()
            if paused is None or paused <= now:
                self.child = self.spawn()
        if self.child is not None:
            for message in self.child.messages():
                if message[0] == 'job':
                    self.job, self.job_started = (message[1], message[2]), self.clock.now_ms()
                elif message[0] == 'end':
                    if self.job is not None:
                        self.deaths.pop(self.job[1], None)
                    self.job = self.job_started = None
                    with self._transaction() as conn:
                        WorkerState.healthy(conn)
            if not self.child.alive():
                code = self.child.exitcode
                # A negative exit code is a signal (multiprocessing); this supervisor only kills past the wall
                # limit or at shutdown, and handles those itself, so a signal here is the job's own doing.
                self._child_gone(worker_failure=code not in (0, EXIT_RESTART),
                                 signal_death=code is not None and code < 0)
            elif self.job is not None and self.clock.now_ms() - self.job_started >= self.wall_ms:
                account_id, job_id = self.job
                self.child.kill()
                self.child = None
                self.job = self.job_started = None
                LOG.warning('job %s passed the wall limit; runner killed', job_id)
                with self._transaction() as conn:
                    drop_relay_rows(conn)
                    now = self.clock.now_ms()
                    state = self.backend.other_failure(conn, account_id, job_id, now)
                    _wake(self.notify, conn, account_id, state, now)
        if self.last_heartbeat is None or self.clock.now_ms() - self.last_heartbeat >= self.heartbeat_ms:
            self.heartbeat()

    def shutdown(self):
        """Shutdown is a worker failure for the job in hand (back to the queue, uncharged) without a pause."""
        if self.child is not None:
            self.child.kill()
            self.child = None
        self.job = self.job_started = None
        with self._transaction() as conn:
            drop_relay_rows(conn)
            self.backend.recover_running(conn, self.clock.now_ms(), charge=False)


class ProcessChild:
    """A job runner in a fresh `spawn` process, talking to the supervisor over a pipe."""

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


@dataclass(frozen=True)
class Settings:
    data_dir: str
    models_dir: str
    # Parakeet v2 with no speech gate unless RECAP_WORKER_ASR_MODEL / RECAP_WORKER_SPEECH_GATE name another (3.2).
    speech: asr.Choice = field(default_factory=asr.Choice)
    # Cloud transcripts (cloud_asr): None, the default, unless RECAP_WORKER_CLOUD_ASR=openrouter.
    cloud: cloud_asr.Settings | None = None
    # Optional Mac relay before cloud transcription, or alone with cloud transcripts off (no provider, key or egress).
    # RECAP_STT_RELAY=on enables it in both modes; cloud mode keeps the existing relay-then-provider behaviour.
    relay: relay.RelaySettings | None = None

    @classmethod
    def from_env(cls, env=None):
        env = os.environ if env is None else env
        if not env.get('RECAP_DATA_DIR'):
            raise SystemExit('Missing settings: RECAP_DATA_DIR')
        if not env.get(MODELS_ENV):
            raise SystemExit('Missing settings: ' + MODELS_ENV)
        try:
            speech = asr.Choice.from_env(env)
            cloud = cloud_asr.Settings.from_env(env)
            relay_settings = relay.RelaySettings.from_env(env)
        except ValueError as error:
            raise SystemExit('Bad settings: %s' % error) from None
        return cls(env['RECAP_DATA_DIR'], env[MODELS_ENV], speech, cloud, relay_settings)

    def _load_local(self):
        return asr.load(self.models_dir, self.speech)

    def _relay_factory(self):
        if self.relay is None or not self.relay.speech_agents:  # a voices-only file leaves speech as it was
            return None
        from ..config import DATABASE_NAME
        database_path = os.path.join(self.data_dir, DATABASE_NAME)
        relay_settings = self.relay

        def relay_factory():  # one client per relay agent, in file order
            return [relay.RelayClient(database_path, relay_settings, agent=agent,
                                      busy_timeout_ms=WORKER_BUSY_TIMEOUT_MS)
                    for agent in relay_settings.speech_agents]
        return relay_factory

    def _relay_or_local_loader(self):
        relay_factory = self._relay_factory()
        if relay_factory is None:
            return self._load_local
        return cloud_asr.relay_only_loader(self._load_local, relay_factory)

    def speech_loader(self):
        """Parakeet as chosen, with cloud transcripts on wrapped in `cloud_asr.CloudSpeech`, or with relay only."""
        if self.cloud is None:
            return self._relay_or_local_loader()
        return cloud_asr.loader(self._load_local, self.cloud, data_dir=self.data_dir, relay=self._relay_factory())

    def hosted_speech_loader(self):
        """Hosted processing audio never reaches third-party cloud ASR, even when cloud transcripts are enabled:
        use the configured first-party relay Mac and local Parakeet only."""
        return self._relay_or_local_loader()

    def voice_remote(self):
        """`voice_relay.RemoteVoices` for the Macs the relay file lists for voices; None when it lists none."""
        if self.relay is None or not self.relay.voice_agents or asr.backend() == 'sherpa':
            return None  # the Sherpa development fallback produces fingerprints incompatible with the relay
        from ..config import DATABASE_NAME
        database_path = os.path.join(self.data_dir, DATABASE_NAME)
        clients = [relay.RelayClient(database_path, self.relay, agent=agent, busy_timeout_ms=WORKER_BUSY_TIMEOUT_MS,
                                     kind=relay.VOICES) for agent in self.relay.voice_agents]
        stamp = []

        def local_stamp():  # cache the server's stamp; the model manifest supplies the pinned file's hash
            if not stamp:
                stamp.append(diarize.package_stamp(self.models_dir))
            return stamp[0]
        return voice_relay.RemoteVoices(clients, local_stamp)


def _child_main(settings: Settings, channel):
    child_setup()
    logging.basicConfig(level=logging.INFO, format='%(levelname)s %(name)s %(message)s')
    from ..clock import SYSTEM
    from ..config import Config
    config = Config.from_env({**os.environ, 'RECAP_DATA_DIR': settings.data_dir})
    runner = JobRunner(config.database_path, ModuleBackend(config), SYSTEM,
                       speech_loader=settings.speech_loader(),
                       hosted_speech_loader=settings.hosted_speech_loader(),
                       voice_loader=lambda: diarize.load(settings.models_dir),
                       voice_remote=settings.voice_remote(), cloud_asr=settings.cloud is not None,
                       report=lambda *message: channel.send(message), notify=wake.enqueue,
                       namer=functools.partial(default_namer, config=config),
                       busy_timeout_ms=worker_busy_timeout_ms(config))
    sys.exit(runner.serve())


def worker_busy_timeout_ms(config):
    return max(config.busy_timeout_ms, WORKER_BUSY_TIMEOUT_MS)


def main(argv=None):
    logging.basicConfig(level=logging.INFO, format='%(levelname)s %(name)s %(message)s')
    settings = Settings.from_env()
    if settings.cloud is not None:
        LOG.info('cloud transcripts on: openrouter %s, Parakeet kept for times and fallback', settings.cloud.model)
    from ..clock import SYSTEM
    from ..config import Config
    config = Config.from_env({**os.environ, 'RECAP_DATA_DIR': settings.data_dir})
    supervisor = Supervisor(config.database_path, ModuleBackend(config), SYSTEM, lambda: ProcessChild(settings),
                            busy_timeout_ms=worker_busy_timeout_ms(config), notify=wake.enqueue)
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
    return 0


if __name__ == '__main__':
    sys.exit(main())
