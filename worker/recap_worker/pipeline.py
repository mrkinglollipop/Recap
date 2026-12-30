"""Audio file in, result out. Pure: reads the audio, writes nothing, needs no network.

Two passes over the file, one model set loaded at a time (contract section 8):
1. Speech model loaded. Each window (at most ten minutes, `windows.py`) goes through the phone's
   front end (`frontend.py`: 80 Hz high-pass, one gain per batch of at most 30 s toward -20 dBFS, at
   most +24 dB, -1 dBFS peak cap). By default (`speech_gate='none'`, Parakeet v2) every batch is then
   transcribed whole, in FluidAudio's overlapping windows, as the phone does. With
   `speech_gate='silero'` Silero VAD (threshold 0.35, 0.5 s minimum silence) finds speech in the
   prepared audio instead, and each span (padded 0.3 s, cut into pieces of at most 15 s at quiet
   points) is transcribed; v3 needs it, since its int8 export returns nothing for about one ungated
   window in three (README, "Speech front end"). Speech model released.
2. Voice models loaded. The file is decoded again (raw: no filter or gain); per window, speaker turns (pyannote segmentation,
   clustered within the window) and one fingerprint per window speaker from up to
   `fingerprint_seconds` of its longest turns. Voice models released.
Then window speakers are linked into recording speakers by fingerprint (`speakers.link`), each word
gets the speaker whose turn covers it, and words are grouped into segments.

Decoding twice costs about 0.2 % of real time; holding both model sets at once would cost the memory.
"""
from __future__ import annotations

import platform
import time
from dataclasses import asdict, dataclass, field
from pathlib import Path
from typing import Any, Callable, Iterator

import numpy as np

from . import __version__, frontend, speakers as voice, windows as win
from .audio import AudioSource
from .memory import MemoryMonitor
from .models import Token
from .result import FINGERPRINT_SIZE, AudioInfo, Result, Segment, Speaker, Turn

SAMPLE_RATE = 16_000


@dataclass
class Config:
    window_seconds: float = 600.0
    window_search_seconds: float = 15.0
    asr_model: str = 'parakeet-v2'        # English only; 'parakeet-v3': the phone's multilingual model (models.ASR_MODELS)
    speech_gate: str = 'none'             # FluidAudio's windows, as the phone; 'silero': VAD on the prepared audio
    vad_threshold: float = 0.35           # speech_gate='silero' only (README, "Speech front end")
    vad_min_silence_seconds: float = 0.5  # speech_gate='silero' only
    piece_seconds: float = 15.0           # speech_gate='silero' only: contract 3.2
    piece_search_seconds: float = 3.0
    speech_pad_seconds: float = 0.3
    speech_merge_gap_seconds: float = 0.3
    fingerprint_seconds: float = 30.0     # per window speaker
    fingerprint_clip_seconds: float = 10.0
    min_fingerprint_clip_seconds: float = 1.0  # SpeakerDiarizationPass.minimumEmbeddingSeconds
    link_threshold: float = voice.CLUSTER_THRESHOLD
    segment_gap_seconds: float = 1.0
    segment_max_seconds: float = 30.0
    word_snap_seconds: float = 0.5        # a word just outside every turn joins the nearest within this



def speech_config(gate: str | None = None, threshold: float | None = None,
                  min_silence: float | None = None, asr_model: str | None = None) -> Config:
    """A `Config` with the given speech settings; None keeps each default."""
    given = {'speech_gate': gate, 'vad_threshold': threshold, 'vad_min_silence_seconds': min_silence,
             'asr_model': asr_model}
    return Config(**{k: v for k, v in given.items() if v is not None})

@dataclass
class Loaders:
    """Callables that load each model set when its pass starts; each result has `.close()` and `.stamps`."""
    speech: Callable[[], Any]
    voice: Callable[[], Any]


@dataclass
class _Word:
    start: float
    end: float
    text: str
    speaker: Any = None


@dataclass
class _WindowVoices:
    index: int
    turns: list[tuple[float, float, int]] = field(default_factory=list)  # recording seconds


def words_from_tokens(tokens: list[Token], offset: float) -> list[_Word]:
    """Parakeet's SentencePiece tokens: a leading space starts a word."""
    words: list[_Word] = []
    for tok in tokens:
        if not tok.text:
            continue
        start, end = offset + tok.start, offset + tok.start + tok.duration
        if words and not tok.text.startswith(' '):
            words[-1].text += tok.text
            words[-1].end = max(words[-1].end, end)
        else:
            words.append(_Word(start, end, tok.text))
    for a, b in zip(words, words[1:]):
        if b.start > a.start:
            a.end = min(a.end, b.start)
    return words


def assign(words: list[_Word], turns: list[tuple[float, float, Any]], snap: float) -> None:
    """Each word gets the speaker overlapping it most; failing that, the nearest turn within `snap`."""
    for w in words:
        best, best_overlap = None, 0.0
        for s, e, spk in turns:
            overlap = min(e, w.end) - max(s, w.start)
            if overlap > best_overlap:
                best, best_overlap = spk, overlap
        if best is None:
            mid = (w.start + w.end) / 2
            dist = snap
            for s, e, spk in turns:
                d = s - mid if mid < s else mid - e if mid > e else 0.0
                if d <= dist:
                    best, dist = spk, d
        w.speaker = best


def group(words: list[_Word], gap: float, max_seconds: float) -> list[Segment]:
    segments: list[Segment] = []
    current: list[_Word] = []

    def close() -> None:
        if current:
            text = ''.join(w.text for w in current).strip()
            if text:
                segments.append(Segment(round(current[0].start, 3), round(max(w.end for w in current), 3),
                                        current[0].speaker, text))
            current.clear()

    for w in words:
        if current and (w.speaker != current[0].speaker or w.start - current[-1].end > gap
                        or w.end - current[0].start > max_seconds):
            close()
        current.append(w)
    close()
    return segments


def fingerprint(samples: np.ndarray, spans: list[tuple[float, float]], embedder: Any, cfg: Config) -> np.ndarray | None:
    """Unit mean of clip embeddings over the longest spans, up to `fingerprint_seconds` in all."""
    budget = cfg.fingerprint_seconds
    vectors, weights = [], []
    for s, e in sorted(spans, key=lambda x: x[0] - x[1]):
        if budget <= 0:
            break
        pos = s
        while pos < e and budget > 0:
            length = min(e - pos, cfg.fingerprint_clip_seconds, budget)
            if length < cfg.min_fingerprint_clip_seconds:
                break
            clip = samples[int(pos * SAMPLE_RATE):int((pos + length) * SAMPLE_RATE)]
            vec = embedder.embed(clip)
            if np.all(np.isfinite(vec)) and np.linalg.norm(vec) > 0:
                vectors.append(vec)
                weights.append(length)
            budget -= length
            pos += length
    if not vectors:
        return None
    return voice.weighted_mean(vectors, weights)


def window_fingerprints(samples: np.ndarray, turns: list[tuple[float, float, int]], embedder: Any,
                        cfg: Config) -> dict[int, tuple[np.ndarray, float]]:
    """{local speaker: (unit fingerprint, seconds of speech)}; a speaker with no clip of 1 s gets none."""
    by_speaker: dict[int, list[tuple[float, float]]] = {}
    for s, e, spk in turns:
        by_speaker.setdefault(spk, []).append((s, e))
    out = {}
    for spk, spans in by_speaker.items():
        vec = fingerprint(samples, spans, embedder, cfg)
        if vec is not None:
            out[spk] = (vec, sum(e - s for s, e in spans))
    return out


def transcribe_batch(samples: np.ndarray, speech: Any, offset: float) -> list[_Word]:
    """One phone batch (already through `frontend.prepare_speech`): FluidAudio's windows, stitched."""
    spans = frontend.windows(len(samples), SAMPLE_RATE, samples)
    per_window = [words_from_tokens(speech.transcribe(samples[a:b]), offset + a / SAMPLE_RATE)
                  for a, b in spans if b - a >= frontend.MINIMUM_SAMPLES]
    seconds = [(offset + a / SAMPLE_RATE, offset + b / SAMPLE_RATE)
               for a, b in spans if b - a >= frontend.MINIMUM_SAMPLES]
    return frontend.stitch(seconds, per_window, offset, offset + len(samples) / SAMPLE_RATE)


def window_words(samples: np.ndarray, start: float, speech: Any, cfg: Config,
                 mon: MemoryMonitor | None = None) -> tuple[list[_Word], float]:
    """One window's words (times from `start`), and the seconds of audio given to the speech model."""
    if cfg.speech_gate not in ('none', 'silero'):
        raise ValueError(f'unknown speech_gate {cfg.speech_gate!r}')
    mon = mon or MemoryMonitor()
    words: list[_Word] = []
    fed = 0.0
    with mon.stage('frontend'):
        prepared = frontend.prepare_speech(samples)
    if cfg.speech_gate == 'none':
        with mon.stage('transcribe'):
            for a, b in frontend.batches(samples):
                fed += (b - a) / SAMPLE_RATE
                words.extend(transcribe_batch(prepared[a:b], speech, start + a / SAMPLE_RATE))
        return words, fed
    with mon.stage('vad'):
        regions = win.speech_spans(speech.speech_regions(prepared), len(prepared),
                                   cfg.speech_pad_seconds, cfg.speech_merge_gap_seconds)
    with mon.stage('transcribe'):
        for region in regions:
            fed += (region.end - region.start) / SAMPLE_RATE
            for piece in win.pieces(prepared, region, cfg.piece_seconds, cfg.piece_search_seconds):
                tokens = speech.transcribe(prepared[piece.start:piece.end])
                words.extend(words_from_tokens(tokens, start + piece.start / SAMPLE_RATE))
    return words, fed


def _speech_pass(source: AudioSource, speech: Any, cfg: Config, mon: MemoryMonitor) -> tuple[list[_Word], float]:
    """Words, and the seconds of audio given to the speech model."""
    words: list[_Word] = []
    speech_seconds = 0.0
    stream = win.windows(source.blocks(), cfg.window_seconds, cfg.window_search_seconds)
    for window in _timed(stream, mon, 'decode'):
        got, fed = window_words(window.samples, window.start, speech, cfg, mon)
        words.extend(got)
        speech_seconds += fed
        del window
    return words, speech_seconds


def _voice_pass(source: AudioSource, model: Any, cfg: Config, mon: MemoryMonitor
                ) -> tuple[list[voice.WindowVoice], list[_WindowVoices]]:
    voices: list[voice.WindowVoice] = []
    outs: list[_WindowVoices] = []
    stream = win.windows(source.blocks(), cfg.window_seconds, cfg.window_search_seconds)
    for index, window in enumerate(_timed(stream, mon, 'decode')):
        with mon.stage('diarize'):
            local = model.turns(window.samples)
        with mon.stage('fingerprint'):
            for spk, (vec, seconds) in window_fingerprints(window.samples, local, model, cfg).items():
                voices.append(voice.WindowVoice(index, spk, vec, seconds))
        outs.append(_WindowVoices(index, [(window.start + s, window.start + e, spk) for s, e, spk in local]))
        del window
    return voices, outs


def process(path: Path | str | Any, loaders: Loaders, cfg: Config | None = None,
            masked_ranges: list[tuple[int, int]] | None = None, monitor: MemoryMonitor | None = None) -> Result:
    """`path` is an audio file, or a source object like `AudioSource` (`blocks()` giving the 16 kHz timeline
    in blocks, each call from the start; `info` set while it runs), e.g. audio assembled from the mirror."""
    cfg = cfg or Config()
    owns_monitor = monitor is None
    mon = monitor or MemoryMonitor()
    if owns_monitor:
        mon.__enter__()
    t_start = time.perf_counter()
    try:
        source = path if hasattr(path, 'blocks') else AudioSource(Path(path), masked_ranges or [])
        stamps: dict = {}
        with mon.stage('load_speech'):
            speech = loaders.speech()
        try:
            stamps.update(speech.stamps)
            words, vad_seconds = _speech_pass(source, speech, cfg, mon)
        finally:
            with mon.stage('release'):
                speech.close()
                del speech
        info = source.info or AudioInfo(format='unknown', duration_seconds=0.0)
        with mon.stage('load_voice'):
            model = loaders.voice()
        try:
            stamps.update(model.stamps)
            voices, outs = _voice_pass(source, model, cfg, mon)
        finally:
            with mon.stage('release'):
                model.close()
                del model
        with mon.stage('link'):
            speaker_list, turns = _link(voices, outs, words, cfg)
            segments = group(words, cfg.segment_gap_seconds, cfg.segment_max_seconds)
        info.silence_filled_seconds = round(info.silence_filled_seconds, 3)
        timing = {k: round(v, 3) for k, v in mon.timings.items()}
        timing['total'] = round(time.perf_counter() - t_start, 3)
        config = asdict(cfg)
        config['speech_model_seconds'] = round(vad_seconds, 3)
        return Result(audio=info, segments=segments, turns=turns, speakers=speaker_list,
                      models=stamps, versions=versions(), timing=timing, memory=mon.report_mb(), config=config)
    finally:
        if owns_monitor:
            mon.__exit__(None, None, None)


def _link(voices: list[voice.WindowVoice], outs: list[_WindowVoices], words: list[_Word],
          cfg: Config) -> tuple[list[Speaker], list[Turn]]:
    groups = voice.link(voices, cfg.link_threshold)
    first_turn = {}
    for o in outs:
        for s, _, spk in o.turns:
            first_turn.setdefault((o.index, spk), s)
    firsts = sorted((min(first_turn[(m.window, m.local_id)] for m in g), n) for n, g in enumerate(groups))
    rank = {n: r for r, (_, n) in enumerate(firsts)}
    label: dict[tuple[int, int], str] = {}
    speakers: list[Speaker] = []
    for n, members in enumerate(groups):
        sid = f'S{rank[n] + 1}'
        for m in members:
            label[(m.window, m.local_id)] = sid
        fp = voice.weighted_mean([m.vector for m in members], [m.seconds for m in members])
        if len(fp) != FINGERPRINT_SIZE:
            raise ValueError(f'embedding model gives {len(fp)} values, expected {FINGERPRINT_SIZE}')
        speakers.append(Speaker(sid, 0.0, [round(float(x), 6) for x in fp]))
    speakers.sort(key=lambda s: int(s.id[1:]))
    labelled = [(s, e, label.get((o.index, spk))) for o in outs for s, e, spk in o.turns]
    labelled = [t for t in labelled if t[2] is not None]  # speakers with no 1 s clip have no fingerprint
    assign(words, labelled, cfg.word_snap_seconds)
    turns = [Turn(sid, round(s, 3), round(e, 3)) for s, e, sid in labelled]
    seconds = {s.id: 0.0 for s in speakers}
    for t in turns:
        seconds[t.speaker] += t.end - t.start
    for s in speakers:
        s.speech_seconds = round(seconds[s.id], 3)
    return speakers, turns


def _timed(it: Iterator[win.Window], mon: MemoryMonitor, stage: str) -> Iterator[win.Window]:
    while True:
        with mon.stage(stage):
            try:
                item = next(it)
            except StopIteration:
                return
        yield item


def model_loaders(root: Path | str, threads: int = 2, verify: bool = True, grouping: str = 'phone',
                  cfg: Config | None = None) -> Loaders:
    """`grouping`: who finds speaker turns, `models.GROUPINGS` ('phone' default, 'sherpa', 'pyannote').
    The speech gate and VAD settings come from `cfg`, the `Config` the job runs with."""
    from .models import SpeechModel, VoiceModel
    cfg = cfg or Config()
    return Loaders(speech=lambda: SpeechModel.load(root, threads, verify=verify, speech_gate=cfg.speech_gate,
                                                   vad_threshold=cfg.vad_threshold,
                                                   vad_min_silence=cfg.vad_min_silence_seconds,
                                                   asr_model=cfg.asr_model),
                   voice=lambda: VoiceModel.load(root, threads, verify=verify, grouping=grouping))


def versions() -> dict[str, str]:
    out = {'worker': __version__, 'python': platform.python_version()}
    for mod in ('sherpa_onnx', 'onnxruntime', 'numpy', 'av'):
        try:
            out[mod] = __import__(mod).__version__
        except Exception:  # noqa: BLE001 - a missing optional module is just not stamped
            pass
    try:
        from . import opus
        out['libopus'] = opus.version()
    except Exception:  # noqa: BLE001
        pass
    return out
