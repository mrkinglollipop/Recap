"""SRV-BRK: the server marks speech and quiet the way the phone's boundary reader does (`ConversationAudioSignals`), so
the phone can read the marks instead of decoding audio. `Tests/Fixtures/boundary-activity.json` is shared with the
phone's `ConversationBoundarySignalsTests`, which decodes the same recording and must produce the same runs."""
import json
from array import array
from pathlib import Path

import pytest

from recap_server.processing import opuslog as o
from recap_server.processing import result

ROOT = Path(__file__).resolve().parents[2]
FIXTURE = ROOT / 'Tests/Fixtures'


def segment(levels, walls=None, last=None, undecodable=0, invalid_tail=False):
    pcm = array('h')
    for level in levels:
        pcm.extend([level, -level] * 160)
    walls = array('q', walls or [1_000 + 20 * i for i in range(len(levels))])
    return o.DecodedSegment(walls[0], o.CV1_CODEC, pcm, walls, undecodable_packets=undecodable, invalid_tail=invalid_tail,
                            group_last=bytearray(last or [1] * len(levels)))


def test_the_shared_fixture_gives_the_runs_the_phone_test_expects():
    seg = o.decode((FIXTURE / 'boundary-activity.opuslog').read_bytes())
    assert result.speech_activity(seg) == json.loads((FIXTURE / 'boundary-activity.json').read_text())


def test_the_threshold_is_the_phones_exactly():
    # RMS 200 is speech, 199 is not (sqrt(energy) >= 200).
    assert result.speech_activity(segment([200, 199])) == [{'start_ms': 1_000, 'speech': True, 'frames': [1, 1]}]


def test_concealment_frames_are_not_observed_so_they_break_a_block():
    seg = segment([500, 500, 500], last=[1, 0, 1])
    assert result.speech_activity(seg) == [{'start_ms': 1_000, 'speech': True, 'frames': [1]},
                                           {'start_ms': 1_040, 'speech': True, 'frames': [1]}]


def test_a_time_gap_starts_a_new_block_and_equal_neighbours_merge():
    seg = segment([0, 0, 900, 0], walls=[1_000, 1_020, 1_040, 5_000])
    assert result.speech_activity(seg) == [{'start_ms': 1_000, 'speech': False, 'frames': [2, 1]},
                                           {'start_ms': 5_000, 'speech': False, 'frames': [1]}]


def test_any_undecodable_packet_gives_no_evidence_as_on_the_phone():
    assert result.speech_activity(segment([900, 900], undecodable=1)) == []
    assert result.speech_activity(segment([900, 900], invalid_tail=True)) == []


def test_backwards_walls_give_overlapping_blocks_that_still_validate():
    # A ring record after a live burst can step back in time; the phone keeps such runs too and sorts them.
    seg = segment([900, 900, 0], walls=[1_000, 1_020, 1_010])
    blocks = result.speech_activity(seg)
    assert blocks == [{'start_ms': 1_000, 'speech': True, 'frames': [2]},
                      {'start_ms': 1_010, 'speech': False, 'frames': [1]}]
    result.validate({'format': 1, 'start_ms': 1_000, 'consumed_through_ms': 1_040, 'pieces': [], 'batches': [],
                     'activity': blocks})


def test_validate_refuses_malformed_blocks():
    body = {'format': 1, 'start_ms': 0, 'consumed_through_ms': 10, 'pieces': [], 'batches': []}
    result.validate({**body, 'activity': [{'start_ms': 0, 'speech': True, 'frames': [2]},
                                          {'start_ms': 40, 'speech': False, 'frames': [1]}]})
    with pytest.raises(ValueError):
        result.validate({**body, 'activity': [{'start_ms': 0, 'speech': True, 'frames': [0]}]})
    with pytest.raises(ValueError):
        result.validate({**body, 'activity': [{'start_ms': 0, 'speech': True, 'frames': []}]})
