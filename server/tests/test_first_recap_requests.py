"""Test unchanged provider wire requests and ephemeral credentials with synthetic replies only."""
import asyncio
import base64
import json
import struct
from pathlib import Path

import httpx
import pytest

from processing_helpers import headers, uid
from recap_server import db
from recap_server.processing import first_recap_requests as requests
from recap_server.processing import first_recaps as recaps
from recap_server.processing.store import Store
from test_first_recap_jobs import finish, identity, pilot_harness, start, submit

FAKE_KEY = 'fixture-provider-key'
WIRE_FIXTURES = json.loads((Path(__file__).resolve().parents[2] / 'Tests/Fixtures/first-recap-envelope.json').read_text())


@pytest.fixture
def env(tmp_path):
    h, owner = pilot_harness(tmp_path)
    with h.client() as client:
        yield h, client, owner


def envelope(provider='anthropic', *, body=b'{}', key=FAKE_KEY, endpoint=None):
    headers = {'Content-Type': 'application/json'}
    if provider == 'anthropic':
        headers.update({'x-api-key': key, 'anthropic-version': '2026-10-21',
                        'anthropic-beta': 'server-side-fallback-2026-07-01'})
    else:
        headers['Authorization'] = f'Bearer {key}'
    metadata = json.dumps({'provider': provider, 'endpoint': endpoint or requests.ENDPOINTS[provider],
                           'account': 'phone-account-a', 'headers': headers}).encode()
    return struct.pack('>I', len(metadata)) + metadata + body


def upload(client, owner, job, part, data):
    return client.put(f'{recaps.PREFIX}/{job}/requests/{part}', content=data, headers=headers(owner))


def complete_upload(client, owner, job, parts):
    return client.post(f'{recaps.PREFIX}/{job}/requests/complete', json={'parts': parts}, headers=headers(owner))


def claim(h):
    with db.transaction(h.config.database_path) as conn:
        return recaps.claim(conn, h.clock.now_ms(), require_requests=True)


def load(h, work, part):
    conn = h.connect()
    try:
        return requests.load(conn, h.config, *work, part, h.clock.now_ms())
    finally:
        conn.close()


@pytest.mark.parametrize('fixture', WIRE_FIXTURES, ids=lambda fixture: fixture['provider'])
def test_provider_receives_the_exact_body_endpoint_and_phone_key(fixture):
    body = base64.b64decode(fixture['body'])
    prepared = requests.parse(base64.b64decode(fixture['envelope']))
    assert prepared.provider == fixture['provider']
    assert prepared.endpoint == fixture['endpoint']
    assert prepared.account == fixture['account']
    assert prepared.headers == fixture['headers']
    assert prepared.body == body
    sent = []

    def fake(request):
        sent.append(request)
        assert request.content == body
        assert str(request.url) == fixture['endpoint'] and request.method == 'POST'
        for name, value in fixture['headers'].items():
            assert request.headers[name] == value
        return httpx.Response(200, content=b'fake reply', headers={'retry-after': '8'})

    with requests.provider_client(None, transport=httpx.MockTransport(fake)) as client:
        reply = requests.send(client, prepared)
    assert len(sent) == 1
    assert reply.body == b'fake reply' and reply.headers.get('X-Recap-Account') == fixture['account']
    assert reply.headers['retry-after'] == '8'


def test_redirect_and_uncertain_send_never_follow_or_retry():
    sent = []

    def redirect(request):
        sent.append(request)
        return httpx.Response(302, headers={'location': 'https://api.openai.com/v1/responses'})

    body = requests.parse(envelope())
    with requests.provider_client(None, transport=httpx.MockTransport(redirect)) as client:
        assert requests.send(client, body).status == 302
    assert len(sent) == 1

    def interrupted(request):
        sent.append(request)
        raise httpx.ReadTimeout('test exception must not escape')

    with requests.provider_client(None, transport=httpx.MockTransport(interrupted)) as client:
        with pytest.raises(requests.SendUnconfirmed) as error:
            requests.send(client, body)
    assert not str(error.value)
    assert len(sent) == 2


def test_bare_egress_and_provider_endpoint_mismatch_are_refused(env):
    _, client, owner = env
    with pytest.raises(ValueError):
        requests.provider_client(None)
    job = uid()
    assert submit(client, owner, job, identity()).status_code == 200
    mismatch = envelope(endpoint=requests.ENDPOINTS['openai'])
    assert upload(client, owner, job, 1, mismatch).json() == {'error': 'invalid', 'fields': ['endpoint']}


def test_rejected_uploads_never_read_the_body(env):
    h, client, owner = env
    viewer, other = h.session(owner), h.account()
    job, retired = uid(), uid()
    for job_id, conversation in ((job, 17), (retired, 18)):
        assert submit(client, owner, job_id, identity(conversation)).status_code == 200
    assert client.delete(f'{recaps.PREFIX}/{retired}', headers=headers(owner)).status_code == 200

    async def check(job_id, request_headers, expected_status):
        path = f'{recaps.PREFIX}/{job_id}/requests/1'
        scope = {'type': 'http', 'method': 'PUT', 'path': path, 'scheme': 'https', 'query_string': b'',
                 'headers': [(key.lower().encode(), value.encode()) for key, value in request_headers.items()]}
        response = []

        async def receive():
            pytest.fail('unauthorized or ineligible upload attempted to read its body')

        async def send(message):
            response.append(message)

        await h.app(scope, receive, send)
        assert response[0]['status'] == expected_status

    h.clock.advance(requests.MAX_QUEUE_AGE_MS)
    for job_id, request_headers, expected_status in (
        (job, {}, 401),
        (job, headers(viewer), 409),
        (job, headers(other), 403),
        (uid(), headers(owner), 404),
        (retired, headers(owner), 409),
        (job, headers(owner), 409),
    ):
        asyncio.run(check(job_id, request_headers, expected_status))


def test_large_transcript_body_is_sealed_and_exact_until_cancel(env):
    h, client, owner = env
    job = uid()
    assert submit(client, owner, job, identity()).status_code == 200
    image = b'{ "transcript": "' + b'a' * 1_100_000 + b'" }'
    raw = envelope(body=image)
    assert upload(client, owner, job, 1, raw).status_code == 200
    assert upload(client, owner, job, 1, raw).status_code == 200
    assert upload(client, owner, job, 1, envelope(body=image, key='rotated')).status_code == 409
    assert complete_upload(client, owner, job, 2).status_code == 409
    assert claim(h) is None
    assert complete_upload(client, owner, job, 1).status_code == 200
    assert complete_upload(client, owner, job, 1).status_code == 200
    work = claim(h)
    assert work[:2] == (owner.account_id, job)
    [path] = Store(h.config).files(owner.account_id)
    sealed = Store(h.config).read_token(owner.account_id, path)
    assert FAKE_KEY.encode() not in sealed and image[:80] not in sealed
    assert load(h, work, 1).body == image
    assert load(h, (*work[:2], uid()), 1) is None

    assert client.delete(f'{recaps.PREFIX}/{job}', headers=headers(owner)).status_code == 200
    assert load(h, work, 1) is None
    assert not Store(h.config).files(owner.account_id)


def test_finished_job_purges_multipart_keys_and_new_job_keeps_its_own_key(env):
    h, client, owner = env
    job = uid()
    assert submit(client, owner, job, identity()).status_code == 200
    for part in (1, 2):
        assert upload(client, owner, job, part, envelope()).status_code == 200
    assert complete_upload(client, owner, job, 2).status_code == 200
    work = claim(h)
    assert load(h, work, 2).headers['x-api-key'] == FAKE_KEY
    assert start(h, work) and finish(h, work)
    assert load(h, work, 2) is None
    requests.maintain(h.config, h.clock.now_ms())
    assert not Store(h.config).files(owner.account_id)

    new_job = uid()
    assert submit(client, owner, new_job, identity(18)).status_code == 200
    assert upload(client, owner, new_job, 1, envelope(key='fixture-new-key')).status_code == 200
    assert complete_upload(client, owner, new_job, 1).status_code == 200
    assert load(h, claim(h), 1).headers['x-api-key'] == 'fixture-new-key'


def test_abandoned_draft_cleans_its_key_and_can_receive_a_fresh_upload(env):
    h, client, owner = env
    job = uid()
    assert submit(client, owner, job, identity()).status_code == 200
    assert upload(client, owner, job, 1, envelope()).status_code == 200
    h.clock.advance(requests.DRAFT_AGE_MS + 1)
    requests.maintain(h.config, h.clock.now_ms())
    assert not Store(h.config).files(owner.account_id)
    assert claim(h) is None
    assert upload(client, owner, job, 1, envelope(key='fixture-new-key')).status_code == 200


def test_expired_claim_cannot_open_request(env):
    h, client, owner = env
    job = uid()
    assert submit(client, owner, job, identity()).status_code == 200
    assert upload(client, owner, job, 1, envelope()).status_code == 200
    assert complete_upload(client, owner, job, 1).status_code == 200
    work = claim(h)
    h.clock.advance(recaps.LEASE_MS)
    assert load(h, work, 1) is None
    assert load(h, claim(h), 1).headers['x-api-key'] == FAKE_KEY


@pytest.mark.parametrize('claimed', [False, True])
def test_three_day_queue_expiry_cancels_work_and_purges_its_request(env, claimed):
    h, client, owner = env
    job = uid()
    assert submit(client, owner, job, identity()).status_code == 200
    assert upload(client, owner, job, 1, envelope()).status_code == 200
    assert complete_upload(client, owner, job, 1).status_code == 200
    h.clock.advance(requests.MAX_QUEUE_AGE_MS - 1)
    work = claim(h) if claimed else None
    recaps.maintain(h.config, h.clock.now_ms())
    assert Store(h.config).files(owner.account_id)
    h.clock.advance(1)
    if claimed:
        assert load(h, work, 1) is None
        assert not start(h, work)
        recaps.maintain(h.config, h.clock.now_ms())
    else:
        assert claim(h) is None  # A worker also retires expired work before claiming it.
    [status] = client.get(recaps.PREFIX, headers=headers(owner)).json()['jobs']
    assert status['state'] == 'cancelled' and status['resolution'] is None
    assert status['cancelled_before_send'] is True
    assert h.rows('SELECT count(*) FROM first_recap_request') == [(0,)]
    requests.maintain(h.config, h.clock.now_ms())
    assert not Store(h.config).files(owner.account_id)


class _Slow:
    """A body arriving in pieces against the test event loop's clock."""

    def __init__(self, pieces, gap):
        self.headers = {}
        self.pieces, self.gap = pieces, gap
        self.now = 0.0

    async def stream(self):
        for piece in self.pieces:
            self.now += self.gap
            # Let the real asyncio deadlines scheduled for this time cancel the read
            # before delivering the next piece. No wall-clock delay is required.
            await asyncio.sleep(0)
            await asyncio.sleep(0)
            yield piece

    async def read(self, seconds, *, idle_seconds=None):
        loop = asyncio.get_running_loop()
        real_time = loop.time
        loop.time = lambda: self.now
        try:
            return await requests.read_envelope(self, seconds, idle_seconds=idle_seconds)
        finally:
            loop.time = real_time


def test_a_part_that_keeps_arriving_may_outlast_a_small_body_deadline():
    pieces = [b'a' * 10] * 5
    body = asyncio.run(_Slow(pieces, 0.05).read(1.0, idle_seconds=0.2))
    assert body == b'a' * 50
    # The same pace overruns a whole-body deadline shorter than the send.
    with pytest.raises(requests.Failure) as refused:
        asyncio.run(_Slow(pieces, 0.05).read(0.1))
    assert refused.value.status == 408


def test_a_part_that_stalls_or_overruns_the_part_deadline_is_too_slow():
    with pytest.raises(requests.Failure) as stalled:
        asyncio.run(_Slow([b'a', b'b'], 0.3).read(5.0, idle_seconds=0.1))
    assert stalled.value.status == 408
    with pytest.raises(requests.Failure) as overran:
        asyncio.run(_Slow([b'a'] * 10, 0.05).read(0.2, idle_seconds=1.0))
    assert overran.value.status == 408

