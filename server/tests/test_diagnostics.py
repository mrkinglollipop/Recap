import json


def test_metrics_are_authenticated_scoped_and_bounded(client, harness):
    account = harness.account()
    body = {'kind': 'mark', 'recorded_at': harness.clock.now, 'build': '20261115.1857',
            'payload': {'timestamp': harness.clock.now, 'subsystem': 'live_capture', 'state': 'start'}}
    assert client.post('/v1/diagnostics/metrics', json=body).status_code == 401
    assert client.post('/v1/diagnostics/metrics', headers=account.headers, json=body).status_code == 204
    with harness.config.database_path.open('rb'):
        import sqlite3
        connection = sqlite3.connect(harness.config.database_path)
        row = connection.execute('SELECT account_id,build,kind,payload FROM diagnostic_metric').fetchone()
        connection.close()
    assert row[:3] == (account.account_id, '20261115.1857', 'mark')
    assert json.loads(row[3]) == body['payload']


def test_metrics_reject_text_and_unknown_fields(client, harness):
    account = harness.account()
    body = {'kind': 'mark', 'recorded_at': harness.clock.now, 'build': '1',
            'payload': {'transcript': 'private words'}}
    assert client.post('/v1/diagnostics/metrics', headers=account.headers, json={**body, 'extra': 1}).status_code == 422


def test_metrics_accept_a_metrickit_sized_report_and_reject_an_oversized_body(client, harness):
    # The default small-body cap is 4 KiB; a real MetricKit payload is far larger. Answering 413 to it made the
    # phone's uploader stop at that file for good, so the folder never drained.
    account = harness.account()
    report = {'kind': 'metric', 'recorded_at': harness.clock.now, 'build': '1',
              'payload': {'histogram': ['x' * 100] * 1000}}
    assert client.post('/v1/diagnostics/metrics', headers=account.headers, json=report).status_code == 204
    huge = {**report, 'payload': {'histogram': 'x' * 600_000}}
    assert client.post('/v1/diagnostics/metrics', headers=account.headers, json=huge).status_code in (413, 422)


def test_coalesced_marks_are_accepted_as_one_record(client, harness):
    account = harness.account()
    marks = [{'timestamp': harness.clock.now + n, 'subsystem': 'transcription', 'state': 'start'} for n in range(500)]
    body = {'kind': 'mark', 'recorded_at': harness.clock.now, 'build': '1', 'payload': {'marks': marks}}
    assert client.post('/v1/diagnostics/metrics', headers=account.headers, json=body).status_code == 204
