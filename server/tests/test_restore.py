"""Ordinary stopped-server backup restore and failure recovery."""
import sqlite3
import subprocess
import sys
import uuid
from pathlib import Path

import pytest

from recap_server import restore
from recap_server.__main__ import main


def _backup(path):
    target = path.parent / 'hourly-backup.sqlite'
    source = sqlite3.connect(path)
    dest = sqlite3.connect(target)
    try:
        source.backup(dest)
    finally:
        dest.close()
        source.close()
    return target


def test_restore_refuses_a_bad_backup_without_touching_the_live_database(harness, tmp_path, monkeypatch):
    h = harness
    person = h.account()
    epoch_before = h.rows('SELECT epoch FROM server')[0][0]
    bad = tmp_path / 'not-a-backup.sqlite'
    bad.write_bytes(b'not sqlite')
    monkeypatch.setenv('RECAP_DATA_DIR', str(h.data_dir))
    with pytest.raises(SystemExit):
        main(['restore', str(bad)])
    assert h.rows('SELECT epoch FROM server')[0][0] == epoch_before
    assert h.rows('SELECT count(*) FROM account WHERE id=?', (person.account_id,)) == [(1,)]


def test_failure_before_the_final_rename_keeps_the_old_database_openable(
        harness, tmp_path, monkeypatch):
    h = harness
    h.account()
    live = h.config.database_path
    backup = _backup(live)
    marker = h.account()
    epoch_before = h.rows('SELECT epoch FROM server')[0][0]
    real_replace = restore.os.replace

    def fail_on_final(src, dst):
        if Path(src).name.startswith('.restore-') and Path(dst) == live:
            raise OSError('injected failure right before final rename')
        return real_replace(src, dst)

    monkeypatch.setenv('RECAP_DATA_DIR', str(h.data_dir))
    monkeypatch.setattr(restore.os, 'replace', fail_on_final)
    with pytest.raises(SystemExit):
        main(['restore', str(backup)])
    monkeypatch.setattr(restore.os, 'replace', real_replace)
    with sqlite3.connect(live) as conn:
        assert conn.execute('PRAGMA integrity_check').fetchall() == [('ok',)]
        assert conn.execute('SELECT count(*) FROM account WHERE id=?', (marker.account_id,)).fetchone() == (1,)
    assert h.rows('SELECT epoch FROM server')[0][0] == epoch_before
    assert not list(h.data_dir.glob('.restore-*'))


def test_restore_refuses_while_another_process_has_the_database_open(
        harness, tmp_path, monkeypatch):
    h = harness
    h.account()
    live = h.config.database_path
    holder = subprocess.Popen(
        [sys.executable, '-c', 'import sys,time; f=open(sys.argv[1], "rb"); print("open", flush=True); time.sleep(30)',
         str(live)], stdout=subprocess.PIPE, text=True)
    try:
        assert holder.stdout.readline().strip() == 'open'
        assert holder.pid in restore._open_holders([live])
        backup = _backup(live)
        monkeypatch.setenv('RECAP_DATA_DIR', str(h.data_dir))
        with pytest.raises(SystemExit) as refused:
            main(['restore', str(backup)])
        assert 'open by another process' in str(refused.value)
        assert live.exists()
    finally:
        holder.terminate()
        holder.wait(timeout=10)
        holder.stdout.close()

def test_restore_moves_a_damaged_live_database_and_leftover_sidecars_aside_unchanged(
        harness, monkeypatch, capsys):
    h = harness
    person = h.account()
    live = h.config.database_path
    backup = _backup(live)
    live.write_bytes(b'not a sqlite database')
    Path(str(live) + '-wal').write_bytes(b'leftover wal bytes')
    Path(str(live) + '-shm').write_bytes(b'leftover shm bytes')
    monkeypatch.setenv('RECAP_DATA_DIR', str(h.data_dir))
    main(['restore', str(backup)])
    out = capsys.readouterr().out
    assert 'could not be checkpointed; moved it aside unchanged at ' in out
    previous = Path(out.split('unchanged at ', 1)[1].strip())
    assert previous.read_bytes() == b'not a sqlite database'
    assert Path(str(previous) + '-wal').read_bytes() == b'leftover wal bytes'
    assert Path(str(previous) + '-shm').read_bytes() == b'leftover shm bytes'
    with sqlite3.connect(live) as conn:
        assert conn.execute('SELECT count(*) FROM account WHERE id=?', (person.account_id,)).fetchone() == (1,)


def test_restore_refuses_a_busy_checkpoint_and_leaves_the_live_database_intact(
        harness, monkeypatch):
    h = harness
    h.account()
    live = h.config.database_path
    backup = _backup(live)
    marker = h.account()
    def busy(_live):
        raise restore.RestoreError('live database is busy at checkpoint; stop the server first')
    monkeypatch.setattr(restore, '_checkpoint', busy)
    monkeypatch.setenv('RECAP_DATA_DIR', str(h.data_dir))
    with pytest.raises(SystemExit) as refused:
        main(['restore', str(backup)])
    assert 'busy at checkpoint' in str(refused.value)
    assert h.rows('SELECT count(*) FROM account WHERE id=?', (marker.account_id,)) == [(1,)]
    assert not list(h.data_dir.glob('.restore-*'))

def test_restore_moves_orphan_sidecars_without_replaying_them(harness, monkeypatch, capsys):
    h = harness
    person = h.account()
    live = h.config.database_path
    backup = _backup(live)
    marker = str(uuid.uuid4())
    script = """import sqlite3,os,sys
c=sqlite3.connect(sys.argv[1])
c.execute('PRAGMA journal_mode=WAL')
c.execute('PRAGMA wal_autocheckpoint=0')
c.execute('INSERT INTO account(id,created_at) VALUES (?,1)',(sys.argv[2],))
c.commit()
os._exit(0)"""
    subprocess.run([sys.executable, '-c', script, str(live), marker], check=True)
    wal, shm = Path(str(live) + '-wal'), Path(str(live) + '-shm')
    assert wal.stat().st_size > 0 and shm.exists()
    wal_bytes = wal.read_bytes()
    live.unlink()
    monkeypatch.setenv('RECAP_DATA_DIR', str(h.data_dir))
    main(['restore', str(backup)])
    out = capsys.readouterr().out
    assert 'moved leftover sidecars aside unchanged at ' in out
    previous = Path(out.split('moved leftover sidecars aside unchanged at ', 1)[1].split(' (sidecars', 1)[0])
    assert not previous.exists()
    assert Path(str(previous) + '-wal').read_bytes() == wal_bytes
    assert Path(str(previous) + '-shm').exists()
    assert not Path(str(live) + '-wal').exists()
    with sqlite3.connect(live) as conn:
        assert conn.execute('SELECT count(*) FROM account WHERE id=?', (person.account_id,)).fetchone() == (1,)
        assert conn.execute('SELECT count(*) FROM account WHERE id=?', (marker,)).fetchone() == (0,)


def test_restore_rolls_back_a_sidecar_move_failure(harness, monkeypatch):
    h = harness
    h.account()
    live = h.config.database_path
    backup = _backup(live)
    live.write_bytes(b'not a sqlite database')
    wal, shm = Path(str(live) + '-wal'), Path(str(live) + '-shm')
    wal.write_bytes(b'leftover wal bytes')
    shm.write_bytes(b'leftover shm bytes')
    real_replace = restore.os.replace

    def fail_sidecar(src, dst):
        if Path(src) == shm and Path(dst).name.startswith(live.name + '.before-'):
            raise OSError('injected sidecar move failure')
        return real_replace(src, dst)

    monkeypatch.setenv('RECAP_DATA_DIR', str(h.data_dir))
    monkeypatch.setattr(restore.os, 'replace', fail_sidecar)
    with pytest.raises(SystemExit) as refused:
        main(['restore', str(backup)])
    assert 'could not move the previous database aside' in str(refused.value)
    monkeypatch.setattr(restore.os, 'replace', real_replace)
    assert live.read_bytes() == b'not a sqlite database'
    assert wal.read_bytes() == b'leftover wal bytes'
    assert shm.read_bytes() == b'leftover shm bytes'
    assert not list(h.data_dir.glob(live.name + '.before-*'))
    assert not list(h.data_dir.glob('.restore-*'))
