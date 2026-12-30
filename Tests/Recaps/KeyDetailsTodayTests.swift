import XCTest
import GRDB
@testable import Recap

/// Things to Remember leads with the day's marked key details, so Today and the recaps agree. A folded quiet
/// conversation contributes only a date or changed plan there; other details remain available under the quiet line.
/// Real storage, builder and extraction apply; no provider.
@MainActor
final class KeyDetailsTodayTests: ForgetTestCase {
    private let utc = TimeZone(secondsFromGMT: 0)!
    private let day = "2026-11-11"
    private let en = Locale(identifier: "en_US")

    /// A visible conversation `offset` seconds after `t0` whose recap lists `items`, then the stored layout: each item at
    /// a position in `keys` is marked key with that detail type ("" for none), and the recap's signal.
    @discardableResult
    private func recap(_ f: ForgetFixture, at offset: Int64, items: [String], keys: [Int: String],
                       signal: (level: String, confidence: String)? = nil, decisions: Set<Int> = [], withMira: Set<Int> = []) throws -> Int64 {
        let id = try f.conversation([("We went over the plan for the week and settled a few things.", at(offset), at(offset + 3))])
        let xitems = items.enumerated().map { index, text in
            XItem(kind: decisions.contains(index) ? "decision" : "fact", text: text, person: withMira.contains(index) ? "np1" : "")
        }
        try f.extract(id, extraction(people: withMira.isEmpty ? [] : [("np1", "Mira")], items: xitems))
        try f.write { try $0.execute(sql: "UPDATE segment SET audio_path='fixture.opuslog' WHERE audio_path IS NULL") }
        let uids = try f.database.queue.read { db in
            try String.fetchAll(db, sql: "SELECT uid FROM item WHERE conversation_id=? ORDER BY id", arguments: [id])
        }
        var notes: [String: RecapLayout.Note] = [:]
        for (position, type) in keys { notes[uids[position]] = .init(key: true, type: type.isEmpty ? nil : type) }
        let layout = RecapLayout(groups: [], auto: true, notes: notes.isEmpty ? nil : notes,
                                 signal: signal.map { RecapSignal(level: $0.level, confidence: $0.confidence) })
        try f.write { try $0.execute(sql: "UPDATE summary SET layout=? WHERE scope='conversation' AND scope_key=?",
                                     arguments: [layout.encoded(), String(id)]) }
        return id
    }
    private func page(_ f: ForgetFixture) throws -> DayPageContent {
        try DayModel.loadPage(store: f.store, day: day, now: Date(timeIntervalSince1970: Double(t0) / 1000), locale: en, timeZone: utc)
    }

    private func texts(_ lines: [DayPageContent.Remembered]) -> [String] { lines.map(\.line.text) }

    func testOnlyWeightyKeyDetailsLeadTodayAndTheRestAreGoodToKnow() throws {
        let f = try ForgetFixture()
        try recap(f, at: 0, items: ["The spare sign is in the cabinet.", "We chatted about the weather", "Dana lives on Elm Street"],
                  keys: [0: "instruction", 2: "person"])
        try recap(f, at: 3_600, items: ["Lease signing moved to Friday"], keys: [0: "change"], signal: ("high", "high"))
        let content = try page(f)
        XCTAssertNil(content.paragraph, "no day summary yet: the recaps' key details show anyway")
        XCTAssertEqual(texts(content.remember), ["Lease signing moved to Friday"], "a changed plan in a recap that mattered")
        XCTAssertEqual(texts(content.alsoNoted), ["Dana lives on Elm Street"],
                       "a lighter detail about someone is good to know; the owner's own instruction and an unmarked item never show")
        for line in (content.remember + content.alsoNoted).map(\.line) {
            let cited = try XCTUnwrap(line.cited)
            guard case .keyDetail = cited.proof else { return XCTFail("expected a key-detail proof") }
            XCTAssertTrue(try DayModel.prove(store: f.store, cited: cited, anchor: try XCTUnwrap(line.moment), timeZone: utc))
        }
    }

    /// Older recaps without detail types or signal still surface decisions involving other people. Personal notes
    /// and routine facts do not lead.
    func testOlderRecapsAreWeighedByWhatTheyDecideAndWhoIsInThem() throws {
        let f = try ForgetFixture()
        try recap(f, at: 0, items: ["You walked 3.2 miles this morning and asked for it to be logged.",
                                    "Mira will not take the early shift.",
                                    "In any assembly guide you share, the notes at the bottom override the written steps."],
                  keys: [0: "", 1: "", 2: ""], decisions: [1], withMira: [1])
        try recap(f, at: 3_600, items: ["The shop offered a $35 credit for the old lamp.",
                                        "You lean toward replacing the lamps, with a $90 maximum.",
                                        "The sale has saved you roughly $50 this year."],
                  keys: [0: "", 1: "", 2: ""], decisions: [1], withMira: [0, 1])
        let content = try page(f)
        XCTAssertEqual(texts(content.remember), ["You lean toward replacing the lamps, with a $90 maximum.",
                                                 "Mira will not take the early shift."])
        XCTAssertEqual(texts(content.alsoNoted), ["The shop offered a $35 credit for the old lamp."],
                       "Also noted keeps what involves Mira; the owner's activity log, guide note and savings stay in their recaps")
    }

    func testTheOwnersOwnMarksLiftADetail() throws {
        let f = try ForgetFixture()
        let id = try recap(f, at: 0, items: ["Bring the blue folder", "Dana lives on Elm Street"], keys: [0: "instruction", 1: "person"])
        XCTAssertEqual(texts(try page(f).remember), [])
        try f.write { try $0.execute(sql: "UPDATE item SET owner_state='confirmed' WHERE text=?", arguments: ["Bring the blue folder"]) }
        XCTAssertEqual(texts(try page(f).remember), ["Bring the blue folder"], "a detail the owner confirmed leads")
        try f.write { try $0.execute(sql: "UPDATE conversation SET bookmark_override=1 WHERE id=?", arguments: [id]) }
        XCTAssertEqual(texts(try page(f).remember), ["Bring the blue folder", "Dana lives on Elm Street"], "a bookmarked conversation's details lead")
    }

    func testTheOwnersImportanceMarkWinsOverTheRecapsRating() throws {
        let f = try ForgetFixture()
        let a = try recap(f, at: 0, items: ["Dana lives on Elm Street"], keys: [0: "person"])
        let b = try recap(f, at: 3_600, items: ["Pickup moved to 3 PM"], keys: [0: "change"], signal: ("high", "high"))
        let c = try recap(f, at: 7_200, items: ["The host is Priya"], keys: [0: "person"])
        try f.write { db in
            try db.execute(sql: "UPDATE conversation SET owner_signal='matters' WHERE id=?", arguments: [a])
            try db.execute(sql: "UPDATE conversation SET owner_signal='noise' WHERE id IN (?, ?)", arguments: [b, c])
        }
        let content = try page(f)
        XCTAssertEqual(texts(content.remember), ["Dana lives on Elm Street"], "Matters lifts its details into the glance")
        XCTAssertEqual(texts(content.alsoNoted), ["Pickup moved to 3 PM"],
                       "two Not Important conversations fold: a changed plan stays good to know before the quiet line is opened")
    }

    func testFoldedQuietConversationsKeepOnlyChangedPlansAndDatesOnToday() throws {
        let f = try ForgetFixture()
        try recap(f, at: 0, items: ["Pickup moved to 3 PM", "The barista is named Sam"], keys: [0: "change", 1: "person"],
                  signal: ("low", "high"))
        try recap(f, at: 3_600, items: ["Parking is on level 2", "The watch trade-in is $275"], keys: [0: "place", 1: "amount"],
                  signal: ("low", "high"))
        try recap(f, at: 7_200, items: ["Deposit is $400"], keys: [0: "amount"])
        let content = try page(f)
        XCTAssertEqual(texts(content.remember), [], "nothing here weighs enough for the glance")
        XCTAssertEqual(texts(content.alsoNoted), ["Pickup moved to 3 PM"],
                       "only a changed plan comes up before opening the quiet line; the owner's own price is not Also noted")
        let sam: Int64 = try XCTUnwrap(f.value("SELECT id FROM item WHERE text=?", ["The barista is named Sam"]))
        let detail = try f.database.queue.read { db in try DayRemember.keyDetails(db, day: day, timeZone: utc, itemID: sam) }
        XCTAssertEqual(detail.map(\.important), [false], "a detail in an expanded quiet group is still not an important Today detail")
    }

    func testALoneQuietConversationDoesNotFoldSoAllItsDetailsShow() throws {
        let f = try ForgetFixture()
        try recap(f, at: 0, items: ["The barista is named Sam"], keys: [0: "person"], signal: ("low", "high"))
        try recap(f, at: 3_600, items: ["Deposit is $400"], keys: [0: "amount"])
        let content = try page(f)
        XCTAssertEqual(texts(content.remember + content.alsoNoted), ["The barista is named Sam"],
                       "with nothing to fold into, a detail about someone shows; the owner's own price stays in its recap")
    }

    func testRemovedAndBookmarkedFollowTheOwner() throws {
        let f = try ForgetFixture()
        let quiet = try recap(f, at: 0, items: ["The barista is named Sam"], keys: [0: "person"], signal: ("low", "high"))
        try recap(f, at: 3_600, items: ["The host is Priya"], keys: [0: "person"], signal: ("low", "high"))
        try recap(f, at: 7_200, items: ["Deposit is due Friday", "The hike moved to Sunday"], keys: [0: "date", 1: "change"])
        func all() throws -> Set<String> { let content = try page(f); return Set(texts(content.remember + content.alsoNoted)) }
        XCTAssertEqual(try all(), ["Deposit is due Friday", "The hike moved to Sunday"])
        try f.write { try $0.execute(sql: "UPDATE conversation SET bookmark_override=1 WHERE id=?", arguments: [quiet]) }
        XCTAssertEqual(try all(), ["Deposit is due Friday", "The hike moved to Sunday", "The barista is named Sam", "The host is Priya"],
                       "a bookmark keeps its conversation shown, so nothing folds and its details are Today's again")
        let uid: String = try XCTUnwrap(f.value("SELECT uid FROM item WHERE text=?", ["Deposit is due Friday"]))
        try f.write { try DayRemember.remove(uid, db: $0) }
        XCTAssertFalse(try all().contains("Deposit is due Friday"), "a removed line stays removed")
    }

    func testTheRollupsLineGivesWayToTheRecapsOwnPick() throws {
        let f = try ForgetFixture()
        let marked = try recap(f, at: 0, items: ["The spare sign is in the cabinet.", "Coffee was good"], keys: [0: "person"])
        let older = try recap(f, at: 3_600, items: ["The contractor starts Monday"], keys: [:], withMira: [0])
        let everyday = try recap(f, at: 7_200, items: ["The coffee shop was busy"], keys: [:], signal: ("normal", "high"))
        func line(_ text: String, conversation: Int64) throws -> DayPageContent.Remembered {
            let row = try XCTUnwrap(try f.database.queue.read { db in
                try Row.fetchOne(db, sql: "SELECT id, uid FROM item WHERE conversation_id=? AND text=?", arguments: [conversation, text])
            })
            let cited = DayPageContent.Cited(itemID: row["id"], uid: row["uid"], day: day, rollupRunID: 1)
            return .init(line: .init(text: "Rollup: " + text, moment: RollupStore.Anchor(segmentID: 1, startTime: at(10), endTime: at(11)), cited: cited),
                         detail: "")
        }
        let rollup = [try line("Coffee was good", conversation: marked), try line("The contractor starts Monday", conversation: older),
                      try line("The coffee shop was busy", conversation: everyday)]
        let composed = try f.database.queue.read { db in
            try DayRemember.composed(db, rollup: rollup, day: day, timeZone: utc, locale: en)
        }
        XCTAssertEqual(texts(composed.remember), [])
        XCTAssertEqual(texts(composed.goodToKnow), ["Rollup: The contractor starts Monday", "The spare sign is in the cabinet."],
                       "a conversation that marked key details speaks for itself, and so does a newer recap that chose none; an older one keeps the rollup's line, weighed like a key detail")
        try f.write { try $0.execute(sql: "UPDATE item SET kind='decision', owner_state='confirmed' WHERE text=?", arguments: ["The contractor starts Monday"]) }
        let weighty = try f.database.queue.read { db in
            try DayRemember.composed(db, rollup: rollup, day: day, timeZone: utc, locale: en)
        }
        XCTAssertEqual(texts(weighty.remember), ["Rollup: The contractor starts Monday"], "a weighty rollup line stays in the glance")
    }

    func testWeights() {
        func w(kind: String = "fact", type: String? = nil, signal: String? = nil, due: Bool = false, person: Bool = false, text: String = "x") -> Int {
            DayRemember.weight(.init(kind: kind, type: type, signal: signal, bookmarked: false, ownerTouched: false,
                                     dueOnOrAfterDay: due, person: person, text: text))
        }
        XCTAssertGreaterThanOrEqual(w(due: true), DayRemember.glanceWeight, "something coming up")
        XCTAssertGreaterThanOrEqual(w(type: "instruction", signal: "high"), DayRemember.glanceWeight, "how to take a medicine, from a visit that mattered")
        XCTAssertLessThan(w(type: "amount"), DayRemember.glanceWeight, "a number on its own")
        XCTAssertLessThan(w(text: "Lunch was $12"), DayRemember.glanceWeight)
        XCTAssertEqual(w(text: "Lunch was $12"), 1, "an older recap's sum of money")
        XCTAssertLessThan(w(type: "change", signal: "low"), DayRemember.glanceWeight)
    }
}
