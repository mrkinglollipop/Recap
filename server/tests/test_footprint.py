"""SV1 fix 1: the quota charges each object's footprint, an account holds at most `max_objects`, a body below the
smallest sealed RCA1 object is refused, free inodes have a floor like free bytes, and a full disk during the commit
transaction is 507 disk-low, not 500."""
import asyncio
import errno
import json
import sqlite3
import threading

import pytest

from conftest import Harness, asgi_client, db_key, footprint, journal_key, put, put_headers, run, sha
from recap_server import app as app_module
from recap_server import config as settings
from recap_server.objects import _usage

EMPTY = b''


def _chunks(pieces):
    async def gen():
        for piece in pieces:
            yield piece
    return gen()


# -- The footprint quota. ---------------------------------------------------------------------------------------------

def test_empty_objects_are_charged_and_cannot_fill_the_disk(tmp_path):
    """The reviewed attack: journal keys 1, 2, 3 … with Content-Length 0 and the empty body's hash. With the size
    minimum switched off here, the footprint charge alone stops them at the quota."""
    harness = Harness(tmp_path, min_object_bytes=0, account_quota=3 * footprint(0))
    a = harness.account()
    with harness.client() as client:
        for n in (1, 2, 3):
            assert put(client, a, journal_key(n), EMPTY).status_code == 201
        refused = put(client, a, journal_key(4), EMPTY)
        assert refused.status_code == 507 and refused.json() == {'error': 'quota'}
    assert harness.rows('SELECT count(*), sum(size) FROM object') == [(3, 0)]


def test_usage_charges_whole_blocks_plus_the_overhead(harness, client):
    a = harness.account()
    sizes = [0, 1, 44, 4095, 4096, 4097, 3 * 4096, 3 * 4096 + 1]
    for n, size in enumerate(sizes, start=1):
        assert put(client, a, journal_key(n), b'z' * size).status_code == 201
    conn = harness.connect()
    try:
        charged, count = _usage(conn, a.account_id, harness.config)
    finally:
        conn.close()
    assert count == len(sizes)
    assert charged == sum(footprint(size) for size in sizes)
    assert [harness.config.footprint(size) for size in sizes] == [footprint(size) for size in sizes]


def test_the_footprint_defaults():
    config = settings.Config(data_dir='unused')
    assert (config.block_bytes, config.object_overhead_bytes) == (4096, 1024)
    assert config.max_objects == 2_000_000
    assert config.footprint(0) == config.footprint(1) == config.footprint(4096) == 5120
    assert config.footprint(4097) == 9216


# -- The object cap. ---------------------------------------------------------------------------------------------------

def test_the_object_cap_is_507_quota(tmp_path):
    harness = Harness(tmp_path, max_objects=3)
    a, b = harness.account(), harness.account()
    with harness.client() as client:
        for n in (1, 2, 3):
            assert put(client, a, db_key(n), b'snapshot %d' % n).status_code == 201
        refused = put(client, a, journal_key(), b'one too many')
        assert refused.status_code == 507 and refused.json() == {'error': 'quota'}
        assert refused.headers['connection'] == 'close'
        assert put(client, b, journal_key(), b'another account').status_code == 201  # per account
        harness.clock.advance(36 * 86400000)
        assert client.delete('/v1/objects/' + db_key(1), headers=a.headers).status_code == 204
        assert put(client, a, journal_key(), b'room again').status_code == 201
    assert harness.rows('SELECT count(*) FROM object WHERE account_id = ?', (a.account_id,)) == [(3,)]
    assert harness.temp_files() == []


def test_the_object_cap_holds_at_commit_when_two_puts_race(tmp_path):
    harness = Harness(tmp_path, max_objects=1)
    a = harness.account()
    barrier = threading.Barrier(2, timeout=10)
    harness.storage.hooks['digest-checked'] = barrier.wait

    async def go():
        async with asgi_client(harness) as http:
            return await asyncio.gather(*(http.put('/v1/objects/' + journal_key(n), content=_chunks([b'k%d' % n]),
                                                   headers=put_headers(a, b'k%d' % n, length=2)) for n in (1, 2)))
    responses = run(go())
    assert sorted(r.status_code for r in responses) == [201, 507]
    assert [r.json() for r in responses if r.status_code == 507] == [{'error': 'quota'}]
    assert harness.rows('SELECT count(*) FROM object') == [(1,)] and len(harness.object_files()) == 1


# -- The sealed-RCA1 minimum. --------------------------------------------------------------------------------------

def test_the_minimum_is_the_smallest_sealed_rca1_object():
    # 16-byte header + one chunk: 12-byte nonce, 0 bytes of ciphertext, 16-byte tag.
    assert settings.MIN_OBJECT_BYTES == 44 == settings.Config(data_dir='unused').min_object_bytes
    # The two plaintext kinds (ArchiveProfileRecord) are well above it.
    profile = json.dumps({'key_check': '0' * 32, 'key_id': 1, 'profile_id': '0' * 32, 'version': 1},
                         separators=(',', ':'), sort_keys=True)
    assert len(profile) > settings.MIN_OBJECT_BYTES


@pytest.mark.parametrize('key', [journal_key(), db_key(), 'meta/profile.rcp', 'meta/stores/20260110T010000Z.rcs'])
def test_bodies_below_the_minimum_are_refused(tmp_path, key):
    harness = Harness(tmp_path, min_object_bytes=settings.MIN_OBJECT_BYTES)
    a = harness.account()
    with harness.client() as client:
        for size in (0, 1, 43):
            response = put(client, a, key, b's' * size)
            assert response.status_code == 422 and response.json() == {'error': 'too-small'}, size
            assert response.headers['connection'] == 'close'
        assert put(client, a, key, b's' * 44).status_code == 201
    assert harness.rows('SELECT size FROM object') == [(44,)]
    assert harness.temp_files() == []


def test_the_reviewed_empty_put_is_refused_with_production_settings(tmp_path):
    harness = Harness(tmp_path, min_object_bytes=settings.MIN_OBJECT_BYTES)
    a = harness.account()
    with harness.client() as client:
        response = client.put('/v1/objects/' + journal_key(), content=EMPTY,
                              headers=put_headers(a, EMPTY, length=0))
        assert response.status_code == 422 and response.json() == {'error': 'too-small'}
    assert harness.rows('SELECT count(*) FROM object') == [(0,)] and harness.object_files() == []


# -- The inode floor. ------------------------------------------------------------------------------------------------

def test_too_few_free_inodes_is_disk_low_before_the_body(harness, client):
    a = harness.account()
    harness.disk.inodes = harness.config.inode_floor + 2  # a PUT may need three: the file and two directories
    response = put(client, a, db_key(), b'needs inodes')
    assert response.status_code == 507 and response.json() == {'error': 'disk-low'}
    assert harness.object_files() == [] and harness.rows('SELECT count(*) FROM object') == [(0,)]
    harness.disk.inodes += 1
    assert put(client, a, db_key(), b'needs inodes').status_code == 201


def test_inodes_running_out_mid_stream_is_disk_low(tmp_path):
    harness = Harness(tmp_path, floor_recheck_bytes=1024)
    a = harness.account()
    pieces = [b'i' * 1024] * 4

    async def go():
        async def body():
            for piece in pieces:
                if harness.storage.names().count('write') == 1:
                    harness.disk.inodes = 0
                yield piece
        async with asgi_client(harness) as http:
            return await http.put('/v1/objects/' + db_key(), content=body(),
                                  headers=put_headers(a, b''.join(pieces), length=4096))
    response = run(go())
    assert response.status_code == 507 and response.json() == {'error': 'disk-low'}
    assert harness.object_files() == [] and harness.rows('SELECT count(*) FROM object') == [(0,)]


def test_health_reads_inodes_too(harness, client):
    harness.disk.inodes = harness.config.inode_floor - 1
    response = client.get('/v1/health')
    assert response.status_code == 503 and response.json() == {'error': 'disk-low'}
    harness.disk.inodes = harness.config.inode_floor
    assert client.get('/v1/health').status_code == 200


def test_the_default_inode_reading_is_statvfs_f_favail(tmp_path, monkeypatch):
    class InodeTable:
        f_files = 100
        f_ffree = 80
        f_favail = 42

    def fixed_statvfs(path):
        assert path == tmp_path
        return InodeTable()

    monkeypatch.setattr(app_module.os, 'statvfs', fixed_statvfs)
    assert app_module.statvfs_free_inodes(tmp_path) == InodeTable.f_favail > 0

    class NoInodeTable:
        f_files = 0
        f_favail = 0
    monkeypatch.setattr(app_module.os, 'statvfs', lambda path: NoInodeTable())
    assert app_module.statvfs_free_inodes(tmp_path) == app_module.UNREPORTED_INODES


# -- Fix 2: a full disk during the commit transaction. --------------------------------------------------------------

def _sqlite_full():
    error = sqlite3.OperationalError('database or disk is full')
    error.sqlite_errorcode = sqlite3.SQLITE_FULL
    error.sqlite_errorname = 'SQLITE_FULL'
    return error


@pytest.mark.parametrize('point,error', [
    ('rename', OSError(errno.ENOSPC, 'No space left on device')),
    ('renamed', OSError(errno.ENOSPC, 'No space left on device')),
    ('renamed', _sqlite_full()),
    ('row-inserted', _sqlite_full()),
])
def test_disk_full_in_the_commit_is_507_disk_low(harness, client, caplog, point, error):
    a = harness.account()

    def fail(*_args):
        raise error
    if point == 'rename':
        harness.storage.rename = fail
    else:
        harness.storage.hooks[point] = fail
    data = b'committed on a full disk'
    response = put(client, a, db_key(), data)
    assert response.status_code == 507 and response.json() == {'error': 'disk-low'}
    assert response.headers['connection'] == 'close'
    assert harness.rows('SELECT count(*) FROM object') == [(0,)]
    assert harness.object_files() == []  # the renamed file is removed, and no temp file is left
    assert 'request failed' not in caplog.text
    harness.storage.hooks.clear()
    if point == 'rename':
        del harness.storage.rename
    assert put(client, a, db_key(), data).json() == {'size': len(data), 'sha256': sha(data)}


def test_disk_full_in_any_other_transaction_is_507_disk_low(harness, client, monkeypatch):
    a = harness.account()
    context = harness.app.state.context

    def full(_conn, _header):
        raise _sqlite_full()
    monkeypatch.setattr(context, 'authenticate', full)
    response = client.get('/v1/me', headers=a.headers)
    assert response.status_code == 507 and response.json() == {'error': 'disk-low'}
