"""The shape of the service: the route table, sessions only from tokens, accounts only from Sign in with Apple, no
validated parameters, quiet logs, settings."""
import ast
import logging
import re
import uuid
from pathlib import Path

import pytest
from fastapi.routing import APIRoute
from starlette.applications import Starlette

from conftest import Harness, db_key, journal_key, put, server_log, sha
from recap_server import __main__ as cli
from recap_server.config import DAY_MS, Config

PACKAGE = Path(__file__).parent.parent / 'recap_server'
# Strings the export keeps private. The public copy has no such list, so nothing is checked there.
PRIVATE_LIST = Path(__file__).parents[2] / 'export' / 'private-strings.txt'
PRIVATE_STRINGS = [line.strip().lower() for line in (PRIVATE_LIST.read_text().splitlines() if PRIVATE_LIST.is_file() else [])
                   if line.strip() and not line.startswith('#')]
KEY = '/v1/objects/{key:objectkey}'
EXPECTED_V1 = {('/v1/health', 'GET'), ('/v1/me', 'GET'), ('/v1/objects', 'GET'),
            (KEY, 'PUT'), (KEY, 'HEAD'), (KEY, 'GET'), (KEY, 'DELETE'),
            ('/v1/auth/apple/nonce', 'POST'), ('/v1/auth/apple', 'POST'),
            ('/v1/me/proof/apple/nonce', 'POST'), ('/v1/me/proof/apple', 'POST'),
            ('/v1/me/sessions', 'GET'), ('/v1/me/sessions/{session_id}', 'DELETE'),
            ('/v1/me/writer', 'POST'), ('/v1/me/events/ack', 'POST'), ('/v1/me/apple', 'POST'),
            ('/v1/me/keys', 'GET'), ('/v1/me/keys', 'POST'), ('/v1/me/keys/fresh', 'POST'),
            ('/v1/me/keys/links', 'PUT'), ('/v1/me/recovery', 'GET'), ('/v1/me/recovery', 'PUT'),
            ('/v1/mirror/conversations/{id}', 'PUT'), ('/v1/mirror/conversations/{id}', 'DELETE'),
            ('/v1/mirror', 'DELETE'), ('/v1/mirror/account', 'PUT'), ('/v1/mirror/health', 'PUT'), ('/v1/mirror/status', 'GET'),
            ('/v1/me/connections', 'GET'), ('/v1/me/connections/{connection_id}', 'DELETE')}
EXPECTED_V1 |= {('/v1/mirror/people/{id}', 'PUT'), ('/v1/mirror/people/{id}', 'DELETE')}  # PRF1 slice 5
EXPECTED_V1 |= {('/v1/feed', 'GET'), ('/v1/feed/{id}/ack', 'POST'), ('/v1/me/push-token', 'PUT')}
EXPECTED_V1 |= {(p.replace('~', '/v1/processing'), m) for p, m in (('~/capabilities', 'GET'), ('~/status', 'GET'), ('~/usage', 'GET'), ('~/settings', 'GET'), ('~/settings', 'PUT'), ('~/segments/{segment_uid}/uploads', 'POST'), ('~/segments/{segment_uid}/uploads', 'GET'), ('~/segments/{segment_uid}/uploads/{upload_id}/chunks/{index}', 'PUT'), ('~/segments/{segment_uid}/uploads/{upload_id}/complete', 'POST'), ('~/segments/{segment_uid}', 'GET'), ('~/segments/{segment_uid}/jobs', 'POST'), ('~/jobs', 'GET'), ('~/jobs/{job_id}/release', 'POST'), ('~/jobs/{job_id}/requeue', 'POST'), ('~/jobs/{job_id}/ack', 'POST'), ('~/jobs/{job_id}/result', 'GET'), ('~/forgets', 'POST'))}  # 1.3
EXPECTED_V1 |= {('/v1/mirror/conversations/{id}/audio', 'POST'), ('/v1/mirror/conversations/{id}/audio', 'GET'),
                ('/v1/mirror/conversations/{id}/audio/chunks/{index}', 'PUT'), ('/v1/mirror/audio/download', 'GET'),
                ('/v1/mirror/audio/clip', 'GET')}
EXPECTED_V1 |= {('/v1/passkeys/sign-in/options', 'POST'), ('/v1/passkeys/sign-in', 'POST'),
             ('/v1/me/proof/options', 'POST'), ('/v1/me/proof', 'POST'),
             ('/v1/me/passkeys', 'GET'), ('/v1/me/passkeys', 'POST'), ('/v1/me/passkeys/options', 'POST'),
             ('/v1/me/passkeys/{passkey_id}', 'PATCH'), ('/v1/me/passkeys/{passkey_id}', 'DELETE'),
             ('/v1/me/deletion', 'POST'), ('/v1/me/deletion', 'DELETE'), ('/v1/apple/notifications', 'POST')}
EXPECTED_V1 |= {('/v1/diagnostics/metrics', 'POST')}
EXPECTED_V1 |= {('/v1/hosted/usage', 'GET'), ('/v1/hosted/deletion', 'PUT')}
EXPECTED_V1 |= {('/v1/hosted/jobs/{job_id}', method) for method in ('GET', 'PUT', 'DELETE')}
EXPECTED_V1 |= {('/v1/hosted/jobs/{job_id}/result/{part}', 'GET'), ('/v1/hosted/jobs/{job_id}/ack', 'POST')}
EXPECTED_V1 |= {('/v1/diagnostics/consent', 'PUT'), ('/v1/diagnostics/request', 'GET'), ('/v1/diagnostics/requests/{id}/start', 'POST'),
                ('/v1/diagnostics/requests/{id}/chunks/{index}', 'PUT'), ('/v1/diagnostics/requests/{id}/decline', 'POST')}  # DIAG1
EXPECTED_V1 |= {('/v1/mirror/search/semantic', 'POST')}
EXPECTED_V1 |= {('/v1/processing/segments/{segment_uid}/audio', 'GET')}  # Server-kept audio playback.
FIRST_RECAPS = '/v1/processing/first-recaps'
EXPECTED_V1 |= {(FIRST_RECAPS, 'GET'), (FIRST_RECAPS + '/pilot', 'GET'), (FIRST_RECAPS + '/purchases', 'GET'),
                (FIRST_RECAPS + '/{job_id}', 'GET'), (FIRST_RECAPS + '/{job_id}', 'PUT'), (FIRST_RECAPS + '/{job_id}', 'DELETE'),
                (FIRST_RECAPS + '/{job_id}/result', 'GET'), (FIRST_RECAPS + '/{job_id}/ack', 'POST'),
                (FIRST_RECAPS + '/{job_id}/result/{part}', 'GET'), (FIRST_RECAPS + '/{job_id}/accounts/approve', 'POST'),
                (FIRST_RECAPS + '/{job_id}/requests/{part}', 'PUT'), (FIRST_RECAPS + '/{job_id}/requests/complete', 'POST')}
EXPECTED_V1 |= {('/v1/privacy', 'GET')}  # The public App Store privacy policy page.
EXPECTED_V1 |= {('/v1/processing/voices', 'GET'), ('/v1/processing/voices/profiles/{profile_key}', 'PUT'), ('/v1/processing/voices/profiles/{profile_key}', 'DELETE'), ('/v1/processing/voices/enrollments/{enrollment_id}/audio', 'PUT')}  # 1.5
EXPECTED_V1 |= {('/v1/family/invites', 'POST'), ('/v1/family/join', 'POST'), ('/v1/family', 'GET'),
                ('/v1/family/{id}', 'DELETE'), ('/v1/family/name', 'PUT'), ('/v1/shares', 'GET'), ('/v1/shares/{id}', 'PUT'), ('/v1/shared', 'GET'),
                ('/v1/shared/{id}/audio', 'GET'), ('/v1/shared/{id}/audio/{index}', 'GET')}
# Footnote voices on the phone (footnote_voices.register_phone_routes): writer only, like the routes above.
EXPECTED_V1 |= {('/v1/processing/footnote-people', 'GET'), ('/v1/processing/footnote-people/links', 'PUT')}
EXPECTED = EXPECTED_V1 | {('/.well-known/oauth-protected-resource', 'GET'),
                        ('/.well-known/oauth-protected-resource/mcp', 'GET'),
                        ('/.well-known/oauth-authorization-server', 'GET'),
                        ('/oauth/register', 'POST'), ('/oauth/authorize', 'GET'), ('/oauth/authorize', 'POST'),
                        ('/oauth/token', 'POST'), ('/oauth/revoke', 'POST'), ('/oauth/apple/callback', 'GET'),
                        ('/mcp', 'GET'), ('/mcp', 'HEAD'), ('/mcp', 'POST'), ('/mcp', 'DELETE'),
                        # Footnote voices: their own MCP endpoint (footnote_voices.py), the same SDK and token check.
                        ('/mcp/voices', 'GET'), ('/mcp/voices', 'HEAD'), ('/mcp/voices', 'POST'), ('/mcp/voices', 'DELETE')}
# The STT relay takes its own bearer token, never a session; test_processing_relay.py checks it refuses without.
EXPECTED |= {('/v1/stt-relay/claim', 'POST'), ('/v1/stt-relay/result', 'POST')}
# The worker API takes its own per-server worker key, never a session; test_worker_api.py checks it refuses without.
EXPECTED |= {('/v1/worker/state', 'POST'), ('/v1/worker/claim', 'POST'),
             ('/v1/worker/jobs/{job_id}/renew', 'POST'), ('/v1/worker/jobs/{job_id}/input', 'POST'),
             ('/v1/worker/jobs/{job_id}/audio', 'POST'), ('/v1/worker/jobs/{job_id}/speech', 'POST'),
             ('/v1/worker/jobs/{job_id}/complete', 'POST'), ('/v1/worker/jobs/{job_id}/fail', 'POST')}
# A hosted deletion status is read with its receipt capability, not an account session.
EXPECTED |= {('/v1/hosted/deletion', 'GET')}
# The only routes that take no session (addendum 4.2: sign-in, the nonce and health; Apple notifications are SV4's).
NO_SESSION = {'/v1/health', '/v1/auth/apple/nonce', '/v1/auth/apple',
              '/v1/passkeys/sign-in/options', '/v1/passkeys/sign-in', '/v1/apple/notifications',
              '/v1/privacy'}


def _routes(app):
    return {(route.path, method) for route in app.routes for method in route.methods}


MCP_PATHS = ('/mcp', '/mcp/voices')


def test_the_route_table_is_exactly_the_expected_one(harness):
    assert _routes(harness.app) == EXPECTED
    assert all(isinstance(route, APIRoute) for route in harness.app.routes if route.path not in MCP_PATHS)
    for path in MCP_PATHS:
        assert isinstance(next(route.app for route in harness.app.routes if route.path == path), Starlette)


def test_no_route_declares_a_validated_parameter(harness):
    """Headers, query and path are read by hand: a declared parameter would let FastAPI answer before the route."""
    for route in harness.app.routes:
        if route.path in MCP_PATHS:  # The official SDK parses MCP, not FastAPI parameter validation.
            continue
        d = route.dependant
        assert not (d.path_params or d.query_params or d.header_params or d.cookie_params or d.body_params
                    or d.dependencies), route.path


def test_every_route_but_health_and_sign_in_refuses_without_a_token(harness, client):
    harness.account()
    for path, method in sorted(EXPECTED_V1):
        url = path.replace('{key:objectkey}', db_key()).replace('{session_id}', str(uuid.uuid4())).replace('{passkey_id}', str(uuid.uuid4()))
        response = client.request(method, url)
        if path in NO_SESSION:
            # Health answers; the nonce is issued; sign-in with no body is bad input, never a session question.
            expected = {'/v1/health': 200, '/v1/auth/apple/nonce': 200, '/v1/auth/apple': 422, '/v1/passkeys/sign-in/options': 200,
                        '/v1/passkeys/sign-in': 422, '/v1/apple/notifications': 422,
                        '/v1/privacy': 200}[path]
            assert response.status_code == expected, (method, path)
            continue
        assert response.status_code == 401, (method, path)
        if method != 'HEAD':
            assert response.json() == {'error': 'signed-out'}


def test_no_code_outside_sessions_creates_a_session_or_outside_accounts_an_account():
    """Accounts are inserted only in accounts.py, sessions only in sessions.py, and only accounts.py calls
    `sessions.start`; accounts.py and me.py may call `writers.assign`. Neither may be imported by name,
    which would hide the call from this check."""
    for source in sorted(PACKAGE.rglob('*.py')):
        text = source.read_text()
        if source.name != 'accounts.py':
            assert 'INSERT INTO account' not in text.replace('INSERT INTO account_event', ''), source.name
        if source.name != 'sessions.py':
            assert 'INSERT INTO session' not in text, source.name
        for node in ast.walk(ast.parse(text)):
            if isinstance(node, ast.Attribute) and isinstance(node.value, ast.Name) and source.name != 'accounts.py':
                assert (node.value.id, node.attr) != ('sessions', 'start'), source.name
                if source.name != 'me.py':
                    assert (node.value.id, node.attr) != ('writers', 'assign'), source.name
            if isinstance(node, ast.ImportFrom) and node.module in ('sessions', 'writers'):
                assert not {alias.name for alias in node.names} & {'start', 'assign'}, source.name


def test_no_request_creates_an_account_or_a_session(harness, client):
    a = harness.account()
    before = harness.rows('SELECT (SELECT count(*) FROM account), (SELECT count(*) FROM session)')
    for path, method in sorted(EXPECTED_V1):
        url = path.replace('{key:objectkey}', journal_key()).replace('{session_id}', str(uuid.uuid4())).replace('{passkey_id}', str(uuid.uuid4()))
        for headers in ({}, a.headers):
            client.request(method, url, headers=headers, content=b'{"accountId": "x"}' if method == 'PUT' else None)
    assert harness.rows('SELECT (SELECT count(*) FROM account), (SELECT count(*) FROM session)') == before


def test_logs_name_no_token_account_key_hash_or_address(tmp_path, caplog):
    harness = Harness(tmp_path)
    a = harness.account()
    data = b'logged nowhere'
    failing = journal_key(2)

    def broken_open(path):
        raise PermissionError(str(path))  # its text names the path, so only the class name may be logged
    with caplog.at_level(logging.DEBUG), harness.client() as client:
        put(client, a, db_key(), data)
        h = harness.file_of(a, db_key())
        put(client, a, failing, data)
        client.get('/v1/objects/' + db_key(), headers=a.headers)
        client.get('/v1/objects', params={'prefix': 'db/'}, headers=a.headers)
        put(client, a, journal_key(3), data, digest='0' * 64)
        harness.storage.open_read = broken_open
        assert client.get('/v1/objects/' + failing, headers=a.headers).json() == {'error': 'server'}
        harness.clock.advance(36 * DAY_MS)
        assert client.delete('/v1/objects/' + db_key(), headers=a.headers).status_code == 204
    text = server_log(caplog)
    assert 'request failed: PermissionError' in text
    for secret in (a.token, a.account_id, a.session_id, db_key(), failing, sha(data), h, '127.0.0.1', 'testclient'):
        assert secret not in text, secret


def test_config_needs_a_data_dir_and_hides_it():
    with pytest.raises(SystemExit):
        Config.from_env({})
    with pytest.raises(SystemExit):
        Config.from_env({'RECAP_DATA_DIR': ''})
    config = Config.from_env({'RECAP_DATA_DIR': '/nowhere/data'})
    assert (config.host, config.port) == ('127.0.0.1', 8850)
    assert (config.apple_audience, config.passkey_rp_id, config.apple_team_id) == ('com.example.recap', 'localhost', '')
    assert config.database_path == Path('/nowhere/data/recap-server.sqlite')
    assert config.objects_dir == Path('/nowhere/data/objects')
    assert 'nowhere' not in repr(config)
    assert Config.from_env({'RECAP_DATA_DIR': 'd', 'RECAP_HOST': '0.0.0.0', 'RECAP_PORT': '9000'}).port == 9000
    configured = Config.from_env({
        'RECAP_DATA_DIR': 'd', 'RECAP_PASSKEY_RP_ID': 'recap.example', 'RECAP_APPLE_TEAM_ID': 'TESTTEAM',
        'RECAP_APPLE_AUDIENCE': 'com.example.custom',
        'RECAP_APPLE_KEY_ID': 'TESTKEY', 'RECAP_APPLE_PRIVATE_KEY_FILE': 'test.p8',
        'RECAP_SERVER_KEYS_FILE': 'server.json', 'RECAP_MIRROR_KEY_FILE': 'mirror.key',
        'RECAP_OAUTH_ISSUER': 'https://recap.example', 'RECAP_APPLE_WEB_SERVICES_ID': 'test.web',
    })
    assert (configured.apple_audience, configured.passkey_rp_id, configured.apple_team_id, configured.apple_key_id) == (
        'com.example.custom', 'recap.example', 'TESTTEAM', 'TESTKEY')
    assert configured.apple_private_key_file == Path('test.p8')
    assert configured.server_keys_file == Path('server.json')
    assert configured.mirror_key_path == Path('mirror.key')
    assert (configured.oauth_issuer, configured.apple_web_services_id) == ('https://recap.example', 'test.web')
    with pytest.raises(SystemExit):
        Config.from_env({'RECAP_DATA_DIR': 'd', 'RECAP_PORT': 'eighty'})


def test_serve_runs_one_worker_with_no_access_log(harness, monkeypatch):
    seen = {}
    monkeypatch.setenv('RECAP_DATA_DIR', str(harness.data_dir))
    monkeypatch.delenv('RECAP_HOST', raising=False)
    monkeypatch.delenv('RECAP_PORT', raising=False)
    import uvicorn
    monkeypatch.setattr(uvicorn, 'run', lambda app, **kwargs: seen.update(kwargs))
    cli.main(['serve'])
    assert seen == {'host': '127.0.0.1', 'port': 8850, 'access_log': False, 'workers': 1,
                    'proxy_headers': True, 'forwarded_allow_ips': '172.30.0.1'}


def test_the_commands_refuse_without_a_data_dir(monkeypatch, tmp_path):
    monkeypatch.delenv('RECAP_DATA_DIR', raising=False)
    for command in ('serve', 'migrate', 'rotate-epoch'):
        with pytest.raises(SystemExit):
            cli.main([command])
    monkeypatch.setenv('RECAP_DATA_DIR', str(tmp_path / 'missing'))
    with pytest.raises(SystemExit):
        cli.main(['migrate'])
    assert not (tmp_path / 'missing').exists()


def test_pending_migrations_lists_what_migrate_would_apply_and_changes_nothing(monkeypatch, tmp_path, capsys):
    monkeypatch.setenv('RECAP_DATA_DIR', str(tmp_path))
    with pytest.raises(SystemExit):
        cli.main(['pending-migrations'])  # no database: never creates one
    assert not any(tmp_path.glob('*.sqlite'))
    cli.main(['migrate'])
    capsys.readouterr()
    cli.main(['pending-migrations'])
    assert capsys.readouterr().out.strip() == 'Pending: none'


def test_no_test_touches_srv_or_etc_and_service_names_are_only_configured():
    """SV4 configures the fixed relying party/team and Apple's token/revoke URLs; routes use these settings."""
    srv, etc = '/' + 'srv', '/' + 'etc'
    for source in sorted(Path(__file__).parent.glob('*.py')):
        text = source.read_text()
        assert srv not in text and etc not in text, source.name
    scheme = 'https' + '://'
    allowed = {scheme + 'appleid.apple.com', scheme + 'appleid.apple.com/auth/keys',
               scheme + 'appleid.cdn-apple.com/appleauth/static/jsapi/appleid/1/en_us/appleid.auth.js',
               scheme + 'claude.ai', scheme + 'claude.com',
               scheme + 'www.cursor.com', scheme + 'www.cursor.com/agents/mcp/oauth/callback',
               scheme + 'api.push.apple.com', scheme + 'api.sandbox.push.apple.com',
               scheme + 'appleid.apple.com/auth/token', scheme + 'appleid.apple.com/auth/revoke',
               scheme + 'api.anthropic.com/v1/messages', scheme + 'api.anthropic.com/v1/messages/batches',
               scheme + 'api.openai.com/v1/responses',
               scheme + 'generativelanguage.googleapis.com/v1beta/openai/chat/completions',
               scheme + 'api.x.ai/v1/responses', scheme + 'openrouter.ai/api/v1/chat/completions'}
    url = re.compile(re.escape(scheme) + r"""[^\s'"`)>]*""")
    for source in sorted(PACKAGE.rglob('*')):
        if source.is_file() and source.suffix in ('.py', '.sql'):
            text = source.read_text().lower()
            if source == PACKAGE / 'privacy.py':
                # The listing's support link is page copy, not a configured service endpoint.
                contact = 'support@kinglollipop.com'
                text = text.replace(f'<a href="mailto:{contact}">{contact}</a>', '')
            assert 'king' + 'lollipop' not in text, source.name
            assert not [private for private in PRIVATE_STRINGS if private in text], source.name
            if source.name == 'config.py':
                assert set(url.findall(text)) == allowed, source.name
            else:
                assert not url.findall(text.replace("f'https://{config.passkey_rp_id}'", '')), source.name


def test_only_designated_modules_write_registry_and_events():
    for source in sorted(PACKAGE.rglob('*.py')):
        text = source.read_text()
        if source.name != 'events.py':
            assert 'INSERT INTO account_event' not in text, source.name
            assert 'UPDATE session SET events_seen' not in text, source.name
        if source.name != 'registry.py':
            assert not re.search(r'\b(?:INSERT\s+INTO|UPDATE|DELETE\s+FROM)\s+'
                                 r'(?:key_registry|key_wrap|recovery_code|key_link)\b', text, re.I), source.name
