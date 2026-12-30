"""Cloud processing 1.3, upload (contract 1.1 to 1.7): resumable, idempotent,
bounded, encrypted, writer-only, refused below the disk floor while polls still answer.

Runs against 1.2's real store, keys and forget."""
import pytest

from conftest import footprint, journal_key, put, sha
from processing_helpers import harness as processing_harness
from processing_helpers import (T_START, account_dir, base, begin, chunks, complete, files, headers, manifest,
                               opuslog, put_chunk, remove_master_key, run_purges, uid, upload)
from recap_server.processing import queue
from recap_server.processing.routes import CHUNK_BYTES

MIB = 1024 * 1024


@pytest.fixture
def env(tmp_path):
    harness = processing_harness(tmp_path)
    with harness.client() as client:
        yield harness, client, harness.account()


def test_an_upload_is_stored_encrypted_under_its_generation_and_makes_one_job(env):
    harness, client, a = env
    data = opuslog(2 * MIB + 5000)
    seg = uid()
    answer = upload(client, a, seg, data)
    k = harness.clock.now_ms()
    assert answer['segment'] == {'segment_uid': seg, 'generation': 0, 'sha256': sha(data), 'tier': 'hot'}
    assert answer['job']['state'] == 'queued'
    assert answer['job']['lease_expires_at'] == k + 30 * 60 * 1000
    assert answer['server_time_ms'] == k
    stored = files(harness)
    assert [p.relative_to(account_dir(harness, a.account_id)).as_posix() for p in stored] == [
        f'audio/{seg}/0/0.rcp', f'audio/{seg}/0/1.rcp', f'audio/{seg}/0/2.rcp']
    for path in stored:  # No plaintext touches disk: not the header, not any slice of the audio.
        stored = path.read_bytes()
        assert b'RCAPOPUS' not in stored and data[1000:1064] not in stored and data[-64:] not in stored
    assert harness.rows('SELECT generation, idx, location FROM processing_chunk WHERE account_id = ? ORDER BY idx',
                        (a.account_id,)) == [(0, 0, 'local'), (0, 1, 'local'), (0, 2, 'local')]
    assert harness.rows('SELECT count(*) FROM processing_job WHERE account_id = ?', (a.account_id,)) == [(1,)]
    view = client.get(base(seg), headers=headers(a)).json()['segment']
    assert (view['present'], view['generation'], view['bytes'], view['phone_sha256']) == (True, 0, len(data), sha(data))
    assert [j['state'] for j in view['jobs']] == ['queued']


def test_begin_resumes_the_same_manifest_and_refuses_a_changed_one(env):
    _, client, a = env
    data, seg = opuslog(MIB + 10), uid()
    meta = manifest(data)
    first = begin(client, a, seg, meta)
    assert first.status_code == 200
    assert first.json()['upload'] == {'upload_id': meta['upload_id'], 'state': 'receiving', 'next_index': 0,
                                      'chunk_count': 2, 'chunk_bytes': CHUNK_BYTES}
    assert put_chunk(client, a, seg, meta['upload_id'], 0, chunks(data)[0]).status_code == 200
    again = begin(client, a, seg, meta)
    assert again.status_code == 200 and again.json()['upload']['next_index'] == 1
    status = client.get(base(seg) + '/uploads', params={'upload_id': meta['upload_id']}, headers=headers(a))
    assert status.json()['upload']['next_index'] == 1
    assert begin(client, a, seg, {**meta, 'sha256': '0' * 64}).json() == {'error': 'conflict'}
    assert begin(client, a, uid(), meta).json() == {'error': 'conflict'}
    assert client.get(base(seg) + '/uploads', params={'upload_id': uid()}, headers=headers(a)).status_code == 404


def test_chunks_are_taken_in_order_and_a_replay_must_be_the_same_bytes(env):
    _, client, a = env
    data, seg = opuslog(2 * MIB + 7), uid()
    meta = manifest(data)
    begin(client, a, seg, meta)
    parts = chunks(data)
    up = meta['upload_id']
    assert put_chunk(client, a, seg, up, 1, parts[1]).json() == {'error': 'conflict'}
    assert put_chunk(client, a, seg, up, 0, parts[0]).json()['upload']['next_index'] == 1
    assert put_chunk(client, a, seg, up, 0, parts[0]).json()['upload']['next_index'] == 1  # The replay rule.
    changed = bytes([parts[0][0] ^ 1]) + parts[0][1:]
    assert put_chunk(client, a, seg, up, 0, changed).json() == {'error': 'conflict'}
    wrong_sha = client.put(f'{base(seg)}/uploads/{up}/chunks/1', content=parts[1],
                           headers=headers(a, **{'X-Chunk-Sha256': '0' * 64}))
    assert wrong_sha.json() == {'error': 'invalid', 'fields': ['x-chunk-sha256']}
    assert put_chunk(client, a, seg, up, 1, parts[1][:-1]).json() == {'error': 'invalid', 'fields': ['body']}
    assert put_chunk(client, a, seg, up, 3, parts[2]).json() == {'error': 'conflict'}
    assert put_chunk(client, a, seg, uid(), 0, parts[0]).status_code == 404
    assert put_chunk(client, a, uid(), up, 0, parts[0]).status_code == 404
    for index in (1, 2):
        assert put_chunk(client, a, seg, up, index, parts[index]).status_code == 200
    assert complete(client, a, seg, up).status_code == 200
    # After complete a replay still answers, and still compares.
    assert put_chunk(client, a, seg, up, 2, parts[2]).json()['upload']['state'] == 'complete'
    assert put_chunk(client, a, seg, up, 2, bytes([parts[2][0] ^ 1]) + parts[2][1:]).json() == {'error': 'conflict'}


def test_complete_needs_every_chunk_and_the_right_file(env):
    harness, client, a = env
    data, seg = opuslog(MIB + 100), uid()
    meta = manifest(data, sha256='1' * 64)  # Chunks carry their own sha; only complete sees the whole-file one.
    begin(client, a, seg, meta)
    assert put_chunk(client, a, seg, meta['upload_id'], 0, chunks(data)[0]).status_code == 200
    assert complete(client, a, seg, meta['upload_id']).json() == {'error': 'conflict'}
    assert put_chunk(client, a, seg, meta['upload_id'], 1, chunks(data)[1]).status_code == 200
    assert complete(client, a, seg, meta['upload_id']).json() == {'error': 'invalid', 'fields': ['sha256']}
    assert harness.rows('SELECT state FROM processing_upload WHERE upload_id = ?', (meta['upload_id'],)) == [('abandoned',)]
    assert harness.rows('SELECT count(*) FROM processing_purge WHERE account_id = ?', (a.account_id,)) == [(2,)]
    assert harness.rows('SELECT count(*) FROM processing_segment') == [(0,)]
    run_purges(harness)
    assert files(harness) == []
    # The header must match the manifest: its start is the segment's start.
    shifted = opuslog(5000, start_ms=T_START + 1)
    meta = manifest(shifted, start_ms=T_START)
    begin(client, a, seg, meta)
    put_chunk(client, a, seg, meta['upload_id'], 0, shifted)
    assert complete(client, a, seg, meta['upload_id']).json() == {'error': 'invalid', 'fields': ['start_ms']}
    assert upload(client, a, seg, data)['segment']['generation'] == 0  # A fresh upload id works.


def test_complete_twice_answers_the_same_and_makes_no_second_job(env):
    harness, client, a = env
    data, seg = opuslog(4000), uid()
    meta = manifest(data)
    first = upload(client, a, seg, data, upload_id=meta['upload_id'])
    again = complete(client, a, seg, meta['upload_id'])
    assert again.status_code == 200 and again.json()['job'] == first['job']
    assert harness.rows('SELECT count(*) FROM processing_job') == [(1,)]


def test_the_same_file_again_is_a_duplicate_and_promotes_keep_only_once(env):
    harness, client, a = env
    data, seg = opuslog(4000), uid()
    assert upload(client, a, seg, data, process=False)['job'] is None
    keep = begin(client, a, seg, manifest(data, process=False)).json()
    assert keep['upload']['state'] == 'duplicate' and keep['segment']['jobs'] == []
    promoted = begin(client, a, seg, manifest(data, process=True)).json()
    assert promoted['upload']['state'] == 'duplicate'
    assert [j['state'] for j in promoted['segment']['jobs']] == ['queued']
    begin(client, a, seg, manifest(data, process=True))
    assert harness.rows('SELECT count(*) FROM processing_job') == [(1,)]
    assert harness.rows('SELECT count(*) FROM processing_upload') == [(1,)]  # A duplicate creates no upload.


def test_a_new_version_replaces_the_old_generation_and_its_open_job(env):
    harness, client, a = env
    seg = uid()
    first = upload(client, a, seg, opuslog(MIB + 1, seed=1))
    harness.clock.advance(60_000)
    second = upload(client, a, seg, opuslog(MIB + 1, seed=2))
    assert second['segment']['generation'] == 1
    assert second['job']['job_id'] != first['job']['job_id']
    assert second['job']['lease_expires_at'] == harness.clock.now_ms() + queue.LEASE_AT_UPLOAD_MS
    states = dict(harness.rows('SELECT job_id, state FROM processing_job'))
    assert states == {first['job']['job_id']: 'cancelled', second['job']['job_id']: 'queued'}
    assert sorted(harness.rows('SELECT state FROM processing_upload')) == [('complete',), ('superseded',)]
    run_purges(harness)
    names = [p.relative_to(account_dir(harness, a.account_id)).as_posix() for p in files(harness)]
    assert names == [f'audio/{seg}/1/0.rcp', f'audio/{seg}/1/1.rcp']


def test_a_second_open_upload_of_a_segment_abandons_the_first(env):
    harness, client, a = env
    seg, data = uid(), opuslog(MIB + 3)
    old = manifest(data)
    begin(client, a, seg, old)
    put_chunk(client, a, seg, old['upload_id'], 0, chunks(data)[0])
    upload(client, a, seg, data)
    assert complete(client, a, seg, old['upload_id']).json() == {'error': 'conflict'}
    assert harness.rows('SELECT state FROM processing_upload WHERE upload_id = ?', (old['upload_id'],)) == [('abandoned',)]


def test_uploads_open_for_seven_days_are_abandoned(env):
    harness, client, a = env
    seg, data = uid(), opuslog(MIB + 3)
    old = manifest(data)
    begin(client, a, seg, old)
    put_chunk(client, a, seg, old['upload_id'], 0, chunks(data)[0])
    harness.clock.advance(7 * 24 * 3600 * 1000)
    upload(client, a, uid(), opuslog(3000))
    assert harness.rows('SELECT state FROM processing_upload WHERE upload_id = ?', (old['upload_id'],)) == [('abandoned',)]


def test_the_maintenance_pass_abandons_a_stale_upload_whose_account_never_uploads_again(env):
    from recap_server import deletion
    harness, client, a = env
    seg, data = uid(), opuslog(MIB + 3)
    old = manifest(data)
    begin(client, a, seg, old)
    put_chunk(client, a, seg, old['upload_id'], 0, chunks(data)[0])
    assert files(harness)
    harness.clock.advance(7 * 24 * 3600 * 1000 - 1)
    deletion.cleanup(harness.config, harness.storage, object_store=False, now_ms=harness.clock.now_ms())
    assert harness.rows('SELECT state FROM processing_upload WHERE upload_id = ?', (old['upload_id'],)) == [('receiving',)]
    harness.clock.advance(1)
    deletion.cleanup(harness.config, harness.storage, object_store=False, now_ms=harness.clock.now_ms())
    assert harness.rows('SELECT state FROM processing_upload WHERE upload_id = ?', (old['upload_id'],)) == [('abandoned',)]
    assert files(harness) == [], 'its incoming chunk is purged in the same pass'


def test_the_manifest_is_checked(env):
    _, client, a = env
    data, seg = opuslog(3 * MIB), uid()
    bad = {'codec': 20, 'chunk_bytes': 512 * 1024, 'chunk_count': 4, 'sha256': 'A' * 64, 'process': 1,
           'end_ms': T_START + 900_001, 'recorded_by': 'watch', 'upload_id': 'not-a-uuid',
           'forgotten': [{'start_ms': 5, 'end_ms': 5}], 'private': [{'start_ms': 1, 'end_ms': 2, 'level': 'x'}]}
    for field, value in bad.items():
        answer = begin(client, a, seg, manifest(data, **{field: value}))
        assert answer.status_code == 422, field
        assert answer.json()['fields'] == [field]
    too_big = manifest(data, bytes=64 * MIB + 1, chunk_count=65)
    assert begin(client, a, seg, too_big).json()['fields'] == ['bytes']
    assert begin(client, a, seg.upper(), manifest(data)).status_code == 404
    assert client.post(base(seg) + '/uploads', content=b'[1]', headers=headers(a)).status_code == 422


def test_only_the_writer_with_the_api_header_and_a_working_store_may_upload(env):
    harness, client, a = env
    data, seg = opuslog(3000), uid()
    other = harness.session(a)
    assert begin(client, other, seg, manifest(data)).json() == {'error': 'not-writer'}
    no_header = client.post(base(seg) + '/uploads', json=manifest(data), headers=a.headers)
    assert no_header.json() == {'error': 'invalid', 'fields': ['x-recap-processing-api']}
    old_app = client.post(base(seg) + '/uploads', json=manifest(data), headers={**a.headers,
                                                                            'X-Recap-Processing-Api': '0'})
    assert (old_app.status_code, old_app.json()) == (426, {'error': 'upgrade-required'})
    assert client.post(base(seg) + '/uploads', json=manifest(data)).status_code == 401
    caps = client.get('/v1/processing/capabilities', headers=other.headers).json()
    assert caps['processing'] is True and caps['voices'] is True and caps['api'] == 1  # 1.5's routes are in
    remove_master_key(harness)  # As on the host before the master key is installed (contract 5.2).
    gone = begin(client, a, seg, manifest(data))
    assert (gone.status_code, gone.json()) == (503, {'error': 'processing-unavailable'})
    assert gone.headers['retry-after'] == '5'
    unavailable = client.get('/v1/processing/capabilities', headers=a.headers).json()
    assert unavailable['processing'] is False and unavailable['voices'] is False
    for path in ('/v1/processing/status', '/v1/processing/usage', base(seg)):
        assert client.get(path, headers=headers(a)).json() == {'error': 'processing-unavailable'}, path


def test_below_the_disk_floor_every_upload_step_is_507_while_polls_answer(env):
    harness, client, a = env
    done_seg = uid()
    done = upload(client, a, done_seg, opuslog(3000))
    seg, data = uid(), opuslog(MIB + 9)
    meta = manifest(data)
    begin(client, a, seg, meta)
    put_chunk(client, a, seg, meta['upload_id'], 0, chunks(data)[0])
    harness.disk.free = 0
    assert begin(client, a, uid(), manifest(opuslog(3000))).json() == {'error': 'disk-low'}
    refused = put_chunk(client, a, seg, meta['upload_id'], 1, chunks(data)[1])
    assert (refused.status_code, refused.json()) == (507, {'error': 'disk-low'})
    third, meta2 = uid(), manifest(opuslog(3000))
    harness.disk.free = 1 << 50
    begin(client, a, third, meta2)
    put_chunk(client, a, third, meta2['upload_id'], 0, opuslog(3000))
    harness.disk.free = 0
    assert complete(client, a, third, meta2['upload_id']).json() == {'error': 'disk-low'}
    h = headers(a)
    for path in ('/v1/processing/status', '/v1/processing/jobs', '/v1/processing/usage', '/v1/processing/settings',
                 '/v1/processing/capabilities', base(done_seg)):
        assert client.get(path, headers=h).status_code == 200, path
    release = client.post(f"/v1/processing/jobs/{done['job']['job_id']}/release", json={'reason': 'unreachable'},
                          headers=h)
    assert release.status_code == 200


def test_kept_processing_audio_is_not_charged_to_the_mirror_quota(tmp_path):
    """Kept-forever processing audio is not counted against the per-account mirror
    quota; the disk floor (507 `disk-low`) is the safeguard. An account at its quota still uploads processing audio,
    and processing audio uses none of the quota its mirror objects have."""
    harness = processing_harness(tmp_path, account_quota=2 * footprint(1))
    a = harness.account()
    with harness.client() as client:
        assert put(client, a, journal_key(1), b'x' * 4096).status_code == 201  # Half the quota.
        answer = upload(client, a, uid(), opuslog(2 * MIB + 5))  # Many times the whole quota.
        assert answer['segment']['generation'] == 0
        assert put(client, a, journal_key(2), b'x' * 4096).status_code == 201  # The other half is still free.
        assert put(client, a, journal_key(3), b'x').json() == {'error': 'quota'}  # The quota still holds for objects.
        harness.disk.free = 0  # Below the floor: processing uploads stop.
        refused = begin(client, a, uid(), manifest(opuslog(3000)))
        assert (refused.status_code, refused.json()) == (507, {'error': 'disk-low'})


def test_bodies_are_bounded_before_any_route_reads_them(env):
    _, client, a = env
    seg, up = uid(), uid()
    big = client.put(f'{base(seg)}/uploads/{up}/chunks/0', content=b'x' * (4 * MIB + 1), headers=headers(a))
    assert (big.status_code, big.json()) == (413, {'error': 'too-large'})
    meta = client.post(base(seg) + '/uploads', content=b' ' * (MIB + 1), headers={**headers(a),
                                                                                'Content-Type': 'application/json'})
    assert meta.status_code == 413
    four = client.put(f'{base(seg)}/uploads/{up}/chunks/0', content=b'x' * (4 * MIB), headers=headers(a))
    assert four.status_code == 404  # Admitted by the limit, then refused by the route: no such upload.
