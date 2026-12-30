import XCTest
@testable import Recap

/// Home refinement, part 2: the day page's layer models. Section caps, the one stat line, stays worded against the day
/// shown (B2, B3), the one duration format (B5, B6) and the no-AI "So far" timeline. Behaviour, not wording or pixels.
final class HomeRefinementDayPageTests: XCTestCase {
    private let zone = TimeZone(secondsFromGMT: 0)!
    private let locale = Locale(identifier: "en_US")
    private let day = "2026-11-18"
    private var bounds: Range<Int64> { DayLine.dayBounds(day, timeZone: zone)! }
    private func at(_ hour: Double, dayOffset: Int = 0) -> Int64 { bounds.lowerBound + Int64((Double(dayOffset) * 24 + hour) * 3_600_000) }
    private func date(_ ms: Int64) -> Date { Date(timeIntervalSince1970: Double(ms) / 1000) }
    private func clock(_ ms: Int64) -> String {
        date(ms).formatted(Date.FormatStyle(date: .omitted, time: .shortened, locale: locale, timeZone: zone))
    }

    // MARK: Section caps (D5)

    /// Catches a heavy day changing shape: a section shows at most its cap until expanded, then everything, and a
    /// section at or under its cap draws no "Show all".
    func testSectionsStopAtTheirCapUntilExpanded() {
        XCTAssertEqual(DaySectionCap.shown(12, cap: DaySectionCap.remember, expanded: false), DaySectionCap.remember)
        XCTAssertEqual(DaySectionCap.hidden(12, cap: DaySectionCap.remember, expanded: false), 12 - DaySectionCap.remember)
        XCTAssertEqual(DaySectionCap.shown(12, cap: DaySectionCap.narrative, expanded: true), 12)
        XCTAssertEqual(DaySectionCap.hidden(12, cap: DaySectionCap.narrative, expanded: true), 0)
        for count in 0...DaySectionCap.narrative {
            XCTAssertEqual(DaySectionCap.shown(count, cap: DaySectionCap.narrative, expanded: false), count)
            XCTAssertEqual(DaySectionCap.hidden(count, cap: DaySectionCap.narrative, expanded: false), 0)
        }
        XCTAssertEqual(DaySectionCap.shown(-1, cap: 3, expanded: false), 0)
        XCTAssertLessThan(DaySectionCap.remember, DaySectionCap.narrative, "the first screen keeps three things to remember")
    }

    // MARK: Stat line (B1, 1.8, 2.1)

    /// Catches totals split across rows or repeated: conversations, time and places come first, in that order, then wake
    /// and sleep; places only when there are any; "so far" only on the time; nothing at all for a day with no counts.
    func testTheStatLineHoldsEveryTotalOnce() {
        let counts = DayLine.Counts(conversations: 5, minutes: 607, places: 2)
        let sleep = SleepWindow.Day(wake: date(at(3.07)), sleep: date(at(1.57, dayOffset: 1)))
        let line = DayStatLine.make(counts: counts, soFar: false, sleep: sleep, day: day, timeZone: zone, locale: locale)
        XCTAssertEqual(line.items.map(\.kind), [.conversations, .time, .places, .up, .asleep])
        XCTAssertEqual(Set(line.items.map(\.kind)).count, line.items.count, "each total once")
        XCTAssertTrue(line.items[1].text.hasPrefix(DayLine.length(minutes: 607)), "the one duration format")
        XCTAssertTrue(line.items[3].text.contains(clock(at(3.07))))

        let live = DayStatLine.make(counts: counts, soFar: true, sleep: nil, day: day, timeZone: zone, locale: locale)
        XCTAssertNotEqual(live.items[1].text, line.items[1].text, "a growing day says its time is so far")
        XCTAssertEqual(live.items[0], line.items[0], "only the time changes")

        let noPlaces = DayStatLine.make(counts: DayLine.Counts(conversations: 1, minutes: 3, places: 0), soFar: false, sleep: nil, day: day)
        XCTAssertEqual(noPlaces.items.map(\.kind), [.conversations, .time])
        XCTAssertTrue(DayStatLine.make(counts: nil, soFar: false, sleep: nil, day: day).isEmpty)
        XCTAssertTrue(DayStatLine.make(counts: DayLine.Counts(conversations: 0, minutes: 0, places: 0), soFar: false, sleep: nil, day: day).isEmpty)
        XCTAssertFalse(line.spoken.isEmpty)
    }

    /// The page draws the stat line once, under the title and before the summary, and the summary slot says when it is
    /// written while there is none.
    func testThePageOrderIsTitleStatsThenTheDaySentence() {
        var content = DayPageContent(title: "Yesterday", meta: "", paragraph: nil, sections: [])
        content.counts = DayLine.Counts(conversations: 2, minutes: 40, places: 1)
        let elements = DayPageElement.elements(content, timeZone: zone, locale: locale)
        guard elements.count == 3, case .title = elements[0], case .stats = elements[1], elements[2] == .pending else {
            return XCTFail("\(elements)")
        }
        content = DayPageContent(title: "Yesterday", meta: "", paragraph: "p", sections: [], counts: content.counts)
        XCTAssertEqual(DayPageElement.elements(content).last, .paragraph("p"))
        XCTAssertFalse(DayPageElement.elements(content).contains(.pending))
    }

    // MARK: Stays against the day shown (B2, B3)

    private func context(now: Int64) -> DayPlacesFormat.Context {
        DayPlacesFormat.Context(day: day, now: date(now), timeZone: zone, locale: locale)!
    }

    /// B3: on a day that has ended an open stay did not last until "now"; it is worded from its start, not as running.
    func testAnOpenStayOnAPastDayIsNotNow() {
        let past = context(now: at(12, dayOffset: 1))
        let text = DayPlacesFormat.time(start: at(15.1), end: nil, context: past)
        XCTAssertFalse(text.localizedCaseInsensitiveContains("now"), text)
        XCTAssertTrue(text.contains(clock(at(15.1))), text)
        XCTAssertNotEqual(text, DayPlacesFormat.time(start: at(15.1), end: nil, context: context(now: at(20))), "today it is still going on")
    }

    /// B2: a stay that began before the day shown never prints its start bare, which on today read as a time still to come.
    func testAStayFromTheNightBeforeIsNotAStartTimeToday() {
        let today = context(now: at(14))
        let open = DayPlacesFormat.time(start: at(15.1, dayOffset: -1), end: nil, context: today)
        XCTAssertTrue(open.localizedCaseInsensitiveContains("yesterday"), open)
        let bare = DayPlacesFormat.time(start: at(15.1), end: nil, context: today)
        XCTAssertNotEqual(open, bare)
        // Ended during the day: only its end belongs to this day.
        let ended = DayPlacesFormat.time(start: at(15.1, dayOffset: -1), end: at(8), context: today)
        XCTAssertTrue(ended.contains(clock(at(8))), ended)
        XCTAssertFalse(ended.contains(clock(at(15.1))), ended)
        // From before the day to after it: the whole day, no times.
        let whole = DayPlacesFormat.time(start: at(20, dayOffset: -1), end: at(2, dayOffset: 1), context: context(now: at(12, dayOffset: 2)))
        XCTAssertFalse(whole.contains(clock(at(20, dayOffset: -1))), whole)
        XCTAssertFalse(whole.contains(clock(at(2, dayOffset: 1))), whole)
        // Inside the day: both ends.
        let inside = DayPlacesFormat.time(start: at(14.4), end: at(15.1), context: today)
        XCTAssertFalse(inside.localizedCaseInsensitiveContains("now"), inside)
    }

    /// Each stay of a place's row is worded against the day; the later ones continue the first.
    func testAPlaceRowWordsEveryStayAgainstTheDay() {
        let stop = PlaceStore.DayStop(id: 1, number: 1, placeID: 1, name: "Home", latitude: 0, longitude: 0, start: nil, end: nil,
                                      conversationIDs: [1, 2], voices: [],
                                      stays: [PlaceStore.Stay(start: at(19, dayOffset: -1), end: at(14.25)), PlaceStore.Stay(start: at(15.1), end: nil)])
        let detail = DayPlacesFormat.detail(stop, context: context(now: at(12, dayOffset: 1)))
        XCTAssertFalse(detail.localizedCaseInsensitiveContains("now"), detail)
        XCTAssertTrue(detail.contains(clock(at(14.25))) && detail.contains(clock(at(15.1))), detail)
        XCTAssertTrue(detail.hasSuffix(DayPlacesFormat.conversations(2)), detail)
    }

    /// Stays read in time order no matter how they arrive, with the later one as a return. A place with no
    /// conversations does not say so in its row; its own section says so once.
    func testAPlaceLeftAndReturnedToReadsInOrderAndStatesNoEmptyCount() {
        let left = PlaceStore.Stay(start: at(17, dayOffset: -1), end: at(14.25))
        let back = PlaceStore.Stay(start: at(15.1), end: nil)
        let today = context(now: at(16.5))
        for stays in [[left, back], [back, left]] {
            let stop = PlaceStore.DayStop(id: 1, number: 1, placeID: 1, name: "Home", latitude: 0, longitude: 0, start: nil, end: nil,
                                          conversationIDs: [], voices: [], stays: stays)
            let detail = DayPlacesFormat.detail(stop, context: today)
            let leftAt = detail.range(of: clock(at(14.25))), backAt = detail.range(of: clock(at(15.1)))
            XCTAssertNotNil(leftAt, detail); XCTAssertNotNil(backAt, detail)
            if let leftAt, let backAt { XCTAssertLessThan(leftAt.lowerBound, backAt.lowerBound, "the stays read in time order: \(detail)") }
            XCTAssertTrue(detail.contains("back "), "the later stay reads as a return: \(detail)")
            XCTAssertFalse(detail.localizedCaseInsensitiveContains("conversation"), "no empty count in the row: \(detail)")
        }
        let one = PlaceStore.DayStop(id: 2, number: 2, placeID: 2, name: "Shop", latitude: 0, longitude: 0, start: at(14.5), end: at(14.9),
                                     conversationIDs: [7], voices: [])
        XCTAssertTrue(DayPlacesFormat.detail(one, context: today).hasSuffix(DayPlacesFormat.conversations(1)))
    }

    // MARK: One duration format (B5, B6)

    /// B5: a position an hour or more into a recording carries its hours ("449:12" was 7 h 29 min); under an hour it
    /// stays m:ss. B6: a length in words is the one Home format, never "434min".
    func testLongRecordingsReadInHoursAndMinutes() {
        let long: TimeInterval = 7 * 3600 + 29 * 60 + 12
        XCTAssertEqual(recapClock(long).split(separator: ":").count, 3, recapClock(long))
        XCTAssertTrue(recapClock(long).hasPrefix("7:"), recapClock(long))
        XCTAssertEqual(recapClock(3 * 60 + 5).split(separator: ":").count, 2)
        XCTAssertEqual(recapClock(-5), recapClock(0))
        XCTAssertEqual(DayLine.length(duration: 434 * 60 + 30), DayLine.length(minutes: 434))
        XCTAssertNotEqual(DayLine.length(duration: 434 * 60), "434min")
        XCTAssertEqual(DayLine.length(duration: 59), DayLine.length(minutes: 0))
    }

    // MARK: So far (no AI)

    private func talk(from start: Int64, to end: Int64, lines: [(Int64, Int64)], id: Int64 = 7, place: String? = "Home") -> RecapConversation {
        var card = RecapConversation(id: "talk-\(id)", startMilliseconds: start, endMilliseconds: end,
                                     lines: lines.enumerated().map { index, span in
                                         TranscriptChunk(id: Int64(index + 1), segmentID: 1, start: Double(span.0) / 1000, end: Double(span.1) / 1000,
                                                         text: "words", audioPath: "a.m4a")
                                     })
        card.conversationID = id
        card.isOpen = true
        card.placeName = place
        return card
    }

    /// Catches a timeline that asks for anything new: it is built from the open talk's own lines and the rows' stored
    /// facts, one block per clock hour across the talk, with the talk in each hour and who was heard, and it holds only
    /// talks still going on.
    func testSoFarIsBuiltFromWhatIsAlreadyKnown() throws {
        // Quarter hours and eighths are exact in milliseconds, so the seconds below are exact too.
        let card = talk(from: at(9.5), to: at(12.25), lines: [(at(9.5), at(9.75)), (at(10.25), at(10.5)), (at(12), at(12.125))])
        var closed = talk(from: at(7), to: at(8), lines: [(at(7), at(7.5))], id: 8)
        closed.isOpen = false
        let facts = DaySoFar.Facts(rows: [.init(id: 7, start: at(9.5), end: at(12.25), place: "Home", event: "Standup")],
                                   voices: [.init(start: at(10.2), name: "Nora"), .init(start: at(10.3), name: "nora"),
                                            .init(start: at(12.1), name: "Jen")])
        let soFar = DaySoFar.make([closed, card], facts: facts, timeZone: zone)
        XCTAssertEqual(soFar.talks.map(\.id), [card.listKey], "only the talk still going on")
        let blocks = try XCTUnwrap(soFar.talks.first?.blocks)
        XCTAssertEqual(blocks.map(\.start), [at(9.5), at(10), at(11), at(12)], "one block per clock hour")
        XCTAssertEqual(blocks.last?.end, at(12.25))
        XCTAssertEqual(blocks.map(\.talkSeconds), [900, 900, 0, 450], "the talk in each hour, from its lines")
        XCTAssertEqual(blocks[1].people, ["Nora"], "each person once")
        XCTAssertEqual(blocks[3].people, ["Jen"])
        XCTAssertEqual(blocks[0].events, ["Standup"])
        XCTAssertEqual(blocks[0].places, [], "the talk's own place is not repeated per hour")
        XCTAssertEqual(soFar.talks.first?.minutes, DayLine.minutes(startMilliseconds: at(9.5), endMilliseconds: at(12.25)))
        XCTAssertNotEqual(DaySoFar.detail(blocks[2]), DaySoFar.detail(blocks[1]), "a quiet hour reads differently")
    }

    /// Catches a short meeting repeated under every hour of a long talk: a linked event shows only in the hours it
    /// overlaps, and one with unknown bounds shows once, in the first hour.
    func testSoFarShowsALinkedEventOnlyWhereItOverlaps() throws {
        let card = talk(from: at(9), to: at(12), lines: [(at(9), at(9.25))])
        let bounded = DaySoFar.Facts(rows: [.init(id: 7, start: at(9), end: at(12), place: nil, event: "Standup",
                                                  eventStart: at(10.25), eventEnd: at(10.75))])
        let blocks = try XCTUnwrap(DaySoFar.make([card], facts: bounded, timeZone: zone).talks.first?.blocks)
        XCTAssertEqual(blocks.map(\.start), [at(9), at(10), at(11)])
        XCTAssertEqual(blocks.map(\.events), [[], ["Standup"], []], "the 30-minute event is in one hour only")
        let unknown = DaySoFar.Facts(rows: [.init(id: 7, start: at(9), end: at(12), place: nil, event: "Standup")])
        let fallback = try XCTUnwrap(DaySoFar.make([card], facts: unknown, timeZone: zone).talks.first?.blocks)
        XCTAssertEqual(fallback.map(\.events), [["Standup"], [], []], "unknown bounds: once, in the first hour")
    }

    /// The timeline disappears with the real summary: a written day shows none, and a day with nothing going on shows none.
    func testSoFarGoesOnceTheDayIsWrittenOrNothingIsGoingOn() {
        var closed = talk(from: at(7), to: at(8), lines: [(at(7), at(7.5))])
        closed.isOpen = false
        XCTAssertTrue(DaySoFar.make([closed], timeZone: zone).isEmpty)
        var written = talk(from: at(9), to: at(10), lines: [(at(9), at(9.5))])
        written.aiTitle = "Deck plans"; written.aiGist = "Cedar boards."
        XCTAssertTrue(DaySoFar.make([written], timeZone: zone).isEmpty, "a talk with its recap is not provisional")
        XCTAssertEqual(DaySoFar.make([talk(from: at(9), to: at(9), lines: [])], timeZone: zone).talks.first?.blocks, [], "no span, no hours")
    }
}
