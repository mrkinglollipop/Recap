import numpy as np

from make_sample_audio import SR, append_utterance


def test_utterance_crossing_cutoff_is_not_added_to_audio_or_truth():
    parts = [np.ones(SR, dtype=np.float32)]
    truth = []
    pos, appended = append_utterance(
        parts, truth, 'speaker', 'words outside the audio', np.ones(SR, dtype=np.float32), SR, SR + SR // 2)

    assert not appended and pos == SR + SR // 2
    assert truth == []
    assert len(np.concatenate(parts)) == pos
    assert not parts[-1].any()
