"""The models, behind two small interfaces: load, run on a 16 kHz PCM window, release.

This is the interface the server's job code binds to (contract section 10: track 1.4's
`processing/asr.py` and `processing/diarize.py` are thin adapters over it):

    speech = SpeechModel.load(models_root, threads=2)   # Parakeet v2, no VAD (speech_gate='silero': with Silero)
    spans = speech.speech_regions(pcm)       # speech_gate='silero' only: [(start_s, end_s)] where VAD hears speech
    tokens = speech.transcribe(pcm)          # float32 mono 16 kHz, at most 15 s
    speech.close()                           # frees the model before the voice models load

    voice = VoiceModel.load(models_root, threads=2)   # grouping='phone' for the phone's own clustering
    turns = voice.turns(pcm)                 # [(start_s, end_s, label)] inside one window (<= 600 s)
    vector = voice.embed(pcm_clip)           # 256 float32, the phone's span vector; clips of at least 1 s
    voice.close()

Contract section 8: one model set at a time (speech, released, then voices), 2 intra-op threads.

The ONNX models and PLDA files are publicly available on GitHub and Hugging Face:
- speech (default): NVIDIA Parakeet TDT 0.6B v2, int8, English only, with the phone's filter and gain
  (`frontend.py`) and FluidAudio's windows (`speech_gate='none'`). It recovers more words on quiet test
  audio than v3 with Silero (README, "Speech front end"). Options: v3
  (`asr_model='parakeet-v3'`, the phone's model, `ParakeetEngine.swift`), which without a gate returns
  nothing for about one window in three, and Silero VAD (MIT, `speech_gate='silero'`, threshold 0.35)
  on the prepared audio
- speaker turns: pyannote segmentation 3.0 (MIT)
- voice fingerprints: WeSpeaker ResNet34-LM trained on VoxCeleb, 256 floats, made exactly as the phone
  makes them (`voiceprint.py`: FluidAudio's front end and span procedure; the weights equal the phone's
  Core ML ones to fp16 precision), so a server fingerprint and a phone voiceprint can be compared
- speaker grouping: the phone's own (`grouping='phone'`, the default; community-1: VBx with PLDA,
  `grouping.py`), which needs the `plda` files; `grouping='sherpa'` runs sherpa-onnx's diarizer instead
`fetch_models.py` downloads them and checks their SHA-256; `load()` checks the files again against
the pins in this module, so a writable manifest cannot authorize substituted model files.
"""
from __future__ import annotations

import ctypes
import gc
import hashlib
import json
from dataclasses import dataclass
from pathlib import Path

import numpy as np

from .result import ModelStamp
from .voiceprint import FRONT_END as VOICEPRINT_FRONT_END, PhoneEmbedder

SAMPLE_RATE = 16_000
EMBEDDING_SIZE = 256

LAYOUT = {
    'asr': ('parakeet-tdt-0.6b-v3-int8', ['encoder.int8.onnx', 'decoder.int8.onnx', 'joiner.int8.onnx', 'tokens.txt']),
    'asr-v2': ('parakeet-tdt-0.6b-v2-int8', ['encoder.int8.onnx', 'decoder.int8.onnx', 'joiner.int8.onnx', 'tokens.txt']),
    'vad': ('silero-vad', ['silero_vad.onnx']),
    'segmentation': ('pyannote-segmentation-3-0', ['model.onnx']),
    'embedding': ('wespeaker-resnet34-lm', ['wespeaker_en_voxceleb_resnet34_LM.onnx']),
    'plda': ('community-1-plda', ['plda-parameters.json', 'xvector-transform.json']),
}
GROUPINGS = ('sherpa', 'phone', 'pyannote')
SPEECH_GATES = ('none', 'silero')
# `asr_model` -> LAYOUT role. v2 (English only) is the default for better coverage on quiet recordings.
# v3, the phone's multilingual model, is the explicit alternative.
ASR_MODELS = {'parakeet-v3': 'asr', 'parakeet-v2': 'asr-v2'}

# This is the trust root for runtime model loading. Keep it here rather than in fetch_models.py:
# both the downloader and load-time verification must use the same pins, while manifest.json lives
# beside the models and is therefore metadata rather than an authority for their contents.
PINNED_FILES = {
    'asr': {
        'encoder.int8.onnx': '1afbe69c1ffdabee94755f42e4daf1d93549131a3da11356bda84fcef0f2c479',
        'decoder.int8.onnx': '0222a86147299d4dee90edf95b6d13827edb42ad8b7c9cf0b2582f030937c0b5',
        'joiner.int8.onnx': 'cbd02f3696e9944970111fb439d9c3fd365a80374565f13f2b9c7007d253fc98',
        'tokens.txt': 'd58544679ea4bc6ac563d1f545eb7d474bd6cfa467f0a6e2c1dc1c7d37e3c35d',
    },
    'asr-v2': {
        'encoder.int8.onnx': '92a10bd9c23936ea0566c29f963bc57c2a5df4261b6a8921c39abea66557ca8b',
        'decoder.int8.onnx': '4d097bae3bac5c96018d5293ba39f1b657296102b142affda40378f38b020f41',
        'joiner.int8.onnx': '77a29f3e5ac7d37074e0af465391b80f314015d5b97f0f90c6c7767f1d56f428',
        'tokens.txt': 'ec182b70dd42113aff6c5372c75cac58c952443eb22322f57bbd7f53977d497d',
    },
    'vad': {
        'silero_vad.onnx': '9e2449e1087496d8d4caba907f23e0bd3f78d91fa552479bb9c23ac09cbb1fd6',
    },
    'segmentation': {
        'model.onnx': '220ad67ca923bef2fa91f2390c786097bf305bceb5e261d4af67b38e938e1079',
    },
    'embedding': {
        'wespeaker_en_voxceleb_resnet34_LM.onnx':
            'ce2c5db3fb2c438f1d58de35577c951bc27ea0d41ef74968de4a480a1a59e39b',
    },
    'plda': {
        'plda-parameters.json': '38ee28d4269c076cef254ee760bbd811f0738a92e0f01f9699ad372828c5de8f',
        'xvector-transform.json': 'f7cd5cc16e63e2d89db052a23018ecfc47a311998ed1e9e39838fbac65048688',
    },
}


@dataclass(frozen=True)
class Token:
    text: str        # SentencePiece piece; a leading space starts a word
    start: float     # seconds within the piece given to transcribe()
    duration: float


def sha256(path: Path) -> str:
    h = hashlib.sha256()
    with open(path, 'rb') as f:
        for chunk in iter(lambda: f.read(1 << 20), b''):
            h.update(chunk)
    return h.hexdigest()


def stamps(root: Path, roles=tuple(LAYOUT), verify: bool = True) -> dict[str, ModelStamp]:
    """Checks the role's files against the code-pinned hashes, then returns their stamps."""
    manifest_path = Path(root) / 'manifest.json'
    if not manifest_path.is_file():
        raise FileNotFoundError(f'{manifest_path} missing: run worker/fetch_models.py')
    manifest = json.loads(manifest_path.read_text())
    out = {}
    for role in roles:
        folder, files = LAYOUT[role]
        entry = manifest['models'][role]
        pinned = PINNED_FILES[role]
        for name in files:
            if verify and sha256(Path(root) / folder / name) != pinned[name]:
                raise ValueError(f'{folder}/{name} does not match its pinned hash')
        out[role] = ModelStamp(name=entry['name'], file=f'{folder}/{files[0]}', sha256=pinned[files[0]])
    return out


def release_memory() -> None:
    """Returns freed model memory to the system, so resident size drops between stages."""
    gc.collect()
    try:
        ctypes.CDLL('libc.so.6').malloc_trim(0)
    except (OSError, AttributeError):
        pass


class SpeechModel:
    def __init__(self, recognizer, vad_config, model_stamps: dict[str, ModelStamp]) -> None:
        self._r = recognizer
        self._vad_config = vad_config
        self.stamps = model_stamps

    @classmethod
    def load(cls, root: Path | str, threads: int = 2, verify: bool = True,
             speech_gate: str = 'none', vad_threshold: float = 0.35,
             vad_min_silence: float = 0.5, asr_model: str = 'parakeet-v2') -> 'SpeechModel':
        """`speech_gate`: 'none' (the default, as `pipeline.Config`: Silero is not loaded) or 'silero'.
        `asr_model`: 'parakeet-v2' (the default, English only) or 'parakeet-v3' (the phone's); stamped as 'asr'."""
        import sherpa_onnx
        if speech_gate not in SPEECH_GATES:
            raise ValueError(f'speech_gate must be one of {SPEECH_GATES}')
        if asr_model not in ASR_MODELS:
            raise ValueError(f'asr_model must be one of {tuple(ASR_MODELS)}')
        root = Path(root)
        role = ASR_MODELS[asr_model]
        model_stamps = stamps(root, (role, 'vad') if speech_gate == 'silero' else (role,), verify)
        model_stamps['asr'] = model_stamps.pop(role)
        d = root / LAYOUT[role][0]
        recognizer = sherpa_onnx.OfflineRecognizer.from_transducer(
            encoder=str(d / 'encoder.int8.onnx'), decoder=str(d / 'decoder.int8.onnx'),
            joiner=str(d / 'joiner.int8.onnx'), tokens=str(d / 'tokens.txt'),
            num_threads=threads, model_type='nemo_transducer')
        if speech_gate == 'none':
            return cls(recognizer, None, model_stamps)
        vad = sherpa_onnx.VadModelConfig()
        vad.silero_vad.model = str(root / LAYOUT['vad'][0] / LAYOUT['vad'][1][0])
        vad.silero_vad.threshold = vad_threshold
        vad.silero_vad.min_silence_duration = vad_min_silence
        vad.silero_vad.min_speech_duration = 0.25
        vad.sample_rate = SAMPLE_RATE
        vad.num_threads = 1
        if not vad.validate():
            raise ValueError('VAD config is invalid')
        return cls(recognizer, vad, model_stamps)

    def speech_regions(self, samples: np.ndarray) -> list[tuple[float, float]]:
        """Where Silero VAD hears speech in one window, in seconds. A fresh detector per call."""
        import numpy as np
        import sherpa_onnx
        if self._r is None:
            raise RuntimeError('speech model released')
        if self._vad_config is None:
            raise RuntimeError("loaded with speech_gate='none': no VAD")
        vad = sherpa_onnx.VoiceActivityDetector(self._vad_config, buffer_size_in_seconds=len(samples) / SAMPLE_RATE + 5)
        samples = np.ascontiguousarray(samples, dtype=np.float32)
        out: list[tuple[float, float]] = []

        def drain() -> None:
            while not vad.empty():
                seg = vad.front
                out.append((seg.start / SAMPLE_RATE, (seg.start + len(seg.samples)) / SAMPLE_RATE))
                vad.pop()

        for i in range(0, len(samples), 512):
            vad.accept_waveform(samples[i:i + 512])
            drain()
        vad.flush()
        drain()
        return out

    def transcribe(self, samples: np.ndarray) -> list[Token]:
        import numpy as np
        if self._r is None:
            raise RuntimeError('speech model released')
        stream = self._r.create_stream()
        stream.accept_waveform(SAMPLE_RATE, np.ascontiguousarray(samples, dtype=np.float32))
        self._r.decode_stream(stream)
        res = stream.result
        durations = list(res.durations) if len(res.durations) == len(res.tokens) else []
        out = []
        for i, (text, start) in enumerate(zip(res.tokens, res.timestamps)):
            if durations and durations[i] > 0:
                dur = float(durations[i])
            elif i + 1 < len(res.timestamps):
                dur = max(0.0, float(res.timestamps[i + 1]) - float(start))
            else:
                dur = 0.08
            out.append(Token(text, float(start), dur))
        return out

    def close(self) -> None:
        self._r = self._vad_config = None
        release_memory()


class VoiceModel:
    def __init__(self, diarizer, extractor, model_stamps: dict[str, ModelStamp], grouping: str = 'phone') -> None:
        self._d, self._e = diarizer, extractor
        self.stamps = model_stamps
        self.dim = EMBEDDING_SIZE
        self.grouping = grouping

    @classmethod
    def load(cls, root: Path | str, threads: int = 2, cluster_threshold: float = 0.7,
             verify: bool = True, grouping: str = 'phone') -> 'VoiceModel':
        """Fingerprints (`embed`) are always the phone's (`voiceprint.PhoneEmbedder`).

        `grouping` picks who finds the speaker turns: 'sherpa' (sherpa-onnx's diarizer),
        'phone' (the default: the phone's community-1 pipeline, `grouping.py`) or 'pyannote' (the same, with the two
        steps where FluidAudio departs from pyannote done pyannote's way).

        `cluster_threshold` is sherpa-onnx's fast-clustering distance: larger gives fewer speakers.

        0.7 measured on the 10-minute, four-speaker LibriSpeech benchmark (worker/README.md): 0.5 found
        11 speakers (purity 0.81), 0.7 found 7 (0.86), 0.9 found 4 (0.90). The lower of the two good
        values is kept because splitting one voice is recoverable (the phone re-clusters turns at 0.5,
        SpeakerStore.swift) and merging two people is not. Re-check on more audio before relying on it.
        """
        if grouping not in GROUPINGS:
            raise ValueError(f'grouping must be one of {GROUPINGS}')
        root = Path(root)
        roles = ('segmentation', 'embedding') + (('plda',) if grouping != 'sherpa' else ())
        model_stamps = stamps(root, roles, verify)
        e = model_stamps['embedding']
        # The stamp names what made the fingerprints: these weights through the phone's front end.
        model_stamps['embedding'] = ModelStamp(name=f'{e.name}, {VOICEPRINT_FRONT_END}', file=e.file, sha256=e.sha256)
        embedding = str(root / LAYOUT['embedding'][0] / LAYOUT['embedding'][1][0])
        extractor = PhoneEmbedder(embedding, threads=threads)
        if extractor.dim != EMBEDDING_SIZE:
            raise ValueError(f'embedding model gives {extractor.dim} values, expected {EMBEDDING_SIZE}')
        if grouping != 'sherpa':
            from .grouping import PhoneGrouping
            diarizer = PhoneGrouping(root / LAYOUT['segmentation'][0] / 'model.onnx', embedding,
                                     root / LAYOUT['plda'][0], threads=threads, variant=grouping)
            return cls(diarizer, extractor, model_stamps, grouping)
        import sherpa_onnx
        config = sherpa_onnx.OfflineSpeakerDiarizationConfig(
            segmentation=sherpa_onnx.OfflineSpeakerSegmentationModelConfig(
                pyannote=sherpa_onnx.OfflineSpeakerSegmentationPyannoteModelConfig(
                    model=str(root / LAYOUT['segmentation'][0] / 'model.onnx')),
                num_threads=threads),
            embedding=sherpa_onnx.SpeakerEmbeddingExtractorConfig(model=embedding, num_threads=threads),
            clustering=sherpa_onnx.FastClusteringConfig(num_clusters=-1, threshold=cluster_threshold),
            min_duration_on=0.3, min_duration_off=0.5)
        if not config.validate():
            raise ValueError('diarization config is invalid')
        diarizer = sherpa_onnx.OfflineSpeakerDiarization(config)
        return cls(diarizer, extractor, model_stamps, grouping)

    def turns(self, samples: np.ndarray) -> list[tuple[float, float, int]]:
        import numpy as np
        if self._d is None:
            raise RuntimeError('voice models released')
        if len(samples) < SAMPLE_RATE // 2:
            return []
        if self.grouping != 'sherpa':
            return self._d.turns(np.ascontiguousarray(samples, dtype=np.float32))
        result = self._d.process(np.ascontiguousarray(samples, dtype=np.float32)).sort_by_start_time()
        return [(float(r.start), float(r.end), int(r.speaker)) for r in result]

    def embed(self, samples: np.ndarray) -> np.ndarray:
        """The phone's span vector (FluidAudio `embedSpans`): 256 float32, mean of unit piece vectors."""
        if self._e is None:
            raise RuntimeError('voice models released')
        return self._e.embed(np.ascontiguousarray(samples, dtype=np.float32))

    def close(self) -> None:
        if self._e is not None:
            self._e.close()
        if self._d is not None and self.grouping != 'sherpa':
            self._d.close()
        self._d = self._e = None
        release_memory()
