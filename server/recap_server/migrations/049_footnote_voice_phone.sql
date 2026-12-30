-- The phone keeps which person each named Footnote voice belongs to.
-- phone: new (the phone has not taken it yet), linked (the phone holds it; person_key is the
-- phone's person), dropped (the phone held it and let it go: deleted, or Undo on its arrival). A dropped voice is never
-- matched or listed and is swept 30 days after phone_at, unless the phone takes it back first (an Undo).
ALTER TABLE footnote_voice ADD COLUMN phone TEXT NOT NULL DEFAULT 'new' CHECK(phone IN ('new','linked','dropped'));
ALTER TABLE footnote_voice ADD COLUMN phone_at INTEGER;
