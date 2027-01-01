"""Hosted relay through OpenRouter: pinned US host list, reported cost and route checks."""

import asyncio
import json
import uuid

import httpx
import pytest

from recap_server import db, hosted_invites, hosted_jobs, hosted_provider
from test_processing_store import master_harness

ENDPOINT = 'https://openrouter.ai/api/v1/chat/completions'
HOSTS = ('doubleword/fp8/us', 'relace/fp8/us', 'fireworks/us')
MODEL = 'deepseek/deepseek-v4.1-flash-1214'
KEY = 'synthetic-openrouter-key'
REQUEST = {'messages': [{'role': 'user', 'content': 'fixture question'}], 'max_tokens': 100}
ASK = '/v1/hosted/ask'
ROOT = '/v1/hosted/jobs'


def _job_id():
    return str(uuid.uuid4())


def _exchange():
    return str(uuid.uuid4())


def _usage(client, person):
    return client.get('/v1/hosted/usage', headers=person.headers).json()


def _put(client, person, job, content):
    return client.put(f'{ROOT}/{job}', headers=person.headers, content=content)


def _get(client, person, job, suffix=''):
    return client.get(f'{ROOT}/{job}{suffix}', headers=person.headers)


def _job_body(kind='recap', *, request=None):
    return json.dumps({'kind': kind, 'requests': [request or REQUEST]}).encode()


def _enroll(h):
    person = h.account()
    with db.transaction(h.config.database_path) as conn:
        hosted_invites.enroll(conn, person.account_id, now_ms=h.clock.now_ms())
    return person


def _tick(h, send):
    return hosted_jobs.tick(h.app.state.context, send=send)


def _sse(payload):
    return b'data: ' + json.dumps(payload).encode() + b'\n\n'


def _chunk(delta=None, finish=None):
    return _sse({'choices': [{'index': 0, 'delta': delta or {}, 'finish_reason': finish}]})


def _usage_chunk(prompt, completion, *, cost=None, finish=None):
    usage = {'prompt_tokens': prompt, 'completion_tokens': completion}
    if cost is not None:
        usage['cost'] = cost
    if finish is None:
        return _sse({'choices': [], 'usage': usage})
    return _sse({'choices': [{'index': 0, 'delta': {'content': '', 'role': 'assistant'},
                              'finish_reason': finish}], 'usage': usage})


DONE = b'data: [DONE]\n\n'


def _sse_response(chunks):
    return httpx.Response(200, headers={'Content-Type': 'text/event-stream'}, content=b''.join(chunks))


def _stream_transport(chunks):
    response = _sse_response(chunks)
    return httpx.MockTransport(lambda _request: response)


def _transport(responses):
    queue = iter(responses)

    def handler(request):
        answer = next(queue)
        return answer(request) if callable(answer) else answer

    return httpx.MockTransport(handler)


def _frames(response):
    result, done = [], False
    for block in response.text.split('\n\n'):
        block = block.strip()
        if not block.startswith('data: '):
            continue
        payload = block[len('data: '):]
        if payload == '[DONE]':
            done = True
        else:
            result.append(json.loads(payload))
    return result, done


@pytest.fixture
def openrouter(tmp_path, monkeypatch):
    async def idle(_ctx):
        await asyncio.Event().wait()

    monkeypatch.setattr(hosted_jobs, 'worker', idle)
    secret = tmp_path / 'openrouter-key'
    secret.write_text(KEY + '\n')

    def open_server(*, provider_list=HOSTS, endpoint=ENDPOINT, **overrides):
        options = dict(
            hosted_enabled=True, hosted_budget_microusd=10_000_000,
            hosted_recap_limit=3, hosted_summary_limit=1, hosted_ask_limit=2,
            hosted_endpoint=endpoint, hosted_model=MODEL, hosted_providers=provider_list,
            hosted_key_file=secret,
            # The dearest allowed host sets the spend hold; OpenRouter settles reported cost.
            hosted_input_per_million=187_500, hosted_output_per_million=750_000,
        )
        options.update(overrides)
        return master_harness(tmp_path, **options)

    return open_server


def test_provider_list_setting_is_ordered_validated_and_required_for_openrouter(monkeypatch):
    from recap_server.config import Config

    env = {'RECAP_DATA_DIR': '/synthetic/data'}
    assert Config.from_env(env).hosted_providers == ()
    listed = Config.from_env({**env, 'RECAP_HOSTED_PROVIDERS': ' doubleword/fp8/us , relace/fp8/us,fireworks/us '})
    assert listed.hosted_providers == HOSTS
    for bad in ('relace/fp8/us,relace/fp8/us', 'bad host', 'UPPER/case', 'relace/fp8/us,',
                ','.join(f'host-{i}/us' for i in range(17))):
        with pytest.raises(SystemExit):
            Config.from_env({**env, 'RECAP_HOSTED_PROVIDERS': bad})


def test_openrouter_without_allowed_hosts_stays_off_and_direct_route_still_works(openrouter):
    from recap_server import hosted_provider

    off = openrouter(provider_list=())
    assert hosted_provider.configured(off.config) is None
    owner = _enroll(off)
    with off.client() as client:
        response = _put(client, owner, _job_id(), _job_body())
        assert (response.status_code, response.json()) == (503, {'error': 'hosted-disabled'})
    direct = openrouter(provider_list=(), endpoint='https://provider.example/v1/chat/completions')
    upstream = hosted_provider.configured(direct.config)
    assert upstream is not None and upstream.openrouter is False
    assert upstream.provider_routing() == {}


@pytest.mark.parametrize('providers', [
    ('fireworks',), ('relace/fp8',), ('relace/fp8/eu',), ('fireworks/eu',), ('fireworks/us/priority',),
])
def test_openrouter_rejects_provider_slugs_without_us_suffix_but_direct_route_keeps_them(openrouter, providers):
    from recap_server import hosted_provider

    openrouter_route = openrouter(provider_list=providers)
    assert hosted_provider.configured(openrouter_route.config) is None
    direct = openrouter(provider_list=providers, endpoint='https://provider.example/v1/chat/completions')
    upstream = hosted_provider.configured(direct.config)
    assert upstream is not None and upstream.openrouter is False
    assert upstream.provider_routing() == {}


@pytest.mark.parametrize('endpoint', [
    'https://openrouter.ai./api/v1/chat/completions',
    'https://us.openrouter.ai./api/v1/chat/completions',
])
def test_openrouter_detection_ignores_dns_root_dot_without_restricting_direct_https(openrouter, endpoint):
    from recap_server import hosted_provider

    no_hosts = openrouter(provider_list=(), endpoint=endpoint)
    assert hosted_provider.configured(no_hosts.config) is None
    non_us = openrouter(provider_list=('fireworks/eu',), endpoint=endpoint)
    assert hosted_provider.configured(non_us.config) is None
    routed = openrouter(provider_list=HOSTS, endpoint=endpoint)
    upstream = hosted_provider.configured(routed.config)
    assert upstream is not None and upstream.openrouter is True
    assert upstream.provider_routing()['provider']['order'] == list(HOSTS)
    direct = openrouter(provider_list=(), endpoint='https://provider.example./v1/chat/completions')
    direct_upstream = hosted_provider.configured(direct.config)
    assert direct_upstream is not None and direct_upstream.openrouter is False
    assert direct_upstream.provider_routing() == {}


def test_openrouter_max_price_reflects_configured_prices_and_requires_parameters(openrouter):
    from recap_server import hosted_provider

    h = openrouter(hosted_input_per_million=1_250_000, hosted_output_per_million=3_500_000)
    upstream = hosted_provider.configured(h.config)
    provider = upstream.provider_routing()['provider']
    assert provider['max_price'] == {'prompt': 1.25, 'completion': 3.5}
    assert provider['require_parameters'] is True


def test_direct_https_wire_request_is_unchanged(openrouter):
    from recap_server import hosted_provider

    h = openrouter(provider_list=('relace/fp8',), endpoint='https://provider.example/v1/chat/completions')
    upstream = hosted_provider.configured(h.config)
    assert upstream is not None and upstream.openrouter is False
    body, _, _ = hosted_provider.prepare(REQUEST, hosted_provider.limits_for(h.config)['recap'])
    captured = []

    def fake(request):
        captured.append(json.loads(request.content))
        return _sse_response([
            _chunk({'role': 'assistant', 'content': '{"ok":true}'}),
            _chunk({}, 'stop'),
            _usage_chunk(10, 5, finish='stop'),
            DONE,
        ])

    reply = hosted_provider.send(upstream, body, kind='recap', transport=httpx.MockTransport(fake))
    assert reply.content == '{"ok":true}'
    assert captured[0] == {
        'model': MODEL, 'reasoning_effort': 'high', 'stream': True,
        'stream_options': {'include_usage': True},
        'messages': REQUEST['messages'], 'max_tokens': 131072,
    }


@pytest.mark.parametrize('response_format', [
    {'type': 'json_object'},
    {'type': 'json_schema', 'json_schema': {'name': 'recap', 'schema': {'type': 'object'}, 'strict': True}},
])
def test_openrouter_wire_pins_hosts_zdr_and_denied_collection_and_settles_reported_cost(openrouter, response_format):
    h = openrouter()
    owner = _enroll(h)
    job = _job_id()
    request = {**REQUEST, 'response_format': response_format}
    upstream = hosted_provider.configured(h.config)
    _, cap, reserve = hosted_provider.prepare(request, hosted_provider.limits_for(h.config)['recap'])
    hold = upstream.cost(reserve, cap)
    captured = []

    def fake(request):
        captured.append(json.loads(request.content))
        assert str(request.url) == ENDPOINT
        assert request.headers['Authorization'] == f'Bearer {KEY}'
        return _sse_response([
            _chunk({'role': 'assistant', 'content': '{"ok":true}'}),
            _chunk({}, 'stop'),
            _usage_chunk(10, 5, cost=0.0001234, finish='stop'),
            DONE,
        ])

    with h.client() as client:
        bad = _put(client, owner, _job_id(), _job_body(request={**REQUEST, 'provider': {'order': ['evil']}}))
        assert (bad.status_code, bad.json()) == (422, {'error': 'invalid', 'fields': ['requests']})
        assert h.rows('SELECT spent_microusd,reserved_microusd FROM hosted_spend_total') == [(0, 0)]
        assert _put(client, owner, job, _job_body(request=request)).status_code == 202
        assert h.rows('SELECT spent_microusd,reserved_microusd FROM hosted_spend_total') == [(0, hold)]
        assert _tick(h, lambda upstream, raw: hosted_provider.send(
            upstream, raw, transport=httpx.MockTransport(fake)))
        assert _get(client, owner, job, '/result/1').json()['choices'][0]['message']['content'] == '{"ok":true}'
        assert client.post(f'{ROOT}/{job}/ack', headers=owner.headers, json={'outcome': 'applied'}).status_code == 204
    assert captured[0]['model'] == MODEL
    assert captured[0]['reasoning'] == {'effort': 'high'}
    assert not {'reasoning_effort', 'stream_options'} & captured[0].keys()
    assert captured[0]['stream'] is True
    assert captured[0]['max_tokens'] == 131072
    assert captured[0]['response_format'] == response_format
    assert captured[0]['provider'] == {
        'order': list(HOSTS), 'only': list(HOSTS), 'allow_fallbacks': False,
        'zdr': True, 'data_collection': 'deny', 'require_parameters': True,
        'max_price': {'prompt': 0.1875, 'completion': 0.75},
    }
    # Reported usage.cost (0.0001234 credits) rounds up to 124 microusd, not the token estimate.
    assert h.rows('SELECT spent_microusd,reserved_microusd FROM hosted_spend_total') == [(124, 0)]


@pytest.mark.parametrize('cost', [None, -0.1, 'free'])
def test_openrouter_missing_or_invalid_reported_cost_keeps_unknown_hold(openrouter, cost):
    h = openrouter()
    owner = _enroll(h)
    job = _job_id()
    usage = {'prompt_tokens': 10, 'completion_tokens': 5}
    if cost is not None:
        usage['cost'] = cost
    chunks = [_chunk({'role': 'assistant', 'content': '{"ok":true}'}), _chunk({}, 'stop'),
              _sse({'choices': [], 'usage': usage}), DONE]
    with h.client() as client:
        assert _put(client, owner, job, _job_body()).status_code == 202
        hold = h.rows('SELECT reserved_microusd FROM hosted_spend_total')[0][0]
        assert _tick(h, lambda upstream, raw: hosted_provider.send(
            upstream, raw, transport=_stream_transport(chunks)))
        assert h.rows('SELECT cost_microusd FROM hosted_spend_reservation') == [(None,)]
        assert client.post(f'{ROOT}/{job}/ack', headers=owner.headers, json={'outcome': 'applied'}).status_code == 204
    assert h.rows('SELECT spent_microusd,reserved_microusd FROM hosted_spend_total') == [(0, hold)]


def test_openrouter_stream_whitespace_stop_keeps_complete_json_and_halts_runaway(openrouter):
    h = openrouter(hosted_recap_limit=3)
    owner = _enroll(h)
    run = hosted_provider.WHITESPACE_RUN_LIMIT
    kept, failed = _job_id(), _job_id()
    keep_chunks = [_chunk({'content': '{"answer":"complete"}'}), _chunk({'content': ' ' * (run + 100)}),
                   _chunk({'content': ' ' * 10000}), DONE]
    runaway_chunks = [_chunk({'content': '{"answer": "unfinished'}), _chunk({'content': ' ' * (run + 5)}),
                      _chunk({'content': ' ' * 10000})]
    with h.client() as client:
        assert _put(client, owner, kept, _job_body()).status_code == 202
        assert _tick(h, lambda upstream, raw: hosted_provider.send(
            upstream, raw, transport=_stream_transport(keep_chunks)))
        assert _get(client, owner, kept, '/result/1').json()['choices'][0]['message']['content'] == '{"answer":"complete"}'
        assert client.post(f'{ROOT}/{kept}/ack', headers=owner.headers, json={'outcome': 'applied'}).status_code == 204
        assert _put(client, owner, failed, _job_body()).status_code == 202
        assert _tick(h, lambda upstream, raw: hosted_provider.send(
            upstream, raw, transport=_stream_transport(runaway_chunks)))
        receipt = _get(client, owner, failed).json()['job']
        assert (receipt['state'], receipt['error']) == ('failed', 'output-runaway')
        assert _usage(client, owner)['recap']['used'] == 1
        assert _usage(client, owner)['recap']['reserved'] == 0
    assert h.rows('SELECT spent_microusd FROM hosted_spend_total') == [(0,)]
    assert h.rows('SELECT reserved_microusd FROM hosted_spend_total')[0][0] > 0


def test_openrouter_midstream_error_event_is_a_refusal(openrouter):
    h = openrouter()
    owner = _enroll(h)
    job = _job_id()
    chunks = [
        _sse({'error': {'code': 502, 'message': 'Provider disconnected unexpectedly'},
              'choices': [{'index': 0, 'delta': {'content': ''}, 'finish_reason': 'error'}]}),
        DONE,
    ]
    with h.client() as client:
        assert _put(client, owner, job, _job_body()).status_code == 202
        assert _tick(h, lambda upstream, raw: hosted_provider.send(
            upstream, raw, transport=_stream_transport(chunks)))
        receipt = _get(client, owner, job).json()['job']
        assert (receipt['state'], receipt['error']) == ('failed', 'provider-refused')
        assert _usage(client, owner)['recap']['reserved'] == 0


def test_openrouter_ask_streaming_tools_and_reported_cost(openrouter, monkeypatch):
    h = openrouter()
    owner = _enroll(h)
    exchange = _exchange()
    tools = [{
        'type': 'function',
        'function': {
            'name': 'search',
            'description': 'Search the phone records',
            'parameters': {'type': 'object', 'properties': {'query': {'type': 'string'}},
                           'required': ['query'], 'additionalProperties': False},
        },
    }]
    request0 = {'messages': [{'role': 'user', 'content': 'What did we agree?'}], 'max_tokens': 16000, 'tools': tools}
    request1 = {
        'messages': [
            {'role': 'user', 'content': 'What did we agree?'},
            {'role': 'assistant', 'content': None, 'reasoning_content': 'thinking',
             'tool_calls': [{'id': 'call_1', 'type': 'function',
                             'function': {'name': 'search', 'arguments': '{"query":"x"}'}}]},
            {'role': 'tool', 'tool_call_id': 'call_1', 'content': 'You agreed Friday.'},
        ],
        'max_tokens': 16000,
        'tools': tools,
    }
    captured = []

    def first(request):
        captured.append(json.loads(request.content))
        return _sse_response([
            _chunk({'role': 'assistant', 'reasoning_content': 'thinking...',
                    'tool_calls': [{'index': 0, 'id': 'call_1', 'type': 'function',
                                    'function': {'name': 'search', 'arguments': '{"query":"x"}'}}]}),
            _chunk({}, 'tool_calls'),
            _usage_chunk(10, 5, cost=0.00005, finish='tool_calls'),
            DONE,
        ])

    def second(request):
        captured.append(json.loads(request.content))
        return _sse_response([
            _chunk({'content': 'Final answer'}),
            _chunk({}, 'stop'),
            _usage_chunk(20, 4, cost=0.00007, finish='stop'),
            DONE,
        ])

    from recap_server import hosted_ask
    monkeypatch.setattr(hosted_ask, 'TRANSPORT', _transport([first, second]))
    with h.client() as client:
        first_response = client.put(f'{ASK}/{exchange}/rounds/0', headers=owner.headers,
                                    content=json.dumps(request0).encode())
        assert first_response.status_code == 200
        frames, done = _frames(first_response)
        assert done
        assert sum(frame['choices'][0]['finish_reason'] == 'tool_calls' for frame in frames) == 1
        assert client.get(f'{ASK}/{exchange}/rounds/0', headers=owner.headers).json() == {
            'state': 'completed', 'finish_reason': 'tool_calls', 'error': None}
        second_response = client.put(f'{ASK}/{exchange}/rounds/1', headers=owner.headers,
                                     content=json.dumps(request1).encode())
        assert second_response.status_code == 200
        frames, done = _frames(second_response)
        assert done
        assert sum(frame['choices'][0]['finish_reason'] == 'stop' for frame in frames) == 1
        assert any(frame['choices'][0]['delta'].get('content') == 'Final answer' for frame in frames)
        assert client.post(f'{ASK}/{exchange}/ack', headers=owner.headers,
                           json={'outcome': 'applied'}).status_code == 204
        assert _usage(client, owner)['ask']['used'] == 1
    for body in captured:
        assert body['provider'] == {
            'order': list(HOSTS), 'only': list(HOSTS), 'allow_fallbacks': False,
            'zdr': True, 'data_collection': 'deny', 'require_parameters': True,
            'max_price': {'prompt': 0.1875, 'completion': 0.75},
        }
        assert body['reasoning'] == {'effort': 'low'}
        assert not {'reasoning_effort', 'stream_options'} & body.keys()
        assert body['stream'] is True
        assert body['tools'] == tools
        assert body['max_tokens'] == 32768
    # Reported costs only: 50 + 70 microusd, despite token counts that would price differently.
    assert h.rows('SELECT spent_microusd,reserved_microusd FROM hosted_spend_total') == [(120, 0)]
