"""Linking window speakers and the phone's naming rule (SpeakerStore.swift Tuning)."""
import numpy as np
import pytest

from recap_worker import speakers as voice


def vec(seed, noise=0.0, base=None):
    rng = np.random.default_rng(seed)
    v = base if base is not None else rng.normal(size=256)
    return voice.unit(v + noise * rng.normal(size=256) / 16)  # noise of norm about `noise`


def test_link_joins_the_same_voice_across_windows_and_keeps_others_apart():
    a, b = vec(1), vec(2)
    voices = [voice.WindowVoice(0, 0, vec(10, 0.3, a), 30), voice.WindowVoice(0, 1, vec(11, 0.3, b), 20),
              voice.WindowVoice(1, 0, vec(12, 0.3, b), 25), voice.WindowVoice(1, 1, vec(13, 0.3, a), 10)]
    groups = voice.link(voices)
    assert [[(m.window, m.local_id) for m in g] for g in groups] == [[(0, 0), (1, 1)], [(0, 1), (1, 0)]]


def test_link_never_merges_two_speakers_of_one_window():
    a = vec(1)
    voices = [voice.WindowVoice(0, 0, vec(10, 0.1, a), 30), voice.WindowVoice(0, 1, vec(11, 0.1, a), 30)]
    assert len(voice.link(voices)) == 2


def test_link_threshold():
    a = vec(1)
    far = voice.unit(a + 1.2 * vec(9))  # cosine around 0.6 with a
    s = voice.cosine(a, far)
    voices = [voice.WindowVoice(0, 0, a, 1), voice.WindowVoice(1, 0, far, 1)]
    assert len(voice.link(voices, threshold=s - 0.01)) == 1
    assert len(voice.link(voices, threshold=s + 0.01)) == 2


def test_weighted_mean_is_unit_and_leans_to_more_speech():
    a, b = vec(1), vec(2)
    m = voice.weighted_mean([a, b], [9, 1])
    assert abs(np.linalg.norm(m) - 1) < 1e-9
    assert voice.cosine(m, a) > voice.cosine(m, b)


def test_zero_vector_is_rejected():
    with pytest.raises(ValueError):
        voice.unit(np.zeros(256))


def profiles_with(score_a, score_b):
    """A probe and two profiles at chosen cosines from it."""
    probe = np.zeros(256)
    probe[0] = 1

    def at(score, axis):
        v = np.zeros(256)
        v[0], v[axis] = score, np.sqrt(1 - score ** 2)
        return v

    return probe, {'Ann': at(score_a, 1), 'Ben': at(score_b, 2)}


def test_naming_rule_names_above_threshold_with_margin():
    probe, profiles = profiles_with(0.70, 0.64)
    assert voice.best_match(probe, profiles)[0] == 'Ann'


def test_naming_rule_refuses_below_threshold():
    probe, profiles = profiles_with(0.59, 0.1)
    assert voice.best_match(probe, profiles)[0] is None


def test_naming_rule_refuses_without_margin():
    probe, profiles = profiles_with(0.70, 0.66)
    assert voice.best_match(probe, profiles)[0] is None


def test_naming_rule_single_profile_and_none():
    probe, profiles = profiles_with(0.61, 0.0)
    assert voice.best_match(probe, {'Ann': profiles['Ann']})[0] == 'Ann'
    assert voice.best_match(probe, {}) == (None, [])
