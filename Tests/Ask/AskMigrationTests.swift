import XCTest
import GRDB
@testable import Recap

final class AskMigrationTests: XCTestCase {
    /// Children first, so a drop never trips a foreign key.
    static let askTables = ["ask_action", "ask_attachment", "made_item_input", "made_item_source", "made_item", "ask_exchange_input", "ask_exchange_source", "ask_attempt", "ask_exchange", "ask_thread", "made_purge"]
    static let askIndexes = ["ask_action_exchange", "ask_exchange_thread", "ask_thread_updated", "ask_exchange_source_time", "made_item_created", "made_item_source_time", "ask_attempt_started",
                             "ask_exchange_input_span", "made_item_input_span", "ask_exchange_input_person", "ask_exchange_input_topic", "made_item_input_person", "made_item_input_topic",
                             "ask_exchange_input_exchange", "made_item_input_made", "ask_attempt_exchange", "made_item_exchange",
                             "ask_exchange_scope_topic", "ask_exchange_scope_person", "made_item_origin_topic", "made_item_origin_person"]
    static let predecessors = ["v1-capture-and-transcripts", "v2-transcript-provenance", "v2-forget-chosen-bounds", "v3-processing", "v4-archive", "imports"]
    static let times: [String: [String]] = [
        "ask_thread": ["created_at", "updated_at"], "ask_exchange": ["scope_start", "scope_end", "asked_at", "answered_at"],
        "ask_exchange_source": ["start_time", "end_time"], "ask_exchange_input": ["start_time", "end_time"],
        "made_item_source": ["start_time", "end_time"], "made_item_input": ["start_time", "end_time"],
        "made_item": ["created_at", "renamed_at", "retained_until"], "made_purge": ["requested_at"], "ask_attempt": ["started_at", "ended_at"]]

    private func temporaryPath() throws -> String {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory.appendingPathComponent("imports.sqlite").path
    }
    private func schema(_ db: Database, excludingAsk: Bool) throws -> [Row] {
        let rows = try Row.fetchAll(db, sql: "SELECT type,name,tbl_name,sql FROM sqlite_master ORDER BY type,name")
        guard excludingAsk else { return rows }
        return rows.filter { !Self.askTables.contains($0["tbl_name"] as String) }
    }
    /// Integration migrations that landed after F1 in the merged tree (L1). The fixture removes only `v5-ask`, so these stay applied
    /// and GRDB appends `v5-ask` after them when the database reopens.
    /// IM3: `imports-lanes` adds `segment_id` to the two Ask input tables. Re-running `v5-ask` after it brings
    /// those tables back without the column, which is acceptable here: the schema comparison excludes Ask tables.
    private static func landedAfterAsk() throws -> [String] {
        let removed = Set(["v5-ask", "ask-agent", "ask-attachments", "ask-actions"])
        return try MigrationTestOrder.all().filter { !predecessors.contains($0) && !removed.contains($0) }
    }
    private static let predecessorRows = ["segment", "transcript_chunk", "conversation", "person", "thread", "run", "item", "item_source", "outside_import", "owner_action", "stt_engine", "transcript_change", "forget_clock"]
    private func rows(_ db: Database) throws -> [[Row]] {
        try Self.predecessorRows.map { try Row.fetchAll(db, sql: "SELECT * FROM \($0) ORDER BY rowid") }
    }

    /// Row F1: a database stopped at the previous migration (`imports`, not the doc's `v4-archive`)
    /// gains `v5-ask` last, keeps every predecessor row and object byte for byte, and a second open is a no-op.
    func testMigratesAFixtureStoppedAtImportsAndKeepsEveryPredecessor() throws {
        let path = try temporaryPath()
        let fixture = try RecapDatabase(path: path)
        try fixture.queue.write { db in
            for table in Self.askTables { try db.execute(sql: "DROP TABLE \(table)") }
            try db.execute(sql: "DELETE FROM grdb_migrations WHERE identifier IN ('v5-ask','ask-agent','ask-attachments','ask-actions')")
        }
        try fixture.queue.read { db in
            XCTAssertEqual(try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations ORDER BY rowid"), try Self.predecessors + Self.landedAfterAsk())
            for table in Self.askTables { XCTAssertFalse(try db.tableExists(table), table) }
            let indexes = try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type='index'")
            for name in Self.askIndexes { XCTAssertFalse(indexes.contains(name), name) }
        }
        try fixture.queue.write { db in
            try db.execute(sql: """
                INSERT INTO outside_import(id,uid,kind,door,recorded_at,time_source,state,created_at) VALUES(4,'import-uid','text','paste',1700000000000,'now','ready',1700000000001);
                INSERT INTO segment(id,start_time,end_time,uid,kind,import_id) VALUES(7,1700000000,1700000010,'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee','text',4);
                INSERT INTO transcript_chunk(id,segment_id,start_time,end_time,text,engine) VALUES(9,7,1700000000,1700000002,'kept amber words','fixture');
                INSERT INTO conversation(id,start_time,end_time,day,state) VALUES(1,1700000000000,1700000010000,'2023-11-14','closed');
                INSERT INTO person(id,name) VALUES(2,'Dan');
                INSERT INTO thread(id,title) VALUES(3,'Deck');
                INSERT INTO run(id,kind,target,input_rev,provider,model,prompt_version,schema_version,origin,finished_at) VALUES(1,'extract','1',0,'xai','fixture',1,1,'cloud',5);
                INSERT INTO item(id,uid,conversation_id,run_id,kind,text,person_id,thread_id,confidence) VALUES(1,'item-uid',1,1,'fact','Kept',2,3,'high');
                INSERT INTO item_source(item_id,segment_id,start_time,end_time,quote) VALUES(1,7,1700000000000,1700000002000,'kept amber words');
                INSERT INTO owner_action(uid,kind,at,item_uid,payload,uploaded_at,replayed_at) VALUES
                  ('a-edit','edit',10,'item-uid','{"text":"Kept"}',11,10),('a-forget','forget',12,NULL,'{"ranges":[]}',NULL,12),
                  ('a-import','import',13,NULL,'{}',NULL,13),('a-rename','made-rename',14,NULL,'{"made_uid":"m","sources":[],"title":"T"}',NULL,NULL);
                """)
        }
        let (schemaBefore, rowsBefore, journalSQL) = try fixture.queue.read { db in
            (try schema(db, excludingAsk: false), try rows(db), try String.fetchOne(db, sql: "SELECT sql FROM sqlite_master WHERE name='owner_action'"))
        }
        try fixture.queue.close()

        let migrated = try RecapDatabase(path: path)
        let after = try migrated.queue.read { db -> [Row] in
            XCTAssertEqual(try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations ORDER BY rowid"), try Self.predecessors + Self.landedAfterAsk() + ["v5-ask", "ask-agent", "ask-attachments", "ask-actions"])
            XCTAssertEqual(try rows(db), rowsBefore)
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT sql FROM sqlite_master WHERE name='owner_action'"), journalSQL)
            XCTAssertEqual(try schema(db, excludingAsk: true), schemaBefore)
            for table in Self.askTables {
                XCTAssertTrue(try db.tableExists(table), table)
                XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM \(table)"), 0, table)
            }
            let indexes = try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type='index'")
            for name in Self.askIndexes { XCTAssertTrue(indexes.contains(name), name) }
            XCTAssertEqual(try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type='trigger' AND tbl_name IN (\(Self.askTables.map { "'\($0)'" }.joined(separator: ",")))"), [])
            XCTAssertEqual(try Int.fetchOne(db, sql: "PRAGMA secure_delete"), 1)
            return try schema(db, excludingAsk: false)
        }
        try migrated.queue.close()
        let reopened = try RecapDatabase(path: path)
        try reopened.queue.read { db in
            XCTAssertEqual(try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations ORDER BY rowid"), try Self.predecessors + Self.landedAfterAsk() + ["v5-ask", "ask-agent", "ask-attachments", "ask-actions"])
            XCTAssertEqual(try schema(db, excludingAsk: false), after)
            XCTAssertEqual(try rows(db), rowsBefore)
        }
    }

    /// Fix 1: AskStore's reads and every ON DELETE CASCADE / SET NULL child lookup use an index, not a scan.
    func testChildLookupsByOwnerColumnUseAnIndex() throws {
        let database = try RecapDatabase(path: ":memory:")
        let lookups = [("ask_exchange_input", "exchange_id", "ask_exchange_input_exchange"), ("made_item_input", "made_item_id", "made_item_input_made"),
                       ("ask_attempt", "exchange_id", "ask_attempt_exchange"), ("made_item", "exchange_id", "made_item_exchange"),
                       ("ask_exchange", "scope_topic_id", "ask_exchange_scope_topic"), ("ask_exchange", "scope_person_id", "ask_exchange_scope_person"),
                       ("made_item", "origin_topic_id", "made_item_origin_topic"), ("made_item", "origin_person_id", "made_item_origin_person"),
                       ("ask_exchange_input", "person_id", "ask_exchange_input_person"), ("ask_exchange_input", "topic_id", "ask_exchange_input_topic"),
                       ("made_item_input", "person_id", "made_item_input_person"), ("made_item_input", "topic_id", "made_item_input_topic")]
        try database.queue.read { db in
            for (table, column, index) in lookups {
                let plan = try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN SELECT * FROM \(table) WHERE \(column)=?", arguments: [1]).map { $0["detail"] as String }.joined(separator: " | ")
                XCTAssertTrue(plan.contains("USING INDEX \(index)") || plan.contains("USING COVERING INDEX \(index)"), "\(table).\(column): \(plan)")
                let leading = try Row.fetchAll(db, sql: "PRAGMA index_info(\(index))").first.map { $0["name"] as String }
                XCTAssertEqual(leading, column, index)
            }
        }
    }

    func testExactColumnsIntegerTimeDeclarationsAndNoChunkForeignKey() throws {
        let database = try RecapDatabase(path: ":memory:")
        let columns: [String: [String]] = [
            "ask_attachment": ["exchange_id", "position", "uid", "name", "mime_type", "bytes"],
            "ask_action": ["uid", "exchange_id", "kind", "title", "start", "end", "target", "state", "detail", "applied_at"],
            "ask_thread": ["id", "title", "created_at", "updated_at"],
            "ask_exchange": ["id", "uid", "thread_id", "scope_kind", "scope_start", "scope_end", "scope_topic_id", "scope_person_id", "scope_label", "question", "answer", "state", "engine", "sent_lines", "asked_at", "answered_at", "hosted", "own_model_selection"],
            "ask_exchange_source": ["exchange_id", "ref", "segment_id", "start_time", "end_time", "quote"],
            "ask_exchange_input": ["exchange_id", "kind", "start_time", "end_time", "person_id", "topic_id", "segment_id"],
            "made_item": ["id", "uid", "kind", "title", "spec", "spec_version", "exchange_id", "origin_topic_id", "origin_person_id", "created_at", "renamed_at", "format", "filename", "content", "retained_until"],
            "made_item_source": ["made_item_id", "ref", "segment_id", "start_time", "end_time", "quote"],
            "made_item_input": ["made_item_id", "start_time", "end_time", "person_id", "topic_id", "segment_id"],
            "made_purge": ["path", "requested_at"],
            "ask_attempt": ["id", "exchange_id", "provider", "model", "started_at", "ended_at", "outcome", "input_tokens", "cached_tokens", "output_tokens", "reasoning_tokens", "cost_microusd", "cost_source", "response_id", "account_id", "paid_provider", "paid_model", "cache_write_tokens", "purpose", "error_detail"]]
        try database.queue.read { db in
            for table in Self.askTables {
                XCTAssertEqual(try db.columns(in: table).map(\.name), columns[table], table)
                XCTAssertFalse(try db.foreignKeys(on: table).contains { $0.destinationTable == "transcript_chunk" }, table)
                for name in Self.times[table] ?? [] {
                    XCTAssertEqual(try db.columns(in: table).first { $0.name == name }?.type.uppercased(), "INTEGER", "\(table).\(name)")
                }
            }
            // SIRI273: when a card was applied, in epoch milliseconds like the other Ask times.
            XCTAssertEqual(try db.columns(in: "ask_action").first { $0.name == "applied_at" }?.type.uppercased(), "INTEGER")
            // Ask shares the Spend ledger columns. The server refusal marker is extraction-only.
            let attempts = try db.columns(in: "job_attempt").map(\.name)
            XCTAssertTrue(attempts.contains("server_refused"))
            XCTAssertFalse(try db.columns(in: "ask_attempt").contains { $0.name == "server_refused" })
            XCTAssertFalse(try db.columns(in: "ask_attempt").contains { $0.name == "server_purchase" })
            let ledger = attempts.filter { !["id", "job_id", "server_refused", "server_purchase"].contains($0) }
            XCTAssertEqual(try db.columns(in: "ask_attempt").map(\.name).filter { ledger.contains($0) }, ledger)
        }
    }

    private func referenceFixture(_ db: Database) throws {
        try db.execute(sql: """
            INSERT INTO segment(id,start_time,uid) VALUES(1,100,'segment-one');
            INSERT INTO person(id,name) VALUES(2,'Dan'); INSERT INTO thread(id,title) VALUES(3,'Deck');
            INSERT INTO ask_thread(id,title,created_at,updated_at) VALUES(1,'Thread',1,1);
            INSERT INTO ask_exchange(uid,id,thread_id,scope_kind,question,asked_at) VALUES(lower(hex(randomblob(16))),1,1,'everything','q',1);
            INSERT INTO made_item(id,uid,kind,title,spec,spec_version,created_at) VALUES(1,'made-one','chart','Chart','{}',1,1);
            """)
    }

    func testForeignKeysAndChecksRefuseBadRowsAndAcceptEveryValidValue() throws {
        let database = try RecapDatabase(path: ":memory:")
        try database.queue.write { db in
            try referenceFixture(db)
            for sql in [
                "INSERT INTO ask_exchange(uid,thread_id,scope_kind,question,asked_at) VALUES(lower(hex(randomblob(16))),999,'everything','q',1)",
                "INSERT INTO ask_exchange(uid,thread_id,scope_kind,question,asked_at) VALUES(lower(hex(randomblob(16))),1,'day','q',1)",
                "INSERT INTO ask_exchange(uid,thread_id,scope_kind,question,state,asked_at) VALUES(lower(hex(randomblob(16))),1,'everything','q','forgotten',1)",
                "INSERT INTO ask_exchange(uid,thread_id,scope_kind,question,engine,asked_at) VALUES(lower(hex(randomblob(16))),1,'everything','q','grok',1)",
                "INSERT INTO ask_exchange(uid,thread_id,scope_kind,scope_topic_id,question,asked_at) VALUES(lower(hex(randomblob(16))),1,'topic',999,'q',1)",
                "INSERT INTO ask_exchange(uid,thread_id,scope_kind,scope_person_id,question,asked_at) VALUES(lower(hex(randomblob(16))),1,'person',999,'q',1)",
                "INSERT INTO ask_exchange_source(exchange_id,ref,segment_id,start_time,end_time,quote) VALUES(1,'a1',999,0,1,'x')",
                "INSERT INTO ask_exchange_source(exchange_id,ref,segment_id,start_time,end_time,quote) VALUES(999,'a1',1,0,1,'x')",
                "INSERT INTO made_item_source(made_item_id,ref,segment_id,start_time,end_time,quote) VALUES(1,'a1',999,0,1,'x')",
                "INSERT INTO ask_exchange_input(exchange_id,person_id) VALUES(1,999)",
                "INSERT INTO ask_exchange_input(exchange_id,topic_id) VALUES(1,999)",
                "INSERT INTO made_item_input(made_item_id,person_id) VALUES(1,999)",
                "INSERT INTO made_item_input(made_item_id,topic_id) VALUES(1,999)",
                "INSERT INTO made_item(uid,kind,title,spec,spec_version,created_at) VALUES('m2','image','t','{}',1,1)",
                "INSERT INTO made_item(uid,kind,title,spec,spec_version,created_at) VALUES('made-one','chart','t','{}',1,1)",
                "INSERT INTO made_item(uid,kind,title,spec,spec_version,exchange_id,created_at) VALUES('m3','chart','t','{}',1,999,1)",
                "INSERT INTO ask_attempt(exchange_id,provider,model,started_at,outcome) VALUES(1,'xai','m',1,'late')",
                "INSERT INTO ask_attempt(exchange_id,provider,model,started_at,cost_source) VALUES(1,'xai','m',1,'guess')",
                "INSERT INTO ask_attempt(exchange_id,provider,model,started_at) VALUES(999,'xai','m',1)"
            ] { XCTAssertThrowsError(try db.execute(sql: sql), sql) }
            try db.execute(sql: "INSERT INTO made_purge(path,requested_at) VALUES('made/x/',1)")
            XCTAssertThrowsError(try db.execute(sql: "INSERT INTO made_purge(path,requested_at) VALUES('made/x/',2)"))
            try db.execute(sql: "INSERT INTO ask_exchange_source(exchange_id,ref,segment_id,start_time,end_time,quote) VALUES(1,'a1',1,0,1,'x')")
            XCTAssertThrowsError(try db.execute(sql: "INSERT INTO ask_exchange_source(exchange_id,ref,segment_id,start_time,end_time,quote) VALUES(1,'a1',1,2,3,'y')"))

            for (kind, columns, values) in [("everything", "", ""), ("conversation", ",scope_start,scope_end", ",0,1"), ("topic", ",scope_topic_id", ",3"), ("person", ",scope_person_id", ",2")] {
                try db.execute(sql: "INSERT INTO ask_exchange(uid,thread_id,scope_kind\(columns),question,asked_at) VALUES(lower(hex(randomblob(16))),1,'\(kind)'\(values),'q',1)")
            }
            for state in ["asking", "answered", "failed"] {
                try db.execute(sql: "INSERT INTO ask_exchange(uid,thread_id,scope_kind,question,state,asked_at) VALUES(lower(hex(randomblob(16))),1,'everything','q',?,1)", arguments: [state])
            }
            for engine in ["", "cloud", "device"] {
                try db.execute(sql: "INSERT INTO ask_exchange(uid,thread_id,scope_kind,question,engine,asked_at) VALUES(lower(hex(randomblob(16))),1,'everything','q',?,1)", arguments: [engine])
            }
            for kind in AskStore.MadeKind.allCases.map(\.rawValue) {
                try db.execute(sql: "INSERT INTO made_item(uid,kind,title,spec,spec_version,created_at) VALUES(?,?,'t','{}',1,1)", arguments: ["valid-\(kind)", kind])
            }
            for outcome in ["ok", "incomplete", "error", "unknown"] {
                try db.execute(sql: "INSERT INTO ask_attempt(exchange_id,provider,model,started_at,outcome) VALUES(1,'xai','m',1,?)", arguments: [outcome])
            }
            for source in ["provider", "price_table", "unknown"] {
                try db.execute(sql: "INSERT INTO ask_attempt(exchange_id,provider,model,started_at,cost_source) VALUES(1,'xai','m',1,?)", arguments: [source])
            }
            let defaults = try XCTUnwrap(Row.fetchOne(db, sql: "SELECT * FROM ask_exchange WHERE id=1"))
            XCTAssertEqual(defaults["state"] as String, "asking")
            XCTAssertEqual(defaults["engine"] as String, "")
            XCTAssertEqual(defaults["answer"] as String, "")
            XCTAssertEqual(defaults["scope_label"] as String, "")
            XCTAssertEqual(defaults["sent_lines"] as Int, 0)
            try db.execute(sql: "INSERT INTO ask_attempt(id,exchange_id,provider,model,started_at) VALUES(100,1,'xai','m',1)")
            let attempt = try XCTUnwrap(Row.fetchOne(db, sql: "SELECT * FROM ask_attempt WHERE id=100"))
            XCTAssertTrue(attempt["outcome"] as DatabaseValue == .null)
            XCTAssertEqual(attempt["cost_source"] as String, "unknown")
        }
    }

    /// R130 (a): the Ask tables a late write can target never reuse an id, and an exchange has a required, unique uid.
    func testAskIDsAreNeverReusedAndExchangesHaveAUniqueUID() throws {
        let database = try RecapDatabase(path: ":memory:")
        try database.queue.write { db in
            for table in ["ask_thread", "ask_exchange", "made_item", "ask_attempt"] {
                let sql = try XCTUnwrap(String.fetchOne(db, sql: "SELECT sql FROM sqlite_master WHERE name=?", arguments: [table]))
                XCTAssertTrue(sql.contains("id INTEGER PRIMARY KEY AUTOINCREMENT"), table)
            }
            try referenceFixture(db)
            XCTAssertThrowsError(try db.execute(sql: "INSERT INTO ask_exchange(thread_id,scope_kind,question,asked_at) VALUES(1,'everything','q',1)"))
            try db.execute(sql: "INSERT INTO ask_exchange(uid,thread_id,scope_kind,question,asked_at) VALUES('dup',1,'everything','q',1)")
            XCTAssertThrowsError(try db.execute(sql: "INSERT INTO ask_exchange(uid,thread_id,scope_kind,question,asked_at) VALUES('dup',1,'everything','q',1)"))
            for (table, insert) in [
                ("ask_thread", "INSERT INTO ask_thread(title,created_at,updated_at) VALUES('t',1,1)"),
                ("ask_exchange", "INSERT INTO ask_exchange(uid,thread_id,scope_kind,question,asked_at) VALUES(lower(hex(randomblob(16))),1,'everything','q',1)"),
                ("made_item", "INSERT INTO made_item(uid,kind,title,spec,spec_version,created_at) VALUES(lower(hex(randomblob(16))),'chart','t','{}',1,1)"),
                ("ask_attempt", "INSERT INTO ask_attempt(provider,model,started_at) VALUES('xai','m',1)")
            ] {
                try db.execute(sql: insert)
                let highest = db.lastInsertedRowID
                try db.execute(sql: "DELETE FROM \(table) WHERE id=?", arguments: [highest])
                try db.execute(sql: insert)
                XCTAssertGreaterThan(db.lastInsertedRowID, highest, table)
            }
        }
    }

    func testConversationScopeNeedsAFullSpanAndOtherScopesRefuseOne() throws {
        let database = try RecapDatabase(path: ":memory:")
        try database.queue.write { db in
            try referenceFixture(db)
            for sql in [
                "INSERT INTO ask_exchange(uid,thread_id,scope_kind,question,asked_at) VALUES(lower(hex(randomblob(16))),1,'conversation','q',1)",
                "INSERT INTO ask_exchange(uid,thread_id,scope_kind,scope_start,question,asked_at) VALUES(lower(hex(randomblob(16))),1,'conversation',5,'q',1)",
                "INSERT INTO ask_exchange(uid,thread_id,scope_kind,scope_end,question,asked_at) VALUES(lower(hex(randomblob(16))),1,'conversation',5,'q',1)",
                "INSERT INTO ask_exchange(uid,thread_id,scope_kind,scope_start,scope_end,question,asked_at) VALUES(lower(hex(randomblob(16))),1,'everything',0,5,'q',1)",
                "INSERT INTO ask_exchange(uid,thread_id,scope_kind,scope_start,scope_end,scope_topic_id,question,asked_at) VALUES(lower(hex(randomblob(16))),1,'topic',0,5,3,'q',1)"
            ] { XCTAssertThrowsError(try db.execute(sql: sql), sql) }
            try db.execute(sql: "INSERT INTO ask_exchange(uid,thread_id,scope_kind,scope_start,scope_end,question,asked_at) VALUES(lower(hex(randomblob(16))),1,'conversation',0,5,'q',1)")
        }
    }

    /// Decision 1: both input tables use job_input's tighter CHECK, so no half span gets through.
    func testInputRowsNeedExactlyOneWholeTargetAndAKnownKind() throws {
        let database = try RecapDatabase(path: ":memory:")
        try database.queue.write { db in
            try referenceFixture(db)
            for (table, owner) in [("ask_exchange_input", "exchange_id"), ("made_item_input", "made_item_id")] {
                for columns in ["start_time,end_time", "person_id", "topic_id"] {
                    let values = columns == "start_time,end_time" ? "0,1" : columns == "person_id" ? "2" : "3"
                    try db.execute(sql: "INSERT INTO \(table)(\(owner),\(columns)) VALUES(1,\(values))")
                }
                for (columns, values) in [
                    ("start_time,end_time,person_id", "0,1,2"), ("start_time,end_time,topic_id", "0,1,3"), ("person_id,topic_id", "2,3"),
                    ("start_time", "5000"), ("start_time,person_id", "5000,2"), ("start_time,topic_id", "5000,3"),
                    ("end_time,person_id", "5001,2"), ("end_time,topic_id", "5001,3"), ("end_time", "5001")
                ] { XCTAssertThrowsError(try db.execute(sql: "INSERT INTO \(table)(\(owner),\(columns)) VALUES(1,\(values))"), "\(table) \(columns)") }
                XCTAssertThrowsError(try db.execute(sql: "INSERT INTO \(table)(\(owner)) VALUES(1)"), table)
            }
            for kind in ["context", "question"] {
                try db.execute(sql: "INSERT INTO ask_exchange_input(exchange_id,kind,person_id) VALUES(1,?,2)", arguments: [kind])
            }
            for kind in ["citation", ""] {
                XCTAssertThrowsError(try db.execute(sql: "INSERT INTO ask_exchange_input(exchange_id,kind,person_id) VALUES(1,?,2)", arguments: [kind]), kind)
            }
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT kind FROM ask_exchange_input WHERE rowid=1"), "context")
        }
    }

    func testCascadesAndSetNull() throws {
        let database = try RecapDatabase(path: ":memory:")
        try database.queue.write { db in
            try referenceFixture(db)
            try db.execute(sql: """
                INSERT INTO ask_exchange_source(exchange_id,ref,segment_id,start_time,end_time,quote) VALUES(1,'a1',1,0,1,'x');
                INSERT INTO ask_exchange_input(exchange_id,start_time,end_time) VALUES(1,0,1);
                UPDATE made_item SET exchange_id=1 WHERE id=1;
                INSERT INTO made_item_source(made_item_id,ref,segment_id,start_time,end_time,quote) VALUES(1,'a1',1,0,1,'x');
                INSERT INTO made_item_input(made_item_id,start_time,end_time) VALUES(1,0,1);
                INSERT INTO ask_attempt(id,exchange_id,provider,model,started_at) VALUES(1,1,'xai','m',1);
                DELETE FROM ask_exchange WHERE id=1;
                """)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM ask_exchange_source"), 0)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM ask_exchange_input"), 0)
            XCTAssertTrue(try Row.fetchOne(db, sql: "SELECT exchange_id FROM made_item WHERE id=1")?["exchange_id"] as DatabaseValue? == .null)
            XCTAssertTrue(try Row.fetchOne(db, sql: "SELECT exchange_id FROM ask_attempt WHERE id=1")?["exchange_id"] as DatabaseValue? == .null)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM made_item_source"), 1)
            try db.execute(sql: "DELETE FROM made_item WHERE id=1")
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM made_item_source"), 0)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM made_item_input"), 0)

            for (entity, id, table) in [("topic", 3, "thread"), ("person", 2, "person")] {
                try db.execute(sql: """
                    INSERT INTO ask_exchange(uid,id,thread_id,scope_kind,scope_\(entity)_id,question,asked_at) VALUES(lower(hex(randomblob(16))),10,1,'\(entity)',\(id),'q',1);
                    INSERT INTO ask_exchange_input(exchange_id,\(entity)_id) VALUES(10,\(id));
                    INSERT INTO ask_exchange_input(exchange_id,start_time,end_time) VALUES(10,0,1);
                    INSERT INTO made_item(id,uid,kind,title,spec,spec_version,exchange_id,origin_\(entity)_id,created_at) VALUES(10,'made-\(entity)','sheet','t','{}',1,10,\(id),1);
                    INSERT INTO made_item_input(made_item_id,\(entity)_id) VALUES(10,\(id));
                    INSERT INTO made_item_input(made_item_id,start_time,end_time) VALUES(10,0,1);
                    DELETE FROM \(table) WHERE id=\(id);
                    """)
                XCTAssertTrue(try Row.fetchOne(db, sql: "SELECT scope_\(entity)_id AS v FROM ask_exchange WHERE id=10")?["v"] as DatabaseValue? == .null, entity)
                XCTAssertTrue(try Row.fetchOne(db, sql: "SELECT origin_\(entity)_id AS v FROM made_item WHERE id=10")?["v"] as DatabaseValue? == .null, entity)
                XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM ask_exchange_input WHERE exchange_id=10"), 1, entity)
                XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM ask_exchange_input WHERE exchange_id=10 AND start_time IS NOT NULL"), 1, entity)
                XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM made_item_input WHERE made_item_id=10"), 1, entity)
                XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM made_item_input WHERE made_item_id=10 AND start_time IS NOT NULL"), 1, entity)
                try db.execute(sql: "DELETE FROM made_item WHERE id=10; DELETE FROM ask_exchange WHERE id=10")
            }
        }
    }

    /// Every time column of the nine tables, written through AskStore at epoch magnitude, reads back as an integer.
    func testEveryTimeColumnWrittenThroughTheStoreIsIntegerMilliseconds() throws {
        let clock: Int64 = 1_700_000_000_123
        let database = try RecapDatabase(path: ":memory:")
        var counter = 0
        let store = AskStore(database: database, now: { clock }, makeUID: { counter += 1; return "uid-\(counter)" })
        try database.queue.write { db in
            try db.execute(sql: "INSERT INTO segment(id,start_time,uid) VALUES(1,1700000000.123,'segment-one')")
            let anchor = AskStore.Anchor(segmentID: 1, startTime: clock, endTime: clock, quote: "q")
            let ids = try store.beginExchange(db, threadID: nil, question: "When?", scope: .conversation(start: clock, end: clock), scopeLabel: "Deck")
            let attempt = try store.beginAttempt(db, exchangeID: ids.exchangeID, exchangeUID: ids.exchangeUID, provider: "xai", model: "grok")
            try store.closeAttempt(db, attemptID: attempt, outcome: .ok, usage: ProviderUsage(inputTokens: 1), cost: ProviderCost(microUSD: 2, source: .provider), responseID: "r")
            try store.finishExchange(db, exchangeID: ids.exchangeID, exchangeUID: ids.exchangeUID, answer: "Then [a1]", sources: [anchor], engine: "cloud")
            _ = try store.addMadeItem(db, exchangeID: ids.exchangeID, exchangeUID: ids.exchangeUID, kind: .chart, title: "Kept", spec: "{}", specVersion: 1, sources: [anchor])
            _ = try store.addMadeItem(db, exchangeID: ids.exchangeID, exchangeUID: ids.exchangeUID, kind: .sheet, title: "Gone", spec: "{}", specVersion: 1, sources: [anchor])
        }
        // uid-1 is the exchange's; the two made items are uid-2 and uid-3.
        try store.rename(uid: "uid-2", title: "Renamed")
        try store.delete(uid: "uid-3")
        // ASKA8's retention deadline is written by the store too (nullable until a file is retained).
        try database.queue.write { try store.retainFile($0, uid: "uid-2", until: clock) }
        try database.queue.read { db in
            for (table, names) in Self.times where !table.hasSuffix("_input") {
                XCTAssertGreaterThan(try Int.fetchOne(db, sql: "SELECT count(*) FROM \(table)") ?? 0, 0, table)
                for name in names {
                    XCTAssertEqual(try db.columns(in: table).first { $0.name == name }?.type.uppercased(), "INTEGER", "\(table).\(name)")
                    XCTAssertEqual(try String.fetchAll(db, sql: "SELECT DISTINCT typeof(\(name)) FROM \(table)"), ["integer"], "\(table).\(name)")
                    XCTAssertEqual(try Int64.fetchAll(db, sql: "SELECT DISTINCT \(name) FROM \(table)"), [clock], "\(table).\(name)")
                }
            }
        }
    }
}

extension AskMigrationTests {
    func testAskAgentMigratesBatchMembersFixtureWithV1FileAndSourcesIntact() throws {
        let path = try temporaryPath()
        let old = try RecapDatabase(path: path, stopAfter: "batch-members")
        try old.queue.write { db in
            try referenceFixture(db)
            try db.execute(sql: "UPDATE made_item SET kind='document',spec=? WHERE id=1", arguments: [MadeFixture.simpleDocument])
            try db.execute(sql: "INSERT INTO ask_exchange_source VALUES(1,'a1',1,100,200,'quote'); INSERT INTO made_item_source VALUES(1,'a1',1,100,200,'quote')")
            try db.execute(sql: "INSERT INTO ask_attempt(id,exchange_id,provider,model,started_at,outcome) VALUES(40,1,'openrouter','x-ai/grok-4.7',1,'ok'); DELETE FROM ask_attempt WHERE id=40")
        }
        try old.queue.close()
        let current = try RecapDatabase(path: path), store = AskStore(database: current)
        let item = try XCTUnwrap(store.madeItem(uid: "made-one"))
        XCTAssertEqual(item.specVersion, 1); XCTAssertEqual(item.sources.count, 1)
        guard case .document(let document) = try MadeSpec.decode(kind: item.kind, spec: item.spec, specVersion: item.specVersion) else { return XCTFail() }
        XCTAssertFalse(try DocumentPDF.render(title: item.title, spec: document, labels: [:], version: 1).isEmpty)
        try current.queue.write { db in
            try MigrationTestOrder.assertTail(String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations ORDER BY rowid"), from: "ask-attachments")
            try db.execute(sql: "INSERT INTO ask_attempt(provider,model,started_at,outcome) VALUES('openrouter','x-ai/grok-4.7',2,'cancelled')")
            XCTAssertGreaterThan(db.lastInsertedRowID, 40)
            try db.execute(sql: "UPDATE ask_exchange SET state='cancelled'; UPDATE ask_exchange SET state='incomplete'")
            try db.execute(sql: "DELETE FROM segment WHERE id=1")
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM ask_exchange_source"), 0)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM made_item_source"), 0)
            XCTAssertTrue(try Row.fetchAll(db, sql: "PRAGMA foreign_key_check").isEmpty)
        }
    }
}

extension AskMigrationTests {
    func testAskActionsAppendsAfterAgentAndCascadesOnExchangeDeletion() throws {
        let path = try temporaryPath()
        let old = try RecapDatabase(path: path, stopAfter: "ask-agent")
        let exchangeColumns = "id,uid,thread_id,scope_kind,scope_start,scope_end,scope_topic_id,scope_person_id,scope_label,question,answer,state,engine,sent_lines,asked_at,answered_at"
        var before: [Row] = []
        try old.queue.write { db in
            try referenceFixture(db)
            before = try Row.fetchAll(db, sql: "SELECT \(exchangeColumns) FROM ask_exchange ORDER BY id")
            XCTAssertFalse(try db.tableExists("ask_action"))
        }
        try old.queue.close()
        let current = try RecapDatabase(path: path)
        try current.queue.write { db in
            try MigrationTestOrder.assertTail(String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations ORDER BY rowid"), from: "ask-agent")
            XCTAssertEqual(try Row.fetchAll(db, sql: "SELECT \(exchangeColumns) FROM ask_exchange ORDER BY id"), before)
            try db.execute(sql: "INSERT INTO ask_action(uid,exchange_id,kind,title,start,end,target) VALUES('reminder',1,'reminder','Buy cedar','2026-11-14T09:00','','Deck')")
            try db.execute(sql: "INSERT INTO ask_action(uid,exchange_id,kind,title,start,end) VALUES('event',1,'event','Planning','2026-11-15T10:00','2026-11-15T11:00')")
            let defaults = try XCTUnwrap(Row.fetchOne(db, sql: "SELECT state,detail FROM ask_action WHERE uid='reminder'"))
            XCTAssertEqual(defaults["state"] as String, "proposed"); XCTAssertEqual(defaults["detail"] as String, "")
            XCTAssertThrowsError(try db.execute(sql: "INSERT INTO ask_action(uid,exchange_id,kind,title) VALUES('bad-kind',1,'delete','X')"))
            XCTAssertThrowsError(try db.execute(sql: "INSERT INTO ask_action(uid,exchange_id,kind,title) VALUES('orphan',999,'reminder','X')"))
            XCTAssertThrowsError(try db.execute(sql: "UPDATE ask_action SET state='saved'"))
            for state in ["added", "cancelled", "failed", "proposed"] {
                try db.execute(sql: "UPDATE ask_action SET state=? WHERE uid='reminder'", arguments: [state])
            }
        }
        try current.queue.close()
        let reopened = try RecapDatabase(path: path)
        try reopened.queue.write { db in
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM ask_action"), 2)
            try db.execute(sql: "DELETE FROM ask_exchange WHERE id=1")
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM ask_action"), 0)
            XCTAssertTrue(try Row.fetchAll(db, sql: "PRAGMA foreign_key_check").isEmpty)
        }
    }
}
