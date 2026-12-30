import XCTest
import GRDB
@testable import Recap

final class ProcessingSchemaTests: XCTestCase {
    func testGoogleRunMigrationPreservesRowsReferencesIndexesAndTriggers() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        let objects = "SELECT type,name,sql FROM sqlite_master WHERE tbl_name='run' AND type IN ('index','trigger') ORDER BY type,name"
        let queries = ["SELECT * FROM run ORDER BY id", "SELECT * FROM summary ORDER BY id", objects]
        let googleRun = """
            INSERT INTO run(id,kind,target,input_rev,provider,model,prompt_version,schema_version,origin,finished_at)
            VALUES(3,'extract','3',1,'google','gemini-4-hydrogen',2,3,'cloud',30)
            """
        // Both phone builds (TestFlight 20261582 and dev 69cf5ee) end at FGT9.
        // Also cover a database the server-recap branch has already opened.
        for prior in ["fgt9-pin-backup-boundaries", "server-first-recap-routine-window"] {
            let path = directory.appendingPathComponent(prior + ".sqlite").path
            let old = try RecapDatabase(path: path, stopAfter: prior)
            try old.queue.write { db in
                try db.execute(sql: """
                    INSERT INTO run(id,kind,target,input_rev,provider,model,prompt_version,schema_version,origin,finished_at)
                    VALUES(1,'extract','1',1,'openai','gpt-6.2-sol',2,3,'cloud',10),
                          (2,'extract','2',1,'anthropic','claude-opus-5-5',2,3,'cloud',20);
                    INSERT INTO summary(scope,scope_key,body,input_rev,run_id) VALUES('conversation','1','{}',1,1);
                    CREATE INDEX fixture_run_provider ON run(provider);
                    CREATE TABLE fixture_run_inserts(run_id INTEGER NOT NULL);
                    CREATE TRIGGER fixture_run_insert AFTER INSERT ON run BEGIN
                      INSERT INTO fixture_run_inserts VALUES(new.id);
                    END;
                    """)
                XCTAssertThrowsError(try db.execute(sql: googleRun))
            }
            let before = try old.queue.read { db in try queries.map { try Row.fetchAll(db, sql: $0) } }
            try old.queue.close()

            let migrated = try RecapDatabase(path: path)
            try migrated.queue.write { db in
                XCTAssertEqual(try queries.map { try Row.fetchAll(db, sql: $0) }, before, prior)
                XCTAssertEqual(try Row.fetchAll(db, sql: "PRAGMA foreign_key_check"), [], prior)
                XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM fixture_run_inserts"), 0, prior)
                try db.execute(sql: googleRun)
                XCTAssertEqual(try String.fetchOne(db, sql: "SELECT provider FROM run WHERE id=3"), "google", prior)
                XCTAssertEqual(try Int.fetchAll(db, sql: "SELECT run_id FROM fixture_run_inserts"), [3], prior)
            }
            try migrated.queue.close()
        }
    }

    func testOwnerCorrectionMigrationIsAdditiveAndReversibleWithoutLosingTextOrFTS() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("owner-corrections.sqlite").path
        let old = try RecapDatabase(path: path, stopAfter: "tplc-ask-template")
        try old.queue.write { db in
            try db.execute(sql: "INSERT INTO segment(id,start_time) VALUES(1,100)")
            try db.execute(sql: "INSERT INTO transcript_chunk(id,segment_id,start_time,end_time,text,engine) VALUES(1,1,100,102,'Preserved transcript words','fixture')")
            try db.execute(sql: "INSERT INTO run(id,kind,target,input_rev,provider,model,prompt_version,schema_version,origin,finished_at) VALUES(1,'journal_replay','1',0,'journal','Claude',1,1,'journal',0)")
            try db.execute(sql: "INSERT INTO summary(scope,scope_key,body,input_rev,run_id) VALUES('conversation','1','{\"title\":\"Preserved title\",\"gist\":\"Preserved gist\"}',0,1)")
        }
        let queries = ["SELECT id,segment_id,start_time,end_time,text,engine FROM transcript_chunk", "SELECT id,scope,scope_key,body,input_rev,run_id,layout FROM summary"]
        let before = try old.queue.read { db in try queries.map { try Row.fetchAll(db, sql: $0) } }
        try old.queue.close()
        let migrated = try RecapDatabase(path: path)
        try migrated.queue.write { db in
            XCTAssertEqual(try queries.map { try Row.fetchAll(db, sql: $0) }, before)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT owner_edited FROM transcript_chunk"), 0)
            for column in ["title_owner_edited", "gist_owner_edited", "sections_owner_edited"] {
                XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT \(column) FROM summary"), 0)
                try db.execute(sql: "UPDATE summary SET \(column)=1")
                XCTAssertThrowsError(try db.execute(sql: "UPDATE summary SET \(column)=2"))
            }
            try db.execute(sql: "UPDATE transcript_chunk SET owner_edited=1")
            XCTAssertThrowsError(try db.execute(sql: "UPDATE transcript_chunk SET owner_edited=2"))
            // Explicit inverse: content stays intact, including corrected text and full-text search.
            try db.execute(sql: """
                ALTER TABLE transcript_chunk DROP COLUMN owner_edited;
                ALTER TABLE summary DROP COLUMN sections_owner_edited;
                ALTER TABLE summary DROP COLUMN gist_owner_edited;
                ALTER TABLE summary DROP COLUMN title_owner_edited;
                DELETE FROM grdb_migrations WHERE identifier='edt1-owner-corrections';
                """)
            XCTAssertEqual(try queries.map { try Row.fetchAll(db, sql: $0) }, before)
            XCTAssertEqual(try Row.fetchAll(db, sql: "PRAGMA foreign_key_check"), [])
        }
        XCTAssertEqual(try migrated.search("Preserved"), ["Preserved transcript words"])
        try migrated.queue.close()
        let reapplied = try RecapDatabase(path: path)
        XCTAssertEqual(try reapplied.queue.read { db in try queries.map { try Row.fetchAll(db, sql: $0) } }, before)
    }

    static let processingTables = ["conversation", "place", "place_fix", "place_visit", "conversation_join", "conversation_separation", "batch_submission", "job", "job_input", "job_attempt", "run", "person", "thread", "item", "item_source", "conversation_person", "conversation_thread", "summary", "rollup_input", "owner_action", "handoff", "handoff_source"]

    func testUpgradeFromV2PreservesTranscriptRowsOutboxAndFTS() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("v2.sqlite").path
        let v2 = try DatabaseQueue(path: path)
        try v2.write { db in
            try db.execute(sql: S2SchemaTests.v1SQL)
            try db.execute(sql: "INSERT INTO segment(id,start_time,audio_path) VALUES(7,100.001,'audio/100-aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee.opuslog'); INSERT INTO transcript_chunk(id,segment_id,start_time,end_time,text,engine) VALUES(9,7,100.001,100.021,'preserved violet notebook','Apple')")
            try db.execute(sql: Self.v2SQL)
            try db.execute(sql: "CREATE TABLE grdb_migrations(identifier TEXT NOT NULL PRIMARY KEY); INSERT INTO grdb_migrations VALUES('v1-capture-and-transcripts'),('v2-transcript-provenance')")
        }
        let before = try v2.read { db in
            try ["segment", "transcript_chunk", "transcript_run", "transcript_change", "transcription_progress", "stt_engine"].map { table in
                // STC1 adds a nullable hint column; every prior value must still match exactly.
                let columns = table == "transcript_chunk" ? "*, NULL AS provider_speaker_hints, 0 AS owner_edited" : "*"
                let order = table == "transcription_progress" ? "segment_id" : "id"
                return try Row.fetchAll(db, sql: "SELECT \(columns) FROM \(table) ORDER BY \(order)")
            }
        }
        try v2.close()
        let migrated = try RecapDatabase(path: path)
        try migrated.queue.read { db in
            XCTAssertEqual(try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations"), try MigrationTestOrder.all())
            for (index, table) in ["segment", "transcript_chunk", "transcript_run", "transcript_change", "transcription_progress", "stt_engine"].enumerated() {
                let order = table == "transcription_progress" ? "segment_id" : "id"
                // CTX1 added transcript_run.wants_rank (NULL for runs written before it).
                let columns = table == "segment" ? "id,start_time,end_time,audio_path,codec,uid"
                    : table == "transcript_run" ? "id,segment_id,engine_id,state,started_at,finished_at,audio_seconds,compute_seconds,pieces,rejected_pieces,error"
                    : table == "transcript_chunk" ? "id,segment_id,start_time,end_time,text,engine,run_id,engine_id,created_at,provider_speaker_hints,owner_edited" : "*"
                let predicate = table == "stt_engine" ? " WHERE engine!='text-import'" : ""
                XCTAssertEqual(try Row.fetchAll(db, sql: "SELECT \(columns) FROM \(table)" + predicate + " ORDER BY \(order)"), before[index])
                if table == "stt_engine" { XCTAssertEqual(try Int.fetchOne(db,sql: "SELECT count(*) FROM stt_engine WHERE engine='text-import' AND model='text' AND quantization='none' AND version='importer 1' AND rank=1000"),1) }
            }
        }
        XCTAssertEqual(try migrated.queue.read { try Int.fetchOne($0, sql: "SELECT forget_mutations FROM segment WHERE id=7") }, 0)
        XCTAssertEqual(try migrated.search("violet"), ["preserved violet notebook"])
        _ = try RecapDatabase(path: path)
        XCTAssertEqual(try migrated.queue.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM person WHERE is_self=1 AND owner_named=1 AND name='Me' AND aliases='[]'") }, 1)
    }

    func testUpgradeFromChosenBoundsPreservesUIDRangeAndSharedGeneration() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("chosen.sqlite").path
        let s2 = try DatabaseQueue(path: path)
        try s2.write { db in
            try db.execute(sql: S2SchemaTests.v1SQL + Self.v2SQL + Self.chosenBoundsSQL)
            try db.execute(sql: """
                INSERT INTO segment(id,start_time,uid,forget_mutations) VALUES(7,100,'stable-segment-uid',4);
                INSERT INTO forgotten_range(id,segment_id,start_time,end_time,chosen_start,chosen_end,local_audio)
                  VALUES(9,7,100000,100040,100005,100025,'none');
                CREATE TABLE grdb_migrations(identifier TEXT NOT NULL PRIMARY KEY);
                INSERT INTO grdb_migrations VALUES('v1-capture-and-transcripts'),('v2-transcript-provenance'),('v2-forget-chosen-bounds');
                """)
        }
        let before = try s2.read { db in
            // The migration cannot infer either digest from these legacy rows.
            try [
                Row.fetchAll(db, sql: "SELECT * FROM segment ORDER BY id"),
                Row.fetchAll(db, sql: """
                    SELECT *, NULL AS connector_source_sha256, NULL AS connector_rewrite_sha256
                    FROM forgotten_range ORDER BY id
                    """)
            ]
        }
        try s2.close()
        let migrated = try RecapDatabase(path: path)
        try migrated.queue.read { db in
            XCTAssertEqual(try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations"), try MigrationTestOrder.all())
            for (index, table) in ["segment", "forgotten_range"].enumerated() {
                let columns = table == "segment" ? "id,start_time,end_time,audio_path,codec,uid,forget_mutations" : "*"
                XCTAssertEqual(try Row.fetchAll(db, sql: "SELECT \(columns) FROM \(table) ORDER BY id"), before[index])
            }
            XCTAssertEqual(try TranscriptRepository.forgetRevision(in: db, segmentID: 7), 13)
        }
    }

    func testExactTablesColumnsIndexesAndIntegerTimeDeclarations() throws {
        let database = try RecapDatabase(path: ":memory:")
        let times: [String: [String]] = [
            "conversation": ["start_time", "end_time", "hint_dismissed_at"], "place": ["created_at"],
            "place_fix": ["time"], "place_visit": ["arrival", "departure", "received_at"],
            "conversation_join": ["start_time", "end_time"], "conversation_separation": ["at_time"],
            "batch_submission": ["created_at", "expires_at", "file_deleted_at", "last_create_at", "reconcile_until", "reconciled_at", "gone_at",
                                 "xai_expires_at", "xai_done_at"], "job": ["next_attempt_at", "created_at", "updated_at"],
            "job_input": ["start_time", "end_time"], "job_attempt": ["started_at", "ended_at"], "run": ["finished_at"],
            "person": ["last_seen"], "thread": ["last_seen"], "item": ["owner_at"],
            "item_source": ["start_time", "end_time"], "rollup_input": ["due_at", "notified_at"],
            "owner_action": ["at", "uploaded_at", "replayed_at"], "handoff": ["created_at", "sent_at", "retry_at"],
            "handoff_source": ["start_time", "end_time"]]
        try database.queue.read { db in
            for table in Self.processingTables {
                XCTAssertTrue(try db.tableExists(table), table)
                XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM \(table)"), table == "person" ? 1 : 0, table)
                XCTAssertFalse(try db.foreignKeys(on: table).contains { $0.destinationTable == "transcript_chunk" }, table)
                for name in times[table] ?? [] {
                    XCTAssertEqual(try db.columns(in: table).first { $0.name == name }?.type.uppercased(), "INTEGER", "\(table).\(name)")
                }
            }
            XCTAssertFalse(try db.columns(in: "item").contains { $0.name == "status" })
            for (table, names) in ["conversation": ["place_id", "merged_into", "run_id"], "item": ["run_id"], "summary": ["run_id"], "rollup_input": ["notified_at"]] {
                let columns = try db.columns(in: table).map(\.name)
                for name in names { XCTAssertTrue(columns.contains(name), "\(table).\(name)") }
            }
            let indexes = try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type='index'")
            for name in ["conversation_span", "conversation_day", "place_fix_time", "place_visit_arrival", "conversation_join_span", "conversation_separation_time", "job_input_span", "job_input_person", "job_input_thread", "handoff_source_time", "item_conversation", "job_pending", "job_target", "job_attempt_started"] { XCTAssertTrue(indexes.contains(name), name) }
        }
    }

    func testForeignKeysChecksJobInputKindsAndJournalKinds() throws {
        let database = try RecapDatabase(path: ":memory:")
        try database.queue.write { db in
            try db.execute(sql: "INSERT INTO conversation(id,start_time,end_time,day) VALUES(1,0,10,'2026-11-11'); INSERT INTO run(id,kind,target,input_rev,provider,model,prompt_version,schema_version,origin,finished_at) VALUES(1,'extract','1',0,'journal','fixture',1,1,'journal',1)")
            for sql in [
                "INSERT INTO conversation(start_time,end_time,day,state) VALUES(0,1,'x','invalid')",
                "INSERT INTO conversation(start_time,end_time,day,place_id) VALUES(0,1,'x',999)",
                "INSERT INTO conversation_join(uid,start_time,end_time) VALUES('bad',2,2)",
                "INSERT INTO item(uid,conversation_id,run_id,kind,text,confidence) VALUES('bad',999,1,'fact','x','high')",
                "INSERT INTO item(uid,conversation_id,run_id,kind,text,confidence) VALUES('bad',1,1,'task','x','high')",
                "INSERT INTO item(uid,conversation_id,run_id,kind,text,confidence,owner_state) VALUES('bad',1,1,'fact','x','high','done')",
                "INSERT INTO owner_action(uid,kind,at,payload) VALUES('bad','done',1,'{}')"
            ] { XCTAssertThrowsError(try db.execute(sql: sql), sql) }
            for kind in ["edit", "confirm", "drop", "handoff", "merge", "unmerge", "not-mine", "forget", "made-rename", "made-delete"] {
                try db.execute(sql: "INSERT INTO owner_action(uid,kind,at,payload) VALUES(?,?,1,'{}')", arguments: [kind, kind])
            }
            try db.execute(sql: "INSERT INTO job(id,job_key,generation,kind,target,input_rev,reason,route,provider,model,effort,prompt_version,schema_version,created_at,updated_at) VALUES(1,'key','gen','extract','1',0,'combined','live','xai','fixture','',1,1,1,1); INSERT INTO thread(id,title) VALUES(1,'Topic')")
            for sql in ["INSERT INTO job_input(job_id,start_time,end_time) VALUES(1,0,1)", "INSERT INTO job_input(job_id,person_id) VALUES(1,1)", "INSERT INTO job_input(job_id,thread_id) VALUES(1,1)"] { try db.execute(sql: sql) }
            for sql in ["INSERT INTO job_input(job_id,start_time,person_id) VALUES(1,5000,1)", "INSERT INTO job_input(job_id,end_time,person_id) VALUES(1,5001,1)", "INSERT INTO job_input(job_id,start_time,thread_id) VALUES(1,5000,1)", "INSERT INTO job_input(job_id,end_time,thread_id) VALUES(1,5001,1)", "INSERT INTO job_input(job_id) VALUES(1)", "INSERT INTO job_input(job_id,start_time,end_time,person_id) VALUES(1,0,1,1)", "INSERT INTO job_input(job_id,person_id,thread_id) VALUES(1,1,1)", "INSERT INTO job_input(job_id,person_id) VALUES(1,999)", "INSERT INTO job_input(job_id,start_time,end_time) VALUES(999,0,1)"] { XCTAssertThrowsError(try db.execute(sql: sql), sql) }
            try db.execute(sql: "INSERT INTO handoff(uid,item_uid,destination,target_id,created_at) VALUES('h1','item','reminders','list',1)")
            XCTAssertThrowsError(try db.execute(sql: "INSERT INTO handoff(uid,item_uid,destination,target_id,created_at) VALUES('h2','item','reminders','list',1)"))
            try db.execute(sql: "INSERT INTO handoff(uid,item_uid,destination,target_id,created_at) VALUES('h3','item','notion','db',1)")
            XCTAssertThrowsError(try db.execute(sql: "INSERT INTO handoff_source(handoff_id,segment_id,start_time,end_time) VALUES(1,999,0,1)"))
        }
    }
    func testDeletingDuplicateTargetKeepsSurvivorAndClearsReference() throws {
        let database = try RecapDatabase(path: ":memory:")
        try database.queue.write { db in
            try db.execute(sql: """
                INSERT INTO conversation(id,start_time,end_time,day) VALUES(1,100000,110000,'2026-11-11');
                INSERT INTO run(id,kind,target,input_rev,provider,model,prompt_version,schema_version,origin,finished_at) VALUES(1,'extract','1',0,'xai','fixture',1,1,'cloud',1);
                INSERT INTO segment(id,start_time,uid) VALUES(1,100,'source-segment');
                INSERT INTO item(id,uid,conversation_id,run_id,kind,text,confidence,owner_state) VALUES(1,'target',1,1,'promise','kept','high','confirmed');
                INSERT INTO item(id,uid,conversation_id,run_id,kind,text,confidence,dup_of) VALUES(2,'survivor',1,1,'promise','review','low',1);
                INSERT INTO item_source(item_id,segment_id,start_time,end_time,quote) VALUES(1,1,100000,105000,'kept'),(2,1,104000,110000,'review');
                DELETE FROM item WHERE id IN (SELECT item_id FROM item_source WHERE start_time < 103000 AND end_time > 100000);
                """)
            XCTAssertEqual(try String.fetchAll(db, sql: "SELECT uid FROM item"), ["survivor"])
            XCTAssertNil(try Int64.fetchOne(db, sql: "SELECT dup_of FROM item WHERE uid='survivor'"))
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM item_source WHERE item_id=2"), 1)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM item_source WHERE item_id=1"), 0)
        }
    }

    func testProviderFactSchemaColumnsDefaultsAndStates() throws {
        let database = try RecapDatabase(path: ":memory:")
        try database.queue.write { db in
            var hasAllColumns = true
            for (table, names) in ["batch_submission": ["input_file_id", "file_deleted_at", "purge_remote", "error"], "place": ["suggest_state", "suggest_attempts"], "handoff": ["retry_at", "waits"]] {
                let columns = try db.columns(in: table).map(\.name)
                for name in names {
                    XCTAssertTrue(columns.contains(name), "\(table).\(name)")
                    hasAllColumns = hasAllColumns && columns.contains(name)
                }
            }
            guard hasAllColumns else { return } // Missing columns already failed; avoid trapping on a missing Row field.
            let declarations: [String: [String: (String, Bool)]] = [
                "batch_submission": ["input_file_id": ("TEXT", false), "file_deleted_at": ("INTEGER", false),
                                     "purge_remote": ("INTEGER", true), "error": ("TEXT", false)],
                "place": ["suggest_state": ("TEXT", true), "suggest_attempts": ("INTEGER", true)],
                "handoff": ["retry_at": ("INTEGER", false), "waits": ("INTEGER", true)]]
            for (table, expected) in declarations {
                let columns = try db.columns(in: table)
                for (name, declaration) in expected {
                    let column = try XCTUnwrap(columns.first { $0.name == name })
                    XCTAssertEqual(column.type.uppercased(), declaration.0, "\(table).\(name)")
                    XCTAssertEqual(column.isNotNull, declaration.1, "\(table).\(name)")
                }
            }
            try db.execute(sql: "INSERT INTO batch_submission(id,name,state,created_at) VALUES(1,'batch','open',1)")
            let batch = try XCTUnwrap(Row.fetchOne(db, sql: "SELECT * FROM batch_submission"))
            XCTAssertEqual(batch["purge_remote"] as Int?, 0)
            for name in ["input_file_id", "file_deleted_at", "error"] { XCTAssertTrue(batch[name] == DatabaseValue.null, name) }
            try db.execute(sql: "UPDATE batch_submission SET state='cancelled_by_xai',input_file_id='file-1',file_deleted_at=2000,purge_remote=1,error='xai_cancelled',expires_at=86400001")
            XCTAssertEqual(try Int64.fetchOne(db, sql: "SELECT expires_at FROM batch_submission"), 86_400_001)
            XCTAssertThrowsError(try db.execute(sql: "UPDATE batch_submission SET state='invalid'"))
            try db.execute(sql: "INSERT INTO place(id,lat,lon,created_at) VALUES(1,0,0,1)")
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT suggest_state FROM place"), "pending")
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT suggest_attempts FROM place"), 0)
            try db.execute(sql: "UPDATE place SET suggest_state='done',suggest_attempts=3")
            XCTAssertThrowsError(try db.execute(sql: "UPDATE place SET suggest_state='invalid'"))
            try db.execute(sql: "INSERT INTO handoff(uid,item_uid,destination,target_id,created_at) VALUES('h','item','notion','data-source',1)")
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT waits FROM handoff"), 0)
            XCTAssertNil(try Int64.fetchOne(db, sql: "SELECT retry_at FROM handoff"))
            try db.execute(sql: "UPDATE handoff SET state='waiting',retry_at=5000,waits=3")
            XCTAssertEqual(try Int64.fetchOne(db, sql: "SELECT retry_at FROM handoff"), 5000)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT waits FROM handoff"), 3)
            XCTAssertThrowsError(try db.execute(sql: "UPDATE handoff SET state='invalid'"))
            for state in ["creating", "open", "cancelling", "collected", "cancelled_by_xai"] {
                try db.execute(sql: "UPDATE batch_submission SET state=?", arguments: [state])
            }
            for state in ["sending", "sent", "unknown", "failed", "waiting"] {
                try db.execute(sql: "UPDATE handoff SET state=?", arguments: [state])
            }
            for sql in ["UPDATE batch_submission SET state=NULL", "UPDATE batch_submission SET purge_remote=NULL",
                        "UPDATE place SET suggest_state=NULL", "UPDATE place SET suggest_attempts=NULL",
                        "UPDATE handoff SET state=NULL", "UPDATE handoff SET waits=NULL"] {
                XCTAssertThrowsError(try db.execute(sql: sql), sql)
            }
        }
    }
    private static let chosenBoundsSQL = """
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

    // Frozen S2 fixture: constructing v2 does not execute the migrator under test.
    static let v2SQL = """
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
                """
}
