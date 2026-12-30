"""The pipeline end to end with stand-in engines: windows, times, speakers across windows, the result shape.

Speaker A is a 300 Hz tone, speaker B a 1,200 Hz tone. The stand-in diarizer numbers speakers by order
of appearance inside each window, as a real one does, so linking across windows is really tested.
"""
import json
import wave
from pathlib import Path

import numpy as np
import pytest

from recap_worker import pipeline
from recap_worker.memory import MemoryMonitor
from recap_worker.models import Token
from recap_worker.result import FINGERPRINT_SIZE, ModelStamp, Result

SR = 16_000
FREQS = {'A': 300.0, 'B': 1200.0}
# (speaker, start s, end s): turns cross the 60 s window limits.
SCRIPT = [('A', 2, 20), ('B', 21, 50), ('A', 51, 75), ('B', 76, 130), ('A', 170, 175), ('B', 176, 178)]
DURATION = 180


def test_transcribe_batch_keeps_the_shifted_tail_and_overlap_words_once():
    x = np.full(409_600, 0.1, dtype=np.float32)  # 25.60 s
    x[152_320:157_440] = 0  # 9.52–9.84 s: second window starts at 9.60 s
    markers = [(13.0, 0.2, ' first'), (23.0, 0.3, ' shared'), (25.0, 0.4, ' tail')]
    for start, amplitude, _ in markers:
        x[round(start * SR)] = amplitude

    class Speech:
        def transcribe(self, samples):
            tokens = []
            for _, amplitude, text in markers:
                positions = np.flatnonzero(samples == np.float32(amplitude))
                tokens.extend(Token(text, int(pos) / SR, 0.2) for pos in positions)
            return tokens

    words = pipeline.transcribe_batch(x, Speech(), offset=7.0)
    assert [w.text for w in words] == [' first', ' shared', ' tail']
    assert [w.start for w in words] == pytest.approx([20.0, 30.0, 32.0])


def dominant(x):
    spectrum = np.abs(np.fft.rfft(x))
    return np.fft.rfftfreq(len(x), 1 / SR)[int(np.argmax(spectrum))]


def which(x):
    if np.sqrt(np.mean(x ** 2)) < 0.01:
        return None
    f = dominant(x)
    return min(FREQS, key=lambda k: abs(FREQS[k] - f))


class FakeVoice:
    """Turns by tone, numbered in order of appearance inside each window; embeddings by tone."""
    dim = FINGERPRINT_SIZE
    stamps = {'segmentation': ModelStamp('fake-seg', 'seg.onnx', '1' * 64)}

    def __init__(self, log):
        rng = np.random.default_rng(3)
        self.base = {k: rng.normal(size=self.dim) for k in FREQS}
        self.rng = np.random.default_rng(4)
        self.calls = []
        self.log = log
        log.append('load voice')

    def close(self):
        self.log.append('close voice')

    def embed(self, samples):
        assert self.log[-1] == 'load voice', 'voice model used after release'
        self.calls.append(len(samples))
        return (self.base[which(samples)] + 0.3 * self.rng.normal(size=self.dim)).astype(np.float32)

    def turns(self, samples):
        step = SR // 2
        labels = [which(samples[i:i + step]) for i in range(0, len(samples) - step + 1, step)]
        local, out = {}, []
        for i, lab in enumerate(labels):
            if lab is None:
                continue
            spk = local.setdefault(lab, len(local))
            s, e = i * 0.5, (i + 1) * 0.5
            if out and out[-1][2] == spk and abs(out[-1][1] - s) < 1e-9:
                out[-1] = (out[-1][0], e, spk)
            else:
                out.append((s, e, spk))
        return out


class FakeRecognizer:
    """One word per speech second, the word naming the voice heard."""

    stamps = {'asr': ModelStamp('fake-asr', 'asr.onnx', '0' * 64)}

    def __init__(self, log):
        self.longest = 0
        self.seen = []
        self.log = log
        log.append('load speech')

    def close(self):
        self.log.append('close speech')

    def speech_regions(self, samples):
        assert self.log[-1] == 'load speech', 'speech model used after release'
        step, out = SR // 2, []
        for i in range(0, len(samples) - step + 1, step):
            if which(samples[i:i + step]):
                s, e = i / SR, (i + step) / SR
                if out and abs(out[-1][1] - s) < 1e-9:
                    out[-1] = (out[-1][0], e)
                else:
                    out.append((s, e))
        return out

    def transcribe(self, samples):
        assert self.log[-1] == 'load speech', 'speech model used after release'
        self.longest = max(self.longest, len(samples))
        self.seen.append(len(samples))
        out = []
        for i in range(0, len(samples) - SR // 2, SR):
            lab = which(samples[i:i + SR // 2])
            if lab:
                out += [Token(' ' + lab.lower(), i / SR, 0.2), Token('x', i / SR + 0.2, 0.1)]
        return out


def write_wav(path: Path):
    x = np.zeros(DURATION * SR, dtype=np.float32)
    for spk, s, e in SCRIPT:
        t = np.arange(int((e - s) * SR)) / SR
        x[s * SR:e * SR] = 0.3 * np.sin(2 * np.pi * FREQS[spk] * t)
    with wave.open(str(path), 'wb') as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(SR)
        w.writeframes((x * 32767).astype('<i2').tobytes())


def run(tmp_path_factory, **config):
    pytest.importorskip('av')
    path = tmp_path_factory.mktemp('audio') / 'tones.wav'
    write_wav(path)
    log, made = [], {}
    loaders = pipeline.Loaders(speech=lambda: made.setdefault('rec', FakeRecognizer(log)),
                               voice=lambda: made.setdefault('emb', FakeVoice(log)))
    cfg = pipeline.Config(window_seconds=60, window_search_seconds=5, **config)
    with MemoryMonitor() as mon:
        r = pipeline.process(path, loaders, cfg, monitor=mon)
    return r, made['rec'], made['emb'], cfg, log


@pytest.fixture(scope='module')
def result(tmp_path_factory):
    """The default config: Parakeet v2 in FluidAudio's windows, no VAD."""
    return run(tmp_path_factory)


@pytest.fixture(scope='module')
def gated(tmp_path_factory):
    return run(tmp_path_factory, speech_gate='silero')


def test_the_default_is_parakeet_v2_without_a_gate(monkeypatch):
    import inspect

    from recap_worker import models
    cfg = pipeline.Config()
    assert (cfg.asr_model, cfg.speech_gate) == ('parakeet-v2', 'none')
    assert pipeline.speech_config() == cfg
    load = inspect.signature(models.SpeechModel.load).parameters
    assert (load['asr_model'].default, load['speech_gate'].default) == ('parakeet-v2', 'none')
    seen = {}
    monkeypatch.setattr(models.SpeechModel, 'load', classmethod(lambda cls, root, threads, **kw: seen.update(kw)))
    pipeline.model_loaders('/models').speech()
    assert (seen['asr_model'], seen['speech_gate']) == ('parakeet-v2', 'none')


def test_the_cli_default_is_parakeet_v2_without_a_gate(monkeypatch, tmp_path):
    from recap_worker import __main__ as cli
    for name in ('RECAP_WORKER_SPEECH_GATE', 'RECAP_WORKER_ASR_MODEL'):
        monkeypatch.delenv(name, raising=False)
    seen = {}

    def stop(audio, loaders, cfg):
        seen['cfg'] = cfg
        raise SystemExit(0)
    monkeypatch.setattr(pipeline, 'model_loaders', lambda *a, **kw: None)
    monkeypatch.setattr(pipeline, 'process', stop)
    with pytest.raises(SystemExit):
        cli.main(['transcribe', str(tmp_path / 'a.wav'), '--nice', '0'])
    assert (seen['cfg'].asr_model, seen['cfg'].speech_gate) == ('parakeet-v2', 'none')


def test_one_model_set_at_a_time(result):
    *_, log = result
    assert log == ['load speech', 'close speech', 'load voice', 'close voice']


def test_two_speakers_linked_across_three_windows(result):
    r, *_ = result
    assert [s.id for s in r.speakers] == ['S1', 'S2']
    assert r.audio.duration_seconds == DURATION


def test_turn_times_are_on_the_recording_clock(result):
    r, *_ = result
    names = {'S1': 'A', 'S2': 'B'}
    for t in r.turns:
        mid = (t.start + t.end) / 2
        truth = [spk for spk, s, e in SCRIPT if s - 0.5 <= mid <= e + 0.5]
        assert truth == [names[t.speaker]], (t, truth)
    speech = {names[s.id]: s.speech_seconds for s in r.speakers}
    for spk in 'AB':
        expected = sum(e - s for k, s, e in SCRIPT if k == spk)
        assert abs(speech[spk] - expected) <= 4  # window cuts and half-second labelling


def test_every_word_has_its_own_speaker(result):
    r, *_ = result
    names = {'S1': 'a', 'S2': 'b'}
    words = 0
    for seg in r.segments:
        for w in seg.text.split():
            assert w == names[seg.speaker] + 'x'
            words += 1
    assert words >= 0.9 * sum(e - s for _, s, e in SCRIPT)
    assert words <= 1.05 * sum(e - s for _, s, e in SCRIPT)  # the windows' overlaps are not heard twice


def test_segments_break_on_speaker_and_respect_the_maximum(result):
    r, _, _, cfg, _ = result
    assert all(s.end - s.start <= cfg.segment_max_seconds + 1 for s in r.segments)
    assert all(a.start <= b.start for a, b in zip(r.segments, r.segments[1:]))


@pytest.mark.parametrize('which', ['result', 'gated'])
def test_pieces_and_fingerprint_clips_are_bounded(which, request):
    _, rec, emb, cfg, _ = request.getfixturevalue(which)
    assert rec.longest <= cfg.piece_seconds * SR
    assert max(emb.calls) <= cfg.fingerprint_clip_seconds * SR + 1
    # At most fingerprint_seconds per window speaker: 3 windows x 2 speakers.
    assert sum(emb.calls) <= 3 * 2 * cfg.fingerprint_seconds * SR + len(emb.calls)


def test_result_json_shape(result):
    r, *_ = result
    data = json.loads(r.to_json())
    assert data['schema'] == 'recap.worker.result/1'
    assert set(data) >= {'audio', 'segments', 'turns', 'speakers', 'models', 'versions', 'timing', 'memory'}
    assert all(len(s['fingerprint']) == FINGERPRINT_SIZE for s in data['speakers'])
    assert abs(np.linalg.norm(data['speakers'][0]['fingerprint']) - 1) < 1e-4
    assert {'decode', 'diarize', 'fingerprint', 'transcribe', 'link', 'total'} <= set(data['timing'])
    assert data['memory']['peak_rss'] > 0 and 'peak_rss.transcribe' in data['memory']


def test_without_a_gate_all_audio_but_long_silences_reaches_the_speech_model(result):
    r, rec, _, cfg, _ = result
    assert cfg.speech_gate == 'none'
    # The phone's batches hold everything but digital silences of more than 2 s (the 40 s one here),
    # fed in FluidAudio's windows of at most 15 s: 2 s overlaps, the last window filled backwards.
    speech = sum(e - s for _, s, e in SCRIPT)
    model_seconds = r.config['speech_model_seconds']
    assert speech <= model_seconds <= DURATION - 40 + 2
    assert max(rec.seen) <= 240_000
    assert model_seconds * SR <= sum(rec.seen) <= 1.6 * model_seconds * SR


def test_silero_gate_sends_only_speech(gated):
    _, rec, *_ = gated
    speech = sum(e - s for _, s, e in SCRIPT)
    # Speech plus at most 0.3 s of padding on each side of each span (spans 1 s apart merge or not).
    assert (speech - 2) * SR <= sum(rec.seen) <= (speech + 0.6 * len(SCRIPT) + 2) * SR


def test_stamps_from_both_model_sets(result):
    r, *_ = result
    assert set(r.models) == {'asr', 'segmentation'}


def test_invalid_result_is_refused():
    from recap_worker.result import AudioInfo, Speaker
    bad = Result(AudioInfo('x', 1.0), [], [], [Speaker('S1', 1.0, [0.0] * 10)], {}, {}, {}, {})
    with pytest.raises(ValueError):
        bad.to_json()
