"""R144(4)/R147/R153: first opaque link stays; retire old wraps using the newest reachable wrap."""
import pytest

from recap_server import db
from recap_server.config import KEY_SUPERSEDE_MS
from registry_helpers import fresh_body, keys, link_body, new_key, recovery, register, state, wrap_body


def test_link_lists_and_deletes_old_wrap_in_same_transaction_first_link_stays(harness, client):
    a = harness.account()
    recovery(client, a, wrap_body())
    body = fresh_body(a.key_id, 1)
    client.post('/v1/me/keys/fresh', headers=a.headers, json=body)
    link = link_body(a.key_id, body['keyId'])
    assert client.put('/v1/me/keys/links', headers=a.headers, json=link).json() == {'result': 'linked'}
    assert keys(client, a)['links'] == [link]
    wraps = client.get('/v1/me/recovery', headers=a.headers).json()['wraps']
    assert [w['keyId'] for w in wraps] == [body['keyId']]
    before = state(harness)
    again = client.put('/v1/me/keys/links', headers=a.headers, json=link_body(a.key_id, body['keyId']))
    assert again.json() == {'result': 'already'}
    assert state(harness) == before


def test_link_without_destination_wrap_keeps_old_wrap_and_retry_uses_stored_destination(harness, client):
    a = harness.account()
    recovery(client, a, wrap_body())
    newer, other = new_key(), new_key()
    assert client.post('/v1/me/keys/fresh', headers=a.headers,
                       json=fresh_body(a.key_id, 1, keyId=newer)).status_code == 200
    assert client.post('/v1/me/keys/fresh', headers=a.headers,
                       json=fresh_body(newer, 2, keyId=other)).status_code == 200
    # Restore lost these wraps: both anchored keys still exist, without recovery material.
    with db.transaction(harness.config.database_path) as conn:
        conn.execute('DELETE FROM key_wrap WHERE account_id = ? AND key_id != ?',
                     (a.account_id, bytes.fromhex(a.key_id)))
    first = link_body(a.key_id, newer)
    assert client.put('/v1/me/keys/links', headers=a.headers, json=first).json() == {'result': 'linked'}
    assert recovery(client, a, wrap_body(3), other).json() == {'revision': 4}
    assert client.put('/v1/me/keys/links', headers=a.headers, json=link_body(a.key_id, other)).json() == {'result': 'already'}
    assert {w['keyId'] for w in client.get('/v1/me/recovery', headers=a.headers).json()['wraps']} == {a.key_id, other}
    assert recovery(client, a, wrap_body(4), newer).json() == {'revision': 5}
    assert client.put('/v1/me/keys/links', headers=a.headers, json=first).json() == {'result': 'already'}
    assert {w['keyId'] for w in client.get('/v1/me/recovery', headers=a.headers).json()['wraps']} == {newer, other}
    assert keys(client, a)['links'] == [first]


@pytest.mark.parametrize('which', ['older', 'newer', 'other-account', 'superseded', 'equal'])
def test_link_refusals_leave_all_state(harness, client, which):
    a, stranger = harness.account(), harness.account()
    newer = new_key()
    harness.clock.advance(KEY_SUPERSEDE_MS)
    assert register(client, a, newer, supersedes=a.key_id).status_code == 200
    older = a.key_id
    error, status = 'unknown-key', 409
    if which == 'older':
        older = new_key()
    elif which == 'newer':
        newer = new_key()
    elif which == 'other-account':
        older = stranger.key_id
    elif which == 'superseded':
        with db.transaction(harness.config.database_path) as conn:
            conn.execute('UPDATE key_registry SET superseded_at = 1, superseded_by = ? '
                         'WHERE account_id = ? AND key_id = ?', (bytes.fromhex(older), a.account_id, bytes.fromhex(newer)))
        error = 'key-superseded'
    else:
        newer = older
        error, status = 'invalid', 422
    before = state(harness)
    response = client.put('/v1/me/keys/links', headers=a.headers, json=link_body(older, newer))
    assert response.status_code == status
    assert response.json() == ({'error': error, 'fields': ['newerKeyId']} if status == 422 else {'error': error})
    assert state(harness) == before


def test_start_fresh_then_new_code_on_older_key_survives_link_to_stale_wrap(harness, client):
    a = harness.account()
    b = harness.session(a)
    code_a = wrap_body()
    assert recovery(client, a, code_a).json() == {'revision': 1}
    fresh = fresh_body(a.key_id, 1)
    assert client.post('/v1/me/keys/fresh', headers=b.headers, json=fresh).json()['revision'] == 2
    code_c = wrap_body(2)
    assert recovery(client, a, code_c).json() == {'revision': 3}
    assert client.post('/v1/me/writer', headers=b.headers).status_code == 204
    link = link_body(a.key_id, fresh['keyId'])
    assert client.put('/v1/me/keys/links', headers=b.headers, json=link).json() == {'result': 'linked'}
    result = client.get('/v1/me/recovery', headers=b.headers).json()
    assert result['revision'] == 3
    assert next(w for w in result['wraps'] if w['keyId'] == a.key_id) == {
        'keyId': a.key_id, 'codeId': code_c['codeId'], 'wrap': code_c['wrap']}
    assert harness.rows('SELECT revision FROM key_wrap WHERE account_id = ? AND key_id = ?',
                        (a.account_id, bytes.fromhex(a.key_id))) == [(3,)]
    assert keys(client, b)['links'] == [link]
    before = state(harness)
    assert client.put('/v1/me/keys/links', headers=b.headers, json=link).json() == {'result': 'already'}
    assert state(harness) == before
    # Once the stored destination catches up, retrying can retire the older wrap safely.
    assert recovery(client, b, wrap_body(3), key_id=fresh['keyId']).json() == {'revision': 4}
    assert client.put('/v1/me/keys/links', headers=b.headers, json=link).json() == {'result': 'already'}
    assert [w['keyId'] for w in client.get('/v1/me/recovery', headers=b.headers).json()['wraps']] == [fresh['keyId']]


def test_newest_first_link_chain_retires_both_replaced_wraps(harness, client):
    a = harness.account()
    assert recovery(client, a, wrap_body()).json() == {'revision': 1}
    key2, key3 = new_key(), new_key()
    assert client.post('/v1/me/keys/fresh', headers=a.headers,
                       json=fresh_body(a.key_id, 1, keyId=key2)).json()['revision'] == 2
    assert client.post('/v1/me/keys/fresh', headers=a.headers,
                       json=fresh_body(key2, 2, keyId=key3)).json()['revision'] == 3
    second = link_body(key2, key3)
    assert client.put('/v1/me/keys/links', headers=a.headers, json=second).json() == {'result': 'linked'}
    assert {w['keyId'] for w in client.get('/v1/me/recovery', headers=a.headers).json()['wraps']} == {a.key_id, key3}
    first = link_body(a.key_id, key2)
    assert client.put('/v1/me/keys/links', headers=a.headers, json=first).json() == {'result': 'linked'}
    result = client.get('/v1/me/recovery', headers=a.headers).json()
    assert result['revision'] == 3
    assert [w['keyId'] for w in result['wraps']] == [key3]
    assert {l['olderKeyId']: l for l in keys(client, a)['links']} == {a.key_id: first, key2: second}
    before = state(harness)
    # A conflicting retry must still follow the stored key1 -> key2 -> key3 chain.
    assert client.put('/v1/me/keys/links', headers=a.headers,
                      json=link_body(a.key_id, key3)).json() == {'result': 'already'}
    assert state(harness) == before


def test_chain_uses_highest_revision_not_only_terminal_wrap(harness, client):
    a = harness.account()
    assert recovery(client, a, wrap_body()).json() == {'revision': 1}
    key2, key3 = new_key(), new_key()
    for after, revision, key in ((a.key_id, 1, key2), (key2, 2, key3)):
        assert client.post('/v1/me/keys/fresh', headers=a.headers,
                           json=fresh_body(after, revision, keyId=key)).status_code == 200
    assert recovery(client, a, wrap_body(3), key_id=a.key_id).json() == {'revision': 4}
    assert recovery(client, a, wrap_body(4), key_id=key2).json() == {'revision': 5}
    assert client.put('/v1/me/keys/links', headers=a.headers, json=link_body(key2, key3)).status_code == 200
    assert client.put('/v1/me/keys/links', headers=a.headers, json=link_body(a.key_id, key2)).status_code == 200
    assert {w['keyId'] for w in client.get('/v1/me/recovery', headers=a.headers).json()['wraps']} == {key2, key3}


def test_link_cycle_without_other_wrap_preserves_older_wrap_and_terminates(harness, client):
    a = harness.account()
    assert recovery(client, a, wrap_body()).status_code == 200
    newer = new_key()
    assert register(client, a, newer, held=True, ordinal=2).status_code == 200
    assert client.put('/v1/me/keys/links', headers=a.headers, json=link_body(a.key_id, newer)).status_code == 200
    assert client.put('/v1/me/keys/links', headers=a.headers, json=link_body(newer, a.key_id)).status_code == 200
    assert client.put('/v1/me/keys/links', headers=a.headers,
                      json=link_body(a.key_id, newer)).json() == {'result': 'already'}
    assert [w['keyId'] for w in client.get('/v1/me/recovery', headers=a.headers).json()['wraps']] == [a.key_id]
