"""Lock rules (addendum 4.4, decisions 7 and 8). "Deletable after" means now >= stored_at + duration. The anchor is
the account's first `db/` object stored on each UTC day by the server's clock; the key's own date never matters."""
import sqlite3

import pytest

from conftest import db_key, journal_key, put
from recap_server.config import DAY_MS, HOUR_MS

ANCHOR_LOCK = 35 * DAY_MS
INTERIM_LOCK = 48 * HOUR_MS
LOCKED = {'error': 'locked'}


def _delete(client, person, key):
    return client.delete('/v1/objects/' + key, headers=person.headers)


def _anchors(harness):
    return dict(harness.rows('SELECT key, is_anchor FROM object'))


def test_journal_and_every_meta_shape_are_never_deleted(harness, client):
    a = harness.account()
    keys = [journal_key(), 'meta/profile.rcp', 'meta/keycheck-2.rcp', 'meta/stores/20260110T010000Z.rcs']
    for key in keys:
        assert put(client, a, key, b'kept forever').status_code == 201
    for _ in range(3650 // 60):  # ten years, with the session kept in use
        harness.clock.advance(60 * DAY_MS)
        assert client.get('/v1/me', headers=a.headers).status_code == 200
    for key in keys:
        response = _delete(client, a, key)
        assert response.status_code == 409 and response.json() == LOCKED, key
    assert len(harness.rows('SELECT key FROM object')) == len(keys)


def test_an_anchor_is_locked_35_days_to_the_millisecond(harness, client):
    a = harness.account()
    put(client, a, db_key(1), b'anchor')
    assert _anchors(harness) == {db_key(1): 1}
    harness.clock.advance(20 * DAY_MS)
    assert _delete(client, a, db_key(1)).json() == LOCKED
    harness.clock.advance(15 * DAY_MS - 1)
    assert _delete(client, a, db_key(1)).json() == LOCKED
    harness.clock.advance(1)
    assert _delete(client, a, db_key(1)).status_code == 204
    assert harness.rows('SELECT count(*) FROM object') == [(0,)]


def test_a_36_day_anchor_is_deletable_even_when_newest(harness, client):
    a = harness.account()
    put(client, a, db_key(1), b'only snapshot')
    harness.clock.advance(36 * DAY_MS)
    response = _delete(client, a, db_key(1))
    assert response.status_code == 204 and response.content == b''
    assert harness.object_files() == []


def test_an_interim_is_locked_48_hours_and_needs_a_newer_object(harness, client):
    a = harness.account()
    put(client, a, db_key(1), b'anchor')
    harness.clock.advance(HOUR_MS)
    put(client, a, db_key(2), b'interim')
    assert _anchors(harness) == {db_key(1): 1, db_key(2): 0}
    harness.clock.advance(30 * HOUR_MS)
    assert _delete(client, a, db_key(2)).json() == LOCKED  # 30 hours
    harness.clock.advance(19 * HOUR_MS)
    assert _delete(client, a, db_key(2)).json() == LOCKED  # 49 hours, but nothing newer
    put(client, a, db_key(3), b'newer')
    assert _delete(client, a, db_key(2)).status_code == 204


def test_an_interim_exactly_at_48_hours(harness, client):
    a = harness.account()
    put(client, a, db_key(1), b'anchor')
    harness.clock.advance(HOUR_MS)
    put(client, a, db_key(2), b'interim')
    harness.clock.advance(HOUR_MS)
    put(client, a, db_key(3), b'newer interim')
    harness.clock.advance(INTERIM_LOCK - HOUR_MS - 1)  # db_key(2) is now 48 hours minus 1 ms old
    assert _delete(client, a, db_key(2)).json() == LOCKED
    harness.clock.advance(1)
    assert _delete(client, a, db_key(2)).status_code == 204


def test_ties_in_one_millisecond_go_by_row_id(harness, client):
    a = harness.account()
    for n in (1, 2, 3):
        put(client, a, db_key(n), b'same millisecond %d' % n)
    assert _anchors(harness) == {db_key(1): 1, db_key(2): 0, db_key(3): 0}
    harness.clock.advance(INTERIM_LOCK)
    assert _delete(client, a, db_key(3)).json() == LOCKED  # nothing has a higher row id
    assert _delete(client, a, db_key(2)).status_code == 204  # db_key(3) is newer by row id


def test_the_anchor_goes_by_the_servers_day_not_the_keys(harness, client):
    a = harness.account()
    old_name = db_key(1, day='20200101')
    put(client, a, old_name, b'named for 2020, stored today')
    put(client, a, db_key(2), b'named for today')
    assert _anchors(harness) == {old_name: 1, db_key(2): 0}
    harness.clock.advance(DAY_MS)  # the next UTC day
    put(client, a, db_key(3, day='20300101'), b'next day')
    assert _anchors(harness)[db_key(3, day='20300101')] == 1


def test_journal_and_meta_are_never_anchors(harness, client):
    a = harness.account()
    put(client, a, journal_key(), b'j')
    put(client, a, 'meta/profile.rcp', b'm')
    assert set(_anchors(harness).values()) == {0}


def test_the_index_refuses_a_second_anchor_on_one_day(harness):
    a = harness.account()
    conn = harness.connect()
    insert = ('INSERT INTO object(account_id, key, size, sha256, key_id, stored_at, is_anchor, file) '
              'VALUES (?, ?, 1, ?, ?, ?, 1, lower(hex(randomblob(16))))')
    conn.execute(insert, (a.account_id, db_key(1), '0' * 64, b'\0' * 16, 5 * DAY_MS))
    with pytest.raises(sqlite3.IntegrityError):
        conn.execute(insert, (a.account_id, db_key(2), '0' * 64, b'\0' * 16, 6 * DAY_MS - 1))
    conn.execute(insert, (a.account_id, db_key(3), '0' * 64, b'\0' * 16, 6 * DAY_MS))
    with pytest.raises(sqlite3.IntegrityError):
        conn.execute(insert, (a.account_id, journal_key(), '0' * 64, b'\0' * 16, 7 * DAY_MS))
    conn.close()


def test_a_missing_key_is_404(harness, client):
    a = harness.account()
    response = _delete(client, a, db_key(4))
    assert response.status_code == 404 and response.json() == {'error': 'not-found'}
