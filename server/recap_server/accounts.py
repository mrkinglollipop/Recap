"""Accounts: the one place that creates one, and the one place a sign-in starts a session (addendum 3.1, 3.3, 3.4).

All functions here run inside one `BEGIN IMMEDIATE` transaction that the caller holds (`Context.run`), after the
identity token has already been verified outside it: no network call ever holds the write lock. An unexpected failure
rolls everything back. A deliberate refusal after taking a nonce spends it.

`sessions.start` and `writers.assign` are called through their module names, so the structural test can see that
only accounts starts sessions; accounts and me.py assign writers.
"""
import uuid
from dataclasses import dataclass, field

from . import events, hosted_delete, hosted_invites, nonces, sessions, writers
from .errors import Failure, already_linked, apple_in_use, apple_refused, apple_signups_closed


@dataclass(frozen=True)
class SignedIn:
    """The answer to a sign-in. The token, the account id and the session id are kept out of `repr`."""
    account_id: str = field(repr=False)
    session_id: str = field(repr=False)
    token: str = field(repr=False)
    created: bool


def new_account_row(conn, *, now_ms):
    """Allocate a storage namespace; only verified sign-in attaches an identity and session."""
    account_id = str(uuid.uuid4())
    conn.execute('INSERT INTO account(id, created_at) VALUES (?, ?)', (account_id, now_ms))
    return account_id


def sign_in_with_apple(conn, identity, raw_nonce, device_label, *, now_ms, config, invite_code=None, expected_account_id=None):
    """Takes the sign-in nonce (401 apple-refused when it is not live), then finds the account by the token's `sub` or
    creates it, and starts an `apple` session.

    - Found: a `revoked_at` is cleared, because Apple issues a token only after new consent (SV4 confirms this). The
      sealed refresh token is left alone, and so is the writer row, whatever it holds. `created` is false.
    - Not found: if sign-ups are closed, require a hosted invite; without one answer 401 apple-signups-closed.
      Otherwise create an account (uuid4), its Apple identity, session and writer. `created` is true.
    - When hosted is enabled, a supplied invite can enroll a new or existing account. An enrolled account never
      spends another invite, even when signing in again after a lost response.

    Records session-started and, for a created account, apple-linked, hidden from the acting session."""
    if not nonces.take(conn, raw_nonce, 'sign-in', None, now_ms=now_ms):
        raise apple_refused(401)
    row = conn.execute('SELECT account_id, revoked_at FROM apple_identity WHERE sub = ?', (identity.sub,)).fetchone()
    has_invite = config.hosted_enabled and invite_code is not None
    if expected_account_id is not None:
        if not has_invite:
            raise Failure(401, 'invite-invalid')
        if row is None or row[0] != expected_account_id:
            raise Failure(409, 'different-account')
    if row is None and not config.new_apple_accounts and not has_invite:
        raise apple_signups_closed()
    enroll = has_invite and (row is None or hosted_invites.enrolled_at(conn, row[0]) is None)
    # Context.run commits deliberate refusals. Validate and take the invite before any account or session writes.
    if enroll:
        if row is not None and hosted_delete.in_progress(conn, row[0]):
            raise Failure(409, 'deletion-in-progress')
        hosted_invites.consume(conn, invite_code, now_ms=now_ms)
    if row is not None:
        account_id, revoked_at = row
        if enroll:
            hosted_invites.enroll(conn, account_id, now_ms=now_ms)
        if revoked_at is not None:
            conn.execute('UPDATE apple_identity SET revoked_at = NULL WHERE sub = ?', (identity.sub,))
        started = sessions.start(conn, account_id, 'apple', device_label, now_ms=now_ms)
        _sign_in_event(conn, account_id, started.session_id, device_label, now_ms)
        return SignedIn(account_id, started.session_id, started.token, False)
    account_id = new_account_row(conn, now_ms=now_ms)
    if enroll:
        hosted_invites.enroll(conn, account_id, now_ms=now_ms)
    conn.execute('INSERT INTO apple_identity(sub, account_id, linked_at) VALUES (?, ?, ?)',
                 (identity.sub, account_id, now_ms))
    started = sessions.start(conn, account_id, 'apple', device_label, now_ms=now_ms)
    _sign_in_event(conn, account_id, started.session_id, device_label, now_ms)
    events.record(conn, account_id, 'apple-linked', now_ms=now_ms, session_id=started.session_id,
                  device_label=sessions.label(device_label))
    writers.assign(conn, account_id, started.session_id, now_ms=now_ms)
    return SignedIn(account_id, started.session_id, started.token, True)


def prove_with_apple(conn, session_id, account_id, identity, raw_nonce, *, now_ms):
    """Fresh proof on this session from a new Apple token (addendum 3.3). The proof nonce must be this session's, and
    the token's `sub` must be this account's linked, unrevoked Apple identity; otherwise 403 apple-refused, one answer
    for all of these. The nonce is spent once taken, because the refusal still commits. Proof never
    creates an account or a session, never links a `sub` and never changes the writer."""
    if not nonces.take(conn, raw_nonce, 'proof', session_id, now_ms=now_ms):
        raise apple_refused(403)
    row = conn.execute('SELECT 1 FROM apple_identity WHERE sub = ? AND account_id = ? AND revoked_at IS NULL',
                       (identity.sub, account_id)).fetchone()
    if row is None:
        raise apple_refused(403)
    sessions.prove(conn, session_id, now_ms=now_ms)


def _sign_in_event(conn, account_id, session_id, device_label, now_ms):
    events.record(conn, account_id, 'session-started', now_ms=now_ms, session_id=session_id,
                  device_label=sessions.label(device_label), method='apple')


def link_apple(conn, session_id, account_id, identity, raw_nonce, *, now_ms):
    """Link a verified sub using this session's one-time proof nonce. Refusals spend a taken nonce.

    R147 permits replacing a revoked identity. A live different identity still refuses; no unlink is exposed.
    All identity refusals precede changes to the identity or events, even though the nonce is deliberately spent.
    """
    if not nonces.take(conn, raw_nonce, 'proof', session_id, now_ms=now_ms):
        raise apple_refused(403)
    owner = conn.execute('SELECT account_id FROM apple_identity WHERE sub = ?', (identity.sub,)).fetchone()
    if owner is not None and owner[0] != account_id:
        raise apple_in_use()
    existing = conn.execute('SELECT sub, revoked_at FROM apple_identity WHERE account_id = ?',
                            (account_id,)).fetchone()
    if existing is not None:
        if existing[0] == identity.sub and existing[1] is None:
            return
        if existing[0] != identity.sub and existing[1] is None:
            raise already_linked()
    device_label = conn.execute('SELECT device_label FROM session WHERE id = ? AND account_id = ?',
                                (session_id, account_id)).fetchone()[0]
    if existing is not None and existing[0] == identity.sub:
        conn.execute('UPDATE apple_identity SET revoked_at = NULL WHERE sub = ?', (identity.sub,))
    else:
        if existing is not None:  # A revoked row's sealed token cannot follow a different Apple identity.
            conn.execute('DELETE FROM apple_identity WHERE account_id = ?', (account_id,))
        conn.execute('INSERT INTO apple_identity(sub, account_id, linked_at) VALUES (?, ?, ?)',
                     (identity.sub, account_id, now_ms))
    conn.execute('UPDATE account SET no_method_since = NULL WHERE id = ?', (account_id,))
    events.record(conn, account_id, 'apple-linked', now_ms=now_ms, session_id=session_id, device_label=device_label)


def sign_in_with_passkey(conn, account_id, device_label, *, now_ms):
    """An assertion can only sign into an existing account; it never creates one or changes its writer."""
    conn.execute('UPDATE account SET no_method_since = NULL WHERE id = ?', (account_id,))
    started = sessions.start(conn, account_id, 'passkey', device_label, now_ms=now_ms)
    events.record(conn, account_id, 'session-started', now_ms=now_ms, session_id=started.session_id,
                  device_label=sessions.label(device_label), method='passkey')
    return {'token': started.token, 'accountId': account_id, 'created': False}
