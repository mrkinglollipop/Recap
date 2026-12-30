"""Recovery revision/operation races and canonical opaque wraps (a11)."""
import base64

import pytest

from recap_server import db, sessions
from recap_server.config import KEY_SUPERSEDE_MS
from registry_helpers import fresh_body, keys, new_key, recovery, register, simultaneous, state, wrap_body


def test_get_before_and_after_first_wrap_anchors_without_proof(harness, client):
    a = harness.account()
    assert client.get('/v1/me/recovery', headers=a.headers).json() == {'revision': 0, 'changedAt': None, 'wraps': []}
    harness.clock.advance(sessions.PROOF_MS)
    body = wrap_body()
    assert recovery(client, a, body).json() == {'revision': 1}
    assert client.get('/v1/me/recovery', headers=a.headers).json() == {
        'revision': 1, 'changedAt': harness.clock.now_ms(),
        'wraps': [{'keyId': a.key_id, 'codeId': body['codeId'], 'wrap': body['wrap']}]}
    assert keys(client, a)['keys'][0]['anchored'] is True
    harness.clock.advance(KEY_SUPERSEDE_MS)
    assert register(client, a, supersedes=a.key_id).json() == {'error': 'conflict'}


def test_same_op_retry_after_proof_expiry_preserves_first_result(harness, client):
    a = harness.account()
    assert recovery(client, a, wrap_body()).json() == {'revision': 1}
    replacement = wrap_body(1)
    assert recovery(client, a, replacement).json() == {'revision': 2}
    before = state(harness)
    assert recovery(client, a, replacement).json() == {'revision': 2}
    harness.clock.advance(sessions.PROOF_MS)
    assert recovery(client, a, replacement).json() == {'revision': 2}
    assert state(harness) == before


def test_concurrent_first_setups_one_wins(harness):
    a = harness.account()
    requests = [('PUT', '/v1/me/recovery', {'headers': {**a.headers, 'X-Recap-Key-Id': a.key_id},
                                          'json': wrap_body()}) for _ in range(2)]
    answers = simultaneous(harness, requests)
    assert sorted(r.status_code for r in answers) == [200, 409]
    assert harness.rows('SELECT revision FROM recovery_code') == [(1,)]


def test_late_earlier_attempt_cannot_replace_later(harness, client):
    a = harness.account()
    earlier, later = wrap_body(), wrap_body(1)
    assert recovery(client, a, earlier).json() == {'revision': 1}
    assert recovery(client, a, later).json() == {'revision': 2}
    before = state(harness)
    assert recovery(client, a, earlier).json() == {'error': 'conflict'}
    assert state(harness) == before


def test_first_setup_requires_writer_replacement_accepts_proved_non_writer(harness, client):
    a = harness.account()
    b = harness.session(a)
    before = state(harness)
    assert recovery(client, b, wrap_body()).json() == {'error': 'not-writer'}
    assert state(harness) == before
    assert recovery(client, a, wrap_body()).status_code == 200
    assert recovery(client, b, wrap_body(1)).json() == {'revision': 2}
    assert harness.rows('SELECT kind, session_id FROM account_event') == [('recovery-code-replaced', b.session_id)]


def test_replacement_proof_boundary(harness, client):
    a = harness.account()
    recovery(client, a, wrap_body())
    harness.clock.advance(sessions.PROOF_MS)
    before = state(harness)
    assert recovery(client, a, wrap_body(1)).json() == {'error': 'proof-needed'}
    assert state(harness) == before
    harness.clock.advance(-1)
    assert recovery(client, a, wrap_body(1)).status_code == 200


def test_replacement_leaves_unlinked_older_wrap_alone(harness, client):
    a = harness.account()
    old_body = wrap_body()
    recovery(client, a, old_body)
    newer = new_key()
    assert client.post('/v1/me/keys/fresh', headers=a.headers,
                       json=fresh_body(a.key_id, 1, keyId=newer)).json()['revision'] == 2
    assert recovery(client, a, wrap_body(2), newer).json() == {'revision': 3}
    wraps = client.get('/v1/me/recovery', headers=a.headers).json()['wraps']
    assert next(w for w in wraps if w['keyId'] == a.key_id) == {
        'keyId': a.key_id, 'codeId': old_body['codeId'], 'wrap': old_body['wrap']}


@pytest.mark.parametrize('change,field', [
    ({'wrap': '!' * 40}, 'wrap'), ({'wrap': base64.b64encode(b'x' * 27).decode()}, 'wrap'),
    ({'wrap': base64.b64encode(b'x' * 1025).decode()}, 'wrap'),
    ({'wrap': base64.b64encode(b'x' * 28).decode()[:-3] + 'B=='}, 'wrap'),
    ({'wrap': base64.b64encode(b'x' * 28).decode() + '\n'}, 'wrap'),
    ({'codeId': 'ABC'}, 'codeId'), ({'expectedRevision': True}, 'expectedRevision'),
    ({'expectedRevision': -1}, 'expectedRevision'), ({'expectedRevision': 2**31 - 1}, 'expectedRevision'),
    ({'opId': 'ABCDEFAB-CDEF-ABCD-EFAB-CDEFABCDEFAB'}, 'opId'), ({'opId': None}, 'opId'),
    ({'opId': 'a' * 32}, 'opId'), ({'extra': 1}, 'extra')])
def test_wrap_invalid_fields(harness, client, change, field):
    a = harness.account()
    before = state(harness)
    response = recovery(client, a, wrap_body(**change))
    assert response.status_code == 422 and response.json() == {'error': 'invalid', 'fields': [field]}
    assert state(harness) == before


@pytest.mark.parametrize('values', [[], ['a'], ['AB' * 16], ['a' * 32, 'a' * 32]])
def test_recovery_requires_exactly_one_lowercase_key_header(harness, client, values):
    a = harness.account()
    headers = list(a.headers.items()) + [('X-Recap-Key-Id', v) for v in values]
    response = client.put('/v1/me/recovery', headers=headers, json=wrap_body())
    assert response.status_code == 422 and response.json() == {'error': 'invalid', 'fields': ['X-Recap-Key-Id']}
