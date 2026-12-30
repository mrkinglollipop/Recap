import XCTest
import GRDB
@testable import Recap

/// IMP1: the owner's importance mark folds or keeps a conversation right away, survives rebuilds, Separate and Combine
/// like a bookmark, reaches the mirror only when set, and gives new recaps a few capped examples.
final class ConversationImportanceTests: XCTestCase {
    private func cards(_ f: QueueFixture) throws -> [RecapConversation] {
        try TranscriptRepository(database: f.database, root: f.uploads, rewriteAfterCommit: false).recapConversations()
    }
    private func mark(_ f: QueueFixture, _ id: Int64, _ value: String?) throws -> String? {
        try ConversationImportance.set(value, conversation: id, database: f.database)
    }
    private func card(_ id: String, quiet: Bool, mark: String? = nil) -> RecapConversation {
        var card = RecapConversation(id: id, startMilliseconds: 0, endMilliseconds: 60_000, lines: [], conversationID: 1,
                                     aiTitle: "Title \(id)", aiGist: "A short exchange.")
        card.quietSignal = quiet
        card.ownerSignal = mark
        return card
    }

    func testTheMarkWinsOverTheRecapsOwnSignal() {
        XCTAssertTrue(card("a", quiet: false, mark: ConversationImportance.noise).foldsAsQuiet)
        XCTAssertFalse(card("b", quiet: true, mark: ConversationImportance.matters).foldsAsQuiet)
        XCTAssertTrue(card("c", quiet: true).foldsAsQuiet)
        var bookmarked = card("d", quiet: false, mark: ConversationImportance.noise); bookmarked.bookmarked = true
        XCTAssertFalse(bookmarked.foldsAsQuiet, "a bookmark always shows, even marked Not Important")
        var open = card("e", quiet: false, mark: ConversationImportance.noise); open.isOpen = true
        XCTAssertFalse(open.foldsAsQuiet, "a conversation still going on shows")
        // One marked Not Important folds alone; an unmarked lone quiet one still stays a normal row.
        let lone = QuietConversations.split([card("1", quiet: false), card("2", quiet: false, mark: ConversationImportance.noise)])
        XCTAssertEqual(lone.quiet.map(\.id), ["2"])
        XCTAssertEqual(QuietConversations.label(1), "1 quieter conversation")
        XCTAssertTrue(QuietConversations.split([card("1", quiet: false), card("2", quiet: true)]).quiet.isEmpty)
        XCTAssertEqual(card("x", quiet: true, mark: ConversationImportance.matters).importanceTitle, "Matters")
        XCTAssertEqual(card("y", quiet: true, mark: ConversationImportance.noise).importanceTitle, "Not Important")
        XCTAssertNil(card("z", quiet: true).importanceTitle)
    }

    func testSetReturnsThePreviousMarkAndSurvivesARebuild() throws {
        let f = try QueueFixture(onDisk: true)
        let id = try f.conversation([("first", t0, t0 + 10_000)])
        XCTAssertNil(try mark(f, id, ConversationImportance.noise))
        XCTAssertEqual(try mark(f, id, ConversationImportance.matters), ConversationImportance.noise)
        try f.reopen(); try f.builder.rebuildAll()
        XCTAssertEqual(try XCTUnwrap(cards(f).first).ownerSignal, ConversationImportance.matters)
        XCTAssertEqual(try mark(f, id, nil), ConversationImportance.matters)
        XCTAssertNil(try XCTUnwrap(cards(f).first).ownerSignal)
        XCTAssertThrowsError(try mark(f, Int64.max, ConversationImportance.noise))
    }

    func testSeparateKeepsTheMarkAndCombineKeepsMatters() throws {
        let f = try QueueFixture()
        let id = try f.conversation([("a", t0, t0 + 10_000), ("b", t0 + 70_000, t0 + 80_000)])
        _ = try mark(f, id, ConversationImportance.matters)
        let op = ConversationOperations(store: f.store, settings: { f.settings }, now: { f.now })
        try op.separate(id, at: 2)
        var values = try cards(f)
        XCTAssertEqual(values.count, 2)
        XCTAssertTrue(values.allSatisfy { $0.ownerSignal == ConversationImportance.matters }, "both parts keep the mark")
        // The left part is now Not Important; joining it with a part that matters makes the whole matter.
        _ = try mark(f, id, ConversationImportance.noise)
        try op.combineAny(id, try XCTUnwrap(values.last?.conversationID))
        values = try cards(f)
        XCTAssertEqual(values.count, 1)
        XCTAssertEqual(values.first?.ownerSignal, ConversationImportance.matters)
    }

    func testTheMirrorCarriesTheMarkOnlyWhenSet() throws {
        let f = try QueueFixture()
        let id = try f.conversation([("first", t0, t0 + 10_000)])
        func payload() throws -> [String: Any] {
            let doc = try f.database.queue.read { try MirrorDocument.readAll($0, store: f.store) }.documents[String(id)]
            return try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(doc)) as? [String: Any])
        }
        XCTAssertNil(try payload()["owner_signal"], "an unmarked document is sent as before")
        _ = try mark(f, id, ConversationImportance.noise)
        XCTAssertEqual(try payload()["owner_signal"] as? String, "noise")
    }

    /// Months of marks never grow the request: at most `perMark` of each, the shared-people ones first, then the newest,
    /// never the conversation being written, never one without a recap.
    func testExamplesAreCappedPreferSharedPeopleAndLeaveTheTargetOut() throws {
        let f = try QueueFixture()
        var ids: [Int64] = []
        for index in 0..<6 {
            let start = t0 + Int64(index) * 900_000
            ids.append(try f.conversation([("Talk \(index)", start, start + 4_000)]))
        }
        let target = try f.conversation([("Today", t0 + 9_000_000, t0 + 9_004_000)])
        let unwritten = try f.conversation([("No recap yet", t0 + 9_900_000, t0 + 9_904_000)])
        for cid in ids + [target] { try f.extract(cid, extraction(title: "Title \(cid)", gist: "Gist \(cid)", items: [])) }
        for cid in ids.prefix(5) + [target, unwritten] { _ = try mark(f, cid, ConversationImportance.noise) }
        _ = try mark(f, ids[5], ConversationImportance.matters)
        try f.write { db in
            try db.execute(sql: "INSERT INTO person(id,name) VALUES(77,'Dana')")
            try db.execute(sql: """
                INSERT INTO conversation_person(conversation_id,person_id,run_id)
                SELECT ?,77,run_id FROM summary WHERE scope='conversation' AND scope_key=?
                """, arguments: [ids[0], String(ids[0])])
        }
        let examples = try f.database.queue.read {
            try ConversationImportance.examples($0, excluding: target, people: [77], place: nil)
        }
        let noise = examples.filter { $0.mark == ConversationImportance.noise }.map(\.conversationID)
        XCTAssertEqual(Set(noise), [ids[0], ids[3], ids[4]], "the shared-people mark, then the two newest")
        XCTAssertEqual(examples.filter { $0.mark == ConversationImportance.matters }.map(\.conversationID), [ids[5]])
        XCTAssertFalse(examples.contains { $0.conversationID == target || $0.conversationID == unwritten })
        XCTAssertEqual(examples.map(\.start), examples.map(\.start).sorted(), "written oldest first")
        let block = try XCTUnwrap(ConversationImportance.block(examples, field: { $0 }))
        XCTAssertTrue(block.hasPrefix("OWNER MARKS"))
        XCTAssertTrue(block.contains("not important: \"Title \(ids[0])\" | Gist \(ids[0])"))
        XCTAssertTrue(block.contains("matters: \"Title \(ids[5])\""))
        XCTAssertNil(ConversationImportance.block([], field: { $0 }))
    }

    /// Coming up: a line the owner removed stays gone on every refresh, through the same list Things to Remember uses.
    func testComingUpLineCanBeRemoved() throws {
        let f = try QueueFixture()
        let id = try f.conversation([("I'll send the forms tomorrow", t0, t0 + 4_000)])
        try f.extract(id, extraction(items: [XItem(kind: "promise", text: "Send the forms.")]))
        try f.write { try $0.execute(sql: "UPDATE item SET due_date='2026-11-28' WHERE kind='promise'") }
        let said = try f.database.queue.read { try DayComingUp.said($0, today: "2026-11-27", tomorrow: "2026-11-28") }
        XCTAssertEqual(said.map(\.text), ["Send the forms."])
        let line = try XCTUnwrap(DayComingUp.lines(said, today: "2026-11-27", timeZone: .gmt, locale: Locale(identifier: "en_US")).first)
        let uid = try XCTUnwrap(line.line.cited?.uid)
        try f.write { try DayRemember.remove(uid, db: $0) }
        XCTAssertTrue(try f.database.queue.read { try DayComingUp.said($0, today: "2026-11-27", tomorrow: "2026-11-28") }.isEmpty)
    }
}
