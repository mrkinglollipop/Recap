import XCTest
import GRDB
@testable import Recap

final class AskToolsTests: XCTestCase {
    func testReadPagesReturnEveryLineAndStableReferences() throws {
        let f = try AskToolFixture(); var state = AskTools.State()
        try f.database.queue.write { db in
            try db.execute(sql: "UPDATE conversation SET end_time=? WHERE id=1", arguments: [MadeFixture.t1 + 2_000_000])
            for i in 1...1200 {
                try db.execute(sql: "INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine) VALUES(1,?,?,?,'fixture')", arguments: [1793718905 + i, 1793718906 + i, "Dan: line \(i) " + String(repeating: "a", count: 90)])
            }
        }
        var args = AskToolFixture.read; args["parts"] = ["transcript"]
        var refs: [String] = [], texts: [String] = [], pages = 0
        repeat {
            let page = try f.call("read", args, state: &state); pages += 1
            let lines = page["lines"] as? [[String: Any]] ?? []
            refs += lines.compactMap { $0["ref"] as? String }; texts += lines.compactMap { $0["text"] as? String }
            args["page"] = page["next_page"] as? String ?? ""
        } while args["page"] as! String != ""
        XCTAssertGreaterThan(pages, 1); XCTAssertEqual(refs.count, 1201); XCTAssertEqual(Set(refs).count, 1201)
        XCTAssertTrue(texts.last!.contains("line 1200")); XCTAssertEqual(state.refs.count, 1201)
        let again = try f.call("read", AskToolFixture.read, state: &state)
        XCTAssertEqual((again["lines"] as? [[String: Any]])?.first?["ref"] as? String, refs.first)
    }
    func testSearchAllKindsAndListsAndReads() throws {
        let f = try AskToolFixture(); var state = AskTools.State()
        let result = try f.call("search", ["query": "banana", "kinds": [], "from": "", "to": "", "page": ""], state: &state)
        let hits = try XCTUnwrap(result["hits"] as? [[String: Any]])
        XCTAssertEqual(hits.first?["ref"] as? String, "s1"); XCTAssertTrue(hits.first?["snippet"] as? String == "Dan: deck banana plans")
        for what in ["conversations", "people", "topics", "places", "days", "imports", "files"] {
            let result = try f.call("list", ["what": what, "query": "", "from": "", "to": "", "person_id": "", "topic_id": "", "collection_id": "", "place_id": "", "page": ""], state: &state)
            XCTAssertNotNil(result[what], what); XCTAssertNil(result["error"], what)
        }
        for (what, id) in [("conversation", "1"), ("person", "2"), ("topic", "2"), ("place", "1"), ("day", "2026-11-03"), ("import", "import-one")] {
            let result = try f.call("read", ["what": what, "id": id, "parts": [], "page": ""], state: &state)
            XCTAssertNil(result["error"], what)
        }
    }
    func testSQLUsesSQLiteReadOnlyErrorAndPagesRows() throws {
        let f = try AskToolFixture(); var state = AskTools.State()
        let failed = try f.call("sql", ["query": "UPDATE person SET name='changed'", "page": ""], state: &state)
        XCTAssertNotNil(failed["error"] as? String)
        XCTAssertEqual(try f.read { try String.fetchOne($0, sql: "SELECT name FROM person WHERE id=2") }, "Dan")
        let result = try f.call("sql", ["query": "SELECT name,CAST('123' AS BLOB) AS bytes FROM person WHERE id=2", "page": ""], state: &state)
        XCTAssertEqual(result["columns"] as? [String], ["name", "bytes"])
        XCTAssertEqual((result["rows"] as? [[String]])?.first, ["Dan", "<blob 3 bytes>"])
        let invalid = try f.call("sql", ["query": "SELECT absent FROM person", "page": ""], state: &state)
        XCTAssertEqual(invalid["error"] as? String, "no such column: absent")
    }
    func testSQLCanReadFolderAndConversationColours() throws {
        let f = try AskToolFixture(); var state = AskTools.State()
        try f.write { db in
            try db.execute(sql: "INSERT INTO collection(id,uid,name,created_at) VALUES(8,'red-folder','Red',1); INSERT INTO collection_color(collection_id,color) VALUES(8,'red'); INSERT INTO conversation_color(conversation_id,color,added_at) VALUES(1,'red',1)")
        }
        let result = try f.call("sql", ["query": "SELECT f.collection_id,c.conversation_id FROM collection_color f JOIN conversation_color c ON c.color=f.color", "page": ""], state: &state)
        XCTAssertNil(result["error"])
        let rows = try XCTUnwrap(result["rows"] as? [[Any]])
        XCTAssertEqual(rows.first?[0] as? Int64, 8)
        XCTAssertEqual(rows.first?[1] as? Int64, 1)
    }
    /// Release review: sql's collection_item is a folder's contents as the app and `list` show them, so a plain folder query
    /// counts a colour member (with its tag's time) and a filed-and-tagged one once; the tag names are readable too.
    func testSQLFolderContentsIncludeColourMembers() throws {
        let f = try AskToolFixture(); var state = AskTools.State()
        try f.write { db in
            try db.execute(sql: """
                INSERT INTO collection(id,uid,name,created_at) VALUES(8,'red-folder','Clients',1);
                INSERT INTO collection_color(collection_id,color) VALUES(8,'red');
                INSERT INTO color_tag_name(color,name) VALUES('red','Work');
                INSERT INTO conversation_color(conversation_id,color,added_at) VALUES(1,'red',5),(2,'red',6);
                INSERT INTO collection_item(collection_id,conversation_id,added_at) VALUES(8,2,4);
                """)
        }
        let result = try f.call("sql", ["query": "SELECT conversation_id,added_at FROM collection_item WHERE collection_id=8 ORDER BY conversation_id", "page": ""], state: &state)
        XCTAssertNil(result["error"])
        let rows = try XCTUnwrap(result["rows"] as? [[Any]])
        XCTAssertEqual(rows.map { $0[0] as? Int64 }, [1, 2])
        XCTAssertEqual(rows.map { $0[1] as? Int64 }, [5, 4], "a color member joined when tagged; a filing keeps its time")
        let listed = try f.call("list", ["what": "conversations", "query": "", "from": "", "to": "", "person_id": "", "topic_id": "", "collection_id": "8", "place_id": "", "page": ""], state: &state)
        XCTAssertEqual((listed["conversations"] as? [Any])?.count, rows.count, "sql agrees with list")
        let names = try f.call("sql", ["query": "SELECT color,name FROM color_tag_name", "page": ""], state: &state)
        XCTAssertNil(names["error"])
        XCTAssertEqual((names["rows"] as? [[Any]])?.first?[1] as? String, "Work")
    }
    /// TRV1: an import's own ambient flag never hides it (shownSQL), so Ask's `hidden` marker is 0 for it and 1 for
    /// a pendant recording with the same flag.
    func testAnImportWithAmbientSetIsNotMarkedHidden() throws {
        let f = try AskToolFixture(); var state = AskTools.State()
        try f.write { db in try db.execute(sql: "UPDATE conversation SET ambient=1,hidden_reason='media' WHERE id IN (2,3)") }
        func hidden(_ id: String) throws -> Int? {
            let result = try f.call("read", ["what": "conversation", "id": id, "parts": [], "page": ""], state: &state)
            return (result["conversation"] as? [String: Any])?["hidden"] as? Int
        }
        XCTAssertEqual(try hidden("2"), 1, "a pendant recording is hidden")
        XCTAssertEqual(try hidden("3"), 0, "an import is always shown")
    }
    /// Audit 2 #19: place coordinates never reach the model through sql or read, however the query is written.
    /// TRV1: hidden ("Not a conversation") recordings are readable through sql, read and search, marked as hidden.
    func testSQLAndReadIncludeHiddenRecordingsMarkedButNeverCoordinates() throws {
        let f = try AskToolFixture(); var state = AskTools.State()
        try f.write { db in
            try db.execute(sql: "UPDATE conversation SET ambient=1,hidden_reason='brief' WHERE id=2")
            try db.execute(sql: "INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine) VALUES(2,1793783100,1793783105,'Dan: hidden mango plan','fixture')")
            try db.execute(sql: "INSERT INTO item(uid,conversation_id,run_id,kind,text,confidence,person_id) VALUES('hidden-item',2,1,'fact','mango item','high',2)")
            try db.execute(sql: "INSERT INTO place(id,name,lat,lon,created_at) VALUES(7,'Cafe',51.50123,-0.14189,1)")
            try db.execute(sql: "UPDATE conversation SET place_id=7 WHERE id=1")
        }
        func sql(_ query: String) throws -> String { try AskTools.json(f.call("sql", ["query": query, "page": ""], state: &state)) }
        let lines = try f.call("sql", ["query": "SELECT t.text,p.name FROM transcript_chunk t, place p ORDER BY t.id", "page": ""], state: &state)
        XCTAssertNil(lines["error"])
        XCTAssertEqual((lines["rows"] as? [[Any]])?.compactMap { $0.first as? String }, ["Dan: deck banana plans", "Dan: hidden mango plan"])
        XCTAssertTrue(try sql("SELECT text FROM item").contains("mango item"))
        XCTAssertTrue(try sql("SELECT ambient,hidden_reason FROM conversation WHERE id=2").contains("brief"), "sql sees it is hidden")
        for query in ["SELECT * FROM place", "SELECT lat,lon FROM place", "SELECT * FROM main.place", "SELECT * FROM place_fix",
                      "WITH x AS (SELECT * FROM main.place) SELECT * FROM x", "SELECT sql FROM sqlite_temp_master", "EXPLAIN SELECT * FROM place"] {
            let output = try sql(query)
            XCTAssertFalse(output.contains("51.5"), query); XCTAssertFalse(output.contains("0.141"), query)
            XCTAssertFalse(output.contains("ask_"), query)
        }
        let conversation = try f.call("read", ["what": "conversation", "id": "2", "parts": [], "page": ""], state: &state)
        XCTAssertNil(conversation["error"])
        XCTAssertEqual((conversation["conversation"] as? [String: Any])?["hidden"] as? Int, 1)
        let person = try AskTools.json(f.call("read", ["what": "person", "id": "2", "parts": [], "page": ""], state: &state))
        XCTAssertTrue(person.contains("mango item"))
        let search = try f.call("search", ["query": "mango", "kinds": [], "from": "", "to": "", "page": ""], state: &state)
        let hits = try XCTUnwrap(search["hits"] as? [[String: Any]])
        XCTAssertTrue(hits.contains { $0["kind"] as? String == "item" && $0["hidden"] as? Bool == true }, "the hidden recording's item is found and marked")
        let place = try AskTools.json(f.call("read", ["what": "place", "id": "7", "parts": [], "page": ""], state: &state))
        XCTAssertTrue(place.contains("Cafe")); XCTAssertFalse(place.contains("51.5"))
    }
    /// Audit 2 #19 review: a retired (merged) row keeps its old span and ambient flag, but its lines
    /// belong to the visible conversation it joined, so sql still reads them.
    func testSQLKeepsLinesOfAHiddenRowCombinedIntoAVisibleConversation() throws {
        let f = try AskToolFixture(); var state = AskTools.State()
        try f.write { db in
            try db.execute(sql: "INSERT INTO conversation(id,start_time,end_time,day,state,ambient,merged_into) VALUES(9,\(MadeFixture.t1 - 60_000),\(MadeFixture.t1 + 1_200_000),'2026-11-03','merged',1,1)")
        }
        let result = try f.call("sql", ["query": "SELECT text FROM transcript_chunk ORDER BY id", "page": ""], state: &state)
        XCTAssertEqual((result["rows"] as? [[Any]])?.compactMap { $0.first as? String }, ["Dan: deck banana plans"])
    }
    /// Audit 2 #19: what may go to a web search is decided in code, not by the prompt.
    func testWebSearchQueryCheck() throws {
        let f = try AskToolFixture()
        try f.write { db in
            try db.execute(sql: "INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine) VALUES(1,1793718910,1793718915,'Me: we should try the new ramen place downtown tonight','fixture')")
            try db.execute(sql: "INSERT INTO person(id,name,aliases) VALUES(3,'Priya Raman','[\"Pree\"]')")
        }
        try f.read { db in
            for allowed in ["Sony WH-1000XM5", "Cedar Point opening hours", "The Left Hand of Darkness"] {
                XCTAssertNil(try AskWebSearch.refusal(allowed, db: db), allowed)
            }
            for refused in ["", "Dan's bakery", "priya raman linkedin", "Priya", "pree", "call 555-123-4567", "mail a@b.com",
                            "https://example.com/?q=x", "try the new ramen place downtown",
                            String(repeating: "word ", count: AskWebSearch.maxWords + 1)] {
                XCTAssertNotNil(try AskWebSearch.refusal(refused, db: db), refused)
            }
        }
        XCTAssertEqual(AskWebSearch.query(from: #"{"query":" Cedar Point "}"#), "Cedar Point")
        XCTAssertNil(AskWebSearch.query(from: #"{"query":"x","extra":"y"}"#))
    }
    func testSaveEveryKindProposesThenConfirmsAndReadFile() async throws {
        let f = try AskToolFixture(); var state = AskTools.State()
        _ = try f.call("read", AskToolFixture.read, state: &state)
        let specs = ["document": "# Plan\nDo it [s1]", "sheet": "Day,Count\nNov 3,4", "chart": #"{"type":"bar","series":[{"name":"A","points":[{"x":"N","y":4}]}]}"#, "diagram": "flowchart LR\nA-->B", "file": Data([0,1,2,3]).base64EncodedString()]
        for kind in AskStore.MadeKind.allCases {
            var args = AskToolFixture.save; args["kind"] = kind.rawValue; args["content"] = specs[kind.rawValue]!
            if kind == .file { args["filename"] = "data.bin"; args["encoding"] = "base64" }
            let result = try f.call("save_file", args, state: &state)
            XCTAssertEqual(result["status"] as? String, "proposed")
            let actionUID = try XCTUnwrap(result["uid"] as? String)
            try AskLocalActions(database: f.database).apply(uid: actionUID)
            let action = try XCTUnwrap(AskActionStore(database: f.database).action(uid: actionUID))
            let uid = try XCTUnwrap(AskLocalPlan.decode(action).fileUID), item = try XCTUnwrap(f.asks.madeItem(uid: uid))
            XCTAssertEqual(item.kind, kind); XCTAssertEqual(item.exchangeID, f.exchange.id); XCTAssertEqual(item.specVersion, 2)
            let read = try f.call("read", ["what": "file", "id": uid, "parts": [], "page": ""], state: &state)
            XCTAssertEqual(read["kind"] as? String, kind.rawValue)
            if kind == .file {
                XCTAssertEqual(item.content, Data([0,1,2,3])); let url = try await f.made.files().file(uid: uid, format: .original)
                XCTAssertEqual(try Data(contentsOf: url), item.content); XCTAssertEqual(url.lastPathComponent, "data.bin")
                XCTAssertTrue(f.made.sweep()); XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
            } else { _ = try MadeSpec.decode(kind: kind, spec: item.spec, specVersion: 2) }
        }
        XCTAssertEqual(try f.asks.madeItems().count, 5)
    }
    func testPerCallReadsAndSaveTransactionBoundary() throws {
        let f = try AskToolFixture(); var state = AskTools.State()
        func call(_ name: String, _ args: [String: Any], _ id: String) throws -> ProviderToolCall {
            .init(callID: id, name: name, arguments: try AskTools.json(args))
        }
        let calls = try [
            call("read", AskToolFixture.read, "read"),
            call("sql", ["query": "SELECT name FROM person WHERE id=2", "page": ""], "sql"),
            call("sql", ["query": "DELETE FROM person WHERE id=2", "page": ""], "write")
        ]
        let outputs: [ProviderToolTurn.Output] = try calls.map { .init(callID: $0.callID, output: try f.tools.run(call: $0, exchangeID: f.exchange.id, exchangeUID: f.exchange.uid, state: &state)) }
        XCTAssertEqual(outputs.map(\.callID), ["read", "sql", "write"])
        XCTAssertNotNil(try AskToolFixture.object(Data(outputs[2].output.utf8))["error"] as? String)
        XCTAssertEqual(try f.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM person WHERE id=2") }, 1)
        XCTAssertEqual(state.refs.count, 1)
        let saved = try f.call("save_file", AskToolFixture.save, state: &state)
        let actionUID = try XCTUnwrap(saved["uid"] as? String)
        XCTAssertTrue(try f.asks.madeItems().isEmpty)
        try f.confirmFiles()
        let uid = try XCTUnwrap(AskLocalPlan.decode(XCTUnwrap(AskActionStore(database: f.database).action(uid: actionUID))).fileUID)
        let afterSave = try f.call("read", ["what": "file", "id": uid, "parts": [], "page": ""], state: &state)
        XCTAssertEqual(afterSave["title"] as? String, "Notes")
        XCTAssertEqual(try f.asks.madeItems().count, 1)
    }
    func testToolReadAndMainQueueWriteInterleaveWithoutBusy() throws {
        let f = try AskToolFixture(), entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let writerQueued = DispatchSemaphore(value: 0), writerFinished = DispatchSemaphore(value: 0)
        let toolDone = expectation(description: "Tool returned"), writeDone = expectation(description: "Queued write committed")
        let tool = ResultBox<[String: Any]>(), write = ResultBox<Void>()
        // Functions are connection-local; install on the sql tool's own read-only connection.
        var tools = f.tools
        tools.prepareSQL = { db in
            db.add(function: DatabaseFunction("ask_test_read", argumentCount: 0, pure: false) { _ in
                entered.signal()
                _ = release.wait(timeout: .now() + 5)
                return 1
            })
        }
        defer { release.signal() }
        let call = ProviderToolCall(callID: "c", name: "sql", arguments: try AskTools.json(["query": "SELECT ask_test_read()", "page": ""]))
        let exchange = f.exchange
        DispatchQueue.global().async {
            tool.set(Result {
                var state = AskTools.State()
                return try AskToolFixture.object(Data(tools.run(call: call, exchangeID: exchange.id, exchangeUID: exchange.uid, state: &state).utf8))
            })
            toolDone.fulfill()
        }
        XCTAssertEqual(entered.wait(timeout: .now() + 2), .success)
        DispatchQueue.global().async {
            writerQueued.signal()
            write.set(Result { try f.database.queue.write { try $0.execute(sql: "UPDATE person SET name='Updated' WHERE id=2") } })
            writerFinished.signal(); writeDone.fulfill()
        }
        XCTAssertEqual(writerQueued.wait(timeout: .now() + 2), .success)
        XCTAssertEqual(writerFinished.wait(timeout: .now() + 2), .success, "WAL lets the write commit while the tool read stays open")
        release.signal()
        wait(for: [toolDone, writeDone], timeout: 5)
        let result = try XCTUnwrap(tool.get()).get()
        XCTAssertNil(result["error"])
        XCTAssertEqual((result["rows"] as? [[Int]])?.first, [1])
        try XCTUnwrap(write.get()).get()
        XCTAssertEqual(try f.database.queue.read { try String.fetchOne($0, sql: "SELECT name FROM person WHERE id=2") }, "Updated")
        XCTAssertEqual(try f.database.queue.read { try String.fetchOne($0, sql: "PRAGMA journal_mode") }, "wal")
    }
    private final class ResultBox<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Result<Value, Error>?
        func set(_ result: Result<Value, Error>) { lock.lock(); defer { lock.unlock() }; value = result }
        func get() -> Result<Value, Error>? { lock.lock(); defer { lock.unlock() }; return value }
    }
    func testBadArgumentsAndUnknownTokensReturnErrors() throws {
        let f = try AskToolFixture(); var state = AskTools.State()
        XCTAssertNotNil(try f.call("read", ["what": "conversation"], state: &state)["error"])
        var args = AskToolFixture.read; args["page"] = "unknown"
        XCTAssertNotNil(try f.call("read", args, state: &state)["error"])
    }
    private static let endlessSQL = "WITH RECURSIVE r(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM r) SELECT count(*) FROM r"
    /// ASK-1: a query that never finishes is stopped by the sandbox's time budget, and the model reads why.
    func testSQLThatNeverFinishesIsStoppedWithAReadableError() throws {
        let f = try AskToolFixture(); var state = AskTools.State()
        var tools = f.tools
        tools.sqlSeconds = 0.2
        let call = ProviderToolCall(callID: "c", name: "sql", arguments: try AskTools.json(["query": Self.endlessSQL, "page": ""]))
        let output = try AskToolFixture.object(Data(tools.run(call: call, exchangeID: f.exchange.id, exchangeUID: f.exchange.uid, state: &state).utf8))
        let error = try XCTUnwrap(output["error"] as? String)
        XCTAssertTrue(error.hasPrefix("Query stopped"), error)
        let next = try f.call("sql", ["query": "SELECT name FROM person WHERE id=2", "page": ""], state: &state)
        XCTAssertEqual((next["rows"] as? [[Any]])?.first?.first as? String, "Dan", "the next sql call runs normally")
    }
    /// ASK-1: Ask's Cancel stops a running sql statement, rather than leaving it (and Ask's spinner) running.
    func testCancelInterruptsARunningSQLQuery() async throws {
        let f = try AskToolFixture()
        let started = expectation(description: "Query started")
        var tools = f.tools
        tools.sqlSeconds = 60
        tools.prepareSQL = { db in
            db.add(function: DatabaseFunction("ask_test_started", argumentCount: 0, pure: false) { _ in
                started.fulfill()
                return 1
            })
        }
        let query = "WITH RECURSIVE r(x) AS (SELECT ask_test_started() UNION ALL SELECT x+1 FROM r) SELECT count(*) FROM r"
        let call = ProviderToolCall(callID: "c", name: "sql", arguments: try AskTools.json(["query": query, "page": ""]))
        let runner = tools, exchange = f.exchange, began = Date()
        let task = Task {
            var state = AskTools.State()
            return try await runner.runAsync(call: call, exchangeID: exchange.id, exchangeUID: exchange.uid, state: &state)
        }
        await fulfillment(of: [started], timeout: 10)
        task.cancel()
        let result = await task.result
        XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError, "\($0)") }
        XCTAssertLessThan(Date().timeIntervalSince(began), 30, "Cancel stopped it, not the 60-second budget")
    }
    /// ASK-7: SQL functions can't build huge values on the sandbox connection; the app's own connection keeps SQLite's limits.
    func testSQLCannotBuildHugeValuesAndOnlyTheSandboxIsLimited() throws {
        let f = try AskToolFixture(); var state = AskTools.State()
        for query in ["SELECT length(randomblob(900000000))", "SELECT length(zeroblob(5000000))"] {
            let output = try f.call("sql", ["query": query, "page": ""], state: &state)
            XCTAssertEqual(output["error"] as? String, "string or blob too big", query)
        }
        let small = try f.call("sql", ["query": "SELECT length(zeroblob(1000))", "page": ""], state: &state)
        XCTAssertEqual((small["rows"] as? [[Any]])?.first?.first as? Int64, 1000)
        let longSQL = "SELECT 1 -- " + String(repeating: "x", count: Int(AskSQLSandbox.sqlLengthLimit))
        let long = try f.call("sql", ["query": longSQL, "page": ""], state: &state)
        XCTAssertNotNil(long["error"] as? String)
        XCTAssertNil(long["rows"])
        XCTAssertEqual(try f.read { try Int.fetchOne($0, sql: "SELECT length(zeroblob(5000000))") }, 5_000_000)
    }

    /// ASK-6: Keep Private conversation 1 (its routine covered one second of it) plus ordinary conversation 2, with
    /// lines, items and quotes, recaps, and day and week lines; conversation 1 is linked to person 2 and topic 2.
    private func keptPrivateFixture() throws -> AskToolFixture {
        let f = try AskToolFixture()
        let week = try XCTUnwrap(RollupScopes.scopes(day: "2026-11-03", timeZone: TimeZone(secondsFromGMT: 0)!)?.week)
        try f.write { db in
            try db.execute(sql: "INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine) VALUES(2,1793783100,1793783105,'Dan: footings mango check','fixture')")
            try db.execute(sql: "INSERT INTO item(id,uid,conversation_id,run_id,kind,text,confidence,person_id) VALUES(50,'kept-item',1,1,'fact','banana item','high',2),(51,'open-item',2,1,'fact','mango item','high',2)")
            try db.execute(sql: "INSERT INTO item_source(item_id,segment_id,start_time,end_time,quote) VALUES(50,1,?,?,'banana quote'),(51,2,?,?,'mango quote')",
                           arguments: [MadeFixture.t1, MadeFixture.t1 + 5_000, MadeFixture.t2, MadeFixture.t2 + 5_000])
            try db.execute(sql: "INSERT INTO summary(scope,scope_key,body,input_rev,run_id) VALUES('day','2026-11-03','banana day line',1,1),('day','2026-11-04','mango day line',1,1),('week',?,'banana week line',1,1)",
                           arguments: [week])
            try db.execute(sql: "INSERT INTO rule_processing_interval(rule_id,start_time,end_time,private_level,priority) VALUES('private',?,?,'noCloudAI',0)",
                           arguments: [MadeFixture.t1, MadeFixture.t1 + 1_000])
        }
        return f
    }
    private static func list(_ what: String) -> [String: Any] {
        ["what": what, "query": "", "from": "", "to": "", "person_id": "", "topic_id": "", "collection_id": "", "place_id": "", "page": ""]
    }
    /// ASK-6: a Keep Private conversation never reaches Ask's model through read, list or search (its row, lines, items,
    /// quotes, recap, topic and day and week lines), while an ordinary conversation still does.
    func testKeptPrivateConversationIsLeftOutOfReadListAndSearch() throws {
        let f = try keptPrivateFixture(); var state = AskTools.State()
        func json(_ name: String, _ args: [String: Any]) throws -> String { try AskTools.json(f.call(name, args, state: &state)) }

        let kept = try f.call("read", AskToolFixture.read, state: &state)
        XCTAssertNotNil(kept["error"], "the kept-private conversation is not read")
        let open = try json("read", ["what": "conversation", "id": "2", "parts": [], "page": ""])
        XCTAssertTrue(open.contains("footings mango check")); XCTAssertTrue(open.contains("mango item"))

        let conversations = try f.call("list", Self.list("conversations"), state: &state)
        let ids = (conversations["conversations"] as? [[String: Any]])?.compactMap { $0["id"] as? Int64 }
        XCTAssertEqual(ids, [3, 2])
        let topics = try json("list", Self.list("topics"))
        XCTAssertFalse(topics.contains("Deck"), "a topic linked to it is kept private")
        let days = try f.call("list", Self.list("days"), state: &state)
        let dates = (days["days"] as? [[String: Any]])?.compactMap { $0["date"] as? String } ?? []
        XCTAssertFalse(dates.contains("2026-11-03")); XCTAssertTrue(dates.contains("2026-11-04"))

        let person = try json("read", ["what": "person", "id": "2", "parts": [], "page": ""])
        XCTAssertFalse(person.contains("banana")); XCTAssertFalse(person.contains("Deck planning"))
        XCTAssertTrue(person.contains("mango item"))
        let topic = try f.call("read", ["what": "topic", "id": "2", "parts": [], "page": ""], state: &state)
        XCTAssertNotNil(topic["error"])
        let keptDay = try json("read", ["what": "day", "id": "2026-11-03", "parts": [], "page": ""])
        XCTAssertFalse(keptDay.contains("banana")); XCTAssertFalse(keptDay.contains("Deck planning"))
        let openDay = try json("read", ["what": "day", "id": "2026-11-04", "parts": [], "page": ""])
        XCTAssertTrue(openDay.contains("mango day line"))

        for query in ["banana", "Deck planning", "secret gist", "Deck"] {
            let search = try f.call("search", ["query": query, "kinds": [], "from": "", "to": "", "page": ""], state: &state)
            XCTAssertEqual((search["hits"] as? [Any])?.count, 0, query)
        }
        let mango = try f.call("search", ["query": "mango", "kinds": [], "from": "", "to": "", "page": ""], state: &state)
        let kinds = Set((mango["hits"] as? [[String: Any]])?.compactMap { $0["kind"] as? String } ?? [])
        XCTAssertEqual(kinds, ["transcript", "item", "summary"])
        let speaker = try json("search", ["query": "Dan", "kinds": [], "from": "", "to": "", "page": ""])
        XCTAssertFalse(speaker.contains("banana"), "nor by speaker")
        let refs = state.refs.values.map(\.quote)
        XCTAssertFalse(refs.contains { $0.contains("banana") }, "no kept-private quote became a citation")
    }
    /// ASK-6: the sql sandbox leaves a Keep Private conversation out of every table that holds or links to its material,
    /// however the query is written; an ordinary conversation still reads.
    func testKeptPrivateConversationIsLeftOutOfSQL() throws {
        let f = try keptPrivateFixture(); var state = AskTools.State()
        func sql(_ query: String) throws -> [String: Any] { try f.call("sql", ["query": query, "page": ""], state: &state) }
        func column(_ query: String) throws -> [String] {
            let result = try sql(query)
            XCTAssertNil(result["error"], query)
            return (result["rows"] as? [[Any]])?.map { "\($0.first ?? "")" } ?? []
        }
        XCTAssertEqual(try column("SELECT text FROM transcript_chunk ORDER BY id"), ["Dan: footings mango check"])
        XCTAssertEqual(try column("SELECT id FROM conversation ORDER BY id"), ["2", "3"])
        XCTAssertEqual(try column("SELECT text FROM item ORDER BY id"), ["mango item"])
        XCTAssertEqual(try column("SELECT quote FROM item_source"), ["mango quote"])
        XCTAssertEqual(try column("SELECT body FROM summary WHERE scope IN ('day','week')"), ["mango day line"])
        XCTAssertEqual(try column("SELECT scope_key FROM summary WHERE scope='conversation' ORDER BY scope_key"), ["2", "3"])
        XCTAssertEqual(try column("SELECT title FROM thread"), [])
        XCTAssertEqual(try column("SELECT conversation_id FROM conversation_person"), [])
        XCTAssertEqual(try column("SELECT conversation_id FROM conversation_thread"), [])
        XCTAssertTrue(try column("SELECT name FROM person").contains("Dan"), "a person's name stays")
        XCTAssertEqual(try column("SELECT count(*) FROM transcript_chunk WHERE text LIKE '%banana%'"), ["0"])
        for query in ["SELECT text FROM main.transcript_chunk", "SELECT * FROM main.rule_processing_interval",
                      "WITH x AS (SELECT * FROM main.item) SELECT text FROM x", "SELECT name FROM sqlite_temp_master"] {
            let result = try sql(query)
            XCTAssertFalse(try AskTools.json(result).contains("banana"), query); XCTAssertNotNil(result["error"], query)
        }
    }
    /// ASK-6: a topic id SQLite matches to the kept-private topic's row ("2.0", " 2 ") is checked as that row.
    func testKeptPrivateTopicIsNotReadByANonCanonicalID() throws {
        let f = try keptPrivateFixture(); var state = AskTools.State()
        for id in ["2.0", " 2 ", "2"] {
            let topic = try f.call("read", ["what": "topic", "id": id, "parts": [], "page": ""], state: &state)
            XCTAssertNotNil(topic["error"], id); XCTAssertFalse(try AskTools.json(topic).contains("Deck"), id)
        }
    }
    /// ASK-6: a conversation retired into a kept-private one is kept private with it, though its own span misses the
    /// Keep Private stretch.
    func testConversationMergedIntoAKeptPrivateOneIsKeptPrivate() throws {
        let f = try keptPrivateFixture(); var state = AskTools.State()
        try f.write { db in
            try db.execute(sql: "INSERT INTO conversation(id,start_time,end_time,day,state,merged_into) VALUES(4,?,?,'2026-11-03','merged',1)",
                           arguments: [MadeFixture.t1 + 600_000, MadeFixture.t1 + 1_200_000])
            try db.execute(sql: "INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine) VALUES(1,1793719600,1793719605,'Dan: cherry retired line','fixture')")
        }
        let read = try f.call("read", ["what": "conversation", "id": "4", "parts": [], "page": ""], state: &state)
        XCTAssertNotNil(read["error"]); XCTAssertFalse(try AskTools.json(read).contains("cherry"))
        let rows = try f.call("sql", ["query": "SELECT id FROM conversation WHERE id=4", "page": ""], state: &state)
        XCTAssertNil(rows["error"]); XCTAssertEqual((rows["rows"] as? [[Any]])?.count, 0)
    }
    /// ASK-6: a kept-private topic is not named on an ordinary conversation or item that is also filed under it.
    func testKeptPrivateTopicIsNotNamedOnOrdinaryConversationsOrItems() throws {
        let f = try keptPrivateFixture(); var state = AskTools.State()
        try f.write { db in
            try db.execute(sql: "INSERT INTO conversation_thread VALUES(2,2,1); UPDATE item SET thread_id=2 WHERE id=51")
        }
        let listed = try AskTools.json(f.call("list", Self.list("conversations"), state: &state))
        XCTAssertTrue(listed.contains("Footings review")); XCTAssertFalse(listed.contains("Deck"))
        let read = try AskTools.json(f.call("read", ["what": "conversation", "id": "2", "parts": [], "page": ""], state: &state))
        XCTAssertTrue(read.contains("mango item")); XCTAssertFalse(read.contains("Deck"))
    }
    /// ASK-6: a learned detail whose only source is a conversation retired into a kept-private one is not shown.
    func testProfileDetailFromAConversationMergedIntoAKeptPrivateOneIsLeftOut() throws {
        let f = try keptPrivateFixture(); var state = AskTools.State()
        try f.write { db in
            try db.execute(sql: "INSERT INTO conversation(id,start_time,end_time,day,state,merged_into) VALUES(4,?,?,'2026-11-03','merged',1)",
                           arguments: [MadeFixture.t1 + 600_000, MadeFixture.t1 + 1_200_000])
            try db.execute(sql: "INSERT INTO profile_fact(id,person_id,field,display_value,normalized_value,author,created_at,updated_at) VALUES(90,2,'coffee','Cherry oat milk','cherry oat milk','learned',1,1)")
            try db.execute(sql: """
                INSERT INTO profile_fact_evidence(fact_id,conversation_id,transcript_rev,start_time,end_time,line_key,sentence,created_at)
                VALUES(90,4,0,?,?,'seg@1','Dan takes cherry oat milk.',5000)
                """, arguments: [MadeFixture.t1 + 700_000, MadeFixture.t1 + 705_000])
        }
        let person = try AskTools.json(f.call("read", ["what": "person", "id": "2", "parts": [], "page": ""], state: &state))
        XCTAssertTrue(person.contains("mango item")); XCTAssertFalse(person.contains("herry oat milk"))
    }
    /// ASK-6: a made file citing a kept-private line is kept private; one citing an ordinary line still reads.
    func testFileCitingAKeptPrivateLineIsLeftOut() throws {
        let f = try keptPrivateFixture(); var state = AskTools.State()
        try f.write { db in
            try db.execute(sql: "INSERT INTO made_item(id,uid,kind,title,spec,spec_version,created_at) VALUES(70,'kept-file','document','banana file','{}',1,5000),(71,'open-file','document','mango file','{}',1,5000)")
            try db.execute(sql: "INSERT INTO made_item_source(made_item_id,ref,segment_id,start_time,end_time,quote) VALUES(70,'a1',1,?,?,'banana quote'),(71,'a1',2,?,?,'mango quote')",
                           arguments: [MadeFixture.t1, MadeFixture.t1 + 5_000, MadeFixture.t2, MadeFixture.t2 + 5_000])
        }
        let files = try AskTools.json(f.call("list", Self.list("files"), state: &state))
        XCTAssertFalse(files.contains("banana file")); XCTAssertTrue(files.contains("mango file"))
        XCTAssertNotNil(try f.call("read", ["what": "file", "id": "kept-file", "parts": [], "page": ""], state: &state)["error"])
        XCTAssertNil(try f.call("read", ["what": "file", "id": "open-file", "parts": [], "page": ""], state: &state)["error"])
        let search = try AskTools.json(f.call("search", ["query": "file", "kinds": ["file"], "from": "", "to": "", "page": ""], state: &state))
        XCTAssertFalse(search.contains("banana file")); XCTAssertTrue(search.contains("mango file"))
        let sql = try AskTools.json(f.call("sql", ["query": "SELECT title FROM made_item", "page": ""], state: &state))
        XCTAssertFalse(sql.contains("banana file")); XCTAssertTrue(sql.contains("mango file"))
    }
    /// ASK-6: a kept-private import hides its own lines only, not a pendant conversation recorded at the same time.
    func testKeptPrivateImportDoesNotHideOverlappingPendantLines() throws {
        let f = try keptPrivateFixture(); var state = AskTools.State()
        try f.write { db in
            // The import (conversation 3, t3 ± 1 min) is kept private by a stretch the pendant conversation misses.
            try db.execute(sql: "INSERT INTO rule_processing_interval(rule_id,start_time,end_time,private_level,priority) VALUES('private-import',?,?,'noCloudAI',0)",
                           arguments: [MadeFixture.t3 - 60_000, MadeFixture.t3 - 59_000])
            try db.execute(sql: "INSERT INTO segment(id,start_time,uid) VALUES(4,1793903970,'seg-four')")
            try db.execute(sql: "INSERT INTO conversation(id,start_time,end_time,day,state) VALUES(5,?,?,'2026-11-05','closed')",
                           arguments: [MadeFixture.t3 - 30_000, MadeFixture.t3 + 600_000])
            try db.execute(sql: "INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine) VALUES(4,1793904000,1793904005,'Dan: grape open line','fixture'),(3,1793904000,1793904005,'Me: plum import line','fixture')")
        }
        let grape = try AskTools.json(f.call("search", ["query": "grape", "kinds": [], "from": "", "to": "", "page": ""], state: &state))
        XCTAssertTrue(grape.contains("grape open line"), "the pendant line is not kept private")
        let plum = try AskTools.json(f.call("search", ["query": "plum", "kinds": [], "from": "", "to": "", "page": ""], state: &state))
        XCTAssertFalse(plum.contains("plum import line"), "the import's own line is")
        let sql = try AskTools.json(f.call("sql", ["query": "SELECT text FROM transcript_chunk WHERE segment_id IN (3,4)", "page": ""], state: &state))
        XCTAssertTrue(sql.contains("grape open line")); XCTAssertFalse(sql.contains("plum import line"))
    }
    /// ASK-6: with no Keep Private routine the same material reads as before, so the filter is what left it out.
    func testWithoutKeepPrivateTheSameMaterialReads() throws {
        let f = try keptPrivateFixture(); var state = AskTools.State()
        try f.write { db in try db.execute(sql: "DELETE FROM rule_processing_interval") }
        let read = try f.call("read", AskToolFixture.read, state: &state)
        XCTAssertNil(read["error"])
        let search = try f.call("search", ["query": "banana", "kinds": [], "from": "", "to": "", "page": ""], state: &state)
        XCTAssertGreaterThan((search["hits"] as? [Any])?.count ?? 0, 0)
        let lines = try f.call("sql", ["query": "SELECT count(*) FROM transcript_chunk", "page": ""], state: &state)
        XCTAssertEqual((lines["rows"] as? [[Any]])?.first?.first as? Int64, 2)
    }
    /// ASK-6: a Keep Private conversation on screen is not described to the model: no ids, recap or screen title.
    func testKeptPrivateConversationOnScreenIsNotDescribedInThePrompt() throws {
        let f = try keptPrivateFixture()
        let scope = AskStore.Scope.conversation(start: MadeFixture.t1 - 60_000, end: MadeFixture.t1 + 1_200_000)
        let request = try AskPrompt(database: f.database).request(question: "What was this?", scope: scope, threadID: nil, screenHint: "Deck planning")
        XCTAssertFalse(request.input.contains("Deck planning")); XCTAssertFalse(request.input.contains("secret gist"))
        XCTAssertTrue(request.input.contains("kept-private conversation"))
        let open = try AskPrompt(database: f.database).request(question: "What was this?", scope: .conversation(start: MadeFixture.t2 - 60_000, end: MadeFixture.t2 + 600_000), threadID: nil)
        XCTAssertTrue(open.input.contains("Footings review"))
    }

    func testPersonalModelDerivesOptionalReaderFieldsFromOneTableAndKeepsSharedStrictness() throws {
        let f = try AskToolFixture(); var state = AskTools.State()
        let sharedRead = try XCTUnwrap(AskTools.definitions.first { $0.name == "read" })
        XCTAssertEqual(Set(sharedRead.parameters["required"]!.array!.compactMap(\.string)), ["what", "id", "parts", "page"])
        XCTAssertEqual(sharedRead.parameters["additionalProperties"], .bool(false))

        let personal = AskTools.personalDefinitions
        for (name, required) in [("search", ["query"]), ("list", ["what"]), ("read", ["what", "id"]), ("sql", ["query"])] {
            let tool = try XCTUnwrap(personal.first { $0.name == name }, name)
            XCTAssertEqual(Set(tool.parameters["required"]!.array!.compactMap(\.string)), Set(required), name)
            XCTAssertEqual(tool.parameters["additionalProperties"], .bool(false), name)
            _ = try XCTUnwrap(tool.parameters["properties"])
        }
        for excluded in ["create_reminder", "create_event", "update_recap", "add_note", "separate_conversation", "combine_conversations"] {
            XCTAssertNil(personal.first { $0.name == excluded }, excluded)
        }
        for kept in ["save_file", "open_files", "set_local_preference"] {
            let tool = personal.first { $0.name == kept }
            XCTAssertNotNil(tool, kept)
            XCTAssertEqual(tool?.parameters, AskTools.definitions.first { $0.name == kept }?.parameters, kept)
        }
        // Concrete dispatcher check: every AskLocalAction (including place_import and save_file)
        // is a confirmation-backed proposal, so it stays offered with strict arguments.
        for action in AskLocalAction.allCases {
            XCTAssertNotNil(personal.first { $0.name == action.rawValue }, action.rawValue)
            XCTAssertFalse(AskTools.personalExcludedTools.contains(action.rawValue), action.rawValue)
        }
        let madeBefore = try f.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM made_item") ?? 0 }
        let proposed = try f.call("save_file", AskToolFixture.save, state: &state)
        XCTAssertEqual(proposed["status"] as? String, "proposed")
        XCTAssertEqual(try f.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM made_item") ?? 0 }, madeBefore)

        // Missing optional reader fields get safe defaults and run.
        let missingRead = ProviderToolCall(callID: "c", name: "read", arguments: #"{"what":"conversation","id":"1"}"#)
        let normalized = AskTools.personalCall(missingRead)
        let readArgs = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(normalized.arguments.utf8)) as? [String: Any])
        XCTAssertEqual(readArgs["parts"] as? [String], [])
        XCTAssertEqual(readArgs["page"] as? String, "")
        let readResult = try f.call("read", readArgs, state: &state)
        XCTAssertNotNil(readResult["conversation"]); XCTAssertNil(readResult["error"])

        // Shared validation still rejects omitted optional keys unless the personal normalizer ran.
        let strict = try f.call("read", ["what": "conversation", "id": "1"], state: &state)
        XCTAssertNotNil(strict["error"] as? String)

        // Wrong types, extra keys and missing required keys are preserved, not repaired.
        let wrong = AskTools.personalCall(.init(callID: "c", name: "read", arguments: #"{"what":"conversation","id":"1","parts":"transcript"}"#))
        let wrongArgs = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(wrong.arguments.utf8)) as? [String: Any])
        XCTAssertEqual(wrongArgs["parts"] as? String, "transcript")
        XCTAssertNotNil(try f.call("read", wrongArgs, state: &state)["error"] as? String)

        let extra = AskTools.personalCall(.init(callID: "c", name: "read", arguments: #"{"what":"conversation","id":"1","extra":"x"}"#))
        let extraArgs = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(extra.arguments.utf8)) as? [String: Any])
        XCTAssertEqual(extraArgs["extra"] as? String, "x")
        XCTAssertNotNil(try f.call("read", extraArgs, state: &state)["error"] as? String)

        let missingRequired = AskTools.personalCall(.init(callID: "c", name: "read", arguments: #"{"what":"conversation"}"#))
        let missingRequiredArgs = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(missingRequired.arguments.utf8)) as? [String: Any])
        XCTAssertNil(missingRequiredArgs["id"])
        XCTAssertNotNil(try f.call("read", missingRequiredArgs, state: &state)["error"] as? String)

        // Confirmation-backed structured action arguments stay strict: normalization does not touch them.
        let save = ProviderToolCall(callID: "c", name: "save_file", arguments: ##"{"title":"Notes","kind":"document","content":"# Deck"}"##)
        XCTAssertEqual(AskTools.personalCall(save).arguments, save.arguments)

        // list normalizes its filters and still returns conversations; list itself returns no transcript refs.
        var listState = AskTools.State()
        let listCall = AskTools.personalCall(.init(callID: "c", name: "list", arguments: #"{"what":"conversations"}"#))
        let listArgs = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(listCall.arguments.utf8)) as? [String: Any])
        let listed = try f.call("list", listArgs, state: &listState)
        XCTAssertNotNil(listed["conversations"]); XCTAssertNil(listed["error"])
        XCTAssertTrue(listState.refs.isEmpty)
    }
}
