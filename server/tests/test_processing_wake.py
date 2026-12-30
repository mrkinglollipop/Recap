"""Processing-done wakes (processing/wake.py, migration 025): the networkless worker records a wake in the transaction
that ends a job; the API process sends it through APNs and marks it sent, with dedupe, retry and caps. Real migrated
SQLite; the sender is a fake, so no test reaches Apple."""
import time

import httpx
import pytest

from conftest import Harness
from recap_server import db
from recap_server.processing import wake


class Sender:
    """Stands in for `push.APNs`: records each account it wakes, or raises what the test says."""

    def __init__(self):
        self.sent = []
        self.error = None

    def __call__(self, account_id):
        if self.error is not None:
            raise self.error
        self.sent.append(account_id)


def apns_error(status):
    request = httpx.Request('POST', 'https://api.push.apple.com/3/device/x')
    return httpx.HTTPStatusError('apns', request=request, response=httpx.Response(status, request=request))


@pytest.fixture
def h(tmp_path):
    return Harness(tmp_path)


def ask(h, account_id, now=None):
    with db.transaction(h.config.database_path) as conn:
        assert wake.enqueue(conn, account_id, h.clock.now_ms() if now is None else now)


def drain(h, sender, **kwargs):
    return wake.drain(h.config.database_path, sender, h.clock, **kwargs)


def pending(h):
    return h.rows('SELECT account_id FROM processing_wake WHERE wanted > sent ORDER BY account_id')


def test_a_wake_is_sent_once_and_marked_sent(h):
    a = h.account()
    sender = Sender()
    ask(h, a.account_id)
    assert drain(h, sender) == {'sent': 1, 'retry': 0, 'dropped': 0}
    assert sender.sent == [a.account_id] and pending(h) == []
    assert drain(h, sender) == {'sent': 0, 'retry': 0, 'dropped': 0}
    assert sender.sent == [a.account_id], 'a sent wake is never sent again'


def test_a_burst_of_finished_jobs_is_one_push_and_the_next_waits_its_spacing(h):
    a, b = h.account(), h.account()
    sender = Sender()
    for _ in range(5):
        ask(h, a.account_id)
    ask(h, b.account_id)
    assert drain(h, sender)['sent'] == 2
    assert sorted(sender.sent) == sorted([a.account_id, b.account_id])
    ask(h, a.account_id)  # another job finished right after the push
    h.clock.advance(wake.SPACING_MS - 1)
    assert drain(h, sender)['sent'] == 0, 'an account is woken at most once per spacing'
    h.clock.advance(1)
    assert drain(h, sender)['sent'] == 1 and sender.sent.count(a.account_id) == 2


def test_a_wake_asked_for_while_one_is_being_sent_is_not_lost(h):
    a = h.account()
    ask(h, a.account_id)

    def send_and_finish_another_job(account_id):
        ask(h, account_id)  # the worker ends another job while the API is talking to Apple
    assert drain(h, send_and_finish_another_job)['sent'] == 1
    assert pending(h) == [(a.account_id,)], 'the later wake is still to be sent'
    h.clock.advance(wake.SPACING_MS)
    sender = Sender()
    assert drain(h, sender)['sent'] == 1 and sender.sent == [a.account_id] and pending(h) == []


def test_a_slow_batch_spaces_and_backs_off_from_when_each_send_ended(h):
    a, b = h.account(), h.account()
    ask(h, a.account_id, now=h.clock.now_ms() - 1)
    ask(h, b.account_id)

    def slow(account_id):
        h.clock.advance(4_000)  # Apple takes four seconds a push
        if account_id == b.account_id:
            ask(h, account_id)  # another of B's jobs ends during its send
            raise httpx.ConnectError('slow network')
    assert drain(h, slow) == {'sent': 1, 'retry': 1, 'dropped': 0}
    rows = dict((r[0], r[1:]) for r in h.rows('SELECT account_id, sent_at, next_at FROM processing_wake'))
    end = h.clock.now_ms()
    assert rows[a.account_id] == (end - 4_000, end - 4_000 + wake.SPACING_MS), "A's spacing runs from its send"
    assert rows[b.account_id][1] == end + wake.BACKOFF_MS[0], "B's backoff runs from its failure"


def test_a_passing_failure_is_retried_with_backoff_until_the_attempt_cap(h):
    a = h.account()
    ask(h, a.account_id)
    sender = Sender()
    sender.error = httpx.ConnectError('no route')
    assert drain(h, sender) == {'sent': 0, 'retry': 1, 'dropped': 0}
    assert drain(h, sender)['retry'] == 0, 'not again before its backoff'
    for waited in wake.BACKOFF_MS[:-1]:
        h.clock.advance(waited - 1)
        assert drain(h, sender)['retry'] == 0, 'not before its backoff'
        h.clock.advance(1)
        assert drain(h, sender)['retry'] == 1
    h.clock.advance(wake.BACKOFF_MS[-1])
    assert drain(h, sender) == {'sent': 0, 'retry': 0, 'dropped': 1}, 'the fifth failure gives up'
    assert pending(h) == []
    assert h.rows('SELECT attempts FROM processing_wake') == [(0,)]


def test_apns_busy_is_retried_and_then_sent(h):
    a = h.account()
    ask(h, a.account_id)
    sender = Sender()
    sender.error = apns_error(429)
    assert drain(h, sender)['retry'] == 1
    sender.error = None
    h.clock.advance(wake.BACKOFF_MS[0])
    assert drain(h, sender)['sent'] == 1 and sender.sent == [a.account_id]


@pytest.mark.parametrize('status', [400, 410])
def test_a_token_apple_refuses_is_not_retried(h, status):
    a = h.account()
    ask(h, a.account_id)
    sender = Sender()
    sender.error = apns_error(status)
    assert drain(h, sender) == {'sent': 0, 'retry': 0, 'dropped': 1}
    assert pending(h) == []
    sender.error = None
    ask(h, a.account_id)  # a later job, perhaps after the phone registered a new token
    h.clock.advance(wake.SPACING_MS)
    assert drain(h, sender)['sent'] == 1


def test_a_wake_too_old_to_matter_is_dropped_unsent(h):
    a = h.account()
    ask(h, a.account_id)
    h.clock.advance(wake.MAX_AGE_MS + 1)
    sender = Sender()
    assert drain(h, sender) == {'sent': 0, 'retry': 0, 'dropped': 1} and sender.sent == []


def test_one_pass_sends_at_most_its_batch_oldest_first(h):
    people = [h.account() for _ in range(3)]
    for i, person in enumerate(people):
        ask(h, person.account_id, now=h.clock.now_ms() - 3 + i)
    sender = Sender()
    assert drain(h, sender, limit=2)['sent'] == 2
    assert sender.sent == [people[0].account_id, people[1].account_id]
    assert drain(h, sender, limit=2)['sent'] == 1 and sender.sent[-1] == people[2].account_id


def test_a_wake_that_cannot_be_written_leaves_the_callers_transaction_whole(h):
    a = h.account()
    with db.transaction(h.config.database_path) as conn:
        conn.execute("INSERT INTO processing_settings(account_id, mode, updated_at) VALUES (?, 'server_only', 1)",
                     (a.account_id,))
        assert wake.enqueue(conn, 'no-such-account', h.clock.now_ms()) is False  # the foreign key refuses it
    assert h.rows('SELECT mode FROM processing_settings') == [('server_only',)]
    assert h.rows('SELECT count(*) FROM processing_wake') == [(0,)]


def test_deleting_the_account_removes_its_wake(h):
    a, b = h.account(), h.account()
    ask(h, a.account_id)
    ask(h, b.account_id)
    with db.transaction(h.config.database_path) as conn:
        conn.execute('DELETE FROM account WHERE id = ?', (a.account_id,))
    assert pending(h) == [(b.account_id,)]


def test_the_running_api_sends_the_workers_wakes(tmp_path):
    h = Harness(tmp_path, wake_seconds=0.01)
    a = h.account()
    sender = Sender()
    h.app.state.context.push_notify = sender
    with h.client():
        ask(h, a.account_id)  # as the worker container does, through the shared database
        deadline = time.monotonic() + 5
        # Done means sent and marked sent: the send happens before the pass commits its mark.
        while (not sender.sent or pending(h)) and time.monotonic() < deadline:
            time.sleep(0.01)
    assert sender.sent == [a.account_id] and pending(h) == []
