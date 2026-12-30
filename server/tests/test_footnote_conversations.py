"""Footnote conversations: list_conversations and get_transcript on /mcp/voices, through OAuth and the real mirror.

The must-nevers: another account's conversations are never read; nothing opted out, private or forgotten is listed or
returned; the tools never answer without their own switch, and the voice and claim switches do not unlock them (nor
the other way round); one conversation per call; the tools never write Recap data; never audio.
"""
import json

import pytest

from recap_server import db, footnote_conversations as fcv, footnote_voices as fv, mirror
from test_footnote_claims import NOW, _everything_but_the_meter, pottery_class, grant_claims, upload
from test_footnote_voices import Connected, client, h  # noqa: F401  (fixtures)
from test_oauth import rpc


def grant_conversations(c, on=True):
    with db.transaction(c.h.config.database_path) as conn:
        conn.execute('UPDATE oauth_connection SET conversation_access = ? WHERE id = ?', (1 if on else 0, c.connection))


@pytest.fixture
def c(h, client):
    h.clock.now = NOW
    connected = Connected(h, client)
    grant_conversations(connected)
    upload(connected, 'pottery', pottery_class())
    return connected


def listed(c, **args):
    return c.ok('list_conversations', args)


def ids(c, **args):
    return [item['conversation_id'] for item in listed(c, **args)['conversations']]


# -- What it answers --------------------------------------------------------------------------------------------------

def test_recent_conversations_are_listed_newest_first_with_their_length(c):
    upload(c, 'older', pottery_class(started_at='2026-01-05T15:00:00Z', ended_at='2026-01-05T15:30:00Z', title='Older'))
    found = listed(c)
    assert [i['conversation_id'] for i in found['conversations'][:2]] == ['pottery', 'older']
    first = found['conversations'][0]
    assert first == {'conversation_id': 'pottery', 'title': 'Pottery class', 'started_at': '2026-01-11T15:00:00+00:00',
                     'ended_at': '2026-01-11T16:30:00+00:00', 'duration_seconds': 5400, 'lines': 3}
    assert found['next_before'] is None


def test_pages_follow_next_before(c):
    for n in range(3):
        upload(c, f'day-{n}', pottery_class(started_at=f'2026-01-0{n + 2}T15:00:00Z',
                                           ended_at=f'2026-01-0{n + 2}T16:00:00Z'))
    first = listed(c, limit=2)
    assert [i['conversation_id'] for i in first['conversations']] == ['pottery', 'day-2']
    second = listed(c, limit=2, before=first['next_before'])
    assert [i['conversation_id'] for i in second['conversations']] == ['day-1', 'day-0']
    assert second['next_before'] is None  # Nothing older.


def test_one_transcript_comes_back_with_speaker_tags_and_owner_local_times(c, monkeypatch):
    monkeypatch.setenv('RECAP_OWNER_TIME_ZONE', 'America/New_York')
    found = c.ok('get_transcript', {'conversation_id': 'pottery'})
    assert found['conversation_id'] == 'pottery' and found['title'] == 'Pottery class' and not found['truncated']
    assert found['lines'][0] == {'when': '2026-01-11T10:00:00-05:00', 'speaker': 'Nora',
                                 'text': 'Pack the clay tools, we leave for pottery in ten minutes'}
    assert [line['speaker'] for line in found['lines']] == ['Nora', 'Kai', 'Kai']
    assert 'audio' not in json.dumps(found) and 'stoneware' not in json.dumps(found)  # No recap text either.


def test_untimed_transcripts_come_back_without_times(c):
    upload(c, 'untimed', pottery_class(started_at='2026-01-06T15:00:00Z', ended_at='2026-01-06T16:00:00Z',
                                transcript_timing='none'))
    found = c.ok('get_transcript', {'conversation_id': 'untimed'})
    assert [line['when'] for line in found['lines']] == [None, None, None]


def test_a_very_long_transcript_is_cut_and_says_so(c, monkeypatch):
    monkeypatch.setattr(fcv, 'MAX_LINES', 2)
    found = c.ok('get_transcript', {'conversation_id': 'pottery'})
    assert len(found['lines']) == 2 and found['truncated']
    monkeypatch.setattr(fcv, 'MAX_LINES', 6000)
    monkeypatch.setattr(fcv, 'MAX_CHARS', 70)
    found = c.ok('get_transcript', {'conversation_id': 'pottery'})
    assert len(found['lines']) == 1 and found['truncated']


def test_only_the_last_30_days(c):
    upload(c, 'old', pottery_class(started_at='2025-12-01T15:00:00Z', ended_at='2025-12-01T16:00:00Z'))
    assert 'old' not in ids(c)
    assert 'no such conversation' in c.error('get_transcript', {'conversation_id': 'old'})
    assert 'no such conversation' in c.error('get_transcript', {'conversation_id': 'nothing-here'})


# -- Privacy ----------------------------------------------------------------------------------------------------------

def test_another_accounts_conversations_are_never_read(h, client, c):
    other = Connected(h, client, sub='other-apple-user')
    grant_conversations(other)
    upload(other, 'theirs', pottery_class(title='Their pottery picnic'))
    assert 'theirs' not in ids(c)
    assert 'no such conversation' in c.error('get_transcript', {'conversation_id': 'theirs'})
    assert 'pottery' not in ids(other) and 'theirs' in ids(other)


def test_opted_out_private_and_forgotten_never_come_back(c):
    upload(c, 'opted-out', pottery_class(started_at='2026-01-09T15:00:00Z', ended_at='2026-01-09T16:00:00Z',
                                  title='Secret meeting', semantic_search_allowed=False))
    upload(c, 'under-rule', pottery_class(started_at='2026-01-08T15:00:00Z', ended_at='2026-01-08T16:00:00Z',
                                   title='Pottery club meeting'))
    upload(c, 'forgotten', pottery_class(started_at='2026-01-07T15:00:00Z', ended_at='2026-01-07T16:00:00Z',
                                  title='Pottery argument',
                                  lines=[{'idx': 0, 'start_ms': 0, 'end_ms': 1000, 'speaker': 'Kai',
                                          'text': 'Forget what I said at pottery'},
                                         {'idx': 1, 'start_ms': 5000, 'end_ms': 6000, 'speaker': 'Kai',
                                          'text': 'Anyway, lunch'}]))
    upload(c, 'untimed-forgotten', pottery_class(started_at='2026-01-07T15:00:00Z', ended_at='2026-01-07T16:00:00Z',
                                          title='Untimed and forgotten', transcript_timing='none'))
    projection = {'folder_catalog': [], 'ask_files': [], 'rules': [], 'health': None,
                  'rule_intervals': [{'rule_id': 'r', 'start_time': mirror.timestamp('2026-01-08T14:00:00Z'),
                                      'end_time': mirror.timestamp('2026-01-08T15:30:00Z'),
                                      'private_level': 'noCloudAI', 'transcriber': None}],
                  'projection_updated_at': '2026-01-08T00:00:00Z'}
    start = mirror.timestamp('2026-01-07T15:00:00Z')
    with db.transaction(c.h.config.database_path) as conn:
        mirror.upsert_account(conn, c.h.config, c.account_id, mirror.account_payload(json.dumps(projection).encode()))
        conn.execute('INSERT INTO processing_forget(account_id, forget_id, segment_uid, start_ms, end_ms, whole, '
                     "state, received_at) VALUES (?, 'f', 'segment', ?, ?, 0, 'pending', 0)",
                     (c.account_id, start, start + 1000))
    found = listed(c)
    assert {i['conversation_id'] for i in found['conversations']} == {'pottery', 'forgotten'}
    for cid in ('opted-out', 'under-rule', 'untimed-forgotten'):
        assert 'no such conversation' in c.error('get_transcript', {'conversation_id': cid})
    forgotten = c.ok('get_transcript', {'conversation_id': 'forgotten'})
    assert forgotten['title'] == '' and [line['text'] for line in forgotten['lines']] == ['Anyway, lunch']
    assert [i for i in found['conversations'] if i['conversation_id'] == 'forgotten'][0]['lines'] == 1
    text = json.dumps(found) + json.dumps(forgotten)
    for word in ('Secret', 'Pottery club meeting', 'argument', 'Forget what I said', 'Untimed'):
        assert word not in text


def test_nothing_of_his_recap_data_is_written(c):
    before = _everything_but_the_meter(c.h)
    listed(c)
    c.ok('get_transcript', {'conversation_id': 'pottery'})
    assert _everything_but_the_meter(c.h) == before


# -- Switches and caps ------------------------------------------------------------------------------------------------

def test_they_never_answer_without_their_own_switch_and_the_other_switches_do_not_unlock_them(c):
    grant_conversations(c, False)
    assert c.call('list_conversations', {}).status_code == 401  # No switch at all: not Footnote's connection.
    c.grant()  # Voices only.
    assert 'not switched on' in c.error('list_conversations', {})
    assert 'not switched on' in c.error('get_transcript', {'conversation_id': 'pottery'})
    c.grant(False)
    grant_claims(c)  # Claims only.
    assert 'not switched on' in c.error('get_transcript', {'conversation_id': 'pottery'})
    grant_claims(c, False)
    grant_conversations(c)  # Conversations only: the voice and claim tools are refused, and so is the connector.
    assert 'not switched on' in c.error('list_voices', {})
    assert 'not switched on' in c.error('check_claim', {'claim': 'x', 'said_at': '2026-01-11T21:00:00-05:00',
                                                        'operation_id': 'o'})
    assert ids(c) == ['pottery']
    assert rpc(c.client, c.token, 'tools/call', {'name': 'search', 'arguments': {'query': 'pottery'}}).status_code == 401


def test_the_tools_are_not_on_the_ordinary_connector(c):
    grant_conversations(c, False)
    names = {t['name'] for t in rpc(c.client, c.token, 'tools/list', {}).json()['result']['tools']}
    assert 'get_transcript' not in names


def test_calls_are_rate_limited_per_connection_with_no_daily_transcript_cap(c):
    context = c.h.app.state.context
    context.conversation_limiter.calls = 2
    listed(c)
    c.ok('get_transcript', {'conversation_id': 'pottery'})
    assert 'Too many' in c.error('list_conversations', {})
    context.conversation_limiter.calls = 1000
    for _ in range(60):  # No daily cap: far more than the old 50 transcripts.
        c.ok('get_transcript', {'conversation_id': 'pottery'})


def test_the_switch_command_grants_conversations_apart_from_the_others(c, monkeypatch, capsys):
    monkeypatch.setattr('recap_server.config.Config.from_env', classmethod(lambda cls, env=None: c.h.config))
    grant_conversations(c, False)
    assert fv.main(['grant-conversations', c.connection]) == 0
    assert c.h.rows('SELECT voice_access, claim_access, conversation_access FROM oauth_connection WHERE id = ?',
                    (c.connection,)) == [(0, 0, 1)]
    assert fv.main(['list']) == 0 and 'conversation_access=1' in capsys.readouterr().out
    assert fv.main(['grant', c.connection]) == 0  # The voice switch is its own.
    assert fv.main(['revoke-conversations', c.connection]) == 0
    assert c.h.rows('SELECT voice_access, conversation_access, revoked_at IS NULL FROM oauth_connection WHERE id = ?',
                    (c.connection,)) == [(1, 0, 1)]
    assert 'not switched on' in c.error('get_transcript', {'conversation_id': 'pottery'})


def test_turning_off_the_last_switch_ends_the_connection_instead_of_opening_the_connector(c, monkeypatch):
    monkeypatch.setattr('recap_server.config.Config.from_env', classmethod(lambda cls, env=None: c.h.config))
    assert fv.main(['revoke-conversations', c.connection]) == 0
    assert c.h.rows('SELECT revoked_at IS NOT NULL FROM oauth_connection WHERE id = ?', (c.connection,)) == [(1,)]
    assert rpc(c.client, c.token, 'tools/list', {}).status_code == 401
    assert c.call('list_conversations', {}).status_code == 401


def test_new_connections_start_switched_off(h, client):
    other = Connected(h, client, sub='fresh-user')
    assert h.rows('SELECT conversation_access FROM oauth_connection WHERE id = ?', (other.connection,)) == [(0,)]


def _projection(c, start, end):
    projection = {'folder_catalog': [], 'ask_files': [], 'rules': [], 'health': None,
                  'rule_intervals': [{'rule_id': 'r', 'start_time': start, 'end_time': end,
                                      'private_level': 'noCloudAI', 'transcriber': None}],
                  'projection_updated_at': '2026-01-08T00:00:00Z'}
    with db.transaction(c.h.config.database_path) as conn:
        mirror.upsert_account(conn, c.h.config, c.account_id, mirror.account_payload(json.dumps(projection).encode()))


def _forget(c, start, end):
    with db.transaction(c.h.config.database_path) as conn:
        conn.execute('INSERT INTO processing_forget(account_id, forget_id, segment_uid, start_ms, end_ms, whole, '
                     "state, received_at) VALUES (?, 'f', 'segment', ?, ?, 0, 'pending', 0)", (c.account_id, start, end))


def _overrun(c):
    """A conversation whose last line runs 5 s past its end (the phone allows it)."""
    upload(c, 'overrun', pottery_class(started_at='2026-01-09T15:00:00Z', ended_at='2026-01-09T15:01:00Z', title='Overrun',
                                lines=[{'idx': 0, 'start_ms': 0, 'end_ms': 2000, 'speaker': 'Kai', 'text': 'Hello'},
                                       {'idx': 1, 'start_ms': 58_000, 'end_ms': 65_000, 'speaker': 'Kai',
                                        'text': 'The part past the end'}]))
    return mirror.timestamp('2026-01-09T15:00:00Z')


def test_a_forgotten_line_past_the_conversations_end_is_dropped_and_takes_the_title(c):
    start = _overrun(c)
    _forget(c, start + 61_000, start + 65_000)
    found = c.ok('get_transcript', {'conversation_id': 'overrun'})
    assert found['title'] == '' and [line['text'] for line in found['lines']] == ['Hello']
    item = [i for i in listed(c)['conversations'] if i['conversation_id'] == 'overrun'][0]
    assert item['title'] == '' and item['lines'] == 1


def test_a_line_past_the_end_in_a_private_stretch_keeps_the_conversation_out(c):
    start = _overrun(c)
    _projection(c, start + 61_000, start + 70_000)
    assert 'overrun' not in ids(c)
    assert 'no such conversation' in c.error('get_transcript', {'conversation_id': 'overrun'})


def test_the_page_cursor_never_names_a_conversation_that_is_left_out(c):
    upload(c, 'gone', pottery_class(started_at='2026-01-10T15:23:17Z', ended_at='2026-01-10T15:30:00Z',
                             lines=[{'idx': 0, 'start_ms': 0, 'end_ms': 1000, 'speaker': 'Kai', 'text': 'x'}]))
    upload(c, 'older', pottery_class(started_at='2026-01-09T15:00:00Z', ended_at='2026-01-09T16:00:00Z'))
    _forget(c, mirror.timestamp('2026-01-10T15:23:17Z'), mirror.timestamp('2026-01-10T15:23:18Z'))
    first = listed(c, limit=1)
    assert ids(c, limit=1) == ['pottery'] and first['next_before'] == '2026-01-11T15:00:00.000+00:00'
    second = listed(c, limit=1, before=first['next_before'])
    assert [i['conversation_id'] for i in second['conversations']] == ['older'] and second['next_before'] is None


def test_lines_past_the_returned_cap_are_still_checked_and_counts_do_not_depend_on_other_rules(c, monkeypatch):
    start = _overrun(c)
    assert [i['lines'] for i in listed(c)['conversations'] if i['conversation_id'] == 'overrun'] == [2]
    _projection(c, mirror.timestamp('2025-12-20T00:00:00Z'), mirror.timestamp('2025-12-20T01:00:00Z'))  # Unrelated.
    assert [i['lines'] for i in listed(c)['conversations'] if i['conversation_id'] == 'overrun'] == [2]
    monkeypatch.setattr(fcv, 'MAX_LINES', 1)
    _projection(c, start + 61_000, start + 70_000)  # Only the second line, past the cap, is private.
    assert 'overrun' not in ids(c)
    assert 'no such conversation' in c.error('get_transcript', {'conversation_id': 'overrun'})


def test_paging_keeps_conversations_that_start_in_the_same_second(c):
    upload(c, 'a', pottery_class(started_at='2026-01-09T15:00:00.100Z', ended_at='2026-01-09T16:00:00Z'))
    upload(c, 'b', pottery_class(started_at='2026-01-09T15:00:00.900Z', ended_at='2026-01-09T16:00:00Z'))
    seen, before = [], None
    while True:
        page = listed(c, limit=1, **({'before': before} if before else {}))
        seen += [i['conversation_id'] for i in page['conversations']]
        before = page['next_before']
        if before is None:
            break
    assert seen == ['pottery', 'b', 'a']
