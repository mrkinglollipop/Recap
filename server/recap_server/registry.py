"""Keys and opaque recovery material (addendum 3.6, 3.8; SQLite registry).

Every caller holds BEGIN IMMEDIATE. All deliberate refusals precede writes: Context.run commits a Failure.
Ids are scoped to an account (R147); ordinals are append-only within it, and current means highest live ordinal.
No public key, switch, sealed records, mail or rate limits are ported. The server cannot inspect a wrap or a link.
"""
import base64
import binascii
import re
import uuid

from . import apple, events, sessions, writers
from .errors import code_changed, conflict, invalid, key_superseded, not_writer, unknown_key

HEX_ID = re.compile(r'[0-9a-f]{32}', re.ASCII)
MIN_WRAP = 28
MAX_WRAP = 1024


def body(raw):
    try:
        payload = apple.strict_json(bytes(raw))
    except Exception:  # Every malformed body, including excessive nesting, has the same answer.
        raise invalid('body') from None
    if not isinstance(payload, dict):
        raise invalid('body')
    return payload


def exact_fields(payload, required, optional=()):
    if not isinstance(payload, dict):
        raise invalid('body')
    missing = [name for name in required if name not in payload]
    unknown = set(payload) - set(required) - set(optional)
    if missing or unknown:
        raise invalid(*(missing or sorted(unknown)))


def _hex(payload, name):
    value = payload.get(name)
    if not isinstance(value, str) or not HEX_ID.fullmatch(value):
        raise invalid(name)
    return bytes.fromhex(value)


def encode(blob):
    return base64.b64encode(blob).decode('ascii')


def _base64(payload, name, low=MIN_WRAP, high=MAX_WRAP):
    value = payload.get(name)
    if not isinstance(value, str) or len(value) > 4 * -(-high // 3):
        raise invalid(name)
    try:
        raw = base64.b64decode(value, validate=True)
    except (ValueError, binascii.Error):
        raise invalid(name) from None
    if not low <= len(raw) <= high or encode(raw) != value:
        raise invalid(name)
    return raw


def _revision(payload):
    value = payload['expectedRevision']
    if type(value) is not int or not 0 <= value < 2**31 - 1:
        raise invalid('expectedRevision')
    return value


def _op_id(payload):
    value = payload['opId']
    try:
        if not isinstance(value, str) or str(uuid.UUID(value)) != value:
            raise ValueError
    except ValueError:
        raise invalid('opId') from None
    return value


def registration_fields(payload):
    exact_fields(payload, ('keyId',), ('supersedes', 'held', 'ordinal'))
    key_id = _hex(payload, 'keyId')
    supersedes = _hex(payload, 'supersedes') if 'supersedes' in payload else None
    held = payload.get('held', False)
    if type(held) is not bool:
        raise invalid('held')
    ordinal = payload.get('ordinal')
    if held:
        if type(ordinal) is not int or not 1 <= ordinal <= 255:
            raise invalid('ordinal')
    elif 'ordinal' in payload:
        raise invalid('ordinal')
    return key_id, supersedes, held, ordinal


def _next_ordinal(conn, account_id):
    value = conn.execute('SELECT coalesce(max(ordinal), 0) + 1 FROM key_registry WHERE account_id = ?',
                         (account_id,)).fetchone()[0]
    if value > 255:
        raise conflict()
    return value


def _adopted(key_id, ordinal):
    return {'result': 'adopted', 'keyId': key_id.hex(), 'ordinal': ordinal}


def register(conn, account_id, key_id: bytes, *, supersedes=None, held=False, ordinal=None, now_ms, config):
    """Adopt a candidate, retry its adoption, or re-seed a held key with its original ordinal (KA4/9/10/13)."""
    if not isinstance(key_id, bytes) or len(key_id) != 16:
        raise invalid('keyId')
    if type(held) is not bool:
        raise invalid('held')
    if held and (type(ordinal) is not int or not 1 <= ordinal <= 255):
        raise invalid('ordinal')
    if not held and ordinal is not None:
        raise invalid('ordinal')
    row = conn.execute('SELECT ordinal, superseded_at FROM key_registry WHERE account_id = ? AND key_id = ?',
                       (account_id, key_id)).fetchone()
    if row is not None:
        if row[1] is not None:
            raise key_superseded()
        if held and row[0] != ordinal:
            raise invalid('ordinal')
        return _adopted(key_id, row[0])
    old_id = None
    if held:
        # R153: restore/move retains the ordinals stamped in the phone's sealed objects.
        if conn.execute('SELECT 1 FROM key_registry WHERE account_id = ? AND ordinal = ?',
                        (account_id, ordinal)).fetchone():
            raise conflict()
    else:
        live = conn.execute('SELECT key_id, anchored_at, registered_at FROM key_registry '
                            'WHERE account_id = ? AND superseded_at IS NULL AND held = 0',
                            (account_id,)).fetchall()
        if live:
            if len(live) != 1 or live[0][0] != supersedes or live[0][1] is not None or (
                    live[0][2] > now_ms - config.key_supersede_ms):
                raise conflict()
            old_id = live[0][0]
        ordinal = _next_ordinal(conn, account_id)  # Before any supersede can commit with a refusal.
    if old_id is not None:
        _supersede(conn, account_id, old_id, key_id, now_ms)
    conn.execute('INSERT INTO key_registry(account_id, key_id, ordinal, registered_at, held) VALUES (?, ?, ?, ?, ?)',
                 (account_id, key_id, ordinal, now_ms, int(held)))
    return _adopted(key_id, ordinal)


def _supersede(conn, account_id, old_id, new_id, now_ms):
    conn.execute('UPDATE key_registry SET superseded_at = ?, superseded_by = ? WHERE account_id = ? AND key_id = ?',
                 (now_ms, new_id, account_id, old_id))


def usable_key(conn, account_id, key_id):
    row = conn.execute('SELECT superseded_at FROM key_registry WHERE account_id = ? AND key_id = ?',
                       (account_id, key_id)).fetchone()
    if row is None:
        raise unknown_key()
    if row[0] is not None:
        raise key_superseded()


def anchor(conn, account_id, key_id, *, now_ms):
    conn.execute('UPDATE key_registry SET anchored_at = ? WHERE account_id = ? AND key_id = ? AND anchored_at IS NULL',
                 (now_ms, account_id, key_id))


def current(conn, account_id):
    row = conn.execute('SELECT key_id FROM key_registry WHERE account_id = ? AND superseded_at IS NULL '
                       'ORDER BY ordinal DESC LIMIT 1', (account_id,)).fetchone()
    return row[0] if row else None


def list_keys(conn, account_id):
    rows = conn.execute('SELECT key_id, ordinal, registered_at, anchored_at IS NOT NULL, superseded_at IS NOT NULL '
                        'FROM key_registry WHERE account_id = ? ORDER BY ordinal', (account_id,)).fetchall()
    live = current(conn, account_id)
    links = conn.execute('SELECT older_key_id, newer_key_id, link FROM key_link WHERE account_id = ? '
                         'ORDER BY stored_at, older_key_id', (account_id,)).fetchall()
    objects = conn.execute('SELECT key_id, count(*) FROM object WHERE account_id = ? GROUP BY key_id ORDER BY key_id',
                           (account_id,)).fetchall()
    return {'keys': [{'keyId': k.hex(), 'ordinal': o, 'registeredAt': at, 'anchored': bool(a), 'superseded': bool(s)}
                     for k, o, at, a, s in rows], 'current': live.hex() if live else None,
            'links': [{'olderKeyId': o.hex(), 'newerKeyId': n.hex(), 'link': encode(b)} for o, n, b in links],
            'objects': [{'keyId': k.hex(), 'count': n} for k, n in objects]}


def get_recovery(conn, account_id):
    row = conn.execute('SELECT revision, changed_at FROM recovery_code WHERE account_id = ?', (account_id,)).fetchone()
    wraps = conn.execute('SELECT key_id, code_id, wrap FROM key_wrap WHERE account_id = ? ORDER BY stored_at, key_id',
                         (account_id,)).fetchall()
    return {'revision': row[0] if row else 0, 'changedAt': row[1] if row else None,
            'wraps': [{'keyId': k.hex(), 'codeId': c.hex(), 'wrap': encode(w)} for k, c, w in wraps]}


def _recovery_fields(payload):
    return _hex(payload, 'codeId'), _base64(payload, 'wrap'), _revision(payload), _op_id(payload)


def _store_recovery(conn, account_id, key_id, code_id, wrap, revision, op_id, now_ms):
    conn.execute('INSERT INTO key_wrap(account_id, key_id, code_id, wrap, revision, stored_at) VALUES (?, ?, ?, ?, ?, ?) '
                 'ON CONFLICT(account_id, key_id) DO UPDATE SET code_id = excluded.code_id, wrap = excluded.wrap, '
                 'revision = excluded.revision, stored_at = excluded.stored_at',
                 (account_id, key_id, code_id, wrap, revision, now_ms))
    conn.execute('INSERT INTO recovery_code(account_id, revision, last_op_id, changed_at) VALUES (?, ?, ?, ?) '
                 'ON CONFLICT(account_id) DO UPDATE SET revision = excluded.revision, last_op_id = excluded.last_op_id, '
                 'changed_at = excluded.changed_at', (account_id, revision, op_id, now_ms))
    anchor(conn, account_id, key_id, now_ms=now_ms)


def _notice(conn, account_id, session_id, kind, now_ms):
    label = conn.execute('SELECT device_label FROM session WHERE id = ? AND account_id = ?',
                         (session_id, account_id)).fetchone()[0]
    events.record(conn, account_id, kind, now_ms=now_ms, session_id=session_id, device_label=label)


def put_recovery(conn, account_id, session_id, key_id, payload, *, now_ms):
    exact_fields(payload, ('codeId', 'wrap', 'expectedRevision', 'opId'))
    code_id, wrap, expected, op_id = _recovery_fields(payload)
    row = conn.execute('SELECT revision, last_op_id FROM recovery_code WHERE account_id = ?', (account_id,)).fetchone()
    if row and row[1] == op_id:
        return {'revision': row[0]}
    revision = row[0] if row else 0
    if revision != expected:
        raise conflict()
    if revision:
        sessions.require_fresh_proof(conn, session_id, now_ms=now_ms)
    elif not writers.is_writer(conn, account_id, session_id):
        raise not_writer()
    usable_key(conn, account_id, key_id)
    _store_recovery(conn, account_id, key_id, code_id, wrap, revision + 1, op_id, now_ms)
    if revision:
        _notice(conn, account_id, session_id, 'recovery-code-replaced', now_ms)
    return {'revision': revision + 1}


def start_fresh(conn, account_id, session_id, payload, *, now_ms):
    exact_fields(payload, ('keyId', 'after', 'codeId', 'wrap', 'expectedRevision', 'opId'))
    key_id = _hex(payload, 'keyId')
    after = _hex(payload, 'after') if payload['after'] is not None else None
    code_id, wrap, expected, op_id = _recovery_fields(payload)
    row = conn.execute('SELECT ordinal, superseded_at FROM key_registry WHERE account_id = ? AND key_id = ?',
                       (account_id, key_id)).fetchone()
    if row:
        if row[1] is not None:
            raise key_superseded()
        landed = conn.execute('SELECT code_id, revision FROM key_wrap WHERE account_id = ? AND key_id = ?',
                              (account_id, key_id)).fetchone()
        if landed and landed[0] == code_id:
            return {**_adopted(key_id, row[0]), 'revision': landed[1]}
        raise conflict()
    sessions.require_fresh_proof(conn, session_id, now_ms=now_ms)
    live = current(conn, account_id)
    if live != after:
        raise conflict()
    row = conn.execute('SELECT revision FROM recovery_code WHERE account_id = ?', (account_id,)).fetchone()
    revision = row[0] if row else 0
    if revision != expected:
        raise code_changed()
    ordinal = _next_ordinal(conn, account_id)
    if live is not None:
        anchored = conn.execute('SELECT anchored_at FROM key_registry WHERE account_id = ? AND key_id = ?',
                                (account_id, live)).fetchone()[0]
        if anchored is None:
            _supersede(conn, account_id, live, key_id, now_ms)
    conn.execute('INSERT INTO key_registry(account_id, key_id, ordinal, registered_at) VALUES (?, ?, ?, ?)',
                 (account_id, key_id, ordinal, now_ms))
    _store_recovery(conn, account_id, key_id, code_id, wrap, revision + 1, op_id, now_ms)
    _notice(conn, account_id, session_id, 'fresh-start', now_ms)
    return {**_adopted(key_id, ordinal), 'revision': revision + 1}


def put_link(conn, account_id, payload, *, now_ms):
    exact_fields(payload, ('olderKeyId', 'newerKeyId', 'link'))
    older, newer = _hex(payload, 'olderKeyId'), _hex(payload, 'newerKeyId')
    link = _base64(payload, 'link')
    if older == newer:
        raise invalid('newerKeyId')
    found = dict(conn.execute('SELECT key_id, superseded_at FROM key_registry WHERE account_id = ? '
                             'AND key_id IN (?, ?)', (account_id, older, newer)).fetchall())
    if older not in found or newer not in found:
        raise unknown_key()
    if found[newer] is not None:
        raise key_superseded()
    stored = conn.execute('INSERT INTO key_link(account_id, older_key_id, newer_key_id, link, stored_at) '
                          'VALUES (?, ?, ?, ?, ?) ON CONFLICT(account_id, older_key_id) DO NOTHING RETURNING 1',
                          (account_id, older, newer, link, now_ms)).fetchone()
    # R153: follow the STORED chain, including destinations whose wrap was already retired.
    # UNION terminates cycles; the older wrap itself cannot justify its own deletion.
    conn.execute('WITH RECURSIVE reachable(key_id) AS ('
                 'SELECT newer_key_id FROM key_link WHERE account_id = ? AND older_key_id = ? '
                 'UNION SELECT l.newer_key_id FROM key_link l JOIN reachable r ON l.older_key_id = r.key_id '
                 'WHERE l.account_id = ?) '
                 'DELETE FROM key_wrap WHERE account_id = ? AND key_id = ? AND revision <= '
                 '(SELECT max(w.revision) FROM key_wrap w JOIN reachable r ON w.key_id = r.key_id '
                 'WHERE w.account_id = ? AND w.key_id != ?)',
                 (account_id, older, account_id, account_id, older, account_id, older))
    return {'result': 'linked' if stored else 'already'}
