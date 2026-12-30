"""c06/R147 Apple linking with fresh proof, one-time session nonce and a verifier outside the write lock."""
import pytest

from apple_fakes import SUB, FakeApple, bearer, issue_nonce, nonce_live, sign_in
from conftest import Harness
from recap_server import db, sessions
from recap_server.config import HOUR_MS
from registry_helpers import simultaneous, state


def link_body(client, harness, person, *, sub=SUB, **claims):
    raw = client.post('/v1/me/proof/apple/nonce', headers=person.headers).json()['nonce']
    return {'nonce': raw, 'identityToken': harness.apple.token(raw, sub=sub, **claims)}


def test_passkey_account_links_and_later_apple_sign_in_finds_it(harness, client):
    a = harness.account(method='passkey', label='iPhone 16')
    assert client.post('/v1/me/apple', headers=a.headers, json=link_body(client, harness, a)).status_code == 204
    assert harness.rows('SELECT kind, device_label, session_id FROM account_event') == [
        ('apple-linked', 'iPhone 16', a.session_id)]
    assert client.get('/v1/me', headers=a.headers).json()['methods']['apple'] is True
    signed = sign_in(client, harness)
    assert signed['created'] is False and signed['accountId'] == a.account_id


def test_sub_of_other_account_refuses_without_identity_changes_but_spends_nonce(harness, client):
    a = harness.account(method='passkey')
    sign_in(client, harness)
    body = link_body(client, harness, a)
    before = state(harness)
    response = client.post('/v1/me/apple', headers=a.headers, json=body)
    assert response.status_code == 409 and response.json() == {'error': 'apple-in-use'}
    assert state(harness) == before and not nonce_live(harness, body['nonce'])


def test_live_different_sub_refused_same_sub_idempotent_and_revoked_same_reenabled(harness, client):
    a = harness.account()
    assert client.post('/v1/me/apple', headers=a.headers, json=link_body(client, harness, a)).status_code == 204
    before = state(harness)
    assert client.post('/v1/me/apple', headers=a.headers, json=link_body(client, harness, a)).status_code == 204
    assert state(harness) == before
    response = client.post('/v1/me/apple', headers=a.headers, json=link_body(client, harness, a, sub='different'))
    assert response.status_code == 409 and response.json() == {'error': 'already-linked'}
    assert state(harness) == before
    with db.transaction(harness.config.database_path) as conn:
        conn.execute('UPDATE apple_identity SET revoked_at = 1 WHERE account_id = ?', (a.account_id,))
    assert client.post('/v1/me/apple', headers=a.headers, json=link_body(client, harness, a)).status_code == 204
    assert harness.rows('SELECT revoked_at FROM apple_identity') == [(None,)]
    assert harness.rows('SELECT count(*) FROM account_event') == [(2,)]


def test_R147_revoked_different_identity_replaced_and_sealed_token_dropped(harness, client):
    a = harness.account()
    client.post('/v1/me/apple', headers=a.headers, json=link_body(client, harness, a))
    with db.transaction(harness.config.database_path) as conn:
        conn.execute("UPDATE apple_identity SET revoked_at = 1, refresh_token_sealed = x'0102' WHERE account_id = ?",
                     (a.account_id,))
    body = link_body(client, harness, a, sub='new-consent')
    assert client.post('/v1/me/apple', headers=a.headers, json=body).status_code == 204
    assert harness.rows('SELECT sub, account_id, revoked_at, refresh_token_sealed FROM apple_identity') == [
        ('new-consent', a.account_id, None, None)]
    assert harness.rows('SELECT count(*) FROM account_event') == [(2,)]
    assert sign_in(client, harness, sub='new-consent')['accountId'] == a.account_id


def test_revoked_identity_is_not_removed_if_new_sub_is_already_in_use(harness, client):
    a = harness.account()
    client.post('/v1/me/apple', headers=a.headers, json=link_body(client, harness, a))
    sign_in(client, harness, sub='elsewhere')
    with db.transaction(harness.config.database_path) as conn:
        conn.execute('UPDATE apple_identity SET revoked_at = 1 WHERE account_id = ?', (a.account_id,))
    before = state(harness)
    response = client.post('/v1/me/apple', headers=a.headers, json=link_body(client, harness, a, sub='elsewhere'))
    assert response.status_code == 409 and response.json() == {'error': 'apple-in-use'}
    assert state(harness) == before


def test_unproved_session_refuses_before_body_or_fetch(harness, client):
    a = harness.account()
    harness.clock.advance(sessions.PROOF_MS)
    response = client.post('/v1/me/apple', headers=a.headers, content=b'not-json')
    assert response.status_code == 403 and response.json() == {'error': 'proof-needed'}
    assert harness.apple.fetches == 0


def test_bad_token_wrong_user_and_sign_in_nonce_are_refused(harness, client):
    a = harness.account()
    body = link_body(client, harness, a, aud='wrong')
    response = client.post('/v1/me/apple', headers=a.headers, json=body)
    assert response.status_code == 403 and response.json() == {'error': 'apple-refused'}
    assert nonce_live(harness, body['nonce'])
    body = link_body(client, harness, a)
    response = client.post('/v1/me/apple', headers=a.headers, json={**body, 'user': 'not-sub'})
    assert response.status_code == 403 and response.json() == {'error': 'apple-refused'}
    assert nonce_live(harness, body['nonce'])
    raw = issue_nonce(client)
    response = client.post('/v1/me/apple', headers=a.headers,
                           json={'nonce': raw, 'identityToken': harness.apple.token(raw)})
    assert response.status_code == 403 and response.json() == {'error': 'apple-refused'}
    assert nonce_live(harness, raw)


def test_other_sessions_proof_nonce_cannot_link_and_replay_is_refused(harness, client):
    a = harness.account()
    b = harness.session(a)
    body = link_body(client, harness, a)
    response = client.post('/v1/me/apple', headers=b.headers, json=body)
    assert response.status_code == 403 and response.json() == {'error': 'apple-refused'}
    assert nonce_live(harness, body['nonce'])
    assert client.post('/v1/me/apple', headers=a.headers, json=body).status_code == 204
    assert client.post('/v1/me/apple', headers=a.headers, json=body).json() == {'error': 'apple-refused'}


def test_jwks_down_is_503_with_nonce_live(harness, client):
    a = harness.account()
    body = link_body(client, harness, a)
    harness.apple.failing = True
    response = client.post('/v1/me/apple', headers=a.headers, json=body)
    assert response.status_code == 503 and response.json() == {'error': 'apple-unavailable'}
    assert response.headers['retry-after'] == '5' and nonce_live(harness, body['nonce'])


def test_two_accounts_linking_same_sub_at_once_one_wins(harness, client):
    a, b = harness.account(), harness.account()
    requests = [('POST', '/v1/me/apple', {'headers': p.headers, 'json': link_body(client, harness, p)}) for p in (a, b)]
    answers = simultaneous(harness, requests)
    assert sorted(r.status_code for r in answers) == [204, 409]
    assert [r.json() for r in answers if r.status_code == 409] == [{'error': 'apple-in-use'}]
    assert harness.rows('SELECT count(*) FROM apple_identity') == [(1,)]


@pytest.mark.parametrize('interruption', ['end-session', 'expire-proof'])
def test_link_rechecks_after_verification_and_network_holds_no_lock(tmp_path, interruption):
    fake = FakeApple()
    fetch = fake.fetch
    context = {}

    def interrupted_fetch(*args, **kwargs):
        answer = fetch(*args, **kwargs)
        h, person = context['harness'], context['person']
        # This independent write can complete only because the verifier holds no BEGIN IMMEDIATE.
        with db.transaction(h.config.database_path) as conn:
            if interruption == 'end-session':
                sessions.end(conn, person.session_id, now_ms=h.clock.now_ms())
            else:
                h.clock.advance(sessions.PROOF_MS)
        return answer
    fake.fetch = interrupted_fetch  # Only the network fake, never a production function.
    h = Harness(tmp_path, apple=fake)
    a = h.account()
    context.update(harness=h, person=a)
    with h.client() as client:
        body = link_body(client, h, a)
        response = client.post('/v1/me/apple', headers=a.headers, json=body)
    expected = (401, 'signed-out') if interruption == 'end-session' else (403, 'proof-needed')
    assert (response.status_code, response.json()) == (expected[0], {'error': expected[1]})
    assert h.rows('SELECT * FROM apple_identity') == []
    assert h.rows('SELECT * FROM account_event') == []
    assert nonce_live(h, body['nonce'])


def test_code_exchange_without_a_token_keeps_the_stored_refresh_token(harness, client, monkeypatch):
    a = harness.account()
    assert client.post('/v1/me/apple', headers=a.headers, json=link_body(client, harness, a)).status_code == 204
    with db.transaction(harness.config.database_path) as conn:
        conn.execute("UPDATE apple_identity SET refresh_token_sealed = x'0102' WHERE account_id = ?", (a.account_id,))
    monkeypatch.setattr(harness.app.state.context.apple_tokens, 'exchange', lambda code, sub: None)
    body = {**link_body(client, harness, a), 'authorizationCode': 'refused-code'}
    assert client.post('/v1/me/apple', headers=a.headers, json=body).status_code == 204
    assert harness.rows('SELECT refresh_token_sealed FROM apple_identity') == [(b'\x01\x02',)]


@pytest.mark.parametrize('failure', ['refused', 'missing-refresh-token', 'wrong-account'])
def test_real_code_exchange_failure_preserves_the_existing_token(tmp_path, failure):
    from apple_fakes import SUB
    from sv4_helpers import configured

    h, post, _ = configured(tmp_path)
    person = h.account()
    with h.client() as client:
        body = {**link_body(client, h, person), 'authorizationCode': 'good-code'}
        assert client.post('/v1/me/apple', headers=person.headers, json=body).status_code == 204
        before = h.rows('SELECT refresh_token_sealed FROM apple_identity')
        assert h.app.state.context.apple_tokens.keys().open(before[0][0], SUB) == 'test-refresh-token'
        if failure == 'refused':
            post.exchange_status = 400
        elif failure == 'wrong-account':
            post.response_sub = 'another-apple-account'
        else:
            def missing_refresh_token(*args, **kwargs):
                post(*args, **kwargs)
                return 200, b'{}'
            h.app.state.context.apple_tokens.post = missing_refresh_token
        body = {**link_body(client, h, person), 'authorizationCode': 'bad-code'}
        assert client.post('/v1/me/apple', headers=person.headers, json=body).status_code == 204
        assert len(post.calls) == 2
        assert h.rows('SELECT refresh_token_sealed FROM apple_identity') == before
    with h.client():
        assert h.rows('SELECT refresh_token_sealed FROM apple_identity') == before
