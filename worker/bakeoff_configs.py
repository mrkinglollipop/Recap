#!/usr/bin/env python3
"""The worker's own speech configurations on one account's mirrored recordings, against the phone. Numbers only.

PR 441 added the phone's front end (`recap_worker/frontend.py`), Silero at 0.35 and `asr_model='parakeet-v2'`.
This tool compares `pipeline.window_words` under several configurations on the same recordings as diagnose_mirror.py.
Configurations run one at a time, each in its own child process:

    v3-vad-0.35   Parakeet TDT 0.6B v3 int8, Silero at 0.35 (the former default from PR 441)
    v2-vad-0.35   Parakeet TDT 0.6B v2 int8, Silero at 0.35
    v2-windows    v2 with no VAD: every 30 s batch in FluidAudio's overlapping 14.96 s windows, stitched (the
                  worker's default)
    v2-vad-0.2    v2, Silero at 0.2

Every one goes through the phone's front end first (that is what `window_words` does). Per conversation and
pooled (all, per speaker bucket, and the `--focus` indexes):

- words as a share of the phone's, and the word difference from the phone (edits / mean of the two counts,
  compare_mirror's normalisation). The phone's transcript is the reference, not ground truth. This measures agreement with the
  phone rather than accuracy;
- model calls (VAD pieces, or windows) that gave no word, and their seconds; `lost` = such calls, or calls with
  under a quarter of the phone's words there, where the phone's lines put at least 5 words (spread evenly over
  each line's time). Unlike plain empty calls, silence does not count;
- words outside the phone's speech: word midpoints more than 1 s from every phone line (a hallucination proxy:
  the phone can also miss speech);
- real-time factor (wall seconds of front end, VAD and model per second of recording; decoding the mirror's AAC
  is left out), CPU seconds per second, model load time; peak memory of the configuration's process (VmHWM) and
  of the container while it ran (cgroup `memory.current`, sampled every 20 ms: it includes the parent process and
  page cache).

Privacy and the database exactly as compare_mirror.py and diagnose_mirror.py, whose functions this calls: `--db`
opened read-only, only the account's rows, its selected rows (still sealed) copied to `OUT/.work/` and deleted at
the end, one chunk decrypted at a time in memory, no network. `configs.json` and `configs.txt` hold numbers under
opaque indexes only (`check_numbers_only`); the log has counts and durations only.

Selection: `--match-summary` takes diagnose_mirror's diagnosis.json (or compare_mirror's summary.json or
summary.txt) and picks the same conversations, keeping their indexes.

    python -m bakeoff_configs run --db /data/recap.sqlite --key /run/compare/mirror.key \\
        --account ACCOUNT_ID --models /models --out /out --match-summary /prev/diagnosis.json --focus 18,19,20
"""
from __future__ import annotations

import argparse
import json
import multiprocessing
import os
import shutil
import sys
import threading
import time
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Callable

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parent))

import compare_mirror as cm  # noqa: E402
import diagnose_mirror as dm  # noqa: E402
from recap_worker import memory, pipeline, windows as win  # noqa: E402
from recap_worker.__main__ import lower_priority  # noqa: E402

SCHEMA = 'recap.bakeoff.configs/1'
SAMPLE_RATE = 16_000
CONFIGS = {
    'v3-vad-0.35': {'asr_model': 'parakeet-v3', 'gate': 'silero', 'threshold': 0.35},
    'v2-vad-0.35': {'asr_model': 'parakeet-v2', 'gate': 'silero', 'threshold': 0.35},
    'v2-windows': {'asr_model': 'parakeet-v2', 'gate': 'none', 'threshold': None},
    'v2-vad-0.2': {'asr_model': 'parakeet-v2', 'gate': 'silero', 'threshold': 0.2},
}
OUTSIDE_PAD_SECONDS = 1.0     # a word this close to a phone line is inside the phone's speech
LOST_SHARE = 0.25             # a call is lost when it gives under a quarter of the phone's words there ...
LOST_MIN_PHONE_WORDS = 5      # ... and the phone has at least this many
STRING_KEYS = {'schema', 'created', 'bucket', 'error', 'models', 'versions', 'status', 'order', 'mode',
               'asr_model', 'gate', 'group_order'}


# --------------------------------------------------------------------------------------------- the phone's side


class PhoneSide:
    """The phone's lines of one conversation: its text, its speech spans and its words over time."""

    def __init__(self, lines: list[cm.PhoneLine]) -> None:
        self.text = ' '.join(x.text for x in lines)
        self.words = len(cm.normalize_words(self.text))
        spoken = [(x.start, x.end, len(cm.normalize_words(x.text))) for x in lines if x.text.strip()]
        self.spans = dm.union([(s, e) for s, e, _ in spoken])
        self._lines = spoken
        padded = dm.union([(max(0.0, s - OUTSIDE_PAD_SECONDS), e + OUTSIDE_PAD_SECONDS) for s, e in self.spans])
        self._starts = np.array([s for s, _ in padded])
        self._ends = np.array([e for _, e in padded])

    def words_between(self, start: float, end: float) -> float:
        """The phone's words in [start, end), each line's words spread evenly over its time."""
        total = 0.0
        for s, e, n in self._lines:
            if e <= start or s >= end or n == 0:
                continue
            if e - s <= 0:
                total += n if start <= s < end else 0
            else:
                total += n * (min(e, end) - max(s, start)) / (e - s)
        return total

    def outside(self, t: float) -> bool:
        if not len(self._starts):
            return True
        i = int(np.searchsorted(self._starts, t, side='right')) - 1
        return i < 0 or t > self._ends[i]


# --------------------------------------------------------------------------------------------- the model, counted


class Counted:
    """The worker's speech model, with every `transcribe` call counted.

    `window_words` hands the model slices of the window's prepared audio, so a call's place in the window is the
    slice's offset in that array (numpy keeps the owning array as `.base`).
    """

    def __init__(self, speech: Any) -> None:
        self._s = speech
        self.stamps = getattr(speech, 'stamps', {})
        self.window_start = 0.0
        self.calls: list[tuple[float, float, int]] = []   # (start s, seconds, words)

    def speech_regions(self, samples: np.ndarray) -> list[tuple[float, float]]:
        return self._s.speech_regions(samples)

    def transcribe(self, samples: np.ndarray):
        tokens = self._s.transcribe(samples)
        offset = 0
        base = samples.base if isinstance(samples, np.ndarray) else None
        if isinstance(base, np.ndarray) and base.dtype == samples.dtype and samples.strides == (samples.itemsize,):
            offset = (samples.__array_interface__['data'][0] - base.__array_interface__['data'][0]) // samples.itemsize
            if not 0 <= offset <= base.size - len(samples):
                offset = 0
        words = len(pipeline.words_from_tokens(tokens, 0.0))
        self.calls.append((self.window_start + offset / SAMPLE_RATE, len(samples) / SAMPLE_RATE, words))
        return tokens

    def close(self) -> None:
        self._s.close()


def config_for(name: str) -> pipeline.Config:
    spec = CONFIGS[name]
    return pipeline.speech_config(spec['gate'], spec['threshold'], None, spec['asr_model'])


def measure_one(work, cipher, n: int, duration_ms: int, speech: Counted, cfg: pipeline.Config) -> dict:
    duration = duration_ms / 1000
    phone = PhoneSide(cm.phone_lines(work, cipher, n, duration))
    source = cm.MirrorAudioSource(work, cipher, n, duration_ms)
    stream = win.windows(source.blocks(), cfg.window_seconds, cfg.window_search_seconds)
    words: list = []
    fed = wall = cpu = decode = 0.0
    speech.calls = []
    while True:
        t = time.perf_counter()
        window = next(stream, None)
        decode += time.perf_counter() - t
        if window is None:
            break
        speech.window_start = window.start
        t, c = time.perf_counter(), time.process_time()
        got, seconds = pipeline.window_words(window.samples, window.start, speech, cfg)
        wall += time.perf_counter() - t
        cpu += time.process_time() - c
        words += got
        fed += seconds
        del window
    metrics = cm.word_metrics(phone.text, ''.join(w.text for w in words), duration)
    outside = sum(1 for w in words if w.text.strip() and phone.outside((w.start + w.end) / 2))
    empty = [(s, d) for s, d, k in speech.calls if k == 0]
    lost = [(s, d) for s, d, k in speech.calls
            if (p := phone.words_between(s, s + d)) >= LOST_MIN_PHONE_WORDS and k < LOST_SHARE * p]
    return {'audio_seconds': round(duration, 1), 'phone_words': phone.words,
            'phone_speech_seconds': round(sum(e - s for s, e in phone.spans), 1),
            'words': metrics['server_words'], 'edits': metrics['edits'],
            'words_per_phone_word': cm._share(metrics['server_words'], phone.words),
            'word_difference_rate': metrics['word_difference_rate'],
            'outside_phone_speech_words': outside,
            'fed_seconds': round(fed, 1), 'calls': len(speech.calls),
            'model_seconds': round(sum(d for _, d, _ in speech.calls), 1),
            'empty_calls': len(empty), 'empty_seconds': round(sum(d for _, d in empty), 1),
            'lost_calls': len(lost), 'lost_seconds': round(sum(d for _, d in lost), 1),
            'wall_seconds': round(wall, 2), 'cpu_seconds': round(cpu, 2), 'decode_seconds': round(decode, 2)}


def config_job(job: dict, queue) -> None:
    """One configuration, in its own process: load, every conversation, release. Puts one numbers-only dict."""
    lower_priority(job['nice'])
    cfg = config_for(job['name'])
    out: dict[str, Any] = {'rows': {}}
    cipher = cm.load_key(job['key'])
    work = cm.open_readonly(job['work'])
    speech = None
    try:
        t = time.perf_counter()
        loaders = pipeline.model_loaders(job['models'], threads=job['threads'], verify=job['verify'], cfg=cfg)
        speech = Counted(loaders.speech())
        out['load_seconds'] = round(time.perf_counter() - t, 1)
        out['models'] = {k: vars(v) for k, v in speech.stamps.items()}
        for n, duration_ms in job['conversations']:
            t = time.perf_counter()
            try:
                out['rows'][str(n)] = measure_one(work, cipher, n, duration_ms, speech, cfg)
            except Exception as error:  # noqa: BLE001 - one bad conversation must not stop the run; no text logged
                out['rows'][str(n)] = {'error': type(error).__name__}
            print(f'{job["name"]}: conversation {n}/{len(job["conversations"])}, {duration_ms / 60_000:.1f} min, '
                  f'{time.perf_counter() - t:.0f} s', file=sys.stderr, flush=True)
        out['status'] = 'ok'
    except Exception as error:  # noqa: BLE001
        out['status'] = 'failed'
        out['error'] = type(error).__name__
    finally:
        if speech is not None:
            speech.close()
        work.close()
        out['peak_rss_mb'] = round(memory.high_water_bytes() / memory.MB)
        queue.put(out)


class CgroupSampler:
    """The container's `memory.current` at its highest while a child runs, sampled every 20 ms."""

    PATH = Path('/sys/fs/cgroup/memory.current')

    def __init__(self) -> None:
        self.peak = 0
        self._stop = threading.Event()
        self._thread = threading.Thread(target=self._run, daemon=True)

    def _run(self) -> None:
        while not self._stop.is_set():
            try:
                self.peak = max(self.peak, int(self.PATH.read_text()))
            except (OSError, ValueError):
                return
            self._stop.wait(0.02)

    def __enter__(self) -> 'CgroupSampler':
        if os.environ.get('RECAP_WORKER_IN_CONTAINER') == '1':
            self._thread.start()
        return self

    def __exit__(self, *exc) -> None:
        self._stop.set()
        if self._thread.is_alive():
            self._thread.join()


def run_config(job: dict) -> dict:
    ctx = multiprocessing.get_context('spawn')
    queue = ctx.Queue()
    t = time.perf_counter()
    with CgroupSampler() as sampler:
        p = ctx.Process(target=config_job, args=(job, queue), name=job['name'])
        p.start()
        result = None
        while result is None:
            try:
                result = queue.get(timeout=5)
            except Exception:  # noqa: BLE001 - queue.Empty: check the child is still there
                if not p.is_alive():
                    break
        p.join()
    if result is None:   # killed (the OOM killer sends SIGKILL) before it could report
        result = {'status': 'killed', 'rows': {}, 'exit_code': p.exitcode}
    result['seconds'] = round(time.perf_counter() - t, 1)
    result['cgroup_peak_mb'] = round(sampler.peak / memory.MB) if sampler.peak else None
    return result


# --------------------------------------------------------------------------------------------- pooling


SUMMED = ('audio_seconds', 'phone_words', 'phone_speech_seconds', 'words', 'edits', 'outside_phone_speech_words',
          'fed_seconds', 'calls', 'model_seconds', 'empty_calls', 'empty_seconds', 'lost_calls', 'lost_seconds',
          'wall_seconds', 'cpu_seconds')


def pool(rows: list[dict]) -> dict | None:
    ok = [r for r in rows if 'error' not in r]
    if not ok:
        return None
    s = {k: sum(r[k] for r in ok) for k in SUMMED}
    mean = sum((r['phone_words'] + r['words']) / 2 for r in ok)
    audio = s['audio_seconds']
    return {'conversations': len(ok), 'failed': len(rows) - len(ok),
            **{k: round(v, 1) if isinstance(v, float) else v for k, v in s.items()},
            'words_per_phone_word': cm._share(s['words'], s['phone_words']),
            'word_difference_rate': cm._share(s['edits'], mean),
            'word_count_difference': s['words'] - s['phone_words'],
            'outside_share': cm._share(s['outside_phone_speech_words'], s['words']),
            'empty_seconds_share': cm._share(s['empty_seconds'], s['model_seconds']),
            'rtf': cm._r(s['wall_seconds'] / audio, 4) if audio else None,
            'cpu_per_second': cm._r(s['cpu_seconds'] / audio, 4) if audio else None}


def groups(rows: list[dict], focus: list[int]) -> dict[str, list[dict]]:
    out = {'all': rows}
    for b in cm.BUCKETS:
        out[b] = [r for r in rows if r['bucket'] == b]
    if focus:
        out['focus'] = [r for r in rows if r['index'] in focus]
        out['rest'] = [r for r in rows if r['index'] not in focus]
    return out


# --------------------------------------------------------------------------------------------- selection and output


def prior_rows(path: Path) -> list[dict]:
    """The rows of an earlier run: diagnose_mirror's diagnosis.json, or what `diagnose_mirror.prior_rows` reads."""
    text = Path(path).read_text(encoding='utf-8')
    if text.lstrip().startswith('{'):
        data = json.loads(text)
        if str(data.get('schema', '')).startswith('recap.diagnose.mirror/'):
            return [{'index': r['index'], 'bucket': r['bucket'], 'seconds': float(r['audio']['metadata_seconds']),
                     'tolerance': 0.051, 'phone_words': r['phone']['words'], 'phone_wpm': None}
                    for r in data['conversations'] if 'error' not in r]
    return dm.prior_rows(path)


def check_numbers_only(value: Any, path: tuple[str, ...] = ()) -> None:
    """Refuses any string outside the few fixed fields (`STRING_KEYS`) before configs.json is written."""
    if isinstance(value, dict):
        for k, v in value.items():
            if not (isinstance(k, str) and (k in CONFIGS or k in STRING_KEYS or k.replace('_', '').isalnum())):
                raise ValueError('an unexpected key: ' + '.'.join(path))
            check_numbers_only(v, path + (str(k),))
    elif isinstance(value, (list, tuple)):
        for v in value:
            check_numbers_only(v, path)
    elif isinstance(value, str) and not STRING_KEYS & set(path):
        raise ValueError('a string outside the fixed fields: ' + '.'.join(path))


def _p(v: float | None, width: int = 6) -> str:
    return f'{"-":>{width}}' if v is None else f'{100 * v:{width}.1f}'


def table(summary: dict) -> str:
    names = summary['order']
    out = ['Each configuration after the phone\'s front end. The phone\'s transcript is the reference, not ground truth.',
           'words% = words / the phone\'s; wdiff% = word edits / mean of both counts; diff = words - phone words;',
           'empty = model calls with no word (n, s); lost = calls with < 25 % of the phone\'s words where it has >= 5;',
           'out% = words more than 1 s from every phone line; rtf = front end + VAD + model wall s per s of recording;',
           'cpu = CPU s per s; rss/cg = peak MB of the process / of the container (cap 3072).', '']
    for g in summary['group_order']:
        out.append(f'[{g}]')
        out.append(f'{"config":<13}{"conv":>5}{"phone":>7}{"words":>7}{"words%":>8}{"wdiff%":>8}{"diff":>7}'
                   f'{"empty":>7}{"empty s":>9}{"lost":>6}{"lost s":>8}{"out%":>7}{"rtf":>7}{"cpu":>7}')
        for name in names:
            t = summary['configs'][name]['totals'].get(g)
            if t is None:
                out.append(f'{name:<13}  -')
                continue
            out.append(f'{name:<13}{t["conversations"]:5d}{t["phone_words"]:7d}{t["words"]:7d}'
                       f'{_p(t["words_per_phone_word"], 8)}{_p(t["word_difference_rate"], 8)}'
                       f'{t["word_count_difference"]:7d}{t["empty_calls"]:7d}{t["empty_seconds"]:9.0f}'
                       f'{t["lost_calls"]:6d}{t["lost_seconds"]:8.0f}{_p(t["outside_share"], 7)}'
                       f'{t["rtf"] or 0:7.3f}{t["cpu_per_second"] or 0:7.3f}')
        out.append('')
    out.append(f'{"config":<13}{"status":>9}{"load s":>8}{"run s":>8}{"rss MB":>8}{"cg MB":>8}')
    for name in names:
        c = summary['configs'][name]
        out.append(f'{name:<13}{c["status"]:>9}{c.get("load_seconds") or 0:8.1f}{c["seconds"]:8.0f}'
                   f'{c.get("peak_rss_mb") or 0:8d}{c.get("cgroup_peak_mb") or 0:8d}')
    out += ['', 'Per conversation: words% / wdiff% per configuration.',
            ' idx bucket       min  phone' + ''.join(f'{n:>16}' for n in names)]
    for r in summary['conversations']:
        cells = []
        for name in names:
            row = r['configs'].get(name)
            if row is None or 'error' in row:
                cells.append(f'{"failed" if row else "-":>16}')
            else:
                cells.append(f'{_p(row["words_per_phone_word"], 7)} /{_p(row["word_difference_rate"], 6)} ')
        out.append(f'{r["index"]:4d} {r["bucket"]:<10}{r["audio_seconds"] / 60:6.1f}{r["phone_words"]:7d}' + ''.join(cells))
    sel = summary['selection']
    out += ['', f'selection: {sel.get("mode")}, {sel.get("selected_total")} conversations; '
                f'matched {sel.get("matched", "-")}, phone words verified {sel.get("phone_words_verified", "-")}, '
                f'changed {sel.get("phone_words_differ", "-")}, unmatched {sel.get("unmatched", "-")}, '
                f'ambiguous {sel.get("ambiguous", "-")}']
    return '\n'.join(out) + '\n'


def run(args: argparse.Namespace, runner: Callable[[dict], dict] | None = None) -> dict:
    """`runner(job)` runs one configuration; tests pass one that calls `config_job` in-process with a stand-in."""
    if not cm.ACCOUNT_ID.fullmatch(args.account):
        raise SystemExit('--account must be an account id (36 characters, hex and dashes)')
    out = Path(args.out)
    if not out.is_dir():
        raise SystemExit(f'{out} is not a folder')
    names = [n for n in args.configs.split(',') if n]
    for n in names:
        if n not in CONFIGS:
            raise SystemExit(f'unknown configuration {n!r}: one of {", ".join(CONFIGS)}')
    focus = [int(x) for x in args.focus.split(',') if x]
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
        if prior is not None:
            chosen, indexes, report = dm.match_prior(conn, cipher, args.account, cands, prior)
        else:
            chosen, report = cm.select(cands, args.count)
            indexes = list(range(1, len(chosen) + 1))
            report = {'mode': 'recency'} | report
        minutes = sum(c.duration_ms for c in chosen) / 60_000
        print(f'selected {len(chosen)} conversations, {minutes:.0f} min of audio, {len(names)} configurations',
              file=sys.stderr, flush=True)
        cm.private_dir(work_dir)
        t0 = time.perf_counter()
        work = cm.extract(conn, cipher, args.account, chosen, work_dir / 'extract.sqlite')
        report['extract_seconds'] = round(time.perf_counter() - t0, 1)
    finally:
        conn.close()                       # --db is not read again
    print(f'extract done in {report["extract_seconds"]:.0f} s; the database given as --db is no longer read',
          file=sys.stderr, flush=True)
    configs: dict[str, dict] = {}
    try:
        convs = work.execute('SELECT n, duration_ms, bucket FROM conversation ORDER BY n').fetchall()
        work.close()
        todo = [(n, d) for n, d, _ in convs if d > 0]
        for name in names:
            job = {'name': name, 'work': str(work_dir / 'extract.sqlite'), 'key': str(args.key),
                   'models': str(args.models), 'threads': args.threads, 'nice': args.nice,
                   'verify': not args.no_verify, 'conversations': todo}
            configs[name] = (runner or run_config)(job)
            c = configs[name]
            print(f'{name}: {c["status"]} in {c["seconds"]:.0f} s', file=sys.stderr, flush=True)
    finally:
        shutil.rmtree(work_dir, ignore_errors=True)
    rows = []
    for n, duration_ms, bucket in convs:
        row: dict[str, Any] = {'index': indexes[n - 1], 'bucket': bucket, 'audio_seconds': round(duration_ms / 1000, 1),
                               'phone_words': None, 'configs': {}}
        if duration_ms <= 0:
            row['error'] = 'audio_changed_during_run'
        for name in names:
            m = configs[name]['rows'].get(str(n))
            if m is not None:
                row['configs'][name] = m
                if 'error' not in m:
                    row['phone_words'] = m['phone_words']
        rows.append(row)
    rows.sort(key=lambda r: r['index'])
    row_groups = list(groups([r for r in rows if 'error' not in r], focus))
    for name in names:
        per = [{'index': r['index'], 'bucket': r['bucket'], **r['configs'][name]}
               for r in rows if 'error' not in r and name in r['configs']]
        configs[name]['totals'] = {g: pool(members) for g, members in groups(per, focus).items()}
        configs[name].pop('rows', None)
        configs[name]['settings'] = {'asr_model': CONFIGS[name]['asr_model'], 'gate': CONFIGS[name]['gate'],
                                     'vad_threshold': CONFIGS[name]['threshold']}
    for r in rows:
        if r['phone_words'] is None:
            r['phone_words'] = 0
    cfg = pipeline.Config()
    summary = {'schema': SCHEMA, 'created': datetime.now(timezone.utc).strftime('%Y-%m-%d'),
               'selection': report, 'order': names, 'group_order': row_groups, 'focus': focus,
               'versions': pipeline.versions(),
               'settings': {'threads': args.threads, 'speech_pad_seconds': cfg.speech_pad_seconds,
                            'speech_merge_gap_seconds': cfg.speech_merge_gap_seconds,
                            'piece_seconds': cfg.piece_seconds, 'vad_min_silence_seconds': cfg.vad_min_silence_seconds,
                            'outside_pad_seconds': OUTSIDE_PAD_SECONDS, 'lost_share': LOST_SHARE,
                            'lost_min_phone_words': LOST_MIN_PHONE_WORDS},
               'configs': configs, 'conversations': rows}
    check_numbers_only(summary)
    cm.write_atomic(out / 'configs.json', json.dumps(summary, indent=1, allow_nan=False) + '\n')
    text = table(summary)
    cm.write_atomic(out / 'configs.txt', text)
    sys.stdout.write(text)
    return summary


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(prog='bakeoff_configs', description=__doc__.split('\n\n')[0])
    sub = parser.add_subparsers(dest='command', required=True)
    r = sub.add_parser('run', help='the worker\'s speech configurations on one account\'s mirror (numbers only)')
    r.add_argument('--db', required=True, type=Path)
    r.add_argument('--key', required=True, type=Path)
    r.add_argument('--account', required=True, help='the account to use; there is no default')
    r.add_argument('--models', type=Path, default=Path(os.environ.get('RECAP_WORKER_MODELS', '/models')),
                   help='fetch_models.py\'s folder (v3, v2 and Silero)')
    r.add_argument('--out', required=True, type=Path)
    r.add_argument('--configs', default=','.join(CONFIGS), help=f'of {", ".join(CONFIGS)}; in run order')
    r.add_argument('--focus', default='', help='indexes pooled on their own as well (e.g. 18,19,20)')
    r.add_argument('--count', type=int, default=cm.DEFAULT_COUNT)
    r.add_argument('--min-minutes', type=float, default=1.0)
    r.add_argument('--max-minutes', type=float, default=90.0)
    r.add_argument('--match-summary', type=Path, default=None,
                   help='diagnosis.json, or compare_mirror\'s summary.json or summary.txt: the same conversations')
    r.add_argument('--threads', type=int, default=int(os.environ.get('RECAP_WORKER_THREADS', '2')))
    r.add_argument('--nice', type=int, default=19)
    r.add_argument('--no-verify', action='store_true', help='skip re-hashing the model files on load')
    args = parser.parse_args(argv)
    if args.count < 1:
        raise SystemExit('--count must be at least 1')
    run(args)
    return 0


if __name__ == '__main__':
    sys.exit(main())
