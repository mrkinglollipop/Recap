"""The `.opuslog` reader (contract 3.2): a port of the phone's reader, line for line, so the server's wall times are the
phone's wall times.

Sources:
- `CaptureFileReader` (`Core/Storage/CaptureStore.swift:221-322`): header `RCAPOPUS` (8), version u16LE, codec u8,
  start u64LE (19 bytes); each record arrival u64LE, first and last notification id u16LE, stream u64LE, source u8
  (0 live, 1 ring), length u32LE, Opus bytes. A truncated final record is tolerated.
- `CaptureWallClock.map` (`Core/Transcribe/SegmentAudio.swift:17-29`).
- `SegmentAudioReader.nextGroup` (`SegmentAudio.swift:63-110`): decoder resets, loss concealment, the canonical
  silence packet and forgotten ranges decoded as zeros.
- `RingMarkerFilter` (`SegmentAudio.swift`): a ring record's stored boundary marker is counted, never decoded.
- `OpusDecoder` (`Core/Audio/OpusDecoder.swift`) and `OpusTOC.sampleCount` (`Core/Protocol/LiveAudio.swift:76-96`).

Everything here works on bytes already in memory (one segment, decrypted by the worker, at most 64 MiB). Nothing is
written to disk. Pure Python plus libopus through ctypes, so the API's tests can import it without the worker's
model dependencies.
"""
from __future__ import annotations

import ctypes
import ctypes.util
import struct
from array import array
from dataclasses import dataclass, field

MAGIC = b'RCAPOPUS'
VERSION = 1
CV1_CODEC = 21  # OmiGATT.cv1Codec
HEADER_BYTES = 19
RECORD_HEADER_BYTES = 25
MAX_PACKET_BYTES = 1275
SOURCE_LIVE, SOURCE_RING = 0, 1
SAMPLE_RATE = 16_000
FRAME_SAMPLES = 320
FRAME_MS = 20
SILENCE_PACKET = bytes([0xF8, 0xFF, 0xFE])  # CaptureSilence.packet


class AudioError(Exception):
    """The segment's own bytes are at fault (contract 2.4: charged to `attempts_audio`)."""

    code = 'audio-unreadable'


class InvalidHeader(AudioError):
    pass


class UnsupportedCodec(InvalidHeader):
    code = 'unsupported-codec'


class InvalidRecord(AudioError):
    pass


class Truncated(AudioError):
    pass


class NoAudio(AudioError):
    """The file holds no decodable frame at all: every packet undecodable, or no record."""


class OpusDecodeError(Exception):
    pass


class SpanExceeded(Exception):
    """The file decodes past the span its upload declared (a wall at or after `end_ms + 20`, or more frames than the
    span can hold): stopped before the PCM grows, and the job fails `clock-mismatch` (the phone's own reader would
    disagree with the manifest; contract 3.4 step 4). A small hostile file of sparse 1-byte packets would otherwise
    conceal its way to over a hundred megabytes of PCM."""


@dataclass(frozen=True)
class Record:
    arrival_ms: int
    packet_id: int
    last_packet_id: int
    stream_id: int
    source: int
    opus: bytes


@dataclass(frozen=True)
class Gap:
    after_packet_id: int
    before_packet_id: int
    missing_notifications: int


def parse_header(data) -> tuple[int, int]:
    """(codec, start_ms). The phone's reader refuses every codec but 21 as an invalid header; the server names it."""
    header = bytes(data[:HEADER_BYTES])
    if len(header) != HEADER_BYTES or header[:8] != MAGIC or struct.unpack_from('<H', header, 8)[0] != VERSION:
        raise InvalidHeader()
    codec = header[10]
    if codec != CV1_CODEC:
        raise UnsupportedCodec()
    return codec, struct.unpack_from('<Q', header, 11)[0]


class FileReader:
    """`CaptureFileReader` over bytes in memory."""

    def __init__(self, data, *, tolerate_truncated_final_record=False):
        self._data = memoryview(data)
        self.codec, self.start_ms = parse_header(self._data)
        self._tolerate = tolerate_truncated_final_record
        self._offset = HEADER_BYTES
        self.complete_byte_count = HEADER_BYTES
        self.gaps: list[Gap] = []
        self._previous: Record | None = None

    def _read(self, count):
        piece = self._data[self._offset:self._offset + count]
        self._offset += len(piece)
        return piece

    def _truncated(self):
        if not self._tolerate:
            raise Truncated()
        self._offset = self.complete_byte_count
        return None

    def next(self, minimum_payload_time=None) -> Record | None:
        metadata = self._read(RECORD_HEADER_BYTES)
        if len(metadata) == 0:
            return None
        if len(metadata) != RECORD_HEADER_BYTES:
            return self._truncated()
        size = struct.unpack_from('<I', metadata, 21)[0]
        source = metadata[20]
        if size == 0 or size > MAX_PACKET_BYTES or source not in (SOURCE_LIVE, SOURCE_RING):
            raise InvalidRecord()
        arrival = struct.unpack_from('<Q', metadata, 0)[0]
        omit = minimum_payload_time is not None and arrival < minimum_payload_time
        payload = self._read(size)
        if len(payload) != size:
            return self._truncated()
        packet_id, last_packet_id = struct.unpack_from('<HH', metadata, 8)
        stream_id = struct.unpack_from('<Q', metadata, 12)[0]
        frame = Record(arrival, packet_id, last_packet_id, stream_id, source, b'' if omit else bytes(payload))
        previous = self._previous
        if previous is not None and source == SOURCE_LIVE and previous.source == SOURCE_LIVE \
                and frame.stream_id == previous.stream_id:
            distance = (frame.packet_id - previous.last_packet_id) & 0xFFFF
            if 1 < distance <= 32_768:
                self.gaps.append(Gap(previous.last_packet_id, frame.packet_id, distance - 1))
        self.complete_byte_count = self._offset
        self._previous = frame
        return frame


class WallClock:
    """`CaptureWallClock`: the wall chain includes every physical record, including ones later skipped."""

    def __init__(self):
        self._previous: Record | None = None
        self._previous_wall: int | None = None

    def map(self, frame: Record) -> int:
        wall = frame.arrival_ms
        previous = self._previous
        if previous is not None and self._previous_wall is not None and frame.source == SOURCE_LIVE \
                and previous.source == SOURCE_LIVE and frame.arrival_ms >= previous.arrival_ms:
            wall = max(wall, self._previous_wall + FRAME_MS)
        self._previous, self._previous_wall = frame, wall
        return wall


def toc_sample_count(packet: bytes, sample_rate: int = SAMPLE_RATE) -> int:
    """`OpusTOC.sampleCount`."""
    if not packet or sample_rate <= 0:
        raise OpusDecodeError('empty')
    toc = packet[0]
    config = toc >> 3
    if config >= 16:
        microseconds = 2_500 << (config & 3)
    elif config >= 12:
        microseconds = 10_000 << (config & 1)
    else:
        microseconds = (10_000, 20_000, 40_000, 60_000)[config & 3]
    if toc & 3 == 0:
        count = 1
    elif toc & 3 in (1, 2):
        count = 2
    else:
        if len(packet) < 2:
            raise OpusDecodeError('truncated')
        count = packet[1] & 0x3F
    if count <= 0 or microseconds * count > 120_000:
        raise OpusDecodeError('invalid')
    return sample_rate * microseconds * count // 1_000_000


_LIB = None


def _libopus():
    global _LIB
    if _LIB is None:
        name = ctypes.util.find_library('opus') or 'libopus.so.0'
        lib = ctypes.CDLL(name)
        lib.opus_decoder_create.argtypes = [ctypes.c_int32, ctypes.c_int, ctypes.POINTER(ctypes.c_int)]
        lib.opus_decoder_create.restype = ctypes.c_void_p
        lib.opus_decoder_destroy.argtypes = [ctypes.c_void_p]
        lib.opus_decoder_destroy.restype = None
        lib.opus_decode.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_int32,
                                    ctypes.POINTER(ctypes.c_int16), ctypes.c_int, ctypes.c_int]
        lib.opus_decode.restype = ctypes.c_int
        _LIB = lib
    return _LIB


class OpusDecoder:
    """`OpusDecoder`: one 16 kHz mono stream, 20 ms frames. `decode(None)` asks libopus to conceal one lost frame."""

    def __init__(self):
        lib = _libopus()
        error = ctypes.c_int(0)
        state = lib.opus_decoder_create(SAMPLE_RATE, 1, ctypes.byref(error))
        if not state or error.value != 0:
            raise OpusDecodeError('create')
        self._lib, self._state = lib, state
        self._pcm = (ctypes.c_int16 * FRAME_SAMPLES)()

    def __del__(self):
        state, self._state = getattr(self, '_state', None), None
        if state:
            self._lib.opus_decoder_destroy(state)

    def decode(self, packet: bytes | None) -> array:
        if packet is not None:
            if not packet:
                raise OpusDecodeError('empty')
            if toc_sample_count(packet) != FRAME_SAMPLES:
                raise OpusDecodeError('frame size')
            decoded = self._lib.opus_decode(self._state, packet, len(packet), self._pcm, FRAME_SAMPLES, 0)
        else:
            decoded = self._lib.opus_decode(self._state, None, 0, self._pcm, FRAME_SAMPLES, 0)
        if decoded != FRAME_SAMPLES:
            raise OpusDecodeError('decode')
        out = array('h')
        out.frombytes(bytes(self._pcm))
        return out


@dataclass(frozen=True)
class Range:
    """A forgotten range in wall ms, `[start_ms, end_ms)`; `ForgottenRange.overlaps`."""

    start_ms: int
    end_ms: int

    def overlaps(self, start: int, end: int) -> bool:
        return self.start_ms < end and self.end_ms > start


@dataclass(frozen=True)
class Frame:
    samples: array
    wall_ms: int
    consumed_frames: int


RING_RECORD_PAYLOAD_BYTES = 440  # RingRecord.payloadBytes: a 444-byte pendant record after its 4-byte time


class RingMarkerFilter:
    """`RingMarkerFilter`: the stored ring frame that brings its record's frames and size bytes to exactly 440 bytes is
    a firmware boundary marker a pre-2026-11-24 phone kept as a frame. It is counted but never decoded."""

    def __init__(self):
        self._stream = None
        self._packet = 0
        self._used = 0

    def is_marker(self, frame: Record) -> bool:
        if frame.source != SOURCE_RING or not frame.opus:
            self._stream, self._used = None, 0
            return False
        entry = 1 + len(frame.opus)
        if self._stream == frame.stream_id and self._packet == frame.packet_id \
                and self._used + entry <= RING_RECORD_PAYLOAD_BYTES:
            self._used += entry
        else:
            self._stream, self._packet, self._used = frame.stream_id, frame.packet_id, entry
        return self._used == RING_RECORD_PAYLOAD_BYTES


class SegmentAudioReader:
    """`SegmentAudioReader.nextGroup`, ported line for line. `decoder_factory` is a seam for tests only."""

    def __init__(self, data, *, masked_ranges=(), decode_from_ms=None, on_undecodable=None,
                 decoder_factory=OpusDecoder):
        self._reader = FileReader(data, tolerate_truncated_final_record=True)
        self.start_ms = self._reader.start_ms
        self.codec = self._reader.codec
        self._factory = decoder_factory
        self._decoder = decoder_factory()
        self._previous: Record | None = None
        self._previous_wall: int | None = None
        self._count = 0
        self._clock = WallClock()
        self._ring_markers = RingMarkerFilter()
        self._masked = tuple(masked_ranges)
        self._decode_from = decode_from_ms
        self._on_undecodable = on_undecodable
        self._reported_undecodable = False
        self.decoded_packets = 0
        self.undecodable_packets = 0

    @property
    def complete_byte_count(self):
        return self._reader.complete_byte_count

    def next_group(self) -> list[Frame] | None:
        pending: list[Frame] = []
        while True:
            candidate = self._reader.next(self._decode_from)
            if candidate is None:
                return None
            candidate_wall = self._clock.map(candidate)
            frame = candidate
            if self._ring_markers.is_marker(candidate):
                self._count += 1
                continue
            if frame.opus:
                wall = candidate_wall
                break
        self._count += 1
        old, old_wall = self._previous, self._previous_wall
        if old is not None and old_wall is not None:
            same_stream = frame.stream_id == old.stream_id and frame.source == old.source
            backwards = frame.arrival_ms < old.arrival_ms
            elapsed = wall - old_wall
            distance = (frame.packet_id - old.last_packet_id) & 0xFFFF
            if not same_stream or backwards or elapsed > 2_000 or elapsed < 0:
                self._decoder = self._factory()
            elif frame.source == SOURCE_LIVE and 1 < distance <= 32_768 and elapsed >= 40:
                missing = min(elapsed // FRAME_MS - 1, distance - 1)
                for index in range(1, missing + 1):
                    pending.append(Frame(self._decoder.decode(None), old_wall + index * FRAME_MS, self._count - 1))
        masked = any(r.overlaps(wall, wall + FRAME_MS) for r in self._masked)
        try:
            if masked or frame.opus == SILENCE_PACKET:
                self._decoder = self._factory()
            if masked:
                samples = array('h', bytes(2 * FRAME_SAMPLES))
            else:
                samples = self._decoder.decode(frame.opus)
                self.decoded_packets += 1
        except OpusDecodeError:
            self.undecodable_packets += 1
            if not self._reported_undecodable:
                if self._on_undecodable is not None:
                    self._on_undecodable()
                self._reported_undecodable = True
            samples = self._decoder.decode(None)
        pending.append(Frame(samples, wall, self._count))
        self._previous, self._previous_wall = frame, wall
        return pending


@dataclass
class DecodedSegment:
    """One segment decoded to 16 kHz mono: `pcm` holds `len(walls)` frames of 320 samples; `walls[i]` is frame i's
    wall ms. `consumed_through_ms` and `frames` are the values a result carries (contract 3.2)."""

    start_ms: int
    codec: int
    pcm: array = field(repr=False)
    walls: array = field(repr=False)
    complete_byte_count: int = 0
    invalid_tail: bool = False
    decoded_packets: int = 0
    undecodable_packets: int = 0
    # 1 where the frame is its group's last (a decoded packet), 0 for concealment frames added before it. The phone's
    # boundary reader (`ConversationAudioSignals.decode`) looks only at each group's last frame.
    group_last: bytearray = field(default_factory=bytearray, repr=False)

    @property
    def frames(self) -> int:
        return len(self.walls)

    @property
    def consumed_through_ms(self) -> int:
        return self.walls[-1] + FRAME_MS if len(self.walls) else self.start_ms


def frame_budget(start_ms: int, end_ms: int) -> int:
    """The most frames a segment declared as `[start_ms, end_ms)` may decode to: twice its span, plus slack."""
    return 2 * max(0, end_ms - start_ms) // FRAME_MS + 50


def decode(data, *, forgotten=(), decoder_factory=OpusDecoder, start_ms=None, end_ms=None) -> DecodedSegment:
    """Every frame of a closed segment. An invalid record keeps the readable prefix, as the phone does for a closed
    file (`TranscriptionCoordinator.process`, `SpeakerDiarizationPass.diarize`). Raises `AudioError` when the header
    is bad or nothing at all is readable or decodable. With the upload's `start_ms` and `end_ms` (the worker always
    passes them), raises `SpanExceeded` before any frame past the span, or past `frame_budget`, reaches the PCM."""
    reader = SegmentAudioReader(data, masked_ranges=forgotten, decoder_factory=decoder_factory)
    pcm, walls = array('h'), array('q')
    group_last = bytearray()
    bounded = start_ms is not None and end_ms is not None
    budget = frame_budget(start_ms, end_ms) if bounded else None
    invalid_tail = False
    while True:
        try:
            group = reader.next_group()
        except InvalidRecord:
            invalid_tail = True
            break
        if group is None:
            break
        for index, frame in enumerate(group):
            if bounded and (frame.wall_ms >= end_ms + FRAME_MS or len(walls) >= budget):
                raise SpanExceeded()
            pcm.extend(frame.samples)
            walls.append(frame.wall_ms)
            group_last.append(1 if index == len(group) - 1 else 0)
    if not walls:
        raise InvalidRecord() if invalid_tail else NoAudio()
    if reader.decoded_packets == 0 and reader.undecodable_packets > 0:
        raise NoAudio()  # every packet undecodable (contract 2.4)
    return DecodedSegment(reader.start_ms, reader.codec, pcm, walls, reader.complete_byte_count, invalid_tail,
                          reader.decoded_packets, reader.undecodable_packets, group_last)


def encode_file(start_ms: int, records, codec: int = CV1_CODEC) -> bytes:
    """The phone's file format for `records` (`CaptureStore.append`'s bytes). Used by tests and fixtures."""
    out = bytearray(MAGIC + struct.pack('<HBQ', VERSION, codec, start_ms))
    for r in records:
        out += struct.pack('<QHHQBI', r.arrival_ms, r.packet_id, r.last_packet_id, r.stream_id, r.source, len(r.opus))
        out += r.opus
    return bytes(out)
