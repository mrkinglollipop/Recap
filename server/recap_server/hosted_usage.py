"""Read-only hosted discovery and allowance for the signed-in account."""
from fastapi import Request
from fastapi.responses import JSONResponse
from starlette.concurrency import run_in_threadpool

from . import hosted_jobs, hosted_meter, hosted_provider
from .objects import sessions_header
from .processing import keys


def register(app, ctx):
    @app.get('/v1/hosted/usage')
    async def usage(request: Request):
        def work(conn):
            _, account = ctx.authenticate(conn, sessions_header(request))
            state = hosted_meter.usage(conn, ctx.config, account, ctx.now())
            if ctx.config.hosted_enabled and keys.available(ctx.config):
                limits = ({**hosted_provider.limits_for(ctx.config), **hosted_provider.ask_limits_for(ctx.config)}
                          if hosted_jobs.available(ctx.config) else {})
                state.update(features=['audio', *limits], request_limits=limits)
            elif state['stop_reason'] is None:
                state['stop_reason'] = 'hosted-disabled'
            return state
        return JSONResponse(await run_in_threadpool(ctx.run, work), headers={'Cache-Control': 'no-store'})
