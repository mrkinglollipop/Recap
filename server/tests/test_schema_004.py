"""R153's held marker survives reopen and upgrades existing candidate rows conservatively."""
import shutil
import sqlite3
import uuid
from contextlib import closing

import pytest

from conftest import FakeClock
from recap_server import db, migrate


def test_003_upgrade_preserves_keys_and_defaults_existing_rows_to_non_held(tmp_path):
    folder = tmp_path / 'migrations'
    folder.mkdir()
    paths = migrate.migration_files()
    for source in paths[:3]:
        shutil.copy(source, folder / source.name)
    path = tmp_path / 'database.sqlite'
    migrate.migrate(path, directory=folder, clock=FakeClock())
    account, key = str(uuid.uuid4()), b'k' * 16
    with db.transaction(path) as conn:
        conn.execute('INSERT INTO account(id, created_at) VALUES (?, 1)', (account,))
        conn.execute('INSERT INTO key_registry(account_id, key_id, ordinal, registered_at) VALUES (?, ?, 1, 1)',
                     (account, key))
        before = conn.execute('SELECT * FROM key_registry').fetchall()
        epoch = conn.execute('SELECT epoch FROM server').fetchone()
    shutil.copy(paths[3], folder / paths[3].name)
    assert migrate.migrate(path, directory=folder, clock=FakeClock()) == ['004_held_keys.sql']
    with closing(db.connect(path)) as conn:
        assert conn.execute('SELECT * FROM key_registry').fetchall() == [(*before[0], 0)]
        assert conn.execute('SELECT epoch FROM server').fetchone() == epoch
        for held in (None, -1, 2):
            with pytest.raises(sqlite3.IntegrityError):
                conn.execute('UPDATE key_registry SET held = ?', (held,))
        conn.execute('UPDATE key_registry SET held = 1')
        assert conn.execute('PRAGMA foreign_key_check').fetchall() == []
    with closing(db.connect(path)) as conn:
        assert conn.execute('SELECT held FROM key_registry').fetchall() == [(1,)]
