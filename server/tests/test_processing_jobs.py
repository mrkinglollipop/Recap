"""Cloud processing 1.3, jobs (contract 2 and 3.1, including `retry_wait`): leases exactly as
2.2, the take-back answers, the fair pick, retries, the event feed, results, acks, improve, settings and status.

Runs against 1.2's real store, keys and forget. The worker's side is driven through `queue`'s
functions, as 1.4's worker will call them."""
import json

import pytest

from processing_helpers import cipher, harness as processing_harness
from processing_helpers import T_START, base, headers, opuslog, result_body, uid, upload
from recap_server import db
from recap_server.processing import queue

MIN = 60_000


@pytest.fixture
def env(tmp_path):
    harness = processing_harness(tmp_path)
    with harness.client() as client:
        yield harness, client, harness.account()


def tx(harness):
    return db.transaction(harness.config.database_path)


def job_row(harness, job_id):
    conn = harness.connect()
    try:
        account = conn.execute('SELECT account_id FROM processing_job WHERE job_id = ?', (job_id,)).fetchone()[0]
        return queue.get(conn, account, job_id)
    finally:
        conn.close()


def claim(harness):
    with tx(harness) as conn:
        return queue.claim_next(conn, harness.clock.now_ms())


def finish(harness, job, body=None):
    with tx(harness) as conn:
        key = cipher(harness, conn, job['account_id'])
        payload = key.encrypt(json.dumps(body or result_body(job['job_id'], job['segment_uid'])).encode())
        return queue.store_result(conn, job['account_id'], job['job_id'], payload, harness.clock.now_ms())


def beat(harness, *, paused_until=None):
    """The worker's own heartbeat and pause (1.4 writes `processing_worker_state`; the API only reads it)."""
    with tx(harness) as conn:
        conn.execute('UPDATE processing_worker_state SET heartbeat_at = ?, paused_until = ? WHERE one = 1',
                     (harness.clock.now_ms(), paused_until))


def release(client, person, job_id, reason):
    return client.post(f'/v1/processing/jobs/{job_id}/release', json={'reason': reason}, headers=headers(person))


def test_leases_follow_section_2_2_exactly(env):
    harness, client, a = env
    k = harness.clock.now_ms()
    first = upload(client, a, uid(), opuslog(3000, seed=1))['job']
    second = upload(client, a, uid(), opuslog(3000, seed=2, start_ms=T_START + 600_000))['job']
    assert first['lease_expires_at'] == second['lease_expires_at'] == k + 30 * MIN  # K + 30 min
    harness.clock.advance(1 * MIN)
    running = claim(harness)
    assert running['job_id'] == first['job_id']
    assert running['lease_expires_at'] == k + 30 * MIN  # max(K + 30, now + 10)
    harness.clock.advance(24 * MIN)
    with tx(harness) as conn:
        assert queue.renew_lease(conn, a.account_id, first['job_id'], harness.clock.now_ms()) == 'running'
        assert queue.renew_lease(conn, a.account_id, second['job_id'], harness.clock.now_ms()) == 'queued'  # Never.
    assert job_row(harness, first['job_id'])['lease_expires_at'] == harness.clock.now_ms() + 10 * MIN
    assert job_row(harness, second['job_id'])['lease_expires_at'] == k + 30 * MIN
    harness.clock.advance(40 * MIN)  # A job started late still gets ten minutes.
    late = claim(harness)
    assert late['job_id'] == second['job_id']
    assert late['lease_expires_at'] == harness.clock.now_ms() + 10 * MIN


def test_take_back_answers_and_the_server_never_works_on_a_released_job(env):
    harness, client, a = env
    queued = upload(client, a, uid(), opuslog(3000, seed=1))['job']
    released = release(client, a, queued['job_id'], 'lease-expired')
    assert released.status_code == 200 and released.json()['job']['state'] == 'released'
    assert release(client, a, queued['job_id'], 'unreachable').json()['job']['state'] == 'released'  # Idempotent.
    assert claim(harness) is None  # The worker never starts a job that is not queued.

    running = upload(client, a, uid(), opuslog(3000, seed=2))['job']
    job = claim(harness)
    assert job['job_id'] == running['job_id']
    leased = release(client, a, running['job_id'], 'lease-expired')
    assert leased.status_code == 409
    body = leased.json()
    assert body['error'] == 'leased' and body['lease_expires_at'] == job['lease_expires_at']
    assert body['server_time_ms'] == harness.clock.now_ms()
    assert release(client, a, running['job_id'], 'unreachable').json()['job']['state'] == 'released'
    assert finish(harness, job) is False  # Checked again where the result is stored: nothing is stored.
    assert harness.rows('SELECT count(*) FROM processing_result') == [(0,)]
    assert harness.rows('SELECT count(*) FROM processing_chunk') != [(0,)]  # The audio stays.

    third = upload(client, a, uid(), opuslog(3000, seed=3))['job']
    job = claim(harness)
    harness.clock.advance(31 * MIN)  # The worker stopped renewing: the lease has passed by the server's clock.
    assert release(client, a, third['job_id'], 'lease-expired').json()['job']['state'] == 'released'

    fourth = upload(client, a, uid(), opuslog(3000, seed=4))['job']
    assert finish(harness, claim(harness))
    done = release(client, a, fourth['job_id'], 'mode-change')
    assert (done.status_code, done.json()['error'], done.json()['job']['state']) == (409, 'done', 'done')
    assert release(client, a, uid(), 'unreachable').status_code == 404
    assert release(client, a, fourth['job_id'], 'whatever').json() == {'error': 'invalid', 'fields': ['reason']}


def test_the_fair_pick_alternates_accounts_so_no_backlog_starves_the_other(env):
    harness, client, a = env
    b = harness.account()
    for n in range(6):
        upload(client, a, uid(), opuslog(3000, seed=n, start_ms=T_START - n * 600_000))
    harness.clock.advance(MIN)
    for n in range(2):
        upload(client, b, uid(), opuslog(3000, seed=10 + n))
    order = []
    while (job := claim(harness)) is not None:
        order.append(job['account_id'])
        assert finish(harness, job)
    # Round robin in account id order from the start: while both have work they alternate, so B's two segments
    # each wait behind at most one of A's, however long A's backlog is.
    pair = sorted([a.account_id, b.account_id])
    assert order == pair * 2 + [a.account_id] * 4


def test_within_an_account_process_jobs_go_oldest_first_then_improve(env):
    harness, client, a = env
    old = uid()
    upload(client, a, old, opuslog(3000, seed=1, start_ms=T_START - 3 * 3600_000))  # Ended hours ago.
    with tx(harness) as conn:
        queue.release_all(conn, a.account_id, harness.clock.now_ms())
    improve = client.post(base(old) + '/jobs', json={'kind': 'improve'}, headers=headers(a)).json()['job']
    older = upload(client, a, uid(), opuslog(3000, seed=2, start_ms=T_START - 2 * 3600_000))['job']
    recent_late = upload(client, a, uid(), opuslog(3000, seed=3, start_ms=T_START + 60_000))['job']
    recent = upload(client, a, uid(), opuslog(3000, seed=4, start_ms=T_START))['job']
    picked = []
    while (job := claim(harness)) is not None:
        picked.append(job['job_id'])
        with tx(harness) as conn:
            queue.release(conn, a.account_id, job['job_id'], 'mode-change', harness.clock.now_ms())
    # Oldest first: the phone closes a conversation only once everything before it is transcribed.
    assert picked == [older['job_id'], recent['job_id'], recent_late['job_id'], improve['job_id']]


def test_improve_needs_a_stored_segment_and_is_not_doubled(env):
    _, client, a = env
    seg = uid()
    assert client.post(base(seg) + '/jobs', json={'kind': 'improve'}, headers=headers(a)).status_code == 404
    upload(client, a, seg, opuslog(3000))
    first = client.post(base(seg) + '/jobs', json={'kind': 'improve'}, headers=headers(a)).json()['job']
    again = client.post(base(seg) + '/jobs', json={'kind': 'improve'}, headers=headers(a)).json()['job']
    assert first == again and first['kind'] == 'improve' and first['state'] == 'queued'
    assert client.post(base(seg) + '/jobs', json={'kind': 'process'}, headers=headers(a)).json()['fields'] == ['kind']


def test_audio_failures_end_at_three_and_wake_the_phone(env):
    harness, client, a = env
    job = upload(client, a, uid(), opuslog(3000))['job']
    states = []
    for _ in range(3):
        claimed = claim(harness)
        with tx(harness) as conn:
            states.append(queue.charge_audio(conn, a.account_id, claimed['job_id'], 'audio-unreadable',
                                             harness.clock.now_ms()))
    assert states == ['queued', 'queued', 'failed']
    row = job_row(harness, job['job_id'])
    assert (row['state'], row['error'], row['attempts_audio']) == ('failed', 'audio-unreadable', 3)
    with tx(harness) as conn:  # A finished job is never charged again.
        assert queue.charge_audio(conn, a.account_id, job['job_id'], 'audio-unreadable',
                                  harness.clock.now_ms()) == 'failed'
        assert queue.charge_other(conn, a.account_id, job['job_id'], harness.clock.now_ms()) == 'failed'
    assert job_row(harness, job['job_id'])['attempts_audio'] == 3


def test_a_clock_mismatch_fails_the_job_at_once(env):
    harness, client, a = env
    job = upload(client, a, uid(), opuslog(3000))['job']
    claimed = claim(harness)
    assert (claimed.job_id, claimed.account_id, claimed.generation, claimed.kind) == (
        job['job_id'], a.account_id, 0, 'process')  # The worker reads attributes.
    with tx(harness) as conn:
        assert queue.fail_job(conn, a.account_id, job['job_id'], 'clock-mismatch', harness.clock.now_ms()) == 'failed'
    row = job_row(harness, job['job_id'])
    assert (row['state'], row['error'], row['finished_at']) == ('failed', 'clock-mismatch', harness.clock.now_ms())
    with tx(harness) as conn, pytest.raises(ValueError):
        queue.fail_job(conn, a.account_id, job['job_id'], 'free text', harness.clock.now_ms())


def _fail_five_times(harness, account_id):
    """Five failures, each as soon as the backoff allows; returns the states, the job and the last failure's time."""
    states, failed_at = [], None
    for _ in range(5):
        if failed_at is not None:
            harness.clock.now = max(harness.clock.now, job_row(harness, job['job_id'])['not_before'])
        job = claim(harness)
        failed_at = harness.clock.now_ms()
        with tx(harness) as conn:
            states.append(queue.charge_other(conn, account_id, job['job_id'], failed_at))
    return states, job['job_id'], failed_at


def test_other_failures_back_off_and_end_stuck_except_in_server_only(env):
    harness, client, a = env
    upload(client, a, uid(), opuslog(3000))
    states, job_id, _ = _fail_five_times(harness, a.account_id)
    assert states == ['queued'] * 4 + ['failed']
    row = job_row(harness, job_id)
    assert (row['state'], row['error'], row['attempts_other']) == ('failed', 'stuck', 5)

    assert client.put('/v1/processing/settings', json={'mode': 'server_only'}, headers=headers(a)).status_code == 200
    upload(client, a, uid(), opuslog(3000, seed=9))
    beat(harness)
    states, job_id, failed_at = _fail_five_times(harness, a.account_id)
    assert states == ['queued'] * 4 + ['retry_wait']
    beat(harness)
    row = job_row(harness, job_id)
    assert row['state'] == 'retry_wait' and row['not_before'] - failed_at == 32 * MIN  # min(2^5, 60) minutes.
    status = client.get('/v1/processing/status', headers=headers(a)).json()
    assert (status['waiting'], status['retrying'], status['reason']) == (1, 1, 'retrying')
    assert claim(harness) is None  # Not due yet.
    requeued = client.post(f'/v1/processing/jobs/{job_id}/requeue', json={}, headers=headers(a))
    assert requeued.status_code == 200 and requeued.json()['job']['state'] == 'queued'
    again = claim(harness)
    assert again['job_id'] == job_id and again['state'] == 'running'
    with tx(harness) as conn:
        assert queue.charge_other(conn, a.account_id, job_id, harness.clock.now_ms()) == 'retry_wait'  # Never ends.
    harness.clock.advance(60 * MIN)
    assert claim(harness)['job_id'] == job_id  # Due again on its own.
    with tx(harness) as conn:
        queue.charge_other(conn, a.account_id, job_id, harness.clock.now_ms())
    # Leaving Server only: the phone takes it back by the normal release path.
    assert release(client, a, job_id, 'mode-change').json()['job']['state'] == 'released'
    ended = client.post(f'/v1/processing/jobs/{job_id}/requeue', json={}, headers=headers(a))
    assert (ended.status_code, ended.json()['error']) == (409, 'conflict')


def test_jobs_left_running_are_recovered_charged_at_start_and_uncharged_after_a_worker_failure(env):
    harness, client, a = env
    b = harness.account()
    upload(client, a, uid(), opuslog(3000, seed=1))
    upload(client, b, uid(), opuslog(3000, seed=2))
    running = claim(harness)
    with tx(harness) as conn:  # The worker restarted under a running job (2.4 row 3): charged.
        assert queue.recover_running(conn, harness.clock.now_ms(), charge=True) == [running['job_id']]
    charged = job_row(harness, running['job_id'])
    assert (charged['state'], charged['attempts_other'], charged['not_before']) == (
        'queued', 1, harness.clock.now_ms() + 2 * MIN)
    claimed = claim(harness)  # The other account's job: the charged one waits for its backoff.
    assert claimed['account_id'] != running['account_id']
    with tx(harness) as conn:  # The worker itself failed or shut down (2.4 row 2): charged nothing.
        assert queue.recover_running(conn, harness.clock.now_ms(), charge=False) == [claimed['job_id']]
    row = job_row(harness, claimed['job_id'])
    assert (row['state'], row['attempts_other'], row['attempts_audio']) == ('queued', claimed['attempts_other'], 0)
    with tx(harness) as conn:
        assert queue.recover_running(conn, harness.clock.now_ms(), charge=True) == []


def test_a_paused_worker_claims_nothing_and_status_says_so(env):
    harness, client, a = env
    job = upload(client, a, uid(), opuslog(3000))['job']
    beat(harness, paused_until=harness.clock.now_ms() + 2 * MIN)
    assert client.get('/v1/processing/status', headers=headers(a)).json()['worker'] == 'paused'
    assert claim(harness) is None
    harness.clock.advance(2 * MIN)
    beat(harness)
    assert claim(harness)['job_id'] == job['job_id']


def test_the_event_feed_pages_by_cursor_with_each_jobs_current_state(env):
    harness, client, a = env
    jobs = [upload(client, a, uid(), opuslog(3000, seed=n, start_ms=T_START + n * 600_000))['job'] for n in range(3)]
    assert finish(harness, claim(harness))  # The oldest segment's job: jobs[0].
    page = client.get('/v1/processing/jobs', params={'limit': 2}, headers=headers(a)).json()
    assert page['more'] is True and page['cursor'] == 2
    assert [j['job_id'] for j in page['jobs']] == [jobs[0]['job_id'], jobs[1]['job_id']]
    rest = client.get('/v1/processing/jobs', params={'after': page['cursor']}, headers=headers(a)).json()
    assert rest['more'] is False
    assert [(j['job_id'], j['state']) for j in rest['jobs']] == [(jobs[2]['job_id'], 'queued'),
                                                                  (jobs[0]['job_id'], 'done')]
    assert set(rest['jobs'][0]) >= {'job_id', 'segment_uid', 'kind', 'state', 'error', 'lease_expires_at', 'seq'}
    empty = client.get('/v1/processing/jobs', params={'after': rest['cursor']}, headers=headers(a)).json()
    assert (empty['jobs'], empty['cursor'], empty['more']) == ([], rest['cursor'], False)
    for bad in ({'limit': 0}, {'limit': 101}, {'after': '-1'}, {'after': 'x'}):
        assert client.get('/v1/processing/jobs', params=bad, headers=headers(a)).status_code == 422


def test_result_store_rechecks_forgets_that_committed_after_processing_started(env):
    harness, client, a = env
    seg = uid()
    job = upload(client, a, seg, opuslog(3000))['job']
    claimed = claim(harness)
    pieces = [{'start_ms': T_START + 1000, 'end_ms': T_START + 2000, 'text': 'forgotten'}]
    with tx(harness) as conn:
        conn.execute("INSERT INTO processing_forget VALUES (?, 'late', ?, ?, ?, 0, 'pending', ?, NULL)",
                     (a.account_id, seg, T_START + 900, T_START + 2100, harness.clock.now_ms()))
        key = cipher(harness, conn, a.account_id)
        payload = key.encrypt(json.dumps(result_body(job['job_id'], seg, pieces)).encode())
        assert queue.store_result(conn, a.account_id, claimed['job_id'], payload, harness.clock.now_ms(),
                                  config=harness.config)
    with tx(harness) as conn:
        key = cipher(harness, conn, a.account_id)
        stored = conn.execute('SELECT body FROM processing_result WHERE job_id = ?', (job['job_id'],)).fetchone()[0]
        assert json.loads(key.decrypt(stored))['pieces'] == []


def test_a_result_is_served_once_done_and_acks_are_recorded(env):
    harness, client, a = env
    seg = uid()
    job = upload(client, a, seg, opuslog(3000))['job']
    url = f"/v1/processing/jobs/{job['job_id']}"
    assert client.get(url + '/result', headers=headers(a)).status_code == 404
    claimed = claim(harness)
    pieces = [{'start_ms': T_START + 1000, 'end_ms': T_START + 2000, 'text': 'hello'}]
    assert finish(harness, claimed, result_body(job['job_id'], seg, pieces))
    stored = harness.rows('SELECT body FROM processing_result')[0][0]
    assert b'hello' not in stored  # Encrypted under the account's key.
    harness.clock.advance(5)
    body = client.get(url + '/result', headers=headers(a)).json()
    assert body['pieces'] == pieces and body['server_time_ms'] == harness.clock.now_ms() and body['format'] == 1
    assert client.post(url + '/ack', json={'outcome': 'rejected'}, headers=headers(a)).json()['fields'] == ['code']
    assert client.post(url + '/ack', json={'outcome': 'applied', 'code': 'sha-mismatch'},
                       headers=headers(a)).json()['fields'] == ['code']
    assert client.post(url + '/ack', json={'outcome': 'applied', 'naming': {'turns': 1, 'agreed': 2}},
                       headers=headers(a)).json()['fields'] == ['naming']
    ok = client.post(url + '/ack', json={'outcome': 'applied', 'code': None, 'naming': {'turns': 41, 'agreed': 40}},
                     headers=headers(a))
    assert ok.status_code == 200 and ok.json()['ack'] == 'applied'
    assert harness.rows('SELECT ack, ack_code, acked_at FROM processing_result') == [
        ('applied', None, harness.clock.now_ms())]
    assert client.post(f'/v1/processing/jobs/{uid()}/ack', json={'outcome': 'applied'},
                       headers=headers(a)).status_code == 404


def test_settings_mirror_the_mode_and_iphone_releases_every_open_job(env):
    harness, client, a = env
    assert client.get('/v1/processing/settings', headers=headers(a)).json()['mode'] == 'iphone'
    library = uid()
    put = client.put('/v1/processing/settings', json={'mode': 'server_fallback', 'library_id': library},
                     headers=headers(a))
    assert put.json()['mode'] == 'server_fallback' and put.json()['library_id'] == library
    changed = client.put('/v1/processing/settings', json={'mode': 'server_fallback', 'library_id': uid()},
                         headers=headers(a))
    assert (changed.status_code, changed.json()) == (409, {'error': 'library-changed'})
    jobs = [upload(client, a, uid(), opuslog(3000, seed=n))['job'] for n in range(2)]
    claim(harness)
    assert client.put('/v1/processing/settings', json={'mode': 'iphone'}, headers=headers(a)).json()['library_id'] \
        == library
    assert {job_row(harness, j['job_id'])['state'] for j in jobs} == {'released'}
    assert client.put('/v1/processing/settings', json={'mode': 'cloud'}, headers=headers(a)).status_code == 422


def test_status_reports_the_worker_and_only_this_accounts_queue(env):
    harness, client, a = env
    b = harness.account()
    status = client.get('/v1/processing/status', headers=headers(a)).json()
    assert status == {'server_time_ms': harness.clock.now_ms(), 'worker': 'down', 'waiting': 0, 'retrying': 0,
                      'reason': None, 'estimated_wait_ms': None}
    beat(harness)
    assert client.get('/v1/processing/status', headers=headers(a)).json()['worker'] == 'idle'
    for n in range(3):
        upload(client, b, uid(), opuslog(3000, seed=n))
    upload(client, a, uid(), opuslog(3000, seed=7))
    status = client.get('/v1/processing/status', headers=headers(a)).json()
    assert (status['waiting'], status['reason'], status['estimated_wait_ms']) == (1, 'queued', None)
    job = claim(harness)
    harness.clock.advance(2 * MIN)
    finish(harness, job)
    upload(client, job_owner := (a if job['account_id'] == a.account_id else b), uid(), opuslog(3000, seed=8))
    mine = client.get('/v1/processing/status', headers=headers(job_owner)).json()
    assert mine['worker'] == 'idle'
    assert mine['estimated_wait_ms'] == 2 * MIN * mine['waiting']
    harness.clock.advance(3 * MIN + 1)
    assert client.get('/v1/processing/status', headers=headers(a)).json()['worker'] == 'down'
