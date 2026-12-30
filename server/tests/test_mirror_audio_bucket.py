"""Mirror audio in the bucket: copy, read back, free; deletions purge; reads come back from the bucket; restore check."""
import pytest

from apple_fakes import bearer
from conftest import Harness
from recap_server import db, mirror_audio_bucket as bucket
from test_mcp_mirror import connected  # noqa: F401
from test_mirror import upload
from test_mirror_audio import audio_call, begin, chunk, complete, wav
from test_oauth import oauth_client, oauth_harness, rpc, authorized, exchange  # noqa: F401
from test_processing_tiering import FakeObjects
from test_sharing import family, share, woken  # noqa: F401


class Bucket(FakeObjects):
    def __init__(self):
        super().__init__()
        self.deleted = []
        self.closed = 0

    def delete(self, key):
        self.deleted.append(key)
        self.objects.pop(key, None)

    def close(self):
        self.closed += 1


@pytest.fixture
def objects(monkeypatch):
    store = Bucket()
    monkeypatch.setattr(bucket, 'client', lambda: store)
    return store


def rows(config):
    conn = db.connect(config.database_path)
    try:
        return conn.execute('SELECT idx, length(data), object, object_sha256 FROM mirror_audio_chunks '
                            'ORDER BY account_id, conversation_id, idx').fetchall()
    finally:
        conn.close()


def purges(config):
    conn = db.connect(config.database_path)
    try:
        return conn.execute('SELECT object, not_before, claimed FROM mirror_audio_purge ORDER BY object').fetchall()
    finally:
        conn.close()


def move_all(config, objects, now=1_000):
    return bucket.move(config, objects, now_ms=now)


def test_complete_upload_moves_and_plays_back_from_the_bucket(connected, oauth_client, oauth_harness, objects):
    token, account = connected
    config = oauth_harness.config
    complete(oauth_client, bearer(account['token']))
    result = move_all(config, objects)
    assert result['moved'] == 3 and result['failed'] == 0
    moved = rows(config)
    assert [(i, size) for i, size, _, _ in moved] == [(0, 0), (1, 0), (2, 0)]
    assert {key for _, _, key, _ in moved} == set(objects.objects)
    assert all(key.startswith('mirror-audio/') for key in objects.objects)
    assert all(data.startswith(b'gAAAAA') for data in objects.objects.values())  # ciphertext only
    assert purges(config) == []  # each move took its own entry back
    # Claude's download reads the moved chunk back from the bucket.
    segments = audio_call(oauth_client, token)['segments']
    for segment in segments:
        response = oauth_client.get(segment['url'])
        assert response.status_code == 200 and response.content == wav(segment['index'])
    # Nothing left to move; a second pass changes nothing.
    assert move_all(config, objects)['moved'] == 0
    assert bucket.check(config, objects, config.database_path) == {
        'local': 0, 'moved': 3, 'ok': 3, 'missing': 0, 'unopened': 0, 'queued_purges': 0}


def test_an_incomplete_upload_stays_local(harness, client, objects):
    owner = harness.account()
    upload(client, owner)
    meta, _ = begin(client, owner.headers)
    assert chunk(client, owner.headers, meta, 0).status_code == 200
    assert move_all(harness.config, objects)['moved'] == 0
    assert objects.objects == {} and rows(harness.config)[0][2] is None


def test_a_missing_or_wrong_object_is_not_served(connected, oauth_client, oauth_harness, objects):
    token, account = connected
    complete(oauth_client, bearer(account['token']))
    move_all(oauth_harness.config, objects)
    url = audio_call(oauth_client, token)['segments'][0]['url']
    objects.corrupt = True
    assert oauth_client.get(url).status_code == 404
    assert bucket.check(oauth_harness.config, objects, oauth_harness.config.database_path)['missing'] == 3
    objects.corrupt = False
    objects.objects.clear()
    assert oauth_client.get(url).status_code == 404


@pytest.mark.parametrize('cause', ['conversation', 'mirror', 'account', 'replacement'])
def test_every_deletion_purges_the_objects(connected, oauth_client, oauth_harness, objects, cause):
    _token, account = connected
    config, headers = oauth_harness.config, bearer(account['token'])
    complete(oauth_client, headers)
    move_all(config, objects)
    keys = set(objects.objects)
    if cause in ('conversation', 'mirror'):
        path = '/v1/mirror/conversations/c1' if cause == 'conversation' else '/v1/mirror'
        assert oauth_client.delete(path, headers=headers).status_code == 204
    elif cause == 'account':
        account_id = oauth_client.get('/v1/me', headers=headers).json()['accountId']
        with db.transaction(config.database_path) as conn:
            conn.execute('DELETE FROM account WHERE id = ?', (account_id,))
    else:
        begin(oauth_client, headers)  # a new upload replaces the copy
    assert {key for key, _, _ in purges(config)} == keys
    done = bucket.purge(config, objects, now_ms=1_000)
    assert done == {'purged': 3, 'failed': 0}
    assert set(objects.deleted) == keys and objects.objects == {} and purges(config) == []


def test_a_failed_read_back_leaves_the_row_local_and_the_object_is_purged_later(harness, client, objects):
    owner = harness.account()
    upload(client, owner)
    complete(client, owner.headers)
    objects.corrupt = True
    result = move_all(harness.config, objects, now=1_000)
    assert result == {'moved': 0, 'failed': 3, 'more': False}
    assert all(key is None and size > 0 for _, size, key, _ in rows(harness.config))
    held = purges(harness.config)
    assert len(held) == 3 and all(not_before > 1_000 and not claimed for _, not_before, claimed in held)
    objects.corrupt = False
    assert bucket.purge(harness.config, objects, now_ms=1_000)['purged'] == 0  # held: a put may still be landing
    assert bucket.purge(harness.config, objects, now_ms=max(n for _, n, _ in held))['purged'] == 3
    assert objects.objects == {} and purges(harness.config) == []


def test_a_row_replaced_mid_upload_is_left_alone_and_its_object_purged(harness, client, objects):
    owner = harness.account()
    upload(client, owner)
    complete(client, owner.headers)
    objects.on_put = lambda key: (objects.__setattr__('on_put', None), begin(client, owner.headers))
    result = move_all(harness.config, objects)
    assert result['moved'] == 0
    assert rows(harness.config) == []  # the new upload has no chunks yet
    [(key, not_before, _)] = purges(harness.config)
    assert not_before == 0 and key in objects.objects
    bucket.purge(harness.config, objects, now_ms=1_000)
    assert objects.objects == {}


def test_a_purge_that_claims_first_wins_over_the_move(harness, client, objects):
    owner = harness.account()
    upload(client, owner)
    complete(client, owner.headers)

    def claim(key):
        objects.on_put = None
        with db.transaction(harness.config.database_path) as conn:
            conn.execute('UPDATE mirror_audio_purge SET claimed = 1 WHERE object = ?', (key,))
    objects.on_put = claim
    result = move_all(harness.config, objects)
    assert result['moved'] == 2  # the first chunk lost the race; the other two moved
    first = rows(harness.config)[0]
    assert first[2] is None and first[1] > 0  # still on this host
    # Queued again, unclaimed: the claimed pass may have deleted before the put landed.
    [(key, not_before, claimed)] = purges(harness.config)
    assert not_before == 0 and claimed == 0 and key in objects.objects
    assert bucket.purge(harness.config, objects, now_ms=1_000)['purged'] == 1 and key not in objects.objects


def test_a_purge_that_deleted_before_the_put_landed_leaves_nothing_behind(harness, client, objects):
    owner = harness.account()
    upload(client, owner)
    complete(client, owner.headers)

    def early_purge(key):  # the claimed pass's delete ran (404) and its row was removed before the put landed
        objects.on_put = None
        with db.transaction(harness.config.database_path) as conn:
            conn.execute('DELETE FROM mirror_audio_purge WHERE object = ?', (key,))
    objects.on_put = early_purge
    assert move_all(harness.config, objects)['moved'] == 2
    [(key, _, _)] = purges(harness.config)
    assert key in objects.objects
    bucket.purge(harness.config, objects, now_ms=1_000)
    assert len(objects.objects) == 2 and key not in objects.objects


def test_family_share_and_replayed_chunk_read_from_the_bucket(harness, client, woken, objects):  # noqa: F811
    owner, partner = harness.account(), harness.account()
    member = family(client, owner, partner)
    upload(client, owner, id='42')
    path = '/v1/mirror/conversations/42/audio'
    meta = complete(client, owner.headers, path=path)
    move_all(harness.config, objects)
    share(client, owner, [member], audio=True)
    sid = client.get('/v1/shared', headers=partner.headers).json()['shared'][0]['id']
    response = client.get(f'/v1/shared/{sid}/audio/1', headers=partner.headers)
    assert response.status_code == 200 and response.content == wav(1)
    # A lost response's retry of a moved chunk compares with the bucket's copy.
    assert chunk(client, owner.headers, meta, 2, path=path).status_code == 200
    assert chunk(client, owner.headers, meta, 2, data=wav(9), path=path).status_code == 409
    objects.objects.clear()
    assert client.get(f'/v1/shared/{sid}/audio/1', headers=partner.headers).status_code == 404


def test_a_restored_copy_checks_against_the_bucket(tmp_path, objects):
    harness = Harness(tmp_path)
    client = harness.client()
    owner = harness.account()
    upload(client, owner)
    complete(client, owner.headers)
    move_all(harness.config, objects)
    copy = tmp_path / 'restored.sqlite'
    source = db.connect(harness.config.database_path)
    target = db.connect(copy, create=True)
    try:
        source.backup(target)
    finally:
        source.close()
        target.close()
    assert bucket.check(harness.config, objects, copy)['ok'] == 3
    objects.objects.pop(next(iter(objects.objects)))
    assert bucket.check(harness.config, objects, copy)['missing'] == 1


def test_only_mirror_audio_and_processing_keys_are_allowed():
    from recap_server.processing import tiering
    tiering._check_key('mirror-audio/a/b')
    for bad in ('other/x', 'mirror-audio/../x', 'mirror-audio//x'):
        with pytest.raises(ValueError):
            tiering._check_key(bad)


def test_one_purge_pass_never_clears_another_passes_claim(harness, objects):
    with db.transaction(harness.config.database_path) as conn:
        conn.execute("INSERT INTO mirror_audio_purge(object, not_before, claimed) VALUES ('mirror-audio/a/k', 0, 7)")
    objects.objects['mirror-audio/a/k'] = b'x'
    original = objects.delete

    def failing(key):  # this pass's delete fails: the entry must stay queued for the next pass
        raise RuntimeError('delete 500')
    objects.delete = failing
    assert bucket.purge(harness.config, objects, now_ms=1_000) == {'purged': 0, 'failed': 1}
    with db.transaction(harness.config.database_path) as conn:  # the older pass (token 7) finishing its own cleanup
        conn.execute("DELETE FROM mirror_audio_purge WHERE object = 'mirror-audio/a/k' AND claimed = 7")
    assert [k for k, _, _ in purges(harness.config)] == ['mirror-audio/a/k']
    objects.delete = original
    assert bucket.purge(harness.config, objects, now_ms=1_000)['purged'] == 1 and purges(harness.config) == []


def test_purging_one_account_keeps_the_other_accounts_live_objects(harness, client, objects):
    a, b = harness.account(), harness.account()
    for account in (a, b):
        upload(client, account)
        complete(client, account.headers)
    assert move_all(harness.config, objects)['moved'] == 6
    a_keys = {key for key in objects.objects if f'/{a.account_id}/' in key}
    b_keys = {key for key in objects.objects if f'/{b.account_id}/' in key}
    assert len(a_keys) == len(b_keys) == 3
    assert client.delete('/v1/mirror/conversations/c1', headers=a.headers).status_code == 204
    assert {key for key, _, _ in purges(harness.config)} == a_keys
    assert bucket.purge(harness.config, objects, now_ms=1_000) == {'purged': 3, 'failed': 0}
    assert set(objects.objects) == b_keys
    assert bucket.check(harness.config, objects, harness.config.database_path)['ok'] == 3
