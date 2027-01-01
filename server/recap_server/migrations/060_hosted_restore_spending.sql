-- A restore without a readable live ledger must not reopen hosted spending.
ALTER TABLE hosted_spend_total ADD COLUMN restore_confirmation_required INTEGER NOT NULL DEFAULT 0
    CHECK (restore_confirmation_required IN (0, 1));
