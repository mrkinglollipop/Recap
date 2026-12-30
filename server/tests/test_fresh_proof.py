"""One fresh-proof contract table for SV3 and SV4. Proof is reusable, expired at exactly five minutes.

SV4 extends FRESH_PROOF_ROUTES with add passkey, request deletion and cancel deletion.
"""
import pytest

from apple_fakes import bearer, sign_in
from recap_server import sessions
from registry_helpers import fresh_body, new_key, recovery, state, wrap_body
from test_link_apple import link_body
from softkey import SoftKey


def _writer(h, client, a):
    return 'POST', '/v1/me/writer', {'headers': a.headers}


def _apple(h, client, a):
    return 'POST', '/v1/me/apple', {'headers': a.headers, 'json': link_body(client, h, a)}


def _fresh(h, client, a):
    return 'POST', '/v1/me/keys/fresh', {'headers': a.headers, 'json': fresh_body(a.key_id)}


def _held(h, client, a):
    return 'POST', '/v1/me/keys', {'headers': a.headers,
                                'json': {'keyId': new_key(), 'held': True, 'ordinal': 2}}


def _end(h, client, a):
    b = h.session(a)
    return 'DELETE', '/v1/me/sessions/' + b.session_id, {'headers': a.headers}


def _replace(h, client, a):
    assert recovery(client, a, wrap_body()).status_code == 200
    return 'PUT', '/v1/me/recovery', {'headers': {**a.headers, 'X-Recap-Key-Id': a.key_id}, 'json': wrap_body(1)}


def _passkey_options(h, client, a):
    return 'POST', '/v1/me/passkeys/options', {'headers': a.headers}


def _passkey_add(h, client, a):
    h.clock.advance(1)
    options = client.post('/v1/me/passkeys/options', headers=a.headers).json()
    h.clock.advance(-1)
    return 'POST', '/v1/me/passkeys', {'headers': a.headers, 'json': {'credential': SoftKey().attest(options)}}


def _delete_account(h, client, a):
    return 'POST', '/v1/me/deletion', {'headers': a.headers}


def _cancel_account(h, client, a):
    return 'DELETE', '/v1/me/deletion', {'headers': a.headers}


FRESH_PROOF_ROUTES = [
    pytest.param(_writer, 204, id='writer-claim'),
    pytest.param(_apple, 204, id='link-apple'),
    pytest.param(_fresh, 200, id='start-fresh'),
    pytest.param(_held, 200, id='held-registration'),
    pytest.param(_end, 204, id='end-other-session'),
    pytest.param(_replace, 200, id='replace-recovery-code'),
    pytest.param(_passkey_options, 200, id='passkey-options'),
    pytest.param(_passkey_add, 201, id='passkey-add'),
    pytest.param(_delete_account, 200, id='request-deletion'),
    pytest.param(_cancel_account, 204, id='cancel-deletion'),
]


@pytest.mark.parametrize('build,success', FRESH_PROOF_ROUTES)
def test_exact_boundary_refuses_without_mutation_then_just_inside_succeeds(harness, client, build, success):
    a = harness.account(method='passkey')
    method, path, kwargs = build(harness, client, a)
    harness.clock.advance(sessions.PROOF_MS)
    before = state(harness)
    nonces_before = harness.rows('SELECT * FROM apple_nonce ORDER BY nonce_hash')
    response = client.request(method, path, **kwargs)
    assert response.status_code == 403 and response.json() == {'error': 'proof-needed'}
    assert state(harness) == before
    assert harness.rows('SELECT * FROM apple_nonce ORDER BY nonce_hash') == nonces_before
    assert harness.apple.fetches == 0
    harness.clock.advance(-1)
    response = client.request(method, path, **kwargs)
    assert response.status_code == success, response.text


def test_one_real_apple_proof_covers_claim_and_two_signouts(harness, client):
    signed = sign_in(client, harness)
    a = type('P', (), {'headers': bearer(signed['token']), 'account_id': signed['accountId'], 'key_id': None})()
    b, c = harness.session(a), harness.session(a)
    harness.clock.advance(6 * 60_000)
    assert client.post('/v1/me/writer', headers=a.headers).json() == {'error': 'proof-needed'}
    raw = client.post('/v1/me/proof/apple/nonce', headers=a.headers).json()['nonce']
    assert client.post('/v1/me/proof/apple', headers=a.headers,
                       json={'identityToken': harness.apple.token(raw), 'nonce': raw}).status_code == 204
    assert client.post('/v1/me/writer', headers=a.headers).status_code == 204
    for person in (b, c):
        assert client.delete('/v1/me/sessions/' + person.session_id, headers=a.headers).status_code == 204
        assert client.get('/v1/me', headers=person.headers).status_code == 401
