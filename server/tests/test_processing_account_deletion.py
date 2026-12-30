"""Delete Account removes everything processing holds for that account and nothing of the other (contract 6.3, 6.4).

Both accounts hold the same kinds of data side by side: audio in files and in (fake) object storage, results, voice
documents, enrollment PCM, jobs, forgets, and mirror rows. After A's deletion, A has no row, file, object or key left,
and B's rows, files, objects and decrypted contents are exactly what they were.
"""
import sqlite3
import uuid

import pytest

from recap_server import db, deletion, mirror
from recap_server.config import DAY_MS
from recap_server.processing import audit, keys, store as stores
from test_mirror import conversation, upload
from test_processing_store import FakeRemote, capture, master_harness, seed, snapshot, stored_audio


@pytest.fixture
def remote(monkeypatch):
    fake = FakeRemote()
    monkeypatch.setattr(stores, 'remote_client', lambda config: fake)
    return fake


def everything(harness, person, remote):
    report, files, results, voices = snapshot(harness, person)
    objects = {k: v for k, v in remote.objects.items() if person.account_id in k}
    return report, files, results, voices, objects, mirror.Mirror(harness.config, person.account_id).get_conversation('c1')


def fill(harness, client, person, remote):
    seed(harness, person)                                    # local audio, result, voice document, enrollment PCM
    seed(harness, person, remote=remote, enrollment='e2', profile='8')    # a second segment already in object storage
    with db.transaction(harness.config.database_path) as conn:
        conn.execute("INSERT INTO processing_settings VALUES (?, 'server_fallback', 'lib', 1)", (person.account_id,))
        conn.execute("INSERT INTO processing_forget VALUES (?, 'fr-x', ?, 1, 2, 0, 'done', 1, 1)",
                     (person.account_id, str(uuid.uuid4())))
        conn.execute("INSERT INTO processing_job_event VALUES (?, 1, 'j', 'done', 1)", (person.account_id,))
    upload(client, person, body=conversation(gist=f'gist of {person.account_id}'))


def assert_gone(harness, person, remote):
    report = audit.counts(harness.config, person.account_id)
    assert report['account'] is False and report['data_key'] is False
    assert set(report['rows'].values()) == {0}, report['rows']
    assert report['files'] == 0 and report['pending_purges'] == {}
    assert not stores.Store(harness.config).account_dir(person.account_id).exists()
    assert not [k for k in remote.objects if person.account_id in k]
    for table, owner, _columns in mirror.sealed_columns():
        assert harness.rows(f'SELECT count(*) FROM {table} WHERE {owner} = ?', (person.account_id,)) == [(0,)], table


def test_delete_account_removes_all_processing_data_of_that_account_only(tmp_path, remote):
    harness = master_harness(tmp_path)
    a, b = harness.account(), harness.account()
    with harness.client() as client:
        fill(harness, client, a, remote)
        fill(harness, client, b, remote)
        assert audit.counts(harness.config, a.account_id)['files'] >= 6
        assert client.post('/v1/me/deletion', headers=a.headers).status_code == 200
    harness.clock.advance(7 * DAY_MS)
    # Run global maintenance at the deletion time first (tiering moves audio older than 7 days).
    # Then check that deletion itself leaves B unchanged.
    deletion.cleanup(harness.config, harness.storage, now_ms=harness.clock.now_ms())
    kept = everything(harness, b, remote)
    assert deletion.run_due(harness.config, harness.storage, now_ms=harness.clock.now_ms()) == 1
    assert_gone(harness, a, remote)
    assert everything(harness, b, remote) == kept
    # B's first segment (tiered to the bucket by the pass above) still opens to the audio it was given.
    assert capture() in [stored_audio(harness, b, uid, remote)[1] for (uid,) in harness.rows(
        'SELECT segment_uid FROM processing_segment WHERE account_id = ?', (b.account_id,))]
    assert harness.rows('SELECT count(*) FROM processing_purge') == [(0,)]


def test_the_data_key_goes_in_the_deletion_transaction_and_remote_failures_retry(tmp_path, remote):
    harness = master_harness(tmp_path)
    a, b = harness.account(), harness.account()
    with harness.client() as client:
        fill(harness, client, a, remote)
        fill(harness, client, b, remote)
    deletion.cleanup(harness.config, harness.storage, now_ms=harness.clock.now_ms())
    kept = everything(harness, b, remote)
    leftover = [f for f in stores.Store(harness.config).files(a.account_id) if f.startswith('audio/')][0]
    token = stores.Store(harness.config).read_token(a.account_id, leftover)
    remote.fail = True
    with db.transaction(harness.config.database_path) as conn:
        conn.execute('UPDATE account SET deletion_requested_at = 1 WHERE id = ?', (a.account_id,))
    deletion.run_due(harness.config, harness.storage, now_ms=harness.clock.now_ms())
    # Crypto-shredded at commit: no wrapped key is left for A, so nothing it left anywhere can be opened.
    assert harness.rows('SELECT count(*) FROM processing_account_key WHERE account_id = ?', (a.account_id,)) == [(0,)]
    assert harness.rows('SELECT count(*) FROM processing_account_key') == [(1,)]
    with db.transaction(harness.config.database_path) as conn:
        assert keys.account_key(conn, harness.config, a.account_id, create=False) is None
        # A copy of A's ciphertext taken before the deletion opens with no key the server still has.
        other = keys.account_key(conn, harness.config, b.account_id, create=False)
        for ident in (stores.audio_ident(b.account_id, *leftover.split('/')[1:2], 0, 0),
                      stores.audio_ident(a.account_id, *leftover.split('/')[1:2], 0, 0)):
            with pytest.raises(stores.Unreadable):
                stores.open_sealed(other, ident, token)
    waiting = harness.rows('SELECT location, path FROM processing_purge WHERE account_id = ?', (a.account_id,))
    a_objects = sorted(k for k in remote.objects if a.account_id in k)
    assert a_objects and sorted(waiting) == [('remote', key) for key in a_objects]  # each object by its key
    remote.fail = False
    deletion.run_due(harness.config, harness.storage, now_ms=harness.clock.now_ms())  # the hourly retry
    assert_gone(harness, a, remote)
    assert everything(harness, b, remote) == kept


def test_without_a_master_key_deletion_still_removes_everything(tmp_path, remote):
    harness = master_harness(tmp_path)
    a, b = harness.account(), harness.account()
    with harness.client() as client:
        fill(harness, client, a, remote)
        fill(harness, client, b, remote)
    b_files = stores.Store(harness.config).files(b.account_id)
    harness.config.processing_master_key_file.unlink()  # the key is lost or not mounted at deletion time
    with db.transaction(harness.config.database_path) as conn:
        conn.execute('UPDATE account SET deletion_requested_at = 1 WHERE id = ?', (a.account_id,))
    assert deletion.run_due(harness.config, harness.storage, now_ms=harness.clock.now_ms()) == 1
    assert_gone(harness, a, remote)
    assert stores.Store(harness.config).files(b.account_id) == b_files


def test_a_restored_database_replays_the_deletion(tmp_path, remote):
    harness = master_harness(tmp_path)
    a, b = harness.account(), harness.account()
    with harness.client() as client:
        fill(harness, client, a, remote)
        fill(harness, client, b, remote)
    backup = tmp_path / 'backup.sqlite'
    with sqlite3.connect(backup) as copy:
        conn = harness.connect()
        conn.backup(copy)
        conn.close()
    with db.transaction(harness.config.database_path) as conn:
        conn.execute('UPDATE account SET deletion_requested_at = 1 WHERE id = ?', (a.account_id,))
    deletion.run_due(harness.config, harness.storage, now_ms=harness.clock.now_ms())
    records = deletion.exported(harness.config)
    with sqlite3.connect(backup) as copy:  # the nightly backup comes back with A's rows and wrapped key
        conn = harness.connect()
        copy.backup(conn)
        conn.close()
    assert harness.rows('SELECT count(*) FROM processing_account_key') == [(2,)]
    assert deletion.reconcile(harness.config, harness.storage, records, now_ms=harness.clock.now_ms()) == 1
    assert_gone(harness, a, remote)
    assert harness.rows('SELECT count(*) FROM processing_account_key') == [(1,)]
