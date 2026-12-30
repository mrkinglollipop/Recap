"""The one-time Sign in with Apple nonce (addendum 3.1), kept like the passkey challenges.

A nonce is `tokens.new_token()`: 32 random bytes, 43 base64url characters, shown once to the phone that asked and stored
only as `tokens.hash_token(raw)`. It lives `apple_nonce_ms` (10 minutes) and is dead at exactly that age.

Two purposes, never interchangeable: a `sign-in` nonce belongs to nobody yet; a `proof` nonce belongs to the session that
asked, and asking again replaces it. `take` deletes the row with DELETE ... RETURNING, so of any number of requests that
name one nonce, only one can ever spend it.

The caller takes the nonce only after the identity token has passed every check, so a refused token leaves its nonce
live. The raw nonce is not a secret between the server and an attacker: without it a copied identity token is useless anyway.
"""
from . import tokens
from .errors import slowed

PURPOSES = ('sign-in', 'proof')
PRUNE = 100  # Expired rows removed per issue, at most.


def _purpose_fits(purpose, session_id):
    if purpose not in PURPOSES or (purpose == 'sign-in') != (session_id is None):
        raise ValueError('a sign-in nonce has no session; a proof nonce has one')


def issue(conn, purpose, session_id, *, now_ms, config):
    """A new nonce: (raw, expires_at). The caller holds the write lock. Expired rows go first, at most 100 of them. A
    proof nonce replaces this session's earlier one. Live sign-in nonces are capped at `apple_nonce_max`: at the cap the
    answer is 429 slowed, which bounds the disk an unauthenticated route can use."""
    _purpose_fits(purpose, session_id)
    conn.execute('DELETE FROM apple_nonce WHERE nonce_hash IN '
                 '(SELECT nonce_hash FROM apple_nonce WHERE expires_at <= ? LIMIT ?)', (now_ms, PRUNE))
    if session_id is not None:
        conn.execute('DELETE FROM apple_nonce WHERE session_id = ? AND purpose = ?', (session_id, purpose))
    else:
        live, = conn.execute("SELECT count(*) FROM apple_nonce WHERE purpose = 'sign-in' AND expires_at > ?",
                             (now_ms,)).fetchone()
        if live >= config.apple_nonce_max:
            raise slowed()
    raw = tokens.new_token()
    expires_at = now_ms + config.apple_nonce_ms
    conn.execute('INSERT INTO apple_nonce(nonce_hash, purpose, session_id, expires_at) VALUES (?, ?, ?, ?)',
                 (tokens.hash_token(raw), purpose, session_id, expires_at))
    return raw, expires_at


def take(conn, raw, purpose, session_id, *, now_ms):
    """Spends a live nonce of this purpose and session. True only for the one request that removed the row."""
    _purpose_fits(purpose, session_id)
    if not tokens.well_formed(raw):
        return False
    row = conn.execute('DELETE FROM apple_nonce WHERE nonce_hash = ? AND purpose = ? AND session_id IS ? '
                       'AND expires_at > ? RETURNING 1',
                       (tokens.hash_token(raw), purpose, session_id, now_ms)).fetchone()
    return row is not None
