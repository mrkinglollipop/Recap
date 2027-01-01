"""A relay can neither obtain erased hosted audio nor persist a reply after erasure."""
import pytest

from processing_helpers import T_START, opuslog, uid
from processing_helpers import harness as processing_harness
from recap_server import db, deletion, hosted_restore, tokens
from recap_server.processing import forget, queue
from test_hosted_restore import _backup
from test_processing_hosted_scope import enrolled, marked_upload, mheaders, scope_of
from test_processing_relay import RELAY_MODEL, TOKEN, relay_file


@pytest.mark.parametrize('erase', ['forget', 'pending-forget', 'hosted-deletion', 'restore'])
def test_hosted_erase_drops_waiting_and_claimed_relay_tasks(tmp_path, monkeypatch, erase):
    h = processing_harness(tmp_path, hosted_enabled=True)
    person = h.account()
    enrolled(h, person)
    other = h.account()
    enrolled(h, other)
    segment = uid()
    monkeypatch.setenv('RECAP_STT_RELAY_FILE', str(relay_file(tmp_path, b'\x02' * 32)))
    mac = {'Authorization': 'Bearer ' + TOKEN}
    with h.client() as client:
        job = marked_upload(client, person, segment, opuslog(3000))['job']['job_id']
        scope = scope_of(h, person)
        other_job = marked_upload(client, other, segment, opuslog(3000))['job']['job_id']
        other_scope = scope_of(h, other)
        now = h.clock.now_ms()
        with db.transaction(h.config.database_path) as conn:
            assert queue.start(conn, scope, job, now)
            assert queue.start(conn, other_scope, other_job, now)
            for task, claimed, task_scope, task_job in (
                ('a' * 32, None, scope, job), ('b' * 32, now, scope, job), ('d' * 32, None, other_scope, other_job),
            ):
                conn.execute(
                    'INSERT INTO stt_relay_task(task_id,created_at,seconds,sealed,reply_key,claimed_at,'
                    'account_id,segment_uid,job_id,generation) VALUES (?,?,?,?,?,?,?,?,?,0)',
                    (task, now, 1.0, b'sealed-audio', b'public-reply-key', claimed, task_scope, segment, task_job))
            # A normal task on the same relay must still be handed out normally.
            conn.execute('INSERT INTO stt_relay_task(task_id,created_at,seconds,sealed,reply_key) VALUES (?,?,?,?,?)',
                         ('c' * 32, now, 1.0, b'legacy-sealed-audio', b'public-reply-key'))

        if erase in ('forget', 'pending-forget'):
            if erase == 'pending-forget':
                def unreadable(*_args, **_kwargs):
                    raise OSError('synthetic local rewrite failure')
                monkeypatch.setattr(forget, 'enforce_segment', unreadable)
            response = client.post('/v1/processing/forgets', headers=mheaders(person), json={'forgets': [
                {'forget_id': 'fr-relay', 'segment_uid': segment, 'start_ms': T_START, 'end_ms': T_START + 600_000}]})
            assert response.status_code == 200
            assert response.json()['forgets'][0]['state'] == ('pending' if erase == 'pending-forget' else 'done')
        elif erase == 'hosted-deletion':
            receipt = tokens.new_token()
            response = client.put('/v1/hosted/deletion', headers=person.headers, json={'receipt': receipt})
            assert response.status_code == 202
            deletion.run_due(h.config, h.storage, now_ms=now)
            status = client.get('/v1/hosted/deletion', headers={'Authorization': 'Bearer ' + receipt})
            assert status.json()['state'] == 'deleted'

        if erase != 'restore':
            _assert_erased(client, mac, ['c' * 32, 'd' * 32])

    if erase == 'restore':
        hosted_restore.restore_backup(h.config, _backup(h.config.database_path))
        with h.client() as client:
            _assert_erased(client, mac, ['c' * 32])

    expected = [('c' * 32,)] if erase == 'restore' else [('c' * 32,), ('d' * 32,)]
    assert h.rows('SELECT task_id FROM stt_relay_task ORDER BY task_id') == expected


def _assert_erased(client, mac, expected):
    waiting = client.post('/v1/stt-relay/claim', json={'model': RELAY_MODEL, 'wait': 0, 'max': 4}, headers=mac)
    assert waiting.status_code == 200
    assert sorted(task['id'] for task in waiting.json()['tasks']) == expected
    late = client.post('/v1/stt-relay/result', json={'id': 'b' * 32, 'failed': True}, headers=mac)
    assert late.status_code == 404


def test_erasing_hosted_relay_work_does_not_pause_the_shared_agent(tmp_path):
    from recap_server.processing import relay

    h = processing_harness(tmp_path, hosted_enabled=True)
    person = h.account()
    enrolled(h, person)
    segment = uid()
    with h.client() as api:
        job = marked_upload(api, person, segment, opuslog(3000))['job']['job_id']
        scope = scope_of(h, person)
        now = h.clock.now_ms()
        with db.transaction(h.config.database_path) as conn:
            assert queue.start(conn, scope, job, now)
            relay.claim(conn, now, RELAY_MODEL, 0, mark_seen=True)

        def erase(_seconds):
            with db.transaction(h.config.database_path) as conn:
                assert relay.purge_tasks(conn, scope, segment_uid=segment) == 1
                conn.execute("UPDATE processing_job SET state='cancelled' WHERE account_id=? AND job_id=?",
                             (scope, job))

        relay.reset()
        try:
            client = relay.RelayClient(
                h.config.database_path, relay.RelaySettings(public_key=b'\x02' * 32),
                wall_ms=h.clock.now_ms, sleep=erase, binding=relay.Binding(scope, job, segment, 0))
            assert relay.Chain([client], None).transcribe(b'fixture audio', 1.0) is None
            assert not relay.paused(agent=client.name), 'erasure is not agent downtime'
        finally:
            relay.reset()
