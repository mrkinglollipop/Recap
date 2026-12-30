"""Skills over MCP (skills/list, skills/get, skill:// resources) and confirms before destructive writes."""
import hashlib

import pytest

from recap_server import mcp_skills

from apple_fakes import bearer
from test_mcp_writes import connected, snapshot  # noqa: F401
from test_oauth import authorized, exchange, oauth_client, oauth_harness  # noqa: F401

MODERN = '2026-07-28'
FORM = {'elicitation': {'form': {}}}


def call(client, token, method, params=None, capabilities=None, version=MODERN):
    params = dict(params or {})
    params['_meta'] = {'io.modelcontextprotocol/protocolVersion': version,
                       'io.modelcontextprotocol/clientInfo': {'name': 'test', 'version': '1'},
                       'io.modelcontextprotocol/clientCapabilities': capabilities or {}}
    headers = {**bearer(token), 'Accept': 'application/json, text/event-stream', 'Mcp-Protocol-Version': version,
               'Mcp-Method': method}
    name = params.get('name') or params.get('uri')
    if name:
        headers['Mcp-Name'] = name
    response = client.post('/mcp', headers=headers, json={'jsonrpc': '2.0', 'id': 1, 'method': method,
                                                          'params': params})
    return response.json()


@pytest.fixture
def token(oauth_client, oauth_harness):
    account, registration, code = authorized(oauth_client, oauth_harness)
    return exchange(oauth_client, registration, code).json()['access_token']


def test_discovery_advertises_skills_and_points_to_them(oauth_client, token):
    result = call(oauth_client, token, 'server/discover')['result']
    assert result['capabilities']['extensions'] == {mcp_skills.IDENTIFIER: {}}
    assert 'resources' in result['capabilities']
    assert 'skill://using-recap/SKILL.md' in result['instructions']
    assert 'skill://recap-task-lists/SKILL.md' in result['instructions']


def test_listed_manifests_match_the_bytes_served(oauth_client, token):
    listed = call(oauth_client, token, 'skills/list')['result']
    assert listed['resultType'] == 'complete' and listed['ttlMs'] > 0
    by_name = {skill['frontmatter']['name']: skill for skill in listed['skills']}
    assert set(by_name) == {'using-recap', 'recap-task-lists'}
    for name, skill in by_name.items():
        assert skill['uri'] == f'skill://{name}/SKILL.md'
        assert skill['uri'] in {r['uri'] for r in skill['resources']}
        assert call(oauth_client, token, 'skills/get', {'uri': skill['uri']})['result']['skill'] == skill
        for resource in skill['resources']:
            text = call(oauth_client, token, 'resources/read', {'uri': resource['uri']})['result']['contents'][0]['text']
            data = text.encode('utf-8')
            assert resource['size'] == len(data)
            assert resource['digest'] == 'sha256:' + hashlib.sha256(data).hexdigest()
            if resource['uri'] == skill['uri']:
                assert mcp_skills.frontmatter(text) == skill['frontmatter']


def test_unknown_skill_is_invalid_params(oauth_client, token):
    error = call(oauth_client, token, 'skills/get', {'uri': 'skill://nope/SKILL.md'})['error']
    assert error['code'] == -32602


def test_skill_names_follow_the_agent_skills_rules():
    skills, _ = mcp_skills.load()
    for skill in skills.values():
        name, description = skill['frontmatter']['name'], skill['frontmatter']['description']
        assert len(name) <= 64 and name.replace('-', '').isalnum() and name == name.lower()
        assert 'claude' not in name and 'anthropic' not in name
        assert 0 < len(description) <= 1024


def test_frontmatter_must_match_its_directory(tmp_path):
    (tmp_path / 'wrong').mkdir()
    (tmp_path / 'wrong' / 'SKILL.md').write_text('---\nname: right\ndescription: x\n---\nBody\n')
    with pytest.raises(ValueError):
        mcp_skills.load(tmp_path)


DESTRUCTIVE = [
    ('delete_conversation', {'conversation_id': 'c1'}),
    ('update_recap', {'conversation_id': 'c1', 'changes': {'title': 'Revised'}}),
]


def tool(client, token, name, args, capabilities=None, extra=None):
    params = {'name': name, 'arguments': {**args, 'operation_id': 'confirm-1'}, **(extra or {})}
    return call(client, token, 'tools/call', params, capabilities)['result']


def test_confirmation_is_not_a_tool_argument(connected, oauth_client):
    token = connected[0]
    tools = {t['name']: t for t in call(oauth_client, token, 'tools/list')['result']['tools']}
    for name, _ in DESTRUCTIVE:
        assert 'confirmation' not in tools[name]['inputSchema'].get('properties', {})


@pytest.mark.parametrize('name,args', DESTRUCTIVE)
def test_confirming_client_is_asked_and_nothing_queues_until_yes(connected, oauth_client, oauth_harness, name, args):
    token = connected[0]
    before = snapshot(oauth_harness)
    asked = tool(oauth_client, token, name, args, FORM)
    assert asked['resultType'] == 'input_required'
    (key, request), = asked['inputRequests'].items()
    assert request['method'] == 'elicitation/create'
    assert 'undo' in request['params']['message'].lower()
    assert '\u201cPlanning Saturday\u201d' in request['params']['message']
    assert snapshot(oauth_harness) == before
    answered = tool(oauth_client, token, name, args, FORM, {
        'inputResponses': {key: {'action': 'accept', 'content': {'confirm': True}}},
        'requestState': asked['requestState']})
    assert not answered.get('isError'), answered
    assert answered['structuredContent']['state'] == 'pending'
    assert oauth_harness.rows('SELECT kind FROM change_feed') == [(name,)]


@pytest.mark.parametrize('action,content', [('decline', None), ('cancel', None), ('accept', {'confirm': False})])
def test_declined_confirm_queues_nothing(connected, oauth_client, oauth_harness, action, content):
    token = connected[0]
    args = {'conversation_id': 'c1'}
    asked = tool(oauth_client, token, 'delete_conversation', args, FORM)
    (key, _), = asked['inputRequests'].items()
    response = {'action': action, **({'content': content} if content is not None else {})}
    answered = tool(oauth_client, token, 'delete_conversation', args, FORM,
                    {'inputResponses': {key: response}, 'requestState': asked['requestState']})
    assert not answered.get('isError'), answered
    assert answered['structuredContent']['state'] == 'not_sent'
    assert oauth_harness.rows('SELECT kind FROM change_feed') == []


@pytest.mark.parametrize('capabilities,version', [(None, MODERN), (FORM, '2025-11-25')])
def test_clients_that_cannot_confirm_update_recap_goes_ahead_as_before(connected, oauth_client, oauth_harness,
                                                                       capabilities, version):
    token = connected[0]
    params = {'name': 'update_recap', 'arguments': {'conversation_id': 'c1', 'changes': {'title': 'New'},
                                                    'operation_id': 'confirm-1'}}
    result = call(oauth_client, token, 'tools/call', params, capabilities, version)['result']
    assert not result.get('isError'), result
    assert result['structuredContent']['state'] == 'pending'
    assert oauth_harness.rows('SELECT kind FROM change_feed') == [('update_recap',)]


@pytest.mark.parametrize('capabilities,version', [(None, MODERN), (FORM, '2025-11-25')])
def test_clients_that_cannot_confirm_are_refused_a_delete_until_the_owner_said_yes_in_chat(
        connected, oauth_client, oauth_harness, capabilities, version):
    token = connected[0]
    arguments = {'conversation_id': 'c1', 'operation_id': 'confirm-1'}
    refused = call(oauth_client, token, 'tools/call', {'name': 'delete_conversation', 'arguments': arguments},
                   capabilities, version)['result']
    assert not refused.get('isError'), refused
    assert refused['structuredContent']['state'] == 'not_sent'
    assert 'owner_confirmed_in_chat' in refused['structuredContent']['message']
    assert oauth_harness.rows('SELECT kind FROM change_feed') == []
    said = call(oauth_client, token, 'tools/call',
                {'name': 'delete_conversation', 'arguments': {**arguments, 'owner_confirmed_in_chat': True}},
                capabilities, version)['result']
    assert not said.get('isError'), said
    assert said['structuredContent']['state'] == 'pending'
    assert oauth_harness.rows('SELECT kind FROM change_feed') == [('delete_conversation',)]


def test_retry_of_a_confirmed_change_is_not_asked_again(connected, oauth_client, oauth_harness):
    token = connected[0]
    args = {'conversation_id': 'c1'}
    asked = tool(oauth_client, token, 'delete_conversation', args, FORM)
    (key, _), = asked['inputRequests'].items()
    first = tool(oauth_client, token, 'delete_conversation', args, FORM, {
        'inputResponses': {key: {'action': 'accept', 'content': {'confirm': True}}},
        'requestState': asked['requestState']})
    retry = tool(oauth_client, token, 'delete_conversation', args, FORM)
    assert retry.get('resultType') != 'input_required'
    assert retry['structuredContent']['id'] == first['structuredContent']['id']
    assert oauth_harness.rows('SELECT kind FROM change_feed') == [('delete_conversation',)]
