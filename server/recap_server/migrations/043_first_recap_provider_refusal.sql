ALTER TABLE first_recap_reply ADD COLUMN provider_refused INTEGER NOT NULL DEFAULT 0 CHECK(provider_refused IN (0,1));
ALTER TABLE first_recap_job ADD COLUMN provider_refused INTEGER NOT NULL DEFAULT 0 CHECK(provider_refused IN (0,1));
