import Foundation
import GRDB
import os

/// Ordered migrations shared by capture, transcription, processing and archive.
final class RecapDatabase {
    let queue: any DatabaseWriter
    let storageRoot: URL?
    /// R38, recorded at open for the Forget screen and the device checks (P10).
    let openReport: OpenReport
    /// Existing statement diagnostics also observe voice work prepared on its private snapshot.
    let onStatement: ((String) -> Void)?
    /// The database file; nil for `:memory:`.
    let filePath: String?
    /// BAT4: what commits may have changed in the Claude mirror, kept across launches (`MirrorChangeTables`). When the
    /// mirror was on, it watches from this open on, before anything else writes.
    let mirrorChanges: MirrorChangeTables
    /// `stopAfter` is a test seam: with a migration identifier, the open migrates only up to it.
    init(path: String, onStatement: ((String) -> Void)? = nil, stopAfter migration: String? = nil,
         firstRecapAdmission: @escaping @Sendable () -> ServerFirstRecapPilot.Admission = { ServerFirstRecapPilot.shared.admission }) throws {
        storageRoot = path == ":memory:" ? nil : URL(fileURLWithPath: path).deletingLastPathComponent()
        filePath = path == ":memory:" ? nil : path
        mirrorChanges = MirrorChangeTables(journal: filePath.map { URL(fileURLWithPath: $0 + MirrorChangeTables.journalSuffix) })
        self.onStatement = onStatement
        var configuration = Configuration()
        configuration.prepareDatabase { db in
            try db.execute(sql: "PRAGMA secure_delete = ON")
            db.add(function: ServerFirstRecapPilot.function(firstRecapAdmission))
            db.add(function: ServerForgetOutbox.wireUIDFunction)
            try Self.protectDatabaseFiles(path: path)
            if let onStatement { db.trace { onStatement($0.description) } }
        }
        func open() throws -> any DatabaseWriter {
            if path == ":memory:" { return try DatabaseQueue(path: path, configuration: configuration) }
            let pool = try DatabasePool(path: path, configuration: configuration)
            try Self.protectDatabaseFiles(path: path)
            return pool
        }
        var opened = try open()
        let identifiers = try opened.read { db in
            try db.tableExists("grdb_migrations") ? String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations") : []
        }
        if identifiers == ["v1"], try !Self.bridgeShippedV1(in: opened) {
            try opened.close()
            let original = URL(fileURLWithPath: path)
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = "yyyyMMdd'T'HHmmssSSS'Z'"
            let stem = "recap.v1-dev-" + formatter.string(from: Date())
            var backup = original.deletingLastPathComponent().appendingPathComponent(stem + ".sqlite")
            var suffix = 0
            while FileManager.default.fileExists(atPath: backup.path) {
                suffix += 1
                backup = original.deletingLastPathComponent().appendingPathComponent(stem + "-\(suffix).sqlite")
            }
            // close() checkpoints WAL when possible. Any sidecars still present move with it.
            for tail in ["", "-wal", "-shm"] where FileManager.default.fileExists(atPath: path + tail) {
                try FileManager.default.moveItem(atPath: path + tail, toPath: backup.path + tail)
            }
            opened = try open()
        }
        queue = opened
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1-capture-and-transcripts") { db in
            try db.execute(sql: Self.shippedV1SQL + Self.namedV1AdditionsSQL)
        }
        migrator.registerMigration("v2-transcript-provenance") { db in
            try db.execute(sql: """
                -- Every time column in a table added here is INTEGER wall-clock milliseconds (R10).
                ALTER TABLE segment ADD COLUMN uid TEXT;  -- the UUID in the file name '<start>-<UUID>.opuslog', lowercased (R11)
                UPDATE segment SET uid = lower(substr(audio_path, -44, 36)) WHERE audio_path IS NOT NULL;
                CREATE UNIQUE INDEX segment_uid ON segment(uid);
                CREATE TRIGGER segment_uid_ai AFTER INSERT ON segment  -- existing register() INSERTs keep working
                  WHEN new.uid IS NULL AND new.audio_path IS NOT NULL BEGIN
                  UPDATE segment SET uid = lower(substr(new.audio_path, -44, 36)) WHERE id = new.id;
                END;
                ALTER TABLE transcription_progress ADD COLUMN consumed_through_ms INTEGER; -- wall ms just after the last consumed frame
                ALTER TABLE transcription_progress ADD COLUMN draft_failures INTEGER NOT NULL DEFAULT 0; -- draft passes that threw on it
                CREATE TABLE stt_engine (id INTEGER PRIMARY KEY,
                  engine TEXT NOT NULL,        -- 'apple-speech' | 'qwen3-asr'
                  model TEXT NOT NULL,         -- 'SpeechTranscriber en-US' | 'Qwen3-ASR-1.7B' | 'Qwen3-ASR-0.6B'
                  quantization TEXT NOT NULL,  -- 'system' | 'mlx-5bit' | 'mlx-4bit'
                  version TEXT NOT NULL,       -- iOS build for Apple; 'speech-swift <sha>; <hf repo>@<revision>; lang <prompt>' for Qwen
                  rank INTEGER NOT NULL,       -- higher replaces lower; set from spike WER (Apple 10, 0.6B 20, 1.7B 30)
                  UNIQUE(engine, model, quantization, version));
                CREATE TABLE transcript_run (id INTEGER PRIMARY KEY,
                  segment_id INTEGER NOT NULL REFERENCES segment(id), engine_id INTEGER NOT NULL REFERENCES stt_engine(id),
                  state TEXT NOT NULL CHECK(state IN ('building','current','superseded','failed')),
                  started_at INTEGER NOT NULL, finished_at INTEGER,   -- draft: set in the transaction that seals the segment
                  audio_seconds REAL, compute_seconds REAL,           -- segment span processed and wall time spent, for the ETA
                  pieces INTEGER NOT NULL DEFAULT 0, rejected_pieces INTEGER NOT NULL DEFAULT 0,
                  error TEXT);                                        -- short code only; never transcript text or keys
                CREATE UNIQUE INDEX transcript_run_one_current ON transcript_run(segment_id) WHERE state = 'current';
                ALTER TABLE transcript_chunk ADD COLUMN run_id INTEGER REFERENCES transcript_run(id);
                ALTER TABLE transcript_chunk ADD COLUMN engine_id INTEGER REFERENCES stt_engine(id);
                ALTER TABLE transcript_chunk ADD COLUMN created_at REAL NOT NULL DEFAULT 0;
                CREATE INDEX transcript_chunk_segment_time ON transcript_chunk(segment_id, start_time);
                CREATE TABLE transcript_change (id INTEGER PRIMARY KEY,  -- outbox; processing deletes the rows it handled (R2)
                  segment_id INTEGER NOT NULL REFERENCES segment(id), kind TEXT NOT NULL CHECK(kind IN ('added','replaced')),
                  start_time INTEGER NOT NULL, end_time INTEGER NOT NULL, -- wall-clock milliseconds (R1)
                  words_changed INTEGER NOT NULL DEFAULT 1,              -- 'replaced': 0 when normalized words are identical (R2a, R8)
                  created_at INTEGER NOT NULL);
                CREATE TABLE forgotten_range (id INTEGER PRIMARY KEY,    -- written by processing's forget flow and journal replay (R6a)
                  segment_id INTEGER NOT NULL REFERENCES segment(id),
                  start_time INTEGER NOT NULL, end_time INTEGER NOT NULL, -- wall-clock milliseconds
                  local_audio TEXT NOT NULL DEFAULT 'pending'            -- forget rewrite of the local file (R17)
                    CHECK(local_audio IN ('pending','swapping','removed','none')),
                  rewrite_expected_size INTEGER, rewrite_old_frames INTEGER, rewrite_old_bytes INTEGER,
                  CHECK(end_time > start_time));
                CREATE INDEX forgotten_range_segment ON forgotten_range(segment_id, start_time);
                INSERT OR IGNORE INTO transcription_progress(segment_id)
                  SELECT id FROM segment WHERE audio_path IS NOT NULL
                  UNION SELECT segment_id FROM transcript_chunk;
                -- Backfill v1 rows: one legacy engine row, one current run per segment already drafted.
                INSERT INTO stt_engine(engine, model, quantization, version, rank)
                  VALUES ('apple-speech', 'SpeechTranscriber', 'system', 'unrecorded (v1)', 10);
                INSERT INTO transcript_run(segment_id, engine_id, state, started_at, finished_at)
                  SELECT p.segment_id, (SELECT id FROM stt_engine WHERE version = 'unrecorded (v1)'), 'current',
                         CAST(strftime('%s','now') AS INTEGER) * 1000,
                         CASE WHEN p.sealed = 1 THEN CAST(strftime('%s','now') AS INTEGER) * 1000 END
                  FROM transcription_progress p
                  WHERE p.frame_count > 0 OR p.sealed = 1
                     OR EXISTS (SELECT 1 FROM transcript_chunk c WHERE c.segment_id = p.segment_id);
                UPDATE transcript_chunk SET created_at = CAST(strftime('%s','now') AS REAL),
                  run_id = (SELECT id FROM transcript_run r WHERE r.segment_id = transcript_chunk.segment_id AND r.state = 'current'),
                  engine_id = (SELECT id FROM stt_engine WHERE version = 'unrecorded (v1)');
                UPDATE transcription_progress SET consumed_through_ms =
                  (SELECT CAST(round(MAX(c.end_time) * 1000) AS INTEGER) FROM transcript_chunk c WHERE c.segment_id = transcription_progress.segment_id);
                -- Announce existing transcripts to processing: one 'added' row per segment with chunks (R2).
                INSERT INTO transcript_change(segment_id, kind, start_time, end_time, words_changed, created_at)
                  SELECT segment_id, 'added', CAST(round(MIN(start_time) * 1000) AS INTEGER), CAST(round(MAX(end_time) * 1000) AS INTEGER),
                         1, CAST(strftime('%s','now') AS INTEGER) * 1000
                  FROM transcript_chunk GROUP BY segment_id;
                """)
        }
        migrator.registerMigration("v2-forget-chosen-bounds") { db in
            try db.execute(sql: """
                ALTER TABLE forgotten_range ADD COLUMN chosen_start INTEGER;
                ALTER TABLE forgotten_range ADD COLUMN chosen_end INTEGER;
                UPDATE forgotten_range SET chosen_start=start_time,chosen_end=end_time;
                -- Old journal writers may omit chosen bounds; capture them once at insertion.
                CREATE TRIGGER forgotten_range_chosen_ai AFTER INSERT ON forgotten_range
                  WHEN new.chosen_start IS NULL OR new.chosen_end IS NULL BEGIN
                  UPDATE forgotten_range SET chosen_start=COALESCE(new.chosen_start,new.start_time),
                    chosen_end=COALESCE(new.chosen_end,new.end_time) WHERE id=new.id;
                END;
                ALTER TABLE segment ADD COLUMN forget_mutations INTEGER NOT NULL DEFAULT 0;
                """)
        }
        migrator.registerMigration("v3-processing") { db in
            try db.execute(sql: """
                CREATE TABLE conversation (
                  id INTEGER PRIMARY KEY, start_time INTEGER NOT NULL, end_time INTEGER NOT NULL, -- span of its chunks; wall-clock ms
                  day TEXT NOT NULL,                                               -- local YYYY-MM-DD of its earliest chunk in the phone's current time zone; recomputed when its start moves (R50)
                  state TEXT NOT NULL DEFAULT 'open' CHECK(state IN ('open','closed','merged')),
                  merged_into INTEGER REFERENCES conversation(id),
                  transcript_rev INTEGER NOT NULL DEFAULT 0,                       -- bumped when its chunk set or span changes after close (flow 1, R50), by forget (R30, R51) and by combine and Separate again (R37)
                  ambient INTEGER NOT NULL DEFAULT 0,                              -- TV, strangers: kept out of rollups
                  place_id INTEGER REFERENCES place(id),                           -- R36; NULL when no standing position falls in its span
                  hint_dismissed_at INTEGER,                                       -- owner ignored the extraction's suggestion; local only, not journaled
                  run_id INTEGER REFERENCES run(id));                              -- current extraction; not the provenance of every item on the row (R57 c)
                CREATE TABLE place (id INTEGER PRIMARY KEY,                        -- R36
                  name TEXT,                                                       -- the owner's name ("Home", "Co-op"); NULL until named
                  lat REAL NOT NULL, lon REAL NOT NULL, created_at INTEGER NOT NULL,
                  suggest_state TEXT NOT NULL DEFAULT 'pending' CHECK(suggest_state IN ('pending','done')), -- R82: foreground city suggestion
                  suggest_attempts INTEGER NOT NULL DEFAULT 0);
                CREATE TABLE place_fix (id INTEGER PRIMARY KEY,                    -- R36 source (a): one-shot fixes taken while audio arrives
                  time INTEGER NOT NULL,                                           -- the fix's own timestamp, wall-clock ms
                  lat REAL NOT NULL, lon REAL NOT NULL, accuracy REAL NOT NULL,    -- metres
                  speed REAL,                                                      -- m/s; NULL when iOS reports none (a negative speed)
                  evaluated INTEGER NOT NULL DEFAULT 0);                           -- 1 once a drain has recomputed the conversations around it
                CREATE TABLE place_visit (id INTEGER PRIMARY KEY,                  -- R36 source (b): Core Location visits
                  arrival INTEGER, departure INTEGER,                              -- wall-clock ms; NULL when iOS does not know it
                  lat REAL NOT NULL, lon REAL NOT NULL, accuracy REAL NOT NULL,
                  received_at INTEGER NOT NULL, evaluated INTEGER NOT NULL DEFAULT 0,
                  UNIQUE(arrival, lat, lon));                                      -- the departure report updates the arrival row
                CREATE TABLE conversation_join (id INTEGER PRIMARY KEY,            -- R37: the builder keeps every chunk in this span together
                  uid TEXT NOT NULL UNIQUE,                                        -- the uid of the `merge` owner_action that made it
                  start_time INTEGER NOT NULL, end_time INTEGER NOT NULL, CHECK(end_time > start_time));
                CREATE TABLE conversation_separation (id INTEGER PRIMARY KEY,      -- R50: the builder always starts a new conversation here
                  uid TEXT NOT NULL UNIQUE,                                        -- the uid of the `unmerge` owner_action that made it
                  at_time INTEGER NOT NULL);                                       -- the later conversation's start, from the merge it undid; wall-clock ms
                CREATE TABLE batch_submission (id INTEGER PRIMARY KEY,
                  name TEXT NOT NULL UNIQUE,                                       -- 'recap-<uuid>', saved before the create call; its upload file is tmp/batch/<name>.jsonl (R51 f)
                  state TEXT NOT NULL CHECK(state IN ('creating','open','cancelling','collected','cancelled_by_xai')),
                  batch_id TEXT, created_at INTEGER NOT NULL, expires_at INTEGER, -- parsed wall-clock milliseconds (R70)
                  input_file_id TEXT, file_deleted_at INTEGER,                       -- saved after upload; DELETE retried until acknowledged (R75)
                  purge_remote INTEGER NOT NULL DEFAULT 0,                         -- pending remote-file purge after Forget (R76)
                  error TEXT);                                                     -- short code only; never the provider's message (R71)
                CREATE TABLE job (
                  id INTEGER PRIMARY KEY, job_key TEXT NOT NULL UNIQUE,
                  generation TEXT NOT NULL,                                        -- the key's hash without part: all parts of one request
                  desired INTEGER NOT NULL DEFAULT 1,                              -- 0 once a newer generation is queued for the target
                  kind TEXT NOT NULL CHECK(kind IN ('extract','day','week')),
                  target TEXT NOT NULL,                                            -- conversation id, '2026-11-11' or '2026-W46'
                  part INTEGER NOT NULL DEFAULT 1, parts INTEGER NOT NULL DEFAULT 1, -- split conversations only
                  input_rev INTEGER NOT NULL,
                  reason TEXT NOT NULL CHECK(reason IN ('new','late_audio','transcript_replaced','fallback_redo','stale','improve','combined')),
                  route TEXT NOT NULL CHECK(route IN ('live','batch')),
                  state TEXT NOT NULL DEFAULT 'queued' CHECK(state IN
                    ('held','queued','sending','batched','received','done','failed','superseded')),
                  provider TEXT NOT NULL, model TEXT NOT NULL, effort TEXT NOT NULL,  -- never changed on a job; a settings change queues a new generation (R28)
                  prompt_version INTEGER NOT NULL, schema_version INTEGER NOT NULL,
                  attempts INTEGER NOT NULL DEFAULT 0, next_attempt_at INTEGER NOT NULL DEFAULT 0,
                  submission_id INTEGER REFERENCES batch_submission(id),
                  output_cap INTEGER,                                              -- effective output limit in request_body
                  request_body BLOB,                                               -- exact bytes, written before the first send; rewritten only to double output_cap
                  source_map TEXT,                                                 -- JSON {"c1":[segment_id,start_ms,end_ms,"quote"],...}, written with request_body
                  response_body BLOB,                                              -- written when received
                  error TEXT,                                                      -- code and at most 200 chars, never request text
                  purge_files INTEGER NOT NULL DEFAULT 0,                          -- 1 from a forget until its transfer is cancelled and its files deleted (R31)
                  created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL);
                CREATE TABLE job_input (job_id INTEGER NOT NULL REFERENCES job(id) ON DELETE CASCADE,  -- R51 (a): what the request carried, apart from citations
                  start_time INTEGER, end_time INTEGER,                            -- a span whose words, title, gist or item texts went in, directly or through derived text (R57 a); wall-clock ms
                  person_id INTEGER REFERENCES person(id) ON DELETE CASCADE,       -- or a person whose name or aliases went in
                  thread_id INTEGER REFERENCES thread(id) ON DELETE CASCADE,       -- or a topic whose title went in
                  CHECK(((start_time IS NULL) = (end_time IS NULL)) AND ((start_time IS NOT NULL) + (person_id IS NOT NULL) + (thread_id IS NOT NULL) = 1)));
                CREATE TABLE job_attempt (id INTEGER PRIMARY KEY, job_id INTEGER NOT NULL REFERENCES job(id),
                  started_at INTEGER NOT NULL, ended_at INTEGER,
                  outcome TEXT CHECK(outcome IN ('ok','incomplete','error','unknown')),  -- NULL while in flight
                  input_tokens INTEGER, cached_tokens INTEGER, output_tokens INTEGER, reasoning_tokens INTEGER,
                  cost_microusd INTEGER,
                  cost_source TEXT NOT NULL DEFAULT 'unknown' CHECK(cost_source IN ('provider','price_table','unknown')),
                  response_id TEXT);
                CREATE TABLE run (
                  id INTEGER PRIMARY KEY, job_id INTEGER UNIQUE REFERENCES job(id), -- NULL for device and replay runs; one run per part
                  kind TEXT NOT NULL CHECK(kind IN ('extract','day','week','journal_replay')), target TEXT NOT NULL, input_rev INTEGER NOT NULL,
                  provider TEXT NOT NULL CHECK(provider IN ('xai','openrouter','apple_fm','qwen_mlx','journal')),
                  model TEXT NOT NULL, prompt_version INTEGER NOT NULL, schema_version INTEGER NOT NULL,
                  effort TEXT NOT NULL DEFAULT '', origin TEXT NOT NULL CHECK(origin IN ('cloud','device','journal')),
                  via_batch INTEGER NOT NULL DEFAULT 0, applied INTEGER NOT NULL DEFAULT 1, finished_at INTEGER NOT NULL);
                CREATE TABLE person (id INTEGER PRIMARY KEY, name TEXT NOT NULL, aliases TEXT NOT NULL DEFAULT '[]',  -- R56 (d): nothing writes it in the first version; it stays '[]'
                  is_self INTEGER NOT NULL DEFAULT 0, owner_named INTEGER NOT NULL DEFAULT 0,
                  run_id INTEGER REFERENCES run(id), last_seen INTEGER);
                CREATE TABLE thread (id INTEGER PRIMARY KEY, title TEXT NOT NULL, owner_named INTEGER NOT NULL DEFAULT 0,
                  run_id INTEGER REFERENCES run(id), last_seen INTEGER);
                CREATE TABLE item (
                  id INTEGER PRIMARY KEY, uid TEXT NOT NULL UNIQUE,                -- random UUID; the journal's stable name for the item
                  conversation_id INTEGER NOT NULL REFERENCES conversation(id),
                  run_id INTEGER NOT NULL REFERENCES run(id),
                  kind TEXT NOT NULL CHECK(kind IN ('promise','decision','fact')),  -- 'promise' is shown as "follow-up" (R43)
                  text TEXT NOT NULL, evidence TEXT NOT NULL DEFAULT '',            -- a said date ("by Friday") stays in the text
                  direction TEXT NOT NULL DEFAULT 'none' CHECK(direction IN ('i_owe','owed_to_me','none')),
                  person_id INTEGER REFERENCES person(id), thread_id INTEGER REFERENCES thread(id),
                  due_date TEXT NOT NULL DEFAULT '',                               -- the date that was said, YYYY-MM-DD, or ''; read only by hand-off (R44)
                  confidence TEXT NOT NULL CHECK(confidence IN ('high','medium','low')),
                  owner_state TEXT NOT NULL DEFAULT 'none' CHECK(owner_state IN ('none','confirmed','edited','dropped')),
                  owner_at INTEGER, last_seen_run_id INTEGER REFERENCES run(id),
                  dup_of INTEGER REFERENCES item(id) ON DELETE SET NULL);          -- may repeat a frozen or dropped item; held in Review
                CREATE TABLE item_source (item_id INTEGER NOT NULL REFERENCES item(id) ON DELETE CASCADE,
                  segment_id INTEGER NOT NULL REFERENCES segment(id),
                  start_time INTEGER NOT NULL, end_time INTEGER NOT NULL,          -- wall-clock milliseconds (R1); no link to transcript_chunk
                  quote TEXT NOT NULL,                                             -- the cited line as it read when the item was made
                  PRIMARY KEY(item_id, segment_id, start_time));
                CREATE TABLE conversation_person (conversation_id INTEGER NOT NULL REFERENCES conversation(id) ON DELETE CASCADE,  -- R24
                  person_id INTEGER NOT NULL REFERENCES person(id), run_id INTEGER NOT NULL REFERENCES run(id),
                  PRIMARY KEY(conversation_id, person_id));
                CREATE TABLE conversation_thread (conversation_id INTEGER NOT NULL REFERENCES conversation(id) ON DELETE CASCADE,  -- R24
                  thread_id INTEGER NOT NULL REFERENCES thread(id), run_id INTEGER NOT NULL REFERENCES run(id),
                  PRIMARY KEY(conversation_id, thread_id));
                CREATE TABLE summary (id INTEGER PRIMARY KEY,
                  scope TEXT NOT NULL CHECK(scope IN ('conversation','day','week')), scope_key TEXT NOT NULL,
                  body TEXT NOT NULL,                                              -- JSON: {title,gist} or the rollup shape
                  input_rev INTEGER NOT NULL, run_id INTEGER NOT NULL REFERENCES run(id), UNIQUE(scope, scope_key));
                CREATE TABLE rollup_input (scope_key TEXT PRIMARY KEY, rev INTEGER NOT NULL DEFAULT 0,  -- days and ISO weeks
                  due_at INTEGER,                                                  -- next due time (R7); NULL when nothing is due
                  notified_at INTEGER);                                            -- days only: when the evening recap notification posted (R55 d); at most once a day
                CREATE TABLE owner_action (id INTEGER PRIMARY KEY, uid TEXT NOT NULL UNIQUE,  -- append-only journal (R6); forget blanks earlier rows' text (R18)
                  kind TEXT NOT NULL CHECK(kind IN ('edit','confirm','drop','handoff','merge','unmerge','not-mine','forget','made-rename','made-delete')),
                  at INTEGER NOT NULL, item_uid TEXT,
                  payload TEXT NOT NULL,                                           -- JSON: the item after the action (with the hand-off's record for a handoff), the two spans of a merge or unmerge, the forgotten ranges (no text), or a made item's uid, sources and new title (R41)
                  uploaded_at INTEGER,                                             -- written only by the archive's journal uploader, after its object verifies (R13)
                  replayed_at INTEGER);                                            -- NULL only for journal rows restored and not yet applied
                CREATE TABLE handoff (id INTEGER PRIMARY KEY, uid TEXT NOT NULL UNIQUE,  -- R44: one follow-up sent to one to-do app
                  item_id INTEGER REFERENCES item(id) ON DELETE SET NULL,          -- NULL once forget has deleted the item
                  item_uid TEXT NOT NULL,
                  destination TEXT NOT NULL CHECK(destination IN ('reminders','notion')),
                  target_id TEXT NOT NULL,                                         -- the Reminders list's calendarIdentifier or the Notion data source id
                  state TEXT NOT NULL DEFAULT 'sending' CHECK(state IN ('sending','sent','unknown','failed','waiting')),
                  external_id TEXT,                                                -- the reminder's calendarItemIdentifier or the Notion page id, once sent
                  sent_text TEXT NOT NULL DEFAULT '',                              -- the follow-up's text as sent; blanked by forget
                  error TEXT,                                                      -- a code only, never text
                  created_at INTEGER NOT NULL, sent_at INTEGER,
                  retry_at INTEGER, waits INTEGER NOT NULL DEFAULT 0,              -- R87: resume the tapped send after a rate-limit wait
                  UNIQUE(item_uid, destination));                                  -- never sent twice to the same app
                CREATE TABLE handoff_source (handoff_id INTEGER NOT NULL REFERENCES handoff(id) ON DELETE CASCADE,  -- R51 (e): the hand-off's own anchors,
                  segment_id INTEGER NOT NULL REFERENCES segment(id),              -- copied from its item's sources when the `sending` row is written,
                  start_time INTEGER NOT NULL, end_time INTEGER NOT NULL,          -- so Forget finds it whatever happens to the item
                  PRIMARY KEY(handoff_id, segment_id, start_time));
                CREATE INDEX conversation_span ON conversation(start_time, end_time); CREATE INDEX conversation_day ON conversation(day);
                CREATE INDEX place_fix_time ON place_fix(time); CREATE INDEX place_visit_arrival ON place_visit(arrival);
                CREATE INDEX conversation_join_span ON conversation_join(start_time, end_time); CREATE INDEX conversation_separation_time ON conversation_separation(at_time);
                CREATE INDEX job_input_span ON job_input(start_time, end_time); CREATE INDEX job_input_person ON job_input(person_id); CREATE INDEX job_input_thread ON job_input(thread_id);
                CREATE INDEX handoff_source_time ON handoff_source(start_time, end_time);
                CREATE INDEX item_conversation ON item(conversation_id); CREATE INDEX job_pending ON job(state, next_attempt_at);
                CREATE INDEX job_target ON job(kind, target, state); CREATE INDEX job_attempt_started ON job_attempt(started_at);
                INSERT INTO person(name, is_self, owner_named) VALUES ('Me', 1, 1);
                """)
        }
        migrator.registerMigration("v4-archive") { try Self.migrateArchive($0) }
        migrator.registerMigration("imports") { db in
            try db.execute(sql: """
                CREATE TABLE outside_import (
                  id INTEGER PRIMARY KEY AUTOINCREMENT, uid TEXT NOT NULL UNIQUE,
                  kind TEXT NOT NULL CHECK(kind IN ('audio','text')),
                  door TEXT NOT NULL CHECK(door IN ('picker','paste','open_in','photos','share')),
                  format TEXT, content_hash TEXT, bytes INTEGER, recorded_at INTEGER NOT NULL,
                  time_source TEXT NOT NULL CHECK(time_source IN ('metadata','file_created','file_modified','front_matter','now','owner')),
                  time_known INTEGER NOT NULL DEFAULT 1 CHECK(time_known IN (0,1)),
                  timing TEXT CHECK(timing IN ('given','estimated')), duration_ms INTEGER, parser_version INTEGER,
                  state TEXT NOT NULL CHECK(state IN ('converting','ready','failed')), error_code TEXT, created_at INTEGER NOT NULL);
                CREATE INDEX outside_import_hash ON outside_import(content_hash);
                ALTER TABLE segment ADD COLUMN kind TEXT NOT NULL DEFAULT 'audio' CHECK(kind IN ('audio','text'));
                ALTER TABLE segment ADD COLUMN import_id INTEGER REFERENCES outside_import(id);
                CREATE INDEX segment_import ON segment(import_id) WHERE import_id IS NOT NULL;
                INSERT INTO stt_engine(engine,model,quantization,version,rank) VALUES('text-import','text','none','importer 1',1000);
                -- P1 landed first. Widen only the journal's kind CHECK, keeping every row and column.
                ALTER TABLE owner_action RENAME TO owner_action_before_imports;
                CREATE TABLE owner_action (id INTEGER PRIMARY KEY, uid TEXT NOT NULL UNIQUE,
                  kind TEXT NOT NULL CHECK(kind IN ('edit','confirm','drop','handoff','merge','unmerge','not-mine','forget','made-rename','made-delete','import')),
                  at INTEGER NOT NULL, item_uid TEXT, payload TEXT NOT NULL, uploaded_at INTEGER, replayed_at INTEGER);
                INSERT INTO owner_action SELECT * FROM owner_action_before_imports;
                DROP TABLE owner_action_before_imports;
                """)
        }
        migrator.registerMigration("v5-ask") { try Self.migrateAsk($0) }
        // Integration migrations carry no number and are appended in landing order (X7, C9).
        migrator.registerMigration("capture-pause") { db in
            try db.execute(sql: """
                CREATE TABLE capture_pause (
                  id INTEGER PRIMARY KEY,
                  start_time INTEGER NOT NULL,
                  end_time INTEGER NULL CHECK(end_time IS NULL OR end_time > start_time),
                  resumed_at INTEGER NULL CHECK(resumed_at IS NULL OR resumed_at >= start_time),
                  source TEXT NOT NULL CHECK(source IN ('app','control')),
                  observed_until INTEGER NULL CHECK(observed_until IS NULL OR observed_until >= start_time));
                CREATE INDEX capture_pause_start ON capture_pause(start_time);
                """)
        }
        // IM3 (scope-import C11): the import lane. v3-processing and v5-ask had landed, so the nullable
        // columns are added here, `conversation` is rebuilt with AUTOINCREMENT (R137) and `job` is rebuilt
        // to widen its reason CHECK. GRDB runs this with foreign keys off and checks them before commit
        // (`.deferred`), so dropping either table cascades nothing and its children's references resolve
        // to the renamed table.
        migrator.registerMigration("imports-lanes") { db in
            try db.execute(sql: """
                -- R137: conversation ids are never reused, so a deleted conversation's retained job and run rows
                -- (Delete this import, Forget) can never match a later conversation. Rebuilt with AUTOINCREMENT
                -- (the documented order, as for job below), adding import_id as its last column.
                CREATE TABLE conversation_new (
                  id INTEGER PRIMARY KEY AUTOINCREMENT, start_time INTEGER NOT NULL, end_time INTEGER NOT NULL, -- span of its chunks; wall-clock ms
                  day TEXT NOT NULL,                                               -- local YYYY-MM-DD of its earliest chunk in the phone's current time zone; recomputed when its start moves (R50)
                  state TEXT NOT NULL DEFAULT 'open' CHECK(state IN ('open','closed','merged')),
                  merged_into INTEGER REFERENCES conversation(id),
                  transcript_rev INTEGER NOT NULL DEFAULT 0,                       -- bumped when its chunk set or span changes after close (flow 1, R50), by forget (R30, R51) and by combine and Separate again (R37)
                  ambient INTEGER NOT NULL DEFAULT 0,                              -- TV, strangers: kept out of rollups (an import's is ignored, C8)
                  place_id INTEGER REFERENCES place(id),                           -- R36; NULL when no standing position falls in its span
                  hint_dismissed_at INTEGER,                                       -- owner ignored the extraction's suggestion; local only, not journaled
                  run_id INTEGER REFERENCES run(id),                               -- current extraction; not the provenance of every item on the row (R57 c)
                  import_id INTEGER REFERENCES outside_import(id));                -- NULL: the pendant lane (IM3, C11)
                INSERT INTO conversation_new(id,start_time,end_time,day,state,merged_into,transcript_rev,ambient,place_id,hint_dismissed_at,run_id)
                SELECT id,start_time,end_time,day,state,merged_into,transcript_rev,ambient,place_id,hint_dismissed_at,run_id FROM conversation;
                DROP TABLE conversation;
                ALTER TABLE conversation_new RENAME TO conversation;
                CREATE INDEX conversation_span ON conversation(start_time, end_time);
                CREATE INDEX conversation_day ON conversation(day);
                CREATE UNIQUE INDEX conversation_import ON conversation(import_id) WHERE import_id IS NOT NULL;  -- IR1: one conversation per import
                -- R137: the sequence starts above every conversation id any row has ever targeted, including
                -- the retained rows of conversations already deleted (job and run targets, summaries, items, links).
                DELETE FROM sqlite_sequence WHERE name='conversation';
                INSERT INTO sqlite_sequence(name,seq) SELECT 'conversation', MAX(
                  COALESCE((SELECT MAX(id) FROM conversation),0),
                  COALESCE((SELECT MAX(merged_into) FROM conversation),0),
                  COALESCE((SELECT MAX(conversation_id) FROM item),0),
                  COALESCE((SELECT MAX(conversation_id) FROM conversation_person),0),
                  COALESCE((SELECT MAX(conversation_id) FROM conversation_thread),0),
                  COALESCE((SELECT MAX(CAST(target AS INTEGER)) FROM job WHERE kind='extract' AND target<>'' AND target NOT GLOB '*[^0-9]*'),0),
                  COALESCE((SELECT MAX(CAST(target AS INTEGER)) FROM run WHERE kind='extract' AND target<>'' AND target NOT GLOB '*[^0-9]*'),0),
                  COALESCE((SELECT MAX(CAST(scope_key AS INTEGER)) FROM summary WHERE scope='conversation' AND scope_key<>'' AND scope_key NOT GLOB '*[^0-9]*'),0));
                -- A segment only qualifies a span; no ON DELETE, so a segment still named cannot be deleted.
                ALTER TABLE job_input ADD COLUMN segment_id INTEGER REFERENCES segment(id) CHECK(segment_id IS NULL OR start_time IS NOT NULL);
                ALTER TABLE ask_exchange_input ADD COLUMN segment_id INTEGER REFERENCES segment(id) CHECK(segment_id IS NULL OR start_time IS NOT NULL);
                ALTER TABLE made_item_input ADD COLUMN segment_id INTEGER REFERENCES segment(id) CHECK(segment_id IS NULL OR start_time IS NOT NULL);
                CREATE INDEX job_input_segment ON job_input(segment_id) WHERE segment_id IS NOT NULL;
                CREATE INDEX ask_exchange_input_segment ON ask_exchange_input(segment_id) WHERE segment_id IS NOT NULL;
                CREATE INDEX made_item_input_segment ON made_item_input(segment_id) WHERE segment_id IS NOT NULL;
                -- Widen job.reason with 'import' (SQLite's documented order: new table, copy, drop, rename, indexes).
                CREATE TABLE job_new (
                  id INTEGER PRIMARY KEY, job_key TEXT NOT NULL UNIQUE,
                  generation TEXT NOT NULL,                                        -- the key's hash without part: all parts of one request
                  desired INTEGER NOT NULL DEFAULT 1,                              -- 0 once a newer generation is queued for the target
                  kind TEXT NOT NULL CHECK(kind IN ('extract','day','week')),
                  target TEXT NOT NULL,                                            -- conversation id, '2026-11-11' or '2026-W46'
                  part INTEGER NOT NULL DEFAULT 1, parts INTEGER NOT NULL DEFAULT 1, -- split conversations only
                  input_rev INTEGER NOT NULL,
                  reason TEXT NOT NULL CHECK(reason IN ('new','late_audio','transcript_replaced','fallback_redo','stale','improve','combined','import')),
                  route TEXT NOT NULL CHECK(route IN ('live','batch')),
                  state TEXT NOT NULL DEFAULT 'queued' CHECK(state IN
                    ('held','queued','sending','batched','received','done','failed','superseded')),
                  provider TEXT NOT NULL, model TEXT NOT NULL, effort TEXT NOT NULL,  -- never changed on a job; a settings change queues a new generation (R28)
                  prompt_version INTEGER NOT NULL, schema_version INTEGER NOT NULL,
                  attempts INTEGER NOT NULL DEFAULT 0, next_attempt_at INTEGER NOT NULL DEFAULT 0,
                  submission_id INTEGER REFERENCES batch_submission(id),
                  output_cap INTEGER,                                              -- effective output limit in request_body
                  request_body BLOB,                                               -- exact bytes, written before the first send; rewritten only to double output_cap
                  source_map TEXT,                                                 -- JSON {"c1":[segment_id,start_ms,end_ms,"quote"],...}, written with request_body
                  response_body BLOB,                                              -- written when received
                  error TEXT,                                                      -- code and at most 200 chars, never request text
                  purge_files INTEGER NOT NULL DEFAULT 0,                          -- 1 from a forget until its transfer is cancelled and its files deleted (R31)
                  created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL);
                INSERT INTO job_new(id,job_key,generation,desired,kind,target,part,parts,input_rev,reason,route,state,provider,model,effort,
                  prompt_version,schema_version,attempts,next_attempt_at,submission_id,output_cap,request_body,source_map,response_body,error,
                  purge_files,created_at,updated_at)
                SELECT id,job_key,generation,desired,kind,target,part,parts,input_rev,reason,route,state,provider,model,effort,
                  prompt_version,schema_version,attempts,next_attempt_at,submission_id,output_cap,request_body,source_map,response_body,error,
                  purge_files,created_at,updated_at FROM job;
                DROP TABLE job;
                ALTER TABLE job_new RENAME TO job;
                CREATE INDEX job_pending ON job(state, next_attempt_at);
                CREATE INDEX job_target ON job(kind, target, state);
                """)
        }
        // F2 fix 4 (R140): KEEP provenance. Additive only: one column on IM3's rebuilt `job` and one new table.
        migrator.registerMigration("ask-provenance") { db in
            try db.execute(sql: """
                -- 1 when what the request carried includes text whose provenance is unknown: a KEEP or DROPPED item
                -- restored with none, or made by a run that was itself unknown. Unknown is outside every span (Ask
                -- withholds the run's item, title and gist from conversation scopes) and Forget treats the job as
                -- dependent on every forgotten range. PREVIOUS never sets it (R139). Cleared with `job_input`.
                ALTER TABLE job ADD COLUMN inputs_unknown INTEGER NOT NULL DEFAULT 0 CHECK(inputs_unknown IN (0,1));
                -- An item's own provenance when its run cannot give it: a restore from the owner journal shares one
                -- no-job `journal_replay` run, so each restored item carries the spans its original run read, or one
                -- `unknown` row. Spans only: names and titles are text the journal would then have to blank (R18).
                CREATE TABLE item_input (item_id INTEGER NOT NULL REFERENCES item(id) ON DELETE CASCADE,
                  start_time INTEGER, end_time INTEGER,                            -- wall-clock ms
                  unknown INTEGER NOT NULL DEFAULT 0 CHECK(unknown IN (0,1)),
                  CHECK(((start_time IS NULL) = (end_time IS NULL)) AND ((start_time IS NOT NULL) + unknown = 1)));
                CREATE INDEX item_input_item ON item_input(item_id);
                """)
            try Self.backfillAskProvenance(db)
        }
        // P9 (flow 5, batch): one row per line of a submission's file, tying it to the paid batch
        // attempt (R73), and when a recovery list first missed the submission's name. No words.
        migrator.registerMigration("batch-members") { db in
            try db.execute(sql: """
                CREATE TABLE batch_member (                                   -- one line of one submission's file; no words
                  submission_id INTEGER NOT NULL REFERENCES batch_submission(id),
                  job_id INTEGER NOT NULL REFERENCES job(id),
                  attempt_id INTEGER NOT NULL UNIQUE REFERENCES job_attempt(id), -- the paid batch attempt this line belongs to (R73)
                  custom_id TEXT NOT NULL,                                     -- the job_key as sent
                  result_at INTEGER,                                           -- ms: this line's result, or its absence at settle, was handled
                  body_sha TEXT NOT NULL,                                      -- SHA-256 of the body as batched: a late line applies only to that body (R73)
                  dropped_at INTEGER,                                          -- ms: dropped unsent (never in an uploaded file); no purge by this row
                  PRIMARY KEY(submission_id, job_id), UNIQUE(submission_id, custom_id));
                CREATE INDEX batch_member_job ON batch_member(job_id);
                ALTER TABLE batch_submission ADD COLUMN missed_at INTEGER;     -- R73: when a recovery list first missed the name since the last create
                ALTER TABLE batch_submission ADD COLUMN creates INTEGER;       -- R73: create requests sent for this name that may have made a batch (NULL: none); capped
                ALTER TABLE batch_submission ADD COLUMN last_create_at INTEGER; -- ms: the last create request was sent
                ALTER TABLE batch_submission ADD COLUMN reconcile_until INTEGER; -- ms: last create + 7 days (R149); a full list past it with no new batches ends reconciliation
                ALTER TABLE batch_submission ADD COLUMN reconciled_at INTEGER; -- ms: the name stopped being listed for creates not yet matched to a batch
                ALTER TABLE batch_submission ADD COLUMN gone_at INTEGER;       -- ms: the first 404 on the batch since its last good read (unconfirmed)
                ALTER TABLE batch_submission ADD COLUMN xai_expires_at INTEGER; -- ms: the expiry xAI itself last reported (NULL: none reported)
                ALTER TABLE batch_submission ADD COLUMN xai_done_at INTEGER;   -- ms: a read first showed the batch finished (nothing pending, or cancelled by xAI)
                CREATE TABLE batch_duplicate (                                -- R73: a second batch found under one name, cancelled and collected for cost
                  batch_id TEXT PRIMARY KEY, submission_id INTEGER NOT NULL REFERENCES batch_submission(id),
                  found_at INTEGER NOT NULL,
                  cancelled_at INTEGER,                                        -- the cancel was accepted (2xx): requested, not done (R74)
                  settled_at INTEGER,                                          -- a GET showed nothing pending (or a confirmed 404) and every result page was read
                  gone_at INTEGER,                                             -- ms: the first 404 since its last good read (unconfirmed)
                  xai_expires_at INTEGER,                                      -- ms: the expiry xAI itself last reported
                  xai_done_at INTEGER);                                        -- ms: a read first showed it finished
                CREATE TABLE batch_duplicate_line (                           -- one result line of a duplicate: its charge only, never applied; no words
                  batch_id TEXT NOT NULL REFERENCES batch_duplicate(batch_id),
                  custom_id TEXT NOT NULL,
                  started_at INTEGER NOT NULL,                                 -- the duplicate's found_at: the month the charge counts in
                  input_tokens INTEGER, cached_tokens INTEGER, output_tokens INTEGER, reasoning_tokens INTEGER,
                  cost_microusd INTEGER,
                  cost_source TEXT NOT NULL DEFAULT 'unknown' CHECK(cost_source IN ('provider','price_table','unknown')),
                  PRIMARY KEY(batch_id, custom_id));
                """)
        }
        // GRDB disables foreign keys during the rebuild and checks them before commit.
        migrator.registerMigration("ask-agent", foreignKeyChecks: .deferred) { db in
            for table in ["ask_exchange", "made_item", "ask_attempt", "ask_exchange_source", "made_item_source"] {
                let original = try String.fetchOne(db, sql: "SELECT sql FROM sqlite_master WHERE type='table' AND name=?", arguments: [table])!
                let indexes = try String.fetchAll(db, sql: "SELECT sql FROM sqlite_master WHERE type='index' AND tbl_name=? AND sql IS NOT NULL", arguments: [table])
                let columns = try db.columns(in: table).map { "\"" + $0.name + "\"" }.joined(separator: ",")
                var create = original.replacingOccurrences(of: "CREATE TABLE \(table)", with: "CREATE TABLE \(table)_agent")
                if table == "ask_exchange" {
                    create = create.replacingOccurrences(of: "'asking','answered','failed'", with: "'asking','answered','failed','cancelled','incomplete'")
                } else if table == "made_item" {
                    create = create.replacingOccurrences(of: "'document','sheet','chart','diagram'", with: "'document','sheet','chart','diagram','file'")
                    // Add columns after the last original column; existing rows remain v1.
                    let end = create.lastIndex(of: ")")!
                    create.insert(contentsOf: ", format TEXT NOT NULL DEFAULT '', filename TEXT NOT NULL DEFAULT '', content BLOB", at: end)
                    create = create.replacingOccurrences(of: "spec TEXT NOT NULL", with: "spec TEXT NOT NULL DEFAULT ''")
                } else if table == "ask_attempt" {
                    create = create.replacingOccurrences(of: "'ok','incomplete','error','unknown'", with: "'ok','incomplete','error','unknown','cancelled'")
                } else {
                    create = create.replacingOccurrences(of: "segment_id INTEGER NOT NULL REFERENCES segment(id)", with: "segment_id INTEGER NOT NULL REFERENCES segment(id) ON DELETE CASCADE")
                }
                // Preserve the AUTOINCREMENT high-water mark even when its latest row was deleted.
                let sequence = try Int64.fetchOne(db, sql: "SELECT seq FROM sqlite_sequence WHERE name=?", arguments: [table])
                try db.execute(sql: create)
                try db.execute(sql: "INSERT INTO \(table)_agent(\(columns)) SELECT \(columns) FROM \(table)")
                try db.execute(sql: "DROP TABLE \(table)")
                try db.execute(sql: "ALTER TABLE \(table)_agent RENAME TO \(table)")
                for index in indexes { try db.execute(sql: index) }
                if let sequence { try db.execute(sql: "UPDATE sqlite_sequence SET seq=MAX(seq,?) WHERE name=?", arguments: [sequence, table]) }
            }
        }
        migrator.registerMigration("ask-attachments") { db in
            try db.execute(sql: """
                CREATE TABLE ask_attachment(
                  exchange_id INTEGER NOT NULL REFERENCES ask_exchange(id) ON DELETE CASCADE,
                  position INTEGER NOT NULL,
                  uid TEXT NOT NULL,
                  name TEXT NOT NULL,
                  mime_type TEXT NOT NULL,
                  bytes BLOB NOT NULL,
                  PRIMARY KEY(exchange_id, position));
                """)
        }
        migrator.registerMigration("ask-actions") { db in
            try db.execute(sql: """
                CREATE TABLE ask_action (
                  uid TEXT PRIMARY KEY NOT NULL,
                  exchange_id INTEGER NOT NULL REFERENCES ask_exchange(id) ON DELETE CASCADE,
                  kind TEXT NOT NULL CHECK(kind IN ('reminder','event')),
                  title TEXT NOT NULL, start TEXT NOT NULL DEFAULT '', end TEXT NOT NULL DEFAULT '',
                  target TEXT NOT NULL DEFAULT '',
                  state TEXT NOT NULL DEFAULT 'proposed' CHECK(state IN ('proposed','added','cancelled','failed')),
                  detail TEXT NOT NULL DEFAULT '');
                CREATE INDEX ask_action_exchange ON ask_action(exchange_id);
                """)
        }
        migrator.registerMigration("accounts-and-stores") { try Self.migrateAccountsAndStores($0) }
        migrator.registerMigration("claude-feed") { try ClaudeFeedStore.migrate($0) }
        migrator.registerMigration("account-key-proof-k2a") { db in
            try db.execute(sql: "ALTER TABLE profile ADD COLUMN account_key_check BLOB CHECK(account_key_check IS NULL OR length(account_key_check)=16)")
        }
        migrator.registerMigration("dz1-speaker-diarization") { try Self.migrateSpeakers($0) }
        migrator.registerMigration("conversation-adjustments") { db in
            try db.execute(sql: """
                CREATE TABLE conversation_adjustment (
                  id INTEGER PRIMARY KEY, kind TEXT NOT NULL CHECK(kind IN ('split','combine','ambient')),
                  origin TEXT NOT NULL CHECK(origin IN ('manual','model','signal')),
                  start_time INTEGER NOT NULL,end_time INTEGER NOT NULL,at_time INTEGER,
                  value INTEGER,previous_value INTEGER,right_conversation_id INTEGER,created_at INTEGER NOT NULL,undone_at INTEGER);
                CREATE INDEX conversation_adjustment_boundary ON conversation_adjustment(at_time);
                """)
            for (suffix, action) in [("i", "INSERT"), ("u", "UPDATE"), ("d", "DELETE")] {
                try db.execute(sql: "CREATE TRIGGER conversation_adjustment_seq_\(suffix) AFTER \(action) ON conversation_adjustment BEGIN UPDATE change_seq SET value=value+1 WHERE id=1; END")
            }
        }
        migrator.registerMigration("mic1-arrival-sleep-spans") { try $0.execute(sql: MicSleepStore.schema) }
        migrator.registerMigration("archive-runtime-a4") { db in
            try db.execute(sql: "ALTER TABLE profile ADD COLUMN archive_state_a4 TEXT")
        }
        migrator.registerMigration("sp1-improve-runs") { db in
            try db.execute(sql: """
                CREATE TABLE improve_run (id INTEGER PRIMARY KEY AUTOINCREMENT, created_at INTEGER NOT NULL,
                  route TEXT NOT NULL, cancelled_at INTEGER);
                CREATE TABLE improve_member (run_id INTEGER NOT NULL REFERENCES improve_run(id) ON DELETE CASCADE,
                  generation TEXT NOT NULL, kind TEXT NOT NULL, PRIMARY KEY(run_id,generation));
                CREATE INDEX improve_member_generation ON improve_member(generation);
                """)
        }
        migrator.registerMigration("claude-feed-edits") { db in
            try db.execute(sql: """
                ALTER TABLE claude_feed_application ADD COLUMN undo_json TEXT;
                ALTER TABLE claude_feed_application ADD COLUMN undo_reason TEXT;
                ALTER TABLE item ADD COLUMN follow_up_status TEXT NOT NULL DEFAULT 'open';
                ALTER TABLE item ADD COLUMN follow_up_owner TEXT;
                """)
        }
        // PT1a: the owner's edits to people and topics, kept so reprocessing cannot undo them.
        migrator.registerMigration("people-topics-edit") { db in
            try db.execute(sql: """
                ALTER TABLE thread ADD COLUMN pinned INTEGER NOT NULL DEFAULT 0;
                ALTER TABLE thread ADD COLUMN hidden INTEGER NOT NULL DEFAULT 0;      -- the owner asked not to be suggested this topic
                ALTER TABLE thread ADD COLUMN aliases TEXT NOT NULL DEFAULT '[]';     -- earlier titles (rename, merge): a model's new topic by one of them resolves here
                -- A person or topic the owner deleted: the name does not come back from a later run. key = normalized name.
                CREATE TABLE entity_block (kind TEXT NOT NULL CHECK(kind IN ('person','topic')), key TEXT NOT NULL, PRIMARY KEY(kind, key));
                -- The owner put a conversation in a topic ('in') or took it out ('out'); apply re-applies these after every run.
                CREATE TABLE topic_membership (
                  conversation_id INTEGER NOT NULL REFERENCES conversation(id) ON DELETE CASCADE,
                  thread_id INTEGER NOT NULL REFERENCES thread(id) ON DELETE CASCADE,
                  state TEXT NOT NULL CHECK(state IN ('in','out')), at INTEGER NOT NULL,
                  PRIMARY KEY(conversation_id, thread_id));
                CREATE INDEX topic_membership_thread ON topic_membership(thread_id);
                """)
            // Account snapshots follow these tables like the other content tables (`accountSnapshotTables`).
            for table in Self.peopleTopicsTables {
                for (suffix, action) in [("i", "INSERT"), ("u", "UPDATE"), ("d", "DELETE")] {
                    try db.execute(sql: "CREATE TRIGGER \(table)_seq_\(suffix) AFTER \(action) ON \(table) BEGIN UPDATE change_seq SET value=value+1 WHERE id=1; END")
                }
            }
        }
        migrator.registerMigration("snapshot-schedule-a7") { db in
            try db.execute(sql: """
                CREATE TABLE snapshot_a7(
                  object_key TEXT PRIMARY KEY, copied_seq INTEGER, compressed_size INTEGER,
                  put_lower INTEGER, seen_upper INTEGER, interim INTEGER NOT NULL DEFAULT 0,
                  epoch TEXT NOT NULL);
                DROP TRIGGER owner_action_seq_u;
                CREATE TRIGGER owner_action_seq_u AFTER UPDATE ON owner_action
                WHEN old.uid IS NOT new.uid OR old.kind IS NOT new.kind OR old.at IS NOT new.at
                  OR old.item_uid IS NOT new.item_uid OR old.payload IS NOT new.payload
                BEGIN UPDATE change_seq SET value=value+1 WHERE id=1; END;
                """)
        }
        migrator.registerMigration("passkey-prompt-k5") { db in
            try db.execute(sql: "ALTER TABLE profile ADD COLUMN passkey_prompted_at INTEGER")
        }
        // Local work scheduling (segment ID/time only), like transcription_progress: no content sequence triggers.
        migrator.registerMigration("asr2-upgrade-requests") { db in
            try db.execute(sql: """
                CREATE TABLE transcription_upgrade_request (
                  segment_id INTEGER PRIMARY KEY REFERENCES segment(id) ON DELETE CASCADE,
                  requested_at INTEGER NOT NULL);
                """)
        }
        migrator.registerMigration("bm1-conversation-bookmark-owner-override") { db in
            // NULL follows pendant marks; 0 is an explicit removal; 1 is an owner bookmark.
            // conversation is already in accountSnapshotTables with all three change_seq triggers.
            try db.execute(sql: "ALTER TABLE conversation ADD COLUMN bookmark_override INTEGER CHECK(bookmark_override IS NULL OR bookmark_override IN (0,1))")
        }
        migrator.registerMigration("cs2-not-conversation") { db in
            // R173: why a hidden pendant conversation is hidden (background, media, brief, alone);
            // NULL when the owner hid it. The adjustment ledger records the reason it replays.
            try db.execute(sql: """
                ALTER TABLE conversation ADD COLUMN hidden_reason TEXT;
                ALTER TABLE conversation_adjustment ADD COLUMN reason TEXT;
                """)
            // The one-time reprocess under the new grouping and prompt, only where there is something to redo.
            if try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM conversation WHERE import_id IS NULL AND state!='merged')") == true {
                try db.execute(sql: "PRAGMA user_version = \(ConversationRules.reprocessPending)")
            }
        }
        migrator.registerMigration("topic-summary-pt1c") { db in
            try db.execute(sql: """
                ALTER TABLE thread ADD COLUMN topic_summary TEXT NOT NULL DEFAULT '';
                ALTER TABLE thread ADD COLUMN summary_dirty INTEGER NOT NULL DEFAULT 0;
                ALTER TABLE thread ADD COLUMN summary_revision INTEGER NOT NULL DEFAULT 0;
                ALTER TABLE thread ADD COLUMN summary_attempted_at INTEGER;
                ALTER TABLE thread ADD COLUMN summary_started_at INTEGER;
                ALTER TABLE thread ADD COLUMN summary_claim TEXT;
                CREATE TABLE topic_summary_attempt (
                    id INTEGER PRIMARY KEY AUTOINCREMENT, started_at INTEGER NOT NULL, ended_at INTEGER,
                    model TEXT NOT NULL, revision INTEGER NOT NULL,
                    input_tokens INTEGER, cached_tokens INTEGER, output_tokens INTEGER, reasoning_tokens INTEGER,
                    cost_microusd INTEGER, cost_source TEXT NOT NULL DEFAULT 'unknown');
                CREATE TRIGGER topic_summary_added AFTER INSERT ON conversation_thread BEGIN
                    UPDATE thread SET summary_dirty=1,summary_revision=summary_revision+1 WHERE id=new.thread_id;
                END;
                CREATE TRIGGER topic_summary_removed AFTER DELETE ON conversation_thread BEGIN
                    UPDATE thread SET summary_dirty=1,summary_revision=summary_revision+1 WHERE id=old.thread_id;
                END;
                CREATE TRIGGER topic_summary_moved AFTER UPDATE OF thread_id,conversation_id ON conversation_thread BEGIN
                    UPDATE thread SET summary_dirty=1,summary_revision=summary_revision+1 WHERE id IN (old.thread_id,new.thread_id);
                END;
                """)
        }
        migrator.registerMigration("spk1-voice-clusters") { try Self.migrateVoiceClusters($0) }
        migrator.registerMigration("tp1-transcription-checkpoint") { db in
            try db.execute(sql: """
                CREATE TABLE transcription_checkpoint (
                    segment_id INTEGER PRIMARY KEY REFERENCES segment(id) ON DELETE CASCADE,
                    identity TEXT NOT NULL, frames INTEGER NOT NULL, body BLOB NOT NULL
                );
                CREATE TRIGGER transcription_checkpoint_forget_insert AFTER INSERT ON forgotten_range BEGIN
                    DELETE FROM transcription_checkpoint WHERE segment_id=new.segment_id;
                END;
                CREATE TRIGGER transcription_checkpoint_forget_update AFTER UPDATE ON forgotten_range BEGIN
                    DELETE FROM transcription_checkpoint WHERE segment_id=new.segment_id;
                END;
                CREATE TRIGGER transcription_checkpoint_forget_delete AFTER DELETE ON forgotten_range BEGIN
                    DELETE FROM transcription_checkpoint WHERE segment_id=old.segment_id;
                END;
                """)
        }
        migrator.registerMigration("cst1-spend-and-topic-inputs") { db in
            try db.execute(sql: """
                ALTER TABLE job ADD COLUMN contract_refresh INTEGER NOT NULL DEFAULT 0;
                ALTER TABLE thread ADD COLUMN summary_fingerprint TEXT;
                ALTER TABLE thread ADD COLUMN summary_attempt_fingerprint TEXT;
                ALTER TABLE thread ADD COLUMN summary_attempts INTEGER NOT NULL DEFAULT 0;
                ALTER TABLE topic_summary_attempt ADD COLUMN response_id TEXT;
                CREATE TABLE transcription_attempt (
                    id INTEGER PRIMARY KEY AUTOINCREMENT, started_at INTEGER NOT NULL, ended_at INTEGER,
                    model TEXT NOT NULL, response_id TEXT, outcome TEXT,
                    input_tokens INTEGER, cached_tokens INTEGER, output_tokens INTEGER, reasoning_tokens INTEGER,
                    cost_microusd INTEGER, cost_source TEXT NOT NULL DEFAULT 'unknown');
                """)
        }
        migrator.registerMigration("cla1-claude-provider", foreignKeyChecks: .deferred) { try ClaudeLedger.migrate($0) }
        migrator.registerMigration("rule1-processing-intervals") { db in
            try db.execute(sql: """
                CREATE TABLE rule_processing_interval(
                  id INTEGER PRIMARY KEY AUTOINCREMENT, rule_id TEXT NOT NULL,
                  start_time INTEGER NOT NULL CHECK(start_time>=0), end_time INTEGER CHECK(end_time>=start_time),
                  private_level TEXT CHECK(private_level IN ('noCloudAI','noCloudAIOrClaude')),
                  transcriber TEXT, priority INTEGER NOT NULL, until_conversation_end INTEGER NOT NULL DEFAULT 0,
                  CHECK(private_level IS NOT NULL OR transcriber IS NOT NULL));
                CREATE INDEX rule_processing_overlap ON rule_processing_interval(start_time,end_time);
                CREATE UNIQUE INDEX rule_processing_open ON rule_processing_interval(rule_id) WHERE end_time IS NULL;
                """)
            for (suffix, action) in [("ai", "INSERT"), ("au", "UPDATE"), ("ad", "DELETE")] {
                try db.execute(sql: "CREATE TRIGGER rule_processing_interval_seq_\(suffix) AFTER \(action) ON rule_processing_interval BEGIN UPDATE change_seq SET value=value+1 WHERE id=1; END")
            }
        }
        migrator.registerMigration("stc1-provider-speaker-hints") { db in
            try db.execute(sql: "ALTER TABLE transcript_chunk ADD COLUMN provider_speaker_hints TEXT")
        }
        migrator.registerMigration("aiq2-word-timings") { db in
            try db.execute(sql: "ALTER TABLE transcript_chunk ADD COLUMN words TEXT")
        }
        migrator.registerMigration("nc1-owner-labels") { try ConversationLearning.migrate($0) }
        migrator.registerMigration("np1-non-person-voices", foreignKeyChecks: .deferred) { try Self.migrateNonPersonVoices($0) }
        migrator.registerMigration("org1-collections") { db in
            try db.execute(sql: """
                CREATE TABLE collection (
                    id INTEGER PRIMARY KEY AUTOINCREMENT, uid TEXT NOT NULL UNIQUE,
                    name TEXT NOT NULL COLLATE NOCASE UNIQUE, created_at INTEGER NOT NULL);
                CREATE TABLE collection_item (
                    collection_id INTEGER NOT NULL REFERENCES collection(id) ON DELETE CASCADE,
                    conversation_id INTEGER NOT NULL REFERENCES conversation(id) ON DELETE CASCADE,
                    added_at INTEGER NOT NULL, PRIMARY KEY(collection_id,conversation_id));
                CREATE INDEX collection_item_conversation ON collection_item(conversation_id);
                """)
            for table in Self.collectionsTables {
                for (suffix, action) in [("i", "INSERT"), ("u", "UPDATE"), ("d", "DELETE")] {
                    try db.execute(sql: "CREATE TRIGGER \(table)_seq_\(suffix) AFTER \(action) ON \(table) BEGIN UPDATE change_seq SET value=value+1 WHERE id=1; END")
                }
            }
        }
        migrator.registerMigration("bnds2-place-context") { try BoundaryPlaceEvidence.migrate($0) }
        migrator.registerMigration("calb1-calendar-events") { db in
            // CALB1 (CAL S2): the kept calendar events copied for conversation boundaries, so the
            // builder reads no EventKit. A local cache of the device calendar, re-read on refresh;
            // `unlinked` is the owner's per-occurrence choice. Times are wall-clock milliseconds (R10).
            // Phone calls need no table: they are `connection_event` rows (phone_call_start/end).
            try db.execute(sql: """
                CREATE TABLE calendar_event(
                  id INTEGER PRIMARY KEY AUTOINCREMENT,
                  event_id TEXT NOT NULL, occurrence INTEGER NOT NULL,
                  title TEXT NOT NULL DEFAULT '',
                  start_time INTEGER NOT NULL, end_time INTEGER NOT NULL CHECK(end_time>start_time),
                  attendees TEXT NOT NULL DEFAULT '[]', notes TEXT,
                  unlinked INTEGER NOT NULL DEFAULT 0 CHECK(unlinked IN (0,1)),
                  UNIQUE(event_id,occurrence));
                CREATE INDEX calendar_event_time ON calendar_event(start_time,end_time);
                CREATE INDEX connection_event_kind_time ON connection_event(kind,time);
                ALTER TABLE conversation ADD COLUMN calendar_event_id INTEGER;
                """)
        }
        migrator.registerMigration("ctx1-transcription-pass") { db in
            // CTX1: `wants_rank` is the rank of the engine the owner had chosen when a run was written.
            // A run below it was a fallback and still wants one pass of the chosen engine; a run at or
            // above it is finished and is never redone because the owner later picked another engine.
            // NULL is an earlier build's run: an Apple draft wanted an upgrade, anything better was one.
            // Checkpoints are kept per engine (`engine`), so switching engines and back resumes.
            try db.execute(sql: """
                ALTER TABLE transcript_run ADD COLUMN wants_rank INTEGER;
                DROP TRIGGER transcription_checkpoint_forget_insert;
                DROP TRIGGER transcription_checkpoint_forget_update;
                DROP TRIGGER transcription_checkpoint_forget_delete;
                ALTER TABLE transcription_checkpoint RENAME TO transcription_checkpoint_tp1;
                CREATE TABLE transcription_checkpoint (
                    segment_id INTEGER NOT NULL REFERENCES segment(id) ON DELETE CASCADE,
                    identity TEXT NOT NULL, frames INTEGER NOT NULL, body BLOB NOT NULL,
                    engine TEXT NOT NULL DEFAULT '',
                    PRIMARY KEY(segment_id, engine)
                );
                INSERT INTO transcription_checkpoint(segment_id,identity,frames,body,engine)
                    SELECT segment_id,identity,frames,body,
                           COALESCE(json_extract(identity,'$[0]'),'') || '|' || COALESCE(json_extract(identity,'$[1]'),'') || '|' || COALESCE(json_extract(identity,'$[3]'),'')
                    FROM transcription_checkpoint_tp1 WHERE json_valid(identity);
                DROP TABLE transcription_checkpoint_tp1;
                CREATE TRIGGER transcription_checkpoint_forget_insert AFTER INSERT ON forgotten_range BEGIN
                    DELETE FROM transcription_checkpoint WHERE segment_id=new.segment_id;
                END;
                CREATE TRIGGER transcription_checkpoint_forget_update AFTER UPDATE ON forgotten_range BEGIN
                    DELETE FROM transcription_checkpoint WHERE segment_id=new.segment_id;
                END;
                CREATE TRIGGER transcription_checkpoint_forget_delete AFTER DELETE ON forgotten_range BEGIN
                    DELETE FROM transcription_checkpoint WHERE segment_id=old.segment_id;
                END;
                """)
        }
        migrator.registerMigration("askr-recap-actions", foreignKeyChecks: .deferred) { db in
            // Same reference-preserving rebuild used by CLA1; retain all jobs, inputs and receipts.
            let jobObjects = try String.fetchAll(db, sql: "SELECT sql FROM sqlite_master WHERE tbl_name='job' AND type IN ('index','trigger') AND sql IS NOT NULL ORDER BY type,name")
            let jobSQL = try String.fetchOne(db, sql: "SELECT sql FROM sqlite_master WHERE type='table' AND name='job'")!
            let body = String(jobSQL[jobSQL.firstIndex(of: "(")!...])
                .replacingOccurrences(of: "'combined','import'", with: "'combined','import','ask'")
            try db.execute(sql: "CREATE TABLE askr_job " + body)
            try db.execute(sql: "INSERT INTO askr_job SELECT * FROM job; DROP TABLE job; ALTER TABLE askr_job RENAME TO job")
            for object in jobObjects { try db.execute(sql: object) }
            try db.execute(sql: """
                CREATE TABLE ask_action_next (
                  uid TEXT PRIMARY KEY NOT NULL,
                  exchange_id INTEGER NOT NULL REFERENCES ask_exchange(id) ON DELETE CASCADE,
                  kind TEXT NOT NULL CHECK(kind IN ('reminder','event','redo_recap','separate_conversation','combine_conversations')),
                  title TEXT NOT NULL, start TEXT NOT NULL DEFAULT '', end TEXT NOT NULL DEFAULT '',
                  target TEXT NOT NULL DEFAULT '',
                  state TEXT NOT NULL DEFAULT 'proposed' CHECK(state IN ('proposed','added','cancelled','failed','running','undone')),
                  detail TEXT NOT NULL DEFAULT '');
                INSERT INTO ask_action_next SELECT * FROM ask_action;
                DROP TABLE ask_action;
                ALTER TABLE ask_action_next RENAME TO ask_action;
                CREATE INDEX ask_action_exchange ON ask_action(exchange_id);
                """)
            for (suffix, action) in [("i", "INSERT"), ("u", "UPDATE"), ("d", "DELETE")] {
                try db.execute(sql: "CREATE TRIGGER ask_action_seq_\(suffix) AFTER \(action) ON ask_action BEGIN UPDATE change_seq SET value=value+1 WHERE id=1; END")
            }
        }
        migrator.registerMigration("aska1-screen-routes") { try AskScreenRouteStore.migrate($0) }
        migrator.registerMigration("aska4-people-actions", foreignKeyChecks: .deferred) { try Self.migrateAskPeopleActions($0) }
        // TPL-A: recap templates, frozen per conversation and per day, and each recap's layout.
        migrator.registerMigration("tpla-recap-templates") { try RecapTemplates.migrate($0) }
        migrator.registerTopicActions()
        migrator.registerMigration("aska6-local-preferences") { try AskLocalSettingsAction.migrate($0) }
        migrator.registerMigration("aska7-capture-actions") { db in
            let objects = try String.fetchAll(db, sql: "SELECT sql FROM sqlite_master WHERE tbl_name='ask_action' AND type IN ('index','trigger') AND sql IS NOT NULL ORDER BY type,name")
            let sql = try String.fetchOne(db, sql: "SELECT sql FROM sqlite_master WHERE type='table' AND name='ask_action'")!
            let body = String(sql[sql.firstIndex(of: "(")!...]).replacingOccurrences(of: "'combine_conversations'", with: "'combine_conversations','create_recording_rule','edit_recording_rule','set_recording_rule_enabled','reorder_recording_rules','delete_recording_rule','delete_recording_rule_history','pause_recording','resume_recording','add_pendant_bookmark','remove_pendant_bookmark'")
            try db.execute(sql: "CREATE TABLE aska7_action " + body)
            try db.execute(sql: "INSERT INTO aska7_action SELECT * FROM ask_action; DROP TABLE ask_action; ALTER TABLE aska7_action RENAME TO ask_action")
            for object in objects { try db.execute(sql: object) }
        }
        migrator.registerMigration("aska8-local-imports-files") { try AskLocalActions.migrate($0) }
        migrator.registerMigration("aska9-people-deletion") { try Self.migrateAskDeletion($0) }
        migrator.registerMigration("tplb-rule-templates") { try RecapTemplates.migrateRuleTemplates($0) }
        // TPL-C. MRGM2: rebuilt from the live schema (like ASKA1/4-9) so every earlier action kind and
        // ASKA1's 'opened' state survive; the branch's literal kind list would have dropped them.
        migrator.registerMigration("tplc-ask-template", foreignKeyChecks: .deferred) { db in
            let objects = try String.fetchAll(db, sql: "SELECT sql FROM sqlite_master WHERE tbl_name='ask_action' AND type IN ('index','trigger') AND sql IS NOT NULL ORDER BY type,name")
            let sql = try String.fetchOne(db, sql: "SELECT sql FROM sqlite_master WHERE type='table' AND name='ask_action'")!
            let body = String(sql[sql.firstIndex(of: "(")!...]).replacingOccurrences(of: "'combine_conversations'", with: "'combine_conversations','save_recap_template'")
            try db.execute(sql: "CREATE TABLE tplc_action " + body)
            try db.execute(sql: "INSERT INTO tplc_action SELECT * FROM ask_action; DROP TABLE ask_action; ALTER TABLE tplc_action RENAME TO ask_action")
            for object in objects { try db.execute(sql: object) }
        }
        migrator.registerMigration("edt1-owner-corrections") { db in
            // Additive metadata only; rollback drops these four columns without changing content.
            try db.execute(sql: """
                ALTER TABLE summary ADD COLUMN title_owner_edited INTEGER NOT NULL DEFAULT 0 CHECK(title_owner_edited IN (0,1));
                ALTER TABLE summary ADD COLUMN gist_owner_edited INTEGER NOT NULL DEFAULT 0 CHECK(gist_owner_edited IN (0,1));
                ALTER TABLE summary ADD COLUMN sections_owner_edited INTEGER NOT NULL DEFAULT 0 CHECK(sections_owner_edited IN (0,1));
                ALTER TABLE transcript_chunk ADD COLUMN owner_edited INTEGER NOT NULL DEFAULT 0 CHECK(owner_edited IN (0,1));
                """)
            // Claude edits already applied and still shown keep their ownership (flags only; no text changes).
            try OwnerCorrections.backfill(db)
        }
        migrator.registerMigration("ppl3-voice-evidence") { try Self.migrateVoiceEvidence($0) }
        migrator.registerMigration("tpl2-template-results") { try TemplateResults.migrate($0) }
        migrator.registerMigration("enr1-voice-enrollment") { db in
            try db.execute(sql: """
                ALTER TABLE voice_sample ADD COLUMN enrollment_id TEXT;
                ALTER TABLE voice_sample ADD COLUMN enrollment_hash TEXT;
                ALTER TABLE voice_sample ADD COLUMN audio_pcm BLOB;
                ALTER TABLE voice_sample ADD COLUMN sample_seconds REAL;
                ALTER TABLE voice_sample ADD COLUMN recorded_start INTEGER;
                ALTER TABLE voice_sample ADD COLUMN recorded_end INTEGER;
                CREATE UNIQUE INDEX voice_sample_content ON voice_sample(profile_id,enrollment_hash) WHERE enrollment_hash IS NOT NULL;
                CREATE UNIQUE INDEX voice_sample_enrollment ON voice_sample(enrollment_id) WHERE enrollment_id IS NOT NULL;
                """)
        }
        // CEL1 made this existing, previously hidden preference owner-controlled. Existing zeroes
        // are the old default rather than an opt-out, so start every owner with cellular backup on.
        // Profile creation paths write the new default explicitly because SQLite does not support
        // changing a column default in place and defensive mode forbids editing sqlite_schema.
        migrator.registerMigration("cel1-cellular-backup-default-on") { db in
            try db.execute(sql: "UPDATE profile SET upload_on_cellular=1")
        }
        migrator.registerMigration("nx6-grok-voice-assistant", foreignKeyChecks: .deferred) { db in
            try db.execute(sql: """
                CREATE TABLE voice_profile_nx6(id INTEGER PRIMARY KEY,
                  person_id INTEGER UNIQUE REFERENCES person(id) ON DELETE CASCADE,
                  kind TEXT NOT NULL DEFAULT 'person' CHECK(kind IN ('person','non_person','dismissed')),
                  reason TEXT CHECK(reason IN ('media','background','voice_assistant','other')),
                  original_turns BLOB, created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL,
                  CHECK((kind='person' AND person_id IS NOT NULL) OR (kind<>'person' AND person_id IS NULL)));
                INSERT INTO voice_profile_nx6 SELECT * FROM voice_profile;
                DROP TABLE voice_profile;
                ALTER TABLE voice_profile_nx6 RENAME TO voice_profile;
                """)
            for (suffix, action) in [("i", "INSERT"), ("u", "UPDATE"), ("d", "DELETE")] {
                try db.execute(sql: "CREATE TRIGGER voice_profile_seq_\(suffix) AFTER \(action) ON voice_profile BEGIN UPDATE change_seq SET value=value+1 WHERE id=1; END")
            }
        }
        migrator.registerMigration("tpl3-template-management") { try RecapTemplates.migrateManagement($0) }
        migrator.registerMigration("aiq3-ask-edit-kinds") { try Self.migrateAskEditKinds($0) }
        migrator.registerMigration("aiq1-final-recaps") { db in
            try db.execute(sql: """
                CREATE TABLE pendant_backlog (id INTEGER PRIMARY KEY CHECK(id=1), first_seen INTEGER NOT NULL);
                ALTER TABLE conversation ADD COLUMN recap_speech_ms INTEGER;
                ALTER TABLE conversation ADD COLUMN automatic_extractions INTEGER NOT NULL DEFAULT 0;
                UPDATE conversation SET automatic_extractions=1,
                  recap_speech_ms=(SELECT COALESCE(SUM(CAST(round((t.end_time-t.start_time)*1000) AS INTEGER)),0)
                    FROM transcript_chunk t WHERE CAST(round(t.start_time*1000) AS INTEGER)>=conversation.start_time
                      AND CAST(round(t.end_time*1000) AS INTEGER)<=conversation.end_time)
                  WHERE EXISTS(SELECT 1 FROM summary s WHERE s.scope='conversation' AND s.scope_key=CAST(conversation.id AS TEXT));
                """)
        }
        migrator.registerMigration("aiq1-write-once", foreignKeyChecks: .deferred) { db in
            try db.execute(sql: "ALTER TABLE conversation ADD COLUMN update_hint TEXT")
            // `owner_update` is deliberately a distinct audit reason: it can only be queued by
            // the quiet Update recap control, never by the builder.
            let objects = try String.fetchAll(db, sql: "SELECT sql FROM sqlite_master WHERE tbl_name='job' AND type IN ('index','trigger') AND sql IS NOT NULL ORDER BY type,name")
            let sql = try String.fetchOne(db, sql: "SELECT sql FROM sqlite_master WHERE type='table' AND name='job'")!
            let body = String(sql[sql.firstIndex(of: "(")!...])
                .replacingOccurrences(of: "'combined','import','ask'", with: "'combined','import','ask','owner_update'")
            try db.execute(sql: "CREATE TABLE aiq1_job " + body)
            try db.execute(sql: "INSERT INTO aiq1_job SELECT * FROM job; DROP TABLE job; ALTER TABLE aiq1_job RENAME TO job")
            for object in objects { try db.execute(sql: object) }
        }
        migrator.registerMigration("aiq1-day-recap-dirty") { db in
            try db.execute(sql: """
                ALTER TABLE rollup_input ADD COLUMN dirty_recap INTEGER NOT NULL DEFAULT 0;
                CREATE TRIGGER conversation_summary_added AFTER INSERT ON summary
                WHEN new.scope='conversation'
                BEGIN
                  INSERT INTO rollup_input(scope_key,rev,dirty_recap)
                    SELECT day,0,1 FROM conversation WHERE id=CAST(new.scope_key AS INTEGER)
                    ON CONFLICT(scope_key) DO UPDATE SET dirty_recap=1;
                END;
                CREATE TRIGGER conversation_summary_removed AFTER DELETE ON summary
                WHEN old.scope='conversation'
                BEGIN
                  UPDATE rollup_input SET dirty_recap=1
                    WHERE scope_key=(SELECT day FROM conversation WHERE id=CAST(old.scope_key AS INTEGER));
                END;
                UPDATE rollup_input SET dirty_recap=1
                  WHERE scope_key IN (
                    SELECT DISTINCT c.day FROM conversation c
                    JOIN summary s ON s.scope='conversation' AND s.scope_key=CAST(c.id AS TEXT)
                    WHERE c.day IS NOT NULL
                      AND NOT EXISTS(SELECT 1 FROM summary d WHERE d.scope='day' AND d.scope_key=c.day)
                  );
                """)
        }
        migrator.registerMigration("enr2-journal-voice-sample-deletes") { db in
            let sql = try String.fetchOne(db, sql: "SELECT sql FROM sqlite_master WHERE type='table' AND name='owner_action'")!
            let triggers = try String.fetchAll(db, sql: "SELECT sql FROM sqlite_master WHERE type='trigger' AND tbl_name='owner_action' AND sql IS NOT NULL ORDER BY name")
            let body = String(sql[sql.firstIndex(of: "(")!...])
                .replacingOccurrences(of: "'import'))", with: "'import','voice-sample-delete'))")
            guard body.contains("'voice-sample-delete'") else { throw DatabaseError(resultCode: .SQLITE_ERROR, message: "owner_action_kind") }
            try db.execute(sql: "CREATE TABLE enr2_owner_action " + body)
            try db.execute(sql: "INSERT INTO enr2_owner_action SELECT * FROM owner_action; DROP TABLE owner_action; ALTER TABLE enr2_owner_action RENAME TO owner_action")
            for trigger in triggers { try db.execute(sql: trigger) }
        }
        migrator.registerMigration("ask1-error-detail") { db in
            try db.execute(sql: "ALTER TABLE ask_attempt ADD COLUMN error_detail TEXT")
        }
        migrator.registerMigration("rv1-recap-versions") { db in
            try db.execute(sql: """
                CREATE TABLE recap_version (
                  id INTEGER PRIMARY KEY,
                  conversation_id INTEGER NOT NULL REFERENCES conversation(id) ON DELETE CASCADE,
                  created_at INTEGER NOT NULL,
                  source TEXT NOT NULL CHECK(source IN ('Ask','Redo','Edit','Restore')),
                  body TEXT NOT NULL,
                  layout TEXT);
                CREATE INDEX recap_version_conversation_time
                  ON recap_version(conversation_id,created_at DESC,id DESC);
                """)
        }
        migrator.registerMigration("map1-places") { try PlaceStore.migrate($0) }
        // GPT1: recaps written by OpenAI. Extend the run provider constraint the way CLA1 did for
        // Claude, without changing any row or reference.
        migrator.registerMigration("gpt1-openai-runs", foreignKeyChecks: .deferred) { db in
            let objects = try String.fetchAll(db, sql: "SELECT sql FROM sqlite_master WHERE tbl_name='run' AND type IN ('index','trigger') AND sql IS NOT NULL ORDER BY type,name")
            let sql = try String.fetchOne(db, sql: "SELECT sql FROM sqlite_master WHERE type='table' AND name='run'")!
            guard !sql.contains("'openai'") else { return }
            // CLA1's rename stores the name quoted (CREATE TABLE "run"), so replace everything before the column list.
            guard let open = sql.firstIndex(of: "(") else { throw DatabaseError(message: "gpt1: run table definition not found") }
            let expanded = ("CREATE TABLE gpt1_run" + sql[open...])
                .replacingOccurrences(of: "'anthropic',", with: "'anthropic','openai',")
            guard expanded.contains("'openai'") else { throw DatabaseError(message: "gpt1: run provider constraint not found") }
            try db.execute(sql: expanded)
            try db.execute(sql: "INSERT INTO gpt1_run SELECT * FROM run; DROP TABLE run; ALTER TABLE gpt1_run RENAME TO run")
            for object in objects { try db.execute(sql: object) }
        }
        // PPL4: a person link the owner or Claude made, as against one an extraction made. Redo
        // replaces only the extraction's links.
        migrator.registerMigration("ppl4-owner-person-links") { db in
            try db.execute(sql: "ALTER TABLE conversation_person ADD COLUMN owner_added INTEGER NOT NULL DEFAULT 0")
        }
        // RV1 (#124) made `recap_version` without change_seq triggers, so a version change alone (a retention
        // trim) never marked the account snapshot due. Versions are owner content like the recap they keep.
        migrator.registerMigration("rv2-recap-version-snapshot-seq") { db in
            for (suffix, action) in [("i", "INSERT"), ("u", "UPDATE"), ("d", "DELETE")] {
                try db.execute(sql: "CREATE TRIGGER recap_version_seq_\(suffix) AFTER \(action) ON recap_version BEGIN UPDATE change_seq SET value=value+1 WHERE id=1; END")
            }
        }
        // RV3: a recap a regroup removes is kept as a "Regroup" version, and each version keeps
        // the span its recap covered so Forget finds it after a Separate moves those words elsewhere.
        // SQLite cannot widen a CHECK in place, so the table is rebuilt with every row, its index and
        // its change_seq triggers. A summary restored from such a version keeps that span as its
        // coverage (NULL means its card's own span).
        migrator.registerMigration("rv3-recap-version-regroup", foreignKeyChecks: .deferred) { db in
            try db.execute(sql: """
                CREATE TABLE recap_version_rv3 (
                  id INTEGER PRIMARY KEY,
                  conversation_id INTEGER NOT NULL REFERENCES conversation(id) ON DELETE CASCADE,
                  created_at INTEGER NOT NULL,
                  source TEXT NOT NULL CHECK(source IN ('Ask','Redo','Edit','Restore','Regroup')),
                  body TEXT NOT NULL,
                  layout TEXT,
                  span_start INTEGER,
                  span_end INTEGER);
                INSERT INTO recap_version_rv3(id,conversation_id,created_at,source,body,layout,span_start,span_end)
                  SELECT v.id,v.conversation_id,v.created_at,v.source,v.body,v.layout,c.start_time,c.end_time
                  FROM recap_version v LEFT JOIN conversation c ON c.id=v.conversation_id;
                DROP TABLE recap_version;
                ALTER TABLE recap_version_rv3 RENAME TO recap_version;
                CREATE INDEX recap_version_conversation_time
                  ON recap_version(conversation_id,created_at DESC,id DESC);
                ALTER TABLE summary ADD COLUMN coverage_start INTEGER;
                ALTER TABLE summary ADD COLUMN coverage_end INTEGER;
                """)
            for (suffix, action) in [("i", "INSERT"), ("u", "UPDATE"), ("d", "DELETE")] {
                try db.execute(sql: "CREATE TRIGGER recap_version_seq_\(suffix) AFTER \(action) ON recap_version BEGIN UPDATE change_seq SET value=value+1 WHERE id=1; END")
            }
        }
        // REL1: related links under a recap (RelatedLinks).
        migrator.registerMigration("rel1-related-links") { try RelatedLinks.migrate($0) }
        // CTX2: a related link can sit under the recap item it explains (RelatedLinks).
        migrator.registerMigration("ctx2-link-anchors") { try RelatedLinks.migrateAnchors($0) }
        // PRF1: person or pet, and profile details with their sources and the owner's rules (ProfileStore).
        migrator.registerMigration("prf1-profiles") { try ProfileStore.migrate($0) }
        // PRF1 slice 4: the post-recap profile learning job (ProfileLearning).
        migrator.registerMigration("prf1-learning-jobs") { try ProfileLearning.migrate($0) }
        // CTXI1: a person's link to one of the owner's contacts (PersonContactLinks). An owner row with
        // no contact_id is the owner's Unlink, which the automatic pass never overrides.
        migrator.registerMigration("ctxi1-person-contact") { db in
            try db.execute(sql: """
                ALTER TABLE person ADD COLUMN contact_id TEXT;
                ALTER TABLE person ADD COLUMN contact_linked_by TEXT CHECK(contact_linked_by IN ('auto','owner'));
                """)
        }
        // CTXI2: photo identifiers only, never a photo: the ones sent to Claude with a recap (kept in
        // Versions too) and the ones the owner hid from it (ConversationPhotos).
        migrator.registerMigration("ctxi2-photos") { try ConversationPhotos.migrate($0) }
        // SIRI273: when each Ask card was applied (Siri's "Undo that" orders and windows by it).
        migrator.registerMigration("siri273-ask-action-applied-at") { try Self.migrateAskActionAppliedAt($0) }
        // CTXI1: 1 once RemindersSync marked the follow-up done for its reminder's current completion, so a follow-up
        // the owner reopens in Recap is not marked done again; back to 0 when the reminder is seen not completed.
        migrator.registerMigration("ctxi1-reminders-completion-synced") { db in
            try db.execute(sql: "ALTER TABLE handoff ADD COLUMN completion_synced INTEGER NOT NULL DEFAULT 0")
        }
        // LOC6: 1 once Apple Maps was asked for the business at a place, so places named by street address before
        // business names existed are asked again, once.
        migrator.registerMigration("loc6-place-business-checked") { db in
            try db.execute(sql: "ALTER TABLE place ADD COLUMN map_business_checked INTEGER NOT NULL DEFAULT 0")
        }
        // Conversation ending, stage 0: per-minute labels for the shadow log (BoundaryObservation). Additive,
        // phone-local, read by nothing that groups, settles or recaps; forgotten ranges delete their minutes.
        migrator.registerMigration("ce0-boundary-observation") { try BoundaryObservation.migrate($0) }
        // PR 361: `pendant_backlog` also keeps the pendant's unread tail (`tail_from`, the time from which audio may
        // still be on the pendant), so a close waits for that tail without a hold; its hold start becomes nullable.
        // A bookkeeping table with no triggers or references, rebuilt in place. Forget also removes close-timing lines.
        migrator.registerMigration("ce1-close-timing") { db in
            try db.execute(sql: """
                CREATE TABLE pendant_backlog_ce1 (id INTEGER PRIMARY KEY CHECK(id=1), first_seen INTEGER, tail_from INTEGER);
                INSERT INTO pendant_backlog_ce1(id,first_seen) SELECT id,first_seen FROM pendant_backlog;
                DROP TABLE pendant_backlog;
                ALTER TABLE pendant_backlog_ce1 RENAME TO pendant_backlog;
                """)
            try CloseTiming.migrate(db)
        }
        // SPK4: per held first-recap generation, that its speaker labels were blocked (`ready_at` NULL: an open
        // conversation shared its audio) and when the diarization pass could first reach them (`SpeakerHold`).
        // Phone-local bookkeeping. Job triggers ensure replacement, Forget and account cleanup cannot
        // leave a generation behind after its last job is gone.
        migrator.registerMigration("spk4-speaker-hold") { db in
            try db.execute(sql: """
                CREATE TABLE speaker_hold (generation TEXT PRIMARY KEY, ready_at INTEGER);
                CREATE TRIGGER speaker_hold_job_delete AFTER DELETE ON job BEGIN
                  DELETE FROM speaker_hold WHERE generation=old.generation
                    AND NOT EXISTS(SELECT 1 FROM job WHERE generation=old.generation AND state='queued' AND desired=1);
                END;
                CREATE TRIGGER speaker_hold_job_update AFTER UPDATE OF generation,state,desired ON job BEGIN
                  DELETE FROM speaker_hold WHERE generation=old.generation
                    AND NOT EXISTS(SELECT 1 FROM job WHERE generation=old.generation AND state='queued' AND desired=1);
                END;
                ALTER TABLE diarization_progress ADD COLUMN pass_failures INTEGER NOT NULL DEFAULT 0;
                CREATE TRIGGER diarization_pass_failures_transcribed
                AFTER UPDATE OF consumed_through_ms ON transcription_progress
                WHEN COALESCE(new.consumed_through_ms,0)>COALESCE(old.consumed_through_ms,0)
                BEGIN
                  UPDATE diarization_progress SET pass_failures=0 WHERE segment_id=new.segment_id;
                END;
                """)
        }
        // SPK4: counting transient errors (models, memory, the app leaving the foreground) against a segment can exhaust
        // retries for good audio. Only a segment's own audio counts now. Give skipped segments from the last three days
        // their retries back once, leaving progress (`through_ms`) and recaps unchanged.
        migrator.registerMigration("spk4-diarization-failures-reset") { db in
            try db.execute(sql: """
                UPDATE diarization_progress SET failures=0
                WHERE failures>=3 AND EXISTS(
                  SELECT 1 FROM segment s WHERE s.id=diarization_progress.segment_id
                    AND s.start_time>=CAST(strftime('%s','now') AS REAL)-3*24*60*60
                )
                """)
        }
        migrator.registerMigration("ctf1-cloud-failure-detail") { db in
            try db.execute(sql: """
                ALTER TABLE transcription_attempt ADD COLUMN http_status INTEGER;
                ALTER TABLE transcription_attempt ADD COLUMN error_kind TEXT;
                ALTER TABLE transcription_attempt ADD COLUMN error_message TEXT;
                """)
        }
        // SPK5: keep the conversation span as it was when each first-recap job was queued. A model
        // split keeps the left conversation's identity and shortens its live row, so the job cannot
        // use that mutable row to establish whether a later part covers the same audio.
        migrator.registerMigration("spk5-speaker-hold-job-span") { db in
            try db.execute(sql: """
                CREATE TABLE speaker_hold_job_span (
                  job_id INTEGER PRIMARY KEY REFERENCES job(id) ON DELETE CASCADE,
                  start_time INTEGER NOT NULL, end_time INTEGER NOT NULL);
                INSERT INTO speaker_hold_job_span(job_id,start_time,end_time)
                  SELECT j.id,c.start_time,c.end_time
                    FROM job j JOIN conversation c ON c.id=CAST(j.target AS INTEGER)
                   WHERE j.kind='extract' AND c.import_id IS NULL
                     AND NOT EXISTS(
                       SELECT 1 FROM job newer
                        WHERE newer.kind='extract' AND newer.target=j.target
                          AND (newer.created_at>j.created_at
                            OR (newer.created_at=j.created_at AND newer.id>j.id))
                     );
                """)
        }
        // COR1: exact owner transcript corrections survive Restore and carry their own Mirror sequence.
        // Nothing holds a foreign key to `transcript_chunk` (chunks are deleted and inserted again
        // freely); a trigger removes a line's corrections, with their copied words, when the line goes.
        migrator.registerMigration("cor1-transcript-corrections") { db in
            let ownerSQL = try String.fetchOne(db, sql: "SELECT sql FROM sqlite_master WHERE type='table' AND name='owner_action'")!
            let ownerTriggers = try String.fetchAll(db, sql: "SELECT sql FROM sqlite_master WHERE type='trigger' AND tbl_name='owner_action' AND sql IS NOT NULL ORDER BY name")
            let ownerBody = String(ownerSQL[ownerSQL.firstIndex(of: "(")!...])
                .replacingOccurrences(of: "'voice-sample-delete'))", with: "'voice-sample-delete','transcript-correction'))")
            guard ownerBody.contains("'transcript-correction'") else { throw DatabaseError(resultCode: .SQLITE_ERROR, message: "owner_action_kind") }
            try db.execute(sql: "CREATE TABLE cor1_owner_action " + ownerBody)
            try db.execute(sql: "INSERT INTO cor1_owner_action SELECT * FROM owner_action; DROP TABLE owner_action; ALTER TABLE cor1_owner_action RENAME TO owner_action")
            for trigger in ownerTriggers { try db.execute(sql: trigger) }
            try db.execute(sql: """
                CREATE TABLE transcript_correction (
                    id INTEGER PRIMARY KEY,
                    conversation_id INTEGER NOT NULL REFERENCES conversation(id) ON DELETE CASCADE,
                    chunk_id INTEGER NOT NULL,
                    original_text TEXT NOT NULL,
                    corrected_text TEXT NOT NULL,
                    original_words TEXT,
                    corrected_words TEXT,
                    original_owner_edited INTEGER NOT NULL,
                    old_words TEXT NOT NULL,
                    new_words TEXT NOT NULL,
                    range_start INTEGER NOT NULL,
                    range_length INTEGER NOT NULL,
                    scope TEXT NOT NULL CHECK(scope IN ('line','conversation')),
                    created_at INTEGER NOT NULL
                );
                CREATE INDEX transcript_correction_chunk ON transcript_correction(chunk_id, id DESC);
                CREATE TRIGGER transcript_correction_seq_i AFTER INSERT ON transcript_correction BEGIN UPDATE change_seq SET value=value+1 WHERE id=1; END;
                CREATE TRIGGER transcript_correction_seq_u AFTER UPDATE ON transcript_correction BEGIN UPDATE change_seq SET value=value+1 WHERE id=1; END;
                CREATE TRIGGER transcript_correction_seq_d AFTER DELETE ON transcript_correction BEGIN UPDATE change_seq SET value=value+1 WHERE id=1; END;
                CREATE TRIGGER transcript_chunk_correction_delete AFTER DELETE ON transcript_chunk BEGIN
                    DELETE FROM transcript_correction WHERE chunk_id=old.id;
                END;
                """)
        }
        // RN1: a rename saves the recap as it was ("Before renaming" in Versions) under source 'Rename',
        // which RV3's CHECK did not allow, so every rename (and its journal replay) failed. SQLite cannot
        // widen a CHECK in place: the table is rebuilt from its live SQL (CTXI2's photo_ids and any later
        // column come along), every row is copied, and its indexes and change_seq triggers are made again.
        migrator.registerMigration("rn1-recap-version-rename", foreignKeyChecks: .deferred) { try Self.migrateRecapVersionRename($0) }
        // Cloud stage 1 (track 1.6): the phone's Recap server bookkeeping and its forget outbox (ServerProcessingSchema).
        migrator.registerMigration(ServerProcessingSchema.migration) { try ServerProcessingSchema.migrate($0) }
        migrator.registerMigration(ServerProcessingSchema.enrollmentForgetMigration) { try ServerProcessingSchema.migrateEnrollmentForget($0) }
        migrator.registerMigration(HostedAudioMigration.migration, foreignKeyChecks: .immediate) { try HostedAudioMigration.migrate($0) }
        migrator.registerMigration(HostedAudioMigration.uploadConflictMigration, foreignKeyChecks: .immediate) {
            try HostedAudioMigration.migrateUploadConflicts($0)
        }
        // LCL2: per recording segment, that Cloud could not be reached for some of its audio, so this iPhone
        // wrote it and Cloud gets it once it can be reached (OfflineCloudRetry). Phone-local bookkeeping:
        // a new empty table, no existing row is read or changed; it cascades with its segment.
        migrator.registerMigration("lcl2-cloud-retry-after-offline") { try OfflineCloudRetry.migrate($0) }
        // VF1 ("names later"): the gist and item texts a recap wrote with "someone" for a voice not identified yet, as
        // templates, so the names fill in when the voices are matched. Additive and phone-local; derived from the recap.
        migrator.registerMigration("vf1-voice-fill") { try VoiceFill.migrate($0) }
        migrator.registerMigration("rule2-backed-up-rules") { db in
            try db.execute(sql: """
                CREATE TABLE rule (
                  id TEXT PRIMARY KEY, position INTEGER NOT NULL UNIQUE, enabled INTEGER NOT NULL, body BLOB NOT NULL,
                  created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL);
                CREATE TRIGGER rule_seq_i AFTER INSERT ON rule BEGIN UPDATE change_seq SET value=value+1 WHERE id=1; END;
                CREATE TRIGGER rule_seq_u AFTER UPDATE ON rule BEGIN UPDATE change_seq SET value=value+1 WHERE id=1; END;
                CREATE TRIGGER rule_seq_d AFTER DELETE ON rule BEGIN UPDATE change_seq SET value=value+1 WHERE id=1; END;
                CREATE TABLE rule_store_state (id INTEGER PRIMARY KEY CHECK(id=1), defaults_copied INTEGER NOT NULL);
                INSERT INTO rule_store_state(id,defaults_copied) VALUES(1,0);
                """)
        }
        // Databases which already ran rule2 copied defaults (or intentionally deleted their last rule). Older
        // snapshots run the amended rule2 migration above and retain 0, so their still-preserved defaults can refill it.
        migrator.registerMigration("rule3-durable-defaults-marker") { db in
            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS rule_store_state
                  (id INTEGER PRIMARY KEY CHECK(id=1), defaults_copied INTEGER NOT NULL);
                INSERT OR IGNORE INTO rule_store_state(id,defaults_copied) VALUES(1,1);
                """)
        }
        // Organize part 1: colour tags. Owner input like folders, so it travels in snapshots
        // (`colorTagTables`) and cascades with its conversation or folder. A folder's colour membership is derived from
        // these rows at read time (`CollectionsStore.membershipSQL`); nothing copies it into collection_item.
        migrator.registerMigration("org2-color-tags") { db in
            try Self.migrateColorTags(db)
            // This branch also adds Ask's Files-library route; refresh the action constraint for upgraded databases.
            try AskScreenRouteStore.migrate(db)
        }
        // PERF1: per-job `job_input` lookups and deletes, including ON DELETE CASCADE from `job`, need an index on `job_id`
        // to avoid repeated table scans. Additive: one index, no row or column changes.
        migrator.registerMigration("perf1-job-input-job-index") { db in
            try db.execute(sql: "CREATE INDEX IF NOT EXISTS job_input_job ON job_input(job_id)")
        }
        // IMP1: the owner's own importance mark on a conversation, "matters" or "noise" (shown as
        // "Not Important"). Owner input like a bookmark override: it travels with the conversation row, wins over the
        // recap's own signal on Today, and its marks are the examples and answer key for how new recaps rate signal.
        migrator.registerMigration("imp1-owner-importance") { db in
            try db.execute(sql: "ALTER TABLE conversation ADD COLUMN owner_signal TEXT CHECK(owner_signal IS NULL OR owner_signal IN ('matters','noise'))")
        }
        // PPH1: a photo for a person or pet (`PersonPhotos`). Owner input: in the account snapshot with
        // change_seq triggers, cascades with its person, never in the mirror.
        migrator.registerMigration("pph1-person-photos") { try PersonPhotos.migrate($0) }
        migrator.registerMigration("calu2-calendar-place-and-all-day") { db in
            // CALU2: the linked event's place and the day's all-day
            // entries (birthdays, holidays) as recap context. All-day entries get their own table so conversation
            // boundaries, linking and Unlink never see them. Both are local copies of the device calendar, re-read on refresh.
            try db.execute(sql: """
                ALTER TABLE calendar_event ADD COLUMN location TEXT;
                CREATE TABLE calendar_all_day(
                  id INTEGER PRIMARY KEY AUTOINCREMENT,
                  event_id TEXT NOT NULL, occurrence INTEGER NOT NULL,
                  title TEXT NOT NULL,
                  start_time INTEGER NOT NULL, end_time INTEGER NOT NULL CHECK(end_time>start_time),
                  UNIQUE(event_id,occurrence));
                CREATE INDEX calendar_all_day_time ON calendar_all_day(start_time,end_time);
                """)
        }
        // ROUT4: a routine can choose the model that writes a conversation's first recap.
        migrator.registerMigration("rout4-routine-recap-model") { try RuleProcessingIntervals.migrateRecapModel($0) }
        // ROUT5: filing routines remember what they filed, once per conversation, for Undo.
        migrator.registerMigration("rout5-routine-filing") { try RoutineFiling.migrate($0) }
        // TGRP1: topics under a few parent groups (`TopicGroups`). Two columns on `thread`, which
        // is already in account snapshots with its change_seq triggers.
        migrator.registerMigration("tgrp1-topic-groups") { try TopicGroups.migrate($0) }
        // TPL4: the default template is the format the one recap is written in, never a second run.
        migrator.registerMigration("tpl4-default-is-the-format") { try RecapTemplates.migrateDefaultIsTheFormat($0) }
        // PRF3: animals a conversation names with no profile yet, offered as pets (`PetSuggestions`).
        migrator.registerMigration("prf3-pet-suggestions") { try PetSuggestions.migrate($0) }
        // REL2: a recap's link taps and views, kept across re-searches (RelatedLinks).
        migrator.registerMigration("rel2-link-taps") { try RelatedLinks.migrateTaps($0) }
        // AUDKEEP1: recordings older than 30 days, and not bookmarked, leave this iPhone once the
        // Recap server holds the same file; `audio_offload` remembers where each was (`AudioKeeping`).
        migrator.registerMigration(AudioKeeping.migration) { try AudioKeeping.migrate($0) }
        // FGT1: hold the paid rewrites queued by a delete for conversations it never touched.
        migrator.registerMigration(ForgetSweepRepair.migration) { try ForgetSweepRepair.holdRunawayRewrites($0) }
        // FGT4: hold unsent rewrites for days before the delete, so other backups are tried first.
        migrator.registerMigration(RecapRecovery.migration) { try RecapRecovery.reholdOlder($0) }
        // FGT5: until the owner settles it, nothing automatic goes out for a conversation or day from before this launch.
        migrator.registerMigration(RecapRecovery.gateMigration) { try RecapRecovery.installGate($0) }
        // FGT6: one more restore pass, matching cards the relaunch regrouped by overlap.
        migrator.registerMigration(RecapRecovery.rematchMigration) { try RecapRecovery.requestRematch($0) }
        // FGT8: identify the correct delete before freezing affected rows and rerunning recovery.
        migrator.registerMigration(RecapRecovery.incidentMigration) { try RecapRecovery.freezeIncident($0) }
        // FGT9: restore the backup's conversation boundaries where a relaunch regrouped adjacent pieces.
        migrator.registerMigration(RecapRecovery.pinMigration) { try RecapRecovery.requestRematch($0) }
        migrator.registerMigration("server-first-recap-handoff") { try ServerFirstRecapHandoff.migrate($0) }
        migrator.registerMigration("server-first-recap-expiry-authentication") { try ServerFirstRecapHandoff.migrateExpiryAndAuthentication($0) }
        migrator.registerMigration("server-first-recap-cancellations") { try ServerFirstRecapCancellation.migrate($0) }
        migrator.registerMigration("server-first-recap-provider-refusal") { db in
            try db.execute(sql: "ALTER TABLE job_attempt ADD COLUMN server_refused INTEGER NOT NULL DEFAULT 0")
        }
        migrator.registerMigration("server-first-recap-batch") { try ServerFirstRecapBatch.migrate($0) }
        migrator.registerMigration("server-first-recap-batch-origin") { db in
            try db.execute(sql: "ALTER TABLE batch_submission ADD COLUMN server_created INTEGER NOT NULL DEFAULT 0")
        }
        migrator.registerMigration("server-first-recap-seal-intent") { db in
            try db.execute(sql: "ALTER TABLE batch_submission ADD COLUMN server_context BLOB")
            for table in ["server_first_recap_handoff", "server_first_recap_batch"] {
                try db.execute(sql: "ALTER TABLE \(table) ADD COLUMN seal_started INTEGER NOT NULL DEFAULT 0")
                // Draft builds could have committed a remote seal before this marker existed.
                try db.execute(sql: "UPDATE \(table) SET seal_started=1")
            }
        }
        migrator.registerMigration("server-first-recap-routine-window") { try RoutineFiling.migrateServerRecapWindow($0) }
        // GEM1 added the Gemini adapter but its completed runs still hit the old provider check.
        migrator.registerMigration("gem1-google-runs", foreignKeyChecks: .deferred) { db in
            let objects = try String.fetchAll(db, sql: "SELECT sql FROM sqlite_master WHERE tbl_name='run' AND type IN ('index','trigger') AND sql IS NOT NULL ORDER BY type,name")
            guard let sql = try String.fetchOne(db, sql: "SELECT sql FROM sqlite_master WHERE type='table' AND name='run'"),
                  let open = sql.firstIndex(of: "(") else { throw DatabaseError(message: "gem1: run table definition not found") }
            guard !sql.contains("'google'") else { return }
            let expanded = ("CREATE TABLE gem1_run" + sql[open...])
                .replacingOccurrences(of: "'openai',", with: "'openai','google',")
            guard expanded.contains("'google'") else { throw DatabaseError(message: "gem1: run provider constraint not found") }
            try db.execute(sql: expanded)
            try db.execute(sql: "INSERT INTO gem1_run SELECT * FROM run; DROP TABLE run; ALTER TABLE gem1_run RENAME TO run")
            for object in objects { try db.execute(sql: object) }
        }
        // Late-audio recaps that failed as "unconfirmed" before any send get queued again once.
        migrator.registerMigration("server-first-recap-late-audio-repair") { try ServerFirstRecapPolicy.repairDeliveredPurchaseFences($0) }
        // Track whether an attempt may be a server purchase. Older rows stay NULL (route unknown, so they still
        // fence) until the server proves it never bought that conversation's recap (`ServerFirstRecapPolicy`).
        migrator.registerMigration("first-recap-attempt-route") { db in
            try db.execute(sql: "ALTER TABLE job_attempt ADD COLUMN server_purchase INTEGER CHECK (server_purchase IN (0,1))")
        }
        // SCAN1: triggers mark the days and weeks a write changed, so the rollup scan reads only those.
        migrator.registerMigration(RollupTouch.migration) { try RollupTouch.migrate($0) }
        // Footnote voices: which person each voice named in Footnote belongs to (`FootnotePeople`).
        migrator.registerMigration(FootnotePeople.migration) { try FootnotePeople.migrate($0) }
        // Audit F6: an assistant (Grok, Siri) keeps its voice but stays out of Today and the people list.
        migrator.registerMigration(ProfileStore.assistantMigration) { db in
            try db.execute(sql: "ALTER TABLE person ADD COLUMN assistant INTEGER NOT NULL DEFAULT 0 CHECK(assistant IN (0,1))")
        }
        // Give a server reply cut short at the output limit its doubled-cap retry once if it failed as "unconfirmed".
        migrator.registerMigration("server-first-recap-incomplete-repair") { db in
            try ServerFirstRecapPolicy.repairIncompleteServerReplies(db, now: Int64(Date().timeIntervalSince1970 * 1000))
        }
        migrator.registerMigration("connector-recording-evidence") { db in
            // Older receipts lack provenance. Preserve their activity text,
            // and leave ordinary in-app Forget and its recovery unchanged.
            try db.execute(sql: """
                ALTER TABLE claude_feed_application ADD COLUMN import_title_supplied INTEGER NOT NULL DEFAULT 0
                    CHECK(import_title_supplied IN (0,1));
                ALTER TABLE forgotten_range ADD COLUMN connector_source_sha256 TEXT;
                ALTER TABLE forgotten_range ADD COLUMN connector_rewrite_sha256 TEXT;
                """)
        }
        migrator.registerMigration("pendant-rest-tail") { db in
            try db.execute(sql: "ALTER TABLE pendant_backlog ADD COLUMN rest_until INTEGER")
        }
        // An additive mark for Ask answers written by Recap Cloud: engine stays 'cloud' so existing rows and the
        // table's CHECK constraint are untouched, and older libraries keep hosted = 0.
        migrator.registerMigration("hosted-ask-exchanges", foreignKeyChecks: .immediate) { db in
            try db.execute(sql: "ALTER TABLE ask_exchange ADD COLUMN hosted INTEGER NOT NULL DEFAULT 0")
        }
        // Keep foreign keys on for each repair, without rechecking unrelated historical damage at commit.
        migrator.registerMigration(CustodyRecordingIdentity.migration, foreignKeyChecks: .immediate) {
            try CustodyRecordingIdentity.migrate($0)
        }
        // Keep personal-model runs distinct from Apple, paid, and hosted work. Extend the run
        // provider constraint the way GPT1 and GEM1 did, without changing any row or reference.
        // GRDB's .deferred mode would run a global foreign_key_check for this rebuild and abort on
        // unrelated legacy damage (for example an orphan audio_offload row). Call this only after
        // every earlier migration is registered: GRDB keeps those modes, and only migrations
        // registered after this line become unchecked. Replace this migration's check with a
        // before/after comparison that tolerates existing violations but still throws on any new
        // one. The Ask migration below remains explicitly .immediate.
        migrator = migrator.disablingDeferredForeignKeyChecks()
        migrator.registerMigration("own-model-run-provider") { db in
            let objects = try String.fetchAll(db, sql: "SELECT sql FROM sqlite_master WHERE tbl_name='run' AND type IN ('index','trigger') AND sql IS NOT NULL ORDER BY type,name")
            guard let sql = try String.fetchOne(db, sql: "SELECT sql FROM sqlite_master WHERE type='table' AND name='run'"),
                  let open = sql.firstIndex(of: "(") else { throw DatabaseError(message: "Own model: run table definition not found") }
            guard !sql.contains("'own_model'") else { return }
            let existingViolations = try Self.foreignKeyViolations(db)
            let expanded = ("CREATE TABLE own_model_run" + sql[open...])
                .replacingOccurrences(of: "'google',", with: "'google','own_model',")
            guard expanded.contains("'own_model'") else { throw DatabaseError(message: "Own model: run provider constraint not found") }
            try db.execute(sql: expanded)
            try db.execute(sql: "INSERT INTO own_model_run SELECT * FROM run; DROP TABLE run; ALTER TABLE own_model_run RENAME TO run")
            for object in objects { try db.execute(sql: object) }
            try Self.checkNoNewForeignKeyViolations(db, since: existingViolations)
        }
        // Like hosted, a personal destination is marked separately; engine remains 'cloud'.
        // The UUID identifies a configuration, never an address, model name or credential.
        migrator.registerMigration("own-model-ask-exchanges", foreignKeyChecks: .immediate) { db in
            try db.execute(sql: "ALTER TABLE ask_exchange ADD COLUMN own_model_selection TEXT")
        }
        migrator.registerMigration("ask-forget-marks") { db in
            try db.execute(sql: """
                ALTER TABLE ask_exchange ADD COLUMN forget_pending TEXT;
                ALTER TABLE made_item ADD COLUMN forget_pending TEXT;
                """)
        }
        migrator.registerMigration("ask-file-input-snapshots") { db in
            try db.execute(sql: "ALTER TABLE made_item ADD COLUMN inputs_recorded INTEGER NOT NULL DEFAULT 0 CHECK(inputs_recorded IN (0,1))")
        }
        if let migration { try migrator.migrate(opened, upTo: migration) } else { try migrator.migrate(opened) }
        // R38 (P10): before anything else touches the database. Never fails the open.
        openReport = Self.overwriteDeletedText(opened)
        registerForDeleteCheckpoints()
        mirrorChanges.resume(in: opened)
    }
    /// Protect the main file before WAL setup, then explicitly normalize existing
    /// WAL/SHM files after pool creation and on every connection/open.
    private static func protectDatabaseFiles(path: String) throws {
        guard path != ":memory:" else { return }
        #if os(iOS)
        for suffix in ["", "-wal", "-shm"] where FileManager.default.fileExists(atPath: path + suffix) {
            try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                                                 ofItemAtPath: path + suffix)
        }
        #endif
    }

    /// A self-contained consistent snapshot, including committed pages still only in WAL.
    /// The destination is closed before callers compress or move its single main file.
    func backup(to url: URL) throws {
        var config = Configuration()
        config.prepareDatabase { try $0.execute(sql: "PRAGMA secure_delete = ON") }
        let copy = try DatabaseQueue(path: url.path, configuration: config)
        defer { try? copy.close() }
        try queue.backup(to: copy)
        try copy.writeWithoutTransaction { db in
            guard try String.fetchOne(db, sql: "PRAGMA journal_mode = DELETE") == "delete" else {
                throw DatabaseError(resultCode: .SQLITE_ERROR, message: "snapshot_journal_mode")
            }
        }
        try Self.protectDatabaseFiles(path: url.path)
        try copy.close()
        // SQLite can leave an unused SHM file after switching the copied WAL header
        // back to DELETE. The destination is now closed and has no WAL dependency.
        let shm = URL(fileURLWithPath: url.path + "-shm")
        if FileManager.default.fileExists(atPath: shm.path) { try FileManager.default.removeItem(at: shm) }
    }

    /// RN1: widens `recap_version.source` to allow 'Rename' (see the migration). Rows, indexes and triggers are kept.
    static func migrateRecapVersionRename(_ db: Database) throws {
        guard let tableSQL = try String.fetchOne(db, sql: "SELECT sql FROM sqlite_master WHERE type='table' AND name='recap_version'") else {
            throw DatabaseError(resultCode: .SQLITE_ERROR, message: "recap_version_missing")
        }
        // Already widened (a store whose CHECK allows 'Rename'): nothing to rebuild, as GPT1 does for 'openai'.
        guard !tableSQL.contains("'Rename'") else { return }
        let old = "'Restore','Regroup')"
        guard tableSQL.contains(old), let open = tableSQL.firstIndex(of: "(") else {
            throw DatabaseError(resultCode: .SQLITE_ERROR, message: "recap_version_source")
        }
        let body = String(tableSQL[open...]).replacingOccurrences(of: old, with: "'Restore','Regroup','Rename')")
        let extras = try String.fetchAll(db, sql: """
            SELECT sql FROM sqlite_master WHERE tbl_name='recap_version' AND type IN ('index','trigger') AND sql IS NOT NULL
            ORDER BY type,name
            """)
        let before = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM recap_version") ?? 0
        try db.execute(sql: "CREATE TABLE rn1_recap_version " + body)
        try db.execute(sql: "INSERT INTO rn1_recap_version SELECT * FROM recap_version; DROP TABLE recap_version; ALTER TABLE rn1_recap_version RENAME TO recap_version")
        for sql in extras { try db.execute(sql: sql) }
        guard try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM recap_version") == before else {
            throw DatabaseError(resultCode: .SQLITE_ERROR, message: "recap_version_rows")
        }
    }

    /// `org2-color-tags`: the owner's names for the seven colours (only renamed ones have a row), each conversation's
    /// colours, and each folder's one colour. Fixed colour list, checked by SQLite.
    static func migrateColorTags(_ db: Database) throws {
        let colors = ColorTag.sqlList
        try db.execute(sql: """
            CREATE TABLE color_tag_name (
                color TEXT PRIMARY KEY CHECK(color IN (\(colors))), name TEXT NOT NULL);
            CREATE TABLE conversation_color (
                conversation_id INTEGER NOT NULL REFERENCES conversation(id) ON DELETE CASCADE,
                color TEXT NOT NULL CHECK(color IN (\(colors))),
                added_at INTEGER NOT NULL, PRIMARY KEY(conversation_id,color));
            CREATE INDEX conversation_color_color ON conversation_color(color);
            CREATE TABLE collection_color (
                collection_id INTEGER PRIMARY KEY REFERENCES collection(id) ON DELETE CASCADE,
                color TEXT NOT NULL CHECK(color IN (\(colors))));
            CREATE INDEX collection_color_color ON collection_color(color);
            """)
        for table in colorTagTables.sorted() {
            for (suffix, action) in [("i", "INSERT"), ("u", "UPDATE"), ("d", "DELETE")] {
                try db.execute(sql: "CREATE TRIGGER \(table)_seq_\(suffix) AFTER \(action) ON \(table) BEGIN UPDATE change_seq SET value=value+1 WHERE id=1; END")
            }
        }
    }

    /// SIRI273: `ask_action.applied_at`, the epoch milliseconds when a card was applied. A card is
    /// proposed before the owner confirms it, so rowid orders proposals and the exchange's `asked_at`
    /// dates the question; neither says which change was made last. Triggers stamp the time on every
    /// write path at once: a row inserted already applied, or a proposed row the owner applies (to
    /// added, running or failed). Rebuilds of ask_action copy its live SQL, so the column and the
    /// triggers survive them. Rows from before this migration take their exchange's time.
    static func migrateAskActionAppliedAt(_ db: Database) throws {
        let now = "CAST(ROUND((julianday('now')-2440587.5)*86400000) AS INTEGER)"
        try db.execute(sql: """
            ALTER TABLE ask_action ADD COLUMN applied_at INTEGER;
            UPDATE ask_action SET applied_at=(SELECT asked_at FROM ask_exchange WHERE id=ask_action.exchange_id)
              WHERE state IN ('added','running','failed','undone');
            CREATE TRIGGER ask_action_applied_i AFTER INSERT ON ask_action
              WHEN NEW.state IN ('added','running','failed') AND NEW.applied_at IS NULL
              BEGIN UPDATE ask_action SET applied_at=\(now) WHERE uid=NEW.uid; END;
            CREATE TRIGGER ask_action_applied_u AFTER UPDATE OF state ON ask_action
              WHEN OLD.state='proposed' AND NEW.state IN ('added','running','failed')
              BEGIN UPDATE ask_action SET applied_at=\(now) WHERE uid=NEW.uid; END;
            """)
    }

    /// `ask-provenance`'s backfill (R140, F2 fix 6): fail closed for what is already here. An item restored before the
    /// migration has no provenance, so every built job that may have read it is unknown. Run once, by the migration;
    /// a static function only so a test can run it over a store set back to how an earlier build left it.
    static func backfillAskProvenance(_ db: Database) throws {
        try db.execute(sql: """
            -- Fail closed for what is already here: an item restored before this migration has no provenance, so
            -- every extraction of a conversation that holds one as KEEP or DROPPED may have read it.
            UPDATE job SET inputs_unknown=1 WHERE kind='extract' AND EXISTS(
              SELECT 1 FROM item i JOIN run r ON r.id=i.run_id
              WHERE r.kind='journal_replay' AND i.owner_state IN ('confirmed','edited','dropped')
                AND CAST(i.conversation_id AS TEXT)=job.target)
              AND EXISTS(SELECT 1 FROM job_input ji WHERE ji.job_id=job.id);
            -- Fix 6: a built day or week rollup reads every item of its days (the extraction of a device-extracted
            -- conversation has no job to mark), so it may have read one too. Marked where its recorded inputs
            -- touch such a conversation's span or one of the item's cited lines; the day and week keys below
            -- catch what the spans cannot show (a conversation whose span moved since the rollup was built).
            UPDATE job SET inputs_unknown=1 WHERE kind IN ('day','week') AND EXISTS(
              SELECT 1 FROM job_input ji, item i JOIN run r ON r.id=i.run_id JOIN conversation c ON c.id=i.conversation_id
              WHERE ji.job_id=job.id AND ji.start_time IS NOT NULL
                AND r.kind='journal_replay' AND i.owner_state IN ('confirmed','edited','dropped')
                AND ((ji.start_time<=c.end_time AND ji.end_time>=c.start_time)
                  OR EXISTS(SELECT 1 FROM item_source s WHERE s.item_id=i.id AND ji.start_time<=s.end_time AND ji.end_time>=s.start_time)));
            """)
        // The calendar keys of every day holding such an item, and of its ISO week (a date's ISO week does not
        // depend on the zone, so GMT stands for the store's). A day key that does not parse marks every built
        // rollup: what it was read by cannot be reconstructed.
        let days = try String.fetchAll(db, sql: """
            SELECT DISTINCT c.day FROM item i JOIN run r ON r.id=i.run_id JOIN conversation c ON c.id=i.conversation_id
            WHERE r.kind='journal_replay' AND i.owner_state IN ('confirmed','edited','dropped')
            """)
        var keys = Set<String>()
        var unparsed = false
        for day in days {
            guard let week = RollupScopes.week(ofDay: day, timeZone: TimeZone(secondsFromGMT: 0)!) else { unparsed = true; continue }
            keys.insert(day); keys.insert(week)
        }
        let built = "kind IN ('day','week') AND EXISTS(SELECT 1 FROM job_input ji WHERE ji.job_id=job.id)"
        if unparsed {
            try db.execute(sql: "UPDATE job SET inputs_unknown=1 WHERE \(built)")
        } else {
            for key in keys.sorted() {
                try db.execute(sql: "UPDATE job SET inputs_unknown=1 WHERE target=? AND \(built)", arguments: [key])
            }
        }
    }
    /// Ask threads, exchanges, made items and their ledger (ask-and-files.md, Data model).
    /// Creates tables and indexes only; `owner_action` already allows `made-rename` and `made-delete`.
    private static func migrateAsk(_ db: Database) throws {
        try db.execute(sql: """
            -- Every time column is INTEGER wall-clock milliseconds (R10). Sources are time anchors with no
            -- link to transcript_chunk (R1). "thread" in an Ask table name means an Ask thread; columns that
            -- point at processing's `thread` table (topics) are named `topic`.
            -- R130 (a): every Ask row a late response or a stale screen can write to has an id that is never
            -- reused (AUTOINCREMENT), and an exchange also has a uid that a late write must match.
            CREATE TABLE ask_thread (id INTEGER PRIMARY KEY AUTOINCREMENT,
              title TEXT NOT NULL DEFAULT '',                                   -- its first exchange's question, cut to 80 chars; forget retitles it or deletes the thread (R51 c)
              created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL);
            CREATE TABLE ask_exchange (id INTEGER PRIMARY KEY AUTOINCREMENT,
              uid TEXT NOT NULL UNIQUE,                                         -- random UUID; a late response must match it (R130 a)
              thread_id INTEGER NOT NULL REFERENCES ask_thread(id),
              scope_kind TEXT NOT NULL CHECK(scope_kind IN ('everything','conversation','topic','person')),
              scope_start INTEGER, scope_end INTEGER,                           -- conversation scope: the conversation's span when the thread was opened from it
              scope_topic_id INTEGER REFERENCES thread(id) ON DELETE SET NULL,  -- topic scope (processing's `thread` table holds topics)
              scope_person_id INTEGER REFERENCES person(id) ON DELETE SET NULL, -- person scope
              scope_label TEXT NOT NULL DEFAULT '',                             -- the chip's text when asked
              question TEXT NOT NULL, answer TEXT NOT NULL DEFAULT '',
              state TEXT NOT NULL DEFAULT 'asking' CHECK(state IN ('asking','answered','failed')),  -- forget deletes an exchange; it is never kept blank (R51 c)
              engine TEXT NOT NULL DEFAULT '' CHECK(engine IN ('','cloud','device')),
              sent_lines INTEGER NOT NULL DEFAULT 0,                            -- lines and items sent, shown under the answer
              asked_at INTEGER NOT NULL, answered_at INTEGER,
              CHECK((scope_kind = 'conversation') = (scope_start IS NOT NULL AND scope_end IS NOT NULL)));
            CREATE TABLE ask_exchange_source (exchange_id INTEGER NOT NULL REFERENCES ask_exchange(id) ON DELETE CASCADE,
              ref TEXT NOT NULL,                                                -- 'a1', 'a2', ... as the answer text cites them
              segment_id INTEGER NOT NULL REFERENCES segment(id),
              start_time INTEGER NOT NULL, end_time INTEGER NOT NULL, quote TEXT NOT NULL,
              PRIMARY KEY(exchange_id, ref));
            CREATE TABLE ask_exchange_input (exchange_id INTEGER NOT NULL REFERENCES ask_exchange(id) ON DELETE CASCADE,  -- R51 (c): what the request carried
              kind TEXT NOT NULL DEFAULT 'context' CHECK(kind IN ('context','question')),  -- 'question': matched by the question's own words before retrieval (R61)
              start_time INTEGER, end_time INTEGER,                             -- a span whose words, title, gist or item texts went in, directly or through derived text (R57 a); wall-clock ms
              person_id INTEGER REFERENCES person(id) ON DELETE CASCADE,        -- or a person whose name went in
              topic_id INTEGER REFERENCES thread(id) ON DELETE CASCADE,         -- or a topic whose title went in
              -- job_input's form: a half span is refused, whatever else the row names.
              CHECK(((start_time IS NULL) = (end_time IS NULL)) AND ((start_time IS NOT NULL) + (person_id IS NOT NULL) + (topic_id IS NOT NULL) = 1)));
            CREATE TABLE made_item (id INTEGER PRIMARY KEY AUTOINCREMENT,
              uid TEXT NOT NULL UNIQUE,                                         -- random UUID; the journal's name for it
              kind TEXT NOT NULL CHECK(kind IN ('document','sheet','chart','diagram')),
              title TEXT NOT NULL,
              spec TEXT NOT NULL,                                               -- JSON, validated, sources rewritten to 'a1'...
              spec_version INTEGER NOT NULL,
              exchange_id INTEGER REFERENCES ask_exchange(id) ON DELETE SET NULL,
              origin_topic_id INTEGER REFERENCES thread(id) ON DELETE SET NULL,   -- the topic scope it was made in, if any
              origin_person_id INTEGER REFERENCES person(id) ON DELETE SET NULL,  -- the person scope it was made in, if any
              created_at INTEGER NOT NULL, renamed_at INTEGER);
            CREATE TABLE made_item_source (made_item_id INTEGER NOT NULL REFERENCES made_item(id) ON DELETE CASCADE,
              ref TEXT NOT NULL,
              segment_id INTEGER NOT NULL REFERENCES segment(id),
              start_time INTEGER NOT NULL, end_time INTEGER NOT NULL, quote TEXT NOT NULL,
              PRIMARY KEY(made_item_id, ref));
            CREATE TABLE made_item_input (made_item_id INTEGER NOT NULL REFERENCES made_item(id) ON DELETE CASCADE,  -- R51 (c): its exchange's inputs, copied
              start_time INTEGER, end_time INTEGER,
              person_id INTEGER REFERENCES person(id) ON DELETE CASCADE,
              topic_id INTEGER REFERENCES thread(id) ON DELETE CASCADE,
              CHECK(((start_time IS NULL) = (end_time IS NULL)) AND ((start_time IS NOT NULL) + (person_id IS NOT NULL) + (topic_id IS NOT NULL) = 1)));
            CREATE TABLE made_purge (path TEXT PRIMARY KEY,                     -- a directory under made/ or tmp/made-share/, deleted after commit
              requested_at INTEGER NOT NULL);
            CREATE TABLE ask_attempt (id INTEGER PRIMARY KEY AUTOINCREMENT,     -- Ask's spend ledger, same columns as job_attempt
              exchange_id INTEGER REFERENCES ask_exchange(id) ON DELETE SET NULL,
              provider TEXT NOT NULL, model TEXT NOT NULL,
              started_at INTEGER NOT NULL, ended_at INTEGER,
              outcome TEXT CHECK(outcome IN ('ok','incomplete','error','unknown')),  -- NULL while in flight
              input_tokens INTEGER, cached_tokens INTEGER, output_tokens INTEGER, reasoning_tokens INTEGER,
              cost_microusd INTEGER,
              cost_source TEXT NOT NULL DEFAULT 'unknown' CHECK(cost_source IN ('provider','price_table','unknown')),
              response_id TEXT);
            CREATE INDEX ask_exchange_thread ON ask_exchange(thread_id, asked_at); CREATE INDEX ask_thread_updated ON ask_thread(updated_at);
            CREATE INDEX ask_exchange_source_time ON ask_exchange_source(segment_id, start_time);
            CREATE INDEX made_item_created ON made_item(created_at); CREATE INDEX made_item_source_time ON made_item_source(segment_id, start_time);
            CREATE INDEX ask_attempt_started ON ask_attempt(started_at);
            CREATE INDEX ask_exchange_input_span ON ask_exchange_input(start_time, end_time); CREATE INDEX made_item_input_span ON made_item_input(start_time, end_time);
            CREATE INDEX ask_exchange_input_person ON ask_exchange_input(person_id); CREATE INDEX ask_exchange_input_topic ON ask_exchange_input(topic_id);
            CREATE INDEX made_item_input_person ON made_item_input(person_id); CREATE INDEX made_item_input_topic ON made_item_input(topic_id);
            -- Reads by owner and the ON DELETE CASCADE / SET NULL actions find children by these columns.
            CREATE INDEX ask_exchange_input_exchange ON ask_exchange_input(exchange_id); CREATE INDEX made_item_input_made ON made_item_input(made_item_id);
            CREATE INDEX ask_attempt_exchange ON ask_attempt(exchange_id); CREATE INDEX made_item_exchange ON made_item(exchange_id);
            CREATE INDEX ask_exchange_scope_topic ON ask_exchange(scope_topic_id); CREATE INDEX ask_exchange_scope_person ON ask_exchange(scope_person_id);
            CREATE INDEX made_item_origin_topic ON made_item(origin_topic_id); CREATE INDEX made_item_origin_person ON made_item(origin_person_id);
            """)
    }
    private static func migrateArchive(_ db: Database) throws {
        try db.execute(sql: """
            -- All archive times are INTEGER wall-clock milliseconds (R10).
            CREATE TABLE profile (
              id INTEGER PRIMARY KEY CHECK (id = 1),
              uid TEXT NOT NULL,
              display_name TEXT NOT NULL, color TEXT NOT NULL, created_at INTEGER NOT NULL,
              archive_endpoint TEXT, archive_bucket TEXT,
              key_id INTEGER NOT NULL DEFAULT 1,
              code_confirmed_at INTEGER, setup_completed_at INTEGER,
              recovery_verified_at INTEGER, spot_check_failed_at INTEGER,
              local_audio_days INTEGER NOT NULL DEFAULT 30,
              upload_on_cellular INTEGER NOT NULL DEFAULT 1
            );
            ALTER TABLE segment ADD COLUMN local_state TEXT NOT NULL DEFAULT 'local'
              CHECK (local_state IN ('local','archived','lost'));
            CREATE TABLE archive_object (
              id INTEGER PRIMARY KEY,
              kind TEXT NOT NULL CHECK (kind IN ('audio','db','journal')),
              segment_id INTEGER UNIQUE REFERENCES segment(id),
              first_action_id INTEGER, last_action_id INTEGER,
              object_key TEXT NOT NULL UNIQUE,
              state TEXT NOT NULL DEFAULT 'pending'
                CHECK (state IN ('pending','staged','uploading','uploaded','verified','failed')),
              plain_size INTEGER, cipher_size INTEGER, cipher_md5 TEXT, cipher_sha256 TEXT,
              key_id INTEGER NOT NULL DEFAULT 1,
              attempts INTEGER NOT NULL DEFAULT 0, next_attempt_at INTEGER,
              last_error TEXT,
              task_id INTEGER, created_at INTEGER NOT NULL, verified_at INTEGER,
              forget_mark INTEGER, spot_failed_at INTEGER,
              CHECK ((kind = 'audio') = (segment_id IS NOT NULL)),
              CHECK ((kind = 'journal') = (first_action_id IS NOT NULL AND last_action_id IS NOT NULL))
            );
            CREATE INDEX archive_object_state ON archive_object(state, next_attempt_at);
            CREATE TABLE archive_delete (
              object_key TEXT PRIMARY KEY, requested_at INTEGER NOT NULL,
              attempts INTEGER NOT NULL DEFAULT 0, last_error TEXT
            );
            -- R107: seed once from pre-archive history; never recompute from deletable rows.
            CREATE TABLE forget_clock (id INTEGER PRIMARY KEY CHECK (id = 1), value INTEGER NOT NULL);
            INSERT INTO forget_clock(id,value)
              SELECT 1, COALESCE((SELECT MAX(id) FROM forgotten_range),0)
                + COALESCE((SELECT SUM(forget_mutations) FROM segment),0);
            """)
    }
    // Exact base schema shipped by 0a0bf9e. The named v1 adds only progress
    // tables and indexes; shipped runtime groups are matched separately below.
    private static let shippedV1SQL = """
                CREATE TABLE segment (
                  id INTEGER PRIMARY KEY, start_time REAL NOT NULL, end_time REAL,
                  audio_path TEXT, codec INTEGER NOT NULL DEFAULT 21
                );
                CREATE TABLE connection_event (
                  id INTEGER PRIMARY KEY, time REAL NOT NULL, kind TEXT NOT NULL,
                  detail TEXT NOT NULL, app_state TEXT NOT NULL
                );
                CREATE TABLE bookmark (
                  id INTEGER PRIMARY KEY, segment_id INTEGER REFERENCES segment(id),
                  time REAL NOT NULL, label TEXT NOT NULL DEFAULT ''
                );
                CREATE TABLE transcript_chunk (
                  id INTEGER PRIMARY KEY, segment_id INTEGER NOT NULL REFERENCES segment(id),
                  start_time REAL NOT NULL, end_time REAL NOT NULL,
                  text TEXT NOT NULL, engine TEXT NOT NULL,
                  CHECK(end_time >= start_time)
                );
                CREATE VIRTUAL TABLE transcript_fts USING fts5(text, content='transcript_chunk', content_rowid='id');
                CREATE TRIGGER transcript_ai AFTER INSERT ON transcript_chunk BEGIN
                  INSERT INTO transcript_fts(rowid,text) VALUES(new.id,new.text);
                END;
                CREATE TRIGGER transcript_ad AFTER DELETE ON transcript_chunk BEGIN
                  INSERT INTO transcript_fts(transcript_fts,rowid,text) VALUES('delete',old.id,old.text);
                END;
                CREATE TRIGGER transcript_au AFTER UPDATE ON transcript_chunk BEGIN
                  INSERT INTO transcript_fts(transcript_fts,rowid,text) VALUES('delete',old.id,old.text);
                  INSERT INTO transcript_fts(rowid,text) VALUES(new.id,new.text);
                END;
                """
    private static let namedV1AdditionsSQL = """
                CREATE TABLE IF NOT EXISTS transcription_progress (
                  segment_id INTEGER PRIMARY KEY REFERENCES segment(id),
                  frame_count INTEGER NOT NULL DEFAULT 0, consumed_file_size INTEGER,
                  sealed INTEGER NOT NULL DEFAULT 0
                );
                CREATE TABLE IF NOT EXISTS transcription_skip_file (audio_path TEXT PRIMARY KEY);
                CREATE INDEX IF NOT EXISTS transcript_chunk_start ON transcript_chunk(start_time);
                CREATE INDEX IF NOT EXISTS segment_start ON segment(start_time,id);
                CREATE UNIQUE INDEX IF NOT EXISTS segment_audio_path ON segment(audio_path);
                CREATE INDEX IF NOT EXISTS transcription_pending ON transcription_progress(segment_id) WHERE sealed=0;
                """
    // Runtime DDL copied verbatim from 0a0bf9e's capture and transcript initializers.
    // Execute it to include SQLite-created autoindexes and ALTER TABLE's stored SQL.
    private static func addShippedCaptureRuntime(in db: Database) throws {
        try db.execute(sql: "CREATE TABLE IF NOT EXISTS capture_progress (device TEXT PRIMARY KEY, next_sequence TEXT NOT NULL)")
        try db.execute(sql: "CREATE TABLE IF NOT EXISTS capture_overflow (device TEXT PRIMARY KEY, dropped TEXT NOT NULL)")
    }
    private static func addShippedTranscriptRuntime(in db: Database) throws {
        try db.execute(sql: "CREATE TABLE IF NOT EXISTS transcription_progress (segment_id INTEGER PRIMARY KEY REFERENCES segment(id), frame_count INTEGER NOT NULL DEFAULT 0, consumed_file_size INTEGER)")
        if try !db.columns(in: "transcription_progress").contains(where: { $0.name == "consumed_file_size" }) {
            try db.execute(sql: "ALTER TABLE transcription_progress ADD COLUMN consumed_file_size INTEGER")
        }
        if try !db.columns(in: "transcription_progress").contains(where: { $0.name == "sealed" }) {
            try db.execute(sql: "ALTER TABLE transcription_progress ADD COLUMN sealed INTEGER NOT NULL DEFAULT 0")
        }
        try db.execute(sql: "CREATE INDEX IF NOT EXISTS transcript_chunk_start ON transcript_chunk(start_time)")
        try db.execute(sql: "CREATE INDEX IF NOT EXISTS segment_start ON segment(start_time,id)")
        try db.execute(sql: "CREATE UNIQUE INDEX IF NOT EXISTS segment_audio_path ON segment(audio_path)")
        try db.execute(sql: "CREATE INDEX IF NOT EXISTS transcription_pending ON transcription_progress(segment_id) WHERE sealed=0")
        try db.execute(sql: "CREATE TABLE IF NOT EXISTS transcription_skip_file (audio_path TEXT PRIMARY KEY)")
    }
    private static func schemaSignature(in db: Database) throws -> [String] {
        // Include tables, checks, FTS shadow tables, indexes and triggers, never
        // row contents. Ignore formatting outside quoted SQL literals only.
        try Row.fetchAll(db, sql: "SELECT type,name,tbl_name,sql FROM sqlite_master WHERE name != 'grdb_migrations' AND tbl_name != 'grdb_migrations' AND name NOT IN ('sqlite_stat1','sqlite_stat4') ORDER BY type,name").map { row in
            let sql: String = row["sql"] ?? ""
            var quote: Character?, normalized = ""
            for character in sql {
                if let active = quote {
                    normalized.append(character)
                    if character == active { quote = nil }
                } else if character == "'" || character == "\"" || character == "`" {
                    quote = character; normalized.append(character)
                } else if !character.isWhitespace { normalized.append(character) }
            }
            let type: String = row["type"], name: String = row["name"], table: String = row["tbl_name"]
            return [type,name,table,normalized].joined(separator: "\u{0}")
        }
    }
    private static func bridgeShippedV1(in database: any DatabaseWriter) throws -> Bool {
        // Only whole runtime groups are allowed, in either previously accepted v1
        // form. Compare the entire schema so unknown, partial or changed DDL fails closed.
        var accepted = Set<[String]>()
        for named in [false,true] {
            for capture in [false,true] {
                for transcript in [false,true] {
                    let reference = try DatabaseQueue()
                    defer { try? reference.close() }
                    try reference.write { db in
                        try db.execute(sql: shippedV1SQL)
                        if named { try db.execute(sql: namedV1AdditionsSQL) }
                        if transcript { try addShippedTranscriptRuntime(in: db) }
                        if capture { try addShippedCaptureRuntime(in: db) }
                    }
                    accepted.insert(try reference.read { try schemaSignature(in: $0) })
                }
            }
        }
        return try database.write { db in
            guard accepted.contains(try schemaSignature(in: db)) else { return false }
            try db.execute(sql: namedV1AdditionsSQL)
            // Keep the historical short marker as well as the three named migrations.
            try db.execute(sql: "INSERT INTO grdb_migrations(identifier) VALUES('v1-capture-and-transcripts')")
            return true
        }
    }
    func record(_ event: CaptureEvent) throws {
        try queue.write { try Self.insert(event, in: $0) }
    }
    /// Enqueue directly on GRDB's writer so diagnostics keep their submission order.
    func enqueueCaptureEvent(_ event: CaptureEvent, onFailure: @escaping (Error) -> Void = { _ in }) {
        queue.asyncWrite({ db in
            let cost = HeatActivity.begin(); defer { HeatActivity.end("capture_log_insert", cost, scheduleFlush: false) }
            try Self.insert(event, in: db)
        }) { _, result in
            if case .failure(let error) = result { DispatchQueue.main.async { onFailure(error) } }
        }
    }
    private static func insert(_ event: CaptureEvent, in db: Database) throws {
        try db.execute(sql: "INSERT INTO connection_event(time,kind,detail,app_state) VALUES(?,?,?,?)",
                       arguments: [Double(event.unixMilliseconds) / 1000, event.kind, event.detail, event.appState])
    }
    func search(_ query: String) throws -> [String] {
        try queue.read { db in
            try String.fetchAll(db, sql: "SELECT text FROM transcript_fts WHERE transcript_fts MATCH ? ORDER BY rank", arguments: [query])
        }
    }
}
final class LocalCaptureSink: CaptureSink {
    private let store: CaptureStore
    private let database: RecapDatabase
    init(store: CaptureStore, database: RecapDatabase) { self.store = store; self.database = database }
    func append(_ frame: CapturedFrame) throws { try store.append(frame) }
    func record(_ event: CaptureEvent) throws { try database.record(event) }
}

// MARK: - R38: deleted text is overwritten in the live database (P10)

extension RecapDatabase {
    /// `PRAGMA wal_checkpoint(TRUNCATE)`'s result row: busy (1 when a reader blocked it), log
    /// pages and checkpointed pages. A rollback-journal database (one `DatabaseQueue`, the default
    /// journal mode) answers `(0, -1, -1)`: the pragma is a harmless no-op there.
    struct Checkpoint: Equatable { let busy: Int; let log: Int; let checkpointed: Int }
    /// What the open found. `ftsSecureDelete` false means search-index entries of deleted rows
    /// may stay in FTS5's shadow tables until merged (the open still succeeds; owner question).
    struct OpenReport: Equatable {
        let sqliteVersion: String
        let ftsSecureDelete: Bool
        let journalMode: String
        let checkpoint: Checkpoint?
    }
    static let ftsSecureDeleteMinimum = [3, 42, 0]

    static func versionAtLeast(_ version: String, _ minimum: [Int]) -> Bool {
        let parts = version.split(separator: ".").map { Int($0) ?? 0 }
        for index in 0..<minimum.count {
            let part = index < parts.count ? parts[index] : 0
            if part != minimum[index] { return part > minimum[index] }
        }
        return true
    }

    /// Runs once per open, after the migrations: the FTS5 `secure-delete` option on
    /// `transcript_fts` (stored in the table, idempotent), then the truncating checkpoint outside
    /// any transaction. `secure_delete = ON` itself is per connection, in `prepareDatabase`.
    fileprivate static func overwriteDeletedText(_ queue: any DatabaseWriter) -> OpenReport {
        let version = (try? queue.read { try String.fetchOne($0, sql: "SELECT sqlite_version()") }) ?? nil
        var accepted = false
        if let version, versionAtLeast(version, ftsSecureDeleteMinimum) {
            accepted = (try? queue.write { db -> Bool in
                try db.execute(sql: "INSERT INTO transcript_fts(transcript_fts, rank) VALUES('secure-delete', 1)")
                return try Int.fetchOne(db, sql: "SELECT v FROM transcript_fts_config WHERE k='secure-delete'") == 1
            }) ?? false
        }
        let mode = (try? queue.read { try String.fetchOne($0, sql: "PRAGMA journal_mode") }) ?? nil
        return OpenReport(sqliteVersion: version ?? "unknown", ftsSecureDelete: accepted, journalMode: mode ?? "unknown",
                          checkpoint: checkpoint(queue))
    }

    /// Decision 12: outside any transaction (SQLite refuses it inside one). Never throws.
    /// In WAL mode any pool reader still mid-read (a screen reload, an observation refetch, the
    /// archive backup) makes TRUNCATE busy, and deleted text stays in -wal until it succeeds. So a
    /// busy result is retried with short sleeps outside the writer (about 1.6 s), and if still busy,
    /// again in the background for about 30 s. The next launch's checkpoint remains the backstop.
    @discardableResult
    func checkpoint() -> Checkpoint? {
        let result = Self.checkpoint(queue)
        if let result, result.busy != 0 { retryCheckpointInBackground() }
        return result
    }

    /// Domain deletes also run inside Ask receipt transactions. Checkpoint only once the
    /// outer transaction commits, on that same connection, without re-entering the writer.
    /// A busy result there hands the retries to the owning database, off the writer.
    static func checkpointAfterCommit(_ db: Database) {
        let connection = ObjectIdentifier(db)
        db.afterNextTransaction { db in
            guard let result = checkpoint(db), result.busy != 0 else { return }
            DeleteCheckpointOwners.owner(of: connection)?.retryCheckpointInBackground(firstWaits: checkpointWaits)
        }
    }

    static let checkpointWaits: [TimeInterval] = [0.025, 0.05, 0.1, 0.2, 0.4, 0.8]
    private static let backgroundCheckpointWaits: [TimeInterval] = [1, 2, 4, 8, 16]

    private func retryCheckpointInBackground(firstWaits: [TimeInterval] = []) {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            for wait in firstWaits + Self.backgroundCheckpointWaits {
                Thread.sleep(forTimeInterval: wait)
                guard let self, let result = Self.checkpoint(self.queue, waits: []) else { return }
                if result.busy == 0 { return }
            }
        }
    }

    fileprivate static func checkpoint(_ queue: any DatabaseWriter, waits: [TimeInterval] = checkpointWaits) -> Checkpoint? {
        var last: Checkpoint?
        for wait in [0] + waits {
            // Sleep outside the writer so app writes are not held up while readers drain.
            if wait > 0 { Thread.sleep(forTimeInterval: wait) }
            guard let result = (try? queue.writeWithoutTransaction { checkpoint($0) }) ?? nil else { return nil }
            last = result
            if result.busy == 0 { return result }
        }
        return last
    }

    private static func checkpoint(_ db: Database) -> Checkpoint? {
        var last: Checkpoint?
        for _ in 0..<4 {
            guard let row = try? Row.fetchOne(db, sql: "PRAGMA wal_checkpoint(TRUNCATE)") else {
                return nil
            }
            last = Checkpoint(busy: row[0], log: row[1], checkpointed: row[2])
            if last?.busy == 0 { return last }
        }
        Logger(subsystem: RecapIdentity.logSubsystem, category: "Storage").error("checkpoint_busy")
        return last
    }
}

/// Maps a pool's writer connection back to its database, so an after-commit checkpoint that
/// found readers can retry outside the writer. Weak: a closed or released database just stops.
private enum DeleteCheckpointOwners {
    private final class Box { weak var database: RecapDatabase?; init(_ database: RecapDatabase) { self.database = database } }
    private static let lock = NSLock()
    private static var owners: [ObjectIdentifier: Box] = [:]
    static func register(_ db: Database, owner: RecapDatabase) {
        lock.lock(); defer { lock.unlock() }
        owners = owners.filter { $0.value.database != nil }
        owners[ObjectIdentifier(db)] = Box(owner)
    }
    static func owner(of connection: ObjectIdentifier) -> RecapDatabase? {
        lock.lock(); defer { lock.unlock() }
        return owners[connection]?.database
    }
}

extension RecapDatabase {
    fileprivate func registerForDeleteCheckpoints() {
        try? queue.writeWithoutTransaction { DeleteCheckpointOwners.register($0, owner: self) }
    }

    /// Typed `PRAGMA foreign_key_check` rows. The main schema currently has no WITHOUT ROWID
    /// tables; if one is added, SQLite reports NULL for its rowid on every row, so this identity
    /// distinguishes it from integer rowids but cannot tell rows of that table apart.
    struct ForeignKeyViolation: Hashable {
        let table: String
        let rowid: DatabaseValue
        let parent: String
        let fkid: Int64
    }

    static func foreignKeyViolations(_ db: Database) throws -> Set<ForeignKeyViolation> {
        Set(try Row.fetchAll(db, sql: "PRAGMA foreign_key_check").map { row in
            ForeignKeyViolation(table: row["table"] as String,
                rowid: row["rowid"] as DatabaseValue,
                parent: row["parent"] as String,
                fkid: row["fkid"] as Int64)
        })
    }

    static func checkNoNewForeignKeyViolations(_ db: Database, since existing: Set<ForeignKeyViolation>) throws {
        let introduced = try foreignKeyViolations(db).subtracting(existing)
        guard introduced.isEmpty else {
            let tables = Set(introduced.map { "\($0.table) -> \($0.parent)" }).sorted().joined(separator: ", ")
            throw DatabaseError(resultCode: .SQLITE_CONSTRAINT,
                message: "Own model: migration introduced foreign key violations: \(tables)")
        }
    }
}
