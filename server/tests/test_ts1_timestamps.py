"""TS1 changes presentation only; transcript offsets remain usable for audio and citations."""
from recap_server.mcp_endpoint import _markdown
from test_mcp_mirror import connected  # noqa: F401
from test_oauth import oauth_client, oauth_harness  # noqa: F401


def test_connector_markdown_adds_clock_time_across_midnight_without_mutating_offsets():
    conversation = {'transcript_timing': 'clock', 'started_at': '2026-11-13T23:59:30.000Z', 'lines': [
        {'start_ms': 90_000, 'end_ms': 95_000, 'text': 'After midnight'}]}
    markdown = _markdown('Conversation', {'conversation': conversation})
    assert '**time:**\n      00:01 UTC' in markdown
    assert '**start_ms:**' not in markdown
    assert conversation['lines'][0]['start_ms'] == 90_000
    assert 'time' not in conversation['lines'][0]


def test_connector_does_not_invent_clock_times_for_unknown_or_estimated_imports():
    for timing in ('offset', 'none'):
        c = {'started_at': '2026-11-13T23:59:30.000Z', 'transcript_timing': timing,
             'lines': [{'start_ms': 90_000, 'end_ms': 95_000, 'text': 'Import'}]}
        assert '**time:**' not in _markdown('Conversation', {'conversation': c})


def test_mirror_preserves_import_display_mode_without_changing_line_offsets(connected, oauth_client):
    from apple_fakes import bearer
    from test_mcp_mirror import call
    from test_mirror import PATH, conversation
    access, login = connected
    for mode in ('none', 'offset', 'clock'):
        doc = {**conversation(), 'transcript_timing': mode}
        assert oauth_client.put(PATH + 'c1', headers=bearer(login["token"]), json=doc).status_code == 204
        record = call(oauth_client, access, 'get_conversation', id='c1', include_transcript=True)['conversation']
        assert record['transcript_timing'] == mode
        assert [line['start_ms'] for line in record['lines']] == [0, 1000]
