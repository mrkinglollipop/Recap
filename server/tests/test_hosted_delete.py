"""Hosted deletion uses the real account proof gate and the existing scoped file purges."""
from types import SimpleNamespace

import pytest

from recap_server import db, deletion, hosted_invites, sessions, tokens
from recap_server.config import DAY_MS
from recap_server.processing import audit, store as stores
from test_hosted_invites import _sign_in
from test_processing_store import FakeRemote, master_harness, seed, snapshot


def _enroll(harness, person):
    with db.transaction(harness.config.database_path) as conn:
        conn.execute('INSERT INTO hosted_enrollment(account_id,enrolled_at) VALUES (?,?)',
                     (person.account_id, harness.clock.now_ms()))


def _prove(harness, person):
    with db.transaction(harness.config.database_path) as conn:
        sessions.prove(conn, person.session_id, now_ms=harness.clock.now_ms())


def _delete(client, person, receipt):
    return client.put('/v1/hosted/deletion', headers=person.headers, json={'receipt': receipt})


def _status(client, receipt):
    return client.get('/v1/hosted/deletion', headers={'Authorization': f'Bearer {receipt}'})


def test_hosted_deletion_requires_fresh_account_proof_even_when_hosted_is_off(tmp_path):
    h = master_harness(tmp_path)
    person = h.account()
    _enroll(h, person)
    receipt = tokens.new_token()
    h.clock.advance(sessions.PROOF_MS)
    with h.client() as client:
        refused = _delete(client, person, receipt)
        assert (refused.status_code, refused.json()) == (403, {'error': 'proof-needed'})
        assert _status(client, receipt).status_code == 404
        _prove(h, person)
        response = _delete(client, person, receipt)
        assert (response.status_code, response.json()) == (202, {'state': 'deleting', 'finished_at_ms': None})
        assert response.headers['Cache-Control'] == 'no-store'
        assert client.get('/v1/hosted/usage', headers=person.headers).status_code == 404
        assert client.get('/v1/me', headers=person.headers).status_code == 200
        deletion.run_due(h.config, h.storage, now_ms=h.clock.now_ms())
        assert _status(client, receipt).json() == {'state': 'deleted', 'finished_at_ms': h.clock.now_ms()}
        repeated = _delete(client, person, receipt)
        assert repeated.status_code == 200
        h.clock.advance(7 * DAY_MS)
        assert _status(client, receipt).status_code == 404


def test_hosted_deletion_fences_and_purges_only_the_owned_storage_scope(tmp_path, monkeypatch):
    from recap_server import hosted_delete, hosted_meter
    from recap_server.errors import Failure

    h = master_harness(tmp_path, hosted_enabled=True, hosted_budget_microusd=100)
    person = h.account()
    _enroll(h, person)
    remote = FakeRemote()
    monkeypatch.setattr(stores, 'remote_client', lambda config: remote)
    with db.transaction(h.config.database_path) as conn:
        hosted_meter.reserve(conn, h.config, person.account_id, 'recap', 'fixture',
                             units=1, part=0, cost_ceiling=10, now_ms=h.clock.now_ms())
        scope = hosted_delete.storage_account(conn, person.account_id, now_ms=h.clock.now_ms())
        scoped_session = sessions.start(conn, scope, 'apple', '', now_ms=h.clock.now_ms())
        assert scope == hosted_delete.storage_account(conn, person.account_id, now_ms=h.clock.now_ms())
        conn.execute('INSERT INTO apple_identity(sub,account_id,linked_at) VALUES (?,?,?)',
                     ('fixture-sub', person.account_id, h.clock.now_ms()))
        invite = hosted_invites.create(conn, now_ms=h.clock.now_ms(), expires_at_ms=h.clock.now_ms() + DAY_MS)
    scoped = SimpleNamespace(account_id=scope)
    seed(h, person)
    seed(h, scoped)
    seed(h, scoped, remote=remote, enrollment='remote-example', profile='8')
    kept = snapshot(h, person)
    receipt = tokens.new_token()
    remote.fail = True
    _prove(h, person)
    with h.client() as client:
        assert _delete(client, person, receipt).status_code == 202
        assert _delete(client, person, receipt).status_code == 202
        assert _delete(client, person, tokens.new_token()).json() == {'error': 'deletion-in-progress'}
        assert _status(client, tokens.new_token()).status_code == 404
        assert _status(client, receipt).json() == {'state': 'deleting', 'finished_at_ms': None}
        assert client.get('/v1/me', headers={'Authorization': f'Bearer {scoped_session.token}'}).status_code == 401
        assert client.get('/v1/me', headers=person.headers).status_code == 200
        assert _sign_in(client, h, 'fixture-sub', inviteCode=invite['code']).json() == {'error': 'deletion-in-progress'}
        assert h.rows('SELECT redeemed_at FROM hosted_invite') == [(None,)]
        assert h.rows('SELECT account_id FROM hosted_usage_reservation') == []
        assert h.rows('SELECT reserved_microusd FROM hosted_spend_total') == [(10,)]
        with db.transaction(h.config.database_path) as conn:
            with pytest.raises(Failure) as refused:
                hosted_delete.storage_account(conn, person.account_id, now_ms=h.clock.now_ms())
            assert refused.value.code == 'not-found'
        assert audit.counts(h.config, scope)['data_key'] is False
        deletion.run_due(h.config, h.storage, now_ms=h.clock.now_ms())
        assert _status(client, receipt).json()['state'] == 'deleting'
        assert remote.objects
    attempts = h.rows('SELECT sum(attempts) FROM processing_purge')
    remote.fail = False
    restarted = master_harness(tmp_path, hosted_enabled=True, hosted_budget_microusd=100)
    with restarted.client() as client:
        assert _status(client, receipt).json()['state'] == 'deleting'
        assert restarted.rows('SELECT sum(attempts) FROM processing_purge') == attempts
        deletion.run_due(restarted.config, restarted.storage, now_ms=restarted.clock.now_ms())
        assert _status(client, receipt).json() == {'state': 'deleted', 'finished_at_ms': restarted.clock.now_ms()}
    after = audit.counts(h.config, scope)
    assert not after['account'] and not after['files'] and not after['pending_purges']
    assert not any(after['rows'].values()) and not remote.objects
    assert snapshot(h, person) == kept
    assert h.rows('SELECT account_id FROM hosted_deletion_active') == []
    assert h.rows('SELECT account_id FROM deletion_log') == []
    assert h.rows('SELECT storage_account_id FROM hosted_deletion_receipt') == [(None,)]

    # Only the original Apple account can spend the replacement code after the hosted scope is gone.
    with restarted.client() as client:
        wrong = _sign_in(client, restarted, 'other-fixture', inviteCode=invite['code'], expectedAccountId=person.account_id)
        assert (wrong.status_code, wrong.json()) == (409, {'error': 'different-account'})
        renewed = _sign_in(client, restarted, 'fixture-sub', inviteCode=invite['code'], expectedAccountId=person.account_id)
        assert renewed.status_code == 200 and renewed.json()['accountId'] == person.account_id
        assert renewed.json()['created'] is False
    assert restarted.rows('SELECT account_id FROM hosted_enrollment') == [(person.account_id,)]


def test_hosted_deletion_still_works_after_the_membership_end_and_a_new_invitation_is_a_new_enrollment(tmp_path):
    h = master_harness(tmp_path, hosted_enabled=True, hosted_budget_microusd=100, hosted_membership_days=30)
    person = h.account()
    _enroll(h, person)
    enrolled = h.clock.now_ms()
    end = enrolled + 30 * DAY_MS
    with db.transaction(h.config.database_path) as conn:
        conn.execute('INSERT INTO apple_identity(sub,account_id,linked_at) VALUES (?,?,?)',
                     ('fixture-end-sub', person.account_id, h.clock.now_ms()))
        invite = hosted_invites.create(conn, now_ms=h.clock.now_ms(), expires_at_ms=h.clock.now_ms() + 31 * DAY_MS)
    h.clock.advance(30 * DAY_MS)  # Exactly the end moment.
    receipt = tokens.new_token()
    _prove(h, person)
    with h.client() as client:
        started = _delete(client, person, receipt)
        assert (started.status_code, started.json()) == (202, {'state': 'deleting', 'finished_at_ms': None})
        assert client.get('/v1/me', headers=person.headers).status_code == 200
        deletion.run_due(h.config, h.storage, now_ms=h.clock.now_ms())
        assert _status(client, receipt).json() == {'state': 'deleted', 'finished_at_ms': h.clock.now_ms()}
        # Only an operator-issued new invitation enrolls the same account again; it starts a new enrollment date.
        renewed_at = h.clock.now_ms()
        renewed = _sign_in(client, h, 'fixture-end-sub', inviteCode=invite['code'], expectedAccountId=person.account_id)
        assert renewed.status_code == 200 and renewed.json()['accountId'] == person.account_id
        assert h.rows('SELECT enrolled_at FROM hosted_enrollment WHERE account_id=?', (person.account_id,)) == [(renewed_at,)]
        assert renewed_at == end and renewed_at != enrolled
        usage = client.get('/v1/hosted/usage', headers={'Authorization': 'Bearer ' + renewed.json()['token']})
        assert usage.status_code == 200
        assert usage.json()['membership_ends_at_ms'] == renewed_at + 30 * DAY_MS
        assert usage.json()['stop_reason'] is None
