-- #942 item 13: the API's sends switch, shared with the worker. The worker sends only while this row says on
-- for its own pilot session, so a worker still running with an older configuration stops when the API says off.
CREATE TABLE first_recap_sends_gate (
    id INTEGER PRIMARY KEY CHECK(id=1),
    sends INTEGER NOT NULL CHECK(sends IN (0,1)),
    pilot_session TEXT,
    updated_at INTEGER NOT NULL
) STRICT;
