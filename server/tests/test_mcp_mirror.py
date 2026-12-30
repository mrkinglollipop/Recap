"""Authenticated SDK transport reads of the real writer-uploaded MCP1 mirror."""
import json

import pytest

from apple_fakes import bearer
from recap_server import mcp_links
from test_mirror import conversation, upload
from test_oauth import authorized, exchange, oauth_client, oauth_harness, rpc  # noqa: F401 (fixtures)


TOOLS = {
    'search': {'query': 'wheelbarrow', 'from': '2026-01-10', 'to': '2026-01-11', 'person': 'J', 'topic': 'Garden'},
    'list_conversations': {'from': '2026-01-10', 'to': '2026-01-11'},
    'get_conversation': {'id': 'c1', 'include_transcript': True},
    'get_day': {'date': '2026-01-10'},
    'get_week': {'date': '2026-01-10'},
    'list_follow_ups': {'status': 'open', 'from': '2026-01-11', 'to': '2026-01-12'},
    'list_key_details': {'from': '2026-01-10', 'to': '2026-01-11'},
    'list_people': {}, 'get_person': {'id': 'p1'}, 'list_topics': {}, 'get_topic': {'id': 't1'},
    'list_folders': {}, 'get_folder': {'id': 'missing'}, 'list_places': {}, 'get_place': {'id': 'missing'},
    'list_ask_files': {}, 'read_ask_file': {'uid': 'missing'}, 'list_rules': {},
    'explain_recording': {'conversation_id': 'c1'}, 'explain_time': {'at': '2026-01-10T10:00:00Z'},
    'get_recap_health': {}, 'list_changes': {'since': '2026-01-01'},
    'query': {'sql': 'SELECT id, title FROM conversations ORDER BY id'},
}


@pytest.fixture
def connected(oauth_client, oauth_harness):
    account, registration, code = authorized(oauth_client, oauth_harness)
    issued = exchange(oauth_client, registration, code)
    assert issued.status_code == 200, issued.text
    access = issued.json()['access_token']
    response = rpc(oauth_client, access, 'initialize', {
        'protocolVersion': '2025-06-18', 'capabilities': {}, 'clientInfo': {'name': 'mirror-test', 'version': '1'}})
    assert response.status_code == 200, response.text
    assert {'tools', 'resources', 'prompts'} <= response.json()['result']['capabilities'].keys()
    response = oauth_client.put('/v1/mirror/conversations/c1', headers=bearer(account['token']), json=conversation())
    assert response.status_code == 204, response.text
    return access, account


def call(client, access, name, **arguments):
    response = rpc(client, access, 'tools/call', {'name': name, 'arguments': arguments})
    assert response.status_code == 200, response.text
    result = response.json()['result']
    assert not result.get('isError'), result
    data = result['structuredContent']
    assert 'iPhone' in data['link_note']  # MCP5: links back are in test_mcp5_cards.py
    assert data['time_zone'] == 'UTC'
    return data


def test_every_read_tool_reads_the_uploaded_mirror(connected, oauth_client):
    access, _ = connected
    results = {name: call(oauth_client, access, name, **args) for name, args in TOOLS.items()}
    for name in ('search', 'list_conversations', 'get_day'):
        assert [c['id'] for c in results[name]['conversations']] == ['c1']
    record = results['get_conversation']['conversation']
    assert record['title'] == 'Planning Saturday'
    assert record['started_at'] == '2026-01-10T10:00:00.000Z'
    assert record['ended_at'] == '2026-01-10T11:00:00.000Z'
    assert record['updated_at'] == '2026-01-10T12:00:00.000Z'
    assert record['open_url'] == f'{mcp_links.SCHEME}://conversation?id=c1'
    assert [line['idx'] for line in record['lines']] == [0, 1]
    assert record['lines'][1]['start_ms'] == 1000 and record['lines'][1]['text'] == 'Buy a wheelbarrow'
    assert record['follow_ups'][0]['due'] == '2026-01-11T00:00:00.000Z'
    assert 'lines' not in call(oauth_client, access, 'get_conversation', id='c1')['conversation']
    week = results['get_week']
    assert (week['from'], week['to']) == ('2026-01-05', '2026-01-12')
    assert len(week['days']) == 7 and week['days'][5]['conversations'][0]['id'] == 'c1'
    assert week['days'][6]['follow_ups'][0]['text'] == 'Order seeds'
    assert results['list_follow_ups']['follow_ups'][0]['owner'] == 'Mark'
    assert results['list_people']['people'][0]['aliases'] == ['J']
    assert results['get_person']['person']['conversations'][0]['id'] == 'c1'
    assert 'summary_sections' not in results['get_person']['person']['conversations'][0]
    assert results['list_topics']['topics'][0]['name'] == 'Garden'
    assert results['get_topic']['topic']['conversations'][0]['id'] == 'c1'
    assert results['query']['columns'] == ['id', 'title']
    assert results['query']['rows'] == [['c1', 'Planning Saturday']] and not results['query']['truncated']
    assert call(oauth_client, access, 'query', sql="SELECT x'00ff', 7, NULL")['rows'] == [[{'base64': 'AP8='}, 7, None]]


def test_wire_from_filter_and_descriptions(connected, oauth_client):
    access, _ = connected
    response = rpc(oauth_client, access, 'tools/list', {}).json()['result']['tools']
    tools = {tool['name']: tool for tool in response}
    assert set(tools) == set(TOOLS) | {
        'semantic_search',
        'whoami', 'save_to_recap', 'import_transcript', 'import_audio', 'feed_status',
        'update_recap', 'add_note', 'fix_transcript', 'update_person', 'set_topics', 'create_reminder', 'create_event', 'delete_conversation', 'get_audio', 'play_moment',
        'file_conversation', 'unfile_conversation', 'mark_handled', 'request_diagnostics', 'diagnostics_status', 'query_diagnostics'}
    for name in ('save_to_recap', 'import_transcript', 'import_audio'):
        assert tools[name]['description']
        assert tools[name]['annotations']['readOnlyHint'] is False
        assert tools[name]['annotations']['destructiveHint'] is False
        assert tools[name]['annotations']['idempotentHint'] is True
        assert 'operation_id' in tools[name]['inputSchema']['required']
    assert tools['feed_status']['description'] and tools['feed_status']['annotations']['readOnlyHint']
    for name in TOOLS:
        assert tools[name]['description'] and tools[name]['annotations']['readOnlyHint']
        assert 'account_id' not in tools[name]['inputSchema']['properties']
    for name in ('search', 'list_conversations', 'list_follow_ups'):
        properties = tools[name]['inputSchema']['properties']
        assert 'from' in properties and 'from_' not in properties
        args = {**TOOLS[name], 'from': '2026-01-12'}
        key = 'follow_ups' if name == 'list_follow_ups' else 'conversations'
        assert call(oauth_client, access, name, **args)[key] == []
    assert call(oauth_client, access, 'list_follow_ups', status='done')['follow_ups'] == []
    assert call(oauth_client, access, 'get_day', date='2026-01-12')['conversations'] == []


@pytest.mark.parametrize('uri,expected', [
    ('recap://conversation/c1', 'Buy a wheelbarrow'),
    ('recap://day/2026-01-10', 'Planning Saturday'),
    ('recap://person/p1', 'Jane'),
])
def test_markdown_resource_templates(connected, oauth_client, uri, expected):
    access, _ = connected
    templates = rpc(oauth_client, access, 'resources/templates/list', {}).json()['result']['resourceTemplates']
    assert {r['uriTemplate'] for r in templates} == {
        'recap://conversation/{id}', 'recap://day/{date}', 'recap://person/{id}'}
    response = rpc(oauth_client, access, 'resources/read', {'uri': uri})
    assert response.status_code == 200, response.text
    content = response.json()['result']['contents'][0]
    assert content['mimeType'] == 'text/markdown'
    assert content['text'].startswith('# ') and expected in content['text']
    assert f'{mcp_links.SCHEME}://' in content['text']


@pytest.mark.parametrize('name,args,expected', [
    ('daily_recap', {'date': '2026-01-10'}, 'get_day(date="2026-01-10")'),
    ('weekly_review', {'date': '2026-01-10'}, 'get_week(date="2026-01-10")'),
    ('what_did_i_promise', {}, 'list_key_details'),
])
def test_prompts_offer_tool_driven_templates(connected, oauth_client, name, args, expected):
    access, _ = connected
    prompts = rpc(oauth_client, access, 'prompts/list', {}).json()['result']['prompts']
    assert {p['name'] for p in prompts} == {'daily_recap', 'weekly_review', 'what_did_i_promise'}
    response = rpc(oauth_client, access, 'prompts/get', {'name': name, 'arguments': args})
    assert response.status_code == 200, response.text
    message = response.json()['result']['messages'][0]
    assert message['role'] == 'user' and expected in message['content']['text']


def test_account_bound_reads_and_resources(connected, oauth_client, oauth_harness):
    access, account = connected
    other = oauth_harness.account()
    secret = 'Other account only orchard'
    # The same IDs exist in both accounts, plus records existing solely in B.
    upload(oauth_client, other, body=conversation(title=secret, gist=secret,
           summary_sections=[], lines=[], follow_ups=[{'id': 'f1', 'text': secret}],
           people=[{'id': 'p1', 'name': secret}], topics=[{'id': 't1', 'name': secret}]))
    upload(oauth_client, other, 'only-b', conversation(title=secret, gist=secret,
           summary_sections=[], lines=[], follow_ups=[],
           people=[{'id': 'only-b', 'name': secret}], topics=[{'id': 'only-b', 'name': secret}]))
    for name, args in TOOLS.items():
        assert secret not in json.dumps(call(oauth_client, access, name, **args))
    assert call(oauth_client, access, 'search', query='orchard')['conversations'] == []
    for name, field in [('get_conversation', 'conversation'), ('get_person', 'person'), ('get_topic', 'topic')]:
        assert call(oauth_client, access, name, id='only-b')[field] is None
    assert call(oauth_client, access, 'query', sql='SELECT DISTINCT account_id FROM conversations')['rows'] == [
        [account['accountId']]]
    for uri in ('recap://conversation/c1', 'recap://day/2026-01-10', 'recap://person/p1'):
        response = rpc(oauth_client, access, 'resources/read', {'uri': uri})
        assert 'error' not in response.json() and secret not in response.text
    for uri in ('recap://conversation/only-b', 'recap://person/only-b'):
        assert 'error' in rpc(oauth_client, access, 'resources/read', {'uri': uri}).json()


@pytest.mark.parametrize('sql', [
    'DELETE FROM conversations',
    "UPDATE conversations SET title = 'changed'",
    "ATTACH DATABASE ':memory:' AS other",
])
def test_sql_writes_are_refused_without_changing_the_mirror(connected, oauth_client, sql):
    access, _ = connected
    response = rpc(oauth_client, access, 'tools/call', {'name': 'query', 'arguments': {'sql': sql}})
    assert response.status_code == 200, response.text
    result = response.json()['result']
    assert result['isError'] and 'SQL query refused' in result['content'][0]['text']
    assert call(oauth_client, access, 'query', sql='SELECT title FROM conversations')['rows'] == [['Planning Saturday']]


@pytest.mark.parametrize('method,params', [
    ('tools/call', {'name': 'get_conversation', 'arguments': {'id': 'c1'}}),
    ('resources/read', {'uri': 'recap://conversation/c1'}),
    ('prompts/get', {'name': 'what_did_i_promise'}),
])
def test_mcp_reads_require_the_oauth_access_token(oauth_client, method, params):
    assert rpc(oauth_client, 'invalid-token', method, params).status_code == 401


def test_bookmarked_flag_round_trips_through_read_tools(connected, oauth_client):
    access, account = connected
    document = conversation()
    document['bookmarked'] = True
    response = oauth_client.put('/v1/mirror/conversations/c1', headers=bearer(account['token']), json=document)
    assert response.status_code == 204, response.text
    assert call(oauth_client, access, 'get_conversation', id='c1')['conversation']['bookmarked'] is True
    assert call(oauth_client, access, 'list_conversations')['conversations'][0]['bookmarked'] is True
    document['bookmarked'] = False
    response = oauth_client.put('/v1/mirror/conversations/c1', headers=bearer(account['token']), json=document)
    assert response.status_code == 204, response.text
    assert call(oauth_client, access, 'get_conversation', id='c1')['conversation']['bookmarked'] is False
    document['bookmarked'] = 'yes'
    assert oauth_client.put('/v1/mirror/conversations/c1', headers=bearer(account['token']), json=document).status_code == 422


def test_linked_calendar_meeting_round_trips_and_is_queryable(connected, oauth_client):
    # CALU3: the linked meeting reaches read tools and SQL; absent reads as null; a bad shape is refused.
    access, account = connected
    document = conversation()
    assert oauth_client.put('/v1/mirror/conversations/c1', headers=bearer(account['token']), json=document).status_code == 204
    assert call(oauth_client, access, 'get_conversation', id='c1')['conversation']['calendar'] is None
    meeting = {'title': 'Design review', 'started_at': 1_780_000_000_000, 'ended_at': 1_780_001_800_000,
               'attendees': ['Ana', 'Ben'], 'location': 'Room 4'}
    document['calendar'] = meeting
    response = oauth_client.put('/v1/mirror/conversations/c1', headers=bearer(account['token']), json=document)
    assert response.status_code == 204, response.text
    # Read tools show times as ISO, like the conversation's own.
    assert call(oauth_client, access, 'get_conversation', id='c1')['conversation']['calendar'] == {
        **meeting, 'started_at': '2026-05-28T20:26:40.000Z', 'ended_at': '2026-05-28T20:56:40.000Z'}
    rows = call(oauth_client, access, 'query', sql="SELECT json_extract(calendar, '$.title') FROM conversations")
    assert rows['rows'] == [['Design review']]
    document['calendar'] = {k: v for k, v in meeting.items() if k != 'location'}
    assert oauth_client.put('/v1/mirror/conversations/c1', headers=bearer(account['token']), json=document).status_code == 204
    assert call(oauth_client, access, 'get_conversation', id='c1')['conversation']['calendar']['location'] is None
    for bad in ({**meeting, 'notes': 'x'}, {**meeting, 'attendees': 'Ana'}, {**meeting, 'ended_at': meeting['started_at'] - 1},
                {'title': 'Design review'}, 'Design review'):
        document['calendar'] = bad
        assert oauth_client.put('/v1/mirror/conversations/c1', headers=bearer(account['token']), json=document).status_code == 422
    del document['calendar']
    assert oauth_client.put('/v1/mirror/conversations/c1', headers=bearer(account['token']), json=document).status_code == 204
    assert call(oauth_client, access, 'get_conversation', id='c1')['conversation']['calendar'] is None


def test_topic_group_round_trips_and_is_queryable(connected, oauth_client):
    # TGRP1: a topic's parent group reaches list_topics and SQL; absent reads as null; a bad value is refused.
    access, account = connected
    document = conversation()
    document['topics'] = [{'id': 't1', 'name': 'Garden'}]
    assert oauth_client.put('/v1/mirror/conversations/c1', headers=bearer(account['token']), json=document).status_code == 204
    assert call(oauth_client, access, 'list_topics')['topics'][0]['group_name'] is None
    document['topics'] = [{'id': 't1', 'name': 'Garden', 'group_name': 'Home'}]
    response = oauth_client.put('/v1/mirror/conversations/c1', headers=bearer(account['token']), json=document)
    assert response.status_code == 204, response.text
    assert call(oauth_client, access, 'list_topics')['topics'][0]['group_name'] == 'Home'
    rows = call(oauth_client, access, 'query', sql="SELECT name, group_name FROM topics")
    assert rows['rows'] == [['Garden', 'Home']]
    for bad in (7, ['Home']):
        document['topics'] = [{'id': 't1', 'name': 'Garden', 'group_name': bad}]
        assert oauth_client.put('/v1/mirror/conversations/c1', headers=bearer(account['token']), json=document).status_code == 422


def test_owner_importance_mark_round_trips_and_is_queryable(connected, oauth_client):
    # IMP1: the owner's mark reaches read tools and SQL (recap-eval's answer key); absent reads as null.
    access, account = connected
    document = conversation()
    assert oauth_client.put('/v1/mirror/conversations/c1', headers=bearer(account['token']), json=document).status_code == 204
    assert call(oauth_client, access, 'get_conversation', id='c1')['conversation']['owner_signal'] is None
    document['owner_signal'] = 'noise'
    response = oauth_client.put('/v1/mirror/conversations/c1', headers=bearer(account['token']), json=document)
    assert response.status_code == 204, response.text
    assert call(oauth_client, access, 'get_conversation', id='c1')['conversation']['owner_signal'] == 'noise'
    rows = call(oauth_client, access, 'query', sql="SELECT id, owner_signal FROM conversations WHERE owner_signal IS NOT NULL")
    assert rows['rows'] == [['c1', 'noise']]
    document['owner_signal'] = 'important'
    assert oauth_client.put('/v1/mirror/conversations/c1', headers=bearer(account['token']), json=document).status_code == 422


def test_reads_survive_a_recap_whose_sections_are_an_object(connected, oauth_client):
    """AD50-1: an edited recap may store summary_sections as an object; the output schema must accept it."""
    access, account = connected
    body = conversation(summary_sections={'Notes': 'Words'})
    response = oauth_client.put('/v1/mirror/conversations/c1', headers=bearer(account['token']), json=body)
    assert response.status_code == 204, response.text
    assert call(oauth_client, access, 'get_conversation', id='c1')['conversation']['summary_sections'] == {'Notes': 'Words'}
    for name, args in (('search', TOOLS['search']), ('list_conversations', TOOLS['list_conversations']),
                       ('get_day', TOOLS['get_day']), ('get_week', TOOLS['get_week']),
                       ('list_changes', TOOLS['list_changes'])):
        call(oauth_client, access, name, **args)
