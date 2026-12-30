"""Row SV2's "Done when": the identity-token checks of addendum 3.1, through the real route, the real verifier and the
real key cache. Every refused case answers 401 apple-refused, creates no account, session or identity row, and leaves
its nonce live (a correct token for that nonce still signs in afterwards)."""
import base64
import json

import pytest

from apple_fakes import (MISSING, SPECS, SUB, b64url, counts, issue_nonce, jwk, nonce_live, private_key, public_pem,
                         sign_in, sign_in_body, signature_of)
from conftest import Harness
from recap_server import apple
from recap_server.config import APPLE_AUDIENCE, APPLE_ISSUER, MINUTE_MS, SECOND_MS

RSA_KID = SPECS['rsa'][2]
EC_KID = SPECS['ec'][2]


def _n_bytes():
    return private_key('rsa').public_key().public_numbers().n.to_bytes(256, 'big')


def _refused(client, harness, raw, token, **extra):
    before = counts(harness)
    response = client.post('/v1/auth/apple', json=sign_in_body(token, raw, **extra))
    assert response.status_code == 401, response.text
    assert response.json() == {'error': 'apple-refused'}
    assert counts(harness) == before
    assert nonce_live(harness, raw), 'a refused token must not spend its nonce'


def _still_signs_in(client, harness, raw):
    """The nonce a refused token named still works with a correct token."""
    answer = sign_in(client, harness, raw_nonce=raw)
    assert answer['created'] in (True, False)


def _now_s(harness):
    return harness.clock.now_ms() // 1000


# name -> function(apple, raw, harness) giving a token that must be refused.
BAD_TOKENS = {
    'forged-signature': lambda a, raw, h: a.token(raw, key='other', header={'alg': 'RS256', 'kid': RSA_KID}),
    'claim-changed-after-signing': lambda a, raw, h: a.token(
        raw, sub='someone-else', signature=signature_of(a.token(raw))),
    'alg-none': lambda a, raw, h: a.token(raw, key='none', header={'alg': 'none', 'kid': RSA_KID}),
    'alg-None': lambda a, raw, h: a.token(raw, key='none', header={'alg': 'None', 'kid': RSA_KID}),
    'alg-NONE': lambda a, raw, h: a.token(raw, key='none', header={'alg': 'NONE', 'kid': RSA_KID}),
    'alg-none-copied-signature': lambda a, raw, h: a.token(
        raw, header={'alg': 'none', 'kid': RSA_KID}, signature=signature_of(a.token(raw))),
    'alg-None-copied-signature': lambda a, raw, h: a.token(
        raw, header={'alg': 'None', 'kid': RSA_KID}, signature=signature_of(a.token(raw))),
    'alg-NONE-copied-signature': lambda a, raw, h: a.token(
        raw, header={'alg': 'NONE', 'kid': RSA_KID}, signature=signature_of(a.token(raw))),
    'hs256-public-pem': lambda a, raw, h: a.token(
        raw, key=('hs256', public_pem('rsa')), header={'alg': 'HS256', 'kid': RSA_KID}),
    'hs256-jwk-n': lambda a, raw, h: a.token(raw, key=('hs256', _n_bytes()), header={'alg': 'HS256', 'kid': RSA_KID}),
    'hs256-empty-secret': lambda a, raw, h: a.token(raw, key=('hs256', b''), header={'alg': 'HS256', 'kid': RSA_KID}),
    'iss-trailing-slash': lambda a, raw, h: a.token(raw, iss=APPLE_ISSUER + '/'),
    'iss-http': lambda a, raw, h: a.token(raw, iss='http://appleid.apple.com'),
    'iss-other-host': lambda a, raw, h: a.token(raw, iss='https://appleid.example.com'),
    'iss-missing': lambda a, raw, h: a.token(raw, iss=MISSING),
    'aud-other-bundle': lambda a, raw, h: a.token(raw, aud='com.example.other'),
    'aud-array-with-ours': lambda a, raw, h: a.token(raw, aud=[APPLE_AUDIENCE]),
    'aud-missing': lambda a, raw, h: a.token(raw, aud=MISSING),
    'exp-now': lambda a, raw, h: a.token(raw, exp=_now_s(h)),
    'exp-1s-past': lambda a, raw, h: a.token(raw, exp=_now_s(h) - 1),
    'iat-10min-1s-old': lambda a, raw, h: a.token(raw, iat=_now_s(h) - 601),
    'iat-61s-ahead': lambda a, raw, h: a.token(raw, iat=_now_s(h) + 61),
    'exp-float': lambda a, raw, h: a.token(raw, exp=_now_s(h) + 600.0),
    'exp-bool': lambda a, raw, h: a.token(raw, exp=True),
    'exp-string': lambda a, raw, h: a.token(raw, exp=str(_now_s(h) + 600)),
    'exp-missing': lambda a, raw, h: a.token(raw, exp=MISSING),
    'iat-float': lambda a, raw, h: a.token(raw, iat=float(_now_s(h))),
    'iat-bool': lambda a, raw, h: a.token(raw, iat=True),
    'iat-string': lambda a, raw, h: a.token(raw, iat=str(_now_s(h))),
    'iat-missing': lambda a, raw, h: a.token(raw, iat=MISSING),
    'sub-missing': lambda a, raw, h: a.token(raw, sub=MISSING),
    'sub-empty': lambda a, raw, h: a.token(raw, sub=''),
    'sub-256-chars': lambda a, raw, h: a.token(raw, sub='s' * 256),
    'sub-number': lambda a, raw, h: a.token(raw, sub=12345),
    'nonce-missing': lambda a, raw, h: a.token(raw, nonce=MISSING),
    'nonce-raw-not-hashed': lambda a, raw, h: a.token(raw, nonce=raw),
    'nonce-number': lambda a, raw, h: a.token(raw, nonce=7),
    'nonce-non-ascii': lambda a, raw, h: a.token(raw, nonce='ñønce-☃'),
    'nonce-lone-surrogate': lambda a, raw, h: a.token(raw, claims_part=(
        '{"iss":"%s","aud":"%s","sub":"%s","iat":%d,"exp":%d,"nonce":"\\ud800"}'
        % (APPLE_ISSUER, APPLE_AUDIENCE, SUB, _now_s(h), _now_s(h) + 600)).encode()),
    'header-jku': lambda a, raw, h: a.token(raw, extra_header={'jku': 'http://127.0.0.1:1/keys'}),
    'header-x5u': lambda a, raw, h: a.token(raw, extra_header={'x5u': 'http://127.0.0.1:1/cert'}),
    'header-jwk': lambda a, raw, h: a.token(raw, extra_header={'jwk': jwk('rsa')}),
    'header-crit': lambda a, raw, h: a.token(raw, extra_header={'crit': ['exp']}),
    'header-x5c': lambda a, raw, h: a.token(raw, extra_header={'x5c': ['AAAA']}),
    'header-x5t': lambda a, raw, h: a.token(raw, extra_header={'x5t': 'AAAA'}),
    'header-no-kid': lambda a, raw, h: a.token(raw, header={'alg': 'RS256'}),
    'header-kid-number': lambda a, raw, h: a.token(raw, header={'alg': 'RS256', 'kid': 1}),
    'header-no-alg': lambda a, raw, h: a.token(raw, header={'kid': RSA_KID}),
    'header-alg-lowercase': lambda a, raw, h: a.token(raw, header={'alg': 'rs256', 'kid': RSA_KID}),
    'header-alg-PS256': lambda a, raw, h: a.token(raw, header={'alg': 'PS256', 'kid': RSA_KID}),
    'unknown-kid': lambda a, raw, h: a.token(raw, header={'alg': 'RS256', 'kid': 'nobody'}),
    'es256-jwk-header-says-rs256': lambda a, raw, h: a.token(raw, key='rsa', header={'alg': 'RS256', 'kid': EC_KID}),
    'rs256-jwk-header-says-es256': lambda a, raw, h: a.token(raw, key='ec', header={'alg': 'ES256', 'kid': RSA_KID}),
    'es256-der-signature': lambda a, raw, h: _der_es256(a, raw),
}


def _der_es256(a, raw):
    """A valid ES256 signature in DER form, not raw r||s: the length check refuses it."""
    from cryptography.hazmat.primitives import hashes
    from cryptography.hazmat.primitives.asymmetric import ec
    good = a.token(raw, key='ec')
    first, second, _ = good.split('.')
    der = private_key('ec').sign((first + '.' + second).encode(), ec.ECDSA(hashes.SHA256()))
    return first + '.' + second + '.' + b64url(der)


@pytest.mark.parametrize('case', sorted(BAD_TOKENS))
def test_a_bad_token_is_refused_creates_nothing_and_keeps_its_nonce(harness, client, case):
    raw = issue_nonce(client)
    _refused(client, harness, raw, BAD_TOKENS[case](harness.apple, raw, harness))
    _still_signs_in(client, harness, raw)


def test_the_edges_that_are_accepted(harness, client):
    """exp 1 s ahead; iat exactly 10 minutes old; iat 59 s and 60 s ahead. All ES256 and RS256 alike."""
    now = _now_s(harness)
    for claims in ({'exp': now + 1}, {'iat': now - 600}, {'iat': now + 59}, {'iat': now + 60}):
        for key in ('rsa', 'ec'):
            sign_in(client, harness, key=key, **claims)


def test_es256_with_a_p256_jwk_signs_in(harness, client):
    answer = sign_in(client, harness, key='ec')
    assert answer['created'] is True


def test_a_jwk_with_no_alg_and_a_1024_bit_rsa_jwk_are_not_usable(tmp_path):
    harness = Harness(tmp_path)
    harness.apple.extra = [jwk('rsa2', alg=MISSING), jwk('weak')]
    with harness.client() as client:
        for key in ('rsa2', 'weak'):
            raw = issue_nonce(client)
            _refused(client, harness, raw, harness.apple.token(raw, key=key))
        sign_in(client, harness)  # The usable keys in the same set still work.


def test_a_reused_nonce_is_refused(harness, client):
    raw = issue_nonce(client)
    token = harness.apple.token(raw)
    first = client.post('/v1/auth/apple', json=sign_in_body(token, raw))
    assert first.status_code == 200
    before = counts(harness)
    again = client.post('/v1/auth/apple', json=sign_in_body(token, raw))
    assert again.status_code == 401 and again.json() == {'error': 'apple-refused'}
    fresh = harness.apple.token(raw, iat=_now_s(harness) - 1)  # a new valid token naming the spent nonce
    assert fresh != token
    assert client.post('/v1/auth/apple', json=sign_in_body(fresh, raw)).json() == {'error': 'apple-refused'}
    assert counts(harness) == before


def test_a_wrong_nonce_is_refused_and_both_stay_live(harness, client):
    a, b = issue_nonce(client), issue_nonce(client)
    _refused(client, harness, b, harness.apple.token(a))  # the claim is for A, the body sends B
    assert nonce_live(harness, a) and nonce_live(harness, b)
    assert sign_in(client, harness, raw_nonce=b)['created'] is True


def test_a_nonce_never_issued_is_refused(harness, client):
    from recap_server import tokens
    raw = tokens.new_token()
    response = client.post('/v1/auth/apple', json=sign_in_body(harness.apple.token(raw), raw))
    assert response.status_code == 401 and response.json() == {'error': 'apple-refused'}
    assert counts(harness) == (0, 0, 0)


# -- Malformed tokens, through the verifier itself. --------------------------------------------------------------------

def _verify(harness, token, raw):
    return apple.verify_identity_token(token, raw, keys=harness.app.state.context.apple_keys,
                                       audience=harness.config.apple_audience, now_ms=harness.clock.now_ms(),
                                       config=harness.config)


def _part(value):
    return b64url(json.dumps(value).encode()) if not isinstance(value, bytes) else b64url(value)


ALPHABET = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_'


def _stray_bits(last):
    """The same data bits as `last` with a padding bit set. A 256-byte signature ends in 4 padding bits."""
    return ALPHABET[ALPHABET.index(last) | 1]


def _malformed(harness, raw):
    good = harness.apple.token(raw)
    first, second, third = good.split('.')
    header = json.dumps({'alg': 'RS256', 'kid': RSA_KID})
    return {
        'two-parts': first + '.' + second,
        'four-parts': good + '.' + third,
        'padded-header': first + '=.' + second + '.' + third,
        'padded-signature': good + '==',
        'standard-base64-chars': first + '.' + second + '.' + third.replace('-', '+').replace('_', '/') + '+/',
        'empty-signature-part': first + '.' + second + '.',
        'empty-header-part': '.' + second + '.' + third,
        'non-canonical-base64': first + '.' + second + '.' + third[:-1] + _stray_bits(third[-1]),
        'invalid-utf8-header': _part(b'\xff\xfe{}') + '.' + second + '.' + third,
        'invalid-utf8-claims': first + '.' + _part(b'{"sub":"\xff"}') + '.' + third,
        'header-not-object': _part(['RS256']) + '.' + second + '.' + third,
        'claims-not-object': first + '.' + _part('claims') + '.' + third,
        'duplicate-header-keys': _part(('{"alg":"RS256","kid":"%s","alg":"RS256"}' % RSA_KID).encode())
                                 + '.' + second + '.' + third,
        'duplicate-claim-keys': harness.apple.token(raw, claims_part=(
            '{"iss":"%s","aud":"%s","sub":"%s","sub":"other","iat":%d,"exp":%d,"nonce":"%s"}'
            % (APPLE_ISSUER, APPLE_AUDIENCE, SUB, _now_s(harness), _now_s(harness) + 600,
               apple.nonce_claim_for(raw))).encode()),
        'nan-in-claims': harness.apple.token(raw, claims_part=(
            '{"iss":"%s","aud":"%s","sub":"%s","iat":%d,"exp":NaN,"nonce":"%s"}'
            % (APPLE_ISSUER, APPLE_AUDIENCE, SUB, _now_s(harness), apple.nonce_claim_for(raw))).encode()),
        'infinity-in-claims': harness.apple.token(raw, claims_part=(
            '{"iss":"%s","aud":"%s","sub":"%s","iat":Infinity,"exp":1,"nonce":"%s"}'
            % (APPLE_ISSUER, APPLE_AUDIENCE, SUB, apple.nonce_claim_for(raw))).encode()),
        'bom-header': _part(('﻿' + header).encode()) + '.' + second + '.' + third,
        'deeply-nested-header': _part(b'[' * 1400) + '.e30.AAAA',
        'not-a-string': None,
        'empty': '',
    }


def test_malformed_tokens_are_refused_and_never_fetch(harness, client):
    raw = issue_nonce(client)
    cases = _malformed(harness, raw)
    garbage = [harness.apple.token(raw, key='none', header={'alg': 'none', 'kid': RSA_KID}),
               harness.apple.token(raw, key=('hs256', public_pem('rsa')), header={'alg': 'HS256', 'kid': RSA_KID}),
               harness.apple.token(raw, aud=[APPLE_AUDIENCE])]
    for name, token in [*cases.items(), *(('garbage', g) for g in garbage)]:
        with pytest.raises(apple.Refused):
            _verify(harness, token, raw)
        if isinstance(token, str) and 0 < len(token) <= apple.TOKEN_MAX:
            response = client.post('/v1/auth/apple', json=sign_in_body(token, raw))
            assert response.status_code == 401 and response.json() == {'error': 'apple-refused'}, name
    assert harness.apple.fetches == 0, 'a token refused from its own bytes must never fetch keys'
    assert nonce_live(harness, raw) and counts(harness) == (0, 0, 0)


def test_a_header_nested_thousands_deep_is_a_refusal_not_a_500(harness, client):
    with pytest.raises(RecursionError):
        apple.strict_json(b'[' * 100_000)  # The parser's own failure; the verifier turns any of these into Refused.
    raw = 'a' * 43
    with pytest.raises(apple.Refused):
        _verify(harness, _part(b'[' * 5000) + '.e30.AAAA', raw)
    with pytest.raises(apple.Refused):
        _verify(harness, _part(b'[' * 1500) + '.e30.AAAA', raw)
    with pytest.raises(apple.Refused):
        _verify(harness, _part(b'[' * 1500 + b']' * 1500) + '.e30.AAAA', raw)  # over TOKEN_MAX
    nested = _part(b'[' * 1500) + '.e30.AAAA'
    assert len(nested) <= apple.TOKEN_MAX
    response = client.post('/v1/auth/apple', json=sign_in_body(nested, issue_nonce(client)))
    assert response.status_code == 401 and response.json() == {'error': 'apple-refused'}


def test_a_token_over_2048_characters_is_refused_by_the_verifier(harness):
    raw = 'b' * 43
    token = harness.apple.token(raw, padding='x' * 1500)
    assert len(token) > apple.TOKEN_MAX
    with pytest.raises(apple.Refused):
        _verify(harness, token, raw)
    assert harness.apple.fetches == 0


def _errors():
    from cryptography.exceptions import InvalidSignature, UnsupportedAlgorithm
    return [TypeError, ValueError, UnicodeDecodeError, RecursionError, InvalidSignature, UnsupportedAlgorithm,
            KeyError, OverflowError]


@pytest.mark.parametrize('error', _errors(), ids=lambda e: e.__name__)
def test_any_exception_inside_is_the_one_refusal_with_no_text(harness, monkeypatch, error):
    raw = 'c' * 43
    token = harness.apple.token(raw)

    def explode(*_args, **_kwargs):
        if error is UnicodeDecodeError:
            raise UnicodeDecodeError('utf-8', token.encode(), 0, 1, 'secret ' + token)
        raise error('secret text from the token ' + token)
    monkeypatch.setattr(apple, '_check_signature', explode)
    with pytest.raises(apple.Refused) as caught:
        _verify(harness, token, raw)
    assert str(caught.value) == '' and caught.value.__context__ is None and caught.value.__cause__ is None


def test_strict_base64url():
    assert apple.decoded('AQAB') == b'\x01\x00\x01'
    for bad in ('AQAB=', 'AQ+B', 'AQ/B', 'AQ B', '', 'AR', None, 5):
        assert apple.decoded(bad) is None, bad
    # 'AR' decodes to the same byte as 'AQ' with stray padding bits: the standard decoder accepts it, strict does not.
    assert base64.urlsafe_b64decode('AR==') == b'\x01' and apple.decoded('AQ') == b'\x01'


def test_the_header_alg_must_equal_the_keys_own_alg(harness):
    """Defence in depth. A real key set cannot hold an RSA key that declares ES256 (`parse_key_set` pairs kty with alg),
    so this hands the verifier a key table that does, to show the header-versus-key check refuses on its own."""
    rsa_key = private_key('rsa').public_key()

    class Table:
        def __init__(self, alg):
            self.alg = alg

        def get(self, kid):
            return apple.Jwk(kid, self.alg, rsa_key)
    raw = 'd' * 43
    token = harness.apple.token(raw)  # RS256, by that RSA key
    args = dict(audience=harness.config.apple_audience, now_ms=harness.clock.now_ms(), config=harness.config)
    assert apple.verify_identity_token(token, raw, keys=Table('RS256'), **args).sub == SUB
    with pytest.raises(apple.Refused):
        apple.verify_identity_token(token, raw, keys=Table('ES256'), **args)


# -- Fix 1, finding 3: every claim refusal comes before any key is asked for. ------------------------------------------

CLAIM_CASES = ['iss-trailing-slash', 'iss-http', 'iss-other-host', 'iss-missing',
               'aud-other-bundle', 'aud-array-with-ours', 'aud-missing',
               'exp-now', 'exp-1s-past', 'exp-float', 'exp-bool', 'exp-string', 'exp-missing',
               'iat-10min-1s-old', 'iat-61s-ahead', 'iat-float', 'iat-bool', 'iat-string', 'iat-missing',
               'sub-missing', 'sub-empty', 'sub-256-chars', 'sub-number',
               'nonce-missing', 'nonce-raw-not-hashed', 'nonce-number', 'nonce-non-ascii', 'nonce-lone-surrogate']


def test_the_claim_cases_cover_every_claim():
    assert {case.split('-')[0] for case in CLAIM_CASES} == {'iss', 'aud', 'exp', 'iat', 'sub', 'nonce'}
    assert set(CLAIM_CASES) <= set(BAD_TOKENS)


@pytest.mark.parametrize('case', CLAIM_CASES)
def test_a_claim_refusal_fetches_nothing_on_a_cold_cache(harness, client, case):
    raw = issue_nonce(client)
    _refused(client, harness, raw, BAD_TOKENS[case](harness.apple, raw, harness))
    assert harness.apple.fetches == 0, 'a claim the token alone refuses must never reach the key set'


@pytest.mark.parametrize('case', CLAIM_CASES)
def test_a_claim_refusal_under_an_unknown_kid_fetches_nothing(harness, client, case):
    """A warm cache, the throttle past, and a kid nobody has: a refetch would be allowed, so only the order of the
    checks keeps it from happening."""
    sign_in(client, harness)
    assert harness.apple.fetches == 1
    harness.clock.advance(60 * SECOND_MS)
    raw = issue_nonce(client)
    token = BAD_TOKENS[case](harness.apple, raw, harness)
    header = json.loads(base64.urlsafe_b64decode(token.split('.')[0] + '=='))
    header['kid'] = 'a-kid-nobody-has'
    first, rest = token.split('.', 1)
    _refused(client, harness, raw, b64url(json.dumps(header).encode()) + '.' + rest)
    assert harness.apple.fetches == 1
    good = harness.apple.token(raw, header={'alg': 'RS256', 'kid': 'a-kid-nobody-has'})
    _refused(client, harness, raw, good)  # the same unknown kid with valid claims does refetch: the throttle allowed it
    assert harness.apple.fetches == 2
