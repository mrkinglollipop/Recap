"""SV1 fix 2: the four sequences of the cross-family check, as regressions.

1. SQLite rolls a transaction back on its own on SQLITE_FULL and releases the write lock; a competing PUT of the same
   key then commits, and the failed PUT's cleanup must not remove the competitor's file. Real page-limit exhaustion
   (PRAGMA max_page_count), not an injected error.
2. Two PUTs at once must not both take the last of the free bytes or inodes above the floors.
3. A PUT that finds a directory another PUT has just made still fsyncs that directory's parent before it answers 201.
4. A failure at the COMMIT statement itself still removes the renamed file.

Every stored version has its own file name (storage.py), every PUT reserves its bytes and inodes (capacity.py), and
every PUT fsyncs each ancestor itself.
"""
import asyncio
import errno
import logging
import secrets
import sqlite3
import threading
from pathlib import Path

import pytest

from conftest import Harness, asgi_client, db_key, footprint, journal_key, put, put_headers, run, sha
from recap_server import db
from recap_server import storage as storages

MIB = 1 << 20


def _sqlite_full():
    error = sqlite3.OperationalError('database or disk is full')
    error.sqlite_errorcode = sqlite3.SQLITE_FULL
    error.sqlite_errorname = 'SQLITE_FULL'
    return error


class Wrapped:
    """A connection whose `execute` a test intercepts; everything else is the real connection."""

    def __init__(self, real, on_execute):
        self.real = real
        self.on_execute = on_execute

    def __getattr__(self, name):
        return getattr(self.real, name)

    def execute(self, sql, *args):
        return self.on_execute(self.real, sql, *args)


def _intercept(monkeypatch, on_execute):
    real_connect = db.connect
    monkeypatch.setattr(db, 'connect', lambda *a, **k: Wrapped(real_connect(*a, **k), on_execute))


async def _wait_for(event, seconds=10):
    for _ in range(int(seconds / 0.005)):
        if event.is_set():
            return
        await asyncio.sleep(0.005)
    raise AssertionError('never reached')


def _settled(harness):
    context = harness.app.state.context
    assert harness.temp_files() == []
    assert context.inflight == {} and context.capacity.held() == 0


# -- 1. The automatic rollback and the competing PUT. -------------------------------------------------------------------

def test_real_sqlite_full_rolls_back_and_the_cleanup_spares_the_competitor(tmp_path, monkeypatch):
    harness = Harness(tmp_path, min_object_bytes=44)
    a = harness.account()
    first_body, second_body = b'a' * 44, b'b' * 44
    rolled_back, release = threading.Event(), threading.Event()
    seen = {}

    def on_execute(real, sql, *args):
        if sql.startswith('INSERT INTO object(') and 'failed' not in seen:
            seen['failed'] = True
            # Real exhaustion: cap the database at its current size, then insert until SQLite runs out of pages.
            real.execute('PRAGMA max_page_count = %d' % real.execute('PRAGMA page_count').fetchone()[0])
            params = list(args[0])
            try:
                for n in range(5000):
                    params[1], params[6], params[7] = journal_key(1000 + n), 0, secrets.token_hex(16)
                    real.execute(sql, tuple(params))
                raise AssertionError('the page limit never filled the database')
            except sqlite3.OperationalError as error:
                seen['error'] = (error.sqlite_errorcode, real.in_transaction)
                real.execute('PRAGMA max_page_count = 1073741823')
                rolled_back.set()  # SQLite has rolled back by itself: the write lock is free
                assert release.wait(10)
                raise
        return real.execute(sql, *args)
    _intercept(monkeypatch, on_execute)

    async def go():
        async with asgi_client(harness) as http:
            first = asyncio.create_task(http.put('/v1/objects/' + journal_key(), content=first_body,
                                                 headers=put_headers(a, first_body, length=44)))
            try:
                await _wait_for(rolled_back)
                second = await http.put('/v1/objects/' + journal_key(), content=second_body,
                                        headers=put_headers(a, second_body, length=44))
            finally:
                release.set()
            first = await first
            return first, second, (await http.get('/v1/objects/' + journal_key(), headers=a.headers)), \
                (await http.head('/v1/objects/' + journal_key(), headers=a.headers))
    first, second, get, head = run(go())
    assert seen['error'] == (sqlite3.SQLITE_FULL, False)  # a real SQLITE_FULL, and the transaction already gone
    assert first.status_code == 507 and first.json() == {'error': 'disk-low'}
    assert second.status_code == 201
    assert get.status_code == 200 and get.content == second_body
    assert head.status_code == 200 and head.headers['x-recap-sha256'] == sha(second_body)
    assert harness.rows('SELECT count(*) FROM object') == [(1,)]
    assert harness.object_files() == [harness.path_of(a, journal_key())]
    _settled(harness)


def test_a_competitor_committing_between_the_cleanup_check_and_the_unlink_keeps_its_file(harness):
    """The first PUT fails after its rename; its transaction ends, its cleanup reads that no row names its file, and
    pauses there while a second PUT of the same key commits. The first then removes only its own file."""
    a = harness.account()
    checked, release = threading.Event(), threading.Event()
    calls = []

    def fail_once():
        if not calls:
            calls.append(1)
            raise OSError(errno.ENOSPC, 'No space left on device')
    harness.storage.hooks['renamed'] = fail_once

    def hold():
        checked.set()
        assert release.wait(10)
    harness.storage.hooks['cleanup-checked'] = hold
    first_body, second_body = b'first version', b'second version'

    async def go():
        async with asgi_client(harness) as http:
            first = asyncio.create_task(http.put('/v1/objects/' + db_key(), content=first_body,
                                                 headers=put_headers(a, first_body, length=len(first_body))))
            try:
                await _wait_for(checked)
                second = await http.put('/v1/objects/' + db_key(), content=second_body,
                                        headers=put_headers(a, second_body, length=len(second_body)))
            finally:
                release.set()
            return await first, second, await http.get('/v1/objects/' + db_key(), headers=a.headers)
    first, second, get = run(go())
    assert first.status_code == 507 and second.status_code == 201
    assert get.status_code == 200 and get.content == second_body
    assert harness.object_files() == [harness.path_of(a, db_key())]
    _settled(harness)


def test_each_version_of_a_key_has_its_own_file(harness, client):
    a = harness.account()
    assert put(client, a, db_key(), b'version one').status_code == 201
    first = harness.file_of(a, db_key())
    harness.clock.advance(36 * 86400000)
    assert client.delete('/v1/objects/' + db_key(), headers=a.headers).status_code == 204
    assert put(client, a, db_key(), b'version two').status_code == 201
    second = harness.file_of(a, db_key())
    assert first != second
    assert harness.object_files() == [harness.path_of(a, db_key())]


# -- 4. A failure at the COMMIT statement. ------------------------------------------------------------------------------

def _fail_commit(monkeypatch, *, land):
    """The COMMIT of a transaction that inserted an object fails. With `land`, the real COMMIT runs first, as when an
    error is reported after the commit reached the database."""
    state = {'armed': True}

    def on_execute(real, sql, *args):
        if sql.startswith('INSERT INTO object('):
            state['inserted'] = True
        if sql == 'COMMIT' and state.pop('inserted', False) and state['armed']:
            state['armed'] = False
            if land:
                real.execute(sql)
            raise _sqlite_full()
        return real.execute(sql, *args)
    _intercept(monkeypatch, on_execute)


def test_a_failure_at_the_commit_statement_removes_the_renamed_file(harness, client, monkeypatch, caplog):
    a = harness.account()
    _fail_commit(monkeypatch, land=False)
    data = b'never committed'
    response = put(client, a, db_key(), data)
    assert response.status_code == 507 and response.json() == {'error': 'disk-low'}
    assert response.headers['connection'] == 'close'
    assert harness.rows('SELECT count(*) FROM object') == [(0,)]
    assert harness.object_files() == []
    assert 'request failed' not in caplog.text
    _settled(harness)
    assert put(client, a, db_key(), data).status_code == 201


def test_a_commit_that_landed_despite_its_error_keeps_its_file(harness, client, monkeypatch):
    """No file a row names is ever removed: the cleanup reads the database after the transaction ended."""
    a = harness.account()
    _fail_commit(monkeypatch, land=True)
    data = b'committed, then an error'
    assert put(client, a, db_key(), data).status_code == 507
    assert harness.rows('SELECT count(*) FROM object') == [(1,)]
    get = client.get('/v1/objects/' + db_key(), headers=a.headers)
    assert get.status_code == 200 and get.content == data
    retry = put(client, a, db_key(), data)
    assert retry.status_code == 412  # the phone's 412 then a matching HEAD (addendum 6)
    _settled(harness)


# -- 2. The floors, shared by PUTs in flight. ---------------------------------------------------------------------------

class CountingDisk:
    """Free bytes fall as bodies are written; free inodes as directories and temp files are made."""

    def __init__(self, harness):
        self.harness = harness
        self.lock = threading.Lock()
        storage = harness.storage
        real_write, real_mkdir, real_open = storage.write, storage.mkdir, storage.open_temp

        def write(file, data):
            real_write(file, data)
            with self.lock:
                harness.disk.free -= len(data)

        def mkdir(path):
            real_mkdir(path)
            with self.lock:
                harness.disk.inodes -= 1

        def open_temp(directory):
            made = real_open(directory)
            with self.lock:
                harness.disk.inodes -= 1
            return made
        storage.write, storage.mkdir, storage.open_temp = write, mkdir, open_temp


@pytest.mark.parametrize('resource', ['bytes', 'inodes'])
def test_two_puts_at_once_cannot_both_take_the_last_headroom(tmp_path, resource):
    """Two accounts, 1 MiB each, headroom for one and a half. The second is refused before its body; the first
    finishes and leaves the floor intact."""
    harness = Harness(tmp_path)
    a, b = harness.account(), harness.account()
    harness.storage.ensure_root()
    CountingDisk(harness)
    if resource == 'bytes':
        harness.disk.free = harness.config.disk_floor + 3 * MIB // 2
    else:
        harness.disk.inodes = harness.config.inode_floor + 3
    body = b'x' * MIB
    entered, go_on = threading.Event(), threading.Event()
    real_begin = harness.storage.begin

    def begin(location):
        entered.set()
        assert go_on.wait(5)  # the first to reserve waits here until the other has its answer
        return real_begin(location)
    harness.storage.begin = begin

    async def go():
        async with asgi_client(harness) as http:
            tasks = [asyncio.create_task(http.put('/v1/objects/' + journal_key(n), content=body,
                                                  headers=put_headers(person, body, length=MIB)))
                     for n, person in ((1, a), (2, b))]
            await asyncio.wait(tasks, return_when=asyncio.FIRST_COMPLETED)
            go_on.set()
            return await asyncio.gather(*tasks)
    responses = run(go())
    statuses = sorted(r.status_code for r in responses)
    assert statuses == [201, 507], statuses
    assert [r.json() for r in responses if r.status_code == 507] == [{'error': 'disk-low'}]
    assert harness.disk.free >= harness.config.disk_floor
    assert harness.disk.inodes >= harness.config.inode_floor
    _settled(harness)


def test_the_commit_checks_the_floor_again(harness, client):
    """A body under `floor_recheck_bytes` has no mid-stream check, so the commit transaction checks once more."""
    a = harness.account()

    def disk_filled_meanwhile():
        harness.disk.free = harness.config.disk_floor
    harness.storage.hooks['digest-checked'] = disk_filled_meanwhile
    response = put(client, a, db_key(), b'x' * 1000)
    assert response.status_code == 507 and response.json() == {'error': 'disk-low'}
    assert harness.rows('SELECT count(*) FROM object') == [(0,)] and harness.object_files() == []
    _settled(harness)


def test_a_reservation_is_released_on_every_way_out(tmp_path):
    """Headroom for exactly one reservation: after each failed PUT the next still fits, so nothing stayed held."""
    harness = Harness(tmp_path, floor_recheck_bytes=1024)
    a = harness.account()
    data = b'r' * 1000
    harness.disk.free = harness.config.disk_floor + footprint(len(data)) + 2 * 4096
    context = harness.app.state.context
    with harness.client() as client:
        assert put(client, a, journal_key(1), data, digest='0' * 64).status_code == 400  # refused after the body
        assert context.capacity.held() == 0
        harness.storage.hooks['renamed'] = lambda: (_ for _ in ()).throw(RuntimeError('boom'))
        assert put(client, a, journal_key(2), data).status_code == 500  # an unexpected failure
        harness.storage.hooks.clear()
        assert context.capacity.held() == 0
    headers = [(k.lower().encode(), v.encode()) for k, v in put_headers(a, data, length=len(data)).items()]
    scope = {'type': 'http', 'asgi': {'version': '3.0'}, 'http_version': '1.1', 'method': 'PUT', 'scheme': 'http',
             'path': '/v1/objects/' + journal_key(3), 'raw_path': b'', 'root_path': '', 'query_string': b'',
             'headers': headers, 'client': ('127.0.0.1', 5), 'server': ('127.0.0.1', 80)}
    messages = [{'type': 'http.request', 'body': data[:10], 'more_body': True}, {'type': 'http.disconnect'}]

    async def receive():
        return messages.pop(0)

    async def send(message):
        raise AssertionError('a client that hung up hears nothing')
    run(harness.app(scope, receive, send))  # the client hung up mid-body
    assert context.capacity.held() == 0
    with harness.client() as client:
        assert put(client, a, journal_key(4), data).status_code == 201
    _settled(harness)


# -- 3. Ancestors fsynced by every PUT. ---------------------------------------------------------------------------------

def test_a_put_that_finds_a_new_directory_fsyncs_its_parent_itself(tmp_path):
    """PUT A makes the account's directory and pauses before fsyncing `objects/`. PUT B, same account, sees the
    directory and must still fsync `objects/` before its 201."""
    harness = Harness(tmp_path)
    a = harness.account()
    harness.storage.ensure_root()
    account_dir = harness.config.objects_dir / a.account_id
    made, release = threading.Event(), threading.Event()
    real_mkdir = harness.storage.mkdir

    def mkdir(path):
        real_mkdir(path)
        if Path(path) == account_dir:
            made.set()
            assert release.wait(10)
    harness.storage.mkdir = mkdir

    async def go():
        async with asgi_client(harness) as http:
            first = asyncio.create_task(http.put('/v1/objects/' + journal_key(1), content=b'a' * 10,
                                                 headers=put_headers(a, b'a' * 10, length=10)))
            try:
                await _wait_for(made)
                mark = len(harness.storage.events)
                second = await http.put('/v1/objects/' + journal_key(2), content=b'b' * 10,
                                        headers=put_headers(a, b'b' * 10, length=10))
                during = list(harness.storage.events[mark:])
            finally:
                release.set()
            return await first, second, during
    first, second, during = run(go())
    assert second.status_code == 201 and first.status_code == 201
    committed = during.index(('checkpoint', 'committed'))
    assert ('fsync_dir', 'objects') in during[:committed]
    _settled(harness)


# -- The startup sweep. -------------------------------------------------------------------------------------------------

def test_the_sweep_quarantines_rowless_files_under_every_account_and_leaves_the_rest(tmp_path, caplog):
    """R132: no rowless version file is deleted, whichever account directory it is under."""
    harness = Harness(tmp_path)
    a = harness.account()
    with harness.client() as client:
        assert put(client, a, db_key(), b'kept').status_code == 201
    kept = harness.path_of(a, db_key())
    stray = harness.storage.new_location(a.account_id).path
    stray.parent.mkdir(exist_ok=True)
    stray.write_bytes(b'no row names me')
    unknown = harness.storage.new_location('00000000-0000-4000-8000-000000000000').path
    unknown.parent.mkdir(parents=True)
    unknown.write_bytes(b'under an account the database does not hold')
    odd = kept.parent / 'notes.txt'
    odd.write_bytes(b'not an object file name')
    again = Harness(tmp_path)
    with caplog.at_level(logging.INFO), again.client() as client:
        assert not stray.exists() and not unknown.exists()
        assert kept.exists() and odd.exists()
        assert client.get('/v1/objects/' + db_key(), headers=a.headers).content == b'kept'
    quarantine = again.config.quarantine_dir
    assert again.quarantined_files() == sorted([quarantine / a.account_id / '2026-01-10' / stray.name,
                                                quarantine / unknown.parent.parent.name / '2026-01-10' / unknown.name])
    assert (quarantine / a.account_id / '2026-01-10' / stray.name).read_bytes() == b'no row names me'
    assert ('startup: 0 temp files removed, 0 purges run, 2 files with no row moved to quarantine, 1 other files left'
            in caplog.text)
    for name in (stray.name, unknown.name, a.account_id):
        assert name not in caplog.text


def test_purge_rows_name_the_version_file(harness, client):
    a = harness.account()
    assert put(client, a, db_key(), b'to be deleted').status_code == 201
    file = harness.file_of(a, db_key())
    harness.clock.advance(36 * 86400000)
    reached = threading.Event()
    harness.storage.hooks['delete-committed'] = reached.set
    assert client.delete('/v1/objects/' + db_key(), headers=a.headers).status_code == 204
    assert reached.is_set() and harness.object_files() == []
    assert harness.rows('SELECT count(*) FROM file_purge') == [(0,)]
    with db.transaction(harness.config.database_path) as conn:
        purge_id = storages.queue_purge(conn, a.account_id, file, 1)
    assert harness.rows('SELECT file FROM file_purge WHERE id = ?', (purge_id,)) == [(file,)]
