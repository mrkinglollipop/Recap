-- Account allowances and actual spend are separate: a failed result releases the former, not the latter.
-- The enrollment cascades let hosted-only erasure remove these rows without deleting the Recap account.
CREATE TABLE hosted_usage_reservation (
    account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
    feature TEXT NOT NULL CHECK (feature IN ('audio','recap','ask','summary')),
    operation_id TEXT NOT NULL,
    units INTEGER NOT NULL CHECK (units > 0),
    reserved_at INTEGER NOT NULL,
    state TEXT NOT NULL DEFAULT 'reserved' CHECK (state IN ('reserved','received','refunded')),
    PRIMARY KEY (account_id, feature, operation_id),
    FOREIGN KEY (account_id) REFERENCES hosted_enrollment(account_id) ON DELETE CASCADE
) STRICT;
CREATE INDEX hosted_usage_window ON hosted_usage_reservation(account_id, feature, reserved_at);

CREATE TABLE hosted_spend_reservation (
    account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
    feature TEXT NOT NULL,
    operation_id TEXT NOT NULL,
    part INTEGER NOT NULL CHECK (part >= 0),
    ceiling_microusd INTEGER NOT NULL CHECK (ceiling_microusd >= 0),
    cost_microusd INTEGER CHECK (cost_microusd >= 0),
    PRIMARY KEY (account_id, feature, operation_id, part),
    FOREIGN KEY (account_id, feature, operation_id)
        REFERENCES hosted_usage_reservation(account_id, feature, operation_id) ON DELETE CASCADE
) STRICT;

-- No identifiers: deleting an account or its enrollment cannot reset the operator's spending ceiling.
CREATE TABLE hosted_spend_total (
    one INTEGER PRIMARY KEY NOT NULL CHECK (one = 1),
    spent_microusd INTEGER NOT NULL DEFAULT 0 CHECK (spent_microusd >= 0),
    reserved_microusd INTEGER NOT NULL DEFAULT 0 CHECK (reserved_microusd >= 0)
) STRICT;
INSERT INTO hosted_spend_total(one) VALUES (1);
