"""Hosted invites go through the real sign-in transaction and operator commands (fake Apple only)."""
import json
from concurrent.futures import ThreadPoolExecutor

from apple_fakes import counts, issue_nonce, nonce_live, sign_in, sign_in_body
from conftest import Harness
from recap_server import clock, db, tokens
from recap_server.__main__ import main
from recap_server.config import DAY_MS, HOUR_MS, Config


def _sign_in(client, harness, sub, **fields):
    raw = issue_nonce(client)
    token = harness.apple.token(raw, sub=sub)
    return client.post('/v1/auth/apple', json=sign_in_body(token, raw, **fields))


def _issue(harness, monkeypatch, capsys):
    monkeypatch.setenv('RECAP_DATA_DIR', str(harness.data_dir))
    monkeypatch.setattr(clock.SYSTEM, 'now_ms', harness.clock.now_ms)
    main(['hosted-invite-create', '--expires-in-hours', '1'])
    return json.loads(capsys.readouterr().out)


def test_closed_signups_refuse_an_unknown_hosted_invite_only_after_verification(tmp_path):
    harness = Harness(tmp_path, new_apple_accounts=False)
    harness.app.state.context.config = Config.from_env({
        'RECAP_DATA_DIR': str(harness.data_dir), 'RECAP_NEW_APPLE_ACCOUNTS': 'off', 'RECAP_HOSTED': 'on',
    })
    with harness.client() as client:
        raw = issue_nonce(client)
        code = tokens.new_token()
        bad = harness.apple.token(raw, sub='fixture-sub', aud='not-recap')
        refused = client.post('/v1/auth/apple', json=sign_in_body(bad, raw, inviteCode=code))
        assert refused.json() == {'error': 'apple-refused'}
        assert nonce_live(harness, raw)
        good = harness.apple.token(raw, sub='fixture-sub')
        refused = client.post('/v1/auth/apple', json=sign_in_body(good, raw, inviteCode=code))
        assert (refused.status_code, refused.json()) == (401, {'error': 'invite-invalid'})
        assert not nonce_live(harness, raw)
        assert counts(harness) == (0, 0, 0)
        refused = _sign_in(client, harness, 'fixture-sub')
        assert (refused.status_code, refused.json()) == (401, {'error': 'apple-signups-closed'})


def test_the_same_invite_cannot_enroll_two_verified_accounts(tmp_path, monkeypatch, capsys, caplog):
    harness = Harness(tmp_path, new_apple_accounts=False, hosted_enabled=True)
    invitation = _issue(harness, monkeypatch, capsys)
    assert invitation['expires_at_ms'] == harness.clock.now_ms() + HOUR_MS
    assert harness.rows('SELECT code_hash FROM hosted_invite') == [(tokens.hash_token(invitation['code']),)]
    subs = ('fixture-one', 'fixture-two')
    with harness.client() as client:
        wrong = issue_nonce(client)
        bad_token = harness.apple.token(wrong, sub='fixture-other', aud='not-recap')
        bad_body = sign_in_body(bad_token, wrong, inviteCode=invitation['code'])
        assert client.post('/v1/auth/apple', json=bad_body).json() == {'error': 'apple-refused'}
        bodies = []
        for sub in subs:
            raw = issue_nonce(client)
            bodies.append(sign_in_body(harness.apple.token(raw, sub=sub), raw, inviteCode=invitation['code']))
        with ThreadPoolExecutor(max_workers=2) as workers:
            replies = list(workers.map(lambda body: client.post('/v1/auth/apple', json=body), bodies))
        assert sorted(reply.status_code for reply in replies) == [200, 401]
        winner = next(i for i, reply in enumerate(replies) if reply.status_code == 200)
        assert replies[1 - winner].json() == {'error': 'invite-invalid'}
        account = replies[winner].json()['accountId']
        assert replies[winner].json()['created'] is True
        assert harness.rows('SELECT account_id FROM hosted_enrollment') == [(account,)]
        repeated = _sign_in(client, harness, subs[winner],
                            inviteCode=invitation['code'])
        assert repeated.status_code == 200
        assert repeated.json()['accountId'] == account and repeated.json()['created'] is False
        spare = _issue(harness, monkeypatch, capsys)
        assert _sign_in(client, harness, subs[winner], inviteCode=spare['code']).status_code == 200
        assert harness.rows('SELECT redeemed_at FROM hosted_invite WHERE id=?', (spare['id'],)) == [(None,)]
        with db.transaction(harness.config.database_path) as conn:
            conn.execute('DELETE FROM account WHERE id=?', (account,))
        assert harness.rows('SELECT account_id FROM hosted_enrollment') == []
        assert _sign_in(client, harness, 'fixture-three', inviteCode=invitation['code']).json() == {'error': 'invite-invalid'}
    assert invitation['code'] not in caplog.text


def test_expired_and_revoked_invites_are_indistinguishable(tmp_path, monkeypatch, capsys):
    harness = Harness(tmp_path, new_apple_accounts=False, hosted_enabled=True)
    expired = _issue(harness, monkeypatch, capsys)
    harness.clock.advance(HOUR_MS)
    revoked = _issue(harness, monkeypatch, capsys)
    main(['hosted-invite-revoke', revoked['id']])
    assert revoked['code'] not in capsys.readouterr().out
    with harness.client() as client:
        for code in (expired['code'], revoked['code'], tokens.new_token()):
            response = _sign_in(client, harness, 'new-fixture', inviteCode=code)
            assert (response.status_code, response.json()) == (401, {'error': 'invite-invalid'})
    assert counts(harness) == (0, 0, 0)


def test_feature_off_ignores_codes_and_existing_account_can_opt_in_later(tmp_path, monkeypatch, capsys):
    harness = Harness(tmp_path)
    invitation = _issue(harness, monkeypatch, capsys)
    with harness.client() as client:
        first = _sign_in(client, harness, 'existing-fixture', inviteCode=invitation['code'])
        assert first.status_code == 200 and first.json()['created'] is True
        assert harness.rows('SELECT redeemed_at FROM hosted_invite') == [(None,)]
        assert harness.rows('SELECT account_id FROM hosted_enrollment') == []
        harness.app.state.context.config = Config(data_dir=harness.data_dir, new_apple_accounts=False)
        refused = _sign_in(client, harness, 'other-fixture', inviteCode=invitation['code'])
        assert (refused.status_code, refused.json()) == (401, {'error': 'apple-signups-closed'})
        harness.app.state.context.config = Config.from_env({
            'RECAP_DATA_DIR': str(harness.data_dir), 'RECAP_HOSTED': 'on', 'RECAP_NEW_APPLE_ACCOUNTS': 'off',
        })
        assert sign_in(client, harness, sub='existing-fixture')['created'] is False
        opted_in = _sign_in(client, harness, 'existing-fixture', inviteCode=invitation['code'])
        assert opted_in.status_code == 200 and opted_in.json()['created'] is False
        assert harness.rows('SELECT account_id FROM hosted_enrollment') == [(first.json()['accountId'],)]

def test_invite_for_an_existing_account_cannot_be_spent_by_another_apple_identity(tmp_path, monkeypatch, capsys):
    harness = Harness(tmp_path, hosted_enabled=True)
    invite = _issue(harness, monkeypatch, capsys)
    with harness.client() as client:
        account = sign_in(client, harness, sub='fixture-original')['accountId']
        other = _sign_in(client, harness, 'fixture-other', inviteCode=invite['code'], expectedAccountId=account)
        assert (other.status_code, other.json()) == (409, {'error': 'different-account'})
        assert harness.rows('SELECT redeemed_at FROM hosted_invite WHERE id=?', (invite['id'],)) == [(None,)]
        assert harness.rows('SELECT account_id FROM hosted_enrollment') == []
        original = _sign_in(client, harness, 'fixture-original', inviteCode=invite['code'], expectedAccountId=account)
        assert original.status_code == 200 and original.json()['accountId'] == account
        assert harness.rows('SELECT account_id FROM hosted_enrollment') == [(account,)]


def test_sign_in_after_membership_end_keeps_the_enrollment_and_a_spare_invite_spends_nothing(tmp_path, monkeypatch, capsys):
    harness = Harness(tmp_path, hosted_enabled=True, hosted_membership_days=30)
    invitation = _issue(harness, monkeypatch, capsys)
    with harness.client() as client:
        joined = _sign_in(client, harness, 'fixture-end', inviteCode=invitation['code'])
        assert joined.status_code == 200 and joined.json()['created'] is True
        account = joined.json()['accountId']
        enrolled = harness.rows('SELECT enrolled_at FROM hosted_enrollment WHERE account_id=?', (account,))[0][0]
        harness.clock.advance(30 * DAY_MS)  # Exactly the end moment.
        again = _sign_in(client, harness, 'fixture-end')
        assert again.status_code == 200 and again.json()['created'] is False
        assert harness.rows('SELECT enrolled_at FROM hosted_enrollment WHERE account_id=?', (account,)) == [(enrolled,)]
        usage = client.get('/v1/hosted/usage', headers={'Authorization': 'Bearer ' + again.json()['token']})
        assert usage.status_code == 200
        assert usage.json()['stop_reason'] == 'membership-ended'
        assert usage.json()['membership_ends_at_ms'] == enrolled + 30 * DAY_MS
        spare = _issue(harness, monkeypatch, capsys)
        third = _sign_in(client, harness, 'fixture-end', inviteCode=spare['code'])
        assert third.status_code == 200
        assert harness.rows('SELECT redeemed_at FROM hosted_invite WHERE id=?', (spare['id'],)) == [(None,)]
        assert harness.rows('SELECT enrolled_at FROM hosted_enrollment WHERE account_id=?', (account,)) == [(enrolled,)]
