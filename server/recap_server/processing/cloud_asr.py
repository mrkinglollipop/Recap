"""Cloud transcripts from OpenRouter for the voice worker. OFF unless `RECAP_WORKER_CLOUD_ASR=openrouter`.

With the switch off and no Mac relay (`RECAP_STT_RELAY=off`), this module is never used: the worker runs Parakeet
alone, with no network, and its results are exactly what they were. With cloud off and a Mac relay on, the worker uses
`CloudSpeech(relay_only=True)` here: the Mac relays answer, Parakeet is the only fallback, and no provider settings,
key file, egress or OpenRouter client is created or called. With the switch on, the existing relay-then-provider
behaviour and stamps are unchanged, except that hosted processing jobs use the relay-only/local loader so their audio
never reaches the provider.

With it on, the speech stage wraps the local model (`asr.SpeechModel`) in `CloudSpeech`. For every phone span
(`asr.spans`, at most 30 s, the same spans the phone sends its own cloud transcriber):
1. An optional Mac relay transcribes first, with a second relay available before the provider. The worker runs up to
   `PARALLEL` requests at once (`CloudSpeech.transcribe_spans`). The server runs Parakeet where a span needs it, so
   the job need not wait for both a full local pass and sequential requests.
2. The span, through the phone's front end (`recap_worker.frontend.prepare_speech`: the phone also hands its cloud
   engine the filtered, gained audio), goes as 16 kHz mono WAV to OpenRouter's speech-to-text endpoint, the request
   the phone makes (`Core/Transcribe/OpenRouterTranscriber.swift`): `input_audio` base64, `response_format
   verbose_json` with word timestamps, and once per model and process the plain request when the model refuses that
   (HTTP 400).
3. The cloud's `text` (its words keep its punctuation and casing) gets word times from a timed reference: the
   provider's own word times when the reply has them, else Parakeet's words for the same span. The two word lists are
   lined up (`difflib`, case and punctuation ignored); a matched word takes its partner's times, unmatched words share
   the time between their matched neighbours. If fewer than half the cloud's words line up with either reference, the
   span keeps Parakeet's words: times stay trustworthy for speaker turns and voiceprints, never invented.
   Lining up checks only the words in the reply. It can miss omitted speech even if the words span the whole recording.
   A reply shorter than one word per second of sound (`sparse`) is checked against Parakeet's transcript.
   The local text stands if it contains at least twice as many words and 8 more (`fuller`).
4. Any cloud failure (no key, an HTTP error such as 401, 402 out of credit, 404, 429 or 5xx, a timeout, a malformed
   reply) keeps Parakeet's words for that span (requests already in flight still count), stops cloud calls for the rest
   of the job, and pauses them for the
   whole worker for 5 minutes (60 for credit, key or model refusals). One request per span, never a retry loop; and at
   most `JOB_BUDGET_S` of cloud wall time per job. Nothing stalls and nothing is lost: Parakeet is always the
   fallback.

The result's `stt` stamp names the cloud model only when at least one span used cloud text (a fixed version string
per configuration, so the phone keeps one `stt_engine` row for it); a job where no span did carries Parakeet's stamp,
byte for byte. The rank stays 20 (`result.RANK`): the phone applies its own server rank to every server result anyway
(`ServerProcessingSchema.serverRank`), and the text is cloud where it lined up and Parakeet elsewhere, so it must not
outrank the phone's own cloud pass ("Improve with Grok", rank 30).

The key is read from a root-made file (`RECAP_OPENROUTER_KEY_FILE`, mounted read-only from
`/etc/recap/secrets/openrouter.key`) once per job and kept only by that job's client. Logs carry numbers only: seconds
sent, HTTP status, failure kind, cost and the model id. Never the key, audio or text.
"""
from __future__ import annotations

import base64
import http.client
import io
import json
import logging
import math
import os
import re
import ssl
import threading
import time
import wave
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass
from difflib import SequenceMatcher
from pathlib import Path

from .asr import Token, words_from_tokens
from .result import SttStamp

LOG = logging.getLogger(__name__)

SWITCH_ENV = 'RECAP_WORKER_CLOUD_ASR'
KEY_FILE_ENV = 'RECAP_OPENROUTER_KEY_FILE'
MODEL_ENV = 'RECAP_OPENROUTER_STT_MODEL'
EGRESS_ENV = 'RECAP_STT_EGRESS'
OFF = 'off'
OPENROUTER = 'openrouter'
DEFAULT_MODEL = 'x-ai/grok-stt-2.0'
DEFAULT_KEY_FILE = '/run/recap-secrets/openrouter.key'
HOST = 'openrouter.ai'
PORT = 443
ENDPOINT = '/api/v1/audio/transcriptions'
SAMPLE_RATE = 16_000
MAX_REPLY_BYTES = 8 * 1024 * 1024
JOB_BUDGET_S = 600.0  # cloud wall time per job; the job's own wall limit is 30 minutes
PAUSE_S = 300.0  # after a failure that can pass (429, 5xx, timeout, network, malformed reply)
PERMANENT_PAUSE_S = 3600.0  # after out of credit, a refused key or a missing model
PARALLEL = 8  # cloud requests at once per job (Grok STT has no practical rate limit; the egress allows MAX_TUNNELS)
MIN_MATCH = 0.5  # share of the cloud's words that must line up with a timed reference
# A sparse reply may omit meaningful speech even when its words line up with the audio. Check it against
# Parakeet and use the local text when it is substantially fuller.
SPARSE_MIN_SOUND_S = 5.0   # only spans with at least this much sound
SPARSE_WORDS_PER_S = 1.0   # fewer cloud words than this per second of sound (conversation runs about 2.5)
FULLER_RATIO = 2.0         # Parakeet's words stand when it heard at least twice the cloud's words
FULLER_EXTRA = 8           # and at least this many more
SOUND_DB = 15.0            # sound: a 20 ms frame within this of the span's loud level (its 95th percentile frame)
SOUND_FLOOR_DBFS = -55.0   # and never quieter than this (silence and room tone stay out)
PERMANENT = frozenset({'out_of_credit', 'key_rejected', 'model_missing'})
QUANTIZATION = 'provider'
_MODEL_ID = re.compile(r'^[A-Za-z0-9._-]+/[A-Za-z0-9._:+-]+$')

# Process-wide, like the phone's: models that refused verbose_json, and the pause after a failure.
_basic_models: set[str] = set()
_paused_until = [0.0]


def reset():
    """Forget what this process learned (tests)."""
    _basic_models.clear()
    _paused_until[0] = 0.0


@dataclass(frozen=True)
class Settings:
    """What compose.cloud-asr.yaml passes the worker. `egress` is the CONNECT proxy (`host:port`); empty means a direct
    connection, for development only (the worker container has no other way out)."""

    model: str = DEFAULT_MODEL
    key_file: str = DEFAULT_KEY_FILE
    egress: str = ''

    def __post_init__(self):
        if not _MODEL_ID.match(self.model):
            raise ValueError('%s must be an OpenRouter model id such as %s' % (MODEL_ENV, DEFAULT_MODEL))
        if self.egress:
            host, sep, port = self.egress.rpartition(':')
            if not sep or not host or not port.isdigit():
                raise ValueError(EGRESS_ENV + ' must be host:port')

    @classmethod
    def from_env(cls, env=None) -> 'Settings | None':
        """None when the switch is off (unset, empty or `off`)."""
        env = os.environ if env is None else env
        switch = (env.get(SWITCH_ENV) or OFF).strip().lower()
        if switch == OFF:
            return None
        if switch != OPENROUTER:
            raise ValueError('%s must be %s or %s' % (SWITCH_ENV, OFF, OPENROUTER))
        return cls((env.get(MODEL_ENV) or DEFAULT_MODEL).strip(), env.get(KEY_FILE_ENV) or DEFAULT_KEY_FILE,
                   (env.get(EGRESS_ENV) or '').strip())


class KeyUnavailable(Exception):
    """`reason` names a condition, never key bytes."""


def read_key(path, data_dir=None) -> str:
    if data_dir and Path(os.path.realpath(path)).is_relative_to(Path(os.path.realpath(data_dir))):
        raise KeyUnavailable('the key file is inside RECAP_DATA_DIR; refusing to use it')
    try:
        raw = Path(path).read_bytes()
    except FileNotFoundError:
        raise KeyUnavailable('the key file is missing') from None
    except OSError as error:
        raise KeyUnavailable('the key file cannot be read (%s)' % error.strerror) from None
    try:
        key = raw.decode('ascii').strip()
    except UnicodeDecodeError:
        raise KeyUnavailable('the key file is not one line of text') from None
    if not key or any(c.isspace() or not c.isprintable() for c in key):
        raise KeyUnavailable('the key file is not one line of text')
    return key


class Failure(Exception):
    def __init__(self, kind: str, status: int | None = None):
        super().__init__(kind)
        self.kind = kind
        self.status = status


def classify(status: int | None) -> str:
    """The phone's `CloudFailureKind.classify`."""
    if status == 402:
        return 'out_of_credit'
    if status in (401, 403):
        return 'key_rejected'
    if status == 404:
        return 'model_missing'
    if status == 429:
        return 'rate_limited'
    if status is not None and 500 <= status <= 599:
        return 'provider_down'
    return 'other'


@dataclass(frozen=True)
class Reply:
    text: str
    words: list | None  # [(start_s, end_s, word)] from the provider, or None
    cost_usd: float | None
    model: str | None = None  # who answered, when not the configured OpenRouter model (for example, a relay model)


def wav(pcm16le: bytes) -> bytes:
    out = io.BytesIO()
    with wave.open(out, 'wb') as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(SAMPLE_RATE)
        w.writeframes(pcm16le)
    return out.getvalue()


def phone_front_end_wav(samples) -> bytes:
    """One span (`array('h')`) as the phone hands it to its cloud engine: the front end (80 Hz high-pass, one gain
    toward -20 dBFS, -1 dBFS peak cap without the span's loudest 1% of frames) from the worker package, as 16-bit WAV. numpy is imported here only."""
    import numpy as np
    from recap_worker import frontend
    x = np.frombuffer(samples.tobytes(), dtype=np.int16).astype(np.float32) / 32768.0
    y = frontend.prepare_speech(x)
    return wav(np.clip(np.rint(y * 32768.0), -32768, 32767).astype('<i2').tobytes())


def request_timeout(audio_bytes: int, seconds: float) -> float:
    """`OpenRouterTranscriber.requestTimeout`."""
    return max(60.0, seconds * 2, ((audio_bytes + 2) // 3 * 4) / 32_768)


def _number(value):
    return isinstance(value, (int, float)) and not isinstance(value, bool) and math.isfinite(value)


def provider_words(root, seconds: float):
    """`OpenRouterTranscriber.words(in:duration:)`: rows with finite times, 0 <= start < duration, end > start (ends
    clamped to the duration) and text. None when there are none."""
    out = []
    rows = root.get('words') if isinstance(root, dict) else None
    for row in rows if isinstance(rows, list) else ():
        if not isinstance(row, dict):
            continue
        start, end = row.get('start'), row.get('end')
        text = row.get('word', row.get('text'))
        if not (_number(start) and _number(end) and isinstance(text, str) and text.strip()):
            continue
        if start < 0 or end <= start or start >= seconds:
            continue
        out.append((float(start), float(min(end, seconds)), text.strip()))
    return out or None


def _http_post(egress: str, body: bytes, headers: dict, timeout: float):
    context = ssl.create_default_context()
    if egress:
        host, _, port = egress.rpartition(':')
        conn = http.client.HTTPSConnection(host, int(port), timeout=timeout, context=context)
        conn.set_tunnel(HOST, PORT)  # TLS to openrouter.ai inside the tunnel: the proxy sees ciphertext only
    else:
        conn = http.client.HTTPSConnection(HOST, PORT, timeout=timeout, context=context)
    try:
        conn.request('POST', ENDPOINT, body=body, headers=headers)
        response = conn.getresponse()
        return response.status, response.read(MAX_REPLY_BYTES)
    finally:
        conn.close()


class OpenRouter:
    """The phone's request, from the worker. `post(body, headers, timeout) -> (status, bytes)` is the HTTP call."""

    def __init__(self, key: str, model: str, egress: str = '', post=None):
        self._key = key
        self.model = model
        self._post = post or (lambda body, headers, timeout: _http_post(egress, body, headers, timeout))

    def _send(self, audio: bytes, seconds: float, verbose: bool):
        encoded = base64.b64encode(audio).decode('ascii')
        body = {'model': self.model, 'input_audio': {'data': encoded, 'format': 'wav'}}
        if verbose:
            body['response_format'] = 'verbose_json'
            body['timestamp_granularities'] = ['word']
        headers = {'Authorization': 'Bearer ' + self._key, 'Content-Type': 'application/json'}
        return self._post(json.dumps(body).encode('utf-8'), headers, request_timeout(len(audio), seconds))

    def transcribe(self, audio: bytes, seconds: float) -> Reply:
        verbose = self.model not in _basic_models
        status, data = self._send(audio, seconds, verbose)
        if verbose and status == 400:  # the phone's `verboseWordsRejected`: one plain retry, remembered per process
            _basic_models.add(self.model)
            LOG.info('openrouter stt: %s refused verbose_json (400); plain text from now on', self.model)
            status, data = self._send(audio, seconds, False)
        if status != 200:
            raise Failure(classify(status), status)
        try:
            root = json.loads(data)
        except ValueError:
            raise Failure('malformed', status) from None
        text = root.get('text') if isinstance(root, dict) else None
        if not isinstance(text, str):
            raise Failure('malformed', status)
        usage = root.get('usage')
        cost = usage.get('cost') if isinstance(usage, dict) else None
        return Reply(text, provider_words(root, seconds), float(cost) if _number(cost) else None)

    def forget_key(self):
        self._key = None


# --- timing ---------------------------------------------------------------------------------------------------------


def _norm(word: str) -> str:
    return ''.join(c for c in word.lower() if c.isalnum())


def align(words: list[str], timed: list) -> list | None:
    """`words` (the cloud's text) with times taken from `timed` ([(start_s, end_s, word)], in order): a word that lines
    up with a timed word takes its times; the words between two lined-up ones share the time between them (the time of
    the timed words they replace, or the gap). None when fewer than `MIN_MATCH` of `words` line up."""
    a = [_norm(w) for _, _, w in (timed or ())]
    b = [_norm(w) for w in words]
    if not any(a) or not any(b):
        return None
    times = [None] * len(words)
    matched = 0

    def spread(j1, j2, lo, hi):
        hi = max(lo, hi)
        step = (hi - lo) / (j2 - j1)
        for k in range(j2 - j1):
            times[j1 + k] = (lo + k * step, lo + (k + 1) * step)

    for tag, i1, i2, j1, j2 in SequenceMatcher(None, a, b, autojunk=False).get_opcodes():
        if tag == 'equal':
            for k in range(i2 - i1):
                times[j1 + k] = timed[i1 + k][:2]
            matched += sum(1 for k in range(j1, j2) if b[k])
        elif tag == 'replace':
            spread(j1, j2, timed[i1][0], timed[i2 - 1][1])
        elif tag == 'insert':
            lo = timed[i1 - 1][1] if i1 > 0 else timed[0][0]
            hi = timed[i1][0] if i1 < len(timed) else lo
            spread(j1, j2, lo, hi)
    if matched < MIN_MATCH * sum(1 for w in b if w):  # words of punctuation only count on neither side
        return None
    return [(s, e, w) for (s, e), w in zip(times, words)]


def sound_seconds(samples) -> float:
    """Seconds of sound in a span as given to the speech model (16-bit, 16 kHz): 20 ms frames within `SOUND_DB` of
    the span's loud level and above `SOUND_FLOOR_DBFS`. Silence and room tone count nothing."""
    import numpy as np
    x = np.frombuffer(samples.tobytes() if hasattr(samples, 'tobytes') else bytes(samples), dtype=np.int16)
    frame = SAMPLE_RATE // 50
    n = len(x) // frame
    if n == 0:
        return 0.0
    f = x[:n * frame].astype(np.float64).reshape(n, frame) / 32768.0
    db = 10 * np.log10(np.mean(f * f, axis=1) + 1e-12)
    loud = db >= max(float(np.percentile(db, 95)) - SOUND_DB, SOUND_FLOOR_DBFS)
    return int(np.count_nonzero(loud)) / 50.0


def sparse(cloud_words: int, samples) -> bool:
    """The cloud gave fewer than `SPARSE_WORDS_PER_S` words per second of sound, in a span with real sound."""
    sound = sound_seconds(samples)
    return sound >= SPARSE_MIN_SOUND_S and cloud_words < SPARSE_WORDS_PER_S * sound


def fuller(local_words: int, cloud_words: int) -> bool:
    return local_words >= max(FULLER_RATIO * cloud_words, cloud_words + FULLER_EXTRA)


RELAY_QUANTIZATION = 'mlx'


def relay_stamp(local: SttStamp, model: str, backup: str) -> SttStamp:
    """Use one fixed stamp per relay model when it answered the most spans in a job."""
    version = ('stt relay v1 (his Macs); word times from the Mac, else lined up with %s; %s where no Mac '
               'could answer, else %s (%s)') % (local.model, backup, local.model, local.version)
    return SttStamp(local.engine, model, RELAY_QUANTIZATION, version)


def relay_only_stamp(local: SttStamp, model: str) -> SttStamp:
    """The stamp when only the Mac relays answered: no paid provider is configured or named."""
    version = ('stt relay v1 (his Macs); word times from the Mac, else lined up with %s; %s where no Mac could '
               'answer (%s)') % (local.model, local.model, local.version)
    return SttStamp(local.engine, model, RELAY_QUANTIZATION, version)


def cloud_stamp(local: SttStamp, model: str) -> SttStamp:
    """One fixed stamp per configuration: the cloud model, and in `version` how times were found and what ran where
    the cloud did not. The rank is the server's (20)."""
    version = ('openrouter audio/transcriptions-v1; word times from the provider, else lined up with %s; %s where the '
               'cloud failed or did not line up (%s)') % (local.model, local.model, local.version)
    return SttStamp(local.engine, model, QUANTIZATION, version)


# --- the wrapper ----------------------------------------------------------------------------------------------------


class CloudSpeech:
    """`asr.SpeechModel` around the local one: Parakeet's words always, the cloud's text where it works (above).

    With `relay_only=True` (the worker's RECAP_STT_RELAY=on and RECAP_WORKER_CLOUD_ASR=off) it is the local
    Parakeet plus the Mac relays only: no provider settings, key file, egress or OpenRouter client are created or
    asked for, and where no Mac can answer Parakeet's own words are kept."""

    def __init__(self, local, settings: Settings | None = None, *, data_dir=None, client=None,
                 prepare=phone_front_end_wav, clock=time.monotonic, relay=None, relay_only=False):
        self.local = local
        self.relay_only = bool(relay_only)
        self.model = '' if self.relay_only else settings.model
        self.prepare = prepare
        self.clock = clock
        self.started = clock()
        self.counts = {'spans': 0, 'provider': 0, 'aligned': 0, 'parakeet': 0, 'failed': 0, 'skipped': 0, 'private': 0,
                       'checked': 0, 'fuller': 0}
        self.sent_s = 0.0
        self.cost_usd = 0.0
        self.cost_known = True
        self.answered = {}  # model -> spans whose text it gave (the stamp names the one with the most)
        self._client = client
        if self.relay_only:
            if relay is None:
                raise ValueError('relay_only needs a relay')
            from . import relay as relay_module
            self._client = relay_module.Chain(relay, None, clock=clock)
        else:
            if settings is None:
                raise ValueError('settings')
            if client is None:
                try:
                    self._client = OpenRouter(read_key(settings.key_file, data_dir), settings.model, settings.egress)
                except KeyUnavailable as error:
                    LOG.warning('openrouter stt off for this job: %s', error)
            if relay is not None:  # relay.py: the Macs in order, the OpenRouter client (or None) as their backup
                from . import relay as relay_module
                self._client = relay_module.Chain(relay, self._client, clock=clock)

    def bind(self, binding):
        """Bind this job's relay requests to its hosted processing job (None clears it)."""
        if self._client is not None and hasattr(self._client, 'bind'):
            self._client.bind(binding)

    @property
    def stamp(self) -> SttStamp:
        if self.counts['provider'] or self.counts['aligned']:
            if self.relay_only:
                best = max(self.answered.items(), key=lambda item: (item[1], item[0]))[0] \
                    if self.answered else self.local.stamp.model
                return relay_only_stamp(self.local.stamp, best)
            best = max(self.answered.items(), key=lambda item: (item[1], item[0] == self.model))[0] \
                if self.answered else self.model
            if best != self.model:
                return relay_stamp(self.local.stamp, best, self.model)
            return cloud_stamp(self.local.stamp, self.model)
        return self.local.stamp

    def _available(self) -> bool:
        if self.relay_only:
            return self._client is not None and self.clock() - self.started < JOB_BUDGET_S
        now = self.clock()
        return (self._client is not None and now >= _paused_until[0]
                and now - self.started < JOB_BUDGET_S)

    def _stop(self, kind: str, status):
        if self.relay_only:
            LOG.warning('stt relay failed: %s; Parakeet for the rest of this job', kind)
            self.counts['failed'] += 1
            self._drop_client()
            return
        pause = PERMANENT_PAUSE_S if kind in PERMANENT else PAUSE_S
        _paused_until[0] = max(_paused_until[0], self.clock() + pause)
        LOG.warning('openrouter stt failed: %s (status %s); Parakeet for the rest of this job, cloud paused %d min',
                    kind, status if status is not None else 'none', pause // 60)
        self.counts['failed'] += 1
        self._drop_client()

    def _drop_client(self):
        client, self._client = self._client, None
        if client is not None and hasattr(client, 'forget_key'):
            client.forget_key()

    def transcribe_local(self, samples):
        """A span the phone marked "No cloud AI" (`asr.transcribe`): the local model only, never the cloud."""
        self.counts['private'] += 1
        return self.local.transcribe(samples)

    def transcribe(self, samples):
        return self.transcribe_spans([(samples, False)])[0]

    def transcribe_spans(self, items):
        """Every span of one job, `[(samples, private)]` in order, to token lists in the same order (`asr.transcribe`).

        The cloud goes first and its requests run side by side (`PARALLEL`), so a job's speech stage takes about as
        long as its slowest request rather than Parakeet over the whole segment plus every request in turn. Parakeet
        runs only for a span that needs it: one marked "No cloud AI", one the cloud did not answer (paused, over the
        job's budget, a failure), one whose reply has no usable word times of its own (its text then takes
        Parakeet's times, or Parakeet's words stand, as before), and one whose reply is far shorter than the sound in
        the span (`sparse`: Parakeet's words stand when they are far fuller)."""
        out = [None] * len(items)
        cloud = []
        for index, (samples, private) in enumerate(items):
            if private:
                out[index] = self.transcribe_local(samples)
            else:
                cloud.append(index)
        replies, sent = {}, set()
        if cloud and self._available():
            client = self._client

            failed = threading.Event()

            def send(index):
                samples = items[index][0]
                seconds = len(samples) / SAMPLE_RATE
                # A request not yet started stays home once one has failed or the job's cloud time is used up.
                if failed.is_set() or not self._available():
                    return index, seconds, None, None, False
                started = self.clock()
                try:
                    reply = client.transcribe(self.prepare(samples), seconds)
                except MemoryError:
                    raise
                except Exception as error:  # noqa: BLE001 - a failure keeps Parakeet's words for this span
                    failed.set()
                    return index, seconds, None, error, True
                if reply is None:  # No relay or provider reply; use the server's local fallback.
                    return index, seconds, None, None, True
                LOG.debug('openrouter stt: 200, %.1f s sent, %.1f s', seconds, self.clock() - started)
                return index, seconds, reply, None, True

            first_error = None
            with ThreadPoolExecutor(max_workers=min(PARALLEL, len(cloud))) as pool:
                for index, seconds, reply, error, attempted in pool.map(send, cloud):
                    if not attempted:
                        continue  # not sent: Parakeet's, counted as skipped below
                    sent.add(index)
                    self.counts['spans'] += 1
                    if error is not None:
                        self.cost_known = False  # a dispatched failure may have incurred upstream cost
                        first_error = first_error or error
                        continue
                    if reply is None:
                        self.cost_known = False
                        continue
                    replies[index] = reply
                    self.sent_s += seconds
                    if reply.cost_usd is None:
                        self.cost_known = False
                    else:
                        self.cost_usd += reply.cost_usd
            if first_error is not None:
                # One pause and one log line for the job, as when the requests went one by one.
                if isinstance(first_error, Failure):
                    self._stop(first_error.kind, first_error.status)
                else:  # a timeout, a refused tunnel, a TLS error: the job goes on with Parakeet
                    self._stop('no_connection' if isinstance(first_error, (OSError, http.client.HTTPException))
                               else 'other', None)
        for index in cloud:
            samples = items[index][0]
            reply = replies.get(index)
            if reply is None:
                if index not in sent:
                    self.counts['skipped'] += 1
                out[index] = self.local.transcribe(samples)
                continue
            out[index] = self._timed(samples, reply)
        return out

    def _timed(self, samples, reply):
        """The cloud's text with word times: the provider's own, else Parakeet's for the same span; Parakeet's words
        when fewer than `MIN_MATCH` of the cloud's line up with either, or when the reply is far shorter than the
        sound in the span and Parakeet heard far more (`sparse`, `fuller`)."""
        words = reply.text.split()
        tokens = None
        if sparse(sum(1 for w in words if _norm(w)), samples):
            self.counts['checked'] += 1
            tokens = self.local.transcribe(samples)
            if fuller(len(words_from_tokens(tokens)), sum(1 for w in words if _norm(w))):
                self.counts['fuller'] += 1
                return tokens
        timed = align(words, reply.words) if reply.words else None
        source = 'provider'
        if timed is None:
            if tokens is None:
                tokens = self.local.transcribe(samples)
            timed = align(words, [(s, e, w) for s, e, w in words_from_tokens(tokens)])
            source = 'aligned'
            if timed is None:
                self.counts['parakeet'] += 1
                return tokens
        self.counts[source] += 1
        model = reply.model or self.model
        self.answered[model] = self.answered.get(model, 0) + 1
        return [Token(' ' + w, float(s), float(max(s, e))) for s, e, w in timed]

    def release(self):
        try:
            if self.relay_only:
                if self.counts['spans'] or self.counts['failed'] or self.counts['skipped'] or self.counts['private']:
                    LOG.info('stt relay only: spans sent %d (%.1f s), Mac word times %d, lined up %d, kept parakeet %d, '
                             'short replies checked %d (parakeet fuller %d), failed %d, skipped %d, private kept local %d',
                             self.counts['spans'], self.sent_s, self.counts['provider'], self.counts['aligned'],
                             self.counts['parakeet'], self.counts['checked'], self.counts['fuller'],
                             self.counts['failed'], self.counts['skipped'], self.counts['private'])
                chain = getattr(self._client, 'counts', None)
                if chain:
                    LOG.info('stt relay only: Macs answered %d, Macs failed or declined %d (%s)',
                             chain['relay'], chain['relay_failed'],
                             ', '.join('%s %d/%d/%d' % (name, c['answered'], c['failed'], c['declined'])
                                       for name, c in getattr(self._client, 'by_agent', {}).items()))
            else:
                if self.counts['spans'] or self.counts['failed'] or self.counts['skipped'] or self.counts['private']:
                    LOG.info('openrouter stt: model %s, spans sent %d (%.1f s), provider times %d, lined up %d, '
                             'kept parakeet %d, short replies checked %d (parakeet fuller %d), failed %d, skipped %d, '
                             'private kept local %d, cost %s',
                             self.model, self.counts['spans'], self.sent_s, self.counts['provider'], self.counts['aligned'],
                             self.counts['parakeet'], self.counts['checked'], self.counts['fuller'],
                             self.counts['failed'], self.counts['skipped'], self.counts['private'],
                             ('$%.4f' % self.cost_usd) if self.cost_known else 'unknown')
                chain = getattr(self._client, 'counts', None)
                if chain:
                    LOG.info('stt relay: Macs answered %d, Macs failed or declined %d, backup answered %d, backup failed '
                             '%d (%s)', chain['relay'], chain['relay_failed'], chain['secondary'],
                             chain['secondary_failed'],
                             ', '.join('%s %d/%d/%d' % (name, c['answered'], c['failed'], c['declined'])
                                       for name, c in getattr(self._client, 'by_agent', {}).items()))
        finally:
            self._drop_client()
            self.local.release()


class LocalLoadFailed(Exception):
    """Parakeet would not load when a span first needed it (the worker reports it as a model load failure)."""

    def __init__(self, kind: str):
        super().__init__(kind)
        self.kind = kind


class LazyLocal:
    """Load Parakeet only when a span needs local transcription.
    If a relay or the provider supplies usable word times, the worker need not hold the local model in memory.
    Cache the first load's stamp across jobs so a job that never loads the model still records what would run."""

    def __init__(self, load, stamps: list):
        self._load = load
        self._stamps = stamps
        self.model = None
        if not stamps:
            # The worker's first job loads it up front, as before: a model that will not load fails the job before
            # any paid cloud call, instead of after (the job would then be retried and paid for again).
            self._ready()

    def _ready(self):
        if self.model is None:
            try:
                self.model = self._load()
            except MemoryError:
                raise
            except Exception as error:  # noqa: BLE001 - named, as an eager load's failure was
                raise LocalLoadFailed(type(error).__name__) from error
            if not self._stamps:
                self._stamps.append(self.model.stamp)
        return self.model

    @property
    def stamp(self):
        return self._stamps[0] if self._stamps else self._ready().stamp

    def transcribe(self, samples):
        return self._ready().transcribe(samples)

    def release(self):
        model, self.model = self.model, None
        if model is not None:
            model.release()


def loader(load_local, settings: Settings, *, data_dir=None, relay=None):
    """The worker's speech loader with the cloud wrapped around the local model (loaded only when needed,
    `LazyLocal`). `relay` (a zero-argument factory of `relay.RelayClient`, or None) puts the Macs in front of the
    cloud."""
    stamps = []
    return lambda: CloudSpeech(LazyLocal(load_local, stamps), settings, data_dir=data_dir,
                               relay=relay() if relay else None)


def relay_only_loader(load_local, relay, *, prepare=phone_front_end_wav, clock=time.monotonic):
    """The speech loader with the Mac relays only and no paid provider/key/egress: Parakeet where no Mac answers."""
    stamps = []
    return lambda: CloudSpeech(LazyLocal(load_local, stamps), relay=relay() if relay else None, relay_only=True,
                               prepare=prepare, clock=clock)
