CREATE TABLE mirror_rules (account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,id TEXT NOT NULL,name BLOB NOT NULL,summary BLOB NOT NULL,active BLOB NOT NULL,private_level BLOB NOT NULL,transcriber BLOB NOT NULL,PRIMARY KEY(account_id,id)) STRICT;
-- Intervals are an independently useful, privacy-filtered account projection. Phones may
-- intentionally omit rule definitions, so this table must not require a parent rule row.
CREATE TABLE mirror_rule_intervals (account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,rule_id TEXT NOT NULL,start_time INTEGER NOT NULL,end_time BLOB NOT NULL,private_level BLOB NOT NULL,transcriber BLOB NOT NULL,PRIMARY KEY(account_id,rule_id,start_time)) STRICT;
