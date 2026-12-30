"""Delayed deletion, cancellation, complete cascades/files and replay after restoring an older database."""
import json
import uuid
from pathlib import Path

import pytest

from conftest import Person, journal_key, db_key, put
from recap_server import db, deletion, mirror, sessions
from recap_server.app import create_app
from recap_server.config import DAY_MS, MINUTE_MS
from test_schema import _fill, _tables, NOT_ACCOUNT_OWNED, BOOKKEEPING
from test_passkeys import add


def test_due_deletion_removes_mirror_oauth_tokens_and_only_unused_clients(harness, client):
    from test_mirror import upload
    from test_mirror_folders import additions
    from test_mirror_profiles import put_profile

    a, b = harness.account(), harness.account()
    for person in (a, b):
        upload(client, person, body=additions())
        put_profile(client, person.headers)
        with db.transaction(harness.config.database_path) as conn:
            _fill(conn, person.account_id, person.session_id)
            conn.execute('DELETE FROM apple_identity WHERE account_id = ?', (person.account_id,))
    a_client, = harness.rows('SELECT client_id FROM oauth_connection WHERE account_id = ?', (a.account_id,))[0]
    b_client, = harness.rows('SELECT client_id FROM oauth_connection WHERE account_id = ?', (b.account_id,))[0]
    with db.transaction(harness.config.database_path) as conn:
        # B's client is also used by A. Deleting A must leave B's connection and tokens intact.
        conn.execute('INSERT INTO oauth_connection(id, account_id, client_id, scope, resource, created_at, last_used_at) '
                     'VALUES (?, ?, ?, ?, ?, 1, 1)',
                     (str(uuid.uuid4()), a.account_id, b_client, 'recap', 'http://localhost/mcp'))
        conn.execute("INSERT INTO oauth_token VALUES (?, ?, ?, 'refresh', 9, NULL)",
                     (uuid.uuid4().hex * 2, a.account_id, conn.execute(
                         'SELECT id FROM oauth_connection WHERE account_id = ? AND client_id = ?',
                         (a.account_id, a_client)).fetchone()[0]))
    mirror_tables = [*mirror.TABLES, 'fts']
    oauth_tables = ['request', 'connection', 'code', 'token']
    tables = [f'mirror_{t}' for t in mirror_tables] + [f'oauth_{t}' for t in oauth_tables]
    before = {t: harness.rows(f'SELECT * FROM {t} WHERE account_id = ?', (b.account_id,)) for t in tables}
    assert all(before.values())
    assert client.post('/v1/me/deletion', headers=a.headers).status_code == 200
    harness.clock.advance(7 * DAY_MS)
    assert deletion.run_due(harness.config, harness.storage, now_ms=harness.clock.now_ms()) == 1
    for table in tables:
        assert harness.rows(f'SELECT * FROM {table} WHERE account_id = ?', (a.account_id,)) == [], table
        assert harness.rows(f'SELECT * FROM {table} WHERE account_id = ?', (b.account_id,)) == before[table], table
    assert harness.rows('SELECT id FROM oauth_client') == [(b_client,)]
    assert harness.rows('PRAGMA foreign_key_check') == []


def test_request_waits_seven_days_then_removes_all_rows_and_files(harness, client):
    from test_mirror import upload
    from test_mirror_folders import additions

    a, b = harness.account(), harness.account()
    other_phone = harness.session(a)
    add(client, a)
    for person in (a, b):
        upload(client, person, body=additions())
        assert put(client, person, journal_key(), b'journal').status_code == 201
        assert put(client, person, db_key(), b'snapshot').status_code == 201
        with db.transaction(harness.config.database_path) as conn:
            _fill(conn, person.account_id, person.session_id)
            conn.execute('DELETE FROM apple_identity WHERE account_id = ?', (person.account_id,))
    stray = harness.storage.root / a.account_id / 'aa' / ('a' * 32)
    stray.parent.mkdir(exist_ok=True)
    stray.write_bytes(b'orphan')
    quarantined = harness.storage.quarantine / a.account_id / '2026-01-01' / 'test'
    quarantined.parent.mkdir(parents=True)
    quarantined.write_bytes(b'old orphan')
    now = harness.clock.now_ms()
    response = client.post('/v1/me/deletion', headers=a.headers)
    assert response.status_code == 200 and response.json() == {
        'requestedAt': now, 'scheduledFor': now + 7 * DAY_MS, 'reason': 'requested'}
    assert client.get('/v1/me', headers=a.headers).status_code == 401
    me = client.get('/v1/me', headers=other_phone.headers).json()
    assert me['deletion'] == response.json()
    assert any(e['kind'] == 'deletion-requested' for e in me['events'])
    harness.clock.advance(7 * DAY_MS - 1)
    assert deletion.run_due(harness.config, harness.storage, now_ms=harness.clock.now_ms()) == 0
    assert stray.exists()
    harness.clock.advance(1)
    assert deletion.run_due(harness.config, harness.storage, now_ms=harness.clock.now_ms()) == 1
    conn = harness.connect()
    try:
        for table in _tables(conn):
            if table in NOT_ACCOUNT_OWNED | BOOKKEEPING or table == 'account':
                continue
            columns = {r[1] for r in conn.execute(f'PRAGMA table_info({table})')}
            if 'account_id' in columns:
                assert conn.execute(f'SELECT 1 FROM {table} WHERE account_id = ?', (a.account_id,)).fetchone() is None
            elif 'session_id' in columns:
                assert conn.execute(f'SELECT 1 FROM {table} WHERE session_id IN (?, ?)', (a.session_id, other_phone.session_id)).fetchone() is None
        assert conn.execute('PRAGMA foreign_key_check').fetchall() == []
    finally:
        conn.close()
    assert not (harness.storage.root / a.account_id).exists()
    assert not (harness.storage.quarantine / a.account_id).exists()
    assert len(harness.object_files()) == 2
    assert client.get('/v1/me', headers=other_phone.headers).status_code == 401
    assert client.get('/v1/me', headers=b.headers).status_code == 200
    assert harness.rows('SELECT * FROM file_purge') == []
    assert harness.rows('SELECT account_id FROM deletion_log') == [(a.account_id,)]


def test_cancel_preserves_archive_and_requires_fresh_proof(harness, client):
    a = harness.account()
    second = harness.session(a)
    assert put(client, a, journal_key(), b'j').status_code == 201
    assert client.post('/v1/me/deletion', headers=a.headers).status_code == 200
    harness.clock.advance(5 * MINUTE_MS)
    assert client.delete('/v1/me/deletion', headers=second.headers).json() == {'error': 'proof-needed'}
    with db.transaction(harness.config.database_path) as conn:
        sessions.prove(conn, second.session_id, now_ms=harness.clock.now_ms())
    assert client.delete('/v1/me/deletion', headers=second.headers).status_code == 204
    assert client.get('/v1/me', headers=second.headers).json()['deletion']['requestedAt'] is None
    assert any(e[0] == 'deletion-cancelled' for e in harness.rows('SELECT kind FROM account_event'))
    harness.clock.advance(8 * DAY_MS)
    assert deletion.run_due(harness.config, harness.storage, now_ms=harness.clock.now_ms()) == 0
    assert len(harness.object_files()) == 1


def test_revoked_apple_identity_needs_no_apple_confirmation(harness, client):
    # Release review #821: `/v1/me` reports a revoked identity as no Apple method, so a passkey session asks with no body.
    a = harness.account()
    add(client, a)
    with db.transaction(harness.config.database_path) as conn:
        now = harness.clock.now_ms()
        conn.execute('INSERT INTO apple_identity(sub, account_id, linked_at, revoked_at) VALUES (?, ?, ?, ?)',
                     ('revoked.sub', a.account_id, now, now))
    assert client.get('/v1/me', headers=a.headers).json()['methods']['apple'] is False
    response = client.post('/v1/me/deletion', headers=a.headers, content=b'{}')
    assert response.status_code == 200 and response.json()['reason'] == 'requested'


def test_cleanup_failure_after_commit_is_retried_at_startup(harness, client, monkeypatch):
    a = harness.account()
    put(client, a, journal_key(), b'j')
    client.post('/v1/me/deletion', headers=a.headers)
    harness.clock.advance(7 * DAY_MS)
    real_unlink = harness.storage.unlink
    def broken(_path):
        raise OSError('test failure')
    monkeypatch.setattr(harness.storage, 'unlink', broken)
    with pytest.raises(OSError):
        deletion.run_due(harness.config, harness.storage, now_ms=harness.clock.now_ms())
    assert harness.rows('SELECT * FROM account') == []
    assert len(harness.rows('SELECT * FROM file_purge')) == 1
    monkeypatch.setattr(harness.storage, 'unlink', real_unlink)
    with harness.client():
        pass
    assert harness.object_files() == []
    assert harness.rows('SELECT * FROM file_purge') == []


def test_reconcile_deletes_again_after_database_and_files_are_restored(harness, client, tmp_path):
    a, b = harness.account(), harness.account()
    put(client, a, journal_key(), b'a')
    put(client, b, journal_key(), b'b')
    snapshot = tmp_path / 'before.sqlite'
    import sqlite3
    with sqlite3.connect(snapshot) as backup:
        conn = harness.connect()
        conn.backup(backup)
        conn.close()
    old_file = harness.path_of(a, journal_key())
    old_bytes = old_file.read_bytes()
    client.post('/v1/me/deletion', headers=a.headers)
    harness.clock.advance(7 * DAY_MS)
    deletion.run_due(harness.config, harness.storage, now_ms=harness.clock.now_ms())
    records = deletion.exported(harness.config)
    assert records == [{'accountId': a.account_id, 'deletedAt': harness.clock.now_ms()}]
    with sqlite3.connect(snapshot) as backup:
        conn = harness.connect()
        backup.backup(conn)
        conn.close()
    old_file.parent.mkdir(parents=True, exist_ok=True)
    old_file.write_bytes(old_bytes)
    assert len(harness.rows('SELECT id FROM account')) == 2
    assert deletion.reconcile(harness.config, harness.storage, records, now_ms=harness.clock.now_ms()) == 1
    assert harness.rows('SELECT id FROM account') == [(b.account_id,)]
    assert not old_file.exists()
    assert deletion.reconcile(harness.config, harness.storage, records, now_ms=harness.clock.now_ms()) == 1
    assert len(harness.object_files()) == 1


def test_reconcile_validates_entire_input_before_deleting(harness, client):
    a = harness.account()
    with pytest.raises(ValueError):
        deletion.reconcile(harness.config, harness.storage, [
            {'accountId': a.account_id, 'deletedAt': 1}, {'accountId': 'bad-id', 'deletedAt': 1}], now_ms=harness.clock.now_ms())
    assert harness.rows('SELECT id FROM account') == [(a.account_id,)]


def test_method_return_rescues_automatic_but_not_explicit_deletion(harness, client):
    a = harness.account()
    with db.transaction(harness.config.database_path) as conn:
        conn.execute('UPDATE account SET no_method_since = ?', (harness.clock.now_ms(),))
    add(client, a)
    assert harness.rows('SELECT no_method_since FROM account') == [(None,)]
    second = harness.session(a)
    client.post('/v1/me/deletion', headers=a.headers)
    add(client, second)
    harness.clock.advance(7 * DAY_MS)
    assert deletion.run_due(harness.config, harness.storage, now_ms=harness.clock.now_ms()) == 1


def test_deletion_log_lasts_eight_days_after_completion(harness, client):
    a = harness.account()
    client.post('/v1/me/deletion', headers=a.headers)
    harness.clock.advance(7 * DAY_MS)
    deletion.run_due(harness.config, harness.storage, now_ms=harness.clock.now_ms())
    harness.clock.advance(8 * DAY_MS)
    deletion.run_due(harness.config, harness.storage, now_ms=harness.clock.now_ms())
    assert len(deletion.exported(harness.config)) == 1
    harness.clock.advance(1)
    deletion.run_due(harness.config, harness.storage, now_ms=harness.clock.now_ms())
    assert deletion.exported(harness.config) == []
