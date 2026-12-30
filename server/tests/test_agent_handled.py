"""AGT1: a commitment's source and direction, the commitments-only changes read, and the handled marker agents leave."""
import pytest
from apple_fakes import bearer
from test_mcp_mirror import call, connected, rpc  # noqa: F401 (fixture)
from test_mirror import PATH, conversation
from test_oauth import oauth_client, oauth_harness  # noqa: F401 (fixtures)

SOURCED = {'id': 'f2', 'text': 'Send Dana the forms', 'owner': 'Me', 'person': 'p1', 'due': None, 'status': 'open',
           'quote': "I'll send you the forms tonight.", 'start_ms': 4200, 'direction': 'i_owe'}


def put(client, account, body, id='c1'):
    response = client.put(PATH + id, headers=bearer(account['token']), json=body)
    assert response.status_code == 204, response.text


def ids(items):
    return [item['id'] for item in items]


def test_a_commitment_carries_its_source_and_older_phones_send_none(connected, oauth_client):
    access, account = connected
    put(oauth_client, account, conversation(follow_ups=[conversation()['follow_ups'][0], SOURCED]))
    old, new = sorted(call(oauth_client, access, 'list_follow_ups')['follow_ups'], key=lambda row: row['id'])
    assert (old['quote'], old['start_ms'], old['direction'], old['handled']) == (None, None, None, None)
    assert (new['quote'], new['start_ms'], new['direction']) == (SOURCED['quote'], 4200, 'i_owe')
    rows = call(oauth_client, access, 'query', sql="SELECT id, quote, direction FROM follow_ups WHERE id = 'f2'")
    assert SOURCED['quote'] in str(rows)


def test_a_bad_direction_or_offset_is_refused(connected, oauth_client):
    _, account = connected
    for bad in ({'direction': 'maybe'}, {'start_ms': -1}, {'quote': 5}):
        response = oauth_client.put(PATH + 'c1', headers=bearer(account['token']),
                                    json=conversation(follow_ups=[{**SOURCED, **bad}]))
        assert response.status_code == 422, bad


def test_commitments_only_is_one_flat_list_with_sources(connected, oauth_client):
    access, account = connected
    put(oauth_client, account, conversation(follow_ups=[SOURCED]))
    result = call(oauth_client, access, 'list_changes', since='2020-01-01T00:00:00Z', commitments_only=True)
    assert 'conversations' not in result
    (item,) = result['commitments']
    assert (item['id'], item['conversation_id'], item['conversation_title']) == ('f2', 'c1', 'Planning Saturday')
    assert (item['quote'], item['start_ms'], item['direction'], item['change']) == (SOURCED['quote'], 4200, 'i_owe', 'new')
    # The default shape is unchanged.
    assert 'conversations' in call(oauth_client, access, 'list_changes', since='2020-01-01T00:00:00Z')


def test_marking_handled_hides_it_from_unhandled_reads_and_survives_a_new_upload(connected, oauth_client):
    access, account = connected
    put(oauth_client, account, conversation(follow_ups=[conversation()['follow_ups'][0], SOURCED]))
    since = dict(since='2020-01-01T00:00:00Z')
    marked = call(oauth_client, access, 'mark_handled', ids=['f2'], note='Reminder made in Things')
    assert marked['handled'] is True
    rows = call(oauth_client, access, 'list_follow_ups')['follow_ups']
    by_id = {row['id']: row for row in rows}
    assert by_id['f1']['handled'] is None
    assert by_id['f2']['handled']['note'] == 'Reminder made in Things'
    assert by_id['f2']['handled']['handled_at'].endswith('Z')
    assert ids(call(oauth_client, access, 'list_follow_ups', handled=False)['follow_ups']) == ['f1']
    assert ids(call(oauth_client, access, 'list_follow_ups', handled=True)['follow_ups']) == ['f2']
    assert ids(call(oauth_client, access, 'list_changes', commitments_only=True, unhandled_only=True, **since)['commitments']) == ['f1']
    (conv,) = call(oauth_client, access, 'list_changes', unhandled_only=True, **since)['conversations']
    assert ids(conv['follow_ups']) == ['f1']
    # The phone uploads the conversation again: the marker stays.
    put(oauth_client, account, conversation(follow_ups=[conversation()['follow_ups'][0], SOURCED], updated_at='2026-01-10T13:00:00Z'))
    assert ids(call(oauth_client, access, 'list_follow_ups', handled=True)['follow_ups']) == ['f2']
    cleared = call(oauth_client, access, 'mark_handled', ids=['f2'], done=False)
    assert cleared['handled'] is False
    assert sorted(ids(call(oauth_client, access, 'list_follow_ups', handled=False)['follow_ups'])) == ['f1', 'f2']


def test_key_details_can_be_marked_too(connected, oauth_client):
    access, account = connected
    section = [{'heading': 'Key details', 'body': 'x', 'key_details': [{'id': 'k1', 'text': 'Rent is due Friday.'}]}]
    put(oauth_client, account, conversation(summary_sections=section))
    call(oauth_client, access, 'mark_handled', ids=['k1'], kind='key_detail')
    (detail,) = call(oauth_client, access, 'list_key_details')['key_details']
    assert detail['handled']['note'] is None
    assert call(oauth_client, access, 'list_key_details', handled=False)['key_details'] == []


def test_an_unknown_id_changes_nothing(connected, oauth_client):
    access, _ = connected
    response = rpc(oauth_client, access, 'tools/call', {'name': 'mark_handled', 'arguments': {'ids': ['f1', 'nope']}})
    assert response.json()['result']['isError'] is True
    assert ids(call(oauth_client, access, 'list_follow_ups', handled=True)['follow_ups']) == []



def pending(client, account):
    response = client.get('/v1/feed', headers=bearer(account['token']))
    assert response.status_code == 200, response.text
    return response.json()['items']


def test_marking_a_commitment_handled_queues_a_done_for_the_phone_once(connected, oauth_client):
    access, account = connected
    put(oauth_client, account, conversation(follow_ups=[conversation()['follow_ups'][0], SOURCED]))
    call(oauth_client, access, 'mark_handled', ids=['f2'], note='Reminder made')
    (edit,) = [item for item in pending(oauth_client, account) if item['kind'] == 'update_follow_up']
    assert (edit['payload']['id'], edit['payload']['changes']) == ('f2', {'status': 'done'})
    # Key details change nothing on the phone, and clearing a marker does not reopen the commitment.
    call(oauth_client, access, 'mark_handled', ids=['f2'], done=False)
    assert len([item for item in pending(oauth_client, account) if item['kind'] == 'update_follow_up']) == 1


def test_the_owners_done_reads_back_as_handled_and_queues_nothing(connected, oauth_client):
    access, account = connected
    put(oauth_client, account, conversation(follow_ups=[conversation()['follow_ups'][0], {**SOURCED, 'status': 'done'}]))
    by_id = {row['id']: row for row in call(oauth_client, access, 'list_follow_ups')['follow_ups']}
    assert by_id['f1']['handled'] is None
    assert by_id['f2']['handled'] == {'handled_at': None, 'note': 'Marked Done in Recap', 'by': 'owner'}
    assert ids(call(oauth_client, access, 'list_follow_ups', handled=False)['follow_ups']) == ['f1']
    assert ids(call(oauth_client, access, 'list_changes', commitments_only=True, unhandled_only=True,
                    since='2020-01-01T00:00:00Z')['commitments']) == ['f1']
    call(oauth_client, access, 'mark_handled', ids=['f2'])
    assert [item for item in pending(oauth_client, account) if item['kind'] == 'update_follow_up'] == []
    assert call(oauth_client, access, 'list_follow_ups', handled=True)['follow_ups'][0]['handled']['by'] == 'agent'
