"""Account isolation (addendum 4.2, decision 10): the account is the session's; another account's object answers byte
for byte as a missing one does."""
from conftest import db_key, journal_key, put, sha

B_KEY = journal_key(7)
NOBODY = journal_key(9)


def _same(one, other):
    """Status, body and headers equal, apart from `date`."""
    def headers(r):
        return {k: v for k, v in r.headers.items() if k.lower() != 'date'}
    assert (one.status_code, one.content, headers(one)) == (other.status_code, other.content, headers(other))


def test_another_accounts_object_is_a_missing_one(harness, client):
    a, b = harness.account(), harness.account()
    b_bytes = b'B private ciphertext'
    assert put(client, b, B_KEY, b_bytes).status_code == 201
    assert put(client, b, db_key(), b'B snapshot').status_code == 201
    for method in ('GET', 'HEAD', 'DELETE'):
        theirs = client.request(method, '/v1/objects/' + B_KEY, headers=a.headers)
        missing = client.request(method, '/v1/objects/' + NOBODY, headers=a.headers)
        assert theirs.status_code == 404, method
        _same(theirs, missing)
        if method != 'HEAD':
            assert theirs.json() == {'error': 'not-found'}
    # HEAD sends exactly the headers a GET 404 would, with no body.
    head = client.head('/v1/objects/' + B_KEY, headers=a.headers)
    get = client.get('/v1/objects/' + B_KEY, headers=a.headers)
    assert head.content == b'' and get.content == b'{"error":"not-found"}'
    assert {k: v for k, v in head.headers.items() if k != 'date'} == {k: v for k, v in get.headers.items() if k != 'date'}
    # The same for a snapshot that the lock would let B delete: A's DELETE is still a missing key.
    harness.clock.advance(36 * 86400000)
    _same(client.delete('/v1/objects/' + db_key(), headers=a.headers),
          client.delete('/v1/objects/' + db_key(2), headers=a.headers))
    assert client.get('/v1/objects/' + B_KEY, headers=b.headers).content == b_bytes


def test_list_never_shows_another_accounts_keys(harness, client):
    a, b = harness.account(), harness.account()
    put(client, a, journal_key(1), b'a')
    put(client, b, journal_key(2), b'b')
    put(client, b, 'meta/profile.rcp', b'b meta')
    listed = client.get('/v1/objects', headers=a.headers).json()
    assert [i['key'] for i in listed['items']] == [journal_key(1)]
    only_b = client.get('/v1/objects', params={'prefix': 'meta/'}, headers=a.headers)
    nobody = client.get('/v1/objects', params={'prefix': 'meta/stores/'}, headers=a.headers)
    assert only_b.json() == {'items': [], 'next': None}
    _same(only_b, nobody)


def test_putting_a_key_another_account_holds_makes_your_own(harness, client):
    a, b = harness.account(), harness.account()
    b_bytes, a_bytes = b'B bytes', b'A bytes, different'
    assert put(client, b, B_KEY, b_bytes).status_code == 201
    assert put(client, a, B_KEY, a_bytes).status_code == 201
    assert client.get('/v1/objects/' + B_KEY, headers=a.headers).content == a_bytes
    assert client.get('/v1/objects/' + B_KEY, headers=b.headers).content == b_bytes
    assert harness.path_of(b, B_KEY).read_bytes() == b_bytes
    assert harness.path_of(a, B_KEY).read_bytes() == a_bytes
    assert harness.path_of(a, B_KEY) != harness.path_of(b, B_KEY)
    assert sorted(harness.rows('SELECT account_id, sha256 FROM object')) == sorted(
        [(a.account_id, sha(a_bytes)), (b.account_id, sha(b_bytes))])


def test_no_header_query_or_body_can_choose_the_account(harness, client):
    a, b = harness.account(), harness.account()
    put(client, b, B_KEY, b'B bytes')
    tricks = {'X-Recap-Account': b.account_id, 'X-Account-Id': b.account_id, 'X-Recap-Session': b.session_id}
    response = client.get('/v1/objects/' + B_KEY, params={'account': b.account_id, 'accountId': b.account_id},
                          headers={**a.headers, **tricks})
    assert response.status_code == 404
    listed = client.get('/v1/objects', params={'account': b.account_id}, headers={**a.headers, **tricks})
    assert listed.json() == {'items': [], 'next': None}
