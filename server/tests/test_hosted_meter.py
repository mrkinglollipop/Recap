"""All metering uses real SQLite and made-up costs; no provider or billable request."""
from concurrent.futures import ThreadPoolExecutor
from threading import Barrier

import pytest

from conftest import Harness
from recap_server import db
from recap_server.config import DAY_MS, Config
from recap_server.errors import Failure


def _enrolled(harness):
    person = harness.account()
    with db.transaction(harness.config.database_path) as conn:
        conn.execute('INSERT INTO hosted_enrollment(account_id, enrolled_at) VALUES (?, ?)',
                     (person.account_id, harness.clock.now_ms()))
    return person


def _reserve(h, account, operation, *, feature='recap', units=1, part=0, ceiling=10):
    from recap_server import hosted_meter

    return h.app.state.context.run(lambda conn: hosted_meter.reserve(
        conn, h.config, account, feature, operation, units=units, part=part, cost_ceiling=ceiling,
        now_ms=h.clock.now_ms()))


def _settle(h, account, operation, *, feature='recap', applied, cost, part=0):
    from recap_server import hosted_meter

    with db.transaction(h.config.database_path) as conn:
        hosted_meter.settle_usage(conn, account, feature, operation, applied=applied)
        if cost is not None:
            hosted_meter.settle_cost(conn, account, feature, operation, part, cost_microusd=cost)


def _usage(h, person):
    with h.client() as client:
        reply = client.get('/v1/hosted/usage', headers=person.headers)
    assert reply.status_code == 200, reply.text
    assert reply.headers['Cache-Control'] == 'no-store'
    return reply.json()


def test_usage_discovery_is_account_scoped_and_advertises_no_unimplemented_relay(tmp_path):
    h = Harness(tmp_path, hosted_enabled=True)
    person = _enrolled(h)
    other = h.account()
    with h.client() as client:
        assert client.get('/v1/hosted/usage').status_code == 401
        assert client.get('/v1/hosted/usage', headers=other.headers).status_code == 404
    data = _usage(h, person)
    assert data['features'] == [] and data['request_limits'] == {}
    assert data['stop_reason'] == 'spending-paused'
    assert data['audio'] == {'used': 0, 'reserved': 0, 'limit': 216_000_000, 'reset_at_ms': h.clock.now_ms() + 30 * DAY_MS}
    assert data['recap']['limit'] == 300 and data['ask']['limit'] == 300
    assert data['summary'] == {'used': 0, 'reserved': 0, 'limit': 400, 'reset_at_ms': None}


def test_racing_for_the_last_unit_reserves_only_one_dispatch(tmp_path):
    h = Harness(tmp_path, hosted_enabled=True, hosted_budget_microusd=100, hosted_recap_limit=1)
    person = _enrolled(h)
    barrier = Barrier(2)

    def reserve(operation):
        barrier.wait(timeout=10)
        try:
            return _reserve(h, person.account_id, operation)
        except Failure as refusal:
            return refusal.code

    with ThreadPoolExecutor(max_workers=2) as workers:
        result = list(workers.map(reserve, ('fixture-one', 'fixture-two')))
    assert result.count(True) == 1 and result.count('quota-exceeded') == 1
    assert _usage(h, person)['recap']['reserved'] == 1
    assert h.rows('SELECT reserved_microusd FROM hosted_spend_total') == [(10,)]


def test_retry_is_free_but_a_new_version_reserves_another_unit(tmp_path):
    h = Harness(tmp_path, hosted_enabled=True, hosted_budget_microusd=100)
    p = _enrolled(h)
    assert _reserve(h, p.account_id, 'same')
    assert not _reserve(h, p.account_id, 'same')
    assert _reserve(h, p.account_id, 'same', part=1)
    _settle(h, p.account_id, 'same', applied=True, cost=6)
    assert not _reserve(h, p.account_id, 'same')
    assert _reserve(h, p.account_id, 'new-version')
    assert _usage(h, p)['recap']['used'] == 1
    assert _usage(h, p)['recap']['reserved'] == 1
    assert h.rows('SELECT spent_microusd,reserved_microusd FROM hosted_spend_total') == [(6, 20)]


@pytest.mark.parametrize(('feature', 'cost'), [('recap', 4), ('ask', None), ('summary', 0)])
def test_unusable_result_refunds_the_unit_without_erasing_cost(tmp_path, feature, cost):
    h = Harness(tmp_path, hosted_enabled=True, hosted_budget_microusd=100)
    p = _enrolled(h)
    assert _reserve(h, p.account_id, 'no-result', feature=feature)
    _settle(h, p.account_id, 'no-result', feature=feature, applied=False, cost=cost)
    _settle(h, p.account_id, 'no-result', feature=feature, applied=False, cost=cost)
    usage = _usage(h, p)[feature]
    assert usage['used'] == usage['reserved'] == 0
    assert not _reserve(h, p.account_id, 'no-result', feature=feature)
    assert h.rows('SELECT spent_microusd,reserved_microusd FROM hosted_spend_total') == [
        (0, 10) if cost is None else (cost, 0)
    ]


def test_spending_stop_applies_across_accounts_even_after_deletion(tmp_path):
    h = Harness(tmp_path, hosted_enabled=True, hosted_budget_microusd=10)
    a, b = _enrolled(h), _enrolled(h)
    assert _reserve(h, a.account_id, 'no-result')
    _settle(h, a.account_id, 'no-result', applied=False, cost=None)
    for delete in (False, True):
        if delete:
            with db.transaction(h.config.database_path) as conn:
                conn.execute('DELETE FROM account WHERE id=?', (a.account_id,))
        with pytest.raises(Failure) as failure:
            _reserve(h, b.account_id, 'another', feature='ask')
        assert (failure.value.status, failure.value.code) == (503, 'spending-paused')
    assert _usage(h, b)['ask']['used'] == 0
    assert h.rows('SELECT account_id FROM hosted_spend_reservation') == []


def test_summary_window_rolls_at_24_hours_and_reservation_keeps_its_period(tmp_path):
    h = Harness(tmp_path, hosted_enabled=True, hosted_budget_microusd=100, hosted_summary_limit=1)
    p = _enrolled(h)
    start = h.clock.now_ms()
    assert _reserve(h, p.account_id, 'today', feature='summary')
    assert _reserve(h, p.account_id, 'recap-work')
    h.clock.advance(DAY_MS - 1)
    with pytest.raises(Failure) as failure:
        _reserve(h, p.account_id, 'tomorrow', feature='summary')
    assert failure.value.body() == {'error': 'quota-exceeded', 'feature': 'summary', 'reset_at_ms': start + DAY_MS}
    h.clock.advance(1)
    _settle(h, p.account_id, 'today', applied=True, feature='summary', cost=1)
    assert _usage(h, p)['summary']['used'] == 0
    assert _reserve(h, p.account_id, 'tomorrow', feature='summary')
    assert _usage(h, p)['summary']['reset_at_ms'] == start + 2 * DAY_MS
    assert _usage(h, p)['recap']['reserved'] == 1


def test_switch_off_preserves_usage_and_blocks_new_reservations(tmp_path):
    h = Harness(tmp_path, hosted_enabled=True, hosted_budget_microusd=100)
    p = _enrolled(h)
    assert _reserve(h, p.account_id, 'existing')
    h.config = h.app.state.context.config = Config(data_dir=h.data_dir)
    with pytest.raises(Failure) as failure:
        _reserve(h, p.account_id, 'new')
    assert failure.value.code == 'hosted-disabled'
    data = _usage(h, p)
    assert data['stop_reason'] == 'hosted-disabled' and data['recap']['reserved'] == 1

def test_thirty_day_allowance_is_enrollment_anchored(tmp_path):
    h = Harness(tmp_path, hosted_enabled=True, hosted_budget_microusd=100, hosted_ask_limit=1)
    p = _enrolled(h)
    start = h.clock.now_ms()
    assert _reserve(h, p.account_id, 'old', feature='ask')
    h.clock.advance(30 * DAY_MS - 1)
    with pytest.raises(Failure) as failure:
        _reserve(h, p.account_id, 'next', feature='ask')
    assert failure.value.body()['reset_at_ms'] == start + 30 * DAY_MS
    h.clock.advance(1)
    _settle(h, p.account_id, 'old', applied=True, feature='ask', cost=3)
    assert _usage(h, p)['ask'] == {'used': 0, 'reserved': 0, 'limit': 1, 'reset_at_ms': start + 60 * DAY_MS}
    assert _reserve(h, p.account_id, 'next', feature='ask')


def test_operator_report_is_counts_and_costs_only(tmp_path, monkeypatch, capsys):
    import json

    from recap_server import clock
    from recap_server.__main__ import main

    h = Harness(tmp_path, hosted_enabled=True, hosted_budget_microusd=100)
    p = _enrolled(h)
    assert _reserve(h, p.account_id, 'pending')
    assert _reserve(h, p.account_id, 'refused', feature='ask')
    _settle(h, p.account_id, 'refused', applied=False, feature='ask', cost=4)
    monkeypatch.setenv('RECAP_DATA_DIR', str(h.data_dir))
    monkeypatch.setattr(clock.SYSTEM, 'now_ms', h.clock.now_ms)
    main(['hosted-usage-report'])
    raw = capsys.readouterr().out
    report = json.loads(raw)
    assert report['global'] == {'spent_microusd': 4, 'reserved_microusd': 10}
    assert len(report['accounts']) == 1
    row = report['accounts'][0]
    assert row['account_id'] == p.account_id
    assert row['usage']['recap']['reserved'] == 1 and row['usage']['ask']['used'] == 0
    assert row['spent_microusd'] == 4 and row['reserved_microusd'] == 10
    assert 'pending' not in raw and 'refused' not in raw


def test_audio_that_will_not_fit_is_never_partly_reserved(tmp_path):
    h = Harness(tmp_path, hosted_enabled=True, hosted_budget_microusd=100, hosted_audio_limit_ms=500)
    p = _enrolled(h)
    with pytest.raises(Failure) as failure:
        _reserve(h, p.account_id, 'long-recording', feature='audio', units=501)
    assert failure.value.body() == {'error': 'audio-too-long', 'feature': 'audio', 'reset_at_ms': None}
    assert _usage(h, p)['audio']['used'] == 0
    assert h.rows('SELECT reserved_microusd FROM hosted_spend_total') == [(0,)]
    assert _reserve(h, p.account_id, 'short-recording', feature='audio', units=500)
    assert _usage(h, p)['audio']['reserved'] == 500


def test_a_multipart_admission_is_all_or_nothing(tmp_path):
    from recap_server import hosted_meter

    h = Harness(tmp_path, hosted_enabled=True, hosted_budget_microusd=10)
    p = _enrolled(h)
    with pytest.raises(Failure) as failure:
        h.app.state.context.run(lambda conn: hosted_meter.reserve_parts(
            conn, h.config, p.account_id, 'recap', 'fixture', units=1, costs={0: 6, 1: 6},
            now_ms=h.clock.now_ms()))
    assert failure.value.code == 'spending-paused'
    assert _usage(h, p)['recap']['reserved'] == 0
    assert h.rows('SELECT reserved_microusd FROM hosted_spend_total') == [(0,)]
    with db.transaction(h.config.database_path) as conn:
        assert hosted_meter.reserve_parts(conn, h.config, p.account_id, 'recap', 'fixture',
                                         units=1, costs={0: 4, 1: 6}, now_ms=h.clock.now_ms()) == (0, 1)
    assert _usage(h, p)['recap']['reserved'] == 1
    assert h.rows('SELECT reserved_microusd FROM hosted_spend_total') == [(10,)]


def test_hosted_rows_can_be_erased_without_deleting_the_account(tmp_path):
    h = Harness(tmp_path, hosted_enabled=True, hosted_budget_microusd=100)
    p = _enrolled(h)
    assert _reserve(h, p.account_id, 'fixture')
    with db.transaction(h.config.database_path) as conn:
        conn.execute('DELETE FROM hosted_enrollment WHERE account_id=?', (p.account_id,))
    with h.client() as client:
        assert client.get('/v1/me', headers=p.headers).status_code == 200
        assert client.get('/v1/hosted/usage', headers=p.headers).status_code == 404
    assert h.rows('SELECT account_id FROM hosted_usage_reservation') == []
    assert h.rows('SELECT account_id FROM hosted_spend_reservation') == []
    assert h.rows('SELECT reserved_microusd FROM hosted_spend_total') == [(10,)]


def test_uncosted_admission_does_not_leave_a_quota_hold(tmp_path):
    h = Harness(tmp_path, hosted_enabled=True, hosted_budget_microusd=100)
    p = _enrolled(h)
    with pytest.raises(Failure) as failure:
        _reserve(h, p.account_id, 'uncosted', ceiling=None)
    assert failure.value.code == 'spending-paused'
    assert _usage(h, p)['recap']['reserved'] == 0
    assert h.rows('SELECT reserved_microusd FROM hosted_spend_total') == [(0,)]


def test_membership_end_counts_from_enrollment_at_the_exact_moment_for_every_feature(tmp_path):
    h = Harness(tmp_path, hosted_enabled=True, hosted_budget_microusd=1000, hosted_membership_days=30)
    p = _enrolled(h)
    start = h.clock.now_ms()
    end = start + 30 * DAY_MS
    h.clock.advance(30 * DAY_MS - 1)
    for index, feature in enumerate(('recap', 'summary', 'ask', 'audio')):
        assert _reserve(h, p.account_id, f'before-{index}', feature=feature, units=400 if feature == 'audio' else 1)
    assert _usage(h, p)['membership_ends_at_ms'] == end
    assert _usage(h, p)['stop_reason'] != 'membership-ended'
    h.clock.advance(1)  # Exactly the end moment is already after the free month.
    for index, feature in enumerate(('recap', 'summary', 'ask', 'audio')):
        with pytest.raises(Failure) as failure:
            _reserve(h, p.account_id, f'after-{index}', feature=feature, units=400 if feature == 'audio' else 1)
        assert (failure.value.status, failure.value.body()) == (
            403, {'error': 'membership-ended', 'ends_at_ms': end})
    # Refusal wrote nothing, and the accepted work and its readable usage are still there.
    usage = _usage(h, p)
    assert usage['stop_reason'] == 'membership-ended'
    assert usage['membership_ends_at_ms'] == end
    assert h.rows("SELECT count(*) FROM hosted_usage_reservation WHERE state='reserved'") == [(4,)]
    assert h.rows('SELECT reserved_microusd FROM hosted_spend_total') == [(40,)]
    # Repeating an already accepted operation, including one in flight, is still allowed after the end.
    assert not _reserve(h, p.account_id, 'before-0')
    from recap_server import hosted_meter

    with db.transaction(h.config.database_path) as conn:
        assert hosted_meter.reserve_parts(conn, h.config, p.account_id, 'summary', 'before-1', units=1,
                                          costs={1: 10}, now_ms=h.clock.now_ms()) == (1,)
    assert h.rows('SELECT reserved_microusd FROM hosted_spend_total') == [(50,)]


def test_membership_end_unset_means_no_end_and_no_new_usage_field(tmp_path):
    h = Harness(tmp_path, hosted_enabled=True, hosted_budget_microusd=1000)
    p = _enrolled(h)
    assert 'membership_ends_at_ms' not in _usage(h, p)
    h.clock.advance(365 * DAY_MS)
    assert _reserve(h, p.account_id, 'a-year-later')
    assert 'membership_ends_at_ms' not in _usage(h, h.session(p))


def test_membership_end_can_be_set_after_enrollment_and_counts_from_the_original_date(tmp_path):
    h = Harness(tmp_path, hosted_enabled=True, hosted_budget_microusd=1000)
    p = _enrolled(h)
    start = h.clock.now_ms()
    h.clock.advance(10 * DAY_MS)
    h.config = h.app.state.context.config = Config(data_dir=h.data_dir, hosted_enabled=True,
                                                    hosted_budget_microusd=1000, hosted_membership_days=30)
    assert _usage(h, p)['membership_ends_at_ms'] == start + 30 * DAY_MS
    h.clock.advance(20 * DAY_MS)
    with pytest.raises(Failure) as failure:
        _reserve(h, p.account_id, 'late')
    assert failure.value.code == 'membership-ended'


def test_membership_end_is_per_account_own_enrollment(tmp_path):
    h = Harness(tmp_path, hosted_enabled=True, hosted_budget_microusd=1000, hosted_membership_days=30)
    first = _enrolled(h)
    first_start = h.clock.now_ms()
    h.clock.advance(10 * DAY_MS)
    second = _enrolled(h)
    second_start = h.clock.now_ms()
    h.clock.advance(20 * DAY_MS)  # First is at its exact end; second has ten days left.
    with pytest.raises(Failure) as failure:
        _reserve(h, first.account_id, 'first-after')
    assert failure.value.code == 'membership-ended'
    assert _reserve(h, second.account_id, 'second-before')
    assert _usage(h, second)['membership_ends_at_ms'] == second_start + 30 * DAY_MS
    assert first_start + 30 * DAY_MS < second_start + 30 * DAY_MS
    h.clock.advance(10 * DAY_MS)
    with pytest.raises(Failure) as failure:
        _reserve(h, second.account_id, 'second-after')
    assert failure.value.code == 'membership-ended'


def test_membership_days_setting_defaults_unset_and_validates_env():
    assert Config.from_env({'RECAP_DATA_DIR': '/synthetic/data'}).hosted_membership_days == 0
    assert Config.from_env({'RECAP_DATA_DIR': '/synthetic/data', 'RECAP_HOSTED_MEMBERSHIP_DAYS': '30'}).hosted_membership_days == 30
    for bad in ('-1', 'thirty', '30.5', ''):
        with pytest.raises(SystemExit):
            Config.from_env({'RECAP_DATA_DIR': '/synthetic/data', 'RECAP_HOSTED_MEMBERSHIP_DAYS': bad})
