import XCTest
@testable import Recap

final class TranscriptTimestampTests: XCTestCase {
    private let utc = TimeZone(secondsFromGMT: 0)!
    private func instant(_ iso: String) -> Date { ISO8601DateFormatter().date(from: iso)! }
    func testCrossesMidnight() {
        let start = instant("2026-11-13T23:59:30Z")
        XCTAssertEqual(TranscriptTimestamp.clock(start, timeZone: utc, locale: Locale(identifier: "en_GB")), "23:59")
        XCTAssertEqual(TranscriptTimestamp.clock(start.addingTimeInterval(90), timeZone: utc, locale: Locale(identifier: "en_GB")), "00:01")
    }
    func testExplicitConversationZoneAnd24HourLocale() {
        let at = instant("2026-11-13T14:14:00Z")
        XCTAssertEqual(TranscriptTimestamp.clock(at, timeZone: TimeZone(identifier: "Asia/Tokyo")!, locale: Locale(identifier: "en_GB")), "23:14")
        XCTAssertEqual(TranscriptTimestamp.clock(at, timeZone: utc, locale: Locale(identifier: "en_GB")), "14:14")
    }
    func testUSClockAndImports() {
        let line = TranscriptChunk(id: 1, segmentID: 1, start: instant("2026-11-13T14:14:00Z").timeIntervalSince1970, end: 0, text: "Words", audioPath: "")
        var c = RecapConversation(id: "import", startMilliseconds: Int64((line.start - 65) * 1000), endMilliseconds: Int64(line.start * 1000), lines: [line], importID: 1)
        let label = TranscriptTimestamp.label(for: line, in: c, timeZone: TimeZone(identifier: "America/New_York")!, locale: Locale(identifier: "en_US"))!
        XCTAssertEqual(label.replacingOccurrences(of: "\u{202f}", with: " "), "9:14 AM")
        c.timeKnown = false
        XCTAssertEqual(TranscriptTimestamp.label(for: line, in: c), "1:05")
        c.estimated = true
        XCTAssertNil(TranscriptTimestamp.label(for: line, in: c))
        XCTAssertFalse(RecapMarkdown.recap(c, detail: .init()).contains("**"))
        c.estimated = false
        XCTAssertTrue(RecapMarkdown.recap(c, detail: .init()).contains("**1:05** Words"))
    }
}

@MainActor final class TranscriptTapTests: XCTestCase {
    func testPlayingLinePausesResumesAtStoppedPositionAndOtherLineSeeks() {
        let a = TranscriptChunk(id: 1, segmentID: 1, start: 110, end: 130, text: "First", audioPath: "")
        let b = TranscriptChunk(id: 2, segmentID: 1, start: 135, end: 150, text: "Second", audioPath: "")
        let c = RecapConversation(id: "c", startMilliseconds: 100_000, endMilliseconds: 160_000, lines: [a,b])
        let p = RecapPlayer(conversation: c, playback: nil)
        p.tap(a); XCTAssertTrue(p.isPlaying); XCTAssertEqual(p.elapsed, 10)
        p.advance(seconds: 3)
        p.tap(a); XCTAssertFalse(p.isPlaying); XCTAssertEqual(p.elapsed, 13)
        p.advance(seconds: 7); XCTAssertEqual(p.elapsed, 13)
        p.tap(a); XCTAssertTrue(p.isPlaying); XCTAssertEqual(p.elapsed, 13)
        p.tap(b); XCTAssertTrue(p.isPlaying); XCTAssertEqual(p.elapsed, 35)
        p.tap(b); XCTAssertFalse(p.isPlaying)
        p.tap(a); XCTAssertTrue(p.isPlaying); XCTAssertEqual(p.elapsed, 10)
        p.pause()
    }
}

final class TranscriptCitationTimestampTests: XCTestCase {
    func testImportCitationUsesOffsetOrNoTimeWhenTimingIsUnknown() {
        var source = AskStore.Source(ref: "a1", segmentID: 1, segmentUID: "import", startTime: 165_000, endTime: 170_000, quote: "Words", conversationID: 1, conversationTitle: "Import", conversationStart: 100_000, timeKnown: false)
        XCTAssertEqual(source.citationLabel, "Import · 1:05")
        source.estimated = true
        XCTAssertEqual(source.citationLabel, "Import")
        source.estimated = false; source.timeKnown = true
        XCTAssertEqual(source.citationLabel, "Import · " + Date(timeIntervalSince1970: 165).formatted(date: .omitted, time: .shortened))
    }
}
