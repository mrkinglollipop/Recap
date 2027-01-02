"""Writer-independent hosted Ask streaming through a fake event-stream provider."""
import asyncio
import json
import uuid

import httpx
import pytest

from recap_server import db, deletion, hosted_delete, hosted_invites, hosted_jobs, tokens
from recap_server.config import DAY_MS
from test_processing_store import master_harness

ASK = '/v1/hosted/ask'
TOOLS = [{
    'type': 'function',
    'function': {
        'name': 'search',
        'description': 'Search the phone records',
        'parameters': {
            'type': 'object',
            'properties': {'query': {'type': 'string'}},
            'required': ['query'],
            'additionalProperties': False,
        },
    },
}]


def _exchange():
    return str(uuid.uuid4())


def _request(round_number=0):
    value = {
        'messages': [
            {'role': 'system', 'content': 'Answer using phone tools.'},
            {'role': 'user', 'content': 'What did we agree?'},
        ],
        'max_tokens': 16000,
    }
    if round_number == 0:
        value['tools'] = TOOLS
    else:
        value['tools'] = TOOLS
        value['messages'] += [
            {'role': 'assistant', 'content': None, 'reasoning_content': 'thinking',
             'tool_calls': [{'id': 'call_1', 'type': 'function',
                             'function': {'name': 'search', 'arguments': '{"query":"x"}'}}]},
            {'role': 'tool', 'tool_call_id': 'call_1', 'content': 'You agreed Friday.'},
        ]
    return json.dumps(value, separators=(',', ':')).encode()


def _put(client, person, exchange, round_number, body=None):
    body = _request(round_number) if body is None else body
    return client.put(f'{ASK}/{exchange}/rounds/{round_number}', headers=person.headers, content=body)


def _receipt(client, person, exchange, round_number):
    return client.get(f'{ASK}/{exchange}/rounds/{round_number}', headers=person.headers)


def _usage(client, person):
    return client.get('/v1/hosted/usage', headers=person.headers).json()


def _chunk(delta=None, finish=None):
    return b'data: ' + json.dumps({'choices': [{'index': 0, 'delta': delta or {}, 'finish_reason': finish}]}).encode() + b'\n\n'


def _usage_chunk(prompt, completion):
    return b'data: ' + json.dumps({'choices': [], 'usage': {'prompt_tokens': prompt, 'completion_tokens': completion}}).encode() + b'\n\n'


DONE = b'data: [DONE]\n\n'


class StreamBody(httpx.SyncByteStream):
    def __init__(self, chunks, after=None):
        self.chunks = chunks
        self.after = after

    def __iter__(self):
        for index, chunk in enumerate(self.chunks):
            if index == 1 and self.after is not None:
                self.after()
            yield chunk


def _transport(responses):
    queue = iter(responses)

    def handler(request):
        answer = next(queue)
        if callable(answer):
            return answer(request)
        return answer

    return httpx.MockTransport(handler)


def _stream_response(chunks, *, after=None):
    return httpx.Response(200, headers={'Content-Type': 'text/event-stream'},
                          stream=StreamBody(chunks, after=after))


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
def hosted(tmp_path, monkeypatch):
    from recap_server import hosted_ask

    async def idle(_ctx):
        await asyncio.Event().wait()

    monkeypatch.setattr(hosted_jobs, 'worker', idle)
    secret = tmp_path / 'upstream-key'
    secret.write_text('synthetic-secret-not-a-provider-key\n')

    def open_server(enabled=True, *, budget=1_000_000, ask_limit=2, **overrides):
        return master_harness(
            tmp_path, hosted_enabled=enabled, hosted_budget_microusd=budget,
            hosted_ask_limit=ask_limit,
            hosted_endpoint='https://provider.example/v1/chat/completions', hosted_model='fixture-model',
            hosted_key_file=secret, hosted_input_per_million=1_000_000, hosted_output_per_million=2_000_000,
            **overrides,
        )
    return open_server


def _enroll(h):
    person = h.account()
    with db.transaction(h.config.database_path) as conn:
        hosted_invites.enroll(conn, person.account_id, now_ms=h.clock.now_ms())
    return person


def test_ask_streams_tool_rounds_and_final_answer_settles_one_unit_and_cost(hosted, monkeypatch):
    from recap_server import hosted_ask

    h = hosted()
    owner = _enroll(h)
    exchange = _exchange()
    captured = []

    def first(request):
        captured.append(json.loads(request.content))
        return _stream_response([
            _chunk({'role': 'assistant', 'reasoning_content': 'thinking...',
                    'tool_calls': [{'index': 0, 'id': 'call_1', 'type': 'function',
                                    'function': {'name': 'search', 'arguments': '{"query":'}}]}),
            _chunk({'tool_calls': [{'index': 0, 'function': {'arguments': '"x"}'}}]}),
            _chunk({}, 'tool_calls'),
            _usage_chunk(10, 5),
            DONE,
        ])

    def second(request):
        captured.append(json.loads(request.content))
        return _stream_response([
            _chunk({'role': 'assistant', 'content': ''}),
            _chunk({'content': 'Final '}),
            _chunk({'content': 'answer'}),
            _chunk({}, 'stop'),
            _usage_chunk(20, 4),
            DONE,
        ])

    monkeypatch.setattr(hosted_ask, 'TRANSPORT', _transport([first, second]))
    with h.client() as client:
        limits = _usage(client, owner)['request_limits']['ask']
        assert limits == {'max_body_bytes': 1_000_000, 'max_part_bytes': 524288,
                          'max_input_tokens': 131072, 'max_output_tokens': 32768, 'max_parts': 1}
        assert 'ask' in _usage(client, owner)['features']
        first_response = _put(client, owner, exchange, 0)
        assert first_response.status_code == 200
        assert first_response.headers['content-type'].startswith('text/event-stream')
        assert first_response.headers['Cache-Control'] == 'no-store'
        frames, done = _frames(first_response)
        assert done
        assert any(frame['choices'][0]['delta'].get('reasoning_content') == 'thinking...' for frame in frames)
        assert any(frame['choices'][0]['delta'].get('tool_calls') for frame in frames)
        assert frames[-1]['choices'][0]['finish_reason'] == 'tool_calls'
        assert _receipt(client, owner, exchange, 0).json() == {
            'state': 'completed', 'finish_reason': 'tool_calls', 'error': None}
        assert _usage(client, owner)['ask'] == {**_usage(client, owner)['ask'], 'used': 0, 'reserved': 1}
        assert h.rows('SELECT spent_microusd,reserved_microusd FROM hosted_spend_total') == [(20, 0)]

        second_response = _put(client, owner, exchange, 1)
        assert second_response.status_code == 200
        frames, done = _frames(second_response)
        assert done and any(frame['choices'][0]['delta'].get('content') == 'answer' for frame in frames)
        assert frames[-1]['choices'][0]['finish_reason'] == 'stop'
        assert _receipt(client, owner, exchange, 1).json() == {
            'state': 'completed', 'finish_reason': 'stop', 'error': None}
        assert h.rows('SELECT spent_microusd,reserved_microusd FROM hosted_spend_total') == [(48, 0)]
        assert _usage(client, owner)['ask']['used'] == 0 and _usage(client, owner)['ask']['reserved'] == 1
        # Each round sends server-selected stream and reasoning settings, never a phone override.
        assert captured[0]['stream'] is True and captured[0]['stream_options'] == {'include_usage': True}
        assert captured[0]['reasoning_effort'] == 'low'
        assert captured[0]['tools'] == TOOLS

        ack = client.post(f'{ASK}/{exchange}/ack', headers=owner.headers, json={'outcome': 'applied'})
        assert ack.status_code == 204
        assert _usage(client, owner)['ask']['used'] == 1 and _usage(client, owner)['ask']['reserved'] == 0
        assert client.post(f'{ASK}/{exchange}/ack', headers=owner.headers, json={'outcome': 'applied'}).status_code == 204
        changed = client.post(f'{ASK}/{exchange}/ack', headers=owner.headers, json={'outcome': 'discarded'})
        assert (changed.status_code, changed.json()) == (409, {'error': 'idempotency-conflict'})
        # Duplicate and changed round submissions consume nothing and never start a second stream.
        assert _put(client, owner, exchange, 0).json() == {'error': 'round-already-accepted'}
        changed_body = json.loads(_request(0)); changed_body['max_tokens'] = 12000
        assert _put(client, owner, exchange, 0, json.dumps(changed_body).encode()).json() == {
            'error': 'idempotency-conflict'}


def test_ask_rejects_bad_order_round_limit_foreign_receipts_and_unsupported_fields(hosted, monkeypatch):
    from recap_server import hosted_ask

    h = hosted()
    owner, other = _enroll(h), _enroll(h)
    exchange = _exchange()
    monkeypatch.setattr(hosted_ask, 'TRANSPORT', _transport([_stream_response([_chunk({}, 'stop'), DONE])]))
    with h.client() as client:
        assert _put(client, owner, exchange, 1).json() == {'error': 'round-out-of-order'}
        assert _put(client, owner, _exchange(), 12).json() == {'error': 'round-limit'}
        bad = json.loads(_request(0)); bad['stream'] = True
        response = _put(client, owner, exchange, 0, json.dumps(bad).encode())
        assert response.status_code == 422 and response.json()['error'] == 'invalid'
        provider_tool = json.loads(_request(0)); provider_tool['tools'] = [{'type': 'web_search'}]
        assert _put(client, owner, exchange, 0, json.dumps(provider_tool).encode()).status_code == 422
        assert _usage(client, owner)['ask']['reserved'] == 0
        assert _put(client, owner, exchange, 0).status_code == 200
        assert _receipt(client, other, exchange, 0).status_code == 404
        assert _receipt(client, other, exchange, 0).json() == {'error': 'not-found'}
        assert client.post(f'{ASK}/{exchange}/ack', headers=other.headers, json={'outcome': 'applied'}).status_code == 404
        assert _put(client, owner, exchange, 1).json() == {'error': 'round-out-of-order'}
        # Abandoning an exchange refunds its unit and rejects a changed acknowledgement.
        assert client.post(f'{ASK}/{exchange}/ack', headers=owner.headers, json={'outcome': 'discarded'}).status_code == 204
        assert _usage(client, owner)['ask']['used'] == 0 and _usage(client, owner)['ask']['reserved'] == 0


def test_ask_known_refusal_before_headers_is_json_502_and_refunds_only_the_unit(hosted, monkeypatch):
    from recap_server import hosted_ask

    h = hosted()
    owner = _enroll(h)
    exchange = _exchange()
    refusal = httpx.Response(400, json={'error': {'message': 'refused'},
                                        'usage': {'prompt_tokens': 10, 'completion_tokens': 2}})
    monkeypatch.setattr(hosted_ask, 'TRANSPORT', _transport([refusal]))
    with h.client() as client:
        response = _put(client, owner, exchange, 0)
        assert (response.status_code, response.json()) == (502, {'error': 'provider-refused'})
        assert not response.headers['content-type'].startswith('text/event-stream')
        assert _receipt(client, owner, exchange, 0).json() == {
            'state': 'failed', 'finish_reason': None, 'error': 'provider-refused'}
        assert _usage(client, owner)['ask']['used'] == 0 and _usage(client, owner)['ask']['reserved'] == 0
    assert h.rows('SELECT spent_microusd,reserved_microusd FROM hosted_spend_total') == [(14, 0)]


def test_ask_uncertain_before_and_after_headers_keeps_unresolved_hold(hosted, monkeypatch):
    from recap_server import hosted_ask

    h = hosted()
    owner = _enroll(h)

    def timeout(_):
        raise httpx.ReadTimeout('synthetic timeout')

    exchange = _exchange()
    monkeypatch.setattr(hosted_ask, 'TRANSPORT', _transport([timeout]))
    with h.client() as client:
        response = _put(client, owner, exchange, 0)
        assert (response.status_code, response.json()) == (503, {'error': 'send-unconfirmed'})
        assert _receipt(client, owner, exchange, 0).json() == {
            'state': 'uncertain', 'finish_reason': None, 'error': 'send-unconfirmed'}
        assert _usage(client, owner)['ask']['reserved'] == 0
    held = h.rows('SELECT reserved_microusd FROM hosted_spend_total')[0][0]
    assert held > 0
    # A stream that breaks after its first delta cannot hand the phone a [DONE] marker.
    exchange = _exchange()
    partial = _stream_response([_chunk({'content': 'partial '})])
    monkeypatch.setattr(hosted_ask, 'TRANSPORT', _transport([partial]))
    with h.client() as client:
        response = _put(client, owner, exchange, 0)
        assert response.status_code == 200 and response.headers['content-type'].startswith('text/event-stream')
        assert 'partial ' in response.text and 'data: [DONE]' not in response.text
        frames, done = _frames(response)
        assert not done and frames[-1] == {'error': 'send-unconfirmed'}
        assert _receipt(client, owner, exchange, 0).json()['error'] == 'send-unconfirmed'


def test_unacknowledged_exchange_expires_after_seven_days_and_refunds(hosted, monkeypatch):
    from recap_server import hosted_ask

    h = hosted()
    owner = _enroll(h)
    exchange = _exchange()
    monkeypatch.setattr(hosted_ask, 'TRANSPORT', _transport([
        _stream_response([_chunk({'content': 'answer'}), _chunk({}, 'stop'), _usage_chunk(5, 2), DONE]),
    ]))
    with h.client() as client:
        assert _put(client, owner, exchange, 0).status_code == 200
        assert _usage(client, owner)['ask']['reserved'] == 1
        h.clock.advance(7 * DAY_MS)
        assert _receipt(client, owner, exchange, 0).json() == {
            'state': 'completed', 'finish_reason': 'stop', 'error': None}
        assert _usage(client, owner)['ask']['reserved'] == 0 and _usage(client, owner)['ask']['used'] == 0
        assert client.post(f'{ASK}/{exchange}/ack', headers=owner.headers, json={'outcome': 'discarded'}).status_code == 204
        assert h.rows('SELECT spent_microusd,reserved_microusd FROM hosted_spend_total') == [(9, 0)]


def test_deletion_during_ask_stream_erases_exchange_and_settles_cost_anonymously(hosted, monkeypatch):
    from recap_server import hosted_ask

    h = hosted()
    owner = _enroll(h)
    exchange = _exchange()
    receipt = tokens.new_token()
    def delete_after_first():
        h.app.state.context.run(lambda conn: hosted_delete._accept(
            conn, owner.session_id, owner.account_id, receipt, now_ms=h.clock.now_ms()))
        assert h.rows('SELECT count(*) FROM hosted_ask_exchange') == [(0,)]
    complete = _stream_response([
        _chunk({'content': 'first '}),
        _chunk({'content': 'second'}),
        _chunk({}, 'stop'),
        _usage_chunk(10, 5),
        DONE,
    ], after=delete_after_first)
    monkeypatch.setattr(hosted_ask, 'TRANSPORT', _transport([complete]))
    with h.client() as client:
        response = _put(client, owner, exchange, 0)
        assert response.status_code == 200
        # The account vanished mid-stream: no receipt can be recorded, so the stream omits [DONE].
        assert 'data: [DONE]' not in response.text
    assert h.rows('SELECT count(*) FROM hosted_ask_exchange') == [(0,)]
    assert h.rows('SELECT count(*) FROM hosted_ask_round') == [(0,)]
    assert h.rows('SELECT count(*) FROM hosted_job_charge') == [(0,)]
    assert h.rows('SELECT spent_microusd,reserved_microusd FROM hosted_spend_total') == [(20, 0)]
    assert h.rows('SELECT count(*) FROM account WHERE id=?', (owner.account_id,)) == [(1,)]

def test_stream_bounds_unterminated_line_before_reading_more(hosted, monkeypatch):
    from recap_server import hosted_ask, hosted_provider

    h = hosted()
    owner = _enroll(h)
    exchange = _exchange()
    after_called = []
    response = _stream_response([b'x' * 80, b'\n'], after=lambda: after_called.append(True))
    monkeypatch.setattr(hosted_provider, 'MAX_STREAM_BYTES', 64)
    monkeypatch.setattr(hosted_ask, 'TRANSPORT', _transport([response]))
    with h.client() as client:
        answer = _put(client, owner, exchange, 0)
        assert answer.status_code == 200
        frames, done = _frames(answer)
        assert not done and frames[-1] == {'error': 'provider-invalid-reply'}
        assert not after_called
        assert _receipt(client, owner, exchange, 0).json() == {
            'state': 'failed', 'finish_reason': None, 'error': 'provider-invalid-reply'}

def test_stream_deadline_returns_send_unconfirmed_while_upstream_read_stalls(hosted, monkeypatch):
    import threading
    import time
    from recap_server import hosted_ask, hosted_provider

    h = hosted()
    owner = _enroll(h)
    exchange = _exchange()
    release = threading.Event()
    response = _stream_response([_chunk({'content': 'first '}), _chunk({}, 'stop'), DONE],
                                after=lambda: release.wait(5))
    monkeypatch.setattr(hosted_provider, 'SEND_SECONDS', 0.2)
    monkeypatch.setattr(hosted_ask, 'TRANSPORT', _transport([response]))
    started = time.monotonic()
    try:
        with h.client() as client:
            answer = _put(client, owner, exchange, 0)
            elapsed = time.monotonic() - started
            assert answer.status_code == 200
            assert elapsed < 3
            assert 'first ' in answer.text and 'data: [DONE]' not in answer.text
            frames, done = _frames(answer)
            assert not done and frames[-1] == {'error': 'send-unconfirmed'}
    finally:
        release.set()


def test_release_unsent_refunds_ask_round_without_charge_and_preserves_sent_hold(hosted):
    from recap_server import hosted_ask, hosted_meter

    h = hosted()
    owner = _enroll(h)
    exchange = _exchange()
    sent_id, unsent_id = str(uuid.uuid4()), str(uuid.uuid4())
    now = h.clock.now_ms()
    with db.transaction(h.config.database_path) as conn:
        hosted_meter.reserve_parts(conn, h.config, owner.account_id, 'ask', exchange, units=1,
                                   costs={0: 300, 1: 400}, now_ms=now)
        conn.execute("INSERT INTO hosted_ask_exchange(account_id,id,admitted_at,expires_at,state) "
                     "VALUES (?,?,?,?,'active')", (owner.account_id, exchange, now, now + DAY_MS))
        conn.execute('INSERT INTO hosted_job_charge(id,ceiling,deadline) VALUES (?,?,?)',
                     (sent_id, 300, now + hosted_ask.SEND_MS))
        conn.execute('INSERT INTO hosted_job_charge(id,ceiling,deadline) VALUES (?,?,?)',
                     (unsent_id, 400, now - 1))
        conn.execute("INSERT INTO hosted_ask_round(account_id,exchange_id,round,digest,state,send_id,sent_at,created_at) "
                     "VALUES (?,?,0,?,'sending',?,?,?)", (owner.account_id, exchange, 'a' * 64, sent_id, now, now))
        conn.execute("INSERT INTO hosted_ask_round(account_id,exchange_id,round,digest,state,send_id,created_at) "
                     "VALUES (?,?,1,?,'sending',?,?)", (owner.account_id, exchange, 'b' * 64, unsent_id, now))
    hosted_jobs.sweep(h.app.state.context)
    assert h.rows('SELECT id FROM hosted_job_charge ORDER BY id') == [(sent_id,)]
    with db.transaction(h.config.database_path) as conn:
        hosted_ask.release_unsent(conn, owner.account_id)
    assert h.rows('SELECT part,cost_microusd FROM hosted_spend_reservation ORDER BY part') == [(0, None), (1, 0)]
    assert h.rows('SELECT spent_microusd,reserved_microusd FROM hosted_spend_total') == [(0, 300)]
    assert h.rows('SELECT id FROM hosted_job_charge') == [(sent_id,)]


def test_membership_end_refuses_a_new_exchange_at_the_exact_moment_but_continues_an_accepted_one(hosted, monkeypatch):
    from recap_server import hosted_ask

    h = hosted(hosted_membership_days=30)
    owner = _enroll(h)
    start = h.clock.now_ms()
    end = start + 30 * DAY_MS
    exchange = _exchange()

    def first(_request):
        return _stream_response([
            _chunk({'role': 'assistant', 'tool_calls': [{'index': 0, 'id': 'call_1', 'type': 'function',
                                                         'function': {'name': 'search', 'arguments': '{"query":"x"}'}}]}),
            _chunk({}, 'tool_calls'), DONE,
        ])

    def second(_request):
        return _stream_response([_chunk({'role': 'assistant', 'content': 'final answer'}),
                                 _chunk({}, 'stop'), DONE])

    monkeypatch.setattr(hosted_ask, 'TRANSPORT', _transport([first, second]))
    h.clock.advance(30 * DAY_MS - 3_600_000)  # An hour before the end; the exchange stays live for seven days.
    with h.client() as client:
        assert _put(client, owner, exchange, 0).status_code == 200
        assert _receipt(client, owner, exchange, 0).json() == {
            'state': 'completed', 'finish_reason': 'tool_calls', 'error': None}
        h.clock.advance(3_600_000)  # Exactly the end moment.
        assert _usage(client, owner)['stop_reason'] == 'membership-ended'
        refused = _put(client, owner, _exchange(), 0)
        assert (refused.status_code, refused.json()) == (403, {'error': 'membership-ended', 'ends_at_ms': end})
        assert h.rows("SELECT state FROM hosted_usage_reservation WHERE feature='ask'") == [('reserved',)]
        # The accepted exchange continues its tool round and can be collected and acknowledged after the end.
        continued = _put(client, owner, exchange, 1)
        assert continued.status_code == 200
        frames, done = _frames(continued)
        assert done and any(frame['choices'][0]['delta'].get('content') == 'final answer' for frame in frames)
        assert _receipt(client, owner, exchange, 1).json() == {
            'state': 'completed', 'finish_reason': 'stop', 'error': None}
        assert client.post(f'{ASK}/{exchange}/ack', headers=owner.headers, json={'outcome': 'applied'}).status_code == 204
        assert h.rows("SELECT state FROM hosted_usage_reservation WHERE feature='ask'") == [('received',)]
        # A started exchange only sends a fresh exchange after the end; its old receipt is still readable.
        assert _receipt(client, owner, exchange, 0).status_code == 200
