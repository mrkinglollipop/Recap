import hashlib
import socket
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest import TestCase
from unittest.mock import patch

import numpy as np
import pytest

from recap_server import granite_model
from recap_server.granite_runtime import GRANITE_DIMENSIONS, GraniteEncoder
from recap_server.granite_worker import _handle


def test_roundtrip_over_unix_socket(only_loopback):
    class Model:
        def encode(self, texts, **_):
            return np.repeat([[len(text)] for text in texts], GRANITE_DIMENSIONS, axis=1)

    with TemporaryDirectory() as temp, socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as listener:
        path = str(Path(temp) / 'encoder.sock')
        listener.bind(path)
        listener.listen(1)
        listener.settimeout(4)
        only_loopback.add(path)
        encoder = GraniteEncoder(path)

        def serve():
            for _ in range(2):
                connection, _ = listener.accept()
                with connection:
                    _handle(connection, Model())

        with ThreadPoolExecutor(max_workers=1) as worker:
            served = worker.submit(serve)
            assert encoder.ready()
            embedding = encoder.encode(['Bread', '🥖' * 4096])
            assert embedding.dtype == np.float32
            assert embedding.shape == (2, GRANITE_DIMENSIONS)
            np.testing.assert_array_equal(embedding[:, 0], [5, 4096])
            served.result()


def test_missing_socket_error_is_sanitized(only_loopback):
    with TemporaryDirectory() as temp:
        path = str(Path(temp) / 'missing.sock')
        only_loopback.add(path)
        with pytest.raises(RuntimeError, match='^Granite encoder unavailable$'):
            GraniteEncoder(path).encode(['Private query'])


class GraniteRuntimeTests(TestCase):
    def test_checkpoint_integrity_rejects_same_size_corruption(self):
        config = b'{}'
        weights = b'model'
        config_oid = hashlib.sha1(b'blob 2\0' + config, usedforsecurity=False).hexdigest()
        weights_oid = hashlib.sha256(weights).hexdigest()
        manifest = {'1_Pooling/config.json': (len(config), config_oid),
                    'model.safetensors': (len(weights), weights_oid)}
        with TemporaryDirectory() as temp, patch.object(granite_model, 'MODEL_FILES', manifest):
            root = Path(temp)
            (root / '1_Pooling').mkdir()
            (root / '1_Pooling/config.json').write_bytes(config)
            (root / 'model.safetensors').write_bytes(weights)
            granite_model.verify_snapshot(root)
            (root / 'model.safetensors').write_bytes(b'abcde')
            with self.assertRaisesRegex(ValueError, 'Corrupt Granite model file'):
                granite_model.verify_snapshot(root)
