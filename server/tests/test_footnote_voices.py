"""Footnote voices: identify_voice, name_voice and list_voices on /mcp/voices, through OAuth and the real voice store.

The must-nevers: another account's prints are never read or matched; no tool returns a print or audio; the tools are
not on the ordinary connector and do not answer a token whose connection was not switched on.
"""
import json
import math
import uuid

import pytest
from starlette.testclient import TestClient

from apple_fakes import bearer
from processing_helpers import harness as processing_harness
from recap_server import db, footnote_voices as fv, mirror, tokens
from recap_server.processing import store as stores
from recap_server.processing import voice_quality as vq
from recap_server.processing import voices
from test_mirror import conversation
from urllib.parse import parse_qs, urlsplit

from apple_fakes import sign_in
from test_oauth import ISSUER, WEB_ID, Inputs, authorized, begin, exchange, registered, rpc

LIBRARY = str(uuid.uuid4())
PEOPLE = [{'id': '12', 'name': 'Jane', 'aliases': []}, {'id': '13', 'name': 'Bob', 'aliases': []},
          {'id': '14', 'name': 'Ivy', 'aliases': []}]


def vector(axis, toward=None, cosine=1.0):
    v = [0.0] * 256
    v[axis] = cosine
    if toward is not None:
        v[toward] = math.sqrt(1 - cosine * cosine)
    return v


def document(v, *, person='12', kind='person', is_self=False, revision=1):
    center = vq.normalized(v)
    doc = {'library_id': LIBRARY, 'revision': revision, 'kind': kind,
           'centroid': vq.encode_b64(center), 'centroid_f32': vq.encode_f32_b64(center), 'negatives': [],
           'samples': [{'sample_key': '1', 'kind': 'tagged', 'weight': 10.0, 'embedding': vq.encode_b64(center),
                        'created_at': 1, 'turn': None, 'enrollment': None}], 'rejected_turns': []}
    if kind == 'person':
        doc['person_key'] = person
    if is_self:
        doc['is_self'] = True
    return doc


@pytest.fixture
def h(tmp_path):
    harness = processing_harness(tmp_path, oauth_issuer=ISSUER, apple_web_services_id=WEB_ID)
    harness.vault = stores.vault(harness.config)
    return harness


@pytest.fixture
def client(h):
    with TestClient(h.app, base_url=ISSUER) as c:
        yield c


def other_authorized(client, h, sub):
    """`authorized` for a second Apple user: a second Recap account."""
    registration = registered(client)
    account = sign_in(client, h, sub=sub)
    response = begin(client, registration)
    fields = Inputs(response.text).values
    fields.update(identityToken=h.apple.token(fields['nonce'], aud=WEB_ID, sub=sub), appleState=fields['transaction'])
    assert client.post('/oauth/authorize', data=fields).status_code == 200
    response = client.post('/oauth/authorize', data={'transaction': fields['transaction'], 'action': 'allow'},
                           follow_redirects=False)
    return account, registration, parse_qs(urlsplit(response.headers['location']).query)['code'][0]


class Connected:
    def __init__(self, h, client, people=PEOPLE, sub=None):
        self.h, self.client = h, client
        account, registration, code = authorized(client, h) if sub is None else other_authorized(client, h, sub)
        self.token = exchange(client, registration, code).json()['access_token']
        self.session = account['token']
        self.connection, self.account_id = h.rows('SELECT connection_id, account_id FROM oauth_token WHERE token_hash = ?',
                                                  (tokens.hash_token(self.token),))[0]
        uploaded = client.put('/v1/mirror/conversations/c1', headers=bearer(account['token']),
                              json=conversation(people=people))
        assert uploaded.status_code == 204, uploaded.text

    def grant(self, on=True):
        with db.transaction(self.h.config.database_path) as conn:
            conn.execute('UPDATE oauth_connection SET voice_access = ? WHERE id = ?', (1 if on else 0, self.connection))

    def profile(self, key, doc):
        with db.transaction(self.h.config.database_path) as conn:
            voices.put_profile(conn, self.h.vault, self.account_id, voices.payload(json.dumps(doc).encode(), key),
                               now_ms=self.h.clock.now_ms())

    def call(self, name, args, path=fv.PATH):
        response = self.client.post(path, headers={**bearer(self.token), 'Accept': 'application/json, text/event-stream',
                                                   'Mcp-Protocol-Version': '2025-06-18'},
                                    json={'jsonrpc': '2.0', 'id': 1, 'method': 'tools/call',
                                          'params': {'name': name, 'arguments': args}})
        return response

    def ok(self, name, args):
        response = self.call(name, args)
        assert response.status_code == 200, response.text
        result = response.json()['result']
        assert not result.get('isError'), result
        return result['structuredContent']

    def error(self, name, args):
        response = self.call(name, args)
        assert response.status_code == 200, response.text
        result = response.json()['result']
        assert result.get('isError'), result
        return result['content'][0]['text']


    def phone(self, method, path, **kwargs):
        return self.client.request(method, '/v1/processing/footnote-people' + path,
                                   headers={**bearer(self.session), 'X-Recap-Processing-Api': '1'}, **kwargs)

    def offered(self, linked=False):
        response = self.phone('GET', '')
        assert response.status_code == 200, response.text
        return [p for p in response.json()['people'] if p.pop('linked') == linked]

    def links(self, links, dropped=()):
        """`links` is `{voice_id: (person_key, name)}`, the phone's whole set; `dropped`, what it let go."""
        body = {'links': [{'voice_id': v, 'person_key': p, 'name': n} for v, (p, n) in links.items()],
                'dropped': list(dropped)}
        response = self.phone('PUT', '/links', json=body)
        assert response.status_code == 200, response.text
        return response.json()['unknown']


def identify(c, v, op, seconds=10.0, **extra):
    return c.ok('identify_voice', {'embedding': v, 'model': fv.MODEL, 'seconds_of_audio': seconds,
                                   'operation_id': op, **extra})


@pytest.fixture
def c(h, client):
    connected = Connected(h, client)
    connected.grant()
    connected.profile('1', document(vector(0), person='12', is_self=True))
    connected.profile('2', document(vector(1), person='13'))
    return connected


def test_a_clear_match_is_known_with_the_mirrored_name_and_the_owner_flag(c):
    answer = identify(c, vector(0, 5, 0.95), 'op-1')
    assert answer == {'status': 'known', 'person_id': '12', 'voice_id': None, 'name': 'Jane', 'is_owner': True,
                      'pending_until': None, 'candidates': []}
    assert identify(c, vector(1, 5, 0.9), 'op-2')['name'] == 'Bob'


def test_a_near_miss_is_unclear_with_candidates_and_saves_nothing(c):
    answer = identify(c, vector(0, 5, 0.5), 'op-1')
    assert answer['status'] == 'unclear' and answer['name'] is None and answer['voice_id'] is None
    assert answer['candidates'] == [{'person_id': '12', 'voice_id': None, 'name': 'Jane', 'closeness': 'possible'}]
    assert c.h.rows('SELECT * FROM footnote_voice') == []


def test_two_people_too_close_together_name_nobody(c):
    between = vq.normalized([a + b for a, b in zip(vector(0), vector(1))])
    answer = identify(c, between, 'op-1')
    assert answer['status'] == 'unclear'
    assert {x['name'] for x in answer['candidates']} == {'Jane', 'Bob'}
    assert all(x['closeness'] == 'close' for x in answer['candidates'])


def test_candidates_switch_off(c, monkeypatch):
    monkeypatch.setattr(fv, 'CANDIDATES', False)
    assert identify(c, vector(0, 5, 0.5), 'op-1')['candidates'] == []


def test_a_stranger_is_pending_for_a_day_and_never_matched_until_named(c):
    first = identify(c, vector(9), 'op-1')
    assert first['status'] == 'new' and first['voice_id'].startswith('fv_') and first['pending_until']
    again = identify(c, vector(9), 'op-2')
    assert again['status'] == 'new' and again['voice_id'] != first['voice_id'], 'a pending voice is not remembered'
    with db.transaction(c.h.config.database_path) as conn:  # a day later (the token would lapse with the clock)
        conn.execute('UPDATE footnote_voice SET created_at = created_at - ?', (fv.PENDING_MS,))
    message = c.error('name_voice', {'voice_id': first['voice_id'], 'name': 'Waiter', 'operation_id': 'n-1'})
    assert 'expired' in message


def test_too_little_speech_is_unclear_and_saves_nothing(c):
    assert identify(c, vector(9), 'op-1', seconds=5.0)['status'] == 'unclear'
    assert identify(c, vector(0), 'op-2', seconds=1.5)['status'] == 'unclear'
    assert c.h.rows('SELECT * FROM footnote_voice') == []


def test_naming_a_new_voice_makes_it_known_next_time_and_never_touches_pendant_prints(c):
    before = c.h.rows('SELECT body FROM processing_voice_profile ORDER BY profile_key')
    new = identify(c, vector(9), 'op-1')
    named = c.ok('name_voice', {'voice_id': new['voice_id'], 'name': 'Sam', 'operation_id': 'n-1'})
    assert named == {'voice_id': new['voice_id'], 'person_id': None, 'name': 'Sam', 'is_owner': False}
    later = identify(c, vector(9, 5, 0.97), 'op-2')
    assert (later['status'], later['name'], later['voice_id']) == ('known', 'Sam', new['voice_id'])
    assert c.h.rows('SELECT body FROM processing_voice_profile ORDER BY profile_key') == before


def test_attaching_to_a_person_recap_has_sits_beside_the_pendant_print(c):
    new = identify(c, vector(9), 'op-1')
    named = c.ok('name_voice', {'voice_id': new['voice_id'], 'person_id': '14', 'operation_id': 'n-1'})
    assert named['name'] == 'Ivy'
    later = identify(c, vector(9, 5, 0.97), 'op-2')
    assert (later['status'], later['person_id'], later['name']) == ('known', '14', 'Ivy')
    assert identify(c, vector(0, 5, 0.95), 'op-3')['name'] == 'Jane', 'the pendant print still answers for Jane'


def test_a_picked_suggestion_can_be_named_from_the_print(c):
    named = c.ok('name_voice', {'embedding': vector(0, 7, 0.5), 'model': fv.MODEL, 'seconds_of_audio': 9.0,
                                'person_id': '12', 'operation_id': 'n-1'})
    assert (named['person_id'], named['name'], named['is_owner']) == ('12', 'Jane', True)
    assert 'at least 8' in c.error('name_voice', {'embedding': vector(3), 'model': fv.MODEL, 'seconds_of_audio': 4.0,
                                                  'name': 'X', 'operation_id': 'n-2'})


def test_remembered_unnamed_voices_expire_but_named_ones_do_not(c):
    kept = identify(c, vector(9), 'op-1', remember=True)
    stranger = identify(c, vector(8), 'op-2', remember=True)
    assert identify(c, vector(9, 5, 0.97), 'op-3')['voice_id'] == kept['voice_id']
    c.ok('name_voice', {'voice_id': kept['voice_id'], 'name': 'Sam', 'operation_id': 'n-1'})
    with db.transaction(c.h.config.database_path) as conn:
        fv.sweep(conn, c.h.clock.now_ms() + fv.UNNAMED_MS)
    assert {r[0] for r in c.h.rows('SELECT id FROM footnote_voice')} == {kept['voice_id']}
    assert stranger['voice_id'] != kept['voice_id']
    assert c.h.rows('SELECT count(*) FROM processing_voice_profile')[0][0] == 2, 'sweeping never removes a pendant print'


def test_the_same_operation_gives_the_same_answer_and_a_new_one_can_change_it(c):
    first = identify(c, vector(9), 'op-1', seconds=5.0)
    assert identify(c, vector(9), 'op-1', seconds=5.0) == first
    assert 'different request' in c.error('identify_voice', {'embedding': vector(9), 'model': fv.MODEL,
                                                             'seconds_of_audio': 20.0, 'operation_id': 'op-1'})
    assert identify(c, vector(9), 'op-2', seconds=20.0)['status'] == 'new'


def test_list_voices_has_people_with_a_voice_owner_first_and_no_prints(c):
    new = identify(c, vector(9), 'op-1')
    c.ok('name_voice', {'voice_id': new['voice_id'], 'name': 'Sam', 'operation_id': 'n-1'})
    listed = c.ok('list_voices', {})['voices']
    assert [(v['name'], v['is_owner']) for v in listed] == [('Jane', True), ('Bob', False), ('Sam', False)]
    assert listed[0]['conversations'] == 1 and listed[2]['footnote_matches'] == 0
    assert set(listed[0]) == {'person_id', 'voice_id', 'name', 'is_owner', 'conversations', 'footnote_matches',
                              'last_heard_at'}


def test_no_answer_carries_a_print_or_audio(c):
    texts = [json.dumps(identify(c, vector(0, 5, 0.95), 'op-1')), json.dumps(identify(c, vector(9), 'op-2')),
             json.dumps(c.ok('list_voices', {}))]
    for text in texts:
        for word in ('embedding', 'centroid', 'audio', 'print', 'vector', 'seal'):
            assert word not in text
        assert max(len(json.dumps(v)) for v in json.loads(text).values()) < 2000


def test_the_tools_are_not_on_the_ordinary_connector_and_footnotes_token_reads_nothing_else(c):
    c.grant(False)
    listed = rpc(c.client, c.token, 'tools/list', {}).json()['result']['tools']
    assert {'search', 'get_person'} <= {t['name'] for t in listed}
    assert not {'identify_voice', 'name_voice', 'list_voices'} & {t['name'] for t in listed}
    response = rpc(c.client, c.token, 'tools/call', {'name': 'identify_voice', 'arguments': {}})
    assert response.json()['result'].get('isError') or 'error' in response.json()
    c.grant(True)  # Switched on, the connection is Footnote's: the ordinary connector refuses it.
    assert rpc(c.client, c.token, 'tools/list', {}).status_code == 401
    assert rpc(c.client, c.token, 'tools/call', {'name': 'search', 'arguments': {'query': 'x'}}).status_code == 401


def test_a_connection_not_switched_on_is_refused(c):
    c.grant(False)
    assert c.call('list_voices', {}).status_code == 401
    c.grant(True)
    assert c.call('list_voices', {}).status_code == 200


def test_another_accounts_prints_are_never_read_or_matched(h, client, c):
    other = Connected(h, client, people=[{'id': '12', 'name': 'Mallory', 'aliases': []}], sub='other-apple-user')
    other.grant()
    assert other.account_id != c.account_id
    # The other account has no prints: Jane's voice is a stranger there, and Jane's name never appears.
    answer = identify(other, vector(0, 5, 0.95), 'op-1')
    assert answer['status'] == 'new' and answer['person_id'] is None and answer['candidates'] == []
    assert other.ok('list_voices', {})['voices'] == []
    # A voice named in one account is not known in the other, even with the same operation id.
    new = identify(c, vector(9), 'op-x')
    c.ok('name_voice', {'voice_id': new['voice_id'], 'name': 'Sam', 'operation_id': 'n-1'})
    assert 'expired or is unknown' in other.error('name_voice', {'voice_id': new['voice_id'], 'name': 'Eve',
                                                                 'operation_id': 'n-1'})
    assert identify(other, vector(9), 'op-x')['name'] is None


def test_a_wrong_model_or_a_bad_embedding_is_refused(c):
    assert 'model must be' in c.error('identify_voice', {'embedding': vector(0), 'model': 'other',
                                                         'seconds_of_audio': 9.0, 'operation_id': 'o'})
    assert 'all zeros' in c.error('identify_voice', {'embedding': [0.0] * 256, 'model': fv.MODEL,
                                                     'seconds_of_audio': 9.0, 'operation_id': 'o'})
    assert c.call('identify_voice', {'embedding': [1.0] * 10, 'model': fv.MODEL, 'seconds_of_audio': 9.0,
                                     'operation_id': 'o'}).json()['result']['isError']


def test_calls_are_rate_limited_per_connection(c, monkeypatch):
    c.h.app.state.context.voice_limiter.calls = 2
    assert c.call('list_voices', {}).json()['result'].get('isError') is not True
    c.call('list_voices', {})
    assert 'Too many' in c.error('list_voices', {})


def test_a_person_the_mirror_does_not_carry_still_competes_but_is_never_named(c):
    c.profile('3', document(vector(0, 2, 0.7), person='99'))  # Carol: a pendant print, no mirrored person
    carol = vq.normalized(vector(0, 2, 0.7))
    answer = identify(c, carol, 'op-1')
    assert answer['status'] == 'unclear' and answer['name'] is None
    assert 'Carol' not in json.dumps(answer) and all(x['person_id'] != '99' for x in answer['candidates'])


def test_huge_numbers_are_refused_cleanly(c):
    assert 'finite' in c.error('identify_voice', {'embedding': [1.5e19, 1.5e19] + [0.0] * 254, 'model': fv.MODEL,
                                                  'seconds_of_audio': 9.0, 'operation_id': 'o'})


def test_the_switch_command_lists_and_grants(c, monkeypatch, capsys):
    monkeypatch.setenv('RECAP_DATA_DIR', str(c.h.config.data_dir))
    monkeypatch.setattr('recap_server.config.Config.from_env', classmethod(lambda cls, env=None: c.h.config))
    c.grant(False)
    assert fv.main(['list']) == 0
    assert 'voice_access=0' in capsys.readouterr().out
    assert fv.main(['grant', c.connection]) == 0
    assert c.h.rows('SELECT voice_access FROM oauth_connection WHERE id = ?', (c.connection,))[0][0] == 1
    assert fv.main(['revoke', 'nope']) == 1


# -- The phone's side: Footnote-named people in People ---------------------------------------------------------------

def named_sam(c):
    new = identify(c, vector(9), 'op-1')
    c.ok('name_voice', {'voice_id': new['voice_id'], 'name': 'Sam', 'operation_id': 'n-1'})
    return new['voice_id']


def test_the_phone_is_offered_a_named_voice_once_and_keeps_naming_it(c):
    sam = named_sam(c)
    attached = identify(c, vector(8), 'op-2')
    c.ok('name_voice', {'voice_id': attached['voice_id'], 'person_id': '14', 'operation_id': 'n-2'})
    assert sorted(c.offered(), key=lambda p: p['name']) == [
        {'voice_id': attached['voice_id'], 'name': 'Ivy', 'person_key': '14'},
        {'voice_id': sam, 'name': 'Sam', 'person_key': None}]
    assert identify(c, vector(7), 'op-3', remember=True)['status'] == 'new'
    assert len(c.offered()) == 2, 'an unnamed voice is never offered'
    assert c.links({sam: ('57', 'Sam'), attached['voice_id']: ('14', 'Ivy')}) == []
    assert c.offered() == []
    assert sorted(c.offered(linked=True), key=lambda p: p['name']) == [
        {'voice_id': attached['voice_id'], 'name': 'Ivy', 'person_key': '14'},
        {'voice_id': sam, 'name': 'Sam', 'person_key': '57'}], 'what the phone holds, for a phone that lost it'
    later = identify(c, vector(9, 5, 0.97), 'op-4')
    assert (later['status'], later['name'], later['voice_id']) == ('known', 'Sam', sam), \
        'a person with no conversations is not in the mirror yet; the voice keeps its name'


def test_a_voice_the_phone_lets_go_is_never_named_listed_or_offered_until_undo(c):
    sam = named_sam(c)
    c.links({sam: ('57', 'Sam')})
    assert c.links({}, dropped=[sam]) == []
    assert identify(c, vector(9, 5, 0.97), 'op-2')['name'] is None
    assert 'Sam' not in {v['name'] for v in c.ok('list_voices', {})['voices']}
    assert c.offered() == [] and c.offered(linked=True) == []
    assert 'expired or is unknown' in c.error('name_voice', {'voice_id': sam, 'name': 'Sam', 'operation_id': 'n-2'})
    c.links({sam: ('57', 'Sam')})  # Undo on the phone brings the person back
    assert identify(c, vector(9, 5, 0.97), 'op-3')['name'] == 'Sam'


def test_a_reused_person_id_never_inherits_a_dropped_voice(c):
    attached = identify(c, vector(9), 'op-1')
    c.ok('name_voice', {'voice_id': attached['voice_id'], 'person_id': '13', 'operation_id': 'n-1'})
    c.links({attached['voice_id']: ('13', 'Bob')})
    c.links({}, dropped=[attached['voice_id']])  # Bob deleted on the phone; id 13 may be given to someone else later
    assert c.h.rows('SELECT person_key, phone FROM footnote_voice') == [(None, 'dropped')]
    assert identify(c, vector(9, 5, 0.97), 'op-2')['person_id'] is None


def test_dropped_voices_are_swept_after_30_days_and_kept_ones_never(c):
    sam = named_sam(c)
    kept = identify(c, vector(8), 'op-2')
    c.ok('name_voice', {'voice_id': kept['voice_id'], 'name': 'Ann', 'operation_id': 'n-2'})
    c.links({sam: ('57', 'Sam'), kept['voice_id']: ('58', 'Ann')})
    c.links({kept['voice_id']: ('58', 'Ann')}, dropped=[sam])
    with db.transaction(c.h.config.database_path) as conn:
        fv.sweep(conn, c.h.clock.now_ms() + fv.UNNAMED_MS - 1)
    assert len(c.h.rows('SELECT id FROM footnote_voice')) == 2
    with db.transaction(c.h.config.database_path) as conn:
        fv.sweep(conn, c.h.clock.now_ms() + fv.UNNAMED_MS)
    assert {r[0] for r in c.h.rows('SELECT id FROM footnote_voice')} == {kept['voice_id']}


def test_the_phone_routes_are_for_this_account_only_and_check_their_input(c, h, client):
    sam = named_sam(c)
    other = Connected(h, client, sub='other-apple-user')
    assert other.offered() == []
    assert other.links({sam: ('1', 'Sam')}) == [sam], 'another account cannot link this account\'s voice'
    assert other.links({}, dropped=[sam]) == []
    assert c.offered()[0]['voice_id'] == sam
    good = {'voice_id': sam, 'person_key': '1', 'name': 'Sam'}
    for bad in ({'links': [{**good, 'voice_id': 'x'}], 'dropped': []}, {'links': [{**good, 'person_key': 'a'}], 'dropped': []},
                {'links': [{**good, 'person_key': '14\n'}], 'dropped': []}, {'links': [{**good, 'name': ' '}], 'dropped': []},
                {'links': [{**good, 'extra': 1}], 'dropped': []}, {'links': [good], 'dropped': [sam]},
                {'links': [good, good], 'dropped': []}, {'links': [], 'dropped': ['x']},
                {'links': 'no', 'dropped': []}, {'links': []}, {'links': [], 'dropped': [], 'more': 1}, {}):
        assert c.phone('PUT', '/links', json=bad).status_code == 422, bad
    assert c.phone('PUT', '/links', content=b'[' * 5000).status_code == 422
    assert c.h.rows('SELECT phone FROM footnote_voice') == [('new',)]
    assert client.get('/v1/processing/footnote-people').status_code == 401
    assert client.put('/v1/processing/footnote-people/links', content=b'nonsense').status_code == 401, 'signed in first'
    assert c.client.get('/v1/processing/footnote-people', headers=bearer(c.session)).status_code == 422


def remirror(c, people):
    response = c.client.put('/v1/mirror/conversations/c1', headers=bearer(c.session), json=conversation(people=people))
    assert response.status_code == 204, response.text


def test_footnotes_pick_never_names_someone_else_who_got_a_reused_id(c):
    """Before the phone takes a voice, the server holds only Footnote's pick: id 13 was Bob, deleted on the phone, and
    the id went to Carl. The voice must not be named Carl."""
    attached = identify(c, vector(9), 'op-1')
    c.ok('name_voice', {'voice_id': attached['voice_id'], 'person_id': '13', 'operation_id': 'n-1'})
    remirror(c, [{'id': '12', 'name': 'Jane', 'aliases': []}, {'id': '13', 'name': 'Carl', 'aliases': []}])
    answer = identify(c, vector(9, 5, 0.97), 'op-2')
    assert (answer['status'], answer['person_id'], answer['name']) == ('unclear', None, None)
    carl = [v for v in c.ok('list_voices', {})['voices'] if v['person_id'] == '13']
    assert [(v['name'], v['footnote_matches']) for v in carl] == [('Carl', 0)]


def test_footnotes_pick_gives_no_name_once_the_person_is_gone_and_keeps_one_through_a_rename(c):
    gone = identify(c, vector(9), 'op-1')
    c.ok('name_voice', {'voice_id': gone['voice_id'], 'person_id': '14', 'operation_id': 'n-1'})
    renamed = identify(c, vector(8), 'op-2')
    c.ok('name_voice', {'voice_id': renamed['voice_id'], 'person_id': '12', 'operation_id': 'n-2'})
    remirror(c, [{'id': '12', 'name': 'Janet', 'aliases': ['Jane']}, {'id': '13', 'name': 'Bob', 'aliases': []}])
    assert identify(c, vector(9, 5, 0.97), 'op-3')['name'] is None, 'Ivy was deleted: no name'
    assert identify(c, vector(8, 5, 0.97), 'op-4')['name'] == 'Janet', 'a rename keeps the old name as an alias'


def test_a_link_from_before_a_merge_never_names_whoever_gets_the_id_next(c):
    sam = named_sam(c)
    c.links({sam: ('13', 'Sam')})  # the phone linked Sam to 13 (Bob, who goes by Sam too)
    remirror(c, [{'id': '12', 'name': 'Jane', 'aliases': []}, {'id': '13', 'name': 'Bob', 'aliases': ['Sam']}])
    assert identify(c, vector(9, 5, 0.97), 'op-2')['person_id'] == '13'
    # Merged away on the phone, not reported yet; 13 is now Carl.
    remirror(c, [{'id': '12', 'name': 'Jane', 'aliases': []}, {'id': '13', 'name': 'Carl', 'aliases': []}])
    answer = identify(c, vector(9, 5, 0.97), 'op-3')
    assert (answer['person_id'], answer['name']) == (None, None)


def test_naming_a_voice_the_phone_holds_leaves_it_with_recap(c):
    sam = named_sam(c)
    c.links({sam: ('57', 'Sam')})
    named = c.ok('name_voice', {'voice_id': sam, 'person_id': '14', 'operation_id': 'n-2'})
    assert (named['person_id'], named['name']) == (None, 'Sam')
    assert c.offered() == [], 'not offered again: the phone keeps it'
    assert c.h.rows('SELECT person_key, phone FROM footnote_voice') == [('57', 'linked')]


def test_a_new_or_restored_phone_never_drops_what_it_does_not_hold(c):
    """A restore from an older snapshot, or a new phone, sends a set without a voice it never held: the voice stays
    with its person and is offered back to the phone; only an explicit drop lets it go."""
    sam = named_sam(c)
    ann = identify(c, vector(8), 'op-2')
    c.ok('name_voice', {'voice_id': ann['voice_id'], 'name': 'Ann', 'operation_id': 'n-2'})
    c.links({sam: ('57', 'Sam'), ann['voice_id']: ('58', 'Ann')})
    c.links({sam: ('57', 'Sam')})  # restored without Ann's link
    assert identify(c, vector(8, 5, 0.97), 'op-3')['name'] == 'Ann'
    assert {p['voice_id'] for p in c.offered(linked=True)} == {sam, ann['voice_id']}


def test_a_linked_voice_answers_by_the_name_the_phone_sends_and_one_person_is_one_voice(c):
    """Renames and merges on the phone reach the server with the link: two voices of one person (not in the mirror)
    answer together under the phone's current name, never against each other."""
    sam = named_sam(c)
    other = identify(c, vector(9, 5, 0.97), 'op-2', remember=True)
    assert other['status'] == 'known', 'close to Sam already'
    second = c.ok('name_voice', {'embedding': vector(9, 6, 0.95), 'model': fv.MODEL, 'seconds_of_audio': 10.0,
                                 'name': 'Sammy', 'operation_id': 'n-2'})
    c.links({sam: ('57', 'Samuel'), second['voice_id']: ('57', 'Samuel')})
    answer = identify(c, vector(9, 5, 0.97), 'op-3')
    assert (answer['status'], answer['name']) == ('known', 'Samuel')
    assert [v['name'] for v in c.ok('list_voices', {})['voices'] if v['name'].startswith('Sam')] == ['Samuel']
    # Mirror ahead of the phone's links: 57 now belongs to Carl. The voice the phone called Samuel is not Carl.
    remirror(c, [{'id': '57', 'name': 'Carl', 'aliases': []}])
    assert identify(c, vector(9, 5, 0.97), 'op-4')['name'] is None


def test_the_light_mirror_read_matches_the_full_snapshot(c):
    """`_mirror_view` reads only people, profiles and conversation links; it must agree with the mirror's own read."""
    remirror(c, [{'id': '12', 'name': 'Janet', 'aliases': ['Jane']}, {'id': '13', 'name': 'Bob', 'aliases': []}])
    m = mirror.Mirror(c.h.config, c.account_id)
    full = fv.People(p for p in m.list_people() if p.get('kind', 'person') == 'person')
    with m._snapshot() as conn:
        rows = m._rows(conn, 'SELECT l.person_id AS id, count(*) AS n, max(c.started_at) AS last FROM '
                             'conversation_people l JOIN conversations c ON c.id = l.conversation_id GROUP BY l.person_id')
    people, recap = fv._mirror_view(c.h.config, c.account_id, counts=True)
    assert (dict(people), people.names) == (dict(full), full.names)
    assert recap == {str(r['id']): (r['n'], r['last']) for r in rows} and recap
