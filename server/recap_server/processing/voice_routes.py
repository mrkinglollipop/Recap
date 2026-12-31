"""The voiceprint routes (contract 4.1 and 4.2), writer only, under the `/v1/processing/` rules (1.1).

- `GET /v1/processing/voices`: `{server_time_ms, library_id, profiles: [{profile_key, revision}], unrebuildable}`.
- `PUT /v1/processing/voices/profiles/{profile_key}`: one document; 409 `stale`, `conflict` or `library-changed`.
- `DELETE /v1/processing/voices/profiles/{profile_key}`: the document and the enrollment audio only it referenced.
- `PUT /v1/processing/voices/enrollments/{enrollment_id}/audio`: raw 16 kHz mono Int16 PCM, 8 to 120 s, with
  `X-Pcm-Sha256` and `X-Recap-Library-Id`.

`X-Recap-Library-Replace: 1` on either PUT replaces a different stored library in the same transaction. Logs name
nothing a request carries; refusals are the usual `{error}` bodies.
"""
from fastapi import Request
from starlette.concurrency import run_in_threadpool

from .. import writers
from ..errors import Failure, invalid, not_writer
from ..objects import sessions_header
from . import voices

API = 1
MIN_CLIENT_API = 1


def _vault(ctx):
    vault = voices.default_vault(ctx.config)  # 1.2's store.Vault; None while the master key is missing
    if vault is None:
        raise voices.unavailable()
    return vault


def _one(request, name):
    values = request.headers.getlist(name)
    return values[0] if len(values) == 1 else None


def _api(request):
    value = _one(request, 'x-recap-processing-api')
    if value is None or not value.isdigit():
        raise invalid('X-Recap-Processing-Api')
    if int(value) < MIN_CLIENT_API:
        raise Failure(426, 'upgrade-required')


def _replace(request):
    value = _one(request, 'x-recap-library-replace')
    if value not in (None, '0', '1'):
        raise invalid('X-Recap-Library-Replace')
    return value == '1'


def register(app, ctx):
    def writer(conn, header, request):
        session_id, account_id = ctx.authenticate(conn, header)
        if not writers.is_writer(conn, account_id, session_id):
            raise not_writer()
        _api(request)
        return account_id, _vault(ctx)

    def answer(body):
        return {'server_time_ms': ctx.now(), **body}

    @app.get('/v1/processing/voices')
    async def list_voices(request: Request):
        header = sessions_header(request)

        def work(conn):
            account_id, vault = writer(conn, header, request)
            return answer(voices.listing(conn, vault, account_id, now_ms=ctx.now()))
        return await run_in_threadpool(ctx.run, work)

    @app.put('/v1/processing/voices/profiles/{profile_key}')
    async def put_profile(request: Request):
        header, raw = sessions_header(request), await request.body()
        key = request.path_params['profile_key']
        reservation = ctx.capacity.reserve(max(4096, len(raw) * 2), 0)

        def work(conn):
            sign_in, vault = writer(conn, header, request)
            replace = _replace(request)
            doc = voices.payload(raw, key)
            ctx.capacity.check()
            from .. import hosted_delete
            scope = hosted_delete.processing_account(conn, sign_in, now_ms=ctx.now())
            if replace:
                for target in sorted({sign_in, scope}):
                    current = voices.library_of(conn, target)
                    if current is not None and current != doc['library_id']:
                        voices.replace_library(conn, vault, target, doc['library_id'])
            voices.put_profile(conn, vault, scope, doc, replace=replace, now_ms=ctx.now())
            return answer({'profile': {'profile_key': key, 'revision': doc['revision']}})
        try:
            return await run_in_threadpool(ctx.run, work)
        finally:
            reservation.release()

    @app.delete('/v1/processing/voices/profiles/{profile_key}')
    async def delete_profile(request: Request):
        header = sessions_header(request)
        key = request.path_params['profile_key']

        def work(conn):
            sign_in, vault = writer(conn, header, request)
            voices._id(key, 'profile_key')
            from .. import hosted_delete
            accounts = {sign_in, hosted_delete.processing_scope(conn, sign_in)}
            deleted = False
            for target in sorted(accounts):
                deleted = voices.delete_profile(conn, vault, target, key, now_ms=ctx.now()) or deleted
            return answer({'deleted': deleted})
        return await run_in_threadpool(ctx.run, work)

    @app.put('/v1/processing/voices/enrollments/{enrollment_id}/audio')
    async def put_enrollment(request: Request):
        header, raw = sessions_header(request), await request.body()
        ident = request.path_params['enrollment_id']
        reservation = ctx.capacity.reserve(max(4096, len(raw) * 2), 1)

        def work(conn):
            sign_in, vault = writer(conn, header, request)
            from .. import hosted_delete
            scope = hosted_delete.processing_scope(conn, sign_in)
            existing_sign_in = conn.execute(
                'SELECT 1 FROM processing_enrollment WHERE account_id = ? AND enrollment_id = ?',
                (sign_in, ident)).fetchone() is not None
            existing_scope = conn.execute(
                'SELECT 1 FROM processing_enrollment WHERE account_id = ? AND enrollment_id = ?',
                (scope, ident)).fetchone() is not None
            if existing_sign_in and not existing_scope:
                target = sign_in
            elif scope != sign_in:
                target = scope
            else:
                target = hosted_delete.processing_account(conn, sign_in, now_ms=ctx.now())
            account_id = target
            if not voices.ENROLLMENT_ID.fullmatch(ident):
                raise invalid('enrollment_id')
            digest = _one(request, 'x-pcm-sha256')
            if digest is None or not voices.HEX64.fullmatch(digest):
                raise invalid('X-Pcm-Sha256')
            library = _one(request, 'x-recap-library-id')
            if library is None or not voices.UUID.fullmatch(library):
                raise invalid('X-Recap-Library-Id')
            if not voices.MIN_PCM_BYTES <= len(raw) <= voices.MAX_PCM_BYTES or len(raw) % 2:
                raise invalid('body')
            replace = _replace(request)
            ctx.capacity.check()
            stored = voices.put_enrollment(conn, vault, account_id, ident, bytes(raw), digest, library.lower(),
                                           replace=replace, now_ms=ctx.now())
            return answer({'enrollment': {'enrollment_id': ident, 'pcm_sha256': digest, 'bytes': len(raw),
                                          'stored': stored}})
        try:
            return await run_in_threadpool(ctx.run, work)
        finally:
            reservation.release()
