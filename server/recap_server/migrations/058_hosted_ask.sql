-- Ask rounds are writer-independent and never store prompt, tool or stream payloads; server keeps only receipts.
CREATE TABLE hosted_ask_exchange (
    account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
    id TEXT NOT NULL,
    admitted_at INTEGER NOT NULL,
    expires_at INTEGER NOT NULL,
    state TEXT NOT NULL DEFAULT 'active' CHECK (state IN ('active','acknowledged','released')),
    outcome TEXT CHECK (outcome IN ('applied','discarded')),
    PRIMARY KEY (account_id, id),
    FOREIGN KEY (account_id) REFERENCES hosted_enrollment(account_id) ON DELETE CASCADE
) STRICT;
CREATE INDEX hosted_ask_exchange_due ON hosted_ask_exchange(state, expires_at);

CREATE TABLE hosted_ask_round (
    account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
    exchange_id TEXT NOT NULL,
    round INTEGER NOT NULL CHECK (round BETWEEN 0 AND 11),
    digest TEXT NOT NULL CHECK (length(digest) = 64),
    state TEXT NOT NULL CHECK (state IN ('sending','uncertain','completed','failed')),
    finish_reason TEXT CHECK (finish_reason IN ('stop','tool_calls','length')),
    error TEXT,
    sent_at INTEGER,
    send_id TEXT UNIQUE,
    created_at INTEGER NOT NULL,
    PRIMARY KEY (account_id, exchange_id, round),
    FOREIGN KEY (account_id, exchange_id) REFERENCES hosted_ask_exchange(account_id, id) ON DELETE CASCADE
) STRICT;
CREATE INDEX hosted_ask_round_pending ON hosted_ask_round(state, send_id);
