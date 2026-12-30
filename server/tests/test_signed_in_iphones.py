"""c08/b11 session list and sign-out, with proof before any target lookup."""
import uuid

import pytest

from recap_server import db, sessions
from registry_helpers import state


def test_exact_live_list_fields_current_first_last_used_then_id(harness, client):
    a = harness.account(label='  iPhone\t17 ')
    b = harness.session(a, label='iPhone 16')
    c = harness.session(a, label='iPhone 15')
    ended = harness.session(a)
    idle = harness.session(a)
    harness.account()
    now = harness.clock.now_ms()
    with db.transaction(harness.config.database_path) as conn:
        sessions.end(conn, ended.session_id, now_ms=now)
        conn.execute('UPDATE session SET last_used_at = ? WHERE id = ?', (now - sessions.IDLE_MS, idle.session_id))
        conn.execute('UPDATE session SET last_used_at = ? WHERE id IN (?, ?)', (now - 1, b.session_id, c.session_id))
    response = client.get('/v1/me/sessions', headers=a.headers)
    assert response.status_code == 200
    result = response.json()['sessions']
    assert [r['id'] for r in result] == [a.session_id, *sorted([b.session_id, c.session_id])]
    assert result[0] == {'id': a.session_id, 'deviceLabel': 'iPhone 17', 'method': 'apple', 'createdAt': now,
                         'lastUsedAt': now, 'current': True, 'writer': True}
    assert all(set(r) == set(result[0]) for r in result)
    assert all(not r['current'] and not r['writer'] for r in result[1:])


@pytest.mark.parametrize('explicit', [False, True])
def test_sign_out_self_needs_no_proof_and_next_request_is_401(harness, client, explicit):
    a = harness.account()
    b = harness.session(a)
    harness.clock.advance(sessions.PROOF_MS)
    target = a.session_id if explicit else 'current'
    assert client.delete('/v1/me/sessions/' + target, headers=a.headers).status_code == 204
    assert client.get('/v1/me', headers=a.headers).status_code == 401
    assert client.get('/v1/me', headers=b.headers).json()['writer'] is False
    assert harness.rows('SELECT kind, session_id, device_label FROM account_event') == [
        ('session-ended', a.session_id, 'iPhone 17 Pro Max')]


def test_end_other_records_its_label_and_retry_has_no_event(harness, client):
    a = harness.account()
    b = harness.session(a, label='  iPhone\n16 ')
    assert client.delete('/v1/me/sessions/' + b.session_id, headers=a.headers).status_code == 204
    assert client.get('/v1/me', headers=b.headers).status_code == 401
    assert [r['id'] for r in client.get('/v1/me/sessions', headers=a.headers).json()['sessions']] == [a.session_id]
    assert harness.rows('SELECT kind, session_id, device_label FROM account_event') == [
        ('session-ended', a.session_id, 'iPhone 16')]
    before = state(harness)
    assert client.delete('/v1/me/sessions/' + b.session_id, headers=a.headers).status_code == 204
    assert state(harness) == before


def test_unknown_malformed_and_other_account_ids_are_identical_and_proof_first(harness, client):
    a, stranger = harness.account(), harness.account()
    ids = ['nonsense', str(uuid.uuid4()), stranger.session_id]
    before = state(harness)
    for target in ids:
        response = client.delete('/v1/me/sessions/' + target, headers=a.headers)
        assert response.status_code == 404 and response.json() == {'error': 'not-found'}
    assert state(harness) == before
    harness.clock.advance(sessions.PROOF_MS)
    for target in ids:
        response = client.delete('/v1/me/sessions/' + target, headers=a.headers)
        assert response.status_code == 403 and response.json() == {'error': 'proof-needed'}
    assert state(harness) == before


def test_ending_writer_leaves_no_live_writer(harness, client):
    a = harness.account()
    b, c = harness.session(a), harness.session(a)
    assert client.delete('/v1/me/sessions/' + a.session_id, headers=b.headers).status_code == 204
    for p in (b, c):
        assert client.get('/v1/me', headers=p.headers).json()['writer'] is False
        assert not any(r['writer'] for r in client.get('/v1/me/sessions', headers=p.headers).json()['sessions'])


def test_other_sessions_order_by_last_used_before_uuid(harness, client):
    a = harness.account()
    b, c = harness.session(a), harness.session(a)
    # Whichever id sorts later is made more recently used, so an id-only sort cannot pass.
    recent, earlier = sorted((b, c), key=lambda p: p.session_id, reverse=True)
    now = harness.clock.now_ms()
    with db.transaction(harness.config.database_path) as conn:
        # A clock rollback can leave another phone ahead of now: current must still lead.
        conn.execute('UPDATE session SET last_used_at = ? WHERE id = ?', (now + 1000, recent.session_id))
        conn.execute('UPDATE session SET last_used_at = ? WHERE id = ?', (now - 2, earlier.session_id))
    rows = client.get('/v1/me/sessions', headers=a.headers).json()['sessions']
    assert [r['id'] for r in rows] == [a.session_id, recent.session_id, earlier.session_id]
    assert rows[1]['lastUsedAt'] == now + 1000
