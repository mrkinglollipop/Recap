"""Verified Apple events; one transaction ends only the affected identity's Apple sessions."""
from fastapi import Request
from fastapi.responses import Response
from starlette.concurrency import run_in_threadpool

from . import apple, apple_tokens, registry, sessions
from .errors import apple_refused, apple_unavailable


def apply(conn, jti, event, now):
    if not conn.execute('INSERT INTO apple_notification VALUES (?, ?) ON CONFLICT DO NOTHING RETURNING 1',
                        (jti, now)).fetchone():
        return
    if event['type'] in ('email-enabled', 'email-disabled'):
        return
    sub = event['sub']
    row = conn.execute('SELECT account_id, refresh_token_sealed FROM apple_identity WHERE sub = ?', (sub,)).fetchone()
    if row is None:
        return
    aid, sealed = row
    for (sid,) in conn.execute("SELECT id FROM session WHERE account_id = ? AND method = 'apple' AND ended_at IS NULL",
                               (aid,)).fetchall():
        sessions.end(conn, sid, now_ms=now)
    if event['type'] == 'consent-revoked':
        conn.execute('UPDATE apple_identity SET revoked_at = ? WHERE sub = ?', (now, sub))
    else:
        apple_tokens.queue(conn, sub, sealed, now)
        conn.execute('DELETE FROM apple_identity WHERE sub = ?', (sub,))
        if not conn.execute('SELECT 1 FROM passkey WHERE account_id = ?', (aid,)).fetchone():
            conn.execute('UPDATE account SET no_method_since = coalesce(no_method_since, ?) WHERE id = ?', (now, aid))


def register(app, ctx):
    @app.post('/v1/apple/notifications')
    async def notification(request: Request):
        payload = registry.body(await request.body())
        token = payload.get('payload')
        try:
            jti, event = await run_in_threadpool(lambda: apple.verify_notification(
                token, keys=ctx.apple_keys, config=ctx.config, now_ms=ctx.now()))
        except apple.AppleUnavailable:
            raise apple_unavailable() from None
        except apple.Refused:
            raise apple_refused(401) from None
        await run_in_threadpool(ctx.run, lambda conn: apply(conn, jti, event, ctx.now()))
        return Response(status_code=204)
