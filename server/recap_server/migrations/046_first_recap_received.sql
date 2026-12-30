-- A provider reply survives a worker exit before it can classify and publish it.
CREATE TABLE first_recap_received (
    account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
    job_id TEXT NOT NULL,
    part INTEGER NOT NULL CHECK(part>=1),
    result BLOB NOT NULL,
    received_at INTEGER NOT NULL,
    PRIMARY KEY(account_id,job_id),
    FOREIGN KEY(account_id,job_id) REFERENCES first_recap_job(account_id,job_id) ON DELETE CASCADE
) STRICT;
CREATE INDEX first_recap_received_at ON first_recap_received(account_id,received_at);
