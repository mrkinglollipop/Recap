"""The server's worker API (`/v1/worker/*`) and one remote worker running against two real server apps."""
import base64
import hashlib
import json
import logging
from pathlib import Path

import pytest

from conftest import LiveServer, server_log
from processing_helpers import T_START, headers, harness as processing_harness, upload
from recap_server.processing import opuslog as o
from recap_server.processing import remote_worker as rw
from recap_server.processing import worker
from recap_server.processing.result import DiarizationStamp, SttStamp
from test_processing_opuslog import PACKETS
from test_remote_worker import FakeSpeech, FakeVoice, key_file, settings_for

WORKER_KEY = 'c3' * 16
OTHER_KEY = 'd4' * 16


def opuslog_bytes(frames, start=T_START):
    records = [o.Record(start + i * 20, i, i, 1, o.SOURCE_LIVE, PACKETS[i % len(PACKETS)]) for i in range(frames)]
    return o.encode_file(start, records)


def api_harness(root, key=WORKER_KEY):
    path = Path(root) / 'worker.key'
    Path(root).mkdir(parents=True, exist_ok=True)
    path.write_text(key + '\n', encoding='ascii')
    return processing_harness(Path(root), worker_key_file=path)


def bearer(key):
    return {'Authorization': 'Bearer ' + key}


def test_worker_routes_need_a_configured_key_and_refuse_a_wrong_one(tmp_path, caplog):
    (tmp_path / 'unconfigured').mkdir()
    without = processing_harness(tmp_path / 'unconfigured')
    with without.client() as client:
        assert client.post('/v1/worker/claim', json={}, headers=bearer(WORKER_KEY)).status_code == 404
    h = api_harness(tmp_path / 'configured')
    with h.client() as client:
        assert client.post('/v1/worker/claim', json={}).status_code == 401
        assert client.post('/v1/worker/claim', json={}, headers=bearer(OTHER_KEY)).json() == {'error': 'unauthorized'}
        answer = client.post('/v1/worker/claim', json={}, headers=bearer(WORKER_KEY))
        assert answer.status_code == 200 and answer.json() == {'job': None}
        # The key is not echoed, and the claim records the worker heartbeat.
        assert WORKER_KEY not in answer.text
        heartbeat = h.rows('SELECT heartbeat_at FROM processing_worker_state')[0][0]
        assert heartbeat == h.clock.now_ms()
    text = server_log(caplog)
    assert WORKER_KEY not in text and OTHER_KEY not in text


def test_worker_api_job_lifecycle_speech_and_state_actions(tmp_path):
    h = api_harness(tmp_path)
    with h.client() as client:
        person = h.account()
        segment = '10000000-0000-4000-8000-000000000001'
        data = opuslog_bytes(150)
        answer = upload(client, person, segment, data, end_ms=T_START + 150 * 20)
        job_id = answer['job']['job_id']
        account_id = person.account_id
        claim = client.post('/v1/worker/claim', json={}, headers=bearer(WORKER_KEY)).json()['job']
        assert claim['job_id'] == job_id and claim['account_id'] == account_id
        path = '/v1/worker/jobs/' + job_id
        got = client.post(path + '/input', json={'account_id': account_id}, headers=bearer(WORKER_KEY))
        assert got.status_code == 200
        meta = got.json()
        assert meta['state'] == 'running' and meta['segment']['bytes'] == len(data)
        assert meta['segment']['sha256'] == hashlib.sha256(data).hexdigest()
        audio = client.post(path + '/audio', json={'account_id': account_id}, headers=bearer(WORKER_KEY))
        assert audio.status_code == 200 and audio.content == data
        assert audio.headers['x-recap-sha256'] == hashlib.sha256(data).hexdigest()
        # Speech load/save under the account key, only while running.
        fingerprint = 'ab' * 32
        saved_body = b'{"stt":["a","b","c","d",20],"pieces":[]}'
        assert client.post(path + '/speech', json={'account_id': account_id, 'action': 'load',
                                                   'fingerprint': fingerprint}, headers=bearer(WORKER_KEY)).json() == {
            'body': None}
        assert client.post(path + '/speech', json={'account_id': account_id, 'action': 'save',
                                                   'fingerprint': fingerprint,
                                                   'body': base64.b64encode(saved_body).decode()},
                           headers=bearer(WORKER_KEY)).status_code == 200
        assert base64.b64decode(client.post(path + '/speech', json={'account_id': account_id, 'action': 'load',
                                                                   'fingerprint': fingerprint},
                                            headers=bearer(WORKER_KEY)).json()['body']) == saved_body
        # A renew keeps the running job alive.
        renewed = client.post(path + '/renew', json={'account_id': account_id}, headers=bearer(WORKER_KEY))
        assert renewed.json() == {'state': 'running'}
        # Start recovers a job left running by a dead worker, charged (contract 2.4 row 3).
        started = client.post('/v1/worker/state', json={'action': 'start'}, headers=bearer(WORKER_KEY))
        assert started.status_code == 200 and started.json()['recovered'] == 1
        state = h.rows('SELECT state, attempts_other FROM processing_job WHERE job_id = ?', (job_id,))[0]
        assert state == ('queued', 1)
        # Claim it again and stay (the retry waits its backoff):
        h.clock.advance(2 * 60_000)
        claim = client.post('/v1/worker/claim', json={}, headers=bearer(WORKER_KEY)).json()['job']
        assert claim['job_id'] == job_id
        # A worker-process failure pauses this server only until healthy.
        failed_state = client.post('/v1/worker/state', json={'action': 'failed'}, headers=bearer(WORKER_KEY))
        assert failed_state.status_code == 200 and failed_state.json()['paused_until'] is not None
        assert client.post('/v1/worker/claim', json={}, headers=bearer(WORKER_KEY)).json() == {'job': None}
        assert client.post('/v1/worker/state', json={'action': 'healthy'},
                           headers=bearer(WORKER_KEY)).status_code == 200
        # Complete stores a sealed result, names its turns server-side and marks the job done.
        body = {'format': 1, 'job_id': job_id, 'kind': 'process', 'segment_uid': segment, 'generation': 0,
                'audio_sha256': hashlib.sha256(data).hexdigest(), 'forget_revision': 0, 'start_ms': T_START,
                'consumed_through_ms': T_START + 150 * 20, 'frames': 150, 'stt': SttStamp(
                    'recap-server', 'parakeet-tdt-0.6b-v2', 'int8', 'test').as_json(), 'pieces': [],
                'diarization': None, 'batches': [], 'naming': None,
                'timing': {'audio_seconds': 3.0, 'compute_seconds': 0.5}}
        done = client.post(path + '/complete', json={'account_id': account_id, 'body': body},
                           headers=bearer(WORKER_KEY))
        assert done.status_code == 200, done.text
        assert done.json() == {'stored': True, 'state': 'done'}
        result = client.get('/v1/processing/jobs/' + job_id + '/result', headers=headers(person))
        assert result.status_code == 200 and result.json()['job_id'] == job_id
        assert result.json()['naming']['turns'] == []  # no voice profiles in this small harness
        assert h.rows('SELECT state FROM processing_job WHERE job_id = ?', (job_id,))[0][0] == 'done'


def test_worker_api_refuses_wrong_account_and_reports_audio_failures(tmp_path):
    h = api_harness(tmp_path)
    with h.client() as client:
        person = h.account()
        segment = '10000000-0000-4000-8000-000000000002'
        upload(client, person, segment, opuslog_bytes(150), end_ms=T_START + 150 * 20)
        job_id = h.rows('SELECT job_id FROM processing_job')[0][0]
        path = '/v1/worker/jobs/' + job_id
        wrong = '20000000-0000-4000-8000-000000000002'
        assert client.post(path + '/input', json={'account_id': wrong}, headers=bearer(WORKER_KEY)).status_code == 404
        assert client.post(path + '/audio', json={'account_id': wrong}, headers=bearer(WORKER_KEY)).status_code == 404
        claim = client.post('/v1/worker/claim', json={}, headers=bearer(WORKER_KEY)).json()['job']
        assert claim['job_id'] == job_id
        failed = client.post(path + '/fail', json={'account_id': person.account_id, 'kind': 'audio',
                                                   'code': 'unsupported-codec'}, headers=bearer(WORKER_KEY))
        assert failed.status_code == 200 and failed.json()['state'] == 'queued'
        assert h.rows('SELECT attempts_audio FROM processing_job WHERE job_id = ?', (job_id,))[0][0] == 1
        bad = client.post(path + '/fail', json={'account_id': person.account_id, 'kind': 'audio',
                                                'code': 'not-a-code'}, headers=bearer(WORKER_KEY))
        assert bad.status_code == 422


def test_remote_worker_runs_two_real_servers_end_to_end_without_mixing(tmp_path):
    first = api_harness(tmp_path / 'first', WORKER_KEY)
    second = api_harness(tmp_path / 'second', OTHER_KEY)
    with first.client() as c1, second.client() as c2:
        p1, p2 = first.account(), second.account()
        audio1, audio2 = opuslog_bytes(150), opuslog_bytes(250)
        answer1 = upload(c1, p1, '10000000-0000-4000-8000-000000000011', audio1, end_ms=T_START + 150 * 20)
        answer2 = upload(c2, p2, '10000000-0000-4000-8000-000000000012', audio2, end_ms=T_START + 250 * 20)
        job1, job2 = answer1['job']['job_id'], answer2['job']['job_id']
    with LiveServer(first.app) as live1, LiveServer(second.app) as live2:
        entries = (rw.ServerEntry('first', live1.url, key_file(tmp_path, 'first.key', WORKER_KEY)),
                   rw.ServerEntry('second', live2.url, key_file(tmp_path, 'second.key', OTHER_KEY)))
        settings = rw.RemoteSettings(tmp_path / 'state', tmp_path / 'models', entries, timeout=5.0)
        calls = []
        r = rw.RemoteRunner(settings, speech_loader=lambda: FakeSpeech(calls), voice_loader=lambda: FakeVoice(),
                            clock=lambda: 1000.0)
        outcomes = []
        for _ in range(4):
            found = r.claim_next()
            if found is None:
                break
            server, job = found
            outcomes.append((server.name, job.job_id, r.run_job(server, job)))
        assert outcomes == [('first', job1, 'done'), ('second', job2, 'done')]
        with first.client() as c1, second.client() as c2:
            r1 = c1.get('/v1/processing/jobs/' + job1 + '/result', headers=headers(p1)).json()
            r2 = c2.get('/v1/processing/jobs/' + job2 + '/result', headers=headers(p2)).json()
        text1 = ' '.join(p['text'] for p in r1['pieces'])
        text2 = ' '.join(p['text'] for p in r2['pieces'])
        assert f'n{150 * 320}' in text1 and f'n{250 * 320}' not in text1
        assert f'n{250 * 320}' in text2 and f'n{150 * 320}' not in text2
        assert r1['audio_sha256'] == hashlib.sha256(audio1).hexdigest()
        assert r2['audio_sha256'] == hashlib.sha256(audio2).hexdigest()
        assert r1['segment_uid'] == '10000000-0000-4000-8000-000000000011'
        assert r2['segment_uid'] == '10000000-0000-4000-8000-000000000012'
        # Each server's own state says only its own job ran and finished.
        assert [row[0] for row in first.rows('SELECT state FROM processing_job')] == ['done']
        assert [row[0] for row in second.rows('SELECT state FROM processing_job')] == ['done']
        # Speech was saved under each server's account key; no result crossed servers.
        assert first.rows('SELECT count(*) FROM processing_result')[0][0] == 1
        assert second.rows('SELECT count(*) FROM processing_result')[0][0] == 1

def test_worker_key_file_is_read_from_the_server_environment():
    from recap_server.config import Config
    config = Config.from_env({'RECAP_DATA_DIR': 'd', 'RECAP_WORKER_KEY_FILE': 'worker.key'})
    assert config.worker_key_file == Path('worker.key')
    assert 'worker.key' not in repr(config)


def test_worker_api_reports_corrupt_segment_metadata_as_an_input_failure(tmp_path):
    from recap_server import db
    h = api_harness(tmp_path)
    with h.client() as client:
        person = h.account()
        segment = '10000000-0000-4000-8000-000000000003'
        upload(client, person, segment, opuslog_bytes(150), end_ms=T_START + 150 * 20)
        job_id = h.rows('SELECT job_id FROM processing_job')[0][0]
        client.post('/v1/worker/claim', json={}, headers=bearer(WORKER_KEY))
        with db.transaction(h.config.database_path) as conn:
            conn.execute('UPDATE processing_segment SET private = ? WHERE segment_uid = ?', (b'corrupt', segment))
        path = '/v1/worker/jobs/' + job_id
        answer = client.post(path + '/input', json={'account_id': person.account_id}, headers=bearer(WORKER_KEY))
        assert answer.status_code == 422 and answer.json() == {'error': 'segment-unreadable'}
        failed = client.post(path + '/fail', json={'account_id': person.account_id, 'kind': 'other'},
                             headers=bearer(WORKER_KEY))
        assert failed.status_code == 200 and failed.json()['state'] == 'queued'
        assert h.rows('SELECT attempts_other FROM processing_job WHERE job_id = ?', (job_id,))[0][0] == 1
