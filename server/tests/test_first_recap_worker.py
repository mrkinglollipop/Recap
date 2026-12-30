"""Exercise the deployed worker entry path with fake provider replies and no outbound network."""
import base64
import datetime
import json
import multiprocessing
import os
import struct
from types import SimpleNamespace

import httpx
import pytest

from processing_helpers import headers, uid
from recap_server.processing import first_recap_requests as requests
from recap_server.processing import first_recap_worker as worker
from recap_server.processing import first_recaps as recaps
from recap_server.processing.store import Store
from test_first_recap_jobs import identity, pilot_harness, submit
from test_first_recap_requests import WIRE_FIXTURES, complete_upload, envelope, upload


@pytest.fixture
def env(tmp_path):
    h, owner = pilot_harness(tmp_path)
    with h.client() as client:
        yield h, client, owner


def stage(client, owner, bodies, reference=None):
    job = uid()
    assert submit(client, owner, job, reference or identity()).status_code == 200
    for part, body in enumerate(bodies, 1):
        assert upload(client, owner, job, part, envelope(body=body)).status_code == 200
    assert complete_upload(client, owner, job, len(bodies)).status_code == 200
    return f'{recaps.PREFIX}/{job}'


def run(h, fake):
    with requests.provider_client(None, transport=httpx.MockTransport(fake)) as client:
        return worker.run_one(h.config, h.clock, client, h.app.state.context.capacity)


def test_a_restarted_worker_sends_only_the_remaining_part(env):
    h, client, owner = env
    bodies = [b'{"part":1,"transcript":"\\u00e9 exact bytes"}', b'{"part":2}']
    reference = identity()
    job = stage(client, owner, bodies, reference)
    sent = []

    def fake(request):
        sent.append(request.content)
        return httpx.Response(200, content=b'fake ' + str(len(sent)).encode())

    assert run(h, fake)
    assert sent == bodies[:1]
    assert len(Store(h.config).files(owner.account_id)) == 1
    # A phone that lost the upload-complete response can resume without sending a retired part again.
    resumed = submit(client, owner, job.rsplit('/', 1)[1], reference).json()['job']
    assert resumed['state'] == 'queued'
    assert resumed['request_parts'] == 2
    first = client.get(job + '/result/1', headers=headers(owner)).json()
    assert base64.b64decode(first['body']) == b'fake 1'
    assert first['headers']['X-Recap-Account'] == 'phone-account-a'
    assert client.get(job + '/result/2', headers=headers(owner)).status_code == 404

    # A fresh HTTP client and database connection have no memory of the first send.
    assert run(h, fake)
    assert sent == bodies
    assert not run(h, fake) and len(sent) == 2
    assert not Store(h.config).files(owner.account_id)
    assert client.get(job + '/result', headers=headers(owner)).json() == {'parts': 2}
    second = client.get(job + '/result/2', headers=headers(owner)).json()
    assert base64.b64decode(second['body']) == b'fake 2'
    assert client.post(job + '/ack', headers=headers(owner)).status_code == 200
    assert client.get(job + '/result/1', headers=headers(owner)).status_code == 404
    assert h.rows('SELECT count(*) FROM first_recap_reply') == [(0,)]


def test_disk_pressure_and_uncertain_send_do_not_trigger_a_second_call(env):
    h, client, owner = env
    job = stage(client, owner, [b'{}'])
    sends = []

    def fake(request):
        sends.append(request)
        raise httpx.ReadTimeout('fake interruption')

    h.disk.free = 0
    assert not run(h, fake) and not sends
    h.disk.free = 1 << 50
    assert run(h, fake) and len(sends) == 1
    assert not run(h, fake) and len(sends) == 1
    [entry] = client.get(recaps.PREFIX, headers=headers(owner)).json()['jobs']
    assert entry['state'] == 'uncertain'
    assert client.get(job + '/result', headers=headers(owner)).status_code == 404


def test_expiry_purges_unsent_parts_without_requeueing_a_paid_job(env):
    h, client, owner = env
    stage(client, owner, [b'{"part":1}', b'{"part":2}'])
    assert run(h, lambda _: httpx.Response(200, content=b'fake first reply'))
    assert len(Store(h.config).files(owner.account_id)) == 1

    h.clock.advance(requests.MAX_QUEUE_AGE_MS)
    recaps.maintain(h.config, h.clock.now_ms())
    requests.maintain(h.config, h.clock.now_ms())

    [entry] = client.get(recaps.PREFIX, headers=headers(owner)).json()['jobs']
    assert entry['state'] == 'cancelled'
    assert entry['resolution'] == 'send_unconfirmed'
    assert entry['cancelled_before_send'] is False
    assert not Store(h.config).files(owner.account_id)
    assert not run(h, lambda _: pytest.fail('expired job contacted the provider'))


def test_cancel_after_first_part_cannot_release_the_phone_to_buy_again(env):
    h, client, owner = env
    reference = identity()
    job = stage(client, owner, [b'{"part":1}', b'{"part":2}'], reference)
    assert run(h, lambda _: httpx.Response(200, content=b'fake first reply'))
    cancelled = client.delete(job, headers=headers(owner)).json()['job']
    assert cancelled['state'] == 'cancelled' and cancelled['resolution'] == 'send_unconfirmed'
    assert cancelled['cancelled_before_send'] is False
    assert client.delete(job, headers=headers(owner)).json()['job'] == cancelled
    assert submit(client, owner, uid(), reference).status_code == 409
    assert not Store(h.config).files(owner.account_id)


def test_a_send_started_before_expiry_can_commit_its_reply(env):
    h, client, owner = env
    job = stage(client, owner, [b'{}'])
    h.clock.advance(requests.MAX_QUEUE_AGE_MS - 1)

    def fake(_):
        h.clock.advance(1)
        recaps.maintain(h.config, h.clock.now_ms())
        requests.maintain(h.config, h.clock.now_ms())
        return httpx.Response(200, content=b'fake reply')

    assert run(h, fake)
    assert client.get(job + '/result', headers=headers(owner)).json() == {'parts': 1}
    assert not Store(h.config).files(owner.account_id)


def test_cancel_during_provider_call_preserves_the_reply_and_purges_the_key(env):
    h, client, owner = env
    job = stage(client, owner, [b'{}'])

    def fake(_):
        assert client.delete(job, headers=headers(owner)).status_code == 200
        return httpx.Response(200, content=b'late fake reply')

    assert run(h, fake)
    assert not Store(h.config).files(owner.account_id)
    assert client.get(job + '/result/1', headers=headers(owner)).status_code == 200
    assert h.rows('SELECT count(*) FROM first_recap_reply') == [(1,)]


def test_definite_no_send_waits_before_another_claim(env):
    h, client, owner = env
    job = stage(client, owner, [b'{}'])
    calls = []

    def unavailable(request):
        calls.append(request)
        raise httpx.ConnectError('fake no connection')

    assert run(h, unavailable)
    assert not run(h, unavailable) and len(calls) == 1
    h.clock.advance(worker.BACKOFF_MS)
    assert run(h, lambda _: httpx.Response(200, content=b'fake reply'))
    assert client.get(job + '/result', headers=headers(owner)).json() == {'parts': 1}


def stage_named(client, owner, provider, body, reference=None):
    job = uid()
    assert submit(client, owner, job, reference or identity()).status_code == 200
    frame = envelope(provider, body=body)
    size = struct.unpack_from('>I', frame)[0]
    metadata = json.loads(frame[4:4 + size])
    key_field = 'x-api-key' if provider == 'anthropic' else 'Authorization'
    metadata['alternates'] = [{'account': 'phone-account-b', 'headers': {
        **metadata['headers'], key_field: 'fixture-second' if provider == 'anthropic' else 'Bearer fixture-second'}}]
    encoded = json.dumps(metadata, separators=(',', ':')).encode()
    frame = struct.pack('>I', len(encoded)) + encoded + body
    assert upload(client, owner, job, 1, frame).status_code == 200
    assert complete_upload(client, owner, job, 1).status_code == 200
    return f'{recaps.PREFIX}/{job}'


@pytest.mark.parametrize('provider,status,error,reason', [
    ('anthropic', 400, {'error': {'type': 'billing_error'}}, 'credits'),
    ('openai', 429, {'error': {'code': 'insufficient_quota'}}, 'credits'),
    ('google', 400, {'error': {'details': [{'reason': 'API_KEY_INVALID'}]}}, 'rejected'),
])
def test_named_accounts_use_the_phone_order_and_exact_body_after_worker_restart(env, provider, status, error, reason):
    h, client, owner = env
    body = b'{"note":"exact \\u00e9 bytes","input":"hello"}'
    job = stage_named(client, owner, provider, body)
    auth = 'x-api-key' if provider == 'anthropic' else 'Authorization'
    sends = []

    def rejected(request):
        assert request.content == body
        assert str(request.url) == requests.ENDPOINTS[provider]
        sends.append(request.headers[auth])
        return httpx.Response(status, json=error)

    def accepted(request):
        assert request.content == body
        assert str(request.url) == requests.ENDPOINTS[provider]
        sends.append(request.headers[auth])
        return httpx.Response(200, json={'reply': 'saved once'})

    assert run(h, rejected)
    assert len(sends) == 1
    assert not run(h, lambda _: pytest.fail('alternate attempt must wait for the phone'))
    approval = {'part': 1, 'attempt': 1}
    assert client.post(job + '/accounts/approve', json=approval, headers=headers(owner)).status_code == 200
    assert run(h, accepted)
    assert sends[0] != sends[1] and sends[1].endswith('fixture-second')
    assert not run(h, lambda _: pytest.fail('the accepted account must not be contacted twice'))
    reply = client.get(job + '/result/1', headers=headers(owner)).json()
    assert reply['headers']['X-Recap-Account'] == 'phone-account-b'
    assert json.loads(reply['headers']['X-Recap-Previous-Accounts']) == [['phone-account-a', reason]]
    assert base64.b64decode(reply['body']) == b'{"reply":"saved once"}'
    assert not Store(h.config).files(owner.account_id)


def test_named_accounts_do_not_switch_on_rate_limit_or_an_uncertain_send(env):
    h, client, owner = env
    job = stage_named(client, owner, 'openai', b'{}')
    assert run(h, lambda _: httpx.Response(429, json={'error': {'code': 'rate_limit_exceeded'}}))
    reply = client.get(job + '/result/1', headers=headers(owner)).json()
    assert reply['headers']['X-Recap-Account'] == 'phone-account-a'
    assert 'X-Recap-Previous-Accounts' not in reply['headers']
    stage_named(client, owner, 'openai', b'{"second":true}')

    def uncertain(_):
        raise httpx.ReadTimeout('fake interruption')

    assert run(h, uncertain)
    assert not run(h, lambda _: pytest.fail('a lost reply must not move on to another account'))


def test_all_accounts_refused_can_be_settled_and_same_input_submitted_after_key_change(env):
    h, client, owner = env
    reference = identity()
    job = stage_named(client, owner, 'openai', b'{}', reference=reference)

    def rejected(_):
        return httpx.Response(401, json={'error': {'code': 'invalid_api_key'}})

    assert run(h, rejected)
    assert client.post(job + '/accounts/approve', json={'part': 1, 'attempt': 1}, headers=headers(owner)).status_code == 200
    assert run(h, rejected)
    assert submit(client, owner, uid(), reference).status_code == 409
    reply = client.get(recaps.PREFIX, headers=headers(owner)).json()['jobs'][0]
    assert reply['state'] == 'ready' and reply['provider_refused'] is True
    assert client.post(job + '/ack', headers=headers(owner)).status_code == 200
    assert submit(client, owner, uid(), reference).status_code == 200


def test_anthropic_batch_create_uses_the_phone_account_and_exact_batch_body(env):
    h, client, owner = env
    job_id = uid()
    assert submit(client, owner, job_id, identity()).status_code == 200
    body = b'{"requests":[{"custom_id":"first","params":{"messages":[{"role":"user","content":"Hello"}]}}]}'
    metadata = {
        'provider': 'anthropic', 'endpoint': 'https://api.anthropic.com/v1/messages/batches',
        'account': 'phone-account-a', 'headers': {
            'Content-Type': 'application/json', 'x-api-key': 'fixture-batch-key',
            'anthropic-version': '2026-10-21',
        },
    }
    encoded = json.dumps(metadata, separators=(',', ':')).encode()
    assert upload(client, owner, job_id, 1, struct.pack('>I', len(encoded)) + encoded + body).status_code == 200
    assert complete_upload(client, owner, job_id, 1).status_code == 200
    reply = b'{"id":"msgbatch_fixture","processing_status":"in_progress"}'

    def provider(wire):
        assert (wire.method, str(wire.url)) == ('POST', metadata['endpoint'])
        assert wire.content == body
        assert wire.headers['x-api-key'] == 'fixture-batch-key'
        assert 'anthropic-beta' not in wire.headers
        return httpx.Response(200, content=reply)

    assert run(h, provider)
    assert not run(h, lambda _: pytest.fail('a completed batch creation cannot be posted twice'))
    saved = client.get(f'{recaps.PREFIX}/{job_id}/result/1', headers=headers(owner)).json()
    assert base64.b64decode(saved['body']) == reply
    assert saved['headers']['X-Recap-Account'] == 'phone-account-a'
    assert not Store(h.config).files(owner.account_id)


@pytest.mark.parametrize('lost_at', ['transport', 'worker'])
def test_lost_anthropic_batch_create_is_recovered_by_custom_id_without_a_second_post(env, lost_at):
    h, client, owner = env
    wire = next(fixture for fixture in WIRE_FIXTURES if fixture['endpoint'] == requests.ANTHROPIC_BATCH_CREATE)
    first = 'recap-00000000-0000-4000-8000-000000000001'
    second = 'recap-00000000-0000-4000-8000-000000000002'
    envelope_bytes = base64.b64decode(wire['envelope'])
    metadata_size = struct.unpack_from('>I', envelope_bytes)[0]
    body = base64.b64decode(wire['body']).replace(b'"first"', json.dumps(first).encode())
    body = body.replace(b'"second"', json.dumps(second).encode())
    job_id = uid()
    assert submit(client, owner, job_id, identity()).status_code == 200
    assert upload(client, owner, job_id, 1, envelope_bytes[:4 + metadata_size] + body).status_code == 200
    assert complete_upload(client, owner, job_id, 1).status_code == 200
    endpoint = '/v1/messages/batches'
    created_at = datetime.datetime.fromtimestamp(h.clock.now_ms() / 1000, datetime.timezone.utc).isoformat()
    ended = False
    calls = []

    def provider(request):
        calls.append((request.method, request.url.path))
        assert request.headers['x-api-key'] == wire['headers']['x-api-key']
        if request.method == 'POST':
            assert request.content == body
            assert calls == [('POST', endpoint)]
            if lost_at == 'transport':
                raise httpx.ReadTimeout('accepted the batch, lost its creation reply')
            return httpx.Response(200, json={'id': 'matching', 'created_at': created_at, 'processing_status': 'in_progress'})
        if request.url.path == endpoint:
            return httpx.Response(200, json={'data': [
                {'id': 'unrelated', 'created_at': created_at, 'processing_status': 'ended'},
                {'id': 'matching', 'created_at': created_at, 'processing_status': 'ended' if ended else 'in_progress'},
            ], 'has_more': False})
        if request.url.path == endpoint + '/unrelated/results':
            return httpx.Response(200, content=batch_results(first, 'someone-else'))
        assert ended and request.url.path == endpoint + '/matching/results'
        return httpx.Response(200, content=batch_results(second, first))

    if lost_at == 'transport':
        assert run(h, provider)
    else:
        def exit_before_persisting(step):
            if step == 'provider_replied':
                raise SystemExit(73)

        with requests.provider_client(None, transport=httpx.MockTransport(provider)) as fake_client, pytest.raises(SystemExit):
            worker.run_one(h.config, h.clock, fake_client, h.app.state.context.capacity, checkpoint=exit_before_persisting)
        h.clock.advance(recaps.LEASE_MS)
    assert run(h, provider)
    status = f'{recaps.PREFIX}/{job_id}/result/1'
    assert client.get(status, headers=headers(owner)).status_code == 404
    ended = True
    h.clock.advance(recaps.RECONCILE_MS + 1)
    assert run(h, provider)

    response = client.get(status, headers=headers(owner)).json()
    assert json.loads(base64.b64decode(response['body']))['id'] == 'matching'
    assert calls.count(('POST', endpoint)) == 1
    assert not run(h, lambda _: pytest.fail('recovered create is already settled'))
    assert not Store(h.config).files(owner.account_id)


def batch_results(*custom_ids):
    return '\n'.join(json.dumps({'custom_id': custom_id}) for custom_id in custom_ids).encode()


def test_lost_anthropic_batch_without_unique_ids_does_not_claim_another_librarys_batch(env):
    h, client, owner = env
    wire = next(fixture for fixture in WIRE_FIXTURES if fixture['endpoint'] == requests.ANTHROPIC_BATCH_CREATE)
    job_id = uid()
    assert submit(client, owner, job_id, identity()).status_code == 200
    assert upload(client, owner, job_id, 1, base64.b64decode(wire['envelope'])).status_code == 200
    assert complete_upload(client, owner, job_id, 1).status_code == 200
    calls = []

    def provider(request):
        calls.append(request.method)
        if request.method == 'POST':
            raise httpx.ReadTimeout('accepted the batch, lost its creation reply')
        return httpx.Response(200, content=batch_results('first', 'second'))

    assert run(h, provider)
    assert run(h, provider)
    assert calls == ['POST']
    assert client.get(f'{recaps.PREFIX}/{job_id}/result/1', headers=headers(owner)).status_code == 404


def _record_fake_purchase(request, purchases):
    assert request.content == b'{"input":"original body"}'
    with purchases.open('ab') as file:
        file.write(b'paid\n')
        file.flush()
        os.fsync(file.fileno())
    return httpx.Response(200, content=b'recovered reply')


def _exit_worker_at(config, now, purchases, checkpoint, startup):
    with startup:
        startup.send('ready')

    def stop(step):
        if step == checkpoint:
            os._exit(73)

    fake = httpx.MockTransport(lambda request: _record_fake_purchase(request, purchases))
    with requests.provider_client(None, transport=fake) as client:
        worker.run_one(config, SimpleNamespace(now_ms=lambda: now), client, SimpleNamespace(check=lambda: None), checkpoint=stop)



@pytest.mark.parametrize(('checkpoint', 'before_restart', 'expected'), [
    ('claimed', 0, 'ready'),
    ('send_started', 0, 'cancelled'),
    ('provider_replied', 1, 'cancelled'),
    ('reply_received', 1, 'ready'),
    ('reply_settled', 1, 'ready'),
])
def test_process_exit_at_each_send_commit_never_repeats_a_purchase(tmp_path, checkpoint, before_restart, expected):
    h, owner = pilot_harness(tmp_path)
    with h.client() as client:
        job = stage(client, owner, [b'{"input":"original body"}'])
    purchases = tmp_path / 'provider-purchases'

    ctx = multiprocessing.get_context('spawn')
    ready, startup = ctx.Pipe(duplex=False)
    with ready, startup:
        process = ctx.Process(target=_exit_worker_at, args=(h.config, h.clock.now_ms(), purchases, checkpoint, startup))
        process.start()
        try:
            startup.close()
            # Importing the fixture in a fresh interpreter is not part of the send/checkpoint test.
            assert ready.poll(60), 'the child interpreter never started the fixture'
            assert ready.recv() == 'ready'
            process.join(10)
            assert not process.is_alive(), f'the child worker did not reach {checkpoint}'
            assert process.exitcode == 73
        finally:
            if process.is_alive():
                process.kill()
                process.join()
            process.close()
    assert (len(purchases.read_bytes().splitlines()) if purchases.exists() else 0) == before_restart

    h.clock.advance(recaps.LEASE_MS + (0 if checkpoint == 'claimed' else recaps.RECONCILE_MS + 1))
    recaps.maintain(h.config, h.clock.now_ms(), startup=True)
    if checkpoint == 'reply_received':
        object.__setattr__(h.config, 'first_recap_dispatch_enabled', False)
    if checkpoint == 'claimed':
        assert run(h, lambda request: _record_fake_purchase(request, purchases))
    else:
        run(h, lambda _: pytest.fail('restart contacted the provider after send intent'))
    with h.client() as client:
        final = client.get(job, headers=headers(owner)).json()['job']
        assert final['state'] == expected
        if expected == 'ready':
            result = client.get(job + '/result/1', headers=headers(owner)).json()
            assert base64.b64decode(result['body']) == b'recovered reply'
            assert client.post(job + '/ack', headers=headers(owner)).status_code == 200
            assert client.post(job + '/ack', headers=headers(owner)).status_code == 200
            assert client.get(job, headers=headers(owner)).json()['job']['state'] == 'applied'
            assert client.get(job + '/result/1', headers=headers(owner)).status_code == 404
        else:
            assert final['resolution'] == 'send_unconfirmed'
            assert final['cancelled_before_send'] is not True
    assert h.rows('SELECT count(*) FROM first_recap_received') == [(0,)]
    assert (len(purchases.read_bytes().splitlines()) if purchases.exists() else 0) == (1 if checkpoint == 'claimed' else before_restart)
