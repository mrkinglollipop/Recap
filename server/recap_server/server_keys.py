"""Server-only token sealing with a private keyring file.

server_keys.json: {"active": "id", "keys": {"id": "base64 of 32 random bytes"}}.
This keyring can open Apple refresh tokens; it cannot open any phone-encrypted object.
"""
import base64
import hashlib
import hmac
import os
import re
import stat

from cryptography.hazmat.primitives.ciphers.aead import AESGCM

from . import apple


def private_bytes(path):
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, 'rb') as stream:
        info = os.fstat(stream.fileno())
        if not stat.S_ISREG(info.st_mode) or stat.S_IMODE(info.st_mode) != 0o400 or info.st_uid != os.geteuid():
            raise ValueError('invalid private file')
        raw = stream.read(65537)
    if len(raw) > 65536:
        raise ValueError('invalid private file')
    return raw


class TokenKeys:
    def __init__(self, path):
        doc = apple.strict_json(private_bytes(path))
        self.active = doc['active']
        self.keys = {k: base64.b64decode(v, validate=True) for k, v in doc['keys'].items()}
        if (self.active not in self.keys or not 1 <= len(self.keys) <= 64
                or any(not re.fullmatch(r'[a-z0-9-]{1,32}', k) or len(v) != 32 for k, v in self.keys.items())):
            raise ValueError('invalid keyring')

    def rate_key(self):
        return hmac.new(self.keys[self.active], b'recap/network-limits/1', hashlib.sha256).digest()

    def seal(self, token, sub):
        nonce = os.urandom(12)
        aad = ('recap/apple-refresh/1/' + sub).encode()
        return self.active.encode() + b'.' + nonce + AESGCM(self.keys[self.active]).encrypt(nonce, token.encode(), aad)

    def open(self, blob, sub):
        kid, raw = blob.split(b'.', 1)
        return AESGCM(self.keys[kid.decode()]).decrypt(raw[:12], raw[12:], ('recap/apple-refresh/1/' + sub).encode()).decode()
