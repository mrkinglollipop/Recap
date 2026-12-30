"""AGT1: the marker an agent leaves on a commitment or key detail it has dealt with ("I made this reminder").

It exists so two agents, or two runs of one, do not suggest the same thing twice, and a marker says nothing about
whether the thing was done. Marking a commitment (kind follow_up) also tells the phone to set its status to done,
so it leaves Today's Commitments. Marking a key detail changes nothing the owner sees. The owner's Done on Today sets the
commitment's status to done on the phone, and the mirror reads that back as handled (see Mirror._mark).
"""
import json

from . import feed, mirror
from .errors import Failure

KINDS = ('follow_up', 'key_detail')
MAX_IDS = 100


def known(config, account_id, kind, ids):
    """The IDs of `ids` that exist in this account's mirror now."""
    store = mirror.Mirror(config, account_id)
    if kind == 'follow_up':
        present = {row['id'] for row in store.list_follow_ups()}
    else:
        present = {row['id'] for row in store.list_key_details()}
    return present.intersection(ids)


def mark(conn, config, account_id, kind, ids, handled, note, now_ms):
    """Set or clear the marker on each ID (all or nothing). Marking again replaces the earlier time and note.

    Marking a commitment also queues one phone edit (status done) for each that is not already done, so it clears from
    Today; returns how many were queued. Clearing a marker leaves the commitment's status alone.
    """
    if kind not in KINDS:
        raise Failure(422, 'invalid', message='kind must be follow_up or key_detail')
    missing = sorted(set(ids) - known(config, account_id, kind, ids))
    if missing:
        raise Failure(404, 'not-found', message='Not in your Recap: ' + ', '.join(missing[:10]))
    cipher = mirror.account_cipher(conn, config, account_id, create=True)
    sealed = cipher.encrypt(json.dumps(note, ensure_ascii=False).encode()) if note is not None else None
    for ident in dict.fromkeys(ids):
        if handled:
            conn.execute('INSERT INTO mirror_handled(account_id, kind, item_id, handled_at, note) VALUES (?, ?, ?, ?, ?) '
                         'ON CONFLICT(account_id, kind, item_id) DO UPDATE SET handled_at = excluded.handled_at, '
                         'note = excluded.note', (account_id, kind, ident, now_ms, sealed))
        else:
            conn.execute('DELETE FROM mirror_handled WHERE account_id = ? AND kind = ? AND item_id = ?',
                         (account_id, kind, ident))
    queued = 0
    if handled and kind == 'follow_up':
        statuses = {row['id']: row['status'] for row in mirror.Mirror(config, account_id).list_follow_ups()}
        for ident in dict.fromkeys(ids):
            if statuses.get(ident) == 'done':
                continue
            payload = {'by': 'Claude', 'id': ident, 'changes': {'status': 'done'}}
            try:
                _, inserted = feed.enqueue(conn, account_id, f'handled:{ident}:{now_ms}', 'update_follow_up', payload,
                                           now_ms=now_ms, config=config)
            except Failure:
                continue  # The feed is full: the marker still holds, and Today keeps the line until the feed drains.
            queued += inserted
    return queued
