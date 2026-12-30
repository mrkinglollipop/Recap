"""libopus through ctypes: the same C library the phone links (Core/Audio/OpusDecoder.swift).

Only 16 kHz mono 20 ms frames (320 samples) are accepted, as on the phone. `decode(None)` asks libopus
for packet-loss concealment of exactly one lost frame. The encoder exists for tests and for turning
public sample audio into the phone's capture format; the worker itself never encodes.
"""
from __future__ import annotations

import ctypes
import ctypes.util

import numpy as np

SAMPLE_RATE = 16_000
FRAME_SAMPLES = 320
OPUS_OK = 0
OPUS_APPLICATION_VOIP = 2048
OPUS_SET_BITRATE_REQUEST = 4002


class OpusError(Exception):
    pass


def _load() -> ctypes.CDLL:
    for name in ('libopus.so.0', ctypes.util.find_library('opus'), 'libopus.dylib'):
        if not name:
            continue
        try:
            return ctypes.CDLL(name)
        except OSError:
            continue
    raise OpusError('libopus not found (install libopus0)')


_lib: ctypes.CDLL | None = None


def lib() -> ctypes.CDLL:
    global _lib
    if _lib is None:
        _lib = _load()
        _lib.opus_decoder_create.restype = ctypes.c_void_p
        _lib.opus_decoder_create.argtypes = [ctypes.c_int32, ctypes.c_int, ctypes.POINTER(ctypes.c_int)]
        _lib.opus_decoder_destroy.argtypes = [ctypes.c_void_p]
        _lib.opus_decode.restype = ctypes.c_int
        _lib.opus_decode.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_int32,
                                     ctypes.POINTER(ctypes.c_int16), ctypes.c_int, ctypes.c_int]
        _lib.opus_encoder_create.restype = ctypes.c_void_p
        _lib.opus_encoder_create.argtypes = [ctypes.c_int32, ctypes.c_int, ctypes.c_int, ctypes.POINTER(ctypes.c_int)]
        _lib.opus_encoder_destroy.argtypes = [ctypes.c_void_p]
        _lib.opus_encode.restype = ctypes.c_int32
        _lib.opus_encode.argtypes = [ctypes.c_void_p, ctypes.POINTER(ctypes.c_int16), ctypes.c_int,
                                     ctypes.c_char_p, ctypes.c_int32]
        _lib.opus_encoder_ctl.restype = ctypes.c_int
        _lib.opus_get_version_string.restype = ctypes.c_char_p
    return _lib


def version() -> str:
    return lib().opus_get_version_string().decode()


def toc_sample_count(packet: bytes, sample_rate: int = SAMPLE_RATE) -> int:
    """RFC 6716 section 3.1, as OpusTOC.sampleCount in Core/Protocol/LiveAudio.swift."""
    if not packet:
        raise OpusError('empty packet')
    toc = packet[0]
    config = toc >> 3
    if config >= 16:
        micro = 2_500 << (config & 3)
    elif config >= 12:
        micro = 10_000 << (config & 1)
    else:
        micro = (10_000, 20_000, 40_000, 60_000)[config & 3]
    code = toc & 3
    if code == 0:
        count = 1
    elif code in (1, 2):
        count = 2
    else:
        if len(packet) < 2:
            raise OpusError('truncated packet')
        count = packet[1] & 0x3F
    if count <= 0 or micro * count > 120_000:
        raise OpusError('invalid packet')
    return sample_rate * micro * count // 1_000_000


class Decoder:
    def __init__(self) -> None:
        err = ctypes.c_int(0)
        self._state = lib().opus_decoder_create(SAMPLE_RATE, 1, ctypes.byref(err))
        if not self._state or err.value != OPUS_OK:
            raise OpusError(f'opus_decoder_create failed: {err.value}')
        self._pcm = (ctypes.c_int16 * FRAME_SAMPLES)()

    def __del__(self) -> None:
        state = getattr(self, '_state', None)
        if state and _lib is not None:
            _lib.opus_decoder_destroy(state)
            self._state = None

    def decode(self, packet: bytes | None) -> np.ndarray:
        """One 20 ms frame as int16. None conceals one lost frame."""
        if packet is not None:
            if toc_sample_count(packet) != FRAME_SAMPLES:
                raise OpusError('unexpected frame size')
            n = lib().opus_decode(self._state, packet, len(packet), self._pcm, FRAME_SAMPLES, 0)
        else:
            n = lib().opus_decode(self._state, None, 0, self._pcm, FRAME_SAMPLES, 0)
        if n != FRAME_SAMPLES:
            raise OpusError(f'opus_decode returned {n}')
        return np.frombuffer(self._pcm, dtype=np.int16).copy()


class Encoder:
    def __init__(self, bitrate: int = 32_000) -> None:
        err = ctypes.c_int(0)
        self._state = lib().opus_encoder_create(SAMPLE_RATE, 1, OPUS_APPLICATION_VOIP, ctypes.byref(err))
        if not self._state or err.value != OPUS_OK:
            raise OpusError(f'opus_encoder_create failed: {err.value}')
        lib().opus_encoder_ctl(ctypes.c_void_p(self._state), ctypes.c_int(OPUS_SET_BITRATE_REQUEST), ctypes.c_int32(bitrate))
        self._out = ctypes.create_string_buffer(1275)

    def __del__(self) -> None:
        state = getattr(self, '_state', None)
        if state and _lib is not None:
            _lib.opus_encoder_destroy(state)
            self._state = None

    def encode(self, frame: np.ndarray) -> bytes:
        frame = np.ascontiguousarray(frame, dtype=np.int16)
        if frame.shape != (FRAME_SAMPLES,):
            raise OpusError('encoder takes 320 samples')
        ptr = frame.ctypes.data_as(ctypes.POINTER(ctypes.c_int16))
        n = lib().opus_encode(self._state, ptr, FRAME_SAMPLES, self._out, 1275)
        if n <= 0:
            raise OpusError(f'opus_encode returned {n}')
        return self._out.raw[:n]
