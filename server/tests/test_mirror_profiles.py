"""PRF1 slice 5: people and pet profiles in the mirror, their source eligibility, and the connector's typed edits."""
import pytest

from apple_fakes import bearer
from recap_server import mirror, mirror_profiles
from test_mcp_mirror import call
from test_mirror import conversation, store, upload
from test_oauth import authorized, exchange, oauth_client, oauth_harness, rpc  # noqa: F401 (fixtures)

PEOPLE = '/v1/mirror/people/'


def source(conversation_id='c1', idx=1, said_at=1768039201000, quote='Buy a wheelbarrow'):
    return {'conversation_id': conversation_id, 'idx': idx, 'start_ms': 1000, 'said_at': said_at,
            'quote': quote, 'speaker': 'Mark'}


def fact(id='12', **changes):
    result = {'id': id, 'field': 'coffee', 'value': 'Oat milk', 'unit': None, 'author': 'learned',
              'observed_on': None, 'first_seen': 1768039201000, 'last_seen': 1768039201000, 'revision': 5,
              'sources': [source()], 'earlier_sources': []}
    result.update(changes)
    return result


def profile(**changes):
    result = {'version': 1, 'name': 'Jane', 'aliases': ['J'], 'kind': 'person', 'updated_at': 1768039300000,
              'facts': [fact()]}
    result.update(changes)
    return result


def put_profile(client, headers, id='p1', body=None):
    response = client.put(PEOPLE + id, headers=headers, json=body if body is not None else profile())
    assert response.status_code == 204, response.text


@pytest.mark.parametrize('change', [
    {'version': 2}, {'kind': 'robot'}, {'surprise': 1},
    {'facts': [fact(author='guess')]}, {'facts': [fact(), fact()]}, {'facts': [fact(value='')]},
    {'facts': [fact(sources=[{'conversation_id': 'c1', 'idx': -1}])]},
    {'facts': [{**fact(), 'unknown': True}]},
])
def test_invalid_profile_is_refused_and_leaves_the_accepted_one(harness, client, change):
    account = harness.account()
    upload(client, account)
    put_profile(client, account.headers)
    response = client.put(PEOPLE + 'p1', headers=account.headers, json=profile(**change))
    assert response.status_code == 422
    assert [f['value'] for f in store(harness, account).get_person('p1')['facts']] == ['Oat milk']


def test_only_the_writer_puts_or_deletes_profiles(harness, client):
    writer = harness.account()
    reader = harness.session(writer)
    for method in ('PUT', 'DELETE'):
        response = client.request(method, PEOPLE + 'p1', json=profile(), headers=reader.headers)
        assert response.status_code == 409 and response.json() == {'error': 'not-writer'}


def test_kind_and_facts_follow_the_mirrored_conversations(harness, client):
    account = harness.account()
    upload(client, account)
    upload(client, account, 'c2', conversation(started_at='2026-01-12T10:00:00Z', ended_at='2026-01-12T11:00:00Z', follow_ups=[]))
    later = 1768212000000
    put_profile(client, account.headers, body=profile(kind='pet', facts=[
        fact(sources=[source(), source('c2', 0, later, 'Hello there')], last_seen=later)]))
    reader = store(harness, account)
    assert [(p['id'], p['kind']) for p in reader.list_people()] == [('p1', 'pet')]
    person = reader.get_person('p1')
    assert person['kind'] == 'pet' and [c['id'] for c in person['conversations']] == ['c1', 'c2']
    [detail] = person['facts']
    assert (detail['id'], detail['field'], detail['value'], detail['author'], detail['revision']) == \
        ('12', 'coffee', 'Oat milk', 'learned', 5)
    assert [s['conversation_id'] for s in detail['sources']] == ['c1', 'c2']
    assert (detail['first_seen'], detail['last_seen']) == (1768039201000, later)

    # A source conversation leaving the mirror withdraws its source and recomputes the dates from what remains.
    assert client.delete('/v1/mirror/conversations/c1', headers=account.headers).status_code == 204
    [detail] = reader.get_person('p1')['facts']
    assert [s['conversation_id'] for s in detail['sources']] == ['c2']
    assert (detail['first_seen'], detail['last_seen']) == (later, later)
    assert 'c1' not in str(reader.query('SELECT sources FROM profile_facts')['rows'])

    # With no mirrored source left, the fact is gone everywhere, SQL included; the person stays while mirrored.
    assert client.delete('/v1/mirror/conversations/c2', headers=account.headers).status_code == 204
    assert reader.query('SELECT count(*) FROM profile_facts')['rows'] == [[0]]
    assert reader.get_person('p1') is None and reader.list_people() == []


def test_profile_only_person_appears_with_an_owner_or_eligible_learned_fact(harness, client):
    account = harness.account()
    upload(client, account)
    reader = store(harness, account)
    put_profile(client, account.headers, 'p9', profile(name='Biscuit', kind='pet', facts=[fact('20', field='food')]))
    assert {(p['id'], p['kind']) for p in reader.list_people()} == {('p1', 'person'), ('p9', 'pet')}
    assert reader.get_person('p9')['conversations'] == []
    # A corrected owner value shows the lines behind the value it replaced only as earlier_sources, not proof.
    put_profile(client, account.headers, 'p9', profile(name='Biscuit', kind='pet', updated_at=1768039400000, facts=[
        fact('21', field='food', value='Salmon', author='owner', sources=[], earlier_sources=[source()],
             first_seen=None, last_seen=None)]))
    [detail] = reader.get_person('p9')['facts']
    assert detail['sources'] == [] and [s['conversation_id'] for s in detail['earlier_sources']] == ['c1']
    # The owner's own details stay with no mirrored source at all; only the unmirrored source lines are hidden.
    put_profile(client, account.headers, 'p9', profile(name='Biscuit', kind='pet', updated_at=1768039450000, facts=[
        fact('23', field='breed', value='Beagle', author='owner', sources=[source('elsewhere')],
             earlier_sources=[source('elsewhere')], first_seen=None, last_seen=None)]))
    assert client.delete('/v1/mirror/conversations/c1', headers=account.headers).status_code == 204
    [detail] = reader.get_person('p9')['facts']
    assert (detail['value'], detail['sources'], detail['earlier_sources']) == ('Beagle', [], [])
    assert [(p['id'], p['kind']) for p in reader.list_people()] == [('p9', 'pet')]
    upload(client, account)
    # A learned detail with no mirrored source is withdrawn, and with it a profile-only person.
    put_profile(client, account.headers, 'p9', profile(name='Biscuit', kind='pet', updated_at=1768039500000,
                                                      facts=[fact('22', sources=[source('elsewhere')])]))
    assert reader.get_person('p9') is None and [p['id'] for p in reader.list_people()] == ['p1']


def test_stale_put_moved_fact_and_deletes(harness, client):
    account = harness.account()
    upload(client, account)
    reader = store(harness, account)
    put_profile(client, account.headers)
    put_profile(client, account.headers, body=profile(updated_at=1, facts=[]))  # older retry: acknowledged, ignored
    assert len(reader.get_person('p1')['facts']) == 1
    # The detail moved to Dan: the newest document holding its id wins.
    put_profile(client, account.headers, 'p2', profile(name='Dan', aliases=[], updated_at=1768039400000))
    assert reader.get_person('p1')['facts'] == [] and reader.get_person('p2')['facts'][0]['id'] == '12'
    assert client.delete(PEOPLE + 'p2', headers=account.headers).status_code == 204
    assert reader.get_person('p2') is None
    put_profile(client, account.headers, body=profile(updated_at=1768039900000))
    assert client.delete('/v1/mirror', headers=account.headers).status_code == 204
    assert reader.query('SELECT count(*) FROM profiles')['rows'] == [[0]]


def test_delayed_retry_cannot_take_a_moved_fact_back_from_a_newer_document(harness, client):
    account = harness.account()
    upload(client, account)
    reader = store(harness, account)
    put_profile(client, account.headers, 'pa', profile(updated_at=100))
    put_profile(client, account.headers, 'pa', profile(updated_at=200, facts=[]))  # Owner moved it away from A...
    put_profile(client, account.headers, 'pb', profile(name='Dan', aliases=[], updated_at=200))  # ...to B.
    put_profile(client, account.headers, 'pa', profile(updated_at=200))  # A delayed retry of A holding it, same ts.
    assert reader.get_person('pa') is None  # Profile-only and left with no detail.
    assert [f['id'] for f in reader.get_person('pb')['facts']] == ['12']
    put_profile(client, account.headers, 'pa', profile(updated_at=300))  # A genuinely newer move takes it.
    assert [f['id'] for f in reader.get_person('pa')['facts']] == ['12'] and reader.get_person('pb') is None


def test_more_sources_than_the_limit_keep_the_newest_and_the_phone_dates(harness, client):
    account = harness.account()
    upload(client, account)
    many = [source(idx=i, said_at=1768039201000 + i) for i in range(mirror_profiles.MAX_SOURCES + 50)]
    put_profile(client, account.headers, body=profile(facts=[
        fact(sources=many, first_seen=1768039201000, last_seen=many[-1]['said_at'])]))
    detail = store(harness, account).get_person('p1')['facts'][0]
    assert len(detail['sources']) == mirror_profiles.MAX_SOURCES
    assert detail['sources'][0]['said_at'] == many[-1]['said_at']
    assert min(s['said_at'] for s in detail['sources']) == many[50]['said_at']
    # Dates cover every source, including the ones past the cap.
    raw = store(harness, account).query("SELECT first_seen FROM profile_facts")['rows'][0][0]
    assert raw == 1768039201000


def test_withdrawal_stays_linear_on_a_large_snapshot():
    import json
    import sqlite3
    from contextlib import closing

    def work(size):
        with closing(sqlite3.connect(':memory:')) as conn:
            conn.execute('CREATE TABLE conversations (id)')
            conn.execute('CREATE TABLE people (id)')
            conn.execute('CREATE TABLE profiles (id)')
            conn.execute('CREATE TABLE profile_facts '
                         '(id, person_id, author, sources, earlier_sources, first_seen, last_seen)')
            conn.execute("INSERT INTO conversations VALUES ('c1')")
            conn.execute("INSERT INTO profiles VALUES ('p1')")
            gone, kept = json.dumps([source('gone')]), json.dumps([source('gone'), source()])
            conn.executemany('INSERT INTO profile_facts VALUES (?, ?, ?, ?, ?, NULL, NULL)',
                             ((str(i), 'p1', 'learned', gone if i % 2 else kept, '[]') for i in range(size)))
            chunks = 0

            def progress():
                nonlocal chunks
                chunks += 1
                return 0

            conn.set_progress_handler(progress, 1000)
            mirror_profiles.withdraw(conn)
            conn.set_progress_handler(None, 0)
            assert conn.execute('SELECT count(*) FROM profile_facts').fetchone() == (size // 2,)
            assert conn.execute("SELECT count(*) FROM profile_facts WHERE sources LIKE '%gone%'").fetchone() == (0,)
            return chunks

    small, large = work(5_000), work(10_000)
    # An unindexed scan per fact grows roughly fourfold when the input doubles.
    assert 0 < small <= large < 3 * small, (small, large)


def test_profiles_are_isolated_by_account(harness, client):
    a, b = harness.account(), harness.account()
    upload(client, a)
    upload(client, b)
    put_profile(client, a.headers)
    assert store(harness, b).get_person('p1')['facts'] == []


# --- Connector reads and typed edits ---

@pytest.fixture
def connected(oauth_client, oauth_harness):
    account, registration, code = authorized(oauth_client, oauth_harness)
    access = exchange(oauth_client, registration, code).json()['access_token']
    headers = bearer(account['token'])
    assert oauth_client.put('/v1/mirror/conversations/c1', headers=headers, json=conversation()).status_code == 204
    put_profile(oauth_client, headers)
    put_profile(oauth_client, headers, 'p2', profile(name='Dan', aliases=[], facts=[fact('30', field='work', value='Bakery')]))
    oauth_harness.app.state.context.push_notify = lambda account_id: None
    return access, account


def test_connector_reads_kind_facts_and_source_links(connected, oauth_client):
    access, _ = connected
    people = call(oauth_client, access, 'list_people')['people']
    assert [(p['id'], p['kind']) for p in people] == [('p2', 'person'), ('p1', 'person')]
    person = call(oauth_client, access, 'get_person', id='p1')['person']
    [detail] = person['facts']
    assert detail['first_seen'] == '2026-01-10T10:00:01.000Z' and detail['revision'] == 5
    [line] = detail['sources']
    assert line['said_at'] == '2026-01-10T10:00:01.000Z' and line['idx'] == 1 and line['quote'] == 'Buy a wheelbarrow'
    from recap_server import mcp_links
    assert line['open_url'] == f'{mcp_links.SCHEME}://conversation?id=c1'
    assert call(oauth_client, access, 'query', sql='SELECT field, value FROM profile_facts ORDER BY id')['rows'] == \
        [['coffee', 'Oat milk'], ['work', 'Bakery']]


def edit(client, access, arguments, operation_id='profile-1'):
    response = rpc(client, access, 'tools/call', {'name': 'update_person',
                                                  'arguments': {**arguments, 'operation_id': operation_id}})
    assert response.status_code == 200, response.text
    return response.json()['result']


@pytest.mark.parametrize('operation,base', [
    ({'op': 'edit', 'fact_id': '12', 'value': 'Black', 'revision': 5}, 5),
    ({'op': 'remove', 'fact_id': '12'}, 5),
    ({'op': 'move', 'fact_id': '12', 'to_person': 'p2'}, 5),
    ({'op': 'add', 'field': 'coffee', 'value': 'Black'}, None),
    ({'op': 'stop_learning', 'field': 'coffee'}, None),
    ({'op': 'set_kind', 'kind': 'pet'}, None),
])
def test_profile_operations_queue_with_the_mirrored_revision(connected, oauth_client, oauth_harness, operation, base):
    access, account = connected
    before = {table: oauth_harness.rows(f'SELECT * FROM mirror_{table}') for table in mirror.TABLES}
    result = edit(oauth_client, access, {'id': 'p1', 'profile': operation})
    assert not result.get('isError'), result
    receipt = result['structuredContent']
    from recap_server import mcp_links
    assert receipt['state'] == 'pending' and receipt['open_url'] == f'{mcp_links.SCHEME}://person?id=p1'
    [item] = oauth_client.get('/v1/feed', headers=bearer(account['token'])).json()['items']
    expected = {'by': 'Claude', 'id': 'p1', 'profile': operation}
    if base is not None:
        expected['base_revision'] = base
    assert item['kind'] == 'update_person' and item['payload'] == expected
    # Queued for the phone: the mirror changes only when the phone uploads again. A retry is the same item.
    assert {table: oauth_harness.rows(f'SELECT * FROM mirror_{table}') for table in mirror.TABLES} == before
    assert edit(oauth_client, access, {'id': 'p1', 'profile': operation})['structuredContent']['id'] == receipt['id']


@pytest.mark.parametrize('arguments,expected', [
    ({'id': 'p1', 'profile': {'op': 'edit', 'fact_id': '12', 'value': 'Black', 'revision': 4}}, 'changed since'),
    ({'id': 'p1', 'profile': {'op': 'remove', 'fact_id': '30'}}, 'not found'),
    ({'id': 'p1', 'profile': {'op': 'remove', 'fact_id': 'missing'}}, 'not found'),
    ({'id': 'p1', 'profile': {'op': 'move', 'fact_id': '12', 'to_person': 'missing'}}, 'not found'),
    ({'id': 'p1', 'profile': {'op': 'move', 'fact_id': '12', 'to_person': 'p1'}}, 'different person'),
    ({'id': 'missing', 'profile': {'op': 'stop_learning', 'field': 'coffee'}}, 'not found'),
    ({'id': 'p1', 'profile': {'op': 'remove', 'fact_id': '12', 'value': 'x'}}, 'nothing else'),
    ({'id': 'p1', 'profile': {'op': 'edit', 'fact_id': '12'}}, 'nothing else'),
    ({'id': 'p1', 'profile': {'op': 'set_kind', 'kind': 'robot'}}, 'kind'),
    ({'id': 'p1', 'profile': {'op': 'stop_learning', 'field': 'coffee'}, 'changes': {'name': 'Janet'}}, 'either'),
    ({'id': 'p1'}, 'either'),
])
def test_invalid_or_stale_profile_operations_are_not_queued(connected, oauth_client, oauth_harness, arguments, expected):
    access, _ = connected
    result = edit(oauth_client, access, arguments)
    assert result['isError'] and expected in str(result)
    assert oauth_harness.rows('SELECT id FROM change_feed') == []


def test_withdrawn_learned_fact_cannot_be_edited_but_an_owner_fact_can(connected, oauth_client, oauth_harness):
    access, account = connected
    headers = bearer(account['token'])
    put_profile(oauth_client, headers, 'p2', profile(name='Dan', aliases=[], updated_at=1768039400000, facts=[
        fact('30', field='work', value='Bakery', author='owner', sources=[])]))
    assert oauth_client.delete('/v1/mirror/conversations/c1', headers=headers).status_code == 204
    result = edit(oauth_client, access, {'id': 'p1', 'profile': {'op': 'remove', 'fact_id': '12'}})
    assert result['isError'] and 'not found' in str(result)
    result = edit(oauth_client, access, {'id': 'p2', 'profile': {'op': 'remove', 'fact_id': '30'}}, 'profile-2')
    assert not result.get('isError'), result


def test_name_only_callers_are_unchanged(connected, oauth_client, oauth_harness):
    access, account = connected
    result = edit(oauth_client, access, {'id': 'p1', 'changes': {'name': 'Janet'}})
    assert not result.get('isError'), result
    [item] = oauth_client.get('/v1/feed', headers=bearer(account['token'])).json()['items']
    assert item['payload'] == {'by': 'Claude', 'id': 'p1', 'changes': {'name': 'Janet'}, 'base': {'name': 'Jane'}}
