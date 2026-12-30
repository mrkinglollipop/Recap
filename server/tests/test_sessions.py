"""Sessions (addendum 3.5): 90 idle days, no absolute limit, the token stored only as its hash."""
import pytest

from conftest import journal_key, put
from recap_server import db, sessions, tokens
from recap_server.config import DAY_MS


def _me(client, person):
    return client.get('/v1/me', headers=person.headers)


def test_an_ended_session_is_signed_out(harness, client):
    a = harness.account()
    with db.transaction(harness.config.database_path) as conn:
        sessions.end(conn, a.session_id, now_ms=harness.clock.now_ms())
    response = _me(client, a)
    assert response.status_code == 401 and response.json() == {'error': 'signed-out'}
    assert put(client, a, journal_key(), b'x').status_code == 401


def test_ninety_idle_days_end_a_session_and_eighty_nine_do_not(harness, client):
    a, b = harness.account(), harness.account()
    harness.clock.advance(89 * DAY_MS)
    assert _me(client, a).status_code == 200
    harness.clock.advance(DAY_MS)  # b now idle exactly 90 days; a only 1.
    assert _me(client, b).status_code == 401
    assert _me(client, a).status_code == 200
    harness.clock.advance(90 * DAY_MS - 1)
    assert _me(client, a).status_code == 200


def test_a_session_used_every_sixty_days_lives_on(harness, client):
    a = harness.account()
    for _ in range(400 // 60 + 1):
        harness.clock.advance(60 * DAY_MS)
        assert _me(client, a).status_code == 200
    assert harness.clock.now_ms() - harness.rows('SELECT created_at FROM session')[0][0] >= 400 * DAY_MS


def test_the_token_is_nowhere_in_the_database_file(harness, client):
    a = harness.account()
    assert _me(client, a).status_code == 200
    conn = harness.connect()
    conn.execute('PRAGMA wal_checkpoint(TRUNCATE)')
    conn.close()
    files = [p for p in harness.data_dir.iterdir() if p.name.startswith('recap-server.sqlite')]
    blob = b''.join(p.read_bytes() for p in files)
    assert a.token.encode() not in blob
    assert tokens.hash_token(a.token).encode() in blob
    assert a.token not in repr(sessions.Started('id', a.token))


@pytest.mark.parametrize('header', [None, 'Bearer', 'Bearer short', 'Basic abc', 'bearer ' + 'a' * 43,
                                    'Bearer ' + 'a' * 42 + '!', 'Bearer ' + 'a' * 44])
def test_a_malformed_bearer_is_signed_out(harness, client, header):
    harness.account()
    response = client.get('/v1/me', headers={'Authorization': header} if header else {})
    assert response.status_code == 401 and response.json() == {'error': 'signed-out'}


def test_two_authorization_headers_are_signed_out(harness, client):
    a = harness.account()
    two = [('Authorization', f'Bearer {a.token}'), ('Authorization', f'Bearer {a.token}')]
    response = client.get('/v1/me', headers=two)
    assert response.status_code == 401 and response.json() == {'error': 'signed-out'}
    assert client.get('/v1/objects', headers=two).status_code == 401


def test_start_stores_the_method_label_and_proof(harness):
    a = harness.account(method='passkey', label='  iPhone\t17   Pro ' + 'x' * 200)
    (method, label, proved, created, last), = harness.rows(
        'SELECT method, device_label, proved_at, created_at, last_used_at FROM session')
    assert method == 'passkey' and label.startswith('iPhone 17 Pro x') and len(label) == 100
    assert proved == created == last == harness.clock.now_ms()
    with pytest.raises(ValueError):
        with db.transaction(harness.config.database_path) as conn:
            sessions.start(conn, a.account_id, 'password', 'x')


def test_authenticate_marks_the_session_used(harness, client):
    a = harness.account()
    harness.clock.advance(1234)
    _me(client, a)
    assert harness.rows('SELECT last_used_at FROM session') == [(harness.clock.now_ms(),)]
