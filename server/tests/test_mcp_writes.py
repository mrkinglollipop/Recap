"""MCP4 write contract through OAuth/SDK, with real mirror rows and a fake push seam."""
import json
import shutil
import sqlite3
import threading
from concurrent.futures import ThreadPoolExecutor

import pytest

from recap_server import mcp_links, mcp_writes

from apple_fakes import bearer
from recap_server import db, feed, migrate, mirror
from test_mirror import conversation
from test_oauth import authorized, exchange, oauth_client, oauth_harness, rpc  # noqa: F401


CASES = [
    ('update_recap', {'conversation_id': 'c1', 'changes': {'title': 'Revised', 'gist': '', 'summary_sections': []}}),
    ('add_note', {'conversation_id': 'c1', 'text': 'Remember the seedlings'}),
    ('fix_transcript', {'conversation_id': 'c1', 'idx': 1, 'text': 'Buy two wheelbarrows'}),
    ('update_person', {'id': 'p1', 'changes': {'name': 'Janet', 'aliases': ['Jane', 'J']}}),
    ('set_topics', {'conversation_id': 'c1', 'topic_ids': ['t1']}),
    ('create_reminder', {'conversation_id': 'c1', 'title': 'Seed order', 'due': '2026-01-12',
                         'notes': 'Use the garden list', 'follow_up_id': 'f1'}),
    ('create_event', {'conversation_id': 'c1', 'title': 'Garden day', 'start': '2026-01-12T09:00:00-05:00',
                      'end': '2026-01-12T15:00:00Z', 'notes': 'Bring seeds', 'location': 'Garden'}),
    ('delete_conversation', {'conversation_id': 'c1'}),
]
WRITE_NAMES = {name for name, _ in CASES}


def test_folder_change_kinds_are_admitted_by_feed_schema(harness):
    account = harness.account()
    with db.transaction(harness.config.database_path) as conn:
        first, inserted = feed.enqueue(conn, account.account_id, 'file-op', 'file_conversation',
                                       {'conversation_id': 'c1', 'folder_id': 'f1'}, now_ms=1)
        second, inserted_again = feed.enqueue(conn, account.account_id, 'unfile-op', 'unfile_conversation',
                                              {'conversation_id': 'c1', 'folder_id': 'f1'}, now_ms=2)
    assert inserted and inserted_again
    assert (first['kind'], second['kind']) == ('file_conversation', 'unfile_conversation')


@pytest.fixture
def connected(oauth_client, oauth_harness):
    account, registration, code = authorized(oauth_client, oauth_harness)
    token = exchange(oauth_client, registration, code).json()['access_token']
    uploaded = oauth_client.put('/v1/mirror/conversations/c1', headers=bearer(account['token']), json=conversation())
    assert uploaded.status_code == 204, uploaded.text
    calls, notified = [], threading.Event()

    def notify(account_id):
        # A separate connection can read it only after the enqueue committed.
        assert oauth_harness.rows('SELECT id FROM change_feed WHERE account_id = ?', (account_id,))
        calls.append(account_id)
        notified.set()

    oauth_harness.app.state.context.push_notify = notify
    return token, account, calls, notified


def invoke(client, token, name, args, operation_id='edit-1'):
    if name == 'delete_conversation':
        # These clients show no confirm; a delete goes ahead only once the owner said yes in chat.
        args = {'owner_confirmed_in_chat': True, **args}
    response = rpc(client, token, 'tools/call', {'name': name, 'arguments': {**args, 'operation_id': operation_id}})
    assert response.status_code == 200, response.text
    return response.json()['result']


def success(client, token, name, args, operation_id='edit-1'):
    result = invoke(client, token, name, args, operation_id)
    assert not result.get('isError'), result
    return result['structuredContent']


def snapshot(harness):
    # Inspect persisted bytes, not just a particular read projection.
    return {table: harness.rows(f'SELECT * FROM mirror_{table}') for table in mirror.TABLES}


def expected_payload(name, args):
    payload = {'by': 'Claude', **args}
    if name == 'create_reminder':
        payload['due'] = '2026-01-12T00:00:00.000Z'
    elif name == 'create_event':
        payload.update(start='2026-01-12T14:00:00.000Z', end='2026-01-12T15:00:00.000Z')
    elif name == 'fix_transcript':
        # FXC: the mirrored line idx 1 addressed when the change was queued.
        payload['anchor'] = {'start_ms': 1000, 'text': 'Buy a wheelbarrow'}
    elif name == 'update_recap':
        # The title and gist the mirror held when queued; the phone applies only while it still has them.
        payload['base'] = {'title': 'Planning Saturday', 'gist': 'Budget for the garden'}
    elif name == 'update_person':
        payload['base'] = {'name': 'Jane', 'aliases': ['J']}
    elif name == 'set_topics':
        payload['base'] = {'topic_ids': ['t1']}
    return payload


@pytest.mark.parametrize('name,args', CASES)
def test_each_tool_queues_one_exact_change_without_mutating_mirror(connected, oauth_client, oauth_harness, name, args):
    token, account, calls, notified = connected
    before = snapshot(oauth_harness)
    receipt = success(oauth_client, token, name, args)
    assert receipt == {'id': receipt['id'], 'operation_id': 'edit-1', 'state': 'pending', 'status': feed.STATUS,
                       'open_url': mcp_writes.open_url(name, args), 'link_note': receipt['link_note']}
    assert receipt['link_note'] == mcp_links.LINK_NOTE
    if name == 'delete_conversation':
        assert receipt['open_url'] is None
    else:
        assert receipt['open_url'].startswith(f'{mcp_links.SCHEME}://')
    assert notified.wait(2) and calls == [account['accountId']]
    assert success(oauth_client, token, name, args) == receipt
    assert len(calls) == 1 and snapshot(oauth_harness) == before
    pending = oauth_client.get('/v1/feed', headers=bearer(account['token'])).json()
    assert pending == {'items': [{'id': receipt['id'], 'kind': name, 'payload': expected_payload(name, args),
                                  'created_at': oauth_harness.clock.now_ms(), 'state': 'pending', 'reason': None,
                                  'operation_id': 'edit-1'}], 'next_after': receipt['id'], 'has_more': False}
    ack = oauth_client.post(f"/v1/feed/{receipt['id']}/ack", headers=bearer(account['token']), json={'state': 'applied'})
    assert ack.status_code == 200, ack.text
    assert snapshot(oauth_harness) == before  # ACK itself must not mutate the mirror either.
    retry = success(oauth_client, token, name, args)
    assert retry['id'] == receipt['id'] and retry['state'] == 'applied' and len(calls) == 1


@pytest.mark.parametrize('name,args', CASES)
def test_each_tool_refuses_missing_target_ids(connected, oauth_client, oauth_harness, name, args):
    token, _, calls, _ = connected
    key = 'conversation_id' if 'conversation_id' in args else 'id'
    response = invoke(oauth_client, token, name, {**args, key: 'missing'})
    assert response['isError'] and 'not found' in str(response)
    assert oauth_harness.rows('SELECT id FROM change_feed') == [] and calls == []


@pytest.mark.parametrize('name,args', CASES)
def test_each_tool_refuses_targets_owned_only_by_another_account(connected, oauth_client, oauth_harness,
                                                               monkeypatch, name, args):
    _, account_a, calls, _ = connected
    original = oauth_harness.apple.token
    with monkeypatch.context() as patch:
        patch.setattr(oauth_harness.apple, 'token', lambda raw, **claims: original(raw, sub='write-account-b', **claims))
        account_b, registration, code = authorized(oauth_client, oauth_harness)
    token_b = exchange(oauth_client, registration, code).json()['access_token']
    response = invoke(oauth_client, token_b, name, args)
    assert response['isError'] and 'not found' in str(response)
    assert oauth_harness.rows('SELECT id FROM change_feed') == [] and calls == []
    # Identical IDs in B are allowed, but the row and wakeup must belong to B.
    uploaded = oauth_client.put('/v1/mirror/conversations/c1', headers=bearer(account_b['token']), json=conversation())
    assert uploaded.status_code == 204, uploaded.text
    receipt = success(oauth_client, token_b, name, args)
    assert oauth_harness.rows('SELECT account_id FROM change_feed') == [(account_b['accountId'],)]
    assert oauth_client.get('/v1/feed', headers=bearer(account_a['token'])).json()['items'] == []
    assert oauth_client.get('/v1/feed', headers=bearer(account_b['token'])).json()['items'][0]['id'] == receipt['id']


@pytest.mark.parametrize('name,args', CASES)
def test_each_tool_requires_full_scope_and_valid_token(connected, oauth_client, oauth_harness, name, args):
    token, account, calls, _ = connected
    with db.transaction(oauth_harness.config.database_path) as conn:
        conn.execute("UPDATE oauth_connection SET scope = 'recap:read' WHERE account_id = ?", (account['accountId'],))
    # The current AS issues only recap. A lesser-scope stored grant must still fail at the SDK auth boundary.
    response = rpc(oauth_client, token, 'tools/call', {'name': name, 'arguments': {**args, 'operation_id': 'scope'}})
    assert response.status_code == 403 and 'insufficient_scope' in response.text
    invalid = rpc(oauth_client, 'invalid-token', 'tools/call', {'name': name, 'arguments': args})
    assert invalid.status_code == 401
    assert oauth_harness.rows('SELECT id FROM change_feed') == [] and calls == []


def test_discovery_describes_all_write_tools_and_retry_contract(connected, oauth_client):
    token, _, _, _ = connected
    tools = {t['name']: t for t in rpc(oauth_client, token, 'tools/list', {}).json()['result']['tools']}
    for name in WRITE_NAMES:
        tool = tools[name]
        assert 'change applies on the phone' in ' '.join(tool['description'].lower().split()), name
        assert 'claude' in tool['description'].lower() and 'operation_id' in tool['description']
        assert tool['annotations']['readOnlyHint'] is False and tool['annotations']['idempotentHint'] is True
        assert tool['annotations']['destructiveHint'] is (name not in {
            'add_note', 'create_reminder', 'create_event'})
        assert 'operation_id' in tool['inputSchema']['required']
        assert 'account_id' not in tool['inputSchema']['properties']


@pytest.mark.parametrize('name,args,expected', [
    ('fix_transcript', {'conversation_id': 'c1', 'idx': 99, 'text': 'Words'}, 'idx not found'),
    ('set_topics', {'conversation_id': 'c1', 'topic_ids': ['missing']}, 'not found'),
    ('set_topics', {'conversation_id': 'c1', 'topic_ids': ['t1', 't1']}, 'duplicates'),
    ('create_reminder', {'conversation_id': 'c1', 'title': 'Words', 'follow_up_id': 'missing'}, 'not found'),
    ('create_event', {'conversation_id': 'c1', 'title': 'Words', 'start': '2026-01-12', 'end': '2026-01-12'}, 'after'),
    ('update_recap', {'conversation_id': 'c1', 'changes': {}}, 'at least one'),
    ('update_recap', {'conversation_id': 'c1', 'changes': {'title': None}}, 'cannot be null'),
    ('update_recap', {'conversation_id': 'c1', 'changes': {'bogus': 'Words'}}, 'Extra inputs'),
    ('update_person', {'id': 'p1', 'changes': {'aliases': [' ']}}, 'blank'),
    ('update_person', {'id': 'p1', 'changes': {}}, 'at least one'),
    ('add_note', {'conversation_id': 'c1', 'text': ' '}, 'blank'),
    ('fix_transcript', {'conversation_id': 'c1', 'idx': -1, 'text': 'Words'}, 'greater'),
    ('add_note', {'conversation_id': 'c1', 'text': 'x' * feed.TEXT_BYTES}, '1 MiB'),
])
def test_invalid_edits_are_not_enqueued(connected, oauth_client, oauth_harness, name, args, expected):
    token, _, calls, _ = connected
    result = invoke(oauth_client, token, name, args)
    assert result['isError'] and expected in str(result), result
    assert oauth_harness.rows('SELECT id FROM change_feed') == [] and calls == []


def test_fix_transcript_anchor_is_the_mirrored_line_and_survives_retry_after_resegmenting(
        connected, oauth_client, oauth_harness):
    # FXC/H5: idx alone is not a stable identity. The queued change carries the line's start and original text,
    # taken from the mirror at enqueue time; a retry after the phone re-mirrors keeps the first anchor.
    token, account, _, _ = connected
    args = {'conversation_id': 'c1', 'idx': 1, 'text': 'Buy two wheelbarrows'}
    receipt = success(oauth_client, token, 'fix_transcript', args, 'anchored')
    lines = [{'idx': 0, 'start_ms': 0, 'end_ms': 500, 'speaker': 'Jane', 'text': 'Hello'},
             {'idx': 1, 'start_ms': 500, 'end_ms': 1000, 'speaker': 'Jane', 'text': 'there'},
             {'idx': 2, 'start_ms': 1000, 'end_ms': 2000, 'speaker': 'Mark', 'text': 'Buy a wheelbarrow'}]
    uploaded = oauth_client.put('/v1/mirror/conversations/c1', headers=bearer(account['token']),
                                json=conversation(lines=lines))
    assert uploaded.status_code == 204, uploaded.text
    assert success(oauth_client, token, 'fix_transcript', args, 'anchored')['id'] == receipt['id']
    later = success(oauth_client, token, 'fix_transcript', {**args, 'idx': 2}, 'anchored-2')
    items = {item['id']: item['payload'] for item in
             oauth_client.get('/v1/feed', headers=bearer(account['token'])).json()['items']}
    assert items == {receipt['id']: {'by': 'Claude', **args, 'anchor': {'start_ms': 1000, 'text': 'Buy a wheelbarrow'}},
                     later['id']: {'by': 'Claude', **args, 'idx': 2,
                                   'anchor': {'start_ms': 1000, 'text': 'Buy a wheelbarrow'}}}
    # The anchor is server-derived from the current mirror (idx 1 is now 'there'); a caller-supplied one is ignored.
    smuggled = invoke(oauth_client, token, 'fix_transcript', {**args, 'anchor': {'start_ms': 0, 'text': 'Hello'}}, 's')
    if not smuggled.get('isError'):
        queued = oauth_harness.rows("SELECT payload FROM change_feed WHERE operation_id = 's'")
        assert json.loads(queued[0][0])['anchor'] == {'start_ms': 500, 'text': 'there'}


def test_reminder_follow_up_must_belong_to_selected_conversation(connected, oauth_client, oauth_harness):
    token, account, _, _ = connected
    uploaded = oauth_client.put('/v1/mirror/conversations/c2', headers=bearer(account['token']),
                                json=conversation(follow_ups=[]))
    assert uploaded.status_code == 204
    result = invoke(oauth_client, token, 'create_reminder', {'conversation_id': 'c2', 'title': 'Seeds', 'follow_up_id': 'f1'})
    assert result['isError'] and 'does not belong' in str(result)
    assert oauth_harness.rows('SELECT id FROM change_feed') == []


def test_reference_ids_from_other_accounts_are_not_accepted(connected, oauth_client, oauth_harness):
    token, _, _, _ = connected
    other = oauth_harness.account()
    body = conversation(people=[{'id': 'other-person', 'name': 'Other'}],
                        topics=[{'id': 'other-topic', 'name': 'Other'}],
                        follow_ups=[{'id': 'other-follow-up', 'text': 'Other'}])
    response = oauth_client.put('/v1/mirror/conversations/c1', headers=other.headers, json=body)
    assert response.status_code == 204
    for name, args in [
        ('set_topics', {'conversation_id': 'c1', 'topic_ids': ['other-topic']}),
        ('create_reminder', {'conversation_id': 'c1', 'title': 'Words', 'follow_up_id': 'other-follow-up'}),
    ]:
        result = invoke(oauth_client, token, name, args)
        assert result['isError'] and 'not found' in str(result)
    assert oauth_harness.rows('SELECT id FROM change_feed') == []


def test_partial_patches_clear_lists_and_normalize_dates(connected, oauth_client, oauth_harness):
    token, _, _, _ = connected
    cases = [
        ('update_recap', {'conversation_id': 'c1', 'changes': {'summary_sections': {'Notes': 'Words'}}}),
        ('update_person', {'id': 'p1', 'changes': {'aliases': []}}),
        ('set_topics', {'conversation_id': 'c1', 'topic_ids': []}),
        ('create_reminder', {'conversation_id': 'c1', 'title': 'New'}),
    ]
    for i, (name, args) in enumerate(cases):
        result = success(oauth_client, token, name, args, str(i))
        payload = json.loads(oauth_harness.rows('SELECT payload FROM change_feed WHERE id = ?', (result['id'],))[0][0])
        expected = {'by': 'Claude', **args}
        if name == 'create_reminder':
            expected.update(due=None, notes=None, follow_up_id=None)
        # Only the replaced fields are pinned: summary_sections is not, aliases and topics are.
        base = payload.pop('base', None)
        assert (base is None) == (name in ('update_recap', 'create_reminder'))
        assert payload == expected


def test_retry_after_phone_delete_and_conflicting_reuse(connected, oauth_client, oauth_harness):
    token, account, calls, notified = connected
    args = {'conversation_id': 'c1'}
    receipt = success(oauth_client, token, 'delete_conversation', args)
    assert notified.wait(2)
    headers = bearer(account['token'])
    assert oauth_client.post(f"/v1/feed/{receipt['id']}/ack", headers=headers, json={'state': 'applied'}).status_code == 200
    assert oauth_client.delete('/v1/mirror/conversations/c1', headers=headers).status_code == 204
    retry = success(oauth_client, token, 'delete_conversation', args)
    assert retry['id'] == receipt['id'] and retry['state'] == 'applied'
    result = invoke(oauth_client, token, 'delete_conversation', {'conversation_id': 'different'})
    assert result['isError'] and 'different content' in str(result)
    assert len(calls) == 1 and len(oauth_harness.rows('SELECT id FROM change_feed')) == 1


def test_concurrent_write_retry_uses_one_feed_row_and_push(connected, oauth_client, oauth_harness):
    token, _, calls, notified = connected
    def send(_):
        return success(oauth_client, token, 'add_note', {'conversation_id': 'c1', 'text': 'One note'})['id']
    with ThreadPoolExecutor(max_workers=4) as pool:
        ids = list(pool.map(send, range(4)))
    assert len(set(ids)) == 1 and notified.wait(2) and len(calls) == 1
    assert oauth_harness.rows('SELECT count(*) FROM change_feed') == [(1,)]


def test_phone_reupload_is_the_only_way_to_update_the_mirror(connected, oauth_client, oauth_harness):
    token, account, _, _ = connected
    success(oauth_client, token, 'update_recap', {'conversation_id': 'c1', 'changes': {'title': 'New title'}})
    store = mirror.Mirror(oauth_harness.config, account['accountId'])
    assert store.get_conversation('c1')['title'] == 'Planning Saturday'
    uploaded = oauth_client.put('/v1/mirror/conversations/c1', headers=bearer(account['token']),
                                json=conversation(title='New title'))
    assert uploaded.status_code == 204
    assert store.get_conversation('c1')['title'] == 'New title'


@pytest.mark.parametrize('retain_row', [True, False])
def test_009_preserves_existing_rows_retry_constraints_and_id_high_water(tmp_path, retain_row):
    old = tmp_path / 'old-migrations'
    old.mkdir()
    for migration in migrate.migration_files():
        if int(migration.name[:3]) < 9:
            shutil.copy(migration, old / migration.name)
    account_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'
    database = tmp_path / 'old.sqlite'
    migrate.migrate(database, directory=old)
    with db.transaction(database) as conn:
        conn.execute("INSERT INTO account(id, created_at) VALUES (?, 1)", (account_id,))
        row, _ = feed.enqueue(conn, account_id, 'old-op', 'save_to_recap', {'title': 'Old'}, now_ms=1)
        conn.execute("UPDATE change_feed SET state = 'rejected', reason = 'Not now'")
        conn.execute("INSERT INTO change_feed(id, account_id, kind, payload, created_at, operation_id) "
                     "VALUES (500, ?, 'import_audio', '{}', 1, 'deleted-high-id')", (account_id,))
        conn.execute('DELETE FROM change_feed WHERE id = 500')
        if not retain_row:
            conn.execute('DELETE FROM change_feed')
    assert migrate.migrate(database) [:1] == ['009_mcp4s.sql']
    with db.transaction(database) as conn:
        assert conn.execute('PRAGMA foreign_key_check').fetchall() == []
        if retain_row:
            existing = feed.prior(conn, account_id, 'old-op', 'save_to_recap', {'title': 'Old'})
            assert (existing['id'], existing['state'], existing['reason']) == (row['id'], 'rejected', 'Not now')
        for name, _ in CASES:
            new, inserted = feed.enqueue(conn, account_id, name, name, {'by': 'Claude'}, now_ms=2)
            assert inserted and new['id'] > 500
        with pytest.raises(sqlite3.IntegrityError):
            feed.enqueue(conn, account_id, 'unknown', 'unknown-tool', {}, now_ms=3)
        with pytest.raises(sqlite3.IntegrityError):
            conn.execute("UPDATE change_feed SET state = 'rejected', reason = NULL")
        assert conn.execute("SELECT name FROM sqlite_schema WHERE type='index' AND name='change_feed_pending'").fetchone()
