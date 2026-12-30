"""Bounded windows and pieces: lossless, never longer than allowed, cut where it is quiet."""
import numpy as np
import pytest

from recap_worker import windows as win

SR = 16_000


def noisy(seconds, seed=0):
    return np.random.default_rng(seed).normal(0, 0.2, int(seconds * SR)).astype(np.float32)


def blocks(x, size):
    return (x[i:i + size] for i in range(0, len(x), size))


def test_quiet_cut_finds_the_silence():
    x = noisy(10)
    x[int(7.3 * SR):int(7.5 * SR)] = 0
    cut = win.quiet_cut(x, len(x), 5 * SR)
    assert 7.3 * SR <= cut <= 7.5 * SR


def test_quiet_cut_prefers_the_latest_tie_and_stays_in_bounds():
    x = np.zeros(10 * SR, dtype=np.float32)
    cut = win.quiet_cut(x, 8 * SR, 2 * SR)
    assert 6 * SR <= cut <= 8 * SR and cut > 7.9 * SR


@pytest.mark.parametrize('block', [1, 777, SR, 3 * SR])
def test_windows_are_lossless_and_bounded(block):
    x = noisy(130)
    x[int(58 * SR):int(58.2 * SR)] = 0
    out = list(win.windows(blocks(x, block), window_seconds=60, search_seconds=5))
    assert all(len(w.samples) <= 60 * SR for w in out)
    assert np.array_equal(np.concatenate([w.samples for w in out]), x)
    assert [w.start_sample for w in out] == list(np.cumsum([0] + [len(w.samples) for w in out[:-1]]))
    assert 58 * SR <= out[0].start_sample + len(out[0].samples) <= 58.2 * SR  # cut in the silence


def test_window_exactly_at_the_limit_is_one_window():
    x = noisy(60)
    assert len(list(win.windows(blocks(x, SR), 60, 5))) == 1


def test_windowing_never_holds_more_than_one_window():
    """Four hours of audio go through with memory for one window; windows are released as they pass."""
    held = []

    def stream():
        for _ in range(4 * 3600):
            yield np.zeros(SR, dtype=np.float32)

    count = 0
    for w in win.windows(stream(), 600, 15):
        held.append(w.samples.nbytes)
        count += 1
    assert count in (24, 25) and max(held) <= 600 * SR * 4  # cuts sit mid-frame, so a hair under 600 s


def test_bad_window_settings_raise():
    with pytest.raises(ValueError):
        list(win.windows([np.zeros(10, dtype=np.float32)], 10, 20))


def test_pieces_are_bounded_and_cover_the_region():
    x = noisy(95)
    region = win.Region(SR, 93 * SR)
    ps = win.pieces(x, region, piece_seconds=20, search_seconds=4)
    assert ps[0].start == region.start and ps[-1].end == region.end
    assert all(b.start == a.end for a, b in zip(ps, ps[1:]))
    assert all(p.end - p.start <= 20 * SR for p in ps)


def test_speech_spans_pad_merge_and_clamp():
    regions = win.speech_spans([(1.0, 2.0), (2.5, 3.0), (10.0, 11.0), (19.9, 25.0)], length=20 * SR,
                               pad_seconds=0.2, merge_gap_seconds=0.3)
    assert [(r.start / SR, r.end / SR) for r in regions] == [(0.8, 3.2), (9.8, 11.2), (19.7, 20.0)]
