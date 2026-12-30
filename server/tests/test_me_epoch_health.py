"""GET /v1/me, the epoch (addendum 4.2), and GET /v1/health."""
import os
import sqlite3
import subprocess
import sys

from conftest import FakeClock, Harness
from recap_server import db, epoch
from recap_server.migrate import migrate


def _epoch(path):
    conn = db.connect(path)
    try:
        return epoch.current(conn)
    finally:
        conn.close()


def test_me_says_who_and_whether_writer(harness, client):
    writer = harness.account()
    reader = harness.session(writer)
    current = _epoch(harness.config.database_path)
    assert client.get('/v1/me', headers=writer.headers).json() == {
        'accountId': writer.account_id, 'epoch': current, 'writer': True, 'methods': {'apple': False, 'passkeys': 0}, 'events': [],
        'deletion': {'requestedAt': None, 'scheduledFor': None, 'reason': None}}
    assert client.get('/v1/me', headers=reader.headers).json() == {
        'accountId': writer.account_id, 'epoch': current, 'writer': False, 'methods': {'apple': False, 'passkeys': 0}, 'events': [],
        'deletion': {'requestedAt': None, 'scheduledFor': None, 'reason': None}}
    assert client.get('/v1/me').status_code == 401


def test_two_new_databases_get_different_epochs(tmp_path):
    one, two = Harness(tmp_path / 'one'), Harness(tmp_path / 'two')
    first, second = _epoch(one.config.database_path), _epoch(two.config.database_path)
    assert first != second and len(first) == 32 and int(first, 16) >= 0
    created, = one.rows('SELECT epoch_created_at FROM server')[0]
    assert created == one.clock.now_ms()


def test_reopening_and_migrating_again_keeps_the_epoch(harness):
    path = harness.config.database_path
    before = _epoch(path)
    assert migrate(path, clock=FakeClock()) == []
    with harness.client() as client:
        assert client.get('/v1/me', headers=harness.account().headers).json()['epoch'] == before
    assert _epoch(path) == before


def test_rotate_changes_the_epoch(harness):
    path = harness.config.database_path
    before = _epoch(path)
    with db.transaction(path) as conn:
        after = epoch.rotate(conn, now_ms=5)
    assert after != before and _epoch(path) == after
    assert harness.rows('SELECT epoch_created_at FROM server') == [(5,)]


def test_the_rotate_epoch_command(harness):
    path = harness.config.database_path
    before = _epoch(path)
    env = {k: v for k, v in os.environ.items() if not k.startswith('RECAP_')}
    env['RECAP_DATA_DIR'] = str(harness.data_dir)
    done = subprocess.run([sys.executable, '-m', 'recap_server', 'rotate-epoch'], env=env, capture_output=True,
                          text=True, timeout=60)
    assert done.returncode == 0, done.stderr
    after = _epoch(path)
    assert after != before and before not in done.stdout + done.stderr and after not in done.stdout + done.stderr


def test_health_needs_no_token_and_carries_no_account_data(harness, client):
    a = harness.account()
    ok = client.get('/v1/health')
    assert ok.status_code == 200 and ok.json() == {'ok': True}
    assert a.account_id not in ok.text and _epoch(harness.config.database_path) not in ok.text
    harness.disk.free = harness.config.disk_floor - 1
    low = client.get('/v1/health')
    assert low.status_code == 503 and low.json() == {'error': 'disk-low'} and low.headers['retry-after'] == '5'
    harness.disk.free = harness.config.disk_floor
    assert client.get('/v1/health').status_code == 200


def test_health_is_503_when_the_database_will_not_open(harness, client):
    for name in os.listdir(harness.data_dir):
        if name.startswith('recap-server.sqlite'):
            os.unlink(harness.data_dir / name)
    response = client.get('/v1/health')
    assert response.status_code == 503 and response.json() == {
        'error': 'database-unavailable', 'message': 'The database is unavailable.'}
    assert response.headers['retry-after'] == '5'
    assert not harness.config.database_path.exists()


def test_health_database_open_failure_has_a_static_response(client, monkeypatch, caplog):
    detail = 'cannot open /private/example-sensitive-database.sqlite'

    def cannot_open(*_args, **_kwargs):
        raise sqlite3.OperationalError(detail)

    monkeypatch.setattr(db, 'connect', cannot_open)
    response = client.get('/v1/health')
    assert response.status_code == 503 and response.json() == {
        'error': 'database-unavailable', 'message': 'The database is unavailable.'}
    assert response.headers['retry-after'] == '5'
    assert detail not in response.text + caplog.text
    assert 'health database check failed: OperationalError' in caplog.text
