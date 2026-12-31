"""Hosted audio allowance admission for existing processing jobs, measured from decoded retained speech."""
from . import hosted_invites, hosted_meter
from .config import HOUR_MS
from .errors import Failure
from .hosted_meter import AllowanceExceeded


def _ceiling(config, dispatched_ms):
    if config.hosted_audio_microusd_per_hour <= 0:
        return None
    return max(1, (dispatched_ms * config.hosted_audio_microusd_per_hour + HOUR_MS - 1) // HOUR_MS)


def _pause(failure):
    if failure.code in ('hosted-disabled', 'spending-paused'):
        return {'error': failure.code, 'reset_at_ms': None}
    raise failure


def admit_job(conn, config, account_id, job_id, units_ms, now_ms, *, cloud=False, dispatched_ms=None):
    """Return None/local or the cloud spend part number when allowed, 'audio-too-long', or a pause descriptor.

    Local speech has no upstream cost. Cloud speech reserves an operator-priced hourly ceiling for the full dispatched
    duration of every attempt and the worker settles the provider's reported cost for that attempt after transcription;
    until a ceiling is configured, cloud audio waits.
    """
    owner = hosted_invites.owner_for_storage(conn, account_id)
    if owner is None:
        return None  # ordinary self-hosted processing is unchanged for unenrolled accounts
    if type(units_ms) is not int or units_ms <= 0:
        return None
    duration = units_ms if dispatched_ms is None else dispatched_ms
    if type(duration) is not int or duration < 0:
        raise ValueError('Invalid dispatched duration.')
    use_cloud = cloud and duration > 0
    prior = conn.execute("SELECT units,state FROM hosted_usage_reservation WHERE account_id=? AND feature='audio' "
                         'AND operation_id=?', (owner, job_id)).fetchone()
    part = 0
    if prior is not None:
        if prior[0] != units_ms:
            raise Failure(409, 'idempotency-conflict')
        if prior[1] == 'reserved':
            spend = conn.execute("SELECT cost_microusd FROM hosted_spend_reservation WHERE account_id=? "
                                 "AND feature='audio' AND operation_id=? AND part=0", (owner, job_id)).fetchone()
            if spend is not None and spend[0] is None and not use_cloud:
                hosted_meter.settle_cost(conn, owner, 'audio', job_id, 0, cost_microusd=0)
            hosted_meter.settle_usage(conn, owner, 'audio', job_id, applied=True)
        if not use_cloud:
            if not config.hosted_enabled:
                return {'error': 'hosted-disabled', 'reset_at_ms': None}
            spent, held = conn.execute(
                'SELECT spent_microusd,reserved_microusd FROM hosted_spend_total WHERE one=1').fetchone()
            if spent + held >= config.hosted_budget_microusd:
                return {'error': 'spending-paused', 'reset_at_ms': None}
            return None
        part = conn.execute("SELECT coalesce(max(part), -1) + 1 FROM hosted_spend_reservation "
                            "WHERE account_id=? AND feature='audio' AND operation_id=?",
                            (owner, job_id)).fetchone()[0]
    if not config.hosted_enabled:
        return {'error': 'hosted-disabled', 'reset_at_ms': None}
    if prior is None and units_ms > config.hosted_audio_limit_ms:
        return 'audio-too-long'
    ceiling = _ceiling(config, duration) if use_cloud else 0
    if use_cloud and ceiling is None:
        return {'error': 'spending-paused', 'reset_at_ms': None}
    try:
        if prior is None:
            reserved = hosted_meter.reserve_parts(conn, config, owner, 'audio', job_id, units=units_ms,
                                                  costs={part: ceiling}, now_ms=now_ms)
            if len(reserved) != 1:
                raise Failure(409, 'idempotency-conflict')
            if not use_cloud:
                hosted_meter.settle_cost(conn, owner, 'audio', job_id, 0, cost_microusd=0)
            hosted_meter.settle_usage(conn, owner, 'audio', job_id, applied=True)
        else:
            hosted_meter.reserve_audio_part(conn, config, owner, job_id, part=part, ceiling=ceiling,
                                            now_ms=now_ms)
    except AllowanceExceeded as failure:
        if failure.code == 'audio-too-long':
            return 'audio-too-long'
        return {'error': failure.code, 'reset_at_ms': failure.reset_at_ms}
    except Failure as failure:
        return _pause(failure)
    return part if use_cloud else None


def settle_job_cost(conn, account_id, job_id, part, cost_microusd):
    """Settle provider-reported cloud audio cost for one attempt; None leaves its ceiling unresolved."""
    owner = hosted_invites.owner_for_storage(conn, account_id)
    if owner is None or cost_microusd is None:
        return
    row = conn.execute("SELECT cost_microusd FROM hosted_spend_reservation WHERE account_id=? "
                       "AND feature='audio' AND operation_id=? AND part=?", (owner, job_id, part)).fetchone()
    if row is None or row[0] is not None:
        return
    hosted_meter.settle_cost(conn, owner, 'audio', job_id, part, cost_microusd=cost_microusd)
