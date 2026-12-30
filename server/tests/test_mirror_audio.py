"""Real writer routes, SQLite, encrypted media and authenticated MCP range reads. No provider traffic."""
import io
import uuid
import wave
from concurrent.futures import ThreadPoolExecutor
from urllib.parse import parse_qs, urlsplit

import pytest
from fastapi.testclient import TestClient

from apple_fakes import bearer
from conftest import Harness, journal_key, put, run
from recap_server import db, mirror, mirror_audio
from recap_server.app import create_app
from test_mcp_mirror import connected  # noqa: F401
from test_mirror import conversation, upload
from test_oauth import oauth_client, oauth_harness, rpc, authorized, exchange  # noqa: F401

BASE = '/v1/mirror/conversations/c1/audio'


def manifest(**changes):
    return {'upload_id': str(uuid.uuid4()), 'content_type': 'audio/wav', 'duration_ms': 3000,
            'chunk_count': 3, **changes}


def begin(client, headers, meta=None, path=BASE):
    meta = meta or manifest()
    response = client.post(path, headers=headers, json=meta)
    assert response.status_code == 200, response.text
    return meta, response.json()


def wav(second):
    buffer = io.BytesIO()
    with wave.open(buffer, 'wb') as out:
        out.setnchannels(1)
        out.setsampwidth(2)
        out.setframerate(8000)
        out.writeframes(bytes([second, 0]) * 8000)
    return buffer.getvalue()


def chunk(client, headers, meta, index, *, data=None, start=None, end=None, path=BASE):
    return client.put(path + '/chunks/' + str(index), headers={**headers, 'x-upload-id': meta['upload_id'],
        'x-start-ms': str(index * 1000 if start is None else start),
        'x-end-ms': str((index + 1) * 1000 if end is None else end)}, content=wav(index) if data is None else data)


def complete(client, headers, meta=None, path=BASE):
    meta, _ = begin(client, headers, meta, path)
    for index in range(meta['chunk_count']):
        response = chunk(client, headers, meta, index, path=path)
        assert response.status_code == 200, response.text
    assert response.json()['complete']
    return meta


def audio_call(client, token, **args):
    response = rpc(client, token, 'tools/call', {'name': 'get_audio', 'arguments': {'id': 'c1', **args}})
    assert response.status_code == 200, response.text
    result = response.json()['result']
    assert not result.get('isError'), result
    return result['structuredContent']['audio']


def test_upload_resume_after_restart_and_lost_response(harness, client):
    account = harness.account()
    upload(client, account)
    meta, status = begin(client, account.headers)
    assert status == {**meta, 'uploaded_chunks': 0, 'next_index': 0, 'next_start_ms': 0,
                      'complete': False, 'max_chunk_bytes': mirror_audio.CHUNK_BYTES}
    assert chunk(client, account.headers, meta, 0).json()['next_index'] == 1
    # Repeat POST and PUT after a lost response preserve progress rather than replacing it.
    assert begin(client, account.headers, meta)[1]['next_index'] == 1
    assert chunk(client, account.headers, meta, 0).json()['next_index'] == 1
    assert len(harness.rows('SELECT * FROM mirror_audio_chunks')) == 1
    restarted = create_app(harness.config, clock=harness.clock, free_bytes=harness.disk,
                           free_inodes=harness.disk.free_inodes, apple_fetch=harness.apple.fetch)
    with TestClient(restarted) as again:
        status = again.get(BASE, headers=account.headers).json()['audio']
        assert status['next_index'] == 1 and status['next_start_ms'] == 1000
        assert chunk(again, account.headers, meta, 1).status_code == 200
        assert chunk(again, account.headers, meta, 2).json()['complete']
    assert harness.object_files() == []
    assert harness.rows('SELECT count(*) FROM object') == [(0,)]


def test_chunk_interruption_keeps_last_committed_position(harness, client):
    account = harness.account()
    upload(client, account)
    meta, _ = begin(client, account.headers)
    assert chunk(client, account.headers, meta, 0).status_code == 200

    async def disconnect():
        messages = iter([{'type': 'http.request', 'body': b'partial-media', 'more_body': True},
                         {'type': 'http.disconnect'}])
        sent = []
        async def receive():
            return next(messages)
        async def send(message):
            sent.append(message)
        path = BASE + '/chunks/1'
        await harness.app({'type': 'http', 'asgi': {'version': '3.0'}, 'http_version': '1.1',
            'method': 'PUT', 'scheme': 'http', 'path': path, 'raw_path': path.encode(), 'query_string': b'',
            'headers': [(k.lower().encode(), v.encode()) for k, v in {**account.headers,
                'x-upload-id': meta['upload_id'], 'x-start-ms': '1000', 'x-end-ms': '2000'}.items()],
            'server': ('localhost', 80), 'client': ('127.0.0.1', 1)}, receive, send)
        assert not sent
    run(disconnect())
    assert client.get(BASE, headers=account.headers).json()['audio']['next_index'] == 1
    assert chunk(client, account.headers, meta, 1).status_code == 200


def test_encrypted_with_text_key_in_database_not_objects(harness, client):
    account = harness.account()
    upload(client, account)
    meta = complete(client, account.headers)
    cipher = mirror.ensure_key(harness.config)
    rows = harness.rows('SELECT bounds, data FROM mirror_audio_chunks ORDER BY idx')
    for index, (bounds, data) in enumerate(rows):
        assert b'start_ms' not in bounds and b'RIFF' not in data
        assert cipher.decrypt(data) == wav(index)
        assert b'start_ms' in cipher.decrypt(bounds)
    encrypted = harness.rows('SELECT metadata FROM mirror_audio')[0][0]
    assert b'audio/wav' not in encrypted and meta['upload_id'].encode() in cipher.decrypt(encrypted)
    assert harness.object_files() == []


@pytest.mark.parametrize('delete', ['one', 'all', 'account'])
def test_deletion_cascades_only_account_audio(harness, client, delete):
    a, b = harness.account(), harness.account()
    for account in (a, b):
        upload(client, account)
        complete(client, account.headers)
    if delete == 'account':
        with db.transaction(harness.config.database_path) as conn:
            conn.execute('DELETE FROM account WHERE id = ?', (a.account_id,))
    else:
        path = '/v1/mirror/conversations/c1' if delete == 'one' else '/v1/mirror'
        assert client.delete(path, headers=a.headers).status_code == 204
        assert client.delete(path, headers=a.headers).status_code == 204
    for table, count in (('mirror_audio', 1), ('mirror_audio_chunks', 3)):
        assert harness.rows(f'SELECT count(*) FROM {table} WHERE account_id = ?', (a.account_id,)) == [(0,)]
        assert harness.rows(f'SELECT count(*) FROM {table} WHERE account_id = ?', (b.account_id,)) == [(count,)]


def test_text_refresh_preserves_audio_and_replacement_clears_old_chunks(harness, client):
    account = harness.account()
    upload(client, account)
    old = complete(client, account.headers)
    upload(client, account, body=conversation(title='New title'))
    assert client.get(BASE, headers=account.headers).json()['audio']['upload_id'] == old['upload_id']
    assert client.get(BASE, headers=account.headers).json()['audio']['complete']
    new, status = begin(client, account.headers)
    assert new['upload_id'] != old['upload_id'] and status['next_index'] == 0
    assert harness.rows('SELECT count(*) FROM mirror_audio_chunks') == [(0,)]
    assert chunk(client, account.headers, old, 0).status_code == 409


def test_writer_handoff_and_another_account_refused(harness, client):
    owner = harness.account()
    upload(client, owner)
    meta, _ = begin(client, owner.headers)
    reader = harness.session(owner)
    stranger = harness.account()
    for method, path, kwargs in [('POST', BASE, {'json': meta}), ('GET', BASE, {}),
                                 ('PUT', BASE + '/chunks/0', {'content': b'media'})]:
        response = client.request(method, path, headers=reader.headers, **kwargs)
        assert response.status_code == 409 and response.json() == {'error': 'not-writer'}
    assert client.post(BASE, headers=stranger.headers, json=meta).status_code == 404
    assert chunk(client, stranger.headers, meta, 0).status_code == 404
    assert client.get(BASE, headers=stranger.headers).json() == {'audio': None}
    harness.make_writer(reader)
    assert chunk(client, owner.headers, meta, 0).json() == {'error': 'not-writer'}
    assert chunk(client, reader.headers, meta, 0).status_code == 200
    # Same conversation ID is fully independent for the other account.
    upload(client, stranger)
    complete(client, stranger.headers)
    assert client.get(BASE, headers=reader.headers).json()['audio']['uploaded_chunks'] == 1


def test_quota_counts_partial_audio_and_blocks_sealed_object_too(tmp_path):
    # A manifest and one small encrypted segment cost one block + overhead each.
    harness = Harness(tmp_path, account_quota=2 * 5120)
    account = harness.account()
    with harness.client() as client:
        upload(client, account)
        meta, _ = begin(client, account.headers)
        assert chunk(client, account.headers, meta, 0, data=b'first').status_code == 200
        assert chunk(client, account.headers, meta, 1, data=b'next').json() == {'error': 'quota'}
        assert put(client, account, journal_key(), b'sealed').json() == {'error': 'quota'}
        assert client.get(BASE, headers=account.headers).json()['audio']['next_index'] == 1
        assert client.delete('/v1/mirror', headers=account.headers).status_code == 204
        assert put(client, account, journal_key(), b'sealed').status_code == 201


def test_existing_sealed_objects_count_against_audio_quota(tmp_path):
    harness = Harness(tmp_path, account_quota=5120)
    account = harness.account()
    with harness.client() as client:
        upload(client, account)
        assert put(client, account, journal_key(), b'sealed').status_code == 201
        response = client.post(BASE, headers=account.headers, json=manifest())
        assert response.status_code == 507 and response.json() == {'error': 'quota'}
    assert harness.rows('SELECT count(*) FROM mirror_audio') == [(0,)]


def test_quota_charges_ciphertext_and_replacement_credits_old_upload(tmp_path):
    harness = Harness(tmp_path, account_quota=5120 * 2)
    account = harness.account()
    with harness.client() as client:
        upload(client, account)
        meta, _ = begin(client, account.headers)
        # Plaintext fits a block; Fernet expansion crosses it.
        assert chunk(client, account.headers, meta, 0, data=b'a' * 3500).json() == {'error': 'quota'}
        assert chunk(client, account.headers, meta, 0, data=b'a').status_code == 200
        new, state = begin(client, account.headers)
        assert state['next_index'] == 0
        assert chunk(client, account.headers, new, 0, data=b'b').status_code == 200


def test_concurrent_retries_are_single_chunk(harness, client):
    account = harness.account()
    upload(client, account)
    meta, _ = begin(client, account.headers)
    with ThreadPoolExecutor(2) as workers:
        responses = list(workers.map(lambda _: chunk(client, account.headers, meta, 0), range(2)))
    assert [r.status_code for r in responses] == [200, 200]
    assert harness.rows('SELECT count(*) FROM mirror_audio_chunks') == [(1,)]


@pytest.mark.parametrize('changes', [
    {'upload_id': 'nope'}, {'duration_ms': 0}, {'duration_ms': True}, {'duration_ms': '3000'},
    {'chunk_count': 0}, {'chunk_count': 10001}, {'content_type': 'text/html'}, {'content_type': []},
])
def test_invalid_manifests(harness, client, changes):
    account = harness.account()
    upload(client, account)
    assert client.post(BASE, headers=account.headers, json=manifest(**changes)).status_code == 422
    assert harness.rows('SELECT count(*) FROM mirror_audio') == [(0,)]


def test_order_bounds_conflicts_and_body_limit(harness, client):
    account = harness.account()
    upload(client, account)
    meta, _ = begin(client, account.headers)
    assert chunk(client, account.headers, meta, 1).status_code == 409
    assert chunk(client, account.headers, meta, 0, start=1).status_code == 422
    assert chunk(client, account.headers, meta, 0, end=0).status_code == 422
    assert chunk(client, account.headers, meta, 0, end=3000).status_code == 422
    assert chunk(client, account.headers, meta, 0, data=b'').status_code == 422
    assert chunk(client, account.headers, meta, 0, data=b'a' * (mirror_audio.CHUNK_BYTES + 1)).status_code == 413
    assert chunk(client, account.headers, meta, 0).status_code == 200
    assert chunk(client, account.headers, meta, 0, data=b'different').status_code == 409
    assert client.post(BASE, headers=account.headers, json={**meta, 'duration_ms': 4000}).status_code == 409
    assert chunk(client, account.headers, meta, 1).status_code == 200
    assert chunk(client, account.headers, meta, 2, end=2999).status_code == 422
    assert chunk(client, account.headers, meta, 2).json()['complete']
    assert chunk(client, account.headers, meta, 3).status_code == 409


def test_chunk_body_allowance_is_larger_than_text_mirror(harness, client):
    account = harness.account()
    upload(client, account)
    meta, _ = begin(client, account.headers, manifest(chunk_count=1, duration_ms=1000))
    assert chunk(client, account.headers, meta, 0, data=b'a' * mirror_audio.CHUNK_BYTES).status_code == 200
    assert client.put('/v1/mirror/conversations/c1', headers=account.headers,
                      content=b'a' * (harness.config.mirror_body + 1)).status_code == 413


def test_disk_floor_refuses_without_advancing_progress(harness, client):
    account = harness.account()
    upload(client, account)
    meta, _ = begin(client, account.headers)
    harness.disk.free = harness.config.disk_floor
    assert chunk(client, account.headers, meta, 0).json() == {'error': 'disk-low'}
    assert client.get(BASE, headers=account.headers).json()['audio']['next_index'] == 0
    assert harness.app.state.context.capacity.held() == 0


def test_mcp_whole_audio_and_half_open_time_range(connected, oauth_client):
    token, account = connected
    headers = bearer(account['token'])
    complete(oauth_client, headers)
    whole = audio_call(oauth_client, token)
    assert whole['duration_ms'] == 3000 and len(whole['segments']) == 3
    bounded = audio_call(oauth_client, token, start_ms=1250, end_ms=2000)
    assert (bounded['start_ms'], bounded['end_ms']) == (1250, 2000)
    assert [(s['index'], s['play_from_ms'], s['play_to_ms']) for s in bounded['segments']] == [(1, 250, 1000)]
    crossing = audio_call(oauth_client, token, start_ms=500, end_ms=1500)
    assert [(s['index'], s['play_from_ms'], s['play_to_ms']) for s in crossing['segments']] == [(0, 500, 1000), (1, 0, 500)]
    for index, segment in enumerate(whole['segments']):
        response = oauth_client.get(segment['url'])  # Ticket alone, no bearer.
        assert response.status_code == 200 and response.content == wav(index)
        assert response.headers['content-type'] == 'audio/wav'
        assert response.headers['cache-control'] == 'no-store'
        with wave.open(io.BytesIO(response.content)) as media:
            assert media.getnframes() == 8000 and media.getframerate() == 8000


def test_mcp_missing_incomplete_and_range_validation(connected, oauth_client):
    token, account = connected
    assert audio_call(oauth_client, token) is None
    meta, _ = begin(oauth_client, bearer(account['token']))
    result = rpc(oauth_client, token, 'tools/call', {'name': 'get_audio', 'arguments': {'id': 'c1'}}).json()['result']
    assert result['isError'] and 'audio-incomplete' in result['content'][0]['text']
    complete(oauth_client, bearer(account['token']), meta)
    for args in ({'start_ms': -1}, {'start_ms': 1000, 'end_ms': 1000}, {'end_ms': 3001}, {'start_ms': 3000}):
        result = rpc(oauth_client, token, 'tools/call', {'name': 'get_audio', 'arguments': {'id': 'c1', **args}}).json()['result']
        assert result['isError'] and 'invalid' in result['content'][0]['text']
    tools = rpc(oauth_client, token, 'tools/list', {}).json()['result']['tools']
    tool = next(t for t in tools if t['name'] == 'get_audio')
    assert tool['annotations']['readOnlyHint'] and 'account' not in tool['inputSchema']['properties']


def test_mcp_account_isolation_and_native_routes_refuse_oauth(connected, oauth_client, oauth_harness):
    token, account = connected
    stranger = oauth_harness.account()
    upload(oauth_client, stranger, 'other')
    complete(oauth_client, stranger.headers, path='/v1/mirror/conversations/other/audio')
    assert audio_call(oauth_client, token, id='other') is None
    assert oauth_client.get(BASE, headers=bearer(token)).status_code == 401
    complete(oauth_client, bearer(account['token']))
    assert oauth_client.get(BASE, headers=stranger.headers).json() == {'audio': None}
    assert rpc(oauth_client, 'invalid', 'tools/call', {'name': 'get_audio', 'arguments': {'id': 'c1'}}).status_code == 401


@pytest.mark.parametrize('cause', ['expiry', 'conversation', 'mirror', 'account', 'replacement', 'revocation'])
def test_download_url_invalid_after_lifecycle_change(connected, oauth_client, oauth_harness, cause):
    token, account = connected
    headers = bearer(account['token'])
    complete(oauth_client, headers)
    segment = audio_call(oauth_client, token)['segments'][0]
    url = segment['url']
    assert oauth_client.get(url).status_code == 200
    expected = 404
    if cause == 'expiry':
        oauth_harness.clock.advance(mirror_audio.DOWNLOAD_MS)
        expected = 401
    elif cause in ('conversation', 'mirror'):
        path = '/v1/mirror/conversations/c1' if cause == 'conversation' else '/v1/mirror'
        assert oauth_client.delete(path, headers=headers).status_code == 204
    elif cause == 'account':
        account_id = oauth_client.get('/v1/me', headers=headers).json()['accountId']
        with db.transaction(oauth_harness.config.database_path) as conn:
            conn.execute('DELETE FROM account WHERE id = ?', (account_id,))
        expected = 401
    elif cause == 'replacement':
        complete(oauth_client, headers)
    elif cause == 'revocation':
        connection = oauth_client.get('/v1/me/connections', headers=headers).json()['connections'][0]['id']
        assert oauth_client.delete('/v1/me/connections/' + connection, headers=headers).status_code == 204
        expected = 401
    assert oauth_client.get(url).status_code == expected


def test_download_ticket_cannot_be_changed_or_replaced_by_session(connected, oauth_client):
    token, account = connected
    complete(oauth_client, bearer(account['token']))
    url = audio_call(oauth_client, token)['segments'][0]['url']
    ticket = parse_qs(urlsplit(url).query)['ticket'][0]
    changed = ticket[:80] + ('A' if ticket[80] != 'A' else 'B') + ticket[81:]
    assert oauth_client.get(mirror_audio.DOWNLOAD, params={'ticket': changed}).status_code == 401
    assert oauth_client.get(mirror_audio.DOWNLOAD, headers=bearer(account['token'])).status_code == 401
