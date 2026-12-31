"""Durable, writer-scoped hosted recap and summary jobs."""
import asyncio
import hashlib
import logging
import uuid
from dataclasses import dataclass, field

from fastapi import Request
from fastapi.responses import JSONResponse, Response
from starlette.concurrency import run_in_threadpool

from . import hosted_delete, hosted_meter, hosted_provider, registry, writers
from .config import DAY_MS, HOUR_MS
from .errors import Failure, busy, invalid, not_found, not_writer
from .objects import sessions_header
from .processing import keys

PATH = '/v1/hosted/jobs'
REQUEST_MS = 72 * HOUR_MS
RESULT_MS = 7 * DAY_MS
SEND_MS = (hosted_provider.SEND_SECONDS + 5 * 60) * 1000
PARTS = frozenset(str(i) for i in range(1, 65))
LOG = logging.getLogger(__name__)
NO_STORE = {'Cache-Control': 'no-store'}


def _uuid(raw, name='job_id'):
    try:
        if str(uuid.UUID(raw)) == raw:
            return raw
    except (ValueError, AttributeError, TypeError):
        pass
    raise invalid(name)


def _unknown():
    return Failure(404, 'hosted-job-not-found')


def _job(conn, account, job):
    row = conn.execute('SELECT kind,state,part_count,error,expires_at,digest,scope_id,outcome FROM hosted_job '
                       'WHERE account_id=? AND id=?', (account, job)).fetchone()
    return dict(zip(('kind', 'state', 'part_count', 'error', 'expires_at_ms', 'digest', 'scope', 'outcome'), row)) if row else None


def _view(row, job):
    return {'job': {'job_id': job, **{name: row[name] for name in
                                    ('kind', 'state', 'part_count', 'error', 'expires_at_ms')}}}


def _gate(conn, ctx, request):
    session, account = ctx.authenticate(conn, sessions_header(request))
    enrollment = conn.execute('SELECT admission_epoch FROM hosted_enrollment WHERE account_id=?', (account,)).fetchone()
    if enrollment is None:
        raise not_found()
    if not writers.is_writer(conn, account, session):
        raise not_writer()
    return account, enrollment[0]


def release_unsent(conn, account, job=None):
    """Drop only holds for work proven never dispatched; callers may now erase its owning rows."""
    clause = '' if job is None else ' AND j.id=?'
    params = (account,) if job is None else (account, job)
    parts = conn.execute(
        'SELECT j.kind,j.id,p.part FROM hosted_job j JOIN hosted_job_part p '
        'ON p.account_id=j.account_id AND p.job_id=j.id WHERE j.account_id=? '
        'AND p.request IS NOT NULL AND p.send_id IS NULL' + clause, params,  # noqa: S608 -- clause is fixed
    ).fetchall()
    for kind, job_id, part in parts:
        hosted_meter.settle_cost(conn, account, kind, job_id, part, cost_microusd=0)


def _finish(conn, account, job, row, state, *, error=None, outcome=None):
    release_unsent(conn, account, job)
    hosted_meter.settle_usage(conn, account, row['kind'], job, applied=outcome == 'applied')
    # Leave an already-dispatched send's identifier for late cost settlement, not for payload recovery.
    conn.execute('UPDATE hosted_job_part SET request=NULL,result=NULL WHERE account_id=? AND job_id=?', (account, job))
    conn.execute('UPDATE hosted_job SET state=?,error=?,outcome=? WHERE account_id=? AND id=?',
                 (state, error, outcome, account, job))


def _expire(conn, account, job, row, now):
    state = row['state']
    if state in ('sending', 'uncertain'):
        active = conn.execute(
            'SELECT 1 FROM hosted_job_part p JOIN hosted_job_charge c ON c.id=p.send_id '
            'WHERE p.account_id=? AND p.job_id=? AND c.deadline>?', (account, job, now),
        ).fetchone()
        if not active or row['expires_at_ms'] <= now:
            _finish(conn, account, job, row, 'failed', error='send-unconfirmed')
    elif state == 'ready' and row['expires_at_ms'] <= now:
        _finish(conn, account, job, row, 'expired', error='result-expired')
    elif state == 'queued' and row['expires_at_ms'] <= now:
        _finish(conn, account, job, row, 'expired', error='request-expired')


def _lookup(conn, account, job, now):
    row = _job(conn, account, job)
    if row is None:
        raise _unknown()
    _expire(conn, account, job, row, now)
    return _job(conn, account, job)


def _submission(config, raw):
    payload = registry.body(raw)
    if not {'kind', 'requests'} <= payload.keys() or payload.keys() - {'kind', 'requests', 'replaces_expired_job_id'}:
        raise invalid('body')
    kind, requests = payload['kind'], payload['requests']
    if not isinstance(kind, str) or kind not in hosted_provider.LIMITS:
        raise invalid('kind')
    limit = hosted_provider.limits_for(config)[kind]
    if len(raw) > limit['max_body_bytes']:
        raise Failure(413, 'too-large')
    if not isinstance(requests, list) or not 1 <= len(requests) <= limit['max_parts']:
        raise invalid('requests')
    prepared = [hosted_provider.prepare(request, limit) for request in requests]
    previous = (_uuid(payload['replaces_expired_job_id'], 'replaces_expired_job_id')
                if 'replaces_expired_job_id' in payload else None)
    return kind, limit, prepared, previous


def _admit(conn, ctx, account, job, raw):
    now, config = ctx.now(), ctx.config
    digest = hashlib.sha256(raw).hexdigest()
    row = _job(conn, account, job)
    if row is not None:
        if row['digest'] is not None and row['digest'] != digest:
            raise Failure(409, 'idempotency-conflict')
        if row['digest'] is None:  # DELETE won the race. Bind only a valid submission; never admit it.
            _submission(config, raw)
            conn.execute('UPDATE hosted_job SET digest=? WHERE account_id=? AND id=?', (digest, account, job))
        return 200, _view(_lookup(conn, account, job, now), job)
    if not config.hosted_enabled:
        raise Failure(503, 'hosted-disabled')
    kind, limit, prepared, previous = _submission(config, raw)
    if previous is not None:
        replaced = _lookup(conn, account, previous, now)
        if replaced['kind'] != kind or replaced['state'] != 'expired' or replaced['error'] != 'result-expired':
            raise invalid('replaces_expired_job_id')
        if conn.execute('SELECT 1 FROM hosted_job WHERE account_id=? AND replacement_for=?',
                        (account, previous)).fetchone():
            raise Failure(409, 'replacement-exists')
    upstream = hosted_provider.configured(config)
    if upstream is None:
        raise Failure(503, 'hosted-disabled')
    costs = {i: upstream.cost(reserve, cap) for i, (_, cap, reserve) in enumerate(prepared, 1)}
    # Context.run commits deliberate refusals so an expired predecessor is refunded even if the new job is refused.
    # Scope, key, meter and job themselves must either all commit or all roll back.
    conn.execute('SAVEPOINT hosted_job_admission')
    try:
        scope = hosted_delete.storage_account(conn, account, now_ms=now)
        try:
            cipher = keys.account_key(conn, config, scope, now_ms=now)
        except keys.Unavailable:
            raise Failure(503, 'hosted-disabled') from None
        reserved = hosted_meter.reserve_parts(conn, config, account, kind, job, units=1, costs=costs, now_ms=now)
        if len(reserved) != len(costs):
            raise Failure(409, 'idempotency-conflict')
        conn.execute('INSERT INTO hosted_job(account_id,id,scope_id,digest,kind,state,part_count,expires_at,'
                     "replacement_for,upstream,created_at) VALUES (?,?,?,?,?,'queued',?,?,?,?,?)",
                     (account, job, scope, digest, kind, len(prepared), now + REQUEST_MS, previous, upstream.signature, now))
        conn.executemany('INSERT INTO hosted_job_part(account_id,job_id,part,request) VALUES (?,?,?,?)',
                         [(account, job, i, cipher.encrypt(content)) for i, (content, _, _) in enumerate(prepared, 1)])
    except Exception:
        conn.execute('ROLLBACK TO hosted_job_admission')
        raise
    finally:
        conn.execute('RELEASE hosted_job_admission')
    return 202, _view(_job(conn, account, job), job)


def _result(conn, ctx, account, job, num):
    row = _lookup(conn, account, job, ctx.now())
    if row['state'] in ('acknowledged', 'expired', 'cancelled'):
        raise Failure(410, 'result-expired')
    if row['state'] != 'ready':
        raise Failure(409, row['error'] or 'result-not-ready')
    part = conn.execute('SELECT result FROM hosted_job_part WHERE account_id=? AND job_id=? AND part=?',
                        (account, job, num)).fetchone()
    if part is None:
        raise _unknown()
    cipher = keys.account_key(conn, ctx.config, row['scope'], create=False)
    return {'choices': [{'message': {'content': cipher.decrypt(part[0]).decode()}, 'finish_reason': 'stop'}]}


def _cancel(conn, account, job, now):
    row = _job(conn, account, job)
    if row is None:
        conn.execute("INSERT INTO hosted_job(account_id,id,state,created_at) VALUES (?,?,'cancelled',?)", (account, job, now))
    else:
        row = _lookup(conn, account, job, now)
        if row['state'] in ('ready', 'sending', 'uncertain', 'queued'):
            _finish(conn, account, job, row, 'cancelled')
    return _view(_job(conn, account, job), job)


def _ack(conn, account, job, raw, now):
    payload = registry.body(raw)
    if payload.keys() != {'outcome'}:
        raise invalid('body')
    outcome = payload['outcome']
    if outcome not in ('applied', 'discarded'):
        raise invalid('outcome')
    row = _lookup(conn, account, job, now)
    if row['state'] == 'acknowledged':
        if row['outcome'] == outcome:
            return
        raise Failure(409, 'idempotency-conflict')
    if row['state'] in ('expired', 'cancelled'):
        raise Failure(410, 'result-expired')
    if row['state'] != 'ready':
        raise Failure(409, row['error'] or 'result-not-ready')
    _finish(conn, account, job, row, 'acknowledged', outcome=outcome)


def audio_available(config):
    return config.hosted_enabled and keys.available(config)


def available(config):
    return hosted_provider.configured(config) is not None and audio_available(config)


def register(app, ctx, *, read_envelope):
    uploads = asyncio.Semaphore(2)

    async def run(request, work=None, *, same_enrollment=None):
        def tx(conn):
            account, epoch = _gate(conn, ctx, request)
            job = _uuid(request.path_params['job_id'])
            if same_enrollment is not None and epoch != same_enrollment:
                raise not_found()
            return epoch if work is None else work(conn, account, job)
        return await run_in_threadpool(ctx.run, tx)

    @app.put(PATH + '/{job_id}')
    async def admit(request: Request):
        enrollment = await run(request)
        if uploads.locked():
            raise busy()
        async with uploads:
            body_limit = min(ctx.config.hosted_job_body_bytes, hosted_provider.MAX_BODY)
            raw = await read_envelope(request, 90, limit=body_limit, idle_seconds=15)
            status, body = await run(request, lambda conn, account, job: _admit(conn, ctx, account, job, raw),
                                     same_enrollment=enrollment)
        return JSONResponse(body, status_code=status, headers=NO_STORE)

    @app.get(PATH + '/{job_id}')
    async def get(request: Request):
        body = await run(request, lambda conn, account, job: _view(_lookup(conn, account, job, ctx.now()), job))
        return JSONResponse(body, headers=NO_STORE)

    @app.get(PATH + '/{job_id}/result/{part}')
    async def get_result(request: Request):
        part = request.path_params['part']
        def result(conn, account, job):
            if part not in PARTS:
                raise invalid('part')
            return _result(conn, ctx, account, job, int(part))
        body = await run(request, result)
        return JSONResponse(body, headers=NO_STORE)

    @app.delete(PATH + '/{job_id}')
    async def cancel(request: Request):
        body = await run(request, lambda conn, account, job: _cancel(conn, account, job, ctx.now()))
        return JSONResponse(body, headers=NO_STORE)

    @app.post(PATH + '/{job_id}/ack')
    async def acknowledge(request: Request):
        raw = await request.body()
        await run(request, lambda conn, account, job: _ack(conn, account, job, raw, ctx.now()))
        return Response(status_code=204, headers=NO_STORE)


@dataclass(frozen=True)
class Dispatch:
    account: str
    job: str
    part: int
    send_id: str
    kind: str
    body: bytes = field(repr=False)


def _sweep(conn, now):
    conn.execute('DELETE FROM hosted_job_charge WHERE deadline<=?', (now,))
    rows = conn.execute(
        "SELECT account_id,id FROM hosted_job WHERE (state IN ('queued','ready') AND expires_at<=?) "
        "OR (state IN ('sending','uncertain') AND (expires_at<=? OR NOT EXISTS (SELECT 1 FROM hosted_job_part p "
        'JOIN hosted_job_charge c ON c.id=p.send_id WHERE p.account_id=hosted_job.account_id AND p.job_id=hosted_job.id)))',
        (now, now),
    ).fetchall()
    for account, job in rows:
        _expire(conn, account, job, _job(conn, account, job), now)


def sweep(ctx):
    return ctx.run(lambda conn: _sweep(conn, ctx.now()))


def _claim(conn, ctx, upstream):
    now = ctx.now()
    _sweep(conn, now)
    if upstream is None or not ctx.config.hosted_enabled:
        return None
    spent, held = conn.execute('SELECT spent_microusd,reserved_microusd FROM hosted_spend_total WHERE one=1').fetchone()
    # Equality is safe: every admitted part already has a hold. A lowered ceiling pauses dispatch too.
    if spent + held > ctx.config.hosted_budget_microusd:
        return None
    rows = conn.execute(
        'SELECT j.account_id,j.id,j.scope_id,p.part,s.ceiling_microusd,j.kind FROM hosted_job j '
        'JOIN hosted_job_part p ON p.account_id=j.account_id AND p.job_id=j.id '
        'JOIN hosted_spend_reservation s ON s.account_id=j.account_id AND s.feature=j.kind '
        "AND s.operation_id=j.id AND s.part=p.part WHERE j.state='queued' AND j.upstream=? "
        'AND p.request IS NOT NULL AND p.send_id IS NULL AND s.cost_microusd IS NULL '
        'ORDER BY j.created_at,j.id,p.part', (upstream.signature,),
    ).fetchall()
    if not rows:
        return None
    active = {account for (account,) in conn.execute(
        "SELECT DISTINCT account_id FROM hosted_job WHERE state='sending'")}
    row = next((candidate for candidate in rows if candidate[0] not in active), None)
    if row is None:
        waiting = {candidate[0] for candidate in rows}
        if len(waiting) != 1:
            return None  # every waiting tester already holds a send; let one finish first
        row = rows[0]
    account, job, scope, part, ceiling, kind = row
    chosen = conn.execute('SELECT request FROM hosted_job_part WHERE account_id=? AND job_id=? AND part=? '
                          'AND request IS NOT NULL AND send_id IS NULL', (account, job, part)).fetchone()
    if chosen is None:
        return None
    try:
        cipher = keys.account_key(conn, ctx.config, scope, create=False)
    except keys.Unavailable:
        return None  # Paused until restored; request expiry still runs.
    if cipher is None:
        return None
    body = cipher.decrypt(chosen[0])
    send_id = str(uuid.uuid4())
    conn.execute('INSERT INTO hosted_job_charge(id,ceiling,deadline) VALUES (?,?,?)', (send_id, ceiling, now + SEND_MS))
    conn.execute('UPDATE hosted_job_part SET send_id=?,request=NULL WHERE account_id=? AND job_id=? AND part=?',
                 (send_id, account, job, part))
    conn.execute("UPDATE hosted_job SET state='sending' WHERE account_id=? AND id=?", (account, job))
    return Dispatch(account, job, part, send_id, kind, body)


def _complete(conn, ctx, dispatch, reply):
    """A late reply may settle anonymous cost. It cannot persist after deletion or cancellation."""
    account, job, part, send_id = dispatch.account, dispatch.job, dispatch.part, dispatch.send_id
    charge = conn.execute('SELECT ceiling FROM hosted_job_charge WHERE id=?', (send_id,)).fetchone()
    if charge is None:
        return
    row = _job(conn, account, job)
    current = row is not None and conn.execute(
        'SELECT 1 FROM hosted_job_part WHERE account_id=? AND job_id=? AND part=? AND send_id=?',
        (account, job, part, send_id),
    ).fetchone() is not None
    if reply.cost is not None:
        if current:
            hosted_meter.settle_cost(conn, account, row['kind'], job, part, cost_microusd=reply.cost)
        else:
            conn.execute('UPDATE hosted_spend_total SET spent_microusd=spent_microusd+?,'
                         'reserved_microusd=reserved_microusd-? WHERE one=1', (reply.cost, charge[0]))
    # A known response can still have unknown billing. End its dispatch lease, but leave the spending
    # reservation unresolved rather than reporting an estimate as a received bill.
    if reply.error != 'send-unconfirmed':
        conn.execute('DELETE FROM hosted_job_charge WHERE id=?', (send_id,))
    if not current or row['state'] != 'sending':
        return
    if reply.error == 'send-unconfirmed':
        conn.execute("UPDATE hosted_job SET state='uncertain' WHERE account_id=? AND id=?", (account, job))
        return
    if ctx.now() >= row['expires_at_ms']:
        _finish(conn, account, job, row, 'failed', error='send-unconfirmed')
        return
    if reply.error is not None:
        _finish(conn, account, job, row, 'failed', error=reply.error)
        return
    try:
        cipher = keys.account_key(conn, ctx.config, row['scope'], create=False)
    except keys.Unavailable:
        cipher = None
    sealed = cipher.encrypt(reply.content.encode('utf-8')) if cipher is not None else None
    if sealed is None:
        _finish(conn, account, job, row, 'failed', error='provider-invalid-reply')
        return
    conn.execute('UPDATE hosted_job_part SET result=? WHERE account_id=? AND job_id=? AND part=?',
                 (sealed, account, job, part))
    pending = conn.execute('SELECT 1 FROM hosted_job_part WHERE account_id=? AND job_id=? AND request IS NOT NULL',
                           (account, job)).fetchone()
    if pending:
        conn.execute("UPDATE hosted_job SET state='queued' WHERE account_id=? AND id=?", (account, job))
    else:
        conn.execute("UPDATE hosted_job SET state='ready',expires_at=? WHERE account_id=? AND id=?",
                     (ctx.now() + RESULT_MS, account, job))


def _retry_busy(ctx, work):
    """Retry the same database transaction, never the provider call. Context.run already bounds each lock wait."""
    for attempt in range(3):
        try:
            return ctx.run(work)
        except Failure as error:
            if error.code != 'busy' or attempt == 2:
                raise


def tick(ctx, *, send=None):
    """Spend a persisted receipt before any network call; do not retry a previously started send."""
    upstream = hosted_provider.configured(ctx.config) if ctx.config.hosted_enabled else None
    dispatch = ctx.run(lambda conn: _claim(conn, ctx, upstream))
    if dispatch is None:
        return False
    # This is the last gate before transport. Never start a part whose claim was fenced by cancellation or erasure.
    def may_send(conn):
        return conn.execute(
            'SELECT 1 FROM hosted_job j JOIN hosted_job_part p ON p.account_id=j.account_id AND p.job_id=j.id '
            'JOIN hosted_job_charge c ON c.id=p.send_id WHERE j.account_id=? AND j.id=? AND p.part=? AND c.id=? '
            "AND j.state='sending' AND j.expires_at>? AND c.deadline>?",
            (dispatch.account, dispatch.job, dispatch.part, dispatch.send_id, ctx.now(), ctx.now()),
        ).fetchone() is not None

    refusal = 'provider-refused'
    try:
        allowed = _retry_busy(ctx, may_send)
    except Failure as error:
        # A failed database gate didn't start the transport. Settle that proved non-send at zero.
        allowed, refusal = False, error.code
    if allowed:
        reply = (send or hosted_provider.send)(upstream.for_kind(dispatch.kind), dispatch.body)
    else:
        reply = hosted_provider.Reply(error=refusal, cost=0)
    _retry_busy(ctx, lambda conn: _complete(conn, ctx, dispatch, reply))
    return True


async def _worker_loop(ctx, stop):
    while not stop.is_set():
        try:
            did = await run_in_threadpool(tick, ctx)
        except asyncio.CancelledError:
            raise
        except Exception as error:  # A committed send remains fenced; the receipt expires on the next pass.
            LOG.error('hosted relay pass failed: %s', type(error).__name__)
            did = False
        if stop.is_set():
            break
        if did:
            continue
        try:
            await asyncio.wait_for(stop.wait(), timeout=1)
        except asyncio.TimeoutError:
            pass


async def worker(ctx):
    """Up to the configured number of concurrent sends, each claiming and settling in its own transaction."""
    count = max(1, int(getattr(ctx.config, 'hosted_concurrency', 3)))
    stop = asyncio.Event()
    loops = [asyncio.create_task(_worker_loop(ctx, stop), name=f'hosted-relay-{index + 1}')
             for index in range(count)]
    try:
        await asyncio.wait(loops)  # cancellation stops new claims and lets in-flight sends finish
    finally:
        stop.set()
        await asyncio.gather(*loops, return_exceptions=True)
