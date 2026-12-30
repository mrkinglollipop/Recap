"""Regressions from the first-recap activation review. All provider replies are local fakes."""
import asyncio
import base64
import os

import httpx
import pytest

from processing_helpers import harness, headers, uid
from recap_server import db
from recap_server.app import startup
from recap_server.processing import first_recap_requests as requests
from recap_server.processing import first_recaps as recaps
from recap_server.processing.store import Store
from test_first_recap_jobs import identity, pilot_harness, submit
from test_first_recap_worker import run, stage


def test_pilot_status_uses_authenticated_configured_writer_and_send_switch(tmp_path):
    h, owner = pilot_harness(tmp_path)
    path = recaps.PREFIX + '/pilot'
    with h.client() as client:
        assert client.get(path).status_code == 401
        reply = client.get(path, headers=headers(owner))
        assert reply.json()['enabled'] is True
        assert reply.headers['cache-control'] == 'no-store'
        other = h.account()
        assert client.get(path, headers=headers(other)).json()['enabled'] is False
        successor = h.session(owner)
        assert client.get(path, headers=headers(successor)).json()['enabled'] is False
        object.__setattr__(h.config, 'first_recap_dispatch_enabled', False)
        assert client.get(path, headers=headers(owner)).json()['enabled'] is False
        object.__setattr__(h.config, 'first_recap_dispatch_enabled', True)
        # Admission follows the account's current writer, not the old phone's session.
        h.make_writer(successor)
        assert client.get(path, headers=headers(owner)).json()['enabled'] is False
        assert client.get(path, headers=headers(successor)).json()['enabled'] is True


def test_unconfigured_pilot_rejects_writer_before_reading_any_body(tmp_path):
    h = harness(tmp_path)
    owner = h.account()
    job = f'{recaps.PREFIX}/{uid()}'

    async def check(method, path):
        response = []

        async def receive():
            pytest.fail('first-recap route read a body with pilot admission off')

        async def send(message):
            response.append(message)

        scope = {'type': 'http', 'method': method, 'path': path, 'scheme': 'https', 'query_string': b'',
                 'headers': [(key.lower().encode(), value.encode()) for key, value in headers(owner).items()]}
        await h.app(scope, receive, send)
        assert response[0]['status'] == 503

    for method, path in [('PUT', job), ('PUT', job + '/requests/1'), ('POST', job + '/requests/complete')]:
        asyncio.run(check(method, path))


def test_startup_reaps_crashed_upload_temporary_and_final_orphans(tmp_path):
    h = harness(tmp_path)
    owner = h.account()
    job = Store(h.config).account_dir(owner.account_id) / requests.DIRECTORY / uid()
    job.mkdir(parents=True)
    paths = [job / ('.tmp-' + '1' * 32), job / ('1.' + '2' * 16 + '.rcp')]
    for path in paths:
        path.write_bytes(b'synthetic sealed content')
        os.utime(path, (1, 1))

    startup(h.config, h.storage, h.clock)
    assert not any(path.exists() for path in paths)


def test_paid_receipt_survives_age_and_new_writer_until_ack(tmp_path):
    h, owner = pilot_harness(tmp_path)
    with h.client() as client:
        reference = identity()
        path = stage(client, owner, [b'{}'], reference)
        assert run(h, lambda _: httpx.Response(200, content=b'paid result'))
        h.clock.advance(2 * requests.MAX_QUEUE_AGE_MS)
        recaps.maintain(h.config, h.clock.now_ms())
        successor = h.session(owner)
        h.make_writer(successor)
        assert client.get(path, headers=headers(successor)).json()['job']['state'] == 'ready'
        assert client.get(path + '/result/1', headers=headers(owner)).status_code == 409
        reply = client.get(path + '/result/1', headers=headers(successor)).json()
        assert base64.b64decode(reply['body']) == b'paid result'
        assert client.post(path + '/ack', headers=headers(successor)).json()['job']['state'] == 'applied'
        assert h.rows('SELECT count(*) FROM first_recap_reply') == [(0,)]


def test_cancel_while_provider_is_returning_keeps_paid_receipt(tmp_path):
    h, owner = pilot_harness(tmp_path)
    with h.client() as client:
        path = stage(client, owner, [b'{}'])
        with h.client() as second:
            def fake(_):
                response = second.delete(path, headers=headers(owner)).json()['job']
                assert response['cancelled_before_send'] is not True
                return httpx.Response(200, content=b'paid while cancellation arrived')

            assert run(h, fake)
        receipt = client.get(path + '/result/1', headers=headers(owner)).json()
        assert base64.b64decode(receipt['body']) == b'paid while cancellation arrived'
        assert not Store(h.config).files(owner.account_id)
        assert not run(h, lambda _: pytest.fail('cancelled send contacted provider a second time'))


def test_missing_sealed_file_cannot_prove_unpaid_after_restore(tmp_path):
    h, owner = pilot_harness(tmp_path)
    with h.client() as client:
        ref = identity()
        path = stage(client, owner, [b'{}'], ref)
        store = Store(h.config)
        for name in store.files(owner.account_id):
            store.unlink(owner.account_id, name)
        assert run(h, lambda _: pytest.fail('missing request reached provider'))
        receipt = submit(client, owner, path.rsplit('/', 1)[-1], ref).json()['job']
        assert receipt['resolution'] == 'send_unconfirmed'
        assert receipt['cancelled_before_send'] is not True
        assert submit(client, owner, uid(), {**ref, 'input_sha256': 'b' * 64}).status_code == 409


def test_live_reply_lost_purges_key_and_keeps_fence(tmp_path):
    h, owner = pilot_harness(tmp_path)
    with h.client() as client:
        ref = identity()
        path = stage(client, owner, [b'{}'], ref)

        def lose(_):
            raise httpx.ReadTimeout('synthetic: provider may have accepted the call')

        assert run(h, lose)
        assert not Store(h.config).files(owner.account_id)
        assert submit(client, owner, path.rsplit('/', 1)[-1], ref).json()['job']['state'] == 'uncertain'
        assert not run(h, lambda _: pytest.fail('uncertain job was sent again'))


def test_startup_deletes_keys_for_interrupted_sends_without_reopening_them(tmp_path):
    h, owner = pilot_harness(tmp_path)
    with h.client() as client:
        ref = identity()
        path = stage(client, owner, [b'{}'], ref)
        with db.transaction(h.config.database_path) as conn:
            lease = recaps.claim(conn, h.clock.now_ms(), require_requests=True)
            assert recaps.start_send(conn, *lease, h.clock.now_ms())
        h.clock.advance(recaps.LEASE_MS)
        startup(h.config, h.storage, h.clock)
        assert not Store(h.config).files(owner.account_id)
        assert submit(client, owner, path.rsplit('/', 1)[-1], ref).json()['job']['state'] == 'uncertain'
        assert not run(h, lambda _: pytest.fail('interrupted send was restarted'))


def test_a_refused_named_account_does_not_grant_the_next_purchase(tmp_path):
    from test_first_recap_worker import stage_named

    h, owner = pilot_harness(tmp_path)
    with h.client() as client:
        path = stage_named(client, owner, 'openai', b'{}')
        assert run(h, lambda _: httpx.Response(402, json={'error': {'code': 'insufficient_quota'}}))
        assert not run(h, lambda _: pytest.fail('an alternate key was used before the phone approved it'))
        assert client.get(path + '/result/1', headers=headers(owner)).status_code == 404


def test_provider_errors_cannot_save_an_echoed_credential(tmp_path):
    h, owner = pilot_harness(tmp_path)
    with h.client() as client:
        path = stage(client, owner, [b'{}'])

        def echo(request):
            key = request.headers['x-api-key']
            return httpx.Response(401, json={'error': {'message': key}}, headers={'x-request-id': key})

        assert run(h, echo)
        reply = client.get(path + '/result/1', headers=headers(owner)).json()
        assert b'fixture-provider-key' not in base64.b64decode(reply['body'])
        assert reply['headers'].get('x-request-id') != 'fixture-provider-key'


def test_stop_new_sends_still_allows_paid_receipt_to_drain(tmp_path):
    h, owner = pilot_harness(tmp_path)
    with h.client() as client:
        paid = stage(client, owner, [b'{}'])
        assert run(h, lambda _: httpx.Response(200, content=b'already paid'))
        queued = stage(client, owner, [b'{}'])
        object.__setattr__(h.config, 'first_recap_dispatch_enabled', False)
        assert not run(h, lambda _: pytest.fail('paused worker started a new purchase'))
        assert submit(client, owner, uid(), identity()).status_code == 503
        assert client.get(queued, headers=headers(owner)).json()['job']['state'] == 'queued'
        assert base64.b64decode(client.get(paid + '/result/1', headers=headers(owner)).json()['body']) == b'already paid'
        assert client.post(paid + '/ack', headers=headers(owner)).json()['job']['state'] == 'applied'
        cancelled = client.delete(queued, headers=headers(owner)).json()['job']
        assert cancelled['state'] == 'cancelled' and cancelled['cancelled_before_send'] is True


def test_status_lookup_does_not_recreate_a_missing_receipt(tmp_path):
    h, owner = pilot_harness(tmp_path)
    with h.client() as client:
        path = f'{recaps.PREFIX}/{uid()}'
        assert client.get(path, headers=headers(owner)).status_code == 404
        assert h.rows('SELECT count(*) FROM first_recap_job') == [(0,)]
        assert submit(client, owner, path.rsplit('/', 1)[-1], identity()).status_code == 200
        assert client.get(path, headers=headers(owner)).json()['job']['state'] == 'queued'


def test_restore_of_an_expired_seal_cannot_create_an_unpaid_receipt(tmp_path):
    h, owner = pilot_harness(tmp_path)
    with h.client() as client:
        path = stage(client, owner, [b'{}'])
        store = Store(h.config)
        for name in store.files(owner.account_id):
            store.unlink(owner.account_id, name)
        h.clock.advance(requests.MAX_QUEUE_AGE_MS + 1)
        startup(h.config, h.storage, h.clock)
        reply = client.get(path, headers=headers(owner)).json()['job']
        assert reply['state'] == 'cancelled'
        assert reply['resolution'] == 'send_unconfirmed'
        assert reply['cancelled_before_send'] is False


def test_a_new_writer_drains_the_old_phones_work_and_enters_the_pilot(tmp_path):
    h, owner = pilot_harness(tmp_path)
    with h.client() as client:
        paid = stage(client, owner, [b'{}'])
        assert run(h, lambda _: httpx.Response(200, content=b'paid'))
        waiting = stage(client, owner, [b'{}'])
        successor = h.session(owner)
        h.make_writer(successor)
        job = f'{recaps.PREFIX}/{uid()}'

        async def check():
            response = []

            async def receive():
                pytest.fail('the old phone (no longer the writer) had its upload body read')

            async def send(message):
                response.append(message)

            scope = {'type': 'http', 'method': 'PUT', 'path': job, 'scheme': 'https', 'query_string': b'',
                     'headers': [(k.lower().encode(), v.encode()) for k, v in headers(owner).items()]}
            await h.app(scope, receive, send)
            assert response[0]['status'] == 409

        asyncio.run(check())
        assert client.get(paid, headers=headers(successor)).json()['job']['state'] == 'ready'
        waiting_receipt = client.get(waiting, headers=headers(successor)).json()['job']
        assert waiting_receipt['state'] == 'cancelled'
        assert waiting_receipt['writer_changed_before_send'] is True
        assert waiting_receipt['cancelled_before_send'] is True
        assert client.post(paid + '/ack', headers=headers(successor)).json()['job']['state'] == 'applied'
        # After a phone switch, the real worker processes the new writer's work without a config change.
        fresh = stage(client, successor, [b'{}'], identity(77))
        assert run(h, lambda _: httpx.Response(200, content=b'new phone'))
        assert client.get(fresh, headers=headers(successor)).json()['job']['state'] == 'ready'


def test_the_worker_sends_for_any_account_when_every_account_is_admitted(tmp_path):
    h = harness(tmp_path, first_recap_pilot_account='*', first_recap_dispatch_enabled=True)
    person = h.account()
    with h.client() as client:
        assert client.get(recaps.PREFIX + '/pilot', headers=headers(person)).json()['enabled'] is True
        job = stage(client, person, [b'{}'])
        assert run(h, lambda _: httpx.Response(200, content=b'sent'))
        assert client.get(job, headers=headers(person)).json()['job']['state'] == 'ready'
