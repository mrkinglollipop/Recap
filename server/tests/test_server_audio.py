"""SRVAUD1: get_audio plays a conversation from the server's own processing segments (server_audio.py)."""
import io
import wave
from array import array
from types import SimpleNamespace

import pytest
from fastapi.testclient import TestClient

import processing_helpers as ph
from apple_fakes import bearer
from conftest import Harness
from recap_server import db, server_audio
from recap_server.processing import opuslog as o
from test_mirror import conversation
from test_mirror_audio import audio_call, complete as phone_audio
from test_oauth import ISSUER, WEB_ID, authorized, exchange, rpc
from test_processing_opuslog import PACKETS

T0 = ph.T_START
SEGMENT = 'a1b2c3d4-0000-4000-8000-000000000001'
FRAMES = 3000  # one minute of speech-like packets


@pytest.fixture
def audio_harness(tmp_path):
    base = ph.harness(tmp_path)
    return Harness(tmp_path, oauth_issuer=ISSUER, apple_web_services_id=WEB_ID,
                   processing_master_key_file=base.config.processing_master_key_file)


@pytest.fixture
def client(audio_harness):
    with TestClient(audio_harness.app, base_url=ISSUER) as client:
        yield client


@pytest.fixture
def connected(client, audio_harness):
    account, registration, code = authorized(client, audio_harness)
    issued = exchange(client, registration, code)
    assert issued.status_code == 200, issued.text
    access = issued.json()['access_token']
    response = rpc(client, access, 'initialize', {
        'protocolVersion': '2025-06-18', 'capabilities': {}, 'clientInfo': {'name': 'audio-test', 'version': '1'}})
    assert response.status_code == 200, response.text
    return access, account


def opuslog_bytes(frames=FRAMES, start=T0):
    records = [o.Record(start + i * 20, i % 65536, i % 65536, 1, o.SOURCE_LIVE, PACKETS[i % len(PACKETS)])
               for i in range(frames)]
    return o.encode_file(start, records)


def put_conversation(client, account, *, audio=True, forgotten=()):
    body = conversation()
    if audio:
        body['server_audio'] = {'start_ms': T0, 'end_ms': T0 + 180_000, 'segments': [SEGMENT],
                                'forgotten': [list(r) for r in forgotten]}
    response = client.put('/v1/mirror/conversations/c1', headers=bearer(account['token']), json=body)
    return response


def upload_segment(client, account):
    person = SimpleNamespace(headers=bearer(account['token']))
    ph.upload(client, person, SEGMENT, opuslog_bytes(), end_ms=T0 + FRAMES * 20)


def samples(content):
    with wave.open(io.BytesIO(content)) as media:
        assert (media.getframerate(), media.getnchannels(), media.getsampwidth()) == (16000, 1, 2)
        return array('h', media.readframes(media.getnframes()))


def loud(pcm, a_ms, b_ms):
    return max(abs(s) for s in pcm[a_ms * 16:b_ms * 16])


def test_descriptor_validation():
    good = {'start_ms': 1, 'end_ms': 2, 'segments': ['x-1']}
    assert server_audio.validate(good) == {**good, 'forgotten': []}
    assert server_audio.validate(None) is None
    for bad in ({**good, 'extra': 1}, {**good, 'end_ms': 1}, {**good, 'segments': []}, {**good, 'segments': ['a/b']},
                {**good, 'segments': ['a', 'a']}, {**good, 'forgotten': [[3, 2]]}, {**good, 'start_ms': '1'},
                {**good, 'end_ms': 1 + server_audio.MAX_SPAN_MS + 1}):
        with pytest.raises(Exception):
            server_audio.validate(bad)


def test_server_segment_plays_with_forgotten_ranges_silent(connected, client):
    token, account = connected
    assert put_conversation(client, account).status_code == 204
    upload_segment(client, account)
    assert put_conversation(client, account, forgotten=[(T0 + 10_000, T0 + 20_000)]).status_code == 204
    audio = audio_call(client, token)
    assert audio['content_type'] == 'audio/wav' and audio['duration_ms'] == 180_000
    assert [(s['start_ms'], s['end_ms']) for s in audio['segments']] == [(0, 120_000), (120_000, 180_000)]
    response = client.get(audio['segments'][0]['url'])
    assert response.status_code == 200 and response.headers['content-type'] == 'audio/wav'
    pcm = samples(response.content)
    assert len(pcm) == 120_000 * 16
    assert loud(pcm, 1_000, 9_000) > 100           # speech before the forgotten range
    assert loud(pcm, 10_000, 20_000) == 0           # the phone's forgotten range
    assert loud(pcm, 21_000, 59_000) > 100          # speech after it
    assert loud(pcm, 61_000, 120_000) == 0          # past the recording: silence, not an error
    later = samples(client.get(audio['segments'][1]['url']).content)
    assert len(later) == 60_000 * 16 and loud(later, 0, 60_000) == 0
    ranged = audio_call(client, token, start_ms=125_000, end_ms=130_000)
    assert [(s['start_ms'], s['play_from_ms'], s['play_to_ms']) for s in ranged['segments']] == [(120_000, 5_000, 10_000)]


def test_changed_descriptor_voids_issued_urls(connected, client):
    token, account = connected
    assert put_conversation(client, account).status_code == 204
    upload_segment(client, account)
    assert put_conversation(client, account).status_code == 204
    url = audio_call(client, token)['segments'][0]['url']
    body = conversation(updated_at='2026-01-10T13:00:00Z')
    body['server_audio'] = {'start_ms': T0, 'end_ms': T0 + 180_000, 'segments': [SEGMENT], 'forgotten': [[T0, T0 + 1000]]}
    assert client.put('/v1/mirror/conversations/c1', headers=bearer(account['token']), json=body).status_code == 204
    assert client.get(url).status_code == 404
    body['updated_at'] = '2026-01-10T14:00:00Z'
    del body['server_audio']
    assert client.put('/v1/mirror/conversations/c1', headers=bearer(account['token']), json=body).status_code == 204
    assert audio_call(client, token) is None


def test_audio_not_on_this_host_falls_back_to_the_phone_copy(connected, client, audio_harness):
    token, account = connected
    assert put_conversation(client, account).status_code == 204
    upload_segment(client, account)
    phone_audio(client, bearer(account['token']))
    assert put_conversation(client, account).status_code == 204
    assert audio_call(client, token)['content_type'] == 'audio/wav' and audio_call(client, token)['duration_ms'] == 180_000
    conn = db.connect(audio_harness.config.database_path)
    try:
        conn.execute("UPDATE processing_segment SET tier = 'remote' WHERE segment_uid = ?", (SEGMENT,))
    finally:
        conn.close()
    assert audio_call(client, token)['duration_ms'] == 3000  # the phone-made copy


def test_a_forgotten_range_drops_the_older_phone_copy(connected, client, audio_harness):
    # Review #735 H1: the phone no longer replaces its older copy, so it may hold speech forgotten since.
    token, account = connected
    assert put_conversation(client, account).status_code == 204
    upload_segment(client, account)
    phone_audio(client, bearer(account['token']))
    # A Forget outside this conversation keeps the older copy.
    assert put_conversation(client, account, forgotten=[(T0 - 60_000, T0 - 30_000)]).status_code == 204
    conn = db.connect(audio_harness.config.database_path)
    try:
        assert conn.execute('SELECT count(*) FROM mirror_audio').fetchone()[0] == 1
    finally:
        conn.close()
    body = conversation(updated_at='2026-01-10T13:00:00Z')
    body['server_audio'] = {'start_ms': T0, 'end_ms': T0 + 180_000, 'segments': [SEGMENT],
                            'forgotten': [[T0 + 10_000, T0 + 20_000]]}
    assert client.put('/v1/mirror/conversations/c1', headers=bearer(account['token']), json=body).status_code == 204
    conn = db.connect(audio_harness.config.database_path)
    try:
        assert conn.execute('SELECT count(*) FROM mirror_audio').fetchone()[0] == 0
        assert conn.execute('SELECT count(*) FROM mirror_audio_chunks').fetchone()[0] == 0
        conn.execute("UPDATE processing_segment SET tier = 'remote' WHERE segment_uid = ?", (SEGMENT,))
    finally:
        conn.close()
    assert audio_call(client, token) is None  # nothing older to fall back to


# Hunt 3 SYNC-2: a phone-made copy from before handoff is no longer tracked by the phone, so Claude plays it only while
# the document still carries a descriptor and no Forget the server holds has reached the conversation.

def _sql(audio_harness, sql, *args):
    conn = db.connect(audio_harness.config.database_path)
    try:
        return conn.execute(sql, args).fetchall()
    finally:
        conn.close()


def _put(client, account, cid, *, updated_at, forgotten=None):
    body = conversation(updated_at=updated_at, follow_ups=[])
    if forgotten is not None:
        body['server_audio'] = {'start_ms': T0, 'end_ms': T0 + 180_000, 'segments': [SEGMENT],
                                'forgotten': [list(r) for r in forgotten]}
    response = client.put('/v1/mirror/conversations/' + cid, headers=bearer(account['token']), json=body)
    assert response.status_code == 204, response.text


def _handed_off_copy(client, account, audio_harness, cid='c1'):
    """`cid` with a phone copy made before handoff, then the descriptor; the server's own audio made unreadable here."""
    upload_segment(client, account)
    _put(client, account, cid, updated_at='2026-01-10T12:00:00Z')
    phone_audio(client, bearer(account['token']), path=f'/v1/mirror/conversations/{cid}/audio')
    _put(client, account, cid, updated_at='2026-01-10T13:00:00Z', forgotten=[])
    _sql(audio_harness, "UPDATE processing_segment SET tier = 'remote' WHERE segment_uid = ?", SEGMENT)


def test_a_handed_off_copy_stops_playing_once_the_document_drops_the_descriptor(connected, client, audio_harness):
    token, account = connected
    _handed_off_copy(client, account, audio_harness)
    _put(client, account, 'c2', updated_at='2026-01-10T12:00:00Z')  # a conversation the phone still mirrors itself
    phone_audio(client, bearer(account['token']), path='/v1/mirror/conversations/c2/audio')
    audio = audio_call(client, token)
    assert audio['duration_ms'] == 3000  # the phone copy, while the descriptor stands
    url = audio['segments'][0]['url']
    assert client.get(url).status_code == 200

    _put(client, account, 'c1', updated_at='2026-01-10T14:00:00Z')  # Include Audio off, or a Forget that keeps none
    assert audio_call(client, token) is None
    assert client.get(url).status_code == 404  # a link issued earlier stops too
    assert moment_call(client, token, start_ms=0) == {'clip': None, 'reason': 'no-audio'}  # not 'unavailable'
    # Storage is unchanged: the copy and the server's recording stay (family shares stop too, see below).
    assert _sql(audio_harness, 'SELECT conversation_id, handed_off FROM mirror_audio ORDER BY 1') == [('c1', 1), ('c2', 0)]
    assert len(_sql(audio_harness, 'SELECT 1 FROM mirror_audio_chunks WHERE conversation_id = ?', 'c1')) == 3
    assert _sql(audio_harness, 'SELECT count(*) FROM processing_chunk WHERE segment_uid = ?', SEGMENT)[0][0] > 0
    # The conversation the phone still tracks plays as before, also when sent again without a descriptor.
    _put(client, account, 'c2', updated_at='2026-01-10T14:00:00Z')
    assert audio_call(client, token, id='c2')['duration_ms'] == 3000

    # Include Audio back on with a new phone copy: the phone tracks it again and it plays.
    phone_audio(client, bearer(account['token']))
    assert _sql(audio_harness, "SELECT handed_off FROM mirror_audio WHERE conversation_id = 'c1'") == [(0,)]
    assert audio_call(client, token)['duration_ms'] == 3000


def test_a_server_forget_stops_the_handed_off_copy_before_the_document_catches_up(connected, client, audio_harness):
    token, account = connected
    _handed_off_copy(client, account, audio_harness)
    _sql(audio_harness, "INSERT INTO processing_forget VALUES (?, 'f0', 'other-segment', ?, ?, 0, 'done', 0, 0)",
         account['accountId'], T0, T0 + 1000)  # another segment's Forget is not this conversation's
    assert audio_call(client, token)['duration_ms'] == 3000
    _sql(audio_harness, "INSERT INTO processing_forget VALUES (?, 'f1', ?, ?, ?, 1, 'done', 0, 0)",
         account['accountId'], SEGMENT, T0 + 10_000, T0 + 20_000)
    assert audio_call(client, token) is None


def test_unknown_segment_reads_as_no_server_audio(connected, client):
    token, account = connected
    assert put_conversation(client, account).status_code == 204
    assert audio_call(client, token) is None


def test_window_matches_a_full_decode_without_keeping_the_segment():
    data = opuslog_bytes()
    full = o.decode(data, start_ms=T0, end_ms=T0 + FRAMES * 20)
    for low in (T0 - 5_000, T0 + 17_010, T0 + 50_000):
        high = low + 10_000
        pcm = array('h', bytes(2 * (high - low) * 16))
        server_audio._place(pcm, low, high, data, [], T0, T0 + FRAMES * 20)
        expected = array('h', bytes(2 * (high - low) * 16))
        for i, wall in enumerate(full.walls):
            if low - 20 < wall < high:
                offset = (wall - low) * 16
                a, b = max(0, -offset), min(320, len(expected) - offset)
                expected[offset + a:offset + b] = full.pcm[i * 320 + a:i * 320 + b]
        assert pcm == expected and loud(pcm, 6_000, 9_000) > 100


def test_unreadable_audio_is_unavailable():
    pcm = array('h', bytes(2 * 16_000))
    with pytest.raises(o.AudioError):
        server_audio._place(pcm, T0, T0 + 1000, b'not opus', [], T0, T0 + 1000)


# AUDKEEP1: audio that tiering moved to the bucket still plays, read back into memory only.

def _tier(audio_harness, objects):
    """Moves the segment to the fake bucket the way the hourly pass does, then purges its local files."""
    from pathlib import Path
    from recap_server.processing import store as stores, tiering
    from test_processing_tiering import Clock
    config = audio_harness.config
    conn = db.connect(config.database_path)
    try:
        account_id, generation = conn.execute('SELECT account_id, generation FROM processing_segment '
                                              'WHERE segment_uid = ?', (SEGMENT,)).fetchone()
    finally:
        conn.close()
    assert tiering.move_segment(config.database_path, Path(config.processing_dir), objects, Clock(),
                                account_id, SEGMENT, generation)
    stores.run_purges(config, remote=objects, location='local')
    assert not list((Path(config.processing_dir) / account_id / 'audio').rglob('*.rcp'))


@pytest.fixture
def bucket(monkeypatch):
    from recap_server.processing import store as stores
    from test_processing_tiering import FakeObjects
    objects = FakeObjects()
    monkeypatch.setattr(stores, 'remote_configured', lambda env=None: True)
    monkeypatch.setattr(stores, 'remote_client', lambda config: objects)
    return objects


def test_audio_in_the_bucket_plays_with_forgotten_ranges_silent(connected, client, audio_harness, bucket):
    token, account = connected
    assert put_conversation(client, account).status_code == 204
    upload_segment(client, account)
    _tier(audio_harness, bucket)
    assert put_conversation(client, account, forgotten=[(T0 + 10_000, T0 + 20_000)]).status_code == 204
    audio = audio_call(client, token)
    assert audio['content_type'] == 'audio/wav' and audio['duration_ms'] == 180_000
    pcm = samples(client.get(audio['segments'][0]['url']).content)
    assert loud(pcm, 1_000, 9_000) > 100 and loud(pcm, 10_000, 20_000) == 0 and loud(pcm, 21_000, 59_000) > 100
    from pathlib import Path
    assert not list(Path(audio_harness.config.processing_dir).rglob('*.rcp'))  # nothing restored to disk


def test_a_purged_or_altered_bucket_object_is_not_served(connected, client, audio_harness, bucket):
    token, account = connected
    assert put_conversation(client, account).status_code == 204
    upload_segment(client, account)
    _tier(audio_harness, bucket)
    assert put_conversation(client, account).status_code == 204
    url = audio_call(client, token)['segments'][0]['url']
    bucket.corrupt = True
    assert client.get(url).status_code == 404
    bucket.corrupt = False
    bucket.objects.clear()  # a Forget's or deletion's purge reached the bucket
    assert client.get(url).status_code == 404


def test_audio_in_the_bucket_reads_as_absent_without_a_bucket(connected, client, audio_harness, bucket, monkeypatch):
    from recap_server.processing import store as stores
    token, account = connected
    assert put_conversation(client, account).status_code == 204
    upload_segment(client, account)
    _tier(audio_harness, bucket)
    assert put_conversation(client, account).status_code == 204
    monkeypatch.setattr(stores, 'remote_configured', lambda env=None: False)
    assert audio_call(client, token) is None


# AUDKEEP1: an iPhone that freed its own copy downloads the segment's capture file again.

def _segment_audio(client, account):
    return client.get(ph.base(SEGMENT) + '/audio', headers=ph.headers(SimpleNamespace(headers=bearer(account['token']))))


def test_the_phone_downloads_its_segment_back_from_here_or_the_bucket(connected, client, audio_harness, bucket):
    _token, account = connected
    upload_segment(client, account)
    data = opuslog_bytes()
    first = _segment_audio(client, account)
    assert first.status_code == 200 and first.content == data
    assert first.headers['x-recap-sha256'] == ph.sha(data) and first.headers['x-recap-generation'] == '0'
    _tier(audio_harness, bucket)
    again = _segment_audio(client, account)
    assert again.status_code == 200 and again.content == data
    from pathlib import Path
    assert not list(Path(audio_harness.config.processing_dir).rglob('*.rcp'))  # read into memory only
    bucket.objects.clear()
    assert _segment_audio(client, account).status_code == 404


def test_no_download_while_a_forget_of_the_segment_is_pending(connected, client, audio_harness):
    _token, account = connected
    upload_segment(client, account)
    conn = db.connect(audio_harness.config.database_path)
    try:
        account_id = conn.execute('SELECT account_id FROM processing_segment WHERE segment_uid = ?', (SEGMENT,)).fetchone()[0]
        conn.execute("INSERT INTO processing_forget VALUES (?, 'f1', ?, ?, ?, 0, 'pending', 0, NULL)",
                     (account_id, SEGMENT, T0 + 1000, T0 + 2000))
    finally:
        conn.close()
    response = _segment_audio(client, account)
    assert response.status_code == 409 and 'forget-pending' in response.text


def test_an_unknown_segment_has_no_audio_to_download(connected, client):
    _token, account = connected
    assert _segment_audio(client, account).status_code == 404


# AUDKEEP2 (issue #800): the iPhone frees its own copy only when the server holds one it checked just now, off this
# host. A copy on this host alone is not enough: the nightly backup does not carry processing audio, so a restore after
# losing the volume leaves the rows saying "present" with no files behind them.

def _segment_info(client, account):
    response = client.get(ph.base(SEGMENT), headers=ph.headers(SimpleNamespace(headers=bearer(account['token']))))
    assert response.status_code == 200, response.text
    return response.json()['segment']


def _purge_local_audio(audio_harness):
    """What a restore onto a fresh volume leaves: every row, none of the processing audio files."""
    from pathlib import Path
    removed = [p for p in Path(audio_harness.config.processing_dir).rglob('*.rcp') if '/audio/' in str(p)]
    assert removed
    for path in removed:
        path.unlink()


def test_a_restore_that_left_out_the_audio_is_not_reported_as_held(connected, client, audio_harness):
    _token, account = connected
    upload_segment(client, account)
    _purge_local_audio(audio_harness)
    view = _segment_info(client, account)
    assert view['present'] is True  # the row is still there
    assert view['sha256'] is None  # before AUDKEEP2 the saved hash came back here, and the iPhone freed its copy
    assert view['audio'] == 'missing' and view['audio_held'] is False and view['sha256'] is None
    assert _segment_audio(client, account).status_code == 404


def test_audio_on_this_host_alone_is_not_a_held_copy(connected, client, audio_harness):
    _token, account = connected
    upload_segment(client, account)
    view = _segment_info(client, account)
    assert view['audio'] == 'host' and view['audio_held'] is False and view['sha256'] is None
    assert _segment_audio(client, account).status_code == 200  # it still plays from here


def test_audio_checked_in_the_bucket_is_held_and_only_while_it_reads_back(connected, client, audio_harness, bucket):
    _token, account = connected
    upload_segment(client, account)
    _tier(audio_harness, bucket)
    view = _segment_info(client, account)
    assert view['audio'] == 'bucket' and view['audio_held'] is True and view['sha256'] == ph.sha(opuslog_bytes())
    bucket.corrupt = True
    view = _segment_info(client, account)
    assert view['audio'] == 'missing' and view['audio_held'] is False and view['sha256'] is None
    bucket.corrupt = False
    bucket.objects.clear()
    view = _segment_info(client, account)
    assert view['audio'] == 'missing' and view['audio_held'] is False and view['sha256'] is None


def test_no_held_copy_while_a_forget_of_the_segment_is_pending(connected, client, audio_harness, bucket):
    _token, account = connected
    upload_segment(client, account)
    _tier(audio_harness, bucket)
    conn = db.connect(audio_harness.config.database_path)
    try:
        account_id = conn.execute('SELECT account_id FROM processing_segment WHERE segment_uid = ?', (SEGMENT,)).fetchone()[0]
        conn.execute("INSERT INTO processing_forget VALUES (?, 'f1', ?, ?, ?, 0, 'pending', 0, NULL)",
                     (account_id, SEGMENT, T0 + 1000, T0 + 2000))
    finally:
        conn.close()
    view = _segment_info(client, account)
    assert view['audio_held'] is False and view['sha256'] is None


def test_an_unreadable_bucket_setting_reads_as_not_held_not_an_error(connected, client, audio_harness, bucket, monkeypatch):
    from recap_server.processing import store as stores
    _token, account = connected
    upload_segment(client, account)
    _tier(audio_harness, bucket)

    def broken(config):
        raise ValueError('bad object store file')
    monkeypatch.setattr(stores, 'remote_client', broken)
    view = _segment_info(client, account)
    assert view['audio'] == 'missing' and view['audio_held'] is False and view['sha256'] is None


# PLAY1: play_moment gives the owner a tap-to-play link for one moment, trimmed to it.

def moment_call(client, token, **args):
    response = rpc(client, token, 'tools/call', {'name': 'play_moment', 'arguments': {'conversation_id': 'c1', **args}})
    assert response.status_code == 200, response.text
    result = response.json()['result']
    assert not result.get('isError'), result
    return result['structuredContent']


def test_a_moment_plays_trimmed_with_its_lines(connected, client):
    token, account = connected
    assert put_conversation(client, account).status_code == 204
    upload_segment(client, account)
    assert put_conversation(client, account).status_code == 204
    clip = moment_call(client, token, start_ms=1_500)['clip']
    assert (clip['start_ms'], clip['end_ms']) == (0, 46_500)  # 2 s lead (clamped at 0), 45 s after the moment
    assert clip['started_at'] == '2026-01-10T10:00:00.000Z'
    from recap_server import mcp_links
    assert clip['title'] == 'Planning Saturday' and clip['open_url'].startswith(f'{mcp_links.SCHEME}://')
    assert [line['text'] for line in clip['lines']] == ['Hello there', 'Buy a wheelbarrow']
    response = client.get(clip['play_url'])
    assert response.status_code == 200 and response.headers['content-type'] == 'audio/wav'
    assert response.headers['content-disposition'].startswith('inline')
    assert response.headers['accept-ranges'] == 'bytes' and 'no-store' in response.headers['cache-control']
    pcm = samples(response.content)
    assert len(pcm) == 46_500 * 16 and loud(pcm, 1_000, 40_000) > 100
    part = client.get(clip['play_url'], headers={'Range': 'bytes=0-1'})
    assert part.status_code == 206 and part.content == response.content[:2]
    assert part.headers['content-range'] == f'bytes 0-1/{len(response.content)}'
    tail = client.get(clip['play_url'], headers={'Range': 'bytes=-10'})
    assert tail.status_code == 206 and tail.content == response.content[-10:]
    assert client.get(clip['play_url'], headers={'Range': f'bytes={len(response.content)}-'}).status_code == 416
    later = moment_call(client, token, start_ms=100_000, end_ms=400_000)['clip']
    assert (later['start_ms'], later['end_ms']) == (98_000, 180_000)  # capped at the recording's end
    longest = moment_call(client, token, start_ms=10_000, end_ms=170_000)['clip']
    assert longest['end_ms'] - longest['start_ms'] == server_audio.WINDOW_MS


def test_a_moment_link_is_void_after_a_change_or_a_revoked_connector(connected, client, audio_harness):
    token, account = connected
    assert put_conversation(client, account).status_code == 204
    upload_segment(client, account)
    assert put_conversation(client, account).status_code == 204
    url = moment_call(client, token, start_ms=5_000)['clip']['play_url']
    download = audio_call(client, token)['segments'][0]['url']
    ticket = url.split('ticket=', 1)[1]
    assert client.get('/v1/mirror/audio/download?ticket=' + ticket).status_code == 401  # a clip is not a download
    assert client.get('/v1/mirror/audio/clip?' + download.split('?', 1)[1]).status_code == 401  # nor the reverse
    body = conversation(updated_at='2026-01-10T13:00:00Z')
    body['server_audio'] = {'start_ms': T0, 'end_ms': T0 + 180_000, 'segments': [SEGMENT], 'forgotten': [[T0, T0 + 1000]]}
    assert client.put('/v1/mirror/conversations/c1', headers=bearer(account['token']), json=body).status_code == 204
    assert client.get(url).status_code == 404  # a Forget voids links already given out
    url = moment_call(client, token, start_ms=5_000)['clip']['play_url']
    with db.connect(audio_harness.config.database_path) as conn:
        conn.execute('UPDATE oauth_connection SET revoked_at = 1')
    assert client.get(url).status_code == 401
    assert client.get('/v1/mirror/audio/clip?ticket=nonsense').status_code == 401
    assert client.get('/v1/mirror/audio/clip').status_code == 401


def test_a_moment_link_lasts_a_day(connected, client, audio_harness):
    token, account = connected
    assert put_conversation(client, account).status_code == 204
    upload_segment(client, account)
    assert put_conversation(client, account).status_code == 204
    url = moment_call(client, token, start_ms=5_000)['clip']['play_url']
    audio_harness.clock.now += 24 * 3600 * 1000 - 1
    assert client.get(url).status_code == 200
    audio_harness.clock.now += 1
    assert client.get(url).status_code == 401


def test_a_moment_without_server_audio_says_why(connected, client, audio_harness):
    token, account = connected
    assert put_conversation(client, account, audio=False).status_code == 204
    assert moment_call(client, token, start_ms=0) == {'clip': None, 'reason': 'no-audio'}
    assert put_conversation(client, account).status_code == 204  # names a segment never uploaded
    assert moment_call(client, token, start_ms=0) == {'clip': None, 'reason': 'unavailable'}
    for bad in ({'start_ms': -1}, {'start_ms': 5_000, 'end_ms': 5_000}, {'start_ms': 5_000, 'end_ms': 4_000}):
        response = rpc(client, token, 'tools/call', {'name': 'play_moment', 'arguments': {'conversation_id': 'c1', **bad}})
        assert response.json()['result']['isError'], bad


def test_migration_052_marks_copies_whose_descriptor_is_stored(tmp_path):
    import shutil
    import sqlite3
    from recap_server import migrate
    old = tmp_path / 'old-migrations'
    old.mkdir()
    for migration in migrate.migration_files():
        if int(migration.name[:3]) < 52:
            shutil.copy(migration, old / migration.name)
    database = tmp_path / 'old.sqlite'
    migrate.migrate(database, directory=old)
    conn = sqlite3.connect(database)  # foreign keys off: only these two tables matter here
    with conn:
        for account in ('a1', 'a2'):
            for cid in ('c1', 'c2'):
                conn.execute('INSERT INTO mirror_audio VALUES (?, ?, ?, x\'01\')', (account, cid, account + cid))
        conn.execute("INSERT INTO mirror_server_audio VALUES ('a1', 'c1', x'01')")
    conn.close()
    assert migrate.migrate(database)[0] == '052_mirror_audio_handed_off.sql'
    conn = sqlite3.connect(database)
    try:
        assert conn.execute('SELECT account_id, conversation_id, handed_off FROM mirror_audio ORDER BY 1, 2').fetchall() \
            == [('a1', 'c1', 1), ('a1', 'c2', 0), ('a2', 'c1', 0), ('a2', 'c2', 0)]
    finally:
        conn.close()


def test_family_stops_hearing_a_handed_off_copy_once_claude_may_not_play_it(connected, client, audio_harness):
    """Hunt 3 SYNC-2: family shares follow the same rule as Claude for a handed-off copy."""
    from types import SimpleNamespace
    from test_sharing import family, share
    _token, account = connected
    _handed_off_copy(client, account, audio_harness, cid='42')  # family shares take numeric ids, as the phone's are
    owner, partner = SimpleNamespace(headers=bearer(account['token'])), audio_harness.account()
    assert share(client, owner, [family(client, owner, partner)], cid='42', audio=True).status_code == 200
    sid = client.get('/v1/shared', headers=partner.headers).json()['shared'][0]['id']
    assert client.get(f'/v1/shared/{sid}/audio', headers=partner.headers).status_code == 200  # the descriptor stands
    assert client.get(f'/v1/shared/{sid}/audio/0', headers=partner.headers).status_code == 200

    _put(client, account, '42', updated_at='2026-01-10T14:00:00Z')  # Include Audio off, or a Forget that keeps none
    assert client.get('/v1/shared', headers=partner.headers).json()['shared'][0]['audio'] is False
    assert client.get(f'/v1/shared/{sid}/audio', headers=partner.headers).status_code == 404
    assert client.get(f'/v1/shared/{sid}/audio/0', headers=partner.headers).status_code == 404
