"""003 is STRICT and additive; 001's unreleased per-account uniqueness follows R147."""
import shutil
import sqlite3

import pytest

from conftest import FakeClock, Harness
from recap_server import db, migrate
from registry_helpers import new_key


def test_ordinal_unique_and_key_link_constraints(harness):
    a, b = harness.account(), harness.account()
    conn = harness.connect()
    try:
        with pytest.raises(sqlite3.IntegrityError):
            conn.execute('INSERT INTO key_registry(account_id, key_id, ordinal, registered_at) VALUES (?, ?, 1, 1)',
                         (a.account_id, bytes.fromhex(new_key())))
        insert = 'INSERT INTO key_link(account_id, older_key_id, newer_key_id, link, stored_at) VALUES (?, ?, ?, ?, 1)'
        for older, newer in ((a.key_id, a.key_id), (a.key_id, b.key_id), (b.key_id, a.key_id)):
            with pytest.raises(sqlite3.IntegrityError):
                conn.execute(insert, (a.account_id, bytes.fromhex(older), bytes.fromhex(newer), b'x' * 28))
        # Same id on both accounts is allowed by 001 per R147, independently of ordinal uniqueness.
        conn.execute('INSERT INTO key_registry(account_id, key_id, ordinal, registered_at) VALUES (?, ?, 2, 1)',
                     (b.account_id, bytes.fromhex(a.key_id)))
    finally:
        conn.close()


def test_empty_migrate_has_new_event_columns_and_fresh_kind(harness):
    a = harness.account()
    conn = harness.connect()
    try:
        assert {'method', 'session_id'} <= {r[1] for r in conn.execute('PRAGMA table_info(account_event)')}
        assert 'events_seen' in {r[1] for r in conn.execute('PRAGMA table_info(session)')}
        conn.execute("INSERT INTO account_event(account_id, kind, at, session_id, method) VALUES (?, 'fresh-start', 1, ?, NULL)",
                     (a.account_id, a.session_id))
        with pytest.raises(sqlite3.IntegrityError):
            conn.execute("INSERT INTO account_event(account_id, kind, at, method) VALUES (?, 'fresh-start', 1, 'unknown')",
                         (a.account_id,))
        assert conn.execute('PRAGMA foreign_key_check').fetchall() == []
    finally:
        conn.close()


def test_001_and_002_rows_survive_003_and_epoch_stays(tmp_path):
    import uuid
    folder = tmp_path / 'migrations'
    folder.mkdir()
    paths = migrate.migration_files()
    for path in paths[:2]:
        shutil.copy(path, folder / path.name)
    path = tmp_path / 'database.sqlite'
    migrate.migrate(path, directory=folder, clock=FakeClock())
    account, session = str(uuid.uuid4()), str(uuid.uuid4())
    with db.transaction(path) as conn:
        conn.execute('INSERT INTO account(id, created_at) VALUES (?, 1)', (account,))
        conn.execute("INSERT INTO apple_identity(sub, account_id, linked_at) VALUES ('old-sub', ?, 1)", (account,))
        conn.execute("INSERT INTO session(id, account_id, token_hash, method, created_at, last_used_at) "
                     "VALUES (?, ?, ?, 'apple', 1, 1)", (session, account, 'a' * 64))
        conn.execute("INSERT INTO apple_nonce(nonce_hash, purpose, session_id, expires_at) VALUES (?, 'proof', ?, 9)",
                     ('b' * 64, session))
        conn.execute("INSERT INTO account_event(id, account_id, kind, at, device_label) VALUES (5, ?, 'apple-linked', 2, 'iPhone')",
                     (account,))
        epoch = conn.execute('SELECT epoch FROM server').fetchone()
    shutil.copy(paths[2], folder / paths[2].name)
    assert migrate.migrate(path, directory=folder, clock=FakeClock()) == ['003_keys_events_sessions.sql']
    conn = db.connect(path)
    try:
        assert conn.execute('SELECT * FROM account_event').fetchall() == [(5, account, 'apple-linked', 2, 'iPhone', None, None)]
        assert conn.execute('SELECT events_seen FROM session').fetchall() == [(0,)]
        assert conn.execute('SELECT count(*) FROM apple_nonce').fetchone() == (1,)
        assert conn.execute('SELECT count(*) FROM apple_identity').fetchone() == (1,)
        assert conn.execute('SELECT epoch FROM server').fetchone() == epoch
        assert conn.execute('PRAGMA foreign_key_check').fetchall() == []
    finally:
        conn.close()
