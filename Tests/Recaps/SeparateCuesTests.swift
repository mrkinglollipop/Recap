import XCTest
@testable import Recap

/// SEP2: Separate shows landmarks for a long conversation that starts at a workshop, visits a print fair,
/// and ends back at the workshop.
final class SeparateCuesTests: XCTestCase {
    private let minute: Int64 = 60_000
    private func at(_ hour: Int, _ min: Int) -> Int64 { Int64(hour * 60 + min) * minute }

    /// Lines every minute, with a 45 s pause at arrival and departure.
    private var lines: [SeparateCues.Line] {
        var result: [SeparateCues.Line] = []
        var t = at(9, 12)
        while t < at(11, 5) {
            let pause: Int64 = (t == at(9, 34) || t == at(10, 24)) ? 45_000 : 5_000
            result.append(.init(start: t, end: t + minute - pause))
            t += minute
        }
        return result
    }

    func testPrintFairSuggestsArrivalAndReturn() {
        let stays = [SeparateCues.Stay(name: "Workshop", arrival: nil, departure: at(9, 33)),
                     .init(name: "Print Hall", arrival: at(9, 35), departure: at(10, 23)),
                     .init(name: "Workshop", arrival: at(10, 25), departure: nil)]
        let events = [SeparateCues.Event(title: "Print fair", start: at(9, 38), end: at(10, 19))]
        let lines = self.lines
        let cues = SeparateCues.build(lines: lines, stays: stays, events: events)

        XCTAssertEqual(cues.map(\.kind), [.left("Workshop"), .arrived("Print Hall"), .eventStarts("Print fair"),
                                          .eventEnds("Print fair"), .left("Print Hall"), .arrived("Workshop")])
        let suggested = cues.filter { $0.cutLine != nil }
        // One suggestion per moment: the arrival wins over the departure and the calendar start beside it.
        XCTAssertEqual(suggested.map(\.kind), [.arrived("Print Hall"), .arrived("Workshop")])
        // Each snaps to the line after the real pause, not to the clock.
        XCTAssertEqual(suggested.compactMap(\.cutLine).map { lines[$0].start }, [at(9, 35), at(10, 25)])
    }

    func testPrintFairGuideHasAPlaceSectionForEachStay() {
        let stays = [SeparateCues.Stay(name: "Workshop", arrival: nil, departure: at(9, 33)),
                     .init(name: "Print Hall", arrival: at(9, 35), departure: at(10, 23)),
                     .init(name: "Workshop", arrival: at(10, 25), departure: nil)]
        let events = [SeparateCues.Event(title: "Print fair", start: at(9, 38), end: at(10, 19))]
        let lines = self.lines
        let guide = SeparateCues.guide(lines: lines, stays: stays, events: events)
        let studio = lines.firstIndex { $0.start == at(9, 35) }!, home = lines.firstIndex { $0.start == at(10, 25) }!

        XCTAssertEqual(guide.sections, [.init(name: "Workshop", first: 0, last: studio - 1),
                                        .init(name: "Print Hall", first: studio, last: home - 1),
                                        .init(name: "Workshop", first: home, last: lines.count - 1)])
        XCTAssertEqual(guide.suggested, [studio, home])
        // "Left Workshop" (09:33) sits below the 09:32 line, before the studio's header. Arrivals are headers, not notes.
        XCTAssertEqual(guide.notesAfter[studio - 3]?.map(\.kind), [.left("Workshop")])
        XCTAssertNil(guide.notesAfter.values.joined().first { if case .arrived = $0.kind { true } else { false } })
        XCTAssertTrue(guide.opensTurn(studio))
        XCTAssertEqual(guide.section(of: studio + 5)?.name, "Print Hall")
    }

    func testNoStoredPlacesNoSections() {
        let guide = SeparateCues.guide(lines: lines, stays: [], events: [])
        XCTAssertTrue(guide.sections.isEmpty)
        XCTAssertTrue(guide.suggested.isEmpty)
    }

    func testQuietStretchesAndEdges() {
        let lines: [SeparateCues.Line] = [.init(start: at(13, 8), end: at(13, 18)), .init(start: at(13, 24), end: at(13, 38)),
                                          .init(start: at(13, 39), end: at(13, 48))]
        // An arrival a minute in is at the edge: nothing to cut there.
        let cues = SeparateCues.build(lines: lines, stays: [.init(name: "Office", arrival: at(13, 9), departure: nil)], events: [])
        XCTAssertEqual(cues.map(\.kind), [.quiet(6)])
        XCTAssertNil(cues[0].cutLine, "A quiet stretch is a cue, not a suggested cut")
    }

    func testNoLinesNoCues() {
        XCTAssertTrue(SeparateCues.build(lines: [], stays: [.init(name: "Workshop", arrival: 0, departure: nil)], events: []).isEmpty)
    }
}
