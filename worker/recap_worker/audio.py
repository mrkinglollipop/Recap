"""Audio in: a stream of float32 blocks on one 16 kHz mono timeline, never the whole file at once.

Two inputs, both what the phone produces:

- `.opuslog`, the phone's capture file (`opuslog.py`): what the pendant recorded, decoded with libopus
  exactly as the phone decodes it. Stage 1's segment upload sends these.
- Any container ffmpeg reads, through PyAV. The mirror upload already stores the phone's audio as
  independent two-minute M4A chunks (AAC-LC, 16 kHz, mono, 48 kbit/s, `Core/Mirror/MirrorAudio.swift`);
  public test audio (LibriSpeech FLAC) goes this way too. Other rates and channel counts are resampled
  and mixed down to 16 kHz mono.

Gaps on an opuslog's wall clock become silence, so every later time stays on the recording's clock
(the mirror does the same). A single gap is capped at `MAX_GAP_SECONDS`; the phone rotates files after
60 s without audio, so a longer one means a damaged file and is counted, not filled.
"""
from __future__ import annotations

from dataclasses import dataclass, field
from pathlib import Path
from typing import Iterator

import numpy as np

from . import opus, opuslog
from .result import AudioInfo

SAMPLE_RATE = 16_000
BLOCK_SAMPLES = SAMPLE_RATE  # one second per block
MAX_GAP_SECONDS = 60


@dataclass
class AudioSource:
    path: Path
    masked_ranges: list[tuple[int, int]] = field(default_factory=list)  # opuslog wall-clock ms, half-open
    info: AudioInfo | None = None

    def blocks(self) -> Iterator[np.ndarray]:
        with open(self.path, 'rb') as f:
            head = f.read(8)
        if opuslog.is_opuslog(head):
            yield from self._opuslog_blocks()
        else:
            yield from self._container_blocks()

    def _opuslog_blocks(self) -> Iterator[np.ndarray]:
        info = AudioInfo(format='opuslog', duration_seconds=0.0)
        self.info = info
        with open(self.path, 'rb') as f:
            reader = opuslog.CaptureFileReader(f)
            info.start_unix_ms = reader.start_unix_ms
            decoded = opuslog.SegmentAudioReader(reader, self.masked_ranges)
            out = _Blocker()
            written = 0  # samples on the timeline
            discarded_timeline = 0  # samples omitted when a damaged wall-clock gap is capped
            for frame in decoded:
                wall_target = max(0, (frame.wall_ms - reader.start_unix_ms) * SAMPLE_RATE // 1000)
                target = max(0, wall_target - discarded_timeline)
                if target > written:
                    gap = target - written
                    if gap > MAX_GAP_SECONDS * SAMPLE_RATE:
                        info.gaps_truncated += 1
                        discarded_timeline += gap - MAX_GAP_SECONDS * SAMPLE_RATE
                        gap = MAX_GAP_SECONDS * SAMPLE_RATE
                    if gap >= opus.FRAME_SAMPLES:
                        info.silence_filled_seconds += gap / SAMPLE_RATE
                        yield from out.add_silence(gap)
                        written += gap
                yield from out.add(frame.samples.astype(np.float32) / 32768.0)
                written += len(frame.samples)
                info.duration_seconds = written / SAMPLE_RATE
            yield from out.flush()
            info.frames = decoded.frames
            info.concealed_frames = decoded.concealed
            info.undecodable_frames = decoded.undecodable

    def _container_blocks(self) -> Iterator[np.ndarray]:
        import av  # PyAV bundles its own ffmpeg libraries

        out = _Blocker()
        written = 0
        with av.open(str(self.path)) as container:
            stream = container.streams.audio[0]
            info = AudioInfo(format=f'container:{stream.codec_context.name}', duration_seconds=0.0)
            self.info = info
            resampler = av.AudioResampler(format='flt', layout='mono', rate=SAMPLE_RATE)
            for packet_frame in container.decode(stream):
                for frame in resampler.resample(packet_frame):
                    samples = frame.to_ndarray().reshape(-1).astype(np.float32, copy=False)
                    written += len(samples)
                    yield from out.add(samples)
            for frame in resampler.resample(None):
                samples = frame.to_ndarray().reshape(-1).astype(np.float32, copy=False)
                written += len(samples)
                yield from out.add(samples)
            yield from out.flush()
            info.duration_seconds = written / SAMPLE_RATE


class _Blocker:
    """Collects small pieces into fixed one-second blocks (fewer, larger numpy operations)."""

    def __init__(self) -> None:
        self._buf = np.empty(BLOCK_SAMPLES, dtype=np.float32)
        self._n = 0

    def add(self, samples: np.ndarray) -> Iterator[np.ndarray]:
        pos = 0
        while pos < len(samples):
            take = min(BLOCK_SAMPLES - self._n, len(samples) - pos)
            self._buf[self._n:self._n + take] = samples[pos:pos + take]
            self._n += take
            pos += take
            if self._n == BLOCK_SAMPLES:
                yield self._buf.copy()
                self._n = 0

    def add_silence(self, count: int) -> Iterator[np.ndarray]:
        while count > 0:
            take = min(count, BLOCK_SAMPLES)
            yield from self.add(np.zeros(take, dtype=np.float32))
            count -= take

    def flush(self) -> Iterator[np.ndarray]:
        if self._n:
            yield self._buf[:self._n].copy()
            self._n = 0
