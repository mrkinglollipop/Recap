import XCTest
import GRDB
@testable import Recap

/// CALB1 (CAL slice S2): calendar events and phone calls as conversation boundaries.
/// Timestamped fixtures through the real builder; no EventKit or CallKit.
final class CALB1Tests: XCTestCase {
    private let m: Int64 = 60_000
    /// 14:00:00 UTC on the fixture day.
    private var h14: Int64 { t0 - 120_000 }
    private func at(_ minutes: Double) -> Int64 { h14 + Int64(minutes * 60_000) }

    override func tearDown() { UpgradeAim.current = .unknown; super.tearDown() }

    // MARK: - Helpers

    /// Lines of 8 s every 10 s from `from` while they end by `to`: talk with no pause of 30 s or more.
    private func talk(_ f: QueueFixture, _ from: Int64, _ to: Int64, _ label: String = "Me: and then") throws {
        var start = from
        while start + 8_000 <= to { try f.chunk("\(label) \(start)", start, start + 8_000); start += 10_000 }
    }
    private func calendar(_ f: QueueFixture, _ records: [ConversationHints.CalendarRecord]) throws {
        try f.write { db in _ = try ConversationHints.storeCalendar(db, records, from: at(-24 * 60), to: at(24 * 60)) }
    }
    private func meeting(_ id: String, _ start: Int64, _ end: Int64, title: String = "Coffee with Dana") -> ConversationHints.CalendarRecord {
        ConversationHints.CalendarRecord(id: id, occurrence: start, title: title, start: start, end: end, others: 1, attendees: ["Dana Ruiz"])
    }
    private func call(_ f: QueueFixture, _ start: Int64?, _ end: Int64?, id: String = UUID().uuidString) throws {
        try f.write { db in
            for (time, kind) in [(start, ConversationHints.callStart), (end, ConversationHints.callEnd)] {
                guard let time else { continue }
                try db.execute(sql: "INSERT INTO connection_event(time,kind,detail,app_state) VALUES(?,?,?,'background')", arguments: [Double(time) / 1000, kind, id])
            }
        }
    }
    private func live(_ f: QueueFixture) throws -> [Row] {
        try f.rows("SELECT id,start_time,end_time,state,calendar_event_id FROM conversation WHERE state!='merged' AND import_id IS NULL ORDER BY start_time")
    }
    private func starts(_ f: QueueFixture) throws -> [Int64] { try live(f).map { $0["start_time"] } }
    private func eventID(_ f: QueueFixture, _ id: String) throws -> Int64 {
        try XCTUnwrap(try f.rows("SELECT id FROM calendar_event WHERE event_id=?", [id]).first?["id"])
    }

    /// Chatter 13:50 to 13:57; a 92 s pause; the meeting 13:58:30 to 14:44 with a 45 s pause at 14:10
    /// and a 3 min lull at 14:30; a 62 s pause; chatter 14:45 to 14:52.
    private func meetingWithChatter(_ f: QueueFixture) throws {
        try talk(f, at(-10), at(-3), "Me: parking was awful")
        try talk(f, at(-1.5), at(10), "Dana: so the plan for the launch")
        try talk(f, at(10.75), at(30), "Dana: and the budget")
        try talk(f, at(33), at(44), "Me: agreed on the budget")
        try talk(f, at(45), at(52), "Me: thanks for the coffee")
    }

    // MARK: - Calendar fixtures (cal-scope §4 S2)

    func testEmailOnlyAttendeeFallsBackToMailtoAddress() {
        XCTAssertEqual(CalendarEventsSource.attendee(name: nil, url: URL(string: "mailto:guest%2Blaunch@example.com")),
                       "guest+launch@example.com")
        XCTAssertEqual(CalendarEventsSource.attendee(name: " Guest Name ", url: URL(string: "mailto:guest@example.com")),
                       "Guest Name", "a display name remains preferred")
    }

    func testMeetingWithChatterBeforeAndAfterSplitsAtTheNearestPauses() throws {
        let f = try QueueFixture()
        try calendar(f, [meeting("coffee", at(0), at(45))])
        try meetingWithChatter(f)
        try f.builder.drain()
        let rows = try live(f)
        XCTAssertEqual(rows.map { $0["start_time"] as Int64 }, [at(-10), at(-1.5), at(45)], "Split at the 92 s and 62 s pauses; the 45 s pause and the 3 min lull stay inside")
        let id = try eventID(f, "coffee")
        XCTAssertEqual(rows.map { $0["calendar_event_id"] as Int64? }, [nil, id, nil], "Only the meeting links to its event")
        XCTAssertTrue(rows.allSatisfy { ($0["state"] as String) == "closed" })
    }

    func testWithoutTheCalendarTheSameAudioGroupsByPausesAlone() throws {
        let f = try QueueFixture()
        try meetingWithChatter(f)
        try f.builder.drain()
        XCTAssertEqual(try starts(f), [at(-10), at(33)], "Only the 3 min lull splits (legacy soft rule)")
    }

    /// SOLO1: a reminder with no guests or place can link to a conversation but cannot cut or settle it.
    func testASoloReminderLinksButNeverCuts() throws {
        let f = try QueueFixture()
        try calendar(f, [ConversationHints.CalendarRecord(id: "note", occurrence: at(0), title: "Return library books", start: at(0), end: at(45))])
        try meetingWithChatter(f)
        try f.builder.drain()
        let rows = try live(f)
        XCTAssertEqual(rows.map { $0["start_time"] as Int64 }, [at(-10), at(33)], "Grouped as if there were no calendar")
        XCTAssertEqual(rows.first?["calendar_event_id"] as Int64?, try eventID(f, "note"), "Its title is still context")
        try f.database.queue.read { db in
            XCTAssertFalse(try ConversationHints.eventEnded(db, start: at(0), end: at(30), limit: at(60)), "A note never settles a conversation")
        }
    }

    /// A solo reminder ends as a pottery class begins. The class start alone cuts at the break,
    /// and the reminder still links to the talk before it.
    func testANoteEndingAsAMeetingStartsLeavesTheMeetingsOwnCut() throws {
        let f = try QueueFixture()
        let review = ConversationHints.CalendarRecord(id: "review", occurrence: at(-60), title: "Update the workshop checklist", start: at(-60), end: at(0))
        try calendar(f, [review, meeting("pottery", at(0), at(75), title: "Pottery class")])
        try talk(f, at(-60), at(-1))
        try talk(f, at(0.5), at(70), "Instructor: shape the clay")
        try f.builder.drain()
        let rows = try live(f)
        XCTAssertEqual(rows.map { $0["start_time"] as Int64 }, [at(-60), at(0.5)], "One cut, at the 90 s break before the class")
        XCTAssertEqual(rows.map { $0["calendar_event_id"] as Int64? }, [try eventID(f, "review"), try eventID(f, "pottery")])
    }

    func testAnEntryWithAPlaceButNoOneInvitedStillCuts() throws {
        let f = try QueueFixture()
        try calendar(f, [ConversationHints.CalendarRecord(id: "studio", occurrence: at(0), title: "Clay Studio", start: at(0), end: at(45), location: "12 Main St")])
        try meetingWithChatter(f)
        try f.builder.drain()
        XCTAssertEqual(try starts(f), [at(-10), at(-1.5), at(45)])
    }

    func testBackToBackMeetingsShareOneEdge() throws {
        let f = try QueueFixture()
        try calendar(f, [meeting("a", at(0), at(30), title: "Standup"), meeting("b", at(30), at(60), title: "Design review")])
        try talk(f, at(0), at(20))
        try talk(f, at(20) + 40_000, at(29.5))
        try talk(f, at(30) + 10_000, at(60))
        try f.builder.drain()
        let rows = try live(f)
        XCTAssertEqual(rows.map { $0["start_time"] as Int64 }, [at(0), at(30) + 10_000], "One split, at the pause on the shared edge")
        XCTAssertEqual(rows.map { $0["calendar_event_id"] as Int64? }, [try eventID(f, "a"), try eventID(f, "b")])
    }

    func testMeetingThatRanTwentyMinutesOverWithNoPauseIsOneConversationToTheRealEnd() throws {
        let f = try QueueFixture()
        try calendar(f, [meeting("coffee", at(0), at(45))])
        try talk(f, at(0), at(65))
        try f.builder.drain()
        let rows = try live(f)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?["start_time"] as Int64?, at(0))
        XCTAssertGreaterThan(try XCTUnwrap(rows.first?["end_time"] as Int64?), at(64))
        XCTAssertEqual(rows.first?["calendar_event_id"] as Int64?, try eventID(f, "coffee"))
    }

    func testCancelledAllDayDeclinedAndEmptyEventsAreIgnored() throws {
        let f = try QueueFixture()
        var cancelled = meeting("cancelled", at(0), at(45)); cancelled.cancelled = true
        var allDay = meeting("allday", at(-14 * 60), at(10 * 60)); allDay.allDay = true
        var declined = meeting("declined", at(0), at(45)); declined.declined = true
        let empty = ConversationHints.CalendarRecord(id: "empty", occurrence: at(0), title: "  ", start: at(0), end: at(45))
        try calendar(f, [cancelled, allDay, declined, empty])
        XCTAssertEqual(try f.count("SELECT count(*) FROM calendar_event"), 0)
        try meetingWithChatter(f)
        try f.builder.drain()
        XCTAssertEqual(try starts(f), [at(-10), at(33)], "Grouped as if there were no calendar")
        XCTAssertEqual(try f.count("SELECT count(*) FROM conversation WHERE calendar_event_id IS NOT NULL"), 0)
        // A title alone, or another attendee alone, is enough to keep an event.
        XCTAssertTrue(ConversationHints.keep(.init(id: "t", occurrence: 0, title: "Clay Studio", start: 0, end: 1)))
        XCTAssertTrue(ConversationHints.keep(.init(id: "o", occurrence: 0, title: "", start: 0, end: 1, others: 1)))
    }

    func testNoPauseNearAnEdgeInventsNoSplit() throws {
        let f = try QueueFixture()
        try calendar(f, [meeting("coffee", at(0), at(45))])
        try talk(f, at(-20), at(-12))
        try talk(f, at(-11), at(52)) // the 60 s pause at -12 is 12 min before the start: out of reach
        try f.builder.drain()
        XCTAssertEqual(try starts(f), [at(-20)])
    }

    func testOwnerCombineAcrossACalendarSplitWins() throws {
        let f = try QueueFixture()
        try calendar(f, [meeting("coffee", at(0), at(45))])
        try meetingWithChatter(f)
        try f.builder.drain()
        let ids = try live(f).map { $0["id"] as Int64 }
        XCTAssertEqual(ids.count, 3)
        let operations = ConversationOperations(store: f.store, settings: { f.settings }, now: { f.now })
        let combined = try operations.combine(ids[1], ids[2])
        XCTAssertEqual(try starts(f), [at(-10), at(-1.5)])
        try f.builder.rebuildAll()
        XCTAssertEqual(try starts(f), [at(-10), at(-1.5)], "Combine still wins after a rebuild")
        try operations.undo(combined)
        XCTAssertEqual(try starts(f), [at(-10), at(-1.5), at(45)], "Undo Combine: the calendar split is back")
        try operations.combine(try live(f)[1]["id"], try live(f)[2]["id"])
        try operations.separate(try live(f)[0]["id"], at: 3)
        XCTAssertEqual(try live(f).count, 3, "Separate still wins")
    }

    func testUnlinkingAnEventRemovesItsHint() throws {
        let f = try QueueFixture()
        try calendar(f, [meeting("coffee", at(0), at(45))])
        try meetingWithChatter(f)
        try f.builder.drain()
        XCTAssertEqual(try live(f).count, 3)
        try f.write { try $0.execute(sql: "UPDATE calendar_event SET unlinked=1") }
        try f.builder.rebuildAll()
        XCTAssertEqual(try starts(f), [at(-10), at(33)])
        XCTAssertEqual(try f.count("SELECT count(*) FROM conversation WHERE calendar_event_id IS NOT NULL"), 0)
        // A refresh keeps the owner's flag.
        try calendar(f, [meeting("coffee", at(0), at(45), title: "Coffee with Steph")])
        XCTAssertEqual(try f.count("SELECT count(*) FROM calendar_event WHERE unlinked=1 AND title='Coffee with Steph'"), 1)
    }

    func testUnlinkSurvivesIdentifierAndOccurrenceChurn() throws {
        let f = try QueueFixture()
        try calendar(f, [meeting("old-provider-id", at(0), at(45), title: "Weekly sync")])
        try f.write { try $0.execute(sql: "UPDATE calendar_event SET unlinked=1") }

        try calendar(f, [meeting("new-provider-id", at(5), at(50), title: "Weekly sync")])

        let row = try XCTUnwrap(try f.rows("SELECT event_id,occurrence,start_time,unlinked FROM calendar_event").first)
        XCTAssertEqual(row["event_id"] as String, "new-provider-id")
        XCTAssertEqual(row["occurrence"] as Int64, at(5))
        XCTAssertEqual(row["start_time"] as Int64, at(5))
        XCTAssertEqual(row["unlinked"] as Int64, 1, "the owner's explicit choice survives calendar churn")
        XCTAssertEqual(try f.count("SELECT count(*) FROM calendar_event"), 1)
    }

    /// AUD-CC3: unlinking one occurrence of a recurring meeting leaves the other occurrences linked,
    /// both the next one inside the refreshed window and next week's, whose window no longer holds
    /// the unlinked row.
    func testUnlinkingOneOccurrenceLeavesTheNextOccurrencesLinked() throws {
        let f = try QueueFixture()
        let day: Int64 = 24 * 60 * m
        func standup(_ start: Int64, id: String = "standup") -> ConversationHints.CalendarRecord {
            ConversationHints.CalendarRecord(id: id, occurrence: start, title: "Standup", start: start, end: start + 15 * m, others: 1, attendees: ["Dana Ruiz"])
        }
        func refresh(_ records: [ConversationHints.CalendarRecord], _ lo: Int64, _ hi: Int64) throws {
            try f.write { db in _ = try ConversationHints.storeCalendar(db, records, from: lo, to: hi) }
        }
        func unlinked(_ start: Int64, id: String = "standup") throws -> Int64? {
            try f.rows("SELECT unlinked FROM calendar_event WHERE event_id=? AND occurrence=?", [id, start]).first?["unlinked"]
        }
        try refresh([standup(at(0))], at(0) - 2 * day, at(30))
        try f.write { try $0.execute(sql: "UPDATE calendar_event SET unlinked=1") }
        // The next morning: both occurrences are in the 48 h window, refreshed twice.
        for _ in 0..<2 {
            try refresh([standup(at(0)), standup(at(0) + day)], at(0) - day, at(30) + day)
            XCTAssertEqual(try unlinked(at(0)), 1, "the owner's choice stays on the occurrence they unlinked")
            XCTAssertEqual(try unlinked(at(0) + day), 0, "the next day's standup is still that meeting")
        }
        // A re-sync replaces the series id: the flag follows its own occurrence, not the next one.
        try refresh([standup(at(0) + day, id: "standup-2"), standup(at(0), id: "standup-2")], at(0) - day, at(30) + day)
        XCTAssertEqual(try unlinked(at(0), id: "standup-2"), 1)
        XCTAssertEqual(try unlinked(at(0) + day, id: "standup-2"), 0)
        // A week later the unlinked row is outside the window: this week's standup stays linked.
        try refresh([standup(at(0) + 7 * day, id: "standup-2")], at(0) + 5 * day, at(30) + 7 * day)
        XCTAssertEqual(try unlinked(at(0) + 7 * day, id: "standup-2"), 0)
        XCTAssertEqual(try unlinked(at(0), id: "standup-2"), 1)
    }

    /// AUD-CC3: a different meeting with the same title stays linked, both while the unlinked one is
    /// still on the calendar and after it has left it (declined or deleted later that day).
    func testADifferentMeetingWithTheSameTitleStaysLinked() throws {
        let f = try QueueFixture()
        try calendar(f, [meeting("sync-a", at(0), at(30), title: "Sync")])
        try f.write { try $0.execute(sql: "UPDATE calendar_event SET unlinked=1") }
        func unlinked(_ id: String) throws -> Int64? {
            try f.rows("SELECT unlinked FROM calendar_event WHERE event_id=?", [id]).first?["unlinked"]
        }
        try calendar(f, [meeting("sync-a", at(0), at(30), title: "Sync"), meeting("sync-b", at(180), at(210), title: "Sync")])
        XCTAssertEqual(try unlinked("sync-a"), 1)
        XCTAssertEqual(try unlinked("sync-b"), 0, "another meeting called Sync is still that meeting")
        // Later that day the unlinked meeting leaves the calendar and a new "Sync" is added.
        try calendar(f, [meeting("sync-b", at(180), at(210), title: "Sync"), meeting("sync-c", at(240), at(270), title: "Sync")])
        XCTAssertEqual(try unlinked("sync-b"), 0)
        XCTAssertEqual(try unlinked("sync-c"), 0, "the unlink does not jump to a new meeting once its own is gone")
    }

    func testOverlappingEventsTheOneWithMoreSpeechWins() throws {
        for withMeeting in [true, false] {
            let f = try QueueFixture()
            // "Focus block" overlaps the meeting's end but holds less speech; alone, its start splits at the 42 s pause.
            let focus = meeting("focus", at(30), at(50), title: "Focus block")
            try calendar(f, withMeeting ? [meeting("coffee", at(0), at(45)), focus] : [focus])
            try talk(f, at(0), at(29.5))
            try talk(f, at(29.5) + 40_000, at(45))
            try f.builder.drain()
            XCTAssertEqual(try starts(f), withMeeting ? [at(0)] : [at(0), at(30) + 10_000], withMeeting ? "The meeting wins" : "The focus block alone")
        }
    }

    func testLinesWithUnknownTimeGetNoCalendarMatch() throws {
        let f = try QueueFixture()
        try calendar(f, [meeting("coffee", at(0), at(45))])
        try meetingWithChatter(f)
        // Custody records with no UTC: stamped with the sync time, here right at the meeting.
        try f.write { db in
            var stamp = at(-11)
            while stamp <= at(53) {
                try db.execute(sql: "INSERT INTO connection_event(time,kind,detail,app_state) VALUES(?,?,'',?)", arguments: [Double(stamp) / 1000, ConversationHints.unknownTime, "active"])
                stamp += 20_000
            }
        }
        try f.builder.drain()
        XCTAssertEqual(try starts(f), [at(-10), at(33)], "No calendar match for audio whose time is the sync time")
        XCTAssertEqual(try f.count("SELECT count(*) FROM conversation WHERE calendar_event_id IS NOT NULL"), 0)
    }

    func testThreeMinuteSettleAtAnEventsEnd() throws {
        for withEvent in [true, false] {
            let f = try QueueFixture()
            var settle = ConversationRules.Settle.standard
            settle.aim = { .none }
            let builder = ConversationBuilder(store: f.store, coverage: { _ in nil }, now: { f.now }, settings: { f.settings }, tuning: .init(brief: nil, settle: settle))
            if withEvent { try calendar(f, [meeting("coffee", at(0), at(30))]) }
            try talk(f, at(0), at(29.9))
            f.now = at(29.9) + 210_000
            try builder.drain()
            XCTAssertEqual(try live(f).map { $0["state"] as String }, [withEvent ? "closed" : "open"], withEvent ? "3.5 min after the meeting ended" : "Without the event it waits 10 min")
            XCTAssertEqual(try f.count("SELECT count(*) FROM job WHERE kind='extract'"), withEvent ? 1 : 0)
        }
    }

    private func settling(_ f: QueueFixture) -> ConversationBuilder {
        var settle = ConversationRules.Settle.standard
        settle.aim = { .none }
        return ConversationBuilder(store: f.store, coverage: { _ in nil }, now: { f.now }, settings: { f.settings }, tuning: .init(brief: nil, settle: settle))
    }

    func testWithTheSettleRuleTheMeetingAndItsChatterAreThreeRecaps() throws {
        let f = try QueueFixture(), builder = settling(f)
        try calendar(f, [meeting("coffee", at(0), at(45))])
        try meetingWithChatter(f)
        f.now = at(52) + 3_600_000
        try builder.drain()
        let rows = try live(f)
        XCTAssertEqual(rows.map { $0["start_time"] as Int64 }, [at(-10), at(-1.5), at(45)])
        XCTAssertEqual(rows.map { $0["state"] as String }, ["closed", "closed", "closed"])
        XCTAssertEqual(try f.count("SELECT count(*) FROM job WHERE kind='extract'"), 3, "One extraction each")
    }

    func testRecapsClosedBeforeTheCalendarKeepTheirBoundaries() throws {
        let f = try QueueFixture(), builder = settling(f)
        try meetingWithChatter(f)
        f.now = at(52) + 3_600_000
        try builder.drain()
        let ids = try live(f).map { $0["id"] as Int64 }
        XCTAssertEqual(ids.count, 1, "SET1 joins the soft lull; no calendar yet")
        try calendar(f, [meeting("coffee", at(0), at(45))])
        try settling(f).rebuildAll()
        XCTAssertEqual(try live(f).map { $0["id"] as Int64 }, ids, "No regrouping of a closed recap")
        XCTAssertEqual(try f.count("SELECT count(*) FROM job WHERE kind='extract'"), 1, "No re-extraction")
        XCTAssertEqual(try live(f).first?["calendar_event_id"] as Int64?, try eventID(f, "coffee"), "It still gets its link")
    }

    func testCalendarRefreshCutsAnUnwrittenTailButNotThePublishedRecap() throws {
        let f = try QueueFixture(), builder = settling(f)
        try talk(f, at(0), at(5))
        f.now = at(16)
        try builder.drain()
        let first: Int64 = try XCTUnwrap(live(f).first)["id"]
        try f.extract(first, extraction(title: "Original recap", items: []))

        try talk(f, at(5), at(20) - m)
        try talk(f, at(20), at(25))
        f.now = at(36)
        try builder.drain()
        XCTAssertEqual(try starts(f), [at(0)])

        try calendar(f, [meeting("planning", at(0), at(20))])
        try f.write { db in try builder.recompute(db, from: at(0), to: at(25)) }
        XCTAssertEqual(try starts(f), [at(0), at(20)])
        XCTAssertEqual(try f.store.summary(scope: "conversation", key: String(first))?.body.contains("Original recap"), true)
    }

    func testDeferredCalendarCutResumesAfterAnOwnerUpdateReadTheEarlierSpeech() throws {
        let f = try QueueFixture(), builder = settling(f)
        try talk(f, at(0), at(5))
        f.now = at(16)
        try builder.drain()
        let id: Int64 = try XCTUnwrap(live(f).first)["id"]
        try f.extract(id, extraction(title: "Original recap", items: []))
        try talk(f, at(5), at(10))
        try builder.drain()
        try f.write { try ExtractionJobs.queueOwnerUpdate($0, conversation: id, settings: f.settings, now: f.now) }
        let prepared = try f.prepare(XCTUnwrap(f.desired(id).first))

        try talk(f, at(10), at(19))
        try talk(f, at(20), at(25))
        f.now = at(36)
        try builder.drain()
        try calendar(f, [meeting("planning", at(0), at(20))])
        try f.write { db in try builder.recompute(db, from: at(0), to: at(25)) }
        XCTAssertEqual(try starts(f), [at(0)])
        XCTAssertEqual(try f.respond(prepared, extraction(title: "Updated recap", items: [])), .received)
        try f.queue.applyReady()

        try builder.drain()
        XCTAssertEqual(try starts(f), [at(0), at(20)])
        XCTAssertEqual(try f.store.summary(scope: "conversation", key: String(id))?.body.contains("Updated recap"), true)
    }

    func testDeviceUpdateProtectsTheSpeechItReadAndAllowsACutInTheNextTail() async throws {
        let f = try QueueFixture(), builder = settling(f)
        let onDevice = Flag(); onDevice.value = true
        let clock = Box(at(16))
        let runner = f.p7Runner([P7FakeExtractor()], onDevice: onDevice, clock: clock)
        try talk(f, at(0), at(5))
        f.now = clock.value
        try builder.drain()
        let id: Int64 = try XCTUnwrap(live(f).first)["id"]
        let first = await runner.pass()
        XCTAssertEqual(first, 1)

        try talk(f, at(5), at(10))
        try builder.drain()
        try f.write { try ExtractionJobs.queueOwnerUpdate($0, conversation: id, settings: f.settings, now: f.now) }
        XCTAssertEqual(try f.desired(id).first?.reason, "owner_update")
        let update = await runner.pass()
        XCTAssertEqual(update, 1)
        let newEnd: Int64 = try XCTUnwrap(live(f).first)["end_time"]
        XCTAssertGreaterThan(newEnd, at(7))
        // 60 eight-second lines are now covered, not the 30 lines in the first recap.
        XCTAssertEqual(try f.scalar("SELECT recap_speech_ms FROM conversation WHERE id=?", [id]) as Int64?, 480_000)
        XCTAssertNil(try f.scalar("SELECT update_hint FROM conversation WHERE id=?", [id]) as String?)

        try talk(f, at(10), at(19))
        try talk(f, at(20), at(25))
        f.now = at(36)
        try builder.drain()
        let anchor: Int64? = try f.scalar("""
            SELECT json_extract(update_hint,'$.\(ConversationBuilder.publishedTailAnchor)') FROM conversation WHERE id=?
            """, [id])
        XCTAssertEqual(anchor, newEnd, "the next tail starts at the end read by Update recap")

        try calendar(f, [meeting("inside", at(0), at(7))])
        try f.write { db in try builder.recompute(db, from: at(0), to: at(25)) }
        XCTAssertEqual(try starts(f), [at(0)], "late calendar evidence cannot cut newly recapped words")

        try calendar(f, [meeting("outside", at(0), at(20))])
        try f.write { db in try builder.recompute(db, from: at(0), to: at(25)) }
        XCTAssertEqual(try starts(f), [at(0), at(20)], "the next unread tail can split again")
        XCTAssertEqual(try live(f).first?["id"] as Int64?, id)
    }

    // MARK: - Phone calls

    func testMeetingEndingStraightIntoACallWithNoPauseSplitsAtTheCallStart() throws {
        let f = try QueueFixture()
        try calendar(f, [meeting("coffee", at(0), at(30))])
        try talk(f, at(0), at(24), "Dana: see you next week")
        // A 45 s pause 6 min before the meeting's end: without the call it would be the end edge.
        try talk(f, at(24) + 45_000, at(40), "Me: hello, the meeting just ended")
        let callStart = at(30) + 5_000
        try call(f, callStart, at(40) + 30_000)
        try f.builder.drain()
        let rows = try live(f)
        XCTAssertEqual(rows.count, 2, "The meeting and the call")
        XCTAssertEqual(rows[0]["start_time"] as Int64, at(0))
        let split: Int64 = rows[1]["start_time"]
        XCTAssertLessThanOrEqual(abs(split - callStart), 5_000, "Split at the line nearest the call's start")
        XCTAssertLessThanOrEqual(rows[0]["end_time"] as Int64, split, "Never mid-line")
        XCTAssertEqual(rows[0]["calendar_event_id"] as Int64?, try eventID(f, "coffee"))
        XCTAssertNil(rows[1]["calendar_event_id"] as Int64?)
    }

    func testCallInTheMiddleOfALongChatGivesThree() throws {
        let f = try QueueFixture()
        try talk(f, at(0), at(60))
        let start = at(20) + 3_000, end = at(30) + 3_000
        try call(f, start, end)
        try f.builder.drain()
        let rows = try live(f)
        XCTAssertEqual(rows.count, 3)
        XCTAssertEqual(rows[0]["start_time"] as Int64, at(0))
        XCTAssertLessThanOrEqual(abs((rows[1]["start_time"] as Int64) - start), 5_000)
        XCTAssertLessThanOrEqual(abs((rows[2]["start_time"] as Int64) - end), 5_000)
        for (left, right) in zip(rows, rows.dropFirst()) {
            XCTAssertLessThanOrEqual(left["end_time"] as Int64, right["start_time"] as Int64, "Never mid-line")
        }
    }

    func testCallWithNoPendantAudioAddsNothing() throws {
        let f = try QueueFixture()
        try talk(f, at(0), at(30))
        try talk(f, at(90), at(120))
        try call(f, at(60), at(70))     // in the hour between the talks
        try call(f, at(240), at(250))   // with no audio anywhere near
        try call(f, at(-90), nil)       // started, end never recorded
        try f.builder.drain()
        XCTAssertEqual(try starts(f), [at(0), at(90)], "No conversation for a call the pendant did not hear")
    }

    func testOwnerSeparateAndCombineStillWinOverACall() throws {
        let f = try QueueFixture()
        try talk(f, at(0), at(60))
        try call(f, at(20) + 3_000, at(30) + 3_000)
        try f.builder.drain()
        let ids = try live(f).map { $0["id"] as Int64 }
        XCTAssertEqual(ids.count, 3)
        let operations = ConversationOperations(store: f.store, settings: { f.settings }, now: { f.now })
        let combined = try operations.combine(ids[0], ids[1])
        XCTAssertEqual(try live(f).count, 2)
        try f.builder.rebuildAll()
        XCTAssertEqual(try live(f).count, 2, "Combine wins after a rebuild")
        try operations.undo(combined)
        XCTAssertEqual(try live(f).count, 3)
        try operations.separate(try live(f)[1]["id"], at: 5)
        XCTAssertEqual(try live(f).count, 4, "Separate inside the call")
    }

    func testModelContinuesCannotJoinAcrossACall() throws {
        let f = try QueueFixture()
        try talk(f, at(0), at(10))
        try talk(f, at(13), at(20))
        try f.builder.drain()
        let rows = try live(f)
        XCTAssertEqual(rows.count, 2, "3 min soft pause, legacy rule")
        let gap = (rows[0]["end_time"] as Int64, rows[1]["start_time"] as Int64)
        try f.database.queue.read { db in XCTAssertTrue(ConversationOperations.joinable(db, after: gap.0, before: gap.1)) }
        try call(f, at(11), at(12))
        try f.builder.rebuildAll()
        try f.database.queue.read { db in XCTAssertFalse(ConversationOperations.joinable(db, after: gap.0, before: gap.1), "A call between them splits them again") }
    }

    func testCallTrackerRecordsConnectedCallsOnly() {
        var tracker = PhoneCallTracker()
        let a = UUID(), b = UUID()
        XCTAssertNil(tracker.update(id: a, connected: false, ended: false), "Ringing or dialling")
        XCTAssertEqual(tracker.update(id: a, connected: true, ended: false), ConversationHints.callStart)
        XCTAssertNil(tracker.update(id: a, connected: true, ended: false), "Once")
        XCTAssertNil(tracker.update(id: b, connected: false, ended: true), "Missed: nothing")
        XCTAssertEqual(tracker.update(id: a, connected: true, ended: true), ConversationHints.callEnd)
        XCTAssertNil(tracker.update(id: a, connected: true, ended: true))
    }

    // MARK: - CALL2: phone calls inside longer conversations

    func testCallTrackerNeverInventsAnEdgeAtTheWrongTime() {
        var tracker = PhoneCallTracker()
        let ongoing = UUID(), unseen = UUID(), later = UUID()
        XCTAssertEqual(tracker.adopt(id: ongoing, connected: true, ended: false), ConversationHints.callAdopted,
                       "Connected at launch: its start happened before now, so no start edge")
        XCTAssertNil(tracker.update(id: ongoing, connected: true, ended: false), "A repeat report does not start it")
        XCTAssertEqual(tracker.update(id: ongoing, connected: true, ended: true), ConversationHints.callEnd, "Its end is seen live")
        XCTAssertNil(tracker.adopt(id: later, connected: false, ended: false), "Still ringing at launch: nothing yet")
        XCTAssertEqual(tracker.update(id: later, connected: true, ended: false), ConversationHints.callStart)
        XCTAssertEqual(tracker.update(id: unseen, connected: true, ended: true), ConversationHints.callUnseen,
                       "Connected and over before the app heard of it: a diagnostic, never a boundary")
        XCTAssertNil(tracker.update(id: unseen, connected: true, ended: true), "Once")
        XCTAssertNil(tracker.update(id: unseen, connected: true, ended: false), "A stale report never restarts a finished call")
    }

    func testDiagnosticCallEventsAreNotBoundaries() throws {
        let f = try QueueFixture()
        try talk(f, at(0), at(60))
        try f.write { db in
            for (time, kind) in [(at(20), ConversationHints.callAdopted), (at(40), ConversationHints.callUnseen)] {
                try db.execute(sql: "INSERT INTO connection_event(time,kind,detail,app_state) VALUES(?,?,?,'background')",
                               arguments: [Double(time) / 1000, kind, UUID().uuidString])
            }
        }
        try f.builder.drain()
        XCTAssertEqual(try starts(f), [at(0)])
    }

    /// A live call cuts back-to-back 30 s lines while speech is still arriving and the settle rule is on.
    func testCallInsideBackToBackLinesSplitsWhileTheTalkStillArrives() throws {
        let f = try QueueFixture(), builder = settling(f)
        var start = at(0)
        func lines(until end: Int64) throws {
            while start + 30_000 <= end { try f.chunk("Me: and so \(start)", start, start + 30_000); start += 30_000 }
        }
        try lines(until: at(60))
        f.now = at(60); try builder.drain()
        let callStart = at(60) + 3_000, callEnd = at(78) + 3_000
        try call(f, callStart, nil)
        try lines(until: at(70))
        f.now = at(70); try builder.drain()
        try f.write { db in
            let id: String = try String.fetchOne(db, sql: "SELECT detail FROM connection_event WHERE kind=?", arguments: [ConversationHints.callStart])!
            try db.execute(sql: "INSERT INTO connection_event(time,kind,detail,app_state) VALUES(?,?,?,'background')",
                           arguments: [Double(callEnd) / 1000, ConversationHints.callEnd, id])
        }
        try lines(until: at(120))
        f.now = at(120) + 3_600_000; try builder.drain()
        let rows = try live(f)
        XCTAssertEqual(rows.count, 3, "Before, the call, after")
        XCTAssertEqual(rows.map { $0["state"] as String }, ["closed", "closed", "closed"])
        XCTAssertLessThanOrEqual(abs((rows[1]["start_time"] as Int64) - callStart), 15_000, "At the line boundary nearest the call's start")
        XCTAssertLessThanOrEqual(abs((rows[2]["start_time"] as Int64) - callEnd), 15_000, "At the line boundary nearest its end")
        XCTAssertEqual(try f.count("SELECT count(*) FROM job WHERE kind='extract'"), 3, "One extraction each")
    }

    func testCallDuringMeetingKeepsItsLaterCalendarEndBoundary() throws {
        let f = try QueueFixture()
        try calendar(f, [meeting("coffee", at(0), at(30))])
        try talk(f, at(0), at(30))
        try talk(f, at(30) + 45_000, at(40))
        try call(f, at(25), at(27))
        try f.builder.drain()
        XCTAssertEqual(try starts(f), [at(0), at(25), at(27), at(30) + 45_000],
                       "A call during the meeting must not swallow the chatter after the meeting")
    }

    func testUnknownTimeAudioCannotSettleEarlyFromCalendar() throws {
        let f = try QueueFixture(), builder = settling(f)
        try calendar(f, [meeting("coffee", at(0), at(30))])
        try talk(f, at(29.5), at(30))
        try f.write { db in
            try db.execute(sql: "INSERT INTO connection_event(time,kind,detail,app_state) VALUES(?,?,'','active')",
                           arguments: [Double(at(29.5)) / 1000, ConversationHints.unknownTime])
        }
        f.now = at(33.5)
        try builder.drain()
        XCTAssertNil(try live(f).first?["calendar_event_id"] as Int64?)
        XCTAssertEqual(try live(f).first?["state"] as String?, "open")
        XCTAssertEqual(try f.count("SELECT count(*) FROM job WHERE kind='extract'"), 0)
        f.now = at(41)
        try builder.drain()
        XCTAssertEqual(try live(f).first?["state"] as String?, "closed")
    }

    final class FakeCalendar: CalendarEventReading {
        var state: CalendarAccessState = .granted
        var events: [ConversationHints.CalendarRecord] = []
        var reads = 0
        func request() async -> Bool { state == .granted }
        func records(from: Date, to: Date) -> [ConversationHints.CalendarRecord] {
            reads += 1
            let lo = Int64(from.timeIntervalSince1970 * 1000), hi = Int64(to.timeIntervalSince1970 * 1000)
            return events.filter { $0.start < hi && $0.end > lo }
        }
    }

    func testOlderAudioArrivingWithinRefreshThrottleGetsCalendarBeforeDrain() throws {
        let f = try QueueFixture(), source = FakeCalendar()
        let sync = CalendarSync(source: source, preference: { true })
        let now = at(4 * 24 * 60)
        // CALE1: the first refresh after launch reads 30 days; the next one, past the 5 min
        // throttle, reads the usual 48 h. The meeting is added to the calendar after both.
        try sync.refresh(database: f.database, builder: f.builder, now: now)
        try sync.refresh(database: f.database, builder: f.builder, now: now + 360_000)
        source.events = [meeting("coffee", at(0), at(45))]
        try sync.refresh(database: f.database, builder: f.builder, now: now + 361_000)
        XCTAssertEqual(try f.count("SELECT count(*) FROM calendar_event"), 0, "Within the throttle, with no older audio")
        try meetingWithChatter(f)
        try sync.refresh(database: f.database, builder: f.builder, now: now + 362_000)
        try f.builder.drain()
        XCTAssertEqual(try starts(f), [at(-10), at(-1.5), at(45)])
        XCTAssertEqual(source.reads, 3)
    }

    /// CALE1 (Bugbot on #679): the first refresh after launch reads the last 30 days, so recaps
    /// older than 48 h get their meeting back after Use Calendar was off while the app was closed.
    func testFirstRefreshAfterLaunchRestoresOlderLinks() throws {
        let f = try QueueFixture(), source = FakeCalendar(), builder = settling(f)
        try meetingWithChatter(f)
        f.now = at(52) + 3_600_000
        try builder.drain()
        XCTAssertEqual(try f.count("SELECT count(*) FROM conversation WHERE calendar_event_id IS NOT NULL"), 0)
        source.events = [meeting("coffee", at(0), at(45))]
        let sync = CalendarSync(source: source, preference: { true })
        try sync.refresh(database: f.database, builder: builder, now: at(10 * 24 * 60))
        XCTAssertEqual(try f.count("SELECT count(*) FROM conversation WHERE calendar_event_id IS NOT NULL"), 1, "Ten days later, still linked again")
    }

    func testSwitchingCalendarOffRemovesHintsForDelayedAudioToo() throws {
        let f = try QueueFixture(), source = FakeCalendar()
        var enabled = true
        let sync = CalendarSync(source: source, preference: { enabled })
        var settle = ConversationRules.Settle.standard
        settle.aim = { .none }
        // Draft coverage has reached the audio, but not the quiet time needed to settle it.
        let builder = ConversationBuilder(store: f.store, coverage: { _ in self.at(52) },
            now: { f.now }, settings: { f.settings }, tuning: .init(brief: nil, settle: settle))
        source.events = [meeting("coffee", at(0), at(45))]
        try meetingWithChatter(f)
        let now = at(4 * 24 * 60)
        try sync.refresh(database: f.database, builder: builder, now: now)
        try builder.drain()
        XCTAssertEqual(try starts(f), [at(-10), at(-1.5), at(45)])
        XCTAssertTrue(try live(f).allSatisfy { ($0["state"] as String) == "open" })
        enabled = false
        try sync.refresh(database: f.database, builder: builder, now: now + 1_000)
        try builder.drain()
        XCTAssertEqual(try starts(f), [at(-10)], "Off removes the hints while delayed audio is still being processed")
        XCTAssertEqual(try f.count("SELECT count(*) FROM conversation WHERE calendar_event_id IS NOT NULL"), 0)
    }

    // BLZ2 #1: a failed write must not use up the 5-minute refresh throttle.
    func testFailedCalendarWriteKeepsTheRefreshDue() throws {
        let f = try QueueFixture(), source = FakeCalendar()
        let sync = CalendarSync(source: source, preference: { true })
        let now = at(4 * 24 * 60)
        source.events = [meeting("standup", now - 120 * m, now - 75 * m, title: "Standup")]
        try f.write { db in try db.execute(sql: "CREATE TRIGGER blz2_busy BEFORE INSERT ON calendar_event BEGIN SELECT RAISE(ABORT, 'database is busy'); END") }
        XCTAssertThrowsError(try sync.refresh(database: f.database, builder: f.builder, now: now))
        XCTAssertEqual(try f.count("SELECT count(*) FROM calendar_event"), 0)
        try f.write { db in try db.execute(sql: "DROP TRIGGER blz2_busy") }
        try sync.refresh(database: f.database, builder: f.builder, now: now + 1_000)
        XCTAssertEqual(source.reads, 2, "the next drain retries instead of waiting out the throttle")
        XCTAssertEqual(try f.count("SELECT count(*) FROM calendar_event"), 1)
        try sync.refresh(database: f.database, builder: f.builder, now: now + 2_000)
        XCTAssertEqual(source.reads, 2, "after a good write the throttle holds again")
    }

    // A conversation starting 15 minutes late still links to its calendar event.
    func testOwnerFifteenMinutesLateIsStillThatMeeting() throws {
        let f = try QueueFixture()
        try calendar(f, [meeting("coffee", at(0), at(45))])
        try talk(f, at(15), at(45), "Dana: the sketches are ready")
        try f.builder.drain()
        let rows = try live(f)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?["calendar_event_id"] as Int64?, try eventID(f, "coffee"))
    }

    func testOwnerFifteenMinutesLateToAHalfHourMeetingThatRanOverIsStillThatMeeting() throws {
        let f = try QueueFixture()
        try calendar(f, [meeting("sync", at(0), at(30), title: "Weekly sync")])
        try talk(f, at(15), at(40), "Dana: let's run a little long")
        try f.builder.drain()
        let rows = try live(f)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?["calendar_event_id"] as Int64?, try eventID(f, "sync"))
    }

    // MARK: - The copy and the migration

    func testCalendarCopyRoundTripsAndRefreshes() throws {
        let f = try QueueFixture()
        var record = meeting("coffee", at(0), at(45))
        record.notes = "Agenda: launch\nhttps://meet.example.com/abc-defg\n<https://zoom.example/j/1>\n" + String(repeating: "x", count: 600)
        try calendar(f, [record])
        let row = try XCTUnwrap(try f.rows("SELECT * FROM calendar_event").first)
        XCTAssertEqual(row["title"] as String, "Coffee with Dana")
        XCTAssertEqual(row["start_time"] as Int64, at(0))
        XCTAssertEqual(row["end_time"] as Int64, at(45))
        XCTAssertEqual(row["attendees"] as String, #"["Dana Ruiz"]"#)
        let notes: String = try XCTUnwrap(row["notes"])
        XCTAssertTrue(notes.hasPrefix("Agenda: launch\nxxx"), notes)
        XCTAssertFalse(notes.contains("http"))
        XCTAssertEqual(notes.count, 500)
        try f.write { db in XCTAssertFalse(try ConversationHints.storeCalendar(db, [record], from: at(-60), to: at(60)), "A no-op refresh writes nothing") }
        try talk(f, at(0), at(40))
        try f.builder.drain()
        XCTAssertEqual(try f.count("SELECT count(*) FROM conversation WHERE calendar_event_id IS NOT NULL"), 1)
        try f.write { db in XCTAssertTrue(try ConversationHints.storeCalendar(db, [], from: at(-60), to: at(60))) }
        XCTAssertEqual(try f.count("SELECT count(*) FROM calendar_event"), 0, "Deleted from the calendar: gone from the copy")
        XCTAssertEqual(try f.count("SELECT count(*) FROM conversation WHERE calendar_event_id IS NOT NULL"), 0, "Its link goes too")
    }

    func testMigrationRoundTripKeepsConversationsAndAddsTheCalendarColumns() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("calb1-\(UUID().uuidString).sqlite").path
        defer { for suffix in ["", "-wal", "-shm", "-journal"] { try? FileManager.default.removeItem(atPath: path + suffix) } }
        do {
            let before = try RecapDatabase(path: path, stopAfter: "np1-non-person-voices")
            try before.queue.write { db in
                XCTAssertFalse(try db.tableExists("calendar_event"))
                try db.execute(sql: "INSERT INTO conversation(start_time,end_time,day,state,transcript_rev) VALUES(1,2,'2026-11-13','closed',3)")
            }
            try before.queue.close()
        }
        let after = try RecapDatabase(path: path)
        try after.queue.write { db in
            let migrationTail = [
                "own-model-ask-exchanges",
                "own-model-run-provider",
                "ring-custody-recording-uid",
                "hosted-ask-exchanges",
                "pendant-rest-tail",
                "connector-recording-evidence",
                "server-first-recap-incomplete-repair",
                "ast1-person-assistant",
                "fn1-footnote-links",
                "scan1-rollup-touch",
                "first-recap-attempt-route",
                "server-first-recap-late-audio-repair",
                "gem1-google-runs",
                "server-first-recap-routine-window",
                "server-first-recap-seal-intent",
                "server-first-recap-batch-origin",
                "server-first-recap-batch",
                "server-first-recap-provider-refusal",
                "server-first-recap-cancellations",
                "server-first-recap-expiry-authentication",
                "server-first-recap-handoff",
                "fgt9-pin-backup-boundaries",
                "fgt8-recover-split-recaps",
                "fgt6-rematch-regrouped-recaps",
                "fgt5-recovery-gate",
                "fgt4-rehold-older-sweep-rewrites",
                "fgt1-hold-forget-sweep-rewrites",
                "audkeep1-audio-offload",
                "rel2-link-taps",
                "prf3-pet-suggestions",
                "tpl4-default-is-the-format",
                "tgrp1-topic-groups",
                "rout5-routine-filing",
                "rout4-routine-recap-model",
                "calu2-calendar-place-and-all-day",
                "pph1-person-photos",
                "imp1-owner-importance",
                "perf1-job-input-job-index",
                "org2-color-tags",
                "rule3-durable-defaults-marker",
                "rule2-backed-up-rules",
                "vf1-voice-fill",
                "lcl2-cloud-retry-after-offline",
                "srv4-hosted-upload-conflicts",
                "srv3-hosted-audio",
                "srv2-enrollment-forget",
                "srv1-server-processing",
                "rn1-recap-version-rename",
                "cor1-transcript-corrections",
                "spk5-speaker-hold-job-span",
                "ctf1-cloud-failure-detail",
                "spk4-diarization-failures-reset",
                "spk4-speaker-hold",
                "ce1-close-timing",
                "ce0-boundary-observation",
                "loc6-place-business-checked",
                "ctxi1-reminders-completion-synced",
                "siri273-ask-action-applied-at",
                "ctxi2-photos",
                "ctxi1-person-contact",
                "prf1-learning-jobs",
                "prf1-profiles",
                "ctx2-link-anchors",
                "rel1-related-links",
                "rv3-recap-version-regroup",
                "rv2-recap-version-snapshot-seq",
                "ppl4-owner-person-links",
                "gpt1-openai-runs",
                "map1-places",
                "rv1-recap-versions",
                "ask1-error-detail",
                "enr2-journal-voice-sample-deletes",
                "aiq1-day-recap-dirty",
                "aiq1-write-once",
                "aiq1-final-recaps",
                "aiq3-ask-edit-kinds",
                "tpl3-template-management",
                "nx6-grok-voice-assistant"
            ]
            let migrations = try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations ORDER BY rowid DESC")
            XCTAssertEqual(Array(migrations.prefix(migrationTail.count)), migrationTail)
            let row = try XCTUnwrap(try Row.fetchOne(db, sql: "SELECT * FROM conversation"))
            XCTAssertEqual(row["transcript_rev"] as Int64, 3)
            XCTAssertNil(row["calendar_event_id"] as Int64?)
            XCTAssertEqual(try db.columns(in: "calendar_event").map(\.name), ["id", "event_id", "occurrence", "title", "start_time", "end_time", "attendees", "notes", "unlinked", "location"])
            XCTAssertTrue(try db.tableExists("calendar_all_day"), "CALU2: the day's all-day entries")
            try ConversationHints.storeCalendar(db, [meeting("coffee", 1_000, 2_000)], from: 0, to: 10_000)
            let id = try XCTUnwrap(Int64.fetchOne(db, sql: "SELECT id FROM calendar_event"))
            try db.execute(sql: "UPDATE conversation SET calendar_event_id=?", arguments: [id])
            XCTAssertThrowsError(try db.execute(sql: "UPDATE calendar_event SET end_time=start_time"), "Events have a positive length")
            XCTAssertThrowsError(try db.execute(sql: "INSERT INTO calendar_event(event_id,occurrence,start_time,end_time) VALUES('coffee',1000,1,2)"), "One row per occurrence")
        }
        try after.queue.close()
        let reopened = try RecapDatabase(path: path)
        XCTAssertEqual(try reopened.queue.read { try Int64.fetchOne($0, sql: "SELECT calendar_event_id FROM conversation") }, try reopened.queue.read { try Int64.fetchOne($0, sql: "SELECT id FROM calendar_event") })
    }
}
