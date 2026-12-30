-- Retain redeemed authorization codes so a replay can revoke the connection created for them.
ALTER TABLE oauth_code ADD COLUMN consumed_at INTEGER;
