"""Drive the recap HTTP endpoints and durable worker with a fake provider."""
import base64
import json
from dataclasses import replace

import httpx
import pytest

from processing_helpers import headers, uid
from recap_server import db
from recap_server.processing import first_recap_requests as requests
from recap_server.processing import first_recap_worker as worker
from recap_server.processing import first_recaps as recaps
from test_first_recap_jobs import identity, pilot_harness, submit
from test_first_recap_requests import complete_upload, envelope, upload
from test_first_recap_worker import run, stage


def test_large_photo_upload_can_resume_under_the_same_job_id(tmp_path):
    h, owner = pilot_harness(tmp_path)
    reference, job = identity(), uid()
    photos = [base64.b64encode(bytes([i]) * (256 * 1024)).decode() for i in range(9)]
    bodies = [b'{"transcript":"first section"}', json.dumps({'photos': photos, 'transcript': 'final section'}).encode()]
    assert len(bodies[1]) > 2 * 1024 * 1024
    calls = []

    def provider(request):
        calls.append(request.content)
        return httpx.Response(200, content=b'{}')

    with h.client() as client:
        assert submit(client, owner, job, reference).status_code == 200
        assert upload(client, owner, job, 1, envelope(body=bodies[0])).status_code == 200
        truncated = envelope(body=bodies[1])[:1024 * 1024]
        path = f'{recaps.PREFIX}/{job}/requests/2'

        def interrupted():
            yield truncated
            raise httpx.ReadError('connection lost before the part committed')

        assert not client.put(path, content=interrupted(), headers=headers(owner)).is_success
        assert complete_upload(client, owner, job, 2).status_code == 409
        assert not run(h, provider)
        assert calls == []

    with h.client() as client:
        assert submit(client, owner, job, reference).status_code == 200
        for part, body in enumerate(bodies, 1):
            assert upload(client, owner, job, part, envelope(body=body)).status_code == 200
        assert complete_upload(client, owner, job, 2).status_code == 200
        assert run(h, provider)
        assert run(h, provider)
        assert not run(h, provider)
        assert calls == bodies
        result = f'{recaps.PREFIX}/{job}'
        assert client.get(result + '/result', headers=headers(owner)).json() == {'parts': 2}
        assert client.post(result + '/ack', headers=headers(owner)).status_code == 200
        assert client.get(result, headers=headers(owner)).json()['job']['state'] == 'applied'
        assert client.get(result + '/result/2', headers=headers(owner)).status_code == 404


def test_timed_out_provider_send_expires_without_repeating_the_call(tmp_path):
    h, owner = pilot_harness(tmp_path)
    calls = []

    def provider(request):
        calls.append(request.content)
        raise httpx.ReadTimeout('provider may have accepted the call')

    with h.client() as client:
        job = stage(client, owner, [b'{"input":"final transcript"}'])
        assert run(h, provider)
        assert client.get(job, headers=headers(owner)).json()['job']['state'] == 'uncertain'
        assert not run(h, provider)
        h.clock.advance(recaps.RECONCILE_MS + recaps.LEASE_MS + 1)
        recaps.maintain(h.config, h.clock.now_ms(), startup=True)
        assert not run(h, provider)
        status = client.get(job, headers=headers(owner)).json()['job']
        assert status['state'] == 'cancelled'
        assert status['resolution'] == 'send_unconfirmed'
        assert status['cancelled_before_send'] is not True
        assert client.get(job + '/result/1', headers=headers(owner)).status_code == 404
        assert calls == [b'{"input":"final transcript"}']


@pytest.mark.parametrize('status', [400, 429])
def test_provider_refusal_is_a_terminal_reply_and_ack_is_idempotent(tmp_path, status):
    h, owner = pilot_harness(tmp_path)
    calls = []

    def provider(request):
        calls.append(request.content)
        return httpx.Response(status, content=b'{}', headers={'retry-after': '30'})

    with h.client() as client:
        body = b'{"input":"final transcript"}'
        job = stage(client, owner, [body])
        assert run(h, provider)
        result = client.get(job + '/result/1', headers=headers(owner)).json()
        assert result['status'] == status
        assert client.post(job + '/ack', headers=headers(owner)).status_code == 200
        assert client.post(job + '/ack', headers=headers(owner)).status_code == 200
        assert client.get(job, headers=headers(owner)).json()['job']['state'] == 'applied'
        assert client.get(job + '/result/1', headers=headers(owner)).status_code == 404
        assert not run(h, provider)
        assert calls == [body]


def test_expired_unsealed_job_can_finish_after_reuploading_parts(tmp_path):
    h, owner = pilot_harness(tmp_path)
    job = uid()
    with h.client() as client:
        assert submit(client, owner, job, identity()).status_code == 200
        assert upload(client, owner, job, 1, envelope()).status_code == 200
        # The phone has journaled seal intent but the complete POST has never reached the API.
        h.clock.advance(requests.DRAFT_AGE_MS + 1)
        requests.maintain(h.config, h.clock.now_ms())
        assert complete_upload(client, owner, job, 1).status_code == 409
        assert upload(client, owner, job, 1, envelope()).status_code == 200
        assert complete_upload(client, owner, job, 1).status_code == 200


def test_stopping_pilot_rejects_new_work_but_leaves_paid_replies_collectable(tmp_path):
    h, owner = pilot_harness(tmp_path)
    calls = []

    def provider(request):
        calls.append(request.content)
        return httpx.Response(200, content=b'{}')

    with h.client() as client:
        paid = stage(client, owner, [b'{"input":"paid transcript"}'])
        assert run(h, provider)
        unpaid = stage(client, owner, [b'{"input":"unpaid transcript"}'])
        object.__setattr__(h.config, 'first_recap_dispatch_enabled', False)

        assert client.get(f'{recaps.PREFIX}/pilot', headers=headers(owner)).json()['enabled'] is False
        assert submit(client, owner, uid(), identity()).status_code == 503
        assert not run(h, provider)
        assert client.get(paid + '/result/1', headers=headers(owner)).status_code == 200
        for _ in range(2):
            assert client.post(paid + '/ack', headers=headers(owner)).status_code == 200
        assert client.get(paid, headers=headers(owner)).json()['job']['state'] == 'applied'
        cancelled = client.delete(unpaid, headers=headers(owner)).json()['job']
        assert cancelled['state'] == 'cancelled' and cancelled['cancelled_before_send'] is True
        assert calls == [b'{"input":"paid transcript"}']


def test_conflicting_id_cancellation_does_not_prove_the_original_job_was_unsent(tmp_path):
    h, owner = pilot_harness(tmp_path)
    calls = []

    def provider(request):
        calls.append(request.content)
        return httpx.Response(200, content=b'{}')

    with h.client() as client:
        reference = identity()
        original = stage(client, owner, [b'{"input":"already paid"}'], reference)
        assert run(h, provider)
        replacement = uid()
        assert submit(client, owner, replacement, reference).status_code == 409
        cancelled = client.delete(f'{recaps.PREFIX}/{replacement}', headers=headers(owner)).json()['job']
        assert cancelled['job_id'] == replacement
        assert cancelled['cancelled_before_send'] is True
        assert client.get(original, headers=headers(owner)).json()['job']['state'] == 'ready'
        assert client.post(original + '/ack', headers=headers(owner)).status_code == 200
        assert not run(h, provider)
        assert calls == [b'{"input":"already paid"}']


def test_a_worker_with_old_configuration_cannot_send_after_api_pilot_stops(tmp_path):
    h, owner = pilot_harness(tmp_path)
    calls = []

    def provider(request):
        calls.append(request.content)
        return httpx.Response(200, content=b'{}')

    with h.client() as client:
        job = stage(client, owner, [b'{"input":"unsent transcript"}'])
        worker_config = replace(h.config)
        object.__setattr__(h.config, 'first_recap_dispatch_enabled', False)
        assert client.get(f'{recaps.PREFIX}/pilot', headers=headers(owner)).json()['enabled'] is False

        with requests.provider_client(None, transport=httpx.MockTransport(provider)) as fake:
            worker.run_one(worker_config, h.clock, fake, h.app.state.context.capacity)
        stopped = client.delete(job, headers=headers(owner)).json()['job']
        assert calls == [], 'The API told the phone that pilot spending had stopped'
        assert stopped['state'] == 'cancelled' and stopped['cancelled_before_send'] is True



def _fake_provider(calls):
    def provider(request):
        calls.append(request.content)
        return httpx.Response(200, content=b'{}')
    return provider


def _switch_off(h, client, owner):
    object.__setattr__(h.config, 'first_recap_dispatch_enabled', False)
    return _pilot(client, owner)


def _pilot(client, owner):
    answer = client.get(f'{recaps.PREFIX}/pilot', headers=headers(owner)).json()
    return {'enabled': answer['enabled'], 'draining': answer['draining']}


@pytest.mark.parametrize('phone_cancels', [False, True])
def test_off_before_the_send_claim_means_nothing_is_sent(tmp_path, phone_cancels):
    # #944 re-review: off (and the phone's cancel) after the job is claimed but before the atomic send claim.
    h, owner = pilot_harness(tmp_path)
    calls = []
    with h.client() as client:
        job = stage(client, owner, [b'{"input":"claimed, not sent"}'])

        def at(point):
            if point == 'claimed':
                assert _switch_off(h, client, owner) == {'enabled': False, 'draining': False}
                if phone_cancels:
                    assert client.delete(job, headers=headers(owner)).json()['job']['cancelled_before_send'] is True

        worker_config = replace(h.config)
        with requests.provider_client(None, transport=httpx.MockTransport(_fake_provider(calls))) as fake:
            worker.run_one(worker_config, h.clock, fake, h.app.state.context.capacity, checkpoint=at)
        assert calls == []
        stopped = client.delete(job, headers=headers(owner)).json()['job']
        assert stopped['state'] == 'cancelled' and stopped['cancelled_before_send'] is True


def test_a_send_claimed_before_off_is_in_flight_drains_and_is_collected_once(tmp_path):
    # Off after the atomic send claim: that call is in flight. The pilot answer says draining until it resolves,
    # the phone's cancel can't undo it, and its paid reply is collected and applied once.
    h, owner = pilot_harness(tmp_path)
    calls = []
    seen = []
    with h.client() as client:
        job = stage(client, owner, [b'{"input":"in flight when off was pressed"}'])

        def at(point):
            if point == 'send_started':
                seen.append(_switch_off(h, client, owner))
                assert client.delete(job, headers=headers(owner)).json()['job']['state'] == 'sending'

        worker_config = replace(h.config)
        with requests.provider_client(None, transport=httpx.MockTransport(_fake_provider(calls))) as fake:
            worker.run_one(worker_config, h.clock, fake, h.app.state.context.capacity, checkpoint=at)
        assert seen == [{'enabled': False, 'draining': True}]
        assert len(calls) == 1
        assert _pilot(client, owner) == {'enabled': False, 'draining': False}
        assert client.get(job, headers=headers(owner)).json()['job']['state'] == 'ready'
        assert client.get(job + '/result/1', headers=headers(owner)).status_code == 200
        assert client.post(job + '/ack', headers=headers(owner)).status_code == 200
        with requests.provider_client(None, transport=httpx.MockTransport(_fake_provider(calls))) as fake:
            assert not worker.run_one(worker_config, h.clock, fake, h.app.state.context.capacity)
        assert len(calls) == 1


def test_a_worker_that_stalls_past_its_send_claim_deadline_never_sends(tmp_path):
    # #944 re-reviews: a worker suspended after claiming resumes after off, past its claim's deadline. The deadline is
    # the database's (`lease_until`), so draining is already false and no call starts.
    h, owner = pilot_harness(tmp_path)
    calls = []
    seen = []
    with h.client() as client:
        job = stage(client, owner, [b'{"input":"stalled after claim"}'])

        def at(point):
            if point == 'send_started':
                _switch_off(h, client, owner)
                h.clock.advance(recaps.LEASE_MS - worker.SEND_MARGIN_MS)
                seen.append(_pilot(client, owner))

        worker_config = replace(h.config)
        with requests.provider_client(None, transport=httpx.MockTransport(_fake_provider(calls))) as fake:
            worker.run_one(worker_config, h.clock, fake, h.app.state.context.capacity, checkpoint=at)
        assert seen == [{'enabled': False, 'draining': True}]
        assert calls == []
        stopped = client.delete(job, headers=headers(owner)).json()['job']
        assert stopped['state'] == 'cancelled' and stopped['cancelled_before_send'] is True


PICTURE_BODIES = {
    'anthropic': {'messages': [{'role': 'user', 'content': [
        {'type': 'image', 'source': {'type': 'base64', 'media_type': 'image/jpeg', 'data': 'AAAA'}},
        {'type': 'text', 'text': 'transcript'}]}]},
    'anthropic_batch': {'requests': [{'custom_id': 'r1', 'params': {'messages': [{'role': 'user', 'content': [
        {'type': 'image', 'source': {'type': 'base64', 'media_type': 'image/jpeg', 'data': 'AAAA'}}]}]}}]},
    'openai_chat': {'messages': [{'role': 'user', 'content': [
        {'type': 'image_url', 'image_url': {'url': 'data:image/jpeg;base64,AAAA'}}]}]},
    'openai_responses': {'input': [{'role': 'user', 'content': [{'type': 'input_image', 'image_url': 'x'}]}]},
    'google': {'contents': [{'parts': [{'inline_data': {'mime_type': 'image/jpeg', 'data': 'AAAA'}}]}]},
    'google_camel': {'contents': [{'parts': [{'inlineData': {'mimeType': 'image/jpeg', 'data': 'AAAA'}}]}]},
    'data_uri': {'input': 'data:image/png;base64,AAAA'},
    # Codex round 6: an Anthropic document block carrying an image-only PDF.
    'anthropic_document': {'messages': [{'role': 'user', 'content': [
        {'type': 'document', 'source': {'type': 'base64', 'media_type': 'application/pdf', 'data': 'JVBERi0='}},
        {'type': 'text', 'text': 'transcript'}]}]},
    'anthropic_tool_result': {'messages': [{'role': 'user', 'content': [
        {'type': 'tool_result', 'tool_use_id': 't', 'content': 'x'}]}]},
    'batch_member_document': {'requests': [{'custom_id': 'r1', 'params': {'messages': [{'role': 'user', 'content': [
        {'type': 'document', 'source': {'type': 'url', 'url': 'https://example.invalid/a.pdf'}}]}]}}]},
    'responses_input_file': {'input': [{'role': 'user', 'content': [{'type': 'input_file', 'file_id': 'f'}]}]},
    'chat_extra_message_field': {'messages': [{'role': 'user', 'content': 'transcript', 'audio': {'id': 'a'}}]},
}

# The text shapes the app writes for each provider (Core/Processing/*Provider.swift, ProviderAdapters.swift).
APP_BODIES = {
    'anthropic': {'model': 'm', 'max_tokens': 10, 'system': [{'type': 'text', 'text': 'prompt', 'cache_control': {'type': 'ephemeral'}}],
                  'messages': [{'role': 'user', 'content': 'transcript'}],
                  'output_config': {'format': {'type': 'json_schema', 'schema': {'type': ['object', 'null'], 'properties': {
                      'source': {'type': 'string'}, 'image': {'type': 'string'}}}}}},
    'anthropic_batch': {'requests': [{'custom_id': 'r1', 'params': {'model': 'm', 'messages': [{'role': 'user', 'content': 'transcript'}]}}]},
    'chat': {'model': 'm', 'messages': [{'role': 'system', 'content': 'prompt'}, {'role': 'user', 'content': 'transcript'}], 'stream': False},
    'responses': {'model': 'm', 'instructions': 'prompt', 'store': False,
                  'input': [{'role': 'user', 'content': [{'type': 'input_text', 'text': 'transcript'}]}]},
}


@pytest.mark.parametrize('kind', sorted(PICTURE_BODIES))
def test_the_server_refuses_any_part_carrying_a_picture_whatever_sent_it(tmp_path, kind):
    h, owner = pilot_harness(tmp_path)
    job = uid()
    body = json.dumps(PICTURE_BODIES[kind]).encode()
    with h.client() as client:
        assert submit(client, owner, job, identity()).status_code == 200
        refused = upload(client, owner, job, 1, envelope(body=body))
        assert refused.status_code == 422
        assert refused.json()['error'] == 'text-only'
        assert complete_upload(client, owner, job, 1).status_code == 409
        # The same handoff goes through once it carries only its transcript.
        assert upload(client, owner, job, 1, envelope(body=b'{"input":"transcript only"}')).status_code == 200
        assert complete_upload(client, owner, job, 1).status_code == 200


@pytest.mark.parametrize('kind', sorted(APP_BODIES))
def test_the_apps_own_text_requests_are_accepted(kind):
    assert requests.transcript_only(json.dumps(APP_BODIES[kind]).encode())


def test_a_transcript_mentioning_images_is_not_mistaken_for_a_picture():
    assert requests.transcript_only(json.dumps(
        {'messages': [{'role': 'user', 'content': 'we talked about the image and type: "image" in data:image/ docs'}]}).encode())
    assert requests.transcript_only(b'{"input":"plain transcript"}')


@pytest.mark.parametrize('body', [b'not json', b'{"messages": [', b'[]', b'"text"', b'\xff\xfe', b'[' * 100_000 + b']' * 100_000,
                                  b'{"messages": [{"role": "user", "content": {"type": ["text"]}}]}',
                                  # Codex round 7: an image in the first of two same-named keys.
                                  b'{"messages": [{"role": "user", "content": [{"type": "image", "source": {}}]}], '
                                  b'"messages": [{"role": "user", "content": "text"}]}',
                                  b'{"messages": [{"role": "user", "role": "user", "content": "text"}]}'])
def test_unreadable_or_odd_bodies_are_refused_without_raising(body):
    assert requests.transcript_only(body) is False


def test_a_picture_stored_before_the_refusal_is_cancelled_before_any_send(tmp_path, monkeypatch):
    h, owner = pilot_harness(tmp_path)
    calls = []

    def provider(request):
        calls.append(request.content)
        return httpx.Response(200, content=b'{}')

    with h.client() as client:
        # An older server stored this part before pictures were refused at the door.
        with monkeypatch.context() as patch:
            patch.setattr(requests, 'transcript_only', lambda body: True)
            job = stage(client, owner, [json.dumps(PICTURE_BODIES['anthropic']).encode()])
        assert run(h, provider)
        assert calls == []
        state = client.get(job, headers=headers(owner)).json()['job']
        assert state['state'] == 'cancelled'
        assert state['cancelled_before_send'] is True
        assert not run(h, provider)
        assert calls == []
