"""Voice fingerprints: averaging, linking speakers across windows, and the phone's naming rule.

Thresholds are the phone's (Core/Transcribe/SpeakerStore.swift, `Tuning`):
- `CLUSTER_THRESHOLD` 0.5: voices of different batches in one conversation are one speaker at or above it.
- `MATCH_THRESHOLD` 0.6 and `MATCH_MARGIN` 0.05: a voice is named after the closest profile only at or
  above 0.6 and at least 0.05 ahead of the next.
"""
from __future__ import annotations

from dataclasses import dataclass, field
from typing import Mapping, Sequence

import numpy as np

CLUSTER_THRESHOLD = 0.5
MATCH_THRESHOLD = 0.6
MATCH_MARGIN = 0.05


def unit(v: np.ndarray) -> np.ndarray:
    v = np.asarray(v, dtype=np.float64)
    n = float(np.linalg.norm(v))
    if n == 0 or not np.isfinite(n):
        raise ValueError('zero or non-finite vector')
    return v / n


def cosine(a: np.ndarray, b: np.ndarray) -> float:
    return float(np.dot(unit(a), unit(b)))


def weighted_mean(vectors: Sequence[np.ndarray], weights: Sequence[float]) -> np.ndarray:
    """Unit mean of unit vectors, weighted by seconds of speech."""
    if not vectors:
        raise ValueError('no vectors')
    total = np.zeros(len(vectors[0]), dtype=np.float64)
    for v, w in zip(vectors, weights):
        total += unit(v) * max(float(w), 1e-6)
    return unit(total)


@dataclass
class WindowVoice:
    """One speaker as one window's diarizer saw it."""
    window: int
    local_id: int
    vector: np.ndarray
    seconds: float


@dataclass
class _Cluster:
    members: list[WindowVoice] = field(default_factory=list)

    @property
    def windows(self) -> set[int]:
        return {m.window for m in self.members}

    @property
    def centroid(self) -> np.ndarray:
        return weighted_mean([m.vector for m in self.members], [m.seconds for m in self.members])

    @property
    def seconds(self) -> float:
        return sum(m.seconds for m in self.members)


def link(voices: Sequence[WindowVoice], threshold: float = CLUSTER_THRESHOLD) -> list[list[WindowVoice]]:
    """Joins window voices into speakers: repeatedly merges the two closest groups while their
    centroids score at least `threshold`. Two voices from the same window never merge; that window's
    diarizer already decided they differ. Groups come back ordered by input order of their first member.
    """
    clusters = [_Cluster([v]) for v in voices]
    while len(clusters) > 1:
        centroids = [c.centroid for c in clusters]
        best, pair = threshold, None
        for i in range(len(clusters)):
            for j in range(i + 1, len(clusters)):
                if clusters[i].windows & clusters[j].windows:
                    continue
                score = float(np.dot(centroids[i], centroids[j]))
                if score >= best:
                    best, pair = score, (i, j)
        if pair is None:
            break
        i, j = pair
        clusters[i].members.extend(clusters[j].members)
        del clusters[j]
    order = {id(v): n for n, v in enumerate(voices)}
    groups = [sorted(c.members, key=lambda m: order[id(m)]) for c in clusters]
    return sorted(groups, key=lambda g: order[id(g[0])])


def best_match(fingerprint: np.ndarray, profiles: Mapping[str, np.ndarray],
               threshold: float = MATCH_THRESHOLD, margin: float = MATCH_MARGIN) -> tuple[str | None, list[tuple[str, float]]]:
    """The phone's naming rule. Returns (name or None, scores best first)."""
    scores = sorted(((name, cosine(fingerprint, p)) for name, p in profiles.items()), key=lambda x: -x[1])
    if not scores:
        return None, []
    runner_up = scores[1][1] if len(scores) > 1 else -1.0
    name, score = scores[0]
    if score >= threshold and score - runner_up >= margin:
        return name, scores
    return None, scores
