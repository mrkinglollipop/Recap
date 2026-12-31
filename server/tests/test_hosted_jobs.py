"""Exercise hosted job receipts through HTTP, with synthetic requests and no provider traffic."""
import asyncio
import json
import uuid
from concurrent.futures import ThreadPoolExecutor

import pytest

from recap_server import db, hosted_invites, tokens
from recap_server.config import DAY_MS, HOUR_MS
from test_processing_store import master_harness

ROOT = '/v1/hosted/jobs'
PROMPT = b'fixture question for the relay'
REQUEST = {'messages': [{'role': 'user', 'content': PROMPT.decode()}], 'max_tokens': 100}


def _job_id():
    return str(uuid.uuid4())


def _body(kind='recap', *, previous=None, parts=None):
    value = {'kind': kind, 'requests': parts or [REQUEST]}
    if previous:
        value['replaces_expired_job_id'] = previous
    return json.dumps(value).encode()


def _put(client, person, job, content):
    return client.put(f'{ROOT}/{job}', headers=person.headers, content=content)


def _get(client, person, job, suffix=''):
    return client.get(f'{ROOT}/{job}{suffix}', headers=person.headers)


def _usage(client, person):
    return client.get('/v1/hosted/usage', headers=person.headers).json()


@pytest.fixture
def relay(tmp_path, monkeypatch):
    from recap_server import hosted_jobs

    async def idle(_ctx):
        await asyncio.Event().wait()

    worker = hosted_jobs.worker
    secret = tmp_path / 'upstream-key'
    secret.write_text('synthetic-secret-not-a-provider-key\n')
    def open_server(enabled=True, *, automatic=False):
        monkeypatch.setattr(hosted_jobs, 'worker', worker if automatic else idle)
        return master_harness(
            tmp_path, hosted_enabled=enabled, hosted_budget_microusd=1_000_000,
            hosted_recap_limit=1, hosted_summary_limit=1,
            hosted_endpoint='https://provider.example/v1/chat/completions', hosted_model='fixture-model',
            hosted_key_file=secret, hosted_input_per_million=1_000_000, hosted_output_per_million=2_000_000,
        )
    return open_server


def _enroll(h):
    person = h.account()
    with db.transaction(h.config.database_path) as conn:
        hosted_invites.enroll(conn, person.account_id, now_ms=h.clock.now_ms())
    return person


def _tick(h, send):
    from recap_server import hosted_jobs
    return hosted_jobs.tick(h.app.state.context, send=send)


def _reply(upstream, body):
    from recap_server.hosted_provider import Reply
    assert upstream.model == 'fixture-model'
    assert json.loads(body)['messages'] == REQUEST['messages']
    return Reply(content='synthetic answer', cost=30)


def test_concurrent_same_id_buys_once_and_lost_response_uses_the_same_bytes(relay):
    h = relay()
    owner = _enroll(h)
    job, raw = _job_id(), _body()
    with h.client() as client:
        unknown = _get(client, owner, job)
        assert (unknown.status_code, unknown.json()) == (404, {'error': 'hosted-job-not-found'})
        with ThreadPoolExecutor(2) as pool:
            responses = list(pool.map(lambda _: _put(client, owner, job, raw), range(2)))
        assert sorted(response.status_code for response in responses) == [200, 202]
        authoritative = _get(client, owner, job)
        assert authoritative.json()['job']['state'] == 'queued'
        assert authoritative.headers['Cache-Control'] == 'no-store'
        changed = _put(client, owner, job, raw + b'\n')
        assert (changed.status_code, changed.json()) == (409, {'error': 'idempotency-conflict'})
        assert _put(client, owner, _job_id(), raw).json()['error'] == 'quota-exceeded'
        assert _usage(client, owner)['recap']['reserved'] == 1
    assert h.rows('SELECT count(*) FROM hosted_spend_reservation') == [(1,)]


def test_writer_and_cancel_before_submit(relay):
    h = relay()
    owner, foreign = _enroll(h), _enroll(h)
    reader = h.session(owner)
    job = _job_id()
    with h.client() as client:
        assert _get(client, reader, job).json() == {'error': 'not-writer'}
        deleted = client.delete(f'{ROOT}/{job}', headers=owner.headers)
        assert (deleted.status_code, deleted.json()['job']['state']) == (200, 'cancelled')
        assert _put(client, owner, job, _body()).json() == deleted.json()
        assert _put(client, owner, job, _body() + b'\n').json() == {'error': 'idempotency-conflict'}
        assert _get(client, foreign, job).json() == {'error': 'hosted-job-not-found'}
        assert _get(client, owner, job, '/result/1').status_code == 410
        assert _usage(client, owner)['recap']['reserved'] == 0


@pytest.mark.parametrize('kind', ['recap', 'summary'])
def test_expired_unread_is_refunded_and_can_be_replaced_once(relay, kind):
    h = relay()
    owner, foreign = _enroll(h), _enroll(h)
    old, replacement = _job_id(), _job_id()
    with h.client() as client:
        assert _put(client, owner, old, _body(kind)).status_code == 202
        premature = _get(client, owner, old, '/result/1')
        assert premature.json() == {'error': 'result-not-ready'}
        assert _tick(h, _reply)
        assert _get(client, owner, old, '/result/1').json()['choices'][0]['message']['content'] == 'synthetic answer'
        h.clock.advance(7 * DAY_MS)
        receipt = _get(client, owner, old).json()['job']
        assert (receipt['state'], receipt['error']) == ('expired', 'result-expired')
        assert _get(client, owner, old, '/result/1').status_code == 410
        assert _put(client, owner, old, _body(kind)).json()['job'] == receipt
        assert _usage(client, owner)[kind]['reserved'] == 0
        assert _put(client, foreign, _job_id(), _body(kind, previous=old)).status_code == 404
        raw = _body(kind, previous=old)
        with ThreadPoolExecutor(2) as pool:
            responses = list(pool.map(lambda j: (j, _put(client, owner, j, raw)), [_job_id(), replacement]))
        assert sorted(response.status_code for _, response in responses) == [202, 409]
        replacement = next(j for j, response in responses if response.status_code == 202)
        assert next(response for _, response in responses if response.status_code == 409).json() == {
            'error': 'replacement-exists'}
        assert _put(client, owner, replacement, raw).status_code == 200
        assert _tick(h, _reply)
        ack = f'{ROOT}/{replacement}/ack'
        assert client.post(ack, headers=owner.headers, json={'outcome': 'applied'}).status_code == 204
        assert client.post(ack, headers=owner.headers, json={'outcome': 'applied'}).status_code == 204
        assert _usage(client, owner)[kind]['used'] == 1
        assert _get(client, owner, replacement, '/result/1').status_code == 410
    assert h.rows('SELECT spent_microusd,reserved_microusd FROM hosted_spend_total') == [(60, 0)]


def test_pause_keeps_accepted_receipts_and_expires_only_unsent_input(relay):
    h = relay()
    owner = _enroll(h)
    job = _job_id()
    with h.client() as client:
        assert _put(client, owner, job, _body()).status_code == 202
    paused = relay(False)
    with paused.client() as client:
        assert _put(client, owner, job, _body()).status_code == 200
        assert _put(client, owner, _job_id(), _body()).json() == {'error': 'hosted-disabled'}
        assert not _tick(paused, lambda *_: pytest.fail('paused work was sent'))
        paused.clock.advance(72 * HOUR_MS)
        assert _get(client, owner, job).json()['job']['error'] == 'request-expired'
        assert _get(client, owner, job, '/result/1').status_code == 410
    assert h.rows('SELECT spent_microusd,reserved_microusd FROM hosted_spend_total') == [(0, 0)]


def test_uncertain_send_never_replays_and_keeps_only_the_unresolved_hold(relay):
    h = relay()
    owner = _enroll(h)
    job = _job_id()
    with h.client() as client:
        assert _put(client, owner, job, _body(parts=[REQUEST, REQUEST])).status_code == 202
        from recap_server.hosted_provider import Reply
        assert _tick(h, lambda *_: Reply(error='send-unconfirmed'))
        assert _get(client, owner, job).json()['job']['state'] == 'uncertain'
    restarted = relay()
    restarted.clock.advance(2 * HOUR_MS)
    with restarted.client() as client:
        assert not _tick(restarted, lambda *_: pytest.fail('possibly sent part was sent again'))
        assert _get(client, owner, job).json()['job']['error'] == 'send-unconfirmed'
        assert _usage(client, owner)['recap']['reserved'] == 0
    held, = h.rows('SELECT reserved_microusd FROM hosted_spend_total')[0]
    assert held == 318 + 131072 * 2  # byte-bound input tokens, plus the full server output cap at twice the rate.


def test_deletion_during_send_erases_jobs_without_losing_known_cost(relay):
    h = relay()
    owner = _enroll(h)
    sending, waiting = _job_id(), _job_id()
    receipt = tokens.new_token()
    with h.client() as client:
        assert _put(client, owner, sending, _body(parts=[REQUEST, REQUEST])).status_code == 202
        assert _put(client, owner, waiting, _body('summary')).status_code == 202
        def delete_then_reply(upstream, body):
            response = client.put('/v1/hosted/deletion', headers=owner.headers, json={'receipt': receipt})
            assert response.status_code == 202
            assert _get(client, owner, sending).status_code == 404
            assert _put(client, owner, _job_id(), _body('summary')).status_code == 404
            return _reply(upstream, body)
        assert _tick(h, delete_then_reply)
        assert client.get('/v1/me', headers=owner.headers).status_code == 200
        assert not _tick(h, lambda *_: pytest.fail('deleted work was sent'))
    assert h.rows('SELECT count(*) FROM hosted_job') == [(0,)]
    assert h.rows('SELECT count(*) FROM hosted_job_part') == [(0,)]
    assert h.rows('SELECT count(*) FROM processing_account_key') == [(0,)]
    assert h.rows('SELECT spent_microusd,reserved_microusd FROM hosted_spend_total') == [(30, 0)]


def test_invalid_client_provider_controls_are_never_admitted(relay):
    h = relay()
    owner = _enroll(h)
    with h.client() as client:
        for bad in [{'model': 'not-ours'}, {'stream': True}, {'max_tokens': -1}, {'tools': []},
                    {'reasoning_effort': 'max'},
                    {'messages': [{'role': 'user', 'content': [{'type': 'image'}]}]}]:
            response = _put(client, owner, _job_id(), _body(parts=[{**REQUEST, **bad}]))
            assert response.status_code == 422
        assert _usage(client, owner)['recap']['reserved'] == 0

def test_multipart_worker_only_publishes_a_complete_valid_result(relay):
    h = relay()
    owner = _enroll(h)
    job = _job_id()
    with h.client() as client:
        assert _put(client, owner, job, _body(parts=[REQUEST, REQUEST])).status_code == 202
        assert _usage(client, owner)['features'] == ['audio', 'recap', 'summary', 'ask']
        assert _tick(h, _reply)
        assert _get(client, owner, job, '/result/1').status_code == 409
        cipher_rows = h.rows('SELECT request,result FROM hosted_job_part ORDER BY part')
        assert b'synthetic answer' not in cipher_rows[0][1]
        assert PROMPT not in cipher_rows[1][0]
        assert _tick(h, _reply)
        assert _get(client, owner, job, '/result/1').status_code == 200
        assert _get(client, owner, job, '/result/2').status_code == 200
        ack = client.post(f'{ROOT}/{job}/ack', headers=owner.headers, json={'outcome': 'discarded'})
        assert ack.status_code == 204
        assert _usage(client, owner)['recap']['used'] == 0
        assert _usage(client, owner)['recap']['reserved'] == 0
        assert h.rows('SELECT request,result FROM hosted_job_part ORDER BY part') == [(None, None), (None, None)]


@pytest.mark.parametrize('error', ['provider-refused', 'provider-invalid-reply'])
def test_known_provider_failure_is_billed_without_using_a_unit(relay, error):
    from recap_server.hosted_provider import Reply

    h = relay()
    owner = _enroll(h)
    job = _job_id()
    with h.client() as client:
        assert _put(client, owner, job, _body(parts=[REQUEST, REQUEST])).status_code == 202
        assert _tick(h, lambda *_: Reply(error=error, cost=42))
        assert not _tick(h, lambda *_: pytest.fail('failure leaked into another provider call'))
        assert _get(client, owner, job, '/result/1').json() == {'error': error}
        allowance = _usage(client, owner)['recap']
        assert (allowance['used'], allowance['reserved']) == (0, 0)
    assert h.rows('SELECT spent_microusd,reserved_microusd FROM hosted_spend_total') == [(42, 0)]


def test_restart_after_process_loss_does_not_repeat_a_dispatched_part(relay):
    h = relay()
    owner = _enroll(h)
    job = _job_id()

    def process_lost(*_):
        raise RuntimeError('synthetic process loss after dispatch')

    with h.client() as client:
        assert _put(client, owner, job, _body()).status_code == 202
        with pytest.raises(RuntimeError, match='synthetic process loss'):
            _tick(h, process_lost)
        assert _get(client, owner, job).json()['job']['state'] == 'sending'
    from recap_server import hosted_jobs

    h = relay()
    with h.client() as client:
        assert not _tick(h, lambda *_: pytest.fail('dispatched part was sent a second time'))
        h.clock.advance(hosted_jobs.SEND_MS + 1)
        assert _get(client, owner, job).json()['job']['error'] == 'send-unconfirmed'
        assert _get(client, owner, job, '/result/1').status_code == 409


def test_upstream_wire_uses_only_configured_destination_model_and_key(relay):
    import httpx
    from recap_server import hosted_provider

    h = relay()
    owner = _enroll(h)
    job = _job_id()
    seen = []
    upstream = hosted_provider.configured(h.config)

    def fake_provider(request):
        seen.append(request)
        body = json.loads(request.content)
        assert body == {'model': 'fixture-model', 'reasoning_effort': 'high', **REQUEST, 'max_tokens': 131072}
        assert upstream.effort('recap') == 'high' and upstream.effort('summary') == 'low' and upstream.effort('ask') == 'low'
        assert str(request.url) == 'https://provider.example/v1/chat/completions'
        assert request.headers['Authorization'] == 'Bearer synthetic-secret-not-a-provider-key'
        return httpx.Response(200, json={'choices': [{'finish_reason': 'stop', 'message': {'content': 'fixture result'}}],
                                         'usage': {'prompt_tokens': 30, 'completion_tokens': 5}})

    with h.client() as client:
        assert _put(client, owner, job, _body()).status_code == 202
        assert _tick(h, lambda upstream, raw: hosted_provider.send(
            upstream, raw, transport=httpx.MockTransport(fake_provider)))
        assert len(seen) == 1
        assert _get(client, owner, job, '/result/1').json()['choices'][0]['message']['content'] == 'fixture result'
    assert h.rows('SELECT spent_microusd,reserved_microusd FROM hosted_spend_total') == [(40, 0)]


def test_request_errors_do_not_echo_client_field_names(relay):
    h = relay()
    owner = _enroll(h)
    with h.client() as client:
        bad = {'kind': 'recap', 'requests': [REQUEST], 'unexpected-field-contains-client-text': ''}
        response = _put(client, owner, _job_id(), json.dumps(bad).encode())
        assert (response.status_code, response.json()) == (422, {'error': 'invalid', 'fields': ['body']})

def test_advertised_body_limit_matches_default_proxy_and_enforcement(relay):
    h = relay()
    owner = _enroll(h)
    with h.client() as client:
        limits = _usage(client, owner)['request_limits']['recap']
        assert limits['max_body_bytes'] == 1_000_000
        request = _body().ljust(1_000_001)
        refused = _put(client, owner, _job_id(), request)
        assert (refused.status_code, refused.json()) == (413, {'error': 'too-large'})
        assert _usage(client, owner)['recap']['reserved'] == 0


def test_api_lifespan_runs_jobs_without_a_polling_phone(relay, monkeypatch):
    from threading import Event
    from recap_server import hosted_jobs, hosted_provider

    complete = Event()
    tick = hosted_jobs.tick

    def observed_tick(ctx):
        if tick(ctx):
            complete.set()
            return True
        return False

    monkeypatch.setattr(hosted_provider, 'send', _reply)
    monkeypatch.setattr(hosted_jobs, 'tick', observed_tick)
    h = relay(automatic=True)
    owner = _enroll(h)
    job = _job_id()
    with h.client() as client:
        assert _put(client, owner, job, _body()).status_code == 202
        assert complete.wait(5), 'server did not dispatch and settle the synthetic job'
        assert _get(client, owner, job).json()['job']['state'] == 'ready'


def test_admission_cannot_cross_a_hosted_deletion_and_reenrollment(relay, monkeypatch):
    from recap_server import deletion, hosted_delete
    from recap_server.app import first_recap_requests

    receipt = tokens.new_token()
    read = first_recap_requests.read_envelope

    async def replace_enrollment(request, *args, **kwargs):
        raw = await read(request, *args, **kwargs)
        context = h.app.state.context
        context.run(lambda conn: hosted_delete._accept(
            conn, owner.session_id, owner.account_id, receipt, now_ms=h.clock.now_ms()))
        deletion.run_due(h.config, h.storage, now_ms=h.clock.now_ms())
        with db.transaction(h.config.database_path) as conn:
            hosted_invites.enroll(conn, owner.account_id, now_ms=h.clock.now_ms())
        return raw

    monkeypatch.setattr(first_recap_requests, 'read_envelope', replace_enrollment)
    h = relay()
    owner = _enroll(h)
    with h.client() as client:
        response = _put(client, owner, _job_id(), _body())
        assert (response.status_code, response.json()) == (404, {'error': 'not-found'})
    assert h.rows('SELECT count(*) FROM hosted_job') == [(0,)]
    assert h.rows('SELECT spent_microusd,reserved_microusd FROM hosted_spend_total') == [(0, 0)]


def test_deletion_after_claim_but_before_post_does_not_send(relay, monkeypatch):
    from recap_server import hosted_jobs

    h = relay()
    owner = _enroll(h)
    job = _job_id()
    with h.client() as client:
        assert _put(client, owner, job, _body(parts=[REQUEST, REQUEST])).status_code == 202
        context = h.app.state.context
        run = context.run

        def delete_after_claim(work):
            value = run(work)
            if isinstance(value, hosted_jobs.Dispatch):
                response = client.put('/v1/hosted/deletion', headers=owner.headers, json={'receipt': tokens.new_token()})
                assert response.status_code == 202
            return value

        monkeypatch.setattr(context, 'run', delete_after_claim)
        _tick(h, lambda *_: pytest.fail('a deleted claim reached the provider'))
    assert h.rows('SELECT spent_microusd,reserved_microusd FROM hosted_spend_total') == [(0, 0)]


@pytest.mark.parametrize('response_kind', ['redirect', 'compressed'])
def test_provider_transport_does_not_follow_redirects_or_decode_compressed_replies(relay, response_kind):
    import gzip
    import httpx
    from recap_server import hosted_provider

    h = relay()
    upstream = hosted_provider.configured(h.config)
    wire, _, _ = hosted_provider.prepare(REQUEST, hosted_provider.LIMITS['recap'])
    count = 0

    def upstream_response(_):
        nonlocal count
        count += 1
        if response_kind == 'redirect':
            return httpx.Response(307, headers={'Location': 'https://other.example/v1/chat/completions'})
        content = b'{"choices":[{"message":{"content":"fixture result"},"finish_reason":"stop"}]}'
        return httpx.Response(200, headers={'Content-Encoding': 'gzip'}, content=gzip.compress(content))

    reply = hosted_provider.send(upstream, wire, transport=httpx.MockTransport(upstream_response))
    assert count == 1
    assert reply.error == ('provider-refused' if response_kind == 'redirect' else 'send-unconfirmed')
    assert reply.content is None

def test_invalid_late_upload_does_not_bind_an_unsubmitted_cancellation(relay):
    h = relay()
    owner = _enroll(h)
    job = _job_id()
    with h.client() as client:
        assert client.delete(f'{ROOT}/{job}', headers=owner.headers).status_code == 200
        assert _put(client, owner, job, b'broken JSON').status_code == 422
        response = _put(client, owner, job, _body())
        assert (response.status_code, response.json()['job']['state']) == (200, 'cancelled')
        assert _put(client, owner, job, _body() + b'\n').json() == {'error': 'idempotency-conflict'}
        assert _usage(client, owner)['recap']['reserved'] == 0


@pytest.mark.parametrize('busy_at', [2, 3])
def test_transient_database_busy_does_not_lose_a_known_reply_or_resend(relay, monkeypatch, busy_at):
    from recap_server.errors import busy

    h = relay()
    owner = _enroll(h)
    job = _job_id()
    with h.client() as client:
        assert _put(client, owner, job, _body()).status_code == 202
        context = h.app.state.context
        run = context.run
        transactions, sends = 0, 0

        def one_busy_transaction(work):
            nonlocal transactions
            transactions += 1
            if transactions == busy_at:
                raise busy()
            return run(work)

        def upstream_send(upstream, body):
            nonlocal sends
            sends += 1
            return _reply(upstream, body)

        with monkeypatch.context() as seam:
            seam.setattr(context, 'run', one_busy_transaction)
            assert _tick(h, upstream_send)
        assert sends == 1
        assert _get(client, owner, job, '/result/1').status_code == 200
    assert h.rows('SELECT spent_microusd,reserved_microusd FROM hosted_spend_total') == [(30, 0)]


def test_exhausted_busy_gate_releases_a_proven_unsent_hold(relay, monkeypatch):
    from recap_server.errors import busy

    h = relay()
    owner = _enroll(h)
    job = _job_id()
    with h.client() as client:
        assert _put(client, owner, job, _body()).status_code == 202
        context = h.app.state.context
        run = context.run
        transactions = 0

        def busy_gate(work):
            nonlocal transactions
            transactions += 1
            if 2 <= transactions <= 4:
                raise busy()
            return run(work)

        with monkeypatch.context() as seam:
            seam.setattr(context, 'run', busy_gate)
            assert _tick(h, lambda *_: pytest.fail('a send with no clean gate reached the provider'))
        assert _get(client, owner, job).json()['job']['error'] == 'busy'
        assert _usage(client, owner)['recap']['reserved'] == 0
    assert h.rows('SELECT spent_microusd,reserved_microusd FROM hosted_spend_total') == [(0, 0)]


def test_success_without_billing_usage_keeps_cost_unresolved_not_zero(relay):
    from recap_server.hosted_provider import Reply

    h = relay()
    owner = _enroll(h)
    job = _job_id()
    with h.client() as client:
        assert _put(client, owner, job, _body()).status_code == 202
        assert _tick(h, lambda *_: Reply(content='a usable result with unknown cost'))
        assert client.post(f'{ROOT}/{job}/ack', headers=owner.headers, json={'outcome': 'applied'}).status_code == 204
        assert _usage(client, owner)['recap']['used'] == 1
    assert h.rows('SELECT cost_microusd FROM hosted_spend_reservation') == [(None,)]
    assert h.rows('SELECT spent_microusd,reserved_microusd FROM hosted_spend_total') == [(0, 318 + 131072 * 2)]

def test_real_extraction_sized_recap_fits_the_advertised_relay_limits(relay):
    """A request matching the app's 120,000-token estimator and v48/v9 static prefix fits."""
    h = relay()
    owner = _enroll(h)
    # Measured from ExtractionContract.swift and RecapNaming: 18,408-byte prompt, 3,203-byte schema.
    # ExtractionInputBuilder splits at 120,000 estimated tokens at (UTF-8 bytes + 2) // 3.
    system = 'S' * 18_408
    schema = {'type': 'object', 'properties': {'recap': {'type': 'string', 'description': 'D' * 3_000}}}
    prompt_and_schema = system + json.dumps(schema, separators=(',', ':'))
    input_bytes = 359_000 - len(prompt_and_schema)
    request = {
        'messages': [{'role': 'system', 'content': system},
                     {'role': 'user', 'content': 'T' * input_bytes}],
        'response_format': {'type': 'json_schema', 'json_schema': {
            'name': 'recap_extraction_v9', 'strict': True, 'schema': schema}},
        'max_tokens': 16_000,
    }
    content = json.dumps({'kind': 'recap', 'requests': [request]}, separators=(',', ':')).encode()
    assert 350_000 < len(content) < 400_000
    with h.client() as client:
        limits = _usage(client, owner)['request_limits']
        assert limits['recap'] == {
            'max_body_bytes': 1_000_000, 'max_part_bytes': 524288, 'max_input_tokens': 131072,
            'max_output_tokens': 131072, 'max_parts': 64,
        }
        assert limits['summary']['max_output_tokens'] == 16384
        job = _job_id()
        response = _put(client, owner, job, content)
        assert (response.status_code, response.json()['job']['state']) == (202, 'queued')
        assert _usage(client, owner)['recap']['reserved'] == 1


def test_relay_still_refuses_parts_over_its_input_and_output_caps(relay):
    h = relay()
    owner = _enroll(h)
    with h.client() as client:
        too_big = _body(parts=[{'messages': [{'role': 'user', 'content': 'x' * 393_000}]}])
        assert _put(client, owner, _job_id(), too_big).status_code == 413
        too_long = _body(parts=[{'messages': [{'role': 'user', 'content': 'prompt'}], 'max_tokens': 131_073}])
        assert _put(client, owner, _job_id(), too_long).status_code == 422
        assert _usage(client, owner)['recap']['reserved'] == 0


def test_relay_adds_the_operator_reasoning_effort_and_lists_the_client_field_as_unsupported(relay, monkeypatch):
    import httpx
    from recap_server import hosted_provider

    from dataclasses import replace

    h = relay()
    h.app.state.context.config = replace(h.config, hosted_recap_reasoning_effort='medium')
    owner = _enroll(h)
    job = _job_id()
    captured = []

    def fake_provider(request):
        captured.append(json.loads(request.content))
        return httpx.Response(200, json={
            'choices': [{'finish_reason': 'stop', 'message': {'content': 'fixture result'}}],
            'usage': {'prompt_tokens': 1, 'completion_tokens': 1},
        })

    with h.client() as client:
        assert _put(client, owner, job, _body()).status_code == 202
        assert _put(client, owner, _job_id(), _body(parts=[{
            **REQUEST, 'reasoning_effort': 'max'}])).status_code == 422
        upstream = hosted_provider.configured(h.app.state.context.config)
        assert _tick(h, lambda upstream, raw: hosted_provider.send(
            upstream, raw, transport=httpx.MockTransport(fake_provider)))
    assert captured == [{'model': 'fixture-model', 'reasoning_effort': 'medium', **REQUEST, 'max_tokens': 131072}]


def test_reasoning_effort_is_operator_configuration_and_rejects_unknown_values(monkeypatch):
    from recap_server.config import Config

    env = {'RECAP_DATA_DIR': '/synthetic/data'}
    defaults = Config.from_env(env)
    assert (defaults.hosted_recap_reasoning_effort, defaults.hosted_summary_reasoning_effort,
            defaults.hosted_ask_reasoning_effort) == ('high', 'low', 'low')
    for feature in ('recap', 'summary', 'ask'):
        name = 'RECAP_HOSTED_' + feature.upper() + '_REASONING_EFFORT'
        for value in ('none', 'low', 'medium', 'high', 'xhigh', 'max'):
            assert getattr(Config.from_env({**env, name: value}), 'hosted_' + feature + '_reasoning_effort') == value
        with pytest.raises(SystemExit):
            Config.from_env({**env, name: 'ultra'})


def test_long_answer_can_wait_without_exceeding_send_cap_or_dispatch_lease(relay, monkeypatch):
    import httpx
    from recap_server import hosted_provider

    h = relay()
    upstream = hosted_provider.configured(h.config)
    wire, _, _ = hosted_provider.prepare(REQUEST, hosted_provider.LIMITS['recap'])
    timeout = hosted_provider.http_timeout()
    assert timeout.read == hosted_provider.SEND_SECONDS
    assert hosted_provider.SEND_SECONDS >= 40 * 60
    from recap_server import hosted_jobs
    assert hosted_jobs.SEND_MS >= (hosted_provider.SEND_SECONDS + 5 * 60) * 1000
    # Simulate the full forty-minute window without response bytes.
    end = float(hosted_provider.SEND_SECONDS - 1)
    times = iter([0.0, 0.0, end])
    monkeypatch.setattr(hosted_provider.time, 'monotonic', lambda: next(times, end))

    def slow_provider(_):
        return httpx.Response(200, json={
            'choices': [{'finish_reason': 'stop', 'message': {'content': 'long synthetic answer'}}],
            'usage': {'prompt_tokens': 1, 'completion_tokens': 1},
        })

    reply = hosted_provider.send(upstream, wire, transport=httpx.MockTransport(slow_provider))
    assert reply.content == 'long synthetic answer'
    assert reply.error is None


def test_digit_heavy_recap_reserves_spending_on_its_full_byte_bound(relay):
    h = relay()
    owner = _enroll(h)
    request = {'messages': [{'role': 'user', 'content': '1 ' * 180_000}], 'max_tokens': 100}
    with h.client() as client:
        response = _put(client, owner, _job_id(), _body(parts=[request]))
        assert (response.status_code, response.json()['job']['state']) == (202, 'queued')
    # bytes/3 still admits the phone's 120k-token split, but a token is never smaller than a byte:
    # reserve using the full UTF-8 content bytes plus message framing, not the 131072 token cap.
    assert h.rows('SELECT spent_microusd,reserved_microusd FROM hosted_spend_total') == [
        (0, 256 + len(b'1 ' * 180_000) + 32 + 131072 * 2)]


def test_provider_length_cutoff_refunds_the_unit_and_reports_truncated(relay):
    import httpx
    from recap_server import hosted_provider

    h = relay()
    owner = _enroll(h)
    job = _job_id()

    def truncated(_request):
        return httpx.Response(200, json={
            'choices': [{'finish_reason': 'length', 'message': {'content': 'partial synthetic answer'}}],
            'usage': {'prompt_tokens': 10, 'completion_tokens': 2},
        })

    with h.client() as client:
        assert _put(client, owner, job, _body()).status_code == 202
        assert _tick(h, lambda upstream, raw: hosted_provider.send(
            upstream, raw, transport=httpx.MockTransport(truncated)))
        receipt = _get(client, owner, job).json()['job']
        assert (receipt['state'], receipt['error']) == ('failed', 'output-truncated')
        assert _get(client, owner, job, '/result/1').json() == {'error': 'output-truncated'}
        assert _usage(client, owner)['recap']['used'] == 0
        assert _usage(client, owner)['recap']['reserved'] == 0
    assert h.rows('SELECT spent_microusd,reserved_microusd FROM hosted_spend_total') == [(14, 0)]

def test_send_total_deadline_returns_unconfirmed_while_transport_read_stalls(relay, monkeypatch):
    import threading
    import httpx
    from recap_server import hosted_provider

    h = relay()
    upstream = hosted_provider.configured(h.config)
    wire, _, _ = hosted_provider.prepare(REQUEST, hosted_provider.LIMITS['recap'])
    started, release = threading.Event(), threading.Event()

    def stalled(_request):
        started.set()
        release.wait(5)
        return httpx.Response(200, json={
            'choices': [{'finish_reason': 'stop', 'message': {'content': 'thank you'}}],
            'usage': {'prompt_tokens': 1, 'completion_tokens': 1},
        })

    monkeypatch.setattr(hosted_provider, 'SEND_SECONDS', 0.05)
    try:
        reply = hosted_provider.send(upstream, wire, transport=httpx.MockTransport(stalled))
        assert reply.error == 'send-unconfirmed'
        assert started.is_set()
    finally:
        release.set()
