"""The server's `.opuslog` reader against the phone's own test vectors (contract 3.2).

Each wall-time vector below is copied from a phone test, named beside it, so a change on either side shows up as a
failing test on that side. Real Opus packets come from `Tests/Fixtures/known-speech.frames` (the firmware's encoder
settings) and are decoded with libopus.
"""
import math
import struct
from array import array
from pathlib import Path

import pytest

from recap_server.processing import opuslog as o

ROOT = Path(__file__).resolve().parents[2]


def packets():
    raw = (ROOT / 'Tests/Fixtures/known-speech.frames').read_bytes()
    out, i = [], 0
    while i < len(raw):
        n = struct.unpack_from('<H', raw, i)[0]
        out.append(raw[i + 2:i + 2 + n])
        i += 2 + n
    return out


PACKETS = packets()
SPEECH = PACKETS[40]  # inside the spoken sentence


def live(arrival, packet_id, stream=0, opus=SPEECH, last=None):
    return o.Record(arrival, packet_id, packet_id if last is None else last, stream, o.SOURCE_LIVE, opus)


def ring(arrival, packet_id, stream=0, opus=SPEECH):
    return o.Record(arrival, packet_id, packet_id, stream, o.SOURCE_RING, opus)


def walls(records, start=None, **kwargs):
    data = o.encode_file(records[0].arrival_ms if start is None else start, records)
    reader = o.SegmentAudioReader(data, **kwargs)
    out = []
    while (group := reader.next_group()) is not None:
        out += [f.wall_ms for f in group]
    return out


def rms(samples):
    return math.sqrt(sum(s * s for s in samples) / len(samples))


def test_fixture_packets_are_cv1_20ms_frames():
    assert len(PACKETS) == 226
    assert {o.toc_sample_count(p) for p in PACKETS} == {320}
    assert o.toc_sample_count(o.SILENCE_PACKET) == 320


def test_loss_concealment_and_timestamp_discontinuity():
    # TranscriptionTests.testLossConcealmentAndTimestampDiscontinuity: the third record is 180 s later, so the phone's
    # store rotates to a second file; walls are read across both files.
    times = [2_000_000, 2_000_060, 2_180_000]
    records = [live(t, i * 3, stream=7) for i, t in enumerate(times)]
    assert walls(records[:2]) + walls(records[2:]) == [2_000_000, 2_000_020, 2_000_040, 2_000_060, 2_180_000]
    # Inside one file the long gap resets the decoder and conceals nothing: the same walls.
    assert walls(records) == [2_000_000, 2_000_020, 2_000_040, 2_000_060, 2_180_000]


def test_a_missing_notification_is_concealed_not_silenced():
    # TranscriptionAudioTests.testNotificationFragmentCountIsNotLostFrameCount: packet 25 of 50 missing.
    records = [live(100_000 + i * 20, i, opus=PACKETS[i + 20]) for i in range(50) if i != 25]
    reader = o.SegmentAudioReader(o.encode_file(100_000, records))
    decoded = []
    while (group := reader.next_group()) is not None:
        decoded += group
    assert len(decoded) == 50
    assert decoded[25].wall_ms == 100_500
    assert decoded[25].consumed_frames == 25
    assert rms(decoded[25].samples) > 100, 'a warm decoder must conceal loss, not insert silence'


def test_a_burst_with_one_arrival_is_spread_20ms_apart():
    # S2FixTests.testBurstWallSpanIsSilencedEvenWhenArrivalIsEarlier.
    records = [live(200_000, i) for i in range(50)]
    assert walls(records) == [200_000 + i * 20 for i in range(50)]


def test_walls_stay_ordered_across_reconnect_inside_one_file():
    # CaptureTranscriptionIntegrationTests.testWallsStayOrderedAcrossReconnectInsideOneLiveFile.
    origin = 1_763_820_000_000
    records = [live(origin, i, stream=1) for i in range(50)]
    records += [live(origin + 500 + i * 20, i, stream=2) for i in range(10)]
    got = walls(records)
    assert got == sorted(got)
    assert got == [origin + i * 20 for i in range(60)]


def test_skipped_payloads_still_anchor_the_fast_live_clock():
    # MirrorAudioTests.testSkippedPayloadsStillAnchorFastLivePacketClock.
    records = [live(1_000 + i * 5, i, opus=o.SILENCE_PACKET) for i in range(6)]
    assert walls(records, decode_from_ms=1_020) == [1_080, 1_100]


def test_ring_records_keep_their_arrival_and_break_the_live_chain():
    records = [live(10_000, 0), live(10_000, 1), ring(9_000, 5), ring(9_020, 6), live(10_100, 2)]
    # live, live pushed +20; ring keeps arrival; a live after a ring keeps its arrival.
    assert walls(records, start=9_000) == [10_000, 10_020, 9_000, 9_020, 10_100]


def test_import_style_ids_and_20ms_records_map_one_to_one():
    # AudioConverterTests / ImportTests: one group per record, wall = 1_000_000 + 20 n.
    records = [live(1_000_000 + n * 20, n) for n in range(30)]
    data = o.encode_file(1_000_000, records)
    reader = o.SegmentAudioReader(data)
    n = 0
    while (group := reader.next_group()) is not None:
        assert [f.wall_ms for f in group] == [1_000_000 + n * 20]
        n += 1
    assert n == 30


def test_decode_reports_the_result_numbers():
    records = [live(100_000 + i * 20, i, opus=PACKETS[i]) for i in range(len(PACKETS)) if i != 60]
    seg = o.decode(o.encode_file(100_000, records))
    assert seg.frames == len(PACKETS)
    assert seg.consumed_through_ms == 100_000 + len(PACKETS) * 20
    assert len(seg.pcm) == seg.frames * 320
    assert list(seg.walls) == [100_000 + i * 20 for i in range(len(PACKETS))]
    assert seg.start_ms == 100_000 and seg.codec == 21


def test_truncated_final_record_is_tolerated():
    records = [live(5_000 + i * 20, i) for i in range(5)]
    data = o.encode_file(5_000, records)
    whole = o.decode(data)
    cut = o.decode(data[:-3])
    assert (whole.frames, cut.frames) == (5, 4)
    assert cut.complete_byte_count == len(data) - (25 + len(SPEECH))
    with pytest.raises(o.Truncated):
        reader = o.FileReader(data[:-3])
        while reader.next() is not None:
            pass


def test_header_is_checked_and_other_codecs_are_named():
    data = o.encode_file(5_000, [live(5_000, 0)])
    with pytest.raises(o.InvalidHeader):
        o.decode(b'RCAPOPUX' + data[8:])
    with pytest.raises(o.InvalidHeader):
        o.decode(data[:10])
    with pytest.raises(o.UnsupportedCodec) as error:
        o.decode(o.encode_file(5_000, [live(5_000, 0)], codec=22))
    assert error.value.code == 'unsupported-codec'


def test_an_invalid_record_keeps_the_readable_prefix():
    good = o.encode_file(5_000, [live(5_000 + i * 20, i) for i in range(10)])
    bad = bytearray(struct.pack('<QHHQBI', 5_200, 10, 10, 0, 255, len(SPEECH)) + SPEECH)
    seg = o.decode(good + bytes(bad))
    assert seg.frames == 10 and seg.invalid_tail
    assert seg.consumed_through_ms == 5_200
    with pytest.raises(o.AudioError):
        o.decode(o.encode_file(5_000, []) + bytes(bad))


def test_forgotten_frames_decode_as_zeros_with_a_fresh_decoder_and_unchanged_walls():
    records = [live(100_000 + i * 20, i, opus=PACKETS[i + 20]) for i in range(40)]
    data = o.encode_file(100_000, records)
    plain = o.decode(data)
    masked = o.decode(data, forgotten=[o.Range(100_200, 100_400)])
    assert list(masked.walls) == list(plain.walls)
    assert not any(masked.pcm[10 * 320:20 * 320])
    assert any(plain.pcm[10 * 320:20 * 320])
    assert masked.pcm[:10 * 320] == plain.pcm[:10 * 320]


class CountingDecoder:
    made = 0

    def __init__(self):
        CountingDecoder.made += 1
        self._real = o.OpusDecoder()

    def decode(self, packet):
        return self._real.decode(packet)


def test_decoder_resets_follow_the_phone():
    # A new stream, a backwards arrival, a gap over 2 s and the canonical silence packet each start a fresh decoder.
    records = [live(10_000, 0, stream=1), live(10_020, 1, stream=1),
               live(10_040, 0, stream=2),                 # new stream
               live(13_000, 1, stream=2),                 # gap over 2 s
               live(13_020, 2, stream=2, opus=o.SILENCE_PACKET),
               live(13_040, 3, stream=2)]
    CountingDecoder.made = 0
    walls(records, decoder_factory=CountingDecoder)
    assert CountingDecoder.made == 4


def test_an_undecodable_packet_is_concealed_once_reported_and_all_undecodable_is_audio_failure():
    bad = bytes([0x00, 0x00])  # a 10 ms TOC: not a CV1 20 ms frame, so the phone's decoder refuses it
    reports = []
    records = [live(1_000, 0), live(1_020, 1, opus=bad), live(1_040, 2, opus=bad), live(1_060, 3)]
    reader = o.SegmentAudioReader(o.encode_file(1_000, records), on_undecodable=lambda: reports.append(1))
    frames = []
    while (group := reader.next_group()) is not None:
        frames += group
    assert [f.wall_ms for f in frames] == [1_000, 1_020, 1_040, 1_060]
    assert reports == [1]
    assert all(len(f.samples) == 320 for f in frames)
    with pytest.raises(o.NoAudio):
        o.decode(o.encode_file(1_000, [live(1_000 + i * 20, i, opus=bad) for i in range(3)]))


def test_live_gaps_are_recorded_per_stream():
    reader = o.FileReader(o.encode_file(1_000, [live(1_000, 0), live(1_020, 4), live(1_040, 0, stream=9)]))
    while reader.next() is not None:
        pass
    assert reader.gaps == [o.Gap(0, 4, 3)]


def test_samples_are_int16_frames():
    seg = o.decode(o.encode_file(1_000, [live(1_000, 0)]))
    assert isinstance(seg.pcm, array) and seg.pcm.typecode == 'h' and len(seg.pcm) == 320


RING_PAYLOAD = 440  # a 444-byte pendant record after its 4-byte time


def legacy_ring_file(stream=9, first_seq=300):
    """Two pendant records in the legacy storage format: the firmware fills the first record up to a size byte for a
    frame that does not fit. The byte reaches the record's end, so the old parser keeps the stale bytes after it
    (here a 10 ms TOC) as a last frame. The
    frame it announced opens the second record. Returns the stored records and the real packets in order."""
    for start in range(len(PACKETS)):
        used, k = 0, start
        while k < len(PACKETS) and used + 1 + len(PACKETS[k]) <= RING_PAYLOAD - 1:
            used += 1 + len(PACKETS[k])
            k += 1
        need = RING_PAYLOAD - 1 - used
        follow = next((j for j in range(k, len(PACKETS)) if len(PACKETS[j]) == need), None)
        if follow is None or follow + 3 > len(PACKETS):
            continue
        first = PACKETS[start:k]
        second = [PACKETS[follow], PACKETS[follow + 1], PACKETS[follow + 2]]
        stale = bytes([0xB4]) + bytes(range(need - 1))
        assert 4 + sum(1 + len(p) for p in first + [stale]) == 444
        stored = [(first_seq, p) for p in first + [stale]] + [(first_seq + 1, p) for p in second]
        records = [ring(50_000 + i * 20, seq, stream=stream, opus=p) for i, (seq, p) in enumerate(stored)]
        return records, first + second
    raise AssertionError('no fixture packet fits the exact-fill case')


def test_a_stored_ring_boundary_marker_is_counted_not_decoded():
    records, real = legacy_ring_file()
    reports = []
    reader = o.SegmentAudioReader(o.encode_file(50_000, records), on_undecodable=lambda: reports.append(1))
    frames = []
    while (group := reader.next_group()) is not None:
        frames += group
    assert reports == []
    assert len(frames) == len(real)
    # The marker keeps its place in the frame count, so a cursor saved before the fix still names the same audio.
    assert frames[-1].consumed_frames == len(records)
    marker = len(real) - 3
    assert frames[marker].consumed_frames == marker + 2
    seg = o.decode(o.encode_file(50_000, records))
    assert seg.undecodable_packets == 0 and seg.decoded_packets == len(real) and seg.frames == len(real)


def test_a_ring_frame_that_does_not_fill_its_record_is_decoded():
    # The same frames with the marker removed: nothing is dropped, whatever the packet IDs.
    records, real = legacy_ring_file()
    kept = [r for r in records if r.opus[0] != 0xB4]
    seg = o.decode(o.encode_file(50_000, kept))
    assert seg.frames == len(real) and seg.undecodable_packets == 0
