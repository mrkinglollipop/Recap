"""Synthetic first-recap scenarios through the real API and worker, with a stand-in provider.

Cover late audio before and after a send, a large transcript without photo uploads, and the dispatch switch. The
phone's protocol is submit, PUT parts, seal, collect, ACK, and DELETE for replaced work. The checks cover the requested
generation being applied once, no jobs left waiting, and one provider call for each purchase.
"""
import base64
import json
import struct
from dataclasses import replace

import httpx

from processing_helpers import headers, uid
from recap_server import db
from recap_server.processing import first_recap_requests as requests
from recap_server.processing import first_recap_worker as worker
from recap_server.processing import first_recaps as recaps
from test_first_recap_jobs import pilot_harness, submit

KEY = 'Bearer fixture-openai-key'
OPEN = ('queued', 'claimed', 'sending', 'uncertain', 'ready')


def openai_body(transcript_bytes):
    content = [{'type': 'input_text', 'text': 'x' * transcript_bytes}]
    return json.dumps({'model': 'gpt-fixture', 'input': [{'role': 'user', 'content': content}]}).encode()


def frame(body, key=KEY):
    metadata = json.dumps({'provider': 'openai', 'endpoint': requests.ENDPOINTS['openai'], 'account': None,
                           'headers': {'Authorization': key, 'Content-Type': 'application/json'}}).encode()
    return struct.pack('>I', len(metadata)) + metadata + body


class Phone:
    """The phone's side of the protocol, one library."""

    def __init__(self, client, owner):
        self.client, self.owner, self.library = client, owner, uid()

    def path(self, job):
        return f'{recaps.PREFIX}/{job}'

    def lookup(self, job):
        return self.client.get(self.path(job), headers=headers(self.owner)).json()['job']

    def reserve(self, conversation, sha):
        job = uid()
        reference = {'library_id': self.library, 'conversation_id': conversation, 'input_sha256': sha}
        answer = submit(self.client, self.owner, job, reference)
        return job, answer.status_code

    def upload(self, job, bodies):
        for part, body in enumerate(bodies, 1):
            put = self.client.put(f'{self.path(job)}/requests/{part}', content=frame(body), headers=headers(self.owner))
            assert put.status_code == 200
        sealed = self.client.post(f'{self.path(job)}/requests/complete', json={'parts': len(bodies)}, headers=headers(self.owner))
        assert sealed.status_code == 200

    def collect(self, job):
        reply = self.client.get(f'{self.path(job)}/result/1', headers=headers(self.owner))
        assert reply.status_code == 200
        for _ in range(2):  # a lost ACK answer is replayed
            assert self.client.post(f'{self.path(job)}/ack', headers=headers(self.owner)).status_code == 200
        return base64.b64decode(reply.json()['body'])

    def cancel(self, job):
        return self.client.delete(self.path(job), headers=headers(self.owner)).json()['job']


def provider(calls):
    def fake(request):
        assert request.headers['authorization'] == KEY
        calls.append(len(request.content))
        return httpx.Response(200, content=json.dumps({'output': [{'type': 'message'}], 'n': len(calls)}).encode())
    return fake


def work(h, fake, config=None):
    with requests.provider_client(None, transport=httpx.MockTransport(fake)) as client:
        return worker.run_one(config or h.config, h.clock, client, h.app.state.context.capacity)


def drain(h, fake):
    while work(h, fake):
        pass


def open_jobs(h):
    with db.transaction(h.config.database_path) as conn:
        return conn.execute(f"SELECT count(*) FROM first_recap_job WHERE state IN ({','.join('?' * len(OPEN))})", OPEN).fetchone()[0]


def test_late_audio_after_the_first_recap_was_paid(tmp_path):
    h, owner = pilot_harness(tmp_path)
    calls = []
    with h.client() as client:
        phone = Phone(client, owner)
        first, status = phone.reserve(1701, 'a' * 64)
        assert status == 200
        phone.upload(first, [openai_body(18_400)])
        drain(h, provider(calls))
        assert phone.lookup(first)['state'] == 'ready'
        # Late audio arrives: the replacement waits until the paid reply is settled.
        second, status = phone.reserve(1701, 'b' * 64)
        assert status == 409
        assert phone.cancel(first)['state'] == 'ready'  # a paid reply is never cancelled away
        phone.collect(first)  # recorded against the old attempt, not published
        second, status = phone.reserve(1701, 'b' * 64)
        assert status == 200
        phone.upload(second, [openai_body(21_600)])
        drain(h, provider(calls))
        phone.collect(second)
        assert phone.lookup(first)['state'] == phone.lookup(second)['state'] == 'applied'
    assert len(calls) == 2  # one purchase per generation, nothing repeated
    assert open_jobs(h) == 0


def test_late_audio_before_the_first_recap_was_sent(tmp_path):
    h, owner = pilot_harness(tmp_path)
    calls = []
    with h.client() as client:
        phone = Phone(client, owner)
        first, _ = phone.reserve(1702, 'c' * 64)
        phone.upload(first, [openai_body(7_600)])
        cancelled = phone.cancel(first)
        assert cancelled['state'] == 'cancelled' and cancelled['cancelled_before_send'] is True
        second, status = phone.reserve(1702, 'd' * 64)
        assert status == 200
        phone.upload(second, [openai_body(12_800)])
        drain(h, provider(calls))
        phone.collect(second)
    assert len(calls) == 1
    assert open_jobs(h) == 0


def test_long_photo_conversation_is_written_from_its_transcript_and_bought_once(tmp_path):
    h, owner = pilot_harness(tmp_path)
    calls = []
    body = openai_body(87_200)
    with h.client() as client:
        phone = Phone(client, owner)
        job, _ = phone.reserve(1703, 'e' * 64)
        assert not work(h, provider(calls))  # nothing sealed yet, nothing can be claimed
        phone.upload(job, [body])
        drain(h, provider(calls))
        phone.collect(job)
        assert phone.lookup(job)['state'] == 'applied'
    assert calls == [len(body)]
    assert open_jobs(h) == 0


def test_switching_sends_off_mid_pilot_stops_an_old_worker_and_the_work_moves_back(tmp_path):
    h, owner = pilot_harness(tmp_path)
    calls = []
    with h.client() as client:
        phone = Phone(client, owner)
        job, _ = phone.reserve(1703, 'f' * 64)
        phone.upload(job, [openai_body(87_200)])
        old_worker = replace(h.config)
        object.__setattr__(h.config, 'first_recap_dispatch_enabled', False)
        assert client.get(f'{recaps.PREFIX}/pilot', headers=headers(owner)).json()['enabled'] is False
        assert not work(h, provider(calls), old_worker)
        stopped = phone.cancel(job)
        assert stopped['state'] == 'cancelled' and stopped['cancelled_before_send'] is True
    assert calls == []
    assert open_jobs(h) == 0
