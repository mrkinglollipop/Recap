import XCTest
import GRDB
@testable import Recap

final class S2SchemaTests: XCTestCase {
    func testHostedAudioUpgradeDoesNotCheckForeignKeysAcrossTheLibrary() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appendingPathComponent("recap.sqlite").path
        let before = try RecapDatabase(path: path, stopAfter: "srv2-enrollment-forget")
        try before.queue.close()
        var validation: [String] = []
        let after = try RecapDatabase(path: path, onStatement: { sql in
            if sql.lowercased().contains("foreign_key_check") { validation.append(sql) }
        }, stopAfter: "srv4-hosted-upload-conflicts")
        defer { try? after.queue.close() }
        XCTAssertTrue(validation.isEmpty, "\(validation)")
        XCTAssertTrue(try after.queue.read { try $0.tableExists("hosted_audio_copy") })
    }

    func testHostedUploadCounterUpgradesPreviouslyMigratedLibrary() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appendingPathComponent("recap.sqlite").path
        let before = try RecapDatabase(path: path, stopAfter: "srv3-hosted-audio")
        try before.queue.write { db in
            XCTAssertFalse(try db.columns(in: "server_processing").contains { $0.name == "hosted_upload_conflicts" })
            try db.execute(sql: """
                INSERT INTO segment(id,start_time) VALUES(1,100);
                INSERT INTO server_processing(segment_id,state,updated_at,upload_id) VALUES(1,'uploading',1,'fixture-upload');
                """)
        }
        try before.queue.close()

        let after = try RecapDatabase(path: path, stopAfter: "srv4-hosted-upload-conflicts")
        defer { try? after.queue.close() }
        try after.queue.read { db in
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT hosted_upload_conflicts FROM server_processing WHERE segment_id=1"), 0)
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT upload_id FROM server_processing WHERE segment_id=1"), "fixture-upload")
        }
    }

    // Exact SQL shipped by base 0a0bf9e under the short v1 identifier.
    static let shippedV1SQL = """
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
    static let v1SQL = """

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
                
CREATE TABLE transcription_progress (segment_id INTEGER PRIMARY KEY REFERENCES segment(id), frame_count INTEGER NOT NULL DEFAULT 0, consumed_file_size INTEGER, sealed INTEGER NOT NULL DEFAULT 0);
CREATE TABLE transcription_skip_file (audio_path TEXT PRIMARY KEY);
CREATE INDEX transcript_chunk_start ON transcript_chunk(start_time);
CREATE INDEX segment_start ON segment(start_time,id);
CREATE UNIQUE INDEX segment_audio_path ON segment(audio_path);
CREATE INDEX transcription_pending ON transcription_progress(segment_id) WHERE sealed=0;

"""
    // Verbatim runtime statements from the shipped 0a0bf9e initializers.
    private func installShippedCaptureRuntime(in db: Database) throws {
        try db.execute(sql: "CREATE TABLE IF NOT EXISTS capture_progress (device TEXT PRIMARY KEY, next_sequence TEXT NOT NULL)")
        try db.execute(sql: "CREATE TABLE IF NOT EXISTS capture_overflow (device TEXT PRIMARY KEY, dropped TEXT NOT NULL)")
    }
    private func installShippedTranscriptRuntime(in db: Database) throws {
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
    func temporaryRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }
    func testConnectorEvidenceUpgradePreservesExistingActivityAndAnInterruptedForget() throws {
        let path = try temporaryRoot().appendingPathComponent("before-connector-evidence.sqlite").path
        let previous = try RecapDatabase(path: path, stopAfter: "server-first-recap-incomplete-repair")
        try previous.queue.write { db in
            try db.execute(sql: """
                INSERT INTO segment(id,start_time) VALUES(1,0);
                INSERT INTO forgotten_range(segment_id,start_time,end_time,chosen_start,chosen_end,
                                            local_audio,rewrite_old_frames,rewrite_old_bytes)
                VALUES(1,100,180,120,160,'swapping',3,133);
                INSERT INTO claude_feed_application(account_id,change_id,kind,title,acknowledged)
                VALUES('fixture',1,'import_audio','Audio recording',1),('fixture',2,'import_audio','Orchard walk',0);
                """)
        }
        try previous.queue.close()
        let migrated = try RecapDatabase(path: path)
        try migrated.queue.read { db in
            XCTAssertEqual(try String.fetchAll(db, sql: """
                SELECT title FROM claude_feed_application WHERE import_title_supplied=0 ORDER BY change_id
                """), ["Audio recording", "Orchard walk"])
            XCTAssertEqual(try Int.fetchAll(db, sql: "SELECT acknowledged FROM claude_feed_application ORDER BY change_id"), [1, 0])
            XCTAssertEqual(try Int.fetchOne(db, sql: """
                SELECT COUNT(*) FROM forgotten_range WHERE segment_id=1 AND local_audio='swapping'
                AND chosen_start=120 AND chosen_end=160 AND rewrite_old_frames=3 AND rewrite_old_bytes=133
                AND connector_source_sha256 IS NULL AND connector_rewrite_sha256 IS NULL
                """), 1)
        }
    }
    func testMigrateRealV1PreservesRowsFTSAndBackfillsProvenance() throws {
        let path = try temporaryRoot().appendingPathComponent("v1.sqlite").path
        let old = try DatabaseQueue(path: path)
        try old.write { db in
            try db.execute(sql: Self.v1SQL)
            try db.execute(sql: "CREATE TABLE grdb_migrations(identifier TEXT NOT NULL PRIMARY KEY); INSERT INTO grdb_migrations VALUES('v1-capture-and-transcripts')")
            for id in 1...3 {
                let uid = String(format: "AAAAAAAA-BBBB-CCCC-DDDD-%012d", id)
                try db.execute(sql: "INSERT INTO segment(id,start_time,audio_path) VALUES(?,?,?)", arguments: [id, 100.0 * Double(id), "audio/\(id)-\(uid).opuslog"])
                try db.execute(sql: "INSERT INTO transcription_progress(segment_id,frame_count,sealed) VALUES(?,?,?)", arguments: [id, id == 3 ? 0 : 1, id == 2 ? 1 : 0])
            }
            try db.execute(sql: "INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine) VALUES(1,100.001,100.021,'blue notebook','Apple'),(1,100.021,100.041,'second line','Apple'),(2,200,200.02,'blue folder','Apple')")
            try db.execute(sql: "INSERT INTO bookmark(segment_id,time,label) VALUES(1,100,'kept'); INSERT INTO connection_event(time,kind,detail,app_state) VALUES(100,'kept','event','active')")
        }
        let migrated = try RecapDatabase(path: path)
        XCTAssertEqual(try migrated.search("blue").sorted(), ["blue folder", "blue notebook"])
        try migrated.queue.read { db in
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM transcript_chunk"), 3)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM transcript_chunk WHERE run_id IS NOT NULL AND engine_id IS NOT NULL AND created_at>0"), 3)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM transcript_run WHERE state='current'"), 2)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM transcript_run WHERE finished_at IS NOT NULL"), 1)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM transcript_change WHERE kind='added'"), 2)
            XCTAssertEqual(try Int64.fetchOne(db, sql: "SELECT consumed_through_ms FROM transcription_progress WHERE segment_id=1"), 100041)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM bookmark WHERE label='kept'"), 1)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM connection_event WHERE kind='kept'"), 1)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM segment WHERE uid=lower(substr(audio_path,-44,36))"), 3)
            for table in ["transcript_run", "transcript_change", "forgotten_range"] {
                let columns = try db.columns(in: table)
                for column in columns where ["started_at", "finished_at", "created_at", "start_time", "end_time"].contains(column.name) {
                    XCTAssertEqual(column.type.uppercased(), "INTEGER")
                }
            }
        }
        _ = try RecapDatabase(path: path) // reopening must not seed duplicate outbox rows
        XCTAssertEqual(try migrated.queue.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM transcript_change") }, 2)
    }
    func testShippedShortV1PreservesEveryRowAndRecordsCurrentMigrations() throws {
        let path = try temporaryRoot().appendingPathComponent("shipped.sqlite").path
        let old = try DatabaseQueue(path: path)
        let selections = ["SELECT id,start_time,end_time,audio_path,codec FROM segment ORDER BY id",
                          "SELECT id,segment_id,start_time,end_time,text,engine FROM transcript_chunk ORDER BY id",
                          "SELECT * FROM bookmark ORDER BY id", "SELECT * FROM connection_event ORDER BY id"]
        try old.write { db in
            try db.execute(sql: Self.shippedV1SQL)
            try db.execute(sql: "CREATE TABLE grdb_migrations(identifier TEXT NOT NULL PRIMARY KEY); INSERT INTO grdb_migrations VALUES('v1')")
            for id in 1...3 {
                let uid = String(format: "AAAAAAAA-BBBB-CCCC-DDDD-%012d",id)
                try db.execute(sql: "INSERT INTO segment(id,start_time,end_time,audio_path,codec) VALUES(?,?,?,?,21)",arguments: [id,Double(id * 100),Double(id * 100 + 1),"audio/\(id)-\(uid).opuslog"])
                try db.execute(sql: "INSERT INTO transcript_chunk(id,segment_id,start_time,end_time,text,engine) VALUES(?,?,?,?,?,'Apple')",arguments: [id,id,Double(id * 100),Double(id * 100) + 0.02,"preserved words \(id)"])
                try db.execute(sql: "INSERT INTO bookmark(id,segment_id,time,label) VALUES(?,?,?,?)",arguments: [id,id,Double(id * 100),"bookmark \(id)"])
            }
            try db.execute(sql: "INSERT INTO connection_event VALUES(7,100,'kept','event','active')")
        }
        let before = try old.read { db in try selections.map { try Row.fetchAll(db,sql: $0) } }
        try old.close()
        let migrated = try RecapDatabase(path: path)
        try migrated.queue.read { db in
            for (query,rows) in zip(selections,before) { XCTAssertEqual(try Row.fetchAll(db,sql: query),rows,query) }
            XCTAssertEqual(try String.fetchAll(db,sql: "SELECT identifier FROM grdb_migrations WHERE identifier != 'v1' ORDER BY rowid"),["v1-capture-and-transcripts", "v2-transcript-provenance", "v2-forget-chosen-bounds", "v3-processing", "v4-archive", "imports", "v5-ask", "capture-pause", "imports-lanes", "ask-provenance", "batch-members", "ask-agent", "ask-attachments", "ask-actions", "accounts-and-stores", "claude-feed", "account-key-proof-k2a", "dz1-speaker-diarization", "conversation-adjustments", "mic1-arrival-sleep-spans", "archive-runtime-a4", "sp1-improve-runs", "claude-feed-edits", "people-topics-edit", "snapshot-schedule-a7", "passkey-prompt-k5", "asr2-upgrade-requests", "bm1-conversation-bookmark-owner-override", "cs2-not-conversation", "topic-summary-pt1c", "spk1-voice-clusters", "tp1-transcription-checkpoint", "cst1-spend-and-topic-inputs", "cla1-claude-provider", "rule1-processing-intervals", "stc1-provider-speaker-hints", "aiq2-word-timings", "nc1-owner-labels", "np1-non-person-voices", "org1-collections", "bnds2-place-context", "calb1-calendar-events", "ctx1-transcription-pass", "askr-recap-actions", "aska1-screen-routes", "aska4-people-actions", "tpla-recap-templates", "aska5-topic-actions", "aska6-local-preferences", "aska7-capture-actions", "aska8-local-imports-files", "aska9-people-deletion", "tplb-rule-templates", "tplc-ask-template", "edt1-owner-corrections", "ppl3-voice-evidence", "tpl2-template-results", "enr1-voice-enrollment", "cel1-cellular-backup-default-on", "nx6-grok-voice-assistant", "tpl3-template-management", "aiq3-ask-edit-kinds", "aiq1-final-recaps", "aiq1-write-once", "aiq1-day-recap-dirty", "enr2-journal-voice-sample-deletes", "ask1-error-detail", "rv1-recap-versions", "map1-places", "gpt1-openai-runs", "ppl4-owner-person-links", "rv2-recap-version-snapshot-seq", "rv3-recap-version-regroup", "rel1-related-links", "ctx2-link-anchors", "prf1-profiles", "prf1-learning-jobs", "ctxi1-person-contact", "ctxi2-photos", "siri273-ask-action-applied-at", "ctxi1-reminders-completion-synced", "loc6-place-business-checked", "ce0-boundary-observation", "ce1-close-timing", "spk4-speaker-hold", "spk4-diarization-failures-reset", "ctf1-cloud-failure-detail", "spk5-speaker-hold-job-span", "cor1-transcript-corrections", "rn1-recap-version-rename", "srv1-server-processing", "srv2-enrollment-forget", "srv3-hosted-audio", "srv4-hosted-upload-conflicts", "lcl2-cloud-retry-after-offline", "vf1-voice-fill", "rule2-backed-up-rules", "rule3-durable-defaults-marker", "org2-color-tags", "perf1-job-input-job-index", "imp1-owner-importance", "pph1-person-photos", "calu2-calendar-place-and-all-day", "rout4-routine-recap-model", "rout5-routine-filing", "tgrp1-topic-groups", "tpl4-default-is-the-format", "prf3-pet-suggestions", "rel2-link-taps", "audkeep1-audio-offload", "fgt1-hold-forget-sweep-rewrites", "fgt4-rehold-older-sweep-rewrites", "fgt5-recovery-gate", "fgt6-rematch-regrouped-recaps", "fgt8-recover-split-recaps", "fgt9-pin-backup-boundaries", "server-first-recap-handoff", "server-first-recap-expiry-authentication", "server-first-recap-cancellations", "server-first-recap-provider-refusal", "server-first-recap-batch", "server-first-recap-batch-origin", "server-first-recap-seal-intent", "server-first-recap-routine-window", "gem1-google-runs", "server-first-recap-late-audio-repair", "first-recap-attempt-route", "scan1-rollup-touch", "fn1-footnote-links", "ast1-person-assistant", "server-first-recap-incomplete-repair", "connector-recording-evidence", "pendant-rest-tail", "hosted-ask-exchanges", "ring-custody-recording-uid", "own-model-run-provider", "own-model-ask-exchanges"])
            XCTAssertEqual(try Int.fetchOne(db,sql: "SELECT count(*) FROM transcription_progress"),3)
            XCTAssertTrue(try db.tableExists("transcription_skip_file"))
            for name in ["transcript_chunk_start","segment_start","segment_audio_path","transcription_pending"] {
                XCTAssertEqual(try Int.fetchOne(db,sql: "SELECT count(*) FROM sqlite_master WHERE type='index' AND name=?",arguments: [name]),1)
            }
        }
        XCTAssertEqual(try migrated.search("preserved").sorted(),["preserved words 1","preserved words 2","preserved words 3"])
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: URL(fileURLWithPath: path).deletingLastPathComponent().path).contains { $0.hasPrefix("recap.v1-dev-") })
        _ = try RecapDatabase(path: path)
    }
    func testShortV1WithNamedSchemaAlsoPreservesRows() throws {
        let path = try temporaryRoot().appendingPathComponent("short-named.sqlite").path
        let old = try DatabaseQueue(path: path)
        try old.write { db in
            try db.execute(sql: Self.v1SQL)
            try db.execute(sql: "CREATE TABLE grdb_migrations(identifier TEXT NOT NULL PRIMARY KEY); INSERT INTO grdb_migrations VALUES('v1'); INSERT INTO segment(start_time) VALUES(7)")
        }
        try old.close()
        let migrated = try RecapDatabase(path: path)
        XCTAssertEqual(try migrated.queue.read { try Double.fetchAll($0,sql: "SELECT start_time FROM segment") },[7])
        XCTAssertEqual(try migrated.queue.read { try String.fetchAll($0,sql: "SELECT identifier FROM grdb_migrations WHERE identifier != 'v1' ORDER BY rowid") },["v1-capture-and-transcripts", "v2-transcript-provenance", "v2-forget-chosen-bounds", "v3-processing", "v4-archive", "imports", "v5-ask", "capture-pause", "imports-lanes", "ask-provenance", "batch-members", "ask-agent", "ask-attachments", "ask-actions", "accounts-and-stores", "claude-feed", "account-key-proof-k2a", "dz1-speaker-diarization", "conversation-adjustments", "mic1-arrival-sleep-spans", "archive-runtime-a4", "sp1-improve-runs", "claude-feed-edits", "people-topics-edit", "snapshot-schedule-a7", "passkey-prompt-k5", "asr2-upgrade-requests", "bm1-conversation-bookmark-owner-override", "cs2-not-conversation", "topic-summary-pt1c", "spk1-voice-clusters", "tp1-transcription-checkpoint", "cst1-spend-and-topic-inputs", "cla1-claude-provider", "rule1-processing-intervals", "stc1-provider-speaker-hints", "aiq2-word-timings", "nc1-owner-labels", "np1-non-person-voices", "org1-collections", "bnds2-place-context", "calb1-calendar-events", "ctx1-transcription-pass", "askr-recap-actions", "aska1-screen-routes", "aska4-people-actions", "tpla-recap-templates", "aska5-topic-actions", "aska6-local-preferences", "aska7-capture-actions", "aska8-local-imports-files", "aska9-people-deletion", "tplb-rule-templates", "tplc-ask-template", "edt1-owner-corrections", "ppl3-voice-evidence", "tpl2-template-results", "enr1-voice-enrollment", "cel1-cellular-backup-default-on", "nx6-grok-voice-assistant", "tpl3-template-management", "aiq3-ask-edit-kinds", "aiq1-final-recaps", "aiq1-write-once", "aiq1-day-recap-dirty", "enr2-journal-voice-sample-deletes", "ask1-error-detail", "rv1-recap-versions", "map1-places", "gpt1-openai-runs", "ppl4-owner-person-links", "rv2-recap-version-snapshot-seq", "rv3-recap-version-regroup", "rel1-related-links", "ctx2-link-anchors", "prf1-profiles", "prf1-learning-jobs", "ctxi1-person-contact", "ctxi2-photos", "siri273-ask-action-applied-at", "ctxi1-reminders-completion-synced", "loc6-place-business-checked", "ce0-boundary-observation", "ce1-close-timing", "spk4-speaker-hold", "spk4-diarization-failures-reset", "ctf1-cloud-failure-detail", "spk5-speaker-hold-job-span", "cor1-transcript-corrections", "rn1-recap-version-rename", "srv1-server-processing", "srv2-enrollment-forget", "srv3-hosted-audio", "srv4-hosted-upload-conflicts", "lcl2-cloud-retry-after-offline", "vf1-voice-fill", "rule2-backed-up-rules", "rule3-durable-defaults-marker", "org2-color-tags", "perf1-job-input-job-index", "imp1-owner-importance", "pph1-person-photos", "calu2-calendar-place-and-all-day", "rout4-routine-recap-model", "rout5-routine-filing", "tgrp1-topic-groups", "tpl4-default-is-the-format", "prf3-pet-suggestions", "rel2-link-taps", "audkeep1-audio-offload", "fgt1-hold-forget-sweep-rewrites", "fgt4-rehold-older-sweep-rewrites", "fgt5-recovery-gate", "fgt6-rematch-regrouped-recaps", "fgt8-recover-split-recaps", "fgt9-pin-backup-boundaries", "server-first-recap-handoff", "server-first-recap-expiry-authentication", "server-first-recap-cancellations", "server-first-recap-provider-refusal", "server-first-recap-batch", "server-first-recap-batch-origin", "server-first-recap-seal-intent", "server-first-recap-routine-window", "gem1-google-runs", "server-first-recap-late-audio-repair", "first-recap-attempt-route", "scan1-rollup-touch", "fn1-footnote-links", "ast1-person-assistant", "server-first-recap-incomplete-repair", "connector-recording-evidence", "pendant-rest-tail", "hosted-ask-exchanges", "CustodyRecordingIdentity.migration", "own-model-run-provider", "own-model-ask-exchanges"])
    }
    func testShippedRuntimeTranscriptAndCapturePreservesAllValues() throws {
        try assertShippedRuntimePreserved(named: false, transcript: true, capture: true)
    }
    func testShippedRuntimeCaptureOnlyPreservesAllValues() throws {
        try assertShippedRuntimePreserved(named: false, transcript: false, capture: true)
    }
    func testShippedRuntimeWholeGroupCombinationsAndStatisticsPreserveRows() throws {
        // Also covers transcript-only, named+capture and both named runtime groups.
        for named in [false,true] {
            for capture in [false,true] {
                for transcript in [false,true] {
                    try assertShippedRuntimePreserved(named: named, transcript: transcript, capture: capture, analyze: true)
                }
            }
        }
    }
    private func assertShippedRuntimePreserved(named: Bool, transcript: Bool, capture: Bool, analyze: Bool = false) throws {
        let directory = try temporaryRoot(), path = directory.appendingPathComponent("runtime.sqlite").path
        let old = try DatabaseQueue(path: path)
        var selections = ["SELECT id,start_time,end_time,audio_path,codec FROM segment ORDER BY id",
                          "SELECT id,segment_id,start_time,end_time,text,engine FROM transcript_chunk ORDER BY id",
                          "SELECT * FROM bookmark ORDER BY id", "SELECT * FROM connection_event ORDER BY id"]
        if named || transcript {
            selections += ["SELECT segment_id,frame_count,consumed_file_size,sealed FROM transcription_progress ORDER BY segment_id",
                           "SELECT * FROM transcription_skip_file ORDER BY audio_path"]
        }
        if capture { selections += ["SELECT * FROM capture_progress ORDER BY device", "SELECT * FROM capture_overflow ORDER BY device"] }
        try old.write { db in
            try db.execute(sql: named ? Self.v1SQL : Self.shippedV1SQL)
            try db.execute(sql: "CREATE TABLE grdb_migrations(identifier TEXT NOT NULL PRIMARY KEY); INSERT INTO grdb_migrations VALUES('v1')")
            if transcript { try installShippedTranscriptRuntime(in: db) }
            if capture { try installShippedCaptureRuntime(in: db) }
            try db.execute(sql: """
                INSERT INTO segment VALUES(9,100.25,101.5,'audio/100-AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE.opuslog',21);
                INSERT INTO transcript_chunk VALUES(4,9,100.25,100.5,'shipped words','Apple');
                INSERT INTO bookmark VALUES(7,9,100.3,'saved bookmark');
                INSERT INTO connection_event VALUES(8,100.4,'saved kind','saved detail','background');
                """)
            if named || transcript {
                try db.execute(sql: "INSERT INTO transcription_progress VALUES(9,73,4567,1); INSERT INTO transcription_skip_file VALUES('audio/skipped.opuslog')")
            }
            if capture {
                try db.execute(sql: "INSERT INTO capture_progress VALUES('device-1','18446744073709551614'); INSERT INTO capture_overflow VALUES('device-1','18446744073709551613')")
            }
            if analyze {
                try db.execute(sql: "ANALYZE")
                XCTAssertTrue(try db.tableExists("sqlite_stat1"))
                // sqlite_stat4 is emitted only by builds with STAT4 enabled.
            }
        }
        let before = try old.read { db in try selections.map { try Row.fetchAll(db,sql: $0) } }
        let captureSchema = try old.read { try Row.fetchAll($0,sql: "SELECT type,name,tbl_name,sql FROM sqlite_master WHERE tbl_name IN ('capture_progress','capture_overflow') ORDER BY type,name") }
        try old.close()
        let migrated = try RecapDatabase(path: path)
        try migrated.queue.read { db in
            for (query,rows) in zip(selections,before) { XCTAssertEqual(try Row.fetchAll(db,sql: query),rows,query) }
            XCTAssertEqual(try Row.fetchAll(db,sql: "SELECT type,name,tbl_name,sql FROM sqlite_master WHERE tbl_name IN ('capture_progress','capture_overflow') ORDER BY type,name"),captureSchema,"capture DDL and autoindexes stay untouched")
            XCTAssertEqual(try String.fetchAll(db,sql: "SELECT identifier FROM grdb_migrations ORDER BY rowid"),["v1-capture-and-transcripts", "v2-transcript-provenance", "v2-forget-chosen-bounds", "v3-processing", "v4-archive", "imports", "v5-ask", "capture-pause", "imports-lanes", "ask-provenance", "batch-members", "ask-agent", "ask-attachments", "ask-actions", "accounts-and-stores", "claude-feed", "account-key-proof-k2a", "dz1-speaker-diarization", "conversation-adjustments", "mic1-arrival-sleep-spans", "archive-runtime-a4", "sp1-improve-runs", "claude-feed-edits", "people-topics-edit", "snapshot-schedule-a7", "passkey-prompt-k5", "asr2-upgrade-requests", "bm1-conversation-bookmark-owner-override", "cs2-not-conversation", "topic-summary-pt1c", "spk1-voice-clusters", "tp1-transcription-checkpoint", "cst1-spend-and-topic-inputs", "cla1-claude-provider", "rule1-processing-intervals", "stc1-provider-speaker-hints", "aiq2-word-timings", "nc1-owner-labels", "np1-non-person-voices", "org1-collections", "bnds2-place-context", "calb1-calendar-events", "ctx1-transcription-pass", "askr-recap-actions", "aska1-screen-routes", "aska4-people-actions", "tpla-recap-templates", "aska5-topic-actions", "aska6-local-preferences", "aska7-capture-actions", "aska8-local-imports-files", "aska9-people-deletion", "tplb-rule-templates", "tplc-ask-template", "edt1-owner-corrections", "ppl3-voice-evidence", "tpl2-template-results", "enr1-voice-enrollment", "cel1-cellular-backup-default-on", "nx6-grok-voice-assistant", "tpl3-template-management", "aiq3-ask-edit-kinds", "aiq1-final-recaps", "aiq1-write-once", "aiq1-day-recap-dirty", "enr2-journal-voice-sample-deletes", "ask1-error-detail", "rv1-recap-versions", "map1-places", "gpt1-openai-runs", "ppl4-owner-person-links", "rv2-recap-version-snapshot-seq", "rv3-recap-version-regroup", "rel1-related-links", "ctx2-link-anchors", "prf1-profiles", "prf1-learning-jobs", "ctxi1-person-contact", "ctxi2-photos", "siri273-ask-action-applied-at", "ctxi1-reminders-completion-synced", "loc6-place-business-checked", "ce0-boundary-observation", "ce1-close-timing", "spk4-speaker-hold", "spk4-diarization-failures-reset", "ctf1-cloud-failure-detail", "spk5-speaker-hold-job-span", "cor1-transcript-corrections", "rn1-recap-version-rename", "srv1-server-processing", "srv2-enrollment-forget", "srv3-hosted-audio", "srv4-hosted-upload-conflicts", "lcl2-cloud-retry-after-offline", "vf1-voice-fill", "rule2-backed-up-rules", "rule3-durable-defaults-marker", "org2-color-tags", "perf1-job-input-job-index", "imp1-owner-importance", "pph1-person-photos", "calu2-calendar-place-and-all-day", "rout4-routine-recap-model", "rout5-routine-filing", "tgrp1-topic-groups", "tpl4-default-is-the-format", "prf3-pet-suggestions", "rel2-link-taps", "audkeep1-audio-offload", "fgt1-hold-forget-sweep-rewrites", "fgt4-rehold-older-sweep-rewrites", "fgt5-recovery-gate", "fgt6-rematch-regrouped-recaps", "fgt8-recover-split-recaps", "fgt9-pin-backup-boundaries", "server-first-recap-handoff", "server-first-recap-expiry-authentication", "server-first-recap-cancellations", "server-first-recap-provider-refusal", "server-first-recap-batch", "server-first-recap-batch-origin", "server-first-recap-seal-intent", "server-first-recap-routine-window", "gem1-google-runs", "server-first-recap-late-audio-repair", "first-recap-attempt-route", "scan1-rollup-touch", "fn1-footnote-links", "ast1-person-assistant", "server-first-recap-incomplete-repair", "connector-recording-evidence", "pendant-rest-tail", "hosted-ask-exchanges", "CustodyRecordingIdentity.migration", "own-model-run-provider", "own-model-ask-exchanges"])
        }
        XCTAssertEqual(try migrated.search("shipped"),["shipped words"])
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: directory.path).contains { $0.hasPrefix("recap.v1-dev-") })
        try migrated.queue.close()
        let reopened = try RecapDatabase(path: path)
        XCTAssertEqual(try reopened.search("shipped"),["shipped words"])
        try reopened.queue.close()
    }
    func testPartialOrChangedShippedRuntimeGroupsMoveAsideWithoutDeletingRows() throws {
        let cases = [
            (false,false,"CREATE TABLE IF NOT EXISTS capture_progress (device TEXT PRIMARY KEY, next_sequence TEXT NOT NULL)"),
            (false,false,"CREATE TABLE IF NOT EXISTS capture_overflow (device TEXT PRIMARY KEY, dropped TEXT NOT NULL)"),
            (true,false,"DROP INDEX transcription_pending"),
            (true,false,"ALTER TABLE transcription_progress ADD COLUMN unknown INTEGER"),
            (false,true,"ALTER TABLE capture_progress ADD COLUMN unknown INTEGER"),
            (true,true,"CREATE TABLE foreign_data(value TEXT); INSERT INTO foreign_data VALUES('preserve me')")
        ]
        for (transcript,capture,mutation) in cases {
            let directory = try temporaryRoot(), path = directory.appendingPathComponent("mismatched-runtime.sqlite").path
            let old = try DatabaseQueue(path: path)
            try old.write { db in
                try db.execute(sql: Self.shippedV1SQL)
                try db.execute(sql: "CREATE TABLE grdb_migrations(identifier TEXT NOT NULL PRIMARY KEY); INSERT INTO grdb_migrations VALUES('v1'); INSERT INTO segment(start_time) VALUES(123)")
                if transcript { try installShippedTranscriptRuntime(in: db) }
                if capture { try installShippedCaptureRuntime(in: db) }
                try db.execute(sql: mutation)
            }
            try old.close()
            let reset = try RecapDatabase(path: path)
            let backups = try FileManager.default.contentsOfDirectory(at: directory,includingPropertiesForKeys: nil).filter { $0.lastPathComponent.hasPrefix("recap.v1-dev-") && $0.pathExtension == "sqlite" }
            XCTAssertEqual(backups.count,1,mutation)
            let preserved = try DatabaseQueue(path: XCTUnwrap(backups.first).path)
            XCTAssertEqual(try preserved.read { try Double.fetchAll($0,sql: "SELECT start_time FROM segment") },[123],mutation)
            if mutation.contains("foreign_data") {
                XCTAssertEqual(try preserved.read { try String.fetchAll($0,sql: "SELECT value FROM foreign_data") },["preserve me"])
            }
            try preserved.close()
            XCTAssertEqual(try reset.queue.read { try Int.fetchOne($0,sql: "SELECT count(*) FROM segment") },0)
            try reset.queue.close()
        }
    }
    func testMismatchedShortV1MovesAsideWithoutDeletingRows() throws {
        for mutation in ["CREATE TABLE unexpected(value TEXT); INSERT INTO unexpected VALUES('preserved foreign row')", "DROP TRIGGER transcript_ad", "ALTER TABLE segment ADD COLUMN unexpected TEXT"] {
            let directory = try temporaryRoot(), path = directory.appendingPathComponent("mismatched.sqlite").path
            let old = try DatabaseQueue(path: path)
            try old.write { db in
                try db.execute(sql: Self.shippedV1SQL)
                try db.execute(sql: "CREATE TABLE grdb_migrations(identifier TEXT NOT NULL PRIMARY KEY); INSERT INTO grdb_migrations VALUES('v1'); INSERT INTO segment(start_time) VALUES(1)")
                try db.execute(sql: mutation)
            }
            try old.close()
            let reset = try RecapDatabase(path: path)
            let backups = try FileManager.default.contentsOfDirectory(at: directory,includingPropertiesForKeys: nil).filter { $0.lastPathComponent.hasPrefix("recap.v1-dev-") && $0.pathExtension == "sqlite" }
            XCTAssertEqual(backups.count,1,mutation)
            let preserved = try DatabaseQueue(path: XCTUnwrap(backups.first).path)
            XCTAssertEqual(try preserved.read { try Int.fetchOne($0,sql: "SELECT count(*) FROM segment") },1)
            if mutation.contains("unexpected(value") {
                XCTAssertEqual(try preserved.read { try String.fetchAll($0,sql: "SELECT value FROM unexpected") },["preserved foreign row"])
            }
            try preserved.close()
            XCTAssertEqual(try reset.queue.read { try Int.fetchOne($0,sql: "SELECT count(*) FROM segment") },0)
            XCTAssertEqual(try reset.queue.read { try String.fetchAll($0,sql: "SELECT identifier FROM grdb_migrations ORDER BY rowid") },["v1-capture-and-transcripts", "v2-transcript-provenance", "v2-forget-chosen-bounds", "v3-processing", "v4-archive", "imports", "v5-ask", "capture-pause", "imports-lanes", "ask-provenance", "batch-members", "ask-agent", "ask-attachments", "ask-actions", "accounts-and-stores", "claude-feed", "account-key-proof-k2a", "dz1-speaker-diarization", "conversation-adjustments", "mic1-arrival-sleep-spans", "archive-runtime-a4", "sp1-improve-runs", "claude-feed-edits", "people-topics-edit", "snapshot-schedule-a7", "passkey-prompt-k5", "asr2-upgrade-requests", "bm1-conversation-bookmark-owner-override", "cs2-not-conversation", "topic-summary-pt1c", "spk1-voice-clusters", "tp1-transcription-checkpoint", "cst1-spend-and-topic-inputs", "cla1-claude-provider", "rule1-processing-intervals", "stc1-provider-speaker-hints", "aiq2-word-timings", "nc1-owner-labels", "np1-non-person-voices", "org1-collections", "bnds2-place-context", "calb1-calendar-events", "ctx1-transcription-pass", "askr-recap-actions", "aska1-screen-routes", "aska4-people-actions", "tpla-recap-templates", "aska5-topic-actions", "aska6-local-preferences", "aska7-capture-actions", "aska8-local-imports-files", "aska9-people-deletion", "tplb-rule-templates", "tplc-ask-template", "edt1-owner-corrections", "ppl3-voice-evidence", "tpl2-template-results", "enr1-voice-enrollment", "cel1-cellular-backup-default-on", "nx6-grok-voice-assistant", "tpl3-template-management", "aiq3-ask-edit-kinds", "aiq1-final-recaps", "aiq1-write-once", "aiq1-day-recap-dirty", "enr2-journal-voice-sample-deletes", "ask1-error-detail", "rv1-recap-versions", "map1-places", "gpt1-openai-runs", "ppl4-owner-person-links", "rv2-recap-version-snapshot-seq", "rv3-recap-version-regroup", "rel1-related-links", "ctx2-link-anchors", "prf1-profiles", "prf1-learning-jobs", "ctxi1-person-contact", "ctxi2-photos", "siri273-ask-action-applied-at", "ctxi1-reminders-completion-synced", "loc6-place-business-checked", "ce0-boundary-observation", "ce1-close-timing", "spk4-speaker-hold", "spk4-diarization-failures-reset", "ctf1-cloud-failure-detail", "spk5-speaker-hold-job-span", "cor1-transcript-corrections", "rn1-recap-version-rename", "srv1-server-processing", "srv2-enrollment-forget", "srv3-hosted-audio", "srv4-hosted-upload-conflicts", "lcl2-cloud-retry-after-offline", "vf1-voice-fill", "rule2-backed-up-rules", "rule3-durable-defaults-marker", "org2-color-tags", "perf1-job-input-job-index", "imp1-owner-importance", "pph1-person-photos", "calu2-calendar-place-and-all-day", "rout4-routine-recap-model", "rout5-routine-filing", "tgrp1-topic-groups", "tpl4-default-is-the-format", "prf3-pet-suggestions", "rel2-link-taps", "audkeep1-audio-offload", "fgt1-hold-forget-sweep-rewrites", "fgt4-rehold-older-sweep-rewrites", "fgt5-recovery-gate", "fgt6-rematch-regrouped-recaps", "fgt8-recover-split-recaps", "fgt9-pin-backup-boundaries", "server-first-recap-handoff", "server-first-recap-expiry-authentication", "server-first-recap-cancellations", "server-first-recap-provider-refusal", "server-first-recap-batch", "server-first-recap-batch-origin", "server-first-recap-seal-intent", "server-first-recap-routine-window", "gem1-google-runs", "server-first-recap-late-audio-repair", "first-recap-attempt-route", "scan1-rollup-touch", "fn1-footnote-links", "ast1-person-assistant", "server-first-recap-incomplete-repair", "connector-recording-evidence", "pendant-rest-tail", "hosted-ask-exchanges", "CustodyRecordingIdentity.migration", "own-model-run-provider", "own-model-ask-exchanges"])
        }
    }
    func testChosenBoundsMigrationBackfillsShippedRowsAndInitializesLegacyInserts() throws {
        let path = try temporaryRoot().appendingPathComponent("shipped-v2.sqlite").path
        let old = try DatabaseQueue(path: path)
        try old.write { db in
            // Use the whole shipped predecessor: later migrations legitimately read its engine catalog.
            try db.execute(sql: Self.v1SQL + ProcessingSchemaTests.v2SQL)
            try db.execute(sql: """
                CREATE TABLE grdb_migrations(identifier TEXT NOT NULL PRIMARY KEY);
                INSERT INTO grdb_migrations VALUES('v1-capture-and-transcripts'),('v2-transcript-provenance');
                INSERT INTO segment(id,start_time) VALUES(1,0);
                INSERT INTO forgotten_range(id,segment_id,start_time,end_time) VALUES(1,1,100,140);
                """)
        }
        try old.close()
        let migrated = try RecapDatabase(path: path)
        try migrated.queue.write { db in
            let columns = try db.columns(in: "forgotten_range").map(\.name)
            XCTAssertTrue(columns.contains("chosen_start"))
            XCTAssertTrue(columns.contains("chosen_end"))
            guard columns.contains("chosen_start"),columns.contains("chosen_end") else { return }
            XCTAssertEqual(try Int64.fetchOne(db,sql: "SELECT chosen_start FROM forgotten_range WHERE id=1"),100)
            XCTAssertEqual(try Int64.fetchOne(db,sql: "SELECT chosen_end FROM forgotten_range WHERE id=1"),140)
            try db.execute(sql: "INSERT INTO forgotten_range(id,segment_id,start_time,end_time,chosen_start,chosen_end) VALUES(2,1,200,220,NULL,NULL)")
            XCTAssertEqual(try Int64.fetchOne(db,sql: "SELECT chosen_start FROM forgotten_range WHERE id=2"),200)
            XCTAssertEqual(try Int64.fetchOne(db,sql: "SELECT chosen_end FROM forgotten_range WHERE id=2"),220)
            try db.execute(sql: "UPDATE forgotten_range SET start_time=180,end_time=240 WHERE id=2")
            XCTAssertEqual(try Int64.fetchOne(db,sql: "SELECT chosen_start FROM forgotten_range WHERE id=2"),200,"hull updates never replace chosen bounds")
            XCTAssertEqual(try Int64.fetchOne(db,sql: "SELECT chosen_end FROM forgotten_range WHERE id=2"),220)
        }
    }
    func testOutboxFailureRollsBackChunksRunAndCursor() throws {
        let root = try temporaryRoot(), database = try RecapDatabase(path: ":memory:")
        let repository = try TranscriptRepository(database: database,root: root)
        try database.queue.write { db in
            try db.execute(sql: "INSERT INTO segment(id,start_time) VALUES(1,100); INSERT INTO transcription_progress(segment_id) VALUES(1)")
            try db.execute(sql: "CREATE TRIGGER fail_outbox BEFORE INSERT ON transcript_change BEGIN SELECT RAISE(ABORT,'fixture'); END")
        }
        XCTAssertThrowsError(try repository.commit(segment: 1,frameCount: 1,results:[TimedTranscript(startUnixMilliseconds:100000,endUnixMilliseconds:100020,text:"atomic",engine:"fixture",isFinal:true)]))
        try database.queue.read { db in
            XCTAssertEqual(try Int.fetchOne(db,sql:"SELECT count(*) FROM transcript_chunk"),0)
            XCTAssertEqual(try Int.fetchOne(db,sql:"SELECT count(*) FROM transcript_run"),0)
            XCTAssertEqual(try Int.fetchOne(db,sql:"SELECT frame_count FROM transcription_progress"),0)
        }
    }
    func testUIDInsertTriggerCurrentUniquenessAndNoChunkForeignKeys() throws {
        let database = try RecapDatabase(path: ":memory:")
        try database.queue.write { db in
            try db.execute(sql: "INSERT INTO segment(start_time,audio_path) VALUES(1,'audio/1-AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE.opuslog')")
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT uid FROM segment"), "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee")
            try db.execute(sql: "INSERT INTO transcript_run(segment_id,engine_id,state,started_at) VALUES(1,1,'current',123)")
            XCTAssertThrowsError(try db.execute(sql: "INSERT INTO transcript_run(segment_id,engine_id,state,started_at) VALUES(1,1,'current',124)"))
            for table in try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type='table'") {
                XCTAssertFalse(try db.foreignKeys(on: table).contains { $0.destinationTable == "transcript_chunk" })
            }
        }
    }
    func testSilentAndWordBatchesHaveAtomicProvenanceAndOutbox() throws {
        let root = try temporaryRoot(), database = try RecapDatabase(path: ":memory:")
        let repository = try TranscriptRepository(database: database, root: root)
        try database.queue.write { db in
            try db.execute(sql: "INSERT INTO segment(id,start_time) VALUES(1,100); INSERT INTO transcription_progress(segment_id) VALUES(1)")
        }
        try repository.commit(segment: 1, frameCount: 1, results: [])
        try database.queue.read { db in
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM transcript_run WHERE state='current'"), 1)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM transcript_change"), 0)
        }
        try repository.commit(segment: 1, frameCount: 2, results: [TimedTranscript(startUnixMilliseconds: 100020, endUnixMilliseconds: 100040, text: "word", engine: "test", isFinal: true)])
        try database.queue.read { db in
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM transcript_chunk WHERE run_id IS NOT NULL AND engine_id IS NOT NULL AND created_at>0"), 1)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM transcript_change WHERE kind='added' AND start_time=100020 AND end_time=100040 AND typeof(created_at)='integer'"), 1)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT frame_count FROM transcription_progress"), 2)
        }
    }
}
