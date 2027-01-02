"""Read-only hosted discovery and allowance for the signed-in account."""
from fastapi import Request
from fastapi.responses import JSONResponse
from starlette.concurrency import run_in_threadpool

from . import hosted_jobs, hosted_meter, hosted_provider
from .errors import not_found
from .objects import sessions_header


def advertised(config):
    """What this server offers right now, without any account data."""
    if not hosted_jobs.audio_available(config):
        return {'features': [], 'request_limits': {}}
    limits = ({**hosted_provider.limits_for(config), **hosted_provider.ask_limits_for(config)}
              if hosted_provider.configured(config) is not None else {})
    return {'features': ['audio', *limits], 'request_limits': limits}


def register(app, ctx):
    @app.get('/v1/hosted/capabilities')
    async def capabilities(request: Request):
        """Public: the join screen must not promise features this server does not offer."""
        if not ctx.config.hosted_enabled:
            raise not_found()

        def work(conn):
            offered = advertised(ctx.config)
            stopped = ('spending-paused' if hosted_meter.spending_paused(conn, ctx.config) else
                       'hosted-disabled' if not offered['features'] else None)
            return {'features': offered['features'], 'stop_reason': stopped}
        return JSONResponse(await run_in_threadpool(ctx.run, work), headers={'Cache-Control': 'no-store'})

    @app.get('/v1/hosted/usage')
    async def usage(request: Request):
        def work(conn):
            _, account = ctx.authenticate(conn, sessions_header(request))
            state = hosted_meter.usage(conn, ctx.config, account, ctx.now())
            offered = advertised(ctx.config)
            state.update(features=offered['features'], request_limits=offered['request_limits'])
            if not offered['features'] and state['stop_reason'] is None:
                state['stop_reason'] = 'hosted-disabled'
            return state
        return JSONResponse(await run_in_threadpool(ctx.run, work), headers={'Cache-Control': 'no-store'})
