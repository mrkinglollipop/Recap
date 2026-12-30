"""DIAG1: Claude asks through the connector; only the owner's own writer iPhone, with its switch on, uploads a copy."""
import hashlib
import sqlite3
import zlib

import pytest

from apple_fakes import bearer
from recap_server import phone_diagnostics as pd
from test_feed import call, connection  # noqa: F401
from test_oauth import authorized, exchange, oauth_client, oauth_harness, rpc  # noqa: F401


@pytest.fixture
def asked(connection, oauth_harness):
    """The feed fixture, with a wakeup that does not expect a feed row."""
    import threading
    token, account, _, _, _ = connection
    notified, calls = threading.Event(), []
    def notify(account_id):
        calls.append(account_id)
        notified.set()
    oauth_harness.app.state.context.push_notify = notify
    return token, account, notified, calls, None


def deflate(raw):
    compressor = zlib.compressobj(6, zlib.DEFLATED, -15)
    return compressor.compress(raw) + compressor.flush()


def database(tmp_path, rows=10):
    path = tmp_path / 'phone.sqlite'
    conn = sqlite3.connect(path)
    conn.execute('CREATE TABLE job(id INTEGER PRIMARY KEY, kind TEXT, state TEXT)')
    conn.executemany('INSERT INTO job(kind,state) VALUES(?,?)', [('extract', 'stuck')] * rows)
    conn.commit()
    conn.close()
    return path.read_bytes()


def consent(client, account, enabled):
    response = client.put('/v1/diagnostics/consent', headers=bearer(account['token']), json={'enabled': enabled})
    assert response.status_code == 204, response.text


def upload(client, account, raw, chunk=pd.CHUNK_BYTES):
    headers = bearer(account['token'])
    found = client.get('/v1/diagnostics/request', headers=headers).json()['request']
    assert found is not None
    started = client.post(f"/v1/diagnostics/requests/{found['id']}/start", headers=headers,
                          json={'bytes': len(raw), 'sha256': hashlib.sha256(raw).hexdigest()})
    assert started.status_code == 200, started.text
    last = None
    for index in range(started.json()['next_index'], -(-len(raw) // chunk)):
        last = client.put(f"/v1/diagnostics/requests/{found['id']}/chunks/{index}", headers=headers,
                          content=deflate(raw[index * chunk:(index + 1) * chunk]))
        assert last.status_code == 200, last.text
    return found['id'], last.json()


def test_off_or_never_set_queues_nothing(asked, oauth_client, oauth_harness):
    token, account, notified, calls, _ = asked
    assert call(oauth_client, token, 'request_diagnostics')['state'] == 'off'
    consent(oauth_client, account, False)
    off = call(oauth_client, token, 'request_diagnostics')
    assert off['state'] == 'off' and 'Nothing was requested' in off['message']
    assert oauth_harness.rows('SELECT id FROM diagnostic_request') == []
    assert calls == []
    assert oauth_client.get('/v1/diagnostics/request', headers=bearer(account['token'])).json() == {'request': None}


def test_request_upload_query_and_status(asked, oauth_client, oauth_harness, tmp_path, monkeypatch):
    token, account, notified, calls, _ = asked
    monkeypatch.setattr(pd, 'CHUNK_BYTES', 4096)
    consent(oauth_client, account, True)
    first = call(oauth_client, token, 'request_diagnostics')
    assert first['state'] == 'pending' and 'iOS decides' in first['message']
    assert notified.wait(2) and calls == [account['accountId']]
    # A second ask returns the one already waiting.
    assert call(oauth_client, token, 'request_diagnostics')['id'] == first['id']
    raw = database(tmp_path, rows=2000)
    assert len(raw) > 4096 * 2
    ident, finished = upload(oauth_client, account, raw, chunk=4096)
    assert finished['state'] == 'ready'
    status = call(oauth_client, token, 'diagnostics_status')
    assert status['switch'] == 'on' and status['ready']['id'] == ident and status['ready']['size_bytes'] == len(raw)
    result = call(oauth_client, token, 'query_diagnostics', sql="SELECT count(*), max(state) FROM job")
    assert result['rows'] == [[2000, 'stuck']]
    # Stored sealed: no plain SQLite on the server's disk, and no query file left behind.
    folder = pd.request_dir(oauth_harness.config, ident)
    assert all(b'SQLite format 3' not in p.read_bytes() for p in folder.iterdir())
    assert sorted(p.name for p in pd.root(oauth_harness.config).iterdir()) == [str(ident), pd.WORK]
    assert list((pd.root(oauth_harness.config) / pd.WORK).iterdir()) == []
    # The sweep never removes a query that is running, only leftovers.
    running = pd._private(pd.root(oauth_harness.config) / pd.WORK / 'running')
    pd.sweep(oauth_harness.config, oauth_harness.clock.now_ms())
    assert running.is_dir() and pd.request_dir(oauth_harness.config, ident).is_dir()


def test_queries_are_read_only(asked, oauth_client, oauth_harness, tmp_path):
    token, account, _, _, _ = asked
    consent(oauth_client, account, True)
    call(oauth_client, token, 'request_diagnostics')
    upload(oauth_client, account, database(tmp_path))
    for sql in ("DELETE FROM job", "ATTACH DATABASE '/tmp/x' AS x", "PRAGMA writable_schema=1",
                "SELECT load_extension('x')"):
        response = rpc(oauth_client, token, 'tools/call', {'name': 'query_diagnostics', 'arguments': {'sql': sql}})
        assert response.json()['result']['isError'], sql


def test_turning_off_withdraws_requests_and_copies(asked, oauth_client, oauth_harness, tmp_path):
    token, account, _, _, _ = asked
    consent(oauth_client, account, True)
    call(oauth_client, token, 'request_diagnostics')
    ident, _ = upload(oauth_client, account, database(tmp_path))
    consent(oauth_client, account, False)
    assert not pd.request_dir(oauth_harness.config, ident).exists()
    response = rpc(oauth_client, token, 'tools/call', {'name': 'query_diagnostics', 'arguments': {'sql': 'SELECT 1'}})
    assert response.json()['result']['isError']
    assert call(oauth_client, token, 'diagnostics_status')['latest']['state'] == 'declined'


def test_copies_expire_and_are_swept(asked, oauth_client, oauth_harness, tmp_path):
    token, account, _, _, _ = asked
    consent(oauth_client, account, True)
    call(oauth_client, token, 'request_diagnostics')
    ident, _ = upload(oauth_client, account, database(tmp_path))
    oauth_harness.clock.now += pd.RETENTION_MS + 1
    pd.sweep(oauth_harness.config, oauth_harness.clock.now_ms())
    assert not pd.request_dir(oauth_harness.config, ident).exists()
    assert oauth_harness.rows('SELECT state FROM diagnostic_request WHERE id=?', (ident,)) == [('expired',)]


def test_bad_parts_are_refused(asked, oauth_client, oauth_harness, tmp_path):
    token, account, _, _, _ = asked
    consent(oauth_client, account, True)
    call(oauth_client, token, 'request_diagnostics')
    headers = bearer(account['token'])
    ident = oauth_client.get('/v1/diagnostics/request', headers=headers).json()['request']['id']
    raw = database(tmp_path)
    too_big = oauth_client.post(f'/v1/diagnostics/requests/{ident}/start', headers=headers,
                                json={'bytes': pd.MAX_BYTES + 1, 'sha256': '0' * 64})
    assert too_big.status_code == 413
    oauth_client.post(f'/v1/diagnostics/requests/{ident}/start', headers=headers,
                      json={'bytes': len(raw), 'sha256': hashlib.sha256(raw).hexdigest()})
    path = f'/v1/diagnostics/requests/{ident}/chunks/0'
    assert oauth_client.put(path, headers=headers, content=b'not deflate').status_code == 422
    assert oauth_client.put(path, headers=headers, content=deflate(b'x' * len(raw))).status_code == 422  # not SQLite
    assert oauth_client.put(path, headers=headers, content=deflate(raw + b'more')).status_code == 422  # too long
    # A decompression bomb stops at the bound instead of filling memory.
    assert oauth_client.put(path, headers=headers, content=deflate(b'\0' * (64 * 1024 * 1024))).status_code in (413, 422)
    assert oauth_client.put(f'/v1/diagnostics/requests/{ident}/chunks/1', headers=headers,
                            content=deflate(raw)).status_code == 422  # past the last part
    wrong = oauth_client.post(f'/v1/diagnostics/requests/{ident}/start', headers=headers,
                              json={'bytes': len(raw), 'sha256': '0' * 64})
    assert wrong.status_code == 200
    assert oauth_client.put(path, headers=headers, content=deflate(raw)).status_code == 422  # hash mismatch
    assert call(oauth_client, token, 'diagnostics_status')['ready'] is None


def test_account_scoped_and_writer_only(asked, oauth_client, oauth_harness, tmp_path, monkeypatch):
    token, account, _, _, _ = asked
    consent(oauth_client, account, True)
    call(oauth_client, token, 'request_diagnostics')
    ident, _ = upload(oauth_client, account, database(tmp_path))
    original = oauth_harness.apple.token
    with monkeypatch.context() as patch:
        patch.setattr(oauth_harness.apple, 'token', lambda raw, **claims: original(raw, sub='account-b', **claims))
        account_b, registration, code = authorized(oauth_client, oauth_harness)
    token_b = exchange(oauth_client, registration, code).json()['access_token']
    # Account B sees nothing of A's and cannot request for A.
    status_b = call(oauth_client, token_b, 'diagnostics_status')
    assert status_b == {'switch': None, 'latest': None, 'ready': None}
    response = rpc(oauth_client, token_b, 'tools/call', {'name': 'query_diagnostics', 'arguments': {'sql': 'SELECT 1'}})
    assert response.json()['result']['isError']
    headers_b = bearer(account_b['token'])
    assert oauth_client.get('/v1/diagnostics/request', headers=headers_b).json() == {'request': None}
    assert oauth_client.post(f'/v1/diagnostics/requests/{ident}/decline', headers=headers_b,
                             json={'reason': 'x'}).status_code == 404
    from conftest import Person
    reader = oauth_harness.session(Person(account['accountId'], '', account['token'], None))
    for method, path, body in [('GET', '/v1/diagnostics/request', None),
                               ('PUT', '/v1/diagnostics/consent', {'enabled': True})]:
        assert oauth_client.request(method, path, headers=reader.headers, json=body).status_code == 409
        assert oauth_client.request(method, path, headers=bearer(token), json=body).status_code == 401


def test_a_stalled_request_is_replaced_by_a_new_ask(asked, oauth_client, oauth_harness):
    token, account, _, _, _ = asked
    consent(oauth_client, account, True)
    first = call(oauth_client, token, 'request_diagnostics')
    oauth_harness.clock.now += pd.STALL_MS - 1000
    assert call(oauth_client, token, 'request_diagnostics')['id'] == first['id']  # Still fresh: same request.
    oauth_harness.clock.now += 2000
    second = call(oauth_client, token, 'request_diagnostics')
    assert second['id'] != first['id'] and second['state'] == 'pending'
    assert oauth_harness.rows('SELECT state FROM diagnostic_request WHERE id=?', (first['id'],)) == [('expired',)]
