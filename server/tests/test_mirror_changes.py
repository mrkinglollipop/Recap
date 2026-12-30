"""SINCE1: list_changes, what is new, changed or removed in the mirror since a time (server receipt times)."""
from conftest import T0
from apple_fakes import bearer
from recap_server import db, mirror
from test_mcp_mirror import call, connected  # noqa: F401 (fixture)
from test_mirror import PATH, conversation, store, upload
from test_oauth import oauth_client, oauth_harness  # noqa: F401 (fixtures)

HOUR = 60 * 60 * 1000
DAY = 24 * HOUR


def details(*texts):
    return [{'heading': 'Key details', 'body': 'x',
             'key_details': [{'id': f'k{i}', 'text': t} for i, t in enumerate(texts)]}]


def changes(harness, account, since):
    return store(harness, account).list_changes(since, harness.clock.now_ms())


def test_new_changed_and_unchanged_by_server_receipt_time(harness, client):
    a = harness.account()
    upload(client, a, 'old')
    harness.clock.advance(HOUR)
    checkpoint = harness.clock.now_ms()
    harness.clock.advance(HOUR)
    # Recorded and updated on the phone long before the checkpoint, but uploaded after it: still reported.
    upload(client, a, 'late', conversation(follow_ups=[], summary_sections=details('Rent is due Friday.')))
    upload(client, a, 'old', conversation(updated_at='2026-01-10T13:00:00Z'))
    harness.clock.advance(1)
    result = changes(harness, a, checkpoint)
    assert [(c['id'], c['change']) for c in result['conversations']] == [('late', 'new'), ('old', 'changed')]
    late, old = result['conversations']
    assert [d['text'] for d in late['key_details']] == ['Rent is due Friday.']
    assert [f['id'] for f in old['follow_ups']] == ['f1'] and 'lines' not in old
    assert late['changed_at'] == checkpoint + HOUR
    assert result['removed'] == [] and not result['truncated']
    assert result['next_since'] == harness.clock.now_ms()
    # Passing next_since back shows nothing new; an equal-timestamp retry is not a change either.
    harness.clock.advance(HOUR)
    upload(client, a, 'old', conversation(updated_at='2026-01-10T13:00:00Z'))
    assert changes(harness, a, result['next_since'])['conversations'] == []


def test_stale_put_is_not_a_change(harness, client):
    a = harness.account()
    upload(client, a, 'c1', conversation(updated_at='2026-01-10T13:00:00Z'))
    harness.clock.advance(HOUR)
    since = harness.clock.now_ms()
    upload(client, a, 'c1', conversation(updated_at='2026-01-10T12:00:00Z'))
    assert changes(harness, a, since)['conversations'] == []


def test_removals_say_why_and_a_returned_conversation_is_changed_not_new(harness, client):
    a = harness.account()
    upload(client, a, 'gone')
    upload(client, a, 'hidden', conversation(follow_ups=[]))
    harness.clock.advance(HOUR)
    since = harness.clock.now_ms()
    assert client.delete(PATH + 'gone', headers={**a.headers, 'X-Recap-Deleted': '1'}).status_code == 204
    harness.clock.advance(1)
    assert client.delete(PATH + 'hidden', headers=a.headers).status_code == 204
    # Deleting what is not mirrored leaves no tombstone.
    assert client.delete(PATH + 'never', headers=a.headers).status_code == 204
    result = changes(harness, a, since)
    assert result['conversations'] == []
    assert [(r['id'], r['reason']) for r in result['removed']] == [('gone', 'deleted'), ('hidden', 'removed_from_mirror')]
    # Mirrored again (shared with Claude once more): no longer removed, and changed rather than new.
    harness.clock.advance(1)
    upload(client, a, 'hidden', conversation(follow_ups=[], updated_at='2026-01-10T12:00:00Z'))
    result = changes(harness, a, since)
    assert [r['id'] for r in result['removed']] == ['gone']
    assert [(c['id'], c['change']) for c in result['conversations']] == [('hidden', 'changed')]


def test_conditional_delete_refused_by_newer_conversation_leaves_no_tombstone(harness, client):
    a = harness.account()
    upload(client, a, 'c1', conversation(updated_at='2026-01-10T13:00:00Z'))
    since = harness.clock.now_ms()
    assert client.delete(PATH + 'c1?updated_at=2026-01-10T12:00:00Z', headers=a.headers).status_code == 204
    assert changes(harness, a, since)['removed'] == []


def test_tombstones_last_thirty_days_and_turning_off_clears_them(harness, client):
    a = harness.account()
    upload(client, a, 'c1')
    upload(client, a, 'c2', conversation(follow_ups=[]))
    assert client.delete(PATH + 'c1', headers=a.headers).status_code == 204
    harness.clock.advance(31 * DAY)
    result = changes(harness, a, 0)
    assert result['removed'] == [] and not result['removals_complete']
    assert result['removals_known_since'] == harness.clock.now_ms() - mirror.TOMBSTONE_MS
    assert client.delete(PATH + 'c2', headers=a.headers).status_code == 204  # prunes the expired tombstone
    assert harness.rows('SELECT conversation_id FROM mirror_changes WHERE account_id = ?', (a.account_id,)) == [('c2',)]
    assert changes(harness, a, harness.clock.now_ms() - DAY)['removals_complete']
    assert client.delete('/v1/mirror', headers=a.headers).status_code == 204
    assert harness.rows('SELECT count(*) FROM mirror_changes WHERE account_id = ?', (a.account_id,)) == [(0,)]


def test_removals_before_the_record_began_are_not_claimed_complete(harness, client):
    a = harness.account()
    (applied,) = harness.rows("SELECT applied_at FROM schema_migrations WHERE name = '030_mirror_changes.sql'")
    result = changes(harness, a, applied[0] - 1)
    assert result['removals_known_since'] == applied[0] and not result['removals_complete']
    assert changes(harness, a, applied[0])['removals_complete']


def test_conversations_mirrored_before_receipt_times_fall_back_to_updated_at(harness, client):
    a = harness.account()
    upload(client, a, 'c1')
    with db.transaction(harness.config.database_path) as conn:
        conn.execute('DELETE FROM mirror_changes')
    assert [c['id'] for c in changes(harness, a, '2026-01-10T11:00:00Z')['conversations']] == ['c1']
    assert changes(harness, a, '2026-01-10T12:00:01Z')['conversations'] == []


def test_paging_never_splits_or_repeats_a_time(harness, client, monkeypatch):
    monkeypatch.setattr(mirror, 'CHANGES_LIMIT', 2)
    a = harness.account()
    for name in ('a', 'b', 'c'):  # one receipt time
        upload(client, a, name, conversation(follow_ups=[]))
    harness.clock.advance(1)
    upload(client, a, 'd', conversation(follow_ups=[]))
    first = changes(harness, a, 0)
    assert [c['id'] for c in first['conversations']] == ['a', 'b', 'c'] and first['truncated']
    second = changes(harness, a, first['next_since'])
    assert [c['id'] for c in second['conversations']] == ['d'] and not second['truncated']


def test_accounts_are_isolated(harness, client):
    a, b = harness.account(), harness.account()
    upload(client, a, 'c1')
    assert client.delete(PATH + 'c1', headers=a.headers).status_code == 204
    upload(client, b, 'c2')
    result = changes(harness, b, 0)
    assert [c['id'] for c in result['conversations']] == ['c2'] and result['removed'] == []


def test_tool_returns_iso_times_and_links(connected, oauth_client, oauth_harness):  # noqa: F811
    access, account = connected
    since = '2000-01-01T00:00:00Z'
    assert oauth_client.delete(PATH + 'c1', headers={**bearer(account['token']), 'X-Recap-Deleted': '1'}).status_code == 204
    assert oauth_client.put(PATH + 'c2', headers=bearer(account['token']),
                            json=conversation(follow_ups=[])).status_code == 204
    oauth_harness.clock.advance(1)
    data = call(oauth_client, access, 'list_changes', since=since)
    (item,) = data['conversations']
    assert item['id'] == 'c2' and item['change'] == 'new'
    from recap_server import mcp_links
    assert item['open_url'] == f'{mcp_links.SCHEME}://conversation?id=c2'
    assert item['changed_at'].endswith('Z') and data['next_since'].endswith('Z') and data['since'] == '2000-01-01T00:00:00.000Z'
    (gone,) = data['removed']
    assert gone['id'] == 'c1' and gone['reason'] == 'deleted' and gone['open_url'] is None
    assert gone['removed_at'].endswith('Z')
    assert call(oauth_client, access, 'list_changes', since=data['next_since'])['conversations'] == []


def test_removal_of_a_conversation_mirrored_before_receipt_times_returns_as_changed(harness, client):
    a = harness.account()
    upload(client, a, 'c1')
    with db.transaction(harness.config.database_path) as conn:
        conn.execute('DELETE FROM mirror_changes')
    harness.clock.advance(HOUR)
    since = harness.clock.now_ms()
    assert client.delete(PATH + 'c1', headers=a.headers).status_code == 204
    harness.clock.advance(1)
    upload(client, a, 'c1', conversation(updated_at='2026-01-10T13:00:00Z'))
    assert [(c['id'], c['change']) for c in changes(harness, a, since)['conversations']] == [('c1', 'changed')]


def test_paging_holds_later_removals_for_the_next_page(harness, client, monkeypatch):
    monkeypatch.setattr(mirror, 'CHANGES_LIMIT', 1)
    a = harness.account()
    upload(client, a, 'a', conversation(follow_ups=[]))
    harness.clock.advance(1)
    upload(client, a, 'b', conversation(follow_ups=[]))
    upload(client, a, 'gone', conversation(follow_ups=[]))
    harness.clock.advance(1)
    assert client.delete(PATH + 'gone', headers=a.headers).status_code == 204
    first = changes(harness, a, 0)
    assert [c['id'] for c in first['conversations']] == ['a'] and first['removed'] == [] and first['truncated']
    second = changes(harness, a, first['next_since'])
    assert [c['id'] for c in second['conversations']] == ['b'] and [r['id'] for r in second['removed']] == ['gone']
