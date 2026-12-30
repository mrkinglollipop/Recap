"""PUT /v1/objects/{key} (addendum 4.1, 4.2; decisions 3, 5, 6, 7): no overwrite, the digest, the caps, the headers,
the body's streaming, the quota and the floor, the in-flight count, and the order of the file steps."""
import asyncio
import hashlib
import socket
import threading
import time

import httpx
import pytest

from conftest import KEY_ID, Harness, asgi_client, footprint, db_key, journal_key, put, put_headers, run, sha


def _clean(harness):
    """No temp file anywhere."""
    assert harness.temp_files() == []


async def _chunks(pieces, between=None):
    for piece in pieces:
        if between is not None:
            await between(piece)
        yield piece


# -- No overwrite. -----------------------------------------------------------------------------------------------------

def test_a_second_put_is_412_with_the_same_or_different_bytes(harness, client):
    a = harness.account()
    first = b'first upload'
    assert put(client, a, journal_key(), first).status_code == 201
    for again in (first, b'different bytes'):
        response = put(client, a, journal_key(), again)
        assert response.status_code == 412 and response.json() == {'error': 'exists'}
        assert response.headers['connection'] == 'close'
    assert harness.path_of(a, journal_key()).read_bytes() == first
    assert harness.rows('SELECT sha256 FROM object') == [(sha(first),)]
    _clean(harness)
    # The phone's "done" (addendum 6): a 412 followed by a HEAD whose size and hash match.
    head = client.head('/v1/objects/' + journal_key(), headers=a.headers)
    assert (int(head.headers['content-length']), head.headers['x-recap-sha256']) == (len(first), sha(first))


def test_a_digest_mismatch_leaves_nothing(harness, client):
    a = harness.account()
    response = put(client, a, journal_key(), b'the bytes', digest=sha(b'other bytes'))
    assert response.status_code == 400 and response.json() == {'error': 'digest-mismatch'}
    assert harness.rows('SELECT count(*) FROM object') == [(0,)]
    assert harness.object_files() == []


def test_the_file_lands_at_its_path_and_head_reports_the_servers_hash(harness, client):
    a = harness.account()
    data = bytes(range(256)) * 300
    key = db_key()
    assert put(client, a, key, data).status_code == 201
    (file,), = harness.rows('SELECT file FROM object')
    assert len(file) == 32 and int(file, 16) >= 0  # its own random name, not derived from the key (SV1 fix 2)
    path = harness.config.objects_dir / a.account_id / file[:2] / file
    assert path.read_bytes() == data
    assert harness.object_files() == [path]
    head = client.head('/v1/objects/' + key, headers=a.headers)
    assert head.headers['x-recap-sha256'] == hashlib.sha256(path.read_bytes()).hexdigest()
    assert head.headers['content-type'] == 'application/octet-stream' and head.content == b''
    get = client.get('/v1/objects/' + key, headers=a.headers)
    assert get.content == data and get.headers['content-length'] == str(len(data))
    assert get.headers['x-recap-sha256'] == sha(data)
    (stored_key_id,), = harness.rows('SELECT key_id FROM object')
    assert stored_key_id == bytes.fromhex(a.key_id)


# -- Caps (decision 6, binary units). --------------------------------------------------------------------------------

def test_each_kinds_cap_is_binary_units():
    from recap_server.config import Config
    config = Config(data_dir='unused')
    assert config.cap_for('journal') == 1 << 20
    assert config.cap_for('meta') == 64 << 10
    assert config.cap_for('db') == 2 << 30
    assert config.account_quota == 20 << 30 and config.disk_floor == 15 << 30


@pytest.mark.parametrize('kind,key', [('journal', journal_key()), ('meta', 'meta/profile.rcp'), ('db', db_key())])
def test_413_by_declared_length_for_each_kind(tmp_path, kind, key):
    harness = Harness(tmp_path, journal_cap=100, meta_cap=50, snapshot_cap=200)
    cap = harness.config.cap_for(kind)
    a = harness.account()
    with harness.client() as client:
        assert put(client, a, key, b'x' * (cap + 1)).json() == {'error': 'too-large'}
        assert put(client, a, key, b'x' * cap).status_code == 201
    assert harness.rows('SELECT size FROM object') == [(cap,)]
    _clean(harness)


def test_413_when_the_body_overruns_its_declared_length_or_the_cap(tmp_path):
    harness = Harness(tmp_path, journal_cap=100)
    a = harness.account()

    async def go():
        async with asgi_client(harness) as http:
            over_declared = await http.put('/v1/objects/' + journal_key(1), content=_chunks([b'x' * 10] * 3),
                                           headers=put_headers(a, digest='0' * 64, length=20))
            over_cap = await http.put('/v1/objects/' + journal_key(2), content=_chunks([b'x' * 60] * 2),
                                      headers=put_headers(a, digest='0' * 64, length=100))
            return over_declared, over_cap
    for response in run(go()):
        assert response.status_code == 413 and response.json() == {'error': 'too-large'}
        assert response.headers['connection'] == 'close'
    assert harness.rows('SELECT count(*) FROM object') == [(0,)]
    _clean(harness)


def test_411_without_content_length(harness):
    a = harness.account()

    async def go():
        async with asgi_client(harness) as http:
            return await http.put('/v1/objects/' + journal_key(), content=_chunks([b'abc']),
                                  headers=put_headers(a, b'abc'))
    response = run(go())
    assert response.request.headers.get('transfer-encoding') == 'chunked'
    assert response.status_code == 411 and response.json() == {'error': 'length-required'}


def test_400_length_mismatch_for_a_short_body(harness):
    a = harness.account()
    data = b'short body'

    async def go():
        async with asgi_client(harness) as http:
            return await http.put('/v1/objects/' + journal_key(), content=_chunks([data]),
                                  headers=put_headers(a, data, length=len(data) + 5))
    response = run(go())
    assert response.status_code == 400 and response.json() == {'error': 'length-mismatch'}
    assert harness.rows('SELECT count(*) FROM object') == [(0,)]
    assert harness.object_files() == []


def test_428_without_if_none_match_star(harness, client):
    a = harness.account()
    data = b'abc'
    for value in (None, '"etag"', '*, "x"'):
        headers = put_headers(a, data)
        if value is None:
            del headers['If-None-Match']
        else:
            headers['If-None-Match'] = value
        response = client.put('/v1/objects/' + journal_key(), content=data, headers=headers)
        assert response.status_code == 428 and response.json() == {'error': 'precondition-required'}


@pytest.mark.parametrize('digest,key_id,fields', [
    (None, KEY_ID, ['X-Recap-SHA256']),
    ('A' * 64, KEY_ID, ['X-Recap-SHA256']),
    ('a' * 63, KEY_ID, ['X-Recap-SHA256']),
    ('g' * 64, KEY_ID, ['X-Recap-SHA256']),
    ('ok', None, ['X-Recap-Key-Id']),
    ('ok', KEY_ID.upper(), ['X-Recap-Key-Id']),
    ('ok', KEY_ID + '00', ['X-Recap-Key-Id']),
    ('ok', ('٠' * 16).encode('utf-8'), ['X-Recap-Key-Id']),  # 32 bytes of Arabic-Indic zeros
    ('a', 'b', ['X-Recap-SHA256', 'X-Recap-Key-Id']),
])
def test_422_for_malformed_digest_and_key_id(harness, client, digest, key_id, fields):
    a = harness.account()
    data = b'abc'
    headers = put_headers(a, data)
    for name, value in (('X-Recap-SHA256', digest), ('X-Recap-Key-Id', key_id)):
        if value is None:
            del headers[name]
        elif value != 'ok':
            headers[name] = value
    response = client.put('/v1/objects/' + journal_key(), content=data, headers=headers)
    assert response.status_code == 422 and response.json() == {'error': 'invalid', 'fields': fields}


def test_408_on_an_idle_body(tmp_path):
    harness = Harness(tmp_path, body_idle_seconds=0.2)
    a = harness.account()

    async def go():
        async def stall(piece):
            if piece == b'second':
                await asyncio.Event().wait()  # Nothing arrives until the application's idle deadline cancels the read.
        async with asgi_client(harness) as http, asyncio.timeout(10):
            return await http.put('/v1/objects/' + journal_key(), content=_chunks([b'first', b'second'], stall),
                                  headers=put_headers(a, b'firstsecond', length=11))
    response = run(go())
    assert response.status_code == 408 and response.json() == {'error': 'too-slow'}
    assert harness.rows('SELECT count(*) FROM object') == [(0,)]
    _clean(harness)


# -- Quota and floor (decision 5 steps 8 and 9). ----------------------------------------------------------------------

def test_507_quota_by_declared_length(tmp_path):
    """The quota is in footprints (SV1 fix 1): one small object costs a block plus the overhead."""
    harness = Harness(tmp_path, account_quota=2 * footprint(1))
    a, b = harness.account(), harness.account()
    with harness.client() as client:
        assert put(client, a, journal_key(1), b'x' * 60).status_code == 201
        refused = put(client, a, journal_key(2), b'x' * 4097)  # two blocks: over
        assert refused.status_code == 507 and refused.json() == {'error': 'quota'}
        assert put(client, a, journal_key(3), b'x' * 4096).status_code == 201  # one block: exactly the quota
        assert put(client, a, journal_key(4), b'x').json() == {'error': 'quota'}
        assert put(client, b, journal_key(1), b'x' * 4096).status_code == 201  # per account
    assert harness.rows('SELECT count(*) FROM object WHERE key = ?', (journal_key(2),)) == [(0,)]
    _clean(harness)


def test_rowless_files_do_not_count_against_the_quota(tmp_path):
    harness = Harness(tmp_path, account_quota=footprint(100))
    a = harness.account()
    stray = harness.storage.new_location(a.account_id).path
    stray.parent.mkdir(parents=True)
    stray.write_bytes(b'x' * 1000)
    async def go():  # no lifespan here, so the startup sweep does not quarantine the stray first
        async with asgi_client(harness) as http:
            return await http.put('/v1/objects/' + journal_key(1), content=b'x' * 100,
                                  headers=put_headers(a, b'x' * 100, length=100))
    assert run(go()).status_code == 201
    assert stray.exists()


def test_507_quota_at_commit_when_two_puts_race(tmp_path):
    """Both pass the declared check; both pause before the commit transaction; the second to commit is refused."""
    harness = Harness(tmp_path, account_quota=footprint(60))
    a = harness.account()
    barrier = threading.Barrier(2, timeout=10)
    harness.storage.hooks['digest-checked'] = barrier.wait

    async def go():
        async with asgi_client(harness) as http:
            return await asyncio.gather(*(http.put('/v1/objects/' + journal_key(n), content=_chunks([b'x' * 60]),
                                                   headers=put_headers(a, b'x' * 60, length=60)) for n in (1, 2)))
    statuses = sorted(r.status_code for r in run(go()))
    assert statuses == [201, 507]
    assert harness.rows('SELECT count(*), sum(size) FROM object') == [(1, 60)]
    assert len(harness.object_files()) == 1
    _clean(harness)


def test_507_disk_low_before_the_body(harness, client):
    """The PUT reserves its footprint and a block for each directory it may make (SV1 fix 2)."""
    a = harness.account()
    data = b'x' * 100
    harness.disk.free = harness.config.disk_floor + footprint(len(data)) + 2 * 4096 - 1
    response = put(client, a, db_key(), data)
    assert response.status_code == 507 and response.json() == {'error': 'disk-low'}
    assert harness.rows('SELECT count(*) FROM object') == [(0,)] and harness.object_files() == []
    harness.disk.free += 1
    assert put(client, a, db_key(), data).status_code == 201


def test_507_disk_low_mid_stream_at_the_recheck(tmp_path):
    harness = Harness(tmp_path, floor_recheck_bytes=1024)
    a = harness.account()
    pieces = [b'y' * 1024] * 4

    async def go():
        async def fill_disk(piece):
            if harness.storage.names().count('write') == 1:
                harness.disk.free = 0
        async with asgi_client(harness) as http:
            return await http.put('/v1/objects/' + db_key(), content=_chunks(pieces, fill_disk),
                                  headers=put_headers(a, b''.join(pieces), length=4096))
    response = run(go())
    assert response.status_code == 507 and response.json() == {'error': 'disk-low'}
    assert harness.storage.names().count('write') < 4
    assert harness.rows('SELECT count(*) FROM object') == [(0,)]
    assert harness.object_files() == []


# -- Concurrency. ------------------------------------------------------------------------------------------------------

def test_two_concurrent_puts_of_one_key(harness):
    a = harness.account()
    barrier = threading.Barrier(2, timeout=10)
    harness.storage.hooks['digest-checked'] = barrier.wait
    bodies = [b'first contender', b'second contender!']

    async def go():
        async with asgi_client(harness) as http:
            return await asyncio.gather(*(http.put('/v1/objects/' + db_key(), content=_chunks([body]),
                                                   headers=put_headers(a, body, length=len(body))) for body in bodies))
    responses = run(go())
    assert sorted(r.status_code for r in responses) == [201, 412]
    winner = next(r for r in responses if r.status_code == 201).json()['sha256']
    assert harness.rows('SELECT sha256 FROM object') == [(winner,)]
    assert sha(harness.path_of(a, db_key()).read_bytes()) == winner
    assert len(harness.object_files()) == 1


def test_two_concurrent_snapshots_on_one_day_make_one_anchor(harness):
    a = harness.account()
    barrier = threading.Barrier(2, timeout=10)
    harness.storage.hooks['digest-checked'] = barrier.wait

    async def go():
        async with asgi_client(harness) as http:
            return await asyncio.gather(*(http.put('/v1/objects/' + db_key(n), content=_chunks([b's%d' % n]),
                                                   headers=put_headers(a, b's%d' % n, length=2)) for n in (1, 2)))
    assert [r.status_code for r in run(go())] == [201, 201]
    assert sorted(v for (v,) in harness.rows('SELECT is_anchor FROM object')) == [0, 1]


def test_the_fifth_put_in_flight_is_429_and_the_count_comes_back(harness):
    a = harness.account()
    release = threading.Event()
    arrived = []

    def hold():
        arrived.append(1)
        release.wait(10)
    harness.storage.hooks['streamed'] = hold
    context = harness.app.state.context

    async def go():
        async with asgi_client(harness) as http:
            def send(n):
                body = b'p%d' % n
                return http.put('/v1/objects/' + journal_key(n), content=_chunks([body]),
                                headers=put_headers(a, body, length=len(body)))
            held = [asyncio.create_task(send(n)) for n in range(1, 5)]
            while len(arrived) < 4:
                await asyncio.sleep(0.01)
            fifth = await send(5)
            release.set()
            return fifth, await asyncio.gather(*held)
    fifth, held = run(go())
    assert fifth.status_code == 429 and fifth.json() == {'error': 'slowed'}
    assert fifth.headers['connection'] == 'close'
    assert [r.status_code for r in held] == [201] * 4
    assert context.inflight == {}
    harness.storage.hooks.clear()
    with harness.client() as client:
        for n in range(6, 12):  # refusals give the count back too
            assert put(client, a, journal_key(n), b'z', digest='0' * 64).status_code == 400
        assert put(client, a, journal_key(5), b'z').status_code == 201
    assert context.inflight == {}


# -- Order of the file steps (addendum 4.1). ------------------------------------------------------------------------

def test_rename_after_fsync_and_compare_and_insert_after_rename_and_dir_fsync(harness, client):
    a = harness.account()
    assert put(client, a, db_key(), b'ordered').status_code == 201
    names = harness.storage.names()
    order = [n for n in names if n in ('open_temp', 'write', 'fsync', 'streamed', 'digest-checked', 'rename',
                                       'fsync_dir', 'renamed', 'row-inserted', 'committed')]
    # Directories made for the account and the hash are fsynced into their parents before the body arrives.
    first = order.index('open_temp')
    assert order[first:] == ['open_temp', 'write', 'fsync', 'streamed', 'digest-checked', 'rename', 'fsync_dir',
                             'renamed', 'row-inserted', 'committed']
    events = harness.storage.events
    opened = [e[0] for e in events].index('open_temp')
    made = events[opened - 5:opened]
    file = harness.file_of(a, db_key())
    assert made == [('fsync_dir', 'data'), ('mkdir', a.account_id), ('fsync_dir', 'objects'), ('mkdir', file[:2]),
                    ('fsync_dir', a.account_id)]
    assert ('rename', events[opened][1], file) in events


def test_every_put_fsyncs_each_ancestor_even_when_the_directories_exist(harness, client):
    """A directory another PUT made may not be fsynced into its parent yet, so no PUT relies on that (SV1 fix 2)."""
    a = harness.account()
    assert put(client, a, db_key(1), b'first').status_code == 201
    harness.storage.events.clear()
    assert put(client, a, db_key(2), b'second').status_code == 201
    events = harness.storage.events
    opened = [e[0] for e in events].index('open_temp')
    file = harness.file_of(a, db_key(2))
    before = [e for e in events[:opened] if e[0] in ('mkdir', 'fsync_dir')]
    expected = [('fsync_dir', 'data'), ('fsync_dir', 'objects'), ('fsync_dir', a.account_id)]
    if file[:2] != harness.file_of(a, db_key(1))[:2]:
        expected.insert(2, ('mkdir', file[:2]))
    assert before == expected


# -- Unread bodies and the body limit. ------------------------------------------------------------------------------

def test_a_refused_put_with_an_unread_body_closes_and_the_next_request_works(harness, live):
    a = harness.account()
    body = b'm' * 1_000_000
    with httpx.Client(base_url=live.url) as http:
        assert http.put('/v1/objects/' + journal_key(), content=b'first',
                        headers=put_headers(a, b'first')).status_code == 201
        refused = http.put('/v1/objects/' + journal_key(), content=body, headers=put_headers(a, body))
        assert refused.status_code == 412 and refused.json() == {'error': 'exists'}
        assert refused.headers['connection'] == 'close'
        refused = http.put('/v1/objects/' + journal_key(2), content=body, headers={'Authorization': 'Bearer x'})
        assert refused.status_code == 401 and refused.headers['connection'] == 'close'
        again = http.get('/v1/objects/' + journal_key(), headers=a.headers)
        assert again.status_code == 200 and again.content == b'first'
        head = http.head('/v1/objects/' + journal_key(), headers=a.headers)
        assert head.status_code == 200 and head.headers['content-length'] == '5' and head.content == b''
        assert head.headers['x-recap-sha256'] == sha(b'first')


def test_a_real_client_hanging_up_mid_body_leaves_no_temp_file(harness, live):
    a = harness.account()
    headers = put_headers(a, digest='0' * 64, length=100_000)
    request = (f'PUT /v1/objects/{db_key()} HTTP/1.1\r\nHost: 127.0.0.1\r\n'
               + ''.join(f'{k}: {v}\r\n' for k, v in headers.items()) + '\r\n').encode()
    with socket.create_connection(('127.0.0.1', live.port)) as raw:
        raw.sendall(request + b'x' * 30_000)
        deadline = time.monotonic() + 10
        while 'write' not in harness.storage.names():
            assert time.monotonic() < deadline
            time.sleep(0.02)
    deadline = time.monotonic() + 10
    while harness.temp_files():
        assert time.monotonic() < deadline, 'the temp file stayed'
        time.sleep(0.02)
    assert harness.rows('SELECT count(*) FROM object') == [(0,)]
    with httpx.Client(base_url=live.url) as http:
        assert http.get('/v1/me', headers=a.headers).status_code == 200


def test_the_body_limit_covers_every_route_but_an_object_put(harness, client):
    a = harness.account()
    for method, path in (('GET', '/v1/me'), ('GET', '/v1/objects'), ('DELETE', '/v1/objects/' + db_key()),
                         ('GET', '/v1/objects/' + db_key()), ('GET', '/v1/health')):
        response = client.request(method, path, content=b'x' * 5000, headers=a.headers)
        assert response.status_code == 413 and response.json() == {'error': 'too-large'}, path
    big = b'b' * 500_000
    assert put(client, a, db_key(), big).status_code == 201
    assert client.get('/v1/objects/' + db_key(), headers=a.headers).content == big


def test_a_client_gone_mid_body_hears_nothing_and_leaves_no_temp_file(harness):
    a = harness.account()
    headers = [(k.lower().encode(), v.encode()) for k, v in put_headers(a, b'xxxxxx', length=6).items()]
    scope = {'type': 'http', 'asgi': {'version': '3.0'}, 'http_version': '1.1', 'method': 'PUT', 'scheme': 'http',
             'path': '/v1/objects/' + journal_key(), 'raw_path': b'', 'root_path': '', 'query_string': b'',
             'headers': headers, 'client': ('127.0.0.1', 5), 'server': ('127.0.0.1', 80)}
    messages = [{'type': 'http.request', 'body': b'xxx', 'more_body': True}, {'type': 'http.disconnect'}]
    sent = []

    async def receive():
        return messages.pop(0)

    async def send(message):
        sent.append(message)
    run(harness.app(scope, receive, send))
    assert sent == []
    assert 'open_temp' in harness.storage.names()
    assert harness.object_files() == []
    assert harness.rows('SELECT count(*) FROM object') == [(0,)]


def test_a_full_disk_while_writing_is_507_and_any_other_failure_a_quiet_500(harness, client, caplog):
    import errno
    a = harness.account()
    real_write = harness.storage.write

    def full(file, data):
        raise OSError(errno.ENOSPC, 'No space left on device: ' + a.account_id)
    harness.storage.write = full
    response = put(client, a, db_key(1), b'x' * 100)
    assert response.status_code == 507 and response.json() == {'error': 'disk-low'}
    assert response.headers['connection'] == 'close'

    def broken(file, data):
        raise OSError(errno.EIO, 'I/O error on ' + a.account_id)
    harness.storage.write = broken
    response = put(client, a, db_key(2), b'x' * 100)
    assert response.status_code == 500 and response.json() == {'error': 'server'}
    assert response.headers['connection'] == 'close'
    assert harness.object_files() == [] and harness.app.state.context.inflight == {}
    assert 'request failed: OSError' in caplog.text and a.account_id not in caplog.text
    harness.storage.write = real_write
    assert put(client, a, db_key(3), b'x').status_code == 201
