import XCTest
import GRDB
@testable import Recap

final class AskStoreTests: XCTestCase {
    private let first = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee", second = "ffffffff-bbbb-cccc-dddd-eeeeeeeeeeee"
    private var clock: Int64 = 1_000
    private var uids = 0

    /// ProcessingStoreTests' shape: two segments with uids, one without, a person and a topic.
    private func fixture() throws -> (RecapDatabase, AskStore) {
        let database = try RecapDatabase(path: ":memory:")
        try database.queue.write { db in
            try db.execute(sql: """
                INSERT INTO segment(id,start_time,uid) VALUES(70,100.0006,?),(80,101,?);
                INSERT INTO segment(id,start_time) VALUES(90,103);
                INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine) VALUES(70,100.0006,100.0214,'first quote','fixture'),(80,101,102,'second quote','fixture');
                INSERT INTO person(id,name) VALUES(2,'Dan');
                INSERT INTO thread(id,title) VALUES(3,'Deck');
                """, arguments: [first, second])
        }
        uids = 0
        let store = AskStore(database: database, now: { [unowned self] in clock }, makeUID: { [unowned self] in uids += 1; return "uid-\(uids)" })
        return (database, store)
    }
    private var secondAnchor: AskStore.Anchor { .init(segmentID: 80, startTime: 101_000, endTime: 102_000, quote: "second quote") }
    private var firstAnchor: AskStore.Anchor { .init(segmentID: 70, startTime: 100_001, endTime: 100_021, quote: "first quote") }

    /// A topic-scoped exchange, answered, with one made item citing the two anchors out of time order.
    private func madeItem(_ database: RecapDatabase, _ store: AskStore, title: String = "Deck plan") throws -> (uid: String, exchange: Int64, thread: Int64) {
        try database.queue.write { db in
            let ids = try store.beginExchange(db, threadID: nil, question: "What about the deck?", scope: .topic(id: 3), scopeLabel: "Deck")
            try store.finishExchange(db, exchangeID: ids.exchangeID, exchangeUID: ids.exchangeUID, answer: "Answer [a1]", sources: [secondAnchor], engine: "cloud")
            let uid = try store.addMadeItem(db, exchangeID: ids.exchangeID, exchangeUID: ids.exchangeUID, kind: .document, title: title, spec: #"{"blocks":[]}"#, specVersion: 1, sources: [secondAnchor, firstAnchor])
            return (uid, ids.exchangeID, ids.threadID)
        }
    }
    private func count(_ database: RecapDatabase, _ sql: String) throws -> Int {
        try database.queue.read { try Int.fetchOne($0, sql: sql) ?? -1 }
    }
    private func payload(_ database: RecapDatabase, kind: String) throws -> [String: Any] {
        let json = try database.queue.read { try XCTUnwrap(String.fetchOne($0, sql: "SELECT payload FROM owner_action WHERE kind=?", arguments: [kind])) }
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
    }
    private func rawPayload(_ database: RecapDatabase, kind: String) throws -> String {
        try database.queue.read { try XCTUnwrap(String.fetchOne($0, sql: "SELECT payload FROM owner_action WHERE kind=?", arguments: [kind])) }
    }
    private func failJournal(_ database: RecapDatabase) throws {
        try database.queue.write { try $0.execute(sql: "CREATE TRIGGER fail_journal BEFORE INSERT ON owner_action BEGIN SELECT RAISE(ABORT,'journal fixture'); END") }
    }
    private func assertError(_ expected: AskStore.StoreError, _ body: @autoclosure () throws -> Any, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try body(), file: file, line: line) { XCTAssertEqual($0 as? AskStore.StoreError, expected, file: file, line: line) }
    }

    // MARK: Rename

    func testRenameSetsTitleAndJournalsOneMadeRenameWithObjectSourcesAndNoQuote() throws {
        let (database, store) = try fixture()
        let made = try madeItem(database, store)
        clock = 5_000
        XCTAssertTrue(try store.rename(uid: made.uid, title: "  New title \n"))
        let item = try XCTUnwrap(store.madeItem(uid: made.uid))
        XCTAssertEqual(item.title, "New title")
        XCTAssertEqual(item.renamedAt, 5_000)
        let row = try XCTUnwrap(database.queue.read { try Row.fetchOne($0, sql: "SELECT * FROM owner_action") })
        XCTAssertEqual(try count(database, "SELECT count(*) FROM owner_action"), 1)
        XCTAssertEqual(row["kind"] as String, "made-rename")
        XCTAssertEqual(row["at"] as Int64, 5_000)
        XCTAssertEqual(row["replayed_at"] as Int64, 5_000)
        XCTAssertTrue(row["item_uid"] as DatabaseValue == .null)
        XCTAssertTrue(row["uploaded_at"] as DatabaseValue == .null)
        let json = try payload(database, kind: "made-rename")
        XCTAssertEqual(json.keys.sorted(), ["made_uid", "sources", "title"])
        XCTAssertEqual(json["made_uid"] as? String, made.uid)
        XCTAssertEqual(json["title"] as? String, "New title")
        let sources = try XCTUnwrap(json["sources"] as? [[String: Any]])
        XCTAssertEqual(sources.map { $0.keys.sorted() }, [["end_time", "segment_uid", "start_time"], ["end_time", "segment_uid", "start_time"]])
        // readItem's order (time, then segment uid), not the order the anchors were given in.
        XCTAssertEqual(sources.map { $0["segment_uid"] as? String }, [first, second])
        XCTAssertEqual(sources.map { ($0["start_time"] as? NSNumber)?.int64Value }, [100_001, 101_000])
        XCTAssertEqual(sources.map { ($0["end_time"] as? NSNumber)?.int64Value }, [100_021, 102_000])
        let raw = try database.queue.read { try String.fetchOne($0, sql: "SELECT payload FROM owner_action") ?? "" }
        XCTAssertFalse(raw.contains("quote"))
        XCTAssertFalse(raw.contains("first quote"))
        // A made item is not an item: no rollup scope moves.
        XCTAssertEqual(try count(database, "SELECT count(*) FROM rollup_input"), 0)
    }

    func testRenameRollsBackWithItsJournal() throws {
        let (database, store) = try fixture()
        let made = try madeItem(database, store)
        try failJournal(database)
        let before = try store.madeItem(uid: made.uid)
        XCTAssertThrowsError(try store.rename(uid: made.uid, title: "Must roll back"))
        XCTAssertEqual(try store.madeItem(uid: made.uid), before)
        XCTAssertNil(before?.renamedAt)
        XCTAssertEqual(try count(database, "SELECT count(*) FROM owner_action"), 0)
    }

    func testSameTitleRenameWritesNothingAndEmptyOrLongTitlesThrow() throws {
        let (database, store) = try fixture()
        let made = try madeItem(database, store)
        XCTAssertFalse(try store.rename(uid: made.uid, title: " Deck plan "))
        XCTAssertNil(try store.madeItem(uid: made.uid)?.renamedAt)
        assertError(.invalidInput, try store.rename(uid: made.uid, title: ""))
        assertError(.invalidInput, try store.rename(uid: made.uid, title: " \n\t"))
        assertError(.invalidInput, try store.rename(uid: made.uid, title: String(repeating: "x", count: 81)))
        XCTAssertEqual(try count(database, "SELECT count(*) FROM owner_action"), 0)
        XCTAssertEqual(try store.madeItem(uid: made.uid)?.title, "Deck plan")
        XCTAssertTrue(try store.rename(uid: made.uid, title: String(repeating: "👨‍👩‍👧", count: 80)))
        XCTAssertEqual(try count(database, "SELECT count(*) FROM owner_action"), 1)
    }

    func testRenameWithASourceOnASegmentWithoutUIDThrowsAndRollsBack() throws {
        let (database, store) = try fixture()
        let uid = try database.queue.write { db -> String in
            let ids = try store.beginExchange(db, threadID: nil, question: "q", scope: .everything, scopeLabel: "")
            return try store.addMadeItem(db, exchangeID: ids.exchangeID, exchangeUID: ids.exchangeUID, kind: .chart, title: "c", spec: "{}", specVersion: 1,
                                         sources: [.init(segmentID: 90, startTime: 103_000, endTime: 103_500, quote: "no uid")])
        }
        assertError(.missingSegmentUID, try store.rename(uid: uid, title: "Renamed"))
        assertError(.missingSegmentUID, try store.delete(uid: uid))
        assertError(.missingSegmentUID, try store.madeItem(uid: uid))
        XCTAssertEqual(try count(database, "SELECT count(*) FROM owner_action"), 0)
        XCTAssertEqual(try count(database, "SELECT count(*) FROM made_item WHERE title='c' AND renamed_at IS NULL"), 1)
        XCTAssertEqual(try count(database, "SELECT count(*) FROM made_purge"), 0)
    }

    // MARK: Delete

    func testDeleteWritesTwoPurgeRowsAndATextFreeMadeDeleteAndKeepsTheAnswer() throws {
        let (database, store) = try fixture()
        let made = try madeItem(database, store, title: "Secret zebra plan")
        XCTAssertEqual(try count(database, "SELECT count(*) FROM made_item_source"), 2)
        XCTAssertEqual(try count(database, "SELECT count(*) FROM made_item_input"), 0)
        clock = 7_000
        try store.delete(uid: made.uid)
        XCTAssertEqual(try store.pendingPurges(), [.init(path: "made/\(made.uid)/", requestedAt: 7_000), .init(path: "tmp/made-share/\(made.uid)/", requestedAt: 7_000)])
        XCTAssertNil(try store.madeItem(uid: made.uid))
        XCTAssertEqual(try count(database, "SELECT count(*) FROM made_item_source"), 0)
        XCTAssertEqual(try count(database, "SELECT count(*) FROM made_item_input"), 0)
        let exchange = try XCTUnwrap(store.exchanges(threadID: made.thread).first)
        XCTAssertEqual(exchange.answer, "Answer [a1]")
        XCTAssertEqual(exchange.sources.count, 1)
        let row = try XCTUnwrap(database.queue.read { try Row.fetchOne($0, sql: "SELECT * FROM owner_action") })
        XCTAssertEqual(try count(database, "SELECT count(*) FROM owner_action"), 1)
        XCTAssertEqual(row["kind"] as String, "made-delete")
        XCTAssertEqual(row["replayed_at"] as Int64, row["at"] as Int64)
        XCTAssertTrue(row["item_uid"] as DatabaseValue == .null)
        XCTAssertTrue(row["uploaded_at"] as DatabaseValue == .null)
        let json = try payload(database, kind: "made-delete")
        XCTAssertEqual(json.keys.sorted(), ["made_uid", "sources"])
        let sources = try XCTUnwrap(json["sources"] as? [[String: Any]])
        XCTAssertEqual(sources.map { $0.keys.sorted() }, [["end_time", "segment_uid", "start_time"], ["end_time", "segment_uid", "start_time"]])
        XCTAssertEqual(sources.map { $0["segment_uid"] as? String }, [first, second])
        let raw: String = row["payload"]
        for text in ["Secret", "zebra", "quote", "blocks", "title", "Dan", "Deck"] { XCTAssertFalse(raw.contains(text), text) }
    }

    func testDeleteRollsBackWithItsJournal() throws {
        let (database, store) = try fixture()
        let made = try madeItem(database, store)
        try failJournal(database)
        let before = try store.madeItem(uid: made.uid)
        XCTAssertThrowsError(try store.delete(uid: made.uid))
        XCTAssertEqual(try store.madeItem(uid: made.uid), before)
        XCTAssertEqual(try store.pendingPurges(), [])
        XCTAssertEqual(try count(database, "SELECT count(*) FROM owner_action"), 0)
    }

    func testARepeatedPurgeKeepsTheEarliestRequestAndClearPurgeRemovesOnlyItsRow() throws {
        let (database, store) = try fixture()
        let made = try madeItem(database, store)
        try database.queue.write { try $0.execute(sql: "INSERT INTO made_purge(path,requested_at) VALUES(?,10),('made/other/',20)", arguments: ["made/\(made.uid)/"]) }
        clock = 9_000
        try store.delete(uid: made.uid)
        XCTAssertEqual(try store.pendingPurges(), [.init(path: "made/\(made.uid)/", requestedAt: 10), .init(path: "made/other/", requestedAt: 20),
                                                   .init(path: "tmp/made-share/\(made.uid)/", requestedAt: 9_000)])
        XCTAssertTrue(try store.clearPurge(path: "made/\(made.uid)/"))
        XCTAssertFalse(try store.clearPurge(path: "made/\(made.uid)/"))
        XCTAssertEqual(try store.pendingPurges().map(\.path), ["made/other/", "tmp/made-share/\(made.uid)/"])
    }

    func testUnknownUIDThrowsNotFoundForRenameAndDeleteAndWritesNothing() throws {
        let (database, store) = try fixture()
        _ = try madeItem(database, store)
        let before = try database.queue.read { db in try ["made_item", "made_purge", "owner_action"].map { try Row.fetchAll(db, sql: "SELECT * FROM \($0) ORDER BY rowid") } }
        assertError(.notFound, try store.rename(uid: "missing", title: "x"))
        assertError(.notFound, try store.delete(uid: "missing"))
        XCTAssertEqual(try database.queue.read { db in try ["made_item", "made_purge", "owner_action"].map { try Row.fetchAll(db, sql: "SELECT * FROM \($0) ORDER BY rowid") } }, before)
    }

    func testPurgePathsRefuseAUIDThatIsNotOnePathComponent() throws {
        XCTAssertEqual(try AskStore.purgePaths(uid: "0f8e-ab_C"), ["made/0f8e-ab_C/", "tmp/made-share/0f8e-ab_C/"])
        for uid in ["", ".", "..", "../x", "a/b", "a b"] { assertError(.invalidInput, try AskStore.purgePaths(uid: uid)) }
        let database = try RecapDatabase(path: ":memory:")
        let store = AskStore(database: database, now: { 1 }, makeUID: { "../escape" })
        try database.queue.write { db in
            let ids = try store.beginExchange(db, threadID: nil, question: "q", scope: .everything, scopeLabel: "")
            assertError(.invalidInput, try store.addMadeItem(db, exchangeID: ids.exchangeID, exchangeUID: ids.exchangeUID, kind: .chart, title: "", spec: "{}", specVersion: 1, sources: []))
        }
        XCTAssertEqual(try database.queue.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM made_item") }, 0)
    }

    // MARK: Store flows

    func testBeginExchangeTitlesANewThreadInSwiftCharactersAndASecondQuestionLeavesIt() throws {
        let (database, store) = try fixture()
        let family = "👨‍👩‍👧"
        let question = "  " + String(repeating: "a", count: 79) + family + "b tail\n"
        let ids = try database.queue.write { db in
            try store.beginExchange(db, threadID: nil, question: question, scope: .everything, scopeLabel: "Everything")
        }
        let thread = try XCTUnwrap(store.threads(limit: 10).first)
        XCTAssertEqual(thread.title, String(repeating: "a", count: 79) + family)
        XCTAssertEqual(thread.title.count, 80)
        XCTAssertGreaterThan(thread.title.unicodeScalars.count, 80)
        XCTAssertEqual(thread.createdAt, 1_000)
        XCTAssertEqual(thread.updatedAt, 1_000)
        clock = 2_000
        let second = try database.queue.write { db in
            try store.beginExchange(db, threadID: ids.threadID, question: "And then?", scope: .conversation(start: 100_001, end: 102_000), scopeLabel: "Deck footing")
        }
        XCTAssertEqual(second.threadID, ids.threadID)
        XCTAssertEqual(try store.threads(limit: 10), [thread])
        let exchanges = try store.exchanges(threadID: ids.threadID)
        XCTAssertEqual(exchanges.map(\.id), [ids.exchangeID, second.exchangeID])
        XCTAssertEqual(exchanges[0].question, String(repeating: "a", count: 79) + family + "b tail")
        XCTAssertEqual(exchanges[0].scope, .everything)
        XCTAssertEqual(exchanges[0].sentLines, 0)
        XCTAssertEqual(exchanges[1].scope, .conversation(start: 100_001, end: 102_000))
        XCTAssertEqual(exchanges[1].scopeLabel, "Deck footing")
        XCTAssertEqual(exchanges.map(\.state), ["asking", "asking"])
        XCTAssertEqual(exchanges.map(\.askedAt), [1_000, 2_000])
        XCTAssertEqual(exchanges[1].engine, "")
        XCTAssertNil(exchanges[1].answeredAt)
    }

    func testBadArgumentsThrowAndWriteNothing() throws {
        let (database, store) = try fixture()
        let began = try database.queue.write { db in
            try store.beginExchange(db, threadID: nil, question: "q", scope: .everything, scopeLabel: "")
        }
        let exchange = began.exchangeID, exchangeUID = began.exchangeUID
        let before = try database.queue.read { db in try ["ask_thread", "ask_exchange", "ask_exchange_input"].map { try Row.fetchAll(db, sql: "SELECT * FROM \($0) ORDER BY rowid") } }
        try database.queue.write { db in
            assertError(.invalidInput, try store.beginExchange(db, threadID: nil, question: " \n ", scope: .everything, scopeLabel: ""))
            assertError(.invalidInput, try store.beginExchange(db, threadID: nil, question: "q", scope: .conversation(start: 9, end: 8), scopeLabel: ""))
            assertError(.notFound, try store.beginExchange(db, threadID: 999, question: "q", scope: .everything, scopeLabel: ""))
            assertError(.notFound, try store.beginAttempt(db, exchangeID: 999, exchangeUID: "missing", provider: "xai", model: "m"))
            assertError(.notFound, try store.addMadeItem(db, exchangeID: 999, exchangeUID: "missing", kind: .chart, title: "", spec: "{}", specVersion: 1, sources: []))
            assertError(.invalidInput, try store.finishExchange(db, exchangeID: exchange, exchangeUID: exchangeUID, answer: "a", sources: [], engine: "grok"))
            assertError(.invalidInput, try store.finishExchange(db, exchangeID: exchange, exchangeUID: exchangeUID, answer: "a", sources: [], engine: ""))
            assertError(.invalidInput, try store.finishExchange(db, exchangeID: exchange, exchangeUID: exchangeUID, answer: "a", sources: [.init(segmentID: 70, startTime: 5, endTime: 4, quote: "")], engine: "cloud"))

        }
        XCTAssertEqual(try database.queue.read { db in try ["ask_thread", "ask_exchange", "ask_exchange_input"].map { try Row.fetchAll(db, sql: "SELECT * FROM \($0) ORDER BY rowid") } }, before)
        XCTAssertEqual(try store.exchanges(threadID: 1).first?.state, "asking")
    }

    func testAddMadeItemNumbersRefsAndChecksTitleAndAnchors() throws {
        let (database, store) = try fixture()
        let made = try madeItem(database, store)
        let item = try XCTUnwrap(store.madeItem(uid: made.uid))
        XCTAssertEqual(item.kind, .document)
        XCTAssertEqual(item.title, "Deck plan")
        XCTAssertEqual(item.spec, #"{"blocks":[]}"#)
        XCTAssertEqual(item.specVersion, 1)
        XCTAssertEqual(item.exchangeID, made.exchange)
        XCTAssertEqual(item.originTopicID, 3)
        XCTAssertNil(item.originPersonID)
        XCTAssertEqual(item.createdAt, 1_000)
        // Refs follow the order given (a1 = the second segment); reads come back in time order.
        XCTAssertEqual(item.sources.map(\.ref), ["a2", "a1"])
        XCTAssertEqual(item.sources.map(\.segmentUID), [first, second])
        XCTAssertEqual(item.sources.map(\.quote), ["first quote", "second quote"])
        XCTAssertEqual(try store.exchanges(threadID: made.thread).first?.sources.map(\.ref), ["a1"])

        try database.queue.write { db in
            let ids = try store.beginExchange(db, threadID: nil, question: "q", scope: .person(id: 2), scopeLabel: "Dan")
            // Its numbering is its own: a1 again, in the order given.
            let numbered = try store.addMadeItem(db, exchangeID: ids.exchangeID, exchangeUID: ids.exchangeUID, kind: .sheet, title: "  ", spec: "{}", specVersion: 2,
                                                 sources: [firstAnchor, secondAnchor, .init(segmentID: 80, startTime: 101_500, endTime: 101_900, quote: "third")])
            let bare = try store.addMadeItem(db, exchangeID: ids.exchangeID, exchangeUID: ids.exchangeUID, kind: .chart, title: "   Long " + String(repeating: "y", count: 90), spec: "{}", specVersion: 1, sources: [])

            assertError(.invalidInput, try store.addMadeItem(db, exchangeID: ids.exchangeID, exchangeUID: ids.exchangeUID, kind: .diagram, title: "t", spec: "{}", specVersion: 1,
                                                             sources: [.init(segmentID: 70, startTime: 2, endTime: 1, quote: "")]))
            let sheet = try XCTUnwrap(store.madeItem(db, uid: numbered))
            XCTAssertEqual(sheet.title, "Untitled sheet")
            XCTAssertEqual(sheet.originPersonID, 2)
            XCTAssertNil(sheet.originTopicID)
            XCTAssertEqual(sheet.sources.map(\.ref), ["a1", "a2", "a3"])
            XCTAssertEqual(sheet.sources.map(\.startTime), [100_001, 101_000, 101_500])
            let chart = try XCTUnwrap(store.madeItem(db, uid: bare))
            XCTAssertEqual(chart.title, "Long " + String(repeating: "y", count: 75))
            XCTAssertEqual(chart.sources, [])
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM made_item_input WHERE made_item_id=?", arguments: [chart.id]), 0)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM made_item WHERE kind='diagram'"), 0)
        }
    }

    func testFinishExchangeReturnsFalseAndWritesNothingForADeletedOrAnsweredExchange() throws {
        let (database, store) = try fixture()
        try database.queue.write { db in
            let ids = try store.beginExchange(db, threadID: nil, question: "q", scope: .everything, scopeLabel: "")
            let gone = try store.beginExchange(db, threadID: ids.threadID, question: "gone", scope: .everything, scopeLabel: "")
            // A forget deletes the request still out (the highest id), then a new question is asked before
            // the late answer arrives (R130 a). The new exchange must not take the old id, and must stay untouched.
            try db.execute(sql: "DELETE FROM ask_exchange WHERE id=?", arguments: [gone.exchangeID])
            let replacement = try store.beginExchange(db, threadID: nil, question: "new question", scope: .everything, scopeLabel: "")
            XCTAssertGreaterThan(replacement.exchangeID, gone.exchangeID)
            XCTAssertNotEqual(replacement.exchangeUID, gone.exchangeUID)
            let untouched = try store.exchanges(db, threadID: replacement.threadID)
            clock = 3_000
            XCTAssertFalse(try store.finishExchange(db, exchangeID: gone.exchangeID, exchangeUID: gone.exchangeUID, answer: "late", sources: [firstAnchor], engine: "cloud"))
            XCTAssertEqual(try store.exchanges(db, threadID: replacement.threadID), untouched)
            XCTAssertEqual(untouched.map(\.state), ["asking"])
            // Even if an id were reused (forced here with an explicit id), the uid keeps every late write out.
            try db.execute(sql: "INSERT INTO ask_exchange(id,uid,thread_id,scope_kind,question,asked_at) VALUES(?,'squatter',?,'everything','other',1000)",
                           arguments: [gone.exchangeID, replacement.threadID])
            XCTAssertFalse(try store.finishExchange(db, exchangeID: gone.exchangeID, exchangeUID: gone.exchangeUID, answer: "late", sources: [firstAnchor], engine: "cloud"))
            XCTAssertFalse(try store.failExchange(db, exchangeID: gone.exchangeID, exchangeUID: gone.exchangeUID))
            assertError(.notFound, try store.beginAttempt(db, exchangeID: gone.exchangeID, exchangeUID: gone.exchangeUID, provider: "xai", model: "m"))
            assertError(.notFound, try store.addMadeItem(db, exchangeID: gone.exchangeID, exchangeUID: gone.exchangeUID, kind: .chart, title: "t", spec: "{}", specVersion: 1, sources: []))
            let squatter = try XCTUnwrap(Row.fetchOne(db, sql: "SELECT state,answer,engine,answered_at FROM ask_exchange WHERE uid='squatter'"))
            XCTAssertEqual(squatter["state"] as String, "asking")
            XCTAssertEqual(squatter["answer"] as String, "")
            XCTAssertTrue(squatter["answered_at"] as DatabaseValue == .null)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM ask_exchange_input WHERE exchange_id=?", arguments: [gone.exchangeID]), 0)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM ask_attempt"), 0)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM made_item"), 0)
            try db.execute(sql: "DELETE FROM ask_exchange WHERE uid='squatter'")
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM ask_exchange_source"), 0)
            XCTAssertEqual(try Int64.fetchOne(db, sql: "SELECT updated_at FROM ask_thread WHERE id=?", arguments: [ids.threadID]), 1_000)
            XCTAssertEqual(try Int64.fetchOne(db, sql: "SELECT updated_at FROM ask_thread WHERE id=?", arguments: [replacement.threadID]), 1_000)
            XCTAssertTrue(try store.finishExchange(db, exchangeID: ids.exchangeID, exchangeUID: ids.exchangeUID, answer: "first [a1]", sources: [firstAnchor], engine: "device"))
            let answered = try XCTUnwrap(store.exchanges(db, threadID: ids.threadID).first)
            XCTAssertEqual(answered.state, "answered")
            XCTAssertEqual(answered.engine, "device")
            XCTAssertEqual(answered.answer, "first [a1]")
            XCTAssertEqual(answered.answeredAt, 3_000)
            XCTAssertEqual(try Int64.fetchOne(db, sql: "SELECT updated_at FROM ask_thread WHERE id=?", arguments: [ids.threadID]), 3_000)
            clock = 4_000
            XCTAssertFalse(try store.finishExchange(db, exchangeID: ids.exchangeID, exchangeUID: ids.exchangeUID, answer: "again", sources: [secondAnchor], engine: "cloud"))
            XCTAssertFalse(try store.failExchange(db, exchangeID: ids.exchangeID, exchangeUID: ids.exchangeUID))
            XCTAssertEqual(try store.exchanges(db, threadID: ids.threadID), [answered])
            XCTAssertEqual(try Int64.fetchOne(db, sql: "SELECT updated_at FROM ask_thread WHERE id=?", arguments: [ids.threadID]), 3_000)
            XCTAssertFalse(try store.failExchange(db, exchangeID: gone.exchangeID, exchangeUID: gone.exchangeUID))
        }
    }

    func testFailExchangeMovesOnlyAskingToFailed() throws {
        let (database, store) = try fixture()
        try database.queue.write { db in
            let ids = try store.beginExchange(db, threadID: nil, question: "q", scope: .everything, scopeLabel: "")
            XCTAssertTrue(try store.failExchange(db, exchangeID: ids.exchangeID, exchangeUID: ids.exchangeUID))
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT state FROM ask_exchange"), "failed")
            XCTAssertFalse(try store.failExchange(db, exchangeID: ids.exchangeID, exchangeUID: ids.exchangeUID))
            XCTAssertFalse(try store.finishExchange(db, exchangeID: ids.exchangeID, exchangeUID: ids.exchangeUID, answer: "late", sources: [], engine: "cloud"))
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT state FROM ask_exchange"), "failed")
        }
    }

    func testASecondCloseAttemptChangesNothing() throws {
        let (database, store) = try fixture()
        try database.queue.write { db in
            let ids = try store.beginExchange(db, threadID: nil, question: "q", scope: .everything, scopeLabel: "")
            clock = 1_500
            let attempt = try store.beginAttempt(db, exchangeID: ids.exchangeID, exchangeUID: ids.exchangeUID, provider: "xai", model: "grok-4.7")
            let open = try XCTUnwrap(Row.fetchOne(db, sql: "SELECT * FROM ask_attempt WHERE id=?", arguments: [attempt]))
            XCTAssertEqual(open["started_at"] as Int64, 1_500)
            XCTAssertTrue(open["ended_at"] as DatabaseValue == .null)
            XCTAssertTrue(open["outcome"] as DatabaseValue == .null)
            clock = 2_500
            XCTAssertTrue(try store.closeAttempt(db, attemptID: attempt, outcome: .incomplete,
                                                 usage: ProviderUsage(inputTokens: 10, cachedTokens: 2, outputTokens: 30, reasoningTokens: 4),
                                                 cost: ProviderCost(microUSD: 1234, source: .priceTable), responseID: "resp-1"))
            let closed = try XCTUnwrap(Row.fetchOne(db, sql: "SELECT * FROM ask_attempt WHERE id=?", arguments: [attempt]))
            XCTAssertEqual(closed["ended_at"] as Int64, 2_500)
            XCTAssertEqual(closed["outcome"] as String, "incomplete")
            XCTAssertEqual([closed["input_tokens"], closed["cached_tokens"], closed["output_tokens"], closed["reasoning_tokens"], closed["cost_microusd"]] as [Int64?], [10, 2, 30, 4, 1234])
            XCTAssertEqual(closed["cost_source"] as String, "price_table")
            XCTAssertEqual(closed["response_id"] as String, "resp-1")
            clock = 9_999
            XCTAssertFalse(try store.closeAttempt(db, attemptID: attempt, outcome: .error, usage: ProviderUsage(), cost: .unknown, responseID: nil))
            XCTAssertEqual(try Row.fetchOne(db, sql: "SELECT * FROM ask_attempt WHERE id=?", arguments: [attempt]), closed)
            XCTAssertFalse(try store.closeAttempt(db, attemptID: 999, outcome: .ok, usage: ProviderUsage(), cost: .unknown, responseID: nil))
        }
    }

    func testEveryCallerTransactionWriteRefusesToRunOutsideATransaction() throws {
        let (database, store) = try fixture()
        let ids = try database.queue.write { db in
            try store.beginExchange(db, threadID: nil, question: "q", scope: .everything, scopeLabel: "")
        }
        let attempt = try database.queue.write { try store.beginAttempt($0, exchangeID: ids.exchangeID, exchangeUID: ids.exchangeUID, provider: "xai", model: "m") }
        let tables = ["ask_thread", "ask_exchange", "ask_exchange_input", "ask_exchange_source", "ask_attempt", "made_item", "made_item_source", "made_item_input"]
        let snapshot = { try database.queue.read { db in try tables.map { try Row.fetchAll(db, sql: "SELECT * FROM \($0) ORDER BY rowid") } } }
        let before = try snapshot()
        try database.queue.writeWithoutTransaction { db in
            XCTAssertFalse(db.isInsideTransaction)
            assertError(.transactionRequired, try store.beginExchange(db, threadID: nil, question: "q", scope: .everything, scopeLabel: ""))
            assertError(.transactionRequired, try store.beginAttempt(db, exchangeID: ids.exchangeID, exchangeUID: ids.exchangeUID, provider: "xai", model: "m"))
            assertError(.transactionRequired, try store.closeAttempt(db, attemptID: attempt, outcome: .ok, usage: ProviderUsage(), cost: .unknown, responseID: nil))
            assertError(.transactionRequired, try store.finishExchange(db, exchangeID: ids.exchangeID, exchangeUID: ids.exchangeUID, answer: "a", sources: [firstAnchor], engine: "cloud"))
            assertError(.transactionRequired, try store.failExchange(db, exchangeID: ids.exchangeID, exchangeUID: ids.exchangeUID))
            assertError(.transactionRequired, try store.addMadeItem(db, exchangeID: ids.exchangeID, exchangeUID: ids.exchangeUID, kind: .chart, title: "t", spec: "{}", specVersion: 1, sources: [firstAnchor]))
        }
        XCTAssertEqual(try snapshot(), before)
    }

    func testCreatingThreadsExchangesAndMadeItemsWritesNoJournalRow() throws {
        let (database, store) = try fixture()
        let made = try madeItem(database, store)
        try database.queue.write { db in
            let ids = try store.beginExchange(db, threadID: made.thread, question: "more", scope: .everything, scopeLabel: "")
            let attempt = try store.beginAttempt(db, exchangeID: ids.exchangeID, exchangeUID: ids.exchangeUID, provider: "xai", model: "m")
            try store.closeAttempt(db, attemptID: attempt, outcome: .ok, usage: ProviderUsage(), cost: .unknown, responseID: nil)
            try store.failExchange(db, exchangeID: ids.exchangeID, exchangeUID: ids.exchangeUID)
        }
        XCTAssertEqual(try count(database, "SELECT count(*) FROM owner_action"), 0)
        XCTAssertEqual(try count(database, "SELECT count(*) FROM rollup_input"), 0)
    }

    func testReadsUseTheirStatedOrderOnAConstantClockAndTheKindFilterWorks() throws {
        let (database, store) = try fixture()
        clock = 5_000
        let (a, b, c) = try database.queue.write { db in
            let a = try store.beginExchange(db, threadID: nil, question: "A", scope: .everything, scopeLabel: "")
            let b = try store.beginExchange(db, threadID: nil, question: "B", scope: .everything, scopeLabel: "")
            let c = try store.beginExchange(db, threadID: a.threadID, question: "C", scope: .everything, scopeLabel: "")
            return (a, b, c)
        }
        // Equal updated_at: newest id first. Equal asked_at: oldest id first.
        XCTAssertEqual(try store.threads(limit: 10).map(\.title), ["B", "A"])
        XCTAssertEqual(try store.threads(limit: 1).map(\.title), ["B"])
        XCTAssertEqual(try store.exchanges(threadID: a.threadID).map(\.id), [a.exchangeID, c.exchangeID])
        XCTAssertEqual(try store.exchanges(threadID: b.threadID).map(\.question), ["B"])
        let uids = try database.queue.write { db in
            [try store.addMadeItem(db, exchangeID: a.exchangeID, exchangeUID: a.exchangeUID, kind: .chart, title: "c1", spec: "{}", specVersion: 1, sources: []),
             try store.addMadeItem(db, exchangeID: b.exchangeID, exchangeUID: b.exchangeUID, kind: .sheet, title: "s1", spec: "{}", specVersion: 1, sources: []),
             try store.addMadeItem(db, exchangeID: c.exchangeID, exchangeUID: c.exchangeUID, kind: .chart, title: "c2", spec: "{}", specVersion: 1, sources: [])]
        }
        XCTAssertEqual(try store.madeItems().map(\.uid), uids.reversed())
        XCTAssertEqual(try store.madeItems(kind: .chart).map(\.title), ["c2", "c1"])
        XCTAssertEqual(try store.madeItems(kind: .sheet).map(\.title), ["s1"])
        XCTAssertEqual(try store.madeItems(kind: .diagram), [])
        // A later answer moves its thread to the top; a later item comes first whatever its id.
        clock = 6_000
        try database.queue.write { db in
            try store.finishExchange(db, exchangeID: a.exchangeID, exchangeUID: a.exchangeUID, answer: "x", sources: [], engine: "cloud")
            _ = try store.addMadeItem(db, exchangeID: a.exchangeID, exchangeUID: a.exchangeUID, kind: .document, title: "d1", spec: "{}", specVersion: 1, sources: [])
            try db.execute(sql: "UPDATE made_item SET created_at=4000 WHERE title='d1'")
            try db.execute(sql: "UPDATE ask_exchange SET asked_at=4000 WHERE id=?", arguments: [c.exchangeID])
        }
        XCTAssertEqual(try store.threads(limit: 10).map(\.title), ["A", "B"])
        XCTAssertEqual(try store.madeItems().map(\.title), ["c2", "s1", "c1", "d1"])
        XCTAssertEqual(try store.exchanges(threadID: a.threadID).map(\.id), [c.exchangeID, a.exchangeID])
        XCTAssertEqual(try store.pendingPurges(), [])
    }
}

extension AskStoreTests {
    func testCancelAndIncompleteKeepExistingTextAndFileRows() throws {
        let (database, store) = try fixture()
        for incomplete in [false, true] {
            let ids = try database.queue.write { db in
                try store.beginExchange(db, threadID: nil, question: "Make it", scope: .everything, scopeLabel: "")
            }
            try database.queue.write { db in
                try db.execute(sql: "UPDATE ask_exchange SET answer='Kept text' WHERE id=?", arguments: [ids.exchangeID])
                _ = try store.addMadeItem(db, exchangeID: ids.exchangeID, exchangeUID: ids.exchangeUID, kind: .file, title: "Data", spec: "", specVersion: 2, sources: [], format: "txt", filename: "data.txt", content: Data("kept".utf8))
                if incomplete { XCTAssertTrue(try store.markIncomplete(db, exchangeID: ids.exchangeID, exchangeUID: ids.exchangeUID)) }
                else { XCTAssertTrue(try store.cancelExchange(db, exchangeID: ids.exchangeID, exchangeUID: ids.exchangeUID)) }
            }
            let exchange = try XCTUnwrap(store.exchanges(threadID: ids.threadID).first)
            XCTAssertEqual(exchange.state, incomplete ? "incomplete" : "cancelled"); XCTAssertEqual(exchange.answer, "Kept text")
            XCTAssertEqual(try store.madeItems().filter { $0.exchangeID == ids.exchangeID }.count, 1)
        }
    }
}
