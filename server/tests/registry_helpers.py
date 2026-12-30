"""Shared SV3 fixtures using production routes and SQLite, with loopback-only concurrency."""
import base64
import secrets
import threading
import uuid

import httpx

from conftest import LiveServer


def new_key():
    return secrets.token_hex(16)


def register(client, person, key_id=None, **fields):
    return client.post('/v1/me/keys', headers=person.headers, json={'keyId': key_id or new_key(), **fields})


def wrap_body(revision=0, *, size=60, **changes):
    return {'codeId': new_key(), 'wrap': base64.b64encode(secrets.token_bytes(size)).decode(),
            'expectedRevision': revision, 'opId': str(uuid.uuid4()), **changes}


def fresh_body(current, revision=0, **changes):
    return {'keyId': new_key(), 'after': current, **wrap_body(revision), **changes}


def link_body(older, newer, *, size=60):
    return {'olderKeyId': older, 'newerKeyId': newer, 'link': base64.b64encode(secrets.token_bytes(size)).decode()}


def recovery(client, person, body, key_id=None):
    return client.put('/v1/me/recovery', headers={**person.headers, 'X-Recap-Key-Id': key_id or person.key_id}, json=body)


def keys(client, person):
    response = client.get('/v1/me/keys', headers=person.headers)
    assert response.status_code == 200, response.text
    return response.json()


def state(harness):
    """All mutation targets, excluding only authentication's committed last-used time."""
    tables = ('account', 'apple_identity', 'writer', 'account_event', 'key_registry', 'key_wrap', 'key_link',
              'recovery_code', 'object')
    result = {t: harness.rows(f'SELECT * FROM {t} ORDER BY rowid') for t in tables}
    result['session'] = harness.rows('SELECT id, account_id, token_hash, device_label, method, created_at, '
                                    'ended_at, proved_at, events_seen FROM session ORDER BY id')
    return result


def simultaneous(harness, requests):
    """Separate connections to real uvicorn, released together. Errors in threads reach the assertion."""
    with LiveServer(harness.app) as server:
        barrier = threading.Barrier(len(requests))
        answers = [None] * len(requests)
        failures = []

        def go(i):
            try:
                with httpx.Client(base_url=server.url, timeout=30) as http:
                    barrier.wait(timeout=10)
                    method, path, kwargs = requests[i]
                    answers[i] = http.request(method, path, **kwargs)
            except BaseException as error:
                failures.append(type(error).__name__)
        threads = [threading.Thread(target=go, args=(i,)) for i in range(len(requests))]
        for thread in threads:
            thread.start()
        for thread in threads:
            thread.join(timeout=40)
        assert not any(thread.is_alive() for thread in threads)
        assert not failures, failures
        return answers
