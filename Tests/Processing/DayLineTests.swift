import XCTest
import GRDB
@testable import Recap

/// P17: the day line's counts and wording (R47). Real `RecapDatabase`, `ProcessingStore`,
/// `ConversationBuilder`, `ProcessingForget` and `RollupStore`; nothing here reaches the network.
final class DayLineTests: ForgetTestCase {
    private let today = "2026-11-11"

    /// One conversation per chunk: chunks more than two minutes apart do not join.
    private func build(_ f: QueueFixture, _ spans: [(Int64, Int64)]) throws {
        for (index, span) in spans.enumerated() { try f.chunk("c\(index)", span.0, span.1) }
        try f.builder.drain()
    }
    private func counts(_ f: QueueFixture, _ day: String? = nil) throws -> DayLine.Counts { try DayLine.counts(store: f.store, day: day ?? today) }

    /// Catches: flooring the day's total instead of summing the cards' whole minutes (6:30 + 22:00 + 0:59 is
    /// 29.5 minutes, the cards add to 28), and a line that differs from Home's cards. The cards come from the
    /// production path, `TranscriptRepository.recapSnapshot()` through `ConversationGrouping.group`, over the same
    /// transcript chunks the builder made the rows from. (Audio still transcribing makes a card but no row yet:
    /// a reported gap, not covered here.)
    func testMinutesEqualTheSumOfHomesCards() throws {
        let f = try ForgetFixture()
        for (index, span) in [(at(0), at(390)), (at(1800), at(3120)), (at(4000), at(4059))].enumerated() { try f.chunk("c\(index)", span.0, span.1) }
        try f.builder.drain()
        let result = try DayLine.counts(store: f.store, day: today)
        XCTAssertEqual(result.conversations, 3)
        XCTAssertEqual(result.minutes, 28, "6 + 22 + 0, not the 29 of the total")
        let cards = try f.repository.recapSnapshot().conversations
        XCTAssertEqual(cards.map { Int($0.length / 60) }, [6, 22, 0])
        XCTAssertEqual(cards.map { DayLine.length(duration: $0.length) }, [6, 22, 0].map { DayLine.length(minutes: $0) })
        XCTAssertEqual(cards.count, result.conversations)
        XCTAssertEqual(cards.reduce(0) { $0 + Int($1.length / 60) }, result.minutes)
    }

    /// Catches a counted set that drifts from the rollup's: the one shared predicate gives exactly the ids
    /// `RollupStore.conversations(scope:)` returns, with a merged and an ambient row present.
    func testTheCountedSetIsTheRollupsSet() throws {
        let f = try QueueFixture()
        try f.chunk("a", at(0), at(10)); try f.chunk("c", at(200), at(210))
        try f.builder.drain()
        try f.chunk("b", at(100), at(110)); try f.builder.drain()   // merges c's row into a's
        try build(f, [(at(2000), at(2060)), (at(3000), at(3060))])
        try f.write { try $0.execute(sql: "UPDATE conversation SET ambient=1 WHERE start_time=?", arguments: [at(3000)]) }
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM conversation WHERE state='merged'"), 1)
        try addImport(f, id: 1, kind: "audio", start: at(5000), end: at(5600), ambient: true)
        let ids = try f.database.queue.read { try DayLine.conversationIDs($0, day: today) }
        XCTAssertEqual(ids, try RollupStore(store: f.store).conversations(scope: today).map(\.id))
        XCTAssertEqual(ids.count, 3, "two pendant rows and the ambient import; the merged and ambient pendant rows are out")
        XCTAssertEqual(try counts(f).conversations, ids.count)
    }

    /// SCR1/B1: the Today page shows the SQL-derived wording even when card-derived counting would disagree because one
    /// row was merged and an ambient import counts, and its minutes are the sum of each counted row's `DayLine.minutes`,
    /// the rule a Home row's length uses, so a row and its day never disagree.
    func testTodayPageShowsTheSQLCountsAndTheirMinutesUseTheRowRule() throws {
        let f = try QueueFixture()
        try f.chunk("a", at(0), at(10)); try f.chunk("c", at(200), at(210)); try f.builder.drain()
        try f.chunk("b", at(100), at(110)); try f.builder.drain()
        try addImport(f, id: 1, kind: "audio", start: at(5000), end: at(5600), ambient: true)
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM conversation WHERE state='merged'"), 1)

        let sqlCounts = try counts(f)
        let zone = TimeZone(secondsFromGMT: 0)!
        let date = try XCTUnwrap(RollupScopes.date(today, timeZone: zone))
        let page = DayPageContent.make(day: today, counts: sqlCounts, rollup: nil, now: date,
                                       timeZone: zone, locale: Locale(identifier: "en_US"))
        XCTAssertTrue(page.meta.hasSuffix(sqlCounts.text))

        let bounds = try XCTUnwrap(DayLine.dayBounds(today))
        let spans = try f.store.database.queue.read { db in
            try Row.fetchAll(db, sql: "SELECT c.start_time, c.end_time FROM conversation c WHERE \(DayLine.countedConversation) AND c.start_time >= ? AND c.start_time < ?",
                             arguments: [bounds.lowerBound, bounds.upperBound])
                .map { (start: $0["start_time"] as Int64, end: $0["end_time"] as Int64) }
        }
        XCTAssertFalse(spans.isEmpty)
        XCTAssertEqual(spans.reduce(0) { $0 + DayLine.minutes(startMilliseconds: $1.start, endMilliseconds: $1.end) }, sqlCounts.minutes)
    }

    /// An import's conversation row, written the way IM3's lane leaves it (`import_id` set).
    @discardableResult
    private func addImport(_ f: QueueFixture, id: Int64, kind: String, start: Int64, end: Int64, ambient: Bool) throws -> Int64 {
        try f.write { db in
            try db.execute(sql: """
                INSERT INTO outside_import(id,uid,kind,door,recorded_at,time_source,state,created_at)
                VALUES(?,?,?,?,?,'owner','ready',0)
                """, arguments: [id, "imp-\(id)", kind, kind == "text" ? "paste" : "picker", start])
            try db.execute(sql: "INSERT INTO conversation(start_time,end_time,day,ambient,import_id) VALUES(?,?,?,?,?)",
                           arguments: [start, end, today, ambient ? 1 : 0, id])
        }
        return id
    }

    /// Catches the line dropping an ambient import (the owner chose it, C8) or counting an ambient pendant row.
    func testAnAmbientImportIsCountedAndAnAmbientPendantRowIsNot() throws {
        let f = try QueueFixture()
        try build(f, [(at(0), at(300)), (at(1800), at(2100))])
        try f.write { try $0.execute(sql: "UPDATE conversation SET ambient=1 WHERE start_time=?", arguments: [at(1800)]) }
        XCTAssertEqual(try counts(f).conversations, 1, "the ambient pendant row is not counted")
        try addImport(f, id: 1, kind: "audio", start: at(5000), end: at(5000 + 600), ambient: true)
        XCTAssertEqual(try counts(f), DayLine.Counts(conversations: 2, minutes: 15, places: 0))
    }

    /// IQ7: a pasted-text import has no duration, so it counts as one conversation and zero minutes.
    func testAPastedTextImportCountsOneConversationAndZeroMinutes() throws {
        let f = try QueueFixture()
        try addImport(f, id: 1, kind: "text", start: at(5000), end: at(5000), ambient: false)
        XCTAssertEqual(try counts(f), DayLine.Counts(conversations: 1, minutes: 0, places: 0))
        XCTAssertEqual(try counts(f).text, "1 conversation · 0\u{00A0}min")
    }

    /// Catches an ambient conversation (TV, strangers) counted.
    func testAmbientRowIsNotCounted() throws {
        let f = try QueueFixture()
        try build(f, [(at(0), at(300)), (at(1800), at(2100))])
        try f.write { try $0.execute(sql: "UPDATE conversation SET ambient=1 WHERE start_time=?", arguments: [at(1800)]) }
        XCTAssertEqual(try counts(f), DayLine.Counts(conversations: 1, minutes: 5, places: 0))
    }

    /// Catches counting history rows (`state = 'merged'`) and counts that do not change on a merge.
    func testAMergeDropsTheMergedRowAndTheMinutesFollowTheSurvivingSpan() throws {
        let f = try QueueFixture()
        try f.chunk("a", at(0), at(10)); try f.chunk("c", at(200), at(210))
        try f.builder.drain()
        XCTAssertEqual(try counts(f), DayLine.Counts(conversations: 2, minutes: 0, places: 0))
        try f.chunk("b", at(100), at(110))
        try f.builder.drain()
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM conversation WHERE state='merged'"), 1)
        XCTAssertEqual(try counts(f), DayLine.Counts(conversations: 1, minutes: 3, places: 0), "the surviving row spans 0 to 210 s")
    }

    /// Catches counts that miss a forget: a wholly covered conversation stays counted, or a partly covered
    /// one keeps its old span.
    func testForgetDropsAWhollyCoveredRowAndShortensAPartlyCoveredOne() throws {
        let f = try ForgetFixture()
        try f.chunk("keep", at(0), at(300)); try f.chunk("forget", at(300), at(600))
        try f.builder.drain()
        try f.chunk("whole", at(2000), at(2300))
        try f.builder.drain()
        XCTAssertEqual(try DayLine.counts(store: f.store, day: today), DayLine.Counts(conversations: 2, minutes: 15, places: 0))
        let outcome = try f.commit(at(300), at(600))
        XCTAssertEqual(outcome.partlyCovered.count, 1)
        XCTAssertEqual(try DayLine.counts(store: f.store, day: today), DayLine.Counts(conversations: 2, minutes: 10, places: 0), "the partly covered row now ends at 300 s")
        let outcome2 = try f.commit(at(2000), at(2300))
        XCTAssertEqual(outcome2.deletedConversations.count, 1)
        XCTAssertEqual(try DayLine.counts(store: f.store, day: today), DayLine.Counts(conversations: 1, minutes: 5, places: 0))
    }

    /// Catches counting place ids instead of names, counting an unnamed or blank place, and a "0 places" part.
    /// Place ids are set after the last drain: nothing in the app sets them yet (P12).
    func testPlacesCountDistinctNamedPlacesOnly() throws {
        let f = try QueueFixture()
        try build(f, (0..<7).map { (at(Int64($0) * 1000), at(Int64($0) * 1000 + 60)) })
        let names: [String?] = ["Club", "Club", " home ", "Home", "\n ", nil]
        try f.write { db in
            for (index, name) in names.enumerated() {
                try db.execute(sql: "INSERT INTO place(id,name,lat,lon,created_at) VALUES(?,?,0,0,0)", arguments: [index + 1, name])
            }
            let ids = try Int64.fetchAll(db, sql: "SELECT id FROM conversation ORDER BY start_time")
            for (index, id) in ids.prefix(6).enumerated() {
                try db.execute(sql: "UPDATE conversation SET place_id=? WHERE id=?", arguments: [index + 1, id])
            }
        }
        let result = try counts(f)
        XCTAssertEqual(result.conversations, 7)
        XCTAssertEqual(result.places, 2, "Club twice, home and Home once, blank and unnamed none, no place at all none")
        XCTAssertTrue(result.text.hasSuffix(" · 2 places"))
    }

    /// Catches a "0 places" part with only unnamed places, and a plural "1 places".
    func testPlacesPartIsLeftOutAtZeroAndSingularAtOne() throws {
        let f = try QueueFixture()
        try build(f, [(at(0), at(60))])
        try f.write { db in
            try db.execute(sql: "INSERT INTO place(id,name,lat,lon,created_at) VALUES(1,NULL,0,0,0)")
            try db.execute(sql: "UPDATE conversation SET place_id=1")
        }
        XCTAssertEqual(try counts(f).text, "1 conversation · 1\u{00A0}min")
        try f.write { try $0.execute(sql: "UPDATE place SET name='Home'") }
        XCTAssertEqual(try counts(f).text, "1 conversation · 1\u{00A0}min · 1 place")
    }

    /// Catches Unicode-blind name matching: SQLite's `lower` is ASCII-only, so "Café" and "CAFÉ" would count twice.
    func testPlaceNamesCompareUnicodeAware() throws {
        let f = try QueueFixture()
        try build(f, [(at(0), at(60)), (at(1000), at(1060))])
        try f.write { db in
            try db.execute(sql: "INSERT INTO place(id,name,lat,lon,created_at) VALUES(1,'Café',0,0,0),(2,'  CAFÉ',0,0,0)")
            let ids = try Int64.fetchAll(db, sql: "SELECT id FROM conversation ORDER BY start_time")
            try db.execute(sql: "UPDATE conversation SET place_id=1 WHERE id=?", arguments: [ids[0]])
            try db.execute(sql: "UPDATE conversation SET place_id=2 WHERE id=?", arguments: [ids[1]])
        }
        XCTAssertEqual(try counts(f).places, 1)
    }

    /// Catches wording slips: plural of one conversation, the hour forms, the full line.
    func testWording() {
        XCTAssertEqual(DayLine.Counts(conversations: 1, minutes: 0, places: 0).text, "1 conversation · 0\u{00A0}min")
        XCTAssertEqual(DayLine.length(minutes: 59), "59\u{00A0}min")
        XCTAssertEqual(DayLine.length(minutes: 60), "1\u{00A0}h")
        XCTAssertEqual(DayLine.length(minutes: 65), "1\u{00A0}h\u{00A0}5\u{00A0}min")
        XCTAssertEqual(DayLine.length(minutes: 125), "2\u{00A0}h\u{00A0}5\u{00A0}min")
        XCTAssertEqual(DayLine.length(minutes: 0), "0\u{00A0}min")
        XCTAssertEqual(DayLine.line(DayLine.Counts(conversations: 5, minutes: 59, places: 4)), "Today · 5 conversations · 59\u{00A0}min · 4 places")
    }

    /// Catches a line shown on a day with nothing to count: no conversation, only yesterday's, only ambient ones.
    func testLineIsHiddenWithoutACountedConversationToday() throws {
        let f = try QueueFixture()
        XCTAssertNil(DayLine.line(try counts(f)))
        try build(f, [(at(-86_400), at(-86_340))])   // 2026-11-10
        XCTAssertNil(DayLine.line(try counts(f)))
        XCTAssertNotNil(DayLine.line(try counts(f, "2026-11-10")))
        try build(f, [(at(0), at(60))])
        try f.write { try $0.execute(sql: "UPDATE conversation SET ambient=1 WHERE day=?", arguments: [today]) }
        XCTAssertNil(DayLine.line(try counts(f)))
        XCTAssertNil(DayLine.line(nil))
    }

    /// R146: rows keep their original stored day, but the phone's current zone groups by start.
    func testCurrentZoneCountEqualsHomesTodayAcrossMidnight() throws {
        for hours in [14, -12] {
            let zone = TimeZone(secondsFromGMT: hours * 3600)!
            var calendar = Calendar(identifier: .gregorian); calendar.timeZone = zone
            let f = try ForgetFixture()
            let clock = Date(timeIntervalSince1970: Double(at(34_980)) / 1000)
            let midnight = calendar.startOfDay(for: clock)
            let start = Int64((midnight.timeIntervalSince1970 * 1000).rounded())
            for offset in [Int64(-300_000), 0, 300_000] {
                try f.chunk("chunk \(offset)", start + offset, start + offset + 60_000)
            }
            try f.builder.drain()
            // All three rows were written under a different zone/day; the stored day must not decide.
            try f.write { try $0.execute(sql: "UPDATE conversation SET day='2000-01-01'") }
            let key = DayLine.dayKey(for: clock, timeZone: zone)
            let cards = try f.repository.recapSnapshot().conversations
            let homeToday = cards.filter { calendar.isDate($0.start, inSameDayAs: clock) }
            XCTAssertEqual(homeToday.count, 2)
            let result = try DayLine.counts(store: f.store, day: key, timeZone: zone)
            XCTAssertEqual(result.conversations, homeToday.count, "UTC\(hours)")
            XCTAssertEqual(result.minutes, 2)
            XCTAssertEqual(try f.database.queue.read { try DayLine.conversationIDs($0, day: key, timeZone: zone) }.count, 2)
        }
    }

    /// Catches a count read from a stored rollup: a day body whose paragraph claims "12 conversations · 3h" changes nothing.
    func testCountsNeverComeFromARollup() throws {
        let f = try ForgetFixture()
        try f.chunk("a", at(0), at(120)); try f.builder.drain()
        let before = try DayLine.counts(store: f.store, day: today)
        let run = try XCTUnwrap(try f.insertRun(kind: "day", target: today).run)
        try f.insertSummary(scope: "day", key: today, body: #"{"paragraph":"12 conversations · 3h","sections":[]}"#, run: run)
        XCTAssertEqual(try DayLine.counts(store: f.store, day: today), before)
        XCTAssertEqual(before, DayLine.Counts(conversations: 1, minutes: 2, places: 0))
    }

    /// Catches `DayLine.swift` reaching for a rollup, a summary, a job or anything a model wrote.
    func testSourceReadsNoRollupOrModelText() throws {
        let url = RepoFile.url("Core/Processing/DayLine.swift")
        guard let source = try? String(contentsOf: url, encoding: .utf8) else { throw XCTSkip("DayLine.swift cannot be read from the simulator") }
        let code = source.split(separator: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }.joined(separator: "\n")
        for word in ["RollupStore", "RollupValidator", "summary", "rollup_input", "body", "job", "FROM run", "FROM item"] {
            XCTAssertFalse(code.contains(word), "DayLine.swift must not contain \(word)")
        }
    }
}
