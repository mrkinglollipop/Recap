-- Footnote sends one speaker's embedding for Recap to match; no tool returns a print.
-- Off for every connection until switched on by name (voice_access).
ALTER TABLE oauth_connection ADD COLUMN voice_access INTEGER NOT NULL DEFAULT 0 CHECK(voice_access IN (0,1));

-- A voice first heard in Footnote, beside (never blended into) the phone's pendant prints. body is sealed under the
-- account's data key: {embedding (256 float32, base64), seconds, name or null, history}. person_key links it to a
-- person Recap has; NULL while it is unnamed or named only here. pending: held a day for name_voice; unnamed: kept
-- (remember: true) until 30 days after last_heard_at; named: kept.
CREATE TABLE footnote_voice (
    account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
    id TEXT NOT NULL,
    body BLOB NOT NULL,
    state TEXT NOT NULL CHECK(state IN ('pending','unnamed','named')),
    person_key TEXT,
    matches INTEGER NOT NULL DEFAULT 0,
    created_at INTEGER NOT NULL,
    last_heard_at INTEGER NOT NULL,
    PRIMARY KEY (account_id, id)
) STRICT;
CREATE INDEX footnote_voice_expiry ON footnote_voice(state, last_heard_at);

-- One answer per operation_id: a retry with the same request gets the same answer; another request is refused.
-- result is sealed too (it can carry a name).
CREATE TABLE footnote_voice_operation (
    account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
    operation_id TEXT NOT NULL,
    request_sha256 TEXT NOT NULL,
    result BLOB NOT NULL,
    created_at INTEGER NOT NULL,
    PRIMARY KEY (account_id, operation_id)
) STRICT;
