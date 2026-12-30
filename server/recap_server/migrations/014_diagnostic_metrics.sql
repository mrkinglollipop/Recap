CREATE TABLE diagnostic_metric (
    id INTEGER PRIMARY KEY,
    account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
    build TEXT NOT NULL CHECK (length(build) BETWEEN 1 AND 40),
    kind TEXT NOT NULL CHECK (kind IN ('metric', 'diagnostic', 'mark')),
    recorded_at INTEGER NOT NULL CHECK (recorded_at >= 0),
    payload TEXT NOT NULL CHECK (json_valid(payload)),
    received_at INTEGER NOT NULL CHECK (received_at >= 0)
) STRICT;
CREATE INDEX diagnostic_metric_account_time ON diagnostic_metric(account_id, received_at);
