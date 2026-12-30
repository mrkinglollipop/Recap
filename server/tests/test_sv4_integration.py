"""Run the actual maintenance loop and local restore CLI, rather than only their component functions."""
import hashlib
import hmac
import json
import time

from conftest import Harness, journal_key, put
from recap_server import __main__ as cli, db
from recap_server.config import DAY_MS, MINUTE_MS
from softkey import SoftKey
from test_passkeys import add


def test_running_service_completes_due_deletion_without_a_restart(tmp_path):
    h = Harness(tmp_path, maintenance_seconds=0.01)
    a = h.account()
    with h.client() as client:
        assert put(client, a, journal_key(), b'journal').status_code == 201
        assert client.post('/v1/me/deletion', headers=a.headers).status_code == 200
        h.clock.advance(7 * DAY_MS)
        deadline = time.monotonic() + 5
        while h.rows('SELECT id FROM account') and time.monotonic() < deadline:
            time.sleep(0.01)
        assert h.rows('SELECT id FROM account') == []
        # Cleanup follows the commit, so allow the same iteration to finish removing files.
        while h.object_files() and time.monotonic() < deadline:
            time.sleep(0.01)
        assert h.object_files() == []
    assert h.app.state.context.supervisor is not None


def test_local_cli_reconcile_exports_records_and_deletes_account(tmp_path, monkeypatch, capsys):
    h = Harness(tmp_path)
    a = h.account()
    records = tmp_path / 'deleted.json'
    records.write_text(json.dumps([{'accountId': a.account_id, 'deletedAt': 1}]))
    monkeypatch.setenv('RECAP_DATA_DIR', str(h.data_dir))
    cli.main(['reconcile-deletions', str(records)])
    assert capsys.readouterr().out.strip() == 'Reconciled: 1'
    assert h.rows('SELECT id FROM account') == []
    cli.main(['export-deletions'])
    assert json.loads(capsys.readouterr().out) == [{'accountId': a.account_id, 'deletedAt': 1}]


def test_startup_replays_a_deletion_log_before_serving(tmp_path):
    h = Harness(tmp_path)
    a = h.account()
    with h.client() as client:
        put(client, a, journal_key(), b'j')
    with db.transaction(h.config.database_path) as conn:
        conn.execute('INSERT INTO deletion_log VALUES (?, ?)', (a.account_id, h.clock.now_ms()))
    with h.client() as client:
        assert client.get('/v1/me', headers=a.headers).status_code == 401
    assert h.object_files() == []


def test_address_limit_does_not_block_a_different_network(tmp_path):
    from fastapi.testclient import TestClient
    h = Harness(tmp_path)
    a = h.account()
    with h.client() as client:
        key, _ = add(client, a)
        options = client.post('/v1/passkeys/sign-in/options').json()
        digest = hmac.new(h.app.state.context.passkey_rate_key, b'testclient', hashlib.sha256).hexdigest()
        with db.transaction(h.config.database_path) as conn:
            conn.execute('INSERT INTO rate_limit VALUES (?, ?, ?, 120)',
                         ('passkey-sign-in', digest, h.clock.now_ms() // (15 * MINUTE_MS) * (15 * MINUTE_MS)))
        credential = key.sign(options['challenge'])
        assert client.post('/v1/passkeys/sign-in', json={'credential': credential}).status_code == 429
        with TestClient(h.app, client=('10.0.0.2', 50000)) as another:
            assert another.post('/v1/passkeys/sign-in', json={'credential': credential}).status_code == 200


def test_missing_rename_and_an_ended_registration_session_are_refused(harness, client):
    a = harness.account()
    _, row = add(client, a)
    options = client.post('/v1/me/passkeys/options', headers=a.headers).json()
    credential = SoftKey().attest(options)
    assert client.patch('/v1/me/passkeys/' + row['id'], headers=a.headers, json={}).status_code == 422
    assert client.delete('/v1/me/sessions/current', headers=a.headers).status_code == 204
    assert client.post('/v1/me/passkeys', headers=a.headers, json={'credential': credential}).status_code == 401
    assert len(harness.rows('SELECT id FROM passkey')) == 1
