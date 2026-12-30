"""Speech for one segment: the phone's batches and spans around a speech model that hears what the phone's hears.

The default is Parakeet TDT 0.6B **v2** int8 through sherpa-onnx with **no speech gate**.
This avoids dropping quiet speech before transcription. Parakeet v3 with Silero is an explicit option
(`RECAP_WORKER_ASR_MODEL=parakeet-v3`, `RECAP_WORKER_SPEECH_GATE=silero`).

The decoded frames are cut exactly where the phone cuts them before its Parakeet runs:
- batches (`SegmentBatcher.nextBatch` with `maxChunkSeconds: 30`, `TranscriberRuntime.swift:220`): at most 30 s of
  frames, a new batch at a wall gap of more than 2 s or a backwards step (`diarize.batches`, the same rule);
- spans (`SegmentBatcher.transcribe`): a batch is cut at every frame a forgotten range covers, and where a forgotten
  range falls inside a clock gap; covered frames are never sent. A span that is all zeros is not sent either.
Each span is one model call and one piece, as on the phone (one `ParakeetEngine` session and one transcript chunk per
span). Inside the call the worker's own code runs (`recap_worker.pipeline.window_words`, not a copy): the phone's
front end (`recap_worker.frontend`: 80 Hz high-pass, one gain toward -20 dBFS, at most +30 dB, -1 dBFS peak cap
without the loudest 1% of frames, soft limiter) and,
with no gate, FluidAudio 0.18.3's windows of at most 14.96 s, stitched; with `silero`, Silero VAD on the prepared
audio and pieces of at most 15 s at quiet points.

The model sits behind `SpeechModel` (load, transcribe one span, release). In the worker image it is track 1.1's
inference package (`recap_worker.models.SpeechModel`), which checks every model file against the hashes pinned in its
code; sherpa-onnx directly is a development fallback only, chosen by name (`RECAP_WORKER_BACKEND=sherpa`), never
silently. Tests use fakes. Models and numpy are imported only inside `load`, so the API's process never loads them.
"""
from __future__ import annotations

import os
from array import array
from dataclasses import dataclass
from pathlib import Path
from typing import Protocol

from . import diarize
from .diarize import batches as phone_batches
from .opuslog import FRAME_MS, FRAME_SAMPLES, Range
from .result import Piece, SttStamp

BATCH_FRAMES = 30 * 1000 // FRAME_MS  # 1 500: the phone's Parakeet batches (maxChunkSeconds 30)
INTRA_OP_THREADS = diarize.INTRA_OP_THREADS  # contract 8.2: `diarize.worker_threads`
INTER_OP_THREADS = 1
ENGINE = 'recap-server'
QUANTIZATION = 'int8'
# `asr_model` (the names `recap_worker.models.ASR_MODELS` takes) -> (stamped model id, models folder, manifest role).
# The folders and roles are `recap_worker.models.LAYOUT`'s; a test holds them equal to that module's source.
ASR_MODELS = {
    'parakeet-v2': ('parakeet-tdt-0.6b-v2', 'parakeet-tdt-0.6b-v2-int8', 'asr-v2'),
    'parakeet-v3': ('parakeet-tdt-0.6b-v3', 'parakeet-tdt-0.6b-v3-int8', 'asr'),
}
SPEECH_GATES = ('none', 'silero')
DEFAULT_ASR_MODEL = 'parakeet-v2'
DEFAULT_SPEECH_GATE = 'none'
ASR_MODEL_ENV = 'RECAP_WORKER_ASR_MODEL'
SPEECH_GATE_ENV = 'RECAP_WORKER_SPEECH_GATE'
BACKEND_ENV = 'RECAP_WORKER_BACKEND'
FILES = ('encoder.int8.onnx', 'decoder.int8.onnx', 'joiner.int8.onnx', 'tokens.txt')
# What ran before the model, in every stamp's `version` (contract 3.1): the phone's front end, then the gate.
FRONT_END = 'phone front end v1 (TranscriptionAudio, FluidAudio 0.18.3 windows)'
GATE_STAMPS = {'none': 'no gate', 'silero': 'silero-vad 0.35'}


@dataclass(frozen=True)
class Token:
    text: str
    start_s: float  # inside the span
    end_s: float


@dataclass(frozen=True)
class Choice:
    """Which speech model and gate the worker runs (contract 3.2)."""

    asr_model: str = DEFAULT_ASR_MODEL
    speech_gate: str = DEFAULT_SPEECH_GATE

    def __post_init__(self):
        if self.asr_model not in ASR_MODELS:
            raise ValueError('%s must be one of %s' % (ASR_MODEL_ENV, ', '.join(ASR_MODELS)))
        if self.speech_gate not in SPEECH_GATES:
            raise ValueError('%s must be one of %s' % (SPEECH_GATE_ENV, ', '.join(SPEECH_GATES)))

    @classmethod
    def from_env(cls, env=None):
        env = os.environ if env is None else env
        return cls(env.get(ASR_MODEL_ENV) or DEFAULT_ASR_MODEL, env.get(SPEECH_GATE_ENV) or DEFAULT_SPEECH_GATE)

    @property
    def model_name(self) -> str:
        return ASR_MODELS[self.asr_model][0]

    @property
    def folder(self) -> str:
        return ASR_MODELS[self.asr_model][1]

    @property
    def role(self) -> str:
        return ASR_MODELS[self.asr_model][2]


def stamp(choice: Choice, runtime: str, sha256: str) -> SttStamp:
    """`stt` of a result: the model id, and in `version` the runtime, the encoder's hash, the front end and the gate,
    so a result says what made it. The phone keeps each distinct stamp as its own `stt_engine` row."""
    version = '%s; model sha256:%s; %s, %s' % (runtime, sha256[:12], FRONT_END, GATE_STAMPS[choice.speech_gate])
    return SttStamp(ENGINE, choice.model_name, QUANTIZATION, version)


class SpeechModel(Protocol):
    stamp: SttStamp

    def transcribe(self, samples: array) -> list[Token]:
        """One span: 16 kHz mono Int16 (`array('h')`) of at most 30 s, the phone's front end not yet applied. Returns
        its words (or sub-word tokens; one starting with a space starts a word), seconds from the span's start."""

    def release(self) -> None:
        ...


def spans(walls, ranges=()):
    """Frame index ranges `[a, b)` the phone transcribes, each inside one of its batches: `SegmentBatcher.transcribe`
    drops every frame a forgotten range overlaps, and cuts where a forgotten range lies in a clock gap."""
    ranges = tuple(r if isinstance(r, Range) else Range(*r) for r in ranges)
    for a, b in phone_batches(walls, max_frames=BATCH_FRAMES):
        start = None
        for i in range(a, b):
            wall = walls[i]
            if any(r.overlaps(wall, wall + FRAME_MS) for r in ranges):
                if start is not None:
                    yield start, i
                start = None
                continue
            if start is not None and any(r.overlaps(walls[start], wall + FRAME_MS) for r in ranges):
                yield start, i
                start = None
            if start is None:
                start = i
        if start is not None:
            yield start, b


def words_from_tokens(tokens):
    """Sub-word tokens to words: a token that starts with a space (or SentencePiece's '▁') starts a new word."""
    words = []
    for token in tokens:
        raw = token.text.replace('▁', ' ')
        if not raw.strip():
            continue
        if not words or raw[:1].isspace():
            words.append([token.start_s, token.end_s, raw.strip()])
        else:
            words[-1][1] = max(words[-1][1], token.end_s)
            words[-1][2] += raw.strip()
    return words


def wall_at(walls, a, b, seconds, *, end=False):
    """Wall ms of a time `seconds` into the span `[a, b)`, as `SegmentBatcher.map`'s `wall(_:end:)`: the frame it falls
    in plus its offset in that frame; an end on a frame boundary belongs to the frame before it, so a word that ends
    where a clock gap of up to 2 s was joined ends before the gap, not after it. The span's frames are back to back on
    the phone's timeline across such a gap, as the phone hands them to its model."""
    duration = (b - a) * FRAME_MS
    offset = max(0, min(duration, int(round(seconds * 1000))))
    if offset == duration:
        return walls[b - 1] + FRAME_MS
    if end and offset > 0 and offset % FRAME_MS == 0:
        return walls[a + offset // FRAME_MS - 1] + FRAME_MS
    return walls[a + offset // FRAME_MS] + offset % FRAME_MS


def touches(walls, a, b, ranges) -> bool:
    """Whether the span `[a, b)` touches any of `ranges` (wall ms), clock gaps joined inside the span included."""
    if not ranges:
        return False
    lo = min(walls[a:b])
    hi = max(walls[a:b]) + FRAME_MS
    return any((r if isinstance(r, Range) else Range(*r)).overlaps(lo, hi) for r in ranges)


def transcribe(model: SpeechModel, decoded, forgotten=(), *, private=()) -> list[Piece]:
    """Every piece of one decoded segment (`opuslog.DecodedSegment`), forgotten frames already zero in its PCM;
    `forgotten` are the segment's forgotten ranges in wall ms (`opuslog.Range` or `(start_ms, end_ms)`).

    `private` are the ranges the phone marked "No cloud AI". A span that touches one goes to the model's
    `transcribe_local` when it has one (`cloud_asr.CloudSpeech`: its local model, nothing leaves the server); a model
    without it is local already. The spans themselves do not change, so the local words are the same either way."""
    pcm, walls = decoded.pcm, decoded.walls
    local = getattr(model, 'transcribe_local', None) or model.transcribe
    heard = []
    for a, b in spans(walls, forgotten):
        samples = pcm[a * FRAME_SAMPLES:b * FRAME_SAMPLES]
        if any(samples):
            heard.append((a, b, samples, touches(walls, a, b, private)))
    # A model that can hear many spans at once (`cloud_asr.CloudSpeech`: its cloud requests run side by side) gets
    # them all; the result is the same as span by span, in the same order.
    many = getattr(model, 'transcribe_spans', None)
    if many is not None:
        outs = many([(samples, private_span) for _, _, samples, private_span in heard])
    else:
        outs = [(local if private_span else model.transcribe)(samples) for _, _, samples, private_span in heard]
    pieces = []
    for (a, b, _, _), tokens in zip(heard, outs):
        words = [[wall_at(walls, a, b, s), wall_at(walls, a, b, e, end=True), w]
                 for s, e, w in words_from_tokens(tokens)]
        if not words:
            continue
        for word in words:
            word[1] = max(word[0], word[1])
        text = ' '.join(w[2] for w in words)
        start, stop = words[0][0], max(w[1] for w in words)
        if stop <= start:
            start, stop = walls[a], walls[b - 1] + FRAME_MS
        pieces.append(Piece(start, stop, text, words))
    return pieces


# --- adapters -----------------------------------------------------------------------------------------------------


def _float32(samples):
    import numpy as np
    return np.frombuffer(samples.tobytes(), dtype=np.int16).astype(np.float32) / 32768.0


class _PhoneSpans:
    """One span through the worker's own speech pass (`recap_worker.pipeline.window_words`): the phone's front end,
    then FluidAudio's windows (no gate) or Silero's speech regions, over `self._engine` (`transcribe(float32) ->
    [Token(text, start, duration)]`, and `speech_regions(float32)` for Silero)."""

    _engine = None
    _config = None

    def _bind(self, choice: Choice):
        from recap_worker import pipeline
        self._window_words = pipeline.window_words
        self._config = pipeline.speech_config(gate=choice.speech_gate, asr_model=choice.asr_model)

    def transcribe(self, samples):
        if self._engine is None:
            raise RuntimeError('speech model released')
        words, _ = self._window_words(_float32(samples), 0.0, self._engine, self._config)
        return [Token(' ' + w.text.strip(), float(w.start), float(w.end)) for w in words if w.text.strip()]


class PackageSpeech(_PhoneSpans):
    """Track 1.1's `recap_worker.models.SpeechModel`: `load(root, threads, asr_model=, speech_gate=)` (checks every
    file against the hashes pinned in that module), `speech_regions(float32)` (Silero only), `transcribe(float32) ->
    [Token(text, start, duration)]`, `close()` (frees the model and trims the heap), `stamps['asr']`."""

    REQUIRED = ('load', 'speech_regions', 'transcribe', 'close')

    def __init__(self, models_dir: Path, choice: Choice, runtime: str):
        from recap_worker import models
        self._engine = models.SpeechModel.load(Path(models_dir), threads=INTRA_OP_THREADS,
                                               asr_model=choice.asr_model, speech_gate=choice.speech_gate)
        self._bind(choice)
        self.stamp = stamp(choice, runtime, self._engine.stamps['asr'].sha256)

    def release(self):
        engine, self._engine = self._engine, None
        if engine is not None:
            engine.close()


class _SherpaEngine:
    def __init__(self, folder: Path):
        import sherpa_onnx
        self._recognizer = sherpa_onnx.OfflineRecognizer.from_transducer(
            encoder=str(folder / FILES[0]), decoder=str(folder / FILES[1]), joiner=str(folder / FILES[2]),
            tokens=str(folder / FILES[3]), num_threads=INTRA_OP_THREADS, model_type='nemo_transducer',
            provider='cpu')

    def transcribe(self, samples):
        import numpy as np
        stream = self._recognizer.create_stream()
        stream.accept_waveform(16_000, np.ascontiguousarray(samples, dtype=np.float32))
        self._recognizer.decode_stream(stream)
        result = stream.result
        starts = [float(t) for t in result.timestamps]
        durations = [float(d) for d in getattr(result, 'durations', [])]
        out = []
        for i, text in enumerate(result.tokens):
            if len(durations) == len(starts) and durations[i] > 0:
                duration = durations[i]
            elif i + 1 < len(starts):
                duration = max(0.0, starts[i + 1] - starts[i])
            else:
                duration = 0.08
            out.append(_EngineToken(text, starts[i], duration))
        return out


@dataclass(frozen=True)
class _EngineToken:  # `recap_worker.models.Token`'s fields
    text: str
    start: float
    duration: float


class SherpaSpeech(_PhoneSpans):
    """The development fallback: the chosen Parakeet straight through sherpa-onnx, CPU, 2 intra-op threads, with the
    same front end and windows but no check of the model files. No Silero here: `silero` is refused."""

    def __init__(self, models_dir: Path, choice: Choice, runtime: str):
        if choice.speech_gate != 'none':
            raise ValueError('the sherpa fallback has no speech gate; use the package backend for silero')
        self._engine = _SherpaEngine(Path(models_dir) / choice.folder)
        self._bind(choice)
        self.stamp = stamp(choice, runtime, encoder_sha256(models_dir, choice))

    def release(self):
        self._engine = None


def runtime() -> str:
    try:
        import sherpa_onnx
        return 'sherpa-onnx ' + getattr(sherpa_onnx, '__version__', 'unknown')
    except ImportError:
        return 'sherpa-onnx unknown'


def encoder_sha256(models_dir: Path, choice: Choice) -> str:
    """The chosen model's encoder hash for the fallback's stamp: from the models' manifest (`fetch_models.py` writes
    it, under the model's own role), else computed."""
    import hashlib
    import json
    manifest = Path(models_dir) / 'manifest.json'
    if manifest.is_file():
        try:
            return json.loads(manifest.read_text())['models'][choice.role]['files'][FILES[0]]
        except (KeyError, TypeError, ValueError):
            pass
    h = hashlib.sha256()
    with open(Path(models_dir) / choice.folder / FILES[0], 'rb') as f:
        for block in iter(lambda: f.read(1 << 20), b''):
            h.update(block)
    return h.hexdigest()


def backend(env=None) -> str:
    """`package` (track 1.1's checked models; the default, and the only one the worker image uses) or `sherpa` (the
    unverified development fallback: no hash check), chosen by name only."""
    choice = (os.environ if env is None else env).get(BACKEND_ENV, 'package')
    if choice not in ('package', 'sherpa'):
        raise ValueError(BACKEND_ENV + ' must be package or sherpa')
    return choice


def load(models_dir, choice: Choice | None = None) -> SpeechModel:
    choice = choice or Choice()
    if backend() == 'sherpa':
        return SherpaSpeech(models_dir, choice, runtime())
    return PackageSpeech(models_dir, choice, runtime())
