"""The server's cloud transcripts (`server/recap_server/processing/cloud_asr.py`) send each phone span through this
package's front end, as the phone hands its own cloud engine the filtered, gained audio. Needs numpy, so it lives here.
"""
import io
import sys
import wave
from array import array
from pathlib import Path

import numpy as np

from recap_worker import frontend

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / 'server'))
from recap_server.processing import cloud_asr  # noqa: E402


def test_the_cloud_gets_the_phones_front_end_audio_as_16_bit_wav():
    rng = np.random.default_rng(1)
    t = np.arange(3 * 16_000) / 16_000
    x = 0.01 * np.sin(2 * np.pi * 440 * t) + 0.001 * rng.standard_normal(len(t))  # quiet: the gain lifts it
    x[16_000:16_640] = 0  # a forgotten stretch (two frames) stays exactly zero
    samples = array('h')
    samples.frombytes(np.round(x * 32767).astype(np.int16).tobytes())

    with wave.open(io.BytesIO(cloud_asr.phone_front_end_wav(samples))) as w:
        assert (w.getnchannels(), w.getsampwidth(), w.getframerate(), w.getnframes()) == (1, 2, 16_000, len(samples))
        got = np.frombuffer(w.readframes(w.getnframes()), dtype='<i2')

    raw = np.frombuffer(samples.tobytes(), dtype=np.int16)
    want = frontend.prepare_speech(raw.astype(np.float32) / 32768.0)
    assert np.array_equal(got, np.clip(np.rint(want * 32768.0), -32768, 32767).astype(np.int16))
    assert np.sqrt(np.mean(got.astype(float) ** 2)) > 3 * np.sqrt(np.mean(raw.astype(float) ** 2))
    assert not got[16_000:16_640].any()
