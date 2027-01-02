"""Hosted usage and spend. Mutations run under the caller's BEGIN IMMEDIATE transaction."""
from .config import DAY_MS
from .errors import Failure, not_found
from .hosted_invites import enrolled_at

FEATURES = {
    'audio': 'hosted_audio_limit_ms',
    'recap': 'hosted_recap_limit',
    'ask': 'hosted_ask_limit',
    'summary': 'hosted_summary_limit',
}
PERIOD_MS = 30 * DAY_MS


class MembershipEnded(Failure):
    def __init__(self, ends_at_ms):
        super().__init__(403, 'membership-ended')
        self.ends_at_ms = ends_at_ms

    def body(self):
        return {**super().body(), 'ends_at_ms': self.ends_at_ms}


def membership_ends_at(config, enrollment):
    """The end of this member's free period, or None while no end is configured."""
    days = config.hosted_membership_days
    return enrollment + days * DAY_MS if days else None


def membership_ended(config, enrollment, now_ms):
    ends = membership_ends_at(config, enrollment)
    return ends is not None and now_ms >= ends


class AllowanceExceeded(Failure):
    def __init__(self, feature, reset_at_ms, code='quota-exceeded'):
        super().__init__(429, code)
        self.feature = feature
        self.reset_at_ms = reset_at_ms

    def body(self):
        return {**super().body(), 'feature': self.feature, 'reset_at_ms': self.reset_at_ms}


def _allowance(conn, config, account, feature, enrollment, now_ms):
    """Return received and held units in the admission window, not in the completion window."""
    if feature == 'summary':
        first = now_ms - DAY_MS + 1  # Exactly 24 hours old has rolled off.
        reset = None
    else:
        first = enrollment + PERIOD_MS * (max(0, now_ms - enrollment) // PERIOD_MS)
        reset = first + PERIOD_MS
    used, reserved, oldest = conn.execute(
        "SELECT coalesce(sum(CASE WHEN state='received' THEN units END),0),"
        " coalesce(sum(CASE WHEN state='reserved' THEN units END),0), min(reserved_at) "
        "FROM hosted_usage_reservation WHERE account_id=? AND feature=? AND reserved_at>=? AND state!='refunded'",
        (account, feature, first),
    ).fetchone()
    if feature == 'summary' and oldest is not None:
        reset = oldest + DAY_MS
    return {'used': used, 'reserved': reserved, 'limit': getattr(config, FEATURES[feature]), 'reset_at_ms': reset}


def _spend(conn):
    return conn.execute('SELECT spent_microusd, reserved_microusd FROM hosted_spend_total WHERE one=1').fetchone()


def spending_paused(conn, config, *, cost=0, dispatch=False):
    spent, held, needs_confirmation = conn.execute(
        'SELECT spent_microusd,reserved_microusd,restore_confirmation_required '
        'FROM hosted_spend_total WHERE one=1').fetchone()
    # A dispatch already holds its estimated cost and may use the last of the budget.
    budget = config.hosted_budget_microusd
    committed = spent + held
    return bool(needs_confirmation or committed + cost > budget or (not dispatch and committed >= budget))


def confirm_restored_spending(conn, amount):
    if type(amount) is not int or not 0 <= amount <= 2**63 - 1:
        raise ValueError('Give a nonnegative amount in whole microusd.')
    changed = conn.execute(
        'UPDATE hosted_spend_total SET spent_microusd=?,restore_confirmation_required=0 '
        'WHERE one=1 AND restore_confirmation_required=1 AND spent_microusd<=?', (amount, amount)).rowcount
    if not changed:
        raise ValueError('Spending confirmation is not pending, or the amount is below known spending.')


def usage(conn, config, account, now_ms):
    enrollment = enrolled_at(conn, account)
    if enrollment is None:
        raise not_found()
    ends = membership_ends_at(config, enrollment)
    stopped = ('membership-ended' if ends is not None and now_ms >= ends else
               'hosted-disabled' if not config.hosted_enabled else
               'spending-paused' if spending_paused(conn, config) else None)
    result = {'features': [], 'request_limits': {}, 'stop_reason': stopped, **{
        feature: _allowance(conn, config, account, feature, enrollment, now_ms) for feature in FEATURES
    }}
    if ends is not None:
        result['membership_ends_at_ms'] = ends
    return result


def reserve(conn, config, account, feature, operation, *, units, part, cost_ceiling, now_ms):
    """True only for a new spend reservation; a repeat never authorizes another send."""
    return bool(reserve_parts(conn, config, account, feature, operation, units=units, costs={part: cost_ceiling},
                              now_ms=now_ms))


def reserve_parts(conn, config, account, feature, operation, *, units, costs, now_ms):
    """Admit the original unit and all requested send holds together, or write nothing.

    For a later round/part the already-reserved logical unit is reused. A spend hold is not a dispatch receipt:
    the caller must still fence the actual send separately.
    """
    if feature not in FEATURES or type(units) is not int or units < 1 or (feature != 'audio' and units != 1):
        raise ValueError('Invalid hosted usage units.')
    if not costs or any(type(part) is not int or part < 0 for part in costs):
        raise ValueError('Invalid hosted part numbers.')
    enrollment = enrolled_at(conn, account)
    if enrollment is None:
        raise not_found()
    prior = conn.execute(
        'SELECT units,state FROM hosted_usage_reservation WHERE account_id=? AND feature=? AND operation_id=?',
        (account, feature, operation),
    ).fetchone()
    if prior is not None:
        if prior[0] != units:
            raise Failure(409, 'idempotency-conflict')
        if prior[1] != 'reserved':
            return ()
    reserved_parts = {part for (part,) in conn.execute(
        'SELECT part FROM hosted_spend_reservation WHERE account_id=? AND feature=? AND operation_id=?',
        (account, feature, operation),
    )}
    new = {part: ceiling for part, ceiling in costs.items() if part not in reserved_parts}
    if not new:
        return ()
    if not config.hosted_enabled:
        raise Failure(503, 'hosted-disabled')
    if prior is None:
        if membership_ended(config, enrollment, now_ms):
            raise MembershipEnded(membership_ends_at(config, enrollment))
        allowance = _allowance(conn, config, account, feature, enrollment, now_ms)
        if feature == 'audio' and units > allowance['limit']:
            raise AllowanceExceeded(feature, None, 'audio-too-long')
        if allowance['used'] + allowance['reserved'] + units > allowance['limit']:
            raise AllowanceExceeded(feature, allowance['reset_at_ms'])
    if any(type(ceiling) is not int or ceiling < 0 for ceiling in new.values()):
        raise Failure(503, 'spending-paused')  # Unknown is not zero.
    cost = sum(new.values())
    if spending_paused(conn, config, cost=cost):
        raise Failure(503, 'spending-paused')
    # Context.run commits deliberate refusals, so all refusals above precede these writes.
    if prior is None:
        conn.execute('INSERT INTO hosted_usage_reservation(account_id,feature,operation_id,units,reserved_at) '
                     'VALUES (?,?,?,?,?)', (account, feature, operation, units, now_ms))
    conn.executemany('INSERT INTO hosted_spend_reservation(account_id,feature,operation_id,part,ceiling_microusd) '
                     'VALUES (?,?,?,?,?)', ((account, feature, operation, part, ceiling) for part, ceiling in new.items()))
    conn.execute('UPDATE hosted_spend_total SET reserved_microusd=reserved_microusd+? WHERE one=1', (cost,))
    return tuple(new)


def reserve_audio_part(conn, config, account, operation, *, part, ceiling, now_ms):
    """Reserve one extra cloud-speech attempt's ceiling for an already admitted audio job."""
    if type(part) is not int or part < 1 or type(ceiling) is not int or ceiling < 1:
        raise ValueError('Invalid hosted spend part.')
    if enrolled_at(conn, account) is None:
        raise not_found()
    prior = conn.execute("SELECT state FROM hosted_usage_reservation WHERE account_id=? AND feature='audio' "
                         'AND operation_id=?', (account, operation)).fetchone()
    if prior is None:
        raise not_found()
    if conn.execute('SELECT 1 FROM hosted_spend_reservation WHERE account_id=? AND feature=? '
                    'AND operation_id=? AND part=?', (account, 'audio', operation, part)).fetchone():
        raise Failure(409, 'idempotency-conflict')
    if not config.hosted_enabled:
        raise Failure(503, 'hosted-disabled')
    if spending_paused(conn, config, cost=ceiling):
        raise Failure(503, 'spending-paused')
    conn.execute("INSERT INTO hosted_spend_reservation(account_id,feature,operation_id,part,ceiling_microusd) "
                 "VALUES (?,?,?,?,?)", (account, 'audio', operation, part, ceiling))
    conn.execute('UPDATE hosted_spend_total SET reserved_microusd=reserved_microusd+? WHERE one=1', (ceiling,))
    return True


def settle_usage(conn, account, feature, operation, *, applied):
    """Count the received result, or refund the unit without touching the spending ledger."""
    state = 'received' if applied else 'refunded'
    row = conn.execute('SELECT state FROM hosted_usage_reservation WHERE account_id=? AND feature=? AND operation_id=?',
                       (account, feature, operation)).fetchone()
    if row is None:
        raise not_found()
    if row[0] == state:
        return
    if row[0] != 'reserved':
        raise Failure(409, 'idempotency-conflict')
    conn.execute('UPDATE hosted_usage_reservation SET state=? WHERE account_id=? AND feature=? AND operation_id=?',
                 (state, account, feature, operation))


def settle_cost(conn, account, feature, operation, part, *, cost_microusd):
    """Settle a known charge once. Leave the original hold untouched when the cost is unknown."""
    if type(cost_microusd) is not int or cost_microusd < 0:
        raise ValueError('Invalid hosted cost.')
    key = (account, feature, operation, part)
    row = conn.execute('SELECT ceiling_microusd,cost_microusd FROM hosted_spend_reservation '
                       'WHERE account_id=? AND feature=? AND operation_id=? AND part=?', key).fetchone()
    if row is None:
        raise not_found()
    ceiling, cost = row
    if cost is not None:
        if cost != cost_microusd:
            raise Failure(409, 'idempotency-conflict')
        return
    conn.execute('UPDATE hosted_spend_reservation SET cost_microusd=? '
                 'WHERE account_id=? AND feature=? AND operation_id=? AND part=?', (cost_microusd, *key))
    conn.execute('UPDATE hosted_spend_total SET spent_microusd=spent_microusd+?, reserved_microusd=reserved_microusd-? '
                 'WHERE one=1', (cost_microusd, ceiling))


def report(conn, config, now_ms):
    spent, held = _spend(conn)
    accounts = []
    for account, enrollment in conn.execute('SELECT account_id,enrolled_at FROM hosted_enrollment ORDER BY account_id'):
        billed, pending = conn.execute(
            'SELECT coalesce(sum(cost_microusd),0),'
            ' coalesce(sum(CASE WHEN cost_microusd IS NULL THEN ceiling_microusd END),0) '
            'FROM hosted_spend_reservation WHERE account_id=?', (account,),
        ).fetchone()
        allowances = {feature: _allowance(conn, config, account, feature, enrollment, now_ms) for feature in FEATURES}
        accounts.append({'account_id': account, 'usage': allowances,
                         'spent_microusd': billed, 'reserved_microusd': pending})
    result = {'global': {'spent_microusd': spent, 'reserved_microusd': held}, 'accounts': accounts}
    if conn.execute('SELECT restore_confirmation_required FROM hosted_spend_total WHERE one=1').fetchone()[0]:
        result['global']['restore_confirmation_required'] = True
    return result
