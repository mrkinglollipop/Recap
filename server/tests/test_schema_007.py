"""SV4 upgrades the merged MCP database without changing its accounts, keys, epoch or sessions."""
import shutil
from contextlib import closing

from conftest import FakeClock
from recap_server import db, migrate


def test_upgrade_from_006_preserves_existing_state(tmp_path):
    folder = tmp_path / 'migrations'
    folder.mkdir()
    files = migrate.migration_files()
    for file in files[:6]:
        shutil.copy(file, folder / file.name)
    path = tmp_path / 'old.sqlite'
    migrate.migrate(path, directory=folder, clock=FakeClock())
    aid = '00000000-0000-0000-0000-000000000001'
    with db.transaction(path) as conn:
        conn.execute('INSERT INTO account(id, created_at, deletion_requested_at) VALUES (?, 1, 2)', (aid,))
        epoch = conn.execute('SELECT * FROM server').fetchall()
    shutil.copy(files[6], folder / files[6].name)
    assert migrate.migrate(path, directory=folder, clock=FakeClock()) == ['007_passkeys_deletion.sql']
    with closing(db.connect(path)) as conn:
        assert conn.execute('SELECT id, created_at, deletion_requested_at, no_method_since FROM account').fetchall() == [(aid, 1, 2, None)]
        assert conn.execute('SELECT * FROM server').fetchall() == epoch
        assert conn.execute('SELECT * FROM apple_revoke').fetchall() == []
        assert conn.execute('SELECT * FROM apple_notification').fetchall() == []
        assert conn.execute('PRAGMA foreign_key_check').fetchall() == []
