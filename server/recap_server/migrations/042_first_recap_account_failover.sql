-- Advance only after a definitive key or credit refusal from the provider.
ALTER TABLE first_recap_request ADD COLUMN account_failures TEXT NOT NULL DEFAULT '[]';
