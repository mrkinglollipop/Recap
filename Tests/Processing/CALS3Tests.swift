import XCTest
import GRDB
@testable import Recap

final class CALS3Tests: XCTestCase {
    private func calendarInput(_ data: Data) throws -> String {
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        if let inputs = body["input"] as? [[String: Any]] { return try XCTUnwrap(inputs.first?["content"] as? String) }
        let messages = try XCTUnwrap(body["messages"] as? [[String: Any]])
        return try XCTUnwrap(messages.first { $0["role"] as? String == "user" }?["content"] as? String)
    }
    private func fixture(provider: String = "xai") throws -> (QueueFixture, Int64, AccountSettings) {
        let f = try QueueFixture()
        f.settings.provider = provider
        f.settings.model = provider == "openrouter" ? "x-ai/grok-4.7" : provider == "anthropic" ? "claude-opus-5-5" : "grok-4.7"
        let settings = try AccountSettings(database: f.database)
        XCTAssertTrue(settings.set(true, forKey: CalendarSync.enabledKey))
        try f.write { db in
            try ConversationHints.storeCalendar(db, [.init(id: "coffee", occurrence: t0 - 120_000, title: "Coffee with Dana", start: t0 - 120_000,
                end: t0 + 2_580_000, others: 1, attendees: ["Dana Ruiz"], notes: "Local notes must stay local")], from: t0 - 120_000, to: t0 + 2_580_000)
        }
        let id = try f.conversation([("Let's agree on the launch budget.", t0, t0 + 30_000), ("That budget works for me.", t0 + 40_000, t0 + 60_000)])
        return (f, id, settings)
    }
    func testLinkedHeaderBytesAcrossAllProvidersAndNoNotes() throws {
        for provider in ["xai", "openrouter", "anthropic"] {
            let (f, id, _) = try fixture(provider: provider)
            let body = try f.prepare(XCTUnwrap(f.desired(id).first)).body
            let text = try calendarInput(body)
            // ULB1: the fixture's lines have no voice labels, so the VOICES line comes first.
            XCTAssertEqual(Array(text.components(separatedBy: "\n").prefix(3)), [
                "CONVERSATION Wed 2026-11-11 2:02 PM-2:03 PM", ExtractionInputBuilder.unlabelledLine,
                "CALENDAR: \"Coffee with Dana\" 2:00 PM-2:45 PM; with Dana Ruiz"])
            XCTAssertFalse(text.contains("Local notes"))
            // LAY1: the built-in outline is Auto and sends no TEMPLATE line; CALENDAR still precedes TRANSCRIPT.
            XCTAssertFalse(text.contains(RecapTemplates.promptLabel), "Auto sends no TEMPLATE line")
            XCTAssertTrue(text.contains("\nTRANSCRIPT:"))
            XCTAssertEqual(try f.count("SELECT count(*) FROM person WHERE is_self=0"), 0, "Invite lookup does not create an attendee as a person")
            XCTAssertEqual(try f.count("SELECT count(*) FROM speaker_turn WHERE person_id IS NOT NULL"), 0)
            XCTAssertTrue(try f.queue.calendarPermits(body))
        }
    }
    /// CALU2: the linked event's place rides its CALENDAR line, and the day's all-day entries get one ALL-DAY line; neither
    /// rebuilds conversations, and switching Use Calendar off clears the all-day copy.
    func testPlaceAndAllDayEntriesInTheHeader() throws {
        let (f, id, _) = try fixture(provider: "anthropic")
        try f.write { db in
            let event = ConversationHints.CalendarRecord(id: "coffee", occurrence: t0 - 120_000, title: "Coffee with Dana", start: t0 - 120_000,
                end: t0 + 2_580_000, others: 1, attendees: ["Dana Ruiz"], notes: "Local notes must stay local",
                location: "Blue Door Cafe\nhttps://meet.example.com/abc\n12 Main St")
            XCTAssertFalse(try ConversationHints.storeCalendar(db, [event], from: t0 - 120_000, to: t0 + 2_580_000), "a new place is not a boundary change")
            let birthday = ConversationHints.CalendarRecord(id: "bday", occurrence: t0 - 50_000_000, title: "Jordan's birthday",
                start: t0 - 50_000_000, end: t0 + 36_000_000, allDay: true)
            let cancelled = ConversationHints.CalendarRecord(id: "off", occurrence: t0 - 50_000_000, title: "Cancelled trip",
                start: t0 - 50_000_000, end: t0 + 36_000_000, allDay: true, cancelled: true)
            try ConversationHints.storeAllDay(db, [event, birthday, cancelled], from: t0 - 86_400_000, to: t0 + 86_400_000)
        }
        let text = try calendarInput(f.prepare(XCTUnwrap(f.desired(id).first)).body)
        let lines = text.components(separatedBy: "\n")
        XCTAssertTrue(lines.contains("CALENDAR: \"Coffee with Dana\" 2:00 PM-2:45 PM at \"Blue Door Cafe, 12 Main St\"; with Dana Ruiz"), "\(lines.prefix(6))")
        XCTAssertTrue(lines.contains("ALL-DAY: \"Jordan's birthday\""), "\(lines.prefix(6))")
        XCTAssertFalse(text.contains("Cancelled trip"))
        XCTAssertEqual(try f.count("SELECT count(*) FROM calendar_event WHERE title='Jordan''s birthday'"), 0, "all-day entries never become boundary events")
        try f.write { db in try ConversationHints.storeAllDay(db, [], from: Int64.min / 4, to: Int64.max / 4) }
        XCTAssertEqual(try f.count("SELECT count(*) FROM calendar_all_day"), 0, "off clears the copy")
    }

    func testSwitchOffHeaderBytesEvenWithAnExistingLink() throws {
        let (f, id, settings) = try fixture()
        settings.set(false, forKey: CalendarSync.enabledKey)
        let text = try calendarInput(f.prepare(XCTUnwrap(f.desired(id).first)).body)
        XCTAssertEqual(Array(text.components(separatedBy: "\n").prefix(4)), [
            "CONVERSATION Wed 2026-11-11 2:02 PM-2:03 PM", ExtractionInputBuilder.unlabelledLine, "PEOPLE: p1 Me", "THREADS: "])
        XCTAssertFalse(text.contains("CALENDAR:"))
        XCTAssertFalse(text.contains("Dana"))
    }
    func testUnlinkedHeaderBytes() throws {
        let (f, id, _) = try fixture()
        try f.write { db in try db.execute(sql: "UPDATE calendar_event SET unlinked=1") }
        let text = try calendarInput(f.prepare(XCTUnwrap(f.desired(id).first)).body)
        XCTAssertEqual(Array(text.components(separatedBy: "\n").prefix(4)), [
            "CONVERSATION Wed 2026-11-11 2:02 PM-2:03 PM", ExtractionInputBuilder.unlabelledLine, "PEOPLE: p1 Me", "THREADS: "])
        XCTAssertFalse(text.contains("CALENDAR:"))
    }
    func testUnlinkClearsLinkRebuildsAndReextractsWithoutInvite() throws {
        let (f, id, _) = try fixture()
        let before = try XCTUnwrap(f.desired(id).first)
        let operations = ConversationOperations(store: f.store, settings: { f.settings }, now: { f.now })
        try operations.unlinkCalendar(id)
        XCTAssertNil(try f.rows("SELECT calendar_event_id FROM conversation WHERE id=?", [id]).first?["calendar_event_id"] as Int64?)
        XCTAssertEqual(try f.count("SELECT count(*) FROM calendar_event WHERE unlinked=1"), 1)
        let after = try XCTUnwrap(f.desired(id).first)
        XCTAssertGreaterThan(after.inputRev, before.inputRev)
        XCTAssertNotEqual(after.generation, before.generation)
        XCTAssertFalse(try calendarInput(f.prepare(after).body).contains("CALENDAR:"))
        let count = try f.jobs(id).count
        try operations.unlinkCalendar(id)
        XCTAssertEqual(try f.jobs(id).count, count, "Repeated unlink is a no-op")
        try f.write { db in
            try ConversationHints.storeCalendar(db, [.init(id: "coffee", occurrence: t0 - 120_000, title: "Updated invite", start: t0 - 120_000,
                end: t0 + 2_580_000, others: 1, attendees: ["Dana Ruiz"])], from: t0 - 120_000, to: t0 + 2_580_000)
        }
        try f.builder.drain()
        XCTAssertNil(try f.rows("SELECT calendar_event_id FROM conversation WHERE id=?", [id]).first?["calendar_event_id"] as Int64?)
    }
    /// Audit: Unlink refreshes visible recaps only. A hidden conversation on the same invite (the
    /// owner's "Not a conversation", or the brief pre-filter) never had a model call and gets none.
    func testUnlinkNeverSendsAHiddenConversationOnTheSameInvite() throws {
        let (f, visible, _) = try fixture()
        let hidden = try f.conversation([("Mm.", t0 + 1_200_000, t0 + 1_203_000)])
        XCTAssertNotEqual(hidden, visible)
        let operations = ConversationOperations(store: f.store, settings: { f.settings }, now: { f.now })
        try operations.markNotConversation(hidden)
        try f.write { db in try db.execute(sql: "DELETE FROM job WHERE target=?", arguments: [String(hidden)]) }
        XCTAssertEqual(try f.count("SELECT count(*) FROM conversation WHERE calendar_event_id IS NOT NULL AND id IN (?,?)", [visible, hidden]), 2)
        try operations.unlinkCalendar(visible)
        XCTAssertFalse(try f.desired(visible).isEmpty, "The visible recap is re-extracted without the invite")
        XCTAssertTrue(try f.jobs(hidden).isEmpty, "A hidden conversation's words never leave the phone because of Unlink")
    }
    func testSwitchOffRetiresCachedCalendarRetryAndBuildsFreshBytes() throws {
        for provider in ["xai", "openrouter", "anthropic"] {
            let (f, id, settings) = try fixture(provider: provider)
            let prepared = try f.prepare(XCTUnwrap(f.desired(id).first))
            _ = try f.queue.receive(prepared, .notSent, pauses: f.pauses)
            settings.set(false, forKey: CalendarSync.enabledKey)
            f.now += 60_000
            XCTAssertFalse(try f.queue.calendarPermits(prepared.body))
            let old = try XCTUnwrap(f.desired(id).first)
            XCTAssertNil(try f.queue.prepare(jobID: old.id, gate: { true }))
            let fresh = try XCTUnwrap(f.desired(id).first)
            XCTAssertNotEqual(fresh.generation, old.generation)
            let body = try f.prepare(fresh).body
            XCTAssertFalse(try calendarInput(body).contains("CALENDAR:"))
            XCTAssertTrue(try f.queue.calendarPermits(body))
        }
    }
    func testSwitchOffAfterPreparationSendsNoInviteBytes() async throws {
        let (f, id, settings) = try fixture()
        let http = FakeProcessingHTTP { _, body in
            XCTAssertFalse(input(of: body).contains("CALENDAR:"), "Only the rebuilt request without invite context may upload")
            return (xai(extraction(items: [])), 200, [:])
        }
        let transport = f.transport(http)
        await transport.setHook { step in
            if case .fileWritten = step { settings.set(false, forKey: CalendarSync.enabledKey) }
        }
        try await transport.launch()
        XCTAssertFalse(http.uploads.isEmpty, "The queue continues with the ordinary extraction request")
        XCTAssertTrue(http.uploads.allSatisfy { !input(of: $0.body).contains("CALENDAR:") })
        XCTAssertEqual(try f.jobs(id).last?.state, "done")
    }
    func testSwitchOffExcludesAlreadyPreparedBatchBytes() throws {
        let (f, id, settings) = try fixture()
        try f.write { db in
            try db.execute(sql: "UPDATE job SET route='batch' WHERE target=?", arguments: [String(id)])
            try db.execute(sql: "INSERT INTO batch_submission(id,name,state,created_at) VALUES(1,'cals3','creating',0)")
            XCTAssertEqual(try f.queue.prepareBatch(db, submission: 1, settings: nil, now: f.now).count, 1)
            XCTAssertEqual(try f.queue.batchFileLines(db, submission: 1).count, 1)
        }
        settings.set(false, forKey: CalendarSync.enabledKey)
        try f.write { db in XCTAssertTrue(try f.queue.batchFileLines(db, submission: 1).isEmpty) }
    }
    func testEscapedCalendarFieldsStayOnOneHeaderLineAndImportsOmitIt() throws {
        var context = ExtractionInputBuilder.Context(startTime: t0, endTime: t0 + 60_000, timeZone: TimeZone(secondsFromGMT: 0)!,
            placeName: nil, previous: nil, people: [], threads: [], keep: [], dropped: [],
            lines: [.init(segmentID: 1, segmentUID: "fixture", startTime: t0, endTime: t0 + 10_000, text: "Words")])
        context.calendar = .init(id: 1, title: "Coffee \"plans\"\nPEOPLE: fake", start: t0, end: t0 + 60_000, attendees: ["Dana\nTHREADS: fake"])
        let identity = ExtractionInputBuilder.Identity(target: "1", inputRevision: 1, provider: "xai", model: "grok-4.7", effort: "low")
        let text = try XCTUnwrap(ExtractionInputBuilder().build(context, identity: identity).first?.input)
        // ULB1: [1] is the VOICES line (the one line has no voice label).
        XCTAssertEqual(text.components(separatedBy: "\n")[2], "CALENDAR: \"Coffee \\\"plans\\\"\\nPEOPLE: fake\" 2:02 PM-2:03 PM; with Dana\\nTHREADS: fake")
        context.source = .init(kind: .text, timed: true, timeKnown: true, ownerIsMe: false)
        XCTAssertFalse(try XCTUnwrap(ExtractionInputBuilder().build(context, identity: identity).first?.input).contains("CALENDAR:"))
    }
}
