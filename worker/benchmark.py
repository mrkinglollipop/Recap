#!/usr/bin/env python3
"""Stage 0.1: speed and peak memory per stage over a folder of audio, plus the fingerprint check.

    python benchmark.py --models /models --audio DIR [--fingerprints DIR] [--threads 2] [--json out.json]

For every audio file in DIR (`.opuslog`, `.m4a`, `.flac`, `.wav`, ...): seconds, real-time factor
(processing time / audio time; below 1 is faster than real time) and peak resident memory per stage.
When `<file>.truth.json` (from make_sample_audio.py) sits next to it, also the word error rate and the
number of speakers found against the true number.

The stage-0 target (cloud-processing brief, 3b): text and voice labels at least 3x faster than real
time together, and peak memory under 2.5 GB, with the worker held to 2 cores at low priority.

Fingerprint check (--fingerprints DIR of `<speaker>-a.*` and `<speaker>-b.*` clips): each speaker's
`a` clip is its profile. Each `b` clip must be named after its own speaker by the phone's rule (score at
least 0.6, and 0.05 ahead of the next profile), and every different-speaker score must be below 0.6.
"""
from __future__ import annotations

import argparse
import json
import re
import sys
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parent))
from recap_worker import models, pipeline, speakers as voice  # noqa: E402
from recap_worker.__main__ import lower_priority  # noqa: E402
from recap_worker.audio import AudioSource  # noqa: E402
from recap_worker.memory import MemoryMonitor  # noqa: E402

# TODO(PR 415): once its server-side opuslog reader lands, make AudioSource use that implementation
# and remove recap_worker.opuslog plus the decoder half of recap_worker.opus (retain Encoder for tests).

AUDIO = {'.opuslog', '.m4a', '.mp4', '.aac', '.flac', '.wav', '.mp3', '.ogg', '.opus'}
STAGES = ('load_speech', 'frontend', 'vad', 'transcribe', 'release', 'load_voice', 'decode', 'diarize', 'fingerprint', 'link')
TARGET_SPEED = 3.0
TARGET_PEAK_MB = 2500.0


def normalise(text: str) -> list[str]:
    return re.sub(r"[^a-z0-9' ]+", ' ', text.lower()).split()


def wer(ref: list[str], hyp: list[str]) -> float:
    if not ref:
        return 0.0 if not hyp else 1.0
    prev = list(range(len(hyp) + 1))
    for i, r in enumerate(ref, 1):
        cur = [i] + [0] * len(hyp)
        for j, h in enumerate(hyp, 1):
            cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (r != h))
        prev = cur
    return prev[-1] / len(ref)


def run_file(path: Path, loaders: pipeline.Loaders, cfg: pipeline.Config) -> dict:
    with MemoryMonitor() as mon:
        result = pipeline.process(path, loaders, cfg, monitor=mon)
    dur = result.audio.duration_seconds
    row = {'file': path.name, 'format': result.audio.format, 'audio_s': round(dur, 1),
           'total_s': result.timing['total'], 'speed_x': round(dur / result.timing['total'], 2),
           'rtf': round(result.timing['total'] / dur, 3), 'speakers': len(result.speakers),
           'peak_rss_mb': result.memory['peak_rss'], 'stages': {}}
    for stage in STAGES:
        sec = result.timing.get(stage, 0.0)
        row['stages'][stage] = {'s': sec, 'rtf': round(sec / dur, 4),
                                'peak_rss_mb': result.memory.get(f'peak_rss.{stage}')}
    if 'cgroup_peak' in result.memory:
        row['cgroup_peak_mb'] = result.memory['cgroup_peak']
    truth_path = path.with_name(path.name + '.truth.json')
    if truth_path.is_file():
        truth = json.loads(truth_path.read_text())
        ref = normalise(' '.join(t['text'] for t in truth['turns']))
        hyp = normalise(' '.join(s.text for s in result.segments))
        row['wer'] = round(wer(ref, hyp), 4)
        row['true_speakers'] = len(truth['speakers'])
        row['speaker_purity'] = round(purity(truth['turns'], result), 3)
    return row


def purity(truth_turns: list[dict], result) -> float:
    """Share of predicted speech assigned to its predicted speaker's dominant true speaker."""
    overlap: dict[tuple[str, str], float] = {}
    for t in truth_turns:
        for r in result.turns:
            o = min(t['end'], r.end) - max(t['start'], r.start)
            if o > 0:
                overlap[(t['speaker'], r.speaker)] = overlap.get((t['speaker'], r.speaker), 0.0) + o
    total = sum(overlap.values())
    best: dict[str, float] = {}
    for (_, predicted), sec in overlap.items():
        best[predicted] = max(best.get(predicted, 0.0), sec)
    return sum(best.values()) / total if total else 0.0


def fingerprint_check(folder: Path, model: models.VoiceModel, cfg: pipeline.Config) -> dict:
    clips: dict[str, dict[str, np.ndarray]] = {}
    for p in sorted(folder.iterdir()):
        m = re.match(r'(.+)-([ab])$', p.stem)
        if not m or p.suffix.lower() not in AUDIO:
            continue
        samples = np.concatenate(list(AudioSource(p).blocks()))
        fp = pipeline.fingerprint(samples, [(0.0, len(samples) / 16_000)], model, cfg)
        clips.setdefault(m.group(1), {})[m.group(2)] = fp
    speakers = sorted(s for s, c in clips.items() if 'a' in c and 'b' in c)
    profiles = {s: clips[s]['a'] for s in speakers}
    rows, ok = [], True
    max_different = -1.0
    for s in speakers:
        name, scores = voice.best_match(clips[s]['b'], profiles)
        same = dict(scores)[s]
        others = [(n, v) for n, v in scores if n != s]
        top_other = max(others, key=lambda x: x[1]) if others else (None, -1.0)
        max_different = max(max_different, top_other[1])
        passed = name == s and top_other[1] < voice.MATCH_THRESHOLD
        ok &= passed
        rows.append({'speaker': s, 'same': round(same, 3), 'best_other': top_other[0],
                     'best_other_score': round(top_other[1], 3), 'named': name, 'pass': passed})
    for a in speakers:  # every a-vs-a and b-vs-b pair across speakers too
        for b in speakers:
            if a < b:
                for x in ('a', 'b'):
                    score = voice.cosine(clips[a][x], clips[b][x])
                    max_different = max(max_different, score)
                    ok &= score < voice.MATCH_THRESHOLD
    return {'speakers': len(speakers), 'pass': bool(ok and speakers), 'max_different_score': round(max_different, 3),
            'min_same_score': round(min(r['same'] for r in rows), 3) if rows else None, 'rows': rows}


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument('--models', type=Path, required=True)
    ap.add_argument('--audio', type=Path)
    ap.add_argument('--fingerprints', type=Path)
    ap.add_argument('--threads', type=int, default=2)
    ap.add_argument('--nice', type=int, default=19)
    ap.add_argument('--json', type=Path)
    ap.add_argument('--grouping', choices=models.GROUPINGS, default='phone')
    ap.add_argument('--speech-gate', choices=models.SPEECH_GATES)
    ap.add_argument('--vad-threshold', type=float)
    ap.add_argument('--vad-min-silence', type=float)
    ap.add_argument('--asr-model', choices=tuple(models.ASR_MODELS))
    args = ap.parse_args()
    lower_priority(args.nice)
    cfg = pipeline.speech_config(args.speech_gate, args.vad_threshold, args.vad_min_silence, args.asr_model)
    report: dict = {'threads': args.threads, 'nice': args.nice, 'grouping': args.grouping,
                    'asr_model': cfg.asr_model, 'speech_gate': cfg.speech_gate, 'vad_threshold': cfg.vad_threshold,
                    'files': []}
    loaders = pipeline.model_loaders(args.models, threads=args.threads, grouping=args.grouping, cfg=cfg)
    if args.audio:
        files = sorted(p for p in args.audio.iterdir() if p.suffix.lower() in AUDIO)
        for p in files:
            row = run_file(p, loaders, cfg)
            report['files'].append(row)
            print(f"\n{row['file']} ({row['format']}, {row['audio_s']} s): total {row['total_s']} s, "
                  f"{row['speed_x']}x real time (RTF {row['rtf']}), peak RSS {row['peak_rss_mb']} MB, "
                  f"speakers {row['speakers']}" + (f" of {row['true_speakers']}, purity {row['speaker_purity']}, "
                                                    f"WER {row['wer']:.1%}" if 'wer' in row else ''))
            for stage, v in row['stages'].items():
                print(f"  {stage:<12} {v['s']:>8.2f} s  RTF {v['rtf']:.4f}  peak RSS {v['peak_rss_mb']} MB")
            target = row['speed_x'] >= TARGET_SPEED and row['peak_rss_mb'] < TARGET_PEAK_MB
            row['stage0_target'] = target
            print(f"  stage-0 target (>= {TARGET_SPEED}x and < {TARGET_PEAK_MB:.0f} MB): {'PASS' if target else 'FAIL'}")
    if args.fingerprints:
        model = models.VoiceModel.load(args.models, threads=args.threads)
        try:
            fc = fingerprint_check(args.fingerprints, model, cfg)
        finally:
            model.close()
        report['fingerprint_check'] = fc
        print(f"\nfingerprint check over {fc['speakers']} speakers: {'PASS' if fc['pass'] else 'FAIL'} "
              f"(lowest same-speaker {fc['min_same_score']}, highest different-speaker {fc['max_different_score']}; "
              f"rule >= {voice.MATCH_THRESHOLD}, margin {voice.MATCH_MARGIN})")
        for r in fc['rows']:
            print(f"  {r['speaker']:<8} same {r['same']:.3f}  next {r['best_other']} {r['best_other_score']:.3f}  "
                  f"named {r['named']}  {'ok' if r['pass'] else 'FAIL'}")
    if args.json:
        args.json.write_text(json.dumps(report, indent=1))
    return 0


if __name__ == '__main__':
    sys.exit(main())
