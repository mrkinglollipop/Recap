-- Hosted media/keys use a separate account-scoped storage namespace. This is not a second sign-in.
ALTER TABLE hosted_enrollment ADD COLUMN storage_account_id TEXT
    REFERENCES account(id) ON DELETE CASCADE CHECK (storage_account_id != account_id);
CREATE UNIQUE INDEX hosted_storage_account ON hosted_enrollment(storage_account_id) WHERE storage_account_id IS NOT NULL;

-- Keep only a hashed capability and completion date after purge. The storage ID is disassociated at completion.
CREATE TABLE hosted_deletion_receipt (
    receipt_hash TEXT PRIMARY KEY NOT NULL CHECK (length(receipt_hash) = 64),
    storage_account_id TEXT,
    finished_at INTEGER,
    CHECK (finished_at IS NULL OR storage_account_id IS NULL)
) STRICT;

CREATE TABLE hosted_deletion_active (
    account_id TEXT PRIMARY KEY NOT NULL REFERENCES account(id) ON DELETE CASCADE,
    receipt_hash TEXT NOT NULL UNIQUE REFERENCES hosted_deletion_receipt(receipt_hash) ON DELETE CASCADE
) STRICT;
