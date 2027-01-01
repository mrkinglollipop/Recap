import XCTest
import GRDB
@testable import Recap

final class ArchiveSchemaTests: XCTestCase {
    private let migrations = ["v1-capture-and-transcripts", "v2-transcript-provenance", "v2-forget-chosen-bounds", "v3-processing", "v4-archive", "imports", "v5-ask", "capture-pause", "imports-lanes", "ask-provenance", "batch-members", "ask-agent", "ask-attachments", "ask-actions", "accounts-and-stores", "claude-feed", "account-key-proof-k2a", "dz1-speaker-diarization", "conversation-adjustments", "mic1-arrival-sleep-spans", "archive-runtime-a4", "sp1-improve-runs", "claude-feed-edits", "people-topics-edit", "snapshot-schedule-a7", "passkey-prompt-k5", "asr2-upgrade-requests", "bm1-conversation-bookmark-owner-override", "cs2-not-conversation", "topic-summary-pt1c", "spk1-voice-clusters", "tp1-transcription-checkpoint", "cst1-spend-and-topic-inputs", "cla1-claude-provider", "rule1-processing-intervals", "stc1-provider-speaker-hints", "aiq2-word-timings", "nc1-owner-labels", "np1-non-person-voices", "org1-collections", "bnds2-place-context", "calb1-calendar-events", "ctx1-transcription-pass", "askr-recap-actions", "aska1-screen-routes", "aska4-people-actions", "tpla-recap-templates", "aska5-topic-actions", "aska6-local-preferences", "aska7-capture-actions", "aska8-local-imports-files", "aska9-people-deletion", "tplb-rule-templates", "tplc-ask-template", "edt1-owner-corrections", "ppl3-voice-evidence", "tpl2-template-results", "enr1-voice-enrollment", "cel1-cellular-backup-default-on", "nx6-grok-voice-assistant", "tpl3-template-management", "aiq3-ask-edit-kinds", "aiq1-final-recaps", "aiq1-write-once", "aiq1-day-recap-dirty", "enr2-journal-voice-sample-deletes", "ask1-error-detail", "rv1-recap-versions", "map1-places", "gpt1-openai-runs", "ppl4-owner-person-links", "rv2-recap-version-snapshot-seq", "rv3-recap-version-regroup", "rel1-related-links", "ctx2-link-anchors", "prf1-profiles", "prf1-learning-jobs", "ctxi1-person-contact", "ctxi2-photos", "siri273-ask-action-applied-at", "ctxi1-reminders-completion-synced", "loc6-place-business-checked", "ce0-boundary-observation", "ce1-close-timing", "spk4-speaker-hold", "spk4-diarization-failures-reset", "ctf1-cloud-failure-detail", "spk5-speaker-hold-job-span", "cor1-transcript-corrections", "rn1-recap-version-rename", "srv1-server-processing", "srv2-enrollment-forget", "srv3-hosted-audio", "srv4-hosted-upload-conflicts", "lcl2-cloud-retry-after-offline", "vf1-voice-fill", "rule2-backed-up-rules", "rule3-durable-defaults-marker", "org2-color-tags", "perf1-job-input-job-index", "imp1-owner-importance", "pph1-person-photos", "calu2-calendar-place-and-all-day", "rout4-routine-recap-model", "rout5-routine-filing", "tgrp1-topic-groups", "tpl4-default-is-the-format", "prf3-pet-suggestions", "rel2-link-taps", "audkeep1-audio-offload", "fgt1-hold-forget-sweep-rewrites", "fgt4-rehold-older-sweep-rewrites", "fgt5-recovery-gate", "fgt6-rematch-regrouped-recaps", "fgt8-recover-split-recaps", "fgt9-pin-backup-boundaries", "server-first-recap-handoff", "server-first-recap-expiry-authentication", "server-first-recap-cancellations", "server-first-recap-provider-refusal", "server-first-recap-batch", "server-first-recap-batch-origin", "server-first-recap-seal-intent", "server-first-recap-routine-window", "gem1-google-runs", "server-first-recap-late-audio-repair", "first-recap-attempt-route", "scan1-rollup-touch", "fn1-footnote-links", "ast1-person-assistant", "server-first-recap-incomplete-repair", "connector-recording-evidence", "pendant-rest-tail", "hosted-ask-exchanges", "ring-custody-recording-uid", "own-model-run-provider", "own-model-ask-exchanges"]
    private func temporaryPath() throws -> String {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory.appendingPathComponent("fixture.sqlite").path
    }

    func testNamedV1MigratesThroughArchiveKeepingFileUIDTranscriptAndBookmark() throws {
        let path = try temporaryPath(), old = try DatabaseQueue(path: path)
        try old.write { db in
            try db.execute(sql: S2SchemaTests.v1SQL)
            try db.execute(sql: """
                CREATE TABLE grdb_migrations(identifier TEXT NOT NULL PRIMARY KEY);
                INSERT INTO grdb_migrations VALUES('v1-capture-and-transcripts');
                INSERT INTO segment(id,start_time,end_time,audio_path) VALUES
                  (7,100.001,100.041,'audio/100-AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE.opuslog');
                INSERT INTO transcript_chunk(id,segment_id,start_time,end_time,text,engine)
                  VALUES(9,7,100.001,100.041,'preserved archive violet','Apple');
                INSERT INTO bookmark(id,segment_id,time,label) VALUES(3,7,100.021,'kept');
                """)
        }
        let selections = ["SELECT id,start_time,end_time,audio_path,codec FROM segment",
                          "SELECT id,segment_id,start_time,end_time,text,engine FROM transcript_chunk",
                          "SELECT * FROM bookmark"]
        let before = try old.read { db in try selections.map { try Row.fetchAll(db, sql: $0) } }
        try old.close()
        let current = try RecapDatabase(path: path)
        try current.queue.read { db in
            XCTAssertEqual(try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations ORDER BY rowid"), migrations)
            for (query, rows) in zip(selections, before) { XCTAssertEqual(try Row.fetchAll(db, sql: query), rows) }
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT uid FROM segment WHERE id=7"), "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee")
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT local_state FROM segment WHERE id=7"), "local")
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM transcript_chunk WHERE run_id IS NOT NULL AND engine_id IS NOT NULL"), 1)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM transcript_change WHERE kind='added'"), 1)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT value FROM forget_clock"), 0)
        }
        XCTAssertEqual(try current.search("violet"), ["preserved archive violet"])
    }

    func testV3UpgradePreservesEveryPredecessorRowAndUIDAndSeedsClockOnlyOnce() throws {
        let path = try temporaryPath(), old = try DatabaseQueue(path: path)
        try old.write { db in
            try db.execute(sql: S2SchemaTests.v1SQL + ProcessingSchemaTests.v2SQL + Self.chosenBoundsSQL + Self.v3SQL)
            try db.execute(sql: """
                CREATE TABLE grdb_migrations(identifier TEXT NOT NULL PRIMARY KEY);
                INSERT INTO grdb_migrations VALUES('v1-capture-and-transcripts'),('v2-transcript-provenance'),
                  ('v2-forget-chosen-bounds'),('v3-processing');
                INSERT INTO segment(id,start_time,uid,forget_mutations) VALUES(7,100,'stable-uid',4),(8,200,'second-uid',3);
                INSERT INTO forgotten_range(id,segment_id,start_time,end_time,chosen_start,chosen_end,local_audio)
                  VALUES(9,7,100001,100021,100001,100021,'none');
                INSERT INTO conversation(id,start_time,end_time,day) VALUES(5,100001,100021,'2026-11-11');
                INSERT INTO owner_action(uid,kind,at,payload) VALUES('kept-action','forget',100021,'{}');
                """)
        }
        let tables = ["segment", "forgotten_range", "transcript_change", "stt_engine"] + ProcessingSchemaTests.processingTables
        let columns = try old.read { db in try tables.map { try db.columns(in: $0).map(\.name).joined(separator: ",") } }
        let before = try old.read { db in try zip(tables, columns).map { try Row.fetchAll(db, sql: "SELECT \($1) FROM \($0) ORDER BY rowid") } }
        try old.close()
        let current = try RecapDatabase(path: path)
        try current.queue.write { db in
            XCTAssertEqual(try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations ORDER BY rowid"), migrations)
            for (index, table) in tables.enumerated() {
                let predicate = table == "stt_engine" ? " WHERE engine!='text-import'" : ""
                XCTAssertEqual(try Row.fetchAll(db, sql: "SELECT \(columns[index]) FROM \(table)" + predicate + " ORDER BY rowid"), before[index], table)
                if table == "stt_engine" { XCTAssertEqual(try Int.fetchOne(db,sql: "SELECT count(*) FROM stt_engine WHERE engine='text-import' AND model='text' AND quantization='none' AND version='importer 1' AND rank=1000"),1) }
            }
            XCTAssertEqual(try db.columns(in: "segment").map(\.name), columns[0].split(separator: ",").map(String.init) + ["local_state","kind","import_id","custody_legacy_uid"])
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT value FROM forget_clock WHERE id=1"), 16) // MAX(9) + SUM(4,3)
            try db.execute(sql: "DELETE FROM segment WHERE id=8")
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT value FROM forget_clock WHERE id=1"), 16)
            try db.execute(sql: "UPDATE forget_clock SET value=20 WHERE id=1")
        }
        try current.queue.close()
        let reopened = try RecapDatabase(path: path)
        XCTAssertEqual(try reopened.queue.read { try Int.fetchOne($0, sql: "SELECT value FROM forget_clock WHERE id=1") }, 20)
    }

    func testArchiveColumnsDefaultsAndEveryTimeAreIntegerMilliseconds() throws {
        let database = try RecapDatabase(path: ":memory:")
        let columns: [String: [String]] = [
            "profile": ["id", "uid", "display_name", "color", "created_at", "archive_endpoint", "archive_bucket", "key_id", "code_confirmed_at", "setup_completed_at", "recovery_verified_at", "spot_check_failed_at", "local_audio_days", "upload_on_cellular", "account_id", "account_key_id", "audio_store", "icloud_user_hash", "audio_change_token", "late_audio_scan_until", "server_epoch", "writer_lost_at", "wrap_revision", "recode_prompt_at", "events_seen", "snapshot_seq", "snapshot_due_at", "account_key_check", "archive_state_a4", "passkey_prompted_at"],
            "archive_object": ["id", "kind", "segment_id", "first_action_id", "last_action_id", "object_key", "state", "plain_size", "cipher_size", "cipher_md5", "cipher_sha256", "key_id", "attempts", "next_attempt_at", "last_error", "task_id", "created_at", "verified_at", "forget_mark", "spot_failed_at", "store", "transport_id"],
            "archive_delete": ["object_key", "requested_at", "attempts", "last_error", "store"], "forget_clock": ["id", "value"]]
        let times = ["profile": ["created_at", "code_confirmed_at", "setup_completed_at", "recovery_verified_at", "spot_check_failed_at", "passkey_prompted_at"],
                     "archive_object": ["next_attempt_at", "created_at", "verified_at", "spot_failed_at"], "archive_delete": ["requested_at"]]
        let milliseconds: Int64 = 1_700_000_000_123
        try database.queue.write { db in
            for (table, names) in columns {
                XCTAssertEqual(try db.columns(in: table).map(\.name), names, table)
                XCTAssertFalse(try db.foreignKeys(on: table).contains { $0.destinationTable == "transcript_chunk" })
            }
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM profile"), 0)
            try db.execute(sql: "INSERT INTO profile(id,uid,display_name,color,created_at) VALUES(1,?,'Fixture','blue',?)", arguments: [String(repeating: "a", count: 32), milliseconds])
            let profile = try XCTUnwrap(Row.fetchOne(db, sql: "SELECT * FROM profile"))
            XCTAssertEqual(profile["key_id"] as Int, 1)
            XCTAssertEqual(profile["local_audio_days"] as Int, 30)
            XCTAssertEqual(profile["upload_on_cellular"] as Int, 1)
            for name in ["archive_endpoint", "archive_bucket", "code_confirmed_at", "setup_completed_at", "recovery_verified_at", "spot_check_failed_at"] { XCTAssertTrue(profile[name] as DatabaseValue == .null, name) }
            try db.execute(sql: "INSERT INTO archive_object(kind,object_key,created_at) VALUES('db','db/fixture',?)", arguments: [milliseconds])
            let object = try XCTUnwrap(Row.fetchOne(db, sql: "SELECT * FROM archive_object"))
            XCTAssertEqual(object["state"] as String, "pending")
            XCTAssertEqual(object["key_id"] as Int, 1)
            XCTAssertEqual(object["attempts"] as Int, 0)
            for name in ["segment_id", "first_action_id", "last_action_id", "plain_size", "cipher_size", "cipher_md5", "cipher_sha256", "next_attempt_at", "last_error", "task_id", "verified_at", "forget_mark", "spot_failed_at"] { XCTAssertTrue(object[name] as DatabaseValue == .null, name) }
            try db.execute(sql: "INSERT INTO archive_delete(object_key,requested_at) VALUES('db/expired',?)", arguments: [milliseconds])
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT attempts FROM archive_delete"), 0)
            XCTAssertTrue(try Row.fetchOne(db, sql: "SELECT last_error FROM archive_delete")?["last_error"] as DatabaseValue? == .null)
            for (table, names) in times {
                for name in names {
                    XCTAssertEqual(try db.columns(in: table).first { $0.name == name }?.type.uppercased(), "INTEGER", "\(table).\(name)")
                    try db.execute(sql: "UPDATE \(table) SET \(name)=?", arguments: [milliseconds])
                    XCTAssertEqual(try Int64.fetchOne(db, sql: "SELECT \(name) FROM \(table)"), milliseconds)
                    XCTAssertEqual(try String.fetchOne(db, sql: "SELECT typeof(\(name)) FROM \(table)"), "integer")
                }
            }
            let index = try XCTUnwrap(db.indexes(on: "archive_object").first { $0.name == "archive_object_state" })
            XCTAssertEqual(index.columns, ["state", "next_attempt_at"])
        }
    }

    func testArchiveChecksUniqueKeysAndForeignKeysRejectInvalidRows() throws {
        let database = try RecapDatabase(path: ":memory:")
        try database.queue.write { db in
            try db.execute(sql: "INSERT INTO segment(id,start_time) VALUES(7,100),(8,200)")
            try db.execute(sql: "INSERT INTO profile(id,uid,display_name,color,created_at) VALUES(1,'fixture','Fixture','blue',100001)")
            try db.execute(sql: "INSERT INTO archive_object(kind,segment_id,object_key,created_at) VALUES('audio',7,'audio/fixture',100001)")
            try db.execute(sql: "INSERT INTO archive_object(kind,object_key,created_at) VALUES('db','db/fixture',100001),('db','db/second',100001)")
            try db.execute(sql: "INSERT INTO archive_object(kind,first_action_id,last_action_id,object_key,created_at) VALUES('journal',1,2,'journal/fixture',100001)")
            XCTAssertTrue(try db.foreignKeys(on: "archive_object").contains { $0.destinationTable == "segment" && $0.mapping.map(\.origin) == ["segment_id"] })
            for sql in [
                "INSERT INTO profile(id,uid,display_name,color,created_at) VALUES(2,'other','Other','red',1)",
                "INSERT INTO profile(id,uid,display_name,color,created_at) VALUES(1,'other','Other','red',1)",
                "INSERT INTO archive_object(kind,segment_id,object_key,created_at) VALUES('audio',7,'audio/duplicate',1)",
                "INSERT INTO archive_object(kind,segment_id,object_key,created_at) VALUES('audio',999,'audio/missing',1)",
                "INSERT INTO archive_object(kind,object_key,created_at) VALUES('audio','audio/no-segment',1)",
                "INSERT INTO archive_object(kind,segment_id,object_key,created_at) VALUES('db',8,'db/segment',1)",
                "INSERT INTO archive_object(kind,segment_id,first_action_id,last_action_id,object_key,created_at) VALUES('journal',8,1,2,'journal/segment',1)",
                "INSERT INTO archive_object(kind,object_key,created_at) VALUES('journal','journal/no-actions',1)",
                "INSERT INTO archive_object(kind,first_action_id,object_key,created_at) VALUES('journal',1,'journal/half',1)",
                "INSERT INTO archive_object(kind,last_action_id,object_key,created_at) VALUES('journal',2,'journal/other-half',1)",
                "INSERT INTO archive_object(kind,first_action_id,last_action_id,object_key,created_at) VALUES('db',1,2,'db/actions',1)",
                "INSERT INTO archive_object(kind,object_key,created_at) VALUES('unknown','bad/kind',1)",
                "INSERT INTO archive_object(kind,object_key,created_at) VALUES('db','db/fixture',1)",
                "INSERT INTO archive_object(kind,object_key,created_at) VALUES('db','db/no-time',NULL)",
                "UPDATE archive_object SET state='unknown'", "UPDATE archive_object SET state=NULL",
                "UPDATE segment SET local_state='unknown'", "UPDATE segment SET local_state=NULL",
                "INSERT INTO archive_delete(object_key,requested_at) VALUES('db/no-time',NULL)",
                "INSERT INTO forget_clock(id,value) VALUES(2,0)", "UPDATE forget_clock SET value=NULL",
                "DELETE FROM segment WHERE id=7"] {
                XCTAssertThrowsError(try db.execute(sql: sql), sql)
            }
            for state in ["local", "archived", "lost"] { try db.execute(sql: "UPDATE segment SET local_state=?", arguments: [state]) }
            for state in ["pending", "staged", "uploading", "uploaded", "verified", "failed"] { try db.execute(sql: "UPDATE archive_object SET state=?", arguments: [state]) }
        }
    }

    func testForgetClockTracksInsertAndWideningRollsBackAndNeverFallsOnDeletion() throws {
        let database = try RecapDatabase(path: ":memory:")
        let root = URL(fileURLWithPath: try temporaryPath()).deletingLastPathComponent()
        let repository = try TranscriptRepository(database: database, root: root, rewriteAfterCommit: false)
        try database.queue.write { try $0.execute(sql: "INSERT INTO segment(id,start_time) VALUES(7,100)") }
        try database.queue.write { db in
            try repository.forget(segmentID: 7, start: 100001, end: 100021, in: db)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT value FROM forget_clock"), 2)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT forget_mutations FROM segment WHERE id=7"), 1)
            try db.execute(sql: "UPDATE forgotten_range SET end_time=100041 WHERE segment_id=7")
            try TranscriptRepository.signalForget(in: db, segmentID: 7, start: 100001, end: 100041)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT value FROM forget_clock"), 3)
        }
        try database.queue.writeWithoutTransaction { db in
            try db.inTransaction {
                try repository.forget(segmentID: 7, start: 100041, end: 100061, in: db)
                XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT value FROM forget_clock"), 5)
                return .rollback
            }
        }
        try database.queue.write { db in
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT value FROM forget_clock"), 3)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM forgotten_range"), 1)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT forget_mutations FROM segment WHERE id=7"), 2)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM transcript_change WHERE kind='replaced'"), 2)
            try db.execute(sql: "DELETE FROM transcript_change; DELETE FROM forgotten_range; DELETE FROM segment")
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT value FROM forget_clock"), 3)
        }
    }
}

// Frozen predecessor DDL: fixture construction never calls the migration being tested.
private extension ArchiveSchemaTests {
    static let chosenBoundsSQL = """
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
                """
    static let v3SQL = """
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
                """
}
