"""Start-fresh races; R147 permits the same key id on a different account."""
import pytest

from conftest import db_key, put
from recap_server import db, sessions
from registry_helpers import fresh_body, keys, new_key, recovery, simultaneous, state, wrap_body


def test_start_keeps_older_rows_wraps_objects_and_retry_needs_no_proof(harness, client):
    a = harness.account()
    recovery(client, a, wrap_body())
    put(client, a, db_key(), b'old bytes')
    non_writer = harness.session(a)
    body = fresh_body(a.key_id, 1)
    response = client.post('/v1/me/keys/fresh', headers=non_writer.headers, json=body)
    assert response.json() == {'result': 'adopted', 'keyId': body['keyId'], 'ordinal': 2, 'revision': 2}
    listed = keys(client, a)
    assert [k['anchored'] for k in listed['keys']] == [True, True]
    assert [k['superseded'] for k in listed['keys']] == [False, False]
    assert listed['objects'] == [{'keyId': a.key_id, 'count': 1}]
    assert {w['keyId'] for w in client.get('/v1/me/recovery', headers=a.headers).json()['wraps']} == {
        a.key_id, body['keyId']}
    before = state(harness)
    harness.clock.advance(sessions.PROOF_MS)
    assert client.post('/v1/me/keys/fresh', headers=non_writer.headers, json=body).json() == response.json()
    assert state(harness) == before
    assert harness.rows('SELECT kind FROM account_event') == [('fresh-start',)]


def test_second_phone_conflicts_then_can_name_the_new_current_key(harness, client):
    a = harness.account()
    recovery(client, a, wrap_body())
    first, second = fresh_body(a.key_id, 1), fresh_body(a.key_id, 1)
    assert client.post('/v1/me/keys/fresh', headers=a.headers, json=first).status_code == 200
    before = state(harness)
    assert client.post('/v1/me/keys/fresh', headers=a.headers, json=second).json() == {'error': 'conflict'}
    assert state(harness) == before
    second.update(after=first['keyId'], expectedRevision=2)
    assert client.post('/v1/me/keys/fresh', headers=a.headers, json=second).json()['ordinal'] == 3


def test_two_starts_at_once_give_one_key(harness):
    a = harness.account()
    requests = [('POST', '/v1/me/keys/fresh', {'headers': a.headers, 'json': fresh_body(a.key_id)}) for _ in range(2)]
    answers = simultaneous(harness, requests)
    assert sorted(r.status_code for r in answers) == [200, 409]
    assert harness.rows('SELECT count(*) FROM key_registry') == [(2,)]
    assert harness.rows('SELECT count(*) FROM account_event') == [(1,)]


@pytest.mark.parametrize('expected', [0, 2])
def test_stale_or_ahead_revision_code_changed_without_any_write(harness, client, expected):
    a = harness.account()
    recovery(client, a, wrap_body())
    before = state(harness)
    response = client.post('/v1/me/keys/fresh', headers=a.headers, json=fresh_body(a.key_id, expected))
    assert response.status_code == 409 and response.json() == {'error': 'code-changed'}
    assert state(harness) == before


def test_an_unanchored_key_supersedes_immediately_and_ordinals_never_reuse(harness, client):
    a = harness.account()
    body = fresh_body(a.key_id)
    assert client.post('/v1/me/keys/fresh', headers=a.headers, json=body).json()['ordinal'] == 2
    assert harness.rows('SELECT superseded_by, anchored_at FROM key_registry WHERE key_id = ?',
                        (bytes.fromhex(a.key_id),)) == [(bytes.fromhex(body['keyId']), None)]


def test_no_key_after_null_and_R147_cross_account_same_id(harness, client):
    a, b = harness.account(), harness.account(key=False)
    body = fresh_body(None, keyId=a.key_id)
    assert client.post('/v1/me/keys/fresh', headers=b.headers, json=body).json() == {
        'result': 'adopted', 'keyId': a.key_id, 'ordinal': 1, 'revision': 1}
    assert keys(client, a)['keys'][0]['anchored'] is False


def test_existing_key_without_matching_wrap_and_superseded_id_refuse(harness, client):
    a = harness.account()
    assert client.post('/v1/me/keys/fresh', headers=a.headers, json=fresh_body(a.key_id, keyId=a.key_id)).json() == {
        'error': 'conflict'}
    assert client.post('/v1/me/keys/fresh', headers=a.headers, json=fresh_body(a.key_id)).status_code == 200
    assert client.post('/v1/me/keys/fresh', headers=a.headers, json=fresh_body(a.key_id, keyId=a.key_id)).json() == {
        'error': 'key-superseded'}


@pytest.mark.parametrize('changes,field', [({'after': 'x'}, 'after'), ({'wrap': 'AAAA'}, 'wrap'),
    ({'expectedRevision': True}, 'expectedRevision'), ({'opId': 'x'}, 'opId'), ({'keyId': 'AB' * 16}, 'keyId'),
    ({'extra': 1}, 'extra')])
def test_malformed_fresh_bodies(harness, client, changes, field):
    a = harness.account()
    before = state(harness)
    response = client.post('/v1/me/keys/fresh', headers=a.headers, json=fresh_body(a.key_id, **changes))
    assert response.status_code == 422 and response.json() == {'error': 'invalid', 'fields': [field]}
    assert state(harness) == before


def test_after_required_and_no_proof_refusal(harness, client):
    a = harness.account()
    body = fresh_body(a.key_id)
    del body['after']
    response = client.post('/v1/me/keys/fresh', headers=a.headers, json=body)
    assert response.status_code == 422 and response.json()['fields'] == ['after']
    harness.clock.advance(sessions.PROOF_MS)
    before = state(harness)
    response = client.post('/v1/me/keys/fresh', headers=a.headers, json=fresh_body(a.key_id))
    assert response.status_code == 403 and response.json() == {'error': 'proof-needed'}
    assert state(harness) == before


def test_ordinal_255_start_refuses_before_supersede_or_any_wrap(harness, client):
    a = harness.account()
    with db.transaction(harness.config.database_path) as conn:
        conn.execute('UPDATE key_registry SET ordinal = 255 WHERE account_id = ?', (a.account_id,))
    before = state(harness)
    response = client.post('/v1/me/keys/fresh', headers=a.headers, json=fresh_body(a.key_id))
    assert response.status_code == 409 and response.json() == {'error': 'conflict'}
    assert state(harness) == before


def test_code_replaced_while_fresh_was_staged_refuses_its_old_revision(harness, client):
    a = harness.account()
    assert recovery(client, a, wrap_body()).json() == {'revision': 1}
    staged = fresh_body(a.key_id, 1)
    other = harness.session(a)
    assert recovery(client, other, wrap_body(1)).json() == {'revision': 2}
    before = state(harness)
    response = client.post('/v1/me/keys/fresh', headers=a.headers, json=staged)
    assert response.status_code == 409 and response.json() == {'error': 'code-changed'}
    assert state(harness) == before
