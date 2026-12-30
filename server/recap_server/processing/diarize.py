"""Voices for one segment: a thin adapter around the speaker models, and a port of the phone's diarization pass
around it (`SpeakerDiarizationPass.swift:134-233`, contract 3.2).

- A new batch at a wall gap of more than 2 s, a backwards step, or 600 s of frames.
- A turn becomes pieces of at least 0.3 s (15 frames) outside forgotten ranges; a piece of at least 1.0 s is embedded.
- `batch_start_ms` is the wall ms of the batch's first frame; `label` is the diarizer's label inside the batch.

The models sit behind `VoiceModel` (load, run on a PCM window, release). In the worker image it is track 1.1's
package (`recap_worker.models.VoiceModel`, which checks every model file against its manifest and clusters at 0.7);
sherpa-onnx directly is a development fallback chosen by name only (`RECAP_WORKER_BACKEND=sherpa`, `asr.backend`).
Tests use fakes. Models are imported only inside `load`.
"""
from __future__ import annotations

import math
import os
from array import array
from pathlib import Path
from typing import Protocol

from .opuslog import FRAME_MS, FRAME_SAMPLES, SAMPLE_RATE, Range
from .result import Batch, DiarizationStamp, Turn, loudness, mark_mixed

MAX_BATCH_FRAMES = 600 * 1000 // FRAME_MS  # 30 000
GAP_MS = 2_000
MIN_PIECE_FRAMES = 15  # 0.3 s
MIN_EMBEDDING_SECONDS = 1.0  # SpeakerDiarizationPass.minimumEmbeddingSeconds
THREADS_ENV = 'RECAP_WORKER_THREADS'


def worker_threads(environ=os.environ) -> int:
    """Intra-op threads for the worker's models (contract 8.2): `RECAP_WORKER_THREADS` from compose, 1 to 4, else 2."""
    try:
        return max(1, min(int(environ.get(THREADS_ENV, '2')), 4))
    except ValueError:
        return 2


INTRA_OP_THREADS = worker_threads()  # contract 8.2, the speech stage's too (`asr`)
SEGMENTATION_FOLDER, SEGMENTATION_FILE = 'pyannote-segmentation-3-0', 'model.onnx'
EMBEDDING_FOLDER, EMBEDDING_FILE = 'wespeaker-resnet34-lm', 'wespeaker_en_voxceleb_resnet34_LM.onnx'
EMBEDDING_MODEL = 'wespeaker-resnet34-lm, phone front end v1 (FluidAudio 0.18.3 embedSpans)'
# sherpa-onnx's own extractor (its own audio front end): its vectors are not the phone's, so profiles match them only
# through a copy `voices.rebuild` made with this same stamp.
SHERPA_EMBEDDING_MODEL = 'wespeaker-resnet34-lm'


class VoiceModel(Protocol):
    stamp: DiarizationStamp

    def turns(self, samples: array) -> list[tuple[str, float, float]]:
        """`(label, start_s, end_s)` in one batch of 16 kHz mono Int16 samples; [] when no speech."""

    def embeddings(self, samples: array, spans: list[tuple[float, float]]) -> list[list[float]]:
        """One 256-float fingerprint per span (seconds) of the same samples."""

    def release(self) -> None:
        ...


def batches(walls, max_frames=MAX_BATCH_FRAMES):
    """Frame index ranges `[a, b)` of the phone's batches (`SegmentBatcher.nextBatch`): at most `max_frames` (600 s
    for voices; the speech pass, `asr.spans`, uses the 30 s the phone's Parakeet takes)."""
    n = len(walls)
    a = 0
    for i in range(1, n + 1):
        if i == n:
            if a < n:
                yield a, n
            break
        last = walls[i - 1]
        if i - a >= max_frames or walls[i] > last + GAP_MS or walls[i] < last:
            yield a, i
            a = i


def diarize(model: VoiceModel, decoded, forgotten=()) -> list[Batch]:
    """Every batch of one decoded segment (`opuslog.DecodedSegment`), forgotten frames already zero in its PCM."""
    pcm, walls = decoded.pcm, decoded.walls
    ranges = tuple(r if isinstance(r, Range) else Range(*r) for r in forgotten)
    out = []
    for a, b in batches(walls):
        count = b - a
        samples = pcm[a * FRAME_SAMPLES:b * FRAME_SAMPLES]
        silenced = [any(r.overlaps(walls[i], walls[i] + FRAME_MS) for r in ranges) for i in range(a, b)]
        through = walls[b - 1] + FRAME_MS
        raw = model.turns(samples) if any(samples) else []
        pieces = []
        for label, start_s, end_s in raw:
            lower = max(0, min(count, math.floor(start_s * 50)))
            upper = max(lower, min(count, math.ceil(end_s * 50)))
            run = None
            for index in range(lower, upper + 1):
                if index < upper and not silenced[index]:
                    if run is None:
                        run = index
                    continue
                if run is not None and index - run >= MIN_PIECE_FRAMES:
                    pieces.append((str(label), run, index))
                run = None
        embedded = [k for k, p in enumerate(pieces) if (p[2] - p[1]) / 50 >= MIN_EMBEDDING_SECONDS]
        vectors = model.embeddings(samples, [(pieces[k][1] / 50, pieces[k][2] / 50) for k in embedded]) if embedded else []
        if len(vectors) != len(embedded):
            raise ValueError('embedding count')
        embeddings = dict(zip(embedded, vectors))
        turns = []
        for k, (label, lo, hi) in enumerate(pieces):
            turns.append(Turn(start_ms=walls[a + lo], end_ms=walls[a + hi - 1] + FRAME_MS, label=label,
                              embedding=embeddings.get(k),
                              loudness_db=loudness(samples[lo * FRAME_SAMPLES:min(len(samples), hi * FRAME_SAMPLES)])))
        mark_mixed(turns)
        out.append(Batch(batch_start_ms=walls[a], through_ms=through, turns=turns))
    return out


# --- adapters -----------------------------------------------------------------------------------------------------


def _float32(samples):
    import numpy as np
    return np.frombuffer(samples.tobytes(), dtype=np.int16).astype(np.float32) / 32768.0


class SherpaVoices:
    """pyannote segmentation 3.0 plus WeSpeaker ResNet34 (256 floats) through sherpa-onnx, CPU, 2 threads."""

    def __init__(self, models_dir: Path, version: str):
        import sherpa_onnx
        root = Path(models_dir)
        embedding = str(root / EMBEDDING_FOLDER / EMBEDDING_FILE)
        config = sherpa_onnx.OfflineSpeakerDiarizationConfig(
            segmentation=sherpa_onnx.OfflineSpeakerSegmentationModelConfig(
                pyannote=sherpa_onnx.OfflineSpeakerSegmentationPyannoteModelConfig(
                    model=str(root / SEGMENTATION_FOLDER / SEGMENTATION_FILE)),
                num_threads=INTRA_OP_THREADS, provider='cpu'),
            embedding=sherpa_onnx.SpeakerEmbeddingExtractorConfig(
                model=embedding, num_threads=INTRA_OP_THREADS, provider='cpu'),
            clustering=sherpa_onnx.FastClusteringConfig(num_clusters=-1, threshold=0.5),
            min_duration_on=0.3, min_duration_off=0.5)
        if not config.validate():
            raise RuntimeError('diarization config invalid')
        self._diarizer = sherpa_onnx.OfflineSpeakerDiarization(config)
        self._extractor = sherpa_onnx.SpeakerEmbeddingExtractor(
            sherpa_onnx.SpeakerEmbeddingExtractorConfig(model=embedding, num_threads=INTRA_OP_THREADS, provider='cpu'))
        self.stamp = DiarizationStamp('sherpa-onnx-offline', 'pyannote-segmentation-3.0', SHERPA_EMBEDDING_MODEL,
                                      version)

    def turns(self, samples):
        if len(samples) < SAMPLE_RATE // 2:
            return []
        result = self._diarizer.process(_float32(samples)).sort_by_start_time()
        return [('S%d' % (int(r.speaker) + 1), float(r.start), float(r.end)) for r in result]

    def embeddings(self, samples, spans):
        audio = _float32(samples)
        out = []
        for start, end in spans:
            stream = self._extractor.create_stream()
            stream.accept_waveform(SAMPLE_RATE, audio[int(start * SAMPLE_RATE):int(end * SAMPLE_RATE)])
            stream.input_finished()
            out.append([float(v) for v in self._extractor.compute(stream)])
        return out

    def release(self):
        self._diarizer = None
        self._extractor = None


class PackageVoices:
    """Track 1.1's `recap_worker.models.VoiceModel`: `load(root, threads, cluster_threshold=0.7)`, `turns(float32) ->
    [(start_s, end_s, speaker)]`, `embed(float32 clip) -> 256 floats`, `close()` (frees the models and trims the
    heap), `stamps`."""

    REQUIRED = ('load', 'turns', 'embed', 'close')
    CLUSTER_THRESHOLD = 0.7  # 1.1's measured value (worker/README.md)

    def __init__(self, models_dir: Path, version: str):
        from recap_worker import models
        self._model = models.VoiceModel.load(Path(models_dir), threads=INTRA_OP_THREADS,
                                             cluster_threshold=self.CLUSTER_THRESHOLD)
        self.stamp = DiarizationStamp('recap-worker', 'pyannote-segmentation-3.0', EMBEDDING_MODEL, version)

    def turns(self, samples):
        return [('S%d' % (int(s) + 1), float(a), float(b)) for a, b, s in self._model.turns(_float32(samples))]

    def embeddings(self, samples, spans):
        audio = _float32(samples)
        return [[float(v) for v in self._model.embed(audio[int(a * SAMPLE_RATE):int(b * SAMPLE_RATE)])]
                for a, b in spans]

    def release(self):
        model, self._model = self._model, None
        if model is not None:
            model.close()


def model_version(models_dir: Path) -> str:
    import hashlib
    import json
    try:
        import sherpa_onnx
        runtime = 'sherpa-onnx ' + getattr(sherpa_onnx, '__version__', 'unknown')
    except ImportError:
        runtime = 'sherpa-onnx unknown'
    digest = None
    manifest = Path(models_dir) / 'manifest.json'
    if manifest.is_file():
        try:
            digest = json.loads(manifest.read_text())['models']['embedding']['files'][EMBEDDING_FILE]
        except (KeyError, TypeError, ValueError):
            digest = None
    if digest is None:
        h = hashlib.sha256()
        with open(Path(models_dir) / EMBEDDING_FOLDER / EMBEDDING_FILE, 'rb') as f:
            for block in iter(lambda: f.read(1 << 20), b''):
                h.update(block)
        digest = h.hexdigest()
    return '%s; model sha256:%s' % (runtime, digest[:12])


def package_stamp(models_dir) -> DiarizationStamp:
    """`PackageVoices`'s stamp without loading a model. The voice relay checks its answers against this stamp
    (`voice_relay`); its version names the pinned fingerprint model's hash."""
    return DiarizationStamp('recap-worker', 'pyannote-segmentation-3.0', EMBEDDING_MODEL, model_version(models_dir))


def load(models_dir) -> VoiceModel:
    from .asr import backend
    version = model_version(models_dir)
    if backend() == 'sherpa':
        return SherpaVoices(models_dir, version)
    return PackageVoices(models_dir, version)
