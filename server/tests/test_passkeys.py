"""Passkey flows with real signatures and the WebAuthn library."""
import concurrent.futures
import json

import pytest

from conftest import Person
from recap_server import db, sessions
from recap_server.config import DAY_MS, MINUTE_MS
from softkey import PRESENT, VERIFIED, SoftKey, b64


def add(client, person, key=None, **tweaks):
    key = key or SoftKey()
    opts = client.post('/v1/me/passkeys/options', headers=person.headers)
    assert opts.status_code == 200, opts.text
    response = client.post('/v1/me/passkeys', headers=person.headers, json={'credential': key.attest(opts.json(), **tweaks)})
    assert response.status_code == 201, response.text
    return key, response.json()


def sign_in(client, key, **tweaks):
    challenge = client.post('/v1/passkeys/sign-in/options').json()['challenge']
    return client.post('/v1/passkeys/sign-in', json={'credential': key.sign(challenge, **tweaks), 'deviceLabel': 'iPhone 18'})


def test_registration_options_add_list_sign_in_and_writer_stays(harness, client):
    a = harness.account()
    observer = harness.session(a)
    options = client.post('/v1/me/passkeys/options', headers=a.headers).json()
    assert options['rp'] == {'name': 'Recap', 'id': harness.config.passkey_rp_id}
    assert harness.config.passkey_rp_id == 'localhost'
    assert options['user']['name'] == options['user']['displayName'] == 'Recap'
    assert len(options['user']['id']) == 43
    assert options['pubKeyCredParams'] == [{'type': 'public-key', 'alg': -7}]
    assert options['authenticatorSelection']['residentKey'] == 'required'
    assert options['authenticatorSelection']['userVerification'] == 'required'
    assert options['attestation'] == 'none'
    assert client.post('/v1/passkeys/sign-in/options').json().get('allowCredentials', []) == []
    key, made = add(client, a)
    assert client.get('/v1/me/passkeys', headers=a.headers).json() == {'passkeys': [made]}
    answer = sign_in(client, key)
    assert answer.status_code == 200, answer.text
    body = answer.json()
    assert body['accountId'] == a.account_id and body['created'] is False
    phone = {'Authorization': 'Bearer ' + body['token']}
    me = client.get('/v1/me', headers=phone).json()
    assert me['writer'] is False and me['methods']['passkeys'] == 1
    assert harness.rows('SELECT session_id FROM writer') == [(a.session_id,)]
    assert client.get('/v1/me/passkeys', headers=a.headers).json()['passkeys'][0]['lastUsedAt'] == harness.clock.now_ms()
    assert harness.rows('SELECT transports FROM passkey') == [('[' + '"hybrid", "internal"' + ']',)]
    assert {'passkey-added', 'session-started'} <= {e['kind'] for e in client.get('/v1/me', headers=observer.headers).json()['events']}


@pytest.mark.parametrize('tweaks', [
    {'origin': 'https://wrong.example'}, {'rp': 'wrong.example'}, {'flags': PRESENT | 0x40},
    {'flags': VERIFIED | 0x40}, {'extra': {'crossOrigin': True}}, {'extra': {'crossOrigin': 1}},
    {'extra': {'topOrigin': 'https://wrong.example'}}, {'kind': 'webauthn.get'},
    {'fmt': 'packed', 'statement': {'alg': -7, 'sig': b'bad'}}, {'raw_id': b'x' * 20},
    {'attested_id': b'short'}, {'fmt': 'packed', 'statement': {'x5c': [b'bad']}},
])
def test_registration_refuses_bad_ceremony_and_spends_challenge(harness, client, tweaks):
    a = harness.account()
    key = SoftKey()
    opts = client.post('/v1/me/passkeys/options', headers=a.headers).json()
    bad = client.post('/v1/me/passkeys', headers=a.headers, json={'credential': key.attest(opts, **tweaks)})
    assert bad.status_code == 400 and bad.json() == {'error': 'passkey-refused'}
    assert client.post('/v1/me/passkeys', headers=a.headers, json={'credential': key.attest(opts)}).status_code == 400
    assert harness.rows('SELECT * FROM passkey') == []


def test_packed_self_attestation_is_accepted(harness, client):
    add(client, harness.account(), fmt='packed', statement='self')


@pytest.mark.parametrize('tweaks', [
    {'origin': 'https://wrong.example'}, {'rp': 'wrong.example'}, {'flags': PRESENT}, {'flags': VERIFIED},
    {'extra': {'crossOrigin': True}}, {'extra': {'crossOrigin': 1}}, {'extra': {'topOrigin': 'https://wrong.example'}},
    {'kind': 'webauthn.create'}, {'handle': b'wrong'}, {'handle': None}, {'bad_signature': True},
])
def test_assertion_failures_are_no_passkey(harness, client, tweaks):
    key, _ = add(client, harness.account())
    response = sign_in(client, key, **tweaks)
    assert (response.status_code, response.json()) == (401, {'error': 'no-passkey'})
    assert len(harness.rows('SELECT id FROM session')) == 1


def test_removed_and_unknown_keys_have_the_same_failure(harness, client, monkeypatch):
    a = harness.account()
    key, made = add(client, a)
    add(client, a)
    assert client.delete('/v1/me/passkeys/' + made['id'], headers=a.headers).status_code == 204
    for candidate in (key, SoftKey()):
        assert sign_in(client, candidate).json() == {'error': 'no-passkey'}


def test_replay_expiry_and_session_purpose_binding(harness, client):
    a = harness.account()
    b = harness.session(a)
    opts = client.post('/v1/me/passkeys/options', headers=a.headers).json()
    key = SoftKey()
    credential = key.attest(opts)
    assert client.post('/v1/me/passkeys', headers=b.headers, json={'credential': credential}).status_code == 400
    assert client.post('/v1/me/passkeys', headers=a.headers, json={'credential': credential}).status_code == 201
    assert client.post('/v1/me/passkeys', headers=a.headers, json={'credential': credential}).status_code == 400
    challenge = client.post('/v1/passkeys/sign-in/options').json()['challenge']
    proof = {'credential': key.sign(challenge)}
    assert client.post('/v1/me/proof', headers=a.headers, json=proof).status_code == 403
    assert client.post('/v1/passkeys/sign-in', json=proof).status_code == 200
    assert client.post('/v1/passkeys/sign-in', json=proof).status_code == 401
    challenge = client.post('/v1/passkeys/sign-in/options').json()['challenge']
    harness.clock.advance(10 * MINUTE_MS)
    assert client.post('/v1/passkeys/sign-in', json={'credential': key.sign(challenge)}).status_code == 401


def test_counter_progression_and_zero_counter(harness, client):
    key, _ = add(client, harness.account(), SoftKey(count=2, counts=True))
    assert sign_in(client, key).status_code == 200
    assert sign_in(client, key, count=2).status_code == 401
    assert sign_in(client, key, count=3).status_code == 401
    assert sign_in(client, key).status_code == 200


def test_proof_allows_omitted_handle_but_checks_ownership(harness, client):
    a, b = harness.account(), harness.account()
    key, _ = add(client, a)
    harness.clock.advance(6 * MINUTE_MS)
    assert client.post('/v1/me/passkeys/options', headers=a.headers).json() == {'error': 'proof-needed'}
    challenge = client.post('/v1/me/proof/options', headers=a.headers).json()['challenge']
    assert client.post('/v1/me/proof', headers=a.headers, json={'credential': key.sign(challenge, handle=None)}).status_code == 204
    assert client.post('/v1/me/passkeys/options', headers=a.headers).status_code == 200
    with db.transaction(harness.config.database_path) as conn:
        conn.execute('UPDATE account SET passkey_handle = ? WHERE id = ?', (b'X' * 32, b.account_id))
    challenge = client.post('/v1/me/proof/options', headers=a.headers).json()['challenge']
    assert client.post('/v1/me/proof', headers=b.headers, json={'credential': key.sign(challenge)}).status_code == 403


def test_rename_remove_last_method_and_sign_out(harness, client):
    a = harness.account()
    key, made = add(client, a)
    assert client.patch('/v1/me/passkeys/' + made['id'], headers=a.headers, json={'name': '  Other iPhone  '}).json()['name'] == 'Other iPhone'
    assert client.delete('/v1/me/passkeys/' + made['id'], headers=a.headers).json() == {'error': 'last-method'}
    add(client, a)
    stranger = harness.account()
    assert client.delete('/v1/me/passkeys/' + made['id'], headers=stranger.headers).status_code == 404
    assert client.delete('/v1/me/sessions/current', headers=a.headers).status_code == 204
    assert sign_in(client, key).status_code == 200


def test_apple_live_is_a_remaining_method_but_revoked_is_not(harness, client):
    a = harness.account()
    _, made = add(client, a)
    with db.transaction(harness.config.database_path) as conn:
        conn.execute('INSERT INTO apple_identity(sub, account_id, linked_at) VALUES (?, ?, 1)', ('apple-sub', a.account_id))
    assert client.delete('/v1/me/passkeys/' + made['id'], headers=a.headers).status_code == 204
    _, made = add(client, a)
    with db.transaction(harness.config.database_path) as conn:
        conn.execute('UPDATE apple_identity SET revoked_at = 1')
    assert client.delete('/v1/me/passkeys/' + made['id'], headers=a.headers).status_code == 409


def test_daily_limit_and_maximum_ten(harness, client):
    a = harness.account()
    for _ in range(5):
        add(client, a)
    assert client.post('/v1/me/passkeys/options', headers=a.headers).status_code == 429
    assert len(harness.rows('SELECT id FROM passkey')) == 5
    harness.clock.advance(DAY_MS)
    with db.transaction(harness.config.database_path) as conn:
        sessions.prove(conn, a.session_id, now_ms=harness.clock.now_ms())
    for _ in range(5):
        add(client, a)
    assert client.post('/v1/me/passkeys/options', headers=a.headers).json() == {'error': 'too-many'}


def test_two_parallel_uses_of_one_assertion_only_start_one_session(harness, client):
    key, _ = add(client, harness.account())
    challenge = client.post('/v1/passkeys/sign-in/options').json()['challenge']
    payload = {'credential': key.sign(challenge)}
    with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
        outcomes = list(pool.map(lambda _: client.post('/v1/passkeys/sign-in', json=payload).status_code, range(2)))
    assert sorted(outcomes) == [200, 401]
    assert len(harness.rows('SELECT id FROM session')) == 2


def test_maximum_credential_id_fits_registration_body_limit(harness, client):
    import secrets
    a = harness.account()
    key = SoftKey()
    key.id = secrets.token_bytes(1023)
    options = client.post('/v1/me/passkeys/options', headers=a.headers).json()
    payload = {'credential': key.attest(options)}
    raw = json.dumps(payload).encode()
    assert 4096 < len(raw) <= 8192
    response = client.post('/v1/me/passkeys', headers=a.headers, content=raw)
    assert response.status_code == 201, response.text
    assert sign_in(client, key).status_code == 200


def test_non_es256_registration_is_refused(harness, client):
    from cryptography.hazmat.primitives.asymmetric import ec
    from softkey import cose_of
    a = harness.account()
    options = client.post('/v1/me/passkeys/options', headers=a.headers).json()
    wrong_curve = cose_of(ec.generate_private_key(ec.SECP384R1()).public_key(), size=48, crv=2)
    response = client.post('/v1/me/passkeys', headers=a.headers,
                           json={'credential': SoftKey().attest(options, cose=wrong_curve)})
    assert response.status_code == 400 and response.json() == {'error': 'passkey-refused'}
    assert harness.rows('SELECT id FROM passkey') == []
