"""Read-only hosted discovery and allowance for the signed-in account."""
from fastapi import Request
from fastapi.responses import JSONResponse
from starlette.concurrency import run_in_threadpool

from . import hosted_meter
from .objects import sessions_header


def register(app, ctx):
    @app.get('/v1/hosted/usage')
    async def usage(request: Request):
        def work(conn):
            _, account = ctx.authenticate(conn, sessions_header(request))
            return hosted_meter.usage(conn, ctx.config, account, ctx.now())
        return JSONResponse(await run_in_threadpool(ctx.run, work), headers={'Cache-Control': 'no-store'})
