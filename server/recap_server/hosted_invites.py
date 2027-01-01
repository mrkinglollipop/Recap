"""Operator-issued hosted invites and account enrollment, under the caller's write transaction."""
import uuid
from urllib.parse import quote, urlsplit

from . import tokens
from .errors import Failure


def create(conn, *, now_ms, expires_at_ms):
    if expires_at_ms <= now_ms:
        raise ValueError('An invitation must expire in the future.')
    invite_id, code = str(uuid.uuid4()), tokens.new_token()
    conn.execute('INSERT INTO hosted_invite(id, code_hash, expires_at) VALUES (?, ?, ?)',
                 (invite_id, tokens.hash_token(code), expires_at_ms))
    return {'id': invite_id, 'code': code, 'expires_at_ms': expires_at_ms}


def revoke(conn, invite_id, *, now_ms):
    return conn.execute(
        'UPDATE hosted_invite SET revoked_at=? WHERE id=? AND redeemed_at IS NULL AND revoked_at IS NULL '
        'AND expires_at>?',
        (now_ms, invite_id, now_ms),
    ).rowcount == 1


def consume(conn, code, *, now_ms):
    """Call only after Apple identity and nonce verification. A refusal writes nothing."""
    if not tokens.well_formed(code):
        raise Failure(401, 'invite-invalid')
    if conn.execute(
        'UPDATE hosted_invite SET redeemed_at=? WHERE code_hash=? AND redeemed_at IS NULL AND revoked_at IS NULL '
        'AND expires_at>?',
        (now_ms, tokens.hash_token(code), now_ms),
    ).rowcount != 1:
        raise Failure(401, 'invite-invalid')


def enrolled_at(conn, account_id):
    row = conn.execute('SELECT enrolled_at FROM hosted_enrollment WHERE account_id=?', (account_id,)).fetchone()
    return None if row is None else row[0]


def owner_for_storage(conn, account_id):
    """The enrolled account id for a sign-in account or its hosted processing scope, or None."""
    row = conn.execute('SELECT account_id FROM hosted_enrollment WHERE account_id=?', (account_id,)).fetchone()
    if row is not None:
        return row[0]
    row = conn.execute('SELECT account_id FROM hosted_enrollment WHERE storage_account_id=?', (account_id,)).fetchone()
    return None if row is None else row[0]


def enroll(conn, account_id, *, now_ms):
    conn.execute('INSERT INTO hosted_enrollment(account_id, enrolled_at) VALUES (?, ?)', (account_id, now_ms))


def invitation_link(public_url, code):
    """The tappable invitation page link, with the code only in the URL fragment."""
    base = (public_url or '').strip().rstrip('/')
    if not base:
        return None
    parts = urlsplit(base)
    if (parts.scheme != 'https' or not parts.netloc or parts.path or parts.query or parts.fragment
            or parts.username or parts.password):
        return None
    return f'{parts.scheme}://{parts.netloc}/cloud/invite#code={quote(code, safe="")}'
