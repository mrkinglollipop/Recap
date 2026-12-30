"""The writer role bound to a session (addendum 0 item 8, decision 5 step 3): only the writer session's PUT and
DELETE go through. Anything else is 409 not-writer, whatever the request carries, and before any row lookup (R128)."""
import json

from conftest import KEY_ID, db_key, journal_key, put, sha

EXISTING = db_key(1)
MISSING = db_key(2)
NOT_WRITER = {'error': 'not-writer'}


def _variants(other, writer, data):
    """Every way the brief names for a non-writer to dress up a request."""
    correct = {'If-None-Match': '*', 'X-Recap-SHA256': sha(data), 'X-Recap-Key-Id': KEY_ID}
    return {
        'no headers': ({}, None, b''),
        'all correct': (correct, None, data),
        'writer session in a header': ({**correct, 'X-Recap-Session': writer.session_id,
                                        'X-Recap-Writer': writer.session_id}, None, data),
        'writer session in the query': (correct, {'session': writer.session_id, 'sessionId': writer.session_id}, data),
        'writer session in the body': ({'X-Recap-SHA256': sha(json.dumps({'sessionId': writer.session_id}).encode()),
                                        'If-None-Match': '*', 'X-Recap-Key-Id': KEY_ID}, None,
                                       json.dumps({'sessionId': writer.session_id}).encode()),
        'account named in a header': ({**correct, 'X-Recap-Account': other.account_id,
                                       'X-Account-Id': other.account_id}, None, data),
    }


def _attempts(client, other, writer):
    data = b'from a session that is not the writer'
    for name, (extra, params, body) in _variants(other, writer, data).items():
        headers = {**other.headers, **extra}
        yield name, 'PUT new', client.put('/v1/objects/' + MISSING, content=body, headers=headers, params=params)
        yield name, 'PUT existing', client.put('/v1/objects/' + EXISTING, content=body, headers=headers, params=params)
        yield name, 'DELETE existing', client.request('DELETE', '/v1/objects/' + EXISTING, content=body,
                                                      headers=headers, params=params)
        yield name, 'DELETE missing', client.request('DELETE', '/v1/objects/' + MISSING, content=body,
                                                     headers=headers, params=params)


def test_another_live_session_of_the_account_is_not_the_writer(harness, client):
    writer = harness.account()
    other = harness.session(writer)
    first = b'the writer snapshot'
    assert put(client, writer, EXISTING, first).status_code == 201
    harness.clock.advance(36 * 86400000)  # The lock would allow deleting it: the refusal is the role, not the lock.
    for name, what, response in _attempts(client, other, writer):
        assert response.status_code == 409 and response.json() == NOT_WRITER, (name, what, response.text)
    assert harness.rows('SELECT key, sha256 FROM object') == [(EXISTING, sha(first))]
    assert harness.temp_files() == []
    # The writer still succeeds afterwards.
    assert put(client, writer, MISSING, b'second').status_code == 201
    assert client.delete('/v1/objects/' + EXISTING, headers=writer.headers).status_code == 204


def test_with_no_writer_row_nobody_writes(harness, client):
    a = harness.account()
    assert put(client, a, EXISTING, b'one').status_code == 201
    conn = harness.connect()
    conn.execute('DELETE FROM writer')
    conn.close()
    for name, what, response in _attempts(client, a, a):
        assert response.status_code == 409 and response.json() == NOT_WRITER, (name, what)
    missing = client.delete('/v1/objects/' + journal_key(5), headers=a.headers)
    assert missing.status_code == 409 and missing.json() == NOT_WRITER
    harness.make_writer(a)
    assert put(client, a, MISSING, b'two').status_code == 201


def test_a_non_writer_can_read(harness, client):
    writer = harness.account()
    reader = harness.session(writer)
    data = b'readable by every session of the account'
    put(client, writer, journal_key(), data)
    assert client.get('/v1/objects/' + journal_key(), headers=reader.headers).content == data
    head = client.head('/v1/objects/' + journal_key(), headers=reader.headers)
    assert head.status_code == 200 and head.headers['x-recap-sha256'] == sha(data)
    assert [i['key'] for i in client.get('/v1/objects', headers=reader.headers).json()['items']] == [journal_key()]


def test_assign_replaces_the_writer(harness, client):
    first = harness.account()
    second = harness.session(first)
    harness.make_writer(second)
    assert put(client, first, journal_key(), b'x').json() == NOT_WRITER
    assert put(client, second, journal_key(), b'x').status_code == 201
    assert harness.rows('SELECT count(*) FROM writer') == [(1,)]


def test_a_writer_row_cannot_name_another_accounts_session(harness):
    import sqlite3

    import pytest
    a, b = harness.account(), harness.account()
    conn = harness.connect()
    with pytest.raises(sqlite3.IntegrityError):
        conn.execute('UPDATE writer SET session_id = ? WHERE account_id = ?', (b.session_id, a.account_id))
    conn.close()
    from recap_server import db, writers
    with pytest.raises(ValueError):
        with db.transaction(harness.config.database_path) as conn:
            writers.assign(conn, a.account_id, b.session_id)
