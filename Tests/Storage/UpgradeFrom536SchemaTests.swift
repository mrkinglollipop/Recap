import XCTest
import GRDB
@testable import Recap

/// MG1b: this fixture reproduces the schema with v1-capture-and-transcripts, v2-transcript-provenance and
/// v2-forget-chosen-bounds. It runs the real migrator, fills every table, then opens the database as the app does
/// and checks nothing is lost or moved aside.
final class UpgradeFrom536SchemaTests: XCTestCase {
    /// MRGM2: 22c150c (20261114.536) ends at ctx1, unlike the older 20261112.536
    /// fixture below. Its 42 migration bodies are unchanged through that boundary.
    func testMorning536UpgradePreservesStoredRowsAndEveryMergedActionKind() throws {
        let path = try temporaryRoot().appendingPathComponent("morning.sqlite").path
        let old = try RecapDatabase(path: path, stopAfter: "ctx1-transcription-pass")
        try old.queue.write { db in
            try fill(db)
            try db.execute(sql: """
                INSERT INTO conversation(id,start_time,end_time,day,state) VALUES(1,1700000100500,1700000160250,'2023-11-14','closed');
                INSERT INTO job(id,job_key,generation,kind,target,input_rev,reason,route,state,provider,model,effort,prompt_version,schema_version,created_at,updated_at,request_body,response_body)
                  VALUES(1,'paid-key','paid-generation','extract','1',0,'new','live','done','anthropic','claude-opus-5-5','medium',8,3,1,2,X'010203',X'040506');
                INSERT INTO job_input(job_id,start_time,end_time) VALUES(1,1700000100500,1700000160250);
                INSERT INTO job_attempt(job_id,started_at,outcome,cost_microusd) VALUES(1,1,'ok',40000);
                INSERT INTO run(id,job_id,kind,target,input_rev,provider,model,prompt_version,schema_version,origin,finished_at)
                  VALUES(1,1,'extract','1',0,'anthropic','claude-opus-5-5',8,3,'cloud',2);
                UPDATE conversation SET run_id=1 WHERE id=1;
                INSERT INTO summary(scope,scope_key,body,input_rev,run_id) VALUES('conversation','1','{"title":"Keep this recap","gist":"Old format"}',0,1);
                INSERT INTO person(id,name) VALUES(2,'Dan');
                INSERT INTO thread(id,title) VALUES(3,'Deck');
                INSERT INTO item(id,uid,conversation_id,run_id,kind,text,person_id,thread_id,confidence)
                  VALUES(1,'kept-item',1,1,'fact','Owner-edited fact',2,3,'high');
                INSERT INTO item_source(item_id,segment_id,start_time,end_time,quote) VALUES(1,1,1700000100500,1700000104000,'blue notebook');
                INSERT INTO owner_action(uid,kind,at,item_uid,payload,replayed_at) VALUES('kept-edit','edit',3,'kept-item','{"text":"Owner-edited fact"}',3);
                INSERT INTO collection(id,uid,name,created_at) VALUES(1,'kept-collection','Keep these',1);
                INSERT INTO collection_item(collection_id,conversation_id,added_at) VALUES(1,1,1);
                INSERT INTO rule_processing_interval(id,rule_id,start_time,end_time,private_level,transcriber,priority,until_conversation_end)
                  VALUES(50,'private-rule',100,200,'noCloudAI',NULL,0,0),(51,'cloud-rule',300,NULL,NULL,'cloud',1,1);
                INSERT INTO outside_import(id,uid,kind,door,recorded_at,time_source,state,created_at)
                  VALUES(4,'kept-import','text','paste',1700000900000,'now','ready',1);
                UPDATE segment SET kind='text',import_id=4 WHERE id=7;
                INSERT INTO ask_thread(id,title,created_at,updated_at) VALUES(1,'Keep Ask',1,1);
                INSERT INTO ask_exchange(id,uid,thread_id,scope_kind,question,asked_at) VALUES(1,'kept-exchange',1,'everything','Keep my cards',1);
                INSERT INTO ask_action(uid,exchange_id,kind,title,state,target,detail) VALUES('old-reminder',1,'reminder','Kept reminder','added','payload','receipt');
                """)
        }
        let names = try old.queue.read { try tables($0).filter { $0 != "change_seq" } }
        var columns: [String: [String]] = [:], before: [String: [[DatabaseValue]]] = [:]
        try old.queue.read { db in
            XCTAssertEqual(try ids(db).count, try MigrationTestOrder.through("ctx1-transcription-pass").count)
            for name in names {
                columns[name] = try db.columns(in: name).map(\.name)
                before[name] = try dump(db, name)
            }
        }
        try old.queue.close()
        // The shipped opener was a rollback-journal DatabaseQueue. Materialize that
        // exact journal format before testing the pool's first open.
        let shippedQueue = try DatabaseQueue(path: path)
        try shippedQueue.writeWithoutTransaction { db in
            XCTAssertEqual(try String.fetchOne(db, sql: "PRAGMA journal_mode=DELETE"), "delete")
        }
        try shippedQueue.close()
        for _ in 0..<2 {
            let current = try RecapDatabase(path: path)
            XCTAssertTrue(current.queue is DatabasePool)
            XCTAssertEqual(current.openReport.journalMode, "wal")
            try current.queue.read { db in
                XCTAssertEqual(try ids(db).count, try MigrationTestOrder.all().count)
                for name in names {
                    XCTAssertEqual(try dump(db, name, columns: columns[name]), before[name], "\(name) lost or changed stored rows")
                }
                XCTAssertTrue(try Row.fetchAll(db, sql: "PRAGMA foreign_key_check").isEmpty)
            }
            try current.queue.close()
            // Rollback compatibility: the older build's DatabaseQueue opener can
            // still read every original row and write the same file after WAL.
            let older = try DatabaseQueue(path: path)
            try older.read { db in
                for name in names {
                    XCTAssertEqual(try dump(db, name, columns: columns[name]), before[name])
                }
                XCTAssertEqual(try String.fetchOne(db, sql: "PRAGMA integrity_check"), "ok")
            }
            try older.write { try $0.execute(sql: "UPDATE connection_event SET detail=detail") }
            try older.close()
        }
        // Fill the pre-TPLC live schema with every prior kind, including an opened ASKA1
        // card. TPLC must retain these rows and accept its new kind without losing a trigger.
        let live = try RecapDatabase(path: path + ".kinds", stopAfter: "tplb-rule-templates")
        try live.queue.write { db in
            try db.execute(sql: "INSERT INTO ask_thread(id,title,created_at,updated_at) VALUES(1,'Kinds',1,1); INSERT INTO ask_exchange(id,uid,thread_id,scope_kind,question,asked_at) VALUES(1,'kinds',1,'everything','Kinds',1)")
            let kinds = Set(AskTools.definitions.map(\.name)).subtracting(["search", "list", "read", "sql", "read_capture_rules", "save_recap_template", "create_reminder", "create_event"])
                .subtracting(RecapDatabase.askEditKinds).union(["reminder", "event"])
            for kind in kinds.sorted() {
                try db.execute(sql: "INSERT INTO ask_action(uid,exchange_id,kind,title,state) VALUES(?,1,?,?,'opened')", arguments: [kind, kind, kind])
            }
        }
        // SIRI273 adds applied_at after tplb, so compare the columns both schemas have.
        let actionColumns = "uid,exchange_id,kind,title,start,end,target,state,detail"
        let actionRows = try live.queue.read { try Row.fetchAll($0, sql: "SELECT \(actionColumns) FROM ask_action ORDER BY uid") }
        try live.queue.close()
        let final = try RecapDatabase(path: path + ".kinds")
        try final.queue.write { db in
            XCTAssertEqual(try Row.fetchAll(db, sql: "SELECT \(actionColumns) FROM ask_action ORDER BY uid"), actionRows)
            try db.execute(sql: "INSERT INTO ask_action(uid,exchange_id,kind,title) VALUES('new-template',1,'save_recap_template','Template')")
            // AIQ3's edit kinds arrive in a later migration than tplb; the upgraded CHECK accepts each.
            for kind in RecapDatabase.askEditKinds {
                try db.execute(sql: "INSERT INTO ask_action(uid,exchange_id,kind,title) VALUES(?,1,?,?)", arguments: ["edit-" + kind, kind, kind])
            }
            let seq = try Int.fetchOne(db, sql: "SELECT value FROM change_seq")!
            try db.execute(sql: "UPDATE ask_action SET title='Still tracked' WHERE uid='new-template'")
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT value FROM change_seq"), seq + 1)
        }
    }
    static let shipped = ["v1-capture-and-transcripts", "v2-transcript-provenance", "v2-forget-chosen-bounds"]
    /// Every table that exists at v2-forget-chosen-bounds (FTS shadow tables excluded; the FTS is checked by search).
    static let filledTables = ["bookmark", "connection_event", "forgotten_range", "segment", "stt_engine",
                               "transcript_change", "transcript_chunk", "transcript_run",
                               "transcription_progress", "transcription_skip_file"]

    func temporaryRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("mg1b-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }
    private func ids(_ db: Database) throws -> [String] {
        try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations ORDER BY identifier")
    }
    private func tables(_ db: Database) throws -> [String] {
        try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' AND name NOT LIKE 'transcript_fts%' AND name<>'grdb_migrations' ORDER BY name")
    }
    /// Rows of `table` over the given columns (or all columns when nil), ordered by rowid.
    private func dump(_ db: Database, _ table: String, columns: [String]? = nil) throws -> [[DatabaseValue]] {
        let names = try columns ?? db.columns(in: table).map(\.name)
        let rows = try Row.fetchAll(db, sql: "SELECT \(names.joined(separator: ",")) FROM \(table) ORDER BY rowid")
        return rows.map { row in names.map { row[$0] } }
    }
    private func counts(_ db: Database, _ names: [String]) throws -> [String: Int] {
        var result: [String: Int] = [:]
        for name in names { result[name] = try Int.fetchOne(db, sql: "SELECT count(*) FROM \(name)")! }
        return result
    }

    private func fill(_ db: Database) throws {
        let uid = { (n: Int) in String(format: "AAAAAAAA-BBBB-CCCC-DDDD-%012d", n) }
        // segments: sealed with end, still open (NULL end_time), and one with no audio file (NULL audio_path).
        try db.execute(sql: "INSERT INTO segment(id,start_time,end_time,audio_path,codec) VALUES(?,?,?,?,21)", arguments: [1, 1_700_000_100.5, 1_700_000_160.25, "audio/live/1700000100500-\(uid(1)).opuslog"])
        try db.execute(sql: "INSERT INTO segment(id,start_time,end_time,audio_path,codec) VALUES(?,?,?,?,21)", arguments: [2, 1_700_000_300.0, nil, "audio/live/1700000300000-\(uid(2)).opuslog"])
        try db.execute(sql: "INSERT INTO segment(id,start_time,end_time,audio_path,codec) VALUES(?,?,?,?,21)", arguments: [7, 1_700_000_900.0, 1_700_000_905.0, nil])
        try db.execute(sql: "INSERT INTO segment(id,start_time,end_time,audio_path,codec,forget_mutations) VALUES(?,?,?,?,21,2)", arguments: [9, 1_700_001_000.0, 1_700_001_030.0, "audio/import/1700001000000-\(uid(9)).opuslog"])
        try db.execute(sql: "INSERT INTO connection_event(time,kind,detail,app_state) VALUES(1700000000.0,'connected','pendant','active'),(1700000050.5,'disconnected','','background')")
        try db.execute(sql: "INSERT INTO bookmark(segment_id,time,label) VALUES(1,1700000120.0,'budget call'),(NULL,1700000200.0,''),(9,1700001010.0,'second')")
        try db.execute(sql: "INSERT INTO transcription_progress(segment_id,frame_count,consumed_file_size,sealed,consumed_through_ms,draft_failures) VALUES(1,3000,48000,1,1700000160250,0),(2,120,NULL,0,NULL,1),(9,1500,NULL,1,1700001030000,0)")
        try db.execute(sql: "INSERT INTO transcription_skip_file(audio_path) VALUES('audio/live/garbage.opuslog'),('audio/import/short.opuslog')")
        try db.execute(sql: "INSERT INTO stt_engine(engine,model,quantization,version,rank) VALUES('qwen3-asr','Qwen3-ASR-0.6B','mlx-4bit','speech-swift abc123; hf@rev1; lang en',20)")
        let apple = try Int64.fetchOne(db, sql: "SELECT id FROM stt_engine WHERE engine='apple-speech' ORDER BY id LIMIT 1")
        let qwen = try Int64.fetchOne(db, sql: "SELECT id FROM stt_engine WHERE engine='qwen3-asr'")
        let now: Int64 = 1_700_000_200_000
        try db.execute(sql: "INSERT INTO transcript_run(id,segment_id,engine_id,state,started_at,finished_at,audio_seconds,compute_seconds,pieces,rejected_pieces,error) VALUES(11,1,?,'current',?,?,60.5,12.25,3,0,NULL),(12,2,?,'building',?,NULL,NULL,NULL,1,0,NULL),(13,9,?,'superseded',?,?,30,5,2,1,'E_SHORT'),(14,9,?,'current',?,?,30,4,2,0,NULL)", arguments: [apple, now, now + 5_000, apple, now, qwen, now, now + 2_000, qwen, now + 3_000, now + 9_000])
        try db.execute(sql: """
            INSERT INTO transcript_chunk(id,segment_id,start_time,end_time,text,engine,run_id,engine_id,created_at) VALUES
            (101,1,1700000100.5,1700000104.0,'Let us review the blue notebook budget','Apple',11,\(apple!),1700000160.0),
            (102,1,1700000104.0,1700000110.25,'the launch moves to Thursday afternoon','Apple',11,\(apple!),1700000160.0),
            (103,2,1700000300.0,1700000302.0,'open segment partial words','Apple',12,\(apple!),1700000302.5),
            (104,9,1700001000.0,1700001008.0,'imported memo about the garden','Qwen',14,\(qwen!),1700001040.0),
            (105,9,1700001008.0,1700001015.5,'and the blue folder in the garage','Qwen',14,\(qwen!),1700001040.0),
            (106,7,1700000900.0,1700000900.0,'','Apple',NULL,NULL,0)
            """)
        try db.execute(sql: "INSERT INTO transcript_change(segment_id,kind,start_time,end_time,words_changed,created_at) VALUES(1,'added',1700000100500,1700000110250,1,1700000161000),(9,'replaced',1700001000000,1700001015500,0,1700001041000)")
        // forgotten ranges: explicit chosen bounds; omitted (trigger fills); an old-style row with rewrite columns NULL.
        try db.execute(sql: "INSERT INTO forgotten_range(id,segment_id,start_time,end_time,local_audio,rewrite_expected_size,rewrite_old_frames,rewrite_old_bytes,chosen_start,chosen_end) VALUES(21,1,1700000102000,1700000106000,'removed',900,200,4000,1700000101000,1700000107000)")
        try db.execute(sql: "INSERT INTO forgotten_range(id,segment_id,start_time,end_time) VALUES(22,9,1700001002000,1700001004000)")
        try db.execute(sql: "INSERT INTO forgotten_range(id,segment_id,start_time,end_time,local_audio,chosen_start,chosen_end) VALUES(23,2,1700000301000,1700000302000,'none',NULL,NULL)")
    }

    func testDatabaseWrittenByBuild536SchemaSurvivesTodaysChain() throws {
        let root = try temporaryRoot()
        let dbPath = root.appendingPathComponent("recap.sqlite").path

        // 1. Build at the 536 schema through the real migrator, then fill with plain SQL.
        var before: [String: [[DatabaseValue]]] = [:]
        var beforeColumns: [String: [String]] = [:]
        var beforeCounts: [String: Int] = [:]
        var beforeIDs: [String] = []
        do {
            let old = try RecapDatabase(path: dbPath, stopAfter: "v2-forget-chosen-bounds")
            try old.queue.write { try self.fill($0) }
            try old.queue.read { db in
                beforeIDs = try ids(db)
                XCTAssertEqual(beforeIDs, Self.shipped.sorted(), "fixture must sit exactly at the 536 migration set")
                XCTAssertEqual(try tables(db), Self.filledTables, "a table exists at the 536 schema that the fixture does not fill")
                for table in Self.filledTables {
                    beforeColumns[table] = try db.columns(in: table).map(\.name)
                    before[table] = try dump(db, table)
                }
                beforeCounts = try counts(db, Self.filledTables)
                for (table, count) in beforeCounts { XCTAssertGreaterThan(count, 0, "\(table) must have rows in the fixture") }
                // NULLs really are present where columns allow them.
                XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM segment WHERE end_time IS NULL"), 1)
                XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM segment WHERE audio_path IS NULL"), 1)
                XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM bookmark WHERE segment_id IS NULL"), 1)
                XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM forgotten_range WHERE rewrite_expected_size IS NULL"), 2)
            }
            let search = try old.search("blue")
            XCTAssertEqual(search.sorted(), ["Let us review the blue notebook budget", "and the blue folder in the garage"])
            try old.queue.close()
        }

        // 2. Open the same files the way the app does.
        var afterFirst: [String: [[DatabaseValue]]] = [:]
        var afterCounts: [String: Int] = [:]
        var currentChain: [String] = []
        do {
            let storage = try RecapStorage(root: root)
            try storage.database.queue.read { db in
                afterFirst = try Dictionary(uniqueKeysWithValues: try tables(db).map { ($0, try dump(db, $0)) })
                afterCounts = try counts(db, Self.filledTables)
                let after = try ids(db)
                for migration in Self.shipped { XCTAssertTrue(after.contains(migration), "\(migration) dropped from grdb_migrations") }
                currentChain = after
                // Old tables keep every row, with the same values in every old column.
                for table in Self.filledTables {
                    let old = try XCTUnwrap(before[table])
                    let kept = try dump(db, table, columns: try XCTUnwrap(beforeColumns[table]))
                    if table == "stt_engine" {
                        // A later migration (imports) legitimately seeds the 'text-import' engine row; every old row stays.
                        XCTAssertEqual(kept.count, old.count + 1, "stt_engine: only the text-import seed may be added")
                        XCTAssertEqual(Array(kept.prefix(old.count)), old, "stt_engine old rows changed")
                        XCTAssertEqual(try String.fetchAll(db, sql: "SELECT engine FROM stt_engine ORDER BY id").last, "text-import")
                        continue
                    }
                    XCTAssertEqual(kept.count, old.count, "\(table) row count changed")
                    XCTAssertEqual(kept, old, "\(table) old-column values changed")
                }
                // Key columns, spelled out.
                XCTAssertEqual(try Int64.fetchAll(db, sql: "SELECT id FROM segment ORDER BY id"), [1, 2, 7, 9])
                XCTAssertEqual(try Double.fetchAll(db, sql: "SELECT start_time FROM segment ORDER BY id"), [1_700_000_100.5, 1_700_000_300.0, 1_700_000_900.0, 1_700_001_000.0])
                XCTAssertEqual(try Int64.fetchAll(db, sql: "SELECT id FROM transcript_chunk ORDER BY id"), [101, 102, 103, 104, 105, 106])
                XCTAssertEqual(try String.fetchAll(db, sql: "SELECT text FROM transcript_chunk ORDER BY id"),
                               ["Let us review the blue notebook budget", "the launch moves to Thursday afternoon", "open segment partial words",
                                "imported memo about the garden", "and the blue folder in the garage", ""])
                XCTAssertEqual(try Double.fetchAll(db, sql: "SELECT start_time FROM transcript_chunk ORDER BY id"),
                               [1_700_000_100.5, 1_700_000_104.0, 1_700_000_300.0, 1_700_001_000.0, 1_700_001_008.0, 1_700_000_900.0])
                XCTAssertEqual(try Int64.fetchAll(db, sql: "SELECT id FROM forgotten_range ORDER BY id"), [21, 22, 23])
            }
            // FTS still answers over the migrated rows.
            XCTAssertEqual(try storage.database.search("blue").sorted(), ["Let us review the blue notebook budget", "and the blue folder in the garage"])
            try storage.database.queue.close()
        }
        // Not moved aside.
        let beside = try FileManager.default.contentsOfDirectory(atPath: root.path)
        XCTAssertFalse(beside.contains { $0.hasPrefix("recap.v1-dev-") }, "database was moved aside: \(beside)")
        XCTAssertTrue(beside.contains("recap.sqlite"))

        // Today's chain, from a fresh database.
        let freshPath = try temporaryRoot().appendingPathComponent("fresh.sqlite").path
        let fresh = try RecapDatabase(path: freshPath)
        let todays = try fresh.queue.read { try ids($0) }
        XCTAssertGreaterThan(todays.count, Self.shipped.count)
        XCTAssertEqual(currentChain, todays, "upgraded database must hold exactly today's chain")
        for migration in Self.shipped { XCTAssertTrue(currentChain.contains(migration)) }

        // 3. A second open changes nothing.
        do {
            let storage = try RecapStorage(root: root)
            try storage.database.queue.read { db in
                let again = try Dictionary(uniqueKeysWithValues: try tables(db).map { ($0, try dump(db, $0)) })
                XCTAssertEqual(Set(again.keys), Set(afterFirst.keys))
                for (table, rows) in afterFirst { XCTAssertEqual(again[table], rows, "\(table) changed on second open") }
                XCTAssertEqual(try ids(db), currentChain)
            }
            try storage.database.queue.close()
        }
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: root.path).contains { $0.hasPrefix("recap.v1-dev-") })

        // Evidence for the report.
        let lines = Self.filledTables.map { "\($0): \(beforeCounts[$0] ?? -1) -> \(afterCounts[$0] ?? -1)" }
        print("MG1B-COUNTS " + lines.joined(separator: "; "))
        print("MG1B-MIGRATIONS-BEFORE \(beforeIDs)")
        print("MG1B-MIGRATIONS-AFTER \(currentChain)")
    }
}
