"""KA4/9/10/13/14/15, adapted for writer-only adoption and R147's per-account ids."""
import pytest
from contextlib import closing

from conftest import db_key, put
from recap_server import db, registry, sessions
from recap_server.config import DAY_MS, KEY_SUPERSEDE_MS
from registry_helpers import fresh_body, keys, new_key, recovery, register, simultaneous, state, wrap_body


def test_KA4_retry_keeps_one_row_and_original_ordinal(harness, client):
    a = harness.account(key=False)
    key = new_key()
    first = register(client, a, key)
    before = state(harness)
    assert register(client, a, key).json() == first.json() == {'result': 'adopted', 'keyId': key, 'ordinal': 1}
    assert state(harness) == before
    bad = register(client, a, key, held=True, ordinal=2)
    assert bad.status_code == 422 and bad.json()['fields'] == ['ordinal']


def test_KA10_second_candidate_is_conflict_and_current_stays(harness, client):
    a = harness.account()
    before = state(harness)
    response = register(client, a)
    assert response.status_code == 409 and response.json() == {'error': 'conflict'}
    assert state(harness) == before and keys(client, a)['current'] == a.key_id


def test_KA10_concurrent_candidates_one_wins(harness):
    a = harness.account(key=False)
    requests = [('POST', '/v1/me/keys', {'headers': a.headers, 'json': {'keyId': new_key()}}) for _ in range(2)]
    answers = simultaneous(harness, requests)
    assert sorted(r.status_code for r in answers) == [200, 409]
    assert [r.json()['error'] for r in answers if r.status_code == 409] == ['conflict']
    assert harness.rows('SELECT count(*) FROM key_registry') == [(1,)]


def test_KA9_exact_ten_minutes_supersede_and_all_old_writes_refuse(harness, client):
    a = harness.account()
    next_id = new_key()
    harness.clock.advance(KEY_SUPERSEDE_MS - 1)
    assert register(client, a, next_id, supersedes=a.key_id).json() == {'error': 'conflict'}
    harness.clock.advance(1)
    assert register(client, a, next_id, supersedes=a.key_id).json() == {
        'result': 'adopted', 'keyId': next_id, 'ordinal': 2}
    # First setup needs the writer but no proof; these sessions share one writer token (KA9).
    for response in (register(client, a, a.key_id), put(client, a, db_key(), b'x'),
                     recovery(client, a, wrap_body())):
        assert response.status_code == 409 and response.json() == {'error': 'key-superseded'}
    assert harness.temp_files() == [] and harness.object_files() == []
    assert put(client, a, db_key(), b'new', key_id=next_id).status_code == 201
    assert keys(client, a)['keys'][0]['superseded'] is True
    assert keys(client, a)['keys'][1]['ordinal'] == 2


def test_KA9_two_sessions_not_writer_precedes_superseded(harness, client):
    a = harness.account()
    harness.clock.advance(KEY_SUPERSEDE_MS)
    b = harness.session(a)
    assert client.post('/v1/me/writer', headers=b.headers).status_code == 204
    assert register(client, b, supersedes=a.key_id).status_code == 200
    assert put(client, a, db_key(), b'x').json() == {'error': 'not-writer'}
    with db.transaction(harness.config.database_path) as conn:
        from recap_server import sessions
        sessions.prove(conn, a.session_id, now_ms=harness.clock.now_ms())
    assert client.post('/v1/me/writer', headers=a.headers).status_code == 204
    assert put(client, a, db_key(), b'x').json() == {'error': 'key-superseded'}


def test_KA9_object_anchors_at_stored_time_and_never_supersedes(harness, client):
    a = harness.account()
    assert put(client, a, db_key(), b'x').status_code == 201
    assert harness.rows('SELECT anchored_at FROM key_registry') == harness.rows('SELECT stored_at FROM object')
    harness.clock.advance(DAY_MS)
    before = state(harness)
    assert register(client, a, supersedes=a.key_id).json() == {'error': 'conflict'}
    assert state(harness) == before


def test_KA9_supersedes_must_name_the_live_key(harness, client):
    a = harness.account()
    harness.clock.advance(KEY_SUPERSEDE_MS)
    assert register(client, a, supersedes=new_key()).json() == {'error': 'conflict'}
    assert keys(client, a)['current'] == a.key_id


def test_ordinal_255_refusal_does_not_commit_supersede(harness, client):
    a = harness.account()
    with db.transaction(harness.config.database_path) as conn:
        conn.execute('INSERT INTO key_registry(account_id, key_id, ordinal, registered_at, superseded_at, superseded_by) '
                     'VALUES (?, ?, 255, 1, 2, ?)', (a.account_id, bytes.fromhex(new_key()), bytes.fromhex(a.key_id)))
    harness.clock.advance(KEY_SUPERSEDE_MS)
    before = state(harness)
    assert register(client, a, supersedes=a.key_id).json() == {'error': 'conflict'}
    assert state(harness) == before


def test_supersede_during_put_refuses_at_commit_without_row_or_file(harness, client):
    a = harness.account()
    next_id = bytes.fromhex(new_key())

    def supersede():
        harness.clock.advance(KEY_SUPERSEDE_MS)
        with db.transaction(harness.config.database_path) as conn:
            registry.register(conn, a.account_id, next_id, supersedes=bytes.fromhex(a.key_id),
                              now_ms=harness.clock.now_ms(), config=harness.config)
    harness.storage.hooks['digest-checked'] = supersede
    response = put(client, a, db_key(), b'body finished')
    assert response.status_code == 409 and response.json() == {'error': 'key-superseded'}
    assert harness.rows('SELECT * FROM object') == [] and harness.object_files() == []
    assert harness.rows('SELECT anchored_at, superseded_at FROM key_registry WHERE key_id = ?',
                        (bytes.fromhex(a.key_id),)) == [(None, harness.clock.now_ms())]


def test_KA13_restore_backup_before_start_fresh_reseeds_missing_newest_key(harness, client, tmp_path):
    a = harness.account()
    assert put(client, a, db_key(3), b'anchored older key').status_code == 201
    backup_path = tmp_path / 'before-start-fresh.sqlite'
    with closing(harness.connect()) as source, closing(db.connect(backup_path, create=True)) as backup:
        source.backup(backup)
    newer = new_key()
    assert client.post('/v1/me/keys/fresh', headers=a.headers,
                       json=fresh_body(a.key_id, keyId=newer)).json()['ordinal'] == 2
    with closing(db.connect(backup_path)) as backup, closing(harness.connect()) as target:
        backup.backup(target)
    assert [k['keyId'] for k in keys(client, a)['keys']] == [a.key_id]
    assert put(client, a, db_key(2), b'missing key', key_id=newer).json() == {'error': 'unknown-key'}
    harness.clock.advance(1000)
    assert register(client, a, newer, held=True, ordinal=2).json() == {
        'result': 'adopted', 'keyId': newer, 'ordinal': 2}
    assert keys(client, a)['current'] == newer
    assert put(client, a, db_key(1), b'older').status_code == 201
    assert put(client, a, db_key(2), b'newer', key_id=newer).status_code == 201
    before = state(harness)
    assert register(client, a, held=True, ordinal=2).json() == {'error': 'conflict'}
    assert state(harness) == before


def test_KA14_lost_registry_objects_remain_listed_served_and_counted(harness, client):
    a = harness.account()
    assert put(client, a, db_key(), b'kept bytes').status_code == 201
    with db.transaction(harness.config.database_path) as conn:
        conn.execute('DELETE FROM key_registry WHERE account_id = ?', (a.account_id,))
    assert client.get('/v1/objects/' + db_key(), headers=a.headers).content == b'kept bytes'
    assert client.get('/v1/objects', headers=a.headers).json()['items'][0]['key'] == db_key()
    assert keys(client, a) == {'keys': [], 'current': None, 'links': [], 'objects': [{'keyId': a.key_id, 'count': 1}]}
    assert put(client, a, db_key(2), b'unknown').json() == {'error': 'unknown-key'}


def test_KA15_unknown_refuses_before_body_and_leaves_no_files(harness, client):
    a = harness.account()
    unknown = new_key()
    response = put(client, a, db_key(), b'not received', key_id=unknown)
    assert response.status_code == 409 and response.json() == {'error': 'unknown-key'}
    assert recovery(client, a, wrap_body(), key_id=unknown).json() == {'error': 'unknown-key'}
    assert harness.rows('SELECT * FROM object') == [] and harness.object_files() == []
    assert 'open_temp' not in harness.storage.names()


def test_R147_ids_are_scoped_to_account_and_move_can_reseed_immediately(harness, client):
    a, b = harness.account(), harness.account(key=False)
    assert keys(client, b) == {'keys': [], 'current': None, 'links': [], 'objects': []}
    assert put(client, b, db_key(), b'x', key_id=a.key_id).json() == {'error': 'unknown-key'}
    assert register(client, b, a.key_id, held=True, ordinal=1).status_code == 200
    assert put(client, b, db_key(), b'new account', key_id=a.key_id).status_code == 201
    assert keys(client, a)['objects'] == []
    assert keys(client, b)['objects'] == [{'keyId': a.key_id, 'count': 1}]


@pytest.mark.parametrize('changes,field', [({'keyId': 'ab'}, 'keyId'), ({'keyId': 'AB' * 16}, 'keyId'),
    ({'extra': 1}, 'extra'), ({'held': 'true'}, 'held'), ({'ordinal': 2}, 'ordinal'),
    ({'held': True}, 'ordinal'), ({'held': True, 'ordinal': 0}, 'ordinal'),
    ({'held': True, 'ordinal': 256}, 'ordinal'), ({'held': True, 'ordinal': True}, 'ordinal'),
    ({'supersedes': None}, 'supersedes')])
def test_bad_registration_fields(harness, client, changes, field):
    a = harness.account(key=False)
    response = register(client, a, **changes)
    assert response.status_code == 422 and response.json() == {'error': 'invalid', 'fields': [field]}
    assert keys(client, a)['keys'] == []


def test_missing_fields_precede_sorted_unknown_fields(harness, client):
    a = harness.account()
    for payload, fields in (({'z': 1, 'a': 2}, ['keyId']), ({'keyId': new_key(), 'z': 1, 'a': 2}, ['a', 'z'])):
        response = client.post('/v1/me/keys', headers=a.headers, json=payload)
        assert response.status_code == 422 and response.json()['fields'] == fields


@pytest.mark.parametrize('method,path', [('POST', '/v1/me/keys'), ('PUT', '/v1/me/keys/links')])
def test_non_writer_refused_before_body(harness, client, method, path):
    a = harness.account()
    b = harness.session(a)
    before = state(harness)
    response = client.request(method, path, headers=b.headers, content=b'not-json')
    assert response.status_code == 409 and response.json() == {'error': 'not-writer'}
    assert state(harness) == before


def test_fresh_after_supersede_uses_third_ordinal(harness, client):
    from registry_helpers import fresh_body
    a = harness.account()
    harness.clock.advance(KEY_SUPERSEDE_MS)
    b = harness.session(a)
    assert client.post('/v1/me/writer', headers=b.headers).status_code == 204
    second = new_key()
    assert register(client, b, second, supersedes=a.key_id).json()['ordinal'] == 2
    response = client.post('/v1/me/keys/fresh', headers=b.headers, json=fresh_body(second))
    assert response.status_code == 200 and response.json()['ordinal'] == 3
    assert [k['ordinal'] for k in keys(client, b)['keys']] == [1, 2, 3]


def test_held_255_expired_proof_refuses_then_start_fresh_allocates(harness, client):
    a = harness.account()
    assert recovery(client, a, wrap_body()).json() == {'revision': 1}
    harness.clock.advance(sessions.PROOF_MS)
    before = state(harness)
    response = register(client, a, held=True, ordinal=255)
    assert response.status_code == 403 and response.json() == {'error': 'proof-needed'}
    assert state(harness) == before
    assert keys(client, a)['current'] == a.key_id
    b = harness.session(a)
    body = fresh_body(a.key_id, 1)
    response = client.post('/v1/me/keys/fresh', headers=b.headers, json=body)
    assert response.status_code == 200 and response.json()['ordinal'] == 2


def test_held_255_fresh_proof_accepts_then_start_fresh_refuses_without_mutation(harness, client):
    a = harness.account()
    assert recovery(client, a, wrap_body()).json() == {'revision': 1}
    held = new_key()
    assert register(client, a, held, held=True, ordinal=255).json() == {
        'result': 'adopted', 'keyId': held, 'ordinal': 255}
    assert keys(client, a)['current'] == held
    before = state(harness)
    response = client.post('/v1/me/keys/fresh', headers=a.headers, json=fresh_body(held, 1))
    assert response.status_code == 409 and response.json() == {'error': 'conflict'}
    assert state(harness) == before  # In particular, the unanchored held key is not superseded.
    assert put(client, a, db_key(), b'still usable', key_id=held).status_code == 201


def test_move_reseeds_key2_then_key1_into_empty_account(harness, client):
    a, b = harness.account(), harness.account(key=False)
    assert put(client, a, db_key(), b'older').status_code == 201
    newer = new_key()
    assert client.post('/v1/me/keys/fresh', headers=a.headers,
                       json=fresh_body(a.key_id, keyId=newer)).json()['ordinal'] == 2
    assert register(client, b, newer, held=True, ordinal=2).json() == {
        'result': 'adopted', 'keyId': newer, 'ordinal': 2}
    assert register(client, b, a.key_id, held=True, ordinal=1).json() == {
        'result': 'adopted', 'keyId': a.key_id, 'ordinal': 1}
    assert keys(client, b)['current'] == newer
    assert [k['ordinal'] for k in keys(client, b)['keys']] == [1, 2]
    assert put(client, b, db_key(1), b'older', key_id=a.key_id).status_code == 201
    assert put(client, b, db_key(2), b'newer', key_id=newer).status_code == 201
    body = fresh_body(newer)
    response = client.post('/v1/me/keys/fresh', headers=b.headers, json=body)
    assert response.status_code == 200 and response.json()['ordinal'] == 3


@pytest.mark.parametrize('has_candidate', [False, True])
def test_live_held_row_does_not_block_ordinary_registration(harness, client, has_candidate):
    a = harness.account(key=False)
    held = new_key()
    assert register(client, a, held, held=True, ordinal=1).status_code == 200
    candidate = new_key()
    if has_candidate:
        assert register(client, a, candidate).json()['ordinal'] == 2
    # Excluding held must keep working after it anchors, and after reopening connections.
    assert put(client, a, db_key(), b'held data', key_id=held).status_code == 201
    harness.clock.advance(KEY_SUPERSEDE_MS)
    new = new_key()
    response = register(client, a, new, **({'supersedes': candidate} if has_candidate else {}))
    assert response.status_code == 200
    assert response.json()['ordinal'] == (3 if has_candidate else 2)
    assert put(client, a, db_key(2), b'new key', key_id=new).status_code == 201
    assert put(client, a, db_key(3), b'held still usable', key_id=held).status_code == 201
    assert harness.rows('SELECT held, superseded_at FROM key_registry WHERE account_id = ? AND key_id = ?',
                        (a.account_id, bytes.fromhex(held))) == [(1, None)]


@pytest.mark.parametrize('retry', [False, True])
def test_held_registration_always_needs_fresh_proof(harness, client, retry):
    a = harness.account(key=False)
    held = new_key()
    if retry:
        assert register(client, a, held, held=True, ordinal=1).status_code == 200
    harness.clock.advance(sessions.PROOF_MS)
    before = state(harness)
    response = register(client, a, held, held=True, ordinal=1)
    assert response.status_code == 403 and response.json() == {'error': 'proof-needed'}
    assert state(harness) == before
    # A genuinely fresh session can register/retry without changing the stamped ordinal.
    b = harness.session(a)
    assert client.post('/v1/me/writer', headers=b.headers).status_code == 204
    assert register(client, b, held, held=True, ordinal=1).json() == {
        'result': 'adopted', 'keyId': held, 'ordinal': 1}


def test_held_backfill_does_not_advance_next_ordinal(harness, client):
    a = harness.account()
    # Restored snapshot retains the real current at ordinal 3, with older rows missing.
    with db.transaction(harness.config.database_path) as conn:
        conn.execute('UPDATE key_registry SET ordinal = 3 WHERE account_id = ?', (a.account_id,))
    for ordinal in (1, 2):
        old = new_key()
        assert register(client, a, old, held=True, ordinal=ordinal).json() == {
            'result': 'adopted', 'keyId': old, 'ordinal': ordinal}
        assert keys(client, a)['current'] == a.key_id
    body = fresh_body(a.key_id)
    response = client.post('/v1/me/keys/fresh', headers=a.headers, json=body)
    assert response.status_code == 200 and response.json()['ordinal'] == 4
