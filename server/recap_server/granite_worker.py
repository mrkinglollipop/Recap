"""One offline CPU model shared over a private Unix socket."""

import argparse
import fcntl
import json
import os
import socket
import stat
import sys
import threading
import time
from pathlib import Path

from .granite_model import verify_snapshot
from .granite_runtime import (
    GRANITE_DIMENSIONS, GRANITE_MODEL_VERSION, MAX_REQUEST_BYTES, SOCKET_TIMEOUT,
    GraniteEncoder, _READY, recv_frame, send_frame, valid_inputs,
)

MODEL_SEQUENCE_TOKENS = 512
MODEL_BATCH = 4
CPU_THREADS = 2
INFERENCE_TIMEOUT = 6.0


def _stop_stalled_worker():
    print('Granite inference timed out', file=sys.stderr, flush=True)
    os._exit(70)  # The container restarts a model that cannot return from native inference.


def _load_model(root):
    verify_snapshot(root)
    # These also cover a manual invocation that did not inherit the image's env.
    os.environ.update(HF_HUB_OFFLINE='1', TRANSFORMERS_OFFLINE='1',
                      HF_HUB_DISABLE_TELEMETRY='1', TOKENIZERS_PARALLELISM='false')
    import torch
    from sentence_transformers import SentenceTransformer

    torch.set_num_threads(CPU_THREADS)
    torch.set_num_interop_threads(1)
    model = SentenceTransformer(str(root.resolve()), device='cpu', local_files_only=True,
                                trust_remote_code=False, model_kwargs={'use_safetensors': True})
    model.max_seq_length = MODEL_SEQUENCE_TOKENS
    return model


def _encode(model, texts):
    import numpy as np

    embeddings = model.encode(texts, batch_size=MODEL_BATCH, normalize_embeddings=True, show_progress_bar=False)
    vectors = np.asarray(embeddings, dtype='<f4')
    if vectors.shape != (len(texts), GRANITE_DIMENSIONS) or not np.isfinite(vectors).all():
        raise ValueError('Unexpected Granite embeddings')
    return vectors.tobytes()


def _handle(connection, model):
    deadline = time.monotonic() + SOCKET_TIMEOUT
    try:
        request = json.loads(recv_frame(connection, MAX_REQUEST_BYTES, deadline))
        if not isinstance(request, list) or len(request) != 2:
            return
        version, texts = request
        if version != GRANITE_MODEL_VERSION or not valid_inputs(texts):
            return
        if not texts:
            send_frame(connection, _READY, deadline)
            return
    except (OSError, EOFError, ValueError, RecursionError):
        return

    watchdog = threading.Timer(INFERENCE_TIMEOUT, _stop_stalled_worker)
    watchdog.daemon = True
    watchdog.start()
    try:
        response = _encode(model, texts)
    except Exception as error:
        print(f'Granite inference failed ({type(error).__name__})', file=sys.stderr, flush=True)
        return
    finally:
        watchdog.cancel()
    try:
        send_frame(connection, response, deadline)
    except OSError:
        pass  # The API gave up waiting for this request.


def serve(model_dir, socket_path):
    os.umask(0o077)
    with socket_path.with_suffix('.lock').open('a') as guard:
        fcntl.flock(guard, fcntl.LOCK_EX | fcntl.LOCK_NB)
        if socket_path.exists():
            if not stat.S_ISSOCK(socket_path.lstat().st_mode):
                raise ValueError('Unexpected file at Granite socket path')
            socket_path.unlink()
        model = _load_model(model_dir)
        _encode(model, ['Granite startup check'])
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as server:
            server.bind(str(socket_path))
            server.listen(1)
            print('Granite encoder ready', flush=True)
            while True:
                connection, _ = server.accept()
                with connection:
                    _handle(connection, model)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--model-dir', type=Path, default=Path('/models/granite'))
    parser.add_argument('--socket', type=Path, default=Path('/run/recap-granite/encoder.sock'))
    parser.add_argument('--check', action='store_true')
    args = parser.parse_args()
    try:
        if args.check:
            sys.exit(0 if GraniteEncoder(args.socket).ready() else 1)
        serve(args.model_dir, args.socket)
    except Exception as error:
        print(f'Granite worker unavailable ({type(error).__name__})', file=sys.stderr, flush=True)
        sys.exit(1)
