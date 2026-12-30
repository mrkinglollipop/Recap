import XCTest
@testable import Recap

/// Back-to-back events share one cut. Searching for each edge separately can pick two pauses minutes apart.
final class SharedCalendarEdgeTests: XCTestCase {
    private func minute(_ value: Double) -> Int64 { Int64(value * 60_000) }

    /// Lines of 8 s every 10 s, with 60 s pauses at the given minutes.
    private func chunks(until end: Double, pausesAt pauses: [Double]) -> [ConversationBuilder.Chunk] {
        var list: [ConversationBuilder.Chunk] = []
        var start: Int64 = 0
        var id: Int64 = 1
        while start + 8_000 <= minute(end) {
            list.append(.init(id: id, segmentID: 1, segmentUID: "s", start: start, end: start + 8_000))
            id += 1
            start += 10_000
            if let pause = pauses.first(where: { start < minute($0) && minute($0) <= start + 10_000 }) {
                start = minute(pause) + 60_000
            }
        }
        return list
    }

    func testBackToBackEventsGetOneCutAtTheirSharedEdge() {
        // Event A 0 to 60, event B 60 to 120. Pauses 4 min before and 6 min after the shared edge.
        let lines = chunks(until: 120, pausesAt: [56, 66])
        let events = [ConversationHints.Event(id: 1, start: 0, end: minute(60)), .init(id: 2, start: minute(60), end: minute(120))]
        let plan = ConversationHints.plan(chunks: lines, events: events, calls: [])
        XCTAssertEqual(plan.calendar.count, 1)
        let cut = plan.calendar.first.map { lines[$0].start } ?? 0
        XCTAssertEqual(cut, minute(57), "the nearer pause wins when both are as long")
    }

    func testEventsWithAGapBetweenThemKeepTheirOwnEdges() {
        let lines = chunks(until: 120, pausesAt: [56, 75])
        let events = [ConversationHints.Event(id: 1, start: 0, end: minute(55)), .init(id: 2, start: minute(75), end: minute(120))]
        let plan = ConversationHints.plan(chunks: lines, events: events, calls: [])
        XCTAssertEqual(plan.calendar.count, 2)
    }
}
