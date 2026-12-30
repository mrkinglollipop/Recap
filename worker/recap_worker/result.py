"""The worker's result shape, in one place.

`docs/architecture/cloud-processing-contract.md` (branch `claude/cloud-contract`) is being written in
parallel; when it lands, align the names here and nowhere else. Every other module builds these
dataclasses and never writes JSON keys by hand.

Times are seconds from the start of the audio file (for an `.opuslog`, from the header's start time,
which `audio.start_unix_ms` gives on the wall clock). Speaker ids are local to one result ("S1", "S2",
... in order of first speech); naming them after people is a later step.
"""
from __future__ import annotations

import json
import math
from dataclasses import asdict, dataclass, field
from typing import Any

SCHEMA = 'recap.worker.result/1'
FINGERPRINT_SIZE = 256


@dataclass
class Segment:
    start: float
    end: float
    speaker: str | None
    text: str


@dataclass
class Turn:
    speaker: str
    start: float
    end: float


@dataclass
class Speaker:
    id: str
    speech_seconds: float
    fingerprint: list[float]


@dataclass
class ModelStamp:
    name: str
    file: str
    sha256: str


@dataclass
class AudioInfo:
    format: str                      # 'opuslog' (the phone's capture file) or 'container:<codec>'
    duration_seconds: float          # length of the decoded timeline at 16 kHz
    sample_rate: int = 16_000
    start_unix_ms: int | None = None  # opuslog header start; None for other formats
    frames: int = 0                  # opuslog: records decoded
    concealed_frames: int = 0        # opuslog: lost packets filled by libopus concealment
    undecodable_frames: int = 0      # opuslog: packets libopus rejected (concealed instead)
    silence_filled_seconds: float = 0.0  # gaps on the wall clock written as silence
    gaps_truncated: int = 0          # gaps longer than the cap (never written by the phone)


@dataclass
class Result:
    audio: AudioInfo
    segments: list[Segment]
    turns: list[Turn]
    speakers: list[Speaker]
    models: dict[str, ModelStamp]
    versions: dict[str, str]
    timing: dict[str, float]         # seconds per stage, plus 'total'
    memory: dict[str, float]         # MB: 'peak_rss', per-stage 'peak_rss.<stage>', 'cgroup_peak' when known
    config: dict[str, Any] = field(default_factory=dict)
    schema: str = SCHEMA

    def validate(self) -> None:
        for speaker in self.speakers:
            if len(speaker.fingerprint) != FINGERPRINT_SIZE:
                raise ValueError(f'speaker {speaker.id}: fingerprint has {len(speaker.fingerprint)} values')
            if not all(math.isfinite(v) for v in speaker.fingerprint):
                raise ValueError(f'speaker {speaker.id}: fingerprint is not finite')
        ids = {s.id for s in self.speakers}
        for item in [*self.turns, *self.segments]:
            if item.speaker is not None and item.speaker not in ids:
                raise ValueError(f'unknown speaker {item.speaker}')
            if not (0 <= item.start <= item.end):
                raise ValueError(f'bad interval {item.start}-{item.end}')

    def to_dict(self) -> dict[str, Any]:
        self.validate()
        return asdict(self)

    def to_json(self, indent: int | None = None) -> str:
        return json.dumps(self.to_dict(), indent=indent, ensure_ascii=False, allow_nan=False)
