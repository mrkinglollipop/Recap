"""Authenticated, privacy-limited on-device heat evidence."""
import json
from fastapi import Request
from fastapi.responses import Response
from starlette.concurrency import run_in_threadpool
from . import registry
from .errors import invalid
from .objects import sessions_header

SEVEN_DAYS_MS = 7 * 24 * 60 * 60 * 1000
PAYLOAD_BYTES = 512_000
BODY_BYTES = PAYLOAD_BYTES + 16 * 1024  # The payload plus the envelope around it.

def payload(raw):
    body = registry.body(raw)
    registry.exact_fields(body, ('kind', 'recorded_at', 'build', 'payload'))
    kind, recorded_at, build, value = (body.get(k) for k in ('kind', 'recorded_at', 'build', 'payload'))
    if kind not in ('metric', 'diagnostic', 'mark'): raise invalid('kind')
    if type(recorded_at) is not int or recorded_at < 0: raise invalid('recorded_at')
    if not isinstance(build, str) or not 0 < len(build) <= 40: raise invalid('build')
    if not isinstance(value, dict): raise invalid('payload')
    try: encoded = json.dumps(value, separators=(',', ':'), allow_nan=False)
    except (TypeError, ValueError): raise invalid('payload') from None
    if len(encoded.encode()) > PAYLOAD_BYTES: raise invalid('payload')
    return kind, recorded_at, build, encoded

def register(app, ctx):
    @app.post('/v1/diagnostics/metrics', status_code=204)
    async def metrics(request: Request):
        raw, header = await request.body(), sessions_header(request)
        def work(conn):
            # Authenticate before reading the body, so a caller with no session learns nothing about the format.
            _session_id, account_id = ctx.authenticate(conn, header)
            fields = payload(raw)
            now = ctx.now()
            conn.execute('DELETE FROM diagnostic_metric WHERE account_id=? AND received_at<?', (account_id, now - SEVEN_DAYS_MS))
            conn.execute('INSERT INTO diagnostic_metric(account_id,kind,recorded_at,build,payload,received_at) VALUES(?,?,?,?,?,?)', (account_id, *fields, now))
        await run_in_threadpool(ctx.run, work)
        return Response(status_code=204)
