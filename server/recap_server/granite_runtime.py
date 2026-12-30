"""Local protocol for the network-isolated Granite inference container."""

import json
import socket
import struct
import time
from pathlib import Path

GRANITE_MODEL = 'ibm-granite/granite-embedding-english-r2'
GRANITE_REVISION = '47ea694b257b703fee9253d75c2b1f2985180498'
# Update when the model or any vector-producing settings change.
GRANITE_MODEL_VERSION = f'{GRANITE_MODEL}@{GRANITE_REVISION}:cls512-v1'
GRANITE_DIMENSIONS = 768
MAX_BATCH = 16
MAX_TEXT_CHARS = 4096
MAX_REQUEST_BYTES = 1024 * 1024
SOCKET_TIMEOUT = 4.0
_FRAME_LENGTH = struct.Struct('!I')
_READY = b'ready'


def _remaining(deadline):
    remaining = deadline - time.monotonic()
    if remaining <= 0:
        raise TimeoutError('Granite exchange timed out')
    return remaining


def _recv_exact(sock, size, deadline):
    data = bytearray(size)
    pending = memoryview(data)
    while pending:
        sock.settimeout(_remaining(deadline))
        received = sock.recv_into(pending)
        if not received:
            raise EOFError('Incomplete Granite response')
        pending = pending[received:]
    return data


def recv_frame(sock, maximum, deadline):
    size = _FRAME_LENGTH.unpack(_recv_exact(sock, _FRAME_LENGTH.size, deadline))[0]
    if size > maximum:
        raise ValueError('Granite frame too large')
    return _recv_exact(sock, size, deadline)


def send_frame(sock, body, deadline):
    sock.settimeout(_remaining(deadline))
    sock.sendall(_FRAME_LENGTH.pack(len(body)) + body)


def valid_inputs(texts):
    return (isinstance(texts, list) and len(texts) <= MAX_BATCH
            and all(isinstance(text, str) and 0 < len(text) <= MAX_TEXT_CHARS for text in texts))


class GraniteEncoder:
    """One local RPC per batch. The caller handles fallback when it is unavailable."""

    def __init__(self, socket_path: Path | str):
        self.socket_path = str(socket_path)

    def _exchange(self, texts, response_size):
        deadline = time.monotonic() + SOCKET_TIMEOUT
        try:
            body = json.dumps([GRANITE_MODEL_VERSION, texts], ensure_ascii=True, separators=(',', ':')).encode('ascii')
            if len(body) > MAX_REQUEST_BYTES:
                raise ValueError('Granite request too large')
            with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as sock:
                sock.settimeout(_remaining(deadline))
                sock.connect(self.socket_path)
                send_frame(sock, body, deadline)
                response = recv_frame(sock, response_size, deadline)
                if len(response) != response_size:
                    raise ValueError('Unexpected Granite response size')
                return response
        except TimeoutError:
            raise TimeoutError('Granite exchange timed out') from None
        except (OSError, EOFError, ValueError):
            raise RuntimeError('Granite encoder unavailable') from None

    def ready(self):
        return self._exchange([], len(_READY)) == _READY

    def encode(self, texts):
        import numpy as np

        if not valid_inputs(texts):
            raise ValueError('Invalid Granite input batch')
        if not texts:
            return np.empty((0, GRANITE_DIMENSIONS), dtype=np.float32)
        response = self._exchange(texts, 4 * len(texts) * GRANITE_DIMENSIONS)
        return np.frombuffer(response, dtype='<f4').reshape(len(texts), GRANITE_DIMENSIONS)
