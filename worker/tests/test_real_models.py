"""Opt-in: the real models. Runs only when RECAP_WORKER_MODELS names a folder from fetch_models.py.

    RECAP_WORKER_MODELS=/srv/recap-models python -m pytest worker/tests/test_real_models.py

Input is the first minute of App/Resources/SyntheticSoak.opuslog, the synthetic capture file the app
ships (no one's recording), cut record by record so it stays a valid capture file.
"""
import io
import os
from pathlib import Path

import numpy as np
import pytest

from recap_worker import opuslog, pipeline, speakers as voice
from recap_worker.audio import AudioSource
from recap_worker.memory import MemoryMonitor

MODELS = os.environ.get('RECAP_WORKER_MODELS', '')
SOAK = Path(__file__).resolve().parents[2] / 'App' / 'Resources' / 'SyntheticSoak.opuslog'
pytestmark = pytest.mark.skipif(not (MODELS and (Path(MODELS) / 'manifest.json').is_file() and SOAK.is_file()),
                                reason='set RECAP_WORKER_MODELS to a fetched models folder')


@pytest.fixture(scope='module')
def minute(tmp_path_factory):
    with open(SOAK, 'rb') as f:
        reader = opuslog.CaptureFileReader(f)
        frames = []
        for frame in reader:
            if frame.arrival_ms - reader.start_unix_ms >= 60_000 or len(frames) >= 3_000:
                break
            frames.append(frame)
        start = reader.start_unix_ms
    path = tmp_path_factory.mktemp('soak') / 'minute.opuslog'
    buf = io.BytesIO()
    opuslog.write(buf, start, frames)
    path.write_bytes(buf.getvalue())
    return path


def test_pipeline_on_the_apps_capture_file(minute):
    with MemoryMonitor() as mon:
        result = pipeline.process(minute, pipeline.model_loaders(MODELS), monitor=mon)
    result.validate()
    assert result.audio.format == 'opuslog' and result.audio.duration_seconds > 50
    assert result.segments and all(s.text for s in result.segments)
    assert result.speakers and all(len(s.fingerprint) == 256 for s in result.speakers)
    assert all(abs(np.linalg.norm(s.fingerprint) - 1) < 1e-3 for s in result.speakers)
    # The defaults: Parakeet v2 with no VAD (so no 'vad' stamp), grouping='phone'.
    assert set(result.models) == {'asr', 'segmentation', 'embedding', 'plda'}
    assert result.models['asr'].file.startswith('parakeet-tdt-0.6b-v2-int8/')
    assert result.memory['peak_rss'] < 2_500  # contract section 8
    # The voice models load after the speech model is released.
    assert result.memory['peak_rss.load_voice'] < result.memory['peak_rss.transcribe']


def test_fingerprints_do_not_depend_on_loudness(minute):
    """Guards the feature-mean fix in fetch_models.py (without it fingerprints shift with the level)."""
    from recap_worker.models import VoiceModel
    samples = np.concatenate(list(AudioSource(minute).blocks()))
    model = VoiceModel.load(MODELS)
    try:
        turns = model.turns(samples)
        assert turns
        s, e, _ = max(turns, key=lambda t: t[1] - t[0])
        clip = samples[int(s * 16_000):int(e * 16_000)]
        loud, quiet = model.embed(clip), model.embed(clip * 0.2)
        assert voice.cosine(loud, quiet) >= 0.95
    finally:
        model.close()


def test_a_distant_voice_under_noise_is_kept(minute):
    """A distant voice: the minute's speech at -40 dBFS under white noise at -35 dBFS (SNR -5 dB).

    With Parakeet v3 (README, "Speech front end"): of the words it finds in the clean
    minute, the front end then Silero at 0.35 keeps 41 % here, Silero at 0.5 after the front end 17 %,
    and Silero at 0.5 on the raw audio none (it hears 0 s). Pinned to v3 and the Silero gate, the
    configuration measured here; the default is v2 with no gate.
    """
    from recap_worker.models import SpeechModel
    clean = np.concatenate(list(AudioSource(minute).blocks()))
    level = 10 * np.log10(np.mean(clean.astype(np.float64) ** 2))
    noise = np.random.default_rng(0).normal(size=len(clean)) * 10 ** (-35 / 20)
    quiet = (clean * 10 ** ((-40 - level) / 20) + noise).astype(np.float32)
    kept = {}
    for threshold in (0.35, 0.5):
        cfg = pipeline.speech_config('silero', threshold, asr_model='parakeet-v3')
        model = SpeechModel.load(MODELS, speech_gate=cfg.speech_gate, vad_threshold=threshold,
                                 vad_min_silence=cfg.vad_min_silence_seconds, asr_model=cfg.asr_model)
        try:
            assert set(model.stamps) == {'asr', 'vad'}
            reference, _ = pipeline.window_words(clean, 0.0, model, cfg)
            heard, _ = pipeline.window_words(quiet, 0.0, model, cfg)
            kept[threshold] = len(heard) / len(reference)
            if threshold == 0.5:
                assert sum(e - s for s, e in model.speech_regions(quiet)) < 0.1 * len(quiet) / 16_000
        finally:
            model.close()
    assert pipeline.Config().vad_threshold == 0.35
    assert kept[0.35] >= 0.3
    assert kept[0.35] > kept[0.5]
