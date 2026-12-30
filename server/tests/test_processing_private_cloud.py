"""Must-pass (privacy): audio the phone marked "No cloud AI" never reaches a cloud transcriber.

The phone sends its private ranges with every upload (`private` in the begin manifest, either level). With cloud
transcripts on (`cloud_asr.CloudSpeech`, Grok through OpenRouter), a span that touches one of them is heard by the
local model only. Everything here is the real path (the phone's API, the store, `worker.ModuleBackend`, the job
runner, `asr.transcribe`, `CloudSpeech`) except the local models and the provider, which are fakes; nothing leaves the
machine.
"""

import functools
import struct

import pytest

from processing_helpers import T_START, begin, headers, manifest, uid, upload
from recap_server.processing import asr, cloud_asr, worker
from test_processing_end_to_end import LIBRARY_A, World, capture

FRAMES = 2_000  # 40 s: two of the phone's spans, [0 s, 30 s) and [30 s, 40 s)
SPAN = 1_500 * 320  # samples in the first span


class Provider:
    """The cloud transcriber as `CloudSpeech` sees it: records the length of every span it is sent."""

    def __init__(self):
        self.sent = []

    def transcribe(self, audio, seconds):
        self.sent.append(len(audio))
        return cloud_asr.Reply('Hello there.', None, 0.0)

    def forget_key(self):
        pass


@pytest.fixture(autouse=True)
def fresh_process():
    cloud_asr.reset()
    yield
    cloud_asr.reset()


@pytest.fixture
def world(tmp_path):
    w = World(tmp_path, None)
    with w.h.client() as client:
        w.client = client
        yield w


def run_with_cloud(world, provider, private, *, again=None, again_field='private'):
    """`again`: the same bytes sent once more first (contract 1.4 rule 2, a duplicate), with these private ranges and
    `process` on; the first upload then asks for no processing."""
    a = world.h.account()
    assert world.client.put('/v1/processing/settings', json={'mode': 'server_only', 'library_id': LIBRARY_A},
                            headers=headers(a)).status_code == 200
    segment = uid()
    data = capture(frames=FRAMES)
    upload(world.client, a, segment, data, end_ms=T_START + FRAMES * 20, library_id=LIBRARY_A, private=private,
           process=again is None)
    if again is not None:
        meta = manifest(data, start_ms=struct.unpack_from('<Q', data, 11)[0], end_ms=T_START + FRAMES * 20, library_id=LIBRARY_A, process=True,
                        **{again_field: again})
        answer = begin(world.client, a, segment, meta)
        assert answer.status_code == 200 and answer.json()['upload']['state'] == 'duplicate', answer.text
    local = world.models.speech()

    def load():
        return cloud_asr.CloudSpeech(local(), cloud_asr.Settings(), client=provider, prepare=lambda s: s.tobytes())

    runner = worker.JobRunner(world.h.config.database_path, world.backend, world.h.clock, speech_loader=load,
                              voice_loader=world.models.voices(),
                              namer=functools.partial(worker.default_namer, config=world.h.config))
    assert runner.run_one() == 'done'
    return a, segment


def test_without_private_ranges_every_span_goes_to_the_cloud(world):
    provider = Provider()
    run_with_cloud(world, provider, [])
    assert provider.sent == [SPAN * 2, (FRAMES - 1_500) * 320 * 2]


@pytest.mark.parametrize('level', ['noCloudAI', 'noCloudAIOrClaude'])
def test_a_span_touching_a_private_range_never_reaches_the_cloud(world, level):
    provider = Provider()
    private = [{'start_ms': T_START + 35_000, 'end_ms': T_START + 36_000, 'level': level}]
    a, segment = run_with_cloud(world, provider, private)
    assert provider.sent == [SPAN * 2], 'only the first span (all before the private range) was sent'


def test_a_wholly_private_segment_sends_nothing_and_still_gets_local_words(world):
    provider = Provider()
    private = [{'start_ms': T_START - 1_000, 'end_ms': T_START + FRAMES * 20 + 1_000, 'level': 'noCloudAI'}]
    a, segment = run_with_cloud(world, provider, private)
    assert provider.sent == []
    [job] = [j for j in world.feed(a).values() if j['state'] == 'done']
    body = world.get(a, f"/jobs/{job['job_id']}/result").json()
    assert [p['text'] for p in body['pieces']] == ['Hello there.', 'Hello there.'], 'the local model heard both spans'


@pytest.mark.parametrize('field', ['private', 'forgotten'])
def test_a_duplicate_upload_keeps_its_new_private_ranges_before_the_job_runs(world, field):
    """The phone recomputes its ranges on every prepare; a re-upload or a promotion of unchanged bytes must not run
    the job on the first upload's (here empty) private set. A forgotten range is never sent to the cloud either."""
    provider = Provider()
    ranges = [{'start_ms': T_START + 35_000, 'end_ms': T_START + 36_000, 'level': 'noCloudAI'}]
    if field == 'forgotten':
        ranges = [{'start_ms': r['start_ms'], 'end_ms': r['end_ms']} for r in ranges]
    run_with_cloud(world, provider, [], again=ranges, again_field=field)
    assert provider.sent == [SPAN * 2], 'only the first span (all before the new range) was sent'


def running_then_duplicate(world, private, again):
    """A segment whose process job is `running` (read its private set already), then the same bytes again."""
    from recap_server import db
    a = world.h.account()
    assert world.client.put('/v1/processing/settings', json={'mode': 'server_only', 'library_id': LIBRARY_A},
                            headers=headers(a)).status_code == 200
    segment = uid()
    data = capture(frames=FRAMES)
    start = struct.unpack_from('<Q', data, 11)[0]
    upload(world.client, a, segment, data, end_ms=T_START + FRAMES * 20, library_id=LIBRARY_A, private=private)
    with db.transaction(world.h.config.database_path) as conn:
        [old] = [r[0] for r in conn.execute("UPDATE processing_job SET state = 'running' WHERE account_id = ? "
                                             'AND segment_uid = ? RETURNING job_id', (a.account_id, segment))]
    meta = manifest(data, start_ms=start, end_ms=T_START + FRAMES * 20, library_id=LIBRARY_A, private=again)
    answer = begin(world.client, a, segment, meta)
    assert answer.status_code == 200 and answer.json()['upload']['state'] == 'duplicate', answer.text
    with db.transaction(world.h.config.database_path) as conn:
        jobs = dict(conn.execute('SELECT job_id, state FROM processing_job WHERE account_id = ? AND segment_uid = ?',
                                 (a.account_id, segment)).fetchall())
    return old, jobs


def test_a_duplicate_that_widens_the_private_set_remakes_a_running_job(world):
    """The running job read the smaller set: it is cancelled (its runner is stopped at the next heartbeat) and a new
    one runs with every range, so the newly private audio never reaches the cloud."""
    private = [{'start_ms': T_START + 35_000, 'end_ms': T_START + 36_000, 'level': 'noCloudAI'}]
    old, jobs = running_then_duplicate(world, [], private)
    assert jobs.pop(old) == 'cancelled'
    assert list(jobs.values()) == ['queued'], 'one fresh job'
    provider = Provider()
    local = world.models.speech()
    runner = worker.JobRunner(world.h.config.database_path, world.backend, world.h.clock,
                              speech_loader=lambda: cloud_asr.CloudSpeech(local(), cloud_asr.Settings(),
                                                                          client=provider,
                                                                          prepare=lambda s: s.tobytes()),
                              voice_loader=world.models.voices(),
                              namer=functools.partial(worker.default_namer, config=world.h.config))
    assert runner.run_one() == 'done'
    assert provider.sent == [SPAN * 2], 'only the first span (all before the new range) was sent'


def test_a_duplicate_that_adds_nothing_leaves_a_running_job_alone(world):
    private = [{'start_ms': T_START + 35_000, 'end_ms': T_START + 36_000, 'level': 'noCloudAI'}]
    old, jobs = running_then_duplicate(world, private, private)
    assert jobs == {old: 'running'}


def test_a_duplicate_upload_never_shrinks_the_private_ranges(world):
    provider = Provider()
    private = [{'start_ms': T_START + 35_000, 'end_ms': T_START + 36_000, 'level': 'noCloudAI'}]
    run_with_cloud(world, provider, private, again=[])
    assert provider.sent == [SPAN * 2], 'the first upload\'s private range still holds'


def test_the_private_ranges_reach_the_worker_through_the_store(world):
    a = world.h.account()
    segment = uid()
    private = [{'start_ms': T_START + 1_000, 'end_ms': T_START + 2_000, 'level': 'noCloudAI'}]
    upload(world.client, a, segment, capture(), end_ms=T_START + 15_000, private=private)
    from recap_server import db
    with db.transaction(world.h.config.database_path) as conn:
        key = world.backend.account_key(conn, a.account_id)
        generation = conn.execute('SELECT generation FROM processing_segment WHERE account_id = ? AND segment_uid = ?',
                                  (a.account_id, segment)).fetchone()[0]
        got = world.backend.segment_input(conn, key, a.account_id, segment, generation)
    assert got.private == [(T_START + 1_000, T_START + 2_000)]


def test_a_span_touches_a_private_range_even_inside_a_joined_clock_gap():
    walls = [i * 20 for i in range(100)] + [99 * 20 + 1_500 + i * 20 for i in range(100)]
    [(a, b)] = list(asr.spans(walls))
    assert asr.touches(walls, a, b, [(2_500, 3_000)]), 'a gap of up to 2 s is inside the span the cloud would hear'
    assert not asr.touches(walls, a, b, [(10_000, 11_000)])
    assert not asr.touches(walls, a, b, [])
