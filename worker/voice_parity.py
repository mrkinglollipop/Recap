#!/usr/bin/env python3
"""Proves the server's voice fingerprints equal the phone's, and measures how well each tells voices apart.

    python voice_parity.py --models /srv/recap-models --librispeech DIR [--ref-dir DIR] [--json out.json]

Host tool, not part of the worker image: it needs torch and torchaudio (CPU) besides the worker's
packages, and the network once to fetch the references below (all public, no login, SHA-256 pinned).

Four ways of fingerprinting the same clips:
- `reference`: the PyTorch model the phone's Core ML files were converted from. torchaudio's Kaldi fbank
  configured as pyannote/wespeaker-voxceleb-resnet34-LM's config.yaml says (80 mels, 25/10 ms, Hamming,
  dither 0), mean over frames removed, WeSpeaker ResNet34 with that checkpoint, then the output
  L2-normalised as FluidAudio's Embedding.mlmodelc does, with FluidAudio's span procedure (equal pieces
  of at most 10 s, each tiled to 10 s, mean of the pieces' unit vectors).
- `coreml`: the phone's own two Core ML files (FluidInference/speaker-diarization-coreml at the revision
  FluidAudio 0.18.3 pins) evaluated on CPU from their MIL graphs and weights: FBank's exact constants and
  steps, SilenceAwareFbank, and Embedding's fp16 weights. Not Apple's runtime (that needs a Mac), but the
  same numbers in the same order; `--fp16` also rounds every activation to fp16 as the Neural Engine does.
- `server`: `recap_worker.voiceprint.PhoneEmbedder`, the worker's new path.
- `server_before`: the worker's earlier path, sherpa-onnx's extractor on the whole clip.

Parity: cosine of `server` against `reference` and `coreml` per clip (required >= 0.99).
Quality: every pair of LibriSpeech utterances, same speaker or not: equal error rate, and the share of
pairs on the right side of the phone's 0.6 naming threshold.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import re
import sys
import time
import urllib.request
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parent))
from recap_worker import voiceprint as vp  # noqa: E402
from recap_worker.audio import AudioSource  # noqa: E402

FA = 'https://huggingface.co/FluidInference/speaker-diarization-coreml/resolve/df2625ac79a7ac6b65ad868fee6d80f320da4232'
LM = 'https://huggingface.co/pyannote/wespeaker-voxceleb-resnet34-LM/resolve/837717ddb9ff5507820346191109dc79c958d614'
REFERENCES = {
    'FBank.mlmodelc/model.mil': (FA, '27aaeb21569e81bdbe2eef87789f50a37cfea800039bd134448a9417de2f30ed'),
    'FBank.mlmodelc/weights/weight.bin': (FA, '9e83fdd3ea78064b078069e4d9141603c61c47a27fd19e7e3142ff7476f8db36'),
    'Embedding.mlmodelc/model.mil': (FA, '22fa958aef72a561c21f874a07cbdcd30fdf40ee961c0bc2fb67c119273b46d3'),
    'Embedding.mlmodelc/weights/weight.bin': (FA, '99356b2985b8d43880a657024d941d450b38820451ccff903f76ed4e52d1868b'),
    'pytorch_model.bin': (LM, '366edf44f4c80889a3eb7a9d7bdf02c4aede3127f7dd15e274dcdb826b143c56'),
}


def sha256(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def fetch(ref_dir: Path) -> None:
    for name, (base, digest) in REFERENCES.items():
        path = ref_dir / name
        if not path.is_file():
            path.parent.mkdir(parents=True, exist_ok=True)
            print(f'downloading {base}/{name}', file=sys.stderr)
            with urllib.request.urlopen(f'{base}/{name}', timeout=120) as r:
                path.write_bytes(r.read())
        if digest and sha256(path) != digest:
            raise SystemExit(f'{path}: SHA-256 {sha256(path)} is not the pinned {digest}')


# --- Core ML files: constants out of model.mil + weight.bin -------------------------------------------

_CONST = re.compile(r'tensor<(fp16|fp32), \[([0-9, ]*)\]> (\w+) = const\(\)\[name = tensor<string, \[\]>\("[^"]*"\), '
                    r'val = tensor<[^>]*>\(BLOBFILE\(path = tensor<string, \[\]>\("[^"]*"\), '
                    r'offset = tensor<uint64, \[\]>\((\d+)\)\)\)\]')


def mil_consts(folder: Path) -> dict[str, np.ndarray]:
    import struct
    mil = (folder / 'model.mil').read_text()
    blob = (folder / 'weights' / 'weight.bin').read_bytes()
    out = {}
    for dt, shape, name, off in _CONST.findall(mil):
        sentinel, _, size, data = struct.unpack_from('<IIQQ', blob, int(off))
        if sentinel != 0xDEADBEEF:
            raise ValueError(f'{folder}: bad blob header for {name}')
        dtype = np.float16 if dt == 'fp16' else np.float32
        out[name] = np.frombuffer(blob, dtype, count=size // np.dtype(dtype).itemsize, offset=data).reshape(
            [int(s) for s in shape.split(',')] if shape.strip() else [])
    return out


# --- PyTorch: WeSpeaker ResNet34 as pyannote wraps it -------------------------------------------------

def torch_resnet(state: dict, folded: list[tuple[np.ndarray, np.ndarray]] | None = None, half: bool = False):
    """The network. With `folded`, BatchNorm is already in the convs (Core ML's layout)."""
    import torch
    import torch.nn.functional as F

    def tensor(a):
        return torch.from_numpy(np.ascontiguousarray(a, dtype=np.float32))

    layers = [(32, 3, 1), (64, 4, 2), (128, 6, 2), (256, 3, 2)]
    if folded is None:
        def conv_bn(x, conv, bn, stride, pad):
            x = F.conv2d(x, state[conv + '.weight'], stride=stride, padding=pad)
            return F.batch_norm(x, state[bn + '.running_mean'], state[bn + '.running_var'], state[bn + '.weight'],
                                state[bn + '.bias'], training=False, eps=1e-5)
    else:
        params = dict(zip(conv_names(state), folded))

        def conv_bn(x, conv, bn, stride, pad):
            w, b = params[conv]
            x = F.conv2d(x, tensor(w).to(x.dtype), tensor(b).to(x.dtype), stride=stride, padding=pad)
            return x

    def forward(feats):  # (B, T, 80) -> (B, 256), not normalised
        x = feats.permute(0, 2, 1).unsqueeze(1)
        if half:
            x = x.half()
        x = F.relu(conv_bn(x, 'resnet.conv1', 'resnet.bn1', 1, 1))
        for li, (planes, blocks, stride) in enumerate(layers, 1):
            for bi in range(blocks):
                p = f'resnet.layer{li}.{bi}'
                s = stride if bi == 0 else 1
                out = F.relu(conv_bn(x, p + '.conv1', p + '.bn1', s, 1))
                out = conv_bn(out, p + '.conv2', p + '.bn2', 1, 1)
                if bi == 0 and (s != 1 or x.shape[1] != planes):
                    x = conv_bn(x, p + '.shortcut.0', p + '.shortcut.1', s, 0)
                x = F.relu(out + x)
        seq = x.reshape(x.shape[0], -1, x.shape[-1])
        mean = seq.mean(-1)
        std = torch.sqrt(((seq - mean[..., None]) ** 2).sum(-1) / (seq.shape[-1] - 1))
        stats = torch.cat([mean, std], -1)
        if folded is None:
            return F.linear(stats.float(), state['resnet.seg_1.weight'], state['resnet.seg_1.bias'])
        w, b = params['resnet.seg_1']
        return F.linear(stats, tensor(w[:, :, 0, 0]).to(stats.dtype), tensor(b).to(stats.dtype)).float()

    return forward


def load_lm(path: Path) -> dict:
    import pickle
    import types

    import torch

    class Stub:
        def __init__(self, *a, **k): pass
        def __setstate__(self, s): pass

    class Unpickler(pickle.Unpickler):
        def find_class(self, mod, name):  # pyannote's hyper-parameter objects; only the tensors matter
            try:
                return super().find_class(mod, name)
            except (ModuleNotFoundError, AttributeError):
                return Stub

    module = types.ModuleType('stub_pickle')
    module.Unpickler, module.load = Unpickler, pickle.load
    sd = torch.load(path, map_location='cpu', weights_only=False, pickle_module=module)
    return {k: v.float() for k, v in sd.get('state_dict', sd).items() if v.dtype.is_floating_point}


def conv_names(sd: dict) -> list[str]:
    """The checkpoint's convs (then seg_1) in network order, as fold_lm returns them."""
    out = ['resnet.conv1']
    for li, blocks in zip(range(1, 5), (3, 4, 6, 3)):
        for bi in range(blocks):
            p = f'resnet.layer{li}.{bi}'
            out += [p + '.conv1', p + '.conv2'] + ([p + '.shortcut.0'] if p + '.shortcut.0.weight' in sd else [])
    return out + ['resnet.seg_1']


def fold_lm(sd: dict) -> list[tuple[np.ndarray, np.ndarray]]:
    def fold(conv, bn):
        w = sd[conv + '.weight'].double().numpy()
        g, b = sd[bn + '.weight'].double().numpy(), sd[bn + '.bias'].double().numpy()
        m, v = sd[bn + '.running_mean'].double().numpy(), sd[bn + '.running_var'].double().numpy()
        s = g / np.sqrt(v + 1e-5)
        return (w * s[:, None, None, None]).astype(np.float32), (b - m * s).astype(np.float32)
    out = [fold('resnet.conv1', 'resnet.bn1')]
    for li, blocks in zip(range(1, 5), (3, 4, 6, 3)):
        for bi in range(blocks):
            p = f'resnet.layer{li}.{bi}'
            out += [fold(p + '.conv1', p + '.bn1'), fold(p + '.conv2', p + '.bn2')]
            if p + '.shortcut.0.weight' in sd:
                out.append(fold(p + '.shortcut.0', p + '.shortcut.1'))
    out.append((sd['resnet.seg_1.weight'].numpy()[:, :, None, None], sd['resnet.seg_1.bias'].numpy()))
    return out


def coreml_folded(consts: dict, lm_folded: list) -> tuple[list, float]:
    """Core ML's (weight, bias) pairs in the network's order, matched to the LM checkpoint tensor by tensor."""
    names = [k for k in consts if k != 'const_0_to_fp16']
    pairs = [(names[i], names[i + 1]) for i in range(0, len(names), 2)]
    slots: list = [None] * len(lm_folded)
    worst = 0.0
    for wn, bn in pairs:
        w = consts[wn].astype(np.float32)
        best = min(((float(np.abs(w - lw).max() / np.abs(lw).max()), j) for j, (lw, _) in enumerate(lm_folded)
                    if lw.shape == w.shape and slots[j] is None), default=(np.inf, -1))
        if best[0] > 1e-2:
            raise SystemExit(f'Core ML tensor {wn} {w.shape} matches no LM tensor (closest {best[0]:.3g})')
        b = consts[bn].astype(np.float32)
        lb = lm_folded[best[1]][1]
        worst = max(worst, best[0], float(np.abs(b - lb).max() / max(np.abs(lb).max(), 1e-12)))
        slots[best[1]] = (w, b)
    if any(s is None for s in slots):
        raise SystemExit('some LM tensors have no Core ML counterpart')
    return slots, worst


def coreml_fbank(c: dict, window: np.ndarray) -> np.ndarray:
    """FBank.mlmodelc step by step with its own constants (model.mil), then SilenceAwareFbank."""
    x = window.astype(np.float32) * np.float32(1 << 15)
    k = c['_fbank_frame_kernel'][:, 0, :]
    idx = np.arange(vp.FRAMES)[:, None] * vp.FRAME_SHIFT + np.arange(vp.FRAME_LENGTH)[None, :]
    frames = x[idx] @ k.T
    frames = frames - frames.mean(1, keepdims=True)
    prev = np.concatenate([frames[:, :1], frames[:, :-1]], 1)
    frames = (frames - np.float32(0.97) * prev) * c['_fbank_window'][0]
    frames = np.pad(frames, ((0, 0), (0, 112)))
    real = frames @ c['_fbank_dft_real_weight'][:, 0, :].T
    imag = frames @ c['_fbank_dft_imag_weight'][:, 0, :].T
    power = real ** 2 + imag ** 2
    mel = power @ c['_fbank_mel_weight'][:, :, 0].T
    eps = np.float32(1e-6)
    mel = np.log(np.clip(mel + eps, eps, None))
    silent = vp.silent_frames(window)
    if silent.any() and (~silent).any():
        return (mel - mel[~silent].mean(0, keepdims=True)).astype(np.float32)
    return (mel - mel.mean(0, keepdims=True)).astype(np.float32)


def span_embed(samples: np.ndarray, window_embed) -> np.ndarray:
    windows = [vp.tiled(samples[s:e]) for s, e in vp.span_pieces(len(samples))]
    vecs = np.stack([window_embed(w) for w in windows])
    vecs = vecs / np.linalg.norm(vecs, axis=1, keepdims=True)
    return vecs.mean(0)


def unit(v):
    return v / np.linalg.norm(v)


def cos(a, b):
    return float(np.dot(unit(a), unit(b)))


def eer(same: np.ndarray, diff: np.ndarray) -> tuple[float, float]:
    scores = np.concatenate([same, diff])
    labels = np.concatenate([np.ones(len(same)), np.zeros(len(diff))])
    order = np.argsort(-scores)
    labels, scores = labels[order], scores[order]
    tp = np.cumsum(labels) / len(same)
    fp = np.cumsum(1 - labels) / len(diff)
    fnr = 1 - tp
    i = int(np.argmin(np.abs(fnr - fp)))
    return float((fnr[i] + fp[i]) / 2), float(scores[i])


def load(path: Path) -> np.ndarray:
    return np.concatenate(list(AudioSource(path).blocks())).astype(np.float32)


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument('--models', type=Path, required=True, help='folder from fetch_models.py')
    ap.add_argument('--librispeech', type=Path, required=True, help='a LibriSpeech subset (its speaker folders)')
    ap.add_argument('--ref-dir', type=Path, default=Path('voice-parity-refs'))
    ap.add_argument('--parity-clips', type=int, default=60)
    ap.add_argument('--quality-utterances', type=int, default=0, help='per speaker; 0 skips the quality check')
    ap.add_argument('--candidate', type=Path, action='append', default=[],
                    help='another speaker ONNX model for the quality check, run through sherpa-onnx (repeatable)')
    ap.add_argument('--threads', type=int, default=2)
    ap.add_argument('--fp16', action='store_true', help='also round Core ML activations to fp16')
    ap.add_argument('--json', type=Path)
    args = ap.parse_args()

    import torch
    import torchaudio
    torch.set_num_threads(args.threads)
    fetch(args.ref_dir)
    report: dict = {}

    fb = mil_consts(args.ref_dir / 'FBank.mlmodelc')
    report['front_end'] = {
        'mel_max_abs_diff': float(np.abs(fb['_fbank_mel_weight'][:, :, 0] - vp.mel_banks()).max()),
        'window_max_abs_diff': float(np.abs(fb['_fbank_window'][0] - vp.hamming()).max()),
        'frame_kernel_is_identity': bool(np.array_equal(fb['_fbank_frame_kernel'][:, 0, :], np.eye(400, dtype=np.float32))),
    }
    sd = load_lm(args.ref_dir / 'pytorch_model.bin')
    lm_folded = fold_lm(sd)
    em = mil_consts(args.ref_dir / 'Embedding.mlmodelc')
    cm_folded, worst = coreml_folded(em, lm_folded)
    report['weights'] = {'tensors': len(lm_folded) * 2, 'coreml_vs_lm_worst_relative_error': worst,
                         'fp16_half_ulp_relative': float(np.finfo(np.float16).eps / 2)}
    print('front end vs FBank.mlmodelc:', report['front_end'])
    print('weights:', report['weights'])

    ref_net = torch_resnet(sd)
    cm_net = torch_resnet(sd, folded=cm_folded)
    cm16_net = torch_resnet(sd, folded=cm_folded, half=True) if args.fp16 else None

    def reference_window(w, fluidaudio_silence=False):
        wav = torch.from_numpy(w)[None] * (1 << 15)
        f = torchaudio.compliance.kaldi.fbank(wav, num_mel_bins=80, frame_length=25, frame_shift=10, dither=0.0,
                                              sample_frequency=16000, window_type='hamming', use_energy=False)
        silent = torch.from_numpy(vp.silent_frames(w))
        if fluidaudio_silence and silent.any() and not silent.all():
            # FluidAudio's two departures, both only for frames of exact digital zeros: FBank.mlmodelc floors
            # at log(1e-6) where Kaldi floors at log(float eps), and SilenceAwareFbank (#981) takes the
            # mean over the other frames.
            f[silent] = float(np.log(np.float32(1e-6)))
            f = f - f[~silent].mean(0, keepdim=True)
        else:
            f = f - f.mean(0, keepdim=True)
        with torch.no_grad():
            return ref_net(f[None])[0].numpy()

    def coreml_window(w, net=cm_net):
        f = torch.from_numpy(coreml_fbank(fb, w))[None]
        with torch.no_grad():
            return net(f)[0].numpy()

    from recap_worker.models import LAYOUT
    onnx_path = args.models / LAYOUT['embedding'][0] / LAYOUT['embedding'][1][0]
    server = vp.PhoneEmbedder(onnx_path, threads=args.threads)
    import sherpa_onnx
    before = sherpa_onnx.SpeakerEmbeddingExtractor(
        sherpa_onnx.SpeakerEmbeddingExtractorConfig(model=str(onnx_path), num_threads=args.threads))

    def server_before(x):
        s = before.create_stream()
        s.accept_waveform(16000, x)
        s.input_finished()
        return np.asarray(before.compute(s), dtype=np.float32)

    # Parity clips: single utterances (1 to ~30 s) and same-speaker joins past 10 s (several pieces),
    # plus one quiet copy and one with digital silence inside, which SilenceAwareFbank handles.
    files = sorted(args.librispeech.rglob('*.flac'))
    rng = np.random.default_rng(0)
    picks = [files[i] for i in rng.choice(len(files), size=min(args.parity_clips, len(files)), replace=False)]
    clips = []
    for i, p in enumerate(picks):
        x = load(p)
        kind = 'utterance'
        if i % 6 == 1:
            x = x[:int(16000 * rng.uniform(1.0, 3.0))]
            kind = 'short'
        elif i % 6 == 2:
            x = x * np.float32(0.05)
            kind = 'quiet'
        elif i % 6 == 3:
            x = np.concatenate([x[:len(x) // 2], np.zeros(16000, np.float32), x[len(x) // 2:]])
            kind = 'digital-silence'
        elif i % 6 == 4:
            same = [q for q in files if q.parent == p.parent and q != p][:2]
            x = np.concatenate([x] + [load(q) for q in same])
            kind = 'joined'
        clips.append((p.stem, kind, x))
    rows = []
    t0 = time.time()
    for name, kind, x in clips:
        r = span_embed(x, lambda w: reference_window(w, True))
        r0 = span_embed(x, reference_window)
        c = span_embed(x, coreml_window)
        s = server.embed(x)
        b = server_before(x)
        silent = any(vp.silent_frames(vp.tiled(x[a:e])).any() for a, e in vp.span_pieces(len(x)))
        row = {'clip': name, 'kind': kind, 'seconds': round(len(x) / 16000, 2), 'digital_silence': bool(silent),
               'server_vs_reference': cos(s, r), 'server_vs_coreml': cos(s, c), 'reference_vs_coreml': cos(r, c),
               'server_vs_published_pyannote': cos(s, r0), 'before_vs_reference': cos(b, r)}
        if cm16_net is not None:
            row['server_vs_coreml_fp16'] = cos(s, span_embed(x, lambda w: coreml_window(w, cm16_net)))
        rows.append(row)
    print(f'parity over {len(rows)} clips ({time.time() - t0:.0f} s)')
    summary = {}
    groups = {'all': rows, 'no_digital_silence': [r for r in rows if not r['digital_silence']],
              'digital_silence': [r for r in rows if r['digital_silence']]}
    for group, members in groups.items():
        if not members:
            continue
        print(f'  {group} ({len(members)} clips)')
        for key in [k for k in rows[0] if k not in ('clip', 'kind', 'seconds', 'digital_silence')]:
            v = np.array([r[key] for r in members])
            summary.setdefault(group, {})[key] = {'min': float(v.min()), 'mean': float(v.mean()), 'max': float(v.max())}
            print(f'    {key:<30} min {v.min():.5f}  mean {v.mean():.5f}  max {v.max():.5f}')
    worst_row = min(rows, key=lambda r: r['server_vs_reference'])
    print('  lowest server_vs_reference:', worst_row)
    report['parity'] = {'clips': len(rows), 'summary': summary, 'rows': rows,
                        'pass': bool(min(r['server_vs_reference'] for r in rows) >= 0.99
                                     and min(r['server_vs_coreml'] for r in rows) >= 0.99)}
    print('  parity (every clip >= 0.99 against reference and coreml):', 'PASS' if report['parity']['pass'] else 'FAIL')

    if args.quality_utterances:
        by_speaker: dict[str, list[Path]] = {}
        for p in files:
            by_speaker.setdefault(p.stem.split('-')[0], []).append(p)
        chosen = []
        for spk, ps in sorted(by_speaker.items()):
            for i in rng.permutation(len(ps))[:args.quality_utterances]:
                chosen.append((spk, ps[i]))
        embedders = {'server': server.embed, 'server_before': server_before}
        for path in args.candidate:
            ex = sherpa_onnx.SpeakerEmbeddingExtractor(
                sherpa_onnx.SpeakerEmbeddingExtractorConfig(model=str(path), num_threads=args.threads))

            def run(x, ex=ex):
                st = ex.create_stream()
                st.accept_waveform(16000, x)
                st.input_finished()
                return np.asarray(ex.compute(st), dtype=np.float32)
            embedders[path.stem] = run
        vecs = {name: [] for name in embedders}
        t0 = time.time()
        for spk, p in chosen:
            x = load(p)
            for name, fn in embedders.items():
                vecs[name].append(unit(fn(x)))
        print(f'quality: {len(chosen)} utterances of {len(by_speaker)} speakers ({time.time() - t0:.0f} s)')
        labels = np.array([s for s, _ in chosen])
        chapters = np.array([p.parent.name for _, p in chosen])
        same_mask = labels[:, None] == labels[None, :]
        cross = chapters[:, None] != chapters[None, :]
        iu = np.triu_indices(len(chosen), 1)
        report['quality'] = {'speakers': len(by_speaker), 'utterances': len(chosen)}
        for name, v in vecs.items():
            m = np.stack(v) @ np.stack(v).T
            same, diff = m[iu][same_mask[iu]], m[iu][~same_mask[iu]]
            same_cross = m[iu][same_mask[iu] & cross[iu]]
            e, at = eer(same, diff)
            ec, _ = eer(same_cross, diff)
            q = {'eer': e, 'eer_threshold': at, 'eer_cross_chapter': ec, 'same_pairs': int(len(same)),
                 'same_cross_chapter_pairs': int(len(same_cross)), 'different_pairs': int(len(diff)),
                 'same_at_or_above_0.6': float((same >= 0.6).mean()),
                 'same_cross_chapter_at_or_above_0.6': float((same_cross >= 0.6).mean()),
                 'different_below_0.6': float((diff < 0.6).mean()),
                 'right_side_of_0.6': float(((same >= 0.6).sum() + (diff < 0.6).sum()) / (len(same) + len(diff))),
                 'same_mean': float(same.mean()), 'different_mean': float(diff.mean()),
                 'different_max': float(diff.max())}
            report['quality'][name] = q
            print(f'  {name:<34} EER {e:.2%} (at {at:.3f}), cross-chapter {ec:.2%}; same >= 0.6 '
                  f'{q["same_at_or_above_0.6"]:.1%} (cross-chapter {q["same_cross_chapter_at_or_above_0.6"]:.1%}); '
                  f'different < 0.6 {q["different_below_0.6"]:.3%}; means {q["same_mean"]:.3f} / {q["different_mean"]:.3f}')
    if args.json:
        args.json.write_text(json.dumps(report, indent=1))
    return 0 if report['parity']['pass'] else 1


if __name__ == '__main__':
    sys.exit(main())
