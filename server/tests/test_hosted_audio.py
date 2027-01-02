"""Hosted audio allowance counts decoded retained speech, pauses intact jobs, and leaves ordinary processing alone."""
from contextlib import contextmanager

from processing_helpers import T_START, headers, uid, upload
from processing_helpers import harness as processing_harness
from recap_server import db, hosted_delete, hosted_invites, tokens
from recap_server.config import DAY_MS
from test_processing_end_to_end import FRAMES, World, capture, run_job
from test_processing_hosted_scope import MARK, marked_upload, mheaders


def _enroll(person, h):
    with db.transaction(h.config.database_path) as conn:
        hosted_invites.enroll(conn, person.account_id, now_ms=h.clock.now_ms())


def _storage(h, person):
    with db.transaction(h.config.database_path) as conn:
        row = conn.execute('SELECT storage_account_id FROM hosted_enrollment WHERE account_id=?',
                           (person.account_id,)).fetchone()
    return row[0] if row and row[0] else person.account_id


class HostedWorld(World):
    def get(self, person, path, *, hosted=True):
        return self.client.get('/v1/processing' + path, headers=(mheaders if hosted else headers)(person))

    def post(self, person, path, body):
        return self.client.post('/v1/processing' + path, json=body, headers=mheaders(person))

    def feed(self, person, after=0, *, hosted=True):
        answer = self.get(person, f'/jobs?after={after}', hosted=hosted)
        assert answer.status_code == 200, answer.text
        return {j['job_id']: j for j in answer.json()['jobs']}


@contextmanager
def _world(tmp_path, **overrides):
    """World with its own TestClient and configurable hosted settings."""
    base = {'hosted_enabled': True, 'hosted_budget_microusd': 1_000_000, 'hosted_audio_limit_ms': 15_000}
    base.update(overrides)
    world = HostedWorld(tmp_path, None, **base)
    with world.h.client() as client:
        world.client = client
        yield world


def _capture_job(world, person, *, hosted=True):
    segment = uid()
    data = capture()
    send = marked_upload if hosted else upload
    job = send(world.client, person, segment, data, end_ms=T_START + FRAMES * 20)['job']['job_id']
    return segment, data, job


def test_admit_job_counts_once_checks_quota_and_too_long(tmp_path):
    from recap_server.hosted_audio import admit_job

    h = processing_harness(tmp_path, hosted_enabled=True, hosted_budget_microusd=1_000_000,
                           hosted_audio_limit_ms=500)
    person = h.account()
    _enroll(person, h)
    with db.transaction(h.config.database_path) as conn:
        scope = hosted_delete.storage_account(conn, person.account_id, now_ms=h.clock.now_ms())
    with db.transaction(h.config.database_path) as conn:
        assert admit_job(conn, h.config, scope, 'job-one', 300, h.clock.now_ms()) is None
        assert admit_job(conn, h.config, scope, 'job-one', 300, h.clock.now_ms()) is None
        assert admit_job(conn, h.config, scope, 'job-two', 300, h.clock.now_ms()) == {
            'error': 'quota-exceeded', 'reset_at_ms': h.rows('SELECT enrolled_at FROM hosted_enrollment')[0][0] + 30 * DAY_MS}
        assert admit_job(conn, h.config, scope, 'job-too-long', 501, h.clock.now_ms()) == 'audio-too-long'
    assert h.rows("SELECT state,units FROM hosted_usage_reservation WHERE feature='audio'") == [('received', 300)]
    assert h.rows("SELECT spent_microusd,reserved_microusd FROM hosted_spend_total") == [(0, 0)]
    ordinary = h.account()
    with db.transaction(h.config.database_path) as conn:
        assert admit_job(conn, h.config, ordinary.account_id, 'ordinary-job', 100_000, h.clock.now_ms()) is None
    assert h.rows("SELECT count(*) FROM hosted_usage_reservation WHERE operation_id='ordinary-job'") == [(0,)]


def test_worker_charges_decoded_speech_keeps_audio_and_pauses_for_quota(tmp_path):
    with _world(tmp_path, hosted_audio_limit_ms=15_000) as world:
        h = world.h
        person = h.account()
        _enroll(person, h)
        segment, data, job_id = _capture_job(world, person)
        run_job(world)
        assert world.feed(person)[job_id]['state'] == 'done'
        assert world.audio(_storage(h, person), segment) == data
        units, = h.rows("SELECT units FROM hosted_usage_reservation WHERE feature='audio' AND operation_id=?",
                        (job_id,))[0]
        assert 0 < units < FRAMES * 20  # decoded sound, not the client's span
        assert h.rows("SELECT state FROM hosted_usage_reservation WHERE operation_id=?", (job_id,)) == [('received',)]

        second_segment = uid()
        start = int.from_bytes(data[11:19], 'little')
        second_data = capture(start=start)
        # Same retained speech would exceed the 15 s allowance (about 9.18 s each).
        second_job = marked_upload(world.client, person, second_segment, second_data,
                            end_ms=start + FRAMES * 20)['job']['job_id']
        run_job(world, expect='hosted-pause')
        receipt = world.feed(person)[second_job]
        assert receipt['state'] == 'retry_wait' and receipt['error'] == 'quota-exceeded'
        assert receipt['hosted_pause'] == {'error': 'quota-exceeded', 'reset_at_ms': receipt['retry_at']}
        assert world.audio(_storage(h, person), second_segment) == second_data
        assert h.rows("SELECT count(*) FROM hosted_usage_reservation WHERE operation_id=?", (second_job,)) == [(0,)]
        assert h.rows("SELECT count(*) FROM processing_result WHERE job_id=?", (second_job,)) == [(0,)]
        before_reset = h.clock.now_ms()
        refused = world.post(person, f'/jobs/{second_job}/release', {'reason': 'failed'})
        assert refused.status_code == 409 and refused.json()['error'] == 'leased'
        assert world.feed(person)[second_job]['state'] == 'retry_wait'
        assert world.post(person, f'/jobs/{second_job}/requeue', {}).json()['job']['state'] == 'retry_wait'
        assert world.runner().run_one() is None
        h.clock.advance(30 * DAY_MS)
        run_job(world)
        assert world.feed(person)[second_job]['state'] == 'done'
        assert h.clock.now_ms() > before_reset


def test_worker_pauses_for_hosted_off_and_spending_stop_without_deleting_audio(tmp_path):
    with _world(tmp_path, hosted_enabled=False) as world:
        h = world.h
        person = h.account()
        _enroll(person, h)
        segment, data, job = _capture_job(world, person)
        run_job(world, expect='hosted-pause')
        receipt = world.feed(person)[job]
        assert receipt['state'] == 'retry_wait'
        assert receipt['hosted_pause'] == {'error': 'hosted-disabled', 'reset_at_ms': None}
        assert world.audio(_storage(h, person), segment) == data
        assert h.rows('SELECT count(*) FROM hosted_usage_reservation') == [(0,)]

    stopped = tmp_path / 'spending-stop'
    stopped.mkdir()
    with _world(stopped, hosted_budget_microusd=0) as world:
        h = world.h
        person = h.account()
        _enroll(person, h)
        segment, data, job = _capture_job(world, person)
        run_job(world, expect='hosted-pause')
        receipt = world.feed(person)[job]
        assert receipt['state'] == 'retry_wait' and receipt['error'] == 'spending-paused'
        assert receipt['hosted_pause'] == {'error': 'spending-paused', 'reset_at_ms': None}
        assert world.audio(_storage(h, person), segment) == data
        assert h.rows('SELECT count(*) FROM hosted_usage_reservation') == [(0,)]


def test_worker_fails_too_long_without_deleting_audio(tmp_path):
    with _world(tmp_path, hosted_audio_limit_ms=500) as world:
        h = world.h
        person = h.account()
        _enroll(person, h)
        segment, data, job = _capture_job(world, person)
        run_job(world, expect='audio-too-long')
        receipt = world.feed(person)[job]
        assert (receipt['state'], receipt['error']) == ('failed', 'audio-too-long')
        assert world.audio(_storage(h, person), segment) == data
        assert h.rows('SELECT count(*) FROM hosted_usage_reservation') == [(0,)]

def test_hosted_deletion_erases_hosted_audio_but_keeps_ordinary_processing(tmp_path):
    with _world(tmp_path) as world:
        h = world.h
        person = h.account()
        ordinary_segment, ordinary_data, ordinary_job = _capture_job(world, person, hosted=False)
        run_job(world)
        assert world.feed(person, hosted=False)[ordinary_job]['state'] == 'done'
        assert h.rows("SELECT count(*) FROM hosted_usage_reservation WHERE feature='audio'") == [(0,)]

        _enroll(person, h)
        hosted_segment, hosted_data, hosted_job_id = _capture_job(world, person)
        run_job(world)
        assert world.feed(person)[hosted_job_id]['state'] == 'done'
        scope = _storage(h, person)
        assert scope != person.account_id
        assert world.audio(scope, hosted_segment) == hosted_data
        assert h.rows('SELECT state FROM hosted_usage_reservation WHERE operation_id=?', (hosted_job_id,)) == [('received',)]
        from test_processing_voices import document, put, sample, span, vector
        face = document([sample('1', vector(0), turn=span(hosted_segment, T_START, T_START + 1000))])
        assert put(world.client, person, '12', face, **MARK).status_code == 200
        assert h.rows('SELECT count(*) FROM processing_voice_profile WHERE account_id=?', (scope,)) == [(1,)]
        assert h.rows('SELECT count(*) FROM processing_voice_profile WHERE account_id=?',
                      (person.account_id,)) == [(0,)]

        receipt = tokens.new_token()
        with db.transaction(h.config.database_path) as conn:
            result, started, removed = hosted_delete._accept(
                conn, person.session_id, person.account_id, receipt, now_ms=h.clock.now_ms())
        assert result == {'state': 'deleting', 'finished_at_ms': None} and started and removed == scope
        assert h.rows('SELECT count(*) FROM processing_job WHERE account_id=?', (scope,)) == [(0,)]
        assert h.rows('SELECT count(*) FROM processing_segment WHERE account_id=?', (scope,)) == [(0,)]
        assert h.rows('SELECT count(*) FROM processing_result WHERE account_id=?', (scope,)) == [(0,)]
        assert h.rows('SELECT count(*) FROM processing_voice_profile WHERE account_id=?', (scope,)) == [(0,)]
        assert h.rows('SELECT count(*) FROM hosted_usage_reservation WHERE operation_id=?', (hosted_job_id,)) == [(0,)]
        hosted_delete._purge_local(h.config, h.storage, scope, h.clock.now_ms())
        assert not (h.config.processing_dir / scope).exists()
        with h.client() as client:
            status = client.get('/v1/hosted/deletion', headers={'Authorization': f'Bearer {receipt}'})
            assert status.status_code == 200 and status.json()['state'] == 'deleted'
        assert h.rows('SELECT count(*) FROM processing_segment WHERE account_id=?', (person.account_id,)) == [(1,)]
        assert world.audio(person.account_id, ordinary_segment) == ordinary_data

def test_cloud_audio_reserves_configured_ceiling_and_settles_reported_cost(tmp_path):
    from recap_server.hosted_audio import admit_job, settle_job_cost

    h = processing_harness(tmp_path, hosted_enabled=True, hosted_budget_microusd=1_000_000,
                           hosted_audio_limit_ms=60_000, hosted_audio_microusd_per_hour=72_000_000)
    person = h.account()
    _enroll(person, h)
    with db.transaction(h.config.database_path) as conn:
        scope = hosted_delete.storage_account(conn, person.account_id, now_ms=h.clock.now_ms())
    with db.transaction(h.config.database_path) as conn:
        assert admit_job(conn, h.config, scope, 'cloud-one', 10_000, h.clock.now_ms(),
                         cloud=True) == 0
    assert h.rows("SELECT state FROM hosted_usage_reservation WHERE operation_id='cloud-one'") == [('received',)]
    assert h.rows('SELECT ceiling_microusd,cost_microusd FROM hosted_spend_reservation '
                  "WHERE operation_id='cloud-one'") == [(200_000, None)]
    assert h.rows('SELECT spent_microusd,reserved_microusd FROM hosted_spend_total') == [(0, 200_000)]
    with db.transaction(h.config.database_path) as conn:
        settle_job_cost(conn, scope, 'cloud-one', 0, None)
    assert h.rows('SELECT spent_microusd,reserved_microusd FROM hosted_spend_total') == [(0, 200_000)]
    with db.transaction(h.config.database_path) as conn:
        settle_job_cost(conn, scope, 'cloud-one', 0, 100)
        settle_job_cost(conn, scope, 'cloud-one', 0, 999)
    assert h.rows("SELECT cost_microusd FROM hosted_spend_reservation WHERE operation_id='cloud-one'") == [(100,)]
    assert h.rows('SELECT spent_microusd,reserved_microusd FROM hosted_spend_total') == [(100, 0)]

    # Quiet audio is billed at the full dispatched span duration, not just measured sound.
    with db.transaction(h.config.database_path) as conn:
        assert admit_job(conn, h.config, scope, 'cloud-quiet', 1, h.clock.now_ms(),
                         cloud=True, dispatched_ms=15_000) == 0
    assert h.rows('SELECT ceiling_microusd,cost_microusd FROM hosted_spend_reservation '
                  "WHERE operation_id='cloud-quiet'") == [(300_000, None)]
    with db.transaction(h.config.database_path) as conn:
        settle_job_cost(conn, scope, 'cloud-quiet', 0, 0)

    # A retried cloud call checks operator stops and reserves a fresh spending part.
    with db.transaction(h.config.database_path) as conn:
        conn.execute('UPDATE hosted_spend_total SET spent_microusd=1000000 WHERE one=1')
    with db.transaction(h.config.database_path) as conn:
        assert admit_job(conn, h.config, scope, 'cloud-one', 10_000, h.clock.now_ms(),
                         cloud=True, dispatched_ms=5_000) == {'error': 'spending-paused', 'reset_at_ms': None}
    with db.transaction(h.config.database_path) as conn:
        conn.execute('UPDATE hosted_spend_total SET spent_microusd=100 WHERE one=1')
    with db.transaction(h.config.database_path) as conn:
        assert admit_job(conn, h.config, scope, 'cloud-one', 10_000, h.clock.now_ms(),
                         cloud=True, dispatched_ms=5_000) == 1
    assert h.rows('SELECT ceiling_microusd,cost_microusd FROM hosted_spend_reservation '
                  "WHERE operation_id='cloud-one' ORDER BY part") == [(200_000, 100), (100_000, None)]
    assert h.rows('SELECT spent_microusd,reserved_microusd FROM hosted_spend_total') == [(100, 100_000)]
    with db.transaction(h.config.database_path) as conn:
        settle_job_cost(conn, scope, 'cloud-one', 1, 150)
    assert h.rows('SELECT spent_microusd,reserved_microusd FROM hosted_spend_total') == [(250, 0)]
    assert h.rows("SELECT count(*) FROM hosted_usage_reservation WHERE operation_id='cloud-one'") == [(1,)]

    (tmp_path / 'bare').mkdir()
    bare = processing_harness(tmp_path / 'bare', hosted_enabled=True, hosted_budget_microusd=1_000_000,
                              hosted_audio_limit_ms=60_000)
    other = bare.account()
    _enroll(other, bare)
    with db.transaction(bare.config.database_path) as conn:
        other_scope = hosted_delete.storage_account(conn, other.account_id, now_ms=bare.clock.now_ms())
        assert admit_job(conn, bare.config, other_scope, 'cloud-no-rate', 10_000,
                         bare.clock.now_ms(), cloud=True) == {'error': 'spending-paused', 'reset_at_ms': None}
    assert bare.rows('SELECT count(*) FROM hosted_usage_reservation') == [(0,)]


def test_hosted_audio_never_reaches_cloud_asr_but_ordinary_cloud_speech_is_unchanged(tmp_path):
    import functools
    from recap_server.processing import cloud_asr, worker

    class Provider:
        def __init__(self):
            self.sent = []

        def transcribe(self, audio, seconds):
            self.sent.append(len(audio))
            return cloud_asr.Reply('Hello there.', None, 0.0)

        def forget_key(self):
            pass

    def run_with_cloud_enabled(world, person, provider, local):
        def cloud_loader():
            return cloud_asr.CloudSpeech(local(), cloud_asr.Settings(), client=provider,
                                         prepare=lambda samples: samples.tobytes())

        def hosted_loader():
            return local()

        return worker.JobRunner(world.h.config.database_path, world.backend, world.h.clock,
                                speech_loader=cloud_loader, hosted_speech_loader=hosted_loader,
                                voice_loader=world.models.voices(),
                                namer=functools.partial(worker.default_namer, config=world.h.config),
                                cloud_asr=True).run_one()

    with _world(tmp_path, hosted_audio_limit_ms=30_000, hosted_audio_microusd_per_hour=72_000_000) as world:
        h = world.h
        local = world.models.speech()
        provider = Provider()
        person = h.account()
        _enroll(person, h)
        segment, data, job = _capture_job(world, person)
        assert run_with_cloud_enabled(world, person, provider, local) == 'done'
        assert world.feed(person)[job]['state'] == 'done'
        assert provider.sent == [], 'hosted processing audio never reaches third-party cloud ASR'
        assert world.audio(_storage(h, person), segment) == data
        assert h.rows("SELECT units,state FROM hosted_usage_reservation WHERE feature='audio' AND operation_id=?",
                      (job,))[0][1] == 'received'
        assert h.rows('SELECT spent_microusd,reserved_microusd FROM hosted_spend_total') == [(0, 0)]
        assert h.rows('SELECT coalesce(sum(ceiling_microusd), 0), coalesce(sum(cost_microusd), 0) '
                      'FROM hosted_spend_reservation') == [(0, 0)]

        ordinary = person  # Enrollment must not change the same identity's unmarked worker path.
        ordinary_segment, ordinary_data, ordinary_job = _capture_job(world, ordinary, hosted=False)
        assert run_with_cloud_enabled(world, ordinary, provider, local) == 'done'
        assert world.feed(ordinary, hosted=False)[ordinary_job]['state'] == 'done'
        assert provider.sent, 'ordinary account cloud speech is unchanged'
        assert world.audio(ordinary.account_id, ordinary_segment) == ordinary_data
        body = world.get(ordinary, f'/jobs/{ordinary_job}/result', hosted=False).json()
        assert body['stt']['model'] == cloud_asr.DEFAULT_MODEL
        assert h.rows('SELECT units FROM hosted_usage_reservation WHERE operation_id=?', (ordinary_job,)) == []

    unpriced = tmp_path / 'unpriced'
    unpriced.mkdir()
    with _world(unpriced) as world:
        h = world.h
        local = world.models.speech()
        provider = Provider()
        person = h.account()
        _enroll(person, h)
        segment, data, job = _capture_job(world, person)
        assert run_with_cloud_enabled(world, person, provider, local) == 'done'
        assert provider.sent == [] and world.feed(person)[job]['state'] == 'done'
        assert world.audio(_storage(h, person), segment) == data
        assert h.rows("SELECT state FROM hosted_usage_reservation WHERE operation_id=?", (job,)) == [('received',)]
        assert h.rows('SELECT spent_microusd,reserved_microusd FROM hosted_spend_total') == [(0, 0)]


def test_hosted_speech_loader_keeps_relay_and_local_but_has_no_cloud_provider(tmp_path, monkeypatch):
    from recap_server.processing import asr, cloud_asr, relay, worker
    from test_processing_end_to_end import Models as FakeModels

    local = FakeModels()
    monkeypatch.setattr(asr, 'load', lambda models_dir, choice: local.speech()())
    settings = worker.Settings(str(tmp_path), '/models', cloud=cloud_asr.Settings())
    speech = settings.hosted_speech_loader()()
    assert not isinstance(speech, cloud_asr.CloudSpeech), 'no relay: local Parakeet alone, not the cloud wrapper'
    speech.release()

    with_relay = worker.Settings(str(tmp_path), '/models', cloud=cloud_asr.Settings(),
                                 relay=relay.RelaySettings('a' * 64, b'\x01' * 32))
    speech = with_relay.hosted_speech_loader()()
    assert isinstance(speech, cloud_asr.CloudSpeech) and speech.relay_only
    assert speech._client.secondary is None, 'first-party relay Mac stays, third-party provider does not'
    speech.release()

    speech = with_relay.speech_loader()()
    assert isinstance(speech, cloud_asr.CloudSpeech) and not speech.relay_only
    speech.release()


def test_hosted_job_without_its_loader_does_not_open_the_cloud_loader(tmp_path):
    with _world(tmp_path) as world:
        person = world.h.account()
        _enroll(person, world.h)
        segment, data, job = _capture_job(world, person)
        opened = []
        local = world.models.speech()
        runner = world.runner(cloud_asr=True)

        def cloud_loader():
            opened.append(True)
            return local()

        runner.speech_loader = cloud_loader
        outcome = runner.run_one()
        assert opened == []
        assert outcome == 'other'
        assert world.audio(_storage(world.h, person), segment) == data
        assert world.feed(person)[job]['state'] == 'queued'


def test_zero_sound_audio_still_enforces_hosted_stop_and_counts_minimum_unit(tmp_path, monkeypatch):
    from recap_server.processing import cloud_asr

    monkeypatch.setattr(cloud_asr, 'sound_seconds', lambda _samples: 0.0)
    with _world(tmp_path, hosted_enabled=False) as world:
        h = world.h
        person = h.account()
        _enroll(person, h)
        segment, data, job = _capture_job(world, person)
        run_job(world, expect='hosted-pause')
        receipt = world.feed(person)[job]
        assert receipt['state'] == 'retry_wait'
        assert receipt['hosted_pause'] == {'error': 'hosted-disabled', 'reset_at_ms': None}
        assert world.audio(_storage(h, person), segment) == data
        assert h.rows('SELECT count(*) FROM hosted_usage_reservation') == [(0,)]

    enabled = tmp_path / 'enabled'
    enabled.mkdir()
    with _world(enabled, hosted_audio_limit_ms=15_000) as world:
        h = world.h
        person = h.account()
        _enroll(person, h)
        segment, data, job = _capture_job(world, person)
        run_job(world)
        assert world.feed(person)[job]['state'] == 'done'
        assert world.audio(_storage(h, person), segment) == data
        assert h.rows("SELECT units,state FROM hosted_usage_reservation WHERE feature='audio' AND operation_id=?",
                      (job,)) == [(1, 'received')]


def test_hosted_processing_wake_routes_to_sign_in_account(tmp_path):
    from recap_server.processing import routes, wake

    h = processing_harness(tmp_path, hosted_enabled=True)
    person = h.account()
    _enroll(person, h)
    with db.transaction(h.config.database_path) as conn:
        scope = hosted_delete.storage_account(conn, person.account_id, now_ms=h.clock.now_ms())
        assert wake.enqueue(conn, scope, h.clock.now_ms())
    sent = []
    ctx = h.app.state.context
    original = ctx.push_notify
    ctx.push_notify = sent.append
    try:
        counts = routes.send_wakes(ctx)
    finally:
        ctx.push_notify = original
    assert counts['sent'] == 1 and sent == [person.account_id]
    assert h.rows('SELECT count(*) FROM processing_wake WHERE account_id=? AND sent>0', (scope,)) == [(1,)]

def test_hosted_feed_cursor_starts_independently_of_ordinary(tmp_path):
    with _world(tmp_path) as world:
        h = world.h
        person = h.account()
        with db.transaction(h.config.database_path) as conn:
            conn.execute('INSERT INTO processing_job_event(account_id,seq,job_id,state,at) VALUES (?,?,?,?,?)',
                         (person.account_id, 50, '', 'boundary', h.clock.now_ms()))
        _enroll(person, h)
        segment, data, job = _capture_job(world, person)
        run_job(world)
        assert world.feed(person, after=50) == {}
        assert world.feed(person)[job]['state'] == 'done'
        assert world.audio(_storage(h, person), segment) == data


def test_hosted_scope_keeps_forgets_mirror_audio_and_search_policy_connected(tmp_path):
    from recap_server import semantic_search, server_audio

    with _world(tmp_path) as world:
        h = world.h
        person = h.account()
        ordinary_segment, _ordinary_data, ordinary_job = _capture_job(world, person, hosted=False)
        run_job(world)
        assert world.feed(person, hosted=False)[ordinary_job]['state'] == 'done'
        _enroll(person, h)
        hosted_segment, _hosted_data, hosted_job = _capture_job(world, person)
        run_job(world)
        assert world.feed(person)[hosted_job]['state'] == 'done'
        scope = _storage(h, person)
        descriptor = {'start_ms': T_START, 'end_ms': T_START + FRAMES * 20,
                      'segments': [ordinary_segment, hosted_segment], 'forgotten': []}
        with db.transaction(h.config.database_path) as conn:
            assert server_audio.available(conn, person.account_id, descriptor)
            planned = server_audio.plan(conn, h.config, person.account_id, descriptor, 0, 1000)
            assert {account for _, account, _ in planned.inputs} == {person.account_id, scope}

        answer = world.client.post('/v1/processing/forgets', headers=headers(person), json={'forgets': [
            {'forget_id': 'fr-old', 'segment_uid': ordinary_segment,
             'start_ms': T_START, 'end_ms': T_START + FRAMES * 20}]})
        assert answer.status_code == 200, answer.text
        assert answer.json()['forgets'] == [{'forget_id': 'fr-old', 'state': 'done'}]
        assert h.rows('SELECT count(*) FROM processing_segment WHERE account_id=? AND segment_uid=?',
                      (person.account_id, ordinary_segment)) == [(0,)]
        assert world.audio(person.account_id, ordinary_segment) is None
        assert h.rows('SELECT state FROM processing_forget WHERE account_id=? AND forget_id=?',
                      (person.account_id, 'fr-old')) == [('done',)]
        assert h.rows('SELECT count(*) FROM processing_segment WHERE account_id=? AND segment_uid=?',
                      (scope, hosted_segment)) == [(1,)]
        with db.transaction(h.config.database_path) as conn:
            policy = semantic_search._policy(conn, person.account_id)
        assert policy.forgotten.overlaps(T_START + 1000, T_START + 2000)

def test_pre_enrollment_processing_jobs_stay_reachable_after_enrollment(tmp_path):
    with _world(tmp_path, hosted_audio_limit_ms=60_000) as world:
        h = world.h
        person = h.account()
        segment, data, job = _capture_job(world, person, hosted=False)
        _enroll(person, h)
        assert job in world.feed(person, hosted=False)
        run_job(world)
        answer = world.get(person, f'/jobs/{job}/result', hosted=False)
        assert answer.status_code == 200, answer.text
        assert answer.json()['segment_uid'] == segment
        assert world.audio(person.account_id, segment) == data


def test_hosted_deletion_does_not_change_ordinary_feed_cursor(tmp_path):
    with _world(tmp_path, hosted_audio_limit_ms=60_000) as world:
        h = world.h
        person = h.account()
        _enroll(person, h)
        _segment, _data, _job = _capture_job(world, person)
        run_job(world)
        scope = _storage(h, person)
        hosted_cursor = h.rows('SELECT max(seq) FROM processing_job_event WHERE account_id=?', (scope,))[0][0]
        receipt = tokens.new_token()
        with db.transaction(h.config.database_path) as conn:
            from recap_server import hosted_delete
            hosted_delete._accept(conn, person.session_id, person.account_id, receipt, now_ms=h.clock.now_ms())
        assert h.rows("SELECT count(*) FROM processing_job_event WHERE account_id=? AND seq=? AND state='boundary'",
                      (person.account_id, hosted_cursor)) == [(0,)]
        _segment2, _data2, ordinary_job = _capture_job(world, person, hosted=False)
        run_job(world)
        assert world.feed(person, hosted=False)[ordinary_job]['state'] == 'done'


def test_existing_forget_tombstone_blocks_stale_upload_after_enrollment(tmp_path):
    from processing_helpers import begin, manifest

    with _world(tmp_path, hosted_audio_limit_ms=60_000) as world:
        h = world.h
        person = h.account()
        segment, data, _job = _capture_job(world, person, hosted=False)
        forgotten = world.client.post('/v1/processing/forgets', headers=headers(person), json={'forgets': [
            {'forget_id': 'fr-before', 'segment_uid': segment,
             'start_ms': T_START, 'end_ms': T_START + FRAMES * 20}]})
        assert forgotten.status_code == 200, forgotten.text
        assert forgotten.json()['forgets'][0]['state'] == 'done'
        _enroll(person, h)
        stale = begin(world.client, person, segment, manifest(data, end_ms=T_START + FRAMES * 20))
        assert stale.status_code == 409 and stale.json() == {'error': 'segment-deleted'}

def test_voice_profile_deletion_is_scoped_while_footnote_matches_the_user_library(tmp_path):
    from recap_server import footnote_voices
    from recap_server.processing import store as stores
    from test_processing_voices import document, enrollment, pcm, put, put_audio, sample, span, vector

    with _world(tmp_path, hosted_audio_limit_ms=60_000) as world:
        h = world.h
        person = h.account()
        segment, _data, _job = _capture_job(world, person, hosted=False)
        run_job(world)
        old_doc = document([sample('1', vector(0), turn=span(segment, T_START, T_START + 1000))], revision=1)
        assert put(world.client, person, '12', old_doc).status_code == 200
        assert h.rows('SELECT count(*) FROM processing_voice_profile WHERE account_id=?',
                      (person.account_id,)) == [(1,)]
        _enroll(person, h)
        hosted_segment, _hosted_data, _hosted_job = _capture_job(world, person)
        run_job(world)
        scope = _storage(h, person)
        new_doc = document([sample('2', vector(1), turn=span(hosted_segment, T_START, T_START + 1000))],
                           revision=1, person='13')
        assert put(world.client, person, '13', new_doc, **MARK).status_code == 200
        assert h.rows('SELECT count(*) FROM processing_voice_profile WHERE account_id=?', (scope,)) == [(1,)]

        vault = stores.vault(h.config)
        people = footnote_voices.People([
            {'id': '12', 'name': 'Pre Person', 'aliases': None},
            {'id': '13', 'name': 'Hosted Person', 'aliases': None},
        ])
        with db.transaction(h.config.database_path) as conn:
            identities = footnote_voices._identities(conn, vault, person.account_id, people, h.clock.now_ms())
        assert ('person', '12') in identities and ('person', '13') in identities

        audio = pcm(seed=5)
        assert put_audio(world.client, person, 'e1', audio, **MARK).status_code == 200
        assert h.rows('SELECT count(*) FROM processing_enrollment WHERE account_id=? AND enrollment_id=?',
                      (scope, 'e1')) == [(1,)]
        updated = document([
            sample('1', vector(2), turn=span(segment, T_START, T_START + 1000)),
            sample('2', vector(3), enrollment=enrollment('e1', audio)),
        ], revision=2, person='12')
        assert put(world.client, person, '12', updated, **MARK).status_code == 200
        assert h.rows('SELECT revision FROM processing_voice_profile WHERE account_id=? AND profile_key=?',
                      (scope, '12')) == [(2,)]
        with db.transaction(h.config.database_path) as conn:
            identities = footnote_voices._identities(conn, vault, person.account_id, people, h.clock.now_ms())
        assert ('person', '12') in identities
        listing = world.client.get('/v1/processing/voices', headers=headers(person)).json()
        assert listing['unrebuildable'] == 0

        response = world.client.delete('/v1/processing/voices/profiles/12', headers=headers(person))
        assert response.status_code == 200 and response.json()['deleted'] is True
        assert h.rows("SELECT account_id FROM processing_voice_profile WHERE profile_key='12'") == [(scope,)]


def test_voice_library_replacement_clears_only_its_scope(tmp_path):
    import json
    import uuid
    from test_processing_voices import document, put, sample, span, vector

    with _world(tmp_path, hosted_audio_limit_ms=60_000) as world:
        h = world.h
        person = h.account()
        segment, _data, _job = _capture_job(world, person, hosted=False)
        run_job(world)
        old_doc = document([sample('1', vector(0), turn=span(segment, T_START, T_START + 1000))], revision=1)
        assert put(world.client, person, '12', old_doc).status_code == 200
        _enroll(person, h)
        hosted_segment, _hosted_data, _hosted_job = _capture_job(world, person)
        run_job(world)
        scope = _storage(h, person)
        assert put(world.client, person, '13', document(
            [sample('2', vector(1), turn=span(hosted_segment, T_START, T_START + 1000))],
            revision=1, person='13'), **MARK).status_code == 200
        fresh = str(uuid.uuid4())
        replaced = document([sample('1', vector(4))], revision=1, person='14', library=fresh)
        response = world.client.put('/v1/processing/voices/profiles/14', content=json.dumps(replaced),
                                    headers=headers(person, **{'X-Recap-Library-Replace': '1'}))
        assert response.status_code == 200, response.text
        assert h.rows('SELECT profile_key,library_id FROM processing_voice_profile WHERE account_id=?',
                      (person.account_id,)) == [('14', fresh)]
        assert h.rows('SELECT profile_key FROM processing_voice_profile WHERE account_id=?', (scope,)) == [('13',)]
        listing = world.client.get('/v1/processing/voices', headers=headers(person)).json()
        assert listing['library_id'] == fresh
        assert listing['profiles'] == [{'profile_key': '14', 'revision': 1}]


def test_new_hosted_enrollment_audio_is_allocated_in_hosted_scope(tmp_path):
    from test_processing_voices import document, enrollment, pcm, put, put_audio, sample, vector

    with _world(tmp_path) as world:
        h = world.h
        person = h.account()
        _enroll(person, h)
        assert h.rows('SELECT count(*) FROM hosted_enrollment WHERE storage_account_id IS NOT NULL') == [(0,)]
        data = pcm()
        assert put_audio(world.client, person, 'e1', data, **MARK).status_code == 200
        scope = _storage(h, person)
        assert scope != person.account_id
        assert h.rows('SELECT count(*) FROM processing_enrollment WHERE account_id=? AND enrollment_id=?',
                      (scope, 'e1')) == [(1,)]
        assert h.rows('SELECT count(*) FROM processing_enrollment WHERE account_id=?',
                      (person.account_id,)) == [(0,)]
        doc = document([sample('1', vector(0), enrollment=enrollment('e1', data))])
        assert put(world.client, person, '7', doc, **MARK).status_code == 200
        listing = world.client.get('/v1/processing/voices', headers=mheaders(person))
        assert listing.status_code == 200
        body = listing.json()
        assert body['profiles'] == [{'profile_key': '7', 'revision': 1}]
        assert body['unrebuildable'] == 0

def test_hosted_scope_does_not_copy_ordinary_processing_settings(tmp_path):
    with _world(tmp_path) as world:
        h = world.h
        person = h.account()
        with db.transaction(h.config.database_path) as conn:
            conn.execute('INSERT INTO processing_settings(account_id,mode,library_id,updated_at) '
                         "VALUES (?, 'server_only', NULL, ?)", (person.account_id, h.clock.now_ms()))
        _enroll(person, h)
        world.feed(person)
        scope = _storage(h, person)
        assert scope != person.account_id
        assert h.rows('SELECT mode FROM processing_settings WHERE account_id=?', (scope,)) == []


def test_private_only_spans_do_not_require_cloud_audio_pricing(tmp_path):
    from processing_helpers import T_START, uid
    from test_processing_end_to_end import FRAMES, capture

    with _world(tmp_path) as world:
        h = world.h
        person = h.account()
        _enroll(person, h)
        segment = uid()
        data = capture()
        end = T_START + FRAMES * 20
        job = marked_upload(world.client, person, segment, data, end_ms=end, private=[
            {'start_ms': T_START, 'end_ms': end, 'level': 'noCloudAI'}])['job']['job_id']
        run_job(world, cloud_asr=True, hosted_speech_loader=world.models.speech())
        assert world.feed(person)[job]['state'] == 'done'
        assert world.audio(_storage(h, person), segment) == data
        assert h.rows("SELECT units,state FROM hosted_usage_reservation WHERE feature='audio' AND operation_id=?",
                      (job,))[0][1] == 'received'
        assert h.rows('SELECT spent_microusd,reserved_microusd FROM hosted_spend_total') == [(0, 0)]


def test_pre_enrollment_private_update_merges_and_replaces_open_jobs(tmp_path):
    import json
    from processing_helpers import begin, cipher, manifest, T_START, uid, upload
    from recap_server.processing import queue
    from test_processing_end_to_end import FRAMES, capture

    with _world(tmp_path, hosted_audio_limit_ms=60_000) as world:
        h = world.h
        person = h.account()
        segment = uid()
        data = capture()
        end = T_START + FRAMES * 20
        old_job = upload(world.client, person, segment, data, end_ms=end)['job']['job_id']
        with db.transaction(h.config.database_path) as conn:
            claimed = queue.claim_next(conn, h.clock.now_ms())
        assert claimed['job_id'] == old_job and claimed['account_id'] == person.account_id
        _enroll(person, h)
        meta = manifest(data, end_ms=end, private=[
            {'start_ms': T_START, 'end_ms': end, 'level': 'noCloudAI'}])
        response = begin(world.client, person, segment, meta)
        assert response.status_code == 200, response.text
        assert response.json()['upload']['state'] == 'duplicate'
        with db.transaction(h.config.database_path) as conn:
            private = cipher(h, conn, person.account_id).decrypt(
                conn.execute('SELECT private FROM processing_segment WHERE account_id=? AND segment_uid=?',
                             (person.account_id, segment)).fetchone()[0])
            open_jobs = queue.open_jobs(conn, person.account_id, segment)
        assert any(range_['start_ms'] == T_START and range_['end_ms'] == end
                   for range_ in json.loads(private))
        assert h.rows('SELECT state FROM processing_job WHERE job_id=?', (old_job,)) == [('cancelled',)]
        assert len(open_jobs) == 1 and open_jobs[0]['job_id'] != old_job and open_jobs[0]['kind'] == 'process'


def test_rebuild_does_not_read_ordinary_enrollment_for_hosted_voiceprint(tmp_path):
    from test_processing_voices import document, enrollment, pcm, put, put_audio, sample, vector
    from recap_server.processing import store as stores, voices

    with _world(tmp_path) as world:
        h = world.h
        person = h.account()
        data = pcm(seed=7)
        assert put_audio(world.client, person, 'e0', data).status_code == 200
        _enroll(person, h)
        world.feed(person)
        scope = _storage(h, person)
        assert scope != person.account_id
        assert h.rows('SELECT count(*) FROM processing_enrollment WHERE account_id=? AND enrollment_id=?',
                      (person.account_id, 'e0')) == [(1,)]
        doc = document([sample('1', vector(0), enrollment=enrollment('e0', data))], revision=1)
        assert put(world.client, person, '7', doc, **MARK).status_code == 200
        assert h.rows('SELECT count(*) FROM processing_voice_profile WHERE account_id=?', (scope,)) == [(1,)]
        def must_not_embed(_pcm):
            raise AssertionError('received enrollment audio from the ordinary scope')

        counts = voices.rebuild(
            h.config.database_path, scope, vault=stores.vault(h.config),
            embed=must_not_embed, turn_audio=lambda *_args: None, embedding_model=None)
        assert counts == {'rebuilt': 1, 'unrebuildable': 1, 'skipped': 0}


def test_local_retry_rechecks_operator_stops(tmp_path):
    from dataclasses import replace
    from recap_server.hosted_audio import admit_job

    h = processing_harness(tmp_path, hosted_enabled=True, hosted_budget_microusd=1_000_000,
                           hosted_audio_limit_ms=60_000)
    person = h.account()
    _enroll(person, h)
    with db.transaction(h.config.database_path) as conn:
        scope = hosted_delete.storage_account(conn, person.account_id, now_ms=h.clock.now_ms())
    with db.transaction(h.config.database_path) as conn:
        assert admit_job(conn, h.config, scope, 'local-retry', 1_000, h.clock.now_ms()) is None
    with db.transaction(h.config.database_path) as conn:
        assert admit_job(conn, replace(h.config, hosted_enabled=False), scope, 'local-retry',
                         1_000, h.clock.now_ms()) == {'error': 'hosted-disabled', 'reset_at_ms': None}
        assert admit_job(conn, replace(h.config, hosted_budget_microusd=0), scope, 'local-retry',
                         1_000, h.clock.now_ms()) == {'error': 'spending-paused', 'reset_at_ms': None}
    assert h.rows("SELECT state FROM hosted_usage_reservation WHERE operation_id='local-retry'") == [('received',)]


def test_same_enrollment_id_in_both_scopes_survives_other_profile_delete(tmp_path):
    from test_processing_voices import document, enrollment, pcm, put, put_audio, sample, vector

    with _world(tmp_path) as world:
        h = world.h
        person = h.account()
        data = pcm(seed=8)
        assert put_audio(world.client, person, 'shared', data).status_code == 200
        assert put(world.client, person, '12', document([
            sample('1', vector(0), enrollment=enrollment('shared', data))], person='12')).status_code == 200
        _enroll(person, h)
        world.feed(person)
        scope = _storage(h, person)
        assert put_audio(world.client, person, 'shared', data, **MARK).status_code == 200
        assert put(world.client, person, '13', document([
            sample('2', vector(1), enrollment=enrollment('shared', data))], person='13'), **MARK).status_code == 200
        assert h.rows('SELECT count(*) FROM processing_voice_profile WHERE account_id=?', (scope,)) == [(1,)]

        assert world.client.delete('/v1/processing/voices/profiles/12', headers=headers(person)).json()['deleted'] is True
        assert h.rows("SELECT count(*) FROM processing_voice_profile WHERE profile_key='12'") == [(0,)]
        assert h.rows("SELECT count(*) FROM processing_enrollment WHERE enrollment_id='shared'") == [(1,)]
        listing = world.client.get('/v1/processing/voices', headers=mheaders(person)).json()
        assert listing['unrebuildable'] == 0

        assert world.client.delete('/v1/processing/voices/profiles/13', headers=mheaders(person)).json()['deleted'] is True
        assert h.rows("SELECT count(*) FROM processing_enrollment WHERE enrollment_id='shared'") == [(0,)]


def test_admit_job_refuses_new_audio_at_membership_end_and_keeps_accepted_work(tmp_path):
    from recap_server.hosted_audio import admit_job

    h = processing_harness(tmp_path, hosted_enabled=True, hosted_budget_microusd=1_000_000,
                           hosted_membership_days=30)
    person = h.account()
    _enroll(person, h)
    start = h.clock.now_ms()
    with db.transaction(h.config.database_path) as conn:
        scope = hosted_delete.storage_account(conn, person.account_id, now_ms=h.clock.now_ms())
        assert admit_job(conn, h.config, scope, 'accepted-job', 300, h.clock.now_ms()) is None
    h.clock.advance(30 * DAY_MS)  # Exactly the end moment.
    with db.transaction(h.config.database_path) as conn:
        assert admit_job(conn, h.config, scope, 'refused-job', 300, h.clock.now_ms()) == {
            'error': 'membership-ended', 'reset_at_ms': None}
        # The already accepted job is still served (its later parts and repeat admission are not new work).
        assert admit_job(conn, h.config, scope, 'accepted-job', 300, h.clock.now_ms()) is None
    assert h.rows("SELECT operation_id,state FROM hosted_usage_reservation WHERE feature='audio'") == [
        ('accepted-job', 'received')]
    with h.client() as client:
        usage = client.get('/v1/hosted/usage', headers=person.headers)
        assert usage.status_code == 200
        assert usage.json()['stop_reason'] == 'membership-ended'
        assert usage.json()['membership_ends_at_ms'] == start + 30 * DAY_MS


def test_worker_pauses_for_membership_end_without_deleting_audio(tmp_path):
    with _world(tmp_path, hosted_membership_days=30) as world:
        h = world.h
        person = h.account()
        _enroll(person, h)
        h.clock.advance(30 * DAY_MS)  # Exactly the end moment.
        segment, data, job = _capture_job(world, person)
        run_job(world, expect='hosted-pause')
        receipt = world.feed(person)[job]
        assert (receipt['state'], receipt['error']) == ('retry_wait', 'membership-ended')
        assert receipt['hosted_pause'] == {'error': 'membership-ended', 'reset_at_ms': None}
        assert world.audio(_storage(h, person), segment) == data
        assert h.rows('SELECT count(*) FROM hosted_usage_reservation') == [(0,)]
        with h.client() as client:
            usage = client.get('/v1/hosted/usage', headers=person.headers)
            assert usage.status_code == 200 and usage.json()['stop_reason'] == 'membership-ended'


def test_after_membership_end_an_accepted_recording_is_collected_and_one_recording_can_be_deleted(tmp_path):
    with _world(tmp_path, hosted_membership_days=30) as world:
        h = world.h
        person = h.account()
        _enroll(person, h)
        segment, data, job = _capture_job(world, person)
        run_job(world)
        assert world.feed(person)[job]['state'] == 'done'
        h.clock.advance(30 * DAY_MS)  # Exactly the end moment.
        assert world.feed(person)[job]['state'] == 'done'  # Still readable and collectable.
        assert world.get(person, f'/segments/{segment}').status_code == 200
        # Deleting one recording still works after the end and does not erase the enrollment or usage.
        forget = {'forgets': [{'forget_id': 'fr-after-end', 'segment_uid': segment,
                               'start_ms': T_START, 'end_ms': T_START + FRAMES * 20}]}
        answer = world.client.post('/v1/processing/forgets', json=forget, headers=mheaders(person))
        assert answer.status_code == 200, answer.text
        assert answer.json()['forgets'] == [{'forget_id': 'fr-after-end', 'state': 'done'}]
        assert h.rows('SELECT count(*) FROM processing_segment WHERE account_id=? AND segment_uid=?',
                      (_storage(h, person), segment)) == [(0,)]
        assert h.rows('SELECT account_id FROM hosted_enrollment') == [(person.account_id,)]
        with h.client() as client:
            usage = client.get('/v1/hosted/usage', headers=person.headers)
            assert usage.status_code == 200 and usage.json()['stop_reason'] == 'membership-ended'
