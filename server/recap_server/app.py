"""The HTTP API (accounts-addendum.md 4.2). JSON only, everything under /v1.

Every refusal is `{error: code}` (plus optional static `message` and `fields` for bad input). Nothing a request carries
(a token, an account id, an object key, a hash, the client's address) is ever logged or echoed in an error; unexpected
failures log only their class name, with no traceback.

SV1's routes: `GET /v1/health`, `GET /v1/me`, `GET /v1/objects` and `PUT`, `HEAD`, `GET`, `DELETE`
`/v1/objects/{key}` (objects.py). SV2's: `POST /v1/auth/apple/nonce`, `POST /v1/auth/apple`,
`POST /v1/me/proof/apple/nonce` and `POST /v1/me/proof/apple` (auth.py). Only `POST /v1/auth/apple` creates an account
or starts a session, through `accounts.sign_in_with_apple`. SV3 adds keys, recovery wraps, writer claims,
Signed-in iPhones and event acknowledgement (me.py), and linking Apple (auth.py).

Apple's key set is fetched through the `apple_fetch` seam (`apple.http_fetch` in production), never at startup and never
inside a write transaction.
"""
import asyncio
import json
import logging
import os
import shutil
import contextlib
import re
from contextlib import asynccontextmanager
from dataclasses import dataclass, field
from typing import Callable

from fastapi import FastAPI, Request
from fastapi.exceptions import RequestValidationError
from fastapi.responses import JSONResponse
from starlette.concurrency import run_in_threadpool
from starlette.exceptions import HTTPException as StarletteHTTPException
from starlette.routing import Route

from . import clock as clocks
from .processing import first_recap_requests
from .capacity import Capacity
from .supervisor import Supervisor
from . import (privacy, apple, apple_tokens, apple_notifications, deletion, passkeys, auth, db, epoch, events,
               footnote_claims, footnote_voices, me, migrate, mirror, mirror_audio, mirror_profiles, objects, sessions, storage as storages, writers, mcp_endpoint, oauth, feed, push,
               diagnostics, phone_diagnostics, sharing, semantic_routes, semantic_search)
from .config import Config
from .errors import Failure, busy

LOG = logging.getLogger(__name__)
RETRY_AFTER = '5'
CLOSE = (b'connection', b'close')  # The rest of a body not read must not be taken for the next request.


async def _answer(send, status, code, *headers):
    body = json.dumps({'error': code}, separators=(',', ':')).encode()
    await send({'type': 'http.response.start', 'status': status,
                'headers': [(b'content-type', b'application/json'), (b'content-length', str(len(body)).encode()), *headers]})
    await send({'type': 'http.response.body', 'body': body})


def object_put(scope):
    """An object PUT streams its own body (objects.py). Nothing else may see it whole."""
    return scope.get('method') == 'PUT' and scope['path'].startswith('/v1/objects/')


async def _whole_body(scope, receive, send, limit, seconds):
    """A `receive` that gives the whole body at once, or None if the request has been answered or its sender has gone.
    uvicorn has no time limit on a body, so `seconds` is the only limit there is."""
    declared = dict(scope.get('headers') or []).get(b'content-length')
    if declared is not None and (not declared.isdigit() or int(declared) > limit):
        await _answer(send, 413, 'too-large', CLOSE)
        return None
    body = bytearray()  # One buffer, so a body sent in tiny pieces costs no more than one sent at once.
    try:
        async with asyncio.timeout(seconds):
            while True:
                message = await receive()
                if message['type'] != 'http.request':
                    return None
                body += message.get('body', b'')
                if len(body) > limit:
                    await _answer(send, 413, 'too-large', CLOSE)
                    return None
                if not message.get('more_body'):
                    break
    except TimeoutError:
        await _answer(send, 408, 'too-slow', CLOSE)
        return None
    whole = [{'type': 'http.request', 'body': bytes(body), 'more_body': False}]

    async def replay():
        return whole.pop() if whole else await receive()
    return replay


class BodyLimit:
    """Buffer within `small_body` and `small_body_seconds`, before routes run. Mirror PUTs use their larger
    transcript-sized cap. Object PUTs pass straight through and stream under their own limits."""

    def __init__(self, app, limit, seconds, mirror_limit=None):
        self.app = app
        self.limit = limit
        self.seconds = seconds
        self.mirror_limit = mirror_limit

    async def __call__(self, scope, receive, send):
        if scope['type'] != 'http' or object_put(scope):
            return await self.app(scope, receive, send)
        if scope.get('method') == 'PUT' and (re.fullmatch(r'/v1/hosted/jobs/[^/]+', scope['path'])
                                               or re.fullmatch(r'/v1/hosted/ask/[^/]+/rounds/[^/]+', scope['path'])):
            return await self.app(scope, receive, send)  # Authenticate before reading the bounded request body.
        if scope['path'] == first_recap_requests.PREFIX or scope['path'].startswith(first_recap_requests.PREFIX + '/'):
            # These handlers authenticate the pilot writer before reading their own bounded bodies.
            return await self.app(scope, receive, send)
        limit = self.limit
        if scope['path'].startswith('/v1/processing/'):  # Cloud processing (contract 1.1): bounded chunks and audio.
            chunk = scope.get('method') == 'PUT' and re.search(r'/(?:chunks/[^/]+|audio)\Z', scope['path'])
            limit = 4 * 1024 * 1024 if chunk else 1024 * 1024
        elif scope.get('method') == 'PUT' and re.fullmatch(r'/v1/mirror/conversations/[^/]+/audio/chunks/[^/]+', scope['path']):
            limit = mirror_audio.CHUNK_BYTES  # MCP6s: bounded, independently retryable media segments.
        elif scope.get('method') == 'PUT' and (scope['path'] in ('/v1/mirror/account', '/v1/mirror/health')
                                               or scope['path'].startswith('/v1/mirror/conversations/')
                                               or scope['path'].startswith('/v1/shares/')
                                               or scope['path'].startswith('/v1/mirror/people/')):
            limit = self.mirror_limit if self.mirror_limit is not None else limit
        elif scope.get('method') == 'POST' and scope['path'] == '/mcp':
            limit = max(limit, feed.TEXT_BYTES + 16 * 1024)
        elif scope.get('method') == 'POST' and scope['path'] == footnote_voices.PATH:
            limit = max(limit, 64 * 1024)  # Footnote voices: one 256-number embedding a call.
        elif scope.get('method') == 'POST' and scope['path'] in ('/v1/me/passkeys', '/v1/apple/notifications'):
            limit = max(limit, 8 * 1024)
        elif scope.get('method') == 'POST' and scope['path'] == '/v1/stt-relay/result':
            # A relay Mac's sealed answer: one span's words with times (past the 4 KiB small-body cap) or a segment's voices.
            from .processing import relay
            limit = max(limit, relay.MAX_RESULT_BODY)
        elif scope.get('method') == 'POST' and scope['path'] == '/v1/diagnostics/metrics':
            limit = max(limit, diagnostics.BODY_BYTES)  # The route takes a 512 KB payload; MetricKit reports exceed the small cap.
        elif scope.get('method') == 'PUT' and phone_diagnostics.CHUNK_ROUTE.fullmatch(scope['path']):
            limit = phone_diagnostics.CHUNK_BODY_BYTES  # DIAG1: one compressed 4 MiB slice of the phone's copy.
        whole = await _whole_body(scope, receive, send, limit, self.seconds)
        if whole is not None:
            await self.app(scope, whole, send)


class QuietFailures:
    """Answers an unexpected failure with `{error: server}` and logs only its class name. FastAPI's own handler for
    Exception re-raises afterwards, and the web server then logs a traceback that can quote what a request carried."""

    def __init__(self, app):
        self.app = app

    async def __call__(self, scope, receive, send):
        if scope['type'] != 'http':
            return await self.app(scope, receive, send)
        started = False

        async def noting(message):
            nonlocal started
            if message['type'] == 'http.response.start':
                started = True
            await send(message)
        try:
            await self.app(scope, receive, noting)
        except Exception as error:  # noqa: BLE001 - the last place anything can be caught
            LOG.error('request failed: %s', type(error).__name__)
            if not started:
                body = json.dumps({'error': 'server'}).encode()
                await send({'type': 'http.response.start', 'status': 500,
                            'headers': [(b'content-type', b'application/json'), (b'content-length', str(len(body)).encode())]})
                await send({'type': 'http.response.body', 'body': body})


@dataclass
class Context:
    """What the routes share. `inflight` is touched only on the event loop (one worker, addendum 4.1)."""
    config: Config
    clock: object
    storage: storages.Storage
    free_bytes: Callable[[], int]
    free_inodes: Callable[[], int]
    capacity: Capacity
    apple_keys: object = None  # apple.AppleKeys: Apple's key set, cached for this process.
    push_notify: object = None
    audio_probe: object = None
    audio_probe_global: object = field(default_factory=lambda: asyncio.Semaphore(8), repr=False)
    audio_probe_accounts: dict = field(default_factory=dict, repr=False)
    apple_tokens: object = None
    passkey_rate_key: bytes = field(default_factory=lambda: os.urandom(32), repr=False)
    semantic_engine: semantic_search.SemanticSearch | None = field(default=None, repr=False)
    semantic_slot: asyncio.Semaphore = field(default_factory=lambda: asyncio.Semaphore(1), repr=False)
    inflight: dict = field(default_factory=dict)
    supervisor: Supervisor = field(default_factory=Supervisor)

    @property
    def database(self):
        return self.config.database_path

    def run(self, work):
        """One `BEGIN IMMEDIATE` transaction, in the calling worker thread. A deliberate refusal still commits (a
        session's `last_used_at`); anything else rolls back. Losing the wait for the write lock answers 503 busy. An
        unexpected failure ends here, as its class name, and answers 500 server: the framework would otherwise log
        the exception's text, which for a database error can quote a row."""
        try:
            with db.transaction(self.database, busy_timeout_ms=self.config.busy_timeout_ms) as conn:
                try:
                    return work(conn)
                except Failure:
                    conn.execute('COMMIT')
                    raise
        except Failure:
            raise
        except Exception as error:  # noqa: BLE001
            if db.is_busy(error):
                raise busy() from None
            if db.is_full(error):
                raise Failure(507, 'disk-low') from None
            LOG.error('request failed: %s', type(error).__name__)
        raise Failure(500, 'server')  # Outside the handler, so it carries no trace of the original.

    def now(self):
        return self.clock.now_ms()

    def authenticate(self, conn, header):
        return sessions.authenticate(conn, header, now_ms=self.now())


UNREPORTED_INODES = 1 << 62


def statvfs_free_inodes(path):
    """Free inodes for an unprivileged process (`f_favail`). A filesystem that reports no inode table at all
    (`f_files` 0, as btrfs does) has no inode limit to run out of."""
    stats = os.statvfs(path)
    return stats.f_favail if stats.f_files else UNREPORTED_INODES


def startup(config, storage, clock=clocks.SYSTEM):
    """Before the server takes a request: the SQLite version, a migrated database, then the sweep (storage.py)."""
    db.check_version()
    if not config.database_path.is_file():
        raise RuntimeError('No database. Run `recap-server migrate` first.')
    if migrate.pending(config.database_path):
        raise RuntimeError('The database needs migrations. Run `recap-server migrate` first.')
    mirror.ensure_key(config)
    # Startup must not wait on object-store requests. The hourly maintenance pass performs that bounded batch.
    deletion.run_due(config, storage, now_ms=clock.now_ms(), object_store=False)
    from .processing import first_recaps
    first_recaps.maintain(config, clock.now_ms(), startup=True)
    with db.transaction(config.database_path, busy_timeout_ms=config.busy_timeout_ms) as conn:
        first_recaps.announce_sends(conn, config, clock.now_ms())
    first_recap_requests.maintain(config, clock.now_ms())
    return storages.sweep(config.database_path, storage, now_ms=clock.now_ms())


def create_app(config: Config, *, clock=None, free_bytes=None, free_inodes=None, storage=None,
               apple_fetch=None, apple_post=None, push_notify=None, audio_probe=None) -> FastAPI:
    """`apple_fetch(url, *, timeout, max_bytes) -> bytes` is the network seam for Apple's key set; production uses
    `apple.http_fetch`. Building the app fetches nothing."""
    db.check_version()
    if config.passkey_rp_id != 'localhost' and not re.fullmatch(
            r'[a-z0-9](?:[a-z0-9-]*[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]*[a-z0-9])?)+', config.passkey_rp_id):
        raise ValueError('Invalid passkey relying party')
    passkeys.warm()
    clock = clock or clocks.SYSTEM
    storage = storage or storages.Storage(config.objects_dir)
    if free_bytes is None:
        def free_bytes():
            return shutil.disk_usage(config.data_dir).free
    if free_inodes is None:
        def free_inodes():
            return statvfs_free_inodes(config.data_dir)
    capacity = Capacity(free_bytes, free_inodes, config.disk_floor, config.inode_floor)
    ctx = Context(config=config, clock=clock, storage=storage, free_bytes=free_bytes, free_inodes=free_inodes,
                  capacity=capacity, apple_keys=apple.AppleKeys(apple_fetch or apple.http_fetch, clock, config))
    ctx.push_notify = push_notify if push_notify is not None else push.APNs(config, clock)
    ctx.audio_probe = audio_probe if audio_probe is not None else feed.inspect_audio_async
    mcp_server, mcp_app = mcp_endpoint.create_server(ctx)
    # Footnote voices: their own endpoint, for connections switched on by name only (footnote_voices.py).
    voices_server = footnote_voices.create_server(ctx, mcp_endpoint.RecapTokenVerifier(ctx, voices=True))

    ctx.apple_tokens = apple_tokens.AppleTokens(config, clock, apple_post or apple.http_post, ctx.apple_keys)
    if config.server_keys_file is not None:
        ctx.passkey_rate_key = ctx.apple_tokens.keys().rate_key()

    from . import hosted_ask, hosted_jobs

    async def maintenance():
        while True:
            await asyncio.sleep(config.maintenance_seconds)
            # Hydration reserves against the same Capacity as uploads, so the two together keep the disk floor.
            for work in (lambda: deletion.run_due(config, storage, now_ms=clock.now_ms(), capacity=capacity),
                         lambda: hosted_jobs.sweep(ctx),
                         lambda: hosted_ask.sweep(ctx),
                         ctx.apple_tokens.retry, lambda: phone_diagnostics.sweep(config, clock.now_ms()),
                         lambda: first_recaps.maintain(config, clock.now_ms()),
                         lambda: first_recap_requests.maintain(config, clock.now_ms()),
                         lambda: footnote_voices.maintain(config, clock.now_ms()),
                         lambda: footnote_claims.maintain(config, clock.now_ms())):
                try:
                    await run_in_threadpool(work)
                except Exception as error:
                    LOG.error('maintenance failed: %s', type(error).__name__)

    async def wakes():
        # The worker has no network; it records processing-done wakes for this process to send (processing/wake.py).
        from .processing import routes as processing_routes
        while True:
            await asyncio.sleep(config.wake_seconds)
            try:
                await run_in_threadpool(processing_routes.send_wakes, ctx)
            except Exception as error:
                LOG.error('wakes failed: %s', type(error).__name__)

    async def semantic_backfill(engine):
        while True:
            await asyncio.sleep(semantic_search.BACKFILL_SECONDS)
            try:
                await run_in_threadpool(engine.backfill_tick)
            except Exception as error:
                LOG.error('semantic backfill failed: %s', type(error).__name__)

    @asynccontextmanager
    async def lifespan(_app):
        await run_in_threadpool(startup, config, storage, clock)
        semantic_engine = semantic_search.SemanticSearch(config)
        ctx.semantic_engine = semantic_engine
        # The SDK manager is single-use. A fresh transport also supports a host restarting this app's lifespan.
        mcp_route.app = mcp_endpoint.http_app(mcp_server, ctx)
        voices_route.app = mcp_endpoint.http_app(voices_server, ctx, path=footnote_voices.PATH)
        tasks = [asyncio.create_task(maintenance()), asyncio.create_task(wakes()),
                 asyncio.create_task(semantic_backfill(semantic_engine))]
        if ctx.config.hosted_enabled:
            tasks.append(asyncio.create_task(hosted_jobs.worker(ctx)))
        try:
            async with mcp_server.session_manager.run(), voices_server.session_manager.run():
                yield
        finally:
            for task in tasks:
                task.cancel()
            for task in tasks:
                with contextlib.suppress(asyncio.CancelledError):
                    await task
            await ctx.supervisor.drain(config.shutdown_drain_seconds)
            await run_in_threadpool(semantic_engine.close)
            ctx.semantic_engine = None

    app = FastAPI(title='Recap', docs_url=None, redoc_url=None, openapi_url=None, lifespan=lifespan,
                  redirect_slashes=False)
    app.state.context = ctx
    app.add_middleware(BodyLimit, limit=config.small_body, seconds=config.small_body_seconds,
                       mirror_limit=config.mirror_body)
    app.add_middleware(QuietFailures)

    @app.exception_handler(Failure)
    async def _failure(_request, failure: Failure):
        headers = {'Retry-After': RETRY_AFTER} if failure.status == 503 else {}
        if _request.url.path.startswith('/v1/hosted/'):
            headers['Cache-Control'] = 'no-store'
        return JSONResponse(failure.body(), status_code=failure.status, headers=headers)

    @app.exception_handler(RequestValidationError)
    async def _bad_request(_request, error: RequestValidationError):
        fields = []
        for problem in error.errors():
            loc = [part for part in problem.get('loc', ()) if isinstance(part, str) and part != 'body']
            fields.append(loc[-1] if loc else 'body')
        return JSONResponse(Failure(422, 'invalid', fields).body(), status_code=422)

    @app.exception_handler(StarletteHTTPException)
    async def _http(_request, error: StarletteHTTPException):
        code = {404: 'not-found', 405: 'not-allowed'}.get(error.status_code, 'unknown')
        return JSONResponse({'error': code}, status_code=error.status_code)

    @app.exception_handler(Exception)
    async def _unexpected(_request, error: Exception):
        LOG.error('request failed: %s', type(error).__name__)
        return JSONResponse({'error': 'server'}, status_code=500)

    @app.get('/v1/health')
    async def health(request: Request):
        """No session or account data: 200 with a usable database and capacity at or above its floors; otherwise
        503 database-unavailable for a database failure, or disk-low for insufficient capacity."""
        def check():
            try:
                conn = db.connect(config.database_path, busy_timeout_ms=config.busy_timeout_ms)
                try:
                    conn.execute('SELECT 1 FROM server WHERE one = 1').fetchone()
                finally:
                    conn.close()
            except Exception as error:  # noqa: BLE001
                LOG.error('health database check failed: %s', type(error).__name__)
                raise Failure(503, 'database-unavailable', message='The database is unavailable.') from None
            try:
                return free_bytes() >= config.disk_floor and free_inodes() >= config.inode_floor
            except Exception as error:  # noqa: BLE001
                LOG.error('health check failed: %s', type(error).__name__)
                return False
        if not await run_in_threadpool(check):
            raise Failure(503, 'disk-low')
        return {'ok': True}

    @app.get('/v1/me')
    async def whoami(request: Request):
        """`{accountId, epoch, writer, methods, events}`. SV4 adds deletion state (addendum 4.2)."""
        header = objects.sessions_header(request)

        def work(conn):
            session_id, account_id = ctx.authenticate(conn, header)
            return {'accountId': account_id, 'epoch': epoch.current(conn),
                    'writer': writers.is_writer(conn, account_id, session_id),
                    'methods': {
                        'apple': conn.execute('SELECT 1 FROM apple_identity WHERE account_id = ? AND revoked_at IS NULL',
                                              (account_id,)).fetchone() is not None,
                        'passkeys': conn.execute('SELECT count(*) FROM passkey WHERE account_id = ?',
                                                 (account_id,)).fetchone()[0]},
                    'deletion': deletion.state(conn, account_id),
                    'events': events.unseen(conn, account_id, session_id, limit=config.events_max)}
        return await run_in_threadpool(ctx.run, work)

    objects.register(app, ctx)
    auth.register(app, ctx)
    from . import hosted_ask, hosted_delete, hosted_usage
    hosted_usage.register(app, ctx)
    hosted_delete.register(app, ctx)
    hosted_jobs.register(app, ctx, read_envelope=first_recap_requests.read_envelope)
    hosted_ask.register(app, ctx, read_envelope=first_recap_requests.read_envelope)
    me.register(app, ctx)
    mirror.register(app, ctx)
    semantic_routes.register(app, ctx)
    mirror_profiles.register(app, ctx)  # PRF1 slice 5: people and pet profiles.
    mirror_audio.register(app, ctx)  # MCP6s audio routes.
    from .processing import first_recaps, routes as processing_routes
    processing_routes.register(app, ctx)
    first_recaps.register(app, ctx)
    diagnostics.register(app, ctx)
    phone_diagnostics.register(app, ctx)  # DIAG1: Send diagnostics.
    oauth.register(app, ctx)
    feed.register(app, ctx)
    sharing.register(app, ctx)  # SHR1: family and shared recaps.
    from .processing import voice_routes
    voice_routes.register(app, ctx)  # Cloud stage 1, track 1.5: voiceprints.
    footnote_voices.register_phone_routes(app, ctx)  # Footnote-named people for the phone.
    from .processing import relay as stt_relay
    stt_relay.register(app, ctx)  # Optional Mac relays transcribe before the provider; the server can transcribe locally.
    privacy.register(app)  # The App Store privacy policy page.
    from . import hosted_invite_page
    hosted_invite_page.register(app, ctx)  # The tappable invitation page for hosted testers.
    app.state.mcp_server = mcp_server
    mcp_route = Route('/mcp', endpoint=mcp_app, methods=['GET', 'POST', 'DELETE'])
    app.router.routes.append(mcp_route)
    voices_route = Route(footnote_voices.PATH, endpoint=mcp_endpoint.http_app(voices_server, ctx, path=footnote_voices.PATH),
                         methods=['GET', 'POST', 'DELETE'])
    app.router.routes.append(voices_route)
    passkeys.register(app, ctx)
    deletion.register(app, ctx)
    apple_notifications.register(app, ctx)
    return app
