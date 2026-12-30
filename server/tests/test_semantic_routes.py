"""Phone and MCP search use the caller's account and return bounded source evidence."""
import asyncio
import threading
from types import SimpleNamespace

import pytest

from apple_fakes import bearer
from recap_server import mirror, semantic_routes
from test_mcp_mirror import call, connected  # noqa: F401 (fixture)
from test_oauth import oauth_client, oauth_harness, rpc  # noqa: F401 (fixtures)

PATH = '/v1/mirror/search/semantic'
QUESTION = 'What garden equipment do I need to pick up?'
PASSAGE = {
    'conversation_id': 'c1',
    'conversation_started_at': mirror.timestamp('2026-01-10T10:00:00Z'),
    'line_start_idx': 1,
    'line_end_idx': 1,
    'start_ms': 1000,
    'end_ms': 2000,
    'transcript_timing': 'clock',
    'text': 'Buy a wheelbarrow',
    'speaker': 'Mark',
    'score': 0.8,
}


class Search:
    def __init__(self, account_id):
        self.account_id = account_id
        self.calls = []

    def search(self, account_id, query, **scope):
        self.calls.append((account_id, query, scope))
        return {'status': 'ready', 'passages': [PASSAGE] if account_id == self.account_id else []}


def test_phone_search_uses_session_account_and_exact_scope(harness, client, monkeypatch):
    owner, other = harness.account(), harness.account()
    reader = harness.session(owner)
    service = Search(owner.account_id)
    monkeypatch.setattr(harness.app.state.context, 'semantic_engine', service)
    body = {'query': QUESTION, 'conversation_id': 'c1', 'from': '2026-01-10', 'to': '2026-01-11',
            'person': 'J', 'topic': 'Garden', 'limit': 1}

    assert client.post(PATH, content=b'malformed').json() == {'error': 'signed-out'}
    override = client.post(PATH, headers=other.headers, json={**body, 'account_id': owner.account_id})
    assert override.status_code == 422 and override.json() == {'error': 'invalid', 'fields': ['body']}
    assert service.calls == []
    assert client.post(PATH, headers=other.headers, json=body).json() == {'status': 'ok', 'passages': []}

    response = client.post(PATH, headers=reader.headers, json=body)
    assert response.status_code == 200 and response.headers['cache-control'] == 'no-store'
    assert response.json() == {'status': 'ok', 'passages': [{
        'conversation_id': 'c1', 'started_at': PASSAGE['conversation_started_at'], 'start_idx': 1, 'end_idx': 1,
        'start_ms': 1000, 'end_ms': 2000, 'transcript_timing': 'clock', 'text': 'Buy a wheelbarrow',
        'speaker': 'Mark', 'score': 0.8,
    }]}
    assert service.calls[-1] == (owner.account_id, QUESTION, {
        'conversation_id': 'c1', 'from_': '2026-01-10', 'to': '2026-01-11',
        'person': 'J', 'topic': 'Garden', 'limit': 1, 'context': 2,
    })


@pytest.mark.parametrize('body,fields', [
    ({'query': ' '}, ['query']),
    ({'query': 'q' * 513}, ['query']),
    ({'query': QUESTION, 'from': 'yesterday'}, ['from']),
    ({'query': QUESTION, 'from': '2026-01-11', 'to': '2026-01-10'}, ['from', 'to']),
    ({'query': QUESTION, 'limit': True}, ['limit']),
    ({'query': QUESTION, 'limit': 13}, ['limit']),
])
def test_invalid_phone_input_stops_before_engine(harness, client, monkeypatch, body, fields):
    owner = harness.account()
    service = Search(owner.account_id)
    monkeypatch.setattr(harness.app.state.context, 'semantic_engine', service)
    response = client.post(PATH, headers=owner.headers, json=body)
    assert response.status_code == 422 and response.json() == {'error': 'invalid', 'fields': fields}
    assert service.calls == []


def test_mcp_search_is_read_only_and_cites_clock_evidence(connected, oauth_client, oauth_harness, monkeypatch):
    access, owner = connected
    service = Search(owner['accountId'])
    monkeypatch.setattr(oauth_harness.app.state.context, 'semantic_engine', service)
    listed = rpc(oauth_client, access, 'tools/list', {}).json()['result']['tools']
    tool = next(tool for tool in listed if tool['name'] == 'semantic_search')
    assert tool['annotations']['readOnlyHint'] is True
    fields = tool['inputSchema']['properties']
    assert 'from' in fields and 'account_id' not in fields

    args = {'query': QUESTION, 'from': '2026-01-10'}
    params = {'name': 'semantic_search', 'arguments': args}
    assert rpc(oauth_client, 'invalid-token', params=params).status_code == 401
    assert oauth_client.post(PATH, headers=bearer(access), json=args).status_code == 401
    assert service.calls == []

    data = call(oauth_client, access, 'semantic_search', **args)
    assert data['status'] == 'ok'
    passage, = data['passages']
    from recap_server import mcp_links
    assert passage['open_url'] == f'{mcp_links.SCHEME}://conversation?id=c1'
    assert passage['started_at'] == '2026-01-10T10:00:00.000Z'
    assert passage['said_at'] == '2026-01-10T10:00:01.000Z'
    assert passage['text'] == PASSAGE['text'] and passage['start_idx'] == 1
    assert service.calls[0][0] == owner['accountId']
    assert service.calls[0][2]['from_'] == '2026-01-10'
    assert call(oauth_client, access, 'search', query='wheelbarrow')['conversations'][0]['id'] == 'c1'


def test_missing_model_returns_a_fallback_status(harness, client):
    owner = harness.account()
    result = client.post(PATH, headers=owner.headers, json={'query': QUESTION})
    assert result.status_code == 200
    assert result.json() == {'status': 'unavailable', 'reason': 'model', 'passages': []}


def test_partial_coverage_keeps_evidence_in_phone_and_mcp(connected, oauth_client, oauth_harness, monkeypatch):
    access, owner = connected
    service = Search(owner['accountId'])
    monkeypatch.setattr(service, 'search', lambda *_args, **_scope: {
        'status': 'partial', 'passages': [PASSAGE]})
    monkeypatch.setattr(oauth_harness.app.state.context, 'semantic_engine', service)

    response = oauth_client.post(PATH, headers=bearer(owner['token']), json={'query': QUESTION})
    assert response.status_code == 200
    phone, connector = response.json(), call(oauth_client, access, 'semantic_search', query=QUESTION)
    for data in (phone, connector):
        assert data['status'] == 'partial'
        assert [passage['text'] for passage in data['passages']] == [PASSAGE['text']]


def test_timeout_releases_the_request_but_does_not_start_more_workers(harness, client, monkeypatch):
    owner = harness.account()
    entered, release = threading.Event(), threading.Event()
    service = Search(owner.account_id)
    original = service.search

    def blocking_search(*args, **scope):
        entered.set()
        if not release.wait(5):
            raise AssertionError('the test did not release search')
        return original(*args, **scope)

    monkeypatch.setattr(service, 'search', blocking_search)
    context = harness.app.state.context
    monkeypatch.setattr(context, 'semantic_engine', service)

    async def expire(awaitable, *, timeout):
        assert timeout == semantic_routes.SEARCH_SECONDS
        assert await asyncio.to_thread(entered.wait, 10)
        return await asyncio.wait_for(awaitable, timeout=0)

    try:
        with monkeypatch.context() as simulate:
            simulate.setattr(semantic_routes, 'asyncio', SimpleNamespace(wait_for=expire, shield=asyncio.shield))
            first = client.post(PATH, headers=owner.headers, json={'query': QUESTION})
            assert first.json() == {'status': 'unavailable', 'reason': 'timeout', 'passages': []}
            second = client.post(PATH, headers=owner.headers, json={'query': QUESTION})
            assert second.json() == {'status': 'unavailable', 'reason': 'busy', 'passages': []}
    finally:
        release.set()
    assert client.portal.call(context.supervisor.drain, 10) == 0
    assert client.post(PATH, headers=owner.headers, json={'query': QUESTION}).json()['status'] == 'ok'


def test_oversize_passage_batch_preserves_complete_quotes(harness, client, monkeypatch):
    owner = harness.account()
    service = Search(owner.account_id)
    text = '🌳' * 4096
    monkeypatch.setattr(service, 'search', lambda *_args, **_scope: {
        'status': 'ready', 'passages': [{**PASSAGE, 'text': text} for _ in range(12)]})
    monkeypatch.setattr(harness.app.state.context, 'semantic_engine', service)
    result = client.post(PATH, headers=owner.headers, json={'query': QUESTION, 'limit': 12}).json()
    assert [row['text'] for row in result['passages']] == [text, text]


def test_search_says_when_the_size_cap_cut_matches(harness, client, monkeypatch):
    owner = harness.account()
    reader = harness.session(owner)

    class Many(Search):
        def search(self, account_id, query, **scope):
            return {'status': 'ready', 'passages': [PASSAGE, PASSAGE, PASSAGE]}

    monkeypatch.setattr(harness.app.state.context, 'semantic_engine', Many(owner.account_id))
    monkeypatch.setattr(semantic_routes, 'TEXT_BYTES', len(PASSAGE['text']) * 2 + 1)
    data = client.post(PATH, headers=reader.headers, json={'query': QUESTION}).json()
    assert len(data['passages']) == 2 and data['truncated'] is True
    monkeypatch.setattr(semantic_routes, 'TEXT_BYTES', 10_000)
    data = client.post(PATH, headers=reader.headers, json={'query': QUESTION}).json()
    assert len(data['passages']) == 3 and 'truncated' not in data
