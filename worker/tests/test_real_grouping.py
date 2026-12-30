"""Opt-in: the phone's speaker grouping with the real models. Runs only when RECAP_WORKER_MODELS names a
folder from fetch_models.py that includes the `plda` files.

    RECAP_WORKER_MODELS=/srv/recap-models python -m pytest worker/tests/test_real_grouping.py

Input: the first minute of App/Resources/SyntheticSoak.opuslog, the synthetic capture file the app ships.
"""
import os
from pathlib import Path

import numpy as np
import pytest

from recap_worker.audio import AudioSource
from recap_worker.models import LAYOUT

MODELS = os.environ.get('RECAP_WORKER_MODELS', '')
SOAK = Path(__file__).resolve().parents[2] / 'App' / 'Resources' / 'SyntheticSoak.opuslog'
pytestmark = pytest.mark.skipif(
    not (MODELS and (Path(MODELS) / LAYOUT['plda'][0] / LAYOUT['plda'][1][0]).is_file() and SOAK.is_file()),
    reason='set RECAP_WORKER_MODELS to a fetched models folder with the plda files')


@pytest.fixture(scope='module')
def minute():
    blocks = []
    for block in AudioSource(SOAK).blocks():
        blocks.append(block)
        if len(blocks) >= 60:
            break
    return np.concatenate(blocks).astype(np.float32)


@pytest.mark.parametrize('grouping', ['phone', 'pyannote'])
def test_phone_grouping_gives_turns_inside_the_audio(minute, grouping):
    from recap_worker.models import VoiceModel
    model = VoiceModel.load(MODELS, grouping=grouping)
    try:
        assert set(model.stamps) == {'segmentation', 'embedding', 'plda'}
        turns = model.turns(minute)
        assert turns
        duration = len(minute) / 16_000
        assert all(0 <= s < e <= duration + 1e-6 and e - s >= 1.0 for s, e, _ in turns)
        s, e, _ = max(turns, key=lambda t: t[1] - t[0])
        vector = model.embed(minute[int(s * 16_000):int(e * 16_000)])
        assert vector.shape == (256,) and np.isfinite(vector).all()
    finally:
        model.close()
