"""Opaque inputs stay out of logs; strict small JSON and max-size wraps fit the unchanged 4 KiB cap."""
import json
import logging

import pytest

from conftest import Harness, server_log
from registry_helpers import fresh_body, link_body, new_key, recovery, register, state, wrap_body
from test_link_apple import link_body as apple_body


def test_every_new_route_and_refusals_log_no_values(tmp_path, caplog):
    h = Harness(tmp_path)
    a = h.account(method='passkey')
    b = h.session(a)
    sub = 'private-apple-sub-72'
    secret_values = [a.token, a.account_id, a.session_id, a.key_id, b.token, b.session_id, sub, '127.0.0.1', 'testclient']
    with caplog.at_level(logging.DEBUG), h.client() as client:
        assert client.get('/v1/me/sessions', headers=a.headers).status_code == 200
        assert client.get('/v1/me/keys', headers=a.headers).status_code == 200
        assert register(client, a, a.key_id).status_code == 200
        assert register(client, b).json() == {'error': 'not-writer'}
        assert register(client, a).json() == {'error': 'conflict'}
        assert client.get('/v1/me/recovery', headers=a.headers).status_code == 200
        body = wrap_body()
        secret_values += [body['codeId'], body['wrap'], body['opId']]
        assert recovery(client, a, body).status_code == 200
        body = wrap_body(1)
        secret_values += [body['codeId'], body['wrap'], body['opId']]
        assert recovery(client, b, body).status_code == 200
        fresh = fresh_body(a.key_id, 2)
        secret_values += [fresh['keyId'], fresh['codeId'], fresh['wrap'], fresh['opId']]
        assert client.post('/v1/me/keys/fresh', headers=b.headers, json=fresh).status_code == 200
        link = link_body(a.key_id, fresh['keyId'])
        secret_values += [link['link']]
        assert client.put('/v1/me/keys/links', headers=a.headers, json=link).status_code == 200
        body = apple_body(client, h, a, sub=sub)
        secret_values += [body['nonce'], body['identityToken']]
        assert client.post('/v1/me/apple', headers=a.headers, json=body).status_code == 204
        assert client.post('/v1/me/apple', headers=b.headers,
                           json=apple_body(client, h, b, sub='different-sub')).json() == {'error': 'already-linked'}
        assert client.post('/v1/me/writer', headers=b.headers).status_code == 204
        assert client.get('/v1/me', headers=a.headers).status_code == 200
        assert client.post('/v1/me/events/ack', headers=a.headers, json={'upTo': 10**20}).status_code == 204
        assert client.delete('/v1/me/sessions/' + new_key(), headers=b.headers).status_code == 404
        assert client.delete('/v1/me/sessions/' + a.session_id, headers=b.headers).status_code == 204
        assert client.delete('/v1/me/sessions/current', headers=b.headers).status_code == 204
        assert client.get('/v1/me/sessions', headers=b.headers).status_code == 401
    log = server_log(caplog)
    for value in secret_values:
        assert value not in log


@pytest.mark.parametrize('route', ['recovery', 'fresh', 'link', 'apple'])
def test_maximum_bodies_fit_body_limit(harness, client, route):
    a = harness.account()
    if route == 'recovery':
        body = wrap_body(size=1024)
        method, path = 'PUT', '/v1/me/recovery'
        headers = {**a.headers, 'X-Recap-Key-Id': a.key_id}
    elif route == 'fresh':
        body = fresh_body(a.key_id, wrap=wrap_body(size=1024)['wrap'])
        method, path, headers = 'POST', '/v1/me/keys/fresh', a.headers
    elif route == 'link':
        newer = new_key()
        assert client.post('/v1/me/keys/fresh', headers=a.headers,
                           json=fresh_body(a.key_id, keyId=newer)).status_code == 200
        body = link_body(a.key_id, newer, size=1024)
        method, path, headers = 'PUT', '/v1/me/keys/links', a.headers
    else:
        body = apple_body(client, harness, a)
        body.update(identityToken='x' * 2048, user='y' * 255)
        method, path, headers = 'POST', '/v1/me/apple', a.headers
    assert len(json.dumps(body).encode()) <= harness.config.small_body
    response = client.request(method, path, headers=headers, json=body)
    assert response.status_code == (403 if route == 'apple' else 200), response.text


@pytest.mark.parametrize('method,path', [('POST', '/v1/me/keys'), ('POST', '/v1/me/keys/fresh'),
    ('PUT', '/v1/me/recovery'), ('PUT', '/v1/me/keys/links'), ('POST', '/v1/me/apple'), ('POST', '/v1/me/events/ack')])
def test_five_kib_bodies_are_413(harness, client, method, path):
    a = harness.account()
    before = state(harness)
    response = client.request(method, path, headers=a.headers, content=b'x' * (5 * 1024))
    assert response.status_code == 413 and response.json() == {'error': 'too-large'}
    assert state(harness) == before


@pytest.mark.parametrize('raw', [b'{', b'[]', b'null', b'NaN', b'{"keyId":"a","keyId":"b"}',
    b'{"keyId":NaN}', b'\xff', b'{"x":Infinity}'])
@pytest.mark.parametrize('method,path', [('POST', '/v1/me/keys'), ('POST', '/v1/me/keys/fresh'),
    ('PUT', '/v1/me/keys/links'), ('PUT', '/v1/me/recovery'), ('POST', '/v1/me/events/ack'), ('POST', '/v1/me/apple')])
def test_all_new_json_routes_parse_strictly(harness, client, raw, method, path):
    a = harness.account()
    headers = {**a.headers, 'X-Recap-Key-Id': a.key_id}
    before = state(harness)
    response = client.request(method, path, headers=headers, content=raw)
    assert response.status_code == 422 and response.json() == {'error': 'invalid', 'fields': ['body']}
    assert state(harness) == before and harness.apple.fetches == 0


def test_link_apple_unknown_fields_refused_before_fetch(harness, client):
    a = harness.account()
    body = apple_body(client, harness, a)
    response = client.post('/v1/me/apple', headers=a.headers, json={**body, 'extra': 1})
    assert response.status_code == 422 and response.json() == {'error': 'invalid', 'fields': ['extra']}
    assert harness.apple.fetches == 0
