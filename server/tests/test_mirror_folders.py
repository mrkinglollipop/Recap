"""Connector additions: encrypted companion rows, privacy-shaped reads, and cascades."""
from conftest import Harness
from recap_server import mirror
from test_mirror import conversation, store, upload


def additions(**changes):
    body = conversation(
        folders=[{'id': 'f1', 'uid': 'folder-1', 'name': 'Family', 'created_at': 0, 'added_at': 2}],
        place={'id': 'p1', 'name': 'Library', 'lat': None, 'lon': None},
        ask_files=[{'uid': 'a1', 'name': 'notes.txt', 'mime_type': 'text/plain', 'created_at': 3,
                    'size': 5, 'exchange_title': 'Notes', 'content': 'hello'}],
        rules=[{'id': 'r1', 'name': 'Work', 'summary': 'Weekdays', 'active': True,
                'private_level': None, 'transcriber': None}],
        rule_intervals=[{'rule_id': 'r1', 'start_time': 1, 'end_time': None,
                         'private_level': None, 'transcriber': None}],
        health={'open_conversations': [], 'jobs': {'queued': 0, 'running': 0, 'failed': 0},
                'close_holds': [], 'last_close': None, 'generated_at': 4})
    # As on the phone, a catalog is never older than its folders (created_at <= projection_updated_at, default 0).
    body.update(account_projection=True, folder_catalog=[{'id': 'f1', 'uid': 'folder-1', 'name': 'Family', 'created_at': 0}])
    body.update(changes)
    return body


def test_round_trip_and_delete_cascade(harness, client):
    account = harness.account(); upload(client, account, body=additions())
    reader = store(harness, account)
    assert reader.list_folders()[0]['count'] == 1
    assert set(reader.get_folder('f1')) == {'id', 'name', 'conversations'}
    assert reader.get_folder('f1')['conversations'][0]['via'] == 'filed'
    assert reader.get_place('p1')['name'] == 'Library'
    assert reader.read_ask_file('a1')['content'] == 'hello'
    assert reader.list_rules()[0]['name'] == 'Work'
    assert reader.get_recap_health()['jobs']['queued'] == 0
    assert client.delete('/v1/mirror/conversations/c1', headers=account.headers).status_code == 204
    assert reader.get_folder('f1')['conversations'] == []


def test_health_staleness_uses_server_receipt_time(harness, client, monkeypatch):
    account = harness.account()
    monkeypatch.setattr(mirror.time, 'time', lambda: harness.clock.now_ms() / 1000)
    upload(client, account, body=additions())
    reader = store(harness, account)
    assert reader.get_recap_health()['status'] == 'ok'
    harness.clock.advance(16 * 60 * 1000)
    assert reader.get_recap_health()['status'] == 'phone has not synced since'
    upload(client, account, body=additions(updated_at='2026-01-10T13:00:00Z'))
    assert reader.get_recap_health()['status'] == 'ok'


def test_old_document_defaults_and_cross_account_isolation(harness, client):
    first = harness.account(); second = harness.account()
    upload(client, first, body=additions()); upload(client, second, id='c2')
    assert store(harness, second).list_folders() == []
    assert store(harness, second).list_places() == []


def test_new_rows_count_toward_quota(harness, client):
    account = harness.account(); upload(client, account, body=additions())
    with mirror.Mirror(harness.config, account.account_id)._source() as conn:
        rows, size = mirror._usage(conn, account.account_id)
    assert rows >= 15 and size > 0


def test_intervals_do_not_require_shared_rule_definitions(harness, client):
    account = harness.account()
    upload(client, account, body=additions(rules=[]))
    assert store(harness, account).list_rules() == [{
        'id': 'r1', 'name': 'r1', 'summary': None, 'active': 1,
        'private_level': None, 'transcriber': None,
    }]
    assert store(harness, account).explain_time(1)[0]['name'] == 'r1'


def test_places_never_accept_or_return_coordinates_and_no_cloud_interval_is_withdrawn(harness, client):
    account = harness.account()
    exposed = additions(place={'id': 'p1', 'name': 'Home', 'lat': 51.5, 'lon': -0.1})
    response = client.put('/v1/mirror/conversations/c1', headers=account.headers, json=exposed)
    assert response.status_code == 422
    upload(client, account, body=additions())
    assert store(harness, account).list_places() == [{'id': 'p1', 'name': 'Library'}]
    upload(client, account, body=additions(rule_intervals=[]))
    assert store(harness, account).explain_time(1) == []


def test_complete_document_replaces_links_and_prunes_names(harness, client):
    account = harness.account()
    upload(client, account, body=additions())
    upload(client, account, body=additions(folders=[], folder_catalog=[], place=None, updated_at='2026-01-11T12:00:00Z'))
    reader = store(harness, account)
    assert reader.list_folders() == []
    assert reader.list_places() == []


def test_only_complete_account_projection_replaces_files_and_intervals(harness, client):
    account = harness.account()
    upload(client, account, body=additions())
    upload(client, account, id='c2', body=additions(account_projection=False, ask_files=[],
           follow_ups=[{'id': 'f2', 'text': 'Order seeds', 'owner': 'Mark', 'person': 'p1',
                        'due': '2026-01-11', 'status': 'open'}],
           rule_intervals=[], folders=[], place=None, updated_at='2026-01-11T12:00:00Z'))
    reader = store(harness, account)
    assert reader.read_ask_file('a1')['content'] == 'hello'
    assert reader.explain_time(1)[0]['name'] == 'Work'

    upload(client, account, body=additions(ask_files=[], rule_intervals=[],
           updated_at='2026-01-12T12:00:00Z'))
    assert reader.read_ask_file('a1') is None
    assert reader.explain_time(1) == []


def test_complete_folder_catalog_keeps_empty_folders_and_withdraws_deleted_ones(harness, client):
    account = harness.account()
    empty = {'id': 'empty', 'uid': 'empty-uid', 'name': 'Empty', 'created_at': 7}
    upload(client, account, body=additions(folder_catalog=[empty]))
    assert store(harness, account).list_folders() == [{'id': 'empty', 'name': 'Empty', 'count': 0}]
    upload(client, account, body=additions(folder_catalog=[], folders=[], place=None,
           updated_at='2026-01-12T12:00:00Z'))
    assert store(harness, account).list_folders() == []


def test_deleting_entire_mirror_removes_rule_intervals(harness, client):
    account = harness.account()
    upload(client, account, body=additions(rules=[]))
    assert store(harness, account).explain_time(1)
    assert client.delete('/v1/mirror', headers=account.headers).status_code == 204
    assert store(harness, account).explain_time(1) == []


def test_account_projection_withdraws_files_without_a_conversation(harness, client):
    account = harness.account()
    upload(client, account, body=additions())
    projection = {key: additions()[key] for key in ('folder_catalog', 'ask_files', 'rules', 'rule_intervals', 'health')}
    projection['ask_files'] = []
    assert client.put('/v1/mirror/account', headers=account.headers, json=projection).status_code == 204
    assert store(harness, account).read_ask_file('a1') is None


def test_account_projection_obeys_disk_capacity_and_releases_its_reservation(harness, client):
    account = harness.account()
    projection = {key: additions()[key] for key in ('folder_catalog', 'ask_files', 'rules', 'rule_intervals', 'health')}
    harness.disk.free = harness.config.disk_floor
    response = client.put('/v1/mirror/account', headers=account.headers, json=projection)
    assert response.status_code == 507 and response.json() == {'error': 'disk-low'}
    assert harness.app.state.context.capacity.held() == 0

    capacity = harness.app.state.context.capacity
    reserve = capacity.reserve
    harness.disk.free = 1 << 50

    def fill_disk_after_reserving(*args):
        reservation = reserve(*args)
        harness.disk.free = harness.config.disk_floor
        return reservation

    capacity.reserve = fill_disk_after_reserving
    response = client.put('/v1/mirror/account', headers=account.headers, json=projection)
    assert response.status_code == 507 and response.json() == {'error': 'disk-low'}
    assert capacity.held() == 0

    capacity.reserve = reserve
    harness.disk.free = 1 << 50
    assert client.put('/v1/mirror/account', headers=account.headers, json=projection).status_code == 204
    assert capacity.held() == 0


def test_stale_account_projections_cannot_restore_withdrawn_files(harness, client):
    account = harness.account()
    old = {key: additions()[key] for key in ('folder_catalog', 'ask_files', 'rules', 'rule_intervals', 'health')}
    old['projection_updated_at'] = 100
    new = {**old, 'projection_updated_at': 200, 'ask_files': []}
    assert client.put('/v1/mirror/account', headers=account.headers, json=new).status_code == 204
    assert client.put('/v1/mirror/account', headers=account.headers, json=old).status_code == 204
    assert store(harness, account).read_ask_file('a1') is None

    # The same ordering guard applies when a conversation carries the complete projection.
    upload(client, account, body=additions(projection_updated_at=150))
    assert store(harness, account).read_ask_file('a1') is None


def test_stale_conversation_projection_cannot_restore_deleted_folder_catalog(harness, client):
    account = harness.account()
    new = additions(projection_updated_at=200, folder_catalog=[], folders=[])
    upload(client, account, body=new)
    upload(client, account, id='c2', body=additions(
        projection_updated_at=100,
        follow_ups=[{'id': 'f2', 'text': 'Order seeds', 'owner': 'Mark', 'person': 'p1',
                     'due': '2026-01-11', 'status': 'open'}]))
    assert store(harness, account).list_folders() == []


def test_stale_projection_preserves_membership_in_current_folder_catalog(harness, client):
    account = harness.account()
    upload(client, account, body=additions(projection_updated_at=100))
    projection = {key: additions()[key]
                  for key in ('folder_catalog', 'ask_files', 'rules', 'rule_intervals', 'health')}
    projection['projection_updated_at'] = 200
    assert client.put('/v1/mirror/account', headers=account.headers, json=projection).status_code == 204
    upload(client, account, body=additions(projection_updated_at=100,
                                           updated_at='2026-01-12T12:00:00Z'))
    assert store(harness, account).get_folder('f1')['conversations'][0]['id'] == 'c1'


def test_explain_recording_uses_the_whole_conversation_span(harness, client):
    account = harness.account()
    body = additions(started_at=1000, ended_at=3000,
                     rule_intervals=[{'rule_id': 'r1', 'start_time': 1500, 'end_time': 2500,
                                      'private_level': None, 'transcriber': None}])
    upload(client, account, body=body)
    assert store(harness, account).explain_recording('c1')[0]['name'] == 'Work'


def _account(**changes):
    projection = {key: additions()[key] for key in ('folder_catalog', 'ask_files', 'rules', 'rule_intervals', 'health')}
    projection.update(changes)
    return projection


NEW_FOLDER = {'id': 'f2', 'uid': 'folder-2', 'name': 'Garden', 'created_at': 150, 'added_at': 160}


def test_a_link_to_a_folder_newer_than_the_catalog_survives_until_the_catalog_arrives(harness, client):
    # The account upload adding f2 is in backoff, so the conversation filed in f2 lands first.
    # The phone keeps that conversation's receipt and never resends it, so the link must be kept now.
    account = harness.account()
    assert client.put('/v1/mirror/account', headers=account.headers,
                      json=_account(projection_updated_at=100)).status_code == 204
    upload(client, account, body=additions(account_projection=False, folder_catalog=[],
                                           folders=[NEW_FOLDER]))
    reader = store(harness, account)
    assert [c['id'] for c in reader.get_folder('f2')['conversations']] == ['c1']
    # A catalog read before f2 existed does not withdraw it either.
    assert client.put('/v1/mirror/account', headers=account.headers,
                      json=_account(projection_updated_at=120)).status_code == 204
    assert [c['id'] for c in reader.get_folder('f2')['conversations']] == ['c1']
    catalog = additions()['folder_catalog'] + [{k: NEW_FOLDER[k] for k in ('id', 'uid', 'name', 'created_at')}]
    assert client.put('/v1/mirror/account', headers=account.headers,
                      json=_account(projection_updated_at=200, folder_catalog=catalog)).status_code == 204
    assert {f['id']: f['count'] for f in reader.list_folders()} == {'f1': 0, 'f2': 1}
    # Deleted on the phone later: a newer catalog without it withdraws it and its link.
    assert client.put('/v1/mirror/account', headers=account.headers,
                      json=_account(projection_updated_at=300)).status_code == 204
    assert reader.get_folder('f2') is None


def test_a_folder_older_than_the_catalog_and_missing_from_it_stays_withdrawn(harness, client):
    account = harness.account()
    assert client.put('/v1/mirror/account', headers=account.headers,
                      json=_account(projection_updated_at=200)).status_code == 204
    upload(client, account, body=additions(account_projection=False, folder_catalog=[],
                                           folders=[NEW_FOLDER]))
    assert store(harness, account).get_folder('f2') is None


def test_a_new_folder_deleted_before_its_catalog_arrived_does_not_linger(harness, client):
    account = harness.account()
    assert client.put('/v1/mirror/account', headers=account.headers,
                      json=_account(projection_updated_at=100)).status_code == 204
    reader = store(harness, account)
    upload(client, account, body=additions(account_projection=False, folder_catalog=[], folders=[NEW_FOLDER]))
    upload(client, account, body=additions(account_projection=False, folder_catalog=[], folders=[],
                                           updated_at='2026-01-11T12:00:00Z'))
    assert reader.get_folder('f2') is None
    upload(client, account, id='c2', body=additions(account_projection=False, folder_catalog=[], folders=[NEW_FOLDER],
                                                    follow_ups=[]))
    assert client.delete('/v1/mirror/conversations/c2', headers=account.headers).status_code == 204
    assert reader.get_folder('f2') is None
    # Folders the catalog lists stay, empty or not.
    assert [f['id'] for f in reader.list_folders()] == ['f1']


def test_folder_creation_times_must_be_numbers(harness, client):
    account = harness.account()
    for body in (additions(folders=[{**NEW_FOLDER, 'created_at': '150'}]),
                 additions(folder_catalog=[{'id': 'f1', 'uid': 'folder-1', 'name': 'Family', 'created_at': None}])):
        assert client.put('/v1/mirror/conversations/c1', headers=account.headers, json=body).status_code == 422


def test_health_refresh_updates_ages_and_last_sync_without_touching_account_sets(harness, client, monkeypatch):
    account = harness.account()
    monkeypatch.setattr(mirror.time, 'time', lambda: harness.clock.now_ms() / 1000)
    upload(client, account, body=additions())
    reader = store(harness, account)
    harness.clock.advance(16 * 60 * 1000)
    assert reader.get_recap_health()['status'] == 'phone has not synced since'
    fresh = {'open_conversations': [{'age_s': 960}],
             'jobs': {'queued': 1, 'running': 0, 'failed': 0, 'oldest_queued_age_s': 960},
             'close_holds': [], 'last_close': None, 'generated_at': 5}
    assert client.put('/v1/mirror/health', headers=account.headers,
                      json={'health': fresh, 'updated_at': 5}).status_code == 204
    health = reader.get_recap_health()
    assert health['status'] == 'ok' and health['jobs']['oldest_queued_age_s'] == 960
    assert health['open_conversations'] == [{'age_s': 960}]
    assert reader.read_ask_file('a1')['content'] == 'hello' and reader.list_rules()[0]['name'] == 'Work'
    for bad in ({'health': fresh, 'ask_files': []}, {'health': None}, {}):
        assert client.put('/v1/mirror/health', headers=account.headers, json=bad).status_code == 422
    other = harness.session(account)
    assert client.put('/v1/mirror/health', headers=other.headers, json={'health': fresh}).status_code == 409


def test_a_health_refresh_keeps_the_mirror_quota_and_the_mirror_readable(tmp_path):
    fresh = {'open_conversations': [], 'jobs': {'queued': 0, 'running': 0, 'failed': 0},
             'close_holds': [], 'last_close': None, 'generated_at': 5}
    sized = Harness(tmp_path / 'sized')
    with sized.client() as client:
        account = sized.account(); upload(client, account)
    with mirror.Mirror(sized.config, account.account_id)._source() as conn:
        rows, size = mirror._usage(conn, account.account_id)
    full = Harness(tmp_path / 'full', mirror_quota_rows=rows)  # exactly at the row quota, still readable
    with full.client() as client:
        account = full.account(); upload(client, account)
        refused = client.put('/v1/mirror/health', headers=account.headers, json={'health': fresh})
        assert (refused.status_code, refused.json()) == (507, {'error': 'quota'})
        assert store(full, account).get_conversation('c1')['title'] == 'Planning Saturday'
    roomy = Harness(tmp_path / 'roomy', mirror_quota_rows=rows + 1)
    with roomy.client() as client:
        account = roomy.account(); upload(client, account)
        assert client.put('/v1/mirror/health', headers=account.headers, json={'health': fresh}).status_code == 204
        with mirror.Mirror(roomy.config, account.account_id)._source() as conn:
            used = mirror._usage(conn, account.account_id)[1]
    bytes_full = Harness(tmp_path / 'bytes', mirror_quota_bytes=used + 10)  # a larger replacement is refused too
    with bytes_full.client() as client:
        account = bytes_full.account(); upload(client, account)
        assert client.put('/v1/mirror/health', headers=account.headers, json={'health': fresh}).status_code == 204
        bigger = {**fresh, 'open_conversations': [{'age_s': n} for n in range(200)]}
        refused = client.put('/v1/mirror/health', headers=account.headers, json={'health': bigger})
        assert (refused.status_code, refused.json()) == (507, {'error': 'quota'})
        assert store(bytes_full, account).get_recap_health()['open_conversations'] == []
