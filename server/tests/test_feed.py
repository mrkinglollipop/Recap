"""MCP additions through the authenticated wire, writer delivery, and fake network wakeups."""
import base64
import json
import threading
from concurrent.futures import ThreadPoolExecutor
from dataclasses import replace

import httpx
import pytest
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.hazmat.primitives.asymmetric.utils import encode_dss_signature

from apple_fakes import bearer
from recap_server import db, feed, push
from recap_server.config import Config
from test_oauth import authorized, exchange, oauth_client, oauth_harness, rpc  # noqa: F401

AUDIO_URL = 'https://files.example/recording.m4a'
PINNED_URL = 'https://93.184.216.34/recording.m4a'


def PUBLIC(host, port):
    return ['93.184.216.34']
METADATA = {'content_type': 'audio/mp4', 'size_bytes': 1024, 'max_bytes': feed.AUDIO_BYTES}
CASES = [
    ('save_to_recap', {'title': 'Planning', 'markdown': '# Decisions\nPlant trees', 'date': '2026-01-10',
                       'people': ['Mark'], 'topics': ['Garden']},
     {'title': 'Planning', 'markdown': '# Decisions\nPlant trees', 'date': '2026-01-10T00:00:00.000Z',
      'people': ['Mark'], 'topics': ['Garden']}),
    ('import_transcript', {'text': 'Mark: Plant trees.', 'title': 'Garden', 'date': '2026-01-10T09:00:00-05:00',
                           'speakers': ['Mark']},
     {'text': 'Mark: Plant trees.', 'title': 'Garden', 'date': '2026-01-10T14:00:00.000Z', 'speakers': ['Mark']}),
    ('import_audio', {'url': AUDIO_URL}, {'url': AUDIO_URL, 'title': None, 'date': None, **METADATA}),
]


@pytest.fixture
def connection(oauth_client, oauth_harness):
    account, registration, code = authorized(oauth_client, oauth_harness)
    token = exchange(oauth_client, registration, code).json()['access_token']
    response = rpc(oauth_client, token, 'initialize', {
        'protocolVersion': '2025-06-18', 'capabilities': {}, 'clientInfo': {'name': 'feed-test', 'version': '1'}})
    assert response.status_code == 200, response.text
    ctx = oauth_harness.app.state.context
    notified, calls, probes = threading.Event(), [], []
    def notify(account_id):
        assert oauth_harness.rows('SELECT id FROM change_feed WHERE account_id = ?', (account_id,))
        calls.append(account_id)
        notified.set()
    def probe(url):
        probes.append(url)
        return METADATA
    ctx.push_notify, ctx.audio_probe = notify, probe
    return token, account, notified, calls, probes


def call(client, access, name, **args):
    response = rpc(client, access, 'tools/call', {'name': name, 'arguments': args})
    assert response.status_code == 200, response.text
    result = response.json()['result']
    assert not result.get('isError'), result
    return result['structuredContent']


@pytest.mark.parametrize('kind,args,payload', CASES)
def test_tools_enqueue_exact_phone_json_and_retry_once(connection, oauth_client, oauth_harness, kind, args, payload):
    token, account, notified, calls, probes = connection
    first = call(oauth_client, token, kind, operation_id='addition-1', **args)
    assert first == {'id': first['id'], 'operation_id': 'addition-1', 'state': 'pending', 'status': feed.STATUS}
    assert notified.wait(2)
    oauth_harness.app.state.context.audio_probe = lambda _: pytest.fail('retry probed an expired URL')
    assert call(oauth_client, token, kind, operation_id='addition-1', **args) == first
    assert calls == [account['accountId']]
    assert probes == ([AUDIO_URL] if kind == 'import_audio' else [])
    result = oauth_client.get('/v1/feed?after=0', headers=bearer(account['token']))
    expected = {'id': first['id'], 'kind': kind, 'payload': payload, 'created_at': oauth_harness.clock.now_ms(),
                'state': 'pending', 'reason': None, 'operation_id': 'addition-1'}
    assert result.status_code == 200, result.text
    assert result.json() == {'items': [expected], 'next_after': first['id'], 'has_more': False}
    assert call(oauth_client, token, 'feed_status', id=first['id']) == {
        'item': {k: v for k, v in expected.items() if k != 'payload'}}


@pytest.mark.parametrize('outcome', [{'state': 'applied'}, {'state': 'rejected', 'reason': 'Could not download audio'}])
def test_phone_ack_is_terminal_and_reported_to_claude(connection, oauth_client, outcome):
    token, account, _, _, _ = connection
    added = call(oauth_client, token, 'save_to_recap', operation_id='ack', title='Note', markdown='Words')
    path, headers = f"/v1/feed/{added['id']}/ack", bearer(account['token'])
    for _ in range(2):
        response = oauth_client.post(path, headers=headers, json=outcome)
        assert response.status_code == 200, response.text
        assert response.json() == {'id': added['id'], **outcome, 'reason': outcome.get('reason')}
    assert oauth_client.get('/v1/feed', headers=headers).json()['items'] == []
    status = call(oauth_client, token, 'feed_status', id=added['id'])['item']
    assert status['state'] == outcome['state'] and status['reason'] == outcome.get('reason')
    retry = call(oauth_client, token, 'save_to_recap', operation_id='ack', title='Note', markdown='Words')
    assert retry['id'] == added['id'] and retry['state'] == outcome['state']
    assert oauth_client.post(path, headers=headers,
                             json={'state': 'rejected', 'reason': 'Different reason'}).status_code == 409


def test_feed_is_writer_only_and_account_scoped(connection, oauth_client, oauth_harness, monkeypatch):
    token, account, _, _, _ = connection
    added = call(oauth_client, token, 'save_to_recap', operation_id='same-op', title='A', markdown='Alpha')
    original_token = oauth_harness.apple.token
    with monkeypatch.context() as patch:
        patch.setattr(oauth_harness.apple, 'token', lambda raw, **claims: original_token(raw, sub='account-b', **claims))
        account_b, registration, code = authorized(oauth_client, oauth_harness)
    token_b = exchange(oauth_client, registration, code).json()['access_token']
    added_b = call(oauth_client, token_b, 'save_to_recap', operation_id='same-op', title='B', markdown='Bravo')
    assert added_b['id'] != added['id']
    assert call(oauth_client, token_b, 'feed_status', id=added['id']) == {'item': None}
    headers_b = bearer(account_b['token'])
    assert [x['id'] for x in oauth_client.get('/v1/feed', headers=headers_b).json()['items']] == [added_b['id']]
    assert oauth_client.post(f"/v1/feed/{added['id']}/ack", headers=headers_b,
                             json={'state': 'applied'}).status_code == 404
    from conftest import Person
    reader = oauth_harness.session(Person(account['accountId'], '', account['token'], None))
    for method, path, body in [('GET', '/v1/feed', None),
                               ('POST', f"/v1/feed/{added['id']}/ack", {'state': 'applied'}),
                               ('PUT', '/v1/me/push-token', {'token': 'ab' * 32})]:
        response = oauth_client.request(method, path, headers=reader.headers, json=body)
        assert response.status_code == 409 and response.json() == {'error': 'not-writer'}
        assert oauth_client.request(method, path, headers=bearer(token), json=body).status_code == 401
    oauth_harness.make_writer(reader)
    assert oauth_client.get('/v1/feed', headers=bearer(account['token'])).status_code == 409
    assert oauth_client.get('/v1/feed', headers=reader.headers).json()['items'][0]['id'] == added['id']


def test_operation_conflicts_do_not_add_or_notify(connection, oauth_client, oauth_harness):
    token, _, notified, calls, _ = connection
    first = call(oauth_client, token, 'save_to_recap', operation_id='conflict', title='A', markdown='Alpha')
    assert notified.wait(2)
    for name, args in [('save_to_recap', {'title': 'B', 'markdown': 'Bravo'}),
                       ('import_transcript', {'title': 'A', 'text': 'Alpha', 'date': '2026-01-10'})]:
        result = rpc(oauth_client, token, 'tools/call', {'name': name, 'arguments': {'operation_id': 'conflict', **args}})
        assert result.json()['result']['isError'] and 'different content' in result.text
    assert oauth_harness.rows('SELECT id FROM change_feed') == [(first['id'],)] and len(calls) == 1


def test_concurrent_retry_creates_one_row_and_wakeup(connection, oauth_client, oauth_harness):
    token, _, notified, calls, _ = connection
    def send(_):
        return call(oauth_client, token, 'save_to_recap', operation_id='concurrent', title='A', markdown='Alpha')['id']
    with ThreadPoolExecutor(max_workers=4) as pool:
        ids = list(pool.map(send, range(4)))
    assert len(set(ids)) == 1 and notified.wait(2)
    assert len(calls) == 1 and len(oauth_harness.rows('SELECT id FROM change_feed')) == 1


def test_paging_and_pending_rows_survive_reopening(harness):
    account = harness.account()
    with db.transaction(harness.config.database_path) as conn:
        for i in range(feed.PAGE_SIZE + 2):
            feed.enqueue(conn, account.account_id, str(i), 'save_to_recap', {'title': str(i)}, now_ms=harness.clock.now_ms())
    with harness.client() as client:
        first = client.get('/v1/feed', headers=account.headers).json()
        assert len(first['items']) == feed.PAGE_SIZE and first['has_more']
        second = client.get('/v1/feed', headers=account.headers, params={'after': first['next_after']}).json()
        assert len(second['items']) == 2 and not second['has_more']
        assert client.get('/v1/feed', headers=account.headers).json() == first
    with harness.client() as reopened:
        assert reopened.get('/v1/feed', headers=account.headers).json() == first


def test_feed_quota_counts_persisted_utf8_bytes(harness):
    account = harness.account()
    payload = {'title': '\U0001f642' * 100}
    encoded_bytes = len(json.dumps(payload, ensure_ascii=False).encode())
    config = replace(harness.config, feed_quota_bytes=encoded_bytes * 2 - 1)
    with db.transaction(harness.config.database_path) as conn:
        feed.enqueue(conn, account.account_id, 'first', 'save_to_recap', payload, now_ms=1, config=config)
        with pytest.raises(feed.Failure) as refused:
            feed.enqueue(conn, account.account_id, 'second', 'save_to_recap', payload, now_ms=2, config=config)
        assert refused.value.status == 507


@pytest.mark.parametrize('kind,args', [
    ('save_to_recap', {'title': ' ', 'markdown': 'Words'}),
    ('save_to_recap', {'title': 'A', 'markdown': ''}),
    ('save_to_recap', {'title': 'A', 'markdown': 'Words', 'date': 'yesterday'}),
    ('save_to_recap', {'title': 'A', 'markdown': 'Words', 'people': ['']}),
    ('save_to_recap', {'title': 'A', 'markdown': 'Words', 'operation_id': ''}),
    ('import_transcript', {'title': 'A', 'text': 'Words', 'date': 'invalid'}),
    ('import_transcript', {'title': 'A', 'text': 'Words'}),
    ('import_audio', {'url': 'http://files.example/a.mp3'}),
])
def test_invalid_additions_do_not_enqueue(connection, oauth_client, oauth_harness, kind, args):
    token, _, _, calls, probes = connection
    response = rpc(oauth_client, token, 'tools/call', {'name': kind, 'arguments': {'operation_id': 'bad', **args}})
    assert response.json()['result']['isError'], response.text
    assert oauth_harness.rows('SELECT id FROM change_feed') == [] and calls == [] and probes == []


def test_transcript_sized_mcp_body_and_limit(connection, oauth_client):
    token, _, _, _, _ = connection
    call(oauth_client, token, 'import_transcript', operation_id='large', title='Long meeting',
         date='2026-01-10', text='Words. ' * 10000)
    response = rpc(oauth_client, token, 'tools/call', {'name': 'save_to_recap', 'arguments': {
        'operation_id': 'too-large', 'title': 'A', 'markdown': 'x' * feed.TEXT_BYTES}})
    assert response.json()['result']['isError']


@pytest.mark.parametrize('body', [{'state': 'pending'}, {'state': 'rejected'}, {'state': 'rejected', 'reason': ''},
                                   {'state': 'applied', 'reason': 'No'}, {'state': 'applied', 'extra': True}])
def test_invalid_ack_does_not_consume(connection, oauth_client, body):
    token, account, _, _, _ = connection
    added = call(oauth_client, token, 'save_to_recap', operation_id='bad-ack', title='A', markdown='Words')
    assert oauth_client.post(f"/v1/feed/{added['id']}/ack", headers=bearer(account['token']), json=body).status_code == 422
    assert call(oauth_client, token, 'feed_status', id=added['id'])['item']['state'] == 'pending'


@pytest.mark.parametrize('after', ['-1', 'x', '9223372036854775808', '0&after=1'])
def test_invalid_cursor(harness, client, after):
    account = harness.account()
    assert client.get('/v1/feed?after=' + after, headers=account.headers).status_code == 422


@pytest.mark.parametrize('status,headers', [
    (200, {'content-type': 'text/html', 'content-length': '1024'}),
    (200, {'content-type': 'audio/mp4'}),
    (200, {'content-type': 'audio/mp4', 'content-length': str(feed.AUDIO_BYTES + 1)}),
    (200, {'content-type': 'audio/mp4', 'content-length': '0'}),
    (302, {'location': AUDIO_URL}), (404, {}),
])
def test_audio_metadata_refusals(status, headers):
    def head(request):
        assert request.method == 'HEAD' and str(request.url) == PINNED_URL
        return httpx.Response(status, headers=headers)
    with pytest.raises(ValueError, match='Content-Type'):
        feed.inspect_audio(AUDIO_URL, transport=httpx.MockTransport(head), resolver=PUBLIC)


def test_audio_metadata_accepts_cap_without_downloading():
    def head(request):
        assert request.method == 'HEAD'
        return httpx.Response(200, headers={'content-type': 'audio/mp4; charset=binary',
                                           'content-length': str(feed.AUDIO_BYTES)})
    assert feed.inspect_audio(AUDIO_URL, transport=httpx.MockTransport(head), resolver=PUBLIC) == {
        'content_type': 'audio/mp4', 'size_bytes': feed.AUDIO_BYTES, 'max_bytes': feed.AUDIO_BYTES}


def _never(request):
    pytest.fail('request must not be sent: ' + str(request.url))


@pytest.mark.parametrize('host', [
    '127.0.0.1', '10.1.2.3', '172.16.0.1', '192.168.1.1', '169.254.169.254', '0.0.0.0', '100.64.0.1',
    '[::1]', '[::]', '[fe80::1]', '[fc00::1]', '[::ffff:127.0.0.1]', '[::ffff:10.0.0.1]',
    '[::ffff:169.254.169.254]', '[64:ff9b::7f00:1]', '[2002:7f00:1::]'])
def test_audio_rejects_non_public_literals(host):
    with pytest.raises(ValueError, match='public'):
        feed.inspect_audio(f'https://{host}:8443/a.m4a', transport=httpx.MockTransport(_never),
                           resolver=lambda *_: pytest.fail('literal must not be resolved'))


@pytest.mark.parametrize('answers', [['10.0.0.5'], ['127.0.0.1'], ['::1'], ['::ffff:192.168.0.1'],
                                     ['93.184.216.34', '10.0.0.5'], []])
def test_audio_rejects_hostname_resolving_to_non_public(answers):
    with pytest.raises(ValueError, match='public'):
        feed.inspect_audio(AUDIO_URL, transport=httpx.MockTransport(_never), resolver=lambda *_: answers)


def test_audio_resolution_failure_is_refused():
    def fail(*_):
        raise OSError('no such host')
    with pytest.raises(ValueError, match='public'):
        feed.inspect_audio(AUDIO_URL, transport=httpx.MockTransport(_never), resolver=fail)


def test_audio_redirect_to_private_address_is_not_followed():
    seen = []
    def head(request):
        seen.append(str(request.url))
        return httpx.Response(302, headers={'location': 'https://10.0.0.5/secret.m4a'})
    with pytest.raises(ValueError, match='redirects are not accepted'):
        feed.inspect_audio(AUDIO_URL, transport=httpx.MockTransport(head), resolver=PUBLIC)
    assert seen == [PINNED_URL]


def test_audio_public_request_is_pinned_and_keeps_hostname():
    resolved = []
    def resolver(host, port):
        resolved.append((host, port))
        return ['2606:2800:220:1::1']
    def head(request):
        assert request.url.host == '2606:2800:220:1::1' and request.url.port == 8443
        assert request.headers['host'] == 'files.example:8443'
        assert request.extensions['sni_hostname'] == 'files.example'
        return httpx.Response(200, headers={'content-type': 'audio/mpeg', 'content-length': '10'})
    result = feed.inspect_audio('https://files.example:8443/a.mp3', transport=httpx.MockTransport(head),
                                resolver=resolver)
    assert result['size_bytes'] == 10 and resolved == [('files.example', 8443)]


def test_audio_probe_error_does_not_enqueue(connection, oauth_client, oauth_harness):
    token, _, _, calls, _ = connection
    def refused(_):
        raise ValueError('Audio exceeds 512 MiB')
    oauth_harness.app.state.context.audio_probe = refused
    result = rpc(oauth_client, token, 'tools/call', {'name': 'import_audio', 'arguments': {
        'url': AUDIO_URL, 'operation_id': 'refused'}}).json()['result']
    assert result['isError'] and '512 MiB' in str(result)
    assert oauth_harness.rows('SELECT id FROM change_feed') == [] and calls == []


def test_push_tokens_replace(harness, client):
    account, other = harness.account(), harness.account()
    for person in (account, other):
        assert client.put('/v1/me/push-token', headers=person.headers,
                          json={'token': 'AB' * 32, 'environment': 'sandbox'}).json() == {'registered': True}
    assert client.put('/v1/me/push-token', headers=account.headers, json={'token': 'cd' * 32}).status_code == 200
    assert harness.rows('SELECT token, environment FROM device_push_token WHERE account_id = ?',
                         (account.account_id,)) == [('cd' * 32, 'production')]
    assert client.put('/v1/me/push-token', headers=account.headers, json={'token': 'garbage'}).status_code == 422


def test_unconfigured_apns_is_noop(harness, client):
    account = harness.account()
    client.put('/v1/me/push-token', headers=account.headers, json={'token': 'ab' * 32})
    def no_network(_):
        pytest.fail('Unconfigured APNs reached the network')
    push.APNs(harness.config, harness.clock, transport=httpx.MockTransport(no_network))(account.account_id)
    config = replace(harness.config, apns_key_file=harness.data_dir / 'absent.p8')
    push.APNs(config, harness.clock, transport=httpx.MockTransport(no_network))(account.account_id)


def test_apns_signed_background_request_and_token_reuse(harness, client, tmp_path):
    account, other = harness.account(), harness.account()
    key = ec.generate_private_key(ec.SECP256R1())
    path = tmp_path / 'fake-apns.p8'
    path.write_bytes(key.private_bytes(serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8,
                                       serialization.NoEncryption()))
    config = replace(harness.config, apns_key_file=path, apns_key_id='TESTKEY', apns_team_id='TESTTEAM', apns_topic='test.recap')
    requests = []
    def post(request):
        requests.append(request)
        assert request.method == 'POST' and str(request.url) == config.apns_sandbox_origin + '/3/device/' + 'ab' * 32
        assert request.headers['apns-push-type'] == 'background' and request.headers['apns-priority'] == '5'
        assert request.headers['apns-topic'] == 'test.recap'
        assert json.loads(request.content) == {'aps': {'content-available': 1}}
        header, claims, signature = request.headers['authorization'].removeprefix('bearer ').split('.')
        decode = lambda value: base64.urlsafe_b64decode(value + '=' * (-len(value) % 4))
        assert json.loads(decode(header)) == {'alg': 'ES256', 'kid': 'TESTKEY'}
        assert json.loads(decode(claims))['iss'] == 'TESTTEAM'
        raw = decode(signature)
        key.public_key().verify(encode_dss_signature(int.from_bytes(raw[:32]), int.from_bytes(raw[32:])),
                                (header + '.' + claims).encode(), ec.ECDSA(hashes.SHA256()))
        return httpx.Response(200)
    notifier = push.APNs(config, harness.clock, transport=httpx.MockTransport(post))
    notifier(account.account_id)
    client.put('/v1/me/push-token', headers=account.headers, json={'token': 'ab' * 32, 'environment': 'sandbox'})
    client.put('/v1/me/push-token', headers=other.headers, json={'token': 'cd' * 32})
    notifier(account.account_id)
    harness.clock.advance(60_000)
    notifier(account.account_id)
    assert len(requests) == 2 and requests[0].headers['authorization'] == requests[1].headers['authorization']
    harness.make_writer(harness.session(account))
    notifier(account.account_id)
    assert len(requests) == 2


def test_push_failure_keeps_addition(connection, oauth_client, oauth_harness):
    token, account, _, _, _ = connection
    finished = threading.Event()
    def failed(_):
        finished.set()
        raise OSError('Fake APNs unavailable')
    oauth_harness.app.state.context.push_notify = failed
    added = call(oauth_client, token, 'save_to_recap', operation_id='offline', title='A', markdown='Words')
    assert finished.wait(2)
    assert oauth_client.get('/v1/feed', headers=bearer(account['token'])).json()['items'][0]['id'] == added['id']


def test_apns_env_config():
    config = Config.from_env({'RECAP_DATA_DIR': 'data', 'RECAP_APNS_KEY_FILE': 'fake.p8',
                              'RECAP_APNS_KEY_ID': 'KEY', 'RECAP_APNS_TEAM_ID': 'TEAM', 'RECAP_APNS_TOPIC': 'topic'})
    assert str(config.apns_key_file) == 'fake.p8'
    assert (config.apns_key_id, config.apns_team_id, config.apns_topic) == ('KEY', 'TEAM', 'topic')


def test_enqueue_returns_while_push_is_still_waiting(connection, oauth_client, oauth_harness):
    token, _, _, _, _ = connection
    started, release, finished = threading.Event(), threading.Event(), threading.Event()
    def slow_push(_):
        started.set()
        release.wait(5)
        finished.set()
    oauth_harness.app.state.context.push_notify = slow_push
    try:
        added = call(oauth_client, token, 'save_to_recap', operation_id='slow-push', title='A', markdown='Words')
        assert added['state'] == 'pending' and started.wait(2)
        assert not finished.is_set()
    finally:
        release.set()
    assert finished.wait(2)
