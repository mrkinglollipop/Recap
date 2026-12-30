"""The phone's capture format, decoded as Core/Transcribe/SegmentAudio.swift decodes it."""
import io
import struct
from pathlib import Path

import numpy as np
import pytest

from recap_worker import opus, opuslog
from recap_worker.audio import AudioSource

try:
    opus.lib()
except opus.OpusError:  # pragma: no cover - the image installs libopus0
    pytest.skip('libopus not installed', allow_module_level=True)

START = 1_790_000_000_000
REPO = Path(__file__).resolve().parents[2]


def tone_packets(n, freq=440.0):
    enc = opus.Encoder()
    t = np.arange(n * opus.FRAME_SAMPLES) / 16_000
    pcm = (0.3 * np.sin(2 * np.pi * freq * t) * 32767).astype(np.int16)
    return [enc.encode(pcm[i * 320:(i + 1) * 320]) for i in range(n)]


def capture(frames, start=START):
    buf = io.BytesIO()
    opuslog.write(buf, start, frames)
    return buf.getvalue()


def live(packets, start=START, step=20, stream=1):
    return [opuslog.Frame(start + i * step, i & 0xFFFF, i & 0xFFFF, stream, opuslog.SOURCE_LIVE, p)
            for i, p in enumerate(packets)]


def decode(data, masked=None):
    reader = opuslog.CaptureFileReader(io.BytesIO(data))
    dec = opuslog.SegmentAudioReader(reader, masked)
    return reader, dec, list(dec)


def test_header_round_trip_and_bad_header_rejected():
    data = capture(live(tone_packets(5)))
    reader, dec, frames = decode(data)
    assert reader.start_unix_ms == START and len(frames) == 5 and dec.frames == 5
    assert [f.wall_ms - START for f in frames] == [0, 20, 40, 60, 80]
    for bad in (b'RCAPOPUX' + data[8:], data[:8] + struct.pack('<H', 2) + data[10:], data[:10] + b'\x14' + data[11:]):
        with pytest.raises(opuslog.CaptureFormatError):
            opuslog.CaptureFileReader(io.BytesIO(bad))


def test_truncated_final_record_ends_cleanly():
    packets = tone_packets(5)
    data = capture(live(packets))
    for cut in (3, len(packets[-1]) + 10):  # inside the last payload, inside the last record header
        reader, _, frames = decode(data[:-cut])
        assert len(frames) == 4 and reader.truncated


def test_invalid_record_raises():
    data = bytearray(capture(live(tone_packets(2))))
    data[opuslog.HEADER_SIZE + 20] = 7  # source byte of the first record
    with pytest.raises(opuslog.CaptureFormatError):
        decode(bytes(data))


def test_lost_packets_are_concealed_like_the_phone():
    packets = tone_packets(6)
    # ids 0,1,2 then 5,6,7: two notifications lost, arriving 60 ms later than the last.
    frames = live(packets[:3]) + [opuslog.Frame(START + 100 + i * 20, 5 + i, 5 + i, 1, opuslog.SOURCE_LIVE, p)
                                  for i, p in enumerate(packets[3:])]
    _, dec, out = decode(capture(frames))
    assert dec.concealed == 2
    assert [f.wall_ms - START for f in out] == [0, 20, 40, 60, 80, 100, 120, 140]
    assert [f.concealed for f in out] == [False] * 3 + [True] * 2 + [False] * 3


def test_concealment_is_bounded_by_elapsed_time():
    packets = tone_packets(2)
    # An id jump of 10 but only 40 ms elapsed: one concealed frame, never nine.
    frames = [opuslog.Frame(START, 0, 0, 1, 0, packets[0]), opuslog.Frame(START + 40, 10, 10, 1, 0, packets[1])]
    _, dec, out = decode(capture(frames))
    assert dec.concealed == 1 and len(out) == 3


def test_no_concealment_across_streams_or_long_gaps():
    packets = tone_packets(3)
    frames = [opuslog.Frame(START, 0, 0, 1, 0, packets[0]),
              opuslog.Frame(START + 100, 5, 5, 2, 0, packets[1]),      # new stream
              opuslog.Frame(START + 5_000, 9, 9, 2, 0, packets[2])]    # more than 2 s later
    _, dec, out = decode(capture(frames))
    assert dec.concealed == 0 and len(out) == 3


def test_live_wall_clock_spaces_bunched_arrivals():
    packets = tone_packets(4)
    frames = [opuslog.Frame(START, i, i, 1, 0, p) for i, p in enumerate(packets)]  # one arrival time
    _, _, out = decode(capture(frames))
    assert [f.wall_ms - START for f in out] == [0, 20, 40, 60]


def test_masked_range_is_zeros_and_silence_packet_resets():
    packets = tone_packets(10)
    packets[5] = opuslog.SILENCE_PACKET
    _, _, out = decode(capture(live(packets)), masked=[(START + 40, START + 100)])
    assert all(not f.samples.any() for f in out[2:5])
    assert out[1].samples.any() and out[6].samples.any()
    assert np.abs(out[5].samples.astype(int)).max() < 50  # explicit silence, clean decoder history


def test_undecodable_packet_is_concealed_and_counted():
    packets = tone_packets(3)
    packets[1] = bytes([0x00, 0, 0, 0])  # TOC says 10 ms: rejected, as OpusDecoder.swift rejects it
    _, dec, out = decode(capture(live(packets)))
    assert dec.undecodable == 1 and len(out) == 3


def test_timeline_fills_gaps_with_silence(tmp_path):
    packets = tone_packets(4)
    frames = live(packets[:2]) + [opuslog.Frame(START + 3_040 + i * 20, 2 + i, 2 + i, 1, 0, p)
                                  for i, p in enumerate(packets[2:])]
    path = tmp_path / 'a.opuslog'
    path.write_bytes(capture(frames))
    src = AudioSource(path)
    audio = np.concatenate(list(src.blocks()))
    assert len(audio) == (3_040 + 40) * 16
    assert src.info.format == 'opuslog' and src.info.start_unix_ms == START
    assert abs(src.info.silence_filled_seconds - 3.0) < 1e-6
    assert not audio[40 * 16:3_040 * 16].any()


def test_timeline_caps_a_damaged_gap(tmp_path):
    packets = tone_packets(4)
    frames = [opuslog.Frame(START, 0, 0, 1, 0, packets[0])]
    frames += [opuslog.Frame(START + 86_400_000 + i * 20, i + 1, i + 1, 1, 0, packet)
               for i, packet in enumerate(packets[1:])]
    path = tmp_path / 'a.opuslog'
    path.write_bytes(capture(frames))
    src = AudioSource(path)
    total = sum(len(b) for b in src.blocks())
    assert src.info.gaps_truncated == 1 and total == 60 * 16_000 + 4 * 320


def test_blocks_are_bounded(tmp_path):
    path = tmp_path / 'a.opuslog'
    path.write_bytes(capture(live(tone_packets(500))))
    assert max(len(b) for b in AudioSource(path).blocks()) <= 16_000


def test_the_apps_bundled_capture_file_decodes():
    """App/Resources/SyntheticSoak.opuslog: a capture file shipped in the app (68,406 frames)."""
    path = REPO / 'App' / 'Resources' / 'SyntheticSoak.opuslog'
    if not path.is_file():
        pytest.skip('app resources not in this checkout')
    src = AudioSource(path)
    total = sum(len(b) for b in src.blocks())
    assert src.info.frames == 68_406 and src.info.undecodable_frames == 0
    assert total >= 68_406 * 320
