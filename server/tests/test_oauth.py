"""Real OAuth + SDK round trips, with the existing fake Apple signing keys and SQLite harness."""
import base64
import hashlib
import json
from html.parser import HTMLParser
from urllib.parse import parse_qs, urlsplit

import pytest
from fastapi.testclient import TestClient

from apple_fakes import bearer, sign_in
from conftest import Harness
from recap_server import tokens
from recap_server.config import MINUTE_MS

ISSUER = 'https://recap.example'
RESOURCE = ISSUER + '/mcp'
WEB_ID = 'com.example.recap.web'
REDIRECT = 'https://claude.ai/api/mcp/auth_callback'
VERIFIER = 'v' * 64
CHALLENGE = base64.urlsafe_b64encode(hashlib.sha256(VERIFIER.encode()).digest()).rstrip(b'=').decode()


@pytest.fixture
def oauth_harness(tmp_path):
    return Harness(tmp_path, oauth_issuer=ISSUER, apple_web_services_id=WEB_ID)

@pytest.fixture
def oauth_client(oauth_harness):
    with TestClient(oauth_harness.app, base_url=ISSUER) as client:
        yield client


class Inputs(HTMLParser):
    def __init__(self, html):
        super().__init__()
        self.values = {}
        self.feed(html)

    def handle_starttag(self, tag, attrs):
        attrs = dict(attrs)
        if tag == 'input':
            self.values[attrs['name']] = attrs.get('value', '')


def registered(client, **extra):
    response = client.post('/oauth/register', json={
        'redirect_uris': [REDIRECT], 'client_name': 'Claude', 'token_endpoint_auth_method': 'none',
        'grant_types': ['authorization_code', 'refresh_token'], **extra})
    assert response.status_code == 201, response.text
    return response.json()


def begin(client, registration, **extra):
    return client.get('/oauth/authorize', params={
        'client_id': registration['client_id'], 'redirect_uri': registration['redirect_uris'][0],
        'response_type': 'code', 'code_challenge': CHALLENGE, 'code_challenge_method': 'S256',
        'resource': RESOURCE, 'state': 'state with spaces&symbols', **extra})


def signin_consent(client, harness, registration, *, create=True, **claims):
    account = sign_in(client, harness) if create else None
    response = begin(client, registration)
    assert response.status_code == 200, response.text
    fields = Inputs(response.text).values
    fields.update(identityToken=harness.apple.token(fields['nonce'], aud=WEB_ID, **claims),
                  appleState=fields['transaction'])
    consent = client.post('/oauth/authorize', data=fields)
    return account, fields, consent


def authorized(client, harness, registration=None):
    registration = registration or registered(client)
    account, fields, consent = signin_consent(client, harness, registration)
    assert consent.status_code == 200, consent.text
    assert 'Allow Claude to read and change your Recap' in consent.text
    response = client.post('/oauth/authorize', data={'transaction': fields['transaction'], 'action': 'allow'},
                           follow_redirects=False)
    assert response.status_code == 303, response.text
    query = parse_qs(urlsplit(response.headers['location']).query)
    assert query['state'] == ['state with spaces&symbols']
    return account, registration, query['code'][0]


def exchange(client, registration, code, **extra):
    params = {'grant_type': 'authorization_code', 'code': code, 'code_verifier': VERIFIER,
              'client_id': registration['client_id'], 'redirect_uri': registration['redirect_uris'][0],
              'resource': RESOURCE, **extra}
    if registration.get('client_secret'):
        params['client_secret'] = registration['client_secret']
    return client.post('/oauth/token', data=params)


def refresh(client, registration, token, **extra):
    return client.post('/oauth/token', data={'grant_type': 'refresh_token', 'client_id': registration['client_id'],
                       'resource': RESOURCE, 'refresh_token': token, **extra})


def rpc(client, access, method='tools/call', params=None, request_id=1):
    return client.post('/mcp', headers={**bearer(access), 'Accept': 'application/json, text/event-stream',
                                       'Mcp-Protocol-Version': '2025-06-18'},
                       json={'jsonrpc': '2.0', 'id': request_id, 'method': method,
                             'params': params if params is not None else {'name': 'whoami', 'arguments': {}}})


def test_metadata_and_unauthenticated_challenge(oauth_client):
    resource = oauth_client.get('/.well-known/oauth-protected-resource').json()
    assert resource['resource'] == RESOURCE and resource['authorization_servers'] == [ISSUER]
    assert oauth_client.get('/.well-known/oauth-protected-resource/mcp').json() == resource
    metadata = oauth_client.get('/.well-known/oauth-authorization-server').json()
    assert metadata['issuer'] == ISSUER and metadata['code_challenge_methods_supported'] == ['S256']
    assert metadata['registration_endpoint'] == ISSUER + '/oauth/register'
    for method in ('GET', 'POST', 'DELETE'):
        response = oauth_client.request(method, '/mcp')
        assert response.status_code == 401
        assert response.json()['error'] == 'invalid_token'
        challenge = response.headers['www-authenticate']
        assert challenge.startswith('Bearer ') and 'resource_metadata="' in challenge
        metadata_url = challenge.split('resource_metadata="')[1].split('"')[0]
        assert oauth_client.get(metadata_url).json()['resource'] == RESOURCE


@pytest.mark.parametrize('uri', [REDIRECT, 'https://claude.com/callback', 'https://www.claude.com/callback',
                                     'http://localhost:43581/callback', 'http://127.0.0.1:8912/callback',
                                     'http://[::1]:8912/callback'])
def test_registration_accepts_claude_and_loopback_callbacks(oauth_client, uri):
    result = registered(oauth_client, redirect_uris=[uri])
    assert result['redirect_uris'] == [uri] and 'client_secret' not in result


@pytest.mark.parametrize('uri', ['http://claude.ai/callback', 'https://claude.ai.evil.example/callback',
                                     'https://evil.example/callback', 'http://192.168.1.1/callback',
                                     'https://claude.ai/callback#fragment', 'https://user@claude.ai/callback'])
def test_registration_refuses_other_redirects(oauth_client, uri):
    response = oauth_client.post('/oauth/register', json={'redirect_uris': [uri]})
    assert response.status_code == 400 and response.json()['error'] == 'invalid_redirect_uri'


CURSOR_REDIRECTS = ['https://www.cursor.com/agents/mcp/oauth/callback', 'cursor://anysphere.cursor-mcp/oauth/callback']


@pytest.mark.parametrize('uri', CURSOR_REDIRECTS)
def test_registration_accepts_grok_bot_callbacks_exactly(oauth_client, uri):
    result = registered(oauth_client, redirect_uris=[uri], client_name='Grok Bot')
    assert result['redirect_uris'] == [uri]


@pytest.mark.parametrize('uri', [
    'https://www.cursor.com.evil.com/agents/mcp/oauth/callback', 'https://user@www.cursor.com/agents/mcp/oauth/callback',
    'https://user:pw@www.cursor.com/agents/mcp/oauth/callback', 'http://www.cursor.com/agents/mcp/oauth/callback',
    'https://cursor.com/agents/mcp/oauth/callback', 'https://evil.www.cursor.com/agents/mcp/oauth/callback',
    'https://www.cursor.com:8443/agents/mcp/oauth/callback', 'https://www.cursor.com/agents/mcp/oauth/callback#x',
    'https://www.cursor.com/agents/mcp/oauth/callback/', 'https://www.cursor.com/agents/mcp/oauth/other',
    'https://www.cursor.com/agents/mcp/oauth/callback/../../../redirect', 'https://www.cursor.com/agents/',
    'https://www.cursor.com/', 'cursor://anysphere.cursor-mcp/oauth/other', 'cursor://evil.example/oauth/callback',
    'cursor://user@anysphere.cursor-mcp/oauth/callback', 'grokbot://mcp/oauth/callback',
    'javascript://www.cursor.com/agents/mcp/oauth/callback'])
def test_registration_refuses_grok_bot_look_alikes(oauth_client, uri):
    response = oauth_client.post('/oauth/register', json={'redirect_uris': [uri]})
    assert response.status_code == 400 and response.json()['error'] == 'invalid_redirect_uri'


def test_refused_registration_logs_scheme_host_and_path_only(oauth_client, caplog):
    uri = 'https://user:hunter2@www.cursor.com.evil.com:8443/agents/cb%0Aforged?code=secretquery&x=1#fragmentvalue'
    with caplog.at_level('WARNING', logger='recap_server.oauth'):
        response = oauth_client.post('/oauth/register', json={'redirect_uris': [REDIRECT, uri]})
    assert response.status_code == 400 and response.json()['error'] == 'invalid_redirect_uri'
    lines = [r.getMessage() for r in caplog.records if r.name == 'recap_server.oauth']
    assert lines == ["oauth register: refused redirect scheme='https' host='www.cursor.com.evil.com' "
                     "path='/agents/cb%0Aforged' (1 of 2 refused)"]
    for leaked in ('secretquery', 'x=1', 'fragmentvalue', 'hunter2', 'user', '8443', '\n'):
        assert leaked not in lines[0]
    caplog.clear()
    with caplog.at_level('WARNING', logger='recap_server.oauth'):
        oauth_client.post('/oauth/register', json={'redirect_uris': [7]})
        oauth_client.post('/oauth/register', json={'redirect_uris': ['https://evil.example/a\x1bb\u00e9']})
        oauth_client.post('/oauth/register', json={'redirect_uris': 'https://claude.ai/x'})
    assert [r.getMessage() for r in caplog.records if r.name == 'recap_server.oauth'] == [
        'oauth register: refused redirect not a string (int) (1 of 1 refused)',
        "oauth register: refused redirect scheme='https' host='evil.example' path='/a\\x1bb\\xe9' (1 of 1 refused)",
        'oauth register: refused redirect_uris: str']


@pytest.mark.parametrize('uri', CURSOR_REDIRECTS)
def test_grok_bot_callback_round_trip_and_origin(oauth_harness, oauth_client, uri):
    registration = registered(oauth_client, redirect_uris=[uri], client_name='Grok Bot')
    account, fields, consent = signin_consent(oauth_client, oauth_harness, registration)
    assert consent.status_code == 200, consent.text
    response = oauth_client.post('/oauth/authorize', data={'transaction': fields['transaction'], 'action': 'allow'},
                                 follow_redirects=False)
    assert response.status_code == 303, response.text
    location = urlsplit(response.headers['location'])
    assert location._replace(query='').geturl() == uri
    code = parse_qs(location.query)['code'][0]
    result = exchange(oauth_client, registration, code)
    assert result.status_code == 200, result.text
    access = result.json()['access_token']
    for origin, status in (('https://www.cursor.com', 200), ('https://www.cursor.com.evil.com', 403)):
        who = oauth_client.post('/mcp', headers={**bearer(access), 'Origin': origin,
                                                 'Accept': 'application/json, text/event-stream',
                                                 'Mcp-Protocol-Version': '2025-06-18'},
                                json={'jsonrpc': '2.0', 'id': 1, 'method': 'tools/call',
                                      'params': {'name': 'whoami', 'arguments': {}}})
        assert who.status_code == status, who.text
    assert who.status_code == 403
    assert oauth_harness.rows('SELECT c.name FROM oauth_connection g JOIN oauth_client c ON c.id = g.client_id') == [
        ('Grok Bot',)]


def test_full_apple_consent_code_token_and_sdk_round_trip(oauth_harness, oauth_client):
    account, registration, code = authorized(oauth_client, oauth_harness)
    response = exchange(oauth_client, registration, code)
    assert response.status_code == 200, response.text
    result = response.json()
    assert result['token_type'] == 'Bearer' and result['expires_in'] == 900 and result['scope'] == 'recap'
    assert response.headers['cache-control'] == 'no-store'
    initialized = rpc(oauth_client, result['access_token'], 'initialize', {
        'protocolVersion': '2025-06-18', 'capabilities': {}, 'clientInfo': {'name': 'test', 'version': '1'}})
    assert initialized.status_code == 200, initialized.text
    assert initialized.json()['result']['serverInfo']['name'] == 'Recap'
    tools = rpc(oauth_client, result['access_token'], 'tools/list', {})
    assert {t['name'] for t in tools.json()['result']['tools']} == {
        'whoami', 'search', 'semantic_search', 'list_conversations', 'get_conversation', 'get_day', 'get_week',
        'list_follow_ups', 'list_key_details', 'list_people', 'get_person', 'list_topics', 'get_topic', 'query',
        'save_to_recap', 'import_transcript', 'import_audio', 'feed_status',
        'update_recap', 'add_note', 'fix_transcript', 'update_person', 'set_topics', 'create_reminder', 'create_event', 'delete_conversation', 'get_audio', 'play_moment',
        'list_folders', 'get_folder', 'list_places', 'get_place', 'list_ask_files', 'read_ask_file',
        'list_rules', 'explain_recording', 'explain_time', 'get_recap_health', 'list_changes', 'mark_handled',
        'file_conversation', 'unfile_conversation', 'request_diagnostics', 'diagnostics_status', 'query_diagnostics'}
    who = rpc(oauth_client, result['access_token'])
    assert who.status_code == 200, who.text
    assert 'structuredContent' in who.json()['result'], who.text
    assert who.json()['result']['structuredContent'] == {
        'accountId': account['accountId'], 'displayName': 'Recap account', 'createdAt': oauth_harness.clock.now_ms()}
    stored = oauth_harness.rows('SELECT token_hash FROM oauth_token')
    assert {r[0] for r in stored} == {tokens.hash_token(result['access_token']), tokens.hash_token(result['refresh_token'])}
    assert oauth_harness.rows('SELECT count(*) FROM session') == [(1,)]  # Web consent creates no iPhone session.
    assert exchange(oauth_client, registration, code).json()['error'] == 'invalid_grant'


def test_authorization_code_replay_revokes_tokens_from_first_redemption(oauth_harness, oauth_client):
    _, registration, code = authorized(oauth_client, oauth_harness)
    issued = exchange(oauth_client, registration, code).json()
    assert rpc(oauth_client, issued['access_token']).status_code == 200
    assert exchange(oauth_client, registration, code).json()['error'] == 'invalid_grant'
    assert rpc(oauth_client, issued['access_token']).status_code == 401
    assert refresh(oauth_client, registration, issued['refresh_token']).json()['error'] == 'invalid_grant'


@pytest.mark.parametrize('change', [{'code_challenge_method': 'plain'}, {'code_challenge_method': ''},
                                         {'code_challenge': ''}, {'code_challenge': 'short'},
                                         {'redirect_uri': REDIRECT + '/'}, {'resource': ISSUER + '/v1'}])
def test_authorize_refuses_bad_pkce_redirect_and_resource(oauth_client, change):
    response = begin(oauth_client, registered(oauth_client), **change)
    assert response.status_code == 400 and 'location' not in response.headers


@pytest.mark.parametrize('change', [{'code_verifier': 'x' * 64}, {'code_verifier': ''},
                                         {'redirect_uri': REDIRECT + '/'}, {'resource': ISSUER + '/v1'}])
def test_exchange_refuses_bad_pkce_redirect_and_resource(oauth_harness, oauth_client, change):
    _, registration, code = authorized(oauth_client, oauth_harness)
    response = exchange(oauth_client, registration, code, **change)
    assert response.status_code == 400
    assert exchange(oauth_client, registration, code).status_code == 200


def test_other_client_cannot_redeem_code(oauth_harness, oauth_client):
    _, registration, code = authorized(oauth_client, oauth_harness)
    stranger = registered(oauth_client)
    assert exchange(oauth_client, stranger, code).json()['error'] == 'invalid_grant'
    assert exchange(oauth_client, registration, code).status_code == 200


def test_refresh_rotation_and_replay_revokes_the_connection(oauth_harness, oauth_client):
    _, registration, code = authorized(oauth_client, oauth_harness)
    first = exchange(oauth_client, registration, code).json()
    second_response = refresh(oauth_client, registration, first['refresh_token'])
    assert second_response.status_code == 200, second_response.text
    second = second_response.json()
    assert second['refresh_token'] != first['refresh_token'] and second['access_token'] != first['access_token']
    assert rpc(oauth_client, second['access_token']).status_code == 200
    assert refresh(oauth_client, registration, first['refresh_token']).json()['error'] == 'invalid_grant'
    assert rpc(oauth_client, second['access_token']).status_code == 401
    assert refresh(oauth_client, registration, second['refresh_token']).json()['error'] == 'invalid_grant'


def test_access_expiry_refresh_and_refresh_expiry(oauth_harness, oauth_client):
    _, registration, code = authorized(oauth_client, oauth_harness)
    first = exchange(oauth_client, registration, code).json()
    oauth_harness.clock.advance(15 * MINUTE_MS)
    assert rpc(oauth_client, first['access_token']).status_code == 401
    second = refresh(oauth_client, registration, first['refresh_token']).json()
    assert rpc(oauth_client, second['access_token']).status_code == 200
    oauth_harness.clock.advance(oauth_harness.config.oauth_refresh_ms)
    assert refresh(oauth_client, registration, second['refresh_token']).json()['error'] == 'invalid_grant'


def test_existing_account_required_and_web_audience_checked(oauth_harness, oauth_client):
    registration = registered(oauth_client)
    _, _, refusal = signin_consent(oauth_client, oauth_harness, registration, create=False)
    assert refusal.status_code == 403 and refusal.json()['error'] == 'recap-account-required'
    assert oauth_harness.rows('SELECT count(*) FROM account') == [(0,)]
    sign_in(oauth_client, oauth_harness)
    response = begin(oauth_client, registration)
    fields = Inputs(response.text).values
    fields.update(identityToken=oauth_harness.apple.token(fields['nonce']), appleState=fields['transaction'])
    refusal = oauth_client.post('/oauth/authorize', data=fields)
    assert refusal.status_code == 401 and refusal.json()['error'] == 'apple-refused'


def test_allow_requires_apple_and_browser_and_deny_preserves_state(oauth_harness, oauth_client):
    response = begin(oauth_client, registered(oauth_client))
    fields = Inputs(response.text).values
    assert oauth_client.post('/oauth/authorize', data={'transaction': fields['transaction'], 'action': 'allow'}).json() == {
        'error': 'access_denied'}
    denied = oauth_client.post('/oauth/authorize', data={'transaction': fields['transaction'], 'action': 'deny'},
                               follow_redirects=False)
    query = parse_qs(urlsplit(denied.headers['location']).query)
    assert query == {'error': ['access_denied'], 'state': ['state with spaces&symbols']}
    _, fields, consent = signin_consent(oauth_client, oauth_harness, registered(oauth_client))
    assert consent.status_code == 200
    oauth_client.cookies.clear()
    assert oauth_client.post('/oauth/authorize', data={'transaction': fields['transaction'], 'action': 'allow'}).status_code == 400


def test_connections_listing_phone_revocation_and_token_revocation(oauth_harness, oauth_client):
    account, registration, code = authorized(oauth_client, oauth_harness)
    issued = exchange(oauth_client, registration, code).json()
    headers = bearer(account['token'])
    connections = oauth_client.get('/v1/me/connections', headers=headers).json()['connections']
    assert len(connections) == 1 and connections[0]['clientName'] == 'Claude'
    connection_id = connections[0]['id']
    stranger = oauth_harness.account()
    assert oauth_client.get('/v1/me/connections', headers=stranger.headers).json() == {'connections': []}
    assert oauth_client.delete('/v1/me/connections/' + connection_id, headers=stranger.headers).status_code == 404
    assert oauth_client.delete('/v1/me/connections/' + connection_id, headers=headers).status_code == 204
    assert oauth_client.get('/v1/me/connections', headers=headers).json() == {'connections': []}
    assert rpc(oauth_client, issued['access_token']).status_code == 401
    assert refresh(oauth_client, registration, issued['refresh_token']).status_code == 400
    assert oauth_client.get('/v1/me', headers=headers).status_code == 200
    account, registration, code = authorized(oauth_client, oauth_harness)
    issued = exchange(oauth_client, registration, code).json()
    assert oauth_client.post('/oauth/revoke', data={'client_id': registration['client_id'],
                                                  'token': issued['refresh_token']}).status_code == 200
    assert rpc(oauth_client, issued['access_token']).status_code == 401
    assert oauth_client.post('/oauth/revoke', data={'client_id': registration['client_id'], 'token': 'unknown'}).status_code == 200


@pytest.mark.parametrize('method', ['client_secret_post', 'client_secret_basic'])
def test_confidential_clients_authenticate_and_secrets_are_hashed(oauth_harness, oauth_client, method):
    registration = registered(oauth_client, token_endpoint_auth_method=method)
    stored = oauth_harness.rows('SELECT secret_hash FROM oauth_client WHERE id = ?', (registration['client_id'],))
    assert stored == [(tokens.hash_token(registration['client_secret']),)]
    _, _, code = authorized(oauth_client, oauth_harness, registration)
    params = {'client_id': registration['client_id'], 'grant_type': 'authorization_code', 'code': code,
              'code_verifier': VERIFIER, 'resource': RESOURCE, 'redirect_uri': REDIRECT}
    assert oauth_client.post('/oauth/token', data=params).status_code == 401
    if method == 'client_secret_post':
        response = oauth_client.post('/oauth/token', data={**params, 'client_secret': registration['client_secret']})
    else:
        response = oauth_client.post('/oauth/token', data=params,
                                     auth=(registration['client_id'], registration['client_secret']))
    assert response.status_code == 200, response.text


def test_pending_and_code_expiry(oauth_harness, oauth_client):
    _, fields, consent = signin_consent(oauth_client, oauth_harness, registered(oauth_client))
    assert consent.status_code == 200
    oauth_harness.clock.advance(10 * MINUTE_MS)
    assert oauth_client.post('/oauth/authorize', data={'transaction': fields['transaction'], 'action': 'allow'}).status_code == 400
    _, registration, code = authorized(oauth_client, oauth_harness)
    oauth_harness.clock.advance(5 * MINUTE_MS)
    assert exchange(oauth_client, registration, code).json()['error'] == 'invalid_grant'


def test_native_session_and_refresh_tokens_cannot_call_mcp(oauth_harness, oauth_client):
    account, registration, code = authorized(oauth_client, oauth_harness)
    issued = exchange(oauth_client, registration, code).json()
    assert rpc(oauth_client, account['token']).status_code == 401
    assert rpc(oauth_client, issued['refresh_token']).status_code == 401


def test_registration_without_refresh_grant_gets_access_only(oauth_harness, oauth_client):
    registration = registered(oauth_client, grant_types=['authorization_code'])
    _, _, code = authorized(oauth_client, oauth_harness, registration)
    issued = exchange(oauth_client, registration, code).json()
    assert 'refresh_token' not in issued
    assert refresh(oauth_client, registration, tokens.new_token()).json()['error'] == 'unauthorized_client'


def test_sdk_lifespan_can_restart_without_replacing_tool_registry(oauth_harness):
    server = oauth_harness.app.state.mcp_server
    for _ in range(2):
        with TestClient(oauth_harness.app, base_url=ISSUER) as client:
            assert client.get('/v1/health').status_code == 200
            assert client.get('/mcp').status_code == 401
        assert oauth_harness.app.state.mcp_server is server
