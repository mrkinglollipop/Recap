"""Read-only hosted discovery and allowance for the signed-in account."""
from fastapi import Request
from fastapi.responses import JSONResponse
from starlette.concurrency import run_in_threadpool

from . import hosted_meter, hosted_provider
from .processing import keys
from .objects import sessions_header


def register(app, ctx):
    @app.get('/v1/hosted/usage')
    async def usage(request: Request):
        def work(conn):
            _, account = ctx.authenticate(conn, sessions_header(request))
            state = hosted_meter.usage(conn, ctx.config, account, ctx.now())
            if ctx.config.hosted_enabled and hosted_provider.configured(ctx.config) is not None and keys.available(ctx.config):
                limits = hosted_provider.limits_for(ctx.config)
                state.update(features=list(limits), request_limits=limits)
            elif state['stop_reason'] is None:
                state['stop_reason'] = 'hosted-disabled'
            return state
        return JSONResponse(await run_in_threadpool(ctx.run, work), headers={'Cache-Control': 'no-store'})
