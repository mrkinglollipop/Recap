"""Drive the first-recap queue with in-process fake replies. No provider or push calls."""
import pytest

from processing_helpers import harness, headers, opuslog, uid, upload
from recap_server import db
from recap_server.processing import first_recaps as recaps

REPLY = b'{"fake":"the first reply"}'
PILOT_ACCOUNT = 'ff330000-0000-4000-8000-000000000001'


def pilot_harness(tmp_path):
    h = harness(tmp_path, first_recap_pilot_account=PILOT_ACCOUNT, first_recap_dispatch_enabled=True)
    owner = h.account(account_id=PILOT_ACCOUNT)
    object.__setattr__(h.config, 'first_recap_pilot_session', owner.session_id)
    return h, owner


@pytest.fixture
def env(tmp_path):
    h, owner = pilot_harness(tmp_path)
    with h.client() as client:
        yield h, client, owner


def submit(client, person, job_id, identity):
    return client.put(f'{recaps.PREFIX}/{job_id}', json=identity, headers=headers(person))


def identity(conversation=17):
    return {'library_id': uid(), 'conversation_id': conversation, 'input_sha256': 'a' * 64}


def claim(h):
    with db.transaction(h.config.database_path) as conn:
        return recaps.claim(conn, h.clock.now_ms())


def start(h, work):
    with db.transaction(h.config.database_path) as conn:
        return recaps.start_send(conn, *work, h.clock.now_ms())


def finish(h, work, reply=REPLY):
    with db.transaction(h.config.database_path) as conn:
        return recaps.complete(conn, h.config, *work, reply, h.clock.now_ms())


def test_queue_identity_is_immutable_and_only_one_first_job_can_own_a_conversation(env):
    _, client, owner = env
    job, data = uid(), identity()
    first = submit(client, owner, job, data)
    assert first.status_code == 200
    assert submit(client, owner, job, data).json() == first.json()
    assert submit(client, owner, job, {**data, 'input_sha256': 'b' * 64}).status_code == 409
    assert submit(client, owner, uid(), data).status_code == 409
    assert submit(client, owner, uid(), {**data, 'provider_key': 'fake'}).status_code == 422


def test_duplicate_result_keeps_first_body_and_poll_catches_a_missed_push(env):
    h, client, owner = env
    job = uid()
    assert submit(client, owner, job, identity()).status_code == 200
    cursor = client.get(recaps.PREFIX, headers=headers(owner)).json()['cursor']
    work = claim(h)
    assert work[:2] == (owner.account_id, job)
    assert start(h, work)
    assert finish(h, work)
    assert not finish(h, work, b'different reply')
    assert h.rows('SELECT result FROM first_recap_job')[0][0] != REPLY
    assert h.rows('SELECT wanted,sent FROM processing_wake WHERE account_id=?', (owner.account_id,)) == [(1, 0)]

    # A fresh client can use its saved cursor to deliver the result even without APNs.
    with h.client() as reopened:
        page = reopened.get(recaps.PREFIX, params={'after': cursor, 'limit': 1}, headers=headers(owner)).json()
        assert (page['jobs'][0]['job_id'], page['jobs'][0]['state'], page['more']) == (job, 'ready', False)
        repeated = reopened.get(f'{recaps.PREFIX}/{job}/result', headers=headers(owner))
        assert repeated.content == REPLY and repeated.headers['cache-control'] == 'no-store'
        ack = f'{recaps.PREFIX}/{job}/ack'
        assert reopened.post(ack, headers=headers(owner)).json()['job']['state'] == 'applied'
        assert reopened.post(ack, headers=headers(owner)).json()['job']['state'] == 'applied'
        assert reopened.get(f'{recaps.PREFIX}/{job}/result', headers=headers(owner)).status_code == 404
        assert h.rows('SELECT state,result FROM first_recap_job') == [('applied', None)]


def test_restart_before_send_reclaims_but_restart_after_send_does_not_buy_again(env):
    h, client, owner = env
    job = uid()
    assert submit(client, owner, job, identity()).status_code == 200
    old = claim(h)
    assert claim(h) is None
    h.clock.advance(recaps.LEASE_MS)
    replacement = claim(h)
    assert replacement[:2] == old[:2] and replacement[2] != old[2]
    assert not start(h, old)
    assert start(h, replacement)
    h.clock.advance(recaps.LEASE_MS)
    assert claim(h) is None
    assert h.rows('SELECT state FROM first_recap_job') == [('uncertain',)]
    assert finish(h, replacement)
    assert client.get(f'{recaps.PREFIX}/{job}/result', headers=headers(owner)).content == REPLY


def test_confirmed_unsent_can_run_after_reconciliation(env):
    h, client, owner = env
    job = uid()
    assert submit(client, owner, job, identity()).status_code == 200
    old = claim(h)
    assert start(h, old)
    h.clock.advance(recaps.LEASE_MS)
    recaps.maintain(h.config, h.clock.now_ms())
    with db.transaction(h.config.database_path) as conn:
        assert not recaps.reconcile_not_sent(conn, *old[:2], uid(), h.clock.now_ms())
        assert recaps.reconcile_not_sent(conn, *old, h.clock.now_ms())
    new = claim(h)
    assert new[:2] == old[:2] and new[2] != old[2]
    assert not finish(h, old)
    assert start(h, new) and finish(h, new)


def test_unconfirmed_send_settles_without_rebuying_the_same_input(env):
    h, client, owner = env
    job, data = uid(), identity()
    assert submit(client, owner, job, data).status_code == 200
    work = claim(h)
    assert start(h, work)
    h.clock.advance(recaps.LEASE_MS + recaps.RECONCILE_MS - 1)
    recaps.maintain(h.config, h.clock.now_ms())
    assert submit(client, owner, job, data).json()['job']['state'] == 'uncertain'
    h.clock.advance(1)
    recaps.maintain(h.config, h.clock.now_ms())
    assert claim(h) is None and not finish(h, work)
    [job_state] = client.get(recaps.PREFIX, headers=headers(owner)).json()['jobs']
    assert (job_state['state'], job_state['resolution']) == ('cancelled', 'send_unconfirmed')
    assert job_state['cancelled_before_send'] is None
    assert submit(client, owner, uid(), data).status_code == 409


def test_new_phone_identity_is_admitted_after_apply_but_original_input_cannot_replay(env):
    h, client, owner = env
    job, data = uid(), identity()
    assert submit(client, owner, job, data).status_code == 200
    work = claim(h)
    assert start(h, work) and finish(h, work)
    assert submit(client, owner, uid(), {**data, 'input_sha256': 'b' * 64}).status_code == 409
    assert client.post(f'{recaps.PREFIX}/{job}/ack', headers=headers(owner)).status_code == 200
    assert submit(client, owner, job, data).json()['job']['state'] == 'applied'
    assert submit(client, owner, uid(), data).status_code == 409
    assert submit(client, owner, uid(), {**data, 'input_sha256': 'b' * 64}).status_code == 200
    assert submit(client, owner, uid(), {**data, 'library_id': uid()}).status_code == 200


def test_event_retention_keeps_uncollected_result_and_applied_tombstone(env):
    h, client, owner = env
    applied, ready = uid(), uid()
    old_input = identity()
    for job, data in ((applied, old_input), (ready, identity())):
        assert submit(client, owner, job, data).status_code == 200
        work = claim(h)
        assert start(h, work) and finish(h, work)
    assert client.post(f'{recaps.PREFIX}/{applied}/ack', headers=headers(owner)).status_code == 200
    assert h.rows('SELECT count(*) FROM first_recap_event') == [(2,)]
    cursor = max(seq for (seq,) in h.rows('SELECT seq FROM first_recap_event'))
    h.clock.advance(recaps.EVENT_RETENTION_MS + 1)
    recaps.maintain(h.config, h.clock.now_ms())
    [job_state] = client.get(recaps.PREFIX, headers=headers(owner)).json()['jobs']
    assert (job_state['job_id'], job_state['state']) == (ready, 'ready')
    assert client.get(f'{recaps.PREFIX}/{ready}/result', headers=headers(owner)).content == REPLY
    assert submit(client, owner, applied, old_input).json()['job']['state'] == 'applied'
    assert client.post(f'{recaps.PREFIX}/{ready}/ack', headers=headers(owner)).status_code == 200
    assert client.get(recaps.PREFIX, params={'after': cursor}, headers=headers(owner)).json()['jobs'][0]['state'] == 'applied'


def test_cancel_fences_unsent_work_and_keeps_an_in_flight_reply_until_ack(env):
    h, client, owner = env
    first, second, third = uid(), uid(), uid()
    cancel = lambda job: client.delete(f'{recaps.PREFIX}/{job}', headers=headers(owner))
    tombstone = cancel(first).json()['job']
    assert tombstone['state'] == 'cancelled' and tombstone['cancelled_before_send'] is True
    assert submit(client, owner, first, identity()).json()['job'] == tombstone
    assert claim(h) is None

    assert submit(client, owner, second, identity()).status_code == 200
    work = claim(h)
    assert start(h, work)
    in_flight = cancel(second).json()['job']
    assert in_flight['state'] == 'sending' and in_flight['cancelled_before_send'] is False
    assert cancel(second).json()['job'] == in_flight
    assert finish(h, work)
    assert client.get(f'{recaps.PREFIX}/{second}/result', headers=headers(owner)).content == REPLY
    assert client.post(f'{recaps.PREFIX}/{second}/ack', headers=headers(owner)).status_code == 200

    assert submit(client, owner, third, identity()).status_code == 200
    work = claim(h)
    assert start(h, work)
    assert finish(h, work)
    ready = cancel(third).json()['job']
    assert ready['state'] == 'ready' and ready['cancelled_before_send'] is not True
    assert client.get(f'{recaps.PREFIX}/{third}/result', headers=headers(owner)).content == REPLY


def test_results_and_jobs_are_fenced_by_account_and_writer_claim(env):
    h, client, owner = env
    job, data = uid(), identity()
    other = h.account()
    viewer = h.session(owner)
    assert submit(client, viewer, job, data).status_code == 409
    assert submit(client, owner, job, data).status_code == 200
    work = claim(h)
    assert start(h, work)
    assert client.get(recaps.PREFIX, headers=headers(other)).status_code == 403
    assert client.get(f'{recaps.PREFIX}/{job}/result', headers=headers(other)).status_code == 403

    h.make_writer(viewer)
    assert finish(h, work)
    assert client.get(recaps.PREFIX, headers=headers(viewer)).json()['jobs'][0]['state'] == 'ready'
    assert client.get(f'{recaps.PREFIX}/{job}/result', headers=headers(owner)).status_code == 409
    # The account's new writer is admitted, but the conversation's ready job still
    # owns it until applied, and the same input is never bought twice.
    assert submit(client, viewer, uid(), data).status_code == 409
    assert submit(client, viewer, uid(), {**data, 'input_sha256': 'b' * 64}).status_code == 409
    assert client.post(f'{recaps.PREFIX}/{job}/ack', headers=headers(viewer)).status_code == 200
    assert submit(client, viewer, uid(), data).status_code == 409
    assert submit(client, owner, uid(), {**data, 'input_sha256': 'b' * 64}).status_code == 409  # old phone: not writer
    assert submit(client, viewer, uid(), {**data, 'input_sha256': 'b' * 64}).status_code == 200


def test_new_work_respects_the_disk_floor_and_does_not_wait_behind_audio(env):
    h, client, owner = env
    job, data = uid(), identity()
    h.disk.free = 0
    assert submit(client, owner, job, data).status_code == 507
    h.disk.free = 1 << 50
    upload(client, owner, uid(), opuslog(3000))
    assert submit(client, owner, job, data).status_code == 200
    # A steady stream of queued pendant audio must not starve recap jobs.
    assert claim(h)[:2] == (owner.account_id, job)


def test_account_deletion_cascades_to_jobs_and_events(env):
    h, client, owner = env
    other = h.account()
    first, second = uid(), uid()
    assert submit(client, owner, first, identity()).status_code == 200
    with db.transaction(h.config.database_path) as conn:
        # A row from an earlier pilot account must survive the current pilot's deletion.
        row = identity()
        recaps.submit(conn, other.account_id, (other.session_id, h.clock.now_ms()), second,
                      (row['library_id'], row['conversation_id'], row['input_sha256']), h.clock.now_ms(), lambda: None)
        conn.execute('DELETE FROM account WHERE id=?', (owner.account_id,))
    assert h.rows('SELECT job_id FROM first_recap_job') == [(second,)]
    assert h.rows('SELECT job_id FROM first_recap_event') == [(second,)]


SECOND_ACCOUNT = 'ff330000-0000-4000-8000-000000000002'


def test_two_pilot_accounts_each_send_only_from_their_own_writer(tmp_path):
    # Admission is per account; each account sends only from its own current writer.
    h = harness(tmp_path, first_recap_pilot_account=f'{PILOT_ACCOUNT},{SECOND_ACCOUNT}', first_recap_dispatch_enabled=True)
    first, second, outsider = h.account(account_id=PILOT_ACCOUNT), h.account(account_id=SECOND_ACCOUNT), h.account()
    assert recaps.pilot_scope(h.config) == f'{PILOT_ACCOUNT},{SECOND_ACCOUNT}'
    with h.client() as client:
        for person in (first, second):
            assert client.get(f'{recaps.PREFIX}/pilot', headers=headers(person)).json()['enabled'] is True
        assert client.get(f'{recaps.PREFIX}/pilot', headers=headers(outsider)).json()['enabled'] is False
        assert submit(client, outsider, uid(), identity()).status_code == 403
        jobs = {person.account_id: uid() for person in (first, second)}
        for person in (first, second):
            assert submit(client, person, jobs[person.account_id], identity()).status_code == 200
        sent = []
        for _ in range(2):
            with db.transaction(h.config.database_path) as conn:
                work = recaps.claim(conn, h.clock.now_ms(), accounts=recaps.pilot_accounts(h.config))
                assert recaps.start_send(conn, *work, h.clock.now_ms(), scope=recaps.pilot_scope(h.config))
            assert finish(h, work)
            sent.append(work[:2])
        assert sorted(sent) == sorted(jobs.items())


def test_a_new_phone_of_a_pilot_account_is_admitted_with_no_config_change(tmp_path):
    """After a phone switch, the new writer session is admitted at once and the old session's queued job is never sent."""
    h, owner = pilot_harness(tmp_path)
    # The env still names the old phone's session (RECAP_FIRST_RECAP_PILOT_SESSION is ignored now).
    with h.client() as client:
        stale = uid()
        assert submit(client, owner, stale, identity(40)).status_code == 200
        phone = h.session(owner, method='apple', label='iPhone 18')
        assert client.get(f'{recaps.PREFIX}/pilot', headers=headers(phone)).json()['enabled'] is False  # not yet writer
        h.make_writer(phone)
        assert client.get(f'{recaps.PREFIX}/pilot', headers=headers(phone)).json()['enabled'] is True
        # The old phone's job was claimed by its writer: no worker claims it under the new writer.
        with db.transaction(h.config.database_path) as conn:
            assert recaps.claim(conn, h.clock.now_ms(), accounts=recaps.pilot_accounts(h.config)) is None
        # The old phone (no longer the writer) is refused; the new phone submits and its job is sent.
        refused = submit(client, owner, uid(), identity(41))
        assert refused.status_code == 409 and 'not-writer' in refused.text
        fresh = uid()
        assert submit(client, phone, fresh, identity(42)).status_code == 200
        assert h.rows('SELECT state FROM first_recap_job WHERE job_id=?', (stale,)) == [('cancelled',)]
        with db.transaction(h.config.database_path) as conn:
            work = recaps.claim(conn, h.clock.now_ms(), accounts=recaps.pilot_accounts(h.config))
            assert work[:2] == (PILOT_ACCOUNT, fresh)
            assert recaps.start_send(conn, *work, h.clock.now_ms(), scope=recaps.pilot_scope(h.config))
        assert finish(h, work)


def test_a_job_claimed_before_a_phone_switch_is_not_sent_for_the_new_writer(env):
    h, client, owner = env
    assert submit(client, owner, uid(), identity()).status_code == 200
    with db.transaction(h.config.database_path) as conn:
        work = recaps.claim(conn, h.clock.now_ms(), accounts=recaps.pilot_accounts(h.config))
    h.make_writer(h.session(owner, method='apple', label='iPhone 18'))
    with db.transaction(h.config.database_path) as conn:
        assert not recaps.start_send(conn, *work, h.clock.now_ms(), scope=recaps.pilot_scope(h.config))


def test_pilot_gate_refuses_a_send_for_an_account_it_did_not_announce(env):
    h, client, owner = env
    job = uid()
    assert submit(client, owner, job, identity()).status_code == 200
    with db.transaction(h.config.database_path) as conn:
        work = recaps.claim(conn, h.clock.now_ms(), accounts=recaps.pilot_accounts(h.config))
        # The gate names some other account only (or a session list from the release before): nothing is sent.
        conn.execute("UPDATE first_recap_sends_gate SET pilot_session='0f0f0000-0000-4000-8000-00000000000f' WHERE id=1")
        assert not recaps.start_send(conn, *work, h.clock.now_ms())
        conn.execute('UPDATE first_recap_sends_gate SET pilot_session=? WHERE id=1', (owner.session_id,))
        assert not recaps.start_send(conn, *work, h.clock.now_ms())
        assert not recaps.sends_announced(conn, recaps.pilot_scope(h.config))


@pytest.mark.parametrize('accounts', ['a,a', 'a, a '])
def test_config_refuses_a_repeated_pilot_account(tmp_path, accounts):
    from recap_server.config import Config
    with pytest.raises(SystemExit):
        Config.from_env({'RECAP_DATA_DIR': str(tmp_path), 'RECAP_FIRST_RECAP_PILOT_ACCOUNT': accounts})


@pytest.mark.parametrize('sessions', ['s', 's,t', 't,s,u'])
def test_config_accepts_and_ignores_the_old_pilot_session_list(tmp_path, sessions):
    from recap_server.config import Config
    config = Config.from_env({'RECAP_DATA_DIR': str(tmp_path), 'RECAP_FIRST_RECAP_PILOT_ACCOUNT': 'a,b',
                              'RECAP_FIRST_RECAP_PILOT_SESSION': sessions})
    assert recaps.pilot_scope(config) == 'a,b'


def test_purchases_proof_counts_only_a_job_that_may_have_been_bought(env):
    """The phone lifts its purchase fence only when the server confirms cancellation before sending."""
    h, client, owner = env
    library = uid()

    def purchased(conversation, lib=library):
        params = {'conversation_id': conversation, **({'library_id': lib} if lib else {})}
        answer = client.get(f'{recaps.PREFIX}/purchases', params=params, headers=headers(owner))
        assert answer.status_code == 200 and answer.headers['cache-control'] == 'no-store'
        return answer.json()['purchased']

    assert purchased(1501) is False

    # Queued, then cancelled before any send: still never bought.
    job = uid()
    assert submit(client, owner, job, {**identity(1501), 'library_id': library}).status_code == 200
    assert purchased(1501) is True
    cancelled = client.delete(f'{recaps.PREFIX}/{job}', headers=headers(owner)).json()['job']
    assert cancelled['cancelled_before_send'] is True
    assert purchased(1501) is False

    # A send that started is a possible purchase, in this library and across libraries, never in another one.
    sent = uid()
    assert submit(client, owner, sent, {**identity(1502), 'library_id': library}).status_code == 200
    assert start(h, claim(h))
    assert purchased(1502) is True
    assert purchased(1502, lib=None) is True
    assert purchased(1502, lib=uid()) is False

    assert client.get(f'{recaps.PREFIX}/purchases', params={'conversation_id': 'x'}, headers=headers(owner)).status_code == 422
    assert client.get(f'{recaps.PREFIX}/purchases', params={'conversation_id': 1, 'library_id': 'nope'},
                      headers=headers(owner)).status_code == 422


def test_purchases_proof_treats_a_cancel_without_before_send_proof_as_bought(env):
    h, client, owner = env
    library = uid()
    job = uid()
    assert submit(client, owner, job, {**identity(1503), 'library_id': library}).status_code == 200
    with db.transaction(h.config.database_path) as conn:
        conn.execute("UPDATE first_recap_job SET state='cancelled',cancelled_before_send=NULL WHERE job_id=?", (job,))
    answer = client.get(f'{recaps.PREFIX}/purchases', params={'conversation_id': 1503, 'library_id': library}, headers=headers(owner))
    assert answer.json()['purchased'] is True


def test_star_admits_every_account_through_its_current_writer_only(tmp_path):
    """A self-hosted server turns server first recaps on for everyone with `*`; the writer rule still holds."""
    h = harness(tmp_path, first_recap_pilot_account='*', first_recap_dispatch_enabled=True)
    first, second = h.account(), h.account()
    viewer = h.session(first)
    with h.client() as client:
        for person in (first, second):
            assert client.get(f'{recaps.PREFIX}/pilot', headers=headers(person)).json()['enabled'] is True
        assert client.get(f'{recaps.PREFIX}/pilot', headers=headers(viewer)).json()['enabled'] is False
        assert submit(client, viewer, uid(), identity()).status_code == 409
        jobs = {person.account_id: uid() for person in (first, second)}
        for person in (first, second):
            assert submit(client, person, jobs[person.account_id], identity()).status_code == 200
        sent = []
        for _ in range(2):
            with db.transaction(h.config.database_path) as conn:
                work = recaps.claim(conn, h.clock.now_ms(), accounts=recaps.pilot_accounts(h.config))
                assert recaps.start_send(conn, *work, h.clock.now_ms(), scope=recaps.pilot_scope(h.config))
            assert finish(h, work)
            sent.append(work[:2])
        assert sorted(sent) == sorted(jobs.items())
        # Off still stops everything.
        object.__setattr__(h.config, 'first_recap_dispatch_enabled', False)
        assert submit(client, first, uid(), identity(5)).status_code == 503
