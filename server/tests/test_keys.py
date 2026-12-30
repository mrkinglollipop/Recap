"""Allowed key shapes (addendum 4.2, decision 4): refused on PUT, HEAD, GET and DELETE alike, before any row lookup."""
import httpx
import pytest

from conftest import KEY_ID, db_key, journal_key, put, sha
from recap_server.objects import kind_of

GOOD = [journal_key(), db_key(), 'meta/profile.rcp', 'meta/keycheck-2.rcp', 'meta/stores/20260110T010000Z.rcs']
# As they appear in a URL path. uvicorn and TestClient both percent-decode the path before the app sees it.
BAD_PATHS = {
    'audio': 'audio/2026/01/10/20260110T010000Z-0b5c.rca',
    'audio-profile': 'audio/profile.rcp',
    'dot-dot': 'journal/2026/01/%2E%2E/20260110T010000Z-1-1.rcj',
    'double-encoded-slash': 'journal%252F2026/01/10/20260110T010000Z-1-1.rcj',
    'trailing-newline': journal_key() + '%0A',
    'arabic-indic-digits': 'journal/%D9%A2%D9%A0%D9%A2%D9%A6/01/10/20260110T010000Z-1-1.rcj',
    'uppercase-migration': 'db/2026/01/20260110T010000Z-Accounts.rcdb',
    'wrong-extension': 'journal/2026/01/10/20260110T010000Z-1-1.rcdb',
    'meta-other': 'meta/other.rcp',
    'leading-slash': '/' + journal_key(),
    'empty': '',
    'over-200': 'journal/2026/01/10/20260110T010000Z-1-' + '1' * 200 + '.rcj',
}


def test_the_five_shapes_and_their_kinds():
    assert [kind_of(k) for k in GOOD] == ['journal', 'db', 'meta', 'meta', 'meta']


def test_200_characters_is_the_limit():
    key = 'journal/2026/01/10/20260110T010000Z-1-' + '1' * (200 - 42) + '.rcj'
    assert len(key) == 200 and kind_of(key) == 'journal'
    with pytest.raises(Exception):
        kind_of(key[:-4] + '1.rcj')


def test_bad_keys_are_422_on_every_method(harness, live):
    """Through real uvicorn, which percent-decodes the path once, as production does. (TestClient decodes it twice, so
    `%252F` would arrive there as a slash.)"""
    a = harness.account()
    data = b'x'
    headers = {**a.headers, 'If-None-Match': '*', 'X-Recap-SHA256': sha(data), 'X-Recap-Key-Id': KEY_ID}
    with httpx.Client(base_url=live.url) as http:
        for name, key in sorted(BAD_PATHS.items()):
            path = '/v1/objects/' + key
            for response in (http.put(path, content=data, headers=headers), http.get(path, headers=a.headers),
                             http.delete(path, headers=a.headers)):
                assert response.status_code == 422, (name, response.request.method, response.text)
                assert response.json() == {'error': 'bad-key'}
            head = http.head(path, headers=a.headers)
            assert head.status_code == 422 and head.content == b'', name
    assert harness.rows('SELECT count(*) FROM object') == [(0,)]
    assert harness.object_files() == []


def test_a_trailing_newline_is_not_dropped_by_routing(harness, client):
    """Starlette's `path` convertor would hand the route the key without its newline."""
    a = harness.account()
    response = put(client, a, journal_key() + '%0A', b'x')
    assert response.status_code == 422 and response.json() == {'error': 'bad-key'}
    response = put(client, a, journal_key() + '%0Ajournal', b'x')
    assert response.status_code == 422 and response.json() == {'error': 'bad-key'}


def test_a_bad_key_needs_a_session_first(harness, client):
    response = client.get('/v1/objects/audio/profile.rcp')
    assert response.status_code == 401 and response.json() == {'error': 'signed-out'}


def test_slashes_sent_as_percent_2f_are_that_key(harness, client):
    a = harness.account()
    data = b'meta'
    response = put(client, a, 'meta%2Fstores%2F20260110T010000Z.rcs', data)
    assert response.status_code == 201, response.text
    assert harness.rows('SELECT key FROM object') == [('meta/stores/20260110T010000Z.rcs',)]
    assert client.get('/v1/objects/meta/stores/20260110T010000Z.rcs', headers=a.headers).content == data
