import XCTest
import GRDB
@testable import Recap

/// Conversation ending, stage ii (brief §2e, §4): the 3 h soft maximum. Timestamped fixtures; no provider or network.
final class SoftMaximumTests: XCTestCase {
    private let minute: Int64 = 60_000

    /// The stored Conversation Ending mode as this test found it; tearDown puts it back (as `BoundaryShadowTests`).
    private var storedMode: String?
    override func setUp() {
        super.setUp()
        storedMode = AccountSettings.standard.string(forKey: BoundaryObservation.Mode.key)
    }
    override func tearDown() {
        if let storedMode { AccountSettings.standard.set(storedMode, forKey: BoundaryObservation.Mode.key) }
        else { AccountSettings.standard.removeObject(forKey: BoundaryObservation.Mode.key) }
        ConversationEndingSettings.shared.reload()
        super.tearDown()
    }

    /// A builder with the app's settle rule, which has the soft maximum in every Conversation Ending mode; `on: false`
    /// is a build from before it.
    private func settling(_ f: QueueFixture, on: Bool = true, coverage: @escaping () -> Int64? = { nil }) -> ConversationBuilder {
        var settle = ConversationRules.Settle.standard
        settle.aim = { .none }
        if !on { settle.softMaximum = nil }
        return ConversationBuilder(store: f.store, coverage: { _ in coverage() }, now: { f.now }, settings: { f.settings },
                                   tuning: .init(brief: nil, settle: settle))
    }
    /// A line starting every minute, each followed by a 10 s pause, or by `pauses[k]` before line k.
    private func lines(minutes: Range<Int>, pauses: [Int: Int64] = [:], overlapping: ClosedRange<Int>? = nil) -> [ConversationRules.Line] {
        minutes.map { k in
            let start = Int64(k) * minute
            let end = overlapping?.contains(k) == true ? start + minute + 10_000 : start + minute - (pauses[k + 1] ?? 10_000)
            return ConversationRules.Line(start: start, end: end)
        }
    }
    private func talk(_ f: QueueFixture, minutes: Range<Int>, pauses: [Int: Int64] = [:]) throws {
        for line in lines(minutes: minutes, pauses: pauses) { try f.chunk("Me: we keep going, point \(line.start / minute)", t0 + line.start, t0 + line.end) }
    }
    private func live(_ f: QueueFixture) throws -> [Row] {
        try f.rows("SELECT id,start_time,end_time,state FROM conversation WHERE state!='merged' ORDER BY start_time")
    }
    private func lengthCuts(_ f: QueueFixture) throws -> [Int64] {
        try f.rows("SELECT at_time FROM conversation_adjustment WHERE kind='split' AND reason LIKE 'length:%' ORDER BY id").map { $0["at_time"] as Int64 }
    }

    // MARK: - Where (pure)

    func testSoftMaximumPicksTheBestPauseBetweenTwoAndThreeHours() {
        XCTAssertNil(SoftMaximum.point(start: 0, lines: lines(minutes: 0..<180)), "lines end before 3 h: no cut yet")
        let pauses: [Int: Int64] = [100: 58_000, 130: 45_000, 150: 50_000, 160: 50_000]
        XCTAssertEqual(SoftMaximum.point(start: 0, lines: lines(minutes: 0..<181, pauses: pauses)), 150 * minute,
                       "the longest pause from 2 h to 3 h, the earlier of equals; a longer one before 2 h does not count")
        XCTAssertEqual(SoftMaximum.point(start: 0, lines: lines(minutes: 0..<181, pauses: pauses), skipping: [150 * minute]), 160 * minute,
                       "a point already decided is never chosen")
        XCTAssertEqual(SoftMaximum.point(start: 0, lines: lines(minutes: 0..<240, overlapping: 119...180)), 182 * minute,
                       "never inside overlapping speech: with none to choose from 2 h to 3 h, the next pause after")
        XCTAssertNil(SoftMaximum.point(start: 0, lines: lines(minutes: 0..<240, overlapping: 0...238)), "no pause at all: wait")
    }

    // MARK: - The builder

    func testLateBacklogAfterAPublishedRecapStillSplitsAtItsLongestPause() throws {
        let f = try QueueFixture(), b = settling(f)
        try talk(f, minutes: 0..<20)
        f.now = t0 + 31 * minute
        try b.drain()
        let original = try XCTUnwrap(live(f).first)
        let id: Int64 = original["id"]
        try f.extract(id, extraction(title: "Original recap", gist: "The first part", items: []))

        // Consecutive drains must not let the closed card acquire a new protected end each time.
        for start in stride(from: 20, to: 240, by: 20) {
            try talk(f, minutes: start..<(start + 20), pauses: [150: 55_000])
            f.now = t0 + Int64(start + 21) * minute
            try b.drain()
        }
        f.now = t0 + 251 * minute
        try b.drain()

        let cards = try live(f)
        XCTAssertEqual(cards.map { $0["start_time"] as Int64 }, [t0, t0 + 150 * minute])
        XCTAssertEqual(cards.map { $0["end_time"] as Int64 }, [t0 + 150 * minute - 55_000, t0 + 240 * minute - 10_000])
        XCTAssertEqual(cards.first?["id"] as Int64?, id)
        XCTAssertEqual(try f.count("SELECT count(*) FROM summary WHERE scope='conversation'"), 1)
        XCTAssertEqual(try misplacedLines(f), 0)
    }

    func testUpgradeRepairsOnlyUntouchedCardsThatGrewPastTheMaximum() throws {
        for ownerProtection in ["none", "edited", "pending", "combine"] {
            let f = try QueueFixture(), oldBuilder = settling(f, on: false)
            try talk(f, minutes: 0..<20)
            f.now = t0 + 31 * minute
            try oldBuilder.drain()
            let id: Int64 = try XCTUnwrap(live(f).first)["id"]
            try f.extract(id, extraction(title: "Original recap", items: []))
            try talk(f, minutes: 20..<240, pauses: [150: 55_000])
            f.now = t0 + 251 * minute
            try oldBuilder.drain()
            // Older builds recorded the pre-fold card span, not necessarily the sent span.
            try f.write { db in
                try db.execute(sql: """
                    UPDATE conversation SET update_hint='{"added_speech_ms":10000000,"regrouped":true}' WHERE id=?
                    """, arguments: [id])
                try db.execute(sql: """
                    UPDATE summary SET coverage_start=?,coverage_end=?,title_owner_edited=?
                    WHERE scope='conversation' AND scope_key=?
                    """, arguments: [t0, t0 + 210 * minute, ownerProtection == "edited", String(id)])
                if ownerProtection == "pending" {
                    try ExtractionJobs.queueOwnerUpdate(db, conversation: id, settings: f.settings, now: f.now)
                }
                if ownerProtection == "combine" {
                    try db.execute(sql: """
                        INSERT INTO conversation_adjustment(kind,origin,start_time,end_time,at_time,created_at)
                        VALUES('combine','manual',?,?,?,?)
                        """, arguments: [t0, t0 + 240 * minute - 10_000, t0 + 150 * minute, f.now])
                }
            }
            let original = try f.store.summary(scope: "conversation", key: String(id))

            let upgraded = settling(f)
            try upgraded.drain()
            let cards = try live(f)
            XCTAssertEqual(cards.map { $0["start_time"] as Int64 }, ownerProtection == "none" ? [t0, t0 + 150 * minute] : [t0])
            XCTAssertEqual(try f.store.summary(scope: "conversation", key: String(id))?.body, original?.body)
            XCTAssertEqual(try misplacedLines(f), 0)
            try upgraded.drain()
            XCTAssertEqual(try live(f).map { $0["id"] as Int64 }, cards.map { $0["id"] as Int64 })
        }
    }

    func testUpgradeRepairsOvergrownRecapAndKeepsPendantTapInsideLastLine() throws {
        try upgradeRepairsOvergrownRecap(keepingTap: true)
    }

    func testUpgradeRepairsOvergrownRecapAndKeepsOwnerSeparate() throws {
        try upgradeRepairsOvergrownRecap(keepingTap: false)
    }

    private func upgradeRepairsOvergrownRecap(keepingTap: Bool) throws {
        let f = try QueueFixture(), oldBuilder = settling(f, on: false)
        try talk(f, minutes: 0..<20)
        f.now = t0 + 31 * minute
        try oldBuilder.drain()
        let id: Int64 = try XCTUnwrap(live(f).first)["id"]
        try f.extract(id, extraction(title: "Original recap", items: []))
        try talk(f, minutes: 20..<240, pauses: [150: 55_000])
        f.now = t0 + 253 * minute
        try oldBuilder.drain()

        let next = t0 + 240 * minute
        try f.chunk("The next conversation", next, next + 10_000)
        try f.write { db in
            try db.execute(sql: "DELETE FROM transcript_change")
            try db.execute(sql: "UPDATE conversation SET update_hint='{\"added_speech_ms\":10000000}' WHERE id=?", arguments: [id])
            if keepingTap {
                let tap = t0 + 239 * minute + 25_000
                try db.execute(sql: "INSERT INTO conversation_separation(uid,at_time) VALUES('fixture-tap',?)", arguments: [tap])
            } else {
                try db.execute(sql: """
                    INSERT INTO conversation_adjustment(kind,origin,start_time,end_time,at_time,created_at)
                    VALUES('split','manual',?,?,?,?)
                    """, arguments: [t0, next + 10_000, next, f.now])
            }
        }
        let original = try f.store.summary(scope: "conversation", key: String(id))
        try settling(f).drain()

        XCTAssertEqual(try live(f).map { $0["start_time"] as Int64 }, [t0, t0 + 150 * minute, next])
        XCTAssertEqual(try live(f).map { $0["end_time"] as Int64 },
                       [t0 + 150 * minute - 55_000, next - 10_000, next + 10_000])
        XCTAssertEqual(try live(f).first?["id"] as Int64?, id)
        XCTAssertEqual(try f.store.summary(scope: "conversation", key: String(id))?.body, original?.body)
        let boundary = keepingTap ? "conversation_separation WHERE uid='fixture-tap'"
            : "conversation_adjustment WHERE kind='split' AND origin='manual' AND undone_at IS NULL"
        XCTAssertEqual(try f.count("SELECT count(*) FROM \(boundary)"), 1)
        XCTAssertEqual(try misplacedLines(f), 0)
    }

    /// Catches a talk that never pauses 3 min staying open for hours: five hours of talk is cut once, at its longest
    /// pause between 2 h and 3 h; the part before it settles while the talk goes on, and the rest closes 10 min after it ends.
    func testFiveHourTalkIsCutOnceAtItsLongestPause() throws {
        let f = try QueueFixture(), b = settling(f)
        try talk(f, minutes: 0..<181, pauses: [150: 55_000])
        f.now = t0 + 181 * minute
        try b.drain()
        XCTAssertEqual(try lengthCuts(f), [t0 + 150 * minute])
        XCTAssertEqual(try live(f).map { $0["state"] as String }, ["closed", "open"], "what has happened so far is written up; the talk goes on")
        XCTAssertEqual(try live(f).first?["end_time"] as Int64?, t0 + 150 * minute - 55_000)

        try settling(f).drain()
        XCTAssertEqual(try lengthCuts(f).count, 1, "a relaunch reads the same lines and adds nothing")

        try talk(f, minutes: 181..<300)
        f.now = t0 + 300 * minute
        try b.drain()
        XCTAssertEqual(try lengthCuts(f).count, 1, "the rest is 2.5 h: one late cut in five hours")
        f.now = t0 + 300 * minute + 600_000
        try b.drain()
        XCTAssertEqual(try live(f).map { $0["state"] as String }, ["closed", "closed"])
        XCTAssertEqual(try f.count("SELECT count(*) FROM job WHERE kind='extract'"), 2)
    }

    /// Lines in no live conversation, or in more than one: what a regroup lost or doubled.
    private func misplacedLines(_ f: QueueFixture) throws -> Int {
        try f.count("""
            SELECT count(*) FROM transcript_chunk t WHERE (SELECT count(*) FROM conversation c WHERE c.state!='merged'
              AND c.start_time<=CAST(round(t.start_time*1000) AS INTEGER) AND c.end_time>=CAST(round(t.end_time*1000) AS INTEGER))!=1
            """)
    }

    /// A talk already open many hours is cut at each soft maximum in the first drain after upgrading. Every line
    /// belongs to one part, all but the last close at once, and later drains add no cuts. Every part gets a recap by the end.
    func testTalkOpenTenHoursAtUpgradeIsCutEveryThreeHoursOnce() throws {
        let f = try QueueFixture()
        for k in 0..<630 {
            let start = t0 + Int64(k) * minute
            try f.chunk("Me: we keep going, point \(k)", start, start + 50_000, segment: Int64(k / 60) + 1)
        }
        f.now = t0 + 630 * minute
        try settling(f, on: false).drain()
        XCTAssertEqual(try live(f).map { $0["state"] as String }, ["open"], "before the build: one open talk")

        let upgraded = settling(f)
        try upgraded.drain()
        XCTAssertEqual(try lengthCuts(f), [120, 240, 360, 480].map { t0 + $0 * minute }, "every pause is 10 s: the earliest at 2 h of each part")
        XCTAssertEqual(try live(f).map { $0["state"] as String }, ["closed", "closed", "closed", "closed", "open"])
        XCTAssertEqual(try misplacedLines(f), 0)
        for _ in 0..<3 { try upgraded.drain() }
        XCTAssertEqual(try lengthCuts(f).count, 4, "no loop: the last part is 2.5 h, and points already cut are never cut again")

        f.now = t0 + 630 * minute + 600_000
        try upgraded.drain()
        XCTAssertEqual(try live(f).map { $0["state"] as String }, Array(repeating: "closed", count: 5))
        XCTAssertEqual(try misplacedLines(f), 0)
        XCTAssertEqual(try f.count("SELECT count(*) FROM job WHERE kind='extract' AND desired=1"), 5)
    }

    /// Catches Shadow keeping a 10.5 h talk whole, and a part too long for one recap request: in Shadow (the default),
    /// the same talk, so dense that each 2 h part is over the 120K-token limit, first drained after it ended, is cut
    /// at its best pauses like On, every part closes in that drain with its recap queued, and a part's recap request
    /// is split under the limit (R112) instead of failing.
    func testTalkOpenTenHoursInShadowIsCutAndALongPartsRecapIsSplit() throws {
        ConversationEndingSettings.shared.set(mode: .shadow)
        let f = try QueueFixture()
        let words = Array(repeating: "word", count: 1000).joined(separator: " ")
        for k in 0..<630 {
            let start = t0 + Int64(k) * minute
            try f.chunk("Me: \(words)", start, start + 50_000, segment: Int64(k / 60) + 1)
        }
        f.now = t0 + 630 * minute + 600_000
        try settling(f).drain()
        XCTAssertEqual(try lengthCuts(f), [120, 240, 360, 480].map { t0 + $0 * minute })
        let rows = try live(f)
        XCTAssertEqual(rows.map { $0["state"] as String }, Array(repeating: "closed", count: 5))
        XCTAssertEqual(try misplacedLines(f), 0)
        XCTAssertEqual(try f.count("SELECT count(*) FROM job WHERE kind='extract' AND desired=1"), 5)
        let id = try XCTUnwrap(rows.first?["id"] as Int64?)
        _ = try f.prepare(try XCTUnwrap(f.desired(id).first))
        XCTAssertGreaterThanOrEqual(try f.count("SELECT max(parts) FROM job WHERE kind='extract' AND target=?", [String(id)]), 2)
        XCTAssertEqual(try f.count("SELECT count(*) FROM job WHERE kind='extract' AND state='failed'"), 0)
    }

    /// The app's settle rule applies the three-hour soft maximum in every Conversation Ending mode.
    func testSoftMaximumCutsInEveryMode() throws {
        XCTAssertEqual(ConversationRules.Settle.standard.softMaximum, SoftMaximum.Tuning())
        for mode in BoundaryObservation.Mode.allCases {
            ConversationEndingSettings.shared.set(mode: mode)
            let f = try QueueFixture(), b = settling(f)
            try talk(f, minutes: 0..<200, pauses: [150: 55_000])
            f.now = t0 + 200 * minute
            try b.drain()
            XCTAssertEqual(try lengthCuts(f), [t0 + 150 * minute], "\(mode)")
            XCTAssertEqual(try live(f).map { $0["state"] as String }, ["closed", "open"], "\(mode)")
        }
    }

    /// Catches the soft maximum fighting the owner: after a Combine across its cut, or an Undo of it, that talk
    /// gets no more length cuts.
    func testCombineOrUndoStopsLengthCuts() throws {
        for undo in [false, true] {
            let f = try QueueFixture(), b = settling(f, coverage: { t0 })
            try talk(f, minutes: 0..<200, pauses: [150: 55_000])
            f.now = t0 + 200 * minute
            try b.drain()
            let parts = try live(f).map { $0["id"] as Int64 }
            XCTAssertEqual(parts.count, 2)
            if undo {
                try f.write { try $0.execute(sql: "UPDATE conversation_adjustment SET undone_at=? WHERE reason LIKE 'length:%'", arguments: [f.now]) }
                try f.builder.rebuildAll()
            } else {
                try ConversationOperations(store: f.store, settings: { f.settings }, now: { f.now }).combine(parts[0], parts[1])
            }
            XCTAssertEqual(try live(f).count, 1)
            try talk(f, minutes: 200..<240)
            f.now = t0 + 240 * minute
            try b.drain()
            XCTAssertEqual(try live(f).count, 1, undo ? "undone" : "combined")
            XCTAssertEqual(try lengthCuts(f), [t0 + 150 * minute], undo ? "undone" : "combined")
        }
    }

    /// Catches the soft maximum re-reading a long part every drain (release review L5): when the cut falls on the first
    /// pause after 3 h, the part before it is itself past 3 h and stays open until it settles. Its lines hold no other
    /// cut, so a drain neither reads them again nor cuts them.
    func testPartBeforeALateCutIsNotReadAgain() throws {
        let f = try QueueFixture(), b = settling(f, coverage: { t0 })
        // From 2 h to 3 h every line runs into the next: no pause there, so the cut is the first pause after 3 h.
        for line in lines(minutes: 0..<240, overlapping: 119...180) {
            try f.chunk("Me: we keep going, point \(line.start / minute)", t0 + line.start, t0 + line.end)
        }
        f.now = t0 + 240 * minute
        try b.drain()
        XCTAssertEqual(try lengthCuts(f), [t0 + 182 * minute])
        let rows = try live(f)
        XCTAssertEqual(rows.map { $0["state"] as String }, ["open", "open"], "nothing settles before coverage reaches it")
        let left = try XCTUnwrap(rows.first)
        XCTAssertGreaterThanOrEqual((left["end_time"] as Int64) - (left["start_time"] as Int64), 180 * minute, "the left part is itself past 3 h")

        var reads: [Int64] = [], changed: [(lo: Int64, hi: Int64)] = [(0, 0)]
        try f.write { db in
            changed = try SoftMaximum.detect(db, tuning: .init(), record: { _, _, point, _ in XCTFail("no new cut, got \(point)") },
                                             lines: { inner, lo, hi in reads.append(lo); return try ConversationRules.lines(inner, from: lo, to: hi) })
        }
        XCTAssertTrue(changed.isEmpty)
        XCTAssertEqual(reads, [], "neither part is read: the left one ends at its own cut, the right one is under 3 h")
        for _ in 0..<2 { try b.drain() }
        XCTAssertEqual(try lengthCuts(f), [t0 + 182 * minute], "later drains add nothing")
    }
}
