import XCTest
import SwiftUI
import GRDB
@testable import Recap

/// P17: the day page's content, its moment playback, the model that keeps both fresh, and the
/// heading rule on Home. Real storage, builder, forget and `RollupStore`; the only fakes are the
/// clock, the notification centre and the playback seam (it stands for the audio engine).
@MainActor
private final class FakePlayback: DayMomentPlayback {
    struct Call: Equatable { let segment: Int64; let start: Int64; let end: Int64 }
    /// Every request the engine received (it starts preparing audio for each).
    var calls: [Call] = []
    /// The requests whose sound started: preparation finished and the start gate said yes, as in `TranscriptPlayback`.
    var started: [Call] = []
    var stops = 0
    /// The `offset` of each request, in call order.
    var offsets: [TimeInterval] = []
    /// One closure per `play`, in call order, standing for audio preparation; a missing one returns at once.
    var behaviors: [() async throws -> Void] = []
    func stop() { stops += 1 }
    var pauses = 0, resumes = 0
    /// What `resume()` answers (the engine's Forget and foreground checks).
    var resumeAllowed = true
    /// The latest request's finish signal; a test fires it to stand for the audio reaching its end.
    var finish: (@MainActor () -> Void)?
    func pause() { pauses += 1 }
    func resume() -> Bool { resumes += 1; return resumeAllowed }
    func play(segment: Int64, start: Int64, end: Int64, offset: TimeInterval, rate: Float, gate: (@MainActor () async -> Bool)?, onFinish: (@MainActor () -> Void)?) async throws {
        finish = onFinish
        try await play(segment: segment, start: start, end: end, offset: offset, rate: rate, gate: gate)
    }
    func play(segment: Int64, start: Int64, end: Int64, offset: TimeInterval, rate: Float, gate: (@MainActor () async -> Bool)?) async throws {
        let call = Call(segment: segment, start: start, end: end)
        calls.append(call)
        offsets.append(offset)
        let behavior = behaviors.isEmpty ? nil : behaviors.removeFirst()
        try await behavior?()
        if let gate, !(await gate()) { throw CancellationError() }
        started.append(call)
    }
}
/// The open page's poll, one tick at a time: the poll calls `wait()`, the test calls `fire()` to let one tick run and
/// `arrival(n)` to wait until the poll has asked for its n-th wait (so tick n-1's body has finished).
@MainActor
private final class PollTicks {
    private var waiting: CheckedContinuation<Void, Error>?
    private var arrivals = 0
    private var watchers: [(Int, CheckedContinuation<Void, Never>)] = []
    func wait() async throws {
        arrivals += 1
        let ready = watchers.filter { $0.0 <= arrivals }
        watchers.removeAll { $0.0 <= arrivals }
        for (_, watcher) in ready { watcher.resume() }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in waiting = continuation }
        } onCancel: {
            Task { @MainActor in self.cancel() }
        }
        try Task.checkCancellation()
    }
    func fire() { let continuation = waiting; waiting = nil; continuation?.resume() }
    func arrival(_ count: Int) async {
        guard arrivals < count else { return }
        await withCheckedContinuation { watchers.append((count, $0)) }
    }
    private func cancel() { let continuation = waiting; waiting = nil; continuation?.resume(throwing: CancellationError()) }
}

@MainActor
private final class Gate {
    private var continuation: CheckedContinuation<Void, Error>?
    private(set) var waiting = false
    func wait() async throws { waiting = true; try await withCheckedThrowingContinuation { continuation = $0 } }
    func fail(_ error: Error) { continuation?.resume(throwing: error); continuation = nil; waiting = false }
    func open() { continuation?.resume(); continuation = nil; waiting = false }
}
private final class DayPageFlag { var value = true }
private struct Boom: LocalizedError { var errorDescription: String? { "boom" } }

private let en = Locale(identifier: "en_US")
private let dayKey = "2026-11-11"
private let noon = Date(timeIntervalSince1970: Double(t0) / 1000)   // 2026-11-11 14:02 UTC

private func dayBody(_ sections: [(String, [(String, [String])])]) -> String { dayBody("A day of deck work.", sections) }
private func dayBody(_ paragraph: String, _ sections: [(String, [(String, [String])])]) -> String {
    let object: [String: Any] = ["paragraph": paragraph,
                                 "sections": sections.map { ["title": $0.0, "lines": $0.1.map { ["text": $0.0, "items": $0.1] }] }]
    return String(decoding: try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
}

@MainActor
final class DayPageTests: ForgetTestCase {
    /// A conversation with items: "A" cites c2; "B" cites c2 then c1 (its sources are inserted later-first).
    private func fixture() throws -> (f: ForgetFixture, a: String, b: String, conversation: Int64) {
        let f = try ForgetFixture()
        let conversation = try f.conversation([("we need new footings", at(0), at(5)), ("I will send the photos", at(10), at(15))])
        try f.extract(conversation, extraction(items: [XItem(text: "Item A", chunks: ["c2"]), XItem(text: "Item B", chunks: ["c2", "c1"])]))
        func ref(_ text: String) throws -> String { "i\(try XCTUnwrap(try f.value("SELECT id FROM item WHERE text=?", [text]) as Int64?))" }
        return (f, try ref("Item A"), try ref("Item B"), conversation)
    }
    /// A stored day rollup whose job recorded what a real day job records in `job_input`: every conversation
    /// span and every item source span of the day (the play buttons check cited items against them). Its job is
    /// queued just after the fixture's clock, where every extraction so far applied, as the scheduler queues a
    /// day after its extractions. Returns that queue time.
    @discardableResult
    private func store(_ f: ForgetFixture, _ body: String, day: String = dayKey) throws -> Int64 {
        let spans = try f.rows("""
            SELECT start_time,end_time FROM item_source UNION SELECT start_time,end_time FROM conversation WHERE day=?
            """, [day]).map { ($0["start_time"] as Int64, $0["end_time"] as Int64) }
        let (job, run) = try f.insertRun(kind: "day", target: day, spans: spans)
        let queued = f.now + 1
        try f.write { try $0.execute(sql: "UPDATE job SET created_at=? WHERE id=?", arguments: [queued, job]) }
        try f.insertSummary(scope: "day", key: day, body: body, run: try XCTUnwrap(run))
        return queued
    }
    /// A run row as extraction writes one, finishing at `finished`.
    private func extractRun(_ f: ForgetFixture, target: Int64, finished: Int64, origin: String = "cloud") throws -> Int64 {
        var id: Int64 = 0
        try f.write { db in
            try db.execute(sql: """
                INSERT INTO run(job_id,kind,target,input_rev,provider,model,prompt_version,schema_version,effort,origin,via_batch,applied,finished_at)
                VALUES(NULL,?,?,1,?,?,1,1,'low',?,0,1,?)
                """, arguments: [origin == "journal" ? "journal_replay" : "extract", String(target), origin == "journal" ? "journal" : "xai",
                                 origin == "journal" ? "journal" : "grok-4.7", origin, finished])
            id = db.lastInsertedRowID
        }
        return id
    }
    /// Deletes item `id` and puts a new row on the same id (ids are not AUTOINCREMENT), in `conversation`, made by `run`.
    private func reuse(_ f: ForgetFixture, id: Int64, in conversation: Int64, run: Int64, source: (Int64, Int64)) throws {
        try f.write { db in
            try db.execute(sql: "DELETE FROM item WHERE id=?", arguments: [id])
            try db.execute(sql: "INSERT INTO item(id,uid,conversation_id,run_id,kind,text,confidence) VALUES(?,?,?,?,'fact','other words','high')",
                           arguments: [id, UUID().uuidString, conversation, run])
            try db.execute(sql: "INSERT INTO item_source(item_id,segment_id,start_time,end_time,quote) VALUES(?,1,?,?,'q')",
                           arguments: [id, source.0, source.1])
        }
    }
    private func page(_ f: ForgetFixture, day: String = dayKey, now: Date = noon) throws -> DayPageContent {
        try DayModel.loadPage(store: f.store, day: day, now: now, locale: en)
    }

    // MARK: Content

    /// Catches a page that shows something before the first rollup, or a header whose counts differ from the line's.
    func testBeforeTheFirstRollupThePageHasTheHeaderAndNoParagraph() throws {
        let (f, _, _, _) = try fixture()
        let content = try page(f)
        XCTAssertEqual(content.title, "Today")
        XCTAssertEqual(content.meta, "Wed, Nov 11 · " + (try DayLine.counts(store: f.store, day: dayKey)).text)
        XCTAssertEqual(content.meta, "Wed, Nov 11 · 1 conversation · 0\u{00A0}min")
        XCTAssertNil(content.paragraph, "the view shows \"Not written yet\" for a nil paragraph")
        XCTAssertEqual(content.sections, [])
    }

    /// Catches reordered or dropped sections and lines, and a header whose counts are not `DayLine`'s.
    func testStoredBodyShowsParagraphSectionsAndLinesInOrder() throws {
        let (f, a, b, _) = try fixture()
        try store(f, dayBody("The paragraph.", [("Deck", [("First line", [a]), ("Second line", [b])]), ("Club", [("Third line", [a, b])])]))
        let content = try page(f)
        XCTAssertEqual(content.paragraph, "The paragraph.")
        XCTAssertEqual(content.sections.map(\.title), ["Deck", "Club"])
        XCTAssertEqual(content.sections.map { $0.lines.map(\.text) }, [["First line", "Second line"], ["Third line"]])
        XCTAssertTrue(content.meta.hasSuffix(try DayLine.counts(store: f.store, day: dayKey).text))
    }

    /// TTR1: catches a Things to Remember line with nothing to play, one the owner removed coming back on a refresh,
    /// a missing time in its detail, and a day stored before schema v2 failing to read.
    /// Commitments on Today: lists what the owner owes or is owed, said today or due today or tomorrow, with who.
    /// Other people's chores, dropped items and other days stay out, and Coming up does not repeat commitments.
    func testCommitmentsShowOnTodayOnlyWithWhoAskedAndWhen() throws {
        let f = try ForgetFixture()
        let conversation = try f.conversation([("I will print the worksheets", at(0), at(5)), ("Dana will bring the cake", at(10), at(15))])
        try f.extract(conversation, extraction(people: [("np1", "Dana")],
                                               items: [XItem(kind: "promise", text: "Print the worksheets", chunks: ["c1"]),
                                                       XItem(kind: "promise", text: "Bring the cake", chunks: ["c2"], person: "np1"),
                                                       XItem(kind: "promise", text: "Call the vet", chunks: ["c2"]),
                                                       XItem(kind: "promise", text: "Take the bins out", chunks: ["c2"]),
                                                       XItem(kind: "promise", text: "Someone else's chore", chunks: ["c2"]),
                                                       XItem(kind: "promise", text: "Dropped one", chunks: ["c2"]),
                                                       XItem(text: "A fact with no date", chunks: ["c1"])]))
        let today = DayLine.dayKey(for: noon, timeZone: .current)
        let tomorrow = DayLine.dayKey(daysBefore: -1, of: noon, timeZone: .current)
        let later = DayLine.dayKey(daysBefore: -3, of: noon, timeZone: .current)
        try f.write { db in
            try db.execute(sql: "UPDATE item SET due_date=?, direction='i_owe' WHERE text='Print the worksheets'", arguments: [tomorrow])
            try db.execute(sql: "UPDATE item SET due_date=? WHERE text='Bring the cake'", arguments: [today])
            try db.execute(sql: "UPDATE item SET due_date=?, direction='i_owe' WHERE text='Call the vet'", arguments: [later])
            try db.execute(sql: "UPDATE item SET direction='i_owe' WHERE text='Take the bins out'")
            try db.execute(sql: "UPDATE item SET direction='none' WHERE text='Someone else''s chore'")
            try db.execute(sql: "UPDATE item SET due_date=?, owner_state='dropped' WHERE text='Dropped one'", arguments: [today])
        }
        let content = try page(f, day: today)
        XCTAssertEqual(content.commitments.map(\.line.text), ["Bring the cake", "Take the bins out", "Print the worksheets", "Call the vet"],
                       "due today, then undated, then later dates soonest first")
        XCTAssertEqual(content.commitments.map(\.person), ["Dana said they would · today", "You said you would",
                                                           "You said you would · tomorrow", "You said you would · " + weekday(later)])
        XCTAssertEqual(content.comingUp, [], "Coming up is the calendar only")
        XCTAssertTrue(content.commitments.allSatisfy { if case .commitment? = $0.line.cited?.proof { return true }; return false })
        XCTAssertEqual(try page(f, day: tomorrow).commitments, [], "today's page only")
        // An undated one stays through the day after it was said, then goes; a dated one stays through its day.
        let dayAfter = Date(timeIntervalSince1970: Double(t0) / 1000 + 86_400)
        XCTAssertEqual(try page(f, day: tomorrow, now: dayAfter).commitments.map(\.line.text),
                       ["Print the worksheets", "Take the bins out", "Call the vet"])
        let twoDaysOn = Date(timeIntervalSince1970: Double(t0) / 1000 + 2 * 86_400)
        let third = DayLine.dayKey(for: twoDaysOn, timeZone: .current)
        XCTAssertEqual(try page(f, day: third, now: twoDaysOn).commitments.map(\.line.text), ["Call the vet"],
                       "said two days ago: only a date still ahead keeps it")
        // Done hides it from Today on every refresh; its recap keeps it.
        let uid = try XCTUnwrap(content.commitments.first?.line.cited?.uid)
        try f.write { try DayRemember.remove(uid, db: $0) }
        XCTAssertFalse(try page(f, day: today).commitments.map(\.line.text).contains("Bring the cake"))
        XCTAssertEqual(try f.value("SELECT COUNT(*) FROM item WHERE text='Bring the cake'") as Int?, 1)
    }

    private func weekday(_ day: String) -> String {
        let formatter = DateFormatter()
        formatter.locale = en; formatter.timeZone = .current
        formatter.setLocalizedDateFormatFromTemplate("EEE")
        return formatter.string(from: Date(timeIntervalSince1970: Double(try! XCTUnwrap(DayLine.dayBounds(day, timeZone: .current)).lowerBound) / 1000))
    }

    /// CALU1: with Use Calendar on, Coming up leads each day with its calendar events (all-day first, then by start), then
    /// that day's commitments; a finished or untitled event stays out, an event under way says until when, and an event
    /// line offers no play chip or Remove.
    func testComingUpLeadsEachDayWithItsCalendarEvents() {
        let utc = TimeZone(secondsFromGMT: 0)!
        let start = Date(timeIntervalSince1970: 1794960000) // 2026-11-18 00:00 UTC
        func at(_ hours: Double) -> Date { start.addingTimeInterval(hours * 3600) }
        let now = at(8.5)
        let today = DayLine.dayKey(for: now, timeZone: utc)
        let tomorrow = DayLine.dayKey(daysBefore: -1, of: now, timeZone: utc)
        let said = [DayComingUp.Said(text: "Bring the cake", due: today, direction: "they_owe", owner: "Dana", saidAt: Int64(at(-20).timeIntervalSince1970 * 1000), itemID: 1, uid: "u1"),
                    DayComingUp.Said(text: "Print the worksheets", due: tomorrow, direction: "i_owe", owner: nil, saidAt: Int64(at(-20).timeIntervalSince1970 * 1000), itemID: 2, uid: "u2")]
        let events = [DayComingUp.Event(title: "Pottery class", start: at(34), end: at(35.25), allDay: false),
                      DayComingUp.Event(title: "Design review", start: at(14), end: at(15), allDay: false),
                      DayComingUp.Event(title: "Standup", start: at(8), end: at(9), allDay: false),
                      DayComingUp.Event(title: "Done already", start: at(6), end: at(7), allDay: false),
                      DayComingUp.Event(title: "  ", start: at(12), end: at(13), allDay: false),
                      DayComingUp.Event(title: "Jordan's birthday", start: at(24), end: at(48), allDay: true)]
        let lines = DayComingUp.lines(said, events: events, today: today, now: now, timeZone: utc, locale: en)
        // The formatter puts a narrow no-break space before AM/PM.
        func plain(_ text: String?) -> String? { text?.replacingOccurrences(of: "\u{202F}", with: " ") }
        XCTAssertEqual(lines.map(\.line.text), ["Standup", "Design review", "Bring the cake", "Jordan's birthday", "Pottery class", "Print the worksheets"])
        XCTAssertEqual(plain(lines[0].person), "Today · Until 9:00 AM")
        XCTAssertEqual(plain(lines[1].person), "Today · 2:00 PM")
        XCTAssertEqual(plain(lines[3].person), "Tomorrow · All day")
        XCTAssertEqual(plain(lines[4].person), "Tomorrow · 10:00 AM")
        XCTAssertTrue(try XCTUnwrap(lines[2].person).hasPrefix("Today · Dana said this"))
        XCTAssertNil(lines[0].line.cited, "an event offers no Remove")
        XCTAssertEqual(DayComingUp.lines(said, today: today, now: now, timeZone: utc, locale: en).map(\.line.text), ["Bring the cake", "Print the worksheets"],
                       "no calendar: commitments only, as before")
    }

    func testComingUpShowsABirthdayOnTwoCalendarsOnce() {
        // When two calendars show the same birthday, keep the longer title.
        let utc = TimeZone(secondsFromGMT: 0)!
        let start = Date(timeIntervalSince1970: 1794960000) // 2026-11-18 00:00 UTC
        func at(_ hours: Double) -> Date { start.addingTimeInterval(hours * 3600) }
        let now = at(8.5)
        let events = [DayComingUp.Event(title: "Ana Ruiz's birthday", start: at(24), end: at(48), allDay: true),
                      DayComingUp.Event(title: "Ana Ruiz\u{2019}s 48th Birthday", start: at(24), end: at(48), allDay: true),
                      DayComingUp.Event(title: "Ana Ruiz's birthday", start: at(0), end: at(24), allDay: true),
                      DayComingUp.Event(title: "Black Friday", start: at(0), end: at(24), allDay: true),
                      DayComingUp.Event(title: "Lunch", start: at(12), end: at(13), allDay: false),
                      DayComingUp.Event(title: "Lunch", start: at(13), end: at(14), allDay: false)]
        let lines = DayComingUp.lines([], events: events, today: DayLine.dayKey(for: now, timeZone: utc), now: now, timeZone: utc, locale: en)
        XCTAssertEqual(lines.map(\.line.text), ["Ana Ruiz's birthday", "Black Friday", "Lunch", "Lunch", "Ana Ruiz\u{2019}s 48th Birthday"],
                       "same entry on another day, or the same title at another time, stays")
    }

    func testThingsToRememberShowsOnlyPlayableLinesTheOwnerKept() throws {
        let (f, a, b, _) = try fixture()
        let object: [String: Any] = ["paragraph": "The paragraph.", "sections": [] as [Any],
                                     "remember": [["text": "Crew parks on the street.", "items": [a]],
                                                  ["text": "Nothing behind this one.", "items": ["i999999"]],
                                                  ["text": "Pickup is at the side door.", "items": [b]]]]
        try store(f, String(decoding: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self))
        // Today's glance: only weighty lines stay in Things to Remember; the owner confirmed these.
        try f.write { try $0.execute(sql: "UPDATE item SET owner_state='confirmed'") }
        let content = try page(f)
        // In the order they were said (B12): B's moment (c1) comes before A's (c2).
        XCTAssertEqual(content.remember.map(\.line.text), ["Pickup is at the side door.", "Crew parks on the street."])
        XCTAssertTrue(content.remember.allSatisfy { $0.line.moment != nil && $0.line.cited != nil })
        XCTAssertTrue(content.remember.allSatisfy { $0.detail.range(of: #"\d:\d\d"#, options: .regularExpression) != nil }, "\(content.remember)")
        let removed = try XCTUnwrap(content.remember.first { $0.line.text == "Crew parks on the street." }?.line.cited?.uid)
        try f.write { try DayRemember.remove(removed, db: $0) }
        XCTAssertEqual(try page(f).remember.map(\.line.text), ["Pickup is at the side door."], "a removed item stays out")
        XCTAssertEqual(try page(f).sections, [], "removing never touches the rest of the page")
        XCTAssertTrue(RecapMarkdown.day(try page(f)).contains("## Things to Remember\n\n- Pickup is at the side door."))
        // A body written before v2 has no "remember" and still reads.
        try store(f, dayBody("Older.", [("Deck", [("First line", [a])])]))
        let older = try page(f)
        XCTAssertEqual(older.paragraph, "Older.")
        XCTAssertEqual(older.remember, [])
    }

    /// B12: the day prompt gives Things to Remember no ranking, so the page lists them in the order they were said
    /// (the times on their chips), whatever order the model returned them in.
    func testThingsToRememberAreInTheOrderTheyWereSaid() throws {
        let (f, a, b, _) = try fixture()
        let object: [String: Any] = ["paragraph": "The paragraph.", "sections": [] as [Any],
                                     // B's first source (c1) was said before A's (c2).
                                     "remember": [["text": "Said second.", "items": [a]], ["text": "Said first.", "items": [b]]]]
        try store(f, String(decoding: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self))
        try f.write { try $0.execute(sql: "UPDATE item SET owner_state='confirmed'") }
        let remember = try page(f).remember
        XCTAssertEqual(remember.count, 2)
        let starts = remember.compactMap { $0.line.moment?.startTime }
        XCTAssertEqual(starts, starts.sorted(), "earliest first: \(remember)")
        XCTAssertEqual(remember.map(\.line.text), ["Said first.", "Said second."])
    }

    /// Catches the title following the device calendar: the store's zone decides "Today" and "Yesterday".
    func testTitleComparesDayKeysInTheStoresZone() throws {
        let (f, _, _, _) = try fixture()
        XCTAssertEqual(try page(f, day: "2026-11-10").title, "Yesterday")
        var utc = Calendar(identifier: .gregorian); utc.timeZone = TimeZone(secondsFromGMT: 0)!
        let older = try XCTUnwrap(RollupScopes.date("2026-11-09", timeZone: utc.timeZone))
        let content = try page(f, day: "2026-11-09")
        XCTAssertEqual(content.title, ConversationGrouping.dayHeading(older, now: noon, calendar: utc))
        XCTAssertNotEqual(content.title, "Today"); XCTAssertNotEqual(content.title, "Yesterday")
        XCTAssertEqual(content.meta, "Mon, Nov 9", "no conversation: the date alone")
        // 23:45 UTC is already Nov 12 at UTC+14, where Nov 11 is "Yesterday".
        let late = Date(timeIntervalSince1970: Double(at(34_980)) / 1000)
        let counts = DayLine.Counts(conversations: 0, minutes: 0, places: 0)
        let east = TimeZone(secondsFromGMT: 14 * 3600)!
        XCTAssertEqual(DayPageContent.make(day: dayKey, counts: counts, rollup: nil, now: late, timeZone: .gmt, locale: en).title, "Today")
        XCTAssertEqual(DayPageContent.make(day: dayKey, counts: counts, rollup: nil, now: late, timeZone: east, locale: en).title, "Yesterday")
    }

    /// Catches a task-list section (even a stored one) reaching the page. TPL-A: a Follow-ups
    /// section narrates what someone said they would do and is shown; a to-do list is not.
    func testAFollowUpsSectionInTheStoredBodyIsNotShown() throws {
        let (f, a, _, _) = try fixture()
        try store(f, dayBody([("Action items", [("Call Dan", [a])]), ("Follow-ups", [("Dan said he would call", [a])]), ("Deck", [("Footings", [a])])]))
        XCTAssertEqual(try page(f).sections.map(\.title), ["Follow-ups", "Deck"])
    }

    /// TRV1: a day reached only by a hidden reminder never gets a rollup, so it must not say when its summary is written;
    /// a day with conversations still waiting for its rollup does.
    func testAReminderOnlyDayIsNotWrittenYetOnlyWhenConversationsAreWaiting() {
        let line = DayPageContent.Line(text: "Pickup is at the side door.", moment: nil)
        let remembered = [DayPageContent.Remembered(line: line, detail: "3:54 PM")]
        var page = DayPageContent(title: "Today", meta: "", paragraph: nil, sections: [], remember: remembered, hasConversations: false)
        XCTAssertFalse(DayPageElement.elements(page).contains(.pending))
        XCTAssertTrue(DayPageElement.remembersAfterHeader(page), "the reminders still get their section")
        page = DayPageContent(title: "Today", meta: "", paragraph: nil, sections: [], remember: remembered, hasConversations: true)
        XCTAssertTrue(DayPageElement.elements(page).contains(.pending))
        XCTAssertFalse(DayPageElement.remembersAfterHeader(page), "under the day sentence instead")
        page = DayPageContent(title: "Today", meta: "", paragraph: nil, sections: [], remember: [], hasConversations: false)
        XCTAssertTrue(DayPageElement.elements(page).contains(.pending))
        // TRV2: a day whose only content is "Also noted" is the same.
        page = DayPageContent(title: "Today", meta: "", paragraph: nil, sections: [], remember: [], alsoNoted: remembered, hasConversations: false)
        XCTAssertFalse(DayPageElement.elements(page).contains(.pending))
        XCTAssertTrue(DayPageElement.remembersAfterHeader(page))
    }

    /// Catches unrelated fields reaching the page (GAP1 removed the mic-asleep list). The header's own date and SQL counts
    /// (the stat line) are the only counts it carries, and a remembered line's person is the "who" of its detail.
    func testThePageValueHasNoFollowUpsCountsOrStatusField() {
        func names(_ value: Any) -> [String] { Mirror(reflecting: value).children.compactMap(\.label) }
        let line = DayPageContent.Line(text: "t", moment: nil)
        let section = DayPageContent.Section(title: "s", lines: [line])
        XCTAssertEqual(names(DayPageContent(title: "", meta: "", paragraph: nil, sections: [section])),
                       ["title", "meta", "paragraph", "sections", "remember", "alsoNoted", "comingUp", "commitments", "hasConversations", "date", "counts"])
        XCTAssertEqual(names(DayLine.Counts(conversations: 1, minutes: 1, places: 1)), ["conversations", "minutes", "places"])
        // BYS1 (#672): `lastTalk` is the "Before you see them" line under a Coming up event, from a stored conversation.
        XCTAssertEqual(names(DayPageContent.Remembered(line: line, detail: "")), ["line", "detail", "person", "lastTalk"])
        XCTAssertEqual(names(section), ["title", "lines"])
        XCTAssertEqual(names(line), ["text", "moment", "cited"])
        XCTAssertEqual(names(DayPageContent.Cited(itemID: 1, uid: "u", day: dayKey, rollupRunID: 1)), ["itemID", "uid", "day", "rollupRunID", "proof"])
    }

    /// Catches a page that keeps a deleted summary: after a forget removes the day's rollup the page is "Not written yet" again.
    func testAForgetThatDeletesTheDaysSummaryTurnsThePageBack() throws {
        let (f, a, _, _) = try fixture()
        try store(f, dayBody([("Deck", [("Footings", [a])])]))
        XCTAssertNotNil(try page(f).paragraph)
        _ = try f.commit(at(10), at(15))
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM summary WHERE scope='day'"), 0)
        XCTAssertNil(try page(f).paragraph)
    }

    // MARK: Moments

    /// Catches the wrong moment: the line cites [B, A], B has two sources inserted later-first, and the player must
    /// play B's earliest. A line whose cited items are all gone has no moment (so no play button).
    func testALinePlaysTheFirstSourceOfItsFirstCitedItem() async throws {
        let (f, a, b, _) = try fixture()
        try store(f, dayBody([("Deck", [("Both", [b, a]), ("Gone", [a])])]))
        let content = try page(f)
        let moment = try XCTUnwrap(content.sections[0].lines[0].moment)
        XCTAssertEqual(moment, RollupStore.Anchor(segmentID: 1, startTime: at(0), endTime: at(5)))
        let fake = FakePlayback()
        let player = DayMomentPlayer(playback: fake)
        player.play(moment)
        await player.current?.value
        XCTAssertEqual(fake.calls, [FakePlayback.Call(segment: 1, start: at(0), end: at(5))])
        let itemID: Int64 = try XCTUnwrap(try f.value("SELECT id FROM item WHERE text='Item A'"))
        try f.write { try $0.execute(sql: "DELETE FROM item WHERE id=?", arguments: [itemID]) }
        let after = try page(f)
        XCTAssertNil(after.sections[0].lines[1].moment, "every cited item is gone")
        XCTAssertEqual(after.sections[0].lines[1].text, "Gone", "the text stays")
    }

    /// Catches a second tap not restarting with its own moment, a cancellation shown as an error, an error that is not
    /// shown, a new tap that leaves the old error up, and a stale completion that overwrites a newer state.
    func testTapsRestartCancellationIsSilentErrorsShowAndClearAndStaleCompletionsAreIgnored() async throws {
        let one = RollupStore.Anchor(segmentID: 1, startTime: 10, endTime: 20)
        let two = RollupStore.Anchor(segmentID: 2, startTime: 30, endTime: 40)
        let fake = FakePlayback()
        let player = DayMomentPlayer(playback: fake)
        fake.behaviors = [{ throw CancellationError() }, { throw Boom() }, { }]
        player.play(one); await player.current?.value
        XCTAssertNil(player.error, "a cancellation is not an error")
        player.play(two); await player.current?.value
        XCTAssertEqual(player.error, "boom")
        player.play(one)
        XCTAssertNil(player.error, "a new tap clears the error at once")
        await player.current?.value
        XCTAssertEqual(fake.calls.map(\.segment), [1, 2, 1])
        XCTAssertEqual(fake.calls.map(\.start), [10, 30, 10])

        // A slow first play that fails after a second tap changes nothing.
        let gate = Gate()
        fake.behaviors = [{ try await gate.wait() }, { }]
        player.play(one); let first = player.current
        await Task.yield()
        player.play(two); await player.current?.value
        gate.fail(Boom())
        await first?.value
        XCTAssertNil(player.error, "an older completion is stale")
        XCTAssertEqual(fake.calls.suffix(2).map(\.segment), [1, 2])
    }

    private func line(_ id: Int64, seconds: Int64 = 60) -> DayPageContent.Line {
        DayPageContent.Line(text: "line \(id)", moment: RollupStore.Anchor(segmentID: id, startTime: 1_000, endTime: 1_000 + seconds * 1000))
    }

    /// Catches a pause that is not an engine pause, a resume that replays from the start, and a playing/paused
    /// state that does not follow the taps.
    func testPauseThenResumeContinuesThroughTheEngine() async {
        let fake = FakePlayback()
        let player = DayMomentPlayer(playback: fake)
        let one = line(1)
        player.toggle(one); await player.current?.value
        XCTAssertEqual(player.playingMoment, one.moment)
        player.toggle(one)
        XCTAssertNil(player.playingMoment); XCTAssertEqual(player.pausedMoment, one.moment)
        XCTAssertEqual(fake.pauses, 1); XCTAssertEqual(fake.stops, 0, "pausing keeps the engine's audio")
        player.toggle(one); await player.current?.value
        XCTAssertEqual(fake.resumes, 1); XCTAssertEqual(fake.calls.count, 1, "resume does not play again")
        XCTAssertEqual(player.playingMoment, one.moment); XCTAssertNil(player.pausedMoment)
    }

    /// Catches another line's tap resuming the old one or leaving two lines marked.
    func testAnotherLinePlaysFromTheStartAndDropsThePausedLine() async {
        let fake = FakePlayback()
        let player = DayMomentPlayer(playback: fake)
        let one = line(1), two = line(2)
        player.toggle(one); await player.current?.value
        player.toggle(one)
        player.toggle(two); await player.current?.value
        XCTAssertEqual(player.playingMoment, two.moment); XCTAssertNil(player.pausedMoment)
        XCTAssertEqual(fake.calls.map(\.segment), [1, 2]); XCTAssertEqual(fake.offsets, [0, 0])
        player.toggle(one); await player.current?.value
        XCTAssertEqual(fake.calls.map(\.segment), [1, 2, 1], "the first line starts over")
        XCTAssertEqual(fake.resumes, 0)
    }

    /// Catches the old line's sound running on, with every button showing play, when the tapped line's check says no.
    func testTappingALineWhoseCheckFailsStopsTheOldSoundAndShowsNothingPlaying() async {
        let fake = FakePlayback()
        let verify: DayMomentPlayer.Verify = { line in
            guard let moment = line.moment, moment.segmentID == 1 else { return nil }
            return DayMomentApproval(anchor: moment, gate: nil)
        }
        let player = DayMomentPlayer(playback: fake, verify: verify)
        let one = line(1), two = line(2)
        player.toggle(one); await player.current?.value
        XCTAssertEqual(player.playingMoment, one.moment)
        let stopsBefore = fake.stops
        player.toggle(two); await player.current?.value
        XCTAssertGreaterThan(fake.stops, stopsBefore, "the old sound stopped on the tap")
        XCTAssertNil(player.playingMoment); XCTAssertNil(player.pausedMoment)
        XCTAssertEqual(fake.calls.map(\.segment), [1], "the refused line played nothing")
    }

    /// Catches a button stuck on pause after the moment ends, fails, or the page stops, and a late finish from an old play.
    func testTheButtonReturnsToPlayWhenTheMomentEndsFailsOrStops() async {
        let fake = FakePlayback()
        let player = DayMomentPlayer(playback: fake)
        let one = line(1)
        player.toggle(one); await player.current?.value
        let oldFinish = fake.finish
        fake.finish?()
        XCTAssertNil(player.playingMoment, "the engine's finish clears it")
        fake.behaviors = [{ throw Boom() }]
        let two = line(2)
        player.toggle(two); await player.current?.value
        XCTAssertNil(player.playingMoment, "a failure clears it"); XCTAssertEqual(player.error, "boom")
        player.toggle(two); await player.current?.value
        XCTAssertEqual(player.playingMoment, two.moment)
        oldFinish?()
        XCTAssertEqual(player.playingMoment, two.moment, "a finish from an earlier play changes nothing")
        player.stop()
        XCTAssertNil(player.playingMoment); XCTAssertNil(player.pausedMoment)
    }

    /// Catches a resume that skips the stored page's check: once it fails while paused, resume plays nothing.
    func testResumeAfterTheStoredCheckFailsPlaysNothing() async {
        let fake = FakePlayback()
        let open = DayPageFlag()
        let verify: DayMomentPlayer.Verify = { line in DayMomentApproval(anchor: line.moment!, gate: { open.value }) }
        let player = DayMomentPlayer(playback: fake, verify: verify)
        let one = line(1)
        player.toggle(one); await player.current?.value
        player.toggle(one)
        open.value = false
        player.toggle(one); await player.current?.value
        XCTAssertEqual(fake.resumes, 0, "the engine is not asked")
        XCTAssertNil(player.playingMoment); XCTAssertNil(player.pausedMoment)
        XCTAssertGreaterThanOrEqual(fake.stops, 1)
    }

    /// Catches a resume that ignores the engine's refusal (Forget closed, app in the background).
    func testResumeTheEngineRefusesPlaysNothing() async {
        let fake = FakePlayback()
        let player = DayMomentPlayer(playback: fake)
        let one = line(1)
        player.toggle(one); await player.current?.value
        player.toggle(one)
        fake.resumeAllowed = false
        player.toggle(one); await player.current?.value
        XCTAssertEqual(fake.resumes, 1)
        XCTAssertNil(player.playingMoment); XCTAssertNil(player.pausedMoment)
    }

    /// Catches playback that survives the player's stop, and a sample page (no playback) that crashes on a tap.
    func testStopStopsPlaybackAndAPlayerWithoutPlaybackDoesNothing() async {
        let fake = FakePlayback()
        let player = DayMomentPlayer(playback: fake)
        player.stop()
        XCTAssertEqual(fake.stops, 1)
        let silent = DayMomentPlayer(playback: nil)
        silent.play(RollupStore.Anchor(segmentID: 1, startTime: 0, endTime: 1))
        XCTAssertNil(silent.current); XCTAssertNil(silent.error)
        silent.stop()
    }

    /// Catches a play button that plays an unrelated moment after an item id is reused (item ids are not
    /// AUTOINCREMENT): the cited id now names an item of another conversation whose source the rollup never
    /// recorded, or one on another day. Either way the line has no play button; an untouched line keeps its own.
    func testAReusedItemIDNeverPlaysAnotherMoment() throws {
        let (f, a, b, _) = try fixture()
        try store(f, dayBody([("Deck", [("Cites A", [a]), ("Cites B", [b])])]))
        XCTAssertNotNil(try page(f).sections[0].lines[0].moment)
        let aID = Int64(a.dropFirst())!
        let run: Int64 = try XCTUnwrap(try f.value("SELECT run_id FROM item WHERE id=?", [aID]))
        // A later conversation the same day (no rollup has seen it), and one yesterday.
        let later = try f.conversation([("a later talk", at(3000), at(3010))])
        let yesterday = try f.conversation([("yesterday", at(-86_400), at(-86_390))])
        // The new row even keeps A's old run here, so only the span and the day can catch it.
        try reuse(f, id: aID, in: later, run: run, source: (at(3000), at(3010)))
        XCTAssertNil(try page(f).sections[0].lines[0].moment, "another conversation's unrecorded span")
        try reuse(f, id: aID, in: yesterday, run: run, source: (at(10), at(15)))
        XCTAssertNil(try page(f).sections[0].lines[0].moment, "a recorded span, but the item now belongs to another day")
        XCTAssertEqual(try page(f).sections[0].lines[1].moment, RollupStore.Anchor(segmentID: 1, startTime: at(0), endTime: at(5)), "B is untouched")
    }

    /// Codex re-check P2 (identity). Catches a reused id passing as the cited item: the rollup read conversations A and
    /// B of the same day and cites A's item; a re-extraction deletes it and B's row lands on the same id with a source
    /// span the day job did record, in a counted conversation of that day. The row is not the one the job read, so the
    /// line loses its button: when its run finished after the job was queued, when the clock went back (its run id is
    /// above the rollup's), when its run finished after queueing but before the rollup applied (lower run id), and when
    /// it hangs on an old journal replay run. B's own line keeps its moment throughout.
    func testAReusedIDInAnotherSameDayConversationWithARecordedSpanNeverPlays() throws {
        let f = try ForgetFixture()
        let b = try f.conversation([("B talks first", at(0), at(5))])
        try f.extract(b, extraction(items: [XItem(text: "B item", chunks: ["c1"])]))
        let a = try f.conversation([("A talks later", at(3000), at(3005))])
        try f.extract(a, extraction(items: [XItem(text: "A item", chunks: ["c1"])]))
        func id(_ text: String) throws -> Int64 { try XCTUnwrap(try f.value("SELECT id FROM item WHERE text=?", [text])) }
        let aID = try id("A item"), bID = try id("B item")
        XCTAssertEqual(try f.value("SELECT day FROM conversation WHERE id=?", [a]) as String?, dayKey)
        XCTAssertEqual(try f.value("SELECT day FROM conversation WHERE id=?", [b]) as String?, dayKey)
        // Runs that exist before the rollup applies: an old journal replay, and an extraction finishing after the day job is queued.
        let journal = try extractRun(f, target: b, finished: 1, origin: "journal")
        let inFlight = try extractRun(f, target: b, finished: f.now + 5_000)
        let queued = try store(f, dayBody([("Deck", [("Cites A", ["i\(aID)"]), ("Cites B", ["i\(bID)"])])]))
        let bMoment = RollupStore.Anchor(segmentID: 1, startTime: at(0), endTime: at(5))
        XCTAssertEqual(try page(f).sections[0].lines[0].moment, RollupStore.Anchor(segmentID: 1, startTime: at(3000), endTime: at(3005)), "A plays before any reuse")
        XCTAssertEqual(try page(f).sections[0].lines[1].moment, bMoment)
        let recorded = try f.count("SELECT COUNT(*) FROM job_input WHERE start_time=? AND end_time=?", [at(0), at(5)])
        XCTAssertGreaterThan(recorded, 0, "B's span is one the day job recorded")

        let cases: [(String, Int64)] = [
            ("a later run", try extractRun(f, target: b, finished: queued + 60_000)),
            ("a later run with the clock set back", try extractRun(f, target: b, finished: 2)),
            ("a run that finished after the job was queued", inFlight),
            ("an old journal replay run", journal),
        ]
        for (name, run) in cases {
            try reuse(f, id: aID, in: b, run: run, source: (at(0), at(5)))
            let lines = try page(f).sections[0].lines
            XCTAssertNil(lines[0].moment, name)
            XCTAssertNil(lines[0].cited, name)
            XCTAssertEqual(lines[1].moment, bMoment, "B is untouched (\(name))")
        }
    }

    /// Codex re-check P2 (the tap). Catches a cached button that plays without asking the database again. After the
    /// page loaded: the item's conversation leaves the counted set, its id is reused, the rollup is replaced, or the
    /// page is hidden; each tap's check then plays nothing. An untouched line still proves out, and a line with no
    /// stored citation (the sample's) never does.
    func testATapProvesItsMomentAgainBeforePlaying() async throws {
        let (f, a, b, conversation) = try fixture()
        try store(f, dayBody([("Deck", [("Cites A", [a]), ("Cites B", [b])])]))
        let model = model(f, clock: Box(noon), center: NotificationCenter())
        await model.showPage(day: dayKey).value
        let lines = try XCTUnwrap(model.page(for: dayKey)).sections[0].lines
        let lineA = lines[0], lineB = lines[1]
        XCTAssertNotNil(lineA.moment); XCTAssertNotNil(lineA.cited)
        let provedA = await model.verify(lineA)?.anchor
        XCTAssertEqual(provedA, lineA.moment)

        try f.write { try $0.execute(sql: "UPDATE conversation SET ambient=1 WHERE id=?", arguments: [conversation]) }
        let ambient = await model.verify(lineA)?.anchor
        XCTAssertNil(ambient, "the conversation left the counted set after the page loaded")
        try f.write { try $0.execute(sql: "UPDATE conversation SET ambient=0 WHERE id=?", arguments: [conversation]) }
        let back = await model.verify(lineA)?.anchor
        XCTAssertEqual(back, lineA.moment)

        let aID = Int64(a.dropFirst())!
        try reuse(f, id: aID, in: conversation, run: try extractRun(f, target: conversation, finished: f.now + 60_000), source: (at(10), at(15)))
        let reused = await model.verify(lineA)?.anchor
        XCTAssertNil(reused, "the cited id now names another row")
        let untouched = await model.verify(lineB)?.anchor
        XCTAssertEqual(untouched, lineB.moment)

        try store(f, dayBody([("Deck", [("Cites B", [b])])]))
        let replaced = await model.verify(lineB)?.anchor
        XCTAssertNil(replaced, "the rollup that cited it is gone")
        let sample = await model.verify(DayPageContent.Line(text: "s", moment: lineB.moment))?.anchor
        XCTAssertNil(sample, "no stored citation, nothing proven")

        // The page leaves and opens again (a fresh read); each show has its hide, and only the last hide stops the page (#678).
        model.hidePage(day: dayKey)
        await model.showPage(day: dayKey).value
        let fresh = try XCTUnwrap(model.page(for: dayKey)).sections[0].lines[0]
        model.hidePage(day: dayKey)
        let hidden = await model.verify(fresh)?.anchor
        XCTAssertNil(hidden, "a hidden page plays nothing")
    }

    /// The fixture's page open over a stored rollup citing A then B, and the model showing it.
    private func openPage() async throws -> (f: ForgetFixture, model: DayModel, a: DayPageContent.Line, b: DayPageContent.Line, conversation: Int64, aID: Int64) {
        let (f, a, b, conversation) = try fixture()
        try store(f, dayBody([("Deck", [("Cites A", [a]), ("Cites B", [b])])]))
        let model = model(f, clock: Box(noon), center: NotificationCenter())
        await model.showPage(day: dayKey).value
        let lines = try XCTUnwrap(model.page(for: dayKey)?.sections.first?.lines)
        XCTAssertEqual(lines.count, 2)
        guard lines.count == 2 else { throw Boom() }
        return (f, model, lines[0], lines[1], conversation, Int64(a.dropFirst())!)
    }
    /// A change that makes line A's approved moment ineligible after its proof, without any notification.
    private func makeIneligible(_ name: String, _ open: (f: ForgetFixture, model: DayModel, a: DayPageContent.Line, b: DayPageContent.Line, conversation: Int64, aID: Int64)) throws {
        switch name {
        case "ambient":
            try open.f.write { try $0.execute(sql: "UPDATE conversation SET ambient=1 WHERE id=?", arguments: [open.conversation]) }
        case "item replaced":
            try reuse(open.f, id: open.aID, in: open.conversation, run: try extractRun(open.f, target: open.conversation, finished: open.f.now + 60_000), source: (at(10), at(15)))
        case "forget":
            // Yesterday's conversation: today's rollup and citation still prove (a Forget on today deletes its rollup), so
            // only the Forget itself can void the outstanding tap.
            _ = try open.f.conversation([("yesterday", at(-86_400), at(-86_390))])
            _ = try open.f.commit(at(-86_400), at(-86_390))
            let lines = try DayModel.loadPage(store: open.f.store, day: dayKey, now: noon, locale: en).sections.first?.lines
            XCTAssertNotNil(lines?.first?.moment, "A still proves after yesterday's Forget")
        default: break
        }
    }

    /// Codex re-check 3, P2 (a): suspended after the proof. The tap is approved, then (before its playback reaches the
    /// start gate) the conversation turns ambient, the item is replaced, or a Forget commits, with no notification
    /// posted; the gate says no. A routine write to the same tables that changes nothing proves again and still plays.
    func testAnApprovedTapsGateFailsWhenEligibilityChangesAfterTheProof() async throws {
        let open = try await openPage()
        let routineApproval = await open.model.verify(open.a)
        let routine = try XCTUnwrap(routineApproval)
        try open.f.write { try $0.execute(sql: "UPDATE conversation SET end_time=end_time WHERE id=?", arguments: [open.conversation]) }
        let still = await routine.gate?()
        XCTAssertEqual(still, true, "a routine write that changes no eligibility does not cancel")
        for name in ["ambient", "item replaced", "forget"] {
            let fresh = try await openPage()
            let approved = await fresh.model.verify(fresh.a)
            let approval = try XCTUnwrap(approved, name)
            try makeIneligible(name, fresh)
            let passed = await approval.gate?()
            XCTAssertEqual(passed, false, name)
        }
    }

    /// Codex re-check 3, P2 (b): suspended during audio preparation. The tap's playback is preparing (the fake engine
    /// waits) when the conversation turns ambient, the item is replaced, or a Forget commits; when preparation finishes
    /// no sound starts. With no change the same sequence plays.
    func testAChangeDuringAudioPreparationStartsNoSound() async throws {
        for name in ["none", "ambient", "item replaced", "forget"] {
            let open = try await openPage()
            let fake = FakePlayback()
            let preparing = Gate()
            fake.behaviors = [{ try await preparing.wait() }]
            let player = DayMomentPlayer(playback: fake, verify: { [model = open.model] in await model.verify($0) })
            player.play(open.a)
            try await until { preparing.waiting }
            XCTAssertEqual(fake.calls.count, 1, name)
            try makeIneligible(name, open)
            preparing.open()
            await player.current?.value
            XCTAssertEqual(fake.started.count, name == "none" ? 1 : 0, name)
            XCTAssertNil(player.error, "a refused start is not an error (\(name))")
        }
    }

    /// Codex re-check 3: the verifier itself suspended. A tap's check is held open; a newer tap, a stop, or the page
    /// closing happens; then the check resumes and approves. The held tap never reaches the engine.
    func testASuspendedVerifierLosesToANewerTapAStopAndAPageClose() async throws {
        let one = DayPageContent.Line(text: "one", moment: RollupStore.Anchor(segmentID: 1, startTime: 10, endTime: 20))
        let two = DayPageContent.Line(text: "two", moment: RollupStore.Anchor(segmentID: 2, startTime: 30, endTime: 40))
        let held = Gate()
        func verifier() -> DayMomentPlayer.Verify {
            { line in
                if line.text == "one" { try? await held.wait() }
                return DayMomentApproval(anchor: line.moment!, gate: nil)
            }
        }
        // A newer tap.
        var fake = FakePlayback()
        var player = DayMomentPlayer(playback: fake, verify: verifier())
        player.play(one); let first = player.current
        try await until { held.waiting }
        player.play(two); await player.current?.value
        held.open(); await first?.value
        XCTAssertEqual(fake.calls.map(\.segment), [2], "only the newer tap reached the engine")
        // A stop.
        fake = FakePlayback(); player = DayMomentPlayer(playback: fake, verify: verifier())
        player.play(one)
        try await until { held.waiting }
        player.stop()
        held.open(); await player.current?.value
        XCTAssertEqual(fake.calls, [], "a stop wins over a held check")
        // The page closing (its onDisappear stops the player), through the hosted button.
        fake = FakePlayback()
        let content = DayPageContent(title: "Today", meta: "m", paragraph: "p", sections: [DayPageContent.Section(title: "Deck", lines: [one])])
        LiveAccessibility.enable()
        let host = try window(DayPage(content: content, playback: fake, verify: verifier()).environment(\.horizontalSizeClass, .regular))
        var button: LiveAccessibility.Node?
        // Home refinement: the button says when its moment was said ("Play this moment, said at 4:00 PM").
        try await until { button = LiveAccessibility.elements(in: host).first { $0.label == DayPageElement.playLabel(one) }; return button != nil }
        XCTAssertTrue(try XCTUnwrap(button).object.accessibilityActivate())
        try await until { held.waiting }
        host.isHidden = true; host.rootViewController = nil
        try await until { fake.stops > 0 }
        XCTAssertGreaterThan(fake.stops, 0, "closing the page stopped its player")
        held.open()
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(fake.calls, [], "the closed page's held tap never reached the engine")
    }

    /// Catches the button wired to another line or to nothing: the page's element for a line carries that line, and
    /// the player call the button makes (`play(line)`) plays its first cited item's first source; a line with no
    /// moment plays nothing.
    func testThePlayButtonsCallPlaysItsOwnLinesMoment() async throws {
        let (f, a, b, _) = try fixture()
        try store(f, dayBody([("Deck", [("Both", [b, a]), ("Only A", [a])])]))
        let content = try page(f)
        let lines = DayPageElement.elements(content).compactMap { if case .line(let line) = $0 { return line } else { return nil } }
        XCTAssertEqual(lines, content.sections[0].lines)
        let fake = FakePlayback()
        let player = DayMomentPlayer(playback: fake)
        player.play(lines[1]); await player.current?.value
        player.play(lines[0]); await player.current?.value
        XCTAssertEqual(fake.calls, [FakePlayback.Call(segment: 1, start: at(10), end: at(15)), FakePlayback.Call(segment: 1, start: at(0), end: at(5))])
        player.play(DayPageContent.Line(text: "gone", moment: nil))
        await player.current?.value
        XCTAssertEqual(fake.calls.count, 2)
    }

    private final class Phase: ObservableObject { @Published var value = ScenePhase.active }
    private struct PageHost: View {
        @ObservedObject var phase: Phase
        let playback: FakePlayback
        var body: some View {
            DayPage(content: DayPageContent(title: "Today", meta: "Wed, Nov 11", paragraph: "p", sections: []), playback: playback)
                .environment(\.scenePhase, phase.value)
        }
    }
    private func window(_ view: some View) throws -> UIWindow {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 466, height: 678)
        window.rootViewController = UIHostingController(rootView: view)
        window.makeKeyAndVisible()
        return window
    }

    /// Catches playback that keeps going when the page leaves the screen or the app leaves the foreground: the page
    /// calls the player's stop on disappear and when the scene phase leaves `.active`.
    func testThePageStopsPlaybackWhenItDisappearsAndWhenTheSceneLeavesActive() async throws {
        let fake = FakePlayback()
        let phase = Phase()
        let host = try window(PageHost(phase: phase, playback: fake))
        try await Task.sleep(nanoseconds: 300_000_000)
        let before = fake.stops
        phase.value = .background
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertGreaterThan(fake.stops, before, "leaving the foreground stops playback")
        let beforeDisappear = fake.stops
        host.isHidden = true; host.rootViewController = nil
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertGreaterThan(fake.stops, beforeDisappear, "removing the page stops playback")
    }

    /// Finding 4. Catches the hosted play button wired to another line or to nothing: each button in the rendered
    /// accessibility tree, activated, plays its own line's moment through the injected playback, and a line with no
    /// moment has no button.
    func testActivatingEachHostedPlayButtonPlaysItsOwnLinesMoment() async throws {
        let one = RollupStore.Anchor(segmentID: 1, startTime: 10, endTime: 20)
        let two = RollupStore.Anchor(segmentID: 2, startTime: 30, endTime: 40)
        let content = DayPageContent(title: "Today", meta: "Wed, Nov 11", paragraph: "p", sections: [
            DayPageContent.Section(title: "Deck", lines: [.init(text: "First", moment: one), .init(text: "No moment", moment: nil)]),
            DayPageContent.Section(title: "Club", lines: [.init(text: "Second", moment: two)])])
        let fake = FakePlayback()
        try await LiveAccessibility.host(DayPage(content: content, playback: fake).environment(\.horizontalSizeClass, .regular),
                                         size: CGSize(width: 600, height: 700), sizeClass: .regular) { view in
            let nodes = LiveAccessibility.elements(in: view)
            // Home refinement (#343): no meta line under the title, and each play button names when its moment was said.
            let first = DayPageElement.playLabel(content.sections[0].lines[0]), second = DayPageElement.playLabel(content.sections[1].lines[0])
            XCTAssertEqual(nodes.map(\.label), ["Today", "p", "Deck", "First", first, "No moment", "Club", "Second", second])
            let buttons = nodes.filter { $0.isButton && $0.label.hasPrefix(DayPageElement.playLabel) }
            XCTAssertEqual(buttons.count, 2)
            guard buttons.count == 2 else { return }
            XCTAssertTrue(buttons[1].object.accessibilityActivate())
            try await until { fake.calls.count == 1 }
            XCTAssertTrue(buttons[0].object.accessibilityActivate())
            try await until { fake.calls.count == 2 }
            XCTAssertEqual(fake.calls, [FakePlayback.Call(segment: 2, start: 30, end: 40), FakePlayback.Call(segment: 1, start: 10, end: 20)])
        }
    }

    /// Codex re-check P2, mounted. Catches the cached button of a page already on screen playing a conversation that
    /// left the counted set before any refresh: extraction marks it ambient (no notification posts), a hosted button
    /// that is not the playing one is activated again, and nothing plays; the failed check reloads the page, which drops the button.
    func testTheMountedButtonPlaysNothingOnceItsConversationLeavesTheCountedSet() async throws {
        let (f, a, b, conversation) = try fixture()
        try store(f, dayBody([("Deck", [("Cites B", [b]), ("Cites A", [a])])]))
        let model = model(f, clock: Box(noon), center: NotificationCenter())
        let fake = FakePlayback()
        let detail = DayPageDetail(source: .stored(model), day: dayKey, playback: fake).environment(\.horizontalSizeClass, .regular)
        try await LiveAccessibility.host(detail, size: CGSize(width: 600, height: 700), sizeClass: .regular) { view in
            var buttons: [LiveAccessibility.Node] = []
            try await until { buttons = LiveAccessibility.elements(in: view).filter { $0.isButton && $0.label.hasPrefix(DayPageElement.playLabel) }; return buttons.count == 2 }
            XCTAssertEqual(buttons.count, 2)
            guard buttons.count == 2 else { return }
            XCTAssertTrue(buttons[1].object.accessibilityActivate())
            try await until { fake.calls.count == 1 }
            XCTAssertEqual(fake.calls, [FakePlayback.Call(segment: 1, start: at(10), end: at(15))], "A's line plays A's source")
            XCTAssertTrue(buttons[0].object.accessibilityActivate())
            try await until { fake.calls.count == 2 }
            XCTAssertEqual(fake.calls.last, FakePlayback.Call(segment: 1, start: at(0), end: at(5)), "B's line plays B's earliest source")

            try f.write { try $0.execute(sql: "UPDATE conversation SET ambient=1 WHERE id=?", arguments: [conversation]) }
            XCTAssertNotNil(model.page(for: dayKey)?.sections[0].lines[1].moment, "no refresh yet: the cached button is still there")
            // A's button, not B's: B's line is playing, and a tap on the playing line pauses it (DAYPAUSE1 #148)
            // instead of proving and playing again.
            XCTAssertTrue(buttons[1].object.accessibilityActivate())
            try await until { model.page(for: dayKey)?.sections[0].lines.allSatisfy { $0.moment == nil } == true }
            XCTAssertEqual(model.page(for: dayKey)?.sections[0].lines.map(\.moment), [nil, nil], "the failed check reloaded the page")
            try await Task.sleep(nanoseconds: 200_000_000)
            XCTAssertEqual(fake.calls.count, 2, "the stale button played nothing")
            try await until { LiveAccessibility.elements(in: view).allSatisfy { !$0.label.hasPrefix(DayPageElement.playLabel) } }
            XCTAssertFalse(LiveAccessibility.elements(in: view).contains { $0.label.hasPrefix(DayPageElement.playLabel) }, "the buttons are gone")
        }
    }

    private final class Cards: ObservableObject { @Published var ids: [Int64] = [] }
    private struct RecountHost: View {
        @ObservedObject var cards: Cards
        let model: DayModel
        var body: some View { Text("cards").recountsDay(when: cards.ids, model: model) }
    }

    /// Catches Home's line lagging its cards: an import deleted (its conversation gone, no notification posts) leaves the
    /// count alone until Home's cards change, and that change recounts through the hook Home uses; a new card does too.
    func testHomesCardChangeRecountsTheDayLine() async throws {
        let f = try ForgetFixture()
        try add(f, at(0)); try add(f, at(3000))
        let model = model(f, clock: Box(noon), center: NotificationCenter())
        await model.reload().value
        XCTAssertEqual(model.today?.conversations, 2)
        let ids = try f.rows("SELECT id FROM conversation ORDER BY id").map { $0["id"] as Int64 }
        let cards = Cards(); cards.ids = ids
        let host = try window(RecountHost(cards: cards, model: model))
        defer { host.isHidden = true; host.rootViewController = nil }
        try await Task.sleep(nanoseconds: 300_000_000)
        try f.write { try $0.execute(sql: "DELETE FROM conversation WHERE id=?", arguments: [ids[0]]) }
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(model.today?.conversations, 2, "nothing recounts before the cards change")
        cards.ids = [ids[1]]
        try await until { model.today?.conversations == 1 }
        XCTAssertEqual(model.today?.conversations, 1, "the card change recounted")
        try add(f, at(6000))
        cards.ids = [ids[1], ids[1] + 1]
        try await until { model.today?.conversations == 2 }
        XCTAssertEqual(model.today?.conversations, 2)
    }

    // MARK: Model

    func testHomeBuildsItsDayModelWhileTheDatabaseWriterIsBusy() async throws {
        let (f, a, _, conversation) = try fixture()
        try store(f, dayBody([("Deck", [("Cites A", [a])])]))
        let releaseWriter = DispatchSemaphore(value: 0)
        let writerFinished = DispatchSemaphore(value: 0)
        await withCheckedContinuation { (entered: CheckedContinuation<Void, Never>) in
            f.database.queue.asyncWriteWithoutTransaction { _ in
                entered.resume()
                // Bound the wait so a synchronous registration fails the assertion instead of deadlocking the suite.
                _ = releaseWriter.wait(timeout: .now() + .seconds(5))
                writerFinished.signal()
            }
        }

        let model = model(f, clock: Box(noon), center: NotificationCenter())
        await model.reload().value
        let writerWasStillHeld = writerFinished.wait(timeout: .now()) == .timedOut
        releaseWriter.signal()
        XCTAssertTrue(writerWasStillHeld, "Home must load its day counts before the writer is released")
        XCTAssertEqual(model.today?.conversations, 1)

        await model.showPage(day: dayKey).value
        let line = try XCTUnwrap(model.page(for: dayKey)?.sections.first?.lines.first)
        let verified = await model.verify(line)
        let approval = try XCTUnwrap(verified)
        // A later write with no notification must still invalidate the already-approved tap.
        try f.write { try $0.execute(sql: "UPDATE conversation SET ambient=1 WHERE id=?", arguments: [conversation]) }
        let passed = await approval.gate?()
        XCTAssertEqual(passed, false)
    }

    private func model(_ f: ForgetFixture, clock: Box<Date>, center: NotificationCenter, interval: Duration = .seconds(30),
                       active: Box<Bool> = Box(true)) -> DayModel {
        DayModel(store: f.store, clock: { clock.value }, center: center, locale: en, pollInterval: interval, burstDelay: .milliseconds(5), isActive: { active.value })
    }
    private func add(_ f: ForgetFixture, _ start: Int64) throws {
        try f.chunk("c\(start)", start, start + 60_000)
        try f.builder.drain()
    }

    /// Catches a notification path that does not reload, or reloads stale counts: each of the six names recounts.
    func testEachNotificationReloadsTheCounts() async throws {
        let f = try ForgetFixture()
        let center = NotificationCenter()
        let clock = Box(noon)
        let model = model(f, clock: clock, center: center)
        await model.reload().value
        XCTAssertNil(model.today)
        let names: [Notification.Name] = [TranscriptsModel.didDrain, ProcessingForget.didCommit, UIApplication.significantTimeChangeNotification,
                                          .NSSystemTimeZoneDidChange, TranscriptionCoordinator.didCommitSegment, UIApplication.didBecomeActiveNotification]
        for (index, name) in names.enumerated() {
            try add(f, at(Int64(index) * 1000))
            center.post(name: name, object: nil)
            await model.latest?.value
            XCTAssertEqual(model.today?.conversations, index + 1, "\(name.rawValue) did not recount")
        }
        XCTAssertEqual(model.todayKey, dayKey)
    }

    /// OBS1 catches a burst of capture commits starting a read each, and a background commit reading at all.
    func testCommitBurstsShareOneReloadAndBackgroundCommitsWaitForTheForeground() async throws {
        let f = try ForgetFixture()
        let center = NotificationCenter(), active = Box(true)
        let model = model(f, clock: Box(noon), center: center, active: active)
        await model.reload().value
        try add(f, at(0))
        center.post(name: TranscriptionCoordinator.didCommitSegment, object: nil)
        let first = try XCTUnwrap(model.latest)
        center.post(name: TranscriptsModel.didDrain, object: nil)
        center.post(name: TranscriptionCoordinator.didCommitSegment, object: nil)
        XCTAssertTrue(model.latest == first, "later commits in the burst fold into the waiting reload")
        await first.value
        XCTAssertEqual(model.today?.conversations, 1)
        active.value = false
        try add(f, at(1000))
        let before = model.latest
        center.post(name: TranscriptionCoordinator.didCommitSegment, object: nil)
        XCTAssertTrue(model.latest == before, "no read while the app is not active")
        active.value = true
        center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        await model.latest?.value
        XCTAssertEqual(model.today?.conversations, 2, "becoming active catches up")
    }

    /// Catches "today" fixed at launch: past midnight the line hides until the new day has a conversation.
    func testMovingTheClockPastMidnightHidesTheLineUntilTheNewDayHasAConversation() async throws {
        let f = try ForgetFixture()
        let center = NotificationCenter()
        let clock = Box(noon)
        let model = model(f, clock: clock, center: center)
        try add(f, at(0))
        await model.reload().value
        XCTAssertEqual(model.today?.conversations, 1)
        clock.value = Date(timeIntervalSince1970: Double(at(86_400)) / 1000)   // Nov 12, 14:02 UTC
        center.post(name: UIApplication.significantTimeChangeNotification, object: nil)
        await model.latest?.value
        XCTAssertNil(model.today); XCTAssertEqual(model.todayKey, "2026-11-12")
        try add(f, at(86_400))
        center.post(name: .NSSystemTimeZoneDidChange, object: nil)
        await model.latest?.value
        XCTAssertEqual(model.today?.conversations, 1)
    }

    /// Catches a page that never loads, a page that does not follow the stored rollup (the 30 s reload stands in for an
    /// apply notification, so it is exercised here with a short interval), and a hidden page that keeps polling.
    func testTheOpenPageLoadsAndFollowsTheStoredRollupWithoutANotification() async throws {
        let (f, a, _, _) = try fixture()
        let model = model(f, clock: Box(noon), center: NotificationCenter(), interval: .milliseconds(20))
        await model.showPage(day: dayKey).value
        XCTAssertEqual(model.page?.title, "Today")
        XCTAssertNil(model.page?.paragraph)
        try store(f, dayBody("Written later.", [("Deck", [("Footings", [a])])]))
        for _ in 0..<100 where model.page?.paragraph == nil { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(model.page?.paragraph, "Written later.")
        model.hidePage(day: dayKey)
        XCTAssertNil(model.pageDay)
    }

    /// Catches the page poll reading the database while Recap is off screen (the pendant keeps it awake there):
    /// nothing reloads until Recap is active again, and becoming active reloads at once.
    func testTheOpenPageDoesNotPollOffScreen() async throws {
        let (f, a, _, _) = try fixture()
        let center = NotificationCenter(), active = Box(false)
        // The test runs each poll tick itself, so no tick can land on top of the foreground reload.
        let ticks = PollTicks()
        let model = DayModel(store: f.store, clock: { noon }, center: center, locale: en, isActive: { active.value },
                             pollWait: { _ in try await ticks.wait() })
        // Opening the page reads it whatever the app state; only the poll waits for the screen.
        await model.showPage(day: dayKey).value
        XCTAssertEqual(model.page?.title, "Today")
        XCTAssertNil(model.page?.paragraph)
        try store(f, dayBody("Written later.", [("Deck", [("Footings", [a])])]))
        // Two ticks off screen; each has run once the poll is back waiting for the next.
        for tick in 1...2 {
            await ticks.arrival(tick)
            let before = model.latest
            ticks.fire()
            await ticks.arrival(tick + 1)
            XCTAssertTrue(model.latest == before, "tick \(tick) started no read off screen")
        }
        XCTAssertNil(model.page?.paragraph, "no poll reloaded off screen")
        active.value = true
        center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        // The poll is parked in its wait: this reload is the latest one, and it is awaited directly.
        let foreground = try XCTUnwrap(model.latest)
        await foreground.value
        XCTAssertTrue(model.latest == foreground, "nothing superseded the foreground reload")
        XCTAssertEqual(model.page?.paragraph, "Written later.")
        model.hidePage(day: dayKey)
    }

    /// Catches an error text or a blanked screen after a failed read: the last page and counts stay.
    func testAFailedReadKeepsWhatIsShown() async throws {
        let (f, _, _, _) = try fixture()
        let model = model(f, clock: Box(noon), center: NotificationCenter())
        await model.showPage(day: dayKey).value
        let shown = model.page, counts = model.today
        XCTAssertNotNil(shown); XCTAssertNotNil(counts)
        try f.close()
        await model.reload().value
        XCTAssertEqual(model.page, shown); XCTAssertEqual(model.today, counts)
    }

    func testSecondLoadOnForegroundKeepsExistingTodayVisible() async throws {
        let (f, _, _, _) = try fixture()
        let center = NotificationCenter()
        let model = model(f, clock: Box(noon), center: center)
        await model.showPage(day: dayKey).value
        let shown = try XCTUnwrap(model.page(for: dayKey))

        model.hidePage(day: dayKey) // split-host/view-model lifecycle while the app backgrounds
        center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        XCTAssertEqual(model.page(for: dayKey), shown, "foreground refresh does not restore a loading screen")
        let refresh = model.showPage(day: dayKey)
        XCTAssertEqual(model.page(for: dayKey), shown, "a second load begins behind the rendered Today page")
        await refresh.value
    }

    /// A rebuilt split view can show the new page before the old page for the same day disappears.
    /// Hiding the old page must not stop the new page reading and leave it on "Loading day…".
    func testANewPageOfTheSameDayOutlivesTheOldPagesHide() async throws {
        let (f, _, _, _) = try fixture()
        let model = model(f, clock: Box(noon), center: NotificationCenter())
        await model.showPage(day: dayKey).value
        model.forgetCommitted()
        await model.latest?.value
        let reopened = model.showPage(day: dayKey)
        model.hidePage(day: dayKey) // the old page leaves after the new one appeared
        await reopened.value
        XCTAssertNotNil(model.page(for: dayKey), "the new page's read is shown")
        XCTAssertEqual(model.pageDay, dayKey, "the new page stays the open page")
        model.hidePage(day: dayKey)
        XCTAssertNil(model.pageDay, "the last page to leave closes it")
    }

    /// Codex P1. Catches forgotten text drawn again from the cache: open the page, leave it, forget, reopen. The
    /// reopened page starts empty and its read shows the page without the forgotten rollup.
    func testOpenHideForgetReopenNeverShowsTheForgottenPage() async throws {
        let (f, a, _, _) = try fixture()
        try store(f, dayBody("Forgotten words.", [("Deck", [("Footings", [a])])]))
        let center = NotificationCenter()
        let model = model(f, clock: Box(noon), center: center)
        await model.showPage(day: dayKey).value
        XCTAssertEqual(model.page(for: dayKey)?.paragraph, "Forgotten words.")
        model.hidePage(day: dayKey)
        XCTAssertEqual(model.page(for: dayKey)?.paragraph, "Forgotten words.", "the last rendering stays available until Forget invalidates it")
        _ = try f.commit(at(10), at(15))
        center.post(name: ProcessingForget.didCommit, object: nil)
        XCTAssertNil(model.page(for: dayKey), "Forget invalidates retained content immediately")
        await model.latest?.value
        let reopened = model.showPage(day: dayKey)
        XCTAssertNil(model.page(for: dayKey), "nothing is drawn before the fresh read lands")
        await reopened.value
        XCTAssertNotNil(model.page(for: dayKey))
        XCTAssertNil(model.page(for: dayKey)?.paragraph)
    }

    /// Codex P1. Catches a Forget while the page is open that leaves the old page up when the next read fails: the
    /// cached page is dropped as the notification arrives, and the failed read does not restore it.
    func testAFailedReadAfterAForgetNeverRestoresTheForgottenPage() async throws {
        let (f, a, _, _) = try fixture()
        try store(f, dayBody("Forgotten words.", [("Deck", [("Footings", [a])])]))
        let center = NotificationCenter()
        let model = model(f, clock: Box(noon), center: center)
        await model.showPage(day: dayKey).value
        XCTAssertEqual(model.page(for: dayKey)?.paragraph, "Forgotten words.")
        _ = try f.commit(at(10), at(15))
        try f.close()   // every read from now on fails
        center.post(name: ProcessingForget.didCommit, object: nil)
        XCTAssertNil(model.page, "dropped as the Forget lands")
        await model.latest?.value
        XCTAssertNil(model.page, "a failed read keeps the empty page, never the forgotten one")
        await model.reload().value
        XCTAssertNil(model.page)
    }

    private final class DayBox: ObservableObject { @Published var day: String; init(_ day: String) { self.day = day } }
    private struct DetailHost: View {
        @ObservedObject var box: DayBox
        let model: DayModel
        let playback: FakePlayback
        var body: some View {
            DayPageDetail(source: .stored(model), day: box.day, playback: playback).environment(\.horizontalSizeClass, .regular)
        }
    }
    private func until(_ condition: () -> Bool) async throws {
        for _ in 0..<400 where !condition() { try await Task.sleep(nanoseconds: 20_000_000) }
    }

    /// Codex P2. Catches a mounted page that keeps the old day when the selected day changes (unfolded, the line tapped
    /// after midnight): it loads the new key, polls only it, never draws the old key's content under the new key, and
    /// stops the old page's playback.
    func testChangingTheDayOnAMountedPageLoadsTheNewDayAndStopsPlayback() async throws {
        let f = try ForgetFixture()
        try add(f, at(-86_400)); try add(f, at(0))   // a conversation on Nov 10 and on Nov 11
        let model = model(f, clock: Box(noon), center: NotificationCenter())
        let fake = FakePlayback()
        let box = DayBox("2026-11-10")
        let host = try window(DetailHost(box: box, model: model, playback: fake))
        defer { host.isHidden = true; host.rootViewController = nil }
        try await until { model.loadedDay == "2026-11-10" }
        XCTAssertEqual(model.page(for: "2026-11-10")?.title, "Yesterday")
        let stops = fake.stops
        box.day = dayKey
        try await until { model.loadedDay == dayKey }
        XCTAssertEqual(model.pageDay, dayKey, "the model now reads and polls the new day")
        XCTAssertEqual(model.page(for: dayKey)?.title, "Today")
        XCTAssertNil(model.page(for: "2026-11-10"), "the old key's content is not drawn")
        XCTAssertGreaterThan(fake.stops, stops, "the old page's playback stopped")
    }

    /// R146: today's key, counts and page use the phone zone, even with another store zone.
    /// A rollup is still fetched by its stored day key after travel.
    func testPhoneZoneWinsAndRollupStillShowsForItsDay() async throws {
        for hours in [14, -12] {
            let zone = TimeZone(secondsFromGMT: hours * 3600)!
            var calendar = Calendar(identifier: .gregorian); calendar.timeZone = zone
            let f = try ForgetFixture()
            let clock = Date(timeIntervalSince1970: Double(at(34_980)) / 1000)
            let key = DayLine.dayKey(for: clock, timeZone: zone)
            let start = Int64(calendar.startOfDay(for: clock).timeIntervalSince1970 * 1000)
            _ = try f.conversation([("today", start + 60_000, start + 120_000)])
            _ = try f.conversation([("yesterday", start - 300_000, start - 240_000)])
            try f.write { try $0.execute(sql: "UPDATE conversation SET day='2000-01-01'") }
            try store(f, dayBody("Written before travel", []), day: key)
            let phoneDay = DayLine.dayKey(for: clock, timeZone: .current)
            let otherZone = try XCTUnwrap([14, -12].map { TimeZone(secondsFromGMT: $0 * 3600)! }.first {
                DayLine.dayKey(for: clock, timeZone: $0) != phoneDay
            })
            var otherCalendar = Calendar(identifier: .gregorian); otherCalendar.timeZone = otherZone
            let otherStore = ProcessingStore(database: f.database, calendar: otherCalendar)
            let defaultModel = DayModel(store: otherStore, clock: { clock }, center: NotificationCenter(), locale: en)
            XCTAssertNotEqual(DayLine.dayKey(for: clock, timeZone: otherStore.timeZone), phoneDay)
            XCTAssertEqual(defaultModel.todayKey, phoneDay)
            var phoneZone = TimeZone(secondsFromGMT: 0)!
            let model = DayModel(store: f.store, clock: { clock }, center: NotificationCenter(), locale: en, currentTimeZone: { phoneZone })
            phoneZone = zone // Travel after the model was created must also regroup its next reload.
            await model.showPage(day: key).value
            XCTAssertEqual(model.todayKey, key, "UTC\(hours)")
            XCTAssertEqual(model.today?.conversations, 1)
            XCTAssertEqual(model.page(for: key)?.paragraph, "Written before travel")
            XCTAssertTrue(model.page(for: key)?.meta.contains("1 conversation · 1\u{00A0}min") == true)
            XCTAssertEqual(model.page(for: key)?.title, "Today")
            model.hidePage(day: key)
        }
    }

    /// REVIEW-DAYNAV: catches the tap's proof grouping the day in `.current` while the page was grouped in the model's
    /// zone (R146). The play button showed, then the tap played nothing.
    func testATapProvesItsMomentInThePagesZone() async throws {
        let phoneDay = DayLine.dayKey(for: noon, timeZone: .current)
        let zone = try XCTUnwrap([14, -12].map { TimeZone(secondsFromGMT: $0 * 3600)! }.first {
            DayLine.dayKey(for: noon, timeZone: $0) != phoneDay
        })
        let key = DayLine.dayKey(for: noon, timeZone: zone)
        let (f, a, _, _) = try fixture()
        try store(f, dayBody([("Deck", [("Cites A", [a])])]), day: key)
        let model = DayModel(store: f.store, clock: { noon }, center: NotificationCenter(), locale: en, currentTimeZone: { zone })
        await model.showPage(day: key).value
        let line = try XCTUnwrap(model.page(for: key)?.sections.first?.lines.first)
        XCTAssertNotNil(line.moment, "the page proves the line in its zone")
        let proved = await model.verify(line)?.anchor
        XCTAssertEqual(proved, line.moment, "the tap proves it in the same zone")
        model.hidePage(day: key)
    }

    // MARK: Home

    /// Catches the "Today" heading staying above the line, the heading vanishing when there is no line, and yesterday's
    /// heading being taken.
    func testTheLineReplacesOnlyTodaysHeadingAndOnlyWhenShown() {
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let counts = DayLine.Counts(conversations: 2, minutes: 5, places: 0)
        let yesterday = noon.addingTimeInterval(-86_400)
        XCTAssertTrue(DayHeading.isReplaced(day: noon, dayLine: counts, calendar: calendar, now: noon))
        XCTAssertFalse(DayHeading.isReplaced(day: noon, dayLine: nil, calendar: calendar, now: noon))
        XCTAssertFalse(DayHeading.isReplaced(day: yesterday, dayLine: counts, calendar: calendar, now: noon))
    }

    /// Catches the line drawn selected over another day's page (yesterday's page left open past midnight), folded,
    /// or with nothing open; and its accessibility losing the button or selected trait.
    func testTheLineIsSelectedOnlyBesideTodaysOpenPage() {
        XCTAssertTrue(DayHeading.isLineSelected(sizeClass: .regular, dayOpen: "2026-11-12", todayKey: "2026-11-12"))
        XCTAssertFalse(DayHeading.isLineSelected(sizeClass: .regular, dayOpen: "2026-11-11", todayKey: "2026-11-12"))
        XCTAssertFalse(DayHeading.isLineSelected(sizeClass: .compact, dayOpen: "2026-11-12", todayKey: "2026-11-12"))
        XCTAssertFalse(DayHeading.isLineSelected(sizeClass: .regular, dayOpen: nil, todayKey: "2026-11-12"))
        let line = DayHeading.lineAccessibility(text: "Today · 4 conversations · 51min", selected: true)
        XCTAssertEqual(line, DayHeading.LineAccessibility(label: "Today · 4 conversations · 51min", hint: "Opens today's recap", isButton: true, isSelected: true))
        XCTAssertFalse(DayHeading.lineAccessibility(text: "x", selected: false).isSelected)
    }
}
