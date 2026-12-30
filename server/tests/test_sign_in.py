"""POST /v1/auth/apple and its nonce (addendum 3.1, 3.3, 3.4): created and existing accounts, the writer of a created
account, one transaction for all of it, the nonce's life and cap, the code-exchange hook, and what is never kept."""
import json
import logging
import sqlite3
import threading
import uuid

import httpx
import pytest
from fastapi.testclient import TestClient

from apple_fakes import SUB, bearer, counts, issue_nonce, nonce_live, sign_in, sign_in_body
from conftest import Harness, LiveServer, journal_key, put, server_log
from recap_server import apple, db, tokens, writers
from recap_server.app import create_app
from recap_server.config import Config, HOUR_MS, MINUTE_MS


def _me(client, token):
    return client.get('/v1/me', headers=bearer(token))


def test_a_new_sub_creates_an_account_and_its_first_session_is_the_writer(harness, client):
    raw = issue_nonce(client)
    body = sign_in_body(harness.apple.token(raw), raw, deviceLabel='  iPhone\t17   Pro Max ')
    response = client.post('/v1/auth/apple', json=body)
    assert response.status_code == 200
    answer = response.json()
    assert set(answer) == {'token', 'accountId', 'created'} and answer['created'] is True
    assert uuid.UUID(answer['accountId']).version == 4 and str(uuid.UUID(answer['accountId'])) == answer['accountId']
    assert tokens.well_formed(answer['token'])
    assert counts(harness) == (1, 1, 1)
    (sub, account_id, linked_at), = harness.rows('SELECT sub, account_id, linked_at FROM apple_identity')
    assert (sub, account_id, linked_at) == (SUB, answer['accountId'], harness.clock.now_ms())
    (method, label, proved, owner), = harness.rows('SELECT method, device_label, proved_at, account_id FROM session')
    assert (method, label, proved, owner) == ('apple', 'iPhone 17 Pro Max', harness.clock.now_ms(), answer['accountId'])
    me = _me(client, answer['token']).json()
    assert me['accountId'] == answer['accountId'] and me['writer'] is True
    person = type('P', (), {'headers': bearer(answer['token'])})()
    key_id = uuid.uuid4().hex
    assert client.post('/v1/me/keys', headers=person.headers, json={'keyId': key_id}).status_code == 200
    assert put(client, person, journal_key(), b'first object', key_id=key_id).status_code == 201
    assert not nonce_live(harness, raw)


def test_a_known_sub_signs_into_the_same_account_as_a_new_non_writer_session(harness, client):
    first = sign_in(client, harness)
    harness.clock.advance(1000)
    second = sign_in(client, harness)
    assert second['created'] is False and second['accountId'] == first['accountId']
    assert second['token'] != first['token']
    assert counts(harness) == (1, 2, 1)
    assert _me(client, second['token']).json()['writer'] is False
    person = type('P', (), {'headers': bearer(second['token'])})()
    refused = put(client, person, journal_key(), b'x')
    assert refused.status_code == 409 and refused.json() == {'error': 'not-writer'}
    assert _me(client, first['token']).json()['writer'] is True


def test_closed_signups_has_its_own_refusal_only_for_a_verified_new_sub(harness, client):
    first = sign_in(client, harness)
    closed = Config.from_env({'RECAP_DATA_DIR': str(harness.data_dir), 'RECAP_NEW_APPLE_ACCOUNTS': 'off'})
    app = create_app(closed, clock=harness.clock, free_bytes=harness.disk, free_inodes=harness.disk.free_inodes,
                     storage=harness.storage, apple_fetch=harness.apple.fetch)
    with TestClient(app) as private:
        raw = issue_nonce(private)
        other = sign_in_body(harness.apple.token(raw, sub='another-apple-sub'), raw)
        refused = private.post('/v1/auth/apple', json=other)
        assert refused.status_code == 401 and refused.json() == {'error': 'apple-signups-closed'}
        assert not nonce_live(harness, raw)

        replay = private.post('/v1/auth/apple', json=other)
        assert replay.status_code == 401 and replay.json() == {'error': 'apple-refused'}

        raw = issue_nonce(private)
        bad_token = harness.apple.token(raw, sub='another-apple-sub', aud='not-recap')
        invalid = private.post('/v1/auth/apple', json=sign_in_body(bad_token, raw))
        assert invalid.status_code == 401 and invalid.json() == {'error': 'apple-refused'}
        assert nonce_live(harness, raw)
        assert counts(harness) == (1, 1, 1)

        again = sign_in(private, harness)
        assert again['created'] is False and again['accountId'] == first['accountId']
        assert _me(private, first['token']).json()['writer'] is True
        assert _me(private, again['token']).json()['writer'] is False


def test_with_no_writer_row_a_sign_in_still_assigns_none(harness, client):
    first = sign_in(client, harness)
    with db.transaction(harness.config.database_path) as conn:
        conn.execute('DELETE FROM writer')
    second = sign_in(client, harness)
    assert second['created'] is False
    assert harness.rows('SELECT count(*) FROM writer') == [(0,)]
    assert _me(client, first['token']).json()['writer'] is False
    assert _me(client, second['token']).json()['writer'] is False


def test_a_sign_in_into_an_account_with_a_pending_deletion_is_allowed(harness, client):
    first = sign_in(client, harness)
    with db.transaction(harness.config.database_path) as conn:
        conn.execute('UPDATE account SET deletion_requested_at = 1')
    assert sign_in(client, harness)['accountId'] == first['accountId']


def test_a_revoked_identity_signs_in_again_and_is_no_longer_revoked(harness, client):
    first = sign_in(client, harness)
    with db.transaction(harness.config.database_path) as conn:
        conn.execute("UPDATE apple_identity SET revoked_at = 5, refresh_token_sealed = x'0102'")
    again = sign_in(client, harness)
    assert again['created'] is False and again['accountId'] == first['accountId']
    assert harness.rows('SELECT revoked_at, refresh_token_sealed FROM apple_identity') == [(None, b'\x01\x02')]


def test_two_concurrent_first_sign_ins_make_one_account_and_one_writer(harness):
    with LiveServer(harness.app) as server, httpx.Client(base_url=server.url, timeout=30) as http:
        bodies = []
        for _ in range(2):
            raw = http.post('/v1/auth/apple/nonce').json()['nonce']
            bodies.append(sign_in_body(harness.apple.token(raw), raw))
        start = threading.Barrier(2)
        answers = [None, None]

        def go(i):
            start.wait()
            with httpx.Client(base_url=server.url, timeout=30) as own:
                answers[i] = own.post('/v1/auth/apple', json=bodies[i])
        threads = [threading.Thread(target=go, args=(i,)) for i in range(2)]
        for thread in threads:
            thread.start()
        for thread in threads:
            thread.join(30)
        assert [a.status_code for a in answers] == [200, 200]
        results = [a.json() for a in answers]
        assert sorted(r['created'] for r in results) == [False, True]
        assert results[0]['accountId'] == results[1]['accountId']
        creator = next(r for r in results if r['created'])
        other = next(r for r in results if not r['created'])
        assert http.get('/v1/me', headers=bearer(creator['token'])).json()['writer'] is True
        assert http.get('/v1/me', headers=bearer(other['token'])).json()['writer'] is False
    assert counts(harness) == (1, 2, 1)
    assert harness.rows('SELECT count(*) FROM writer') == [(1,)]
    assert harness.apple.fetches == 1


def test_a_failure_inside_the_sign_in_rolls_it_all_back_and_keeps_the_nonce(harness, client, monkeypatch, caplog):
    raw = issue_nonce(client)
    body = sign_in_body(harness.apple.token(raw), raw)

    def broken(*_args, **_kwargs):
        raise RuntimeError('fault injected after the take')
    monkeypatch.setattr(writers, 'assign', broken)
    with caplog.at_level(logging.INFO):
        response = client.post('/v1/auth/apple', json=body)
    assert response.status_code == 500 and response.json() == {'error': 'server'}
    assert 'request failed: RuntimeError' in server_log(caplog)
    assert counts(harness) == (0, 0, 0)
    assert harness.rows('SELECT count(*) FROM writer') == [(0,)]
    assert nonce_live(harness, raw)
    monkeypatch.undo()
    retry = client.post('/v1/auth/apple', json=body)
    assert retry.status_code == 200 and retry.json()['created'] is True
    assert counts(harness) == (1, 1, 1)


def test_the_code_exchange_hook_runs_after_a_sign_in_and_never_on_a_refusal(harness, client, monkeypatch):
    calls = []

    def spy(code, sub):
        calls.append((code, sub, counts(harness)))  # what is committed when it runs
    monkeypatch.setattr(harness.app.state.context.apple_tokens, 'exchange', spy)
    raw = issue_nonce(client)
    ok = client.post('/v1/auth/apple', json=sign_in_body(harness.apple.token(raw), raw, authorizationCode='c.code-1'))
    assert ok.status_code == 200
    assert calls == [('c.code-1', SUB, (1, 1, 1))]
    raw = issue_nonce(client)
    refused = client.post('/v1/auth/apple', json=sign_in_body(harness.apple.token(raw, aud='x'), raw,
                                                              authorizationCode='c.code-2'))
    assert refused.status_code == 401 and len(calls) == 1
    sign_in(client, harness)  # no code given: nothing to exchange
    assert len(calls) == 1


def test_a_failing_code_exchange_does_not_change_the_answer(harness, client, monkeypatch, caplog):
    def broken(code, sub):
        raise ConnectionError('apple said no to ' + code)
    monkeypatch.setattr(harness.app.state.context.apple_tokens, 'exchange', broken)
    raw = issue_nonce(client)
    with caplog.at_level(logging.INFO):
        ok = client.post('/v1/auth/apple', json=sign_in_body(harness.apple.token(raw), raw, authorizationCode='c.zz'))
    assert ok.status_code == 200 and ok.json()['created'] is True
    text = server_log(caplog)
    assert 'apple code exchange failed: ConnectionError' in text and 'c.zz' not in text


def test_exchange_without_owner_configuration_is_unavailable(harness):
    with pytest.raises(apple.AppleUnavailable):
        apple.exchange_code('code', sub=SUB, config=harness.config)


def test_a_user_that_differs_from_sub_is_refused_and_absent_is_fine(harness, client):
    raw = issue_nonce(client)
    token = harness.apple.token(raw)
    response = client.post('/v1/auth/apple', json=sign_in_body(token, raw, user='someone-else'))
    assert response.status_code == 401 and response.json() == {'error': 'apple-refused'}
    assert counts(harness) == (0, 0, 0) and nonce_live(harness, raw)
    assert client.post('/v1/auth/apple', json=sign_in_body(token, raw, user=SUB)).json()['created'] is True
    assert sign_in(client, harness)['created'] is False  # no `user` at all


@pytest.mark.parametrize('body, fields', [
    (b'not json', ['body']),
    (b'', ['body']),
    (b'[]', ['body']),
    (b'{"identityToken": "a", "identityToken": "b", "nonce": "x"}', ['body']),
    (b'{"identityToken": NaN}', ['body']),
    (b'\xff{}', ['body']),
    (json.dumps({'nonce': 'n' * 43}).encode(), ['identityToken']),
    (json.dumps({'identityToken': '', 'nonce': 'n' * 43}).encode(), ['identityToken']),
    (json.dumps({'identityToken': 'a' * 2049, 'nonce': 'n' * 43}).encode(), ['identityToken']),
    (json.dumps({'identityToken': 5, 'nonce': 'n' * 43}).encode(), ['identityToken']),
    (json.dumps({'identityToken': 'a.b.c', 'nonce': 'short'}).encode(), ['nonce']),
    (json.dumps({'identityToken': 'a.b.c', 'nonce': 'n' * 43, 'user': 'u' * 256}).encode(), ['user']),
    (json.dumps({'identityToken': 'a.b.c', 'nonce': 'n' * 43, 'user': 7}).encode(), ['user']),
    (json.dumps({'identityToken': 'a.b.c', 'nonce': 'n' * 43, 'authorizationCode': 'c' * 513}).encode(),
     ['authorizationCode']),
    (json.dumps({'identityToken': 'a.b.c', 'nonce': 'n' * 43, 'deviceLabel': 'd' * 201}).encode(), ['deviceLabel']),
    (json.dumps({'identityToken': None, 'nonce': None, 'deviceLabel': []}).encode(),
     ['identityToken', 'nonce', 'deviceLabel']),
])
def test_bad_input_is_422_with_its_fields_and_fetches_nothing(harness, client, body, fields):
    response = client.post('/v1/auth/apple', content=body, headers={'Content-Type': 'application/json'})
    assert response.status_code == 422 and response.json() == {'error': 'invalid', 'fields': fields}
    assert harness.apple.fetches == 0 and counts(harness) == (0, 0, 0)


def test_unknown_fields_are_ignored_and_the_account_comes_from_the_token_only(harness, client):
    raw = issue_nonce(client)
    body = sign_in_body(harness.apple.token(raw), raw, accountId=str(uuid.uuid4()), sub='other', writer=True)
    answer = client.post('/v1/auth/apple', json=body).json()
    assert answer['created'] is True and answer['accountId'] != body['accountId']
    assert harness.rows('SELECT sub FROM apple_identity') == [(SUB,)]


# -- The nonce. ---------------------------------------------------------------------------------------------------------

def test_the_nonce_is_shown_once_and_stored_only_as_its_hash(harness, client):
    response = client.post('/v1/auth/apple/nonce', content=b'{"ignored": true}')
    assert response.status_code == 200
    answer = response.json()
    assert set(answer) == {'nonce', 'expiresAt'} and tokens.well_formed(answer['nonce'])
    assert type(answer['expiresAt']) is int and answer['expiresAt'] == harness.clock.now_ms() + 10 * MINUTE_MS
    rows = harness.rows('SELECT nonce_hash, purpose, session_id, expires_at FROM apple_nonce')
    assert rows == [(tokens.hash_token(answer['nonce']), 'sign-in', None, answer['expiresAt'])]
    assert apple.nonce_claim_for(answer['nonce']) == rows[0][0]
    assert issue_nonce(client) != answer['nonce']


def test_a_nonce_is_alive_until_just_before_ten_minutes_and_dead_at_ten(harness, client):
    raw = issue_nonce(client)
    harness.clock.advance(10 * MINUTE_MS - 1)
    assert sign_in(client, harness, raw_nonce=raw)['created'] is True
    raw = issue_nonce(client)
    harness.clock.advance(10 * MINUTE_MS)
    response = client.post('/v1/auth/apple', json=sign_in_body(harness.apple.token(raw), raw))
    assert response.status_code == 401 and response.json() == {'error': 'apple-refused'}
    assert counts(harness) == (1, 1, 1)


def test_the_live_nonce_cap_answers_slowed_and_expired_rows_are_pruned(tmp_path):
    harness = Harness(tmp_path, apple_nonce_max=3)
    with harness.client() as client:
        for _ in range(3):
            issue_nonce(client)
        capped = client.post('/v1/auth/apple/nonce')
        assert capped.status_code == 429 and capped.json() == {'error': 'slowed'}
        assert harness.rows('SELECT count(*) FROM apple_nonce') == [(3,)]
        harness.clock.advance(10 * MINUTE_MS)
        raw = issue_nonce(client)
        assert harness.rows('SELECT count(*) FROM apple_nonce') == [(1,)]  # the three expired rows went first
        assert sign_in(client, harness, raw_nonce=raw)['created'] is True
        # Existing sessions are untouched by the cap.
        for _ in range(3):
            issue_nonce(client)
        assert client.post('/v1/auth/apple/nonce').status_code == 429
        assert client.get('/v1/me', headers=harness.account().headers).status_code == 200


def test_pruning_takes_at_most_one_hundred_expired_rows_per_issue(harness, client):
    with db.transaction(harness.config.database_path) as conn:
        for _ in range(250):
            conn.execute("INSERT INTO apple_nonce(nonce_hash, purpose, expires_at) VALUES (?, 'sign-in', ?)",
                         (tokens.hash_token(tokens.new_token()), harness.clock.now_ms()))
    issue_nonce(client)
    assert harness.rows('SELECT count(*) FROM apple_nonce') == [(151,)]


# -- What is never kept, said or logged. --------------------------------------------------------------------------------

def test_no_email_token_code_or_raw_nonce_is_in_the_database_file(harness, client):
    email = 'someone.private@privaterelay.example'
    raw = issue_nonce(client)
    token = harness.apple.token(raw, email=email, email_verified=True, is_private_email=True, real_user_status=2)
    answer = client.post('/v1/auth/apple', json=sign_in_body(token, raw, authorizationCode='c.secret-code-7',
                                                              deviceLabel='iPhone 17')).json()
    assert answer['created'] is True
    conn = harness.connect()
    conn.execute('PRAGMA wal_checkpoint(TRUNCATE)')
    conn.close()
    files = [p for p in harness.data_dir.iterdir() if p.name.startswith('recap-server.sqlite')]
    blob = b''.join(p.read_bytes() for p in files)
    for absent in (email, 'privaterelay', token, token.split('.')[1], 'c.secret-code-7', raw, answer['token']):
        assert absent.encode() not in blob, absent[:20]
    assert SUB.encode() in blob  # the one Apple value the server keeps (2.1)


def test_logs_name_no_token_code_nonce_sub_id_or_address(tmp_path, caplog, monkeypatch):
    harness = Harness(tmp_path)

    def broken(code, sub):
        raise ValueError(code + sub)
    monkeypatch.setattr(harness.app.state.context.apple_tokens, 'exchange', broken)
    secrets = []
    with caplog.at_level(logging.DEBUG), harness.client() as client:
        raw = issue_nonce(client)
        token = harness.apple.token(raw)
        answer = client.post('/v1/auth/apple', json=sign_in_body(token, raw, authorizationCode='c.code-in-logs',
                                                                  deviceLabel='iPhone 17')).json()
        bad_raw = issue_nonce(client)
        bad = harness.apple.token(bad_raw, aud='com.example.other')
        assert client.post('/v1/auth/apple', json=sign_in_body(bad, bad_raw)).status_code == 401
        proof_raw = client.post('/v1/me/proof/apple/nonce', headers=bearer(answer['token'])).json()['nonce']
        proof = harness.apple.token(proof_raw)
        assert client.post('/v1/me/proof/apple', json=sign_in_body(proof, proof_raw),
                           headers=bearer(answer['token'])).status_code == 204
        harness.apple.failing = True
        harness.clock.advance(25 * HOUR_MS)
        late_raw = issue_nonce(client)
        late = harness.apple.token(late_raw)
        assert client.post('/v1/auth/apple', json=sign_in_body(late, late_raw)).status_code == 503
        secrets += [raw, token, bad_raw, bad, proof_raw, proof, late_raw, late, 'c.code-in-logs', answer['token'],
                    answer['accountId'], SUB]
        secrets += [apple.nonce_claim_for(n) for n in (raw, bad_raw, proof_raw, late_raw)]
        secrets += [row[0] for row in harness.rows('SELECT id FROM session')]
    text = server_log(caplog)
    assert 'apple code exchange failed: ValueError' in text
    for secret in [*secrets, '127.0.0.1', 'testclient']:
        assert secret not in text, secret[:12]
    assert all(record.name not in ('httpx', 'httpcore') or record.levelno >= logging.WARNING
               for record in caplog.records)


def test_identity_and_sign_in_answers_keep_secrets_out_of_repr():
    from recap_server.accounts import SignedIn
    assert SUB not in repr(apple.Identity(SUB))
    assert 'tok' not in repr(SignedIn('acct', 'sess', 'tok' * 15, True))


# -- Body size and the schema rule. -------------------------------------------------------------------------------------

def test_a_5_kib_body_is_413_and_every_field_at_its_maximum_fits(harness, client):
    big = client.post('/v1/auth/apple', content=b'{' + b' ' * (5 * 1024) + b'}',
                      headers={'Content-Type': 'application/json'})
    assert big.status_code == 413 and big.json() == {'error': 'too-large'}
    fullest = json.dumps(sign_in_body('t' * 2048, 'n' * 43, user='u' * 255, authorizationCode='c' * 512,
                                      deviceLabel='d' * 200)).encode()
    assert len(fullest) <= harness.config.small_body
    response = client.post('/v1/auth/apple', content=fullest, headers={'Content-Type': 'application/json'})
    assert response.status_code == 401 and response.json() == {'error': 'apple-refused'}  # past the limit, refused


def test_an_account_has_at_most_one_apple_identity(harness):
    a = harness.account()
    conn = harness.connect()
    conn.execute('INSERT INTO apple_identity(sub, account_id, linked_at) VALUES (?, ?, 1)', ('sub-one', a.account_id))
    with pytest.raises(sqlite3.IntegrityError):
        conn.execute('INSERT INTO apple_identity(sub, account_id, linked_at) VALUES (?, ?, 1)', ('sub-two', a.account_id))
    names = {name for (name,) in conn.execute("SELECT name FROM sqlite_schema WHERE type = 'index' "
                                              "AND tbl_name = 'apple_identity'")}
    assert 'apple_identity_one_per_account' in names and 'apple_identity_account' not in names
    conn.close()
