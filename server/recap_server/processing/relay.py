"""Optional STT relay: a Mac running Cohere Transcribe 2 handles speech first, then a second relay Mac if configured.
Grok (OpenRouter) is the cloud fallback; the server keeps Parakeet's words if no provider answers.

Off unless the worker runs with `RECAP_STT_RELAY=on`, cloud transcription is enabled (`RECAP_WORKER_CLOUD_ASR=openrouter`),
and the relay file (`RECAP_STT_RELAY_FILE`) is mounted. Otherwise the worker uses `cloud_asr` directly. The file lists the
agents in priority order, each with its own token and key pair:
`{"agents": [{"name": "mac-a", "token_sha256": hex, "public_key": base64}, {"name": "mac-b", ...}]}`.
The legacy `{"token_sha256", "public_key"}` form configures a single relay.

How a span travels (the worker has no network; the relay Mac has no inbound port):
1. `cloud_asr.CloudSpeech` hands each span to `Chain`. If a relay agent has asked for work in the last `SEEN_FRESH_MS`,
   is ready and is not paused, `RelayClient` seals the span's WAV to its key. The `stt_relay_task` row holds the sealed
   audio and the public half of a one-use reply key pair.
2. The agent (a separate program, not included in this repository) long-polls `POST /v1/stt-relay/claim` with its
   token, opens the audio, transcribes it, seals `{text, words, model}` to the reply key and posts it to
   `/v1/stt-relay/result`.
3. The worker opens the reply, deletes the row and processes the words as it does the cloud provider's reply
   (`cloud_asr.CloudSpeech._timed`).

The worker tries the next relay and then the cloud if an agent is unavailable, has not polled or answered in `DOWN_S`,
does not claim within `CLAIM_WAIT_S` (`RECAP_STT_RELAY_PATIENCE_S`), does not answer within `result_wait(seconds)`
after claiming, or returns a failure or invalid reply. A failed agent pauses for `PAUSE_FIRST_S`, doubling up to
`PAUSE_S`; an answer clears the count. A pause does not discard work already waiting or claimed. An agent can poll
with `ready: false` or release claimed work it cannot run; unclaimed spans move on without waiting.

A relay host can run on demand: a poller checks for its own work and starts a model process only
when memory, swap and load allow. The process exits when idle. Each agent claims only its own rows. The worker
removes the task row regardless of outcome, without changing the job's stored audio. Logs record counts, durations
and failure kinds, never audio, text or tokens.
"""
from __future__ import annotations

import base64
import hashlib
import hmac
import json
import logging
import math
import os
import re
import threading
import time
import uuid
from dataclasses import dataclass
from pathlib import Path

from cryptography.exceptions import InvalidTag
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PrivateKey, X25519PublicKey
from cryptography.hazmat.primitives.ciphers.aead import AESGCM
from cryptography.hazmat.primitives.kdf.hkdf import HKDF
from fastapi import Request  # module level: the route signatures below are resolved here (postponed annotations)

from .. import db

LOG = logging.getLogger(__name__)

SWITCH_ENV = 'RECAP_STT_RELAY'
FILE_ENV = 'RECAP_STT_RELAY_FILE'
DEFAULT_FILE = '/run/recap-secrets/stt-relay.json'
SEEN_FRESH_MS = 90_000      # a Mac long-polls every LONG_POLL_S; three missed polls and it counts as down
CLAIM_WAIT_S = 30 * 60.0    # how long a live relay agent has to claim a span
DOWN_S = 120.0              # but a Mac that has neither polled nor answered for this long is down: fail over at once
RESULT_FLOOR_S = 300.0      # after the claim: max(this, RESULT_PER_AUDIO_S x the span's seconds), while it stays alive
RESULT_PER_AUDIO_S = 10.0   # allow a generous result window even under load
PAUSE_FIRST_S = 30.0        # rest after a single miss; doubles on each miss in a row, back to nothing on an answer
PAUSE_S = 300.0             # the longest rest
POLL_S = 0.5                # how often a waiting worker thread looks at its row
LONG_POLL_S = 20.0          # how long a claim waits for work before answering empty
MAX_CLAIM = 4               # spans per claim (each about 1.3 MB of base64)
SWEEP_MS = 60 * 60 * 1000   # rows older than this are removed whatever their state
MAX_TEXT = 20_000           # characters in one span's reply
MAX_WORDS = 2_000
RESULT_BODY = 512 * 1024
VOICE_RESULT_BODY = 8 * 1024 * 1024  # voices (voice_relay.py): every turn's fingerprint, 1.4 KB each in base64
MAX_RESULT_BODY = max(RESULT_BODY, VOICE_RESULT_BODY)
SPEECH, VOICES = 'stt', 'voices'   # what a Mac does: speech spans (this file) or a segment's voices (voice_relay.py)
KINDS = (SPEECH, VOICES)
VERSION = b'recap-stt-relay v1'
_MODEL = re.compile(r'^[A-Za-z0-9._/:+-]{1,120}$')
_TASK = re.compile(r'^[0-9a-f]{32}$')
_HEX64 = re.compile(r'^[0-9a-f]{64}$')
_NAME = re.compile(r'^[a-z0-9-]{1,20}$')
FIRST = 'm1'  # the name of the one Mac in the older file form

_paused_until: dict = {}           # agent name -> monotonic time its pause ends
_pause_events: dict = {}           # agent name -> Event set while paused (wakes the threads waiting on it)
_events_lock = threading.Lock()


def _event(agent):
    with _events_lock:
        return _pause_events.setdefault(agent, threading.Event())


_misses: dict = {}                 # agent name -> failures in a row since its last answer


def reset():
    """Forget every pause (tests)."""
    _paused_until.clear()
    _misses.clear()
    with _events_lock:
        for event in _pause_events.values():
            event.clear()


# --- settings -------------------------------------------------------------------------------------------------------


@dataclass(frozen=True)
class Agent:
    """One Mac: its name, a hash of its token, the public key spans are sealed to, and what it does (`kinds`: speech
    spans, the default, or a segment's voices; voice_relay.py; exactly one, since an agent's rows are one queue). A Mac
    that does both runs two agents, each with its own name, token and key, so one being busy or down never holds up the
    other."""
    name: str
    token_sha256: str
    public_key: bytes
    kinds: tuple = (SPEECH,)

    def token_ok(self, token: str) -> bool:
        digest = hashlib.sha256(token.encode('utf-8', 'replace')).hexdigest()
        return hmac.compare_digest(digest, self.token_sha256)


def _agent(root, name) -> Agent:
    token = root.get('token_sha256') if isinstance(root, dict) else None
    public = root.get('public_key') if isinstance(root, dict) else None
    if not isinstance(name, str) or not _NAME.match(name):
        raise ValueError('an agent name must be 1 to 20 of a-z, 0-9 and -')
    if not isinstance(token, str) or not _HEX64.match(token):
        raise ValueError('token_sha256 must be 64 lowercase hex characters')
    try:
        key = base64.b64decode(public or '', validate=True)
    except ValueError:
        key = b''
    if len(key) != 32:
        raise ValueError('public_key must be a base64 X25519 public key')
    kinds = root.get('kinds', [SPEECH])
    if not isinstance(kinds, list) or len(kinds) != 1 or kinds[0] not in KINDS:
        raise ValueError('kinds must be ["stt"] or ["voices"]: one queue per agent')
    return Agent(name, token, key, tuple(kinds))


@dataclass(frozen=True)
class RelaySettings:
    """Relay agents in priority order. `RelaySettings(token_sha256, public_key)` configures a single agent."""
    token_sha256: str = ''
    public_key: bytes = b''
    agents: tuple = ()

    def __post_init__(self):
        if not self.agents:
            object.__setattr__(self, 'agents', (Agent(FIRST, self.token_sha256, self.public_key),))
        elif not self.token_sha256:
            object.__setattr__(self, 'token_sha256', self.agents[0].token_sha256)
            object.__setattr__(self, 'public_key', self.agents[0].public_key)

    @classmethod
    def from_file(cls, path) -> 'RelaySettings':
        try:
            root = json.loads(Path(path).read_text('utf-8'))
        except FileNotFoundError:
            raise ValueError('the STT relay file is missing') from None
        except (OSError, ValueError):
            raise ValueError('the STT relay file is not readable JSON') from None
        if isinstance(root, dict) and 'agents' in root:
            rows = root['agents']
            if not isinstance(rows, list) or not 1 <= len(rows) <= 4:
                raise ValueError('agents must list 1 to 4 Macs')
            agents = tuple(_agent(row, row.get('name') if isinstance(row, dict) else None) for row in rows)
        else:
            agents = (_agent(root, FIRST),)
        if len({a.name for a in agents}) != len(agents) or len({a.token_sha256 for a in agents}) != len(agents) \
                or len({a.public_key for a in agents}) != len(agents):
            raise ValueError('each agent needs its own name, token and key')
        return cls(agents=agents)

    @classmethod
    def from_env(cls, env=None) -> 'RelaySettings | None':
        """The worker's switch: None unless RECAP_STT_RELAY is on."""
        env = os.environ if env is None else env
        switch = (env.get(SWITCH_ENV) or 'off').strip().lower()
        if switch in ('', 'off'):
            return None
        if switch != 'on':
            raise ValueError(SWITCH_ENV + ' must be on or off')
        return cls.from_file(env.get(FILE_ENV) or DEFAULT_FILE)

    @property
    def speech_agents(self) -> tuple:
        return tuple(a for a in self.agents if SPEECH in a.kinds)

    @property
    def voice_agents(self) -> tuple:
        return tuple(a for a in self.agents if VOICES in a.kinds)

    def agent_for(self, token: str) -> 'Agent | None':
        """The Mac this token belongs to (every hash is compared, so the time says nothing about which)."""
        found = None
        for agent in self.agents:
            if agent.token_ok(token):
                found = agent
        return found

    def token_ok(self, token: str) -> bool:
        return self.agent_for(token) is not None


# --- sealing --------------------------------------------------------------------------------------------------------


def _key(shared: bytes, ephemeral: bytes, recipient: bytes, purpose: bytes) -> bytes:
    return HKDF(hashes.SHA256(), 32, salt=ephemeral + recipient, info=VERSION + b' ' + purpose).derive(shared)


def seal(recipient: bytes, plaintext: bytes, purpose: bytes, aad: bytes) -> bytes:
    """X25519 to `recipient`, HKDF-SHA256, AES-256-GCM: ephemeral public key (32) + nonce (12) + ciphertext."""
    ephemeral = X25519PrivateKey.generate()
    public = ephemeral.public_key().public_bytes(serialization.Encoding.Raw, serialization.PublicFormat.Raw)
    key = _key(ephemeral.exchange(X25519PublicKey.from_public_bytes(recipient)), public, recipient, purpose)
    nonce = os.urandom(12)
    return public + nonce + AESGCM(key).encrypt(nonce, plaintext, aad)


def open_sealed(private: X25519PrivateKey, blob: bytes, purpose: bytes, aad: bytes) -> bytes:
    """Raises ValueError for anything that is not a box sealed to `private` with this purpose and aad."""
    if len(blob) < 32 + 12 + 16:
        raise ValueError('short')
    mine = private.public_key().public_bytes(serialization.Encoding.Raw, serialization.PublicFormat.Raw)
    key = _key(private.exchange(X25519PublicKey.from_public_bytes(blob[:32])), blob[:32], mine, purpose)
    try:
        return AESGCM(key).decrypt(blob[32:44], blob[44:], aad)
    except InvalidTag:
        raise ValueError('does not open') from None


def raw_public(private: X25519PrivateKey) -> bytes:
    return private.public_key().public_bytes(serialization.Encoding.Raw, serialization.PublicFormat.Raw)


# --- the worker's side ----------------------------------------------------------------------------------------------


class RelayFailure(Exception):
    """`kind` names a condition (not_claimed, declined, no_answer, m1_failed, bad_reply, paused, inactive):
    never text."""

    def __init__(self, kind: str):
        super().__init__(kind)
        self.kind = kind


@dataclass(frozen=True)
class Binding:
    """The hosted processing job a relay task belongs to: its isolated account (scope), job, segment and generation.
    Ordinary self-hosted relay requests carry no binding and stay unowned (NULL columns)."""
    account_id: str
    job_id: str
    segment_uid: str
    generation: int


_OWNER_COLUMNS = ('account_id', 'job_id', 'segment_uid', 'generation')
_OWNER_TABLES = ('account', 'processing_job', 'processing_segment', 'processing_forget')


def _table_names(conn, names):
    marks = ','.join('?' for _ in names)
    return {row[0] for row in conn.execute(
        "SELECT name FROM sqlite_master WHERE type = 'table' AND name IN (" + marks + ')', names)}


def _owner_columns(conn):
    return {row[1] for row in conn.execute('PRAGMA table_info(stt_relay_task)')} >= set(_OWNER_COLUMNS)


def _active_clause(conn, alias='t'):
    """SQL predicate for one relay task alias: unowned ordinary rows are always eligible; a bound hosted row is
    eligible only while its job is still running on the same segment generation and no pending forget covers it."""
    if not _owner_columns(conn):
        return '1'
    if not _table_names(conn, _OWNER_TABLES) >= set(_OWNER_TABLES):
        return f'{alias}.account_id IS NULL'
    return (
        f'({alias}.account_id IS NULL OR ('
        f'EXISTS (SELECT 1 FROM processing_job j WHERE j.account_id = {alias}.account_id '
        f'AND j.job_id = {alias}.job_id AND j.state = \'running\' '
        f'AND j.segment_uid = {alias}.segment_uid AND j.generation = {alias}.generation) '
        f'AND EXISTS (SELECT 1 FROM processing_segment s WHERE s.account_id = {alias}.account_id '
        f'AND s.segment_uid = {alias}.segment_uid AND s.generation = {alias}.generation) '
        f'AND EXISTS (SELECT 1 FROM account a WHERE a.id = {alias}.account_id) '
        f'AND NOT EXISTS (SELECT 1 FROM processing_forget f WHERE f.account_id = {alias}.account_id '
        f'AND f.segment_uid = {alias}.segment_uid AND f.state = \'pending\')))'
    )


def binding_active(conn, binding: Binding) -> bool:
    """Whether a hosted job may enqueue/claim relay work now."""
    if not (_owner_columns(conn) and _table_names(conn, _OWNER_TABLES) >= set(_OWNER_TABLES)):
        return False
    row = conn.execute(
        'SELECT 1 FROM (SELECT ? AS account_id, ? AS job_id, ? AS segment_uid, ? AS generation) t WHERE '
        + _active_clause(conn, 't'),
        (binding.account_id, binding.job_id, binding.segment_uid, binding.generation)).fetchone()
    return row is not None


def purge_tasks(conn, account_id, *, segment_uid=None) -> int:
    """Remove sealed relay rows owned by one hosted processing account (hosted scope), or one of its segments.
    Ordinary unowned rows and other accounts' rows are left alone. Hosted deletion/restore/Forget call this with
    the scope account id (the processing_job.account_id); a late Mac reply then gets the existing 404."""
    if not (_table_names(conn, ('stt_relay_task',)) and _owner_columns(conn)):
        return 0
    if segment_uid is None:
        return conn.execute('DELETE FROM stt_relay_task WHERE account_id = ?', (account_id,)).rowcount
    return conn.execute('DELETE FROM stt_relay_task WHERE account_id = ? AND segment_uid = ?',
                        (account_id, segment_uid)).rowcount


def paused(clock=time.monotonic, agent: str = FIRST) -> bool:
    if clock() < _paused_until.get(agent, 0.0):
        return True
    _event(agent).clear()  # the pause is over: waiting threads sleep their full poll again
    return False


def pause(clock=time.monotonic, seconds: float = PAUSE_S, agent: str = FIRST):
    _paused_until[agent] = max(_paused_until.get(agent, 0.0), clock() + seconds)
    _event(agent).set()


def miss(clock=time.monotonic, agent: str = FIRST) -> float:
    """One agent failure: pause for PAUSE_FIRST_S, doubling for each consecutive miss up to PAUSE_S."""
    count = _misses[agent] = _misses.get(agent, 0) + 1
    seconds = min(PAUSE_S, PAUSE_FIRST_S * 2 ** (count - 1))
    pause(clock, seconds, agent)
    return seconds


def answered(agent: str = FIRST):
    _misses.pop(agent, None)


def claim_wait() -> float:
    """How long a live Mac may leave a span unclaimed: RECAP_STT_RELAY_PATIENCE_S (seconds), else CLAIM_WAIT_S."""
    try:
        value = float(os.environ.get('RECAP_STT_RELAY_PATIENCE_S', ''))
    except ValueError:
        return CLAIM_WAIT_S
    return value if 0 < value <= 24 * 3600 else CLAIM_WAIT_S


def result_wait(seconds: float) -> float:
    return max(RESULT_FLOOR_S, RESULT_PER_AUDIO_S * seconds)


VOICE_CLAIM_WAIT_S = 120.0  # a whole job waits on its voices: a live Mac that has not claimed them by then is skipped
VOICE_RESULT_PER_AUDIO_S = 1.0  # after the claim: this x the segment's seconds of audio, within the floor and cap;
VOICE_RESULT_MAX_S = 600.0      # leaves most of the job's 30 min limit for the server to run the voice stage itself


def voice_result_wait(seconds: float) -> float:
    return min(VOICE_RESULT_MAX_S, max(RESULT_FLOOR_S, VOICE_RESULT_PER_AUDIO_S * seconds))


def parse_reply(data: bytes, seconds: float):
    """`(text, words or None, model)` from the opened relay reply; ValueError for anything else."""
    root = json.loads(data)
    if not isinstance(root, dict):
        raise ValueError('not an object')
    text, model = root.get('text'), root.get('model')
    if not isinstance(text, str) or len(text) > MAX_TEXT:
        raise ValueError('text')
    if not isinstance(model, str) or not _MODEL.match(model):
        raise ValueError('model')
    words = []
    rows = root.get('words')
    for row in rows if isinstance(rows, list) else ():
        if len(words) >= MAX_WORDS:
            break
        if not (isinstance(row, list) and len(row) == 3):
            continue
        start, end, word = row
        if not all(isinstance(v, (int, float)) and not isinstance(v, bool) and math.isfinite(v) for v in (start, end)):
            continue
        if not isinstance(word, str) or not word.strip() or start < 0 or end <= start or start >= seconds:
            continue
        words.append((float(start), float(min(end, seconds)), word.strip()))
    return text, (words or None), model


class RelayClient:
    """One Mac. One span at a time per calling thread (CloudSpeech runs up to `cloud_asr.PARALLEL` side by side)."""

    def __init__(self, database_path, settings: RelaySettings, *, agent: 'Agent | None' = None,
                 busy_timeout_ms=10 * 60 * 1000, clock=time.monotonic, wall_ms=None, sleep=None, rest=None,
                 kind: str = SPEECH, binding: 'Binding | None' = None):
        if kind not in KINDS:
            raise ValueError('kind')
        self.database_path = database_path
        self.kind = kind
        self.binding = binding
        self.agent = agent or (settings.speech_agents if kind == SPEECH else settings.voice_agents)[0]
        if kind not in self.agent.kinds:
            raise ValueError('this Mac does not do %s' % kind)
        self.name = self.agent.name
        self.public_key = self.agent.public_key
        self.busy_timeout_ms = busy_timeout_ms
        self.clock = clock
        self.wall_ms = wall_ms or (lambda: int(time.time() * 1000))
        self.sleep = sleep or (lambda s: _event(self.name).wait(s))
        self.rest = rest or sleep or time.sleep  # a plain wait: the pause event does not cut it short

    def bind(self, binding: 'Binding | None'):
        """Bind this client's next requests to one hosted job (None returns it to the ordinary unowned flow)."""
        if binding is not None and not isinstance(binding, Binding):
            raise ValueError('binding')
        self.binding = binding

    def available(self) -> bool:
        """This relay agent polled recently, said it is ready, and is not paused."""
        if paused(self.clock, self.name):
            return False
        try:
            conn = db.connect(self.database_path, busy_timeout_ms=self.busy_timeout_ms)
            try:
                row = conn.execute('SELECT seen_at, ready FROM stt_relay_agent WHERE name = ?',
                                   (self.name,)).fetchone()
            finally:
                conn.close()
        except Exception as error:  # noqa: BLE001 - no relay, the next in line as before
            LOG.warning('stt relay: state unreadable (%s); next in line', type(error).__name__)
            return False
        return row is not None and bool(row[1]) and self.wall_ms() - row[0] <= SEEN_FRESH_MS

    def transcribe(self, audio: bytes, seconds: float):
        """`(text, words or None, model)` from this relay agent, or RelayFailure. The row is gone when this returns."""
        data = self.request(audio, seconds)
        try:
            return parse_reply(data, seconds)
        except (ValueError, UnicodeDecodeError):
            raise RelayFailure('bad_reply') from None

    def request(self, payload: bytes, seconds: float) -> bytes:
        """The agent's opened reply to `payload` (a WAV span or a voices request), or RelayFailure. The row is gone
        when this returns."""
        task_id = uuid.uuid4().hex
        reply_private = X25519PrivateKey.generate()
        sealed = seal(self.public_key, payload, b'audio' if self.kind == SPEECH else b'voices', task_id.encode())
        binding = self.binding
        with db.transaction(self.database_path, busy_timeout_ms=self.busy_timeout_ms) as conn:
            if binding is not None and not binding_active(conn, binding):
                raise RelayFailure('inactive')
            if binding is None and not _owner_columns(conn):  # a database still before migration 061
                conn.execute('INSERT INTO stt_relay_task(task_id, created_at, seconds, sealed, reply_key, agent) '
                             'VALUES (?, ?, ?, ?, ?, ?)', (task_id, self.wall_ms(), float(seconds), sealed,
                                                           raw_public(reply_private), self.name))
            else:
                conn.execute('INSERT INTO stt_relay_task(task_id, created_at, seconds, sealed, reply_key, agent, '
                             'account_id, job_id, segment_uid, generation) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
                             (task_id, self.wall_ms(), float(seconds), sealed, raw_public(reply_private), self.name,
                              binding.account_id if binding else None, binding.job_id if binding else None,
                              binding.segment_uid if binding else None, binding.generation if binding else None))
        try:
            return self._wait(task_id, seconds, reply_private, binding=binding)
        finally:
            try:
                with db.transaction(self.database_path, busy_timeout_ms=self.busy_timeout_ms) as conn:
                    conn.execute('DELETE FROM stt_relay_task WHERE task_id = ?', (task_id,))
            except Exception as error:  # noqa: BLE001 - the API's sweep removes it within the hour
                LOG.warning('stt relay: could not remove a row (%s)', type(error).__name__)

    def _wait(self, task_id, seconds, reply_private, *, binding=None):
        started = self.clock()
        claimed = None
        while True:
            stopped = paused(self.clock, self.name)
            conn = db.connect(self.database_path, busy_timeout_ms=self.busy_timeout_ms)
            try:
                row = conn.execute('SELECT t.claimed_at, t.result, t.finished_at, a.ready, a.seen_at '
                                   'FROM stt_relay_task t '
                                   'LEFT JOIN stt_relay_agent a ON a.name = t.agent WHERE t.task_id = ?',
                                   (task_id,)).fetchone()
                if row is None and binding is not None and not binding_active(conn, binding):
                    raise RelayFailure('inactive')  # Erasure is not an agent failure.
            finally:
                conn.close()
            now = self.clock()
            if row is None:
                raise RelayFailure('row_gone')
            claimed_at, result, finished_at, ready, seen_at = row
            if finished_at is not None:
                if result is None:
                    raise RelayFailure('m1_failed')
                try:
                    return open_sealed(reply_private, result, b'reply', task_id.encode())
                except ValueError:
                    raise RelayFailure('bad_reply') from None
            if seen_at is None or self.wall_ms() - seen_at > DOWN_S * 1000:
                raise RelayFailure('down')  # no poll and no answer for DOWN_S: do not wait out the patience below
            if claimed_at is None:
                # A pause after another span fails does not discard waiting spans while the relay agent is alive.
                if ready == 0:  # the Mac said it cannot take work now (memory, swap or load): move on at once
                    raise RelayFailure('declined')
                claimed = None  # a Mac can hand a claimed span back (it ran out of room): wait as unclaimed
                if now - started > (claim_wait() if self.kind == SPEECH else VOICE_CLAIM_WAIT_S):
                    raise RelayFailure('not_claimed')
            else:
                # Claimed: the Mac is working on it, so a pause does not throw the work away; it still has
                # result_wait(seconds) to answer.
                claimed = claimed if claimed is not None else now
                if now - claimed > (result_wait if self.kind == SPEECH else voice_result_wait)(seconds):
                    raise RelayFailure('no_answer')
            (self.rest if stopped else self.sleep)(POLL_S)


class Chain:
    """The client `cloud_asr.CloudSpeech` calls: each relay Mac in order, then Grok when none can answer.
    Returns a `cloud_asr.Reply`, or None when nobody answered (the span keeps Parakeet's words). Never raises for a
    provider failure. A pause affects only the provider or relay agent that failed."""

    def __init__(self, relays, secondary, *, clock=time.monotonic):
        self.relays = list(relays) if isinstance(relays, (list, tuple)) else [relays]
        self.secondary = secondary
        self.clock = clock
        self.secondary_paused_until = 0.0
        self.counts = {'relay': 0, 'relay_failed': 0, 'secondary': 0, 'secondary_failed': 0}
        self.by_agent = {r.name: {'answered': 0, 'failed': 0, 'declined': 0} for r in self.relays}
        self._lock = threading.Lock()

    def bind(self, binding: 'Binding | None'):
        """Bind every relay client in this chain to one hosted job, or clear the binding."""
        for relay in self.relays:
            if hasattr(relay, 'bind'):
                relay.bind(binding)

    def _count(self, name, agent=None, kind=None):
        with self._lock:
            self.counts[name] += 1
            if agent is not None:
                self.by_agent[agent][kind] += 1

    def transcribe(self, audio: bytes, seconds: float):
        from . import cloud_asr
        for relay in self.relays:
            if not relay.available():
                continue
            try:
                text, words, model = relay.transcribe(audio, seconds)
            except RelayFailure as error:
                if error.kind == 'inactive':
                    LOG.info('stt relay: job no longer active; no more relay spans')
                    return None
                if error.kind == 'declined':
                    self._count('relay_failed', relay.name, 'declined')
                    LOG.info('stt relay: %s declined (not ready); next in line', relay.name)
                    continue
                self._count('relay_failed', relay.name, 'failed')
                if error.kind == 'down':  # not polling: it is skipped until it polls again, no extra rest
                    LOG.warning('stt relay %s is not answering (down); next in line', relay.name)
                elif error.kind != 'paused':
                    rest = miss(self.clock, relay.name)
                    LOG.warning('stt relay %s failed: %s; next in line for every span for %d s', relay.name,
                                error.kind, rest)
            except MemoryError:
                raise
            except Exception as error:  # noqa: BLE001 - a database or crypto error: next in line, never a lost span
                self._count('relay_failed', relay.name, 'failed')
                rest = miss(self.clock, relay.name)
                LOG.warning('stt relay %s failed: %s; next in line for every span for %d s', relay.name,
                            type(error).__name__, rest)
            else:
                answered(relay.name)
                self._count('relay', relay.name, 'answered')
                return cloud_asr.Reply(text, words, 0.0, model)
        return self._secondary(audio, seconds)

    def _secondary(self, audio, seconds):
        from . import cloud_asr
        if self.secondary is None or self.clock() < self.secondary_paused_until:
            return None
        try:
            reply = self.secondary.transcribe(audio, seconds)
        except MemoryError:
            raise
        except Exception as error:  # noqa: BLE001 - Parakeet's words for this span
            kind = error.kind if isinstance(error, cloud_asr.Failure) else type(error).__name__
            wait = cloud_asr.PERMANENT_PAUSE_S if kind in cloud_asr.PERMANENT else cloud_asr.PAUSE_S
            with self._lock:
                self.counts['secondary_failed'] += 1
                self.secondary_paused_until = max(self.secondary_paused_until, self.clock() + wait)
            LOG.warning('openrouter stt (backup) failed: %s; Parakeet where the relay cannot answer for %d min',
                        kind, wait // 60)
            return None
        self._count('secondary')
        return reply

    def forget_key(self):
        if self.secondary is not None and hasattr(self.secondary, 'forget_key'):
            self.secondary.forget_key()


# --- the API's side -------------------------------------------------------------------------------------------------


def _b64(data: bytes) -> str:
    return base64.b64encode(data).decode('ascii')


def claim(conn, now_ms: int, model: str, limit: int, *, mark_seen: bool, agent: str = FIRST, ready: bool = True):
    """Claim up to `limit` of this agent's rows, oldest first. Record when it polled and whether it is ready.
    An agent that is not ready takes no work; the worker moves its waiting spans on at once."""
    if mark_seen:
        conn.execute('INSERT INTO stt_relay_agent(name, seen_at, model, ready) VALUES (?, ?, ?, ?) '
                     'ON CONFLICT(name) DO UPDATE SET seen_at = excluded.seen_at, model = excluded.model, '
                     'ready = excluded.ready', (agent, now_ms, model, int(bool(ready))))
        conn.execute('DELETE FROM stt_relay_task WHERE created_at < ?', (now_ms - SWEEP_MS,))
    if not ready or limit < 1:
        return []
    active = _active_clause(conn)
    rows = conn.execute('SELECT t.task_id, t.seconds, t.sealed, t.reply_key FROM stt_relay_task t '
                        'WHERE t.claimed_at IS NULL AND t.agent = ? AND ' + active +
                        ' ORDER BY t.created_at LIMIT ?', (agent, limit)).fetchall()
    for task_id, *_ in rows:
        conn.execute('UPDATE stt_relay_task SET claimed_at = ? WHERE task_id = ?', (now_ms, task_id))
    return [{'id': t, 'seconds': s, 'sealed': _b64(sealed), 'reply_key': _b64(key)} for t, s, sealed, key in rows]


def pending(database_path, busy_timeout_ms, agent: str = FIRST) -> int:
    """Count this agent's claimable unclaimed rows. An idle long poll takes no write lock."""
    conn = db.connect(database_path, busy_timeout_ms=busy_timeout_ms)
    try:
        active = _active_clause(conn)
        return conn.execute('SELECT count(*) FROM stt_relay_task t WHERE t.claimed_at IS NULL '
                            'AND t.agent = ? AND ' + active, (agent,)).fetchone()[0]
    finally:
        conn.close()


def release(conn, task_id: str, agent: str) -> bool:
    """A Mac hands back a span it claimed but cannot do (it ran out of room before loading the model): unclaimed
    again, so the worker, which sees the Mac is not ready, moves it on at once without pausing the Mac."""
    cursor = conn.execute('UPDATE stt_relay_task SET claimed_at = NULL WHERE task_id = ? AND agent = ? '
                          'AND claimed_at IS NOT NULL AND finished_at IS NULL', (task_id, agent))
    return cursor.rowcount == 1


def finish(conn, now_ms: int, task_id: str, sealed: bytes | None, agent: str = FIRST) -> bool:
    """Record an agent's answer (None for failure) to a claimed row. Return False if the row is gone, already answered,
    or assigned to a different agent."""
    cursor = conn.execute('UPDATE stt_relay_task SET result = ?, finished_at = ? WHERE task_id = ? AND agent = ? '
                          'AND claimed_at IS NOT NULL AND finished_at IS NULL', (sealed, now_ms, task_id, agent))
    # An answer (even a late one) shows the Mac is alive: a Mac working through a batch does not poll meanwhile.
    conn.execute('UPDATE stt_relay_agent SET seen_at = ? WHERE name = ?', (now_ms, agent))
    return cursor.rowcount == 1


def register(app, ctx, settings_file=None):
    """`POST /v1/stt-relay/claim` and `/v1/stt-relay/result`, for the listed Macs only (each its own bearer token).
    Without the relay file both answer 404, as if they did not exist.

    Claim body: `model`, `max` (1 to MAX_CLAIM), `wait` (long poll seconds), and two optional fields for an on-demand
    Mac: `ready` (false: record that it cannot take work now, claim nothing, answer at once) and `peek` (true: claim
    nothing, wait until rows sealed to it are waiting and answer `{"tasks": [], "waiting": n}`)."""
    import asyncio

    from fastapi.responses import Response
    from starlette.concurrency import run_in_threadpool

    from ..errors import Failure

    def settings():  # read per request: the file can be added or changed without a restart
        try:
            return RelaySettings.from_file(settings_file or os.environ.get(FILE_ENV) or DEFAULT_FILE)
        except ValueError:
            return None

    def authorize(request) -> Agent:
        relay = settings()
        if relay is None:
            raise Failure(404, 'not-found')
        header = request.headers.get('authorization') or ''
        scheme, _, token = header.partition(' ')
        agent = relay.agent_for(token.strip()) if scheme.lower() == 'bearer' and token else None
        if agent is None:
            raise Failure(401, 'unauthorized')
        return agent

    async def body(request, limit):
        raw = await request.body()
        if len(raw) > limit:
            raise Failure(413, 'too-large')
        try:
            root = json.loads(raw or b'{}')
        except ValueError:
            raise Failure(422, 'invalid', ['body']) from None
        if not isinstance(root, dict):
            raise Failure(422, 'invalid', ['body'])
        return root

    @app.post('/v1/stt-relay/claim')
    async def relay_claim(request: Request):
        agent = authorize(request).name
        root = await body(request, 4096)
        model, limit = root.get('model'), root.get('max', 1)
        if not isinstance(model, str) or not _MODEL.match(model):
            raise Failure(422, 'invalid', ['model'])
        if type(limit) is not int or not 1 <= limit <= MAX_CLAIM:
            raise Failure(422, 'invalid', ['max'])
        wait = root.get('wait', LONG_POLL_S)
        if not isinstance(wait, (int, float)) or isinstance(wait, bool) or not 0 <= wait <= LONG_POLL_S:
            raise Failure(422, 'invalid', ['wait'])
        ready, peek = root.get('ready', True), root.get('peek', False)
        if not isinstance(ready, bool):
            raise Failure(422, 'invalid', ['ready'])
        if not isinstance(peek, bool):
            raise Failure(422, 'invalid', ['peek'])
        if not ready or peek:  # record that it asked (and whether it is ready) without claiming anything
            await run_in_threadpool(ctx.run, lambda conn: claim(conn, ctx.now(), model, 0, mark_seen=True,
                                                                agent=agent, ready=ready))
        if not ready:
            return {'tasks': []}
        deadline = asyncio.get_running_loop().time() + wait
        first = not peek
        while True:
            if peek:
                waiting = await run_in_threadpool(pending, ctx.config.database_path, ctx.config.busy_timeout_ms,
                                                  agent)
                if waiting or asyncio.get_running_loop().time() >= deadline or await request.is_disconnected():
                    return {'tasks': [], 'waiting': waiting}
                await asyncio.sleep(POLL_S)
                continue
            tasks = []
            if first or await run_in_threadpool(pending, ctx.config.database_path, ctx.config.busy_timeout_ms,
                                                agent):
                tasks = await run_in_threadpool(ctx.run, lambda conn: claim(conn, ctx.now(), model, limit,
                                                                            mark_seen=first, agent=agent))
            first = False
            if tasks or asyncio.get_running_loop().time() >= deadline or await request.is_disconnected():
                return {'tasks': tasks}
            await asyncio.sleep(POLL_S)

    @app.post('/v1/stt-relay/result', status_code=204)
    async def relay_result(request: Request):
        found = authorize(request)
        agent = found.name
        root = await body(request, VOICE_RESULT_BODY if VOICES in found.kinds else RESULT_BODY)
        task_id, failed, sealed = root.get('id'), root.get('failed'), root.get('sealed')
        if not isinstance(task_id, str) or not _TASK.match(task_id):
            raise Failure(422, 'invalid', ['id'])
        if root.get('release') is True:  # handed back unanswered: the next in line takes it, nobody pauses
            if not await run_in_threadpool(ctx.run, lambda conn: release(conn, task_id, agent)):
                raise Failure(404, 'not-found')
            return Response(status_code=204)
        if failed is True:
            blob = None
        else:
            try:
                blob = base64.b64decode(sealed if isinstance(sealed, str) else '', validate=True)
            except ValueError:
                blob = b''
            if len(blob) < 60:
                raise Failure(422, 'invalid', ['sealed'])
        if not await run_in_threadpool(ctx.run, lambda conn: finish(conn, ctx.now(), task_id, blob, agent)):
            raise Failure(404, 'not-found')
        return Response(status_code=204)
