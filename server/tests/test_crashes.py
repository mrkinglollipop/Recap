"""Kills at each named point (decision 1, decision 9) and the purge. Each kill is a real process ending with
os._exit(137) inside the request (tests/kill_put.py); the restart is a new app on the same data directory, whose
startup sweep runs before it takes a request."""
import asyncio
import logging
import os
import subprocess
import sys
import threading
from pathlib import Path

import pytest

from conftest import T0, Harness, footprint, server_log, asgi_client, db_key, put, put_headers, run, sha
from recap_server import db
from recap_server import storage as storages
from recap_server.config import DAY_MS

SCRIPT = Path(__file__).with_name('kill_put.py')


def _kill(harness, person, point, method, key, body=b'', now=T0):
    token_file = harness.root / 'token'
    token_file.write_text(person.token)
    os.chmod(token_file, 0o600)
    body_file = harness.root / 'body'
    body_file.write_bytes(body)
    env = {k: v for k, v in os.environ.items() if not k.startswith('RECAP_')}
    env['PYTHONPATH'] = os.pathsep.join([str(Path(__file__).parent.parent), env.get('PYTHONPATH', '')])
    done = subprocess.run([sys.executable, str(SCRIPT), str(harness.data_dir), point, method, key, str(token_file),
                           person.key_id, str(body_file), str(now)], env=env, capture_output=True, text=True, timeout=120)
    assert done.returncode == 137, (done.returncode, done.stdout, done.stderr)


def _restart(root):
    """A new app on the same data directory; entering its client runs the startup sweep."""
    return Harness(root)


BODY = b'snapshot bytes ' * 1000


def test_a_kill_mid_stream_leaves_a_temp_file_that_startup_removes(tmp_path, caplog):
    harness = Harness(tmp_path)
    a = harness.account()
    _kill(harness, a, 'mid-stream', 'PUT', db_key(), BODY)
    temps = harness.temp_files()
    assert len(temps) == 1 and 0 < temps[0].stat().st_size < len(BODY)
    assert harness.rows('SELECT count(*) FROM object') == [(0,)]
    again = _restart(tmp_path)
    with caplog.at_level(logging.INFO), again.client() as client:
        assert again.temp_files() == []
        assert put(client, a, db_key(), BODY).status_code == 201
    assert ('startup: 1 temp files removed, 0 purges run, 0 files with no row moved to quarantine, 0 other files left'
            in caplog.text)


@pytest.mark.parametrize('point', ['renamed', 'row-inserted'])
def test_a_kill_after_the_rename_leaves_a_rowless_file_that_startup_quarantines(tmp_path, caplog, point):
    """Every version has its own file (SV1 fix 2), so a file no row names is no object. The sweep cannot tell it
    from a committed file whose row a restore lost, so it moves it to quarantine, never deletes it (R132)."""
    harness = Harness(tmp_path, account_quota=footprint(len(BODY)))
    a = harness.account()
    _kill(harness, a, point, 'PUT', db_key(), BODY)
    (final,) = harness.object_files()
    assert final.read_bytes() == BODY and harness.temp_files() == []
    assert harness.rows('SELECT count(*) FROM object') == [(0,)]
    again = Harness(tmp_path, account_quota=footprint(len(BODY)))
    with caplog.at_level(logging.INFO), again.client() as client:
        assert not final.exists() and again.object_files() == []
        (moved,) = again.quarantined_files()
        assert moved == again.config.quarantine_dir / a.account_id / '2026-01-10' / final.name
        assert moved.read_bytes() == BODY
        assert client.get('/v1/objects', headers=a.headers).json() == {'items': [], 'next': None}
        assert client.get('/v1/objects/' + db_key(), headers=a.headers).status_code == 404
        assert client.head('/v1/objects/' + db_key(), headers=a.headers).status_code == 404
        retried = b'retried bytes! ' * 1000
        assert len(retried) == len(BODY)  # the quarantined file does not count against the quota
        assert put(client, a, db_key(), retried).status_code == 201
        assert client.get('/v1/objects/' + db_key(), headers=a.headers).content == retried
    assert ('startup: 0 temp files removed, 0 purges run, 1 files with no row moved to quarantine, 0 other files left'
            in caplog.text)
    assert a.account_id not in server_log(caplog) and db_key() not in server_log(caplog)
    assert final.name not in server_log(caplog)


def test_a_kill_after_the_commit_is_a_412_then_a_matching_head(tmp_path):
    harness = Harness(tmp_path)
    a = harness.account()
    _kill(harness, a, 'committed', 'PUT', db_key(), BODY)
    again = _restart(tmp_path)
    with again.client() as client:
        retry = put(client, a, db_key(), BODY)
        assert retry.status_code == 412 and retry.json() == {'error': 'exists'}
        head = client.head('/v1/objects/' + db_key(), headers=a.headers)
        assert (int(head.headers['content-length']), head.headers['x-recap-sha256']) == (len(BODY), sha(BODY))


def test_a_kill_after_a_deletes_commit_is_purged_at_startup(tmp_path):
    harness = Harness(tmp_path)
    a = harness.account()
    with harness.client() as client:
        assert put(client, a, db_key(), BODY).status_code == 201
    final = harness.path_of(a, db_key())
    _kill(harness, a, 'delete-committed', 'DELETE', db_key(), now=T0 + 36 * DAY_MS)
    assert final.exists()
    assert harness.rows('SELECT count(*) FROM object') == [(0,)]
    assert len(harness.rows('SELECT id FROM file_purge')) == 1
    again = _restart(tmp_path)
    with again.client():
        assert not final.exists()
        assert again.rows('SELECT count(*) FROM file_purge') == [(0,)]


def test_the_purge_keeps_a_file_a_live_row_names(harness, client):
    a = harness.account()
    put(client, a, db_key(), BODY)
    with db.transaction(harness.config.database_path) as conn:
        storages.queue_purge(conn, a.account_id, harness.file_of(a, db_key()), T0)
    assert storages.run_purges(harness.config.database_path, harness.storage) == 1
    assert harness.path_of(a, db_key()).read_bytes() == BODY
    assert harness.rows('SELECT count(*) FROM file_purge') == [(0,)]


def test_a_put_of_the_same_key_before_the_purge_keeps_its_new_file(harness):
    a = harness.account()
    with harness.client() as client:
        put(client, a, db_key(), b'old')
    harness.clock.advance(36 * DAY_MS)
    reached, release = threading.Event(), threading.Event()

    def hold():
        reached.set()
        release.wait(10)
    harness.storage.hooks['delete-committed'] = hold
    new = b'new bytes for the same key'

    async def go():
        async with asgi_client(harness) as http:
            deleting = asyncio.create_task(http.delete('/v1/objects/' + db_key(), headers=a.headers))
            while not reached.is_set():
                await asyncio.sleep(0.01)
            recreated = await http.put('/v1/objects/' + db_key(), content=new,
                                       headers=put_headers(a, new, length=len(new)))
            release.set()
            return await deleting, recreated
    deleted, recreated = run(go())
    assert deleted.status_code == 204 and recreated.status_code == 201
    assert harness.path_of(a, db_key()).read_bytes() == new
    assert harness.object_files() == [harness.path_of(a, db_key())]  # the old version's own file was purged
    assert harness.rows('SELECT sha256 FROM object') == [(sha(new),)]
    assert harness.rows('SELECT count(*) FROM file_purge') == [(0,)]


@pytest.mark.parametrize('point,anchored', [('row-inserted', False), ('committed', True)])
def test_sv3_kill_object_and_registry_anchor_commit_together(tmp_path, point, anchored):
    from recap_server import registry
    from recap_server.config import KEY_SUPERSEDE_MS
    from recap_server.errors import Failure
    import secrets
    harness = Harness(tmp_path)
    a = harness.account()
    _kill(harness, a, point, 'PUT', db_key(), BODY)
    assert harness.rows('SELECT count(*) FROM object') == [(1 if anchored else 0,)]
    assert harness.rows('SELECT anchored_at FROM key_registry WHERE account_id = ?',
                        (a.account_id,)) == [(T0 if anchored else None,)]
    harness.clock.advance(KEY_SUPERSEDE_MS)
    with db.transaction(harness.config.database_path) as conn:
        if anchored:
            with pytest.raises(Failure) as refused:
                registry.register(conn, a.account_id, secrets.token_bytes(16), supersedes=bytes.fromhex(a.key_id),
                                  now_ms=harness.clock.now_ms(), config=harness.config)
            assert refused.value.code == 'conflict'
        else:
            assert registry.register(conn, a.account_id, secrets.token_bytes(16), supersedes=bytes.fromhex(a.key_id),
                                     now_ms=harness.clock.now_ms(), config=harness.config)['ordinal'] == 2
