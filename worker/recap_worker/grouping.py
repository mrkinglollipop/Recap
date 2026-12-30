"""The phone's speaker grouping (FluidAudio 0.18.3's offline pipeline, pyannote community-1) on CPU.

Opt-in (`VoiceModel.load(..., grouping='phone')`); the default stays sherpa-onnx's diarizer until the
measurements in worker/README.md ("Speaker grouping") are accepted. The same three steps as the phone,
with the same models (checked tensor by tensor against FluidAudio's Core ML files, worker/README.md):

1. Segmentation, pyannote segmentation 3.0: 10 s windows every 2 s (`stepRatio` 0.2), the last ones
   padded with zeros; each frame (10 s / 589) takes its most likely powerset class, so each of the
   window's three local speakers is on (1) or off (0).
2. One fingerprint per window and local speaker: the window's features (`voiceprint.fbank`) through
   WeSpeaker ResNet34, pooled over that speaker's frames only. Frames where two speakers talk are left
   out; a speaker with less than 2 s of clean frames in the window gets no fingerprint.
3. Clustering: agglomerative (centroid linkage on unit vectors, cut at 0.6), then VBx (Fa 0.07, Fb 0.8,
   20 iterations, PLDA from community-1), centroids from VBx's responsibilities, and each window's
   speakers matched to distinct centroids by cosine. Turns are rebuilt frame by frame from the windows
   that cover each frame, gaps up to 0.1 s closed, turns shorter than 1 s dropped.

`variant='phone'` repeats FluidAudio exactly, including two steps where it departs from pyannote: it
feeds PLDA the unit-length fingerprint (pyannote: the raw one), and VBx the PLDA output already scaled
by sqrt(psi) (pyannote: unscaled). `variant='pyannote'` follows pyannote instead. Measured on the same
audio in worker/README.md.
"""
from __future__ import annotations

import base64
import itertools
import json
from pathlib import Path

import numpy as np

from . import voiceprint as vp

SAMPLE_RATE = vp.SAMPLE_RATE
STEP_SAMPLES = 32_000                     # stepRatio 0.2 of the 10 s window
SEG_FRAMES = 589
FRAME_SECONDS = 10.0 / SEG_FRAMES         # FluidAudio: windowDuration / frames
POWERSET = ((), (0,), (1,), (2,), (0, 1), (0, 2), (1, 2))
LOCAL_SPEAKERS = 3
OVERLAP_THRESHOLD = 1e-3
MIN_CLEAN_RATIO = 0.2                     # OfflineEmbeddingExtractor `minActiveRatio`
MIN_SEGMENT_SECONDS = 1.0                 # Embedding.minSegmentDurationSeconds (also drops short turns)
AHC_THRESHOLD = 0.6
FA, FB = 0.07, 0.8
VBX_ITERATIONS = 20
VBX_TOLERANCE = 1e-4
INIT_SMOOTHING = 7.0
MIN_GAP_SECONDS = 0.1
POOL_EPS = np.float32(1e-4)               # Embedding.mlmodelc (fp16 1e-4)
VAR_FLOOR = np.float32(1.0133e-6)         # Embedding.mlmodelc clip before sqrt (fp16 0x1.1p-20)
VARIANTS = ('phone', 'pyannote')


def _varint(n: int) -> bytes:
    out = bytearray()
    while True:
        b = n & 0x7F
        n >>= 7
        out.append(b | (0x80 if n else 0))
        if not n:
            return bytes(out)


def _field(num: int, payload: bytes) -> bytes:
    return _varint((num << 3) | 2) + _varint(len(payload)) + payload


def with_outputs(model: bytes, names: list[str]) -> bytes:
    """The ONNX model with extra float graph outputs (protobuf merges a repeated `graph` field)."""
    tensor_float = _field(1, _varint(1 << 3) + _varint(1))             # TypeProto{tensor_type{elem_type: FLOAT}}
    outputs = b''.join(_field(12, _field(1, n.encode()) + _field(2, tensor_float)) for n in names)
    return model + _field(7, outputs)


def interpolation(n_in: int = SEG_FRAMES, n_out: int = 125) -> np.ndarray:
    """Linear, corners aligned: Embedding.mlmodelc's frame-weight resampling (n_out x n_in)."""
    m = np.zeros((n_out, n_in), np.float32)
    for i in range(n_out):
        x = i * (n_in - 1) / (n_out - 1)
        x0 = min(int(np.floor(x)), n_in - 1)
        x1 = min(x0 + 1, n_in - 1)
        m[i, x0] += 1 - (x - x0)
        m[i, x1] += x - x0
    return m


def _tensors(path: Path) -> dict[str, np.ndarray]:
    data = json.loads(Path(path).read_text())['tensors']
    return {k: np.frombuffer(base64.b64decode(v['data_base64']), np.float32).reshape(v['shape']).astype(np.float64)
            for k, v in data.items()}


class Plda:
    """community-1's x-vector transform and PLDA (pyannote `vbx_setup`; the BUT files are already diagonal)."""

    def __init__(self, folder: Path | str) -> None:
        x = _tensors(Path(folder) / 'xvector-transform.json')
        p = _tensors(Path(folder) / 'plda-parameters.json')
        self.mean1, self.mean2, self.lda = x['mean1'], x['mean2'], x['lda']
        self.mu, self.tr, self.psi = p['mu'], p['tr'], p['psi']

    def features(self, embeddings: np.ndarray) -> np.ndarray:
        def l2(a):
            return a / np.sqrt(np.maximum((a * a).sum(-1, keepdims=True), 1e-12))
        x = np.sqrt(self.lda.shape[0]) * l2(np.asarray(embeddings, np.float64) - self.mean1)
        x = np.sqrt(self.lda.shape[1]) * l2(x @ self.lda - self.mean2)
        return (x - self.mu) @ self.tr.T


def ahc(unit_vectors: np.ndarray, threshold: float = AHC_THRESHOLD) -> np.ndarray:
    """Centroid linkage (Euclidean, Lance-Williams), cut top-down like FluidAudio's dendrogram walk."""
    n = len(unit_vectors)
    if n < 2:
        return np.zeros(n, dtype=int)
    x = np.asarray(unit_vectors, np.float64)
    sq = (x * x).sum(1)
    d2 = np.maximum(sq[:, None] + sq[None, :] - 2 * x @ x.T, 0.0)
    np.fill_diagonal(d2, np.inf)
    size = np.ones(n)
    node = np.arange(n)                     # dendrogram node held by each active row
    active = np.ones(n, dtype=bool)
    children: dict[int, tuple[int, int, float]] = {}
    for step in range(n - 1):
        flat = int(np.argmin(d2))
        i, j = divmod(flat, n)
        height = float(np.sqrt(d2[i, j]))
        children[n + step] = (int(node[i]), int(node[j]), height)
        ni, nj = size[i], size[j]
        new = (ni * d2[i] + nj * d2[j]) / (ni + nj) - ni * nj * d2[i, j] / (ni + nj) ** 2
        new = np.maximum(new, 0.0)
        d2[i, :] = new
        d2[:, i] = new
        d2[i, i] = np.inf
        d2[j, :] = np.inf
        d2[:, j] = np.inf
        d2[i, ~active] = np.inf
        d2[~active, i] = np.inf
        active[j] = False
        size[i] = ni + nj
        node[i] = n + step
    labels = np.full(n, -1)
    nxt = 0
    stack = [2 * n - 2]
    while stack:
        current = stack.pop()
        if current < n:
            if labels[current] == -1:
                labels[current] = nxt
                nxt += 1
            continue
        left, right, height = children[current]
        if height <= threshold:
            todo = [current]
            while todo:
                c = todo.pop()
                if c < n:
                    labels[c] = nxt
                else:
                    todo += [children[c][0], children[c][1]]
            nxt += 1
        else:
            stack += [left, right]
    _, labels = np.unique(labels, return_inverse=True)
    return labels


def vbx(x: np.ndarray, phi: np.ndarray, init: np.ndarray) -> tuple[np.ndarray, np.ndarray]:
    """VBx without the HMM (pyannote `VBx`, as FluidAudio runs it): returns (gamma, pi)."""
    k = int(init.max()) + 1
    gamma = np.zeros((len(x), k))
    gamma[np.arange(len(x)), init] = 1.0
    gamma = np.exp(INIT_SMOOTHING * gamma - (INIT_SMOOTHING * gamma).max(1, keepdims=True))
    gamma /= gamma.sum(1, keepdims=True)
    pi = np.full(k, 1.0 / k)
    phi = np.maximum(phi, 1e-12)
    rho = x * np.sqrt(phi)
    g = -0.5 * ((x * x).sum(1) + x.shape[1] * np.log(2 * np.pi))
    previous = None
    for _ in range(VBX_ITERATIONS):
        inv_l = 1.0 / np.maximum(1.0 + FA / FB * gamma.sum(0)[:, None] * phi[None, :], 1e-12)
        alpha = FA / FB * inv_l * (gamma.T @ rho)
        log_p = FA * (rho @ alpha.T - 0.5 * ((inv_l + alpha ** 2) @ phi)[None, :] + g[:, None])
        z = log_p + np.log(np.maximum(pi, 1e-8))[None, :]
        top = z.max(1, keepdims=True)
        s = np.exp(z - top).sum(1, keepdims=True)
        gamma = np.exp(z - top) / s
        log_lik = float((top + np.log(s)).sum())
        pi = gamma.sum(0)
        pi = pi / pi.sum() if pi.sum() > 0 else np.full(k, 1.0 / k)
        elbo = log_lik + FB * 0.5 * float(np.sum(np.log(inv_l) - inv_l - alpha ** 2 + 1))
        if previous is not None and abs(elbo - previous) < VBX_TOLERANCE:
            break
        previous = elbo
    return gamma, pi


def assign_distinct(scores: np.ndarray) -> list[int]:
    """Each row (a window's local speaker) to a different column (centroid), highest total score."""
    rows, cols = scores.shape
    best, best_total = [-1] * rows, -np.inf
    take = min(rows, cols)
    for chosen_rows in itertools.combinations(range(rows), take):
        for perm in itertools.permutations(range(cols), take):
            total = sum(scores[r, c] for r, c in zip(chosen_rows, perm))
            if total > best_total:
                best_total = total
                best = [-1] * rows
                for r, c in zip(chosen_rows, perm):
                    best[r] = c
    return best


class PhoneGrouping:
    def __init__(self, segmentation_onnx: Path | str, embedding_onnx: Path | str, plda_folder: Path | str,
                 threads: int = 2, variant: str = 'phone', batch: int = 8) -> None:
        import onnxruntime as ort
        if variant not in VARIANTS:
            raise ValueError(f'variant must be one of {VARIANTS}')
        self.variant = variant
        opts = ort.SessionOptions()
        opts.intra_op_num_threads = threads
        opts.inter_op_num_threads = 1
        self._seg = ort.InferenceSession(str(segmentation_onnx), sess_options=opts, providers=['CPUExecutionProvider'])
        model = Path(embedding_onnx).read_bytes()
        extra = ['343', 'model.seg_1.weight', 'model.seg_1.bias', 'mean_vec']
        self._emb = ort.InferenceSession(with_outputs(model, extra), sess_options=opts, providers=['CPUExecutionProvider'])
        probe = self._emb.run(None, {'feats': np.zeros((1, vp.FRAMES, vp.MEL_BINS), np.float32)})
        self._w, self._b, self._mean_vec = probe[2], probe[3], probe[4]
        self._interp = interpolation(SEG_FRAMES, probe[1].shape[-1])
        self.plda = Plda(plda_folder)
        self._batch = batch

    def close(self) -> None:
        self._seg = self._emb = None

    def _pool(self, seq: np.ndarray, frame_weights: np.ndarray) -> np.ndarray:
        """Weighted mean and std over time (Embedding.mlmodelc), then the network's last layer."""
        seq = seq.reshape(-1, seq.shape[-1]).astype(np.float64)             # (2560, 125)
        w = (self._interp @ frame_weights).astype(np.float64)
        v1 = w.sum() + POOL_EPS
        mean = (seq * w).sum(1) / v1
        var = ((seq - mean[:, None]) ** 2 * w).sum(1) / (v1 - (w * w).sum() / v1 + POOL_EPS)
        std = np.sqrt(np.maximum(var, VAR_FLOOR))
        return np.concatenate([mean, std]) @ self._w.T.astype(np.float64) + self._b - self._mean_vec

    def _windows(self, samples: np.ndarray):
        for start in range(0, max(len(samples), 1), STEP_SAMPLES):
            w = np.zeros(vp.WINDOW_SAMPLES, np.float32)
            piece = samples[start:start + vp.WINDOW_SAMPLES]
            w[:len(piece)] = piece
            yield start, w

    def analyse(self, samples: np.ndarray) -> dict:
        """Segmentation and fingerprints of every window: what clustering and reconstruction need."""
        if self._seg is None:
            raise RuntimeError('voice models released')
        samples = np.asarray(samples, np.float32)
        offsets, activity, emb_raw, owners = [], [], [], []
        windows = list(self._windows(samples))
        for i in range(0, len(windows), self._batch):
            batch = windows[i:i + self._batch]
            audio = np.stack([w for _, w in batch])[:, None, :]
            logp = self._seg.run(None, {self._seg.get_inputs()[0].name: audio})[0]          # (B, 589, 7)
            feats = np.stack([vp.fbank(w) for _, w in batch])
            seqs = self._emb.run(['343'], {'feats': feats})[0]
            for (start, _), lp, seq in zip(batch, logp, seqs):
                chunk = len(offsets)
                classes = lp.argmax(-1)
                act = np.zeros((SEG_FRAMES, LOCAL_SPEAKERS), np.float32)
                for cls, spk in enumerate(POWERSET):
                    for s in spk:
                        act[classes == cls, s] = 1.0
                offsets.append(start / SAMPLE_RATE)
                activity.append(act)
                overlap = (act > OVERLAP_THRESHOLD).sum(1) > 1
                min_frames = int(np.ceil(MIN_SEGMENT_SECONDS / FRAME_SECONDS))
                for s in range(LOCAL_SPEAKERS):
                    base = act[:, s]
                    if base.sum() <= 0:
                        continue
                    clean = np.where(overlap, 0.0, base).astype(np.float32)
                    if clean.sum() < SEG_FRAMES * MIN_CLEAN_RATIO:
                        continue
                    mask = clean if clean.sum() >= min_frames else base
                    emb_raw.append(self._pool(seq, mask))
                    owners.append((chunk, s))
        return {'offsets': np.array(offsets), 'activity': np.array(activity),
                'embeddings': np.array(emb_raw).reshape(-1, vp.EMBEDDING_SIZE), 'owners': owners}

    def cluster(self, a: dict) -> tuple[np.ndarray, np.ndarray]:
        """(centroids, assignment per fingerprint); FluidAudio `cluster(_:)` without speaker-count limits."""
        raw = a['embeddings']
        unit = raw / np.maximum(np.linalg.norm(raw, axis=1, keepdims=True), POOL_EPS)
        if len(unit) == 0:
            return np.zeros((0, vp.EMBEDDING_SIZE)), np.zeros(0, dtype=int)
        init = ahc(unit) if len(unit) >= 2 else np.zeros(len(unit), dtype=int)
        if self.variant == 'phone':
            x = self.plda.features(unit) * np.sqrt(self.plda.psi)          # PldaRho's `rho`, fed to VBx as is
            train = unit
        else:
            x = self.plda.features(raw)
            train = raw
        gamma, pi = vbx(x, self.plda.psi, init)
        keep = pi > 1e-7
        w = gamma[:, keep]
        centroids = (w.T @ train) / w.sum(0)[:, None]
        cn = centroids / np.maximum(np.linalg.norm(centroids, axis=1, keepdims=True), 1e-12)
        scores = unit @ cn.T
        assignment = np.full(len(unit), -2)
        if len(cn) > 1:
            by_chunk: dict[int, list[int]] = {}
            for row, (chunk, _) in enumerate(a['owners']):
                by_chunk.setdefault(chunk, []).append(row)
            for rows in by_chunk.values():
                for row, col in zip(rows, assign_distinct(scores[rows])):
                    assignment[row] = col if col >= 0 else -2
        else:
            assignment[:] = 0
        return centroids, assignment

    def reconstruct(self, a: dict, clusters: int, assignment: np.ndarray, duration: float
                    ) -> list[tuple[float, float, int]]:
        """OfflineReconstruction.buildSegments (non-exclusive), clipped to `duration` seconds."""
        if clusters == 0 or len(a['offsets']) == 0:
            return []
        hard = np.full((len(a['offsets']), LOCAL_SPEAKERS), -2)
        for (chunk, s), c in zip(a['owners'], assignment):
            hard[chunk, s] = c
        max_time = float(a['offsets'][-1] + SEG_FRAMES * FRAME_SECONDS)
        total = max(1, int(np.ceil(max_time / FRAME_SECONDS)))
        sums = np.zeros((total, clusters))
        count_sum = np.zeros(total)
        count_n = np.zeros(total)
        for chunk, offset in enumerate(a['offsets']):
            act = a['activity'][chunk]
            frames = np.clip(np.rint((offset + np.arange(SEG_FRAMES) * FRAME_SECONDS) / FRAME_SECONDS).astype(int),
                             0, total - 1)
            per = np.zeros((SEG_FRAMES, clusters))
            for s in range(LOCAL_SPEAKERS):
                c = hard[chunk, s]
                if 0 <= c < clusters:
                    per[:, c] = np.maximum(per[:, c], act[:, s])
            np.add.at(sums, frames, per)
            np.add.at(count_sum, frames, act.sum(1))
            np.add.at(count_n, frames, 1)
        limit = min(clusters, LOCAL_SPEAKERS)
        need = np.zeros(total, dtype=int)
        has = count_n > 0
        need[has] = np.clip(np.round(count_sum[has] / count_n[has]), 0, limit).astype(int)   # half to even
        segments: list[list] = []
        open_: dict[int, list] = {}
        for f in range(total):
            active = set()
            if need[f] > 0:
                order = sorted((c for c in range(clusters) if sums[f, c] > 0), key=lambda c: -sums[f, c])
                active = set(order[:need[f]])   # activity no mapped speaker supports stays unassigned
            start, end = f * FRAME_SECONDS, (f + 1) * FRAME_SECONDS
            for c in list(open_):
                if c not in active:
                    segments.append([open_.pop(c)[0], start, c])
            for c in active:
                if c in open_:
                    open_[c][1] = end
                else:
                    open_[c] = [start, end]
        for c, (s, e) in open_.items():
            segments.append([s, e, c])
        segments.sort(key=lambda x: (x[0], x[1]))
        merged: list[list] = []
        for seg in segments:          # FluidAudio merges a segment into the running one of the same speaker
            if merged and merged[-1][2] == seg[2] and seg[0] - merged[-1][1] <= MIN_GAP_SECONDS:
                merged[-1][1] = max(merged[-1][1], seg[1])
            else:
                merged.append(seg)
        out = []
        for s, e, c in merged:
            if e - s < MIN_SEGMENT_SECONDS:
                continue
            e = min(e, duration)
            if e > s:
                out.append((float(s), float(e), int(c)))
        return out

    def turns(self, samples: np.ndarray) -> list[tuple[float, float, int]]:
        a = self.analyse(samples)
        centroids, assignment = self.cluster(a)
        return self.reconstruct(a, len(centroids), assignment, len(samples) / SAMPLE_RATE)
