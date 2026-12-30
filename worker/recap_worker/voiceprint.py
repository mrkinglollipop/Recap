"""Voice fingerprints made exactly as the phone makes them, so a phone voiceprint and a server one match.

The phone (FluidAudio 0.18.3, `OfflineEmbeddingExtractor.embedSpans`, pinned in project.yml) embeds a
span of speech like this, and this module repeats every step:

1. The span is cut into the fewest equal pieces of at most 10 s (`spanPieces`).
2. Each piece is repeated end to end until it fills a 10 s window of 160,000 samples (`tiledWindow`).
3. `FBank.mlmodelc` turns the window into 998 x 80 log-mel features: samples times 2^15, 25 ms frames
   every 10 ms without edge padding, each frame's mean removed, pre-emphasis 0.97, Hamming window,
   512-point power spectrum, 80 Kaldi mel bands from 20 Hz to 8 kHz, log(energy + 1e-6) floored at
   1e-6, then each band's mean over the window subtracted (`SilenceAwareFbank` takes that mean over
   frames that are not exact digital silence when the window has some).
4. `Embedding.mlmodelc` (WeSpeaker ResNet34, the weights of pyannote/wespeaker-voxceleb-resnet34-LM,
   stored as fp16 on the phone) gives 256 numbers, which it L2-normalises.
5. The span's vector is the plain mean of its pieces' unit vectors (not normalised again; the app
   normalises when it stores or compares, `VoiceMath.swift`).

No dither and no randomness: the same audio gives the same vector. sherpa-onnx's own front end is not
used here because its speaker-embedding stream fixes a Povey window, a 7.6 kHz top band and edge
padding (sherpa-onnx 1.13.8 `features.h`), none of which the phone uses. The network itself runs from
the same ONNX file the worker already pins (`fetch_models.py`, role `embedding`); its weights equal the
phone's to fp16 precision (worker/README.md, "Phone parity").
"""
from __future__ import annotations

from pathlib import Path

import numpy as np

SAMPLE_RATE = 16_000
WINDOW_SAMPLES = 160_000          # FluidAudio `samplesPerWindow`: 10 s
FRAME_LENGTH = 400                # SilenceAwareFbank.frameLength
FRAME_SHIFT = 160                 # SilenceAwareFbank.frameShift
FRAMES = (WINDOW_SAMPLES - FRAME_LENGTH) // FRAME_SHIFT + 1   # 998, FBank.mlmodelc's output
FFT_SIZE = 512
MEL_BINS = 80
LOW_FREQ = 20.0
HIGH_FREQ = SAMPLE_RATE / 2       # Kaldi high_freq 0 means the Nyquist frequency
PREEMPHASIS = np.float32(0.97)
LOG_FLOOR = np.float32(1e-6)      # FBank.mlmodelc `_fbank_eps` (0x1.0c6f7ap-20)
EMBEDDING_SIZE = 256
# Named in the embedding stamp of every result: change it whenever a step above changes.
FRONT_END = 'phone front end v1 (FluidAudio 0.18.3 embedSpans)'


def _mel(f: np.ndarray) -> np.ndarray:
    return 1127.0 * np.log(1.0 + f / 700.0)


def mel_banks() -> np.ndarray:
    """Kaldi's triangular mel filters, 80 x 257 (the last FFT bin is zero), as FBank.mlmodelc holds them."""
    low, high = _mel(LOW_FREQ), _mel(HIGH_FREQ)
    delta = (high - low) / (MEL_BINS + 1)
    b = np.arange(MEL_BINS, dtype=np.float64)[:, None]
    left, center, right = low + b * delta, low + (b + 1) * delta, low + (b + 2) * delta
    mel = _mel(SAMPLE_RATE / FFT_SIZE * np.arange(FFT_SIZE // 2, dtype=np.float64))[None, :]
    up = (mel - left) / (center - left)
    down = (right - mel) / (right - center)
    banks = np.maximum(0.0, np.minimum(up, down))
    return np.pad(banks, ((0, 0), (0, 1))).astype(np.float32)


def hamming() -> np.ndarray:
    n = np.arange(FRAME_LENGTH, dtype=np.float64)
    return (0.54 - 0.46 * np.cos(2 * np.pi * n / (FRAME_LENGTH - 1))).astype(np.float32)


_MEL = mel_banks()
_WINDOW = hamming()


def silent_frames(window: np.ndarray) -> np.ndarray:
    """Frames whose 400 samples are all exactly zero (SilenceAwareFbank.silentFrames)."""
    nonzero = np.concatenate([[0], np.cumsum(window != 0)])
    starts = np.arange(FRAMES) * FRAME_SHIFT
    return nonzero[starts + FRAME_LENGTH] == nonzero[starts]


def fbank(window: np.ndarray) -> np.ndarray:
    """998 x 80 features of one 10 s window of float samples in [-1, 1], as the phone computes them."""
    window = np.asarray(window, dtype=np.float32)
    if window.shape != (WINDOW_SAMPLES,):
        raise ValueError(f'a window is {WINDOW_SAMPLES} samples, got {window.shape}')
    scaled = window * np.float32(1 << 15)
    idx = np.arange(FRAMES)[:, None] * FRAME_SHIFT + np.arange(FRAME_LENGTH)[None, :]
    frames = scaled[idx]
    frames = frames - frames.mean(axis=1, keepdims=True)
    previous = np.concatenate([frames[:, :1], frames[:, :-1]], axis=1)
    frames = (frames - PREEMPHASIS * previous) * _WINDOW
    spectrum = np.fft.rfft(frames, n=FFT_SIZE, axis=1)
    power = (spectrum.real ** 2 + spectrum.imag ** 2).astype(np.float32)
    mel = power @ _MEL.T
    logmel = np.log(np.maximum(mel + LOG_FLOOR, LOG_FLOOR)).astype(np.float32)
    silent = silent_frames(window)
    voiced = ~silent
    if voiced.any() and silent.any():
        return logmel - logmel[voiced].mean(axis=0, keepdims=True)
    return logmel - logmel.mean(axis=0, keepdims=True)


def span_pieces(count: int, window: int = WINDOW_SAMPLES) -> list[tuple[int, int]]:
    """The fewest equal pieces of at most `window` samples (OfflineEmbeddingExtractor.spanPieces)."""
    if count <= 0:
        return []
    n = (count + window - 1) // window
    return [(count * i // n, count * (i + 1) // n) for i in range(n)]


def tiled(piece: np.ndarray, length: int = WINDOW_SAMPLES) -> np.ndarray:
    """`piece` repeated end to end to fill `length` samples (OfflineEmbeddingExtractor.tiledWindow)."""
    if len(piece) == 0:
        return np.zeros(length, dtype=np.float32)
    reps = -(-length // len(piece))
    return np.tile(np.asarray(piece, dtype=np.float32), reps)[:length]


class PhoneEmbedder:
    """The phone's span embedding on CPU: this module's front end, then the pinned ONNX network.

    `embed(samples)` takes one span (float32 mono 16 kHz) and returns 256 float32: the mean of its
    pieces' unit vectors, exactly what FluidAudio hands the app for that span.
    """

    def __init__(self, onnx_path: Path | str, threads: int = 2, batch: int = 8) -> None:
        import onnxruntime as ort
        opts = ort.SessionOptions()
        opts.intra_op_num_threads = threads
        opts.inter_op_num_threads = 1
        opts.execution_mode = ort.ExecutionMode.ORT_SEQUENTIAL
        self._session = ort.InferenceSession(str(onnx_path), sess_options=opts, providers=['CPUExecutionProvider'])
        inputs = self._session.get_inputs()
        if len(inputs) != 1 or inputs[0].shape[-1] != MEL_BINS:
            raise ValueError(f'{onnx_path}: expected one (batch, frames, {MEL_BINS}) input')
        self._input = inputs[0].name
        self._batch = max(1, batch)
        self.dim = EMBEDDING_SIZE

    def _run(self, windows: list[np.ndarray]) -> np.ndarray:
        if self._session is None:
            raise RuntimeError('voice models released')
        feats = np.stack([fbank(w) for w in windows])
        out = np.asarray(self._session.run(None, {self._input: feats})[0], dtype=np.float32).reshape(len(windows), -1)
        if out.shape[1] != EMBEDDING_SIZE:
            raise ValueError(f'embedding model gives {out.shape[1]} values, expected {EMBEDDING_SIZE}')
        norms = np.maximum(np.linalg.norm(out, axis=1, keepdims=True), 1e-12)
        return out / norms

    def embed(self, samples: np.ndarray) -> np.ndarray:
        samples = np.asarray(samples, dtype=np.float32)
        windows = [tiled(samples[s:e]) for s, e in span_pieces(len(samples))]
        if not windows:
            raise ValueError('empty span')
        vectors = [self._run(windows[i:i + self._batch]) for i in range(0, len(windows), self._batch)]
        return np.concatenate(vectors).mean(axis=0).astype(np.float32)

    def close(self) -> None:
        self._session = None
