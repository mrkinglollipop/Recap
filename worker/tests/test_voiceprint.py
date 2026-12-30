"""The phone's fingerprint front end and span procedure (recap_worker/voiceprint.py), without models.

What the network does with these features is checked against the phone's Core ML files by
worker/voice_parity.py (results in worker/README.md, "Phone parity").
"""
import numpy as np
import pytest

from recap_worker import voiceprint as vp


def speechlike(seconds: float, seed: int = 0) -> np.ndarray:
    rng = np.random.default_rng(seed)
    t = np.arange(int(seconds * vp.SAMPLE_RATE)) / vp.SAMPLE_RATE
    voiced = np.sin(2 * np.pi * 140 * t) + 0.5 * np.sin(2 * np.pi * 280 * t) + 0.3 * np.sin(2 * np.pi * 2300 * t)
    envelope = 0.5 + 0.5 * np.sin(2 * np.pi * 3 * t) ** 2
    return (0.1 * voiced * envelope + 0.01 * rng.standard_normal(len(t))).astype(np.float32)


def test_window_gives_998_frames_of_80_bands_centred_per_band():
    f = vp.fbank(vp.tiled(speechlike(4.0)))
    assert f.shape == (vp.FRAMES, vp.MEL_BINS) == (998, 80)
    assert np.abs(f.mean(axis=0)).max() < 1e-4


def test_features_do_not_follow_loudness():
    # The class of bug the worker had before (fingerprints moved with level): a gain is a constant
    # per band in log-mel, which the per-window mean removes.
    x = vp.tiled(speechlike(6.0))
    loud, quiet = vp.fbank(x), vp.fbank(x * np.float32(0.05))
    assert np.abs(loud - quiet).max() < 1e-3


def test_digital_silence_is_left_out_of_the_mean():
    x = vp.tiled(speechlike(10.0))
    x[60_000:100_000] = 0
    silent = vp.silent_frames(x)
    assert silent.any() and not silent.all()
    f = vp.fbank(x)
    assert np.abs(f[~silent].mean(axis=0)).max() < 1e-4      # SilenceAwareFbank: mean over voiced frames
    assert np.abs(f.mean(axis=0)).max() > 0.1                 # not the plain mean


def test_silent_frames_are_exact_zeros_only():
    x = np.zeros(vp.WINDOW_SAMPLES, np.float32)
    x[400 * 3] = 1e-9                                         # one tiny sample: frames covering it are not silent
    silent = vp.silent_frames(x)
    covering = [i for i in range(vp.FRAMES) if i * 160 <= 1200 < i * 160 + 400]
    assert not silent[covering].any()
    assert silent[[i for i in range(vp.FRAMES) if i not in covering]].all()


@pytest.mark.parametrize('count, expected', [
    (16_000, [(0, 16_000)]),
    (160_000, [(0, 160_000)]),
    (160_001, [(0, 80_000), (80_000, 160_001)]),
    (400_000, [(0, 133_333), (133_333, 266_666), (266_666, 400_000)]),
    (0, []),
])
def test_spans_split_into_the_fewest_equal_pieces_of_at_most_ten_seconds(count, expected):
    assert vp.span_pieces(count) == expected


def test_a_short_piece_is_repeated_to_fill_the_window():
    piece = np.arange(1, 70_001, dtype=np.float32)
    w = vp.tiled(piece)
    assert len(w) == vp.WINDOW_SAMPLES
    assert np.array_equal(w[:70_000], piece) and np.array_equal(w[70_000:140_000], piece)
    assert np.array_equal(w[140_000:], piece[:20_000])


def test_window_length_is_enforced():
    with pytest.raises(ValueError):
        vp.fbank(np.zeros(1000, np.float32))


def test_mel_filters_span_20_hz_to_nyquist():
    banks = vp.mel_banks()
    assert banks.shape == (80, 257)
    assert not banks[:, 256].any()                            # Kaldi pads the Nyquist bin with zero
    assert np.nonzero(banks[0])[0].min() == 1                 # first band starts just above 20 Hz (bin 0.64)
    assert np.nonzero(banks[-1])[0].max() == 255              # last band reaches 8 kHz (sherpa's would stop at 7.6)
    assert banks.max() <= 1.0
