"""The processing worker's HTTP side: one server's jobs for a worker that may run on another machine.

The worker on a Mac mini polls several servers, first server first. This module is what each server offers it:
the same job queue, leases, saved speech, results and failures the co-located worker (`worker.py`) uses, over
HTTP under `/v1/worker/`, authenticated by that server's own worker key (`RECAP_WORKER_KEY_FILE`, one key per
server, never logged). Without the key file these routes answer 404, as if they did not exist; an older server
without them answers 404 too.

Every route is one short transaction or one short read, with no model work. Account data keys stay on the server:
the worker fetches plaintext audio for one job, sends the result back, and the server seals it, names its turns
from that account's voiceprints, and applies forgets at the last moment (`queue.store_result`). A job's saved
speech is stored under the account key as before. The worker never receives an account key or another account's
data. Logs carry no recording contents, keys or account identifiers.

The job routes keep the queue's own rules (contract 2.2, 2.4, 8): a claim checks the worker pause, leases and the
fair pick; renewals every 60 s keep a job alive; a job released, cancelled or paused server-side is never stored.
#24's hosted audio pauses are server-side job states (`retry_wait` with `not_before`), so `claim` simply sees
nothing runnable while a job is paused, and this module does not depend on that pull request's code.
"""
from __future__ import annotations

import base64
import binascii
import hashlib
import hmac
import json
import logging
import re
from pathlib import Path

from cryptography.fernet import InvalidToken
from fastapi import Request
from fastapi.responses import Response
from starlette.concurrency import run_in_threadpool

from ..errors import Failure, invalid, not_found
from . import keys, queue, wake
from . import store as stores
from . import worker

LOG = logging.getLogger(__name__)

PREFIX = '/v1/worker'
JOB = PREFIX + '/jobs/{job_id}'
BODY_BYTES = 32 * 1024 * 1024  # a result carries a fingerprint for every turn; Caddy allows the same
MAX_AUDIO_BYTES = 64 * 1024 * 1024
UID = re.compile(r'[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\Z')
HEX64 = re.compile(r'[0-9a-f]{64}\Z')
ACTIONS = ('start', 'stop', 'recover', 'heartbeat', 'healthy', 'failed')
KINDS = ('audio', 'other', 'fail')


def _bearer(request):
    values = request.headers.getlist('authorization')
    if len(values) != 1:
        return None
    scheme, sep, token = values[0].partition(' ')
    token = token.strip()
    if not sep or scheme.lower() != 'bearer' or not token:
        return None
    return token


def _authorize(ctx, request):
    path = ctx.config.worker_key_file
    if path is None:
        raise Failure(404, 'not-found')
    try:
        key = Path(path).read_text('ascii').strip()
    except (OSError, UnicodeError):
        raise Failure(503, 'worker-unavailable') from None
    if not key or any(ch.isspace() for ch in key):
        raise Failure(503, 'worker-unavailable')
    given = _bearer(request)
    if given is None or not hmac.compare_digest(given.encode('ascii', 'ignore'), key.encode('ascii')):
        raise Failure(401, 'unauthorized')


def _object(raw):
    try:
        value = json.loads(raw or b'{}')
    except (ValueError, UnicodeError):
        raise invalid('body') from None
    if not isinstance(value, dict):
        raise invalid('body')
    return value


def _account(value):
    if not isinstance(value, str) or not UID.match(value):
        raise invalid('account_id')
    return value


def _job_id(request):
    value = request.path_params.get('job_id')
    if not isinstance(value, str) or not UID.match(value):
        raise not_found()
    return value


def _fingerprint(value):
    if not isinstance(value, str) or not HEX64.match(value):
        raise invalid('fingerprint')
    return value


def _job_view(job):
    return {'job_id': job['job_id'], 'account_id': job['account_id'], 'segment_uid': job['segment_uid'],
            'upload_id': job['upload_id'], 'generation': job['generation'], 'kind': job['kind']}


def _segment_view(segment):
    return {'start_ms': int(segment.start_ms), 'end_ms': int(segment.end_ms), 'sha256': segment.sha256,
            'bytes': int(segment.bytes), 'forget_revision': int(segment.forget_revision),
            'forgotten': [[int(a), int(b)] for a, b in segment.forgotten],
            'private': [[int(a), int(b)] for a, b in segment.private]}


def _run_audio(ctx, account_id, key, segment):
    """The segment's chunks as plaintext, verified as `JobRunner._read_audio` verifies them."""
    if segment.bytes > MAX_AUDIO_BYTES:
        raise Failure(422, 'audio-unreadable')
    audio = bytearray()
    digest = hashlib.sha256()
    for chunk in sorted(segment.chunks, key=lambda c: c.index):
        if chunk.location != 'local':
            raise Failure(422, 'audio-unreadable')
        try:
            plain = stores.read_file(ctx.config, key, account_id, chunk.file)
        except (stores.Unreadable, OSError):
            raise Failure(422, 'audio-unreadable') from None
        if len(audio) + len(plain) > MAX_AUDIO_BYTES:
            raise Failure(422, 'audio-unreadable')
        audio += plain
        digest.update(plain)
        del plain
    if len(audio) != segment.bytes or digest.hexdigest() != segment.sha256:
        raise Failure(422, 'audio-unreadable')
    return bytes(audio)


def _segment_input(backend, conn, account_id, job):
    """The job's key and segment metadata, with deterministic unreadable-input errors as 422 (charged by the worker)."""
    try:
        key = backend.account_key(conn, account_id)
        segment = backend.segment_input(conn, key, account_id, job['segment_uid'], job['generation'])
    except keys.Unavailable:
        raise Failure(503, 'key-unavailable') from None
    except stores.StaleGeneration:
        raise Failure(409, 'stale-generation') from None
    except (InvalidToken, ValueError, TypeError, KeyError, UnicodeError):
        raise Failure(422, 'segment-unreadable') from None
    return key, segment


def register(app, ctx):
    backend = worker.ModuleBackend(ctx.config)

    def run(work):
        return run_in_threadpool(ctx.run, work)

    @app.post(PREFIX + '/state')
    async def state(request: Request):
        _authorize(ctx, request)
        action = _object(await request.body()).get('action')
        if action not in ACTIONS:
            raise invalid('action')

        def work(conn):
            now = ctx.now()
            if action == 'start':
                recovered = backend.recover_running(conn, now, charge=True)
                worker.WorkerState.heartbeat(conn, now)
                return {'recovered': len(recovered)}
            if action == 'stop':
                worker.drop_relay_rows(conn)
                recovered = backend.recover_running(conn, now, charge=False)
                return {'recovered': len(recovered)}
            if action == 'recover':
                recovered = backend.recover_running(conn, now, charge=False)
                return {'recovered': len(recovered)}
            if action == 'heartbeat':
                worker.WorkerState.heartbeat(conn, now)
                return {}
            if action == 'healthy':
                worker.WorkerState.healthy(conn)
                return {}
            until = worker.WorkerState.failed(conn, now)
            return {'paused_until': until}
        return await run(work)

    @app.post(PREFIX + '/claim')
    async def claim(request: Request):
        _authorize(ctx, request)
        _object(await request.body())

        def work(conn):
            now = ctx.now()
            worker.WorkerState.heartbeat(conn, now)
            job = backend.claim(conn, now)
            return {'job': None if job is None else _job_view(job)}
        return await run(work)

    @app.post(JOB + '/renew')
    async def renew(request: Request):
        _authorize(ctx, request)
        job_id = _job_id(request)
        account_id = _account(_object(await request.body()).get('account_id'))

        def work(conn):
            now = ctx.now()
            worker.WorkerState.heartbeat(conn, now)
            return {'state': backend.renew(conn, account_id, job_id, now)}
        return await run(work)

    @app.post(JOB + '/input')
    async def job_input(request: Request):
        _authorize(ctx, request)
        job_id = _job_id(request)
        account_id = _account(_object(await request.body()).get('account_id'))

        def work(conn):
            job = queue.get(conn, account_id, job_id)
            if job is None:
                raise not_found()
            if job['state'] != 'running':
                return {'job': _job_view(job), 'state': job['state'], 'segment': None}
            _key, segment = _segment_input(backend, conn, account_id, job)
            return {'job': _job_view(job), 'state': job['state'], 'segment': _segment_view(segment)}
        return await run(work)

    @app.post(JOB + '/audio')
    async def job_audio(request: Request):
        _authorize(ctx, request)
        job_id = _job_id(request)
        account_id = _account(_object(await request.body()).get('account_id'))

        def read(conn):
            job = queue.get(conn, account_id, job_id)
            if job is None:
                raise not_found()
            if job['state'] != 'running':
                return None, None, None
            key, segment = _segment_input(backend, conn, account_id, job)
            return key, segment, job
        key, segment, job = await run(read)
        if job is None:
            raise Failure(409, 'not-running')
        data = await run_in_threadpool(_run_audio, ctx, account_id, key, segment)
        return Response(data, media_type='application/octet-stream', headers={
            'Cache-Control': 'no-store', 'X-Content-Type-Options': 'nosniff',
            'X-Recap-Sha256': segment.sha256, 'X-Recap-Generation': str(job['generation'])})

    @app.post(JOB + '/speech')
    async def speech(request: Request):
        _authorize(ctx, request)
        job_id = _job_id(request)
        value = _object(await request.body())
        account_id = _account(value.get('account_id'))
        action, fingerprint = value.get('action'), _fingerprint(value.get('fingerprint'))
        if action not in ('load', 'save'):
            raise invalid('action')
        raw = None
        if action == 'save':
            encoded = value.get('body')
            if not isinstance(encoded, str):
                raise invalid('body')
            try:
                raw = base64.b64decode(encoded, validate=True)
            except (ValueError, binascii.Error):
                raise invalid('body') from None

        def work(conn):
            job = queue.get(conn, account_id, job_id)
            if job is None:
                raise not_found()
            try:
                key = backend.account_key(conn, account_id)
                if action == 'load':
                    saved = backend.load_speech(conn, key, account_id, job_id, fingerprint)
                    return {'body': None if saved is None else base64.b64encode(saved).decode('ascii')}
                backend.save_speech(conn, key, account_id, job_id, fingerprint, raw, ctx.now())
            except keys.Unavailable:
                raise Failure(503, 'key-unavailable') from None
            return {'saved': True}
        return await run(work)

    @app.post(JOB + '/complete')
    async def complete(request: Request):
        _authorize(ctx, request)
        job_id = _job_id(request)
        value = _object(await request.body())
        account_id = _account(value.get('account_id'))
        body = value.get('body')
        if not isinstance(body, dict):
            raise invalid('body')

        def read(conn):
            job = queue.get(conn, account_id, job_id)
            if job is None:
                raise not_found()
            if job['state'] != 'running':
                return job, None
            try:
                key = backend.account_key(conn, account_id)
            except keys.Unavailable:
                raise Failure(503, 'key-unavailable') from None
            return job, key
        job, key = await run(read)
        if job['state'] != 'running':
            return {'stored': False, 'state': job['state']}
        if body.get('job_id') != job_id or body.get('segment_uid') != job['segment_uid']:
            raise Failure(422, 'invalid')

        def name_and_seal():
            body['server_time_ms'] = ctx.now()
            try:
                body['naming'] = worker.default_namer(ctx.config.database_path, account_id, body.get('batches') or [],
                                                      config=ctx.config, segment_uid=job['segment_uid'],
                                                      embedding_model=(body.get('diarization') or {}).get('embedding_model'))
                worker.result.validate(body)
            except (ValueError, KeyError, TypeError):
                raise Failure(422, 'invalid') from None
            return stores.seal_result(key, account_id, job_id, worker.result.encode(body))
        sealed = await run_in_threadpool(name_and_seal)

        def store(conn):
            current = queue.get(conn, account_id, job_id)
            if current is None:
                raise not_found()
            if current['state'] != 'running':
                return {'stored': False, 'state': current['state']}
            stored = backend.complete(conn, account_id, job_id, sealed, ctx.now())
            if stored:
                wake.enqueue(conn, account_id, ctx.now())
            return {'stored': bool(stored), 'state': 'done' if stored else current['state']}
        return await run(store)

    @app.post(JOB + '/fail')
    async def fail(request: Request):
        _authorize(ctx, request)
        job_id = _job_id(request)
        value = _object(await request.body())
        account_id = _account(value.get('account_id'))
        kind, code = value.get('kind'), value.get('code')
        if kind not in KINDS:
            raise invalid('kind')
        if kind == 'audio' and code not in queue.AUDIO_ERRORS:
            raise invalid('code')
        if kind == 'fail' and code not in queue.ERRORS:
            raise invalid('code')
        if kind == 'other' and code is not None:
            raise invalid('code')

        def work(conn):
            now = ctx.now()
            job = queue.get(conn, account_id, job_id)
            if job is None:
                return {'state': None}
            if kind == 'audio':
                state = backend.audio_failure(conn, account_id, job_id, code, now)
            elif kind == 'fail':
                state = backend.fail(conn, account_id, job_id, code, now)
            else:
                state = backend.other_failure(conn, account_id, job_id, now)
            if state in ('done', 'failed'):
                wake.enqueue(conn, account_id, now)
            return {'state': state}
        return await run(work)