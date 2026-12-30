"""c04/c13: per-session account notices, bounded reads, method metadata and monotone acknowledgements."""
import pytest

from apple_fakes import bearer, issue_nonce, sign_in
from recap_server import db, events
from registry_helpers import state


def me(client, p):
    return client.get('/v1/me', headers=p.headers).json()


def test_claim_event_on_other_phone_until_ack_never_on_actor(harness, client):
    a = harness.account()
    b = harness.session(a, label='  iPhone\t16 ')
    client.post('/v1/me/writer', headers=b.headers)
    event = me(client, a)['events']
    assert len(event) == 1
    assert event[0] == {'id': event[0]['id'], 'kind': 'writer-claimed', 'at': harness.clock.now_ms(),
                         'deviceLabel': 'iPhone 16', 'method': None}
    assert me(client, b)['events'] == []
    assert me(client, a)['events'] == event  # Delivered until ack, including a lost response.
    assert client.post('/v1/me/events/ack', headers=a.headers, json={'upTo': event[0]['id']}).status_code == 204
    assert me(client, a)['events'] == []


def test_real_sign_in_records_method_label_and_new_sessions_see_no_history(harness, client):
    first = sign_in(client, harness)
    raw = issue_nonce(client)
    response = client.post('/v1/auth/apple', json={'identityToken': harness.apple.token(raw), 'nonce': raw,
                                                 'deviceLabel': '  iPhone\n16 '})
    assert response.status_code == 200
    second = response.json()
    rows = client.get('/v1/me', headers=bearer(first['token'])).json()['events']
    assert [(e['kind'], e['deviceLabel'], e['method']) for e in rows] == [('session-started', 'iPhone 16', 'apple')]
    assert client.get('/v1/me', headers=bearer(second['token'])).json()['events'] == []
    a = harness.account()
    before = harness.rows('SELECT * FROM account_event')
    harness.session(a, method='passkey')
    assert harness.rows('SELECT * FROM account_event') == before  # Harness creates sessions, never notices.


def test_late_session_sees_no_past_events_and_ack_is_clamped_never_moves_back(harness, client):
    a = harness.account()
    b = harness.session(a)
    client.post('/v1/me/writer', headers=b.headers)
    late = harness.session(a)
    assert me(client, late)['events'] == []
    highest = me(client, a)['events'][-1]['id']
    for up_to in (10**100, 0, highest - 1):
        assert client.post('/v1/me/events/ack', headers=a.headers, json={'upTo': up_to}).status_code == 204
        assert harness.rows('SELECT events_seen FROM session WHERE id = ?', (a.session_id,)) == [(highest,)]
    assert me(client, a)['events'] == []


def test_sixty_events_page_fifty_then_ten_and_other_accounts_hidden(harness, client):
    a, other = harness.account(), harness.account()
    b = harness.session(a)
    with db.transaction(harness.config.database_path) as conn:
        for _ in range(60):
            events.record(conn, a.account_id, 'writer-claimed', now_ms=harness.clock.now_ms(),
                          session_id=b.session_id, device_label='iPhone 16')
        events.record(conn, other.account_id, 'writer-claimed', now_ms=harness.clock.now_ms())
    first = me(client, a)['events']
    assert len(first) == 50 and [r['id'] for r in first] == sorted(r['id'] for r in first)
    assert len(me(client, other)['events']) == 1
    assert client.post('/v1/me/events/ack', headers=a.headers, json={'upTo': first[-1]['id']}).status_code == 204
    assert len(me(client, a)['events']) == 10
    assert me(client, b)['events'] == []


def test_methods_apple_tracks_real_link_revocation_and_passkey_count(harness, client):
    a = harness.account(method='passkey')
    assert me(client, a)['methods'] == {'apple': False, 'passkeys': 0}
    raw = client.post('/v1/me/proof/apple/nonce', headers=a.headers).json()['nonce']
    assert client.post('/v1/me/apple', headers=a.headers,
                       json={'identityToken': harness.apple.token(raw), 'nonce': raw}).status_code == 204
    assert me(client, a)['methods'] == {'apple': True, 'passkeys': 0}
    with db.transaction(harness.config.database_path) as conn:
        conn.execute('UPDATE apple_identity SET revoked_at = 1 WHERE account_id = ?', (a.account_id,))
    assert me(client, a)['methods'] == {'apple': False, 'passkeys': 0}


@pytest.mark.parametrize('payload,fields', [({'upTo': True}, ['upTo']), ({'upTo': -1}, ['upTo']),
    ({'upTo': 1.5}, ['upTo']), ({}, ['upTo']), ({'upTo': 0, 'extra': 1}, ['extra'])])
def test_bad_ack_refuses_without_changing_state(harness, client, payload, fields):
    a = harness.account()
    before = state(harness)
    response = client.post('/v1/me/events/ack', headers=a.headers, json=payload)
    assert response.status_code == 422 and response.json() == {'error': 'invalid', 'fields': fields}
    assert state(harness) == before
