import XCTest
import GRDB
@testable import Recap

/// A finished week shows the stored Monday summary and its themes, then each recording day with its top details.
/// The current week shows days only. Real storage and extraction apply; reading never calls a provider.
@MainActor
final class WeekPageTests: ForgetTestCase {
    private let utc = TimeZone(secondsFromGMT: 0)!
    private let en = Locale(identifier: "en_US")
    /// t0 is Wednesday, Nov 11 2026: ISO week 2026-W46, Monday Nov 9 to Sunday Nov 15.
    private let week = "2026-W46"
    private func date(_ day: String, hour: Int = 12) -> Date {
        RollupScopes.date(day, timeZone: utc)!.addingTimeInterval(Double(hour) * 3600)
    }

    /// A visible conversation `offset` seconds after `t0` whose first item is a key detail heavy enough for Today.
    @discardableResult
    private func recap(_ f: ForgetFixture, at offset: Int64, items: [String]) throws -> Int64 {
        let id = try f.conversation([("We went over the plan for the week and settled a few things.", at(offset), at(offset + 3))])
        try f.extract(id, extraction(items: items.map { XItem(kind: "fact", text: $0) }))
        try f.write { try $0.execute(sql: "UPDATE segment SET audio_path='fixture.opuslog' WHERE audio_path IS NULL") }
        let uids = try f.database.queue.read { db in
            try String.fetchAll(db, sql: "SELECT uid FROM item WHERE conversation_id=? ORDER BY id", arguments: [id])
        }
        var notes: [String: RecapLayout.Note] = [:]
        for uid in uids { notes[uid] = .init(key: true, type: "change") }
        let layout = RecapLayout(groups: [], auto: true, notes: notes, signal: RecapSignal(level: "high", confidence: "high"))
        try f.write { try $0.execute(sql: "UPDATE summary SET layout=? WHERE scope='conversation' AND scope_key=?",
                                     arguments: [layout.encoded(), String(id)]) }
        return id
    }
    private func storeWeek(_ f: ForgetFixture, summary: String, themes: [(String, [String])]) throws {
        let object: [String: Any] = ["summary": summary, "themes": themes.map { ["text": $0.0, "items": $0.1] }]
        let body = String(decoding: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
        try f.write { try $0.execute(sql: "INSERT INTO summary(scope,scope_key,body,input_rev,run_id) VALUES('week',?,?,1,1)",
                                     arguments: [week, body]) }
    }
    private func load(_ f: ForgetFixture, now: Date) throws -> WeekPageContent {
        try XCTUnwrap(WeekPage.load(store: f.store, week: week, now: now, locale: en, timeZone: utc))
    }

    func testAFinishedWeekShowsItsSummaryThemesAndEachDaysTopDetails() throws {
        let f = try ForgetFixture()
        try recap(f, at: 0, items: ["Lease signing moved to Friday", "Exhibit opening moved to noon", "Trash day is now Tuesday"])
        let thursday = try recap(f, at: 86_400, items: ["Dentist moved to Dec 3"])
        let item: Int64 = try XCTUnwrap(f.value("SELECT id FROM item WHERE conversation_id=?", [thursday]))
        try storeWeek(f, summary: "A week of moves and changes.", themes: [("The dentist moved.", ["i\(item)"])])

        let content = try load(f, now: date("2026-11-17"))
        XCTAssertTrue(content.isOver)
        XCTAssertEqual(content.title, "Last Week")
        XCTAssertTrue(content.range.contains("Nov 9") && content.range.contains("15"), content.range)
        XCTAssertEqual(content.summary, "A week of moves and changes.")
        XCTAssertEqual(content.themes.map(\.text), ["The dentist moved."])
        XCTAssertEqual(content.themes.first?.detail, "Thu")
        XCTAssertEqual(content.themes.first?.day, "2026-11-12")
        XCTAssertEqual(content.conversations, 2)
        XCTAssertEqual(content.days.map(\.key), ["2026-11-12", "2026-11-11"], "newest first, recording days only")
        XCTAssertEqual(content.days.map(\.name), ["Thursday", "Wednesday"])
        XCTAssertEqual(content.days.last?.details.count, WeekPage.detailsPerDay, "at most two details a day")
        for day in content.days {
            let page = try DayModel.loadPage(store: f.store, day: day.key, now: date("2026-11-17"), locale: en, timeZone: utc,
                                             events: { _, _ in [] })
            XCTAssertEqual(day.details, Array(page.remember.prefix(WeekPage.detailsPerDay).map(\.line.text)),
                           "a day's details are the ones its own page leads with")
        }
    }

    func testTheRunningWeekShowsDaysOnlyAndNoFutureDays() throws {
        let f = try ForgetFixture()
        try recap(f, at: 0, items: ["Lease signing moved to Friday"])
        let content = try load(f, now: Date(timeIntervalSince1970: Double(at(3_600)) / 1000))
        XCTAssertFalse(content.isOver)
        XCTAssertEqual(content.title, "This Week")
        XCTAssertNil(content.summary, "no week-so-far summary")
        XCTAssertEqual(content.themes, [])
        XCTAssertEqual(content.days.map(\.name), ["Today"])
        XCTAssertEqual(content.days.first?.details, ["Lease signing moved to Friday"])
    }

    func testReadingAWeekQueuesNoWork() throws {
        let f = try ForgetFixture()
        try recap(f, at: 0, items: ["Lease signing moved to Friday"])
        let jobs: Int? = try f.value("SELECT COUNT(*) FROM job")
        _ = try load(f, now: date("2026-11-20"))
        XCTAssertEqual(try f.value("SELECT COUNT(*) FROM job") as Int?, jobs, "the look-back never asks for a summary")
    }

    func testTitlesRangesAndStepping() {
        let now = date("2026-11-29")
        XCTAssertEqual(WeekPage.week("2026-W48", offset: -1, timeZone: utc), "2026-W47")
        XCTAssertEqual(WeekPage.week("2026-W01", offset: -1, timeZone: utc), "2025-W52")
        XCTAssertEqual(WeekPage.title("2026-W48", now: now, timeZone: utc, locale: en), "This Week")
        XCTAssertEqual(WeekPage.title("2026-W47", now: now, timeZone: utc, locale: en), "Last Week")
        XCTAssertEqual(WeekPage.title("2026-W46", now: now, timeZone: utc, locale: en), "Week of Nov 9")
        XCTAssertTrue(WeekPage.title("2025-W46", now: now, timeZone: utc, locale: en).contains("2025"), "an older year is named")
        let crossing = RollupScopes.days(ofWeek: "2026-W49", timeZone: utc)!
        let range = WeekPage.range(crossing, now: now, timeZone: utc, locale: en)
        XCTAssertTrue(range.contains("Nov 30") && range.contains("Dec 6"), range)
    }
}
