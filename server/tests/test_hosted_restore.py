"""Restoring a backup discards hosted state before it can return or dispatch again."""
import asyncio
import json
import sqlite3
import subprocess
import sys
import uuid
from pathlib import Path
from types import SimpleNamespace

import pytest

from recap_server import db, hosted_delete, hosted_invites, hosted_jobs, hosted_restore
from recap_server.__main__ import main
from recap_server.processing import store as stores
from test_processing_store import master_harness, seed, snapshot


@pytest.fixture
def hosted_harness(tmp_path, monkeypatch):
    secret = tmp_path / 'upstream'
    secret.write_text('synthetic-secret-not-a-provider-key\n')

    async def idle(_ctx):
        await asyncio.Event().wait()

    monkeypatch.setattr(hosted_jobs, 'worker', idle)
    return master_harness(
        tmp_path, hosted_enabled=True, hosted_budget_microusd=1_000_000,
        hosted_recap_limit=1, hosted_summary_limit=1,
        hosted_endpoint='https://provider.example/v1/chat/completions', hosted_model='fixture-model',
        hosted_key_file=secret, hosted_input_per_million=1_000_000, hosted_output_per_million=2_000_000,
    )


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


def _job_id():
    return str(uuid.uuid4())


def test_restore_discards_all_hosted_state_before_dispatch_and_preserves_ordinary_data(
        hosted_harness, tmp_path, monkeypatch, capsys):
    h = hosted_harness
    person = h.account()
    with db.transaction(h.config.database_path) as conn:
        hosted_invites.enroll(conn, person.account_id, now_ms=h.clock.now_ms())
        scope = hosted_delete.storage_account(conn, person.account_id, now_ms=h.clock.now_ms())
        hosted_invites.create(conn, now_ms=h.clock.now_ms(), expires_at_ms=h.clock.now_ms() + 3600_000)
        conn.execute('UPDATE hosted_spend_total SET spent_microusd=777 WHERE one=1')
        ask_exchange = str(uuid.uuid4())
        conn.execute("INSERT INTO hosted_ask_exchange(account_id,id,admitted_at,expires_at,state) "
                     "VALUES (?,?,?,?,'active')",
                     (person.account_id, ask_exchange, h.clock.now_ms(), h.clock.now_ms() + 3600_000))
        conn.execute("INSERT INTO hosted_ask_round(account_id,exchange_id,round,digest,state,finish_reason,created_at) "
                     "VALUES (?,?,0,?,'completed','stop',?)",
                     (person.account_id, ask_exchange, 'a' * 64, h.clock.now_ms()))
        conn.execute("INSERT INTO hosted_usage_reservation(account_id,feature,operation_id,units,reserved_at,state) "
                     "VALUES (?,'audio',?,500,?,'received')",
                     (person.account_id, _job_id(), h.clock.now_ms()))
    seed(h, SimpleNamespace(account_id=person.account_id))
    kept = snapshot(h, person)
    scope_person = SimpleNamespace(account_id=scope)
    seed(h, scope_person)
    job = _job_id()
    body = json.dumps({'kind': 'recap', 'requests': [
        {'messages': [{'role': 'user', 'content': 'synthetic text'}]}]}).encode()
    with h.client() as client:
        assert client.put(f'/v1/hosted/jobs/{job}', headers=person.headers, content=body).status_code == 202
        assert client.delete(f'/v1/hosted/jobs/{job}', headers=person.headers).status_code == 200
        # One cancelled receipt and one queued job are present when the backup is taken.
        job = _job_id()
        assert client.put(f'/v1/hosted/jobs/{job}', headers=person.headers, content=body).status_code == 202
        epoch_before = h.rows('SELECT epoch FROM server')[0][0]
        backup = _backup(h.config.database_path)
        later = h.account()  # only the live database has this account; the old copy kept beside it should still have it
        # The live database now differs from the backup: erase the enrollment and its scope.
        from recap_server import deletion
        receipt = 'r' * 43
        assert client.put('/v1/hosted/deletion', headers=person.headers, json={'receipt': receipt}).status_code == 202
        deletion.run_due(h.config, h.storage, now_ms=h.clock.now_ms())
        assert h.rows('SELECT count(*) FROM hosted_enrollment') == [(0,)]

    # Restoring through the command must remove the older hosted snapshot, not revive it.
    monkeypatch.setenv('RECAP_DATA_DIR', str(h.data_dir))
    main(['restore', str(backup)])
    lines = capsys.readouterr().out.splitlines()
    assert lines[0] == 'Restored.' and lines[1].startswith('Previous database saved at ')
    previous = Path(lines[1].split(' at ', 1)[1])
    assert previous.parent == h.config.database_path.parent and previous.is_file()
    with sqlite3.connect(previous) as old:
        assert old.execute('PRAGMA integrity_check').fetchall() == [('ok',)]
        assert old.execute('SELECT count(*) FROM account WHERE id=?', (later.account_id,)).fetchone() == (1,)
    assert h.rows('SELECT epoch FROM server')[0][0] != epoch_before
    for table in ('hosted_job', 'hosted_job_part', 'hosted_job_charge', 'hosted_usage_reservation',
                  'hosted_spend_reservation', 'hosted_enrollment', 'hosted_invite',
                  'hosted_deletion_active', 'hosted_deletion_receipt', 'hosted_ask_exchange', 'hosted_ask_round'):
        assert h.rows(f'SELECT count(*) FROM {table}') == [(0,)], table
    assert h.rows('SELECT spent_microusd,reserved_microusd FROM hosted_spend_total') == [(777, 0)]
    assert h.rows('SELECT count(*) FROM account WHERE id=?', (scope,)) == [(0,)]
    assert h.rows('SELECT count(*) FROM processing_account_key WHERE account_id=?', (scope,)) == [(0,)]
    assert h.rows('SELECT count(*) FROM processing_segment WHERE account_id=?', (scope,)) == [(0,)]
    assert not stores.Store(h.config).account_dir(scope).exists()
    assert snapshot(h, person) == kept
    with sqlite3.connect(h.config.database_path) as restored:
        columns = {row[1] for row in restored.execute('PRAGMA table_info(processing_job)')}
    assert {'hosted_pause_error', 'hosted_pause_reset_at'} <= columns
    with h.client() as client:
        assert client.get('/v1/me', headers=person.headers).status_code == 200
        assert client.get('/v1/hosted/usage', headers=person.headers).status_code == 404
    assert not hosted_jobs.tick(h.app.state.context, send=lambda *_: pytest.fail('restored job dispatched again'))


def test_restore_refuses_a_bad_backup_without_touching_the_live_database(hosted_harness, tmp_path, monkeypatch):
    h = hosted_harness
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
        hosted_harness, tmp_path, monkeypatch):
    h = hosted_harness
    h.account()
    live = h.config.database_path
    backup = _backup(live)
    marker = h.account()
    epoch_before = h.rows('SELECT epoch FROM server')[0][0]
    real_replace = hosted_restore.os.replace

    def fail_on_final(src, dst):
        if Path(src).name.startswith('.restore-') and Path(dst) == live:
            raise OSError('injected failure right before final rename')
        return real_replace(src, dst)

    monkeypatch.setenv('RECAP_DATA_DIR', str(h.data_dir))
    monkeypatch.setattr(hosted_restore.os, 'replace', fail_on_final)
    with pytest.raises(SystemExit):
        main(['restore', str(backup)])
    monkeypatch.setattr(hosted_restore.os, 'replace', real_replace)
    with sqlite3.connect(live) as conn:
        assert conn.execute('PRAGMA integrity_check').fetchall() == [('ok',)]
        assert conn.execute('SELECT count(*) FROM account WHERE id=?', (marker.account_id,)).fetchone() == (1,)
    assert h.rows('SELECT epoch FROM server')[0][0] == epoch_before
    assert not list(h.data_dir.glob('.restore-*'))


def test_restore_refuses_while_another_process_has_the_database_open(
        hosted_harness, tmp_path, monkeypatch):
    h = hosted_harness
    h.account()
    live = h.config.database_path
    holder = subprocess.Popen(
        [sys.executable, '-c', 'import sys,time; f=open(sys.argv[1], "rb"); print("open", flush=True); time.sleep(30)',
         str(live)], stdout=subprocess.PIPE, text=True)
    try:
        assert holder.stdout.readline().strip() == 'open'
        assert holder.pid in hosted_restore._open_holders([live])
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
        hosted_harness, monkeypatch, capsys):
    h = hosted_harness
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


def test_restore_preserves_committed_wal_frames_in_the_saved_old_database(
        hosted_harness, monkeypatch, capsys):
    h = hosted_harness
    h.account()
    live = h.config.database_path
    backup = _backup(live)
    marker = str(uuid.uuid4())
    script = """import sqlite3,os,sys
c=sqlite3.connect(sys.argv[1])
c.execute('PRAGMA journal_mode=WAL')
c.execute('PRAGMA wal_autocheckpoint=0')
c.execute('INSERT INTO account(id,created_at) VALUES (?,1)',(sys.argv[2],))
c.execute('UPDATE hosted_spend_total SET spent_microusd=975 WHERE one=1')
c.commit()
os._exit(0)"""
    subprocess.run([sys.executable, '-c', script, str(live), marker], check=True)
    assert Path(str(live) + '-wal').stat().st_size > 0
    monkeypatch.setenv('RECAP_DATA_DIR', str(h.data_dir))
    main(['restore', str(backup)])
    lines = capsys.readouterr().out.splitlines()
    assert lines[1].startswith('Previous database saved at ')
    previous = Path(lines[1].split(' at ', 1)[1])
    with sqlite3.connect(previous) as old:
        assert old.execute('PRAGMA integrity_check').fetchall() == [('ok',)]
        assert old.execute('SELECT count(*) FROM account WHERE id=?', (marker,)).fetchone() == (1,)
    assert h.rows('SELECT spent_microusd FROM hosted_spend_total') == [(975,)]


def test_restore_refuses_a_busy_checkpoint_and_leaves_the_live_database_intact(
        hosted_harness, monkeypatch):
    h = hosted_harness
    h.account()
    live = h.config.database_path
    backup = _backup(live)
    marker = h.account()
    def busy(_live):
        raise hosted_restore.RestoreError('live database is busy at checkpoint; stop the server first')
    monkeypatch.setattr(hosted_restore, '_checkpoint', busy)
    monkeypatch.setenv('RECAP_DATA_DIR', str(h.data_dir))
    with pytest.raises(SystemExit) as refused:
        main(['restore', str(backup)])
    assert 'busy at checkpoint' in str(refused.value)
    assert h.rows('SELECT count(*) FROM account WHERE id=?', (marker.account_id,)) == [(1,)]
    assert not list(h.data_dir.glob('.restore-*'))

def test_restore_moves_orphan_sidecars_without_replaying_them(hosted_harness, monkeypatch, capsys):
    h = hosted_harness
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


def test_restore_rolls_back_a_sidecar_move_failure(hosted_harness, monkeypatch):
    h = hosted_harness
    h.account()
    live = h.config.database_path
    backup = _backup(live)
    live.write_bytes(b'not a sqlite database')
    wal, shm = Path(str(live) + '-wal'), Path(str(live) + '-shm')
    wal.write_bytes(b'leftover wal bytes')
    shm.write_bytes(b'leftover shm bytes')
    real_replace = hosted_restore.os.replace

    def fail_sidecar(src, dst):
        if Path(src) == shm and Path(dst).name.startswith(live.name + '.before-'):
            raise OSError('injected sidecar move failure')
        return real_replace(src, dst)

    monkeypatch.setenv('RECAP_DATA_DIR', str(h.data_dir))
    monkeypatch.setattr(hosted_restore.os, 'replace', fail_sidecar)
    with pytest.raises(SystemExit) as refused:
        main(['restore', str(backup)])
    assert 'could not move the previous database aside' in str(refused.value)
    monkeypatch.setattr(hosted_restore.os, 'replace', real_replace)
    assert live.read_bytes() == b'not a sqlite database'
    assert wal.read_bytes() == b'leftover wal bytes'
    assert shm.read_bytes() == b'leftover shm bytes'
    assert not list(h.data_dir.glob(live.name + '.before-*'))
    assert not list(h.data_dir.glob('.restore-*'))


@pytest.mark.parametrize('live_spent,expected_spent', [(600, 830), (900, 930)])
def test_restore_preserves_spending_and_uncertain_sends_but_not_unsent_holds(
        hosted_harness, live_spent, expected_spent):
    from recap_server import hosted_meter, hosted_provider

    h = hosted_harness
    person = h.account()
    with db.transaction(h.config.database_path) as conn:
        hosted_invites.enroll(conn, person.account_id, now_ms=h.clock.now_ms())
        conn.execute('UPDATE hosted_spend_total SET spent_microusd=800 WHERE one=1')
    backup = _backup(h.config.database_path)
    body = json.dumps({'kind': 'recap', 'requests': [
        {'messages': [{'role': 'user', 'content': 'synthetic text'}]}]}).encode()
    with h.client() as client:
        for kind in ('recap', 'summary'):
            request = json.dumps({**json.loads(body), 'kind': kind}).encode()
            assert client.put(f'/v1/hosted/jobs/{_job_id()}', headers=person.headers, content=request).status_code == 202
    ctx = h.app.state.context
    with db.transaction(h.config.database_path) as conn:
        # This part may have sent. The other queued job still has its request and never left.
        dispatch = hosted_jobs._claim(conn, ctx, hosted_provider.configured(h.config))
        conn.execute('UPDATE hosted_spend_total SET spent_microusd=? WHERE one=1', (live_spent,))
        # Normalize its unsettled hold to 30 without changing the queued job's larger reservation.
        ceiling = conn.execute('SELECT ceiling FROM hosted_job_charge WHERE id=?', (dispatch.send_id,)).fetchone()[0]
        conn.execute('UPDATE hosted_spend_reservation SET ceiling_microusd=30 WHERE operation_id=?', (dispatch.job,))
        conn.execute('UPDATE hosted_spend_total SET reserved_microusd=reserved_microusd-?+30 WHERE one=1', (ceiling,))
        assert hosted_meter._spend(conn)[1] > 30

    hosted_restore.restore_backup(h.config, backup)
    assert h.rows('SELECT spent_microusd,reserved_microusd FROM hosted_spend_total') == [(expected_spent, 0)]


@pytest.mark.parametrize('supply_live_ledger', [True, False])
def test_staged_restore_uses_live_spending_or_remains_paused(hosted_harness, tmp_path, supply_live_ledger):
    h = hosted_harness
    h.account()
    with db.transaction(h.config.database_path) as conn:
        conn.execute('UPDATE hosted_spend_total SET spent_microusd=80 WHERE one=1')
    staged = tmp_path / 'staged'
    staged.mkdir()
    epoch = h.rows('SELECT epoch FROM server')[0][0]
    _backup(h.config.database_path).rename(staged / h.config.database_path.name)
    with db.transaction(h.config.database_path) as conn:
        # Anonymous holds left by an erased account may still be billed.
        conn.execute('UPDATE hosted_spend_total SET spent_microusd=150,reserved_microusd=20 WHERE one=1')

    live = h.config.database_path if supply_live_ledger else None
    hosted_restore.discard_staged(staged, live_database=live)
    with sqlite3.connect(staged / h.config.database_path.name) as conn:
        assert conn.execute('SELECT epoch FROM server').fetchone() == (epoch,)
        expected = (170, 0, 0) if supply_live_ledger else (80, 0, 1)
        assert conn.execute('SELECT spent_microusd,reserved_microusd,restore_confirmation_required '
                            'FROM hosted_spend_total').fetchone() == expected


def test_restore_with_unreadable_live_ledger_requires_explicit_spending_confirmation(
        hosted_harness, monkeypatch):
    h = hosted_harness
    person = h.account()
    live = h.config.database_path
    with db.transaction(live) as conn:
        conn.execute('UPDATE hosted_spend_total SET spent_microusd=50 WHERE one=1')
    backup = _backup(live)
    live.write_bytes(b'not a sqlite database')
    hosted_restore.restore_backup(h.config, backup)
    # A second restore with an older, healthy snapshot must not silently clear the pause.
    hosted_restore.restore_backup(h.config, backup)
    with db.transaction(live) as conn:
        hosted_invites.enroll(conn, person.account_id, now_ms=h.clock.now_ms())
    job = _job_id()
    body = json.dumps({'kind': 'recap', 'requests': [
        {'messages': [{'role': 'user', 'content': 'synthetic text'}]}]}).encode()
    with h.client() as client:
        assert client.get('/v1/me', headers=person.headers).status_code == 200
        usage = client.get('/v1/hosted/usage', headers=person.headers)
        assert usage.json()['stop_reason'] == 'spending-paused'
        refused = client.put(f'/v1/hosted/jobs/{job}', headers=person.headers, content=body)
        assert (refused.status_code, refused.json()) == (503, {'error': 'spending-paused'})

    monkeypatch.setenv('RECAP_DATA_DIR', str(h.data_dir))
    with pytest.raises(SystemExit):
        main(['hosted-spending-confirm', '49'])
    main(['hosted-spending-confirm', '100'])
    with h.client() as client:
        usage = client.get('/v1/hosted/usage', headers=person.headers)
        assert usage.json()['stop_reason'] is None
        assert client.put(f'/v1/hosted/jobs/{job}', headers=person.headers, content=body).status_code == 202
    assert h.rows('SELECT spent_microusd FROM hosted_spend_total') == [(100,)]


def test_pre_hosted_backup_can_restore_current_spending(hosted_harness, tmp_path):
    from recap_server import migrate

    h = hosted_harness
    h.account()
    # Build the old snapshot with the actual migrations, not a hand-written schema.
    old_migrations = tmp_path / 'old-migrations'
    old_migrations.mkdir()
    for path in migrate.migration_files()[:53]:
        (old_migrations / path.name).symlink_to(path)
    backup = tmp_path / 'old.sqlite'
    migrate.migrate(backup, directory=old_migrations, clock=h.clock)
    with db.transaction(h.config.database_path) as conn:
        conn.execute('UPDATE hosted_spend_total SET spent_microusd=501 WHERE one=1')

    hosted_restore.restore_backup(h.config, backup)
    assert h.rows('SELECT spent_microusd,reserved_microusd,restore_confirmation_required '
                  'FROM hosted_spend_total') == [(501, 0, 0)]
