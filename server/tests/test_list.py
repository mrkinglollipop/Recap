"""GET /v1/objects?prefix=&after=&limit=&order= (addendum 4.2, decision 12)."""
import pytest

from conftest import journal_key, put


def _keys(response):
    return [item['key'] for item in response.json()['items']]


@pytest.fixture
def stocked(harness, client):
    a = harness.account()
    keys = [journal_key(n) for n in range(1, 8)] + ['meta/profile.rcp', 'meta/stores/20260110T010000Z.rcs']
    for key in keys:
        assert put(client, a, key, key.encode()).status_code == 201
    return a, sorted(keys)


def test_everything_in_key_order_with_size_and_hash(client, stocked):
    a, keys = stocked
    body = client.get('/v1/objects', headers=a.headers).json()
    assert [i['key'] for i in body['items']] == keys and body['next'] is None
    first = body['items'][0]
    assert set(first) == {'key', 'size', 'sha256'} and first['size'] == len(first['key'])


def test_paging_ascending(client, stocked):
    a, keys = stocked
    seen, after = [], None
    while True:
        params = {'limit': 3, **({'after': after} if after else {})}
        page = client.get('/v1/objects', params=params, headers=a.headers).json()
        seen += [i['key'] for i in page['items']]
        after = page['next']
        if after is None:
            break
        assert after == seen[-1]
    assert seen == keys


def test_paging_descending_after_means_below(client, stocked):
    a, keys = stocked
    journal = [k for k in keys if k.startswith('journal/')]
    page = client.get('/v1/objects', params={'prefix': 'journal/', 'order': 'desc', 'limit': 2}, headers=a.headers)
    assert _keys(page) == journal[::-1][:2] and page.json()['next'] == journal[-2]
    page = client.get('/v1/objects', params={'prefix': 'journal/', 'order': 'desc', 'after': journal[-2]},
                      headers=a.headers)
    assert _keys(page) == journal[::-1][2:] and page.json()['next'] is None


def test_after_is_exclusive_and_limit_exact(client, stocked):
    a, keys = stocked
    page = client.get('/v1/objects', params={'after': keys[2], 'limit': len(keys) - 3}, headers=a.headers).json()
    assert [i['key'] for i in page['items']] == keys[3:] and page['next'] is None


def test_a_prefix_is_text_not_a_pattern(client, stocked):
    a, keys = stocked
    for prefix in ('db/%', 'db/_', '%', '_', 'journal/%', 'meta/_tores', '*', 'meta/*'):
        page = client.get('/v1/objects', params={'prefix': prefix}, headers=a.headers)
        assert page.json() == {'items': [], 'next': None}, prefix
    assert _keys(client.get('/v1/objects', params={'prefix': 'meta/'}, headers=a.headers)) == [
        k for k in keys if k.startswith('meta/')]


def test_never_another_accounts_keys(harness, client, stocked):
    a, keys = stocked
    b = harness.account()
    put(client, b, journal_key(99), b'b')
    assert _keys(client.get('/v1/objects', headers=b.headers)) == [journal_key(99)]
    assert journal_key(99) not in _keys(client.get('/v1/objects', headers=a.headers))


@pytest.mark.parametrize('params,fields', [
    ({'limit': '0'}, ['limit']), ({'limit': '1001'}, ['limit']), ({'limit': 'ten'}, ['limit']),
    ({'limit': '-1'}, ['limit']), ({'limit': '١٠'}, ['limit']), ({'limit': ''}, ['limit']),
    ({'order': 'up'}, ['order']), ({'order': 'DESC'}, ['order']),
    ({'prefix': 'p' * 201}, ['prefix']), ({'after': 'a' * 201}, ['after']),
    ([('limit', '1'), ('limit', '2')], ['limit']),
])
def test_bad_parameters_are_422_after_auth(harness, client, params, fields):
    a = harness.account()
    response = client.get('/v1/objects', params=params, headers=a.headers)
    assert response.status_code == 422 and response.json() == {'error': 'invalid', 'fields': fields}
    response = client.get('/v1/objects', params=params)
    assert response.status_code == 401 and response.json() == {'error': 'signed-out'}


def test_limits_at_the_edges(harness, client):
    a = harness.account()
    for limit in ('1', '1000'):
        assert client.get('/v1/objects', params={'limit': limit}, headers=a.headers).status_code == 200
    long = 'p' * 200
    assert client.get('/v1/objects', params={'prefix': long, 'after': long}, headers=a.headers).status_code == 200
