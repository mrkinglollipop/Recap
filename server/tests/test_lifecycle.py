"""SV1 fixes 3 and 4: lifecycle defects of the cross-family checks, as regressions.

1. A restored older database does not name files that committed after its backup. The startup sweep cannot tell
   those from files that never committed, so it moves every file no row names to quarantine and deletes none (R132).
   A sweep that fails says so with no path, account id or file name, in the web server's own log too.
2. A PUT whose task is cancelled while a worker thread holds a step ends at once. The app's supervisor waits for the
   worker and then releases everything the PUT acquired; shutdown drains the supervisor, within a bound.
"""
import asyncio
import errno
import logging
import os
import sqlite3
import subprocess
import sys
import threading
from pathlib import Path
from types import SimpleNamespace

import pytest

from conftest import Harness, asgi_client, db_key, footprint, free_port, journal_key, put, put_headers, server_log
from recap_server import storage as storages
from recap_server import supervisor
from recap_server.objects import reservation_for

DAY = '2026-01-10'  # conftest's T0


def _copy_database(source_path, target_path):
    source, target = sqlite3.connect(source_path), sqlite3.connect(target_path)
    try:
        source.backup(target)
    finally:
        source.close()
        target.close()


# -- 1. Quarantine, never delete (R132). --------------------------------------------------------------------------------

def test_restoring_an_older_database_quarantines_the_committed_file_byte_for_byte(tmp_path, caplog):
    """Codex's sequence: back up the database, PUT a journal object (201, HEAD 200), restore the backup, start."""
    harness = Harness(tmp_path)
    a = harness.account()
    backup = tmp_path / 'older.sqlite'
    before, after = b'committed before the backup', b'committed after the backup'
    with harness.client() as client:
        assert put(client, a, journal_key(1), before).status_code == 201
        _copy_database(harness.config.database_path, backup)
        assert put(client, a, journal_key(2), after).status_code == 201
        assert client.head('/v1/objects/' + journal_key(2), headers=a.headers).status_code == 200
        kept, lost_row = harness.path_of(a, journal_key(1)), harness.path_of(a, journal_key(2))
    _copy_database(backup, harness.config.database_path)  # the restore, with the server stopped

    again = Harness(tmp_path)
    with caplog.at_level(logging.INFO), again.client() as client:
        assert client.get('/v1/objects/' + journal_key(1), headers=a.headers).content == before
        assert client.head('/v1/objects/' + journal_key(2), headers=a.headers).status_code == 404
    assert kept.read_bytes() == before
    assert not lost_row.exists()
    moved = again.config.quarantine_dir / a.account_id / DAY / lost_row.name
    assert again.quarantined_files() == [moved]
    assert moved.read_bytes() == after  # byte for byte
    text = server_log(caplog)
    assert 'startup: 0 temp files removed, 0 purges run, 1 files with no row moved to quarantine, 0 other files left' in text
    for name in (a.account_id, lost_row.name, journal_key(2)):
        assert name not in text


def test_a_second_start_moves_nothing_and_leaves_quarantine_alone(tmp_path, caplog):
    harness = Harness(tmp_path)
    a = harness.account()
    stray = harness.storage.new_location(a.account_id).path
    stray.parent.mkdir(parents=True)
    stray.write_bytes(b'no row names me')
    with harness.client():
        pass
    (moved,) = harness.quarantined_files()
    with caplog.at_level(logging.INFO), Harness(tmp_path).client():
        pass
    assert harness.quarantined_files() == [moved] and moved.read_bytes() == b'no row names me'
    assert 'startup: 0 temp files removed, 0 purges run, 0 files with no row moved to quarantine' in caplog.text


def test_the_quarantine_never_overwrites(tmp_path):
    """A file already in quarantine under the same name (moved, copied back by hand, moved again) is kept."""
    harness = Harness(tmp_path)
    a = harness.account()
    stray = harness.storage.new_location(a.account_id).path
    stray.parent.mkdir(parents=True)
    stray.write_bytes(b'the second copy')
    earlier = harness.config.quarantine_dir / a.account_id / DAY / stray.name
    earlier.parent.mkdir(parents=True)
    earlier.write_bytes(b'the first copy')
    storages.sweep(harness.config.database_path, harness.storage, now_ms=harness.clock.now_ms())
    assert earlier.read_bytes() == b'the first copy'
    assert earlier.with_name(stray.name + '.1').read_bytes() == b'the second copy'


def test_quarantine_counts_against_the_floors_and_no_quota(tmp_path):
    """Free space is measured on the data directory, and quarantine is inside it, on objects/'s file system. The quota
    is the account's rows: a quarantined file the size of the whole quota leaves room for a PUT that fills it."""
    data = b'q' * 5000
    harness = Harness(tmp_path, account_quota=footprint(len(data)))
    a = harness.account()
    stray = harness.storage.new_location(a.account_id).path
    stray.parent.mkdir(parents=True)
    stray.write_bytes(data)
    with harness.client() as client:
        assert harness.quarantined_files() != []
        assert put(client, a, db_key(), data).status_code == 201
    quarantine = harness.config.quarantine_dir
    assert quarantine.parent == harness.config.data_dir == harness.config.objects_dir.parent
    assert os.stat(quarantine).st_dev == os.stat(harness.config.objects_dir).st_dev


def test_a_move_that_fails_stops_startup_and_names_no_path(tmp_path, caplog):
    harness = Harness(tmp_path)
    a = harness.account()
    stray = harness.storage.new_location(a.account_id).path
    stray.parent.mkdir(parents=True)
    stray.write_bytes(b'cannot be moved')

    def cross_device(source, target):
        raise OSError(errno.EXDEV, f'Invalid cross-device link: {source}')
    harness.storage.rename = cross_device
    with pytest.raises(RuntimeError) as raised:
        storages.sweep(harness.config.database_path, harness.storage, now_ms=harness.clock.now_ms())
    assert str(raised.value) == 'startup sweep could not move a file to quarantine: EXDEV'
    assert stray.read_bytes() == b'cannot be moved'  # still where it was, never deleted


def test_a_failed_put_in_this_process_still_deletes_its_own_file(harness, client):
    """The process saw it fail, so it knows the file never committed (R132): nothing reaches quarantine."""
    a = harness.account()

    def fail():
        raise OSError(errno.ENOSPC, 'No space left on device')
    harness.storage.hooks['renamed'] = fail
    assert put(client, a, db_key(), b'fails after its rename').status_code == 507
    assert harness.object_files() == [] and harness.quarantined_files() == []


# -- 1b. Failures of the quarantine name nothing (SV1 fix 4). -----------------------------------------------------------

def _stray(harness, person, data=b'no row names me'):
    stray = harness.storage.new_location(person.account_id).path
    stray.parent.mkdir(parents=True, exist_ok=True)
    stray.write_bytes(data)
    return stray


def test_a_blocked_quarantine_stops_serve_and_its_log_names_no_path_or_id(tmp_path):
    """Codex's case through the real `serve` command and uvicorn's own startup-failure log: a plain file named
    `quarantine` where the directory should be. Startup stops, the object stays, and nothing printed names the data
    directory, the account or the file."""
    harness = Harness(tmp_path)
    a = harness.account()
    stray = _stray(harness, a)
    harness.config.quarantine_dir.write_bytes(b'a file where the quarantine directory goes')
    env = {k: v for k, v in os.environ.items() if not k.startswith('RECAP_')}
    env.update(RECAP_DATA_DIR=str(harness.data_dir), RECAP_HOST='127.0.0.1', RECAP_PORT=str(free_port()),
               PYTHONPATH=os.pathsep.join([str(Path(__file__).parent.parent), env.get('PYTHONPATH', '')]))
    done = subprocess.run([sys.executable, '-m', 'recap_server', 'serve'], env=env, capture_output=True, text=True,
                          timeout=60)
    output = done.stdout + done.stderr
    assert done.returncode != 0, output
    assert 'startup sweep could not move a file to quarantine: ENOTDIR' in output, output
    assert 'Application startup failed' in output, output  # uvicorn's own lifespan log
    for secret in (str(tmp_path), os.path.realpath(tmp_path), a.account_id, stray.name, 'objects/'):
        assert secret not in output, secret
    assert stray.read_bytes() == b'no row names me'


@pytest.mark.parametrize('step', ['mkdir', 'fsync_dir', 'rename'])
def test_every_step_of_the_quarantine_fails_without_a_path(tmp_path, step):
    harness = Harness(tmp_path)
    a = harness.account()
    stray = _stray(harness, a)
    real = getattr(harness.storage, step)
    quarantine = str(harness.config.quarantine_dir)

    def failing(*args):
        if any(str(arg).startswith(quarantine) for arg in args):
            raise OSError(errno.EIO, f'I/O error on {args[0]}')
        return real(*args)
    setattr(harness.storage, step, failing)
    with pytest.raises(storages.SweepFailed) as raised:
        storages.sweep(harness.config.database_path, harness.storage, now_ms=harness.clock.now_ms())
    assert str(raised.value) == 'startup sweep could not move a file to quarantine: EIO'
    assert raised.value.__cause__ is None and raised.value.__suppress_context__
    assert stray.read_bytes() == b'no row names me'


def test_a_failure_clearing_temp_files_names_no_path(tmp_path):
    harness = Harness(tmp_path)
    a = harness.account()
    temp = harness.storage.new_location(a.account_id).dir / '.tmp-0123'
    temp.parent.mkdir(parents=True)
    temp.write_bytes(b'half a body')

    def failing(path):
        raise PermissionError(errno.EACCES, f'Permission denied: {path}')
    harness.storage.unlink = failing
    with pytest.raises(storages.SweepFailed) as raised:
        storages.sweep(harness.config.database_path, harness.storage, now_ms=harness.clock.now_ms())
    assert str(raised.value) == 'startup sweep could not clear temp files and purges: EACCES'


# -- 2. Cancellation (SV1 fix 4). ---------------------------------------------------------------------------------------

class Pause:
    """Holds one step of a PUT in its worker thread until released."""

    def __init__(self, harness, phase):
        self.entered, self.release = threading.Event(), threading.Event()
        context, storage = harness.app.state.context, harness.storage
        if phase == 'reserve':
            real = context.capacity.reserve

            def reserve(*args):
                self.hold()
                return real(*args)
            context.capacity.reserve = reserve
        elif phase == 'begin':
            real = storage.begin

            def begin(location):
                self.hold()
                return real(location)
            storage.begin = begin
        elif phase == 'write':
            real = storage.write

            def write(file, data):
                self.hold()
                return real(file, data)
            storage.write = write
        else:
            storage.hooks['row-inserted'] = self.hold

    def hold(self):
        if not self.release.is_set():
            self.entered.set()
            assert self.release.wait(10)

    async def reached(self):
        for _ in range(2000):
            if self.entered.is_set():
                return
            await asyncio.sleep(0.005)
        raise AssertionError('the worker never reached the paused step')


def _held(harness):
    context = harness.app.state.context
    return context.capacity.held(), dict(context.inflight), len(harness.temp_files())


DATA = b'c' * 1000


def _start_put(http, person, key):
    return asyncio.ensure_future(http.put('/v1/objects/' + key, content=DATA,
                                          headers=put_headers(person, DATA, length=len(DATA))))


@pytest.mark.parametrize('phase', ['reserve', 'begin', 'write', 'commit'])
def test_a_cancelled_put_ends_promptly_and_its_worker_is_cleaned_up_after(tmp_path, phase):
    """The request is cancelled (twice) while its worker is blocked: it ends within a few event-loop turns, not when
    the worker does. What the worker holds stays held, and supervised, until the worker is released; then the
    supervisor removes the temp file and releases the reservation and the in-flight count. The headroom is exactly
    one reservation, so a leak would turn the next PUT into a 507."""
    harness = Harness(tmp_path)
    a = harness.account()
    context = harness.app.state.context
    harness.disk.free = harness.config.disk_floor + reservation_for(harness.config, len(DATA))[0]
    pause = Pause(harness, phase)

    async def go():
        async with asgi_client(harness) as http:
            request = _start_put(http, a, journal_key(1))
            await pause.reached()
            try:
                request.cancel()
                await asyncio.sleep(0)
                request.cancel()
                # Let cancellation and shield callbacks run, but don't let the
                # request wait for a timer or for the still-blocked worker.
                for _ in range(10):
                    if request.done():
                        break
                    await asyncio.sleep(0)
                assert request.cancelled(), 'cancellation did not finish within ten event-loop turns'
                while_blocked = (context.supervisor.pending(), _held(harness))
            finally:
                pause.release.set()
            unfinished = await context.supervisor.drain(5)
            after = _held(harness)
            following = await http.put('/v1/objects/' + journal_key(2), content=DATA,
                                       headers=put_headers(a, DATA, length=len(DATA)))
            return while_blocked, unfinished, after, following
    (supervised, held), unfinished, after, following = asyncio.run(go())
    assert supervised == 1
    assert held[1] == {a.account_id: 1}  # the in-flight count stays until the worker is done
    assert held[0] == (0 if phase == 'reserve' else 1)
    assert held[2] == (1 if phase == 'write' else 0)  # the begin worker had not made its temp file yet
    assert unfinished == 0
    assert after == (0, {}, 0)
    assert following.status_code == 201
    rows = [key for (key,) in harness.rows('SELECT key FROM object ORDER BY key')]
    # Cancelled inside the commit, the commit still finished: the row and its file are there, as after a lost answer.
    assert rows == ([journal_key(1), journal_key(2)] if phase == 'commit' else [journal_key(2)])
    assert len(harness.object_files()) == len(rows)


def test_shutdown_drains_the_supervisor(tmp_path, monkeypatch):
    harness = Harness(tmp_path)
    a = harness.account()
    context = harness.app.state.context
    pause = Pause(harness, 'write')

    async def lifetime():
        async with harness.app.router.lifespan_context(harness.app):
            async with asgi_client(harness) as http:
                request = _start_put(http, a, journal_key(1))
                await pause.reached()
                request.cancel()
                await asyncio.wait({request}, timeout=10)
                assert request.cancelled() and context.supervisor.pending() == 1

    async def go():
        draining, drained = asyncio.Event(), asyncio.Event()
        real_drain = context.supervisor.drain

        async def drain(timeout):
            draining.set()
            result = await real_drain(timeout)
            drained.set()
            return result

        monkeypatch.setattr(context.supervisor, 'drain', drain)
        app = asyncio.create_task(lifetime())
        try:
            await asyncio.wait_for(draining.wait(), timeout=10)
            assert not drained.is_set() and context.supervisor.pending() == 1
        finally:
            pause.release.set()
            await asyncio.wait_for(app, timeout=10)
        return context.supervisor.pending(), _held(harness)

    pending, held = asyncio.run(go())
    assert pending == 0 and held == (0, {}, 0)


def test_the_shutdown_drain_is_bounded(tmp_path, caplog, monkeypatch):
    harness = Harness(tmp_path, shutdown_drain_seconds=0.2)
    a = harness.account()
    context = harness.app.state.context
    pause = Pause(harness, 'write')

    async def go():
        loop = asyncio.get_running_loop()
        now = 0.0
        waits = []

        async def expire(tasks, *, timeout):
            nonlocal now
            waits.append(timeout)
            assert all(not task.done() for task in tasks)
            now += timeout
            return set(), tasks

        clock = SimpleNamespace(time=lambda: now, create_task=loop.create_task)
        try:
            with monkeypatch.context() as shutdown, caplog.at_level(logging.WARNING):
                shutdown.setattr(supervisor, 'asyncio', SimpleNamespace(get_running_loop=lambda: clock, wait=expire))
                async with harness.app.router.lifespan_context(harness.app):
                    async with asgi_client(harness) as http:
                        request = _start_put(http, a, journal_key(1))
                        await pause.reached()
                        request.cancel()
                        await asyncio.wait({request}, timeout=10)
                        assert request.cancelled()
                assert waits == [0.2]
            left = context.supervisor.pending()
        finally:
            pause.release.set()
        await context.supervisor.drain(5)  # the worker ends; its cleanup still runs
        return left, _held(harness)
    left, held = asyncio.run(go())
    assert left == 1
    assert 'shutdown: 1 cleanups unfinished' in caplog.text
    assert held == (0, {}, 0)
