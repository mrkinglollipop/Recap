"""The phone's speech front end (`Core/Audio/TranscriptionAudio.swift`) and FluidAudio 0.18.3's windows.

Expected numbers come from the Swift, not from this port: the filter is the RBJ high-pass at 80 Hz
with the two fourth-order Butterworth Q values, so at 80 Hz the cascade passes Q1 * Q2 = 1/sqrt(2)
(-3.01 dB), and away from it it follows the analog Butterworth |H| = 1/sqrt(1 + (fc/f)^8) with the
bilinear frequency warp tan(pi f / fs). The gain targets are the Swift's constants and its own tests
(`Tests/Transcribe/TranscriptionAudioTests.swift`): a 0.01 tone lands at -20 dBFS, the -1 dBFS cap is
29 205 on the Int16 scale, gain stops at +30 dB, and the loudest 1% of 20 ms frames are left out.
Window sizes are FluidAudio's ASRConstants and ChunkProcessor arithmetic.
"""
import math
from dataclasses import dataclass

import numpy as np
import pytest

from recap_worker import frontend as fe

SR = 16_000


def tone(hz=300.0, amplitude=0.25, seconds=1.0):
    t = np.arange(int(seconds * SR)) / SR
    return (amplitude * np.sin(2 * math.pi * hz * t)).astype(np.float32)


def db(x):
    x = np.asarray(x, dtype=np.float64)
    return 20 * math.log10(math.sqrt(float(np.mean(x * x))))


def analog_butterworth_db(f, fc=80.0):
    warp = math.tan(math.pi * f / SR) / math.tan(math.pi * fc / SR)
    return -10 * math.log10(1 + warp ** -8)


@pytest.mark.parametrize('hz', [20, 50, 80, 160, 300, 1000, 4000])
def test_high_pass_is_the_fourth_order_butterworth_at_80_hz(hz):
    x = tone(hz, 0.5, 3.0)
    y = fe.high_pass(x)
    steady = slice(SR, None)  # skip the start-up transient
    gain = db(y[steady]) - db(x[steady])
    assert gain == pytest.approx(analog_butterworth_db(hz), abs=0.05)
    if hz == 80:
        assert gain == pytest.approx(20 * math.log10(fe.BUTTERWORTH_Q[0] * fe.BUTTERWORTH_Q[1]), abs=0.05)


def test_high_pass_state_starts_at_zero_and_is_linear():
    impulse = np.zeros(64, dtype=np.float32)
    impulse[0] = 1.0
    h = fe.high_pass(impulse)
    # First output sample of two cascaded TDF-II biquads from zero state: b0 * b0'.
    assert h[0] == pytest.approx(fe._SECTIONS[0][0] * fe._SECTIONS[1][0], rel=1e-12)
    x = tone(300, 0.1, 0.1)
    assert np.allclose(fe.high_pass(2 * x), 2 * fe.high_pass(x), atol=1e-12)


def test_quiet_and_loud_spans_reach_minus_20_dbfs_on_the_int16_grid():
    for amplitude in (0.01, 0.8):
        out = fe.process(tone(amplitude=amplitude))
        assert db(out) == pytest.approx(fe.TARGET_DBFS, abs=0.02)
        assert np.array_equal(out * 32768, np.round(out * 32768))  # the phone hands Parakeet Int16
    quiet = tone(amplitude=0.01)
    assert np.array_equal(fe.process(quiet), fe.process(quiet))  # no gain history


def test_gain_stops_at_30_db():
    x = tone(amplitude=0.0005)  # -69 dBFS: needs 49 dB, gets 30
    assert db(fe.process(x)) == pytest.approx(db(x) + 30, abs=0.1)


def test_one_loud_sound_does_not_hold_quiet_speech_down():
    # 30 s of quiet speech-level tone with a 100 ms full-scale clap: the old -1 dBFS peak cap allowed
    # only +1 dB; leaving the loudest frames out lets the quiet part reach the target.
    x = tone(amplitude=0.005, seconds=30)
    x[15 * SR:15 * SR + 1600] = 0.99 * np.sign(np.sin(np.arange(1600)))
    out = fe.process(x)
    assert db(out[:14 * SR]) == pytest.approx(fe.TARGET_DBFS, abs=0.5)
    assert np.abs(out).max() <= 29_205 / 32768  # the clap is rounded off under -1 dBFS


def test_level_leaves_out_the_loudest_one_percent_of_frames():
    x = np.full(500 * fe.FRAME_SAMPLES, 0.01)
    x[:5 * fe.FRAME_SAMPLES] = 0.5  # exactly the 5 loudest of 500 frames
    rms, peak = fe.level(x)
    assert rms == pytest.approx(0.01) and peak == pytest.approx(0.01)
    rms, peak = fe.level(x[:99 * fe.FRAME_SAMPLES])  # under 100 frames: none left out
    assert peak == pytest.approx(0.5)


def test_limiter_is_linear_to_the_knee_and_never_passes_the_ceiling():
    knee, ceiling = 10 ** (fe.KNEE_DBFS / 20), 10 ** (fe.CEILING_DBFS / 20)
    x = np.array([0.1, -0.3, knee, 0.7, -2.0, 100.0])
    y = fe.limit(x)
    assert np.allclose(y[:3], x[:3])
    assert np.all(np.abs(y) <= ceiling) and np.all(np.diff(np.abs(y[2:])) >= 0)


def test_peak_cap_is_minus_1_dbfs():
    x = tone(amplitude=0.002, seconds=2.0)
    x[8000], x[8001] = 32767 / 32768, -1.0  # one loud frame, left out of the gain and rounded off
    out = np.abs(fe.process(x) * 32768)
    assert 29_000 < out.max() <= 29_205  # round(10^(-1/20) * 32768)
    assert db(fe.process(x)[:7000]) == pytest.approx(db(x[:7000]) + 30, abs=0.1)  # not +1 dB
    full = np.where(np.arange(SR) % 2 == 0, 32767 / 32768, -1.0).astype(np.float32)
    assert np.abs(fe.process(full) * 32768).max() <= 29_205


def test_silence_and_empty():
    assert len(fe.process(np.zeros(0, dtype=np.float32))) == 0
    assert not fe.process(np.zeros(SR, dtype=np.float32)).any()
    assert not fe.prepare_speech(np.zeros(5 * SR, dtype=np.float32)).any()


def test_batches_are_30_s_and_break_at_gaps_of_more_than_2_s():
    x = np.full(70 * SR, 0.01, dtype=np.float32)
    assert fe.batches(x) == [(0, 30 * SR), (30 * SR, 60 * SR), (60 * SR, 70 * SR)]
    x[10 * SR:13 * SR] = 0  # a 3 s gap
    assert fe.batches(x) == [(0, 10 * SR), (13 * SR, 43 * SR), (43 * SR, 70 * SR)]
    y = np.full(20 * SR, 0.01, dtype=np.float32)
    y[5 * SR:7 * SR] = 0  # exactly 2 s: the phone keeps one batch
    assert fe.batches(y) == [(0, 20 * SR)]


def test_prepare_speech_one_gain_per_batch_and_zero_runs_stay_zero():
    loud, quiet = tone(amplitude=0.5, seconds=30), tone(amplitude=0.01, seconds=30)
    out = fe.prepare_speech(np.concatenate([loud, quiet]))
    assert db(out[:30 * SR]) == pytest.approx(-20, abs=0.05)
    assert db(out[30 * SR:]) == pytest.approx(-20, abs=0.05)
    # A masked 20 ms frame inside one batch: exactly zero after, and each side gets its own gain.
    x = np.concatenate([tone(amplitude=0.5, seconds=4), np.zeros(320, np.float32), tone(amplitude=0.01, seconds=4)])
    out = fe.prepare_speech(x)
    assert not out[4 * SR:4 * SR + 320].any()
    assert db(out[:4 * SR]) == pytest.approx(-20, abs=0.05)
    assert db(out[4 * SR + 320:]) == pytest.approx(-20, abs=0.05)
    assert len(fe.prepare_speech(x)) == len(x) and out.dtype == np.float32


def test_fluidaudio_window_constants():
    assert fe.WINDOW_SAMPLES == 239_360       # 14.96 s: (240 000 - 160) floored to 1 280-sample frames
    assert fe.OVERLAP_SAMPLES == 32_000       # 2.0 s
    assert fe.STRIDE_SAMPLES == 207_360       # 12.96 s


def test_windows_short_audio_is_one_window():
    assert fe.windows(0) == []
    assert fe.windows(240_000) == [(0, 240_000)]
    assert fe.windows(5 * SR) == [(0, 5 * SR)]


def test_windows_for_a_30_s_batch_match_fluidaudio():
    # Last start 414 720 leaves 65 280 samples; FluidAudio fills the window backwards by
    # (239 360 - 65 280) // 1 280 * 1 280 = 174 080 samples of real audio.
    assert fe.windows(30 * SR) == [(0, 239_360), (207_360, 446_720), (240_640, 480_000)]


def test_windows_end_at_the_last_speech_frame():
    x = np.zeros(30 * SR, dtype=np.float32)
    x[:28 * SR] = tone(amplitude=0.1, seconds=28)
    spans = fe.windows(len(x), SR, x)
    assert spans[-1][1] == 28 * SR
    assert spans[-1][1] - spans[-1][0] <= fe.WINDOW_SAMPLES
    silent_tail = np.zeros(40 * SR, dtype=np.float32)
    silent_tail[:10 * SR] = tone(amplitude=0.1, seconds=10)  # speech ends before the third window
    assert fe.windows(len(silent_tail), SR, silent_tail) == [(0, 239_360), (207_360, 446_720)]


def test_window_starts_move_to_a_pause_within_4_s():
    x = tone(amplitude=0.1, seconds=30)
    x[11 * SR:11 * SR + 4000] = 0  # a quarter-second pause 1.96 s before the 12.96 s grid point
    spans = fe.windows(len(x), SR, x)
    second = spans[1][0]
    assert second % fe.ENCODER_FRAME == 0 and 11 * SR <= second <= 11 * SR + 4000
    assert spans[0] == (0, fe.WINDOW_SAMPLES)
    # Without a pause the start stays on the grid (a pure tone has no energy valley).
    assert fe.windows(len(x), SR, tone(amplitude=0.1, seconds=30))[1][0] == fe.STRIDE_SAMPLES


def test_windows_cover_speech_after_the_last_shifted_window():
    x = tone(amplitude=0.1, seconds=25.60)
    x[int(9.52 * SR):int(9.84 * SR)] = 0
    spans = fe.windows(len(x), SR, x)
    # The second start moves to 9.60 s, ending at 24.56 s. The next grid point
    # (25.92 s) is past EOF, but there is still speech through 25.60 s.
    assert spans[:2] == [(0, 239_360), (153_600, 392_960)]
    assert spans[-1][1] == len(x)
    assert all(b - a <= fe.WINDOW_SAMPLES for a, b in spans)
    assert all(b0 >= a1 for (_, b0), (a1, _) in zip(spans, spans[1:]))


def test_shifted_windows_do_not_add_a_silence_only_tail():
    x = tone(amplitude=0.1, seconds=25.60)
    x[int(9.52 * SR):int(9.84 * SR)] = 0
    x[int(24.56 * SR):] = 0
    assert fe.windows(len(x), SR, x) == [(0, 239_360), (153_600, 392_960)]


@pytest.mark.parametrize('seconds, expected', [
    (20, [(0, 239_360), (80_640, 320_000)]),
    (25.60, [(0, 239_360), (170_240, 409_600)]),
    (30, [(0, 239_360), (207_360, 446_720), (240_640, 480_000)]),
])
def test_already_covered_passages_keep_their_windows(seconds, expected):
    x = tone(amplitude=0.1, seconds=seconds)
    assert fe.windows(len(x), SR, x) == expected


@pytest.mark.parametrize('seconds', [15.5, 30, 61.3, 600])
def test_windows_cover_every_sample_and_stay_under_the_encoder_limit(seconds):
    n = int(seconds * SR)
    rng = np.random.default_rng(int(seconds))
    speechy = (rng.normal(size=n) * np.repeat(rng.random(n // 1600 + 1) > 0.3, 1600)[:n]).astype(np.float32)
    for spans, end in ((fe.windows(n), n), (fe.windows(n, SR, speechy), fe.speech_end(speechy))):
        assert spans[0][0] == 0 and spans[-1][1] == end
        assert all(b - a <= fe.MAX_MODEL_SAMPLES for a, b in spans)
        assert all(b0 >= a1 for (_, b0), (a1, _) in zip(spans, spans[1:]))  # neighbours overlap


@dataclass
class W:
    start: float
    end: float
    text: str


def test_stitch_keeps_the_more_central_copy_and_no_duplicates():
    spans = [(0.0, 14.96), (12.96, 27.92)]
    left = [W(1.0, 1.3, 'one'), W(13.5, 13.8, 'two'), W(14.5, 14.7, 'three'), W(14.85, 14.96, 'fo')]
    right = [W(13.52, 13.8, 'two*'), W(14.5, 14.68, 'three*'), W(14.85, 15.2, 'four'), W(20.0, 20.3, 'five')]
    out = [w.text for w in fe.stitch(spans, [left, right])]
    # 'two' sits 1.31 s from the left window's end and 0.69 s into the right: the left copy wins.
    assert out == ['one', 'two', 'three*', 'four', 'five']


def test_stitch_keeps_words_only_one_window_heard():
    spans = [(0.0, 14.96), (12.96, 27.92)]
    out = fe.stitch(spans, [[W(13.0, 13.3, 'a')], [W(13.4, 13.7, 'b')]])
    assert [w.text for w in out] == ['a', 'b']


def test_stitch_does_not_let_one_copy_erase_two_words():
    spans = [(0.0, 14.96), (12.96, 27.92)]
    left = [W(14.16, 14.36, 'not'), W(14.36, 14.56, 'now')]
    right = [W(14.24, 14.56, 'now')]
    out = fe.stitch(spans, [left, right])
    assert out == [left[0], right[0]]


def test_stitch_preserves_repeated_words_and_matches_across_three_windows():
    spans = [(0.0, 15.0), (12.0, 27.0), (13.0, 28.0)]
    first = [W(14.0, 14.2, 'go'), W(14.2, 14.4, 'go')]
    second = [W(14.0, 14.2, 'go'), W(14.2, 14.4, 'go')]
    third = [W(14.0, 14.2, 'go'), W(14.2, 14.4, 'go')]
    out = fe.stitch(spans, [first, second, third])
    assert out == second
    assert [(w.start, w.end) for w in out] == [(14.0, 14.2), (14.2, 14.4)]


def test_stitch_does_not_join_nonoverlapping_words_through_a_third_window():
    spans = [(0.0, 14.96), (12.96, 27.92), (13.04, 28.0)]
    first = W(13.20, 13.40, 'not')
    middle = W(13.29, 13.53, 'now')
    last = W(13.42, 13.62, 'now')
    out = fe.stitch(spans, [[first], [middle], [last]])
    assert out == [first, last]


def test_stitch_breaks_equal_edge_score_by_input_order():
    first = W(1.0, 1.2, 'first')
    second = W(1.0, 1.2, 'second')
    out = fe.stitch([(0.0, 2.0), (0.0, 2.0)], [[first], [second]])
    assert len(out) == 1 and out[0] is first


def test_stitch_pairs_a_broad_left_copy_with_its_closest_right_word():
    spans = [(0.0, 14.96), (12.96, 27.92)]
    left = [W(13.3, 13.62, 'one')]
    right = [W(13.3, 13.5, 'one'), W(13.5, 13.7, 'two')]
    assert fe.stitch(spans, [left, right]) == [left[0], right[1]]


def test_stitch_does_not_match_repeated_text_at_different_times():
    spans = [(0.0, 14.96), (12.96, 27.92)]
    left = [W(13.1, 13.3, 'yes'), W(13.5, 13.7, 'yes')]
    right = [W(13.1, 13.3, 'yes'), W(13.9, 14.1, 'yes')]
    assert fe.stitch(spans, [left, right]) == left + [right[1]]


def test_stitch_does_not_penalise_the_real_ends_of_audio():
    spans = [(0.0, 14.96), (12.96, 27.92)]
    out = fe.stitch(spans, [[W(0.0, 0.2, 'first')], [W(27.7, 27.92, 'last')]])
    assert [w.text for w in out] == ['first', 'last']
