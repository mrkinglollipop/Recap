"""Exercise the documented self-hosting setup using only public deployment files."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import time

import httpx
import pytest

from apple_fakes import sign_in
from conftest import free_port, put_headers
from recap_server.config import Config

DEPLOY = Path(__file__).resolve().parents[2] / 'deploy'


def test_server_key_generator_creates_0400_and_refuses_overwrite(tmp_path):
    path = tmp_path / 'server_keys.json'
    args = [sys.executable, str(DEPLOY / 'server-keygen.py'), str(path)]
    first = subprocess.run(args, check=True, capture_output=True, timeout=10)
    original = path.read_bytes()
    assert path.stat().st_mode & 0o777 == 0o400
    assert json.loads(original)['active'] == 'v1'
    second = subprocess.run(args, capture_output=True, timeout=10)
    assert second.returncode != 0 and path.read_bytes() == original
    assert b'Server keyring created' in first.stdout


def test_caddy_routes_real_server_smoke(harness, live, tmp_path):
    if not shutil.which('caddy'):
        pytest.skip('Caddy required for reverse-proxy rehearsal')
    port = free_port()
    config = tmp_path / 'Caddyfile'
    # Import the actual route snippet. Loopback HTTP avoids DNS, certificates and
    # the global Caddy admin socket; the production site itself is not started.
    env = dict(os.environ, RECAP_UPSTREAM=f'127.0.0.1:{live.port}')
    # The production site would bind 443; use only its verbatim snippet, rendered with neutral test values.
    from test_caddy_template import render_caddy_template
    text = render_caddy_template((DEPLOY / 'recap.caddy.template').read_text(), {
        'RECAP_PUBLIC_HOST': 'recap.example.com',
        'RECAP_APPLE_APP_ID': 'TEAMID1234.com.example.recap',
    })
    config.write_text('{\n admin off\n auto_https off\n}\n' + text[:text.index('\nrecap.example.com {')] +
                      f'\nhttp://:{port} {{\n bind 127.0.0.1\n import recap_routes\n}}\n')
    with (tmp_path / 'caddy.log').open('wb') as log:
        process = subprocess.Popen(['caddy', 'run', '--config', str(config), '--adapter', 'caddyfile'],
                                   env=env, stdout=log, stderr=log)
        try:
            with httpx.Client(base_url=f'http://127.0.0.1:{port}', timeout=10) as http:
                deadline = time.monotonic() + 10
                while True:
                    try:
                        assert http.get('/v1/health').status_code == 200
                        break
                    except httpx.ConnectError:
                        assert process.poll() is None, (tmp_path / 'caddy.log').read_text()
                        assert time.monotonic() < deadline
                        time.sleep(0.05)
                signed = sign_in(http, harness)
                headers = {'Authorization': 'Bearer ' + signed['token']}
                me = http.get('/v1/me', headers=headers)
                assert me.status_code == 200 and me.json()['writer'] is True
                person = type('P', (), {'headers': headers, 'key_id': '01' * 16})()
                assert http.post('/v1/me/keys', headers=headers, json={'keyId': person.key_id}).status_code == 200
                data = b'x' * (1024 * 1024 + 1)
                key = 'db/2026/01/20260110T010000Z-proxy.rcdb'
                response = http.put('/v1/objects/' + key, headers=put_headers(person, data), content=data)
                assert response.status_code == 201
                head = http.head('/v1/objects/' + key, headers=headers)
                assert head.status_code == 200 and int(head.headers['content-length']) == len(data)
                assert http.get('/v1/objects/' + key, headers=headers).content == data
                assert http.get('/v1/objects', headers=headers).status_code == 200
                assert http.delete('/v1/objects/' + key, headers=headers).status_code == 409
                # Cover both the app's smaller cap and the proxy's own cap. Reading
                # each complete response must succeed, even on the reused connection.
                for rejected in (b'x' * (harness.config.small_body + 1), data):
                    denied = http.post('/v1/auth/apple', content=rejected)
                    assert denied.status_code == 413
                    # The app's own cap answers with its JSON; the proxy's cap is Caddy's reply, whose body differs
                    # between Caddy versions (2.11.7 passes the app's through, 2.11.9 sends none). The status is the contract.
                    if len(rejected) <= harness.config.small_body + 1:
                        assert denied.json() == {'error': 'too-large'}
                    assert len(denied.content) == int(denied.headers['content-length'])
                # Real connector paths through the actual Caddy snippet; all loopback.
                for path in ['/.well-known/oauth-authorization-server',
                             '/.well-known/oauth-protected-resource',
                             '/.well-known/oauth-protected-resource/mcp']:
                    assert http.get(path).status_code == 200
                assert http.post('/oauth/register', json={
                    'redirect_uris': ['http://localhost/callback']}).status_code == 201
                mcp = http.post('/mcp', json={}, headers={'Host': 'localhost:8850'})
                assert mcp.status_code == 401
                assert 'resource_metadata=' in mcp.headers['www-authenticate']
                # 1 MiB mirror PUTs and 4 MiB audio pass; unrelated routes retain 1 MB.
                from test_mirror import conversation
                body = conversation(gist='')
                encoded = json.dumps(body).encode()
                body['gist'] = 'x' * (1024 * 1024 - len(encoded))
                mirrored = http.put('/v1/mirror/conversations/proxy', headers=headers, content=json.dumps(body).encode())
                assert mirrored.status_code == 204, mirrored.text
                from test_mirror_audio import manifest
                meta = manifest(chunk_count=1, duration_ms=1000)
                audio = '/v1/mirror/conversations/proxy/audio'
                assert http.post(audio, headers=headers, json=meta).status_code == 200
                segment = http.put(audio + '/chunks/0', headers={**headers, 'x-upload-id': meta['upload_id'],
                    'x-start-ms': '0', 'x-end-ms': '1000'}, content=b'x' * (4 * 1024 * 1024))
                assert segment.status_code == 200, segment.text
                # MCP's application cap is 1 MiB + 16 KiB; a body just over it
                # reaches the application (JSON error response), rather than proxy 1 MB.
                # The app may answer before it has read the whole body, and a proxy then resets the connection instead of
                # relaying the 413 (Caddy 2.11.9 does, 2.11.7 relays): both mean the oversized body was refused.
                try:
                    oversized = http.post('/mcp', headers={'Host': 'localhost:8850'}, content=b'x' * (1024 * 1024 + 16 * 1024 + 1))
                    assert oversized.status_code == 413 and oversized.json() == {'error': 'too-large'}
                except httpx.TransportError:
                    pass
                aasa = http.get('/.well-known/apple-app-site-association')
                assert aasa.status_code == 200 and aasa.json() == {
                    'webcredentials': {'apps': ['TEAMID1234.com.example.recap']}}
                assert aasa.headers['content-type'] == 'application/json'
                assert http.get('/robots.txt').status_code == 200
                for path in ['/unknown', '/mcp/extra', '/.well-known/apple-app-site-association/extra']:
                    assert http.get(path).status_code == 404
        finally:
            process.terminate()
            process.wait(timeout=10)


def test_deployed_mirror_key_lives_on_the_secrets_mount_with_the_data_volume_as_fallback(tmp_path):
    from recap_server import mirror
    # Stage 0.2: the shipped settings select the read-only secrets mount, and the old data-volume copy as fallback.
    compose = (DEPLOY / 'compose.yaml').read_text()
    data_dir = compose.split('RECAP_DATA_DIR: ', 1)[1].splitlines()[0].strip()
    secrets_mount = compose.split('target: /run/recap-secrets', 1)[1].split('- type: bind')[0]
    assert 'read_only: true' in secrets_mount
    expected = '/run/recap-secrets/mirror.key'
    assert f'RECAP_MIRROR_KEY_FILE: ${{RECAP_MIRROR_KEY_FILE:-{expected}}}' in compose
    assert f'RECAP_MIRROR_KEY_LEGACY_FILE: {data_dir}/mirror.key' in compose
    assert f'RECAP_MIRROR_KEY_FILE={expected}' in (DEPLOY / 'recap.env.example').read_text()
    data_mount = compose.split('volumes:', 1)[1].split('ports:', 1)[0].split('- type: bind')[1]
    assert f'target: {data_dir}' in data_mount and 'read_only: true' not in data_mount
    config = Config.from_env({'RECAP_DATA_DIR': str(tmp_path)})
    assert config.mirror_key_path == tmp_path / 'mirror.key'
    cipher = mirror.ensure_key(config)
    sealed = cipher.encrypt(b'mirror survives restart')
    mirror._KEYS.clear()  # a restart
    assert mirror.ensure_key(config).decrypt(sealed) == b'mirror survives restart'
    assert config.mirror_key_path.stat().st_mode & 0o777 == 0o600


def _service_environment(env):
    """The API service's container environment as Compose builds it: each `${NAME:-default}` read from `env`."""
    import re
    compose = (DEPLOY / 'compose.yaml').read_text()
    block = compose.split('\n  service:', 1)[1].split('\n    environment:', 1)[1].split('\n    volumes:', 1)[0]
    out = {}
    for line in block.splitlines():
        match = re.fullmatch(r'\s+(RECAP_[A-Z0-9_]+): (.*)', line)
        if match:
            out[match[1]] = re.sub(r'\$\{([A-Z0-9_]+):-([^}]*)\}', lambda m: env.get(m[1]) or m[2], match[2])
    return out


def test_the_api_container_receives_the_processing_switches_off_by_default_and_on_when_set(tmp_path):
    # recap-deploy passes recap.env only to Compose's interpolation; a setting reaches the container only when the
    # service's environment names it.
    off = Config.from_env({**_service_environment({}), 'RECAP_DATA_DIR': str(tmp_path)})
    assert off.processing_master_key_file is None and off.mirror_account_keys is False
    on = Config.from_env({**_service_environment({
        'RECAP_PROCESSING_MASTER_KEY_FILE': '/run/recap-secrets/processing_master.key',
        'RECAP_MIRROR_ACCOUNT_KEYS': 'on'}), 'RECAP_DATA_DIR': str(tmp_path)})
    assert on.processing_master_key_file == Path('/run/recap-secrets/processing_master.key')
    assert on.mirror_account_keys is True
