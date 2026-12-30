"""The mirror moves from one shared key to per-account data keys without losing a row (contract 5.2).

- Rows sealed with the shared mirror key before the master key arrives stay readable, through every route.
- New values are sealed with the account's key; `mirror.rewrap` moves old rows over in bounded, resumable steps, and
  every value decrypts to the same bytes afterwards.
- Once an account has a key, a missing master key is a 503, never a silent switch back or a new key.
- The whole mirror, mirror audio and sharing suites run again here with per-account keys in force.
"""
import itertools
import json
from pathlib import Path
from types import SimpleNamespace

import pytest
from cryptography.fernet import Fernet, InvalidToken

import conftest
import test_mirror
import test_mirror_audio
import test_sharing
from conftest import Harness
from recap_server import db, mcp_writes, mirror
from recap_server.processing import keys
from test_mirror import conversation, store, upload
from test_mirror_audio import complete, connected, oauth_client, oauth_harness, wav  # noqa: F401 (fixtures)
from test_sharing import TRANSCRIPT, family, share, woken  # noqa: F401 (fixture)


def master_path(root):
    path = Path(root) / 'secrets' / 'processing_master.key'
    path.parent.mkdir(parents=True, exist_ok=True)
    return path


@pytest.fixture(autouse=True)
def account_keys(monkeypatch):
    """Every Harness in this module has a processing master key, unless a test names its own path, and per-account
    mirror keys on (`RECAP_MIRROR_ACCOUNT_KEYS`), unless a test says otherwise."""
    original = conftest.Harness.__init__

    def init(self, root, **overrides):
        overrides.setdefault('mirror_account_keys', True)
        if 'processing_master_key_file' not in overrides:
            path = master_path(root)
            if not path.exists():
                keys.generate(path)
            overrides['processing_master_key_file'] = path
        original(self, root, **overrides)
    monkeypatch.setattr(conftest.Harness, '__init__', init)
    getattr(mirror, '_KEYS', {}).clear()  # PR 407 caches the shared key per process
    mirror._REWRAPPED.clear()
    mirror._CURSORS.clear()
    yield
    getattr(mirror, '_KEYS', {}).clear()
    mirror._REWRAPPED.clear()
    mirror._CURSORS.clear()


# The existing suites, again, with per-account keys. Not repeated here (it still runs in its own module): one test
# that reads values with the shared key on purpose; its per-account counterpart is test_new_values_use_the_account_key
# below. The sharing tests that assert on push wakeups are repeated too (a security review ran them 5 of 5 green with
# per-account keys).
NOT_REPEATED = {'test_encrypted_with_text_key_in_database_not_objects'}
for _module in (test_mirror, test_mirror_audio, test_sharing):
    for _name in dir(_module):
        if _name.startswith('test_') and _name not in NOT_REPEATED and callable(getattr(_module, _name)):
            globals()[f'test_account_keys_{_module.__name__[5:]}_{_name[5:]}'] = getattr(_module, _name)


def sealed_values(harness, account_id=None):
    """(table, column, value) for every non-null sealed value, optionally of one account."""
    found = []
    for table, owner, columns in mirror.sealed_columns():
        where, args = (f' WHERE {owner} = ?', (account_id,)) if account_id else ('', ())
        for row in harness.rows(f'SELECT {", ".join(columns)} FROM {table}{where}', args):
            found += [(table, column, value) for column, value in zip(columns, row) if value is not None]
    return found


def account_fernet(harness, account_id):
    with db.transaction(harness.config.database_path) as conn:
        return keys.account_key(conn, harness.config, account_id, create=False)


def readable(harness, client, owner, wife, member_id):
    """Everything the routes show, for comparing before and after."""
    shared = client.get('/v1/shared', headers=wife.headers).json()['shared']
    share_id = shared[0]['id']
    return {'conversation': store(harness, owner).get_conversation('42', True),
            'status': client.get('/v1/mirror/status', headers=owner.headers).json(),
            'audio': client.get('/v1/mirror/conversations/42/audio', headers=owner.headers).json(),
            'shared': shared,
            'shared_audio': client.get(f'/v1/shared/{share_id}/audio', headers=wife.headers).json(),
            'segment': client.get(f'/v1/shared/{share_id}/audio/1', headers=wife.headers).content,
            'member': member_id}


def populate(client, owner, wife):
    upload(client, owner, '42')
    complete(client, owner.headers, path='/v1/mirror/conversations/42/audio')
    member = family(client, owner, wife)
    response = share(client, owner, [member], cid='42', transcript=TRANSCRIPT, audio=True)
    assert response.status_code == 200, response.text
    return member


def test_rows_sealed_with_the_shared_key_stay_readable_then_move_to_account_keys(tmp_path, monkeypatch):
    # Before the master key is installed: today's server, everything under the shared mirror key.
    harness = Harness(tmp_path, processing_master_key_file=master_path(tmp_path))
    owner, wife = harness.account(), harness.account()
    with harness.client() as client:
        member = populate(client, owner, wife)
        before = readable(harness, client, owner, wife, member)
        assert before['audio']['audio']['complete'] and before['segment'] == wav(1)
    shared = mirror.ensure_key(harness.config)
    old = sealed_values(harness)
    assert old and all(shared.decrypt(v) is not None for _t, _c, v in old)
    assert harness.rows('SELECT count(*) FROM processing_account_key') == [(0,)]

    # The master key arrives (the host step). Before any rewrap, the old rows read exactly as before.
    keys.generate(harness.config.processing_master_key_file)
    getattr(mirror, '_KEYS', {}).clear()
    assert readable(harness, harness.client(), owner, wife, member) == before  # no lifespan: no startup rewrap yet
    assert sealed_values(harness) == old

    # This checks a startup pass with enough time to move the fixture. Keep scheduler delays from exhausting
    # its budget; the bounded/resumable test below drives that clock forward explicitly.
    with monkeypatch.context() as startup:
        startup.setattr(mirror, 'time', SimpleNamespace(monotonic=lambda: 0.0, time=mirror.time.time))
        with harness.client() as client:
            assert readable(harness, client, owner, wife, member) == before

    own = account_fernet(harness, owner.account_id)
    moved = sealed_values(harness)
    assert len(moved) == len(old)
    for (table, column, value), (_t, _c, original) in zip(moved, old):
        with pytest.raises(InvalidToken):
            shared.decrypt(value)
        assert own.decrypt(value) == shared.decrypt(original), (table, column)
    assert mirror.rewrap(harness.config, now_ms=harness.clock.now_ms()) == {'moved': 0, 'unreadable': 0, 'done': True}
    with harness.client() as client:
        assert readable(harness, client, owner, wife, member) == before


def test_rewrap_is_bounded_resumable_and_reads_stay_whole_in_between(tmp_path, monkeypatch):
    harness = Harness(tmp_path, processing_master_key_file=master_path(tmp_path))
    a, b = harness.account(), harness.account()
    with harness.client() as client:
        for person in (a, b):
            for cid in ('c1', 'c2', 'c3'):
                upload(client, person, cid, conversation(follow_ups=[], title=f'Title {cid}'))
    expected = {p.account_id: [store(harness, p).get_conversation(c, True) for c in ('c1', 'c2', 'c3')] for p in (a, b)}
    old = sealed_values(harness)
    keys.generate(harness.config.processing_master_key_file)
    ticks = itertools.count()
    monkeypatch.setattr(mirror.time, 'monotonic', lambda: next(ticks))
    passes = 0
    while True:
        passes += 1
        result = mirror.rewrap(harness.config, now_ms=1, budget_seconds=3, batch=2)
        for person in (a, b):  # mixed shared and account values in between: every read is whole
            assert [store(harness, person).get_conversation(c, True) for c in ('c1', 'c2', 'c3')] == \
                expected[person.account_id]
        if result['done']:
            break
        assert passes < 200
    assert passes > 3
    shared = mirror.ensure_key(harness.config)
    for account in (a, b):
        own = account_fernet(harness, account.account_id)
        for _table, _column, value in sealed_values(harness, account.account_id):
            own.decrypt(value)
            with pytest.raises(InvalidToken):
                shared.decrypt(value)
    # Accounts stay apart: A's key opens none of B's values.
    a_key = account_fernet(harness, a.account_id)
    for _table, _column, value in sealed_values(harness, b.account_id):
        with pytest.raises(InvalidToken):
            a_key.decrypt(value)
    assert len(sealed_values(harness)) == len(old)


def test_rewrap_waits_without_a_master_key_and_leaves_unreadable_values_alone(tmp_path):
    harness = Harness(tmp_path, processing_master_key_file=master_path(tmp_path))
    a = harness.account()
    with harness.client() as client:
        upload(client, a)
    with pytest.raises(keys.Unavailable):
        mirror.rewrap(harness.config, now_ms=1)
    stranger = Fernet(Fernet.generate_key()).encrypt(b'"sealed by some other key"')
    with db.transaction(harness.config.database_path) as conn:
        conn.execute('UPDATE mirror_topics SET name = ? WHERE account_id = ?', (stranger, a.account_id))
    keys.generate(harness.config.processing_master_key_file)
    result = mirror.rewrap(harness.config, now_ms=1)
    assert result['unreadable'] == 1 and result['moved'] > 0
    assert harness.rows('SELECT name FROM mirror_topics WHERE account_id = ?', (a.account_id,)) == [(stranger,)]


def test_new_values_use_the_account_key(harness, client):
    a = harness.account()
    upload(client, a)
    complete(client, a.headers)
    own, shared = account_fernet(harness, a.account_id), mirror.ensure_key(harness.config)
    values = sealed_values(harness, a.account_id)
    assert {t for t, _c, _v in values} >= {'mirror_conversations', 'mirror_transcript_lines', 'mirror_audio',
                                           'mirror_audio_chunks'}
    for _table, _column, value in values:
        own.decrypt(value)
        with pytest.raises(InvalidToken):
            shared.decrypt(value)
    (data,), = harness.rows('SELECT data FROM mirror_audio_chunks WHERE idx = 0')
    assert b'RIFF' not in data and own.decrypt(data) == wav(0)


def test_the_health_refresh_seals_with_the_account_key_even_after_its_table_was_rewrapped(harness, client):
    a = harness.account()
    upload(client, a)
    fresh = {'open_conversations': [], 'jobs': {'queued': 0, 'running': 0, 'failed': 0, 'oldest_queued_age_s': None},
             'close_holds': [], 'last_close': None, 'generated_at': 5}
    for _ in range(2):  # the first refresh creates the row; the second replaces it after any rewrap pass
        assert client.put('/v1/mirror/health', headers=a.headers,
                          json={'health': fresh, 'updated_at': 5}).status_code == 204
        values = [v for t, _c, v in sealed_values(harness, a.account_id) if t == 'mirror_health']
        assert values
        own, shared = account_fernet(harness, a.account_id), mirror.ensure_key(harness.config)
        for value in values:
            own.decrypt(value)
            with pytest.raises(InvalidToken):
                shared.decrypt(value)
    assert store(harness, a).get_recap_health()['jobs']['queued'] == 0


def test_the_connector_additions_seal_with_the_account_key_and_leave_nothing_to_rewrap(harness, client):
    """Folders, places, Ask files, rules and health, from a recap upload and from the account-wide PUT, are sealed with
    the account's key like every other mirror value. A rewrap pass then finds nothing to move and nothing unreadable:
    conversation_places.place_id is a plaintext key, never taken for a sealed value."""
    from test_mirror_folders import additions
    a = harness.account()
    upload(client, a, body=additions())
    projection = {key: additions()[key] for key in ('folder_catalog', 'ask_files', 'rules', 'rule_intervals', 'health')}
    assert client.put('/v1/mirror/account', headers=a.headers, json=projection).status_code == 204
    assert harness.rows('SELECT count(*) FROM mirror_conversation_places WHERE account_id = ?', (a.account_id,)) == [(1,)]
    values = sealed_values(harness, a.account_id)
    assert {'mirror_collections', 'mirror_places', 'mirror_ask_files', 'mirror_rules', 'mirror_health'} <= {t for t, _c, _v in values}
    own, shared = account_fernet(harness, a.account_id), mirror.ensure_key(harness.config)
    for table, column, value in values:
        own.decrypt(value)
        with pytest.raises(InvalidToken):
            shared.decrypt(value)
    mirror._REWRAPPED.clear()
    mirror._CURSORS.clear()
    assert mirror.rewrap(harness.config, now_ms=harness.clock.now_ms()) == {'moved': 0, 'unreadable': 0, 'done': True}
    assert store(harness, a).read_ask_file('a1') is not None
    # Deleting the last conversation in a folder prunes the folder, which reads its account-sealed values.
    assert client.delete('/v1/mirror/conversations/c1', headers=a.headers).status_code == 204
    assert harness.rows('SELECT count(*) FROM mirror_conversations WHERE account_id = ?', (a.account_id,)) == [(0,)]


def test_a_missing_master_key_is_a_503_and_never_a_new_key(harness, client):
    a = harness.account()
    upload(client, a)
    wrapped = harness.rows('SELECT wrapped FROM processing_account_key')
    key_file = harness.config.processing_master_key_file
    saved = key_file.read_bytes()
    key_file.unlink()
    for response in (client.get('/v1/mirror/status', headers=a.headers),
                     client.put(test_mirror.PATH + 'c2', headers=a.headers, json=conversation())):
        assert response.status_code == 503 and response.json() == {'error': 'processing-unavailable'}
    assert not key_file.exists() and harness.rows('SELECT wrapped FROM processing_account_key') == wrapped
    key_file.write_bytes(saved)
    assert client.get('/v1/mirror/status', headers=a.headers).json()['count'] == 1
    assert store(harness, a).get_conversation('c1')['gist'] == 'Budget for the garden'


def test_claude_edits_read_account_sealed_rows(harness, client):
    a = harness.account()
    upload(client, a)
    with db.transaction(harness.config.database_path) as conn:
        anchor = mcp_writes.transcript_anchor(conn, harness.config, a.account_id, {'conversation_id': 'c1', 'idx': 1})
    assert anchor == {'anchor': {'start_ms': 1000, 'text': 'Buy a wheelbarrow'}}
    assert json.loads(account_fernet(harness, a.account_id).decrypt(
        harness.rows('SELECT text FROM mirror_transcript_lines WHERE idx = 1')[0][0])) == 'Buy a wheelbarrow'


def test_with_the_flag_off_mirror_values_stay_on_the_shared_key_and_nothing_is_rewrapped(tmp_path):
    """RECAP_MIRROR_ACCOUNT_KEYS off (the default): the release before stage 1 can still read every row, so a rollback
    stays possible, even with the master key installed and processing using account keys."""
    harness = Harness(tmp_path, mirror_account_keys=False)
    a = harness.account()
    with db.transaction(harness.config.database_path) as conn:  # processing made A's key
        own = keys.account_key(conn, harness.config, a.account_id, now_ms=1)
    with harness.client() as client:
        upload(client, a, 'c1', conversation(follow_ups=[], title='Kept on the shared key'))
        before = store(harness, a).get_conversation('c1', True)
    shared = mirror.ensure_key(harness.config)
    values = sealed_values(harness, a.account_id)
    assert values and all(shared.decrypt(v) is not None for _t, _c, v in values)
    assert mirror.rewrap(harness.config, now_ms=1)['moved'] == 0
    assert [v for _t, _c, v in sealed_values(harness, a.account_id)] == [v for _t, _c, v in values]
    # A row sealed with the account key while the flag was on is still read.
    with db.transaction(harness.config.database_path) as conn:
        assert mirror.account_cipher(conn, harness.config, a.account_id).decrypt(own.encrypt(b'"x"')) == b'"x"'
    assert store(harness, a).get_conversation('c1', True) == before
    assert Config_from_env_flag({'RECAP_MIRROR_ACCOUNT_KEYS': 'on'}) is True
    assert Config_from_env_flag({}) is False


def Config_from_env_flag(env):
    from recap_server.config import Config
    return Config.from_env({'RECAP_DATA_DIR': '/nonexistent/recap', **env}).mirror_account_keys


def test_a_rewrap_transaction_is_bounded_by_bytes_as_well_as_rows(tmp_path):
    harness = Harness(tmp_path, processing_master_key_file=master_path(tmp_path))
    a = harness.account()
    with harness.client() as client:
        for cid in ('c1', 'c2', 'c3', 'c4'):
            upload(client, a, cid, conversation(follow_ups=[], title='T' * 2000))
    table, owner, columns = next(t for t in mirror.sealed_columns() if t[0] == 'mirror_conversations')
    with db.transaction(harness.config.database_path) as conn:
        sizes = [r[0] for r in conn.execute(
            f'SELECT {" + ".join(f"coalesce(length({c}), 0)" for c in columns)} FROM {table} ORDER BY rowid')]
        chosen, last = mirror._rewrap_rows(conn, table, owner, columns, 0, 100, sizes[0] + sizes[1])
        assert len(chosen) == 2 and not last
        chosen, _ = mirror._rewrap_rows(conn, table, owner, columns, 0, 100, 1)
        assert len(chosen) == 1, 'always at least one row, however large'
    keys.generate(harness.config.processing_master_key_file)
    before = store(harness, a).get_conversation('c1', True)
    while not mirror.rewrap(harness.config, now_ms=1, max_bytes=sizes[0])['done']:
        pass
    assert store(harness, a).get_conversation('c1', True) == before
