"""The server's speech stage (`server/recap_server/processing/asr.py`) over this package's real speech pass.

The server cuts a segment into the phone's spans and hands each to `recap_worker.pipeline.window_words`; these tests run
that real code (front end, FluidAudio windows, stitching, Silero pieces) with a stand-in engine, so a change on either
side that breaks the binding fails here. They need numpy, so they live in the worker suite, not the API's.
"""
import math
import os
import sys
from array import array
from pathlib import Path

import numpy as np
import pytest

from recap_worker import frontend, models
from recap_worker.models import Token
from recap_worker.result import ModelStamp

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / 'server'))
from recap_server.processing import asr, opuslog  # noqa: E402

T0 = 1_763_820_000_000


class Engine:
    """`models.SpeechModel` as the server's adapter sees it: one word per window, at 0.5 s into it."""

    def __init__(self, gate):
        self.gate = gate
        self.windows = []
        self.regions = []
        self.stamps = {'asr': ModelStamp('nemo-parakeet-tdt-0.6b-v2-int8',
                                         'parakeet-tdt-0.6b-v2-int8/encoder.int8.onnx',
                                         models.PINNED_FILES['asr-v2']['encoder.int8.onnx'])}
        self.closed = False

    def speech_regions(self, samples):
        if self.gate != 'silero':
            raise AssertionError('no speech gate: the detector must not run')
        self.regions.append(np.array(samples))
        return [(1.0, 3.0)]

    def transcribe(self, samples):
        self.windows.append(np.array(samples))
        return [Token(' word%d' % len(self.windows), 0.5, 0.3)]

    def close(self):
        self.closed = True


def bind(monkeypatch, gate='none', asr_model='parakeet-v2'):
    engine = Engine(gate)
    calls = []

    def load(root, threads=2, verify=True, speech_gate='none', vad_threshold=0.35, vad_min_silence=0.5,
             asr_model='parakeet-v2'):
        calls.append((threads, asr_model, speech_gate))
        return engine
    monkeypatch.setattr(models.SpeechModel, 'load', staticmethod(load))
    speech = asr.PackageSpeech(Path('/nonexistent'), asr.Choice(asr_model, gate), 'sherpa-onnx test')
    return speech, engine, calls


def segment(walls, amplitude=0.01):
    """A 220 Hz tone with a DC offset (so the high-pass shows), at the given wall ms per 20 ms frame."""
    n = len(walls) * opuslog.FRAME_SAMPLES
    t = np.arange(n) / 16_000
    x = amplitude * np.sin(2 * math.pi * 220 * t) + 0.003
    pcm = array('h', np.round(x * 32768).astype(np.int16).tobytes())
    return opuslog.DecodedSegment(start_ms=walls[0], codec=1, pcm=pcm, walls=array('q', walls))


def test_each_phone_span_goes_through_the_phones_front_end_and_fluidaudios_windows(monkeypatch):
    speech, engine, calls = bind(monkeypatch)
    walls = [T0 + i * 20 for i in range(2_000)]  # 40 s: a 30 s batch, then 10 s
    decoded = segment(walls)
    pieces = asr.transcribe(speech, decoded)
    assert calls == [(2, 'parakeet-v2', 'none')]
    raw = asr._float32(decoded.pcm)
    first = frontend.prepare_speech(raw[:1_500 * 320])
    expected = frontend.windows(len(first), 16_000, first)
    assert len(expected) == 3 and all(b - a <= frontend.MAX_MODEL_SAMPLES for a, b in expected)
    assert [len(w) for w in engine.windows] == [b - a for a, b in expected] + [500 * 320]
    for got, (a, b) in zip(engine.windows, expected):
        assert np.array_equal(got, first[a:b]), 'the model hears the prepared audio, not the raw samples'
    assert abs(float(np.sqrt(np.mean(first ** 2))) - 0.1) < 0.01, 'one gain toward -20 dBFS'
    assert abs(float(np.mean(first))) < 1e-3 < abs(float(np.mean(raw))), 'the 80 Hz high-pass took out the offset'
    assert [p.text for p in pieces] == ['word1 word2 word3', 'word4'], 'one piece per span, windows stitched'
    starts = [w[0] for p in pieces for w in p.words]
    assert starts == [T0 + 500 + round(a / 16) for a, _ in expected] + [T0 + 30_000 + 500]
    speech.release()
    assert engine.closed


def test_silero_is_the_explicit_option_and_runs_on_the_prepared_audio(monkeypatch):
    speech, engine, calls = bind(monkeypatch, gate='silero', asr_model='parakeet-v3')
    walls = [T0 + i * 20 for i in range(500)]  # 10 s
    decoded = segment(walls)
    pieces = asr.transcribe(speech, decoded)
    assert calls == [(2, 'parakeet-v3', 'silero')]
    prepared = frontend.prepare_speech(asr._float32(decoded.pcm))
    assert len(engine.regions) == 1 and np.array_equal(engine.regions[0], prepared)
    assert len(engine.windows) == 1 and len(engine.windows[0]) == round((2.0 + 2 * 0.3) * 16_000), 'padded 0.3 s'
    assert pieces[0].words[0][0] == T0 + 700 + 500
    assert speech.stamp.version.endswith('silero-vad 0.35')


def test_a_forgotten_range_is_never_sent_and_splits_the_gain(monkeypatch):
    speech, engine, _ = bind(monkeypatch)
    walls = [T0 + i * 20 for i in range(500)]
    decoded = segment(walls)
    forgotten = [opuslog.Range(T0 + 4_000, T0 + 5_000)]  # frames 200 to 249
    for i in range(200 * 320, 250 * 320):
        decoded.pcm[i] = 0  # as `opuslog.decode` leaves a forgotten range
    pieces = asr.transcribe(speech, decoded, forgotten)
    assert [len(w) for w in engine.windows] == [200 * 320, 250 * 320]
    assert all(not (p.start_ms < T0 + 5_000 and p.end_ms > T0 + 4_000) for p in pieces)
    assert pieces[1].words[0][0] == T0 + 5_000 + 500


def test_the_stamp_names_v2_its_pinned_encoder_and_the_front_end(monkeypatch):
    speech, _, _ = bind(monkeypatch)
    pinned = models.PINNED_FILES['asr-v2']['encoder.int8.onnx']
    assert (speech.stamp.engine, speech.stamp.model, speech.stamp.quantization) == \
        ('recap-server', 'parakeet-tdt-0.6b-v2', 'int8')
    assert speech.stamp.version == ('sherpa-onnx test; model sha256:%s; phone front end v1 (TranscriptionAudio, '
                                    'FluidAudio 0.18.3 windows), no gate' % pinned[:12])


@pytest.mark.parametrize('name', sorted(asr.ASR_MODELS))
def test_every_server_model_name_is_one_the_package_loads(name):
    _, folder, role = asr.ASR_MODELS[name]
    assert models.ASR_MODELS[name] == role and models.LAYOUT[role][0] == folder
    assert set(models.PINNED_FILES[role]) == set(asr.FILES)


MODELS = os.environ.get('RECAP_WORKER_MODELS', '')
SOAK = Path(__file__).resolve().parents[2] / 'App' / 'Resources' / 'SyntheticSoak.opuslog'


@pytest.mark.skipif(not (MODELS and (Path(MODELS) / 'manifest.json').is_file() and SOAK.is_file()),
                    reason='opt-in: set RECAP_WORKER_MODELS to a folder from fetch_models.py')
def test_the_real_default_on_the_apps_capture_file_hears_what_the_worker_hears():
    """The first minute of the app's synthetic capture file (no one's recording) through the server's real default,
    against this package's own pipeline on the same minute."""
    from recap_worker import pipeline
    whole = opuslog.decode(SOAK.read_bytes())
    frames = 3_000
    minute = opuslog.DecodedSegment(start_ms=whole.start_ms, codec=whole.codec, pcm=whole.pcm[:frames * 320],
                                    walls=whole.walls[:frames])
    speech = asr.load(MODELS)
    try:
        assert speech.stamp.model == 'parakeet-tdt-0.6b-v2'
        assert models.PINNED_FILES['asr-v2']['encoder.int8.onnx'][:12] in speech.stamp.version
        pieces = asr.transcribe(speech, minute)
        reference, _ = pipeline.window_words(asr._float32(minute.pcm), 0.0, speech._engine, pipeline.Config())
    finally:
        speech.release()
    lo, hi = minute.walls[0], minute.walls[-1] + 20
    assert pieces and all(lo <= p.start_ms < p.end_ms <= hi and p.end_ms - p.start_ms <= 30_000 for p in pieces)
    words = sum(len(p.words) for p in pieces)
    assert 0.8 <= words / len(reference) <= 1.25, (words, len(reference))
