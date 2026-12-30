"""Opt-in: the server's fingerprints against the phone's own Core ML output.

    RECAP_WORKER_MODELS=/srv/recap-models python -m pytest worker/tests/test_real_voiceprint.py

Tests/Fixtures/speakers-embeddings.json holds vectors that FluidAudio 0.18.3 computed with Core ML on a
Mac (tools/dz1-harness, `embedSpans` over each diarized turn) from the decoded audio of
Tests/Fixtures/speakers-a.frames and speakers-b.frames (synthetic voices, generate_speakers.py). The
same frames are decoded here with libopus and the same spans embedded by the worker.
"""
import json
import os
import struct
from pathlib import Path

import numpy as np
import pytest

from recap_worker import opus

MODELS = os.environ.get('RECAP_WORKER_MODELS', '')
FIXTURES = Path(__file__).resolve().parents[2] / 'Tests' / 'Fixtures'
pytestmark = pytest.mark.skipif(not (MODELS and (Path(MODELS) / 'manifest.json').is_file()),
                                reason='set RECAP_WORKER_MODELS to a fetched models folder')


def decoded(name: str) -> np.ndarray:
    data = (FIXTURES / f'{name}.frames').read_bytes()
    decoder, out, pos = opus.Decoder(), [], 0
    while pos < len(data):
        (length,) = struct.unpack_from('<H', data, pos)
        out.append(decoder.decode(data[pos + 2:pos + 2 + length]))
        pos += 2 + length
    return np.concatenate(out).astype(np.float32) / 32768


def unit(v):
    v = np.asarray(v, np.float64)
    return v / np.linalg.norm(v)


def test_server_fingerprints_match_the_phones_core_ml_vectors():
    from recap_worker.models import VoiceModel
    phone = json.loads((FIXTURES / 'speakers-embeddings.json').read_text())
    model = VoiceModel.load(MODELS)
    try:
        scores = []
        for name, turns in phone.items():
            samples = decoded(name)
            for t in turns:
                server = model.embed(samples[int(round(t['start'] * 16_000)):int(round(t['end'] * 16_000))])
                scores.append(float(unit(server) @ unit(t['embedding'])))
    finally:
        model.close()
    assert len(scores) == 10
    assert min(scores) >= 0.99, scores
