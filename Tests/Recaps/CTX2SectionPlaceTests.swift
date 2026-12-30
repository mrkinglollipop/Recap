import XCTest
@testable import Recap

/// CTX2: a stop that holds only part of a conversation puts its map by the section said there, or nowhere new.
final class CTX2SectionPlaceTests: XCTestCase {
    private typealias Section = RecapSummaryContent.Section
    private typealias Point = RecapSummaryContent.Point

    private func point(_ id: String, _ span: ClosedRange<Int64>?) -> Point {
        Point(id: id, text: id, attribution: nil, moment: nil, spoken: span)
    }

    func testTheMapGoesUnderTheOnlySectionSaidDuringTheStop() {
        let drive = Section(id: "drive", title: "On the way", points: [point("a", 0...50)])
        let visit = Section(id: "visit", title: "Appointment", points: [point("b", 120...150), point("c", 160...170)])
        let after = Section(id: "after", title: "Later", points: [point("d", 400...410), point("e", nil)])
        XCTAssertEqual(RecapSummaryContent.section(during: 100...200, in: [drive, visit, after]), "visit")
    }

    func testNoSectionWhenTimesAreMissingSplitOrEverythingHappenedThere() {
        let untimed = [Section(id: "one", title: "", points: [point("a", nil)]), Section(id: "two", title: "", points: [point("b", nil)])]
        XCTAssertNil(RecapSummaryContent.section(during: 100...200, in: untimed), "no item times: the header row")
        let straddling = [Section(id: "one", title: "", points: [point("a", 90...120)]), Section(id: "two", title: "", points: [point("b", 300...310)])]
        XCTAssertNil(RecapSummaryContent.section(during: 100...200, in: straddling), "a point said partly elsewhere does not fit")
        let both = [Section(id: "one", title: "", points: [point("a", 110...120)]), Section(id: "two", title: "", points: [point("b", 130...140)]),
                    Section(id: "three", title: "", points: [point("c", 300...310)])]
        XCTAssertNil(RecapSummaryContent.section(during: 100...200, in: both), "two sections fit: never guess")
        let all = [Section(id: "one", title: "", points: [point("a", 110...120)])]
        XCTAssertNil(RecapSummaryContent.section(during: 100...200, in: all), "the whole recap happened there: the header row")
    }

    func testAnOpenStopRunsOn() {
        let open = PlaceStore.ConversationPlace(placeID: 1, name: nil, latitude: 0, longitude: 0, start: 100, end: nil)
        XCTAssertTrue(open.stay.contains(10_000))
        XCTAssertFalse(open.stay.contains(99))
    }
}
