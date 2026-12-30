"""SHR1: family invites, shared recaps and their audio, through the real routes and SQLite."""
import pytest

from conftest import Harness
from recap_server import db, sharing
from recap_server.config import DAY_MS
from test_mirror import conversation, upload
from test_mirror_audio import complete, wav

DOCUMENT = {'title': 'Deck plans', 'startedAt': 1768006800000, 'endedAt': 1768008600000, 'timeKnown': True,
            'gist': 'Footings go in Friday.',
            'sections': [{'title': 'Key points', 'points': [{'text': 'Order lumber', 'subpoints': []}]}]}
TRANSCRIPT = [{'speaker': 'Dan', 'text': 'Footings Friday.', 'startMs': 0}]


class Woken:
    """The accounts woken so far. A route adopts each wake-up as a supervisor task that runs after the response, on
    the client's event loop, and the push itself runs on a worker thread; so every read first waits for the
    supervisor to finish, or a test would race the push it checks."""

    def __init__(self, client, supervisor):
        self._client, self._supervisor, self._calls = client, supervisor, []

    def append(self, account_id):
        self._calls.append(account_id)

    def _settled(self):
        assert self._client.portal.call(self._supervisor.drain, 5) == 0, 'a wake-up never finished'
        return self._calls

    def __len__(self):
        return len(self._settled())

    def __getitem__(self, index):
        return self._settled()[index]

    def __eq__(self, other):
        return self._settled() == other

    def __repr__(self):
        return repr(self._calls)


@pytest.fixture
def woken(harness, client):
    calls = Woken(client, harness.app.state.context.supervisor)
    harness.app.state.context.push_notify = calls.append
    return calls


def family(client, owner, other, owner_name='Marcus', other_name='Nora'):
    response = client.post('/v1/family/invites', headers=owner.headers, json={'name': owner_name})
    assert response.status_code == 200, response.text
    code = response.json()['code']
    response = client.post('/v1/family/join', headers=other.headers,
                           json={'code': code[:4].lower() + '-' + code[4:], 'name': other_name})
    assert response.status_code == 200, response.text
    assert response.json()['member']['name'] == owner_name
    members = client.get('/v1/family', headers=owner.headers).json()['members']
    assert [m['name'] for m in members] == [other_name]
    return members[0]['id']


def share(client, owner, members, cid='42', **body):
    payload = {'members': members, 'document': DOCUMENT, **body} if members else {'members': []}
    return client.put('/v1/shares/' + cid, headers=owner.headers, json=payload)


def test_invite_join_share_update_and_stop(harness, client, woken):
    owner, partner = harness.account(), harness.account()
    member = family(client, owner, partner)
    assert woken == [owner.account_id]
    assert client.get('/v1/family', headers=partner.headers).json()['members'][0]['name'] == 'Marcus'

    response = share(client, owner, [member])
    assert response.status_code == 200, response.text
    assert response.json() == {'conversationId': '42', 'members': [member], 'transcript': False, 'audio': False}
    assert woken[-1] == partner.account_id
    shared = client.get('/v1/shared', headers=partner.headers).json()['shared']
    assert len(shared) == 1 and shared[0]['from'] == 'Marcus'
    assert shared[0]['document'] == DOCUMENT and shared[0]['transcript'] is None and shared[0]['audio'] is False
    # The owner's own view; the recipient sees nothing outgoing.
    assert client.get('/v1/shares', headers=owner.headers).json()['shares'][0]['members'] == [member]
    assert client.get('/v1/shares', headers=partner.headers).json() == {'shares': []}
    assert client.get('/v1/shared', headers=owner.headers).json() == {'shared': []}

    # The same content again wakes nobody; a Redo's new text does.
    count = len(woken)
    assert share(client, owner, [member]).status_code == 200 and len(woken) == count
    harness.clock.advance(1000)
    changed = {**DOCUMENT, 'gist': 'Footings moved to Monday.'}
    assert client.put('/v1/shares/42', headers=owner.headers,
                      json={'members': [member], 'document': changed, 'transcript': TRANSCRIPT}).status_code == 200
    assert len(woken) == count + 1
    shared = client.get('/v1/shared', headers=partner.headers).json()['shared'][0]
    assert shared['document']['gist'] == 'Footings moved to Monday.' and shared['transcript'] == TRANSCRIPT
    assert shared['updatedAt'] > shared['sharedAt']

    assert share(client, owner, []).status_code == 200
    assert client.get('/v1/shared', headers=partner.headers).json() == {'shared': []}
    assert woken[-1] == partner.account_id


def test_content_is_encrypted_at_rest(harness, client, woken):
    owner, partner = harness.account(), harness.account()
    member = family(client, owner, partner)
    share(client, owner, [member], transcript=TRANSCRIPT)
    (document, transcript), = harness.rows('SELECT document, transcript FROM recap_share')
    assert b'Deck plans' not in document and b'Footings' not in transcript


def test_invites_are_one_time_expire_and_refuse_your_own(harness, client, woken):
    owner, partner, stranger = harness.account(), harness.account(), harness.account()
    code = client.post('/v1/family/invites', headers=owner.headers, json={'name': 'Marcus'}).json()['code']
    assert set(code) <= set(sharing.ALPHABET) and len(code) == 8
    response = client.post('/v1/family/join', headers=owner.headers, json={'code': code, 'name': 'Me'})
    assert response.status_code == 409 and response.json() == {'error': 'own-invite'}
    assert client.post('/v1/family/join', headers=partner.headers, json={'code': code, 'name': 'N'}).status_code == 200
    response = client.post('/v1/family/join', headers=stranger.headers, json={'code': code, 'name': 'X'})
    assert response.status_code == 404 and response.json() == {'error': 'invite-not-found'}

    code = client.post('/v1/family/invites', headers=owner.headers, json={'name': 'Marcus'}).json()['code']
    harness.clock.advance(DAY_MS)
    assert client.post('/v1/family/join', headers=stranger.headers, json={'code': code, 'name': 'X'}).status_code == 404
    for bad in ('short', 'IIIIOOOO', 7):
        assert client.post('/v1/family/join', headers=stranger.headers,
                           json={'code': bad, 'name': 'X'}).status_code == 422
    for name in ('', '   ', 'x' * 61, None):
        assert client.post('/v1/family/invites', headers=owner.headers, json={'name': name}).status_code == 422


def test_joining_again_keeps_one_link_and_its_shares(harness, client, woken):
    owner, partner = harness.account(), harness.account()
    member = family(client, owner, partner)
    share(client, owner, [member])
    again = family(client, owner, partner, other_name='Nori')
    assert again == member
    assert len(client.get('/v1/shared', headers=partner.headers).json()['shared']) == 1


def test_a_document_the_app_cannot_read_is_refused(harness, client, woken):
    owner, partner = harness.account(), harness.account()
    member = family(client, owner, partner)
    for broken in ({'title': 'x', 'startedAt': 1},
                   {**DOCUMENT, 'timeKnown': 1},
                   {**DOCUMENT, 'sections': [{'title': 'K', 'points': [{'text': 'a'}]}]},
                   {**DOCUMENT, 'sections': [{'title': 'K', 'points': [{'text': 'a', 'subpoints': [3]}]}]},
                   {**DOCUMENT, 'gist': 5}):
        response = share(client, owner, [member], cid='7', document=broken)
        assert response.status_code == 422, broken
    far = [{'speaker': 'Dan', 'text': 'x', 'startMs': 9223372036854775807}]
    assert share(client, owner, [member], cid='7', transcript=far).status_code == 422


def test_only_family_can_be_shared_with(harness, client, woken):
    owner, partner, stranger = harness.account(), harness.account(), harness.account()
    member = family(client, owner, partner)
    other = family(client, stranger, partner, owner_name='Stranger')
    # A link the owner is not part of is not one of theirs to share with.
    assert share(client, owner, [other]).status_code == 422
    assert share(client, owner, [member, member]).status_code == 422
    assert client.put('/v1/shares/42', headers=owner.headers, json={'members': [member]}).status_code == 422
    assert client.put('/v1/shares/not-a-number', headers=owner.headers, json={'members': []}).status_code == 404
    bad = {**DOCUMENT, 'title': ''}
    assert client.put('/v1/shares/42', headers=owner.headers, json={'members': [member], 'document': bad}).status_code == 422
    assert client.put('/v1/shares/42', headers=owner.headers,
                      json={'members': [member], 'document': DOCUMENT, 'transcript': [{'text': 1}]}).status_code == 422


def test_removing_family_removes_shares_both_ways(harness, client, woken):
    owner, partner = harness.account(), harness.account()
    member = family(client, owner, partner)
    share(client, owner, [member])
    partner_member = client.get('/v1/family', headers=partner.headers).json()['members'][0]['id']
    assert client.put('/v1/shares/7', headers=partner.headers,
                      json={'members': [partner_member], 'document': DOCUMENT}).status_code == 200
    assert client.delete('/v1/family/' + member, headers=partner.headers).status_code == 204
    assert woken[-1] == owner.account_id
    assert harness.rows('SELECT count(*) FROM recap_share') == [(0,)]
    assert client.get('/v1/family', headers=owner.headers).json() == {'members': []}
    assert client.delete('/v1/family/' + member, headers=owner.headers).status_code == 404


def test_deleting_an_account_removes_its_links_and_shares(harness, client, woken):
    owner, partner, other = harness.account(), harness.account(), harness.account()
    share(client, owner, [family(client, owner, partner)])
    share(client, other, [family(client, other, partner, owner_name='Other')])
    with db.transaction(harness.config.database_path) as conn:
        conn.execute('DELETE FROM account WHERE id = ?', (owner.account_id,))
    assert harness.rows('SELECT count(*) FROM family_link') == [(1,)]
    assert [s['from'] for s in client.get('/v1/shared', headers=partner.headers).json()['shared']] == ['Other']


def test_audio_is_read_from_the_owners_mirror_only_when_included(harness, client, woken):
    owner, partner, stranger = harness.account(), harness.account(), harness.account()
    member = family(client, owner, partner)
    upload(client, owner, id='42')
    complete(client, owner.headers, path='/v1/mirror/conversations/42/audio')
    share(client, owner, [member])
    sid = client.get('/v1/shared', headers=partner.headers).json()['shared'][0]['id']
    # Not included: the recipient cannot reach it.
    assert client.get(f'/v1/shared/{sid}/audio', headers=partner.headers).status_code == 404
    share(client, owner, [member], audio=True)
    shared = client.get('/v1/shared', headers=partner.headers).json()['shared'][0]
    assert shared['audio'] is True
    manifest = client.get(f'/v1/shared/{sid}/audio', headers=partner.headers).json()
    assert manifest['contentType'] == 'audio/wav' and [s['index'] for s in manifest['segments']] == [0, 1, 2]
    response = client.get(f'/v1/shared/{sid}/audio/1', headers=partner.headers)
    assert response.status_code == 200 and response.content == wav(1)
    assert response.headers['cache-control'] == 'no-store'
    for person in (owner, stranger):
        assert client.get(f'/v1/shared/{sid}/audio/1', headers=person.headers).status_code == 404
    assert client.get(f'/v1/shared/{sid}/audio/9', headers=partner.headers).status_code == 404
    assert client.get(f'/v1/shared/{sid}/audio/x', headers=partner.headers).status_code == 404


def test_audio_not_offered_until_the_mirror_has_all_of_it(harness, client, woken):
    owner, partner = harness.account(), harness.account()
    member = family(client, owner, partner)
    share(client, owner, [member], audio=True)
    assert client.get('/v1/shared', headers=partner.headers).json()['shared'][0]['audio'] is False


def test_a_large_transcript_fits_the_mirror_body_cap(tmp_path):
    harness = Harness(tmp_path)
    client = harness.client()
    harness.app.state.context.push_notify = lambda account: None
    owner, partner = harness.account(), harness.account()
    member = family(client, owner, partner)
    lines = [{'speaker': 'Dan', 'text': 'x' * 400, 'startMs': i} for i in range(1000)]
    assert share(client, owner, [member], transcript=lines).status_code == 200


def test_a_new_name_reaches_every_link_and_wakes_family(harness, client, woken):
    owner, partner = harness.account(), harness.account()
    member = family(client, owner, partner)
    share(client, owner, [member])
    response = client.put('/v1/family/name', headers=owner.headers, json={'name': ' Mark '})
    assert response.status_code == 200 and response.json() == {'name': 'Mark'}
    assert woken[-1] == partner.account_id
    assert client.get('/v1/family', headers=partner.headers).json()['members'][0]['name'] == 'Mark'
    assert client.get('/v1/shared', headers=partner.headers).json()['shared'][0]['from'] == 'Mark'
    count = len(woken)
    assert client.put('/v1/family/name', headers=owner.headers, json={'name': 'Mark'}).status_code == 200
    assert len(woken) == count
    assert client.put('/v1/family/name', headers=owner.headers, json={'name': ''}).status_code == 422


def test_shared_storage_is_bounded_per_owner(harness, client, woken, monkeypatch):
    owner, partner = harness.account(), harness.account()
    member = family(client, owner, partner)
    monkeypatch.setattr(sharing, 'SHARE_QUOTA_ROWS', 2)
    assert share(client, owner, [member], cid='1').status_code == 200
    assert share(client, owner, [member], cid='2').status_code == 200
    response = share(client, owner, [member], cid='3')
    assert response.status_code == 507 and response.json() == {'error': 'quota'}
    # Updating one already shared still fits.
    assert client.put('/v1/shares/2', headers=owner.headers,
                      json={'members': [member], 'document': {**DOCUMENT, 'gist': 'new'}}).status_code == 200
    monkeypatch.setattr(sharing, 'SHARE_QUOTA_ROWS', 100)
    monkeypatch.setattr(sharing, 'SHARE_QUOTA_BYTES', 2000)
    assert share(client, owner, [member], cid='3', transcript=TRANSCRIPT * 20).status_code == 507


def test_a_low_disk_refuses_new_shares(harness, client, woken):
    owner, partner = harness.account(), harness.account()
    member = family(client, owner, partner)
    harness.disk.free = 0
    response = share(client, owner, [member])
    assert response.status_code == 507 and response.json() == {'error': 'disk-low'}


def test_deleting_the_conversation_stops_its_shares(harness, client, woken):
    """Audit 2: a conversation the owner deleted stops being shared with the mirror delete, not only when the phone's
    share sync next runs. A conversation that only leaves the mirror stays shared."""
    owner, partner = harness.account(), harness.account()
    member = family(client, owner, partner)
    for cid in ('42', '43'):
        upload(client, owner, cid, conversation(follow_ups=[], people=[], topics=[]))
        assert share(client, owner, [member], cid=cid).status_code == 200
    # Only out of the mirror (Recap in Claude off for it, or stale audio replaced): still shared.
    assert client.delete('/v1/mirror/conversations/43', headers=owner.headers).status_code == 204
    count = len(woken)
    assert client.delete('/v1/mirror/conversations/42', headers={**owner.headers, 'X-Recap-Deleted': '1'}).status_code == 204
    assert woken[count:] == [partner.account_id]
    assert [s['conversationId'] for s in client.get('/v1/shares', headers=owner.headers).json()['shares']] == ['43']
    assert len(client.get('/v1/shared', headers=partner.headers).json()['shared']) == 1


def test_a_temporary_payload_keeps_the_owners_choices(harness, client, woken):
    """Codex P2 on #249: while a recap is rewritten the phone sends no transcript lines, and audio may not be uploaded
    yet; the owner's choices stored for the share stay as they were."""
    owner, partner = harness.account(), harness.account()
    member = family(client, owner, partner)
    assert share(client, owner, [member], transcript=[], audio=True).status_code == 200
    assert client.get('/v1/shares', headers=owner.headers).json()['shares'][0]['transcript'] is True
    assert client.get('/v1/shares', headers=owner.headers).json()['shares'][0]['audio'] is True
    # No owner audio uploaded: the recipient is told there is none to play.
    assert client.get('/v1/shared', headers=partner.headers).json()['shared'][0]['audio'] is False


def test_a_placeholder_serves_no_audio_and_keeps_the_choice(harness, client, woken):
    """Audit 2: while a recap is written again after a Forget, the owner's audio may still hold the forgotten words.
    A placeholder document serves none, the owner's audio choice stays stored, and the real recap brings it back."""
    owner, partner = harness.account(), harness.account()
    member = family(client, owner, partner)
    upload(client, owner, id='42')
    complete(client, owner.headers, path='/v1/mirror/conversations/42/audio')
    share(client, owner, [member], audio=True)
    sid = client.get('/v1/shared', headers=partner.headers).json()['shared'][0]['id']
    assert client.get(f'/v1/shared/{sid}/audio', headers=partner.headers).status_code == 200

    placeholder = {'title': 'Updating recap…', 'startedAt': 1768006800000, 'endedAt': 1768008600000,
                   'timeKnown': True, 'sections': [], 'updating': True}
    assert client.put('/v1/shares/42', headers=owner.headers,
                      json={'members': [member], 'document': placeholder, 'audio': True}).status_code == 200
    assert client.get('/v1/shared', headers=partner.headers).json()['shared'][0]['audio'] is False
    assert client.get(f'/v1/shared/{sid}/audio', headers=partner.headers).status_code == 404
    assert client.get(f'/v1/shared/{sid}/audio/0', headers=partner.headers).status_code == 404
    assert client.get('/v1/shares', headers=owner.headers).json()['shares'][0]['audio'] is True

    share(client, owner, [member], audio=True)
    assert client.get('/v1/shared', headers=partner.headers).json()['shared'][0]['audio'] is True
    assert client.get(f'/v1/shared/{sid}/audio/0', headers=partner.headers).status_code == 200


def test_placeholder_flag_must_be_a_boolean(harness, client, woken):
    owner, partner = harness.account(), harness.account()
    member = family(client, owner, partner)
    response = client.put('/v1/shares/42', headers=owner.headers,
                          json={'members': [member], 'document': {**DOCUMENT, 'updating': 'yes'}})
    assert response.status_code == 422
