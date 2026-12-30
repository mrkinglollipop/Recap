"""MCP5: links back to the phone on every read result, and the interactive cards (MCP Apps ui:// resources)."""
import re
import shutil
import subprocess
from urllib.parse import parse_qs, urlsplit

import pytest

from apple_fakes import bearer
from recap_server import mcp_cards, mcp_links
from test_mcp_mirror import call, connected  # noqa: F401 (fixture)
from test_mirror import PATH, conversation
from test_oauth import ISSUER, oauth_client, oauth_harness, rpc  # noqa: F401 (fixtures)

BASE = f'{mcp_links.SCHEME}://'
CONVERSATION = BASE + 'conversation?id=c1'
DAY = BASE + 'day?date=2026-01-10'
PERSON, TOPIC = BASE + 'person?id=p1', BASE + 'topic?id=t1'
FOLLOW_UP = BASE + 'follow-up?item=f1'


def test_link_forms_match_the_apps_registered_scheme(monkeypatch):
    # Core/Handoff/RemindersHandoff.swift link(itemUID:) builds scheme://follow-up?item=<uid> with URLComponents.
    assert mcp_links.follow_up('abc') == BASE + 'follow-up?item=abc'
    assert mcp_links.SCHEME == 'com.example.recap'
    assert '://follow-up' not in mcp_links.LINK_NOTE and "app's URL scheme" in mcp_links.LINK_NOTE
    parts = urlsplit(mcp_links.conversation('a b&c+é/1'))
    assert (parts.scheme, parts.netloc) == ('com.example.recap', 'conversation')
    assert parse_qs(parts.query) == {'id': ['a b&c+é/1']}  # one parameter, round-trips exactly
    monkeypatch.setenv('RECAP_APPLE_AUDIENCE', 'com.example.audience')
    assert mcp_links.conversation('c1') == 'com.example.audience://conversation?id=c1'
    monkeypatch.setenv('RECAP_APP_URL_SCHEME', 'com.example.custom')
    assert mcp_links.conversation('c1') == 'com.example.custom://conversation?id=c1'


# ---- (1) links back: one test per result type -------------------------------------------------------------

def test_conversation_result_and_its_parts_link_back(connected, oauth_client):
    access, _ = connected
    data = call(oauth_client, access, 'get_conversation', id='c1', include_transcript=True)
    assert data['open_url'] == CONVERSATION and data['conversation']['open_url'] == CONVERSATION
    record = data['conversation']
    assert [f['open_url'] for f in record['follow_ups']] == [FOLLOW_UP]
    assert [p['open_url'] for p in record['people']] == [PERSON]
    assert [t['open_url'] for t in record['topics']] == [TOPIC]
    assert all('open_url' not in line for line in record['lines'])
    assert call(oauth_client, access, 'get_conversation', id='missing')['open_url'] is None


def test_day_result_links_the_day_and_everything_in_it(connected, oauth_client):
    access, _ = connected
    day = call(oauth_client, access, 'get_day', date='2026-01-10')
    assert day['open_url'] == DAY
    assert [c['open_url'] for c in day['conversations']] == [CONVERSATION]
    due = call(oauth_client, access, 'get_day', date='2026-01-11')
    assert due['open_url'] == BASE + 'day?date=2026-01-11' and [f['open_url'] for f in due['follow_ups']] == [FOLLOW_UP]
    assert call(oauth_client, access, 'get_day', date='2026-01-20')['open_url'] == BASE + 'day?date=2026-01-20'


def test_week_result_links_the_week_each_day_and_their_items(connected, oauth_client):
    access, _ = connected
    week = call(oauth_client, access, 'get_week', date='2026-01-10')
    assert week['open_url'] == BASE + 'week?date=2026-01-05'
    assert [d['open_url'] for d in week['days']] == [BASE + f'day?date=2026-01-{n:02d}' for n in range(5, 12)]
    assert week['days'][5]['conversations'][0]['open_url'] == CONVERSATION
    assert week['days'][6]['follow_ups'][0]['open_url'] == FOLLOW_UP


def test_person_results_link_back(connected, oauth_client):
    access, _ = connected
    one = call(oauth_client, access, 'get_person', id='p1')
    assert one['open_url'] == PERSON and one['person']['open_url'] == PERSON
    assert one['person']['conversations'][0]['open_url'] == CONVERSATION
    people = call(oauth_client, access, 'list_people')
    assert people['open_url'] is None and [p['open_url'] for p in people['people']] == [PERSON]
    assert call(oauth_client, access, 'get_person', id='missing')['open_url'] is None


def test_topic_results_link_back(connected, oauth_client):
    access, _ = connected
    one = call(oauth_client, access, 'get_topic', id='t1')
    assert one['open_url'] == TOPIC and one['topic']['conversations'][0]['open_url'] == CONVERSATION
    topics = call(oauth_client, access, 'list_topics')
    assert [t['open_url'] for t in topics['topics']] == [TOPIC]


def test_follow_up_results_link_back(connected, oauth_client):
    access, _ = connected
    items = call(oauth_client, access, 'list_follow_ups')['follow_ups']
    assert [f['open_url'] for f in items] == [FOLLOW_UP] and items[0]['conversation_id'] == 'c1'


def test_search_hits_and_conversation_lists_link_back(connected, oauth_client):
    access, _ = connected
    hits = call(oauth_client, access, 'search', query='wheelbarrow')
    assert [h['open_url'] for h in hits['conversations']] == [CONVERSATION]
    listed = call(oauth_client, access, 'list_conversations')
    assert [c['open_url'] for c in listed['conversations']] == [CONVERSATION]


def test_sql_rows_have_no_destination(connected, oauth_client):
    access, _ = connected
    assert call(oauth_client, access, 'query', sql='SELECT id FROM conversations')['open_url'] is None


def test_ids_are_url_encoded_and_phone_json_is_never_rewritten(connected, oauth_client):
    access, account = connected
    odd = 'a b&c+é'
    body = conversation(summary_sections=[{'heading': 'x', 'topics': [{'id': 'z'}], 'people': [{'id': 'q'}]}],
                        follow_ups=[], people=[], topics=[])
    response = oauth_client.put(PATH + odd, headers=bearer(account['token']), json=body)
    assert response.status_code == 204, response.text
    record = call(oauth_client, access, 'get_conversation', id=odd)['conversation']
    assert parse_qs(urlsplit(record['open_url']).query) == {'id': [odd]}
    assert ' ' not in record['open_url'] and '&c' not in record['open_url']
    assert record['summary_sections'] == body['summary_sections']  # no open_url injected into phone JSON


def test_resources_show_the_link(connected, oauth_client):
    access, _ = connected
    for uri, link in (('recap://conversation/c1', CONVERSATION), ('recap://day/2026-01-10', DAY),
                      ('recap://person/p1', PERSON)):
        text = rpc(oauth_client, access, 'resources/read', {'uri': uri}).json()['result']['contents'][0]['text']
        assert link in text


# ---- (2) interactive cards --------------------------------------------------------------------------------

def test_tools_declare_their_cards(connected, oauth_client):
    access, _ = connected
    tools = {t['name']: t for t in rpc(oauth_client, access, 'tools/list', {}).json()['result']['tools']}
    assert tools['get_day']['_meta']['ui']['resourceUri'] == 'ui://recap/day'
    assert tools['get_conversation']['_meta']['ui']['resourceUri'] == 'ui://recap/conversation'
    assert tools['get_day']['_meta']['ui/resourceUri'] == 'ui://recap/day'  # legacy spelling for older hosts
    assert tools['play_moment']['_meta']['ui']['resourceUri'] == 'ui://recap/moment'
    assert {n for n, t in tools.items() if 'ui' in (t.get('_meta') or {})} == {'get_day', 'get_conversation', 'play_moment'}


def test_card_resources_are_listed_and_served_as_mcp_apps(connected, oauth_client):
    access, _ = connected
    listed = {r['uri']: r for r in rpc(oauth_client, access, 'resources/list', {}).json()['result']['resources']}
    for uri in ('ui://recap/day', 'ui://recap/conversation'):
        assert listed[uri]['mimeType'] == 'text/html;profile=mcp-app'
        response = rpc(oauth_client, access, 'resources/read', {'uri': uri})
        assert response.status_code == 200, response.text
        content = response.json()['result']['contents'][0]
        assert content['uri'] == uri and content['mimeType'] == 'text/html;profile=mcp-app'
        assert content['text'].startswith('<!DOCTYPE html>')
        assert content['_meta']['ui'] == {'prefersBorder': True}  # no csp domains: the host's default-deny applies
    assert 'recap://conversation/{id}' in {
        r['uriTemplate'] for r in rpc(oauth_client, access, 'resources/templates/list', {}).json()['result']['resourceTemplates']}


def test_cards_need_the_bearer_token(connected, oauth_client):
    assert rpc(oauth_client, 'wrong' + 'x' * 40, 'resources/read', {'uri': 'ui://recap/day'}).status_code == 401


@pytest.mark.parametrize('html', [mcp_cards.day_html(), mcp_cards.conversation_html()], ids=['day', 'conversation'])
def test_cards_are_self_contained_and_render_from_structured_output(html):
    assert '<!DOCTYPE html>' in html and "default-src 'none'" in html
    # Nothing is fetched: no URLs, no linked or remote scripts/styles/images, no network APIs.
    assert not re.search(r'https?://|//[a-z]', html, re.I)
    for forbidden in ('<link', '<img', '<iframe', 'src=', '@import', 'url(', 'fetch(', 'XMLHttpRequest', 'WebSocket',
                      'EventSource', 'sendBeacon', 'importScripts', 'innerHTML', 'outerHTML', 'insertAdjacentHTML',
                      'document.write', 'eval('):
        assert forbidden not in html, forbidden
    # The MCP Apps handshake and the data path.
    for needed in ('ui/initialize', 'ui/notifications/initialized', 'ui/notifications/tool-result',
                   'structuredContent', 'ui/open-link', 'ui/notifications/size-changed', 'protocolVersion'):
        assert needed in html, needed


@pytest.mark.skipif(shutil.which('node') is None, reason='node not installed')
def test_card_scripts_parse(tmp_path):
    for name, html in (('day', mcp_cards.day_html()), ('conversation', mcp_cards.conversation_html()),
                       ('moment', mcp_cards.moment_html('https://recap.example'))):
        for index, script in enumerate(re.findall(r'<script>\n(.*?)\n</script>', html, re.S)):
            path = tmp_path / f'{name}{index}.js'
            path.write_text(script)
            checked = subprocess.run(['node', '--check', str(path)], capture_output=True, text=True)
            assert checked.returncode == 0, checked.stderr


def test_the_moment_card_plays_from_this_server_only(connected, oauth_client):
    # PLAY1: the one card that loads anything: the clip, from this server's own origin, as media and nothing else.
    access, _ = connected
    content = rpc(oauth_client, access, 'resources/read', {'uri': 'ui://recap/moment'}).json()['result']['contents'][0]
    assert content['mimeType'] == 'text/html;profile=mcp-app'
    assert content['_meta']['ui'] == {'prefersBorder': True, 'csp': {'resourceDomains': [ISSUER]}}
    html = content['text']
    assert f"connect-src 'none'; media-src {ISSUER}\"" in html and "default-src 'none'" in html
    assert set(re.findall(r'https?://[^\s"\';]+', html)) == {ISSUER}  # no other address anywhere in the page
    for forbidden in ('<link', '<img', '<iframe', 'src=', '@import', 'url(', 'fetch(', 'XMLHttpRequest', 'WebSocket',
                      'EventSource', 'sendBeacon', 'importScripts', 'innerHTML', 'outerHTML', 'insertAdjacentHTML',
                      'document.write', 'eval('):
        assert forbidden not in html, forbidden
    for needed in ('ui/initialize', 'ui/notifications/tool-result', 'play_url', "h('audio'"):
        assert needed in html, needed


def test_main_read_tools_publish_output_schemas_without_changing_results(connected, oauth_client):
    access, _ = connected
    tools = {t['name']: t for t in rpc(oauth_client, access, 'tools/list', {}).json()['result']['tools']}
    for name, key in (('get_conversation', 'conversation'), ('list_conversations', 'conversations'),
                      ('get_day', 'conversations'), ('get_week', 'days'), ('list_follow_ups', 'follow_ups'),
                      ('list_changes', 'conversations'), ('search', 'conversations')):
        schema = tools[name]['outputSchema']
        assert key in schema['properties'] and 'open_url' in schema['properties'] and not schema.get('required')
    # Absent keys stay absent and unknown ones survive: the week result still carries its `from` and `to`.
    week = call(oauth_client, access, 'get_week', date='2026-01-10')
    assert week['from'] and week['to'] and 'conversation' not in week
