"""Sign in with Apple's routes (addendum 3.1, 3.3, 4.2), all under /v1:

- `POST /auth/apple/nonce` (no session): a sign-in nonce, `{nonce, expiresAt}`.
- `POST /auth/apple` (no session): `{identityToken, nonce, user?, authorizationCode?, deviceLabel?}` gives
  `{token, accountId, created}`. A verified sign-in with a live nonce that would need a new account on a closed
  server answers 401 `{error: 'apple-signups-closed'}` and spends the nonce.
- `POST /me/proof/apple/nonce` (bearer): a proof nonce bound to this session. Not in 4.2's table, which names no
  source for the proof nonce; an addition.
- `POST /me/apple` (bearer): fresh proof first, then a verified Apple authorization and its own proof nonce, links Apple.
- `POST /me/proof/apple` (bearer): `{identityToken, nonce, user?}` sets this session's fresh proof. 204.

**Order.** The body is parsed by hand (422 invalid). The token is verified in a worker thread, outside any transaction
(401 apple-refused at sign-in, 403 at proof, 503 apple-unavailable). Only then does one `BEGIN IMMEDIATE` take the nonce
and write. The account comes from the token's `sub`, or for proof from the session; never from anything else the body
says. A `user` that is present must equal the token's `sub`.

**No validated parameters** (objects.py): the routes take only `Request`, so FastAPI never answers before them.

**Threads.** Verification runs on its own small set of worker threads (`apple_threads`), so sign-ins waiting on a slow
key-set fetch can never take the threads that existing sessions' requests need.

**Logs.** Nothing here logs a token, a code, a nonce, a `sub`, an id or an address. A failed code exchange logs its
class name only.
"""
import asyncio
import logging
import weakref

import anyio
from fastapi import Request
from fastapi.responses import Response
from starlette.concurrency import run_in_threadpool

from . import accounts, apple, nonces, registry, sessions, tokens
from .errors import apple_refused, apple_unavailable, invalid
from .objects import sessions_header

LOG = logging.getLogger(__name__)
USER_MAX = 255
CODE_MAX = 512
DEVICE_LABEL_MAX = 200


def _body(raw):
    """The JSON object, strictly (UTF-8, no duplicate keys, no NaN), or 422 invalid on `body`."""
    try:
        payload = apple.strict_json(bytes(raw))
    except Exception:  # noqa: BLE001 - every bad body is one answer
        payload = None
    if not isinstance(payload, dict):
        raise invalid('body')
    return payload


def _optional_text(payload, name, limit, bad):
    value = payload.get(name)
    if value is None:
        return None
    if not isinstance(value, str) or len(value) > limit:
        bad.append(name)
        return None
    return value


def _token_fields(payload, bad):
    token, nonce = payload.get('identityToken'), payload.get('nonce')
    if not isinstance(token, str) or not 0 < len(token) <= apple.TOKEN_MAX:
        bad.append('identityToken')
    if not tokens.well_formed(nonce):
        bad.append('nonce')
    return token, nonce


def sign_in_fields(raw):
    return _sign_in_fields(_body(raw))


def _sign_in_fields(payload):
    bad = []
    token, nonce = _token_fields(payload, bad)
    user = _optional_text(payload, 'user', USER_MAX, bad)
    code = _optional_text(payload, 'authorizationCode', CODE_MAX, bad)
    label = _optional_text(payload, 'deviceLabel', DEVICE_LABEL_MAX, bad)
    if bad:
        raise invalid(*bad)
    return token, nonce, user, code, label


def proof_fields(raw):
    payload = _body(raw)
    bad = []
    token, nonce = _token_fields(payload, bad)
    user = _optional_text(payload, 'user', USER_MAX, bad)
    if bad:
        raise invalid(*bad)
    return token, nonce, user


def register(app, ctx):
    limiters = weakref.WeakKeyDictionary()  # One per event loop: a limiter belongs to the loop that made it.

    def limiter():
        loop = asyncio.get_running_loop()
        found = limiters.get(loop)
        if found is None:
            found = limiters[loop] = anyio.CapacityLimiter(ctx.config.apple_threads)
        return found

    async def verified(token, nonce, user, *, status):
        """The token's Identity, or a refusal with `status` (401 or 403), or 503. Runs outside any transaction."""
        def work():
            return apple.verify_identity_token(token, nonce, keys=ctx.apple_keys, audience=ctx.config.apple_audience,
                                               now_ms=ctx.now(), config=ctx.config)
        outcome = None
        try:
            identity = await anyio.to_thread.run_sync(work, limiter=limiter())
        except apple.AppleUnavailable:
            outcome = apple_unavailable()
        except apple.Refused:
            outcome = apple_refused(status)
        if outcome is not None:
            raise outcome
        if user is not None and user != identity.sub:
            raise apple_refused(status)
        return identity

    @app.post('/v1/auth/apple/nonce')
    async def sign_in_nonce(request: Request):
        """A sign-in nonce. No session; any body is ignored. 429 slowed at `apple_nonce_max` live nonces."""
        def work(conn):
            raw, expires_at = nonces.issue(conn, 'sign-in', None, now_ms=ctx.now(), config=ctx.config)
            return {'nonce': raw, 'expiresAt': expires_at}
        return await run_in_threadpool(ctx.run, work)

    @app.post('/v1/auth/apple')
    async def sign_in(request: Request):
        payload = _body(await request.body())
        token, nonce, user, code, label = _sign_in_fields(payload)
        identity = await verified(token, nonce, user, status=401)

        def work(conn):
            return accounts.sign_in_with_apple(conn, identity, nonce, label, now_ms=ctx.now(), config=ctx.config,
                                               invite_code=payload.get('inviteCode'),
                                               expected_account_id=payload.get('expectedAccountId'))
        signed_in = await run_in_threadpool(ctx.run, work)
        if code is not None:  # After the commit, outside any transaction. Its failure never changes the answer.
            failed = None
            try:
                sealed = await run_in_threadpool(ctx.apple_tokens.exchange, code, identity.sub)
                if sealed is not None:
                    await run_in_threadpool(ctx.apple_tokens.remember, signed_in.account_id, identity.sub, sealed)
            except Exception as error:  # noqa: BLE001
                failed = type(error).__name__
            if failed is not None:
                LOG.warning('apple code exchange failed: %s', failed)
        return {'token': signed_in.token, 'accountId': signed_in.account_id, 'created': signed_in.created}

    @app.post('/v1/me/proof/apple/nonce')
    async def proof_nonce(request: Request):
        """A proof nonce for this session; asking again replaces the last one."""
        header = sessions_header(request)

        def work(conn):
            session_id, _account_id = ctx.authenticate(conn, header)
            raw, expires_at = nonces.issue(conn, 'proof', session_id, now_ms=ctx.now(), config=ctx.config)
            return {'nonce': raw, 'expiresAt': expires_at}
        return await run_in_threadpool(ctx.run, work)

    @app.post('/v1/me/proof/apple')
    async def prove(request: Request):
        """Fresh proof by Apple. 401 before anything else, then 422, then 403 or 503, then 204."""
        header = sessions_header(request)
        await run_in_threadpool(ctx.run, lambda conn: ctx.authenticate(conn, header))
        token, nonce, user = proof_fields(await request.body())
        identity = await verified(token, nonce, user, status=403)

        def work(conn):
            session_id, account_id = ctx.authenticate(conn, header)  # 401 if the session ended meanwhile.
            accounts.prove_with_apple(conn, session_id, account_id, identity, nonce, now_ms=ctx.now())
        await run_in_threadpool(ctx.run, work)
        return Response(status_code=204)


    @app.post('/v1/me/apple')
    async def link_apple(request: Request):
        header = sessions_header(request)

        def admission(conn):
            session_id, _account_id = ctx.authenticate(conn, header)
            sessions.require_fresh_proof(conn, session_id, now_ms=ctx.now())
        await run_in_threadpool(ctx.run, admission)
        raw = await request.body()
        payload = registry.body(raw)
        registry.exact_fields(payload, ('identityToken', 'nonce'), ('user', 'authorizationCode'))
        token, nonce, user = proof_fields(raw)
        bad = []
        code = _optional_text(payload, 'authorizationCode', CODE_MAX, bad)
        if bad:
            raise invalid(*bad)
        identity = await verified(token, nonce, user, status=403)

        def work(conn):
            session_id, account_id = ctx.authenticate(conn, header)
            now = ctx.now()
            sessions.require_fresh_proof(conn, session_id, now_ms=now)
            accounts.link_apple(conn, session_id, account_id, identity, nonce, now_ms=now)
            return account_id
        account_id = await run_in_threadpool(ctx.run, work)
        if code:
            try:
                sealed = await run_in_threadpool(ctx.apple_tokens.exchange, code, identity.sub)
                if sealed is not None:  # Never replace a stored refresh token with nothing.
                    await run_in_threadpool(ctx.apple_tokens.remember, account_id, identity.sub, sealed)
            except Exception as error:
                LOG.warning('apple code exchange failed: %s', type(error).__name__)
        return Response(status_code=204)
