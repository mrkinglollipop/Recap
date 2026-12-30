#!/usr/bin/env python3
"""Builds benchmark audio from public LibriSpeech utterances (CC BY 4.0), in the phone's formats.

    python make_sample_audio.py LIBRISPEECH_DIR OUT_DIR [--minutes 10] [--speakers 4]

LIBRISPEECH_DIR holds `<speaker>-<chapter>-<utt>.flac` files and their `*.trans.txt` (any LibriSpeech
subset, flattened or not). OUT_DIR gets:
- `conversation.opuslog`: speakers taking turns with short pauses and a few long silences, encoded with
  libopus at 16 kHz into the phone's capture format (RCAPOPUS v1, 20 ms frames, one live stream);
- `conversation.m4a`: the same audio as the mirror uploads it (AAC-LC, 16 kHz mono, 48 kbit/s);
- `conversation.truth.json`: who spoke when, and the reference text;
- `fingerprints/<speaker>-a.flac`, `-b.flac`: two clips of about 15 s per speaker, from different
  chapters where the subset has them, none used in the conversation.
Never use anyone's private recordings here.
"""
from __future__ import annotations

import argparse
import json
import random
import sys
from collections import defaultdict
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parent))
from recap_worker import opus, opuslog  # noqa: E402

SR = 16_000


def read(path: Path) -> np.ndarray:
    import av
    with av.open(str(path)) as c:
        rs = av.AudioResampler(format='flt', layout='mono', rate=SR)
        parts = [f.to_ndarray().reshape(-1) for fr in c.decode(audio=0) for f in rs.resample(fr)]
        parts += [f.to_ndarray().reshape(-1) for f in rs.resample(None)]
    return np.concatenate(parts).astype(np.float32)


def transcripts(root: Path) -> dict[str, str]:
    out = {}
    for t in root.rglob('*.trans.txt'):
        for line in t.read_text().splitlines():
            key, _, text = line.partition(' ')
            out[key] = text
    return out


def write_opuslog(samples: np.ndarray, path: Path, start_ms: int = 1_790_000_000_000) -> None:
    enc = opus.Encoder(bitrate=32_000)
    pcm = np.clip(np.round(samples * 32767), -32768, 32767).astype(np.int16)
    pcm = np.concatenate([pcm, np.zeros((-len(pcm)) % opus.FRAME_SAMPLES, dtype=np.int16)])

    def frames():
        for i in range(len(pcm) // opus.FRAME_SAMPLES):
            packet = enc.encode(pcm[i * opus.FRAME_SAMPLES:(i + 1) * opus.FRAME_SAMPLES])
            yield opuslog.Frame(start_ms + i * 20, i & 0xFFFF, i & 0xFFFF, start_ms, opuslog.SOURCE_LIVE, packet)

    with open(path, 'wb') as f:
        opuslog.write(f, start_ms, frames())


def write_m4a(samples: np.ndarray, path: Path) -> None:
    import av
    with av.open(str(path), 'w', format='mp4') as c:
        s = c.add_stream('aac', rate=SR, layout='mono')
        s.bit_rate = 48_000
        step = 1024 * 16
        for i in range(0, len(samples), step):
            fr = av.AudioFrame.from_ndarray(samples[i:i + step].reshape(1, -1), format='flt', layout='mono')
            fr.sample_rate = SR
            for p in s.encode(fr):
                c.mux(p)
        for p in s.encode(None):
            c.mux(p)


def write_flac(samples: np.ndarray, path: Path) -> None:
    import av
    with av.open(str(path), 'w', format='flac') as c:
        s = c.add_stream('flac', rate=SR, layout='mono')
        pcm = np.clip(np.round(samples * 32767), -32768, 32767).astype(np.int16).reshape(1, -1)
        fr = av.AudioFrame.from_ndarray(pcm, format='s16', layout='mono')
        fr.sample_rate = SR
        for p in list(s.encode(fr)) + list(s.encode(None)):
            c.mux(p)


def clip_of(files: list[Path], seconds: float) -> np.ndarray:
    parts, used = [], 0.0
    for p in files:
        if used >= seconds:
            break
        x = read(p)
        parts.append(x)
        used += len(x) / SR
    return np.concatenate(parts)


def append_utterance(parts: list[np.ndarray], truth: list[dict], speaker: str, utterance: str,
                     samples: np.ndarray, pos: int, target: int) -> tuple[int, bool]:
    """Append a complete utterance, or pad to the cutoff without adding its reference text."""
    if pos + len(samples) > target:
        parts.append(np.zeros(target - pos, dtype=np.float32))
        return target, False
    truth.append({'speaker': speaker, 'start': round(pos / SR, 3),
                  'end': round((pos + len(samples)) / SR, 3), 'text': utterance})
    parts.append(samples)
    return pos + len(samples), True


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument('libri', type=Path)
    ap.add_argument('out', type=Path)
    ap.add_argument('--minutes', type=float, default=10.0)
    ap.add_argument('--speakers', type=int, default=4)
    ap.add_argument('--seed', type=int, default=7)
    args = ap.parse_args()
    rng = random.Random(args.seed)
    text = transcripts(args.libri)
    by_spk: dict[str, dict[str, list[Path]]] = defaultdict(lambda: defaultdict(list))
    for p in sorted(args.libri.rglob('*.flac')):
        spk, chap, _ = p.stem.split('-')
        by_spk[spk][chap].append(p)
    args.out.mkdir(parents=True, exist_ok=True)
    fp_dir = args.out / 'fingerprints'
    fp_dir.mkdir(exist_ok=True)

    # Every speaker gets fingerprint clips; the conversation uses the first --speakers of them.
    pools = {}
    for spk in sorted(by_spk):
        chapters = sorted(by_spk[spk], key=lambda c: (-len(by_spk[spk][c]), c))
        b_files = by_spk[spk][chapters[-1]][-6:] if len(chapters) > 1 else by_spk[spk][chapters[0]][-6:]
        a_files = [p for p in by_spk[spk][chapters[0]] if p not in b_files][:6]
        write_flac(clip_of(a_files, 15), fp_dir / f'{spk}-a.flac')
        write_flac(clip_of(b_files, 15), fp_dir / f'{spk}-b.flac')
        pools[spk] = [p for c in chapters for p in by_spk[spk][c] if p not in a_files and p not in b_files]
    speakers = sorted(pools, key=lambda s: (-len(pools[s]), s))[:args.speakers]

    target = int(args.minutes * 60 * SR)
    parts, truth, pos = [], [], 0
    used = {s: 0 for s in speakers}
    current = None
    while pos < target:
        choices = [s for s in speakers if s != current and used[s] < len(pools[s])]
        if not choices:
            break
        current = rng.choice(choices)
        for _ in range(rng.choice((1, 1, 2, 3))):  # a turn is one to three utterances
            if used[current] >= len(pools[current]) or pos >= target:
                break
            p = pools[current][used[current]]
            x = read(p)
            pos, appended = append_utterance(parts, truth, current, text.get(p.stem, ''), x, pos, target)
            if not appended:
                break
            used[current] += 1
            pause = rng.uniform(0.2, 0.6)
            parts.append(np.zeros(int(pause * SR), dtype=np.float32))
            pos += int(pause * SR)
        if rng.random() < 0.08:  # now and then a long silence, as in a pendant day
            gap = int(rng.uniform(5, 20) * SR)
            parts.append(np.zeros(gap, dtype=np.float32))
            pos += gap
        else:
            pause = int(rng.uniform(0.3, 1.0) * SR)
            parts.append(np.zeros(pause, dtype=np.float32))
            pos += pause
    audio = np.concatenate(parts)[:target]
    write_opuslog(audio, args.out / 'conversation.opuslog')
    write_m4a(audio, args.out / 'conversation.m4a')
    for name in ('conversation.opuslog', 'conversation.m4a'):
        (args.out / name.replace('.opuslog', '.opuslog.truth.json').replace('.m4a', '.m4a.truth.json')).write_text(
            json.dumps({'speakers': speakers, 'duration': len(audio) / SR, 'turns': truth}, indent=1))
    print(f'{len(audio) / SR:.0f}s, speakers {speakers}, {len(truth)} utterances -> {args.out}', file=sys.stderr)
    return 0


if __name__ == '__main__':
    sys.exit(main())
