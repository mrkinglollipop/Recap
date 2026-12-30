"""The phone's speaker grouping (recap_worker/grouping.py): clustering and turn rebuilding, without models."""
import numpy as np

from recap_worker import grouping as g


def unit(a):
    return a / np.linalg.norm(a, axis=-1, keepdims=True)


def voices(rng, centres, per, spread):
    x = np.concatenate([c + spread * rng.standard_normal((per, len(c))) for c in centres])
    return unit(x), np.repeat(np.arange(len(centres)), per)


def same_partition(a, b):
    return all((a[i] == a[j]) == (b[i] == b[j]) for i in range(len(a)) for j in range(len(a)))


def test_ahc_separates_distinct_voices_and_keeps_one_voice_together():
    rng = np.random.default_rng(1)
    centres = unit(rng.standard_normal((3, 256)))
    x, truth = voices(rng, centres, 12, 0.02)
    assert same_partition(g.ahc(x), truth)
    one, _ = voices(rng, centres[:1], 20, 0.02)
    assert len(set(g.ahc(one))) == 1


def test_ahc_cut_follows_the_threshold():
    a = np.array([[1.0, 0.0], [np.cos(0.5), np.sin(0.5)]])   # Euclidean distance 2 sin(0.25) = 0.495
    assert len(set(g.ahc(a, 0.6))) == 1
    assert len(set(g.ahc(a, 0.4))) == 2


def test_vbx_keeps_separate_speakers_and_merges_a_split_one():
    rng = np.random.default_rng(2)
    phi = np.linspace(4.0, 0.5, 16)
    centres = 3.0 * rng.standard_normal((2, 16))
    x = np.concatenate([c + rng.standard_normal((30, 16)) for c in centres])
    gamma, pi = g.vbx(x, phi, np.repeat([0, 1], 30))
    assert (gamma[:30].argmax(1) == gamma[:30].argmax(1)[0]).all()
    assert (gamma[30:].argmax(1) != gamma[0].argmax()).all()
    split = np.array([0, 1] * 15 + [2] * 30)                   # first speaker started as two clusters
    gamma, pi = g.vbx(x, phi, split)
    assert (pi > 1e-7).sum() == 2


def test_a_windows_speakers_get_distinct_centroids():
    scores = np.array([[0.9, 0.8], [0.85, 0.1], [0.2, 0.3]])
    assert g.assign_distinct(scores) == [1, 0, -1]             # best total, one row left without a centroid


def test_interpolation_rows_sum_to_one_and_keep_the_ends():
    m = g.interpolation(589, 125)
    assert np.allclose(m.sum(1), 1.0)
    assert m[0, 0] == 1.0 and m[-1, -1] == 1.0


def test_turns_are_rebuilt_from_overlapping_windows():
    # Two windows 2 s apart; local speaker 0 of both is centroid 0, local speaker 1 of the second is 1.
    act = np.zeros((2, g.SEG_FRAMES, 3), np.float32)
    act[0, 0:300, 0] = 1                  # 0 to 5.1 s
    act[1, 0:180, 0] = 1                  # 2 to 5.1 s (same voice, seen again)
    act[1, 300:589, 1] = 1                # 7.1 to 12 s
    act[1, 240:250, 2] = 1                # 0.17 s blip of a third voice: shorter than 1 s, dropped
    analysis = {'offsets': np.array([0.0, 2.0]), 'activity': act,
                'owners': [(0, 0), (1, 0), (1, 1), (1, 2)]}
    turns = g.PhoneGrouping.reconstruct(None, analysis, 3, np.array([0, 0, 1, 2]), duration=12.0)
    labels = [t[2] for t in turns]
    assert labels == [0, 1]
    (s0, e0, _), (s1, e1, _) = turns
    assert abs(s0) < 0.02 and abs(e0 - 5.1) < 0.05
    # From 7.1 to 10 s the first window hears nobody and the second one voice: the count averages 0.5
    # and rounds to even, 0. A frame is speech where most windows covering it hear speech.
    assert abs(s1 - 10.0) < 0.05 and e1 == 12.0


def test_extra_onnx_outputs_are_a_protobuf_append():
    base = b'\x08\x07'                                         # ModelProto{ir_version: 7}
    out = g.with_outputs(base, ['343'])
    assert out.startswith(base)
    tail = out[len(base):]
    assert tail[0] == (7 << 3) | 2                             # field 7 (graph), length-delimited
    assert b'343' in tail
