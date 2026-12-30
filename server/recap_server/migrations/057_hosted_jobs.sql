-- An upload begun under a deleted enrollment must not be admitted under its replacement.
ALTER TABLE hosted_enrollment ADD COLUMN admission_epoch TEXT NOT NULL DEFAULT '';
UPDATE hosted_enrollment SET admission_epoch=lower(hex(randomblob(16)));
CREATE TRIGGER hosted_enrollment_epoch AFTER INSERT ON hosted_enrollment BEGIN
    UPDATE hosted_enrollment SET admission_epoch=lower(hex(randomblob(16))) WHERE account_id=new.account_id;
END;

-- Minimal retained receipts are enrollment-scoped. Payloads are sealed with the hosted-only storage key.
CREATE TABLE hosted_job (
    account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
    id TEXT NOT NULL,
    scope_id TEXT REFERENCES account(id) ON DELETE CASCADE,
    digest TEXT,
    kind TEXT CHECK (kind IN ('recap','summary')),
    state TEXT NOT NULL CHECK (state IN ('queued','sending','uncertain','ready','acknowledged','expired','failed','cancelled')),
    part_count INTEGER NOT NULL DEFAULT 0 CHECK (part_count BETWEEN 0 AND 64),
    error TEXT,
    expires_at INTEGER,
    replacement_for TEXT,
    outcome TEXT CHECK (outcome IN ('applied','discarded')),
    upstream TEXT,
    created_at INTEGER NOT NULL,
    PRIMARY KEY (account_id, id),
    UNIQUE (account_id, replacement_for),
    FOREIGN KEY (account_id) REFERENCES hosted_enrollment(account_id) ON DELETE CASCADE
) STRICT;
CREATE INDEX hosted_job_pending ON hosted_job(state, expires_at, created_at);

CREATE TABLE hosted_job_part (
    account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
    job_id TEXT NOT NULL,
    part INTEGER NOT NULL CHECK (part BETWEEN 1 AND 64),
    request BLOB,
    result BLOB,
    send_id TEXT,
    PRIMARY KEY (account_id, job_id, part),
    FOREIGN KEY (account_id, job_id) REFERENCES hosted_job(account_id, id) ON DELETE CASCADE
) STRICT;

-- No account or job identifier. An already-claimed send may report a known cost after erasure.
CREATE TABLE hosted_job_charge (
    id TEXT PRIMARY KEY NOT NULL,
    ceiling INTEGER NOT NULL CHECK (ceiling >= 0),
    deadline INTEGER NOT NULL
) STRICT;
