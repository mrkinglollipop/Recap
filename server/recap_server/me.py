"""Account routes (addendum 3.3, 3.5, 3.6): one write transaction per request.

The account always comes from the bearer session. Authentication and role/proof checks precede parsing and lookups.
Only Request parameters are declared, so the framework cannot pre-empt that order with validation.
"""
import uuid

from fastapi import Request
from fastapi.responses import Response
from starlette.concurrency import run_in_threadpool

from . import events, registry, sessions, writers
from .errors import invalid, not_found, not_writer
from .objects import sessions_header


def register(app, ctx):
    def writer(conn, account_id, session_id):
        if not writers.is_writer(conn, account_id, session_id):
            raise not_writer()

    def label(conn, session_id):
        return conn.execute('SELECT device_label FROM session WHERE id = ?', (session_id,)).fetchone()[0]

    @app.get('/v1/me/sessions')
    async def list_sessions(request: Request):
        header = sessions_header(request)

        def work(conn):
            session_id, account_id = ctx.authenticate(conn, header)
            rows = conn.execute('SELECT id, device_label, method, created_at, last_used_at FROM session '
                                'WHERE account_id = ? AND ' + sessions.LIVE +
                                ' ORDER BY id = ? DESC, last_used_at DESC, id',
                                (account_id, ctx.now() - sessions.IDLE_MS, session_id)).fetchall()
            return {'sessions': [{'id': i, 'deviceLabel': l, 'method': m, 'createdAt': c, 'lastUsedAt': u,
                                  'current': i == session_id, 'writer': writers.is_writer(conn, account_id, i)}
                                 for i, l, m, c, u in rows]}
        return await run_in_threadpool(ctx.run, work)

    @app.delete('/v1/me/sessions/{session_id}')
    async def end_session(request: Request):
        header = sessions_header(request)
        target = request.path_params['session_id']

        def work(conn):
            session_id, account_id = ctx.authenticate(conn, header)
            now = ctx.now()
            if target == 'current' or target == session_id:
                target_id, target_label = session_id, label(conn, session_id)
            else:
                sessions.require_fresh_proof(conn, session_id, now_ms=now)  # R128: before even id validation.
                try:
                    if str(uuid.UUID(target)) != target:
                        raise ValueError
                except ValueError:
                    raise not_found() from None
                row = conn.execute('SELECT id, device_label, ended_at FROM session WHERE account_id = ? AND id = ?',
                                   (account_id, target)).fetchone()
                if row is None:
                    raise not_found()
                if row[2] is not None:
                    return
                target_id, target_label = row[:2]
            sessions.end(conn, target_id, now_ms=now)
            events.record(conn, account_id, 'session-ended', now_ms=now, session_id=session_id,
                          device_label=target_label)
        await run_in_threadpool(ctx.run, work)
        return Response(status_code=204)

    @app.post('/v1/me/writer')
    async def claim(request: Request):
        header = sessions_header(request)

        def work(conn):
            session_id, account_id = ctx.authenticate(conn, header)
            now = ctx.now()
            sessions.require_fresh_proof(conn, session_id, now_ms=now)
            if not writers.is_writer(conn, account_id, session_id):
                writers.assign(conn, account_id, session_id, now_ms=now)
                events.record(conn, account_id, 'writer-claimed', now_ms=now, session_id=session_id,
                              device_label=label(conn, session_id))
        await run_in_threadpool(ctx.run, work)
        return Response(status_code=204)

    @app.post('/v1/me/events/ack')
    async def acknowledge(request: Request):
        raw = await request.body()
        header = sessions_header(request)

        def work(conn):
            session_id, account_id = ctx.authenticate(conn, header)
            payload = registry.body(raw)
            registry.exact_fields(payload, ('upTo',))
            up_to = payload['upTo']
            if type(up_to) is not int or up_to < 0:
                raise invalid('upTo')
            # Clamp in Python too, so arbitrarily large JSON integers never overflow SQLite's integer binding.
            highest = conn.execute('SELECT coalesce(max(id), 0) FROM account_event WHERE account_id = ?',
                                   (account_id,)).fetchone()[0]
            events.ack(conn, account_id, session_id, min(up_to, highest))
        await run_in_threadpool(ctx.run, work)
        return Response(status_code=204)

    @app.get('/v1/me/keys')
    async def list_keys(request: Request):
        header = sessions_header(request)

        def work(conn):
            _session_id, account_id = ctx.authenticate(conn, header)
            return registry.list_keys(conn, account_id)
        return await run_in_threadpool(ctx.run, work)

    @app.post('/v1/me/keys')
    async def add_key(request: Request):
        raw = await request.body()
        header = sessions_header(request)

        def work(conn):
            session_id, account_id = ctx.authenticate(conn, header)
            writer(conn, account_id, session_id)
            key_id, supersedes, held, ordinal = registry.registration_fields(registry.body(raw))
            if held:
                sessions.require_fresh_proof(conn, session_id, now_ms=ctx.now())
            return registry.register(conn, account_id, key_id, supersedes=supersedes, held=held, ordinal=ordinal,
                                     now_ms=ctx.now(), config=ctx.config)
        return await run_in_threadpool(ctx.run, work)

    @app.post('/v1/me/keys/fresh')
    async def fresh(request: Request):
        raw = await request.body()
        header = sessions_header(request)

        def work(conn):
            session_id, account_id = ctx.authenticate(conn, header)
            return registry.start_fresh(conn, account_id, session_id, registry.body(raw), now_ms=ctx.now())
        return await run_in_threadpool(ctx.run, work)

    @app.put('/v1/me/keys/links')
    async def link(request: Request):
        raw = await request.body()
        header = sessions_header(request)

        def work(conn):
            session_id, account_id = ctx.authenticate(conn, header)
            writer(conn, account_id, session_id)
            return registry.put_link(conn, account_id, registry.body(raw), now_ms=ctx.now())
        return await run_in_threadpool(ctx.run, work)

    @app.get('/v1/me/recovery')
    async def get_recovery(request: Request):
        header = sessions_header(request)

        def work(conn):
            _session_id, account_id = ctx.authenticate(conn, header)
            return registry.get_recovery(conn, account_id)
        return await run_in_threadpool(ctx.run, work)

    @app.put('/v1/me/recovery')
    async def put_recovery(request: Request):
        raw = await request.body()
        header = sessions_header(request)

        def work(conn):
            session_id, account_id = ctx.authenticate(conn, header)
            values = request.headers.getlist('x-recap-key-id')
            key_id = registry._hex({'X-Recap-Key-Id': values[0] if len(values) == 1 else None}, 'X-Recap-Key-Id')
            return registry.put_recovery(conn, account_id, session_id, key_id, registry.body(raw), now_ms=ctx.now())
        return await run_in_threadpool(ctx.run, work)
