-- Footnote claims: check a single claim against eligible Recap transcripts.
-- Its own switch, separate from voice_access and off for every connection until switched on by name.
ALTER TABLE oauth_connection ADD COLUMN claim_access INTEGER NOT NULL DEFAULT 0 CHECK(claim_access IN (0,1));

-- One row per check: the operation record (a retry with the same request gets the same answer) and the meter (what it
-- cost and how long it took). No claim text: request_sha256 only. result is the answer, sealed under the account's
-- mirror key, and is cleared a day later; the meter numbers stay 30 days for cost reports, then the row goes.
CREATE TABLE footnote_claim_check (
    account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
    operation_id TEXT NOT NULL,
    request_sha256 TEXT NOT NULL,
    result BLOB,
    status TEXT NOT NULL CHECK(status IN ('supported','contradicted','unknown')),
    judged INTEGER NOT NULL CHECK(judged IN (0,1)),
    model TEXT,
    cost_usd REAL,
    input_tokens INTEGER,
    output_tokens INTEGER,
    elapsed_ms INTEGER NOT NULL,
    created_at INTEGER NOT NULL,
    PRIMARY KEY (account_id, operation_id)
) STRICT;
CREATE INDEX footnote_claim_check_day ON footnote_claim_check(account_id, created_at);
