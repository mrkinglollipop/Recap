"""list_key_details: key details the phone mirrors in the first summary section."""
from apple_fakes import bearer
from test_mcp_mirror import call, connected  # noqa: F401 (fixture)
from test_mirror import conversation, store, upload
from test_oauth import oauth_client, oauth_harness  # noqa: F401 (fixtures)


def conv(**changes):
    return conversation(follow_ups=[], ended_at=None, **changes)


def section(*items):
    return [{'heading': 'Key details', 'body': 'x', 'key_details': list(items)},
            {'heading': 'Decisions', 'body': 'Plant lavender'}]


MOVE_IN = {'id': 'k1', 'text': 'Move-in is December 3.', 'kind': 'decision', 'person': '12',
           'person_name': 'Dana', 'quote': "we'll do the third", 'start_ms': 184000}
BUDGET = {'id': 'k2', 'text': 'Budget is 400 dollars.', 'kind': 'fact', 'person': None, 'person_name': None,
          'quote': 'four hundred', 'start_ms': 5000}
VET = {'id': 'k3', 'text': 'Vet opens at nine.', 'kind': 'fact', 'person': None, 'person_name': 'Mark',
       'quote': None, 'start_ms': 0}


def upload_three(harness, client):
    a = harness.account()
    upload(client, a, 'c1', conv(started_at='2026-01-10T10:00:00Z', summary_sections=section(MOVE_IN, BUDGET)))
    upload(client, a, 'c2', conv(started_at='2026-01-11T10:00:00Z', title='Vet call',
                                        summary_sections=section(VET)))
    upload(client, a, 'c3', conv(started_at='2026-01-09T10:00:00Z', title='Earlier'))
    return store(harness, a)


def test_lists_in_conversation_then_list_order(harness, client):
    api = upload_three(harness, client)
    found = api.list_key_details()
    assert [(d['conversation_id'], d['id']) for d in found] == [('c1', 'k1'), ('c1', 'k2'), ('c2', 'k3')]
    first = found[0]
    assert first == {'conversation_id': 'c1', 'conversation_title': 'Planning Saturday',
                     'started_at': first['started_at'], 'handled': None, **MOVE_IN}


def test_filters_by_range_person_and_conversation(harness, client):
    api = upload_three(harness, client)

    def ids(**filters):
        return [d['id'] for d in api.list_key_details(**filters)]

    assert ids(from_='2026-01-11') == ['k3']
    assert ids(to='2026-01-11') == ['k1', 'k2']
    assert ids(from_='2026-01-12') == []
    assert ids(person='dana') == ['k1'] and ids(person='12') == ['k1']
    assert ids(person='MARK') == ['k3'] and ids(person='nobody') == []
    assert ids(conversation_id='c2') == ['k3'] and ids(conversation_id='missing') == []
    assert ids(conversation_id='c1', person='Dana', from_='2026-01-10', to='2026-01-11') == ['k1']


def test_conversation_without_key_details_returns_nothing(harness, client):
    api = upload_three(harness, client)
    assert api.list_key_details(conversation_id='c3') == []


def test_malformed_summary_sections_never_raise(harness, client):
    a = harness.account()
    bodies = {
        'dict': {'Notes': 'Words', 'key_details': [{'text': 'ignored'}]},
        'empty': [],
        'strings': ['a', 1, None],
        'not-a-list': [{'heading': 'Key details', 'key_details': 'oops'}],
        'mixed': [{'heading': 'Key details', 'key_details': [
            None, 'x', 7, {}, {'text': ''}, {'text': 3}, {'id': 'z', 'text': '  '},
            {'id': 5, 'text': 'Odd types', 'kind': 4, 'person': 12, 'person_name': [], 'quote': {}, 'start_ms': True},
            {'id': 'ok', 'text': 'Fine', 'start_ms': 'soon'}]}],
        'not-first': [{'heading': 'Other'}, {'heading': 'Key details', 'key_details': [{'text': 'Late'}]}],
    }
    for name, sections in bodies.items():
        upload(client, a, name, conv(summary_sections=sections))
    found = store(harness, a).list_key_details()
    assert [(d['conversation_id'], d['text']) for d in found] == [('mixed', 'Odd types'), ('mixed', 'Fine')]
    odd, fine = found
    assert (odd['id'], odd['kind'], odd['person'], odd['person_name'], odd['quote'], odd['start_ms']) == (None,) * 6
    assert fine['id'] == 'ok' and fine['start_ms'] is None


def test_tool_returns_links(connected, oauth_client, oauth_harness):  # noqa: F811
    access, account = connected
    response = oauth_client.put('/v1/mirror/conversations/c9', headers=bearer(account['token']), json=conv(
        started_at='2026-01-12T10:00:00Z', title='Keys', summary_sections=section(MOVE_IN)))
    assert response.status_code == 204
    data = call(oauth_client, access, 'list_key_details', **{'from': '2026-01-12', 'person': 'Dana'})
    (detail,) = data['key_details']
    assert detail['conversation_id'] == 'c9' and detail['started_at'] == '2026-01-12T10:00:00.000Z'
    from recap_server import mcp_links
    assert detail['open_url'] == f'{mcp_links.SCHEME}://conversation?id=c9'
    assert detail['start_ms'] == 184000 and detail['quote'] == "we'll do the third"
    assert call(oauth_client, access, 'list_key_details', conversation_id='c1')['key_details'] == []
