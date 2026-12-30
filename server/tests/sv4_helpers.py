"""Local Apple POST fake and generated test-only key files. No real credential or Apple request is used."""
import base64
import json

from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.hazmat.primitives.serialization import Encoding, PrivateFormat, NoEncryption

from conftest import Harness


class ApplePost:
    def __init__(self):
        self.harness = None
        self.calls = []
        self.exchange_status = 200
        self.revoke_status = 200
        self.response_sub = None
        self.hook = None

    def __call__(self, url, *, data, timeout, max_bytes):
        self.calls.append((url, data.copy(), timeout, max_bytes))
        if self.hook:
            self.hook()
        if url.endswith('/token'):
            extra = {'sub': self.response_sub} if self.response_sub else {}
            token = self.harness.apple.token(None, **extra)
            return self.exchange_status, json.dumps({'refresh_token': 'test-refresh-token', 'id_token': token}).encode()
        return self.revoke_status, b''


def configured(tmp_path, **overrides):
    p8 = tmp_path / 'test-siwa.p8'
    key = ec.generate_private_key(ec.SECP256R1())
    p8.write_bytes(key.private_bytes(Encoding.PEM, PrivateFormat.PKCS8, NoEncryption()))
    p8.chmod(0o400)
    keyring = tmp_path / 'test-server-keys.json'
    keyring.write_text(json.dumps({'active': 'test', 'keys': {'test': base64.b64encode(b'k' * 32).decode()}}))
    keyring.chmod(0o400)
    post = ApplePost()
    overrides.setdefault('apple_team_id', 'TEAMID1234')
    h = Harness(tmp_path, apple_post=post, apple_key_id='TESTKEY123', apple_private_key_file=p8,
                server_keys_file=keyring, **overrides)
    post.harness = h
    return h, post, key


def deletion_body(client, h, headers, *, code='new-code'):
    nonce = client.post('/v1/me/proof/apple/nonce', headers=headers).json()['nonce']
    return {'identityToken': h.apple.token(nonce), 'nonce': nonce, 'authorizationCode': code}
