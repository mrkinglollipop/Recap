"""The schema (addendum 2.1, decision 2): STRICT tables, the cascade from `account`, whole-or-nothing migrations, and
the SQLite floor."""
import shutil
import sqlite3
import uuid

import pytest

from conftest import FakeClock, db_key, journal_key, put
from recap_server import db, migrate as migrations
from recap_server.app import create_app
from recap_server.config import Config

# Not account-owned, and no foreign key to `account`, on purpose (001's header says why).
NOT_ACCOUNT_OWNED = {'server', 'rate_limit', 'deletion_log', 'file_purge', 'oauth_client',
                     'apple_revoke', 'apple_notification', 'hosted_invite', 'hosted_spend_total', 'hosted_deletion_receipt',
                     'hosted_job_charge'}
# processing_purge outlives the account (it names files and objects still to remove); processing_worker_state is the
# worker's one row (cloud processing contract 5.4).
# stt_relay_task holds a sealed span without an account identifier. The worker deletes its row; the API sweeps
# leftovers after an hour. stt_relay_agent holds one row per agent (processing/relay.py).
# stt_relay_state is the older one-Mac row, unused since 036 and kept for a rollback.
# first_recap_sends_gate is the API's one sends-switch row the worker reads (#942 item 13).
# mirror_audio_purge names bucket objects still to delete, by key only: Delete Account must not take it with the account.
BOOKKEEPING = {'schema_migrations', 'processing_purge', 'mirror_audio_purge', 'processing_worker_state', 'stt_relay_task', 'stt_relay_state',
               'stt_relay_agent', 'first_recap_sends_gate'}
# Rows that join two accounts go when either is deleted; test_sharing.py checks them.
BETWEEN_ACCOUNTS = {'family_link', 'recap_share'}
TABLES_2_1 = {'account', 'apple_identity', 'passkey', 'passkey_challenge', 'session', 'writer', 'object',
              'account_event', 'key_registry', 'recovery_code', 'key_wrap', 'rate_limit', 'deletion_log'}
MIRROR_TABLES = {'mirror_conversations', 'mirror_transcript_lines', 'mirror_follow_ups', 'mirror_people',
                 'mirror_topics', 'mirror_conversation_people', 'mirror_conversation_topics',
                 'mirror_audio', 'mirror_audio_chunks', 'mirror_server_audio', 'mirror_profiles', 'mirror_profile_facts',
                 'mirror_collections', 'mirror_collection_items', 'mirror_places',
                 'mirror_conversation_places', 'mirror_ask_files', 'mirror_rules',
                 'mirror_rule_intervals', 'mirror_health', 'mirror_semantic_vectors', 'mirror_changes',
                 'mirror_handled'}
PROCESSING_TABLES = {'processing_account_key', 'processing_settings', 'processing_segment', 'processing_upload',
                     'processing_chunk', 'processing_job', 'processing_job_event', 'processing_result', 'processing_speech',
                     'processing_forget', 'processing_voice_profile', 'processing_enrollment', 'processing_purge',
                     'processing_worker_state', 'processing_wake', 'stt_relay_task', 'stt_relay_state',
                     'stt_relay_agent', 'first_recap_job', 'first_recap_event', 'first_recap_request', 'first_recap_reply', 'first_recap_received',
                     'first_recap_sends_gate'}


def _tables(conn):
    # FTS5 virtual/shadow tables cannot be STRICT or carry foreign keys; their lifecycle
    # is exercised by test_mirror's route replacement and account cascade tests.
    return sorted(row[1] for row in conn.execute('PRAGMA table_list')
                  if row[0] == 'main' and row[2] == 'table' and not row[1].startswith('sqlite_'))


def test_the_tables_are_2_1s_plus_server_file_purge_and_apple_nonce_and_all_strict(harness):
    conn = harness.connect()
    names = set(_tables(conn))
    assert names == TABLES_2_1 | {'server', 'file_purge', 'apple_nonce', 'key_link', 'oauth_client', 'oauth_request',
                                 'oauth_connection', 'oauth_code', 'oauth_token', 'apple_revoke', 'apple_notification',
                                 'change_feed', 'device_push_token', 'diagnostic_metric', 'diagnostic_consent', 'diagnostic_request',
                                     'family_invite', 'family_link', 'recap_share',
                                     'mirror_account_projection', 'semantic_vector_usage',
                                     'footnote_voice', 'footnote_voice_operation', 'footnote_claim_check',
                                     'hosted_invite', 'hosted_enrollment', 'hosted_spend_total',
                                     'hosted_usage_reservation', 'hosted_spend_reservation', 'hosted_deletion_receipt',
                                     'hosted_deletion_active', 'hosted_job', 'hosted_job_part', 'hosted_job_charge',
                                     'hosted_ask_exchange', 'hosted_ask_round'} | BOOKKEEPING | MIRROR_TABLES | PROCESSING_TABLES
    strict = {row[1] for row in conn.execute('PRAGMA table_list') if row[5]}
    assert names <= strict
    conn.close()


def test_every_account_owned_table_cascades_from_account(harness):
    """Found by introspection: a new table with an `account_id` column and no cascading key fails here."""
    conn = harness.connect()
    for table in _tables(conn):
        columns = {row[1] for row in conn.execute(f'PRAGMA table_info({table})')}
        keys = conn.execute(f'PRAGMA foreign_key_list({table})').fetchall()
        for key in keys:  # (id, seq, table, from, to, on_update, on_delete, match)
            assert key[6] == 'CASCADE', (table, key)
        if table in NOT_ACCOUNT_OWNED or table in BOOKKEEPING:
            assert not any(k[2] == 'account' for k in keys), table
            continue
        if table == 'account':
            continue
        reaches_account = any(k[2] == 'account' and k[3] == 'account_id' and k[4] == 'id' for k in keys)
        if 'account_id' in columns:
            assert reaches_account, f'{table} has account_id but no ON DELETE CASCADE key to account'
        else:
            assert any(k[2] in ('session', 'account') for k in keys), f'{table} is not tied to an account'
    conn.close()


def _fill(conn, account_id, session_id):
    """One row in every account-owned table."""
    key_id = uuid.uuid4().bytes
    receipt = uuid.uuid4().hex * 2
    conn.execute('INSERT INTO hosted_deletion_receipt(receipt_hash) VALUES (?)', (receipt,))
    conn.execute('INSERT INTO hosted_deletion_active(account_id,receipt_hash) VALUES (?,?)', (account_id, receipt))
    conn.execute('INSERT INTO hosted_enrollment(account_id, enrolled_at) VALUES (?, 1)', (account_id,))
    conn.execute("INSERT INTO hosted_job(account_id,id,state,created_at) VALUES (?,'job','cancelled',1)", (account_id,))
    conn.execute("INSERT INTO hosted_job_part(account_id,job_id,part) VALUES (?,'job',1)", (account_id,))
    conn.execute("INSERT INTO hosted_ask_exchange(account_id,id,admitted_at,expires_at) VALUES (?,'ask',1,2)", (account_id,))
    conn.execute("INSERT INTO hosted_ask_round(account_id,exchange_id,round,digest,state,created_at) VALUES (?,'ask',0,?,'completed',1)",
                 (account_id, 'a' * 64))
    conn.execute('INSERT INTO hosted_usage_reservation(account_id,feature,operation_id,units,reserved_at) '
                 "VALUES (?,'recap','fixture',1,1)", (account_id,))
    conn.execute('INSERT INTO hosted_spend_reservation(account_id,feature,operation_id,part,ceiling_microusd) '
                 "VALUES (?,'recap','fixture',0,1)", (account_id,))
    conn.execute('INSERT INTO apple_identity(sub, account_id, linked_at) VALUES (?, ?, 1)', (str(uuid.uuid4()), account_id))
    conn.execute('INSERT INTO passkey(id, account_id, credential_id, public_key, sign_count, name, created_at) '
                 "VALUES (?, ?, ?, x'01', 0, 'iPhone', 1)", (str(uuid.uuid4()), account_id, uuid.uuid4().bytes))
    conn.execute("INSERT INTO passkey_challenge(challenge_hash, purpose, session_id, expires_at) VALUES (?, 'add', ?, 9)",
                 (uuid.uuid4().hex * 2, session_id))
    conn.execute("INSERT INTO apple_nonce(nonce_hash, purpose, session_id, expires_at) VALUES (?, 'proof', ?, 9)",
                 (uuid.uuid4().hex * 2, session_id))
    conn.execute("INSERT INTO account_event(account_id, kind, at) VALUES (?, 'writer-claimed', 1)", (account_id,))
    # Its own conversation, so the folder and place links have a parent whatever the caller uploaded.
    conn.execute("INSERT INTO mirror_conversations(account_id,id,started_at,ended_at,title,gist,"
                 "summary_sections,updated_at,bookmarked,transcript_timing) "
                 "VALUES (?, 'schema-conversation',x'01',x'01',x'01',x'01',x'01',x'01',x'01',x'01')", (account_id,))
    conn.execute('INSERT OR IGNORE INTO mirror_account_projection(account_id, updated_at) VALUES (?, 1)', (account_id,))
    conn.execute("INSERT INTO mirror_collections(account_id,id,uid,name,created_at) VALUES (?, 'schema-folder',x'01',x'01',x'01')",
                 (account_id,))
    conn.execute("INSERT INTO mirror_collection_items(account_id,collection_id,conversation_id,added_at) "
                 "VALUES (?, 'schema-folder','schema-conversation',x'01')", (account_id,))
    conn.execute("INSERT INTO mirror_places(account_id,id,name) VALUES (?, 'schema-place',x'01')", (account_id,))
    conn.execute("INSERT INTO mirror_conversation_places(account_id,conversation_id,place_id) "
                 "VALUES (?, 'schema-conversation','schema-place')", (account_id,))
    conn.execute("INSERT INTO mirror_ask_files(account_id,uid,name,mime_type,created_at,size,exchange_title,content) "
                 "VALUES (?, 'schema-file',x'01',x'01',x'01',x'01',x'01',x'01')", (account_id,))
    conn.execute("INSERT INTO mirror_rules(account_id,id,name,summary,active,private_level,transcriber) "
                 "VALUES (?, 'schema-rule',x'01',x'01',x'01',x'01',x'01')", (account_id,))
    conn.execute("INSERT INTO mirror_rule_intervals(account_id,rule_id,start_time,end_time,private_level,transcriber) "
                 "VALUES (?, 'schema-rule',1,x'01',x'01',x'01')", (account_id,))
    conn.execute("INSERT OR REPLACE INTO mirror_health(account_id,value,updated_at) VALUES (?,x'01',x'01')", (account_id,))
    conn.execute('INSERT INTO key_registry(account_id, key_id, ordinal, registered_at) VALUES (?, ?, 2, 1)',
                 (account_id, key_id))
    conn.execute('INSERT INTO recovery_code(account_id, revision, last_op_id, changed_at) VALUES (?, 1, ?, 1)',
                 (account_id, str(uuid.uuid4())))
    conn.execute('INSERT INTO key_wrap(account_id, key_id, code_id, wrap, revision, stored_at) VALUES (?, ?, ?, ?, 1, 1)',
                 (account_id, key_id, uuid.uuid4().bytes, b'w' * 60))

    conn.execute("INSERT INTO change_feed(account_id, kind, payload, created_at, operation_id) "
                 "VALUES (?, 'save_to_recap', '{}', 1, 'schema-test')", (account_id,))
    conn.execute("INSERT INTO device_push_token VALUES (?, ?, 'aabb', 'production', 1)", (account_id, session_id))
    conn.execute("INSERT INTO diagnostic_metric(account_id, build, kind, recorded_at, payload, received_at) "
                 "VALUES (?, '1', 'metric', 1, '{}', 1)", (account_id,))
    conn.execute("INSERT INTO diagnostic_consent VALUES (?, 1, 1)", (account_id,))
    conn.execute("INSERT INTO diagnostic_request(account_id, state, created_at, expires_at) VALUES (?, 'pending', 1, 9)",
                 (account_id,))
    conn.execute("INSERT INTO family_invite VALUES (?, ?, 'Me', 1, 9)", (uuid.uuid4().hex * 2, account_id))

    newer = uuid.uuid4().bytes
    conn.execute('INSERT INTO key_registry(account_id, key_id, ordinal, registered_at) VALUES (?, ?, 3, 1)',
                 (account_id, newer))
    conn.execute('INSERT INTO key_link(account_id, older_key_id, newer_key_id, link, stored_at) VALUES (?, ?, ?, ?, 1)',
                 (account_id, key_id, newer, b'l' * 28))
    client_id, connection_id = str(uuid.uuid4()), str(uuid.uuid4())
    conn.execute('INSERT INTO oauth_client VALUES (?, ?, ?, ?, ?, NULL, 1)',
                 (client_id, '["http://localhost/callback"]', 'Claude', '["authorization_code"]', 'none'))
    conn.execute('INSERT INTO oauth_connection(id, account_id, client_id, scope, resource, created_at, last_used_at) '
                 'VALUES (?, ?, ?, ?, ?, 1, 1)', (connection_id, account_id, client_id, 'recap', 'http://localhost/mcp'))
    conn.execute('INSERT INTO oauth_request VALUES (?, ?, ?, ?, ?, NULL, ?, ?, ?, ?, 9)',
                 (uuid.uuid4().hex * 2, 'b' * 64, 'n' * 64, client_id, 'http://localhost/callback',
                  'c' * 43, 'http://localhost/mcp', 'recap', account_id))
    conn.execute('INSERT INTO oauth_code(code_hash, account_id, connection_id, redirect_uri, challenge, expires_at) '
                 'VALUES (?, ?, ?, ?, ?, 9)',
                 (uuid.uuid4().hex * 2, account_id, connection_id, 'http://localhost/callback', 'c' * 43))
    conn.execute('INSERT INTO oauth_token VALUES (?, ?, ?, ?, 9, NULL)',
                 (uuid.uuid4().hex * 2, account_id, connection_id, 'access'))

    segment, upload, job = str(uuid.uuid4()), str(uuid.uuid4()), str(uuid.uuid4())
    conn.execute("INSERT INTO processing_account_key(account_id, wrapped, created_at) VALUES (?, x'01', 1)", (account_id,))
    conn.execute("INSERT INTO processing_settings VALUES (?, 'iphone', NULL, 1)", (account_id,))
    conn.execute("INSERT INTO processing_segment(account_id, segment_uid, start_ms, end_ms, codec, bytes, sha256, "
                 "phone_sha256, upload_id, chunk_count, private, process, created_at, updated_at) "
                 "VALUES (?, ?, 1, 2, 21, 1, 'a', 'a', ?, 1, x'01', 1, 1, 1)", (account_id, segment, upload))
    conn.execute("INSERT INTO processing_upload(account_id, upload_id, segment_uid, manifest, state, created_at) "
                 "VALUES (?, ?, ?, x'01', 'complete', 1)", (account_id, upload, segment))
    conn.execute("INSERT INTO processing_chunk(account_id, segment_uid, generation, idx, upload_id, file, cipher_bytes, "
                 "cipher_sha256) VALUES (?, ?, 0, 0, ?, 'f', 1, 'a')", (account_id, segment, upload))
    conn.execute("INSERT INTO processing_job(job_id, account_id, segment_uid, upload_id, generation, kind, state, "
                 "lease_expires_at, created_at) VALUES (?, ?, ?, ?, 0, 'process', 'done', 1, 1)",
                 (job, account_id, segment, upload))
    conn.execute("INSERT INTO processing_job_event VALUES (?, 1, ?, 'done', 1)", (account_id, job))
    conn.execute("INSERT INTO processing_result(job_id, account_id, segment_uid, format, body, created_at) "
                 "VALUES (?, ?, ?, 1, x'01', 1)", (job, account_id, segment))
    conn.execute("INSERT INTO processing_speech(job_id, account_id, segment_uid, fingerprint, body, created_at) "
                 "VALUES (?, ?, ?, 'f', x'01', 1)", (job, account_id, segment))
    conn.execute("INSERT INTO processing_forget VALUES (?, 'fr-1', ?, 1, 2, 0, 'pending', 1, NULL)", (account_id, segment))
    conn.execute("INSERT INTO processing_voice_profile VALUES (?, '7', 'lib', 1, x'01', 1)", (account_id,))
    conn.execute("INSERT INTO processing_enrollment(account_id, enrollment_id, library_id, file, pcm_sha256, created_at) "
                 "VALUES (?, 'e1', 'lib', 'f', 'a', 1)", (account_id,))
    conn.execute("INSERT INTO processing_wake(account_id, wanted, queued_at, next_at) VALUES (?, 1, 1, 1)", (account_id,))
    conn.execute("INSERT INTO first_recap_job(account_id,job_id,writer_session,writer_claimed_at,state,created_at) "
                 "VALUES(?,?,?,1,'cancelled',1)", (account_id, job, session_id))
    conn.execute('INSERT INTO first_recap_event(account_id,job_id) VALUES(?,?)', (account_id, job))
    conn.execute("INSERT INTO first_recap_request(account_id,job_id,part,file,sha256,uploaded_at) VALUES(?,?,1,'fixture','digest',1)", (account_id, job))
    conn.execute("INSERT INTO first_recap_reply(account_id,job_id,part,result) VALUES(?,?,1,x'01')", (account_id, job))
    conn.execute("INSERT INTO first_recap_received(account_id,job_id,part,result,received_at) VALUES(?,?,1,x'01',1)", (account_id, job))

def test_deleting_an_account_removes_every_row_it_owns_and_nothing_else(harness, client):
    from test_mirror import upload
    from test_mirror_profiles import put_profile

    a, b = harness.account(), harness.account()
    for person in (a, b):
        upload(client, person)
        put_profile(client, person.headers)
        put(client, person, journal_key(), b'j')
        put(client, person, db_key(), b'd')
        with db.transaction(harness.config.database_path) as conn:
            _fill(conn, person.account_id, person.session_id)
            conn.execute("INSERT INTO mirror_audio VALUES (?, 'c1', 'schema-upload', x'01', 0)", (person.account_id,))
            conn.execute("INSERT INTO mirror_audio_chunks(account_id, conversation_id, idx, bounds, data) "
                         "VALUES (?, 'c1', 0, x'01', x'02')", (person.account_id,))
            conn.execute("INSERT INTO mirror_server_audio VALUES (?, 'c1', x'01')", (person.account_id,))
            conn.execute("INSERT INTO mirror_semantic_vectors(account_id, conversation_id, line_idx, model, body, saved_at) "
                         "VALUES (?, 'c1', 0, 'fixture', x'01', 1)", (person.account_id,))
            conn.execute("INSERT INTO mirror_handled(account_id, kind, item_id, handled_at, note) "
                         "VALUES (?, 'follow_up', 'f1', 1, x'01')", (person.account_id,))
            conn.execute("INSERT INTO footnote_voice(account_id, id, body, state, created_at, last_heard_at) "
                         "VALUES (?, 'fv_1', x'01', 'named', 1, 1)", (person.account_id,))
            conn.execute("INSERT INTO footnote_voice_operation(account_id, operation_id, request_sha256, result, "
                         "created_at) VALUES (?, 'op', 'x', x'01', 1)", (person.account_id,))
            conn.execute("INSERT INTO footnote_claim_check(account_id, operation_id, request_sha256, result, status, "
                         "judged, elapsed_ms, created_at) VALUES (?, 'op', 'x', x'01', 'unknown', 0, 1, 1)",
                         (person.account_id,))
    with db.transaction(harness.config.database_path) as conn:
        conn.execute("INSERT INTO deletion_log(account_id, deleted_at) VALUES (?, 1)", (a.account_id,))
        conn.execute("INSERT INTO file_purge(account_id, file, queued_at) VALUES (?, ?, 1)", (a.account_id, 'a' * 32))
        conn.execute("INSERT INTO rate_limit(scope, key_hash, window_start, attempts) VALUES ('x', ?, 1, 1)", ('b' * 64,))
    conn = harness.connect()
    before = {t: conn.execute(f'SELECT count(*) FROM {t}').fetchone()[0] for t in _tables(conn)}
    conn.close()
    with db.transaction(harness.config.database_path) as conn:
        conn.execute('DELETE FROM account WHERE id = ?', (a.account_id,))
    conn = harness.connect()
    after = {t: conn.execute(f'SELECT count(*) FROM {t}').fetchone()[0] for t in _tables(conn)}
    for table in _tables(conn):
        if table in BETWEEN_ACCOUNTS:
            continue
        if table in NOT_ACCOUNT_OWNED or table in BOOKKEEPING:
            assert after[table] == before[table], table
        else:
            assert before[table] == 2 * after[table] and after[table] >= 1, table
            if 'account_id' in {r[1] for r in conn.execute(f'PRAGMA table_info({table})')}:
                assert conn.execute(f'SELECT count(*) FROM {table} WHERE account_id = ?',
                                    (a.account_id,)).fetchone()[0] == 0
    assert conn.execute('PRAGMA foreign_key_check').fetchall() == []
    conn.close()


def test_ids_are_uuids_not_counters(harness):
    a = harness.account()
    for value in (a.account_id, a.session_id):
        assert str(uuid.UUID(value)) == value and uuid.UUID(value).version == 4
    conn = harness.connect()
    with pytest.raises(sqlite3.IntegrityError):
        conn.execute("INSERT INTO account(id, created_at) VALUES ('1', 1)")
    with pytest.raises(sqlite3.IntegrityError):
        conn.execute('INSERT INTO account(id, created_at, passkey_handle) VALUES (?, 1, ?)', (str(uuid.uuid4()), b'x' * 31))
    conn.execute('INSERT INTO account(id, created_at, passkey_handle) VALUES (?, 1, ?)', (str(uuid.uuid4()), b'x' * 32))
    conn.close()


def test_object_key_id_is_16_bytes_with_no_registry_key(harness):
    a = harness.account()
    conn = harness.connect()
    insert = ('INSERT INTO object(account_id, key, size, sha256, key_id, stored_at, file) '
              'VALUES (?, ?, 1, ?, ?, 1, lower(hex(randomblob(16))))')
    with pytest.raises(sqlite3.IntegrityError):
        conn.execute(insert, (a.account_id, journal_key(1), '0' * 64, b'\0' * 15))
    conn.execute(insert, (a.account_id, journal_key(1), '0' * 64, b'\0' * 16))  # nothing in key_registry
    with pytest.raises(sqlite3.IntegrityError):
        conn.execute(insert, (a.account_id, journal_key(1), '0' * 64, b'\0' * 16))  # UNIQUE(account_id, key)
    conn.close()


def test_migrate_waits_for_a_writer_holding_the_lock(tmp_path):
    """The deploy migrates while the processing worker keeps running; a write it holds for longer than the app's request
    timeout must make the migration wait, not fail the deploy."""
    import threading
    path = tmp_path / 'db.sqlite'
    migrations.migrate(path, clock=FakeClock())
    locked, done = threading.Event(), threading.Event()

    def hold():
        conn = db.connect(path)
        conn.execute('BEGIN IMMEDIATE')
        locked.set()
        done.wait(0.6)
        conn.execute('COMMIT')
        conn.close()

    worker = threading.Thread(target=hold)
    worker.start()
    assert locked.wait(5)
    try:
        assert migrations.migrate(path, clock=FakeClock(), busy_timeout_ms=5000) == []
    finally:
        worker.join()
    with pytest.raises(sqlite3.OperationalError, match='locked'):
        holder = db.connect(path)
        holder.execute('BEGIN IMMEDIATE')
        try:
            migrations.migrate(path, clock=FakeClock(), busy_timeout_ms=50)
        finally:
            holder.execute('ROLLBACK')
            holder.close()
    assert migrations.MIGRATE_BUSY_TIMEOUT_MS >= 60_000


def test_a_broken_migration_leaves_no_partial_schema_and_no_record(tmp_path):
    """The broken file takes the next free number after the real migrations, so a new migration never breaks this."""
    real = [p.name for p in migrations.migration_files()]
    broken = f'{len(real) + 1:03d}_broken.sql'
    folder = tmp_path / 'migrations'
    shutil.copytree(migrations.MIGRATIONS, folder)
    (folder / broken).write_text(
        'CREATE TABLE half_made (id INTEGER PRIMARY KEY) STRICT;\n'
        "CREATE TRIGGER t AFTER INSERT ON half_made BEGIN SELECT 1; SELECT 2; END;\n"
        'ALTER TABLE account ADD COLUMN extra TEXT;\n'
        'INSERT INTO no_such_table VALUES (1);\n')
    path = tmp_path / 'db.sqlite'
    with pytest.raises(sqlite3.OperationalError):
        migrations.migrate(path, directory=folder, clock=FakeClock())
    conn = db.connect(path)
    assert 'half_made' not in _tables(conn)
    assert 'extra' not in {r[1] for r in conn.execute('PRAGMA table_info(account)')}
    assert conn.execute("SELECT count(*) FROM sqlite_schema WHERE name = 't'").fetchone() == (0,)
    assert sorted(n for (n,) in conn.execute('SELECT name FROM schema_migrations')) == real
    assert real[:2] == ['001_server_schema.sql', '002_apple_sign_in.sql']
    conn.close()
    # Fixed, it applies, under that next name, and it is the only one applied this run.
    (folder / broken).write_text('CREATE TABLE half_made (id INTEGER PRIMARY KEY) STRICT;\n'
                                 "CREATE TRIGGER t AFTER INSERT ON half_made BEGIN SELECT 1; SELECT 2; END;\n")
    assert migrations.migrate(path, directory=folder, clock=FakeClock()) == [broken]


def test_a_database_that_ran_processing_as_017_upgrades_without_running_it_again(tmp_path):
    """main had the processing schema as 017_processing.sql before #374 renumbered it to 024. A database migrated on
    that main applies only the connector migrations 017-023 and ends with the same schema as a fresh one."""
    old = tmp_path / 'old-main'
    old.mkdir()
    for migration in migrations.migration_files():
        if int(migration.name[:3]) <= 16:
            shutil.copy(migration, old / migration.name)
    shutil.copy(migrations.MIGRATIONS / '024_processing.sql', old / '017_processing.sql')
    upgraded = tmp_path / 'upgraded.sqlite'
    assert migrations.migrate(upgraded, directory=old, clock=FakeClock())[-1] == '017_processing.sql'
    connector = [p.name for p in migrations.migration_files() if 17 <= int(p.name[:3]) <= 23]
    later = [p.name for p in migrations.migration_files() if int(p.name[:3]) > 24]
    assert migrations.pending(upgraded) == connector + later
    assert migrations.migrate(upgraded, clock=FakeClock()) == connector + later
    assert migrations.pending(upgraded) == []
    fresh = tmp_path / 'fresh.sqlite'
    migrations.migrate(fresh, clock=FakeClock())
    schema = "SELECT type, name, tbl_name, sql FROM sqlite_schema WHERE name != 'sqlite_sequence'"
    conn, other = db.connect(upgraded), db.connect(fresh)
    try:
        assert set(conn.execute(schema)) == set(other.execute(schema))
        assert conn.execute('PRAGMA foreign_key_check').fetchall() == []
    finally:
        conn.close(); other.close()


def test_a_first_migration_that_fails_leaves_no_record_at_all(tmp_path):
    folder = tmp_path / 'm'
    folder.mkdir()
    (folder / '001_x.sql').write_text('CREATE TABLE a (id INTEGER) STRICT;\nSELECT * FROM nowhere;\n')
    path = tmp_path / 'db.sqlite'
    with pytest.raises(sqlite3.OperationalError):
        migrations.migrate(path, directory=folder)
    conn = db.connect(path)
    assert _tables(conn) == []
    conn.close()


def test_migration_numbers_have_no_gaps(tmp_path):
    folder = tmp_path / 'm'
    folder.mkdir()
    (folder / '001_a.sql').write_text('')
    (folder / '003_c.sql').write_text('')
    with pytest.raises(migrations.MigrationError):
        migrations.migration_files(folder)


def test_statements_split_on_complete_statements():
    text = ("-- a comment; with a semicolon\nCREATE TABLE a (x TEXT DEFAULT ';');\n"
            "CREATE TRIGGER t AFTER INSERT ON a BEGIN\n  SELECT 1;\n  SELECT 2;\nEND;\n-- trailing\n")
    parts = migrations.statements(text)
    assert len(parts) == 2 and parts[1].endswith('END;')
    with pytest.raises(migrations.MigrationError):
        migrations.statements('CREATE TABLE b (x)')


@pytest.mark.parametrize('version', [(3, 36, 9), (3, 35, 0), (2, 99, 99)])
def test_sqlite_older_than_3_37_is_refused(version):
    with pytest.raises(db.SQLiteTooOld):
        db.check_version(version)


def test_the_app_refuses_an_old_sqlite(tmp_path, monkeypatch):
    db.check_version((3, 37, 0))
    monkeypatch.setattr(sqlite3, 'sqlite_version_info', (3, 36, 0))
    with pytest.raises(db.SQLiteTooOld):
        create_app(Config(data_dir=tmp_path))
    with pytest.raises(db.SQLiteTooOld):
        migrations.migrate(tmp_path / 'x.sqlite')


def test_pragmas(harness):
    conn = harness.connect()
    assert conn.execute('PRAGMA journal_mode').fetchone() == ('wal',)
    assert conn.execute('PRAGMA synchronous').fetchone() == (2,)  # FULL
    assert conn.execute('PRAGMA foreign_keys').fetchone() == (1,)
    assert conn.execute('PRAGMA busy_timeout').fetchone() == (5000,)
    conn.close()


def test_serve_refuses_an_unmigrated_or_missing_database(tmp_path):
    from fastapi.testclient import TestClient
    config = Config(data_dir=tmp_path)
    with pytest.raises(RuntimeError):
        with TestClient(create_app(config)):
            pass
    assert not config.database_path.exists()  # never created by serve


def test_a_held_write_lock_answers_503_busy_with_retry_after(tmp_path):
    from conftest import Harness
    harness = Harness(tmp_path, busy_timeout_ms=100)
    a = harness.account()
    holder = harness.connect()
    try:
        with harness.client() as client:
            holder.execute('BEGIN IMMEDIATE')
            response = client.get('/v1/me', headers=a.headers)
            assert response.status_code == 503 and response.json() == {'error': 'busy'}
            assert response.headers['retry-after'] == '5'
            refused = put(client, a, journal_key(), b'x')
            assert refused.status_code == 503 and refused.headers['retry-after'] == '5'
            holder.execute('ROLLBACK')
            assert client.get('/v1/me', headers=a.headers).status_code == 200
    finally:
        holder.close()


def test_a_row_whose_file_is_missing_is_a_500_not_bytes(harness, client):
    a = harness.account()
    put(client, a, db_key(), b'restored database, files not restored')
    harness.path_of(a, db_key()).unlink()
    response = client.get('/v1/objects/' + db_key(), headers=a.headers)
    assert response.status_code == 500 and response.json() == {'error': 'server'}
    head = client.head('/v1/objects/' + db_key(), headers=a.headers)
    assert head.status_code == 500 and head.content == b''  # HEAD never vouches for a missing file
    harness.path_of(a, db_key()).write_bytes(b'short')
    assert client.head('/v1/objects/' + db_key(), headers=a.headers).status_code == 500
    assert client.get('/v1/objects/' + db_key(), headers=a.headers).status_code == 500
