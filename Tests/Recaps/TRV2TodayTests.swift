import XCTest
import GRDB
@testable import Recap

/// TRV2: a passing exchange hidden as brief gives up to three grounded details to "Also noted" under Things to Remember.
/// A recording hidden as alone gives none. Real storage, builder and extraction apply; no provider.
@MainActor
final class TRV2TodayTests: ForgetTestCase {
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
    private func recording(_ f: ForgetFixture, at offset: Int64, _ classification: String, items: [String]) throws -> Int64 {
        let id = try f.conversation([("Move the backups to the storage bucket and turn on offsite copies.", at(offset), at(offset + 3))])
        try f.extract(id, reply(classification, items: items.map { XItem(text: $0) }))
        try f.write { try $0.execute(sql: "UPDATE segment SET audio_path='fixture.opuslog' WHERE audio_path IS NULL") }
        return id
    }
    private func page(_ f: ForgetFixture) throws -> DayPageContent {
        try DayModel.loadPage(store: f.store, day: day, now: Date(timeIntervalSince1970: Double(t0) / 1000), locale: en, timeZone: utc)
    }

    func testABriefRecordingShowsBothItsDetailsInAlsoNotedNotInThingsToRemember() throws {
        let f = try ForgetFixture()
        let id = try recording(f, at: 0, "brief", items: ["Backups go to the storage bucket", "Old study images can be deleted"])
        XCTAssertEqual(try f.value("SELECT hidden_reason FROM conversation WHERE id=?", [id]) as String?, "brief")
        let content = try page(f)
        XCTAssertEqual(Set(content.alsoNoted.map(\.line.text)), ["Backups go to the storage bucket", "Old study images can be deleted"])
        XCTAssertEqual(content.remember, [], "Things to Remember never holds a hidden recording's details")
        XCTAssertEqual(try DayLine.counts(store: f.store, day: day, timeZone: utc).conversations, 0, "Hidden text never counts")
        for line in content.alsoNoted.map(\.line) {
            let cited = try XCTUnwrap(line.cited)
            guard case .hiddenItem(let conversation, _) = cited.proof else { return XCTFail("expected a hidden-item proof") }
            XCTAssertEqual(conversation, id)
            XCTAssertTrue(try DayModel.prove(store: f.store, cited: cited, anchor: try XCTUnwrap(line.moment), timeZone: utc))
        }
        let starts = try f.database.queue.read { db in try DayRemember.reminderStarts(db) }
        XCTAssertEqual(starts.count, 1, "A day with only Also noted is still reached by navigation")
    }

    func testAFourthItemIsNotShownOrPlayable() throws {
        let f = try ForgetFixture()
        try recording(f, at: 0, "brief", items: ["First detail", "Second detail", "Third detail", "Fourth detail"])
        let listed = try page(f).alsoNoted.map(\.line.text)
        XCTAssertEqual(Set(listed), ["First detail", "Second detail", "Third detail"])
        let fourth: Int64 = try XCTUnwrap(f.value("SELECT id FROM item WHERE text=?", ["Fourth detail"]))
        let proof = try f.database.queue.read { db in try DayRemember.hidden(db, day: day, timeZone: utc, itemID: fourth) }
        XCTAssertEqual(proof, [], "A tap on the fourth item could never prove it")
        let third: Int64 = try XCTUnwrap(f.value("SELECT id FROM item WHERE text=?", ["Third detail"]))
        let shown = try f.database.queue.read { db in try DayRemember.hidden(db, day: day, timeZone: utc, itemID: third) }
        XCTAssertEqual(shown.map(\.text), ["Third detail"])
    }

    func testALowConfidenceItemIsExcluded() throws {
        let f = try ForgetFixture()
        try recording(f, at: 0, "brief", items: ["Pickup moved to 5:30", "Maybe the dentist on Tuesday"])
        try f.write { try $0.execute(sql: "UPDATE item SET confidence='low' WHERE text=?", arguments: ["Maybe the dentist on Tuesday"]) }
        XCTAssertEqual(try page(f).alsoNoted.map(\.line.text), ["Pickup moved to 5:30"])
    }

    /// A recording hidden as alone contributes no "Also noted" entries and cannot create a day page on its own.
    func testAnAloneRecordingNeverFeedsAlsoNoted() throws {
        let f = try ForgetFixture()
        let id = try recording(f, at: 0, "alone", items: ["Put the sample labels in a folder", "Sort the blank cards by size"])
        XCTAssertEqual(try f.value("SELECT hidden_reason FROM conversation WHERE id=?", [id]) as String?, "alone")
        XCTAssertEqual(try page(f).alsoNoted, [])
        XCTAssertEqual(try f.database.queue.read { db in try DayRemember.reminderStarts(db) }, [])
    }

    func testAVisibleConversationNeverFeedsAlsoNoted() throws {
        let f = try ForgetFixture()
        let id = try recording(f, at: 0, "conversation", items: ["Dinner is at seven", "The lease starts in March"])
        XCTAssertEqual(try f.value("SELECT ambient FROM conversation WHERE id=?", [id]) as Bool?, false)
        XCTAssertEqual(try page(f).alsoNoted, [])
        let starts = try f.database.queue.read { db in try DayRemember.reminderStarts(db) }
        XCTAssertEqual(starts, [])
    }
}
