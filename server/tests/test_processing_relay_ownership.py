"""Hosted relay tasks belong to one active processing job and are unreachable once that job is no longer current."""
import hashlib
import time

import pytest
from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PrivateKey

from recap_server import db
from recap_server.processing import cloud_asr, relay, voice_relay, worker
from test_processing_relay import Clock, RELAY_MODEL, TOKEN, relay_file
from test_processing_worker import ACCOUNT, Clock as WorkerClock, FakeBackend, Models, runner


class Stop(Exception):
    pass


def agent_settings(name='mac-a', kind=relay.SPEECH):
    private = X25519PrivateKey.generate()
    return relay.Agent(name, hashlib.sha256((TOKEN + name).encode()).hexdigest(),
                       relay.raw_public(private), (kind,)), private


def listen(db_path, name='mac-a'):
    """A relay agent that has just polled and is ready."""
    with db.transaction(db_path) as conn:
        conn.execute('INSERT INTO stt_relay_agent(name, seen_at, model, ready) VALUES (?, ?, ?, 1) '
                     'ON CONFLICT(name) DO UPDATE SET seen_at = excluded.seen_at, ready = 1',
                     (name, Clock().wall(), RELAY_MODEL))


def add_segment(conn, account_id, segment_uid='seg-a', generation=0):
    conn.execute(
        'INSERT INTO processing_segment(account_id, segment_uid, start_ms, end_ms, codec, generation, bytes, '
        'sha256, phone_sha256, upload_id, chunk_count, private, process, created_at, updated_at) '
        "VALUES (?, ?, 0, 3000, 1, ?, 100, ?, ?, 'up-a', 0, x'', 1, 0, 0) "
        'ON CONFLICT(account_id, segment_uid) DO UPDATE SET generation = excluded.generation',
        (account_id, segment_uid, generation, 'a' * 64, 'a' * 64))


def add_job(conn, account_id, job_id='job-a', segment_uid='seg-a', generation=0, state='running'):
    conn.execute(
        'INSERT INTO processing_job(job_id, account_id, segment_uid, upload_id, generation, kind, state, not_before, '
        'lease_expires_at, created_at) VALUES (?, ?, ?, ?, ?, ?, ?, 0, 9999999999999, 0)',
        (job_id, account_id, segment_uid, 'up-a', generation, 'process', state))


def setup_job(h, account_id, *, job_id='job-a', segment_uid='seg-a', generation=0, state='running'):
    with db.transaction(h.config.database_path) as conn:
        add_segment(conn, account_id, segment_uid, generation)
        add_job(conn, account_id, job_id, segment_uid, generation, state)


def add_task(conn, task_id, now_ms, account_id=None, job_id=None, segment_uid=None, generation=0, agent='mac-a'):
    conn.execute(
        'INSERT INTO stt_relay_task(task_id, created_at, seconds, sealed, reply_key, agent, '
        'account_id, job_id, segment_uid, generation) VALUES (?, ?, 1.0, ?, ?, ?, ?, ?, ?, ?)',
        (task_id, now_ms, b's' * 80, b'k' * 32, agent, account_id, job_id, segment_uid, generation))


@pytest.fixture(autouse=True)
def fresh_process():
    cloud_asr.reset()
    relay.reset()
    yield
    cloud_asr.reset()
    relay.reset()


def test_a_bound_request_records_its_job_and_an_inactive_job_purges_nothing_first(harness):
    clock = Clock()
    h = harness
    scope = h.account().account_id
    setup_job(h, scope)
    listen(h.config.database_path)
    agent, _ = agent_settings()
    settings = relay.RelaySettings(agents=(agent,))
    binding = relay.Binding(scope, 'job-a', 'seg-a', 0)

    seen = {}

    def sleep(_seconds):
        conn = db.connect(h.config.database_path)
        try:
            seen['row'] = conn.execute('SELECT account_id, job_id, segment_uid, generation FROM stt_relay_task').fetchone()
        finally:
            conn.close()
        raise Stop()

    client = relay.RelayClient(h.config.database_path, settings, clock=clock, wall_ms=clock.wall,
                               sleep=sleep, binding=binding)
    with pytest.raises(Stop):
        client.request(b'payload', 1.0)
    assert seen['row'] == (scope, 'job-a', 'seg-a', 0)
    assert h.rows('SELECT count(*) FROM stt_relay_task') == [(0,)]

    # Cancelling the job refuses a new enqueue before it is written.
    with db.transaction(h.config.database_path) as conn:
        conn.execute("UPDATE processing_job SET state = 'cancelled' WHERE job_id = 'job-a'")
    with pytest.raises(relay.RelayFailure) as error:
        relay.RelayClient(h.config.database_path, settings, clock=clock, wall_ms=clock.wall,
                          sleep=sleep, binding=binding).request(b'payload', 1.0)
    assert error.value.kind == 'inactive'
    assert h.rows('SELECT count(*) FROM stt_relay_task') == [(0,)]


def test_a_pending_forget_blocks_enqueue_and_claim_until_it_is_done(harness):
    clock = Clock()
    h = harness
    scope = h.account().account_id
    setup_job(h, scope)
    listen(h.config.database_path)
    with db.transaction(h.config.database_path) as conn:
        add_task(conn, 'a' * 32, clock.wall(), scope, 'job-a', 'seg-a')
        conn.execute(
            "INSERT INTO processing_forget(account_id, forget_id, segment_uid, start_ms, end_ms, whole, state, "
            "received_at) VALUES (?, 'fr-a', 'seg-a', 0, 100, 1, 'pending', 0)", (scope,))
    with db.transaction(h.config.database_path) as conn:
        assert relay.claim(conn, clock.wall(), RELAY_MODEL, 4, mark_seen=True, agent='mac-a') == []
    assert relay.pending(h.config.database_path, 5000, agent='mac-a') == 0

    binding = relay.Binding(scope, 'job-a', 'seg-a', 0)
    agent, _ = agent_settings()
    settings = relay.RelaySettings(agents=(agent,))
    with pytest.raises(relay.RelayFailure) as error:
        relay.RelayClient(h.config.database_path, settings, clock=clock, wall_ms=clock.wall,
                          binding=binding).request(b'payload', 1.0)
    assert error.value.kind == 'inactive'

    with db.transaction(h.config.database_path) as conn:
        conn.execute("UPDATE processing_forget SET state = 'done' WHERE account_id = ? AND forget_id = 'fr-a'", (scope,))
        [task] = relay.claim(conn, clock.wall(), RELAY_MODEL, 4, mark_seen=True, agent='mac-a')
    assert task['id'] == 'a' * 32


@pytest.mark.parametrize('change', ['cancelled', 'replaced-generation', 'job-gone', 'account-gone'])
def test_claim_never_hands_out_an_inactive_bound_task_and_ordinary_rows_still_pass(harness, change):
    clock = Clock()
    h = harness
    scope = h.account().account_id
    setup_job(h, scope)
    with db.transaction(h.config.database_path) as conn:
        add_task(conn, 'a' * 32, clock.wall(), scope, 'job-a', 'seg-a')
        add_task(conn, 'b' * 32, clock.wall())  # ordinary unowned row
        if change == 'cancelled':
            conn.execute("UPDATE processing_job SET state = 'cancelled' WHERE job_id = 'job-a'")
        elif change == 'replaced-generation':
            conn.execute("UPDATE processing_segment SET generation = 1 WHERE account_id = ? AND segment_uid = 'seg-a'",
                         (scope,))
        elif change == 'job-gone':
            conn.execute("DELETE FROM processing_job WHERE job_id = 'job-a'")
        else:
            conn.execute('DELETE FROM account WHERE id = ?', (scope,))
    assert relay.pending(h.config.database_path, 5000, agent='mac-a') == 1
    with db.transaction(h.config.database_path) as conn:
        assert [t['id'] for t in relay.claim(conn, clock.wall(), RELAY_MODEL, 4, mark_seen=True,
                                             agent='mac-a')] == ['b' * 32]


def test_purge_tasks_removes_only_the_scopes_bound_rows_and_leaves_ordinary_rows(harness):
    h = harness
    scope = h.account().account_id
    other = h.account().account_id
    with db.transaction(h.config.database_path) as conn:
        add_task(conn, 'a' * 32, 0, scope, 'job-a', 'seg-a')
        add_task(conn, 'b' * 32, 0, scope, 'job-b', 'seg-b')
        add_task(conn, 'c' * 32, 0, other, 'job-c', 'seg-a')
        add_task(conn, 'd' * 32, 0)
        assert relay.purge_tasks(conn, scope, segment_uid='seg-a') == 1
        assert relay.purge_tasks(conn, scope) == 1
    assert h.rows('SELECT task_id FROM stt_relay_task ORDER BY task_id') == [('c' * 32,), ('d' * 32,)]


def test_cloudspeech_and_voice_relay_carry_the_binding_to_their_clients():
    agent, _ = agent_settings(kind=relay.VOICES)
    settings = relay.RelaySettings(agents=(agent,))
    client = relay.RelayClient('/nonexistent.sqlite', settings, kind=relay.VOICES)
    binding = relay.Binding('scope', 'job', 'seg', 2)
    voices = voice_relay.RemoteVoices([client], lambda: None)
    voices.bind(binding)
    assert client.binding == binding
    voices.bind(None)
    assert client.binding is None

    speech_agent, _ = agent_settings()
    speech_settings = relay.RelaySettings(agents=(speech_agent,))
    speech_client = relay.RelayClient('/nonexistent.sqlite', speech_settings)
    speech = cloud_asr.CloudSpeech(object(), relay=[speech_client], relay_only=True, prepare=lambda s: b'wav')
    speech.bind(binding)
    assert speech_client.binding == binding
    speech.bind(None)
    assert speech_client.binding is None


def test_the_worker_binds_hosted_speech_and_voices_to_the_job_and_clears_them_after(harness):
    h = harness
    backend = FakeBackend(h.config.database_path)
    backend.hosted_account = lambda conn, account_id: True
    job = backend.add_job()
    models = Models(h.config.database_path)
    log = []

    class Bindable:
        def __init__(self, inner, name):
            self.inner, self.name, self.stamp = inner, name, inner.stamp

        def bind(self, binding):
            log.append((self.name, binding))

        def transcribe(self, samples):
            return self.inner.transcribe(samples)

        def release(self):
            self.inner.release()

    speech_loader = lambda: Bindable(models.speech()(), 'speech')

    class VoiceRemote:
        def __init__(self):
            self.binding = None

        def bind(self, binding):
            self.binding = binding
            log.append(('voices', binding))

        def __call__(self, audio, segment, decoded, forgotten):
            log.append(('voices-call', self.binding))
            return None

    r = worker.JobRunner(h.config.database_path, backend, WorkerClock(), speech_loader=speech_loader,
                         hosted_speech_loader=speech_loader, voice_loader=models.voices(),
                         voice_remote=VoiceRemote(), namer=lambda *a, **k: None)
    assert r.run_one() == 'done'
    want = relay.Binding(job.account_id, job.job_id, job.segment_uid, job.generation)
    assert ('speech', want) in log and ('speech', None) in log
    assert ('voices', want) in log and ('voices-call', want) in log and ('voices', None) in log

    ordinary = FakeBackend(h.config.database_path)
    job2 = ordinary.add_job()
    log.clear()
    r = worker.JobRunner(h.config.database_path, ordinary, WorkerClock(), speech_loader=speech_loader,
                         hosted_speech_loader=speech_loader, voice_loader=models.voices(),
                         voice_remote=VoiceRemote(), namer=lambda *a, **k: None)
    assert r.run_one() == 'done'
    assert not any(entry[1] is not None for entry in log if entry[0].startswith('speech'))
    assert not any(entry[1] is not None for entry in log if entry[0] == 'voices')
