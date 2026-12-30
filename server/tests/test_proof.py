"""Fresh proof by Apple (addendum 3.3): POST /v1/me/proof/apple/nonce and POST /v1/me/proof/apple, and
`sessions.has_fresh_proof`. Proof sets `proved_at` on the asking session and nothing else."""
import pytest

from apple_fakes import SUB, bearer, counts, issue_nonce, nonce_live, sign_in, sign_in_body
from conftest import Harness
from recap_server import db, sessions, tokens
from recap_server.config import HOUR_MS, MINUTE_MS


def _proof_nonce(client, token):
    response = client.post('/v1/me/proof/apple/nonce', headers=bearer(token))
    assert response.status_code == 200, response.text
    answer = response.json()
    assert set(answer) == {'nonce', 'expiresAt'} and type(answer['expiresAt']) is int
    return answer['nonce']


def _prove(client, harness, token, raw, **token_args):
    user = token_args.pop('user', None)
    body = sign_in_body(harness.apple.token(raw, **token_args), raw, **({'user': user} if user else {}))
    return client.post('/v1/me/proof/apple', json=body, headers=bearer(token))


def _proved_at(harness, session_token):
    return harness.rows('SELECT proved_at FROM session WHERE token_hash = ?', (tokens.hash_token(session_token),))[0][0]


def _state(harness):
    return (counts(harness), harness.rows('SELECT account_id, session_id FROM writer ORDER BY account_id'))


def _refused_403(response):
    assert response.status_code == 403 and response.json() == {'error': 'apple-refused'}, response.text


def test_proof_sets_proved_at_now_and_changes_nothing_else(harness, client):
    signed = sign_in(client, harness)
    harness.clock.advance(HOUR_MS)
    before = _state(harness)
    raw = _proof_nonce(client, signed['token'])
    response = _prove(client, harness, signed['token'], raw)
    assert response.status_code == 204 and response.content == b''
    assert _proved_at(harness, signed['token']) == harness.clock.now_ms()
    assert _state(harness) == before
    assert not nonce_live(harness, raw)


def test_a_second_session_proves_without_becoming_the_writer(harness, client):
    first = sign_in(client, harness)
    second = sign_in(client, harness)
    harness.clock.advance(HOUR_MS)
    assert _prove(client, harness, second['token'], _proof_nonce(client, second['token'])).status_code == 204
    assert client.get('/v1/me', headers=bearer(second['token'])).json()['writer'] is False
    assert client.get('/v1/me', headers=bearer(first['token'])).json()['writer'] is True


def test_has_fresh_proof_lasts_five_minutes_and_never_runs_ahead_of_the_clock(harness, client):
    signed = sign_in(client, harness)
    (session_id,), = harness.rows('SELECT id FROM session')
    conn = harness.connect()
    now = harness.clock.now_ms()
    assert sessions.has_fresh_proof(conn, session_id, now_ms=now)
    assert sessions.has_fresh_proof(conn, session_id, now_ms=now + 5 * MINUTE_MS - 1)
    assert not sessions.has_fresh_proof(conn, session_id, now_ms=now + 5 * MINUTE_MS)
    assert not sessions.has_fresh_proof(conn, session_id, now_ms=now - 1)  # proved_at ahead of the clock
    conn.close()
    harness.clock.advance(HOUR_MS)
    assert _prove(client, harness, signed['token'], _proof_nonce(client, signed['token'])).status_code == 204
    conn = harness.connect()
    assert sessions.has_fresh_proof(conn, session_id, now_ms=harness.clock.now_ms())
    conn.close()
    with db.transaction(harness.config.database_path) as conn:
        sessions.end(conn, session_id, now_ms=harness.clock.now_ms())
    conn = harness.connect()
    assert not sessions.has_fresh_proof(conn, session_id, now_ms=harness.clock.now_ms())
    conn.close()


def test_no_session_is_401_before_any_body_check(harness, client):
    signed = sign_in(client, harness)
    two = [('Authorization', f'Bearer {signed["token"]}')] * 2
    for headers in ({}, {'Authorization': 'Bearer ' + 'x' * 43}, two):
        for path in ('/v1/me/proof/apple', '/v1/me/proof/apple/nonce'):
            response = client.post(path, content=b'not json', headers=headers)
            assert response.status_code == 401 and response.json() == {'error': 'signed-out'}, (path, headers)
    raw = _proof_nonce(client, signed['token'])
    (session_id,), = harness.rows('SELECT id FROM session')
    with db.transaction(harness.config.database_path) as conn:
        sessions.end(conn, session_id, now_ms=harness.clock.now_ms())
    ended = _prove(client, harness, signed['token'], raw)
    assert ended.status_code == 401 and ended.json() == {'error': 'signed-out'}
    assert client.post('/v1/me/proof/apple', content=b'junk', headers=bearer(signed['token'])).status_code == 401
    assert harness.apple.fetches == 1  # only the sign-in fetched


def test_a_bad_body_with_a_session_is_422(harness, client):
    signed = sign_in(client, harness)
    response = client.post('/v1/me/proof/apple', json={'identityToken': '', 'nonce': 'x'},
                           headers=bearer(signed['token']))
    assert response.status_code == 422 and response.json() == {'error': 'invalid', 'fields': ['identityToken', 'nonce']}


def test_a_session_ending_between_the_check_and_the_write_is_401(harness, client, monkeypatch):
    signed = sign_in(client, harness)
    raw = _proof_nonce(client, signed['token'])
    (session_id,), = harness.rows('SELECT id FROM session')
    from recap_server import apple
    real = apple.verify_identity_token

    def verify_then_sign_out(*args, **kwargs):
        identity = real(*args, **kwargs)
        with db.transaction(harness.config.database_path) as conn:
            sessions.end(conn, session_id, now_ms=harness.clock.now_ms())
        return identity
    monkeypatch.setattr(apple, 'verify_identity_token', verify_then_sign_out)
    response = _prove(client, harness, signed['token'], raw)
    assert response.status_code == 401 and response.json() == {'error': 'signed-out'}


def test_another_accounts_sub_an_unlinked_sub_a_revoked_identity_and_a_wrong_user_are_403(harness, client):
    mine = sign_in(client, harness)
    sign_in(client, harness, sub='someone-else-entirely')  # another account, with its own sub
    harness.clock.advance(HOUR_MS)
    before = _state(harness)
    proved = _proved_at(harness, mine['token'])
    for token_args in ({'sub': 'someone-else-entirely'}, {'sub': 'linked-nowhere'}, {'user': 'not-the-sub'}):
        _refused_403(_prove(client, harness, mine['token'], _proof_nonce(client, mine['token']), **token_args))
    with db.transaction(harness.config.database_path) as conn:
        conn.execute('UPDATE apple_identity SET revoked_at = 1 WHERE sub = ?', (SUB,))
    _refused_403(_prove(client, harness, mine['token'], _proof_nonce(client, mine['token'])))
    assert _proved_at(harness, mine['token']) == proved
    assert _state(harness) == before
    assert harness.rows('SELECT sub FROM apple_identity ORDER BY sub') == [(SUB,), ('someone-else-entirely',)]


def test_a_bad_proof_token_is_403(harness, client):
    signed = sign_in(client, harness)
    raw = _proof_nonce(client, signed['token'])
    _refused_403(_prove(client, harness, signed['token'], raw, aud='com.example.other'))
    assert nonce_live(harness, raw)  # refused before the take, as at sign-in
    _refused_403(_prove(client, harness, signed['token'], raw, key='other',
                        header={'alg': 'RS256', 'kid': 'fake-rsa-1'}))
    assert _prove(client, harness, signed['token'], raw).status_code == 204


def test_jwks_down_is_503(harness, client):
    signed = sign_in(client, harness)
    harness.apple.failing = True
    harness.clock.advance(25 * HOUR_MS)
    response = _prove(client, harness, signed['token'], _proof_nonce(client, signed['token']))
    assert response.status_code == 503 and response.json() == {'error': 'apple-unavailable'}
    assert response.headers['retry-after'] == '5'


# -- Purposes never cross. ----------------------------------------------------------------------------------------------

def test_a_sign_in_nonce_never_proves_and_a_proof_nonce_never_signs_in(harness, client):
    signed = sign_in(client, harness)
    sign_in_raw = issue_nonce(client)
    _refused_403(_prove(client, harness, signed['token'], sign_in_raw))
    proof_raw = _proof_nonce(client, signed['token'])
    response = client.post('/v1/auth/apple', json=sign_in_body(harness.apple.token(proof_raw), proof_raw))
    assert response.status_code == 401 and response.json() == {'error': 'apple-refused'}
    assert nonce_live(harness, proof_raw)  # the sign-in take found no sign-in nonce; the proof nonce is untouched
    assert counts(harness) == (1, 1, 1)


def test_one_sessions_proof_nonce_does_not_prove_another_session(harness, client):
    a = sign_in(client, harness)
    b = sign_in(client, harness)
    raw = _proof_nonce(client, a['token'])
    _refused_403(_prove(client, harness, b['token'], raw))
    assert nonce_live(harness, raw)  # B's take found nothing of its own, so A's nonce is still A's
    assert _prove(client, harness, a['token'], raw).status_code == 204


def test_asking_for_a_proof_nonce_again_kills_the_first(harness, client):
    signed = sign_in(client, harness)
    first = _proof_nonce(client, signed['token'])
    second = _proof_nonce(client, signed['token'])
    assert not nonce_live(harness, first) and nonce_live(harness, second)
    _refused_403(_prove(client, harness, signed['token'], first))
    assert _prove(client, harness, signed['token'], second).status_code == 204


def test_a_used_sign_in_token_cannot_prove(harness, client):
    sign_in_raw = issue_nonce(client)
    token = harness.apple.token(sign_in_raw)
    signed = client.post('/v1/auth/apple', json=sign_in_body(token, sign_in_raw)).json()
    proof_raw = _proof_nonce(client, signed['token'])
    for raw in (sign_in_raw, proof_raw):  # its own spent nonce, or a valid proof nonce the claim does not name
        _refused_403(client.post('/v1/me/proof/apple', json=sign_in_body(token, raw), headers=bearer(signed['token'])))
    # A token whose claim names a live sign-in nonce, posted with a valid proof nonce: the claim must match the body.
    other_sign_in = issue_nonce(client)
    crossed = harness.apple.token(other_sign_in)
    _refused_403(client.post('/v1/me/proof/apple', json=sign_in_body(crossed, proof_raw),
                             headers=bearer(signed['token'])))
    assert nonce_live(harness, other_sign_in) and nonce_live(harness, proof_raw)


def test_a_proof_nonce_dies_with_its_session(harness, client):
    signed = sign_in(client, harness)
    raw = _proof_nonce(client, signed['token'])
    with db.transaction(harness.config.database_path) as conn:
        conn.execute('DELETE FROM writer')
        conn.execute('DELETE FROM session')
    assert not nonce_live(harness, raw)


def test_a_proof_nonce_lives_ten_minutes(harness, client):
    signed = sign_in(client, harness)
    raw = _proof_nonce(client, signed['token'])
    harness.clock.advance(10 * MINUTE_MS)
    _refused_403(_prove(client, harness, signed['token'], raw))


@pytest.mark.parametrize('purpose, session', [('sign-in', 'x'), ('proof', None), ('add', None)])
def test_nonce_purposes_and_sessions_must_match(tmp_path, purpose, session):
    from recap_server import nonces
    harness = Harness(tmp_path)
    with pytest.raises(ValueError):
        with db.transaction(harness.config.database_path) as conn:
            nonces.issue(conn, purpose, session, now_ms=1, config=harness.config)
