"""A passkey in software, so the tests run the real library on real signatures. It answers what the server's options ask,
and every field a stranger controls can be set wrong."""
import base64
import hashlib
import json
import secrets

import cbor2
from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.asymmetric import ec

RP = 'localhost'
ORIGIN = f'https://{RP}'
PRESENT, VERIFIED, ATTESTED = 0x01, 0x04, 0x40
UNSET = object()


def b64(raw):
    return base64.urlsafe_b64encode(raw).rstrip(b'=').decode()


def unb64(text):
    return base64.urlsafe_b64decode(text + '=' * (-len(text) % 4))


def cose_of(public_key, *, alg=-7, crv=1, size=32):
    numbers = public_key.public_numbers()
    return cbor2.dumps({1: 2, 3: alg, -1: crv, -2: numbers.x.to_bytes(size, 'big'), -3: numbers.y.to_bytes(size, 'big')})


class SoftKey:
    def __init__(self, *, count=0, counts=False):
        self.key = ec.generate_private_key(ec.SECP256R1())
        self.id = secrets.token_bytes(20)
        self.count, self.counts = count, counts
        self.handle = None

    def _client_data(self, kind, challenge, origin, extra):
        return json.dumps({'type': kind, 'challenge': challenge, 'origin': origin, **(extra or {})},
                          separators=(',', ':')).encode()

    def attest(self, options, *, origin=ORIGIN, rp=RP, flags=PRESENT | VERIFIED | ATTESTED, kind='webauthn.create', extra=None,
               fmt='none', statement=None, cose=None, attested_id=None, raw_id=None, transports=('hybrid', 'internal')):
        self.handle = unb64(options['user']['id'])
        client = self._client_data(kind, options['challenge'], origin, extra)
        attested = self.id if attested_id is None else attested_id
        auth_data = (hashlib.sha256(rp.encode()).digest() + bytes([flags]) + self.count.to_bytes(4, 'big') + bytes(16)
                     + len(attested).to_bytes(2, 'big') + attested + (cose or cose_of(self.key.public_key())))
        if statement == 'self':  # Packed self-attestation: valid, and signed with the new key itself.
            signature = self.key.sign(auth_data + hashlib.sha256(client).digest(), ec.ECDSA(hashes.SHA256()))
            statement = {'alg': -7, 'sig': signature}
        attestation = cbor2.dumps({'fmt': fmt, 'attStmt': statement or {}, 'authData': auth_data})
        sent = self.id if raw_id is None else raw_id
        return {'id': b64(sent), 'rawId': b64(sent), 'type': 'public-key', 'clientExtensionResults': {},
                'response': {'clientDataJSON': b64(client), 'attestationObject': b64(attestation),
                             'transports': list(transports)}}

    def sign(self, challenge, *, origin=ORIGIN, rp=RP, flags=PRESENT | VERIFIED, kind='webauthn.get', extra=None,
             handle=UNSET, count=None, bad_signature=False):
        """`challenge` is the options' own text. A counting passkey goes up by one each time, as a real one does."""
        if count is None:
            self.count += 1 if self.counts else 0
            count = self.count
        client = self._client_data(kind, challenge, origin, extra)
        auth_data = hashlib.sha256(rp.encode()).digest() + bytes([flags]) + count.to_bytes(4, 'big')
        signed = auth_data + hashlib.sha256(client + (b'x' if bad_signature else b'')).digest()
        response = {'clientDataJSON': b64(client), 'authenticatorData': b64(auth_data),
                    'signature': b64(self.key.sign(signed, ec.ECDSA(hashes.SHA256())))}
        chosen = self.handle if handle is UNSET else handle
        if chosen is not None:
            response['userHandle'] = b64(chosen)
        return {'id': b64(self.id), 'rawId': b64(self.id), 'type': 'public-key', 'clientExtensionResults': {},
                'response': response}
