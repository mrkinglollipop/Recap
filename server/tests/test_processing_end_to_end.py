"""Cloud stage 1 end to end: the phone's API, the store, the queue and the worker's job runner, for two accounts.

Everything is the real code (migration 024, `processing/keys.py`, `store.py`, `forget.py`, `queue.py`, `routes.py`,
`voices.py`, `voice_routes.py`, the worker's `JobRunner` through `ModuleBackend`, `tiering.py`, `deletion.py`) except
the two models, which are fakes with the worker's model interface, and the audio bucket, which is a dict. The audio is
real Opus (the known-speech fixture), decoded by the worker's own reader.

What it walks through, in order:
1. A and B each upload a segment (begin, chunks, complete); the worker claims each job, stores its result; the phone
   finds it in the job feed, fetches it and acks it. A's turns are named after A's own voice; B, whose audio is the
   same voice, is never named after A's voiceprint (B's library has only B's own voice).
2. A partial forget on A's segment: the audio is rewritten without the range, the result is filtered, and the only
   sample that made A's voiceprint distinctive goes with it, so A's next segment names nobody.
3. A whole-segment forget: A's segment, its jobs, results and files go.
4. Server only: a job that fails five times without an audio error waits in `retry_wait`, the phone asks for it
   again, and it finishes.
5. A lease: the phone's `lease-expired` release is refused while the worker's lease is live; a worker that died with
   the job running recovers it at its next start and finishes it; a job whose lease has expired is taken back by the
   phone, and the worker's late result is dropped.
6. Thirty days later the API maintenance pass moves both accounts' audio to the bucket; then A deletes the account. Every row, file
   and object of A goes; B's rows, files and objects are exactly what they were, and B's audio still reads back.

Throughout, the audio of a segment is never removed except by the owner's own deletions (steps 2, 3 and 6).
"""
import hashlib
import json
import uuid

import pytest

from processing_helpers import T_START, headers, uid, upload
from processing_helpers import harness as processing_harness
from recap_server import db, deletion
from recap_server.config import DAY_MS, MINUTE_MS
from recap_server.processing import audit, queue, routes, tiering, voices, wake, worker
from recap_server.processing import opuslog as o
from recap_server.processing import store as stores
from recap_server.processing import voice_quality as vq
from recap_server.processing.asr import Token
from recap_server.processing.result import DiarizationStamp, SttStamp
from test_processing_opuslog import PACKETS

FRAMES = 750  # 15 s of audio
LIBRARY_A, LIBRARY_B = str(uuid.uuid4()), str(uuid.uuid4())


def capture(start=T_START, frames=FRAMES):
    """A capture file of real Opus packets, 20 ms apart, as the pendant writes it."""
    records = [o.Record(start + i * 20, i, i, 1, o.SOURCE_LIVE, PACKETS[i % len(PACKETS)]) for i in range(frames)]
    return o.encode_file(start, records)


def vector(axis):
    v = [0.0] * 256
    v[axis] = 1.0
    return v


VOICE = vector(0)  # The one voice the fake model hears, in every account's audio.


class Models:
    """The worker's model interface (speech then voices, one at a time), with fixed answers."""

    def __init__(self):
        self.fail_speech = 0  # how many more speech runs raise

    def speech(self):
        models = self

        class Speech:
            stamp = SttStamp('recap-server', 'parakeet-tdt-0.6b-v2', 'int8', 'fake')

            def transcribe(self, samples):
                if models.fail_speech:
                    models.fail_speech -= 1
                    raise RuntimeError('the model blew up')
                return [Token(' Hello', 0.2, 0.6), Token(' there.', 0.6, 1.0)]

            def release(self):
                pass
        return Speech

    def voices(self):
        class Voices:
            stamp = DiarizationStamp('sherpa-onnx-offline', 'pyannote-segmentation-3.0',
                                     'wespeaker-resnet34-lm, phone front end v1 (FluidAudio 0.18.3 embedSpans)', 'fake')

            def turns(self, samples):
                return [('S1', 0.0, len(samples) / 16000)]

            def embeddings(self, samples, spans):
                return [list(VOICE) for _ in spans]

            def release(self):
                pass
        return Voices


class Bucket:
    """The audio bucket (`recap-audio`), in memory: what tiering and the worker's purge pass call."""

    def __init__(self):
        self.objects = {}

    def put(self, key, data):
        tiering._check_key(key)
        self.objects[key] = bytes(data)

    def get(self, key):
        tiering._check_key(key)
        return self.objects.get(key)

    def delete(self, key):
        tiering._check_key(key)
        self.objects.pop(key, None)


class World:
    def __init__(self, tmp_path, client, **overrides):
        self.h = processing_harness(tmp_path, **overrides)
        self.client = client
        self.models = Models()
        self.bucket = Bucket()
        self.backend = worker.ModuleBackend(self.h.config)

    def runner(self, **kwargs):
        """The networkless worker child as `_child_main` makes it: the real backend and the config's namer."""
        import functools
        config = self.h.config
        return worker.JobRunner(config.database_path, self.backend, self.h.clock,
                                speech_loader=self.models.speech(), voice_loader=self.models.voices(),
                                namer=functools.partial(worker.default_namer, config=config),
                                **kwargs)

    def get(self, person, path):
        answer = self.client.get('/v1/processing' + path, headers=headers(person))
        return answer

    def post(self, person, path, body):
        return self.client.post('/v1/processing' + path, json=body, headers=headers(person))

    def feed(self, person, after=0):
        answer = self.get(person, f'/jobs?after={after}')
        assert answer.status_code == 200, answer.text
        return {j['job_id']: j for j in answer.json()['jobs']}

    def rows(self, sql, args=()):
        return self.h.rows(sql, args)

    def audio(self, person, segment_uid):
        """The segment's stored audio, or None once deleted. Local audio is read as the worker reads it. Tiered audio
        is read back from the bucket and checked against the segment's digest: the networkless worker never reads it
        there, and the API hydrates it only for a runnable job or a pending Forget (store.hydrate_remote)."""
        account_id = getattr(person, 'account_id', person)
        with db.transaction(self.h.config.database_path) as conn:
            seg = conn.execute('SELECT generation FROM processing_segment WHERE account_id = ? AND segment_uid = ?',
                               (account_id, segment_uid)).fetchone()
            if seg is None:
                return None
            key = self.backend.account_key(conn, account_id)
            segment = self.backend.segment_input(conn, key, account_id, segment_uid, seg[0])
        if all(chunk.location == 'local' for chunk in segment.chunks):
            return self.runner()._read_audio(key, account_id, segment)
        local, audio = stores.Store(self.h.config), b''
        for chunk in sorted(segment.chunks, key=lambda c: c.index):
            token = (local.read_token(account_id, chunk.file) if chunk.location == 'local' else
                     tiering.fetch(self.bucket, account_id, chunk.file, expected_sha256=chunk.cipher_sha256,
                                   expected_bytes=chunk.cipher_bytes))
            audio += stores.open_sealed(key, stores.audio_ident(account_id, segment_uid, seg[0], chunk.index), token)
        assert (len(audio), hashlib.sha256(audio).hexdigest()) == (segment.bytes, segment.sha256)
        return audio


def voice_document(segment_uid, start_ms, end_ms, library):
    """The phone's voiceprint for one person, made from one tagged turn of `segment_uid`."""
    embedding = vq.encode_b64(VOICE)
    center = vq.centroid([(VOICE, 10.0)])
    return {'library_id': library, 'revision': 1, 'kind': 'person', 'person_key': '12',
            'centroid': vq.encode_b64(center), 'centroid_f32': vq.encode_f32_b64(center), 'negatives': [],
            'samples': [{'sample_key': '1', 'kind': 'tagged', 'weight': 10.0, 'embedding': embedding, 'created_at': 1,
                         'turn': {'segment_uid': segment_uid, 'start_ms': start_ms, 'end_ms': end_ms},
                         'enrollment': None}],
            'rejected_turns': []}


def other_voice_document(library):
    """B's own person: a different voice, from an enrollment, nothing to do with A's segments."""
    embedding = vq.encode_b64(vector(7))
    center = vq.centroid([(vector(7), 10.0)])
    return {'library_id': library, 'revision': 1, 'kind': 'person', 'person_key': '40',
            'centroid': vq.encode_b64(center), 'centroid_f32': vq.encode_f32_b64(center), 'negatives': [],
            'samples': [{'sample_key': '1', 'kind': 'tagged', 'weight': 10.0, 'embedding': embedding, 'created_at': 1,
                         'turn': None, 'enrollment': None}],
            'rejected_turns': []}


def put_voice(world, person, key, doc):
    answer = world.client.put(f'/v1/processing/voices/profiles/{key}', content=json.dumps(doc),
                              headers=headers(person))
    assert answer.status_code == 200, answer.text


def run_job(world, expect='done', **kwargs):
    outcome = world.runner(**kwargs).run_one()
    assert outcome == expect
    return outcome


def fetch_and_ack(world, person, job_id):
    answer = world.get(person, f'/jobs/{job_id}/result')
    assert answer.status_code == 200, answer.text
    body = answer.json()
    acked = world.post(person, f'/jobs/{job_id}/ack', {'outcome': 'applied', 'code': None,
                                                         'naming': {'turns': len((body['naming'] or {}).get('turns', [])),
                                                                    'agreed': 0}})
    assert acked.status_code == 200, acked.text
    return body


def snapshot(world, person):
    """Everything the server holds for one account: rows by table, files, objects."""
    report = audit.counts(world.h.config, person.account_id)
    root = stores.Store(world.h.config).account_dir(person.account_id)
    files = {str(p.relative_to(root)): hashlib.sha256(p.read_bytes()).hexdigest()
             for p in sorted(root.rglob('*')) if p.is_file()} if root.is_dir() else {}
    objects = {k: hashlib.sha256(v).hexdigest() for k, v in world.bucket.objects.items() if person.account_id in k}
    jobs = world.rows('SELECT job_id, state FROM processing_job WHERE account_id = ? ORDER BY job_id',
                      (person.account_id,))
    return report['rows'], files, objects, jobs


@pytest.fixture
def world(tmp_path):
    w = World(tmp_path, None)
    with w.h.client() as client:
        w.client = client
        yield w


def test_two_accounts_from_upload_to_delete_account(world):
    h = world.h
    a, b = h.account(), h.account()
    assert world.client.put('/v1/processing/settings', json={'mode': 'server_only', 'library_id': LIBRARY_A},
                            headers=headers(a)).status_code == 200
    assert world.client.put('/v1/processing/settings', json={'mode': 'server_fallback', 'library_id': LIBRARY_B},
                            headers=headers(b)).status_code == 200
    end = T_START + FRAMES * 20
    kept = {}  # (account, segment) -> the audio the phone uploaded, which must stay readable until the owner deletes

    def check_audio():
        for (person, segment_uid), data in kept.items():
            assert world.audio(person, segment_uid) == data, 'audio was removed without the owner deleting it'

    # -- 1. Upload, process, fetch, ack; naming per account. -----------------------------------------------------
    seg_a, seg_b = uid(), uid()
    put_voice(world, a, '7', voice_document(seg_a, T_START + 1_000, T_START + 5_000, LIBRARY_A))
    put_voice(world, b, '9', other_voice_document(LIBRARY_B))
    data_a, data_b = capture(), capture()
    job_a = upload(world.client, a, seg_a, data_a, end_ms=end, library_id=LIBRARY_A)['job']['job_id']
    job_b = upload(world.client, b, seg_b, data_b, end_ms=end, library_id=LIBRARY_B)['job']['job_id']
    kept[(a.account_id, seg_a)], kept[(b.account_id, seg_b)] = data_a, data_b
    check_audio()
    run_job(world)
    run_job(world)
    assert world.runner().run_one() is None, 'two jobs, two runs'
    check_audio()  # processing never removes audio
    assert world.feed(a)[job_a]['state'] == 'done' and world.feed(b)[job_b]['state'] == 'done'
    assert job_b not in world.feed(a) and job_a not in world.feed(b)
    assert world.get(b, f'/jobs/{job_a}/result').status_code == 404, "B cannot read A's result"
    body_a, body_b = fetch_and_ack(world, a, job_a), fetch_and_ack(world, b, job_b)
    assert body_a['segment_uid'] == seg_a and body_a['start_ms'] == T_START and body_a['consumed_through_ms'] == end
    assert body_a['audio_sha256'] == hashlib.sha256(data_a).hexdigest()
    assert [p['text'] for p in body_a['pieces']] and body_a['batches'][0]['turns']
    assert {(t['profile_key'], t['person_key']) for t in body_a['naming']['turns']} == {('7', '12')}
    assert body_b['naming'] is not None and body_b['naming']['turns'] == [], "B is never named after A's voice"
    assert world.rows('SELECT account_id, ack FROM processing_result ORDER BY account_id') == sorted(
        [(a.account_id, 'applied'), (b.account_id, 'applied')])
    check_audio()  # nor does an ack

    # -- 2. A partial forget: the audio, the result and the voiceprint's only distinctive sample. ----------------
    answer = world.post(a, '/forgets', {'forgets': [{'forget_id': 'fr-1', 'segment_uid': seg_a,
                                                     'start_ms': T_START + 1_000, 'end_ms': T_START + 5_000}]})
    assert answer.status_code == 200 and answer.json()['forgets'] == [{'forget_id': 'fr-1', 'state': 'done'}]
    rewritten = world.audio(a, seg_a)
    assert rewritten is not None and rewritten != data_a and len(rewritten) < len(data_a)
    survivors = o.decode(rewritten)
    inside = [i for i, w in enumerate(survivors.walls) if T_START + 1_000 <= w < T_START + 5_000]
    assert len(inside) == 200 and len(survivors.walls) == FRAMES, 'the clocks stay; only the sound goes'
    assert not any(survivors.pcm[inside[0] * 320:(inside[-1] + 1) * 320]), 'the range is silence'
    assert any(survivors.pcm[:inside[0] * 320]) and any(survivors.pcm[(inside[-1] + 1) * 320:])
    kept[(a.account_id, seg_a)] = rewritten  # the owner removed that range; the rest stays
    filtered = world.get(a, f'/jobs/{job_a}/result').json()
    assert all(not (T_START + 1_000 < t['end_ms'] and t['start_ms'] < T_START + 5_000)
               for batch in filtered['batches'] for t in batch['turns'])
    with db.transaction(h.config.database_path) as conn:  # forget.py's cipher and voices' vault are one key
        (doc,) = [d for _k, d in voices._each_document(conn, stores.vault(h.config), a.account_id)]
    assert doc['samples'] == [] and doc['centroid'] is None
    seg_a2 = uid()
    data_a2 = capture(start=end + 60_000)
    job_a2 = upload(world.client, a, seg_a2, data_a2, end_ms=end + 60_000 + FRAMES * 20,
                    library_id=LIBRARY_A)['job']['job_id']
    kept[(a.account_id, seg_a2)] = data_a2
    run_job(world)
    after = fetch_and_ack(world, a, job_a2)
    assert after['batches'][0]['turns'] and after['naming']['turns'] == [], \
        "with its only sample forgotten, A's voiceprint names nobody"
    check_audio()

    # -- 3. A whole-segment forget. -------------------------------------------------------------------------------
    answer = world.post(a, '/forgets', {'forgets': [{'forget_id': 'fr-2', 'segment_uid': seg_a2,
                                                     'start_ms': end + 60_000, 'end_ms': end + 60_000 + FRAMES * 20}]})
    assert answer.json()['forgets'] == [{'forget_id': 'fr-2', 'state': 'done'}]
    del kept[(a.account_id, seg_a2)]
    assert world.audio(a, seg_a2) is None
    assert world.rows('SELECT count(*) FROM processing_chunk WHERE account_id = ? AND segment_uid = ?',
                      (a.account_id, seg_a2)) == [(0,)]
    assert world.get(a, f'/jobs/{job_a2}/result').status_code == 404
    assert not list(stores.Store(h.config).account_dir(a.account_id).glob(f'audio/{seg_a2}/**/*.rcp'))
    check_audio()

    # -- 4. Server only: five non-audio failures wait in retry_wait; the phone asks again; it finishes. ----------
    seg_a3 = uid()
    data_a3 = capture(start=end + 120_000)
    job_a3 = upload(world.client, a, seg_a3, data_a3, end_ms=end + 120_000 + FRAMES * 20,
                    library_id=LIBRARY_A)['job']['job_id']
    kept[(a.account_id, seg_a3)] = data_a3
    world.models.fail_speech = 5
    for attempt in range(1, 6):
        run_job(world, expect='other')
        if attempt < 5:
            assert world.runner().run_one() is None, 'not before its backoff'
            h.clock.advance(queue.backoff_ms(attempt))
    job = world.feed(a)[job_a3]
    assert job['state'] == 'retry_wait' and job['error'] == 'stuck' and job['retry_at'] > h.clock.now_ms()
    check_audio()  # a job that keeps failing never costs the audio
    assert world.runner().run_one() is None
    answer = world.post(a, f'/jobs/{job_a3}/requeue', {})
    assert answer.status_code == 200 and answer.json()['job']['state'] == 'queued'
    run_job(world)
    assert world.feed(a)[job_a3]['state'] == 'done'
    fetch_and_ack(world, a, job_a3)
    check_audio()

    # -- 5. Leases. -----------------------------------------------------------------------------------------------
    seg_b2 = uid()
    data_b2 = capture(start=end + 180_000)
    job_b2 = upload(world.client, b, seg_b2, data_b2, end_ms=end + 180_000 + FRAMES * 20,
                    library_id=LIBRARY_B)['job']['job_id']
    kept[(b.account_id, seg_b2)] = data_b2
    with db.transaction(h.config.database_path) as conn:  # the worker claims it, then dies with it running
        assert world.backend.claim(conn, h.clock.now_ms())['job_id'] == job_b2
    h.clock.advance(5 * MINUTE_MS)
    answer = world.post(b, f'/jobs/{job_b2}/release', {'reason': 'lease-expired'})
    assert answer.status_code == 409 and answer.json()['error'] == 'leased', 'the lease is still live'
    with db.transaction(h.config.database_path) as conn:  # the worker's next start
        assert world.backend.recover_running(conn, h.clock.now_ms(), charge=True) == [job_b2]
    h.clock.advance(queue.backoff_ms(1))
    run_job(world)
    assert world.feed(b)[job_b2]['state'] == 'done'
    check_audio()

    seg_b3 = uid()
    data_b3 = capture(start=end + 240_000)
    job_b3 = upload(world.client, b, seg_b3, data_b3, end_ms=end + 240_000 + FRAMES * 20,
                    library_id=LIBRARY_B)['job']['job_id']
    kept[(b.account_id, seg_b3)] = data_b3
    with db.transaction(h.config.database_path) as conn:
        job = world.backend.claim(conn, h.clock.now_ms())
    assert job['job_id'] == job_b3
    h.clock.advance(31 * MINUTE_MS)  # the worker stalled past its lease: the phone takes the segment back
    answer = world.post(b, f'/jobs/{job_b3}/release', {'reason': 'lease-expired'})
    assert answer.status_code == 200 and answer.json()['job']['state'] == 'released'
    with db.transaction(h.config.database_path) as conn:  # the stalled worker's result arrives late
        assert world.backend.complete(conn, b.account_id, job_b3, b'late', h.clock.now_ms()) is False
    assert world.get(b, f'/jobs/{job_b3}/result').status_code == 404
    check_audio()  # a released job keeps its audio

    # -- 6. Thirty days on, tiering; then A deletes the account. -------------------------------------------------
    h.clock.advance(31 * DAY_MS)
    moved = tiering.run(h.config.database_path, h.config.processing_dir, world.bucket, h.clock)
    assert moved['segments'] >= 4, moved
    assert world.rows("SELECT DISTINCT tier FROM processing_segment") == [('remote',)]
    assert any(a.account_id in k for k in world.bucket.objects) and any(b.account_id in k for k in world.bucket.objects)
    stores.run_purges(h.config, now_ms=h.clock.now_ms())  # the API's pass: the moved segments' local copies go
    assert not list(stores.Store(h.config).account_dir(b.account_id).glob('audio/**/*.rcp'))
    stores.hydrate_remote(h.config, world.bucket, now_ms=h.clock.now_ms())
    stores.run_purges(h.config, remote=world.bucket, now_ms=h.clock.now_ms())
    check_audio()
    kept_b = snapshot(world, b)
    signed_in = h.session(a)  # Delete Account asks for a fresh sign-in
    assert world.client.post('/v1/me/deletion', headers=signed_in.headers).status_code == 200
    h.clock.advance(7 * DAY_MS)
    with pytest.MonkeyPatch.context() as patch:
        patch.setattr(stores, 'remote_client', lambda config: world.bucket)
        assert deletion.run_due(h.config, h.storage, now_ms=h.clock.now_ms()) == 1
    assert not [k for k in world.bucket.objects if a.account_id in k]
    report = audit.counts(h.config, a.account_id)
    assert report['account'] is False and report['data_key'] is False and set(report['rows'].values()) == {0}
    assert report['files'] == 0 and report['pending_purges'] == {}
    assert not stores.Store(h.config).account_dir(a.account_id).exists()
    assert world.rows('SELECT count(*) FROM processing_purge') == [(0,)]
    for key in [k for k in kept if k[0] == a.account_id]:
        del kept[key]
    assert snapshot(world, b) == kept_b, "B's rows, files and objects are exactly what they were"
    check_audio()  # and B's audio still reads back
    assert world.runner().run_one() is None


def test_a_finished_job_wakes_the_phone_through_the_api_not_the_worker(tmp_path):
    """The worker container has no network (compose `network_mode: none`) and no APNs settings: the real runner records
    the wake in the transaction that stores the result, and the API process sends it once. The app's own wake pass is
    an hour away here, so this test makes each pass itself."""
    world = World(tmp_path, None, wake_seconds=3600)
    with world.h.client() as client:
        world.client = client
        _wake_through_the_api(world)


def _wake_through_the_api(world):
    h = world.h
    a = h.account()
    assert world.client.put('/v1/processing/settings', json={'mode': 'server_only', 'library_id': LIBRARY_A},
                            headers=headers(a)).status_code == 200
    job = upload(world.client, a, uid(), capture(), end_ms=T_START + FRAMES * 20, library_id=LIBRARY_A)['job']['job_id']
    sent = []
    ctx = world.client.app.state.context
    ctx.push_notify = sent.append
    run_job(world, notify=wake.enqueue)
    assert world.feed(a)[job]['state'] == 'done'
    assert world.rows('SELECT account_id, wanted > sent FROM processing_wake') == [(a.account_id, 1)]
    assert sent == [], 'the worker sends nothing itself'
    assert routes.send_wakes(ctx)['sent'] == 1 and sent == [a.account_id]
    assert routes.send_wakes(ctx)['sent'] == 0 and sent == [a.account_id]


def test_paid_speech_is_saved_once_per_job_and_never_outlives_it(world):
    """#800 item 1 on the real queue, store and schema: the voice stage fails after the speech stage answered (a
    worker failure: back to the queue uncharged), the next run reuses the sealed words instead of hearing the audio
    again, and the saved words go when the job ends, and when its segment is forgotten."""
    h = world.h
    a = h.account()
    assert world.client.put('/v1/processing/settings', json={'mode': 'server_only', 'library_id': LIBRARY_A},
                            headers=headers(a)).status_code == 200
    heard = []
    speech = world.models.speech()

    class Counted(speech):
        def transcribe(self, samples):
            heard.append(len(samples))
            return super().transcribe(samples)

    def no_voices():
        raise RuntimeError('cannot load')

    seg = uid()
    job = upload(world.client, a, seg, capture(), end_ms=T_START + FRAMES * 20, library_id=LIBRARY_A)['job']['job_id']
    first = world.runner()
    first.speech_loader, first.voice_loader = Counted, no_voices
    with pytest.raises(worker.WorkerFailure):
        first.run_one()
    assert heard, 'the speech stage ran'
    once = len(heard)
    [(sealed,)] = world.rows('SELECT body FROM processing_speech WHERE account_id = ? AND job_id = ?',
                             (a.account_id, job))
    assert b'Hello' not in sealed, 'sealed under the account key'
    with db.transaction(h.config.database_path) as conn:
        queue.recover_running(conn, h.clock.now_ms(), charge=False)
    second = world.runner()
    second.speech_loader = Counted
    assert second.run_one() == 'done'
    assert len(heard) == once, 'the same audio was heard (paid for) again'
    assert world.feed(a)[job]['state'] == 'done'
    assert [p['text'] for p in fetch_and_ack(world, a, job)['pieces']] == ['Hello there.']
    assert world.rows('SELECT count(*) FROM processing_speech') == [(0,)], 'the saved words end with the job'

    # A job whose segment is forgotten while it waits keeps no saved words.
    seg2 = uid()
    job2 = upload(world.client, a, seg2, capture(), end_ms=T_START + FRAMES * 20,
                  library_id=LIBRARY_A)['job']['job_id']
    first = world.runner()
    first.voice_loader = no_voices
    with pytest.raises(worker.WorkerFailure):
        first.run_one()
    with db.transaction(h.config.database_path) as conn:
        queue.recover_running(conn, h.clock.now_ms(), charge=False)
        assert stores.load_speech(conn, world.backend.account_key(conn, a.account_id), a.account_id, job2, 'other') \
            is None, 'never reused under another fingerprint'
    assert world.rows('SELECT count(*) FROM processing_speech WHERE job_id = ?', (job2,)) == [(1,)]
    forgot = world.post(a, '/forgets', {'forgets': [{'forget_id': 'fr-s', 'segment_uid': seg2,
                                                      'start_ms': T_START + 1_000, 'end_ms': T_START + 2_000}]})
    assert forgot.status_code == 200, forgot.text
    assert world.rows('SELECT count(*) FROM processing_speech') == [(0,)]
