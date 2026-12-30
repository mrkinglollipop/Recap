import XCTest
import GRDB
@testable import Recap

/// TRV1: the grounded detail of a passing exchange the model hid as brief reaches the day page. TRV2 moves it from
/// Things to Remember to its own "Also noted" list. Real storage, builder and extraction apply; no provider.
@MainActor
final class TRV1TodayTests: ForgetTestCase {
    // SPL2 joins parts under three minutes; these tests check other split mechanics with seconds-long parts.
    private var savedShortPart: Int64 = 0
    override func setUp() { super.setUp(); savedShortPart = ConversationOperations.shortPart; ConversationOperations.shortPart = 0 }
    override func tearDown() { ConversationOperations.shortPart = savedShortPart; super.tearDown() }

    private let utc = TimeZone(secondsFromGMT: 0)!
    private let day = "2026-11-11"
    private let en = Locale(identifier: "en_US")

    private func reply(_ classification: String, items: [XItem]) throws -> String {
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(extraction(items: items).utf8)) as? [String: Any])
        object["classification"] = classification
        return String(decoding: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
    }
    /// A conversation `offset` seconds after `t0` (far enough apart to stay separate), extracted with `classification`.
    @discardableResult
    private func exchange(_ f: ForgetFixture, at offset: Int64, _ classification: String = "brief", items: [String]) throws -> Int64 {
        let id = try f.conversation([("Pickup moved to five thirty.", at(offset), at(offset + 3))])
        try f.extract(id, reply(classification, items: items.map { XItem(text: $0) }))
        try f.write { try $0.execute(sql: "UPDATE segment SET audio_path='fixture.opuslog' WHERE audio_path IS NULL") }
        return id
    }
    private func page(_ f: ForgetFixture) throws -> DayPageContent {
        try DayModel.loadPage(store: f.store, day: day, now: Date(timeIntervalSince1970: Double(t0) / 1000), locale: en, timeZone: utc)
    }
    private func operations(_ f: ForgetFixture) -> ConversationOperations {
        ConversationOperations(store: f.store, settings: { f.settings }, now: { f.now })
    }

    func testOneGroundedItemShowsWithoutARollupAndNeverCounts() throws {
        let f = try ForgetFixture()
        let id = try exchange(f, at: 0, items: ["Pickup moved to 5:30"])
        XCTAssertEqual(try f.value("SELECT hidden_reason FROM conversation WHERE id=?", [id]) as String?, "brief")
        let content = try page(f)
        XCTAssertNil(content.paragraph)
        XCTAssertEqual(content.alsoNoted.count, 1)
        XCTAssertEqual(content.remember, [], "TRV2: Things to Remember holds only the rollup's lines")
        let line = try XCTUnwrap(content.alsoNoted.first?.line)
        let cited = try XCTUnwrap(line.cited)
        guard case .hiddenItem(let conversation, _) = cited.proof else { return XCTFail("expected a hidden-item proof") }
        XCTAssertEqual(conversation, id)
        XCTAssertEqual(try DayLine.counts(store: f.store, day: day, timeZone: utc).conversations, 0, "Hidden text never counts")
        XCTAssertTrue(try DayModel.prove(store: f.store, cited: cited, anchor: try XCTUnwrap(line.moment), timeZone: utc))
        // Forget over the source drops the line and its playback.
        try f.write { try $0.execute(sql: "INSERT INTO forgotten_range(segment_id,start_time,end_time) VALUES(1,?,?)", arguments: [at(0), at(3)]) }
        XCTAssertEqual(try page(f).alsoNoted.count, 0)
        XCTAssertFalse(try DayModel.prove(store: f.store, cited: cited, anchor: try XCTUnwrap(line.moment), timeZone: utc))
    }

    func testBriefSecondOneReadPartAppearsInAlsoNoted() throws {
        let f = try ForgetFixture()
        let id = try f.conversation([("Me: the meeting is over.", at(0), at(3)),
                                     ("Me: note that pickup moved to five thirty.", at(3), at(6))])
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(extraction(
            items: [XItem(text: "Pickup moved to 5:30", chunks: ["c2"])]).utf8)) as? [String: Any])
        object["classification"] = "conversation"
        object["sections"] = []
        object["parts"] = [
            ["start_line": 1, "title": "Meeting ends", "gist": "The meeting ended.", "classification": "conversation"],
            ["start_line": 2, "title": "Pickup note", "gist": "Pickup moved.", "classification": "brief"]
        ]
        try f.extract(id, String(decoding: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self))
        try f.write { try $0.execute(sql: "UPDATE segment SET audio_path='fixture.opuslog' WHERE audio_path IS NULL") }
        let second = try XCTUnwrap(f.store.conversations().last)
        let reason: String? = try f.value("SELECT hidden_reason FROM conversation WHERE id=?", [second.id])
        XCTAssertEqual(reason, "brief")
        XCTAssertEqual(try page(f).alsoNoted.map(\.line.text), ["Pickup moved to 5:30"],
                       "A current per-part summary makes the shared run fresh for Also noted")
        try f.write { try $0.execute(sql: "UPDATE conversation SET transcript_rev=transcript_rev+1 WHERE id=?", arguments: [second.id]) }
        XCTAssertEqual(try page(f).alsoNoted, [], "Later transcript changes still make the part stale")
    }

    func testMediaAndOwnerHiddenExchangesContributeNothing() throws {
        let f = try ForgetFixture()
        try exchange(f, at: 1_000, "media", items: ["Doors open at nine"])
        let owner = try exchange(f, at: 2_000, "conversation", items: ["Dinner is at seven"])
        _ = try operations(f).markNotConversation(owner, reason: .brief)
        XCTAssertEqual(try page(f).alsoNoted, [])
    }

    func testRestoringTheConversationWithdrawsTheLine() throws {
        let f = try ForgetFixture()
        let id = try exchange(f, at: 0, items: ["Pickup moved to 5:30"])
        XCTAssertEqual(try page(f).alsoNoted.count, 1)
        let token = try operations(f).markNotConversation(id, false)
        XCTAssertEqual(try page(f).alsoNoted.count, 0, "Shown again: the projection withdraws")
        try operations(f).undo(token)
        XCTAssertEqual(try page(f).alsoNoted.count, 1, "Undo restores the model's hide and the line")
    }

    func testAlsoNotedListsEveryDetailNewestFirstAndSkipsOnesThingsToRememberSays() throws {
        let f = try ForgetFixture()
        try exchange(f, at: 0, items: ["Crew parks on the street"])
        try exchange(f, at: 1_000, items: ["Pickup moved to 5:30"])
        try exchange(f, at: 2_000, items: ["The bounce house is booked"])
        func normal(_ text: String) -> DayPageContent.Remembered {
            .init(line: DayPageContent.Line(text: text, moment: nil), detail: "")
        }
        try f.database.queue.read { db in
            let five = ["One", "Two", "Three", "Four", "Crew parks on the street."].map(normal)
            let listed = try DayRemember.alsoNoted(db, shown: five, day: day, timeZone: utc, locale: en)
            XCTAssertEqual(listed.map(\.line.text), ["The bounce house is booked", "Pickup moved to 5:30"],
                           "A full Things to Remember never limits it; a repeated line is skipped")
            let all = try DayRemember.alsoNoted(db, shown: [], day: day, timeZone: utc, locale: en)
            XCTAssertEqual(all.map(\.line.text), ["The bounce house is booked", "Pickup moved to 5:30", "Crew parks on the street"])
        }
    }

    func testRemovalSurvivesARedoThatAssignsANewItemUID() throws {
        let f = try ForgetFixture()
        try exchange(f, at: 0, items: ["Pickup moved to 5:30"])
        let line = try XCTUnwrap(page(f).alsoNoted.first?.line)
        guard case .hiddenItem(_, let segmentUID)? = line.cited?.proof, let moment = line.moment, let uid = line.cited?.uid else {
            return XCTFail("expected a hidden-item line")
        }
        try f.write { db in
            try DayRemember.remove(uid, db: db)
            try DayRemember.remove(DayRemember.detailKey(segmentUID, moment, line.text), db: db)
        }
        XCTAssertEqual(try page(f).alsoNoted, [])
        try f.write { try $0.execute(sql: "UPDATE item SET uid='redo-new-uid'") }
        XCTAssertEqual(try page(f).alsoNoted, [], "The same moment stays removed under a new item uid")
    }

    func testRemovingOneDetailKeepsAnotherThatCitesTheSameChunk() throws {
        let f = try ForgetFixture()
        try exchange(f, at: 0, items: ["Pickup moved to 5:30", "Crew parks on the street"])
        let shown = try page(f).alsoNoted
        XCTAssertEqual(shown.count, 2)
        let gone = try XCTUnwrap(shown.first { $0.line.text == "Pickup moved to 5:30" }?.line)
        let kept = try XCTUnwrap(shown.first { $0.line.text == "Crew parks on the street" }?.line)
        XCTAssertEqual(gone.moment, kept.moment, "Both details cite the same chunk")
        guard case .hiddenItem(_, let segmentUID)? = gone.cited?.proof, let moment = gone.moment, let uid = gone.cited?.uid else {
            return XCTFail("expected a hidden-item line")
        }
        try f.write { db in
            try DayRemember.remove(uid, db: db)
            try DayRemember.remove(DayRemember.detailKey(segmentUID, moment, gone.text), db: db)
        }
        XCTAssertEqual(try page(f).alsoNoted.map(\.line.text), ["Crew parks on the street"])
        let cited = try XCTUnwrap(kept.cited)
        XCTAssertTrue(try DayModel.prove(store: f.store, cited: cited, anchor: try XCTUnwrap(kept.moment), timeZone: utc))
        XCTAssertFalse(try DayModel.prove(store: f.store, cited: try XCTUnwrap(gone.cited), anchor: moment, timeZone: utc))
        try f.write { try $0.execute(sql: "UPDATE item SET uid='redo-' || id") }
        XCTAssertEqual(try page(f).alsoNoted.map(\.line.text), ["Crew parks on the street"], "The removed detail stays removed after a Redo")
    }

    func testAnOlderContractOrStaleRunIsNotEligible() throws {
        let f = try ForgetFixture()
        let id = try exchange(f, at: 0, items: ["Pickup moved to 5:30"])
        XCTAssertEqual(try page(f).alsoNoted.count, 1)
        let run: Int64 = try XCTUnwrap(f.value("SELECT run_id FROM conversation WHERE id=?", [id]))
        // Before the private-details and all-window rules: first-window classification, possibly account digits.
        try f.write { try $0.execute(sql: "UPDATE run SET prompt_version=? WHERE id=?", arguments: [DayRemember.cloudPromptVersion - 1, run]) }
        XCTAssertEqual(try page(f).alsoNoted, [], "A run before the TRV1 contract never surfaces")
        let oldStarts = try f.database.queue.read { db in try DayRemember.reminderStarts(db) }
        XCTAssertEqual(oldStarts, [])
        try f.write { try $0.execute(sql: "UPDATE run SET prompt_version=? WHERE id=?", arguments: [DayRemember.cloudPromptVersion, run]) }
        XCTAssertEqual(try page(f).alsoNoted.count, 1)
        // A newer transcript than the applied run: the item is not current.
        try f.write { try $0.execute(sql: "UPDATE conversation SET transcript_rev=transcript_rev+1 WHERE id=?", arguments: [id]) }
        XCTAssertEqual(try page(f).alsoNoted, [], "A run behind the conversation's revision never surfaces")
    }

    func testAKeptItemFromAnOlderContractIsNotEligibleUnderANewerRun() throws {
        let f = try ForgetFixture()
        let id = try exchange(f, at: 0, items: ["Pickup moved to 5:30"])
        XCTAssertEqual(try page(f).alsoNoted.count, 1)
        let run: Int64 = try XCTUnwrap(f.value("SELECT run_id FROM conversation WHERE id=?", [id]))
        // A confirmed item survives re-extraction with its original text and run; only the conversation's run is new.
        try f.write { db in
            try db.execute(sql: """
                INSERT INTO run(kind,target,input_rev,provider,model,prompt_version,schema_version,effort,origin,applied,finished_at)
                SELECT kind,target,input_rev,provider,model,?,schema_version,effort,origin,applied,finished_at FROM run WHERE id=?
                """, arguments: [DayRemember.cloudPromptVersion - 1, run])
            try db.execute(sql: "UPDATE item SET run_id=?, owner_state='confirmed' WHERE conversation_id=?",
                           arguments: [db.lastInsertedRowID, id])
        }
        XCTAssertEqual(try page(f).alsoNoted, [], "An item written before the TRV1 contract never surfaces")
        let starts = try f.database.queue.read { db in try DayRemember.reminderStarts(db) }
        XCTAssertEqual(starts, [])
    }

    func testNavigationReachesADayWhoseOnlyContentIsAReminder() throws {
        let f = try ForgetFixture()
        try exchange(f, at: 0, items: ["Pickup moved to 5:30"])
        let starts = try f.database.queue.read { db in try DayRemember.reminderStarts(db) }
        XCTAssertEqual(starts.count, 1)
        let now = Date(timeIntervalSince1970: Double(t0) / 1000 + 3 * 86_400)
        XCTAssertFalse(DayNavigation(conversations: [], now: now, timeZone: utc).days.contains(day))
        let index = DayNavigation(conversations: [], reminderStarts: starts, now: now, timeZone: utc)
        XCTAssertEqual(index.days, [day])
        XCTAssertEqual(try DayLine.counts(store: f.store, day: day, timeZone: utc).conversations, 0, "Counts never see the reminder")
        // Removed by the owner: the day has nothing left to open.
        let uid = try XCTUnwrap(page(f).alsoNoted.first?.line.cited?.uid)
        try f.write { db in try DayRemember.remove(uid, db: db) }
        let after = try f.database.queue.read { db in try DayRemember.reminderStarts(db) }
        XCTAssertEqual(after, [])
    }
}
