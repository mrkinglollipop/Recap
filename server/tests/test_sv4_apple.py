"""Apple token exchange, client secrets, revocation and signed notifications through local fakes only."""
import json
import uuid

import pytest
from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.hazmat.primitives.asymmetric.utils import encode_dss_signature

from apple_fakes import SUB, bearer, issue_nonce
from recap_server import apple, db, deletion
from recap_server.config import DAY_MS
from sv4_helpers import configured, deletion_body
from test_passkeys import add


def sign_in(client, h, *, authorizationCode=None, **claims):
    nonce = issue_nonce(client)
    body = {'nonce': nonce, 'identityToken': h.apple.token(nonce, **claims)}
    if authorizationCode is not None:
        body['authorizationCode'] = authorizationCode
    response = client.post('/v1/auth/apple', json=body)
    assert response.status_code == 200, response.text
    return response


def notice(h, kind='consent-revoked', *, encoded=False, **claims):
    event = {'type': kind, 'sub': SUB, 'event_time': h.clock.now_ms() // 1000}
    return h.apple.token(None, jti=str(uuid.uuid4()), events=json.dumps(event) if encoded else event, **claims)


def send(client, token):
    return client.post('/v1/apple/notifications', json={'payload': token})


def test_sign_in_exchanges_seals_and_mints_the_right_es256_client_secret(tmp_path):
    h, post, signing_key = configured(tmp_path)
    with h.client() as client:
        answer = sign_in(client, h, authorizationCode='one-time-code')
        assert answer.status_code == 200, answer.text
    assert len(post.calls) == 1
    url, data, timeout, cap = post.calls[0]
    assert url == h.config.apple_token_url
    assert data['code'] == 'one-time-code' and data['grant_type'] == 'authorization_code'
    assert data['client_id'] == h.config.apple_audience
    first, second, third = data['client_secret'].split('.')
    assert apple.strict_json(apple.decoded(first)) == {'alg': 'ES256', 'kid': 'TESTKEY123'}
    claims = apple.strict_json(apple.decoded(second))
    assert claims == {'iss': h.config.apple_team_id, 'sub': h.config.apple_audience, 'aud': h.config.apple_issuer,
                      'iat': h.clock.now_ms() // 1000, 'exp': h.clock.now_ms() // 1000 + 300}
    raw = apple.decoded(third)
    signing_key.public_key().verify(encode_dss_signature(int.from_bytes(raw[:32], 'big'), int.from_bytes(raw[32:], 'big')),
                                    (first + '.' + second).encode(), ec.ECDSA(hashes.SHA256()))
    sealed = h.rows('SELECT refresh_token_sealed FROM apple_identity')[0][0]
    assert sealed != b'test-refresh-token'
    assert h.app.state.context.apple_tokens.keys().open(sealed, SUB) == 'test-refresh-token'


def test_exchange_mismatch_and_outage_leave_sign_in_working(tmp_path):
    h, post, _ = configured(tmp_path)
    post.response_sub = 'a-different-apple-account'
    with h.client() as client:
        assert sign_in(client, h, authorizationCode='mismatched-code').status_code == 200
        assert h.rows('SELECT refresh_token_sealed FROM apple_identity') == [(None,)]
        post.exchange_status = 500
        assert sign_in(client, h, authorizationCode='spent-code').status_code == 200
    assert h.rows('SELECT refresh_token_sealed FROM apple_identity') == [(None,)]


def test_exchange_and_revoke_do_not_hold_the_database_lock(tmp_path):
    h, post, _ = configured(tmp_path, busy_timeout_ms=100)
    def can_write():
        with db.transaction(h.config.database_path, busy_timeout_ms=100) as conn:
            conn.execute('UPDATE server SET epoch_created_at = epoch_created_at')
    post.hook = can_write
    with h.client() as client:
        answer = sign_in(client, h, authorizationCode='old-code').json()
        headers = bearer(answer['token'])
        assert client.post('/v1/me/deletion', headers=headers, json=deletion_body(client, h, headers)).status_code == 200
        h.clock.advance(7 * DAY_MS)
        assert deletion.run_due(h.config, h.storage, now_ms=h.clock.now_ms()) == 1
        post.revoke_status = 503
        assert h.app.state.context.apple_tokens.retry() == 0
        assert h.rows('SELECT attempts FROM apple_revoke') == [(1,)]
        assert h.app.state.context.apple_tokens.retry() == 0
        assert len(post.calls) == 3
        post.revoke_status = 200
        h.clock.advance(60_000)
        from recap_server.apple_tokens import AppleTokens
        restarted = AppleTokens(h.config, h.clock, post, apple.AppleKeys(h.apple.fetch, h.clock, h.config))
        assert restarted.retry() == 1
        assert h.rows('SELECT * FROM apple_revoke') == []
        assert post.calls[-1][1]['token_type_hint'] == 'refresh_token'
        assert post.calls[-1][1]['token'] == 'test-refresh-token'
        assert post.calls[-1][0] == h.config.apple_revoke_url


def test_apple_linked_deletion_requires_a_new_matching_authorization(tmp_path):
    h, post, _ = configured(tmp_path)
    with h.client() as client:
        answer = sign_in(client, h, authorizationCode='earlier-code').json()
        headers = bearer(answer['token'])
        assert client.post('/v1/me/deletion', headers=headers, json={}).status_code == 422
        bad = deletion_body(client, h, headers)
        bad['identityToken'] = h.apple.token(bad['nonce'], sub='other-sub')
        assert client.post('/v1/me/deletion', headers=headers, json=bad).status_code == 403
        post.exchange_status = 500
        proof = deletion_body(client, h, headers)
        assert client.post('/v1/me/deletion', headers=headers, json=proof).status_code == 503
        assert h.rows('SELECT deletion_requested_at FROM account') == [(None,)]
        post.exchange_status = 200
        assert client.post('/v1/me/deletion', headers=headers, json=proof).status_code == 403  # Code/nonce never retried.
        assert client.post('/v1/me/deletion', headers=headers, json=deletion_body(client, h, headers)).status_code == 200
        assert client.get('/v1/me', headers=headers).status_code == 401


def test_apple_linked_account_can_be_deleted_without_an_apple_key(harness, client):
    answer = sign_in(client, harness, authorizationCode='sign-in-code').json()
    headers = bearer(answer['token'])
    assert harness.rows('SELECT refresh_token_sealed FROM apple_identity') == [(None,)]

    bad = deletion_body(client, harness, headers)
    bad['identityToken'] = harness.apple.token(bad['nonce'], sub='other-sub')
    assert client.post('/v1/me/deletion', headers=headers, json=bad).status_code == 403
    assert harness.rows('SELECT deletion_requested_at FROM account') == [(None,)]

    response = client.post('/v1/me/deletion', headers=headers, json=deletion_body(client, harness, headers))
    assert response.status_code == 200, response.text
    assert response.json()['scheduledFor'] == harness.clock.now_ms() + 7 * DAY_MS
    assert client.get('/v1/me', headers=headers).status_code == 401

    harness.clock.advance(7 * DAY_MS)
    assert deletion.run_due(harness.config, harness.storage, now_ms=harness.clock.now_ms()) == 1
    assert harness.rows('SELECT id FROM account') == []
    assert harness.rows('SELECT * FROM apple_revoke') == []


@pytest.mark.parametrize('claims', [{'aud': 'wrong'}, {'iss': 'wrong'}, {'exp': 1}, {'iat': 1}, {'alg': 'HS256'}])
def test_notifications_refuse_wrong_claims(harness, client, claims):
    answer = sign_in(client, harness).json()
    assert send(client, notice(harness, **claims)).status_code == 401
    assert client.get('/v1/me', headers=bearer(answer['token'])).status_code == 200


def test_notification_bad_signature_is_refused(harness, client):
    answer = sign_in(client, harness).json()
    token = notice(harness)
    token = token.rsplit('.', 1)[0] + '.' + apple._encoded(b'x' * 256)
    assert send(client, token).status_code == 401
    assert client.get('/v1/me', headers=bearer(answer['token'])).status_code == 200


@pytest.mark.parametrize('encoded', [False, True])
def test_consent_revoked_ends_only_apple_sessions_and_duplicate_delivery_is_noop(harness, client, encoded):
    answer = sign_in(client, harness).json()
    from conftest import Person
    a = Person(answer['accountId'], harness.rows('SELECT id FROM session')[0][0], answer['token'])
    passkey_phone = harness.session(a)
    another = sign_in(client, harness, sub='other-sub').json()
    token = notice(harness, encoded=encoded)
    assert send(client, token).status_code == 204
    assert client.get('/v1/me', headers=a.headers).status_code == 401
    assert client.get('/v1/me', headers=passkey_phone.headers).status_code == 200
    assert client.get('/v1/me', headers=bearer(another['token'])).status_code == 200
    assert harness.rows('SELECT no_method_since FROM account WHERE id = ?', (a.account_id,)) == [(None,)]
    new = sign_in(client, harness).json()
    assert send(client, token).status_code == 204
    assert client.get('/v1/me', headers=bearer(new['token'])).status_code == 200


@pytest.mark.parametrize('with_passkey', [False, True])
def test_account_deleted_starts_thirty_days_only_without_a_passkey(harness, client, with_passkey):
    answer = sign_in(client, harness).json()
    from conftest import Person
    a = Person(answer['accountId'], harness.rows('SELECT id FROM session')[0][0], answer['token'])
    if with_passkey:
        add(client, a)
    assert send(client, notice(harness, 'account-deleted')).status_code == 204
    assert harness.rows('SELECT * FROM apple_identity') == []
    expected = None if with_passkey else harness.clock.now_ms()
    assert harness.rows('SELECT no_method_since FROM account') == [(expected,)]
    harness.clock.advance(30 * DAY_MS - 1)
    assert deletion.run_due(harness.config, harness.storage, now_ms=harness.clock.now_ms()) == 0
    harness.clock.advance(1)
    assert deletion.run_due(harness.config, harness.storage, now_ms=harness.clock.now_ms()) == (0 if with_passkey else 1)


def test_ignored_email_events_and_unknown_sub_are_successful_noops(harness, client):
    answer = sign_in(client, harness).json()
    for kind in ('email-enabled', 'email-disabled'):
        assert send(client, notice(harness, kind)).status_code == 204
    assert client.get('/v1/me', headers=bearer(answer['token'])).status_code == 200
    with db.transaction(harness.config.database_path) as conn:
        conn.execute('DELETE FROM apple_identity')
    assert send(client, notice(harness)).status_code == 204


def test_passkey_session_deletion_needs_passkey_proof_and_still_the_linked_apple_account(tmp_path):
    """Hunt #800: the phone's passkey path. A passkey session proves itself with the passkey; with Apple linked the
    request still needs a new authorization for that same Apple account, and never goes through on the passkey alone."""
    from types import SimpleNamespace
    from recap_server.config import MINUTE_MS
    from test_passkeys import sign_in as passkey_sign_in
    h, _post, _ = configured(tmp_path)
    with h.client() as client:
        apple_session = bearer(sign_in(client, h, authorizationCode='earlier-code').json()['token'])
        key, _ = add(client, SimpleNamespace(headers=apple_session))
        headers = bearer(passkey_sign_in(client, key).json()['token'])
        h.clock.advance(6 * MINUTE_MS)
        assert client.post('/v1/me/deletion', headers=headers, json=deletion_body(client, h, headers)).json() == {
            'error': 'proof-needed'}
        challenge = client.post('/v1/me/proof/options', headers=headers).json()['challenge']
        assert client.post('/v1/me/proof', headers=headers, json={'credential': key.sign(challenge)}).status_code == 204
        assert client.post('/v1/me/deletion', headers=headers, json={}).status_code == 422
        bad = deletion_body(client, h, headers)
        bad['identityToken'] = h.apple.token(bad['nonce'], sub='other-sub')
        assert client.post('/v1/me/deletion', headers=headers, json=bad).status_code == 403
        assert h.rows('SELECT deletion_requested_at FROM account') == [(None,)]
        assert client.post('/v1/me/deletion', headers=headers, json=deletion_body(client, h, headers)).status_code == 200
        assert h.rows('SELECT deletion_requested_at FROM account') != [(None,)]
        assert client.get('/v1/me', headers=headers).status_code == 401
        # Cancelling from the other phone needs its own fresh proof too (its sign-in is older than 5 minutes).
        assert client.delete('/v1/me/deletion', headers=apple_session).json() == {'error': 'proof-needed'}
