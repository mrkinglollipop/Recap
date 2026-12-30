"""Claims after staging (b06/b09), including a claim overtaking an in-flight object PUT."""
from apple_fakes import bearer, sign_in
from conftest import db_key, put
from recap_server import db, sessions, writers
from registry_helpers import new_key, state


def test_claim_moves_writer_and_repeat_has_no_event(harness, client):
    a = harness.account()
    b = harness.session(a)
    assert client.post('/v1/me/writer', headers=b.headers, content=b'body ignored').status_code == 204
    assert client.get('/v1/me', headers=a.headers).json()['writer'] is False
    assert client.get('/v1/me', headers=b.headers).json()['writer'] is True
    assert put(client, a, db_key(), b'x').json() == {'error': 'not-writer'}
    before = state(harness)
    assert client.post('/v1/me/writer', headers=b.headers).status_code == 204
    assert state(harness) == before
    assert harness.rows('SELECT kind, session_id FROM account_event') == [('writer-claimed', b.session_id)]


def test_non_writer_expired_proof_cannot_transfer_or_record_claim(harness, client):
    a = harness.account()
    b = harness.session(a)
    harness.clock.advance(sessions.PROOF_MS)
    before = state(harness)
    response = client.post('/v1/me/writer', headers=b.headers)
    assert response.status_code == 403 and response.json() == {'error': 'proof-needed'}
    assert harness.rows('SELECT * FROM writer ORDER BY rowid') == before['writer']
    assert harness.rows('SELECT * FROM account_event ORDER BY rowid') == before['account_event']
    assert state(harness) == before
    assert put(client, a, db_key(), b'original writer still writes').status_code == 201


def test_claim_during_put_refuses_old_writer_at_commit(harness, client):
    a = harness.account()
    b = harness.session(a)

    def claim():
        # The real route performs the claim, on a separate worker/transaction at the storage seam.
        assert client.post('/v1/me/writer', headers=b.headers).status_code == 204
    harness.storage.hooks['digest-checked'] = claim
    response = put(client, a, db_key(), b'body done')
    assert response.status_code == 409 and response.json() == {'error': 'not-writer'}
    assert harness.rows('SELECT * FROM object') == [] and harness.object_files() == []
    assert harness.rows('SELECT anchored_at FROM key_registry') == [(None,)]


def test_ended_session_cannot_claim(harness, client):
    a = harness.account()
    with db.transaction(harness.config.database_path) as conn:
        sessions.end(conn, a.session_id, now_ms=harness.clock.now_ms())
    before = state(harness)
    response = client.post('/v1/me/writer', headers=a.headers)
    assert response.status_code == 401 and response.json() == {'error': 'signed-out'}
    assert state(harness) == before


def test_lost_first_sign_in_answer_recovers_via_second_sign_in_claim(harness, client):
    lost = sign_in(client, harness)
    second = sign_in(client, harness)
    assert second['created'] is False and second['accountId'] == lost['accountId']
    headers = bearer(second['token'])
    assert client.get('/v1/me', headers=headers).json()['writer'] is False
    key = new_key()
    assert client.post('/v1/me/keys', headers=headers, json={'keyId': key}).json() == {'error': 'not-writer'}
    assert client.post('/v1/me/writer', headers=headers).status_code == 204
    assert client.post('/v1/me/keys', headers=headers, json={'keyId': key}).status_code == 200
    p = type('P', (), {'headers': headers})()
    assert put(client, p, db_key(), b'recovered', key_id=key).status_code == 201
    old = type('P', (), {'headers': bearer(lost['token'])})()
    assert put(client, old, db_key(2), b'old', key_id=key).json() == {'error': 'not-writer'}
