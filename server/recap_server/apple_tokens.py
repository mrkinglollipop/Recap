"""Code exchange storage and the durable post-deletion revocation worker. Network calls hold no SQLite lock."""
import uuid

from . import apple, db
from .server_keys import TokenKeys


class AppleTokens:
    def __init__(self, config, clock, post, keys=None):
        self.config, self.clock, self.post = config, clock, post
        self.apple_keys = keys or apple.AppleKeys(apple.http_fetch, clock, config)

    def keys(self):
        if self.config.server_keys_file is None:
            raise apple.AppleUnavailable()
        return TokenKeys(self.config.server_keys_file)

    def exchange(self, code, sub):
        # Self-hosts without an Apple key can verify identity but cannot exchange a code for a revocation token.
        if not self.config.apple_key_id:
            return None
        keys = self.keys()  # Prove sealing is configured before spending the single-use code.
        token = apple.exchange_code(code, sub=sub, config=self.config, post=self.post, now_ms=self.clock.now_ms(), keys=self.apple_keys)
        return keys.seal(token, sub)

    def remember(self, account_id, sub, sealed):
        with db.transaction(self.config.database_path) as conn:
            conn.execute('UPDATE apple_identity SET refresh_token_sealed = ? WHERE account_id = ? AND sub = ? '
                         'AND revoked_at IS NULL', (sealed, account_id, sub))

    def retry(self):
        now = self.clock.now_ms()
        with db.transaction(self.config.database_path) as conn:
            rows = conn.execute('SELECT id, sub, token_sealed FROM apple_revoke WHERE next_attempt_at <= ? '
                                'ORDER BY queued_at LIMIT 20', (now,)).fetchall()
        count = 0
        for ident, sub, sealed in rows:
            success = False
            try:
                token = self.keys().open(sealed, sub)
                success = apple.revoke(token, config=self.config, post=self.post, now_ms=now)
            except Exception:
                pass
            with db.transaction(self.config.database_path) as conn:
                if success:
                    conn.execute('DELETE FROM apple_revoke WHERE id = ?', (ident,))
                    count += 1
                else:
                    conn.execute('UPDATE apple_revoke SET attempts = attempts + 1, next_attempt_at = ? WHERE id = ?',
                                 (now + 60_000, ident))
        return count


def queue(conn, sub, sealed, now):
    if sealed is not None:
        conn.execute('INSERT INTO apple_revoke(id, sub, token_sealed, queued_at, next_attempt_at) VALUES (?, ?, ?, ?, ?)',
                     (str(uuid.uuid4()), sub, sealed, now, now))
