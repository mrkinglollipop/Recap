import XCTest
import AppIntents
import GRDB
@testable import Recap

final class SiriRecapTests: XCTestCase {
    private let dana = PersonEntity(id: "2", name: "Dana", lastMentioned: "")

    private func fixture() throws -> SearchFixture {
        let f = try SearchFixture()
        try f.chunk("older promise", f.t(0))
        try f.chunk("newer promise", f.t(300))
        try f.drain()
        let ids = try f.conversationIDs()
        try f.summary(ids[0], body: #"{"title":"Old conversation"}"#)
        try f.summary(ids[1], body: #"{"title":"New conversation"}"#)
        try f.database.queue.write { db in
            try db.execute(sql: "INSERT INTO person(id,name,owner_named) VALUES(2,'Dana',1),(3,'Mike',1)")
            // IDs intentionally disagree with conversation chronology. Tie breaks use item ID.
            for (id, conversation, person, direction, due, kind, state, dup) in [
                (100, ids[0], 2, "i_owe", "2026-11-12", "promise", "none", nil as Int?),
                (1, ids[1], 2, "i_owe", "2026-11-12", "promise", "none", nil),
                (2, ids[1], 2, "i_owe", "2026-11-12", "promise", "none", nil),
                (3, ids[1], 2, "i_owe", "2026-11-12", "promise", "none", nil),
                (4, ids[1], 2, "i_owe", "2026-11-12", "promise", "none", nil),
                (5, ids[1], 2, "i_owe", "2026-11-12", "promise", "none", nil),
                (6, ids[1], 2, "i_owe", "2026-11-13", "promise", "none", nil),
                (7, ids[1], 3, "i_owe", "2026-11-12", "promise", "none", nil),
                (8, ids[1], 2, "owed_to_me", "2026-11-12", "promise", "none", nil),
                (9, ids[1], 2, "none", "2026-11-12", "promise", "none", nil),
                (10, ids[1], 2, "i_owe", "2026-11-12", "fact", "none", nil),
                (11, ids[1], 2, "i_owe", "2026-11-12", "promise", "dropped", nil),
                (12, ids[1], 2, "i_owe", "2026-11-12", "promise", "none", 1)
            ] {
                try db.execute(sql: """
                    INSERT INTO item(id,uid,conversation_id,run_id,kind,text,direction,person_id,due_date,confidence,owner_state,dup_of)
                    VALUES(?,?,?,1,?,?,?,?,?,'high',?,?)
                    """, arguments: [id,"p-\(id)",conversation,kind,"Stored words \(id).",direction,person,due,state,dup])
                try db.execute(sql: "INSERT INTO item_source(item_id,segment_id,start_time,end_time,quote) VALUES(?,1,?,?,'source')",
                               arguments: [id, f.t(conversation == ids[0] ? 0 : 300), f.t(conversation == ids[0] ? 5 : 305)])
            }
        }
        return f
    }

    func testDayDialogUsesFullStoredParagraphAndFirstTwoSectionLines() async throws {
        let f = try fixture()
        let day = DayLine.dayKey(for: Date(timeIntervalSince1970: Double(f.t(0))/1000), timeZone: .current)
        let paragraph = "A stored paragraph. " + String(repeating: "Every sentence must be spoken. ", count: 10)
        let body: [String: Any] = ["paragraph": paragraph, "sections": [["title": "Deck", "lines": [["text": "Stored section line.", "items": ["i1"]]]]]]
        let json = String(decoding: try JSONSerialization.data(withJSONObject: body), as: UTF8.self)
        try await f.database.queue.write { db in
            try db.execute(sql: "INSERT INTO summary(scope,scope_key,body,input_rev,run_id) VALUES('day',?,?,0,1)", arguments: [day,json])
        }
        let intent = ReadDayRecapIntent(day: DayEntity(id: day, line: "stale", paragraph: "stale"), database: f.database)
        let content = try await intent.content()
        XCTAssertEqual(content.dialogText, paragraph)
        XCTAssertEqual(content.page.sections.first?.lines.first?.text, "Stored section line.")
        XCTAssertTrue(content.header.contains("2 conversations"))
        _ = try await intent.perform()
    }

    func testDayWithoutRollupSaysNotWrittenYetAndHasNoBody() async throws {
        let f = try fixture()
        let intent = ReadDayRecapIntent(database: f.database)
        let content = try await intent.content()
        XCTAssertEqual(content.day, DayLine.dayKey(for: .now, timeZone: .current))
        XCTAssertEqual(content.dialogText, "Not written yet")
        XCTAssertNil(content.page.paragraph)
        XCTAssertTrue(content.page.sections.isEmpty)
        _ = try await intent.perform()
    }

    /// SIRI-DAY1: Siri's model gets the whole day, with the calendar date, so it never answers from one recap.
    func testDayToolTextHasDateSummarySectionsAndEveryConversationInOrder() async throws {
        let f = try fixture()
        let day = DayLine.dayKey(for: Date(timeIntervalSince1970: Double(f.t(0))/1000), timeZone: .current)
        let body: [String: Any] = ["paragraph": "Stored paragraph.", "sections": [["title": "Deck", "lines": [["text": "Stored section line.", "items": ["i1"]]]]]]
        let json = String(decoding: try JSONSerialization.data(withJSONObject: body), as: UTF8.self)
        try await f.database.queue.write { db in
            try db.execute(sql: "INSERT INTO summary(scope,scope_key,body,input_rev,run_id) VALUES('day',?,?,0,1)", arguments: [day,json])
        }
        let content = try await ReadDayRecapIntent(day: DayEntity(id: day, line: "", paragraph: ""), database: f.database).content()
        let text = content.toolText
        let date = SiriRecapContent.calendarDate(day)
        XCTAssertFalse(date.isEmpty)
        XCTAssertTrue(text.hasPrefix(date + ": 2 conversations"), text)
        XCTAssertTrue(text.contains("Summary: Stored paragraph."), text)
        XCTAssertTrue(text.contains("Deck:\n- Stored section line."), text)
        let old = try XCTUnwrap(text.range(of: "Old conversation")), new = try XCTUnwrap(text.range(of: "New conversation"))
        XCTAssertLessThan(old.lowerBound, new.lowerBound, "Conversations are listed oldest first")
        XCTAssertEqual(content.dialogText, "Stored paragraph.", "The spoken answer stays the paragraph")
    }

    func testDayWithoutSummaryNamesItsConversations() async throws {
        let f = try fixture()
        let when = Date(timeIntervalSince1970: Double(f.t(0))/1000)
        let content = try await ReadDayRecapIntent(date: when, database: f.database).content()
        XCTAssertEqual(content.day, DayLine.dayKey(for: when, timeZone: .current), "The date parameter picks the day")
        XCTAssertNil(content.page.paragraph)
        XCTAssertEqual(content.dialogText,
                       "Recap hasn't written the summary for \(content.page.title) yet. It has 2 conversations: Old conversation and New conversation.")
        XCTAssertTrue(content.toolText.contains("Summary: not written yet."), content.toolText)
        XCTAssertTrue(content.toolText.contains("Conversations:\n- "), content.toolText)
    }

    func testDayEntityLineUsesTheCalendarDateNotTodayOrYesterday() async throws {
        let f = try fixture()
        let day = DayLine.dayKey(for: Date(timeIntervalSince1970: Double(f.t(0))/1000), timeZone: .current)
        let days = try await DayEntityQuery(database: f.database).suggestedEntities()
        XCTAssertEqual(days.count, 1)
        XCTAssertTrue(days[0].line.hasPrefix(SiriRecapContent.calendarDate(day) + " · 2 conversations"), days[0].line)
        let zone = TimeZone(identifier: "America/New_York")!
        let now = Date(timeIntervalSince1970: 1_795_000_000)
        XCTAssertEqual(DayEntityQuery.relativeDays("What about yesterday?", now: now, timeZone: zone),
                       [DayLine.dayKey(daysBefore: 1, of: now, timeZone: zone)], "Relative words still find their day")
        XCTAssertEqual(DayEntityQuery.relativeDays("Today", now: now, timeZone: zone), [DayLine.dayKey(for: now, timeZone: zone)])
    }

    /// Codex on #316: an ongoing talk the builder holds as several open rows is one conversation for Siri,
    /// as it is on Today and in the day's count.
    func testDayListsAnOngoingTalkOnce() async throws {
        let f = try SearchFixture()
        for (index, start) in [Double(0), 200, 400].enumerated() { try f.chunk("part \(index)", f.t(start)) }
        try f.drain()
        let when = Date(timeIntervalSince1970: Double(f.t(0))/1000)
        let day = DayLine.dayKey(for: when, timeZone: .current)
        let closed = try await ReadDayRecapIntent(date: when, database: f.database).content()
        let groups = try await f.database.queue.read { try DayLine.conversationGroups($0, day: day) }
        let counts = try await f.database.queue.read { try DayLine.counts($0, day: day) }
        XCTAssertEqual(groups.count, counts.conversations)
        XCTAssertEqual(closed.conversations.count, counts.conversations)
        try await f.database.queue.write { try $0.execute(sql: "UPDATE conversation SET state='open'") }
        let open = try await ReadDayRecapIntent(date: when, database: f.database).content()
        let openCounts = try await f.database.queue.read { try DayLine.counts($0, day: day) }
        XCTAssertEqual(open.conversations.count, openCounts.conversations, "Siri lists the same cards the day counts")
    }

    func testRememberWithoutRollupSaysNothingToRememberInOneLine() async throws {
        let f = try fixture()
        let intent = RememberForDayIntent(database: f.database)
        let content = try await intent.content()
        XCTAssertEqual(content.day, DayLine.dayKey(for: .now, timeZone: .current))
        XCTAssertTrue(content.items.isEmpty)
        XCTAssertEqual(content.dialogText, "Nothing to remember today.")
        let past = try SiriRecapContent(database: f.database).remembered("2020-01-02", now: .now)
        XCTAssertTrue(past.dialogText.hasPrefix("Nothing to remember for "))
        _ = try await intent.perform()
    }

    func testPersonFiltersBeforeCappingAndReadsExactWordsWithoutCount() async throws {
        let f = try fixture(), intent = FollowUpsIntent(person: dana, database: f.database)
        let content = try await intent.content()
        XCTAssertEqual(content.rows.map(\.id), ["p-6","p-5","p-4","p-3","p-2"])
        XCTAssertEqual(content.dialogText, "Stored words 6.\nStored words 5.\nStored words 4.\nStored words 3.\nStored words 2.")
        XCTAssertTrue(content.rows.allSatisfy { $0.entity.person == "Dana" && $0.conversationTitle == "New conversation" })
        XCTAssertEqual(content.person?.id, "2", "A person's snippet opens that person's page")
        _ = try await intent.perform()
    }

    func testConversationStartWinsOverItemIDAndDayMetadataUsesPhoneZone() throws {
        let f = try fixture()
        let rows = try SiriRecapContent(database: f.database).rows(dueDay: "2026-11-13")
        XCTAssertEqual(rows.map(\.id), ["p-6"])
        try f.database.queue.write { db in try db.execute(sql: "DELETE FROM item WHERE id BETWEEN 2 AND 12") }
        let ordered = try SiriRecapContent(database: f.database).rows(personID: "2", timeZone: TimeZone(secondsFromGMT: -12*3600)!, locale: Locale(identifier: "en_US"))
        XCTAssertEqual(ordered.map(\.id), ["p-1","p-100"])
        let localDay = DayLine.dayKey(for: Date(timeIntervalSince1970: Double(f.t(300))/1000), timeZone: TimeZone(secondsFromGMT: -12*3600)!)
        XCTAssertEqual(ordered[0].entity.day, localDay)
        XCTAssertEqual(ordered[0].meta, ordered[0].weekday + " · New conversation")
    }

    func testDueDateMatchesSaidStringAcrossPeopleBeforeCapping() async throws {
        let f = try fixture()
        let intent = FollowUpsForDayIntent(day: DayEntity(id: "2026-11-12", line: "", paragraph: ""), database: f.database)
        let content = try await intent.content()
        XCTAssertEqual(content.rows.map(\.id), ["p-7","p-5","p-4","p-3","p-2"])
        XCTAssertEqual(content.rows.first?.entity.person, "Mike")
        XCTAssertNil(content.person, "A day's snippet has no person page to open")
        XCTAssertTrue(content.rows.allSatisfy { $0.entity.saidDate == "2026-11-12" })
        _ = try await intent.perform()
    }

    func testKeyDetailsReadTheDaysMarkedFactsAndNeverAPromise() async throws {
        let f = try fixture()
        let ids = try f.conversationIDs()
        let day = DayLine.dayKey(for: Date(timeIntervalSince1970: Double(f.t(300))/1000), timeZone: .current)
        let layout = RecapLayout(groups: [], auto: true, notes: ["p-10": .init(key: true), "p-1": .init(key: true), "p-9": .init(label: "Plain")])
        try await f.database.queue.write { db in
            try db.execute(sql: "UPDATE summary SET layout=? WHERE scope='conversation' AND scope_key=?", arguments: [layout.encoded(), String(ids[1])])
        }
        let content = try await KeyDetailsForDayIntent(day: DayEntity(id: day, line: "", paragraph: ""), database: f.database).content()
        XCTAssertEqual(content.rows, ["Stored words 10."])
        XCTAssertEqual(content.dialogText, "Stored words 10.")
        try await f.database.queue.write { db in try db.execute(sql: "UPDATE summary SET layout=NULL") }
        let empty = try SiriRecapContent(database: f.database).keyDetails(day: day)
        XCTAssertTrue(empty.rows.isEmpty)
    }

    func testTodayDefaultsInCurrentZoneAndEmptyDialogs() async throws {
        let f = try fixture()
        try await f.database.queue.write { db in try db.execute(sql: "DELETE FROM item") }
        let person = try await FollowUpsIntent(person: dana, database: f.database).content()
        XCTAssertEqual(person.dialogText, "No follow-ups for Dana.")
        let today = try await FollowUpsForDayIntent(database: f.database).content()
        XCTAssertEqual(today.title, "Today")
        XCTAssertEqual(today.dialogText, "Nothing due today.")
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-11-13T01:00:00Z"))
        let local = try SiriRecapContent(database: f.database).day(now: now, timeZone: TimeZone(secondsFromGMT: -5*3600)!)
        XCTAssertEqual(local.day, "2026-11-12")
        XCTAssertTrue(local.header.hasPrefix("Today"))
    }

    func testAmbientAndMergedConversationsExcluded() throws {
        let f = try fixture(), ids = try f.conversationIDs()
        try f.database.queue.write { db in
            try db.execute(sql: "UPDATE conversation SET ambient=1 WHERE id=?", arguments: [ids[1]])
            try db.execute(sql: "UPDATE conversation SET state='merged' WHERE id=?", arguments: [ids[0]])
        }
        XCTAssertTrue(try SiriRecapContent(database: f.database).followUps(person: dana).rows.isEmpty)
    }

    @MainActor func testRowTapReusesConversationRouteAndFocusesStoredLineWithoutPlaying() async throws {
        let f = try fixture()
        try await f.database.queue.write { db in
            try db.execute(sql: "UPDATE item_source SET start_time=? WHERE item_id=6", arguments: [f.t(301)])
        }
        let row = try XCTUnwrap(SiriRecapContent(database: f.database).followUps(person: dana).rows.first)
        defer { SiriOpening.shared.consumed() }
        _ = try await OpenFollowUpConversationIntent(followUp: row.entity, database: f.database).perform()
        guard case .conversation(let entity) = SiriOpening.shared.destination else { return XCTFail("Expected the existing conversation destination") }
        XCTAssertEqual(entity.id, row.conversationID)
        XCTAssertEqual(SiriOpening.shared.line?.segmentID, row.anchor?.segmentID)
        XCTAssertEqual(SiriOpening.shared.line?.startTime, f.t(300), "A source beginning inside a chunk focuses that chunk")
        let chunk = TranscriptChunk(id: 1, segmentID: 1, start: Double(f.t(300))/1000, end: Double(f.t(305))/1000, text: "newer promise", audioPath: "")
        let focus = RecapLineFocus(segmentID: 1, startMilliseconds: f.t(300))
        XCTAssertEqual(SearchOpening.focusedLine(in: [chunk], focus: focus), chunk.id)
        SiriOpening.shared.open(.day("2026-11-12"))
        XCTAssertNil(SiriOpening.shared.line)
    }

    func testShortcutCountLeavesRoomForRemainingApprovedSlices() {
        // Slice 5 adds one question shortcut with two phrases.
        XCTAssertEqual(RecapShortcuts.appShortcuts.count, 8)
        XCTAssertLessThanOrEqual(RecapShortcuts.appShortcuts.count + 2, 10)
    }
}
