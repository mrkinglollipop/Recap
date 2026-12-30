"""Sessions: starting one, finding the account behind a bearer token, and ending one. Only the
token's SHA-256 is stored; the token is shown once, to the caller of `start`.

Recap's lifetime is 90 idle days with no absolute limit (addendum 3.5): uploads run in the background, and a forced
sign-in would silently stop the backup. A session idle exactly 90 days is dead. There is no email or password
sign-in. Only Sign in with Apple starts a session in the package (`accounts.sign_in_with_apple`, SV2); the tests'
helper calls `start` directly. SV4's passkey sign-in will be the second caller.

Fresh proof (addendum 3.3) is `proved_at` within the last 5 minutes on this session: `start` sets it, `prove` sets it
again, and `has_fresh_proof` asks. SV3 requires it without consuming it; SV4 consumes it only for deletion.
"""
import uuid
from dataclasses import dataclass, field

from . import clock as clocks
from . import tokens
from .config import DAY_MS, MINUTE_MS
from .errors import proof_needed, signed_out

IDLE_MS = 90 * DAY_MS
METHODS = ('apple', 'passkey')
LABEL_MAX = 100
PROOF_MS = 5 * MINUTE_MS  # Fresh proof lasts 5 minutes (addendum 3.3), and is gone at exactly 5.
# A live session: not ended, and used less than IDLE_MS ago. `?` is now - IDLE_MS.
LIVE = 'ended_at IS NULL AND last_used_at > ?'


@dataclass(frozen=True)
class Started:
    """A new session. The token is kept out of `repr`, so it cannot reach a log by accident."""
    session_id: str
    token: str = field(repr=False)


def _now(now_ms):
    return clocks.SYSTEM.now_ms() if now_ms is None else now_ms


def label(device_label):
    """The model string, whitespace folded, at most 100 characters."""
    return ' '.join((device_label or '').split())[:LABEL_MAX]


def start(conn, account_id, method, device_label, *, now_ms=None):
    """A new session for `account_id`, signed in by `method` ('apple' or 'passkey'). Having just signed in counts as
    fresh proof, so `proved_at` is set (addendum 3.3). Returns the session id and the token, once."""
    if method not in METHODS:
        raise ValueError('method must be apple or passkey')
    now = _now(now_ms)
    token = tokens.new_token()
    session_id = str(uuid.uuid4())
    conn.execute('INSERT INTO session(id, account_id, token_hash, device_label, method, created_at, last_used_at, '
                 'proved_at, events_seen) VALUES (?, ?, ?, ?, ?, ?, ?, ?, '
                 '(SELECT coalesce(max(id), 0) FROM account_event WHERE account_id = ?))',
                 (session_id, account_id, tokens.hash_token(token), label(device_label), method, now, now, now, account_id))
    return Started(session_id, token)


def bearer(header):
    if not header or not header.startswith('Bearer '):
        return None
    token = header[len('Bearer '):].strip()
    return token if tokens.well_formed(token) else None


def authenticate(conn, header, *, now_ms=None):
    """(session id, account id) for a live session, which is marked used now; otherwise signed-out. The caller holds
    the write lock. `last_used_at` never moves backwards if the clock does."""
    token = bearer(header)
    if token is None:
        raise signed_out()
    now = _now(now_ms)
    row = conn.execute('UPDATE session SET last_used_at = max(last_used_at, ?) WHERE token_hash = ? AND ' + LIVE +  # noqa: S608 -- LIVE is a constant
                       ' RETURNING id, account_id', (now, tokens.hash_token(token), now - IDLE_MS)).fetchone()
    if row is None:
        raise signed_out()
    return row[0], row[1]


def is_live(conn, session_id, account_id, *, now_ms=None):
    """Whether the session is still live, changing nothing (the PUT's commit-time check)."""
    now = _now(now_ms)
    return conn.execute('SELECT 1 FROM session WHERE id = ? AND account_id = ? AND ' + LIVE,  # noqa: S608 -- constant
                        (session_id, account_id, now - IDLE_MS)).fetchone() is not None


def end(conn, session_id, *, now_ms=None):
    """Ends the session. Ending one already ended changes nothing. SV3's sign-out routes call this."""
    conn.execute('UPDATE session SET ended_at = ? WHERE id = ? AND ended_at IS NULL', (_now(now_ms), session_id))


def prove(conn, session_id, *, now_ms=None):
    """Fresh proof on this session, now. The caller has checked the proof and holds the write lock."""
    conn.execute('UPDATE session SET proved_at = ? WHERE id = ? AND ended_at IS NULL', (_now(now_ms), session_id))


def has_fresh_proof(conn, session_id, *, now_ms=None):
    """True when the session is live and was proved in the last 5 minutes: now - PROOF_MS < proved_at <= now. The upper
    bound stops a clock stepped back from stretching the window. SV3 does not consume proof; SV4's deletion may."""
    now = _now(now_ms)
    return conn.execute('SELECT 1 FROM session WHERE id = ? AND ' + LIVE +  # noqa: S608 -- LIVE is a constant
                        ' AND proved_at > ? AND proved_at <= ?',
                        (session_id, now - IDLE_MS, now - PROOF_MS, now)).fetchone() is not None


def require_fresh_proof(conn, session_id, *, now_ms):
    if not has_fresh_proof(conn, session_id, now_ms=now_ms):
        raise proof_needed()
