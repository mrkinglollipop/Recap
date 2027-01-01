"""Hosted processing scope marker on the existing /v1/processing routes.

The marker X-Recap-Processing-Scope: hosted opts a request into the isolated hosted scope. Upload, feed,
results, release and forgets must refuse when the account has no hosted scope instead of falling into
ordinary processing data. Ordinary requests never reach hosted storage, including for enrolled accounts.
"""
import hashlib
import json
import struct

import pytest

from processing_helpers import (T_START, base, chunks, cipher, complete, headers, manifest, opuslog,
                                put_chunk, result_body, uid, upload)
from processing_helpers import harness as processing_harness
from recap_server import db, hosted_invites
from recap_server.processing import queue
from recap_server.processing import store as stores

MARK = {'X-Recap-Processing-Scope': 'hosted'}


def mheaders(person, **extra):
    return headers(person, **MARK, **extra)


def enrolled(h, person):
    with db.transaction(h.config.database_path) as conn:
        hosted_invites.enroll(conn, person.account_id, now_ms=h.clock.now_ms())


def scope_of(h, person):
    rows = h.rows('SELECT storage_account_id FROM hosted_enrollment WHERE account_id=?', (person.account_id,))
    return rows[0][0] if rows else None


def marked_begin(client, person, segment_uid, meta):
    return client.post(base(segment_uid) + '/uploads', json=meta, headers=mheaders(person))


def marked_complete(client, person, segment_uid, upload_id):
    return client.post(base(segment_uid) + f'/uploads/{upload_id}/complete', json={}, headers=mheaders(person))


def marked_upload(client, person, segment_uid, data, **meta_over):
    meta_over.setdefault('start_ms', struct.unpack_from('<Q', data, 11)[0])
    meta = manifest(data, **meta_over)
    answer = marked_begin(client, person, segment_uid, meta)
    assert answer.status_code == 200, answer.text
    for index, piece in enumerate(chunks(data)):
        answer = client.put(f'{base(segment_uid)}/uploads/{meta["upload_id"]}/chunks/{index}', content=piece,
                            headers=mheaders(person, **{'X-Chunk-Sha256': hashlib.sha256(piece).hexdigest()}))
        assert answer.status_code == 200, answer.text
    answer = marked_complete(client, person, segment_uid, meta['upload_id'])
    assert answer.status_code == 200, answer.text
    return answer.json()


def finish_job(h, account_id, job_id, segment_uid):
    with db.transaction(h.config.database_path) as conn:
        now = h.clock.now_ms()
        assert queue.start(conn, account_id, job_id, now)
        key = cipher(h, conn, account_id)
        body = key.encrypt(json.dumps(result_body(job_id, segment_uid)).encode())
        assert queue.store_result(conn, account_id, job_id, body, now)


@pytest.fixture
def env(tmp_path):
    h = processing_harness(tmp_path, hosted_enabled=True)
    with h.client() as client:
        yield h, client, h.account()


def test_capabilities_advertises_scope_marker_to_any_session(env):
    h, client, writer = env
    reader = h.session(writer)
    for headers_ in (writer.headers, reader.headers, mheaders(reader), mheaders(writer)):
        answer = client.get('/v1/processing/capabilities', headers=headers_)
        assert answer.status_code == 200
        body = answer.json()
        assert body['api'] == 1 and body['processing'] is True
        assert body['hosted_audio_scope'] is True
    # No API header is needed, and ordinary callers never have to ask for the marker.
    assert client.get('/v1/processing/capabilities', headers=writer.headers).status_code == 200


def test_scope_marker_only_accepts_hosted(env):
    h, client, a = env
    data, seg = opuslog(3000), uid()
    answer = client.post(base(seg) + '/uploads', json=manifest(data),
                         headers=headers(a, **{'X-Recap-Processing-Scope': 'ordinary'}))
    assert (answer.status_code, answer.json()) == (422, {'error': 'invalid', 'fields': ['x-recap-processing-scope']})
    assert h.rows('SELECT count(*) FROM processing_upload') == [(0,)]


def test_marked_requests_refuse_without_hosted_scope_and_leave_ordinary_data_alone(env):
    h, client, a = env
    seg, data = uid(), opuslog(3000)
    ordinary = upload(client, a, seg, data)
    job = ordinary['job']['job_id']
    assert h.rows('SELECT count(*) FROM hosted_enrollment WHERE account_id=?', (a.account_id,)) == [(0,)]

    refused = marked_begin(client, a, uid(), manifest(opuslog(3000)))
    assert (refused.status_code, refused.json()) == (404, {'error': 'not-found'})
    # Marking an upload for a segment that exists in ordinary data must not duplicate or change it.
    refused = marked_begin(client, a, seg, manifest(data))
    assert (refused.status_code, refused.json()) == (404, {'error': 'not-found'})
    assert client.get('/v1/processing/jobs', headers=mheaders(a)).json() == {'error': 'not-found'}
    assert client.get(f'/v1/processing/jobs/{job}/result', headers=mheaders(a)).json() == {'error': 'not-found'}
    assert client.post(f'/v1/processing/jobs/{job}/release', json={'reason': 'failed'},
                       headers=mheaders(a)).json() == {'error': 'not-found'}
    forget = {'forgets': [{'forget_id': 'fr-no-scope', 'segment_uid': seg,
                           'start_ms': T_START, 'end_ms': T_START + 600_000}]}
    assert client.post('/v1/processing/forgets', json=forget, headers=mheaders(a)).json() == {'error': 'not-found'}
    for path in ('/status', '/usage', '/settings'):
        assert client.get('/v1/processing' + path, headers=mheaders(a)).json() == {'error': 'not-found'}, path

    assert h.rows('SELECT count(*) FROM processing_segment WHERE account_id=?', (a.account_id,)) == [(1,)]
    assert h.rows('SELECT count(*) FROM processing_upload WHERE account_id=?', (a.account_id,)) == [(1,)]
    assert h.rows('SELECT state FROM processing_job WHERE job_id=?', (job,)) == [('queued',)]
    assert h.rows('SELECT count(*) FROM processing_forget WHERE account_id=?', (a.account_id,)) == [(0,)]
    assert h.rows('SELECT count(*) FROM hosted_enrollment WHERE account_id=?', (a.account_id,)) == [(0,)]
    assert job in {j['job_id'] for j in client.get('/v1/processing/jobs', headers=headers(a)).json()['jobs']}


def test_marked_upload_allocates_hosted_scope_instead_of_writing_ordinary(env):
    h, client, a = env
    enrolled(h, a)
    assert scope_of(h, a) is None
    seg, data = uid(), opuslog(3000)
    answer = marked_upload(client, a, seg, data)
    scope = scope_of(h, a)
    assert scope is not None and scope != a.account_id
    assert answer['segment']['generation'] == 0
    assert h.rows('SELECT count(*) FROM processing_segment WHERE account_id=?', (scope,)) == [(1,)]
    assert h.rows('SELECT count(*) FROM processing_segment WHERE account_id=?', (a.account_id,)) == [(0,)]
    assert h.rows('SELECT count(*) FROM processing_upload WHERE account_id=?', (scope,)) == [(1,)]
    assert h.rows('SELECT count(*) FROM processing_upload WHERE account_id=?', (a.account_id,)) == [(0,)]


def test_marked_upload_feed_result_and_release_stay_in_hosted_scope(env):
    h, client, a = env
    seg, data = uid(), opuslog(3000)
    ordinary = upload(client, a, seg, data)
    ordinary_job = ordinary['job']['job_id']
    finish_job(h, a.account_id, ordinary_job, seg)
    enrolled(h, a)
    hosted = marked_upload(client, a, seg, data)
    scope = scope_of(h, a)
    hosted_job = hosted['job']['job_id']
    assert scope != a.account_id and hosted_job != ordinary_job
    # The same segment id and bytes in hosted scope are a fresh generation 0, not an ordinary duplicate.
    assert hosted['segment']['generation'] == 0
    assert {(row[0], row[1]) for row in h.rows(
        'SELECT account_id,generation FROM processing_segment WHERE segment_uid=?', (seg,))} == {
        (a.account_id, 0), (scope, 0)}

    feed = client.get('/v1/processing/jobs', headers=mheaders(a)).json()['jobs']
    assert {j['job_id'] for j in feed} == {hosted_job}
    unmarked_feed = client.get('/v1/processing/jobs', headers=headers(a)).json()['jobs']
    assert {j['job_id'] for j in unmarked_feed} == {ordinary_job}

    # Results and releases marked hosted ignore ordinary jobs and still address hosted ones.
    assert client.get(f'/v1/processing/jobs/{ordinary_job}/result', headers=mheaders(a)).json() == {'error': 'not-found'}
    assert client.post(f'/v1/processing/jobs/{ordinary_job}/release', json={'reason': 'failed'},
                       headers=mheaders(a)).json() == {'error': 'not-found'}
    assert h.rows('SELECT state FROM processing_job WHERE job_id=?', (ordinary_job,)) == [('done',)]
    finish_job(h, scope, hosted_job, seg)
    result = client.get(f'/v1/processing/jobs/{hosted_job}/result', headers=mheaders(a))
    assert result.status_code == 200 and result.json()['job_id'] == hosted_job
    assert client.get(f'/v1/processing/jobs/{hosted_job}/result', headers=headers(a)).status_code == 404
    assert client.get(f'/v1/processing/jobs/{ordinary_job}/result', headers=headers(a)).status_code == 200
    queued = marked_upload(client, a, uid(), opuslog(3000, seed=2))
    released = client.post(f'/v1/processing/jobs/{queued["job"]["job_id"]}/release', json={'reason': 'failed'},
                           headers=mheaders(a))
    assert released.status_code == 200 and released.json()['job']['job_id'] == queued['job']['job_id']


def test_marked_forget_affects_only_hosted_scope_and_replay_is_idempotent(env):
    h, client, a = env
    seg, data = uid(), opuslog(3000)
    upload(client, a, seg, data)
    enrolled(h, a)
    marked_upload(client, a, seg, data)
    scope = scope_of(h, a)
    assert scope != a.account_id
    assert h.rows('SELECT count(*) FROM processing_segment WHERE account_id=? AND segment_uid=?',
                  (a.account_id, seg)) == [(1,)]
    assert h.rows('SELECT count(*) FROM processing_segment WHERE account_id=? AND segment_uid=?',
                  (scope, seg)) == [(1,)]

    forget = {'forgets': [{'forget_id': 'fr-shared', 'segment_uid': seg,
                           'start_ms': T_START, 'end_ms': T_START + 600_000}]}
    first = client.post('/v1/processing/forgets', json=forget, headers=mheaders(a))
    assert first.status_code == 200, first.text
    assert first.json()['forgets'] == [{'forget_id': 'fr-shared', 'state': 'done'}]
    assert h.rows('SELECT count(*) FROM processing_segment WHERE account_id=? AND segment_uid=?',
                  (scope, seg)) == [(0,)]
    assert h.rows('SELECT state FROM processing_forget WHERE account_id=? AND forget_id=?',
                  (scope, 'fr-shared')) == [('done',)]
    assert h.rows('SELECT count(*) FROM processing_segment WHERE account_id=? AND segment_uid=?',
                  (a.account_id, seg)) == [(1,)]
    assert h.rows('SELECT count(*) FROM processing_forget WHERE account_id=?', (a.account_id,)) == [(0,)]

    again = client.post('/v1/processing/forgets', json=forget, headers=mheaders(a))
    assert again.status_code == 200, again.text
    assert again.json()['forgets'] == [{'forget_id': 'fr-shared', 'state': 'done'}]
    assert h.rows('SELECT count(*) FROM processing_forget WHERE account_id=? AND forget_id=?',
                  (scope, 'fr-shared')) == [(1,)]
    assert h.rows('SELECT count(*) FROM processing_forget WHERE account_id=?', (a.account_id,)) == [(0,)]
    assert h.rows('SELECT count(*) FROM processing_segment WHERE account_id=? AND segment_uid=?',
                  (a.account_id, seg)) == [(1,)]


def test_unmarked_forget_affects_only_ordinary_scope(env):
    h, client, a = env
    seg, data = uid(), opuslog(3000)
    upload(client, a, seg, data)
    enrolled(h, a)
    marked_upload(client, a, seg, data)
    scope = scope_of(h, a)
    forget = {'forgets': [{'forget_id': 'fr-both', 'segment_uid': seg,
                           'start_ms': T_START, 'end_ms': T_START + 600_000}]}
    answer = client.post('/v1/processing/forgets', json=forget, headers=headers(a))
    assert answer.status_code == 200, answer.text
    assert answer.json()['forgets'] == [{'forget_id': 'fr-both', 'state': 'done'}]
    assert h.rows('SELECT account_id FROM processing_segment WHERE segment_uid=?', (seg,)) == [(scope,)]
    assert h.rows('SELECT account_id,state FROM processing_forget WHERE forget_id=?', ('fr-both',)) == [
        (a.account_id, 'done')]


def test_unmarked_upload_after_enrollment_stays_ordinary(env):
    h, client, a = env
    enrolled(h, a)
    seg, data = uid(), opuslog(3000)
    answer = upload(client, a, seg, data)
    assert scope_of(h, a) is None
    assert h.rows('SELECT account_id FROM processing_segment WHERE segment_uid=?', (seg,)) == [(a.account_id,)]
    assert {j['job_id'] for j in client.get('/v1/processing/jobs', headers=headers(a)).json()['jobs']} == {
        answer['job']['job_id']}
    assert client.get('/v1/processing/jobs', headers=mheaders(a)).json()['jobs'] == []


def test_opening_hosted_storage_does_not_copy_ordinary_forget_receipts(env):
    h, client, a = env
    seg, data = uid(), opuslog(3000)
    upload(client, a, seg, data)
    forget = {'forgets': [{'forget_id': 'fr-ordinary', 'segment_uid': seg,
                           'start_ms': T_START, 'end_ms': T_START + 600_000}]}
    assert client.post('/v1/processing/forgets', json=forget, headers=headers(a)).json()['forgets'] == [
        {'forget_id': 'fr-ordinary', 'state': 'done'}]
    enrolled(h, a)
    marked_upload(client, a, seg, data)
    assert h.rows('SELECT account_id FROM processing_forget WHERE forget_id=?', ('fr-ordinary',)) == [(a.account_id,)]
    assert h.rows('SELECT account_id FROM processing_segment WHERE segment_uid=?', (seg,)) == [(scope_of(h, a),)]


def test_marked_routes_keep_the_existing_writer_guard(env):
    h, client, a = env
    enrolled(h, a)
    reader = h.session(a)
    assert client.get('/v1/processing/capabilities', headers=mheaders(reader)).json()['hosted_audio_scope'] is True
    seg, data = uid(), opuslog(3000)
    refused = marked_begin(client, reader, seg, manifest(data))
    assert (refused.status_code, refused.json()) == (409, {'error': 'not-writer'})
    forget = {'forgets': [{'forget_id': 'fr-reader', 'segment_uid': seg,
                           'start_ms': T_START, 'end_ms': T_START + 600_000}]}
    refused = client.post('/v1/processing/forgets', json=forget, headers=mheaders(reader))
    assert (refused.status_code, refused.json()) == (409, {'error': 'not-writer'})
    assert scope_of(h, a) is None
    assert h.rows('SELECT count(*) FROM processing_upload') == [(0,)]
    assert h.rows('SELECT count(*) FROM processing_forget') == [(0,)]

@pytest.mark.parametrize('whole', [True, False])
def test_marked_forget_purges_staged_chunks_before_complete(env, whole):
    h, client, a = env
    enrolled(h, a)
    seg = uid()
    data = opuslog(2 * 1024 * 1024 + 5000)
    meta = manifest(data, start_ms=struct.unpack_from('<Q', data, 11)[0])
    begun = marked_begin(client, a, seg, meta)
    assert begun.status_code == 200, begun.text
    upload_id = meta['upload_id']
    first = chunks(data)[0]
    put = client.put(f'{base(seg)}/uploads/{upload_id}/chunks/0', content=first,
                     headers=mheaders(a, **{'X-Chunk-Sha256': hashlib.sha256(first).hexdigest()}))
    assert put.status_code == 200, put.text
    scope = scope_of(h, a)
    assert scope != a.account_id
    staged = stores.Store(h.config).path(scope, stores.incoming_path(upload_id, 0))
    assert staged.is_file()
    assert h.rows('SELECT count(*) FROM processing_upload WHERE account_id=? AND upload_id=?',
                  (scope, upload_id)) == [(1,)]

    forget = {'forgets': [{'forget_id': 'fr-staged', 'segment_uid': seg,
                           'start_ms': meta['start_ms'] if whole else meta['start_ms'] + 20,
                           'end_ms': meta['end_ms'] if whole else meta['start_ms'] + 40}]}
    answer = client.post('/v1/processing/forgets', json=forget, headers=mheaders(a))
    assert answer.status_code == 200, answer.text
    assert answer.json()['forgets'] == [{'forget_id': 'fr-staged', 'state': 'done'}]
    assert not staged.exists()
    assert h.rows('SELECT count(*) FROM processing_upload WHERE account_id=? AND upload_id=?',
                  (scope, upload_id)) == [(0,)]
    assert h.rows('SELECT count(*) FROM processing_purge WHERE account_id=?', (scope,)) == [(0,)]
    assert h.rows('SELECT whole,state FROM processing_forget WHERE account_id=? AND forget_id=?',
                  (scope, 'fr-staged')) == [(int(whole), 'done')]

    late = marked_complete(client, a, seg, upload_id)
    expected = (409, 'segment-deleted') if whole else (404, 'not-found')
    assert (late.status_code, late.json()['error']) == expected
    assert not staged.exists()

def test_marked_duplicate_begin_and_complete_summaries_carry_error_and_pause(env):
    h, client, a = env
    enrolled(h, a)
    seg = uid()
    data = opuslog(3000)
    meta = manifest(data, start_ms=struct.unpack_from('<Q', data, 11)[0])
    assert marked_begin(client, a, seg, meta).status_code == 200
    piece = chunks(data)[0]
    put = client.put(f'{base(seg)}/uploads/{meta["upload_id"]}/chunks/0', content=piece,
                     headers=mheaders(a, **{'X-Chunk-Sha256': hashlib.sha256(piece).hexdigest()}))
    assert put.status_code == 200
    done = marked_complete(client, a, seg, meta['upload_id'])
    assert done.status_code == 200
    job_id = done.json()['job']['job_id']
    reset = h.clock.now_ms() + 1234
    with db.transaction(h.config.database_path) as conn:
        conn.execute("UPDATE processing_job SET state='retry_wait', error='quota-exceeded', not_before=?, "
                     "hosted_pause_error='quota-exceeded', hosted_pause_reset_at=? WHERE job_id=?",
                     (reset, reset, job_id))

    complete = marked_complete(client, a, seg, meta['upload_id'])
    assert complete.status_code == 200
    job = complete.json()['job']
    assert job['error'] == 'quota-exceeded'
    assert job['hosted_pause'] == {'error': 'quota-exceeded', 'reset_at_ms': reset}
    duplicate = marked_begin(client, a, seg, meta)
    assert duplicate.status_code == 200
    job = duplicate.json()['segment']['jobs'][0]
    assert job['error'] == 'quota-exceeded'
    assert job['hosted_pause'] == {'error': 'quota-exceeded', 'reset_at_ms': reset}
    # Unmarked callers cannot complete a hosted upload; their own summaries keep the old shape.
    plain = client.post(base(seg) + f'/uploads/{meta["upload_id"]}/complete', json={}, headers=headers(a))
    assert plain.status_code == 404
    ordinary = upload(client, a, seg, data)
    assert 'error' not in ordinary['job'] and 'hosted_pause' not in ordinary['job']

    # A terminal too-long failure is reported by error and has no pause descriptor.
    with db.transaction(h.config.database_path) as conn:
        conn.execute("UPDATE processing_job SET state='failed', error='audio-too-long', "
                     "hosted_pause_error=NULL, hosted_pause_reset_at=NULL WHERE job_id=?", (job_id,))
    complete = marked_complete(client, a, seg, meta['upload_id'])
    job = complete.json()['job']
    assert job['state'] == 'failed' and job['error'] == 'audio-too-long'
    assert 'hosted_pause' not in job
    duplicate = marked_begin(client, a, seg, meta)
    job = duplicate.json()['segment']['jobs'][0]
    assert job['state'] == 'failed' and job['error'] == 'audio-too-long'
    assert 'hosted_pause' not in job


@pytest.mark.parametrize('state,error', [('retry_wait', 'quota-exceeded'), ('failed', 'audio-too-long')])
def test_marked_lease_expiry_cannot_release_a_hosted_limit(env, state, error):
    h, client, a = env
    enrolled(h, a)
    job = marked_upload(client, a, uid(), opuslog(3000))['job']['job_id']
    with db.transaction(h.config.database_path) as conn:
        conn.execute('UPDATE processing_job SET state=?,error=?,hosted_pause_error=?,lease_expires_at=? WHERE job_id=?',
                     (state, error, error if state == 'retry_wait' else None, h.clock.now_ms() - 100_000, job))
    release = client.post(f'/v1/processing/jobs/{job}/release', json={'reason': 'lease-expired'}, headers=mheaders(a))
    assert (release.status_code, release.json().get('error')) == (409, 'leased')
    assert h.rows('SELECT state,error FROM processing_job WHERE job_id=?', (job,)) == [(state, error)]


def test_incomplete_hosted_upload_is_purged_even_if_phone_never_retries(env):
    from recap_server import deletion
    from recap_server.processing.routes import STALE_UPLOAD_MS

    h, client, a = env
    enrolled(h, a)
    seg, data = uid(), opuslog(3000)
    meta = manifest(data)
    assert marked_begin(client, a, seg, meta).status_code == 200
    upload_id = meta['upload_id']
    put = client.put(f'{base(seg)}/uploads/{upload_id}/chunks/0', content=data,
                     headers=mheaders(a, **{'X-Chunk-Sha256': hashlib.sha256(data).hexdigest()}))
    assert put.status_code == 200, put.text
    scope = scope_of(h, a)
    staged = stores.Store(h.config).path(scope, stores.incoming_path(upload_id, 0))
    assert staged.is_file()
    h.clock.advance(STALE_UPLOAD_MS)
    deletion.cleanup(h.config, h.storage, object_store=False, now_ms=h.clock.now_ms())
    assert not staged.exists()
    assert h.rows('SELECT state FROM processing_upload WHERE upload_id=?', (upload_id,)) == [('abandoned',)]
    assert h.rows('SELECT count(*) FROM processing_segment WHERE account_id=?', (scope,)) == [(0,)]


def test_marked_hosted_audio_round_trip_without_provider(tmp_path):
    from test_processing_end_to_end import FRAMES, World, capture, run_job

    world = World(tmp_path, None, hosted_enabled=True, hosted_budget_microusd=1)
    h = world.h
    with h.client() as client:
        world.client = client
        a = h.account()
        enrolled(h, a)
        usage = client.get('/v1/hosted/usage', headers=mheaders(a)).json()
        assert usage['features'] == ['audio']
        assert usage['request_limits'] == {} and usage['stop_reason'] is None
        start = h.clock.now_ms() + 1
        end = start + FRAMES * 20
        seg, data = uid(), capture(start=start)
        upload = marked_upload(client, a, seg, data, end_ms=end)
        job = upload['job']['job_id']
        scope = scope_of(h, a)
        run_job(world, hosted_speech_loader=world.models.speech())
        feed = client.get('/v1/processing/jobs', headers=mheaders(a))
        assert [(j['job_id'], j['state']) for j in feed.json()['jobs']] == [(job, 'done')]
        result = client.get(f'/v1/processing/jobs/{job}/result', headers=mheaders(a))
        assert result.status_code == 200, result.text
        assert result.json()['segment_uid'] == seg
        assert 'Hello' in ' '.join(piece['text'] for piece in result.json()['pieces'])
        ack = client.post(f'/v1/processing/jobs/{job}/ack', json={'outcome': 'applied'}, headers=mheaders(a))
        assert ack.status_code == 200, ack.text
        assert world.audio(scope, seg) == data
        assert h.rows('SELECT spent_microusd,reserved_microusd FROM hosted_spend_total') == [(0, 0)]

        forget = {'forgets': [{'forget_id': 'round-trip', 'segment_uid': seg, 'start_ms': start, 'end_ms': end}]}
        erased = client.post('/v1/processing/forgets', json=forget, headers=mheaders(a))
        assert erased.status_code == 200, erased.text
        assert erased.json()['forgets'][0]['state'] == 'done'
        assert world.audio(scope, seg) is None


def test_voiceprint_requests_cannot_read_or_delete_other_scope(env):
    from test_processing_voices import document, enrollment, pcm, put, put_audio, sample, vector

    h, client, a = env
    enrolled(h, a)
    audio = pcm()
    for scope_headers, revision, person in (({}, 1, '12'), (MARK, 2, '13')):
        assert put_audio(client, a, 'same', audio, **scope_headers).status_code == 200
        doc = document([sample('1', vector(0), enrollment=enrollment('same', audio))],
                       revision=revision, person=person)
        assert put(client, a, '7', doc, **scope_headers).status_code == 200
    url = '/v1/processing/voices'
    assert client.get(url, headers=headers(a)).json()['profiles'] == [{'profile_key': '7', 'revision': 1}]
    assert client.get(url, headers=mheaders(a)).json()['profiles'] == [{'profile_key': '7', 'revision': 2}]
    assert client.delete(url + '/profiles/7', headers=headers(a)).json() == {
        'server_time_ms': h.clock.now_ms(), 'deleted': True}
    assert client.get(url, headers=mheaders(a)).json()['profiles'] == [{'profile_key': '7', 'revision': 2}]
    assert h.rows('SELECT account_id FROM processing_enrollment') == [(scope_of(h, a),)]
