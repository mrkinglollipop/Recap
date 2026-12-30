"""The phone's speech front end, so the server's Parakeet hears what the phone's Parakeet hears.

Two halves, each copied from the code the phone runs:

1. `prepare_speech`: `Core/Audio/TranscriptionAudio.swift`. Per span of pendant audio, a fourth-order
   Butterworth high-pass at 80 Hz (two RBJ biquads, transposed direct form II, state starting at zero),
   then one fixed gain for the whole span toward -20 dBFS RMS, at most +30 dB, and never so much that
   the span's speech peaks pass -1 dBFS. Level and peak are measured without the loudest 1% of the
   span's 20 ms frames (0.3 s of a 30 s span), so one clap, door or shout cannot hold quiet speech
   down; those frames are rounded off by a soft limiter (linear to -6 dBFS, never past -1 dBFS).
   The result is rounded to 16-bit samples, as the phone hands Parakeet Int16 PCM.
   The phone transcribes in batches of at most 30 s (`TranscriberRuntime.swift`, `maxChunkSeconds: 30`;
   `SegmentBatcher.swift` also starts a new batch after a clock gap of more than 2 s), and each batch is
   one span unless a forgotten range cuts it; forgotten samples stay exactly zero. The server sees one
   timeline with gaps and masked ranges already zero, so `batches` cuts at 30 s and at zero runs of
   more than 2 s, and `prepare_speech` also cuts a span at any zero run of one 20 ms frame or more.
2. `windows`: how FluidAudio 0.18.3 (the phone's Parakeet TDT v3 runtime) cuts audio longer than its
   encoder's 15 s: windows of 14.96 s, each start near its 12.96 s grid point (2.0 s overlap) but moved
   to a near-silent boundary within 4 s when there is one (else an energy valley within 0.5 s), the
   last one end-aligned (filled backwards with real audio, ending at the last frame above FluidAudio's
   speech floor). Audio of at most 15 s is one window. `stitch` joins the windows' words: where two windows both heard a word,
   the copy farther from its own window's edge is kept.

Not copied: FluidAudio keeps the tokens of a window's back-filled prefix suppressed and merges seams
by token sequence; `stitch` instead keeps, of two copies of one word, the one farther from its window's
edge. The phone leaves imported (non-pendant) audio unprocessed; the server cannot tell imports apart,
so it treats all audio as pendant audio. A clock gap of 20 ms to 2 s is joined on the phone but is a
zero run here, so it splits the gain span.
"""
from __future__ import annotations

import bisect
import math
from typing import Protocol, Sequence

import numpy as np

SAMPLE_RATE = 16_000

# TranscriptionAudio.swift: targetDBFS, ceilingDBFS, kneeDBFS, maximumGainDB, loudestShare
TARGET_DBFS = -20.0
CEILING_DBFS = -1.0
KNEE_DBFS = -6.0
MAXIMUM_GAIN_DB = 30.0
LOUDEST_SHARE = 0.01  # of a span's 20 ms frames, left out of its level and peak
# TranscriptionAudio.swift:15-17: 80 Hz, the two Q values of a fourth-order Butterworth.
HIGH_PASS_HZ = 80.0
BUTTERWORTH_Q = (0.541196100146197, 1.306562964876377)

# The phone's batches: TranscriberRuntime.swift:220 (maxChunkSeconds 30) and SegmentBatcher.swift:58
# (a new batch after a clock gap of more than 2 000 ms).
BATCH_SECONDS = 30.0
BATCH_GAP_SECONDS = 2.0
FRAME_SAMPLES = 320  # one 20 ms pendant frame, the phone's forget granularity

# FluidAudio 0.18.3, Sources/FluidAudio/Shared/ASRConstants.swift:12,15,18,31 and
# ASR/Parakeet/SlidingWindow/TDT/ChunkProcessor.swift:32,87-101,1567. v3 has no mel-context prepend
# (AsrTypes.swift:97), so a window is the full encoder input less one mel hop, frame-aligned.
MAX_MODEL_SAMPLES = 240_000
MEL_HOP = 160
ENCODER_FRAME = 1_280
MINIMUM_SAMPLES = 4_800  # 0.3 s; FluidAudio refuses shorter audio
WINDOW_SAMPLES = (MAX_MODEL_SAMPLES - MEL_HOP) // ENCODER_FRAME * ENCODER_FRAME  # 239 360, 14.96 s
OVERLAP_SAMPLES = min(32_000, WINDOW_SAMPLES // 2) // ENCODER_FRAME * ENCODER_FRAME  # 32 000, 2.0 s
STRIDE_SAMPLES = (WINDOW_SAMPLES - OVERLAP_SAMPLES) // ENCODER_FRAME * ENCODER_FRAME  # 207 360, 12.96 s
SPEECH_RMS_FLOOR = 0.0005
# ChunkProcessor.swift:425-430 and the two adaptive thresholds (`isNearSilenceBoundary`,
# `isUsableValleyBoundary`): how window starts move to pauses.
SILENCE_SEARCH_SECONDS = 4.0
VALLEY_SEARCH_SECONDS = 0.5
MINIMUM_OVERLAP_SAMPLES = 6 * ENCODER_FRAME
SILENCE_RATIO = 0.05
VALLEY_RATIO = 0.35
_LONGEST_WORD = 10.0  # seconds; only words this close can be the same word


def _coefficients() -> list[tuple[float, float, float, float]]:
    omega = 2 * math.pi * HIGH_PASS_HZ / SAMPLE_RATE
    cosine, sine = math.cos(omega), math.sin(omega)
    out = []
    for q in BUTTERWORTH_Q:
        alpha = sine / (2 * q)
        a0 = 1 + alpha
        out.append(((1 + cosine) / (2 * a0), -(1 + cosine) / a0, -2 * cosine / a0, (1 - alpha) / a0))
    return out


_SECTIONS = _coefficients()


def high_pass(samples: np.ndarray) -> np.ndarray:
    """`TranscriptionAudio.highPass`: float64 out, the same operations in the same order."""
    out = np.asarray(samples, dtype=np.float64).tolist()
    for b0, b1, a1, a2 in _SECTIONS:
        z1 = z2 = 0.0
        for i, x in enumerate(out):
            y = b0 * x + z1
            z1 = b1 * x - a1 * y + z2
            z2 = b0 * x - a2 * y
            out[i] = y
    return np.asarray(out, dtype=np.float64)


def level(filtered: np.ndarray) -> tuple[float, float]:
    """`TranscriptionAudio.level`: (RMS, peak) of a span without its loudest `LOUDEST_SHARE` of 20 ms frames.

    Frames are `FRAME_SAMPLES` long (the last may be shorter), ranked by energy; the `floor(share * count)`
    loudest are left out, so a span shorter than 100 frames (2 s) keeps them all."""
    n = len(filtered)
    starts = range(0, n, FRAME_SAMPLES)
    energies = [float(np.dot(filtered[s:s + FRAME_SAMPLES], filtered[s:s + FRAME_SAMPLES])) for s in starts]
    drop = int(math.floor(LOUDEST_SHARE * len(energies)))
    # Ties: the later frame counts as louder, as in the Swift sort.
    order = sorted(range(len(energies)), key=lambda i: (energies[i], i))
    kept = sorted(order[:len(order) - drop])
    energy, count, peak = 0.0, 0, 0.0
    for i in kept:
        frame = filtered[i * FRAME_SAMPLES:(i + 1) * FRAME_SAMPLES]
        energy += energies[i]
        count += len(frame)
        peak = max(peak, float(np.max(np.abs(frame))))
    return math.sqrt(energy / count), peak


def limit(x: np.ndarray) -> np.ndarray:
    """`TranscriptionAudio.limit`: linear up to the knee, then a tanh curve that never passes the ceiling."""
    knee, ceiling = 10 ** (KNEE_DBFS / 20), 10 ** (CEILING_DBFS / 20)
    room = ceiling - knee
    magnitude = np.abs(x)
    over = magnitude > knee
    out = np.array(x, dtype=np.float64)
    out[over] = np.sign(x[over]) * (knee + room * np.tanh((magnitude[over] - knee) / room))
    return out


def process(samples: np.ndarray) -> np.ndarray:
    """`TranscriptionAudio.process` on one span: float32 in [-1, 1) in, float32 on the Int16 grid out."""
    samples = np.asarray(samples)
    if len(samples) == 0:
        return np.zeros(0, dtype=np.float32)
    filtered = high_pass(samples)
    if not float(np.max(np.abs(filtered))) > 0:
        return np.zeros(len(samples), dtype=np.float32)
    rms, peak = level(filtered)
    gain = 10 ** (MAXIMUM_GAIN_DB / 20)
    if rms > 0:
        gain = min(gain, 10 ** (TARGET_DBFS / 20) / rms)
    if peak > 0:
        gain = min(gain, 10 ** (CEILING_DBFS / 20) / peak)
    scaled = limit(filtered * gain) * 32768
    rounded = np.sign(scaled) * np.floor(np.abs(scaled) + 0.5)  # Swift .rounded(): half away from zero
    return (np.clip(rounded, -32768, 32767) / 32768).astype(np.float32)


def _zero_runs(samples: np.ndarray, minimum: int) -> list[tuple[int, int]]:
    """Runs of exact zeros at least `minimum` samples long, as half-open (start, end)."""
    zero = np.concatenate(([False], np.asarray(samples) == 0, [False]))
    edges = np.flatnonzero(zero[1:] != zero[:-1])
    starts, ends = edges[0::2], edges[1::2]
    keep = ends - starts >= minimum
    return list(zip(starts[keep].tolist(), ends[keep].tolist()))


def _between(n: int, holes: list[tuple[int, int]]) -> list[tuple[int, int]]:
    out, pos = [], 0
    for s, e in holes:
        if s > pos:
            out.append((pos, s))
        pos = e
    if n > pos:
        out.append((pos, n))
    return out


def batches(samples: np.ndarray, sr: int = SAMPLE_RATE) -> list[tuple[int, int]]:
    """The phone's transcription batches: at most 30 s, cut at zero runs (gaps) of more than 2 s.

    The gaps themselves belong to no batch; the phone has no frames there to transcribe.
    """
    _check_rate(sr)
    limit = int(BATCH_SECONDS * sr)
    out = []
    for s, e in _between(len(samples), _zero_runs(samples, int(BATCH_GAP_SECONDS * sr) + 1)):
        out.extend((a, min(a + limit, e)) for a in range(s, e, limit))
    return out


def prepare_speech(samples_f32_16k: np.ndarray) -> np.ndarray:
    """The phone's ASR input for one stretch of the timeline: same length, float32.

    One gain per span: a span is a batch (`batches`) cut again at every zero run of at least one
    20 ms frame, which stays exactly zero (a forgotten range or a filled gap: no filter history or gain
    reaches it).
    """
    x = np.asarray(samples_f32_16k, dtype=np.float32).reshape(-1)
    out = np.zeros(len(x), dtype=np.float32)
    for b0, b1 in batches(x):
        part = x[b0:b1]
        for s, e in _between(len(part), _zero_runs(part, FRAME_SAMPLES)):
            out[b0 + s:b0 + e] = process(part[s:e])
    return out


def speech_end(samples: np.ndarray) -> int:
    """FluidAudio's `speechEndSamples`: the end of the last 80 ms frame (counted from the end) whose RMS
    reaches the speech floor; the whole length when none does."""
    x = np.asarray(samples, dtype=np.float32)
    end = len(x)
    while end > 0:
        start = max(0, end - ENCODER_FRAME)
        frame = x[start:end].astype(np.float64)
        if math.sqrt(float(np.dot(frame, frame)) / len(frame)) >= SPEECH_RMS_FLOOR:
            return end
        end = start
    return len(x)


def _energy(cumulative: np.ndarray, center: int) -> float:
    """FluidAudio's `boundaryEnergyScore`: mean square over one encoder frame either side of `center`."""
    total = len(cumulative) - 1
    a, b = max(0, center - ENCODER_FRAME), min(total, center + ENCODER_FRAME)
    return float(cumulative[b] - cumulative[a]) / (b - a) if b > a else 0.0


def _best_boundary(cumulative: np.ndarray, target_frame: int, radius: int, previous: int,
                   latest: int) -> tuple[int, float, float]:
    """FluidAudio's `bestBoundaryCandidate`: the quietest frame boundary near the target, and the median."""
    total = len(cumulative) - 1
    target_start = min(max(target_frame * ENCODER_FRAME, previous + ENCODER_FRAME), latest)
    best, best_score, scores = target_start, math.inf, []
    for frame in range(max(1, target_frame - radius), min((total - 1) // ENCODER_FRAME, target_frame + radius) + 1):
        candidate = frame * ENCODER_FRAME
        if candidate <= previous or candidate > latest:
            continue
        score = _energy(cumulative, candidate)
        scores.append(score)
        if score < best_score:
            best, best_score = candidate, score
    if not scores:
        return target_start, math.inf, 0.0
    return best, best_score, sorted(scores)[len(scores) // 2]


def _window_starts(samples: np.ndarray) -> list[int]:
    """FluidAudio's `silenceAlignedChunkStarts` for v3 (no warm-up prefix, no encoder ladder): each start
    near its 12.96 s grid point moves to a near-silent boundary within 4 s, else to an energy valley
    within 0.5 s, keeping at least 6 frames of overlap with the window before."""
    x = np.asarray(samples, dtype=np.float64)
    total = len(x)
    cumulative = np.concatenate(([0.0], np.cumsum(x * x)))
    silence_radius = max(1, int(SILENCE_SEARCH_SECONDS * SAMPLE_RATE / ENCODER_FRAME))  # 50 frames
    valley_radius = max(1, int(VALLEY_SEARCH_SECONDS * SAMPLE_RATE / ENCODER_FRAME))     # 6 frames
    starts, previous, target = [0], 0, STRIDE_SAMPLES
    while target < total:
        target_frame = target // ENCODER_FRAME
        latest = previous + WINDOW_SAMPLES - MINIMUM_OVERLAP_SAMPLES
        target_start = min(max(target_frame * ENCODER_FRAME, previous + ENCODER_FRAME), latest)
        start, score, median = _best_boundary(cumulative, target_frame, silence_radius, previous, latest)
        if not (median > 0 and score <= median * SILENCE_RATIO):
            start, score, median = _best_boundary(cumulative, target_frame, valley_radius, previous, latest)
            if not (median > 0 and score <= median * VALLEY_RATIO):
                start = target_start
        if start <= previous:
            start = min(previous + STRIDE_SAMPLES, total)
        starts.append(start)
        previous = start
        target += STRIDE_SAMPLES
    return starts


def windows(n_samples: int, sr: int = SAMPLE_RATE, samples: np.ndarray | None = None) -> list[tuple[int, int]]:
    """FluidAudio's windows over one batch of `n_samples`, as half-open sample ranges.

    With `samples` (the prepared batch, as FluidAudio sees it) the starts move to nearby pauses and the
    last window ends at the last frame above the speech floor, as FluidAudio does. Without it the
    starts stay on the 12.96 s grid and the last window ends at `n_samples`.
    A shifted start list can run out before speech ends; add an end-aligned window only then.
    """
    _check_rate(sr)
    if n_samples <= 0:
        return []
    if n_samples <= MAX_MODEL_SAMPLES:
        return [(0, n_samples)]
    if samples is not None:
        if len(samples) != n_samples:
            raise ValueError('samples must hold n_samples values')
        starts = _window_starts(samples)
        end_of_speech = min(n_samples, speech_end(samples))
    else:
        starts = list(range(0, n_samples, STRIDE_SAMPLES))
        end_of_speech = n_samples
    out = []
    for i, start in enumerate(starts):  # ChunkProcessor.planWindows
        if start + WINDOW_SAMPLES < n_samples:
            out.append((start, start + WINDOW_SAMPLES))
            continue
        # ChunkProcessor.lastChunkWarmupSamples: fill a short last window backwards with real audio.
        remaining = end_of_speech - start
        if remaining <= 0:
            break  # a pure-silence tail has nothing to decode
        fill = (WINDOW_SAMPLES - remaining) // ENCODER_FRAME * ENCODER_FRAME
        back = min(start // ENCODER_FRAME * ENCODER_FRAME, max(0, fill)) if start > 0 else 0
        out.append((start - back, end_of_speech))
        break
    if out[-1][1] < end_of_speech:
        # Pause alignment can move the last start earlier while the next grid point is past EOF.
        # Keep the existing windows and backfill one terminal window on the same encoder grid.
        start = end_of_speech - WINDOW_SAMPLES
        start = (start + ENCODER_FRAME - 1) // ENCODER_FRAME * ENCODER_FRAME
        out.append((start, end_of_speech))
    return out


class _Timed(Protocol):
    start: float
    end: float


def stitch(spans: Sequence[tuple[float, float]], words: Sequence[Sequence[_Timed]],
           lo: float | None = None, hi: float | None = None) -> list:
    """Joins the words of overlapping windows into one list in time order.

    `spans[i]` is window i's (start, end) and `words[i]` its words, all in seconds on one clock. Two
    words from different windows that share at least half of the shorter one's time may be copies.
    Match the strongest overlaps first, with at most one word from each window in a group and every
    pair in the group qualifying as a match, then keep the copy farther from its own window's nearer
    edge. Equal overlap is resolved by center distance and then time/input order; equal edge scores
    keep the first word in time/input order. The edges at `lo` and `hi`
    (the batch's ends, default the outermost windows' ends) are real ends of audio, not seams, so a word
    there is not penalised. Words from one window never displace each other.
    """
    if not spans:
        return []
    lo = min(s for s, _ in spans) if lo is None else lo
    hi = max(e for _, e in spans) if hi is None else hi
    pool = []
    for i, ((s, e), ws) in enumerate(zip(spans, words)):
        for w in ws:
            mid = (w.start + w.end) / 2
            left = mid - s if s > lo + 1e-9 else math.inf
            right = e - mid if e < hi - 1e-9 else math.inf
            pool.append((min(left, right), i, w))
    pool.sort(key=lambda t: (t[2].start, t[2].end))
    starts = [w.start for _, _, w in pool]
    candidates = []
    for a, (_, i, w) in enumerate(pool):
        end = bisect.bisect_right(starts, min(w.end, w.start + _LONGEST_WORD))
        for b in range(a + 1, end):
            _, j, v = pool[b]
            if i != j and _same_word(w, v):
                overlap = min(w.end, v.end) - max(w.start, v.start)
                center_distance = abs((w.start + w.end) - (v.start + v.end))
                candidates.append((-overlap, center_distance, a, b))

    parent = list(range(len(pool)))
    windows = [{i} for _, i, _ in pool]
    members = [{index} for index in range(len(pool))]

    def root(index: int) -> int:
        while parent[index] != index:
            index = parent[index]
        return index

    for _, _, a, b in sorted(candidates):
        a, b = root(a), root(b)
        if (a != b and windows[a].isdisjoint(windows[b])
                and all(_same_word(pool[x][2], pool[y][2])
                        for x in members[a] for y in members[b])):
            parent[b] = a
            windows[a].update(windows[b])
            members[a].update(members[b])

    best = {}
    for index, (score, _, _) in enumerate(pool):
        group = root(index)
        if group not in best or score > pool[best[group]][0]:
            best[group] = index
    return [pool[index][2] for index in sorted(best.values())]


def _same_word(a: _Timed, b: _Timed) -> bool:
    overlap = min(a.end, b.end) - max(a.start, b.start)
    shorter = max(min(a.end - a.start, b.end - b.start), 0.08)
    return overlap >= 0.5 * shorter


def _check_rate(sr: int) -> None:
    if sr != SAMPLE_RATE:
        raise ValueError(f'the front end runs at {SAMPLE_RATE} Hz, not {sr}')
