"""Snapshot size limits measure only the tables and columns a read loads, and each reader asks only for its own."""
import json

from apple_fakes import bearer
from recap_server import db, mirror, mirror_audio
from test_mcp_mirror import call
from test_mirror import PATH, conversation, store, upload
from test_mirror_folders import additions
from test_oauth import authorized, exchange, oauth_client, oauth_harness, rpc  # noqa: F401 (fixtures)

BULK_COUNT = 76
BULK_TEXT = 700_000
PROFILE = {
    'version': 1, 'name': 'Jane', 'aliases': ['J'], 'kind': 'person', 'updated_at': 1768039300000,
    'facts': [{
        'id': '12', 'field': 'coffee', 'value': 'Oat milk', 'unit': None, 'author': 'learned',
        'observed_on': None, 'first_seen': 1768039201000, 'last_seen': 1768039201000, 'revision': 5,
        'sources': [{'conversation_id': 'c1', 'idx': 1, 'start_ms': 1000, 'said_at': 1768039201000,
                     'quote': 'Buy a wheelbarrow', 'speaker': 'Mark'}],
        'earlier_sources': [],
    }],
}
KEY_DETAILS = [{'heading': 'Key details', 'body': 'x',
                'key_details': [{'id': 'k1', 'text': 'Bring the umbrella.', 'kind': 'fact', 'person': None,
                                 'person_name': None, 'quote': None, 'start_ms': None}]}]
RICH_CALLS = {
    'list_conversations': {'from': '2026-01-10', 'to': '2026-01-11'},
    'get_conversation': {'id': 'c1', 'include_transcript': True},
    'get_day': {'date': '2026-01-10'},
    'get_week': {'date': '2026-01-10'},
    'list_changes': {'since': '2026-01-01T00:00:00Z'},
    'list_follow_ups': {},
    'list_key_details': {},
    'list_people': {},
    'get_person': {'id': 'p1'},
    'list_topics': {},
    'get_topic': {'id': 't1'},
    'list_folders': {},
    'get_folder': {'id': 'f1'},
    'list_places': {},
    'get_place': {'id': 'p1'},
    'list_ask_files': {},
    'read_ask_file': {'uid': 'a1'},
    'list_rules': {},
    'explain_recording': {'conversation_id': 'c1'},
    'explain_time': {'at': '2026-01-10T10:00:00Z'},
    'get_recap_health': {},
    'query': {'sql': "SELECT id, title FROM conversations WHERE id = 'c1'"},
}
SEARCH_CALLS = [
    ({'query': 'wheelbarrow'}, ['c1']),
    ({'query': 'nothingmatcheshere'}, []),
    ({'query': 'wheelbarrow', 'from': '2026-01-10', 'to': '2026-01-11'}, ['c1']),
    ({'query': 'wheelbarrow', 'from': '2026-01-11'}, []),
    ({'query': 'wheelbarrow', 'person': 'J', 'topic': 'Garden'}, ['c1']),
]


def rich_body(**changes):
    body = additions(summary_sections=KEY_DETAILS)
    body.update(changes)
    return body


def connect_account(client, harness):
    account, registration, code = authorized(client, harness)
    issued = exchange(client, registration, code)
    assert issued.status_code == 200, issued.text
    access = issued.json()['access_token']
    response = rpc(client, access, 'initialize', {
        'protocolVersion': '2025-06-18', 'capabilities': {}, 'clientInfo': {'name': 'snapshot-test', 'version': '1'}})
    assert response.status_code == 200, response.text
    headers = bearer(account['token'])
    assert client.put(PATH + 'c1', headers=headers, json=rich_body()).status_code == 204
    assert client.put('/v1/mirror/people/p1', headers=headers, json=PROFILE).status_code == 204
    return access, account


def seed_bulk_transcripts(harness, account_id):
    """Add made-up conversations whose transcripts alone exceed the 64 MiB snapshot limit."""
    start = mirror.timestamp('2025-06-01T10:00:00Z')
    chunk = 'x' * BULK_TEXT
    with db.transaction(harness.config.database_path) as conn:
        cipher = mirror.account_cipher(conn, harness.config, account_id)
        for i in range(BULK_COUNT):
            cid = f'bulk-{i:03d}'
            body = conversation(started_at=start + i * 60_000, ended_at=None, updated_at=start + i * 60_000,
                                title=f'Bulk {i}', gist='', summary_sections=[], follow_ups=[], people=[], topics=[],
                                lines=[{'idx': 0, 'start_ms': 0, 'end_ms': 1, 'speaker': None, 'text': chunk}])
            document = mirror.payload(json.dumps(body).encode(), cid)
            mirror._insert(conn, cipher, account_id, 'conversations', document)
            for line in document['lines']:
                mirror._insert(conn, cipher, account_id, 'transcript_lines', {**line, 'conversation_id': cid})
    with mirror.Mirror(harness.config, account_id)._source() as source:
        rows, size = mirror._usage(source, account_id)
    assert size > harness.config.mirror_snapshot_bytes
    assert rows <= harness.config.mirror_quota_rows and size <= harness.config.mirror_quota_bytes


def assert_rich_results(results):
    assert [c['id'] for c in results['list_conversations']['conversations']] == ['c1']
    record = results['get_conversation']['conversation']
    assert record['title'] == 'Planning Saturday' and [line['idx'] for line in record['lines']] == [0, 1]
    assert [line['text'] for line in record['lines']] == ['Hello there', 'Buy a wheelbarrow']
    assert [c['id'] for c in results['get_day']['conversations']] == ['c1']
    assert results['get_day']['follow_ups'] == []
    week = results['get_week']
    assert (week['from'], week['to']) == ('2026-01-05', '2026-01-12')
    assert [c['id'] for c in week['days'][5]['conversations']] == ['c1']
    assert [f['id'] for f in week['days'][6]['follow_ups']] == ['f1']
    assert [c['id'] for c in results['list_changes']['conversations']] == ['c1']
    assert results['list_changes']['conversations'][0]['key_details'][0]['id'] == 'k1'
    assert [f['id'] for f in results['list_follow_ups']['follow_ups']] == ['f1']
    assert [d['id'] for d in results['list_key_details']['key_details']] == ['k1']
    assert [(p['id'], p['kind']) for p in results['list_people']['people']] == [('p1', 'person')]
    person = results['get_person']['person']
    assert [c['id'] for c in person['conversations']] == ['c1']
    assert person['facts'][0]['value'] == 'Oat milk' and person['facts'][0]['sources'][0]['idx'] == 1
    assert results['list_topics']['topics'][0]['name'] == 'Garden'
    assert [c['id'] for c in results['get_topic']['topic']['conversations']] == ['c1']
    assert results['list_folders']['folders'][0]['id'] == 'f1' and results['list_folders']['folders'][0]['count'] == 1
    assert [c['id'] for c in results['get_folder']['folder']['conversations']] == ['c1']
    assert results['list_places']['places'] == [{'id': 'p1', 'name': 'Library'}]
    assert [c['id'] for c in results['get_place']['place']['conversations']] == ['c1']
    assert results['list_ask_files']['files'][0]['uid'] == 'a1' and 'content' not in results['list_ask_files']['files'][0]
    assert results['read_ask_file']['file']['content'] == 'hello'
    assert results['list_rules']['rules'][0]['name'] == 'Work'
    assert results['explain_recording']['rules'][0]['name'] == 'Work'
    assert results['explain_time']['rules'][0]['name'] == 'Work'
    assert results['get_recap_health']['jobs']['queued'] == 0
    assert results['query']['rows'] == [['c1', 'Planning Saturday']]


def test_readers_measure_only_the_tables_and_columns_they_load(oauth_client, oauth_harness, monkeypatch):
    access, account = connect_account(oauth_client, oauth_harness)
    seed_bulk_transcripts(oauth_harness, account['accountId'])
    assert call(oauth_client, access, 'list_conversations')['conversations'][0]['id'] == 'bulk-000'
    assert len(call(oauth_client, access, 'list_conversations')['conversations']) == BULK_COUNT + 1
    for arguments, expected in SEARCH_CALLS:
        assert [c['id'] for c in call(oauth_client, access, 'search', **arguments)['conversations']] == expected
    assert call(oauth_client, access, 'query', sql='SELECT count(*) FROM transcript_lines')['rows'] == [[2 + BULK_COUNT]]
    assert call(oauth_client, access, 'query', sql='SELECT count(*) FROM conversations')['rows'] == [[1 + BULK_COUNT]]
    refused = rpc(oauth_client, access, 'tools/call',
                  {'name': 'query', 'arguments': {'sql': 'SELECT text FROM transcript_lines'}}).json()['result']
    assert refused['isError'] and 'Mirror is too large to query safely' in refused['content'][0]['text']

    results = {name: call(oauth_client, access, name, **args) for name, args in RICH_CALLS.items()}
    assert_rich_results(results)

    # Reading one conversation's transcript loads only its lines, not the bulk conversations' lines.
    single = mirror.Mirror(oauth_harness.config, account['accountId']).get_conversation('bulk-000', True)
    assert [line['text'] for line in single['lines']] == ['x' * BULK_TEXT]

    # mark_handled checks ids through list_follow_ups, so it goes through the snapshot too.
    assert call(oauth_client, access, 'mark_handled', ids=['f1'])['handled'] is True

    # play_moment reads its transcript lines with get_conversation(include_transcript=True).
    start_ms = mirror.timestamp('2026-01-10T10:00:00Z')
    descriptor = {'start_ms': start_ms, 'end_ms': start_ms + 180_000, 'segments': ['seg-1'], 'forgotten': []}
    monkeypatch.setattr(mirror_audio.server_audio, 'load', lambda *args: descriptor)
    monkeypatch.setattr(mirror_audio.server_audio, 'available', lambda *args: True)
    response = rpc(oauth_client, access, 'tools/call',
                   {'name': 'play_moment', 'arguments': {'conversation_id': 'c1', 'start_ms': 1500}})
    result = response.json()['result']
    assert not result.get('isError'), result
    clip = result['structuredContent']['clip']
    assert (clip['start_ms'], clip['end_ms']) == (0, 46_500)
    assert [line['text'] for line in clip['lines']] == ['Hello there', 'Buy a wheelbarrow']

    for uri, expected in [('recap://conversation/c1', 'Buy a wheelbarrow'),
                          ('recap://day/2026-01-10', 'Planning Saturday'), ('recap://person/p1', 'Jane')]:
        response = rpc(oauth_client, access, 'resources/read', {'uri': uri})
        assert response.status_code == 200 and 'error' not in response.json(), response.text
        assert expected in response.json()['result']['contents'][0]['text']

    # Another account is unaffected by the oversized first account and never sees its rows.
    other = oauth_harness.account()
    secret = 'Other account only orchard'
    body = conversation(title=secret, gist=secret, follow_ups=[{'id': 'f-other', 'text': secret}],
                        people=[{'id': 'po', 'name': secret}], topics=[{'id': 'to', 'name': secret}],
                        lines=[{'idx': 0, 'start_ms': 0, 'end_ms': 1, 'speaker': None, 'text': secret}])
    assert oauth_client.put(PATH + 'other', headers=other.headers, json=body).status_code == 204
    assert 'other' not in [c['id'] for c in call(oauth_client, access, 'list_conversations')['conversations']]
    for name, args in RICH_CALLS.items():
        assert secret not in json.dumps(call(oauth_client, access, name, **args))
    other_store = mirror.Mirror(oauth_harness.config, other.account_id)
    assert [c['id'] for c in other_store.list_conversations()] == ['other']
    assert [c['id'] for c in other_store.search(secret)] == ['other']
    assert other_store.get_conversation('bulk-000') is None
    assert other_store.get_person('p1') is None
    assert other_store.query('SELECT count(*) FROM conversations')['rows'] == [[1]]
    assert other_store.query('SELECT count(*) FROM transcript_lines')['rows'] == [[1]]
    assert call(oauth_client, access, 'query', sql='SELECT count(*) FROM conversations')['rows'] == [[1 + BULK_COUNT]]


def test_snapshot_usage_counts_only_the_planned_tables_and_columns(harness, client):
    account = harness.account()
    upload(client, account)
    api = store(harness, account)
    need = api._need_for({'conversations': {'title'}})
    with api._source() as source:
        rows, size = api._snapshot_usage(source, need)
        title = source.execute('SELECT length(title) FROM mirror_conversations WHERE account_id = ?',
                               (account.account_id,)).fetchone()[0]
        lines = source.execute('SELECT count(*) FROM mirror_transcript_lines WHERE account_id = ?',
                               (account.account_id,)).fetchone()[0]
        fts = source.execute('SELECT length(transcript) FROM mirror_fts WHERE account_id = ?',
                             (account.account_id,)).fetchone()[0]
    assert lines == 2 and fts > 0
    assert rows == 1 and size == len('c1') + title


def test_small_library_results_are_unchanged(oauth_client, oauth_harness):
    access, _account = connect_account(oauth_client, oauth_harness)
    results = {name: call(oauth_client, access, name, **args) for name, args in RICH_CALLS.items()}
    assert_rich_results(results)
    for arguments, expected in SEARCH_CALLS:
        assert [c['id'] for c in call(oauth_client, access, 'search', **arguments)['conversations']] == expected
    assert call(oauth_client, access, 'query', sql='SELECT count(*) FROM transcript_lines')['rows'] == [[2]]
    assert call(oauth_client, access, 'get_conversation', id='c1')['conversation'].get('lines') is None
