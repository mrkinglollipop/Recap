"""A fake Apple: keys the tests generate themselves, the key set they serve, a fetch that records its calls, and identity
tokens signed with those keys. Nothing here reaches a network, and no real Apple key, team id or secret appears.

Keys are generated lazily, once per process, in a module-level cache (not a session fixture: `Harness` is also
constructed directly inside tests), so a Harness that never signs anyone in generates nothing."""
import base64
import hashlib
import hmac
import json
import threading

from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec, padding, rsa
from cryptography.hazmat.primitives.asymmetric.utils import decode_dss_signature

from recap_server.apple import nonce_claim_for
from recap_server.config import APPLE_AUDIENCE, APPLE_ISSUER

SUB = '001234.0123456789abcdef0123456789abcdef.0123'  # The shape of a real `sub`; made up.
MISSING = object()  # A claim value that leaves the claim out.

# name: (kind, bits or curve, kid, alg)
SPECS = {
    'rsa': ('RSA', 2048, 'fake-rsa-1', 'RS256'),
    'rsa2': ('RSA', 2048, 'fake-rsa-2', 'RS256'),  # A rotated key, served only when a test says so.
    'other': ('RSA', 2048, 'fake-rsa-other', 'RS256'),  # Never served: for forged signatures.
    'ec': ('EC', 'P-256', 'fake-ec-1', 'ES256'),
    'weak': ('RSA', 1024, 'fake-rsa-weak', 'RS256'),
}
_KEYS = {}
_KEYS_LOCK = threading.Lock()


def private_key(name):
    with _KEYS_LOCK:
        if name not in _KEYS:
            kind, size, _kid, _alg = SPECS[name]
            _KEYS[name] = (rsa.generate_private_key(public_exponent=65537, key_size=size) if kind == 'RSA'
                           else ec.generate_private_key(ec.SECP256R1()))
        return _KEYS[name]


def b64url(raw):
    return base64.urlsafe_b64encode(raw).rstrip(b'=').decode()


def _uint(value, length=None):
    return b64url(value.to_bytes(length or (value.bit_length() + 7) // 8, 'big'))


def jwk(name, **changes):
    """The public JWK of a named key, with any field changed (a value of MISSING removes it)."""
    kind, _size, kid, alg = SPECS[name]
    numbers = private_key(name).public_key().public_numbers()
    if kind == 'RSA':
        found = {'kty': 'RSA', 'kid': kid, 'use': 'sig', 'alg': alg, 'n': _uint(numbers.n), 'e': _uint(numbers.e)}
    else:
        found = {'kty': 'EC', 'kid': kid, 'use': 'sig', 'alg': alg, 'crv': 'P-256',
                 'x': _uint(numbers.x, 32), 'y': _uint(numbers.y, 32)}
    for key, value in changes.items():
        if value is MISSING:
            found.pop(key, None)
        else:
            found[key] = value
    return found


def public_pem(name):
    return private_key(name).public_key().public_bytes(serialization.Encoding.PEM,
                                                       serialization.PublicFormat.SubjectPublicKeyInfo)


def encode_part(value):
    if isinstance(value, (bytes, bytearray)):
        return b64url(bytes(value))
    return b64url(json.dumps(value, separators=(',', ':')).encode())


def sign(signing_input, key, alg):
    """The signature bytes. `key` is a key name, ('hs256', secret) for HMAC, or 'none' for an empty signature."""
    if key == 'none':
        return b''
    if isinstance(key, tuple) and key[0] == 'hs256':
        return hmac.new(key[1], signing_input, hashlib.sha256).digest()
    private = private_key(key)
    if SPECS[key][0] == 'RSA':
        return private.sign(signing_input, padding.PKCS1v15(), hashes.SHA256())
    r, s = decode_dss_signature(private.sign(signing_input, ec.ECDSA(hashes.SHA256())))
    return r.to_bytes(32, 'big') + s.to_bytes(32, 'big')


class FakeApple:
    """The key set and the fetch seam. `served` names the keys in the set; `extra` adds raw JWK dicts; `body` replaces
    the set's bytes. `failing` makes the fetch raise; `blocked` (an Event) makes it wait for the event or its timeout,
    then raise as a timeout would."""

    def __init__(self, clock=None):
        self.clock = clock
        self.served = ['rsa', 'ec']
        self.extra = []
        self.body = None
        self.failing = False
        self.blocked = None
        self.calls = []
        self.lock = threading.Lock()

    # -- The network seam. ----------------------------------------------------------------------------------------------

    def jwks(self):
        return {'keys': [jwk(name) for name in self.served] + list(self.extra)}

    def jwks_bytes(self):
        return self.body if self.body is not None else json.dumps(self.jwks()).encode()

    def fetch(self, url, *, timeout, max_bytes):
        with self.lock:
            self.calls.append((url, timeout, max_bytes))
        if self.blocked is not None:
            self.blocked.wait(timeout)
            raise TimeoutError('timed out')
        if self.failing:
            raise OSError('unreachable')
        return self.jwks_bytes()

    @property
    def fetches(self):
        with self.lock:
            return len(self.calls)

    # -- Tokens. --------------------------------------------------------------------------------------------------------

    def claims(self, raw_nonce, **claims):
        now = self.clock.now_ms() // 1000
        found = {'iss': APPLE_ISSUER, 'aud': APPLE_AUDIENCE, 'sub': SUB, 'iat': now, 'exp': now + 600,
                 'nonce': nonce_claim_for(raw_nonce) if raw_nonce is not None else MISSING,
                 'nonce_supported': True}
        found.update(claims)
        return {k: v for k, v in found.items() if v is not MISSING}

    def token(self, raw_nonce, *, key='rsa', header=None, extra_header=None, alg=None, signature=None,
              claims_part=None, **claims):
        """An identity token for `raw_nonce`, with valid claims unless changed. `header` replaces the header, and
        `extra_header` adds to it. `alg` names the header's algorithm (default: the key's). `signature` replaces the
        signature bytes, and `claims_part` the claims (bytes are used raw, before base64url)."""
        if header is None:
            spec = SPECS.get(key) if isinstance(key, str) else None
            header = {'alg': alg or (spec[3] if spec else 'HS256' if isinstance(key, tuple) else 'none'),
                      'kid': spec[2] if spec else SPECS['rsa'][2]}
        header = {**header, **(extra_header or {})}
        first = encode_part(header)
        second = encode_part(claims_part if claims_part is not None else self.claims(raw_nonce, **claims))
        signing_input = (first + '.' + second).encode()
        raw = signature if signature is not None else sign(signing_input, key, header.get('alg'))
        return first + '.' + second + '.' + b64url(raw)


# -- Helpers for the route tests. ---------------------------------------------------------------------------------------

def signature_of(token):
    """The raw signature bytes of a token, to copy onto another."""
    part = token.rsplit('.', 1)[1]
    return base64.urlsafe_b64decode(part + '=' * (-len(part) % 4))


def issue_nonce(client):
    response = client.post('/v1/auth/apple/nonce')
    assert response.status_code == 200, response.text
    return response.json()['nonce']


def sign_in_body(token, raw_nonce, **extra):
    return {'identityToken': token, 'nonce': raw_nonce, **extra}


def counts(harness):
    """(accounts, sessions, Apple identities)."""
    return harness.rows('SELECT (SELECT count(*) FROM account), (SELECT count(*) FROM session), '
                        '(SELECT count(*) FROM apple_identity)')[0]


def nonce_live(harness, raw_nonce):
    from recap_server import tokens
    return harness.rows('SELECT count(*) FROM apple_nonce WHERE nonce_hash = ? AND expires_at > ?',
                        (tokens.hash_token(raw_nonce), harness.clock.now_ms()))[0][0] == 1


def sign_in(client, harness, *, raw_nonce=None, **token_args):
    """A successful sign-in with a fresh nonce and a valid token. Returns the JSON answer."""
    raw_nonce = raw_nonce or issue_nonce(client)
    response = client.post('/v1/auth/apple', json=sign_in_body(harness.apple.token(raw_nonce, **token_args), raw_nonce))
    assert response.status_code == 200, response.text
    return response.json()


def bearer(token):
    return {'Authorization': f'Bearer {token}'}
