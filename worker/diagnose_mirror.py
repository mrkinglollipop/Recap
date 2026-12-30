#!/usr/bin/env python3
"""Where the server loses speech the phone transcribed, on one account's mirrored recordings. Numbers only.

compare_mirror.py runs the worker's pipeline on mirrored conversations and compares its words with the phone's. This
tool takes the same conversations apart, one stage at a time:

1. The copy. Each chunk's native sample rate, channels and bit rate, its decoded length against its bounds, and the
   whole against the audio metadata and the conversation's own length; gaps, padding and undecodable chunks.
2. The level. RMS and peak dBFS, the share of digital silence (20 ms frames below one 16-bit step), DC and
   energy below 80 Hz, overall, inside the phone's speech (its transcript lines) and outside it.
3. Silero VAD with the worker's settings at thresholds 0.5 (the worker's), 0.35, 0.2 and 0.1, on the raw audio,
   after peak normalisation (`peak`) and after the phone's own ASR preprocessing (`phone`): seconds of speech and
   the share of the phone's speech time each covers (padded and merged as the worker feeds Parakeet).
4. Parakeet fed the phone's speech spans directly, bypassing VAD, raw and preprocessed. Close to the phone's word
   count means the audio and the model are fine and the VAD gate loses the speech; few words there too means the
   audio itself (or the copy of it) lacks the speech.
5. The worker's speech pass (VAD, 15 s pieces at quiet points, Parakeet) as it is (`raw@0.5`) and with candidate
   fixes (`phone@0.2`: preprocessed audio, threshold 0.2), with compare_mirror's word and coverage figures.

The phone's preprocessing is `Core/Audio/TranscriptionAudio.swift`, applied to every pendant batch before Parakeet:
an 80 Hz fourth-order Butterworth high-pass (two RBJ biquads, here FFmpeg's `highpass` filter with the same
coefficients), then one gain for the whole batch towards -20 dBFS RMS, at most +24 dB and with the peak at most
-1 dBFS. The phone gates nothing: FluidAudio's manager transcribes the whole batch (up to 10 minutes). Here a batch
is cut as the phone cuts it (`recap_worker.frontend.batches`: at most 30 s, at zero runs of more than 2 s), each
batch with its own high-pass and gain, inside the worker windows (at most 10 minutes). The gain figures count
batches, under the key `windows`.

Privacy and the database are handled exactly as in compare_mirror.py, whose functions this tool calls: `--db` is
opened read-only, only the account's rows are read in short read transactions, its selected rows (still sealed) go
to `OUT/.work/` and are deleted at the end, one chunk is decrypted at a time in memory, nothing goes on the network.
`diagnosis.json` and `diagnosis.txt` hold numbers under opaque indexes only (`check_numbers_only` refuses anything
else); the log has counts and times only.

Selection: compare_mirror's (the most recent `--count` eligible conversations, spread over speaker buckets). New
conversations mirrored since an earlier run change that set, so `--match-summary` takes that run's summary.json
(or summary.txt) and selects, for each of its rows, the eligible conversation with the same speaker bucket and
length (and, when two fit, the same phone word count); rows keep that run's index. `--started-before` is the
fallback when the summary is gone.

    python -m diagnose_mirror run --db /data/recap.sqlite --key /run/compare/mirror.key \\
        --account ACCOUNT_ID --models /models --out /out [--match-summary /prev/summary.json]
"""
from __future__ import annotations

import argparse
import io
import json
import math
import re
import shutil
import sys
import time
from datetime import datetime, timezone
from fractions import Fraction
from pathlib import Path
from typing import Any, Callable

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parent))

import compare_mirror as cm  # noqa: E402
from recap_worker import frontend, memory, pipeline, windows as win  # noqa: E402
from recap_worker.__main__ import lower_priority  # noqa: E402

SCHEMA = 'recap.diagnose.mirror/1'
SAMPLE_RATE = 16_000
LEVEL_FRAME = 320                # 20 ms
GRID = cm.FRAME_SECONDS          # 0.1 s, the coverage grid compare_mirror uses
THRESHOLDS = (0.5, 0.35, 0.2, 0.1)
VARIANTS = ('raw', 'peak', 'phone', 'highpass')
VAD_VARIANTS = ('raw', 'peak', 'phone')
SPAN_VARIANTS = ('raw', 'phone')
PASSES = ('raw@0.5', 'phone@0.2')
SILENT_PEAK = 1 / 32768          # a 20 ms frame whose peak is under one 16-bit step is digital silence
LONG_LINE_SECONDS = 30.0         # phone lines this long cover pauses too (no word timing)
FLOOR_DB = -120.0
# Core/Audio/TranscriptionAudio.swift
PHONE_TARGET_DBFS = -20.0
PHONE_CEILING_DBFS = -1.0
PHONE_MAX_GAIN_DB = 24.0
PHONE_HIGHPASS_HZ = 80
PHONE_HIGHPASS_Q = (0.541196100146197, 1.306562964876377)
# The only places a string may appear in diagnosis.json.
STRING_KEYS = {'schema', 'created', 'bucket', 'error', 'models', 'versions', 'format', 'mode', 'variants'}


# --------------------------------------------------------------------------------------------- preprocessing


def highpass(samples: np.ndarray) -> np.ndarray:
    """The phone's 80 Hz high-pass (TranscriptionAudio.highPass), float64 out, same length.

    FFmpeg's `highpass` filter is the RBJ biquad the phone writes out by hand; two in a row with the phone's Q values
    give its fourth-order Butterworth, state starting at zero (tests compare it with a direct port).
    """
    import av
    import av.filter
    n = len(samples)
    if n == 0:
        return np.zeros(0, np.float64)
    graph = av.filter.Graph()
    chain = [graph.add_abuffer(format='dbl', sample_rate=SAMPLE_RATE, layout='mono', time_base=f'1/{SAMPLE_RATE}')]
    chain += [graph.add('highpass', f'f={PHONE_HIGHPASS_HZ}:width_type=q:width={q!r}') for q in PHONE_HIGHPASS_Q]
    chain.append(graph.add('abuffersink'))
    for a, b in zip(chain, chain[1:]):
        a.link_to(b)
    graph.configure()
    out = np.empty(n, np.float64)
    pos = 0

    def drain() -> None:
        nonlocal pos
        while True:
            try:
                frame = graph.pull()
            except (av.BlockingIOError, av.EOFError):
                return
            y = frame.to_ndarray().reshape(-1)
            out[pos:pos + len(y)] = y
            pos += len(y)

    for i in range(0, n, SAMPLE_RATE):
        piece = np.ascontiguousarray(samples[i:i + SAMPLE_RATE], dtype=np.float64).reshape(1, -1)
        frame = av.AudioFrame.from_ndarray(piece, format='dbl', layout='mono')
        frame.sample_rate = SAMPLE_RATE
        frame.pts = i
        frame.time_base = Fraction(1, SAMPLE_RATE)
        graph.push(frame)
        drain()
    graph.push(None)
    drain()
    if pos != n:
        raise RuntimeError(f'high-pass returned {pos} samples for {n}')
    return out


def phone_gain(filtered: np.ndarray) -> float | None:
    """The one gain TranscriptionAudio.process applies to a batch (linear); None for silence."""
    if len(filtered) == 0:
        return None
    rms = math.sqrt(float(np.mean(np.square(filtered, dtype=np.float64))))
    peak = float(np.max(np.abs(filtered)))
    if rms <= 0 or peak <= 0:
        return None
    ceiling = 10 ** (PHONE_CEILING_DBFS / 20)
    return min(10 ** (PHONE_MAX_GAIN_DB / 20), 10 ** (PHONE_TARGET_DBFS / 20) / rms, ceiling / peak)


def phone_process(samples: np.ndarray, filtered: np.ndarray | None = None) -> tuple[np.ndarray, float | None]:
    """TranscriptionAudio.process: high-pass, one gain, ceiling, rounded to 16 bits as the phone hands it on."""
    y = highpass(samples) if filtered is None else filtered
    gain = phone_gain(y)
    if gain is None:
        return np.zeros(len(samples), np.float32), None
    ceiling = 10 ** (PHONE_CEILING_DBFS / 20)
    q = np.clip(np.round(np.clip(y * gain, -ceiling, ceiling) * 32768), -32768, 32767) / 32768
    return q.astype(np.float32), 20 * math.log10(gain)


def peak_normalize(samples: np.ndarray) -> tuple[np.ndarray, float | None]:
    """The window scaled so its peak is -1 dBFS (any gain, up or down); None for silence."""
    peak = float(np.max(np.abs(samples))) if len(samples) else 0.0
    if peak <= 0:
        return np.asarray(samples, np.float32), None
    gain = 10 ** (PHONE_CEILING_DBFS / 20) / peak
    return (np.asarray(samples, np.float64) * gain).astype(np.float32), 20 * math.log10(gain)


def phone_batches(samples: np.ndarray) -> tuple[np.ndarray, list[float | None]]:
    """The phone's preprocessing at its own boundaries: each batch (`frontend.batches`: at most 30 s, cut at
    zero runs of more than 2 s) gets its own high-pass (history reset) and its own gain. What lies between
    batches stays zero, as the phone has no frames there. Returns the audio and one gain (dB) per batch
    (`[None]` when there is no batch, so a silent window is still counted)."""
    out = np.zeros(len(samples), np.float32)
    gains: list[float | None] = []
    for b0, b1 in frontend.batches(samples):
        out[b0:b1], gain = phone_process(samples[b0:b1])
        gains.append(gain)
    return out, gains or [None]


class Prepared:
    """A window's variants, each made once and only when asked for. Gains are recorded in dB."""

    def __init__(self, samples: np.ndarray) -> None:
        self.raw = np.ascontiguousarray(samples, np.float32)
        self._cache: dict[str, np.ndarray] = {'raw': self.raw}
        self._filtered: np.ndarray | None = None
        self.gain_db: dict[str, float | None] = {}
        self.batch_gains_db: dict[str, list[float | None]] = {}   # the phone variant: one gain per phone batch

    @property
    def filtered(self) -> np.ndarray:
        if self._filtered is None:
            self._filtered = highpass(self.raw)
        return self._filtered

    def get(self, name: str) -> np.ndarray:
        if name not in self._cache:
            if name == 'peak':
                self._cache[name], self.gain_db[name] = peak_normalize(self.raw)
            elif name == 'phone':
                self._cache[name], self.batch_gains_db[name] = phone_batches(self.raw)
            elif name == 'highpass':
                self._cache[name] = self.filtered.astype(np.float32)
            else:
                raise ValueError(f'unknown variant {name}')
        return self._cache[name]


# --------------------------------------------------------------------------------------------- the speech model


def vad_regions(speech: Any, samples: np.ndarray, threshold: float) -> list[tuple[float, float]]:
    """The worker's `speech_regions` with only Silero's threshold changed (restored afterwards)."""
    config = speech._vad_config.silero_vad   # SpeechModel's own config: every other VAD setting stays the worker's
    before = config.threshold
    config.threshold = threshold
    try:
        return speech.speech_regions(samples)
    finally:
        config.threshold = before


def transcribe_regions(speech: Any, samples: np.ndarray, regions: list[win.Region], offset: float,
                       cfg: pipeline.Config, feed: dict[str, float]) -> list:
    """Pieces of at most 15 s cut at quiet points, as `pipeline._speech_pass` feeds Parakeet; returns the words.

    `feed` adds up the seconds fed, the pieces, and the pieces (and their seconds) that gave no word at all: Parakeet
    int8 is known to return nothing for some whole pieces (recap_worker/models.py), which loses speech the VAD found.
    """
    words = []
    for region in regions:
        feed['fed_seconds'] += (region.end - region.start) / SAMPLE_RATE
        for piece in win.pieces(samples, region, cfg.piece_seconds, cfg.piece_search_seconds):
            found = pipeline.words_from_tokens(speech.transcribe(samples[piece.start:piece.end]),
                                               offset + piece.start / SAMPLE_RATE)
            feed['pieces'] += 1
            if not found:
                feed['empty_pieces'] += 1
                feed['empty_piece_seconds'] += (piece.end - piece.start) / SAMPLE_RATE
            words.extend(found)
    return words


def new_feed() -> dict[str, float]:
    return {'fed_seconds': 0.0, 'pieces': 0, 'empty_pieces': 0, 'empty_piece_seconds': 0.0}


def parse_pass(name: str) -> tuple[str, float]:
    variant, _, threshold = name.partition('@')
    if variant not in VARIANTS or not threshold:
        raise SystemExit(f'--passes: {name!r} is not VARIANT@THRESHOLD with VARIANT one of {", ".join(VARIANTS)}')
    value = float(threshold)
    if not 0 < value < 1:
        raise SystemExit(f'--passes: threshold {value} is not between 0 and 1')
    return variant, value


# --------------------------------------------------------------------------------------------- measuring


def db(value: float) -> float | None:
    """dBFS of an amplitude; None for exact silence."""
    return round(20 * math.log10(value), 1) if value > 0 else None


def union(intervals: list[tuple[float, float]]) -> list[tuple[float, float]]:
    out: list[list[float]] = []
    for s, e in sorted(intervals):
        if e <= s:
            continue
        if out and s <= out[-1][1]:
            out[-1][1] = max(out[-1][1], e)
        else:
            out.append([s, e])
    return [(s, e) for s, e in out]


def clip_to(spans: list[tuple[float, float]], start: float, end: float) -> list[tuple[float, float]]:
    """Spans (recording seconds) inside [start, end), as window-local seconds."""
    return [(max(s, start) - start, min(e, end) - start) for s, e in spans if e > start and s < end]


class Levels:
    """Running level statistics over 20 ms frames, split by whether the phone heard speech there."""

    def __init__(self) -> None:
        self.parts = {k: {'sq': 0.0, 'n': 0, 'peak': 0.0, 'silent': 0, 'frames': 0, 'frame_db': []}
                      for k in ('overall', 'in_phone_speech', 'outside_phone_speech')}
        self.sum = 0.0
        self.hp_sq = 0.0

    def add(self, x: np.ndarray, filtered: np.ndarray, in_speech: np.ndarray) -> None:
        """`in_speech`: one bool per whole 20 ms frame of `x` (a short tail frame counts as outside)."""
        x64 = np.asarray(x, np.float64)
        self.sum += float(x64.sum())
        self.hp_sq += float(np.square(filtered).sum())
        frames = len(x64) // LEVEL_FRAME
        body = x64[:frames * LEVEL_FRAME].reshape(frames, LEVEL_FRAME)
        sq = np.square(body).sum(axis=1)
        peak = np.abs(body).max(axis=1) if frames else np.zeros(0)
        tail = x64[frames * LEVEL_FRAME:]
        masks = {'overall': np.ones(frames, bool), 'in_phone_speech': in_speech[:frames],
                 'outside_phone_speech': ~in_speech[:frames]}
        for key, m in masks.items():
            p = self.parts[key]
            p['sq'] += float(sq[m].sum())
            p['n'] += int(m.sum()) * LEVEL_FRAME
            p['frames'] += int(m.sum())
            p['silent'] += int((peak[m] < SILENT_PEAK).sum())
            if m.any():
                p['peak'] = max(p['peak'], float(peak[m].max()))
            frame_rms = np.sqrt(sq[m] / LEVEL_FRAME)
            p['frame_db'].append(np.where(frame_rms > 0, 20 * np.log10(np.maximum(frame_rms, 1e-12)), FLOOR_DB))
        if len(tail):
            for key in ('overall', 'outside_phone_speech'):
                p = self.parts[key]
                p['sq'] += float(np.square(tail).sum())
                p['n'] += len(tail)
                p['peak'] = max(p['peak'], float(np.abs(tail).max()))

    def report(self) -> dict:
        out = {}
        for key, p in self.parts.items():
            frame_db = np.concatenate(p['frame_db']) if p['frame_db'] else np.zeros(0)
            loud = frame_db[frame_db > FLOOR_DB]
            out[key] = {'seconds': round(p['n'] / SAMPLE_RATE, 1),
                        'rms_dbfs': db(math.sqrt(p['sq'] / p['n'])) if p['n'] else None,
                        'peak_dbfs': db(p['peak']),
                        'digital_silence_share': cm._share(p['silent'], p['frames']),
                        'frame_rms_dbfs_p10': _pct(loud, 10), 'frame_rms_dbfs_p50': _pct(loud, 50),
                        'frame_rms_dbfs_p90': _pct(loud, 90)}
        total = self.parts['overall']
        n = total['n']
        rms = math.sqrt(total['sq'] / n) if n else 0.0
        hp_rms = math.sqrt(self.hp_sq / n) if n else 0.0
        out['dc_dbfs'] = db(abs(self.sum / n)) if n else None
        out['below_80hz_db'] = round(20 * math.log10(rms / hp_rms), 1) if rms > 0 and hp_rms > 0 else None
        a, b = out['in_phone_speech']['frame_rms_dbfs_p50'], out['outside_phone_speech']['frame_rms_dbfs_p50']
        out['speech_minus_rest_p50_db'] = round(a - b, 1) if a is not None and b is not None else None
        return out


def _pct(values: np.ndarray, q: float) -> float | None:
    return round(float(np.percentile(values, q)), 1) if len(values) else None


def grid_mark(grid: np.ndarray, start: float, end: float) -> None:
    lo, hi = max(0, int(math.floor(start / GRID + 1e-9))), min(len(grid), int(math.ceil(end / GRID - 1e-9)))
    if hi > lo:
        grid[lo:hi] = True


def frame_mask(spans: list[tuple[float, float]], frames: int) -> np.ndarray:
    """One bool per 20 ms frame: is the frame's centre inside a (window-local) span."""
    centres = (np.arange(frames) + 0.5) * LEVEL_FRAME / SAMPLE_RATE
    m = np.zeros(frames, bool)
    for s, e in spans:
        m |= (centres >= s) & (centres < e)
    return m


# --------------------------------------------------------------------------------------------- the copy


def probe_chunks(work, cipher, n: int) -> dict:
    """Each chunk as stored: native rate, channels, bit rate, and its decoded length against its bounds."""
    import av
    rates: dict[str, int] = {}
    channels: dict[str, int] = {}
    codec = None
    bounds_seconds = decoded_seconds = surplus_ms = 0.0
    bit_rates, failed, chunks = [], 0, 0
    order = [i for (i,) in work.execute('SELECT idx FROM chunk WHERE n = ? ORDER BY idx', (n,))]
    for idx in order:                       # one sealed chunk in memory at a time
        bounds_blob, data_blob = work.execute('SELECT bounds, data FROM chunk WHERE n = ? AND idx = ?', (n, idx)).fetchone()
        bounds = cm.unseal(cipher, bounds_blob)
        length = (int(bounds['end_ms']) - int(bounds['start_ms'])) / 1000
        bounds_seconds += length
        chunks += 1
        try:
            with av.open(io.BytesIO(cipher.decrypt(data_blob)), mode='r') as container:
                stream = container.streams.audio[0]
                ctx = stream.codec_context
                rate = int(ctx.sample_rate or stream.rate or 0)
                layout = getattr(ctx, 'layout', None)
                ch = int(getattr(layout, 'nb_channels', 0) or getattr(ctx, 'channels', 0) or 0)
                codec = ctx.name
                bit_rate = stream.bit_rate or container.bit_rate
                samples = sum(frame.samples for frame in container.decode(stream))
        except Exception:  # noqa: BLE001 - counted; a chunk's contents never reach a log
            failed += 1
            continue
        rates[str(rate)] = rates.get(str(rate), 0) + 1
        channels[str(ch)] = channels.get(str(ch), 0) + 1
        if bit_rate:
            bit_rates.append(bit_rate)
        if rate:
            decoded_seconds += samples / rate
            surplus_ms += samples / rate * 1000 - length * 1000
    ok = chunks - failed
    return {'chunks': chunks, 'undecodable': failed, 'format': codec or 'none', 'sample_rates': rates,
            'channels': channels,
            'bit_rate_kbps_mean': round(sum(bit_rates) / len(bit_rates) / 1000, 1) if bit_rates else None,
            'bounds_seconds': round(bounds_seconds, 1), 'decoded_seconds': round(decoded_seconds, 1),
            'decoded_minus_bounds_ms_per_chunk': round(surplus_ms / ok, 1) if ok else None}


# --------------------------------------------------------------------------------------------- one conversation


def phone_report(lines: list[cm.PhoneLine], speech: list[tuple[float, float]], words: int, duration: float) -> dict:
    spoken = [x for x in lines if x.text.strip()]
    lengths = [x.end - x.start for x in spoken]
    total = sum(lengths)
    return {'lines': len(lines), 'lines_without_text': len(lines) - len(spoken), 'words': words,
            'wpm': cm._r(words / (duration / 60), 1) if duration > 0 else None,
            'speech_seconds': round(sum(e - s for s, e in speech), 1),
            'speech_share': cm._share(sum(e - s for s, e in speech), duration),
            'longest_line_seconds': round(max(lengths, default=0.0), 1),
            'long_line_share': cm._share(sum(v for v in lengths if v >= LONG_LINE_SECONDS), total),
            'last_line_end_seconds': round(max((x.end for x in lines), default=0.0), 1)}


def diagnose_one(work, cipher, n: int, duration_ms: int, conversation_ms: int | None, speech: Any,
                 settings: dict) -> dict:
    cfg: pipeline.Config = settings['config']
    thresholds, vad_variants = settings['thresholds'], settings['vad_variants']
    span_variants, passes = settings['span_variants'], settings['passes']
    timing: dict[str, float] = {}

    def timed(stage: str, fn: Callable, *a):
        t = time.perf_counter()
        try:
            return fn(*a)
        finally:
            timing[stage] = timing.get(stage, 0.0) + time.perf_counter() - t

    duration = duration_ms / 1000
    copy = timed('probe', probe_chunks, work, cipher, n)
    lines = cm.phone_lines(work, cipher, n, duration)
    phone_text = ' '.join(x.text for x in lines)
    phone_words = len(cm.normalize_words(phone_text))
    phone_speech = union([(x.start, x.end) for x in lines if x.text.strip()])
    grid_n = cm.frame_count(duration)
    phone_grid = cm.mask(phone_speech, grid_n)

    levels = Levels()
    gains: dict[str, list[float | None]] = {'phone': [], 'peak': []}
    vad_seconds = {(v, t): 0.0 for v in vad_variants for t in thresholds}
    vad_grid = {(v, t): np.zeros(grid_n, bool) for v in vad_variants for t in thresholds}
    span_words: dict[str, list] = {v: [] for v in span_variants}
    span_fed = {v: new_feed() for v in span_variants}
    pass_words: dict[str, list] = {name: [] for name, _, _ in passes}
    pass_fed = {name: new_feed() for name, _, _ in passes}

    source = cm.MirrorAudioSource(work, cipher, n, duration_ms)
    stream = win.windows(source.blocks(), cfg.window_seconds, cfg.window_search_seconds)
    while True:
        window = timed('decode', next, stream, None)
        if window is None:
            break
        start, end = window.start, window.start + window.duration
        local_speech = clip_to(phone_speech, start, end)
        prepared = Prepared(window.samples)
        timed('levels', levels.add, prepared.raw, prepared.filtered,
              frame_mask(local_speech, len(prepared.raw) // LEVEL_FRAME))
        regions: dict[tuple[str, float], list[tuple[float, float]]] = {}

        def vad(variant: str, threshold: float) -> list[tuple[float, float]]:
            key = (variant, threshold)
            if key not in regions:
                sig = timed('prepare', prepared.get, variant)
                regions[key] = timed('vad', vad_regions, speech, sig, threshold)
            return regions[key]

        for v in vad_variants:
            for t in thresholds:
                found = vad(v, t)
                vad_seconds[(v, t)] += sum(e - s for s, e in found)
                for r in win.speech_spans(found, len(prepared.raw), cfg.speech_pad_seconds, cfg.speech_merge_gap_seconds):
                    grid_mark(vad_grid[(v, t)], start + r.start / SAMPLE_RATE, start + r.end / SAMPLE_RATE)
        spans = win.speech_spans(local_speech, len(prepared.raw), cfg.speech_pad_seconds, cfg.speech_merge_gap_seconds)
        for v in span_variants:
            span_words[v] += timed('asr_phone_spans', transcribe_regions, speech, timed('prepare', prepared.get, v),
                                   spans, start, cfg, span_fed[v])
        for name, v, t in passes:
            feed = win.speech_spans(vad(v, t), len(prepared.raw), cfg.speech_pad_seconds, cfg.speech_merge_gap_seconds)
            pass_words[name] += timed('asr_passes', transcribe_regions, speech, prepared.get(v), feed, start, cfg,
                                      pass_fed[name])
        for name in gains:
            if name in prepared.gain_db:
                gains[name].append(prepared.gain_db[name])
            elif name in prepared.batch_gains_db:
                gains[name] += prepared.batch_gains_db[name]
        del window, prepared, regions

    phone_seconds = float(phone_grid.sum()) * GRID
    vad_out: dict[str, dict] = {}
    for v in vad_variants:
        vad_out[v] = {}
        for t in thresholds:
            g = vad_grid[(v, t)]
            vad_out[v][f'{t:g}'] = {'speech_seconds': round(vad_seconds[(v, t)], 1),
                                    'fed_seconds': round(float(g.sum()) * GRID, 1),
                                    'phone_speech_covered_share': cm._share((g & phone_grid).sum(), phone_grid.sum()),
                                    'outside_phone_speech_seconds': round(float((g & ~phone_grid).sum()) * GRID, 1)}

    def word_row(words: list, feed: dict[str, float]) -> dict:
        server_text = ''.join(w.text for w in words)
        m = cm.word_metrics(phone_text, server_text, duration)
        return {'fed_seconds': round(feed['fed_seconds'], 1), 'pieces': int(feed['pieces']),
                'empty_pieces': int(feed['empty_pieces']), 'empty_piece_seconds': round(feed['empty_piece_seconds'], 1),
                'words': m['server_words'], 'wpm': m['server_wpm'],
                'words_per_phone_word': cm._share(m['server_words'], phone_words),
                'word_difference_rate': m['word_difference_rate']}

    pass_out = {}
    for name, _, _ in passes:
        words = pass_words[name]
        row = word_row(words, pass_fed[name])
        segments = pipeline.group(words, cfg.segment_gap_seconds, cfg.segment_max_seconds)
        row['coverage'] = cm.coverage(phone_speech, [(s.start, s.end) for s in segments], duration)
        pass_out[name] = row

    def gain_stats(values: list[float | None]) -> dict:
        real = [g for g in values if g is not None]
        return {'windows': len(values), 'silent_windows': len(values) - len(real),
                'mean_db': cm._r(sum(real) / len(real), 1) if real else None,
                'min_db': cm._r(min(real), 1) if real else None, 'max_db': cm._r(max(real), 1) if real else None,
                'at_cap_share': cm._share(sum(g >= PHONE_MAX_GAIN_DB - 1e-6 for g in real), len(real))}

    stats = {k: v if isinstance(v, int) else cm._r(v, 1) for k, v in vars(source.stats).items()}
    audio = {'conversation_seconds': cm._r(conversation_ms / 1000, 1) if conversation_ms is not None else None,
             'metadata_seconds': round(duration, 1),
             'timeline_seconds': cm._r(source.info.duration_seconds, 1) if source.info else None,
             'chunks': copy, 'assembly': stats}
    total = sum(timing.values())
    return {'audio': audio, 'phone': phone_report(lines, phone_speech, phone_words, duration),
            'level': levels.report(), 'gain': {k: gain_stats(v) for k, v in gains.items() if v},
            'vad': vad_out, 'phone_spans_asr': {v: word_row(span_words[v], span_fed[v]) for v in span_variants},
            'passes': pass_out,
            'time': {k: round(v, 1) for k, v in timing.items()} | {
                'total': round(total, 1), 'rtf': cm._r(total / duration, 4) if duration else None},
            '_phone_seconds': phone_seconds}


# --------------------------------------------------------------------------------------------- selection


def prior_rows(path: Path) -> list[dict]:
    """The rows of an earlier compare_mirror run: index, bucket, length and the phone's word count (or rate)."""
    text = Path(path).read_text(encoding='utf-8')
    rows = []
    if text.lstrip().startswith('{'):
        for r in json.loads(text)['conversations']:
            if 'error' in r:
                continue
            rows.append({'index': r['index'], 'bucket': r['bucket'], 'seconds': float(r['audio_seconds']),
                         'tolerance': 0.051, 'phone_words': r['words']['phone_words'], 'phone_wpm': None})
        return rows
    row = re.compile(r'\s*(\d+)\s+(one|two|three_plus)\s+(\d+\.\d)\s+(?:-|\d+)\s+(\d+)/(\d+)\s')
    for line in text.splitlines():
        m = row.match(line)
        if m:
            rows.append({'index': int(m[1]), 'bucket': m[2], 'seconds': float(m[3]) * 60, 'tolerance': 3.01,
                         'phone_words': None, 'phone_wpm': int(m[4])})
    return rows


def phone_word_count(conn, cipher, account: str, conversation_id: str) -> int:
    with cm.read_transaction(conn):
        rows = conn.execute('SELECT text FROM mirror_transcript_lines WHERE account_id = ? AND conversation_id = ? '
                            'ORDER BY idx', (account, conversation_id)).fetchall()
    return len(cm.normalize_words(' '.join(cm.unseal(cipher, t) or '' for (t,) in rows)))


def match_prior(conn, cipher, account: str, cands: list[cm.Candidate], rows: list[dict]
                ) -> tuple[list[cm.Candidate], list[int], dict]:
    """For each earlier row, the one eligible conversation with its bucket and length (and phone words, if needed)."""
    eligible = [c for c in cands if c.reason is None]
    used: set[int] = set()
    chosen, indexes = [], []
    report = {'mode': 'matched', 'rows': len(rows), 'matched': 0, 'unmatched': 0, 'ambiguous': 0,
              'phone_words_verified': 0, 'phone_words_differ': 0}
    for row in rows:
        pool = [c for c in eligible if id(c) not in used and c.bucket == row['bucket']
                and abs(c.duration_ms / 1000 - row['seconds']) <= row['tolerance']]
        words = {id(c): phone_word_count(conn, cipher, account, c.conversation_id) for c in pool}

        def agrees(c: cm.Candidate) -> bool:
            if row['phone_words'] is not None:
                return words[id(c)] == row['phone_words']
            minutes = c.duration_ms / 60_000
            return minutes > 0 and abs(words[id(c)] / minutes - row['phone_wpm']) <= 0.6

        same = [c for c in pool if agrees(c)]
        if len(same) == 1:
            pick = same[0]
            report['phone_words_verified'] += 1
        elif len(pool) == 1 and not same:
            pick = pool[0]
            report['phone_words_differ'] += 1   # the same conversation, its transcript since changed
        elif not pool:
            report['unmatched'] += 1
            continue
        else:
            report['ambiguous'] += 1
            continue
        used.add(id(pick))
        chosen.append(pick)
        indexes.append(int(row['index']))
        report['matched'] += 1
    report['selected'] = {b: sum(1 for c in chosen if c.bucket == b) for b in cm.BUCKETS}
    report['selected_total'] = len(chosen)
    report['mirrored_conversations'] = len(cands)
    report['eligible'] = len(eligible)
    reasons: dict[str, int] = {}
    for c in cands:
        if c.reason is not None:
            reasons[c.reason] = reasons.get(c.reason, 0) + 1
    report['not_eligible'] = dict(sorted(reasons.items()))
    return chosen, indexes, report


def conversation_lengths(conn, cipher, account: str, chosen: list[cm.Candidate]) -> list[int | None]:
    """ended_at - started_at of each chosen conversation, ms (one short read)."""
    out: list[int | None] = []
    with cm.read_transaction(conn):
        for c in chosen:
            row = conn.execute('SELECT started_at, ended_at FROM mirror_conversations WHERE account_id = ? AND id = ?',
                               (account, c.conversation_id)).fetchone()
            try:
                out.append(int(cm.unseal(cipher, row[1])) - int(cm.unseal(cipher, row[0])))
            except (TypeError, ValueError):
                out.append(None)
    return out


# --------------------------------------------------------------------------------------------- output


def check_numbers_only(value: Any, path: tuple[str, ...] = ()) -> None:
    """Refuses any string outside the few fixed fields (`STRING_KEYS`) before diagnosis.json is written."""
    if isinstance(value, dict):
        for k, v in value.items():
            check_numbers_only(v, path + (str(k),))
    elif isinstance(value, (list, tuple)):
        for v in value:
            check_numbers_only(v, path)
    elif isinstance(value, str) and not STRING_KEYS & set(path):
        raise ValueError('a string outside the fixed fields: ' + '.'.join(path))


def totals(rows: list[dict], settings: dict) -> dict:
    ok = [r for r in rows if 'error' not in r]
    audio = sum(r['audio']['metadata_seconds'] for r in ok)
    phone_words = sum(r['phone']['words'] for r in ok)
    phone_seconds = sum(r['_phone_seconds'] for r in ok)
    minutes = audio / 60

    def words(group: str, name: str) -> dict:
        w = sum(r[group][name]['words'] for r in ok)
        return {'words': w, 'wpm': cm._r(w / minutes, 1) if minutes else None,
                'words_per_phone_word': cm._share(w, phone_words),
                'fed_seconds': round(sum(r[group][name]['fed_seconds'] for r in ok), 1),
                'pieces': sum(r[group][name]['pieces'] for r in ok),
                'empty_pieces': sum(r[group][name]['empty_pieces'] for r in ok),
                'empty_piece_seconds': round(sum(r[group][name]['empty_piece_seconds'] for r in ok), 1)}

    vad = {}
    for v in settings['vad_variants']:
        vad[v] = {}
        for t in settings['thresholds']:
            key = f'{t:g}'
            covered = sum((r['vad'][v][key]['phone_speech_covered_share'] or 0) * r['_phone_seconds'] for r in ok)
            vad[v][key] = {'speech_seconds': round(sum(r['vad'][v][key]['speech_seconds'] for r in ok), 1),
                           'phone_speech_covered_share': cm._share(covered, phone_seconds),
                           'outside_phone_speech_seconds':
                               round(sum(r['vad'][v][key]['outside_phone_speech_seconds'] for r in ok), 1)}
    silent = sum((r['level']['in_phone_speech']['digital_silence_share'] or 0) * r['level']['in_phone_speech']['seconds']
                 for r in ok)
    in_seconds = sum(r['level']['in_phone_speech']['seconds'] for r in ok)
    return {'conversations': len(rows), 'failed': len(rows) - len(ok), 'audio_minutes': round(minutes, 1),
            'phone': {'words': phone_words, 'wpm': cm._r(phone_words / minutes, 1) if minutes else None,
                      'speech_seconds': round(phone_seconds, 1)},
            'in_phone_speech_digital_silence_share': cm._share(silent, in_seconds),
            'vad': vad,
            'phone_spans_asr': {v: words('phone_spans_asr', v) for v in settings['span_variants']},
            'passes': {name: words('passes', name) | {
                'phone_only_seconds': round(sum(r['passes'][name]['coverage']['phone_only_seconds'] for r in ok), 1),
                'server_only_seconds': round(sum(r['passes'][name]['coverage']['server_only_seconds'] for r in ok), 1)}
                for name, _, _ in settings['passes']},
            'time_seconds': round(sum(r['time']['total'] for r in ok), 1),
            'rtf': cm._r(sum(r['time']['total'] for r in ok) / audio, 4) if audio else None}


def _p(v: float | None) -> str:
    return '   -' if v is None else f'{100 * v:4.0f}'


def _d(v: float | None, width: int = 6) -> str:
    return f'{"-":>{width}}' if v is None else f'{v:{width}.1f}'


def table(summary: dict) -> str:
    s = summary['settings']
    out = ['The copy and its level. Minutes: metadata, conversation (end - start), decoded. dBFS. sil% = digital silence;',
           '"in" = inside the phone\'s speech, "out" = outside it; in-out = median 20 ms level difference; gain = phone',
           'preprocessing gain (mean over windows).',
           ' idx bucket       min   conv  decod  rate  gap+pad  sil%in  rms in    out  peak in  in-out  <80Hz   gain']
    for r in summary['conversations']:
        if 'error' in r:
            out.append(f"{r['index']:4d} {r['bucket']:<10} failed: {r['error']}")
            continue
        a, lv = r['audio'], r['level']
        rate = '/'.join(sorted(a['chunks']['sample_rates'], key=int)) or '-'
        conv = a['conversation_seconds']
        gap = (a['assembly']['gap_seconds'] or 0) + (a['assembly']['padded_seconds'] or 0)
        out.append(f"{r['index']:4d} {r['bucket']:<10} {a['metadata_seconds'] / 60:5.1f} "
                   f"{_d(conv / 60 if conv is not None else None)} {a['chunks']['decoded_seconds'] / 60:6.1f} "
                   f"{rate:>5} {gap:8.1f}  {_p(lv['in_phone_speech']['digital_silence_share'])}  "
                   f"{_d(lv['in_phone_speech']['rms_dbfs'])} {_d(lv['outside_phone_speech']['rms_dbfs'])} "
                   f"{_d(lv['in_phone_speech']['peak_dbfs'], 8)} {_d(lv['speech_minus_rest_p50_db'], 7)} "
                   f"{_d(lv['below_80hz_db'])} {_d(r['gain'].get('phone', {}).get('mean_db'))}")
    vad_cols = [(v, f'{t:g}') for v in s['variants']['vad'] for t in s['thresholds']]
    names = [f'{v}@{t}' for v, t in vad_cols]
    width = max(8, *(len(n) + 2 for n in names + list(s['variants']['passes']) + [f'span:{v}' for v in s['variants']['span']]))
    out += ['', 'Share of the phone\'s speech time each VAD setting covers (%):',
            ' idx' + ''.join(f'{n:>{width}}' for n in names)]
    for r in summary['conversations']:
        if 'error' not in r:
            out.append(f"{r['index']:4d}" + ''.join(f"{_p(r['vad'][v][t]['phone_speech_covered_share']):>{width}}"
                                                     for v, t in vad_cols))
    spans = [f'span:{v}' for v in s['variants']['span']]
    out += ['', 'Words per minute: the phone; Parakeet fed the phone\'s speech spans (no VAD); the worker\'s speech '
                'pass. Then each pass\'s word difference from the phone (%), and the seconds Parakeet was fed in',
            'pieces that gave no word at all (spans first, then passes).',
            ' idx' + ''.join(f'{n:>{width}}' for n in ['phone'] + spans + list(s['variants']['passes']))
            + ''.join(f'{"wd:" + n:>{width + 3}}' for n in s['variants']['passes'])
            + ''.join(f'{"0w:" + n:>{width + 3}}' for n in spans + list(s['variants']['passes']))]
    for r in summary['conversations']:
        if 'error' in r:
            continue
        values = [r['phone']['wpm']] + [r['phone_spans_asr'][v]['wpm'] for v in s['variants']['span']]
        values += [r['passes'][n]['wpm'] for n in s['variants']['passes']]
        empty = [r['phone_spans_asr'][v]['empty_piece_seconds'] for v in s['variants']['span']]
        empty += [r['passes'][n]['empty_piece_seconds'] for n in s['variants']['passes']]
        out.append(f"{r['index']:4d}" + ''.join(f'{v or 0:{width}.0f}' for v in values)
                   + ''.join(f"{_p(r['passes'][n]['word_difference_rate']):>{width + 3}}" for n in s['variants']['passes'])
                   + ''.join(f'{e:{width + 3}.0f}' for e in empty))
    t = summary['totals']
    out += ['', f"total: {t['conversations']} conversations ({t['failed']} failed), {t['audio_minutes']} min of audio; "
                f"phone {t['phone']['words']} words ({t['phone']['wpm']} per minute) over {t['phone']['speech_seconds']} s "
                f"of speech; digital silence inside the phone's speech "
                f"{_p(t['in_phone_speech_digital_silence_share']).strip()} %"]
    for v in s['variants']['vad']:
        out.append(f'vad {v}: covers of the phone\'s speech ' + ', '.join(
            f"@{k} {_p(x['phone_speech_covered_share']).strip()} % ({x['speech_seconds']} s found, "
            f"{x['outside_phone_speech_seconds']} s outside)" for k, x in t['vad'][v].items()))
    for v, x in t['phone_spans_asr'].items():
        out.append(f"Parakeet on the phone's spans ({v}): {x['words']} words, {x['wpm']} per minute, "
                   f"{_p(x['words_per_phone_word']).strip()} % of the phone's word count; {x['fed_seconds']} s fed, "
                   f"{x['empty_pieces']} of {x['pieces']} pieces ({x['empty_piece_seconds']} s) gave no word")
    for name, x in t['passes'].items():
        out.append(f"speech pass {name}: {x['words']} words, {x['wpm']} per minute, "
                   f"{_p(x['words_per_phone_word']).strip()} % of the phone's word count; phone only "
                   f"{x['phone_only_seconds']} s, server only {x['server_only_seconds']} s; {x['fed_seconds']} s fed, "
                   f"{x['empty_pieces']} of {x['pieces']} pieces ({x['empty_piece_seconds']} s) gave no word")
    sel = summary['selection']
    out.append(f"time: {t['time_seconds']} s (real-time factor {t['rtf']}); peak RSS {summary['memory_mb']['peak_rss']} MB, "
               f"cgroup peak {summary['memory_mb']['cgroup_peak']} MB")
    if sel.get('mode') == 'matched':
        out.append(f"selection: matched {sel['matched']} of {sel['rows']} earlier rows (phone words verified "
                   f"{sel['phone_words_verified']}, changed {sel['phone_words_differ']}; unmatched {sel['unmatched']}, "
                   f"ambiguous {sel['ambiguous']}); by bucket {sel['selected']}")
    else:
        out.append(f"selection: {sel['selected_total']} of {sel['eligible']} eligible by recency "
                   f"({sel['mirrored_conversations']} mirrored); by bucket {sel['selected']}"
                   + ('' if sel.get('cutoff') else '; conversations mirrored since an earlier run change this set'))
    return '\n'.join(out) + '\n'


# --------------------------------------------------------------------------------------------- CLI


def run(args: argparse.Namespace, speech_loader: Callable[[], Any] | None = None) -> dict:
    """`speech_loader()` gives the speech model (`SpeechModel` or a stand-in); tests pass stand-ins."""
    if not cm.ACCOUNT_ID.fullmatch(args.account):
        raise SystemExit('--account must be an account id (36 characters, hex and dashes)')
    out = Path(args.out)
    if not out.is_dir():
        raise SystemExit(f'{out} is not a folder')
    thresholds = tuple(float(t) for t in args.thresholds.split(','))
    if not all(0 < t < 1 for t in thresholds):
        raise SystemExit('--thresholds must be between 0 and 1')
    vad_variants = tuple(args.vad_variants.split(','))
    span_variants = tuple(v for v in args.span_variants.split(',') if v)
    for v in vad_variants + span_variants:
        if v not in VARIANTS:
            raise SystemExit(f'unknown variant {v!r}: one of {", ".join(VARIANTS)}')
    passes = tuple((name, *parse_pass(name)) for name in args.passes.split(',') if name)
    prior = prior_rows(args.match_summary) if args.match_summary else None
    if prior is not None and not prior:
        raise SystemExit(f'{args.match_summary}: no conversation rows found')
    work_dir = out / '.work'
    if work_dir.exists() and not work_dir.is_symlink():
        shutil.rmtree(work_dir)            # a copy left by an earlier run that was killed
    lower_priority(args.nice)
    cipher = cm.load_key(args.key)
    conn = cm.open_readonly(args.db)
    try:
        if conn.execute('SELECT 1 FROM account WHERE id = ?', (args.account,)).fetchone() is None:
            raise SystemExit('no such account')
        cands = cm.candidates(conn, cipher, args.account, int(args.min_minutes * 60_000), int(args.max_minutes * 60_000))
        cutoff = None
        if args.started_before:
            cutoff = int(datetime.fromisoformat(args.started_before.replace('Z', '+00:00')).timestamp() * 1000)
            for c in cands:
                if c.reason is None and c.started_at >= cutoff:
                    c.reason = 'started_after_cutoff'
        if prior is not None:
            chosen, indexes, report = match_prior(conn, cipher, args.account, cands, prior)
        else:
            chosen, report = cm.select(cands, args.count)
            indexes = list(range(1, len(chosen) + 1))
            report = {'mode': 'recency', 'cutoff': cutoff is not None} | report
        lengths = conversation_lengths(conn, cipher, args.account, chosen)
        minutes = sum(c.duration_ms for c in chosen) / 60_000
        print(f'selected {len(chosen)} conversations, {minutes:.0f} min of audio; expect roughly '
              f'{minutes * (0.15 + 0.12 * (len(span_variants) + len(passes))):.0f} min on 2 cores', file=sys.stderr)
        cm.private_dir(work_dir)
        t0 = time.perf_counter()
        work = cm.extract(conn, cipher, args.account, chosen, work_dir / 'extract.sqlite')
        report['extract_seconds'] = round(time.perf_counter() - t0, 1)
    finally:
        conn.close()                       # --db is not read again
    print(f'extract done in {report["extract_seconds"]:.0f} s; the database given as --db is no longer read',
          file=sys.stderr)
    # The diagnostic measures the VAD and the phone's model (v3), so both are set here: the worker's own defaults are
    # now v2 with no VAD (#456), which would leave `speech._vad_config` empty.
    cfg = pipeline.Config(speech_gate='silero', asr_model='parakeet-v3')
    settings = {'config': cfg, 'thresholds': thresholds, 'vad_variants': vad_variants,
                'span_variants': span_variants, 'passes': passes}
    rows: list[dict] = []
    stamps: dict = {}
    vad_values: dict[str, Any] = {}
    speech = None
    try:
        if speech_loader is None:
            loaders = pipeline.model_loaders(args.models, threads=args.threads, verify=not args.no_verify, cfg=cfg)
            speech_loader = loaders.speech
        speech = speech_loader()
        stamps = {k: vars(v) if not isinstance(v, dict) else v for k, v in getattr(speech, 'stamps', {}).items()}
        vad = speech._vad_config.silero_vad          # read now: close() drops it
        vad_values = {'vad_min_silence_seconds': vad.min_silence_duration,
                      'vad_min_speech_seconds': vad.min_speech_duration,
                      'vad_max_speech_seconds': getattr(vad, 'max_speech_duration', None)}
        convs =work.execute('SELECT n, duration_ms, bucket FROM conversation ORDER BY n').fetchall()
        for n, duration_ms, bucket in convs:
            row: dict[str, Any] = {'index': indexes[n - 1], 'bucket': bucket}
            t1 = time.perf_counter()
            if duration_ms <= 0:
                row['error'] = 'audio_changed_during_run'
            else:
                try:
                    row |= diagnose_one(work, cipher, n, duration_ms, lengths[n - 1], speech, settings)
                except Exception as error:  # noqa: BLE001 - one bad conversation must not stop the run; no text logged
                    row['error'] = type(error).__name__
            rows.append(row)
            print(f'conversation {n}/{len(convs)}: {duration_ms / 60_000:.1f} min audio, '
                  f'{time.perf_counter() - t1:.0f} s{" (failed)" if "error" in row else ""}', file=sys.stderr)
    finally:
        if speech is not None:
            speech.close()
        work.close()
        shutil.rmtree(work_dir, ignore_errors=True)
    rows.sort(key=lambda r: r['index'])
    summary ={'schema': SCHEMA, 'created': datetime.now(timezone.utc).strftime('%Y-%m-%dT%H:%MZ'),
               'selection': report, 'models': stamps, 'versions': pipeline.versions(),
               'settings': {'thresholds': list(thresholds),
                            'variants': {'vad': list(vad_variants), 'span': list(span_variants),
                                         'passes': [p[0] for p in passes]},
                            **vad_values,
                            'speech_pad_seconds': settings['config'].speech_pad_seconds,
                            'speech_merge_gap_seconds': settings['config'].speech_merge_gap_seconds,
                            'piece_seconds': settings['config'].piece_seconds,
                            'phone_target_dbfs': PHONE_TARGET_DBFS, 'phone_max_gain_db': PHONE_MAX_GAIN_DB,
                            'phone_ceiling_dbfs': PHONE_CEILING_DBFS, 'phone_highpass_hz': PHONE_HIGHPASS_HZ,
                            'threads': args.threads, 'min_minutes': args.min_minutes, 'max_minutes': args.max_minutes},
               'conversations': rows, 'totals': totals(rows, settings),
               'memory_mb': {'peak_rss': round(memory.high_water_bytes() / memory.MB),
                             'cgroup_peak': (lambda b: round(b / memory.MB) if b else None)(memory.cgroup_peak_bytes())}}
    for r in rows:
        r.pop('_phone_seconds', None)
    check_numbers_only(summary)
    cm.write_atomic(out / 'diagnosis.json', json.dumps(summary, indent=1, allow_nan=False) + '\n')
    text = table(summary)
    cm.write_atomic(out / 'diagnosis.txt', text)
    sys.stdout.write(text)
    return summary


def main(argv: list[str] | None = None) -> int:
    import os
    parser = argparse.ArgumentParser(prog='diagnose_mirror', description=__doc__.split('\n\n')[0])
    sub = parser.add_subparsers(dest='command', required=True)
    r = sub.add_parser('run', help='diagnose one account\'s mirrored conversations (numbers only)')
    r.add_argument('--db', required=True, type=Path)
    r.add_argument('--key', required=True, type=Path)
    r.add_argument('--account', required=True, help='the account to diagnose; there is no default')
    r.add_argument('--models', type=Path, default=Path(os.environ.get('RECAP_WORKER_MODELS', '/models')))
    r.add_argument('--out', required=True, type=Path)
    r.add_argument('--count', type=int, default=cm.DEFAULT_COUNT)
    r.add_argument('--min-minutes', type=float, default=1.0)
    r.add_argument('--max-minutes', type=float, default=90.0)
    r.add_argument('--match-summary', type=Path, default=None,
                   help="an earlier compare_mirror summary.json or summary.txt: select the same conversations")
    r.add_argument('--started-before', default=None,
                   help='only conversations that started before this UTC time (e.g. 2026-11-22T12:00Z)')
    r.add_argument('--thresholds', default=','.join(f'{t:g}' for t in THRESHOLDS))
    r.add_argument('--vad-variants', default=','.join(VAD_VARIANTS), help=f'of {", ".join(VARIANTS)}')
    r.add_argument('--span-variants', default=','.join(SPAN_VARIANTS), help='Parakeet on the phone\'s spans')
    r.add_argument('--passes', default=','.join(PASSES), help='speech passes, VARIANT@THRESHOLD, comma separated')
    r.add_argument('--threads', type=int, default=int(os.environ.get('RECAP_WORKER_THREADS', '2')))
    r.add_argument('--nice', type=int, default=19)
    r.add_argument('--no-verify', action='store_true', help='skip re-hashing the model files on load')
    args = parser.parse_args(argv)
    if args.count < 1:
        raise SystemExit('--count must be at least 1')
    if args.match_summary and args.started_before:
        raise SystemExit('--match-summary and --started-before are alternatives')
    run(args)
    return 0


if __name__ == '__main__':
    sys.exit(main())
