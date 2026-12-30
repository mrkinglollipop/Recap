"""The phone's capture file: `<start-ms>-<UUID>.opuslog`, format RCAPOPUS v1.

Ported from Core/Storage/CaptureStore.swift (CaptureStore, CaptureFileReader) and
Core/Transcribe/SegmentAudio.swift (CaptureWallClock, SegmentAudioReader). Keep them in step: when the
phone's reader changes, change this file and its tests in the same PR.

Header (19 bytes): b'RCAPOPUS', version u16LE (1), codec u8 (21, Omi Opus 16 kHz mono), start unix-ms u64LE.
Record: arrival u64LE, first/last notification id u16LE, stream id u64LE, source u8 (0 live, 1 ring),
length u32LE (1...1275), raw Opus packet of 20 ms.

The file is read in 64 KiB blocks and decoded one frame at a time; nothing holds the whole file.
"""
from __future__ import annotations

import io
import struct
from dataclasses import dataclass
from typing import BinaryIO, Iterator

import numpy as np

from . import opus

MAGIC = b'RCAPOPUS'
VERSION = 1
CODEC_OMI_OPUS = 21
HEADER_SIZE = 19
RECORD_HEADER = struct.Struct('<QHHQBI')  # 25 bytes
SOURCE_LIVE, SOURCE_RING = 0, 1
# R63's canonical silence packet: CELT 20 ms TOC plus the explicit silence flag.
SILENCE_PACKET = bytes([0xF8, 0xFF, 0xFE])


class CaptureFormatError(Exception):
    pass


@dataclass(frozen=True)
class Frame:
    arrival_ms: int
    packet_id: int
    last_packet_id: int
    stream_id: int
    source: int
    opus: bytes


@dataclass(frozen=True)
class DecodedFrame:
    wall_ms: int
    samples: np.ndarray  # int16, 320
    concealed: bool = False


def is_opuslog(head: bytes) -> bool:
    return head[:8] == MAGIC


class CaptureFileReader:
    """Reads records; a truncated final record (the phone was killed mid-write) ends the file cleanly."""

    def __init__(self, fileobj: BinaryIO, tolerate_truncated_final_record: bool = True) -> None:
        self._f = io.BufferedReader(fileobj, buffer_size=64 * 1024) if not isinstance(fileobj, io.BufferedReader) else fileobj
        self._tolerate = tolerate_truncated_final_record
        header = self._f.read(HEADER_SIZE)
        if (len(header) != HEADER_SIZE or header[:8] != MAGIC
                or struct.unpack_from('<H', header, 8)[0] != VERSION or header[10] != CODEC_OMI_OPUS):
            raise CaptureFormatError('not an RCAPOPUS v1 codec-21 capture file')
        self.codec = header[10]
        self.start_unix_ms = struct.unpack_from('<Q', header, 11)[0]
        self.truncated = False

    def __iter__(self) -> Iterator[Frame]:
        while True:
            meta = self._f.read(RECORD_HEADER.size)
            if not meta:
                return
            if len(meta) != RECORD_HEADER.size:
                return self._truncated()
            arrival, first, last, stream, source, size = RECORD_HEADER.unpack(meta)
            if not (0 < size <= 1275) or source not in (SOURCE_LIVE, SOURCE_RING):
                raise CaptureFormatError('invalid record')
            payload = self._f.read(size)
            if len(payload) != size:
                return self._truncated()
            yield Frame(arrival, first, last, stream, source, payload)

    def _truncated(self) -> None:
        if not self._tolerate:
            raise CaptureFormatError('truncated record')
        self.truncated = True


class SegmentAudioReader:
    """Decodes frames exactly as the phone does before transcription.

    - Wall clock: a live frame is placed at least 20 ms after the previous live frame.
    - A new stream, a backwards arrival, or more than 2 s between frames starts a fresh decoder.
    - Lost live packets (notification id jump, at least 40 ms elapsed) are concealed by libopus,
      one 20 ms frame each, at most as many as both the ids and the elapsed time allow.
    - The canonical silence packet starts a fresh decoder (CELT overlap can carry earlier speech).
    - Masked (forgotten) ranges decode to zeros, on the wall clock, with a fresh decoder.
    - An undecodable packet is concealed instead, and counted.
    """

    def __init__(self, reader: CaptureFileReader, masked_ranges: list[tuple[int, int]] | None = None) -> None:
        self.reader = reader
        self.masked = sorted(masked_ranges or [])
        self.frames = 0
        self.concealed = 0
        self.undecodable = 0

    def _is_masked(self, wall: int) -> bool:
        # ForgottenRange.overlaps(start:end:) with half-open ranges.
        return any(start < wall + 20 and wall < end for start, end in self.masked)

    def __iter__(self) -> Iterator[DecodedFrame]:
        decoder = opus.Decoder()
        prev: Frame | None = None
        prev_clock: Frame | None = None
        prev_clock_wall: int | None = None
        prev_wall: int | None = None
        for frame in self.reader:
            # CaptureWallClock.map: every physical frame advances the chain.
            wall = frame.arrival_ms
            if (prev_clock is not None and prev_clock_wall is not None and frame.source == SOURCE_LIVE
                    and prev_clock.source == SOURCE_LIVE and frame.arrival_ms >= prev_clock.arrival_ms):
                wall = max(wall, prev_clock_wall + 20)
            prev_clock, prev_clock_wall = frame, wall
            self.frames += 1
            if prev is not None and prev_wall is not None:
                same_stream = frame.stream_id == prev.stream_id and frame.source == prev.source
                backwards = frame.arrival_ms < prev.arrival_ms
                elapsed = wall - prev_wall
                distance = (frame.packet_id - prev.last_packet_id) & 0xFFFF
                if not same_stream or backwards or elapsed > 2_000 or elapsed < 0:
                    decoder = opus.Decoder()
                elif frame.source == SOURCE_LIVE and 1 < distance <= 32_768 and elapsed >= 40:
                    missing = min(elapsed // 20 - 1, distance - 1)
                    for index in range(1, missing + 1):
                        self.concealed += 1
                        wall_c = prev_wall + index * 20
                        if self._is_masked(wall_c):   # concealment can replay speech from a forgotten range
                            decoder = opus.Decoder()
                            yield DecodedFrame(wall_c, np.zeros(opus.FRAME_SAMPLES, dtype=np.int16), concealed=True)
                        else:
                            yield DecodedFrame(wall_c, decoder.decode(None), concealed=True)
            masked = self._is_masked(wall)
            try:
                if masked or frame.opus == SILENCE_PACKET:
                    decoder = opus.Decoder()
                if masked:
                    samples = np.zeros(opus.FRAME_SAMPLES, dtype=np.int16)
                else:
                    samples = decoder.decode(frame.opus)
            except opus.OpusError:
                self.undecodable += 1
                samples = decoder.decode(None)
            yield DecodedFrame(wall, samples)
            prev, prev_wall = frame, wall


def write(fileobj: BinaryIO, start_unix_ms: int, frames: list[Frame] | Iterator[Frame]) -> None:
    """Writes a capture file as CaptureStore does (tests and benchmark audio only)."""
    fileobj.write(MAGIC + struct.pack('<HB', VERSION, CODEC_OMI_OPUS) + struct.pack('<Q', start_unix_ms))
    for f in frames:
        fileobj.write(RECORD_HEADER.pack(f.arrival_ms, f.packet_id, f.last_packet_id, f.stream_id, f.source, len(f.opus)))
        fileobj.write(f.opus)
