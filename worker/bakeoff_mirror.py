#!/usr/bin/env python3
"""Which local speech model comes closest to the phone, on one account's mirrored recordings. Numbers only.

The bake-off uses the phone's transcript as a reference, not ground truth. By default each candidate receives
the same front-end processing and window geometry as on-device Parakeet (details below):

- The phone's clean-up, `Core/Audio/TranscriptionAudio.swift` (diagnose_mirror's port, checked against it there):
  16-bit samples, an 80 Hz fourth-order Butterworth high-pass, then gain towards -20 dBFS RMS, at most
  +30 dB, with peaks limited to -1 dBFS. The 16-bit result is prepared in batches of up to 30 seconds as on the phone.
- No VAD: FluidAudio 0.18.3's long-audio geometry for Parakeet (`ChunkProcessor.swift`): windows of 239,360 samples
  (14.96 s), 2.0 s overlap, a stride of 12.96 s, the last window end-aligned, every window sent straight to the
  model. Words are stitched at each overlap: the longest run of words both windows heard there (two words or more)
  is kept once, split in its middle; with no such run, each side gives up its half of the overlap (FluidAudio's
  merge does the same with token times; most candidates give none, so here it is done on words). A model that takes
  less than 15 s gets the same geometry with its own window length.
- `parakeet-v3-vad` is the worker as it is today, as a reference row: raw audio, Silero VAD at 0.5, 15 s pieces.
- Per model: word difference from the phone's transcript, words per minute, the share of windows that came back
  with no word at all, and of windows "lost" (under a quarter of the phone's words there, empty or collapsed to a
  word or two, as Qwen3-ASR does on some windows), real-time factor (inference seconds per second of audio fed, 2 CPUs), the container's memory
  peak while that model ran (cgroup), its process's own peak, and load time. A model slower than `DAILY_RTF` (0.5)
  is marked too slow for daily use. Second-pass candidates (Whisper large-v3-turbo, Canary 1B v2, Qwen3-ASR: too
  slow for a main model) run on a 3-conversation subset only.
- Each model runs in its own child process, one after another, so its memory and load time are its own and one that
  is killed (out of memory under the 3 GB cap) or crashes leaves the others' results; the rows it finished are kept.

`--feed spans` (the phone's own speech spans, cut at quiet points) and `--variant raw` give the earlier set-ups;
`--native-windows` gives the 30 s models (Whisper, Canary) windows of their own length, the same rules otherwise.

Privacy and the database are handled exactly as in compare_mirror.py and diagnose_mirror.py, whose functions this
tool calls: `--db` is opened read-only, only the account's rows are read, its selected rows (still sealed) go to
`OUT/.work/` and are deleted at the end, one chunk is decrypted at a time in memory, nothing goes on the network.
`bakeoff.json` and `bakeoff.txt` hold numbers under opaque indexes and fixed model names only
(`check_numbers_only` refuses anything else); the log has counts and times only. Selection is diagnose_mirror's:
`--match-summary` picks the conversations of an earlier compare_mirror run.

    python -m bakeoff_mirror run --db /data/recap.sqlite --key /run/compare/mirror.key --account ACCOUNT_ID \\
        --models /models --bakeoff-models /bakeoff --out /out [--match-summary /prev/summary]
"""
from __future__ import annotations

import argparse
import difflib
import importlib.metadata
import importlib.util
import json
import math
import multiprocessing
import os
import shutil
import sqlite3
import sys
import threading
import time
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Callable
from urllib.parse import quote

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parent))
import compare_mirror as cm  # noqa: E402
import diagnose_mirror as dm  # noqa: E402
import fetch_bakeoff_models as fb  # noqa: E402
from recap_worker import memory, models, pipeline, windows as win  # noqa: E402
from recap_worker.__main__ import lower_priority  # noqa: E402

try:    # the worker's own copy of the phone's front end (branch claude/cloud-phone-frontend), once it is there
    from recap_worker import frontend as _frontend  # noqa: E402
except ImportError:
    _frontend = None

SCHEMA = 'recap.bakeoff.mirror/2'
SAMPLE_RATE = 16_000
DAILY_RTF = 0.5                 # inference seconds per second fed, 2 CPUs: slower is too slow for daily use
STOP_MIN_FED_SECONDS = 600.0    # --stop-rtf is judged only after this much audio, so one odd piece does not stop it
SUBSET = 3                      # conversations a second-pass candidate runs on
BASELINE = 'parakeet-v3'
STRING_KEYS = {'schema', 'created', 'bucket', 'error', 'models', 'versions', 'status', 'order', 'reference',
               'variant', 'language', 'mode', 'feed', 'second_pass', 'front_end'}

# FluidAudio 0.18.3, Shared/ASRConstants.swift and ASR/Parakeet/SlidingWindow/TDT/ChunkProcessor.swift: one model
# call holds 240,000 samples (15 s); longer audio goes in frame-aligned windows of (240,000 - one 160-sample mel hop)
# rounded down to 1,280-sample encoder frames = 239,360 (v3 runs without the 80 ms mel-context prepend), with 2.0 s
# of overlap rounded to frames (32,000) and the last window end-aligned.
FLUID_MODEL_SAMPLES = 240_000
FLUID_MEL_HOP = 160
FLUID_FRAME = 1_280
FLUID_OVERLAP_SECONDS = 2.0
FLUID_MIN_SAMPLES = 4_800       # ASRConstants.minimumAudioDurationSeconds 0.3 s
STITCH_MIN_RUN = 2              # a single shared word ("the") is not evidence of the same place
LOST_SHARE = 0.25               # a window is lost when it gives under a quarter of the phone's words there ...
LOST_MIN_PHONE_WORDS = 5        # ... and the phone has at least this many

# Each model's longest window, a rough real-time factor (2 threads, measured on public audio; for the estimate),
# and whether it is a second-pass candidate. This order, fastest first, is the default run order.
RUNTIME = {
    'parakeet-v3': {'piece_seconds': 15.0, 'expected_rtf': 0.13},
    'parakeet-v3-vad': {'piece_seconds': 15.0, 'expected_rtf': 0.15, 'feed': 'vad', 'variant': 'raw'},
    'parakeet-v2': {'piece_seconds': 15.0, 'expected_rtf': 0.13},
    'parakeet-ultra': {'piece_seconds': 15.0, 'expected_rtf': 0.13},
    # This export returns nothing for 10 s or more (its decoder stops at 499 encoder frames), so 9 s windows.
    'moonshine-base': {'piece_seconds': 9.0, 'expected_rtf': 0.05},
    'distil-large-v3.5': {'piece_seconds': 30.0, 'expected_rtf': 0.36},
    'whisper-turbo': {'piece_seconds': 30.0, 'expected_rtf': 0.4, 'second_pass': True},
    'canary-1b-v2': {'piece_seconds': 30.0, 'expected_rtf': 0.6, 'second_pass': True},
    'qwen3-asr-0.6b': {'piece_seconds': 20.0, 'expected_rtf': 0.55, 'second_pass': True},
}
_V3_FILES = dict(zip(('encoder', 'decoder', 'joiner', 'tokens'), models.LAYOUT['asr'][1], strict=True))
_PRODUCTION = {
    'parakeet-v3': {'name': 'nemo-parakeet-tdt-0.6b-v3-int8 (the phone\'s default on-device model; the worker\'s)',
                    'kind': 'sherpa_transducer', 'roles': ('asr',)},
    'parakeet-v3-vad': {'name': 'the worker today: Silero VAD at 0.5 on raw audio, then parakeet-tdt-0.6b-v3-int8',
                        'kind': 'worker_speech_pass', 'roles': ('asr', 'vad')},
}
CANDIDATES: dict[str, dict] = {
    key: ({'license': 'CC-BY-4.0 (NVIDIA); Silero VAD MIT', 'root': 'models', 'folder': models.LAYOUT['asr'][0],
           'files': _V3_FILES} | _PRODUCTION[key] if key in _PRODUCTION else
          {k: fb.MODELS[key][k] for k in ('name', 'license', 'kind', 'folder', 'files')} | {'root': 'bakeoff'})
    | RUNTIME[key]
    for key in RUNTIME
}
MODULES = {'sherpa_transducer': ('sherpa_onnx',), 'worker_speech_pass': ('sherpa_onnx',),
           'sherpa_moonshine_v2': ('sherpa_onnx',), 'sherpa_qwen3': ('sherpa_onnx',),
           'onnx_asr_canary': ('onnx_asr', 'onnxruntime'), 'faster_whisper': ('faster_whisper', 'ctranslate2')}


# --------------------------------------------------------------------------------------------- the models


class SherpaRunner:
    """Any sherpa-onnx offline recogniser: one stream per piece, the result's text."""

    def __init__(self, recognizer) -> None:
        self._r = recognizer

    def transcribe(self, samples: np.ndarray) -> str:
        stream = self._r.create_stream()
        stream.accept_waveform(SAMPLE_RATE, np.ascontiguousarray(samples, dtype=np.float32))
        self._r.decode_stream(stream)
        return stream.result.text

    def close(self) -> None:
        self._r = None
        models.release_memory()


class CallRunner:
    """A runtime with its own call (onnx-asr, faster-whisper): `fn(samples) -> text`."""

    def __init__(self, fn: Callable[[np.ndarray], str], keep: Any) -> None:
        self._fn, self._keep = fn, keep

    def transcribe(self, samples: np.ndarray) -> str:
        return self._fn(np.ascontiguousarray(samples, dtype=np.float32))

    def close(self) -> None:
        self._fn = self._keep = None
        models.release_memory()


class WorkerRunner:
    """The worker's own SpeechModel (Parakeet behind Silero VAD at its settings)."""

    def __init__(self, speech) -> None:
        self._s = speech

    def speech_regions(self, samples: np.ndarray) -> list[tuple[float, float]]:
        return self._s.speech_regions(samples)

    def transcribe(self, samples: np.ndarray) -> str:
        return ''.join(t.text for t in self._s.transcribe(samples))

    def close(self) -> None:
        self._s.close()


def load_runner(name: str, spec: dict, folder: Path, settings: dict):
    """The model behind `transcribe(samples) -> text` and `close()`, on `settings['threads']` CPU threads."""
    f = {role: str(folder / file) for role, file in spec['files'].items()}
    threads, language, kind = settings['threads'], settings['language'], spec['kind']
    if kind == 'worker_speech_pass':
        # The reference row is the phone's v3 with raw audio and Silero at 0.5 (RUNTIME, BAKEOFF.md): set explicitly, as the
        # worker's defaults are now v2 with no VAD and Silero's own default is 0.35.
        return WorkerRunner(models.SpeechModel.load(folder.parent, threads=threads, verify=False,
                                                    speech_gate='silero', vad_threshold=0.5,
                                                    asr_model='parakeet-v3'))
    if kind.startswith('sherpa_'):
        import sherpa_onnx
        r = sherpa_onnx.OfflineRecognizer
        if kind == 'sherpa_transducer':
            return SherpaRunner(r.from_transducer(encoder=f['encoder'], decoder=f['decoder'], joiner=f['joiner'],
                                                  tokens=f['tokens'], num_threads=threads, model_type='nemo_transducer'))
        if kind == 'sherpa_moonshine_v2':
            return SherpaRunner(r.from_moonshine_v2(encoder=f['encoder'], decoder=f['decoder'], tokens=f['tokens'],
                                                    num_threads=threads))
        if kind == 'sherpa_qwen3':
            # A 20 s piece of fast speech is about 80 words, ~110 tokens: room for twice that.
            return SherpaRunner(r.from_qwen3_asr(conv_frontend=f['conv_frontend'], encoder=f['encoder'],
                                                 decoder=f['decoder'], tokenizer=str(folder), num_threads=threads,
                                                 max_new_tokens=256, max_total_len=1024))
    if kind == 'onnx_asr_canary':
        import onnx_asr
        import onnxruntime as rt
        options = rt.SessionOptions()
        options.intra_op_num_threads = threads
        options.inter_op_num_threads = 1
        model = onnx_asr.load_model('nemo-canary-1b-v2', str(folder), quantization='int8', sess_options=options,
                                    providers=['CPUExecutionProvider'])
        return CallRunner(lambda x: model.recognize(x, sample_rate=SAMPLE_RATE, language=language), model)
    if kind == 'faster_whisper':
        from faster_whisper import WhisperModel
        model = WhisperModel(str(folder), device='cpu', compute_type='int8', cpu_threads=threads, num_workers=1,
                             local_files_only=True)

        def whisper(x: np.ndarray) -> str:
            segments, _ = model.transcribe(x, language=language, beam_size=settings['whisper_beam'], vad_filter=False,
                                           condition_on_previous_text=False, without_timestamps=True)
            return ''.join(s.text for s in segments)
        return CallRunner(whisper, model)
    raise ValueError(f'{name}: unknown kind {kind}')


def model_folder(spec: dict, roots: dict[str, Path]) -> Path:
    return Path(roots[spec['root']]) / spec['folder']


def verify_files(name: str, spec: dict, roots: dict[str, Path], verify: bool = True) -> dict:
    """Checks the model's files against its manifest (fetch_models.py's or fetch_bakeoff_models.py's)."""
    root = Path(roots[spec['root']])
    if spec['root'] == 'models':
        try:
            stamp = models.stamps(root, spec['roles'], verify)['asr']
        except (FileNotFoundError, KeyError, ValueError) as error:
            raise SystemExit(f'{name}: {error}; run worker/fetch_models.py') from None
        return {'name': spec['name'], 'license': spec['license'], 'kind': spec['kind'], 'file': stamp.file,
                'sha256': stamp.sha256}
    manifest_path = root / 'manifest.json'
    script = f'fetch_bakeoff_models.py --only {name}'
    if not manifest_path.is_file():
        raise SystemExit(f'{name}: {manifest_path} missing; run worker/{script}')
    entry = json.loads(manifest_path.read_text())['models'].get(name)
    if entry is None:
        raise SystemExit(f'{name}: not in {manifest_path}; run worker/{script}')
    for file in spec['files'].values():
        path = root / spec['folder'] / file
        if not path.is_file():
            raise SystemExit(f'{name}: {path} missing; run worker/{script}')
        if verify and models.sha256(path) != entry['files'].get(file):
            raise SystemExit(f'{name}: {path} does not match its manifest hash; run worker/{script}')
    first = next(iter(spec['files'].values()))
    return {'name': spec['name'], 'license': spec['license'], 'kind': spec['kind'],
            'file': f"{spec['folder']}/{first}", 'sha256': entry['files'].get(first)}


def missing_modules(kind: str) -> list[str]:
    return [m for m in MODULES[kind] if importlib.util.find_spec(m) is None]


# --------------------------------------------------------------------------------------------- audio and windows


def front_end_source() -> str:
    """Whose copy of the phone's front end this run uses: the worker's (`recap_worker.frontend`) when it is there."""
    return 'recap_worker.frontend' if _frontend is not None else 'bakeoff_mirror (local fallback)'


def front_end(samples: np.ndarray, variant: str) -> np.ndarray:
    """`phone`: TranscriptionAudio.process on the batch's 16-bit samples, as the phone feeds Parakeet.

    The worker's `recap_worker.frontend.prepare_speech` when it is there (so the bake-off measures what the server
    will run); until that branch lands, the local fallback below, diagnose_mirror's port."""
    if variant == 'phone' and _frontend is not None:
        return np.asarray(_frontend.prepare_speech(np.asarray(samples, np.float32)), np.float32)
    if variant == 'phone':
        pcm16 = np.clip(np.round(np.asarray(samples, np.float64) * 32768), -32768, 32767) / 32768
        return dm.Prepared(pcm16.astype(np.float32)).get('phone')
    return dm.Prepared(samples).get(variant)


def feed_windows(n: int, max_seconds: float, overlap_seconds: float = FLUID_OVERLAP_SECONDS,
                 native: bool = False, samples: np.ndarray | None = None) -> list[tuple[int, int]]:
    """The windows a model gets: the worker's `recap_worker.frontend.windows` for the phone's 15 s geometry when it is
    there; `chunk_plan` for shorter models (Moonshine), `--native-windows`, another overlap, or without it.

    `samples` is the prepared batch (`n` values), which `pipeline.transcribe_batch` passes to the planner: the starts
    then move to pauses and the last window ends at the speech floor, as on the phone."""
    if (_frontend is not None and not native and max_seconds * SAMPLE_RATE >= FLUID_MODEL_SAMPLES
            and overlap_seconds == FLUID_OVERLAP_SECONDS):
        plan = [(float(a), float(b)) for a, b in _frontend.windows(n, SAMPLE_RATE, samples)]
        if plan and abs(plan[-1][1] - n / SAMPLE_RATE) < 1e-3 and plan[-1][1] < n:    # given in seconds
            plan = [(a * SAMPLE_RATE, b * SAMPLE_RATE) for a, b in plan]
        return [(round(a), round(b)) for a, b in plan]
    return chunk_plan(n, max_seconds, overlap_seconds, native)


def chunk_plan(n: int, max_seconds: float, overlap_seconds: float = FLUID_OVERLAP_SECONDS,
               native: bool = False) -> list[tuple[int, int]]:
    """FluidAudio's windows over `n` samples for a model that takes at most `max_seconds` (15 s for Parakeet).

    The phone's 15 s is the limit for every model unless `native`: then a 30 s model (Whisper, which pads every
    input to 30 s and so pays for 30 s whatever it is given) gets windows of its own length, the same rules."""
    if n < FLUID_MIN_SAMPLES:
        return []
    limit = int(max_seconds * SAMPLE_RATE) if native else min(int(max_seconds * SAMPLE_RATE), FLUID_MODEL_SAMPLES)
    if n <= limit:
        return [(0, n)]
    chunk = max(limit - FLUID_MEL_HOP, FLUID_FRAME) // FLUID_FRAME * FLUID_FRAME
    overlap = min(int(overlap_seconds * SAMPLE_RATE), chunk // 2) // FLUID_FRAME * FLUID_FRAME
    stride = max(chunk - overlap, FLUID_FRAME) // FLUID_FRAME * FLUID_FRAME
    plan, start = [], 0
    while start + chunk < n:
        plan.append((start, start + chunk))
        start += stride
    plan.append((max(0, n - chunk), n))         # end-aligned: the last window is full length
    return plan


def stitch(left: list[str], last: tuple[int, float], right: list[str], right_seconds: float,
           overlap_seconds: float) -> tuple[list[str], bool]:
    """Joins the next window's words to the words so far; returns them and whether a shared run anchored the seam.

    `last` is (words, seconds) of the window before. The search covers the words each side likely heard in the
    overlap (by its word rate) plus a margin; the longest run of identical words, at least STITCH_MIN_RUN long, is
    kept once, split in its middle. Without one, each side keeps only its own half of the overlap.
    """
    if not right:
        return left, False
    if not left or last[0] == 0:
        return left + right, False
    est_left = math.ceil(last[0] * overlap_seconds / last[1]) if last[1] > 0 else last[0]
    est_right = math.ceil(len(right) * overlap_seconds / right_seconds) if right_seconds > 0 else len(right)
    span = max(est_left, est_right) + 3
    tail = left[-min(span, last[0]):]
    head = right[:span]
    m = difflib.SequenceMatcher(None, tail, head, autojunk=False).find_longest_match(0, len(tail), 0, len(head))
    if m.size >= STITCH_MIN_RUN:
        half = m.size // 2
        return left[:len(left) - len(tail) + m.a + half] + right[m.b + half:], True
    drop_left = min(last[0], round(last[0] * (overlap_seconds / 2) / last[1])) if last[1] > 0 else 0
    drop_right = round(len(right) * (overlap_seconds / 2) / right_seconds) if right_seconds > 0 else 0
    return left[:len(left) - drop_left] + right[drop_right:], False


# --------------------------------------------------------------------------------------------- one model, one child


def should_stop(infer_seconds: float, fed_seconds: float, stop_rtf: float) -> bool:
    """After STOP_MIN_FED_SECONDS of audio, a model slower than `stop_rtf` (0 = never) is not run further."""
    return stop_rtf > 0 and fed_seconds >= STOP_MIN_FED_SECONDS and infer_seconds > stop_rtf * fed_seconds


def transcribe_conversation(work, cipher, n: int, duration_ms: int, runner, spec: dict, settings: dict) -> dict:
    """One conversation through one model, as `feed` says; numbers only."""
    cfg = pipeline.Config()
    feed_kind = spec.get('feed') or settings['feed']
    variant = spec.get('variant') or settings['variant']
    t_start = time.perf_counter()
    duration = duration_ms / 1000
    lines = cm.phone_lines(work, cipher, n, duration)
    phone_text = ' '.join(x.text for x in lines)
    phone_speech = dm.union([(x.start, x.end) for x in lines if x.text.strip()])
    line_words = [(x.start, x.end, len(cm.normalize_words(x.text))) for x in lines]
    words: list[str] = []
    f = {'lost_pieces': 0, 'lost_piece_seconds': 0.0, 'fed_seconds': 0.0, 'pieces': 0, 'empty_pieces': 0,
         'empty_piece_seconds': 0.0, 'infer_seconds': 0.0,
         'infer_cpu_seconds': 0.0, 'vad_seconds': 0.0, 'longest_piece_seconds': 0.0, 'seams': 0, 'seams_matched': 0}

    def phone_words_in(start: float, end: float) -> float:
        """The phone's words in [start, end), each line's spread evenly over its time."""
        total = 0.0
        for s, e, k in line_words:
            if e > start and s < end:
                total += k * (min(e, end) - max(s, start)) / (e - s) if e > s else k
        return total

    def run(samples: np.ndarray, at: float) -> list[str]:
        seconds = len(samples) / SAMPLE_RATE
        t, cpu = time.perf_counter(), time.process_time()
        found = cm.normalize_words(runner.transcribe(samples))
        f['infer_seconds'] += time.perf_counter() - t
        f['infer_cpu_seconds'] += time.process_time() - cpu    # all threads; wall time is the figure
        f['fed_seconds'] += seconds
        f['pieces'] += 1
        f['longest_piece_seconds'] = max(f['longest_piece_seconds'], seconds)
        if not found:
            f['empty_pieces'] += 1
            f['empty_piece_seconds'] += seconds
        expected = phone_words_in(at, at + seconds)
        if expected >= LOST_MIN_PHONE_WORDS and len(found) < LOST_SHARE * expected:
            f['lost_pieces'] += 1                           # empty, or collapsed to a word or two, where speech is
            f['lost_piece_seconds'] += seconds
        return found

    source = cm.MirrorAudioSource(work, cipher, n, duration_ms)
    for window in win.windows(source.blocks(), cfg.window_seconds, cfg.window_search_seconds):
        samples = front_end(window.samples, variant)       # one batch: the gain is the batch's
        if feed_kind == 'windows':
            # The phone transcribes each batch on its own (`frontend.batches`: at most 30 s, cut at gaps of more
            # than 2 s; the gaps belong to none), so windows and seams never cross a batch boundary.
            batch_spans = ([(int(a), int(b)) for a, b in _frontend.batches(window.samples, SAMPLE_RATE)]
                           if _frontend is not None else [(0, len(samples))])
            joined: list[str] = []
            for b0, b1 in batch_spans:
                part: list[str] = []
                last, prev_end = (0, 0.0), None
                for a, b in feed_windows(b1 - b0, spec['piece_seconds'], settings['overlap_seconds'],
                                         settings.get('native_windows', False), samples[b0:b1]):
                    found = run(samples[b0 + a:b0 + b], window.start + (b0 + a) / SAMPLE_RATE)
                    seconds = (b - a) / SAMPLE_RATE
                    if prev_end is None:
                        part = found
                    else:
                        f['seams'] += 1
                        part, matched = stitch(part, last, found, seconds, (prev_end - a) / SAMPLE_RATE)
                        f['seams_matched'] += matched
                    last, prev_end = (len(found), seconds), b
                joined += part
            words += joined
            continue
        if feed_kind == 'spans':
            spans = dm.clip_to(phone_speech, window.start, window.start + window.duration)
        else:                                               # 'vad': the worker's speech pass
            t = time.perf_counter()
            spans = runner.speech_regions(samples)
            vad = time.perf_counter() - t
            f['vad_seconds'] += vad
            f['infer_seconds'] += vad                     # the speech pass is part of this model's cost
        for region in win.speech_spans(spans, len(samples), cfg.speech_pad_seconds, cfg.speech_merge_gap_seconds):
            for piece in win.pieces(samples, region, spec['piece_seconds'], cfg.piece_search_seconds):
                words += run(samples[piece.start:piece.end], window.start + piece.start / SAMPLE_RATE)
        del window, samples
    m = cm.word_metrics(phone_text, ' '.join(words), duration)
    wall = time.perf_counter() - t_start
    return {'audio_seconds': round(duration, 1), 'phone_words': m['phone_words'], 'words': m['server_words'],
            'edits': m['edits'], 'wpm': m['server_wpm'], 'word_difference_rate': m['word_difference_rate'],
            'pieces': f['pieces'], 'empty_pieces': f['empty_pieces'],
            'empty_piece_seconds': round(f['empty_piece_seconds'], 1), 'seams': f['seams'],
            'seams_matched': f['seams_matched'], 'lost_pieces': f['lost_pieces'],
            'lost_piece_seconds': round(f['lost_piece_seconds'], 1), 'fed_seconds': round(f['fed_seconds'], 1),
            'longest_piece_seconds': round(f['longest_piece_seconds'], 2),
            'infer_seconds': round(f['infer_seconds'], 2), 'infer_cpu_seconds': round(f['infer_cpu_seconds'], 2),
            'vad_seconds': round(f['vad_seconds'], 2),
            'other_seconds': round(wall - f['infer_seconds'], 2),   # decrypt, decode, clean-up, windows
            'rtf': cm._r(f['infer_seconds'] / f['fed_seconds'], 4) if f['fed_seconds'] else None}


def candidate_job(job: dict, conn) -> None:
    """In the child process: load one model, run it over its conversations, send numbers back as they come."""
    def send(*message) -> None:
        conn.send(message)

    try:
        rss0 = memory.rss_bytes()
        t0 = time.perf_counter()
        runner = (job['loader'] or load_runner)(job['name'], job['spec'], Path(job['folder']), job['settings'])
        send('loaded', {'load_seconds': round(time.perf_counter() - t0, 1),
                        'rss_before_load_mb': round(rss0 / memory.MB),
                        'rss_after_load_mb': round(memory.rss_bytes() / memory.MB),
                        'peak_rss_after_load_mb': round(memory.high_water_bytes() / memory.MB)})
        cipher = cm.load_key(job['key'])
        work = sqlite3.connect('file:' + quote(job['work'], safe='/') + '?mode=ro', uri=True, isolation_level=None)
        infer = fed = 0.0
        try:
            for n, duration_ms in job['conversations']:
                try:
                    row = transcribe_conversation(work, cipher, n, duration_ms, runner, job['spec'], job['settings'])
                except Exception as error:  # noqa: BLE001 - one bad conversation must not stop the model; no text
                    row = {'error': type(error).__name__}
                send('row', n, row)
                infer += row.get('infer_seconds', 0.0)
                fed += row.get('fed_seconds', 0.0)
                if should_stop(infer, fed, job['settings']['stop_rtf']):
                    send('stopped', None)
                    break
        finally:
            work.close()
            runner.close()
        send('done', {'peak_rss_mb': round(memory.high_water_bytes() / memory.MB)})
    except Exception as error:  # noqa: BLE001 - the parent records the type only
        send('error', type(error).__name__)
    finally:
        conn.close()


class CgroupPeak:
    """The container's memory (cgroup v2 `memory.current`, v1 `usage_in_bytes`) sampled every 20 ms while one model
    runs: `memory.peak` only ever rises, so it cannot say which model reached it. None outside the container."""

    PATHS = ('/sys/fs/cgroup/memory.current', '/sys/fs/cgroup/memory/memory.usage_in_bytes')

    def __init__(self) -> None:
        self.path = next((p for p in self.PATHS if Path(p).is_file()), None)
        if os.environ.get('RECAP_WORKER_IN_CONTAINER') != '1':
            self.path = None
        self.before = self.peak = self.read()
        self._stop = threading.Event()
        self._thread = threading.Thread(target=self._run, name='cgroup-sampler', daemon=True)

    def read(self) -> int | None:
        if self.path is None:
            return None
        try:
            return int(Path(self.path).read_text().strip())
        except (OSError, ValueError):
            return None

    def _run(self) -> None:
        while not self._stop.wait(0.02):
            value = self.read()
            if value is not None and (self.peak is None or value > self.peak):
                self.peak = value

    def __enter__(self) -> 'CgroupPeak':
        self._thread.start()
        return self

    def __exit__(self, *exc: object) -> None:
        self._stop.set()
        self._thread.join()

    def report(self) -> dict:
        mb = (lambda b: round(b / memory.MB) if b is not None else None)
        return {'cgroup_before_mb': mb(self.before), 'cgroup_peak_mb': mb(self.peak)}


def run_candidate(job: dict, log: Callable[[str], None]) -> dict:
    """One model in a fresh process (spawned, so its memory starts from nothing); its messages as they arrive."""
    ctx = multiprocessing.get_context('spawn')
    receive, send = ctx.Pipe(duplex=False)
    proc = ctx.Process(target=candidate_job, args=(job, send), name=f'bakeoff-{job["name"]}')
    t0 = time.perf_counter()
    out: dict[str, Any] = {'status': 'failed', 'rows': {}}
    total = len(job['conversations'])
    with CgroupPeak() as cgroup:
        proc.start()
        send.close()
        while True:
            try:
                message = receive.recv()
            except EOFError:
                break
            kind = message[0]
            if kind == 'loaded':
                out.update(message[1])
                log(f'{job["name"]}: loaded in {message[1]["load_seconds"]:.0f} s, {message[1]["rss_after_load_mb"]} MB')
            elif kind == 'row':
                n, row = message[1], message[2]
                out['rows'][n] = row
                log(f'{job["name"]}: conversation {len(out["rows"])}/{total}: '
                    f'{row.get("fed_seconds", 0) / 60:.1f} min fed, {row.get("infer_seconds", 0):.0f} s'
                    f'{" (failed)" if "error" in row else ""}')
            elif kind == 'stopped':
                out['status'] = 'stopped_too_slow'
            elif kind == 'done':
                out.update(message[1])
                if out['status'] == 'failed':
                    out['status'] = 'ok'
            elif kind == 'error':
                out['error'] = message[1]
        proc.join()
    receive.close()
    out.update(cgroup.report())
    if proc.exitcode and 'error' not in out and out['status'] not in ('ok', 'stopped_too_slow'):
        # SIGKILL is what the kernel's OOM killer sends when the container reaches its memory cap.
        out['status'] = 'killed' if proc.exitcode < 0 else 'failed'
        out['exit_signal' if proc.exitcode < 0 else 'exit_code'] = abs(proc.exitcode)
    out['wall_seconds'] = round(time.perf_counter() - t0, 1)
    return out


# --------------------------------------------------------------------------------------------- the run


def select(args, conn, cipher) -> tuple[list[cm.Candidate], list[int], dict]:
    """diagnose_mirror's selection: an earlier run's conversations (`--match-summary`), or the most recent."""
    cands = cm.candidates(conn, cipher, args.account, int(args.min_minutes * 60_000), int(args.max_minutes * 60_000))
    cutoff = None
    if args.started_before:
        cutoff = int(datetime.fromisoformat(args.started_before.replace('Z', '+00:00')).timestamp() * 1000)
        for c in cands:
            if c.reason is None and c.started_at >= cutoff:
                c.reason = 'started_after_cutoff'
    if args.match_summary:
        rows = dm.prior_rows(args.match_summary)
        if not rows:
            raise SystemExit(f'{args.match_summary}: no conversation rows found')
        return dm.match_prior(conn, cipher, args.account, cands, rows)
    chosen, report = cm.select(cands, args.count)
    return chosen, list(range(1, len(chosen) + 1)), {'mode': 'recency', 'cutoff': cutoff is not None} | report


def subset(convs: list[tuple[int, int, str | None]], indexes: list[int], k: int = SUBSET) -> list[int]:
    """The second pass's conversations: the lowest-index one of each speaker bucket, then by index, `k` in all."""
    ok = sorted((indexes[n - 1], n, bucket) for n, d, bucket in convs if d > 0)
    picked: list[int] = []
    for b in cm.BUCKETS:
        first = next((n for _, n, bucket in ok if bucket == b), None)
        if first is not None and len(picked) < k:
            picked.append(first)
    picked += [n for _, n, _ in ok if n not in picked][:max(0, k - len(picked))]
    return sorted(picked, key=lambda n: indexes[n - 1])


def phone_side(work, cipher, n: int, duration_ms: int) -> dict:
    duration = duration_ms / 1000
    lines = cm.phone_lines(work, cipher, n, duration)
    words = len(cm.normalize_words(' '.join(x.text for x in lines)))
    speech = dm.union([(x.start, x.end) for x in lines if x.text.strip()])
    return {'words': words, 'wpm': cm._r(words / (duration / 60), 1) if duration > 0 else None,
            'speech_seconds': round(sum(e - s for s, e in speech), 1)}


def pooled(rows: list[dict]) -> float | None:
    """Word difference over many conversations: all edits / the mean of all words on both sides."""
    mean = sum((r['phone_words'] + r['words']) / 2 for r in rows)
    return round(sum(r['edits'] for r in rows) / mean, 4) if mean else None


def candidate_totals(name: str, result: dict, reference: dict | None) -> dict:
    ok = {n: r for n, r in result['rows'].items() if 'error' not in r}
    rows = list(ok.values())
    audio = sum(r['audio_seconds'] for r in rows)
    fed = sum(r['fed_seconds'] for r in rows)
    infer = sum(r['infer_seconds'] for r in rows)
    pieces = sum(r['pieces'] for r in rows)
    phone_words = sum(r['phone_words'] for r in rows)
    words = sum(r['words'] for r in rows)
    seams = sum(r.get('seams', 0) for r in rows)
    rtf = cm._r(infer / fed, 4) if fed else None
    out = {'conversations': len(rows), 'failed_conversations': len(result['rows']) - len(rows),
           'audio_minutes': round(audio / 60, 1), 'fed_minutes': round(fed / 60, 1),
           'phone_words': phone_words, 'words': words, 'wpm': cm._r(words / (audio / 60), 1) if audio else None,
           'words_per_phone_word': cm._share(words, phone_words), 'word_difference_rate': pooled(rows),
           'mean_conversation_word_difference_rate':
               cm._r(sum(r['word_difference_rate'] for r in rows) / len(rows), 4) if rows else None,
           'pieces': pieces, 'empty_pieces': sum(r['empty_pieces'] for r in rows),
           'empty_piece_share': cm._share(sum(r['empty_pieces'] for r in rows), pieces),
           'empty_seconds_share': cm._share(sum(r['empty_piece_seconds'] for r in rows), fed),
           # windows where the phone has words and the model gave under a quarter of them (empty or collapsed)
           'lost_pieces': sum(r.get('lost_pieces', 0) for r in rows),
           'lost_piece_share': cm._share(sum(r.get('lost_pieces', 0) for r in rows), pieces),
           'seams': seams, 'seams_matched_share': cm._share(sum(r.get('seams_matched', 0) for r in rows), seams),
           'longest_piece_seconds': max((r['longest_piece_seconds'] for r in rows), default=None),
           'infer_seconds': round(infer, 1), 'other_seconds': round(sum(r['other_seconds'] for r in rows), 1),
           'rtf': rtf, 'rtf_of_recording': cm._r(infer / audio, 4) if audio else None,
           # CPU seconds of all the model's threads per second fed: on a shared machine, wall time / threads >= this
           'cpu_seconds_per_second_fed':
               cm._r(sum(r.get('infer_cpu_seconds', 0.0) for r in rows) / fed, 4) if fed else None,
           'too_slow_for_daily_use': None if rtf is None else rtf > DAILY_RTF}
    if reference is not None:
        same = [reference['rows'][n] for n in ok if n in reference['rows'] and 'error' not in reference['rows'][n]]
        out['reference_word_difference_rate_same_conversations'] = pooled(same) if len(same) == len(ok) else None
    return out


def estimate_minutes(names: list[str], audio_seconds: float, speech_seconds: float, subset_audio: float,
                     settings: dict) -> float:
    total = 0.0
    for n in names:
        spec = CANDIDATES[n]
        audio = subset_audio if n in settings['second_pass'] else audio_seconds
        feed = spec.get('feed') or settings['feed']
        if feed == 'windows':
            chunk = spec['piece_seconds'] if settings.get('native_windows') else min(spec['piece_seconds'], 15.0)
            fed = audio * chunk / max(chunk - settings['overlap_seconds'], 1.0)
        else:
            fed = speech_seconds * 1.1 * (audio / audio_seconds if audio_seconds else 0)
        total += spec['expected_rtf'] * fed + audio * 0.02 + 30
    return total / 60


def table(summary: dict) -> str:
    s = summary['settings']
    order = s['order']
    width = max(8, *(len(n) + 2 for n in order))
    convs = summary['conversations']
    feeds = {'windows': ('FluidAudio windows (each model\'s own length, 2 s overlap, no VAD)' if s['native_windows']
                         else 'FluidAudio windows (14.96 s, 2 s overlap, no VAD)'),
             'spans': 'the phone\'s own speech spans'}
    out = [f"Word difference from the phone's transcript (%). Audio: {s['variant']} clean-up, {feeds[s['feed']]}; "
           f"{BASELINE}-vad is the worker today. The phone's words per minute first; \"x\" = failed, \"-\" = not run.",
           ' idx bucket       min  phone' + ''.join(f'{n:>{width}}' for n in order)]

    def cell(r: dict | None, key: str, scale: float = 1.0) -> str:
        if r is None:
            return f'{"-":>{width}}'
        if 'error' in r:
            return f'{"x":>{width}}'
        v = r[key]
        return f'{"-":>{width}}' if v is None else f'{v * scale:{width}.0f}'

    for c in convs:
        if 'error' in c:
            out.append(f"{c['index']:4d} {c['bucket'] or '-':<10} failed: {c['error']}")
            continue
        out.append(f"{c['index']:4d} {c['bucket'] or '-':<10} {c['audio_seconds'] / 60:5.1f} {c['phone']['wpm'] or 0:6.0f}"
                   + ''.join(cell(c['candidates'].get(n), 'word_difference_rate', 100) for n in order))
    out += ['', 'Words per minute of audio:', ' idx' + ''.join(f'{n:>{width}}' for n in order)]
    for c in convs:
        if 'error' not in c:
            out.append(f"{c['index']:4d}" + ''.join(cell(c['candidates'].get(n), 'wpm') for n in order))
    name_w = max(len(n) for n in order) + 1
    out += ['', f'Per model, over the conversations it ran. wdiff% pools all edits; "v3 same" is {BASELINE} on the '
                'same conversations;',
            'empty% = windows (pieces) with no word, empty-s% their share of the seconds fed; lost% = windows where the '
            'phone has',
            f'{LOST_MIN_PHONE_WORDS}+ words and the model gave under {LOST_SHARE:.0%} of them; rtf = inference seconds '
            'per second fed',
            '(2 CPUs); cpu = CPU seconds of all its threads per second fed; cg MB = the container\'s memory peak while '
            'it ran;',
            'rss MB = its own process\'s peak.',
            (f"{'model':<{name_w}} status            conv  wdiff%  v3 same    wpm  words/ph  empty%  empty-s%"
             "   lost%     rtf     cpu  load s   cg MB  rss MB  speed")]
    for n in order:
        cand = summary['candidates'][n]
        t = cand.get('totals') or {}

        def p(v: float | None, w: int) -> str:
            return f'{"-":>{w}}' if v is None else f'{100 * v:{w}.1f}'

        def num(v: Any, w: int) -> str:
            return f'{"-":>{w}}' if v is None else f'{v:>{w}}'

        speed = '-' if t.get('too_slow_for_daily_use') is None else (
            'too slow for daily use' if t['too_slow_for_daily_use'] else 'ok')
        if n in s['second_pass']:
            speed += f'; second-pass candidate ({len(cand["conversations_run"])} conversations)'
        rtf, cpu = t.get('rtf'), t.get('cpu_seconds_per_second_fed')
        out.append(f"{n:<{name_w}} {cand['status']:<16} {t.get('conversations', 0):5d} "
                   f"{p(t.get('word_difference_rate'), 7)} "
                   f"{p(t.get('reference_word_difference_rate_same_conversations'), 8)} "
                   f"{t.get('wpm') or 0:6.0f} {p(t.get('words_per_phone_word'), 9)} {p(t.get('empty_piece_share'), 7)} "
                   f"{p(t.get('empty_seconds_share'), 9)} {p(t.get('lost_piece_share'), 7)} {'-' if rtf is None else f'{rtf:.3f}':>7} "
                   f"{'-' if cpu is None else f'{cpu:.3f}':>7} {num(cand.get('load_seconds'), 7)} "
                   f"{num(cand.get('cgroup_peak_mb'), 7)} {num(cand.get('peak_rss_mb'), 7)}  {speed}"
                   + (f" ({cand['error']})" if 'error' in cand else ''))
    t = summary['totals']
    sel = summary['selection']
    out += ['', f"total: {t['conversations']} conversations, {t['audio_minutes']} min of audio, phone {t['phone_words']} "
                f"words over {t['phone_speech_minutes']} min of speech; run {t['wall_minutes']} min; container memory "
                f"peak {summary['memory_mb']['cgroup_peak']} MB"]
    if sel.get('mode') == 'matched':
        out.append(f"selection: matched {sel['matched']} of {sel['rows']} earlier rows (phone words verified "
                   f"{sel['phone_words_verified']}, changed {sel['phone_words_differ']}; unmatched {sel['unmatched']}, "
                   f"ambiguous {sel['ambiguous']}); by bucket {sel['selected']}")
    else:
        out.append(f"selection: {sel['selected_total']} of {sel['eligible']} eligible by recency "
                   f"({sel['mirrored_conversations']} mirrored); by bucket {sel['selected']}"
                   + ('' if sel.get('cutoff') else '; conversations mirrored since an earlier run change this set'))
    return '\n'.join(out) + '\n'


def versions() -> dict[str, str]:
    out = pipeline.versions()
    for dist in ('faster-whisper', 'ctranslate2', 'onnx-asr', 'onnxruntime', 'tokenizers'):
        try:
            out[dist] = importlib.metadata.version(dist)
        except importlib.metadata.PackageNotFoundError:
            pass
    return out


def names_list(value: str, flag: str) -> list[str]:
    names = [n for n in value.split(',') if n]
    unknown = [n for n in names if n not in CANDIDATES]
    if unknown or len(set(names)) != len(names):
        raise SystemExit(f'{flag}: one or more of {", ".join(CANDIDATES)}, each once')
    return names


def run(args: argparse.Namespace, loader: Callable | None = None) -> dict:
    """`loader(name, spec, folder, settings)` gives a model; tests pass a module-level stand-in (it is pickled)."""
    if not cm.ACCOUNT_ID.fullmatch(args.account):
        raise SystemExit('--account must be an account id (36 characters, hex and dashes)')
    out = Path(args.out)
    if not out.is_dir():
        raise SystemExit(f'{out} is not a folder')
    order = names_list(args.candidates, '--candidates')
    if not order:
        raise SystemExit('--candidates: name at least one model')
    asked = set(names_list(args.second_pass, '--second-pass'))
    second_pass = [n for n in order if n in asked]
    if args.variant not in dm.VARIANTS:
        raise SystemExit(f'--variant: one of {", ".join(dm.VARIANTS)}')
    if args.feed not in ('windows', 'spans'):
        raise SystemExit('--feed: windows or spans')
    roots = {'models': Path(args.models), 'bakeoff': Path(args.bakeoff_models)}
    if loader is None:                    # before the copy, so a missing model or package fails in seconds
        stamps = {}
        for n in order:
            spec = CANDIDATES[n]
            if missing := missing_modules(spec['kind']):
                raise SystemExit(f'{n} needs {", ".join(missing)}: use an isolated benchmark environment '
                                 'with the packages in worker/bakeoff-requirements.txt')
            stamps[n] = verify_files(n, spec, roots, verify=not args.no_verify)
    else:
        stamps = {n: {k: CANDIDATES[n][k] for k in ('name', 'license', 'kind')} for n in order}
    settings = {'threads': args.threads, 'language': args.language, 'variant': args.variant, 'feed': args.feed,
                'native_windows': args.native_windows,
                'overlap_seconds': FLUID_OVERLAP_SECONDS, 'whisper_beam': args.whisper_beam,
                'stop_rtf': args.stop_rtf, 'second_pass': second_pass}
    work_dir = out / '.work'
    if work_dir.exists() and not work_dir.is_symlink():
        shutil.rmtree(work_dir)            # a copy left by an earlier run that was killed
    lower_priority(args.nice)              # the model processes inherit it
    cipher = cm.load_key(args.key)
    conn = cm.open_readonly(args.db)
    try:
        if conn.execute('SELECT 1 FROM account WHERE id = ?', (args.account,)).fetchone() is None:
            raise SystemExit('no such account')
        chosen, indexes, report = select(args, conn, cipher)
        cm.private_dir(work_dir)
        t0 = time.perf_counter()
        work = cm.extract(conn, cipher, args.account, chosen, work_dir / 'extract.sqlite')
        report['extract_seconds'] = round(time.perf_counter() - t0, 1)
    finally:
        conn.close()                       # --db is not read again
    t_run = time.perf_counter()
    results: dict[str, dict] = {}
    try:
        convs = work.execute('SELECT n, duration_ms, bucket FROM conversation ORDER BY n').fetchall()
        phone = {n: phone_side(work, cipher, n, d) for n, d, _ in convs if d > 0}
        work.close()
        lengths = {n: d for n, d, _ in convs if d > 0}
        sub = subset(convs, indexes, args.subset)
        audio = sum(lengths.values()) / 1000
        speech = sum(p['speech_seconds'] for p in phone.values())
        print(f'selected {len(chosen)} conversations, {audio / 60:.0f} min of audio, {speech / 60:.0f} min of phone '
              f'speech; extract done in {report["extract_seconds"]:.0f} s, the database given as --db is no longer '
              f'read; expect roughly '
              f'{estimate_minutes(order, audio, speech, sum(lengths[n] for n in sub) / 1000, settings):.0f} min for '
              f'{len(order)} models on 2 cores ({len(second_pass)} on {len(sub)} conversations)', file=sys.stderr)
        for name in order:
            spec = CANDIDATES[name]
            if args.piece_seconds and spec['kind'] != 'worker_speech_pass':
                spec = spec | {'piece_seconds': args.piece_seconds}
            mine = sub if name in second_pass else list(lengths)
            job = {'name': name, 'spec': spec, 'folder': str(model_folder(spec, roots)), 'key': str(args.key),
                   'work': str((work_dir / 'extract.sqlite').resolve()),
                   'conversations': [(n, lengths[n]) for n in mine], 'settings': settings, 'loader': loader}
            results[name] = run_candidate(job, lambda s: print(s, file=sys.stderr, flush=True))
            results[name]['piece_seconds'] = spec['piece_seconds']
            results[name]['feed'] = spec.get('feed') or args.feed
            results[name]['variant'] = spec.get('variant') or args.variant
            results[name]['conversations_run'] = sorted(indexes[n - 1] for n in mine)
            print(f'{name}: {results[name]["status"]} in {results[name]["wall_seconds"]:.0f} s', file=sys.stderr)
    finally:
        work.close()
        shutil.rmtree(work_dir, ignore_errors=True)
    reference = results.get(BASELINE)
    candidates_out = {}
    for name in order:
        r = results[name]
        candidates_out[name] = {k: v for k, v in r.items() if k != 'rows'} | {
            'totals': candidate_totals(name, r, reference if name != BASELINE else None)}
    rows = []
    for n, duration_ms, bucket in convs:
        row: dict[str, Any] = {'index': indexes[n - 1], 'bucket': bucket, 'audio_seconds': round(duration_ms / 1000, 1)}
        if duration_ms <= 0:
            row['error'] = 'audio_changed_during_run'
        else:
            row['phone'] = phone[n]
            row['candidates'] = {name: results[name]['rows'][n] for name in order if n in results[name]['rows']}
        rows.append(row)
    rows.sort(key=lambda r: r['index'])
    ok_rows = [r for r in rows if 'error' not in r]
    cfg = pipeline.Config()
    summary = {'schema': SCHEMA, 'created': datetime.now(timezone.utc).strftime('%Y-%m-%dT%H:%MZ'),
               'selection': report, 'models': stamps, 'versions': versions(),
               'settings': {'order': order, 'reference': BASELINE, 'second_pass': second_pass,
                            'second_pass_conversations': sorted(indexes[n - 1] for n in sub),
                            'threads': args.threads, 'variant': args.variant, 'feed': args.feed,
                            'language': args.language, 'whisper_beam': args.whisper_beam, 'stop_rtf': args.stop_rtf,
                            'daily_rtf': DAILY_RTF, 'window_samples_15s_model': chunk_plan(10 ** 7, 15.0)[0][1],
                            'overlap_seconds': FLUID_OVERLAP_SECONDS, 'stitch_min_run': STITCH_MIN_RUN,
                            'native_windows': args.native_windows, 'lost_share': LOST_SHARE,
                            'front_end': front_end_source(),
                            'lost_min_phone_words': LOST_MIN_PHONE_WORDS,
                            'batch_seconds': cfg.window_seconds,
                            'phone_target_dbfs': dm.PHONE_TARGET_DBFS, 'phone_max_gain_db': dm.PHONE_MAX_GAIN_DB,
                            'phone_ceiling_dbfs': dm.PHONE_CEILING_DBFS, 'phone_highpass_hz': dm.PHONE_HIGHPASS_HZ,
                            'speech_pad_seconds': cfg.speech_pad_seconds,
                            'speech_merge_gap_seconds': cfg.speech_merge_gap_seconds,
                            'piece_search_seconds': cfg.piece_search_seconds,
                            'min_minutes': args.min_minutes, 'max_minutes': args.max_minutes},
               'candidates': candidates_out, 'conversations': rows,
               'totals': {'conversations': len(rows), 'failed': len(rows) - len(ok_rows),
                          'audio_minutes': round(sum(r['audio_seconds'] for r in ok_rows) / 60, 1),
                          'phone_words': sum(r['phone']['words'] for r in ok_rows),
                          'phone_speech_minutes': round(sum(r['phone']['speech_seconds'] for r in ok_rows) / 60, 1),
                          'wall_minutes': round((time.perf_counter() - t_run) / 60, 1)},
               'memory_mb': {'parent_peak_rss': round(memory.high_water_bytes() / memory.MB),
                             'cgroup_peak': (lambda b: round(b / memory.MB) if b else None)(memory.cgroup_peak_bytes())}}
    check_numbers_only(summary)
    cm.write_atomic(out / 'bakeoff.json', json.dumps(summary, indent=1, allow_nan=False) + '\n')
    text = table(summary)
    cm.write_atomic(out / 'bakeoff.txt', text)
    sys.stdout.write(text)
    return summary


def check_numbers_only(value: Any, path: tuple[str, ...] = ()) -> None:
    """Refuses any string outside the few fixed fields (`STRING_KEYS`) before bakeoff.json is written.

    Model names appear only as keys, and under `models` and `settings`, from this file's own table."""
    if isinstance(value, dict):
        for k, v in value.items():
            if isinstance(k, str) and path and path[-1] == 'candidates' and k not in CANDIDATES:
                raise ValueError('an unknown key under candidates: ' + '.'.join(path))
            check_numbers_only(v, path + (str(k),))
    elif isinstance(value, (list, tuple)):
        for v in value:
            check_numbers_only(v, path)
    elif isinstance(value, str) and not STRING_KEYS & set(path):
        raise ValueError('a string outside the fixed fields: ' + '.'.join(path))


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(prog='bakeoff_mirror', description=__doc__.split('\n\n')[0])
    sub = parser.add_subparsers(dest='command', required=True)
    r = sub.add_parser('run', help='compare candidate speech models on one account\'s mirrored audio (numbers only)')
    r.add_argument('--db', required=True, type=Path)
    r.add_argument('--key', required=True, type=Path)
    r.add_argument('--account', required=True, help='the account to use; there is no default')
    r.add_argument('--models', type=Path, default=Path(os.environ.get('RECAP_WORKER_MODELS', '/models')),
                   help='the worker\'s models (fetch_models.py): the baseline and the VAD reference')
    r.add_argument('--bakeoff-models', type=Path, default=Path('/bakeoff'), help='fetch_bakeoff_models.py\'s folder')
    r.add_argument('--out', required=True, type=Path)
    r.add_argument('--candidates', default=','.join(CANDIDATES), help=f'of {", ".join(CANDIDATES)}; in run order')
    r.add_argument('--second-pass', default=','.join(n for n, v in RUNTIME.items() if v.get('second_pass')),
                   help='models run on --subset conversations only (default: the ones too slow for a main model)')
    r.add_argument('--subset', type=int, default=SUBSET, help='conversations a second-pass model runs on')
    r.add_argument('--count', type=int, default=cm.DEFAULT_COUNT)
    r.add_argument('--min-minutes', type=float, default=1.0)
    r.add_argument('--max-minutes', type=float, default=90.0)
    r.add_argument('--match-summary', type=Path, default=None,
                   help='an earlier compare_mirror summary.json or summary.txt: use the same conversations')
    r.add_argument('--started-before', default=None,
                   help='only conversations that started before this UTC time (e.g. 2026-11-22T12:00Z)')
    r.add_argument('--feed', default='windows', help='windows (default: FluidAudio\'s, no VAD) or spans (the phone\'s)')
    r.add_argument('--variant', default='phone', help=f'clean-up: one of {", ".join(dm.VARIANTS)} (default phone)')
    r.add_argument('--native-windows', action='store_true',
                   help='windows of each model\'s own length (Whisper, Canary: 30 s) instead of the phone\'s 14.96 s')
    r.add_argument('--piece-seconds', type=float, default=0.0,
                   help='one window length for every model (default 0: each model\'s own, at most 15 s)')
    r.add_argument('--language', default='en', help='for the models that take one (Whisper, Canary)')
    r.add_argument('--whisper-beam', type=int, default=5)
    r.add_argument('--stop-rtf', type=float, default=1.0,
                   help=f'stop a model slower than this after {STOP_MIN_FED_SECONDS / 60:.0f} min of audio (0: never)')
    r.add_argument('--threads', type=int, default=int(os.environ.get('RECAP_WORKER_THREADS', '2')))
    r.add_argument('--nice', type=int, default=19)
    r.add_argument('--no-verify', action='store_true', help='skip re-hashing the model files before the run')
    args = parser.parse_args(argv)
    if args.count < 1 or args.subset < 1:
        raise SystemExit('--count and --subset must be at least 1')
    if args.match_summary and args.started_before:
        raise SystemExit('--match-summary and --started-before are alternatives')
    run(args)
    return 0


if __name__ == '__main__':
    sys.exit(main())
