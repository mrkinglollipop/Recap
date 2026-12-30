"""Bounded windows: how long audio is processed without holding it all decoded.

A four-hour recording at 16 kHz float32 is 920 MB; the worker's whole budget is 3 GB, most of it the
models. So the decoded stream is cut into windows of at most `window_seconds` (10 minutes, 38 MB),
each cut at the quietest 20 ms inside the last `search_seconds` before the limit, so a cut rarely
splits a word. Only one window plus one block is ever held. Speech recognition then takes pieces of at
most `piece_seconds` inside a window, cut the same way.
"""
from __future__ import annotations

from dataclasses import dataclass
from typing import Iterable, Iterator

import numpy as np

SAMPLE_RATE = 16_000
FRAME = 320  # 20 ms


@dataclass(frozen=True)
class Window:
    start_sample: int  # on the whole recording's timeline
    samples: np.ndarray

    @property
    def start(self) -> float:
        return self.start_sample / SAMPLE_RATE

    @property
    def duration(self) -> float:
        return len(self.samples) / SAMPLE_RATE


def quiet_cut(samples: np.ndarray, limit: int, search: int) -> int:
    """The sample index (<= limit) at the centre of the quietest 20 ms frame in [limit - search, limit).

    Ties go to the latest frame, so windows stay as long as allowed. Returns `limit` when the
    search span is shorter than one frame.
    """
    limit = min(limit, len(samples))
    lo = max(0, limit - search)
    span = samples[lo:limit]
    frames = len(span) // FRAME
    if frames == 0:
        return limit
    tail = span[len(span) - frames * FRAME:].astype(np.float64)
    energy = (tail.reshape(frames, FRAME) ** 2).mean(axis=1)
    best = frames - 1 - int(np.argmin(energy[::-1]))
    return lo + (len(span) - frames * FRAME) + best * FRAME + FRAME // 2


def windows(blocks: Iterable[np.ndarray], window_seconds: float = 600.0, search_seconds: float = 15.0) -> Iterator[Window]:
    """Cuts a block stream into windows. Lossless: the windows concatenated are the input."""
    limit = int(window_seconds * SAMPLE_RATE)
    search = int(search_seconds * SAMPLE_RATE)
    if limit <= 0 or search < 0 or search >= limit:
        raise ValueError('need 0 <= search < window')
    buf = np.empty(limit, dtype=np.float32)  # reused; each window handed out is its own copy
    n = 0
    start = 0
    for block in blocks:
        block = np.asarray(block, dtype=np.float32).reshape(-1)
        pos = 0
        while pos < len(block):
            if n == limit:  # full, and at least one more sample follows: cut
                cut = quiet_cut(buf, limit, search)
                yield Window(start, buf[:cut].copy())
                start += cut
                rest = limit - cut
                buf[:rest] = buf[cut:limit].copy()
                n = rest
            take = min(limit - n, len(block) - pos)
            buf[n:n + take] = block[pos:pos + take]
            n += take
            pos += take
    if n:
        yield Window(start, buf[:n].copy())


@dataclass(frozen=True)
class Region:
    start: int  # samples, window-local
    end: int


def speech_spans(spans, length: int, pad_seconds: float = 0.2, merge_gap_seconds: float = 0.3) -> list[Region]:
    """Speech spans (seconds) as sample regions: padded, short gaps merged, clamped to the window."""
    pad = int(pad_seconds * SAMPLE_RATE)
    gap = int(merge_gap_seconds * SAMPLE_RATE)
    out: list[list[int]] = []
    for s, e in sorted(spans):
        a, b = max(0, int(s * SAMPLE_RATE) - pad), min(length, int(e * SAMPLE_RATE) + pad)
        if b <= a:
            continue
        if out and a - out[-1][1] <= gap:
            out[-1][1] = max(out[-1][1], b)
        else:
            out.append([a, b])
    return [Region(a, b) for a, b in out]


def pieces(samples: np.ndarray, region: Region, piece_seconds: float = 20.0, search_seconds: float = 4.0) -> list[Region]:
    """Splits a region into pieces of at most `piece_seconds`, each cut at a quiet point."""
    limit = int(piece_seconds * SAMPLE_RATE)
    search = int(search_seconds * SAMPLE_RATE)
    out = []
    pos = region.start
    while region.end - pos > limit:
        cut = pos + quiet_cut(samples[pos:pos + limit], limit, search)
        if cut <= pos:
            cut = pos + limit
        out.append(Region(pos, cut))
        pos = cut
    if region.end > pos:
        out.append(Region(pos, region.end))
    return out
