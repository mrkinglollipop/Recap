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
    def open_server(enabled=True, *, automatic=False, **overrides):
        monkeypatch.setattr(hosted_jobs, 'worker', worker if automatic else idle)
        options = dict(
            hosted_enabled=enabled, hosted_budget_microusd=1_000_000,
            hosted_recap_limit=1, hosted_summary_limit=1,
            hosted_endpoint='https://provider.example/v1/chat/completions', hosted_model='fixture-model',
            hosted_key_file=secret, hosted_input_per_million=1_000_000, hosted_output_per_million=2_000_000,
        )
        options.update(overrides)
        harness = master_harness(tmp_path, **options)
        harness.real_hosted_worker = worker
        return harness
    return open_server


def _enroll(h):
    person = h.account()
    with db.transaction(h.config.database_path) as conn:
        hosted_invites.enroll(conn, person.account_id, now_ms=h.clock.now_ms())
    return person


def _tick(h, send):
    from recap_server import hosted_jobs
    return hosted_jobs.tick(h.app.state.context, send=send)


def _wait_until(predicate, timeout=5):
    import time
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        value = predicate()
        if value:
            return value
        time.sleep(0.02)
    assert predicate()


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
        assert body == {'model': 'fixture-model', 'reasoning_effort': 'high', 'stream': True,
                       'stream_options': {'include_usage': True}, **REQUEST, 'max_tokens': 131072}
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
    assert captured == [{'model': 'fixture-model', 'reasoning_effort': 'medium', 'stream': True,
                         'stream_options': {'include_usage': True}, **REQUEST, 'max_tokens': 131072}]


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

def test_hosted_concurrency_setting_defaults_to_three_and_validates_env():
    from recap_server.config import Config

    env = {'RECAP_DATA_DIR': '/synthetic/data'}
    assert Config.from_env(env).hosted_concurrency == 3
    for value in ('1', '2', '3'):
        assert Config.from_env({**env, 'RECAP_HOSTED_CONCURRENCY': value}).hosted_concurrency == int(value)
    for bad in ('0', '4', 'ten'):
        with pytest.raises(SystemExit):
            Config.from_env({**env, 'RECAP_HOSTED_CONCURRENCY': bad})


def test_one_hanging_send_does_not_block_another_testers_recap(relay, monkeypatch):
    import threading
    from recap_server import hosted_provider
    from recap_server.hosted_provider import Reply

    h = relay(automatic=True)
    owner_a, owner_b = _enroll(h), _enroll(h)
    started, release = threading.Event(), threading.Event()
    calls = []

    def send(_upstream, body):
        content = json.loads(body)['messages'][0]['content']
        calls.append(content)
        if content == 'hang':
            started.set()
            assert release.wait(10)
        return Reply(content='answer for ' + content, cost=1)

    monkeypatch.setattr(hosted_provider, 'send', send)
    body_a = json.dumps({'kind': 'recap', 'requests': [
        {'messages': [{'role': 'user', 'content': 'hang'}], 'max_tokens': 100}]}).encode()
    body_b = json.dumps({'kind': 'recap', 'requests': [
        {'messages': [{'role': 'user', 'content': 'fast'}], 'max_tokens': 100}]}).encode()
    with h.client() as client:
        try:
            job_a, job_b = _job_id(), _job_id()
            assert _put(client, owner_a, job_a, body_a).status_code == 202
            assert started.wait(5), 'first send did not start'
            assert _put(client, owner_b, job_b, body_b).status_code == 202
            _wait_until(lambda: _get(client, owner_b, job_b).json()['job']['state'] == 'ready')
            assert _get(client, owner_a, job_a).json()['job']['state'] == 'sending'
            release.set()
            _wait_until(lambda: _get(client, owner_a, job_a).json()['job']['state'] == 'ready')
            assert sorted(calls) == ['fast', 'hang']
        finally:
            release.set()


def test_three_concurrent_sends_respect_the_budget(relay, monkeypatch):
    import threading
    from dataclasses import replace
    from recap_server import hosted_provider
    from recap_server.hosted_provider import Reply

    h = relay(automatic=True)
    upstream = hosted_provider.configured(h.config)
    limit = hosted_provider.limits_for(h.config)['recap']
    _, cap, reserve = hosted_provider.prepare(REQUEST, limit)
    hold = upstream.cost(reserve, cap)
    h.app.state.context.config = replace(h.config, hosted_budget_microusd=3 * hold)
    owners = [_enroll(h) for _ in range(4)]
    started, release = threading.Event(), threading.Event()
    lock = threading.Lock()
    calls = []

    def send(_upstream, _body):
        with lock:
            calls.append(1)
            if len(calls) == 3:
                started.set()
        assert release.wait(10)
        return Reply(content='three answer', cost=30)

    monkeypatch.setattr(hosted_provider, 'send', send)
    jobs = [_job_id() for _ in owners]
    with h.client() as client:
        try:
            for owner, job in zip(owners[:3], jobs[:3]):
                assert _put(client, owner, job, _body()).status_code == 202
            refused = _put(client, owners[3], jobs[3], _body())
            assert (refused.status_code, refused.json()) == (503, {'error': 'spending-paused'})
            assert started.wait(5), 'three sends did not start together'
            for owner, job in zip(owners[:3], jobs[:3]):
                assert _get(client, owner, job).json()['job']['state'] == 'sending'
            assert h.rows('SELECT spent_microusd,reserved_microusd FROM hosted_spend_total') == [(0, 3 * hold)]
            release.set()
            for owner, job in zip(owners[:3], jobs[:3]):
                _wait_until(lambda owner=owner, job=job: _get(client, owner, job).json()['job']['state'] == 'ready')
            assert len(calls) == 3
            assert h.rows('SELECT spent_microusd,reserved_microusd FROM hosted_spend_total') == [(90, 0)]
        finally:
            release.set()


def test_restart_midway_does_not_send_a_claimed_part_twice(relay, monkeypatch):
    from recap_server import hosted_jobs, hosted_provider

    h = relay()
    owner = _enroll(h)
    job = _job_id()
    with h.client() as client:
        assert _put(client, owner, job, _body()).status_code == 202
        context = h.app.state.context
        upstream = hosted_provider.configured(context.config)
        dispatch = context.run(lambda conn: hosted_jobs._claim(conn, context, upstream))
        assert dispatch is not None and dispatch.job == job
        received = [1]  # the provider accepted the first request before the restart

        def should_not_send(_upstream, _body):
            received.append(1)
            raise AssertionError('a claimed part was sent twice after restart')

        monkeypatch.setattr(hosted_provider, 'send', should_not_send)

        async def restarted():
            task = asyncio.create_task(h.real_hosted_worker(context))
            await asyncio.sleep(0.2)
            task.cancel()
            with pytest.raises(asyncio.CancelledError):
                await task

        asyncio.run(restarted())
        assert received == [1]
        h.clock.advance(hosted_jobs.SEND_MS + 1)
        state = _get(client, owner, job).json()['job']
        assert (state['state'], state['error']) == ('failed', 'send-unconfirmed')
        assert received == [1]


def test_worker_shutdown_finishes_inflight_and_claims_nothing_more(relay, monkeypatch):
    import threading
    from recap_server import hosted_provider
    from recap_server.hosted_provider import Reply

    h = relay(hosted_concurrency=1)
    owners = [_enroll(h), _enroll(h)]
    jobs = [_job_id(), _job_id()]
    with h.client() as client:
        for owner, job in zip(owners, jobs):
            assert _put(client, owner, job, _body()).status_code == 202
    context = h.app.state.context
    started, release = threading.Event(), threading.Event()
    calls = []

    def send(_upstream, _body):
        calls.append(1)
        started.set()
        assert release.wait(10)
        return Reply(content='shutdown answer', cost=1)

    monkeypatch.setattr(hosted_provider, 'send', send)

    async def shutdown():
        task = asyncio.create_task(h.real_hosted_worker(context))
        assert await asyncio.to_thread(started.wait, 5), 'send did not start'
        task.cancel()
        await asyncio.sleep(0.05)
        release.set()
        with pytest.raises(asyncio.CancelledError):
            await task
        assert not [t for t in asyncio.all_tasks() if t.get_name().startswith('hosted-relay-')]

    try:
        asyncio.run(shutdown())
    finally:
        release.set()
    assert len(calls) == 1
    states = sorted(row[0] for row in h.rows('SELECT state FROM hosted_job'))
    assert states == ['queued', 'ready']

def test_fair_claiming_holds_one_send_per_tester_while_another_is_waiting(relay, monkeypatch):
    import contextlib
    import threading
    from recap_server import hosted_provider
    from recap_server.hosted_provider import Reply

    h = relay(hosted_recap_limit=2, hosted_budget_microusd=2_000_000)
    owners = [_enroll(h), _enroll(h)]
    started, release = threading.Event(), threading.Event()
    lock = threading.Lock()
    calls = []

    def send(_upstream, _body):
        with lock:
            calls.append(1)
            if len(calls) == 2:
                started.set()
        assert release.wait(10)
        return Reply(content='fair answer', cost=1)

    jobs = [[_job_id(), _job_id()] for _ in owners]
    with h.client() as client:
        for owner, pair in zip(owners, jobs):
            for job in pair:
                assert _put(client, owner, job, _body()).status_code == 202
    monkeypatch.setattr(hosted_provider, 'send', send)
    context = h.app.state.context

    async def run():
        task = asyncio.create_task(h.real_hosted_worker(context))
        try:
            assert await asyncio.to_thread(started.wait, 5)
            _wait_until(lambda: len(calls) == 2)
            with lock:
                assert len(calls) == 2
            sending = h.rows("SELECT account_id, count(*) FROM hosted_job WHERE state='sending' GROUP BY account_id")
            assert sorted(count for _, count in sending) == [1, 1]
            release.set()
            await asyncio.to_thread(_wait_until, lambda: h.rows(
                "SELECT count(*) FROM hosted_job WHERE state='ready'") == [(4,)])
            assert len(calls) == 4
        finally:
            release.set()
            task.cancel()
            with contextlib.suppress(asyncio.CancelledError):
                await task

    asyncio.run(run())

def _sse(payload):
    return b'data: ' + json.dumps(payload).encode() + b'\n\n'


def _sse_delta(content):
    return _sse({'choices': [{'index': 0, 'delta': {'content': content}, 'finish_reason': None}]})


def _sse_stop(reason='stop'):
    return _sse({'choices': [{'index': 0, 'delta': {}, 'finish_reason': reason}]})


def _sse_usage(prompt, completion):
    return _sse({'choices': [], 'usage': {'prompt_tokens': prompt, 'completion_tokens': completion}})


def _stream_transport(chunks):
    import httpx
    body = b''.join(chunks)
    response = httpx.Response(200, headers={'Content-Type': 'text/event-stream'}, content=body)
    return httpx.MockTransport(lambda _request: response)


def test_streamed_recap_uses_usage_and_saves_content(relay):
    from recap_server import hosted_provider

    h = relay()
    owner = _enroll(h)
    job = _job_id()
    transport = _stream_transport([_sse_delta('{"ok":true}'), _sse_stop(), _sse_usage(10, 5), b'data: [DONE]\n\n'])
    with h.client() as client:
        assert _put(client, owner, job, _body()).status_code == 202
        assert _tick(h, lambda upstream, raw: hosted_provider.send(upstream, raw, transport=transport))
        assert _get(client, owner, job, '/result/1').json()['choices'][0]['message']['content'] == '{"ok":true}'
        assert client.post(f'{ROOT}/{job}/ack', headers=owner.headers, json={'outcome': 'applied'}).status_code == 204
        assert _usage(client, owner)['recap']['used'] == 1
    assert h.rows('SELECT spent_microusd,reserved_microusd FROM hosted_spend_total') == [(20, 0)]


def test_complete_json_is_kept_when_runaway_whitespace_is_stopped(relay):
    from recap_server import hosted_provider

    h = relay()
    owner = _enroll(h)
    job = _job_id()
    run = hosted_provider.WHITESPACE_RUN_LIMIT
    transport = _stream_transport([
        _sse_delta('{"answer":"complete"}'),
        _sse_delta(' ' * (run + 100)),
        _sse_delta(' ' * 10000),
        b'data: [DONE]\n\n',
    ])
    with h.client() as client:
        assert _put(client, owner, job, _body()).status_code == 202
        hold = h.rows('SELECT reserved_microusd FROM hosted_spend_total')[0][0]
        assert _tick(h, lambda upstream, raw: hosted_provider.send(upstream, raw, transport=transport))
        assert _get(client, owner, job).json()['job']['state'] == 'ready'
        assert _get(client, owner, job, '/result/1').json()['choices'][0]['message']['content'] == '{"answer":"complete"}'
        assert client.post(f'{ROOT}/{job}/ack', headers=owner.headers, json={'outcome': 'applied'}).status_code == 204
        assert _usage(client, owner)['recap']['used'] == 1
    assert h.rows('SELECT cost_microusd FROM hosted_spend_reservation') == [(None,)]
    assert h.rows('SELECT spent_microusd,reserved_microusd FROM hosted_spend_total') == [(0, hold)]


def test_incomplete_json_after_runaway_whitespace_fails_refunds_and_keeps_hold(relay):
    from recap_server import hosted_provider

    h = relay()
    owner = _enroll(h)
    job = _job_id()
    run = hosted_provider.WHITESPACE_RUN_LIMIT
    transport = _stream_transport([
        _sse_delta('{"answer": "unfinished'),
        _sse_delta(' ' * (run + 5)),
        _sse_delta(' ' * 10000),
    ])
    with h.client() as client:
        assert _put(client, owner, job, _body()).status_code == 202
        hold = h.rows('SELECT reserved_microusd FROM hosted_spend_total')[0][0]
        assert _tick(h, lambda upstream, raw: hosted_provider.send(upstream, raw, transport=transport))
        receipt = _get(client, owner, job).json()['job']
        assert (receipt['state'], receipt['error']) == ('failed', 'output-runaway')
        assert _get(client, owner, job, '/result/1').json() == {'error': 'output-runaway'}
        assert _usage(client, owner)['recap']['used'] == 0
        assert _usage(client, owner)['recap']['reserved'] == 0
        # The refunded unit lets the phone retry once with a fresh job ID.
        assert _put(client, owner, _job_id(), _body()).status_code == 202
    assert h.rows('SELECT cost_microusd FROM hosted_spend_reservation WHERE operation_id=?', (job,)) == [(None,)]
    assert h.rows('SELECT spent_microusd,reserved_microusd FROM hosted_spend_total') == [(0, hold * 2)]


def test_streamed_reply_with_an_unpaired_surrogate_is_an_invalid_reply(relay):
    from recap_server import hosted_provider

    h = relay()
    owner = _enroll(h)
    job = _job_id()
    transport = _stream_transport([_sse_delta('\ud800'), _sse_stop(), _sse_usage(2, 1), b'data: [DONE]\n\n'])
    with h.client() as client:
        assert _put(client, owner, job, _body()).status_code == 202
        assert _tick(h, lambda upstream, raw: hosted_provider.send(upstream, raw, transport=transport))
        receipt = _get(client, owner, job).json()['job']
        assert (receipt['state'], receipt['error']) == ('failed', 'provider-invalid-reply')
        assert _usage(client, owner)['recap']['used'] == 0
        assert _usage(client, owner)['recap']['reserved'] == 0


def test_queued_stream_allows_reasoning_larger_than_ask_stream_bound(relay):
    from recap_server import hosted_provider

    h = relay()
    owner = _enroll(h)
    job = _job_id()
    reasoning = 'r' * (9 * 1024 * 1024)
    content = _sse({'choices': [{'index': 0, 'delta': {'reasoning_content': reasoning},
                                 'finish_reason': None}]})
    transport = _stream_transport([content, _sse_delta('{"ok":true}'), _sse_stop(),
                                   _sse_usage(5, 2), b'data: [DONE]\n\n'])
    with h.client() as client:
        assert _put(client, owner, job, _body()).status_code == 202
        assert _tick(h, lambda upstream, raw: hosted_provider.send(upstream, raw, transport=transport))
        assert _get(client, owner, job).json()['job']['state'] == 'ready'
        assert _get(client, owner, job, '/result/1').json()['choices'][0]['message']['content'] == '{"ok":true}'


def test_refused_queued_stream_collects_final_usage_before_failing(relay):
    from recap_server import hosted_provider

    h = relay()
    owner = _enroll(h)
    job = _job_id()
    refusal = _sse({'choices': [{'index': 0, 'delta': {'content': 'partial'}, 'finish_reason': 'content_filter'}]})
    transport = _stream_transport([refusal, _sse_usage(10, 2), b'data: [DONE]\n\n'])
    with h.client() as client:
        assert _put(client, owner, job, _body()).status_code == 202
        assert _tick(h, lambda upstream, raw: hosted_provider.send(upstream, raw, transport=transport))
        receipt = _get(client, owner, job).json()['job']
        assert (receipt['state'], receipt['error']) == ('failed', 'provider-refused')
        assert _usage(client, owner)['recap']['used'] == 0
        assert _usage(client, owner)['recap']['reserved'] == 0
    assert h.rows('SELECT spent_microusd,reserved_microusd FROM hosted_spend_total') == [(14, 0)]


def test_length_finish_overrides_whitespace_rescue(relay):
    from recap_server import hosted_provider

    h = relay()
    owner = _enroll(h)
    job = _job_id()
    run = hosted_provider.WHITESPACE_RUN_LIMIT
    frame = _sse({'choices': [{'index': 0, 'delta': {'content': '{"ok":true}' + ' ' * run},
                               'finish_reason': 'length'}]})
    transport = _stream_transport([frame, _sse_usage(10, 2), b'data: [DONE]\n\n'])
    with h.client() as client:
        assert _put(client, owner, job, _body()).status_code == 202
        assert _tick(h, lambda upstream, raw: hosted_provider.send(upstream, raw, transport=transport))
        receipt = _get(client, owner, job).json()['job']
        assert (receipt['state'], receipt['error']) == ('failed', 'output-truncated')
        assert _usage(client, owner)['recap']['used'] == 0
        assert _usage(client, owner)['recap']['reserved'] == 0


def test_refused_whitespace_tail_fails_after_collecting_usage(relay):
    from recap_server import hosted_provider

    h = relay()
    owner = _enroll(h)
    job = _job_id()
    run = hosted_provider.WHITESPACE_RUN_LIMIT
    frame = _sse({'choices': [{'index': 0, 'delta': {'content': '{"ok":true}' + ' ' * run},
                               'finish_reason': 'content_filter'}]})
    transport = _stream_transport([frame, _sse_usage(10, 2), b'data: [DONE]\n\n'])
    with h.client() as client:
        assert _put(client, owner, job, _body()).status_code == 202
        assert _tick(h, lambda upstream, raw: hosted_provider.send(upstream, raw, transport=transport))
        receipt = _get(client, owner, job).json()['job']
        assert (receipt['state'], receipt['error']) == ('failed', 'provider-refused')
        assert _usage(client, owner)['recap']['used'] == 0
    assert h.rows('SELECT spent_microusd,reserved_microusd FROM hosted_spend_total') == [(14, 0)]


def test_streamed_reply_checks_assembled_content_for_the_upstream_key(relay):
    from recap_server import hosted_provider

    h = relay()
    owner = _enroll(h)
    job = _job_id()
    key = hosted_provider.configured(h.config).key
    split = key[:10]
    rest = key[10:]
    transport = _stream_transport([
        _sse_delta(split),
        _sse({'choices': [{'index': 0, 'delta': {'reasoning_content': 'thinking'}, 'finish_reason': None}]}),
        _sse_delta(rest),
        _sse_stop(), _sse_usage(3, 2), b'data: [DONE]\n\n',
    ])
    with h.client() as client:
        assert _put(client, owner, job, _body()).status_code == 202
        assert _tick(h, lambda upstream, raw: hosted_provider.send(upstream, raw, transport=transport))
        receipt = _get(client, owner, job).json()['job']
        assert (receipt['state'], receipt['error']) == ('failed', 'provider-invalid-reply')
        assert _usage(client, owner)['recap']['used'] == 0


def test_oversized_streamed_content_is_rejected(relay):
    from recap_server import hosted_provider

    h = relay()
    owner = _enroll(h)
    job = _job_id()
    transport = _stream_transport([
        _sse_delta('x' * (hosted_provider.MAX_REPLY + 1)),
        _sse_stop(), _sse_usage(3, 2), b'data: [DONE]\n\n',
    ])
    with h.client() as client:
        assert _put(client, owner, job, _body()).status_code == 202
        assert _tick(h, lambda upstream, raw: hosted_provider.send(upstream, raw, transport=transport))
        receipt = _get(client, owner, job).json()['job']
        assert (receipt['state'], receipt['error']) == ('failed', 'provider-invalid-reply')
        assert _usage(client, owner)['recap']['used'] == 0


def test_whitespace_inside_a_delta_with_later_content_does_not_stop_the_stream(relay):
    from recap_server import hosted_provider

    h = relay()
    owner = _enroll(h)
    job = _job_id()
    run = hosted_provider.WHITESPACE_RUN_LIMIT
    transport = _stream_transport([
        _sse_delta('{"answer":' + ' ' * run + '"hello"'),
        _sse_delta('}'),
        _sse_stop(), _sse_usage(3, 2), b'data: [DONE]\n\n',
    ])
    with h.client() as client:
        assert _put(client, owner, job, _body()).status_code == 202
        assert _tick(h, lambda upstream, raw: hosted_provider.send(upstream, raw, transport=transport))
        assert _get(client, owner, job).json()['job']['state'] == 'ready'
        result = _get(client, owner, job, '/result/1').json()['choices'][0]['message']['content']
        assert json.loads(result) == {'answer': 'hello'}


def test_tool_calls_reject_whitespace_rescue(relay):
    from recap_server import hosted_provider

    h = relay()
    owner = _enroll(h)
    job = _job_id()
    run = hosted_provider.WHITESPACE_RUN_LIMIT
    frame = _sse({'choices': [{'index': 0, 'delta': {
        'content': '{"ok":true}' + ' ' * run,
        'tool_calls': [{'index': 0, 'id': 'call_1', 'type': 'function',
                        'function': {'name': 'search', 'arguments': '{}'}}],
    }, 'finish_reason': 'stop'}]})
    transport = _stream_transport([frame, _sse_usage(3, 2), b'data: [DONE]\n\n'])
    with h.client() as client:
        assert _put(client, owner, job, _body()).status_code == 202
        assert _tick(h, lambda upstream, raw: hosted_provider.send(upstream, raw, transport=transport))
        receipt = _get(client, owner, job).json()['job']
        assert (receipt['state'], receipt['error']) == ('failed', 'provider-invalid-reply')
        assert _usage(client, owner)['recap']['used'] == 0


def test_claim_selects_before_loading_only_the_chosen_request(relay):
    from recap_server import hosted_jobs, hosted_provider

    h = relay(hosted_recap_limit=2)
    owner = _enroll(h)
    with h.client() as client:
        for job in (_job_id(), _job_id()):
            assert _put(client, owner, job, _body()).status_code == 202
    context = h.app.state.context
    upstream = hosted_provider.configured(context.config)
    statements = []
    with db.transaction(h.config.database_path) as conn:
        conn.set_trace_callback(statements.append)
        dispatch = hosted_jobs._claim(conn, context, upstream)
        conn.set_trace_callback(None)
    assert dispatch is not None
    assert not [statement for statement in statements if 'p.part,p.request' in statement]
    assert len([statement for statement in statements if 'SELECT request FROM hosted_job_part' in statement]) == 1


def test_membership_end_refuses_new_jobs_at_the_exact_moment_and_collects_accepted_work(relay):
    from recap_server.hosted_provider import Reply

    h = relay(hosted_membership_days=30)
    owner = _enroll(h)
    start = h.clock.now_ms()
    end = start + 30 * DAY_MS
    job = _job_id()
    h.clock.advance(30 * DAY_MS - HOUR_MS)
    with h.client() as client:
        assert _put(client, owner, job, _body()).status_code == 202
        assert _usage(client, owner)['membership_ends_at_ms'] == end
        assert _usage(client, owner)['stop_reason'] is None
        h.clock.advance(HOUR_MS)  # Exactly the end moment.
        before = h.rows('SELECT spent_microusd,reserved_microusd FROM hosted_spend_total')
        refused = _put(client, owner, _job_id(), _body())
        assert (refused.status_code, refused.json()) == (403, {'error': 'membership-ended', 'ends_at_ms': end})
        assert h.rows('SELECT spent_microusd,reserved_microusd FROM hosted_spend_total') == before
        refused_summary = _put(client, owner, _job_id(), _body('summary'))
        assert (refused_summary.status_code, refused_summary.json()) == (
            403, {'error': 'membership-ended', 'ends_at_ms': end})
        # The job accepted before the end keeps its receipt and runs to a collectable result after it.
        assert _put(client, owner, job, _body()).status_code == 200
        assert _get(client, owner, job).json()['job']['state'] == 'queued'
        assert _tick(h, lambda upstream, body: _reply(upstream, body))
        assert _get(client, owner, job).json()['job']['state'] == 'ready'
        result = _get(client, owner, job, '/result/1')
        assert result.status_code == 200
        assert result.json()['choices'][0]['message']['content'] == 'synthetic answer'
        ack = f'{ROOT}/{job}/ack'
        assert client.post(ack, headers=owner.headers, json={'outcome': 'applied'}).status_code == 204
        assert h.rows('SELECT state FROM hosted_usage_reservation WHERE operation_id=?', (job,)) == [('received',)]
        assert _usage(client, owner)['stop_reason'] == 'membership-ended'
        assert _get(client, owner, job, '/result/1').status_code == 410
        assert client.post(ack, headers=owner.headers, json={'outcome': 'applied'}).status_code == 204


def test_public_capabilities_advertise_only_offered_features_without_account_data(relay, tmp_path):
    h = relay()
    with h.client() as client:
        reply = client.get('/v1/hosted/capabilities')
    assert reply.status_code == 200, reply.text
    assert reply.headers['Cache-Control'] == 'no-store'
    assert reply.json() == {'features': ['audio', 'recap', 'summary', 'ask'], 'stop_reason': None}
    assert 'limits' not in reply.json() and 'account' not in reply.text.lower()

    from processing_helpers import harness as processing_harness

    (tmp_path / 'transcription-only').mkdir()
    transcription_only = processing_harness(tmp_path / 'transcription-only', hosted_enabled=True,
                                              hosted_budget_microusd=1_000_000)
    with transcription_only.client() as client:
        assert client.get('/v1/hosted/capabilities').json() == {'features': ['audio'], 'stop_reason': None}

    paused = relay(hosted_budget_microusd=0)
    with paused.client() as client:
        assert client.get('/v1/hosted/capabilities').json() == {
            'features': ['audio', 'recap', 'summary', 'ask'], 'stop_reason': 'spending-paused'}

    from conftest import Harness

    no_keys = Harness(tmp_path / 'no-keys', hosted_enabled=True, hosted_budget_microusd=1000)
    with no_keys.client() as client:
        assert client.get('/v1/hosted/capabilities').json() == {'features': [], 'stop_reason': 'hosted-disabled'}

    (tmp_path / 'off').mkdir()
    off = processing_harness(tmp_path / 'off', hosted_enabled=False)
    with off.client() as client:
        assert client.get('/v1/hosted/capabilities').status_code == 404
