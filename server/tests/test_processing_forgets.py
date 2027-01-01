"""Cloud processing 1.3, forgets (contract 6.1 and 6.4): the route, its idempotency, and what the queue and the
upload routes do around a deleted or rewritten segment. After a whole-segment forget no row, file or result holds
the segment's audio, and no upload can bring it back.

The data steps are 1.2's real `forget.apply` (audio silenced and stored as a new generation, results filtered)."""
import json

import pytest

from processing_helpers import cipher, files, run_purges, sha, harness as processing_harness
from processing_helpers import (T_START, base, begin, chunks, complete, headers, manifest, opuslog, put_chunk,
                              result_body, uid, upload)
from recap_server import db, hosted_invites
from recap_server.processing import forget as forget_module
from recap_server.processing import queue
from recap_server.processing import store as stores

MIN = 60_000
MARK = {'X-Recap-Processing-Scope': 'hosted'}


@pytest.fixture
def env(tmp_path):
    harness = processing_harness(tmp_path)
    with harness.client() as client:
        yield harness, client, harness.account()


@pytest.fixture
def hosted_env(tmp_path):
    harness = processing_harness(tmp_path, hosted_enabled=True)
    with harness.client() as client:
        yield harness, client, harness.account()


def forget(client, person, *items):
    return client.post('/v1/processing/forgets', json={'forgets': list(items)}, headers=headers(person))


def item(segment_uid, start_ms=T_START, end_ms=T_START + 600_000, forget_id=None):
    return {'forget_id': forget_id or f'fr-{uid()[:8]}-{start_ms}-{end_ms}', 'segment_uid': segment_uid,
            'start_ms': start_ms, 'end_ms': end_ms}


def finish_one(harness, account_id, pieces):
    with db.transaction(harness.config.database_path) as conn:
        job = queue.claim_next(conn, harness.clock.now_ms())
        key = cipher(harness, conn, account_id)
        body = key.encrypt(json.dumps(result_body(job['job_id'], job['segment_uid'], pieces)).encode())
        assert queue.store_result(conn, account_id, job['job_id'], body, harness.clock.now_ms())
    return job


def test_a_whole_segment_forget_removes_everything_derived_and_blocks_any_new_upload(env):
    harness, client, a = env
    seg = uid()
    data = opuslog(3000)
    done = upload(client, a, seg, data)['job']
    finish_one(harness, a.account_id, [{'start_ms': T_START + 10, 'end_ms': T_START + 20, 'text': 'secret'}])
    improve = client.post(base(seg) + '/jobs', json={'kind': 'improve'}, headers=headers(a)).json()['job']
    gone = item(seg, T_START - 1000, T_START + 600_000)
    answer = forget(client, a, gone)
    assert answer.status_code == 200
    # The route runs the account's purges once the forget is stored, so it is already `done`: checked, not assumed.
    assert answer.json()['forgets'] == [{'forget_id': gone['forget_id'], 'state': 'done'}]
    view = client.get(base(seg), headers=headers(a)).json()['segment']
    assert view['present'] is False and view['tombstoned'] is True
    assert view['forgotten'] == [{'start_ms': gone['start_ms'], 'end_ms': gone['end_ms'],
                                  'forget_id': gone['forget_id'], 'state': 'done'}]
    assert files(harness) == []
    assert {j['job_id']: j['state'] for j in view['jobs']} == {done['job_id']: 'done', improve['job_id']: 'cancelled'}
    feed = client.get('/v1/processing/jobs', params={'after': 0}, headers=headers(a)).json()['jobs']
    assert {(j['job_id'], j['state']) for j in feed} >= {(improve['job_id'], 'cancelled')}
    assert client.get(f"/v1/processing/jobs/{done['job_id']}/result", headers=headers(a)).status_code == 404
    for table in ('processing_segment', 'processing_chunk', 'processing_upload', 'processing_result'):
        assert harness.rows(f'SELECT count(*) FROM {table} WHERE account_id = ?', (a.account_id,)) == [(0,)], table
    run_purges(harness)
    assert files(harness) == []
    assert forget(client, a, gone).json()['forgets'] == [{'forget_id': gone['forget_id'], 'state': 'done'}]
    # No upload of the same segment can bring it back, with this file or another.
    for again in (data, opuslog(3000, seed=5)):
        refused = begin(client, a, seg, manifest(again))
        assert (refused.status_code, refused.json()) == (409, {'error': 'segment-deleted'})
    with db.transaction(harness.config.database_path) as conn:
        assert queue.claim_next(conn, harness.clock.now_ms()) is None


def test_a_forget_that_arrives_before_the_upload_still_refuses_it(env):
    _, client, a = env
    seg = uid()
    assert forget(client, a, item(seg, T_START, T_START + 600_000)).json()['forgets'][0]['state'] == 'done'
    view = client.get(base(seg), headers=headers(a)).json()['segment']
    assert view['present'] is False and len(view['forgotten']) == 1
    assert begin(client, a, seg, manifest(opuslog(3000))).json() == {'error': 'segment-deleted'}
    partial = uid()  # A range that covers only part of the later upload does not.
    forget(client, a, item(partial, T_START + 1000, T_START + 2000))
    assert upload(client, a, partial, opuslog(3000))['segment']['generation'] == 0


def test_custody_uuid_uploads_and_forget_blocks_its_replay(env):
    _, client, a = env
    # Shared synthetic receipt with CustodyRecordingIdentityTests: the old filename
    # slice is not a UUID; the app's replacement UUIDv8 needs no server upgrade.
    legacy = '33-8444-555555555555-123456789-17-21'
    seg = '22d8d03a-6a49-89d2-bf68-a579820729fd'
    data = opuslog(3000)
    assert begin(client, a, legacy, manifest(data)).status_code == 404
    assert forget(client, a, item(legacy)).status_code == 422
    assert upload(client, a, seg, data)['segment']['segment_uid'] == seg
    assert forget(client, a, item(seg)).json()['forgets'][0]['state'] == 'done'
    assert begin(client, a, seg, manifest(data)).json() == {'error': 'segment-deleted'}


def test_a_whole_segment_forget_during_an_open_upload_ends_it(env):
    harness, client, a = env
    seg = uid()
    upload(client, a, seg, opuslog(3000, seed=1), process=False)
    data = opuslog(2 * 1024 * 1024 + 1, seed=2)
    meta = manifest(data)
    begin(client, a, seg, meta)
    put_chunk(client, a, seg, meta['upload_id'], 0, chunks(data)[0])
    forget(client, a, item(seg))
    assert put_chunk(client, a, seg, meta['upload_id'], 1, chunks(data)[1]).json() == {'error': 'segment-deleted'}
    assert complete(client, a, seg, meta['upload_id']).json() == {'error': 'segment-deleted'}
    run_purges(harness)
    assert files(harness) == []  # The open upload's incoming chunk went too.


def test_a_partial_forget_rewrites_the_generation_and_remakes_the_open_job(env):
    harness, client, a = env
    seg = uid()
    first = upload(client, a, seg, opuslog(30000))['job']  # About 5.6 s of records, so the range below has sound.
    done = finish_one(harness, a.account_id, [
        {'start_ms': T_START + 1000, 'end_ms': T_START + 2000, 'text': 'kept'},
        {'start_ms': T_START + 5000, 'end_ms': T_START + 6000, 'text': 'forgotten'}])
    assert done['job_id'] == first['job_id']
    improve = client.post(base(seg) + '/jobs', json={'kind': 'improve'}, headers=headers(a)).json()['job']
    harness.clock.advance(MIN)
    answer = forget(client, a, item(seg, T_START + 4000, T_START + 7000))
    assert answer.json()['forgets'][0]['state'] == 'done'  # Generation 0's files are purged already.
    assert {p.parent.name for p in files(harness)} == {'1'}
    view = client.get(base(seg), headers=headers(a)).json()['segment']
    assert view['present'] is True and view['generation'] == 1
    jobs = {j['job_id']: j for j in queue.segment_jobs(harness.connect(), a.account_id, seg)}
    assert jobs[improve['job_id']]['state'] == 'cancelled'
    remade = [j for j in jobs.values() if j['state'] == 'queued']
    assert len(remade) == 1 and remade[0]['kind'] == 'improve' and remade[0]['generation'] == 1
    assert remade[0]['lease_expires_at'] == improve['lease_expires_at']  # A rewrite never extends the server's claim.
    assert jobs[first['job_id']]['state'] == 'done'
    texts = [p['text'] for p in client.get(f"/v1/processing/jobs/{first['job_id']}/result",
                                           headers=headers(a)).json()['pieces']]
    assert texts == ['kept']


def test_an_upload_open_across_a_server_rewrite_is_refused_and_a_fresh_one_works(env):
    harness, client, a = env
    seg = uid()
    upload(client, a, seg, opuslog(3000, seed=1), process=False)
    data = opuslog(3000, seed=2)
    meta = manifest(data)
    begin(client, a, seg, meta)  # Planned as generation 1.
    put_chunk(client, a, seg, meta['upload_id'], 0, data)
    forget(client, a, item(seg, T_START + 100, T_START + 200))  # The server rewrites to generation 1 first.
    assert complete(client, a, seg, meta['upload_id']).json() == {'error': 'conflict'}
    # The phone re-uploads its own rewritten file (the range silenced, R63): a new version, which the tombstone no
    # longer changes. Its raw bytes again would be masked at complete, one generation further on.
    rewritten = forget_module.silence(data, [(T_START + 100, T_START + 200)])
    assert upload(client, a, seg, rewritten)['segment']['generation'] == 2
    assert upload(client, a, uid(), data)['segment']['generation'] == 0


def test_a_forget_before_an_uploads_first_chunk_stays_pending_until_that_upload_ends(env):
    from recap_server import deletion
    harness, client, a = env
    # Completed: the chunks sent after the forget are masked at complete, then the forget is done.
    seg, data = uid(), opuslog(3000, seed=3)
    meta = manifest(data)
    begin(client, a, seg, meta)
    answer = forget(client, a, item(seg, T_START + 100, T_START + 200, forget_id='fr-early'))
    assert answer.json()['forgets'] == [{'forget_id': 'fr-early', 'state': 'pending'}], 'chunks may still come'
    put_chunk(client, a, seg, meta['upload_id'], 0, data)
    complete(client, a, seg, meta['upload_id'])
    run_purges(harness)
    assert harness.rows("SELECT state FROM processing_forget WHERE forget_id = 'fr-early'") == [('done',)]
    # Interrupted: the forget stays pending until the 7-day sweep abandons the upload and purges its chunk.
    seg, data = uid(), opuslog(3000, seed=4)
    meta = manifest(data)
    begin(client, a, seg, meta)
    forget(client, a, item(seg, T_START + 100, T_START + 200, forget_id='fr-cut'))
    put_chunk(client, a, seg, meta['upload_id'], 0, data)
    deletion.cleanup(harness.config, harness.storage, object_store=False, now_ms=harness.clock.now_ms())
    assert harness.rows("SELECT state FROM processing_forget WHERE forget_id = 'fr-cut'") == [('pending',)]
    harness.clock.advance(7 * 24 * 3600 * 1000)
    deletion.cleanup(harness.config, harness.storage, object_store=False, now_ms=harness.clock.now_ms())
    assert harness.rows("SELECT state FROM processing_forget WHERE forget_id = 'fr-cut'") == [('done',)]
    assert not [f for f in files(harness) if '/incoming/' in str(f)]


def test_forgets_are_idempotent_by_id_and_checked(env, monkeypatch):
    harness, client, a = env
    calls = []
    real = forget_module.apply

    def counting(*args, **kwargs):
        calls.append(1)
        return real(*args, **kwargs)
    monkeypatch.setattr(forget_module, 'apply', counting)
    seg = uid()
    one = item(seg, T_START + 1, T_START + 2)
    anchor = {'forget_id': 'fr-9-1-2', 'segment_uid': 'enrollment:abc-1', 'start_ms': 1, 'end_ms': 2}
    answer = forget(client, a, one, one, anchor).json()['forgets']
    assert [f['forget_id'] for f in answer] == [one['forget_id'], anchor['forget_id']]
    assert len(calls) == 2
    again = forget(client, a, one).json()['forgets']  # A repeat is applied again (idempotent), and changes nothing.
    assert len(calls) == 3 and again == [answer[0]]
    assert harness.rows('SELECT count(*) FROM processing_forget WHERE account_id = ?', (a.account_id,)) == [(2,)]
    changed = forget(client, a, {**one, 'end_ms': one['end_ms'] + 1})  # The same id for another range.
    assert (changed.status_code, changed.json()) == (409, {'error': 'conflict'})
    assert forget(client, a).json()['forgets'] == []
    assert forget(client, a, *[item(uid()) for _ in range(501)]).json() == {'error': 'invalid', 'fields': ['forgets']}
    for bad, field in (({**one, 'forget_id': 'has space'}, 'forget_id'), ({**one, 'segment_uid': 'x'}, 'segment_uid'),
                       ({**one, 'end_ms': one['start_ms']}, 'end_ms'), ({**one, 'start_ms': -1}, 'start_ms')):
        assert forget(client, a, bad).json() == {'error': 'invalid', 'fields': [field]}
    reader = harness.session(a)
    assert forget(client, reader, item(seg)).json() == {'error': 'not-writer'}
    assert client.post('/v1/processing/forgets', json={'forgets': []}, headers=a.headers).status_code == 422


def _results_texts(client, a, job_id):
    return [p['text'] for p in client.get(f'/v1/processing/jobs/{job_id}/result', headers=headers(a)).json()['pieces']]


def test_a_missing_local_chunk_leaves_its_forget_pending_and_never_blocks_the_batch(env):
    """Audit F4-11: after a fresh-volume restore a hot segment can have its row but no local chunk file. A partial
    forget on it must not roll back the other forgets sent with it (the phone would resend the same batch forever):
    its tombstone is kept, its results are filtered now, and it stays pending (never assumed done) until the audio is
    there to rewrite."""
    from recap_server.processing import store as stores
    harness, client, a = env
    lost, other = uid(), uid()
    upload(client, a, lost, opuslog(30000, seed=1))
    finish_one(harness, a.account_id, [{'start_ms': T_START + 1000, 'end_ms': T_START + 2000, 'text': 'kept'},
                                       {'start_ms': T_START + 5000, 'end_ms': T_START + 6000, 'text': 'forgotten'}])
    lost_job = queue.segment_jobs(harness.connect(), a.account_id, lost)[0]['job_id']
    upload(client, a, other, opuslog(3000, seed=2))
    held = harness.rows('SELECT file FROM processing_chunk WHERE account_id = ? AND segment_uid = ?',
                        (a.account_id, lost))
    saved = {}
    for (file,) in held:
        path = stores.Store(harness.config).path(a.account_id, file)
        saved[path] = path.read_bytes()
        path.unlink()
    partial = item(lost, T_START + 4000, T_START + 7000, forget_id='fr-lost')
    whole = item(other, T_START - 1000, T_START + 600_000, forget_id='fr-other')
    answer = forget(client, a, partial, whole)
    assert answer.status_code == 200, answer.text
    assert {f['forget_id']: f['state'] for f in answer.json()['forgets']} == {'fr-lost': 'pending', 'fr-other': 'done'}
    assert harness.rows('SELECT count(*) FROM processing_segment WHERE account_id = ? AND segment_uid = ?',
                        (a.account_id, other)) == [(0,)]
    assert harness.rows("SELECT state FROM processing_forget WHERE forget_id = 'fr-lost'") == [('pending',)]
    assert _results_texts(client, a, lost_job) == ['kept']  # Results are filtered before the audio is back.
    # Maintenance keeps it pending while the file is missing, and finishes it once the audio is there again.
    from recap_server import deletion
    deletion.cleanup(harness.config, harness.storage, object_store=False, now_ms=harness.clock.now_ms())
    assert harness.rows("SELECT state FROM processing_forget WHERE forget_id = 'fr-lost'") == [('pending',)]
    for path, data in saved.items():
        path.write_bytes(data)
    deletion.cleanup(harness.config, harness.storage, object_store=False, now_ms=harness.clock.now_ms())
    deletion.cleanup(harness.config, harness.storage, object_store=False, now_ms=harness.clock.now_ms())
    assert harness.rows("SELECT state FROM processing_forget WHERE forget_id = 'fr-lost'") == [('done',)]
    assert harness.rows('SELECT generation FROM processing_segment WHERE account_id = ? AND segment_uid = ?',
                        (a.account_id, lost)) == [(1,)]


def test_an_unexpected_failure_applying_one_forget_keeps_its_tombstone_and_the_rest_of_the_batch(env, monkeypatch):
    """One segment's failure never rolls back the batch: its tombstone stays (pending, retried by maintenance) and the
    other forgets commit."""
    harness, client, a = env
    broken, other = uid(), uid()
    upload(client, a, broken, opuslog(3000, seed=3))
    upload(client, a, other, opuslog(3000, seed=4))
    real = forget_module._enforce_audio

    def failing(conn, config, cipher, account_id, segment_uid, *args):
        if segment_uid == broken:
            raise RuntimeError('boom')
        return real(conn, config, cipher, account_id, segment_uid, *args)
    monkeypatch.setattr(forget_module, '_enforce_audio', failing)
    answer = forget(client, a, item(broken, forget_id='fr-broken'), item(other, forget_id='fr-fine'))
    assert answer.status_code == 200, answer.text
    assert {f['forget_id']: f['state'] for f in answer.json()['forgets']} == {'fr-broken': 'pending',
                                                                             'fr-fine': 'done'}
    assert harness.rows("SELECT state FROM processing_forget WHERE forget_id = 'fr-broken'") == [('pending',)]
    monkeypatch.setattr(forget_module, '_enforce_audio', real)
    from recap_server import deletion
    deletion.cleanup(harness.config, harness.storage, object_store=False, now_ms=harness.clock.now_ms())
    deletion.cleanup(harness.config, harness.storage, object_store=False, now_ms=harness.clock.now_ms())
    assert harness.rows("SELECT state FROM processing_forget WHERE forget_id = 'fr-broken'") == [('done',)]


def test_a_failure_after_the_rewrite_leaves_no_untracked_audio_and_settles_later(env, monkeypatch):
    """A partial forget whose rewrite wrote the next generation's files, then failed later in the same apply: the
    rollback leaves no file that no row names (nothing would ever purge it), and maintenance finishes the forget."""
    harness, client, a = env
    seg = uid()
    upload(client, a, seg, opuslog(30000, seed=5))
    real = forget_module._filter_results

    def failing(*args, **kwargs):
        raise RuntimeError('boom')
    monkeypatch.setattr(forget_module, '_filter_results', failing)
    answer = forget(client, a, item(seg, T_START + 4000, T_START + 7000, forget_id='fr-late'))
    assert answer.json()['forgets'] == [{'forget_id': 'fr-late', 'state': 'pending'}]
    assert harness.rows('SELECT generation FROM processing_segment WHERE account_id = ? AND segment_uid = ?',
                        (a.account_id, seg)) == [(0,)]
    assert {p.parent.name for p in files(harness) if seg in str(p)} == {'0'}
    monkeypatch.setattr(forget_module, '_filter_results', real)
    from recap_server import deletion
    deletion.cleanup(harness.config, harness.storage, object_store=False, now_ms=harness.clock.now_ms())
    deletion.cleanup(harness.config, harness.storage, object_store=False, now_ms=harness.clock.now_ms())
    assert harness.rows("SELECT state FROM processing_forget WHERE forget_id = 'fr-late'") == [('done',)]
    assert {p.parent.name for p in files(harness) if seg in str(p)} == {'1'}


# -- Upload bytes on disk after a crash, before the SQLite change that names them committed. -------------------------

def mheaders(person, **extra):
    return headers(person, **MARK, **extra)


def marked_forget(client, person, *items):
    return client.post('/v1/processing/forgets', json={'forgets': list(items)}, headers=mheaders(person))


def enroll(harness, person):
    with db.transaction(harness.config.database_path) as conn:
        hosted_invites.enroll(conn, person.account_id, now_ms=harness.clock.now_ms())


def scope_of(harness, person):
    return harness.rows('SELECT storage_account_id FROM hosted_enrollment WHERE account_id=?',
                        (person.account_id,))[0][0]


def staged_path(harness, account_id, upload_id, index=0):
    return stores.Store(harness.config).path(account_id, stores.incoming_path(upload_id, index))


def write_staged(harness, account_id, segment_uid, upload_id, data, *, index=0, generation=0):
    """A chunk whose bytes reached the incoming directory but whose next_index update did not commit."""
    with db.transaction(harness.config.database_path) as conn:
        key = cipher(harness, conn, account_id)
    stores.Store(harness.config).write(key, stores.audio_ident(account_id, segment_uid, generation, index),
                                       stores.incoming_path(upload_id, index), data)


def move_to_final(harness, account_id, segment_uid, upload_id, generation, index=0):
    """A chunk complete moved into its final generation, then the transaction rolled back with the process gone."""
    stores.Store(harness.config).move(account_id, stores.incoming_path(upload_id, index),
                                      stores.audio_path(segment_uid, generation, index))


def test_a_forget_removes_staged_chunks_written_before_next_index_committed_and_keeps_other_segments(env):
    harness, client, a = env
    seg, other = uid(), uid()
    data, other_data = opuslog(3000), opuslog(3000, seed=2)
    meta, other_meta = manifest(data), manifest(other_data)
    assert begin(client, a, seg, meta).status_code == 200
    assert begin(client, a, other, other_meta).status_code == 200
    write_staged(harness, a.account_id, seg, meta['upload_id'], data)
    write_staged(harness, a.account_id, other, other_meta['upload_id'], other_data)
    staged, other_staged = staged_path(harness, a.account_id, meta['upload_id']), staged_path(
        harness, a.account_id, other_meta['upload_id'])
    assert staged.is_file() and other_staged.is_file()
    answer = forget(client, a, item(seg))
    assert answer.status_code == 200
    assert answer.json()['forgets'][0]['state'] == 'done'
    assert not staged.exists()
    assert other_staged.is_file()


def test_a_forget_removes_a_killed_writes_temp_file_in_the_uploads_incoming_directory(env):
    harness, client, a = env
    seg, other = uid(), uid()
    data, other_data = opuslog(3000), opuslog(3000, seed=2)
    meta, other_meta = manifest(data), manifest(other_data)
    assert begin(client, a, seg, meta).status_code == 200
    assert begin(client, a, other, other_meta).status_code == 200
    temp = staged_path(harness, a.account_id, meta['upload_id']).parent / ('.tmp-' + 'a' * 32)
    other_temp = staged_path(harness, a.account_id, other_meta['upload_id']).parent / ('.tmp-' + 'b' * 32)
    temp.parent.mkdir(parents=True, exist_ok=True)
    other_temp.parent.mkdir(parents=True, exist_ok=True)
    temp.write_bytes(b'killed before replace')
    other_temp.write_bytes(b'not this segment')
    answer = forget(client, a, item(seg))
    assert answer.status_code == 200
    assert answer.json()['forgets'][0]['state'] == 'done'
    assert not temp.exists()
    assert other_temp.is_file()


def test_a_forget_removes_chunks_moved_before_upload_complete_committed(env):
    harness, client, a = env
    seg, data = uid(), opuslog(3000)
    meta = manifest(data)
    assert begin(client, a, seg, meta).status_code == 200
    assert put_chunk(client, a, seg, meta['upload_id'], 0, data).status_code == 200
    move_to_final(harness, a.account_id, seg, meta['upload_id'], 0)
    final = stores.Store(harness.config).path(a.account_id, stores.audio_path(seg, 0, 0))
    assert final.is_file()
    answer = forget(client, a, item(seg))
    assert answer.status_code == 200
    assert answer.json()['forgets'][0]['state'] == 'done'
    assert not final.exists()


def test_a_forget_removes_orphans_left_by_an_abandoned_upload(env):
    harness, client, a = env
    seg, data = uid(), opuslog(3000)
    meta = manifest(data)
    assert begin(client, a, seg, meta).status_code == 200
    assert put_chunk(client, a, seg, meta['upload_id'], 0, data).status_code == 200
    move_to_final(harness, a.account_id, seg, meta['upload_id'], 0)
    with db.transaction(harness.config.database_path) as conn:
        conn.execute("UPDATE processing_upload SET state = 'abandoned' WHERE account_id = ? AND upload_id = ?",
                     (a.account_id, meta['upload_id']))
    final = stores.Store(harness.config).path(a.account_id, stores.audio_path(seg, 0, 0))
    assert final.is_file()
    answer = forget(client, a, item(seg))
    assert answer.status_code == 200
    assert answer.json()['forgets'][0]['state'] == 'done'
    assert not final.exists()


def marked_upload(client, person, segment_uid, data):
    meta = manifest(data)
    answer = client.post(base(segment_uid) + '/uploads', json=meta, headers=mheaders(person))
    assert answer.status_code == 200, answer.text
    for index, piece in enumerate(chunks(data)):
        answer = client.put(f'{base(segment_uid)}/uploads/{meta["upload_id"]}/chunks/{index}', content=piece,
                            headers=mheaders(person, **{'X-Chunk-Sha256': sha(piece)}))
        assert answer.status_code == 200, answer.text
    answer = client.post(f'{base(segment_uid)}/uploads/{meta["upload_id"]}/complete', json={},
                         headers=mheaders(person))
    assert answer.status_code == 200, answer.text
    return answer.json()


@pytest.mark.parametrize('kind', ['staged', 'moved'])
def test_a_hosted_partial_forget_discards_overlapping_staged_upload_audio(hosted_env, kind):
    harness, client, a = hosted_env
    enroll(harness, a)
    seg, other = uid(), uid()
    data, other_data = opuslog(3000), opuslog(3000, seed=2)
    meta, other_meta = manifest(data), manifest(other_data)
    assert client.post(base(seg) + '/uploads', json=meta, headers=mheaders(a)).status_code == 200
    assert client.post(base(other) + '/uploads', json=other_meta, headers=mheaders(a)).status_code == 200
    scope = scope_of(harness, a)
    if kind == 'staged':
        write_staged(harness, scope, seg, meta['upload_id'], data)
        write_staged(harness, scope, other, other_meta['upload_id'], other_data)
        leftover = staged_path(harness, scope, meta['upload_id'])
        neighbour = staged_path(harness, scope, other_meta['upload_id'])
    else:
        for target, upload_id, piece in ((seg, meta['upload_id'], data), (other, other_meta['upload_id'], other_data)):
            answer = client.put(f'{base(target)}/uploads/{upload_id}/chunks/0', content=piece,
                                headers=mheaders(a, **{'X-Chunk-Sha256': sha(piece)}))
            assert answer.status_code == 200, answer.text
            move_to_final(harness, scope, target, upload_id, 0)
        leftover = stores.Store(harness.config).path(scope, stores.audio_path(seg, 0, 0))
        neighbour = stores.Store(harness.config).path(scope, stores.audio_path(other, 0, 0))
    assert leftover.is_file() and neighbour.is_file()
    answer = marked_forget(client, a, item(seg, T_START + 20, T_START + 40))
    assert answer.status_code == 200, answer.text
    assert answer.json()['forgets'][0]['state'] == 'done'
    assert not leftover.exists()
    assert neighbour.is_file()
    assert harness.rows('SELECT count(*) FROM processing_upload WHERE account_id=? AND upload_id=?',
                        (scope, meta['upload_id'])) == [(0,)]


def test_a_partial_forget_waits_for_an_open_upload_with_an_uncommitted_staged_chunk(env):
    from recap_server import deletion
    harness, client, a = env
    seg = uid()
    upload(client, a, seg, opuslog(30000, seed=1))
    staged_data = opuslog(3000, seed=2)
    meta = manifest(staged_data)
    assert begin(client, a, seg, meta).status_code == 200
    write_staged(harness, a.account_id, seg, meta['upload_id'], staged_data, generation=1)
    staged = staged_path(harness, a.account_id, meta['upload_id'])
    assert staged.is_file()
    answer = forget(client, a, item(seg, T_START + 4000, T_START + 7000, forget_id='fr-open'))
    assert answer.status_code == 200
    assert answer.json()['forgets'] == [{'forget_id': 'fr-open', 'state': 'pending'}]
    assert staged.is_file()
    harness.clock.advance(7 * 24 * 3600 * 1000)
    deletion.cleanup(harness.config, harness.storage, object_store=False, now_ms=harness.clock.now_ms())
    deletion.cleanup(harness.config, harness.storage, object_store=False, now_ms=harness.clock.now_ms())
    assert harness.rows("SELECT state FROM processing_forget WHERE forget_id = 'fr-open'") == [('done',)]
    assert not staged.exists()


@pytest.mark.parametrize('kind', ['staged', 'moved'])
def test_a_hosted_partial_forget_keeps_non_forgotten_audio_from_a_completed_copy(hosted_env, kind):
    harness, client, a = hosted_env
    enroll(harness, a)
    seg, data = uid(), opuslog(30000, seed=1)
    marked_upload(client, a, seg, data)
    scope = scope_of(harness, a)
    staged_data = opuslog(3000, seed=9)
    meta = manifest(staged_data)
    assert client.post(base(seg) + '/uploads', json=meta, headers=mheaders(a)).status_code == 200
    if kind == 'moved':
        answer = client.put(f'{base(seg)}/uploads/{meta["upload_id"]}/chunks/0', content=staged_data,
                            headers=mheaders(a, **{'X-Chunk-Sha256': sha(staged_data)}))
        assert answer.status_code == 200, answer.text
        move_to_final(harness, scope, seg, meta['upload_id'], 1)
        leftover = stores.Store(harness.config).path(scope, stores.audio_path(seg, 1, 0))
    else:
        write_staged(harness, scope, seg, meta['upload_id'], staged_data, generation=1)
        leftover = staged_path(harness, scope, meta['upload_id'])
    assert leftover.is_file()
    range_ = (T_START + 4000, T_START + 7000)
    answer = marked_forget(client, a, item(seg, *range_))
    assert answer.status_code == 200, answer.text
    assert answer.json()['forgets'][0]['state'] == 'done'
    assert not staged_path(harness, scope, meta['upload_id']).exists()
    with db.transaction(harness.config.database_path) as conn:
        key = cipher(harness, conn, scope)
    stored = stores.Store(harness.config).read(key, stores.audio_ident(scope, seg, 1, 0),
                                               stores.audio_path(seg, 1, 0))
    assert stored == forget_module.silence(data, [range_])


def test_completed_upload_metadata_is_not_required_to_forget_its_audio(env):
    harness, client, person = env
    segment, data = uid(), opuslog(3000)
    upload(client, person, segment, data)
    with db.transaction(harness.config.database_path) as conn:
        conn.execute("UPDATE processing_upload SET manifest = ? WHERE account_id = ? AND segment_uid = ?",
                     (b'unreadable completed manifest', person.account_id, segment))

    response = forget(client, person, item(segment))
    assert response.status_code == 200
    assert response.json()['forgets'][0]['state'] == 'done'
    assert not any(segment in str(path) for path in files(harness))


def test_a_hosted_whole_forget_removes_jobs_results_and_audio_without_touching_ordinary_storage(hosted_env):
    harness, client, a = hosted_env
    seg, data = uid(), opuslog(3000)
    ordinary = upload(client, a, seg, data)['job']
    finish_one(harness, a.account_id, [])
    enroll(harness, a)
    hosted = marked_upload(client, a, seg, data)['job']
    scope = scope_of(harness, a)
    finish_one(harness, scope, [])
    feed = client.get('/v1/processing/jobs', params={'after': 0}, headers=mheaders(a)).json()
    cursor = feed['cursor']
    purged = item(seg, T_START, manifest(data)['end_ms'])
    for _ in range(2):
        answer = marked_forget(client, a, purged)
        assert answer.status_code == 200, answer.text
        assert answer.json()['forgets'] == [{'forget_id': purged['forget_id'], 'state': 'done'}]
    for table in ('processing_job', 'processing_result', 'processing_upload', 'processing_segment', 'processing_chunk'):
        assert harness.rows(f'SELECT count(*) FROM {table} WHERE account_id=? AND segment_uid=?', (scope, seg)) == [(0,)], table
    assert not stores.Store(harness.config).path(scope, stores.audio_path(seg, 0, 0)).exists()
    assert stores.Store(harness.config).path(a.account_id, stores.audio_path(seg, 0, 0)).is_file()
    assert harness.rows('SELECT job_id FROM processing_job WHERE segment_uid=?', (seg,)) == [(ordinary['job_id'],)]
    assert client.get(f"/v1/processing/jobs/{hosted['job_id']}/result", headers=mheaders(a)).status_code == 404

    next_recording = marked_upload(client, a, uid(), opuslog(3000, seed=2))['job']
    feed = client.get('/v1/processing/jobs', params={'after': cursor}, headers=mheaders(a)).json()
    assert feed['cursor'] > cursor
    assert [job['job_id'] for job in feed['jobs']] == [next_recording['job_id']]
