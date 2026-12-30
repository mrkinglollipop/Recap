import XCTest
import SwiftUI
import GRDB
@testable import Recap

final class MCPRecapLinkTests: XCTestCase {
    private func url(_ path: String) -> URL { URL(string: RecapIdentity.urlScheme + "://" + path)! }
    func testConversationParses() { XCTAssertEqual(MCPRecapLink.destination(url: url("conversation?id=41")), .conversation(41)) }
    func testDayParses() { XCTAssertEqual(MCPRecapLink.destination(url: url("day?date=2026-11-13")), .day("2026-11-13")) }
    func testWeekParses() { XCTAssertEqual(MCPRecapLink.destination(url: url("week?date=2026-11-09")), .week("2026-11-09")) }
    func testPersonParses() { XCTAssertEqual(MCPRecapLink.destination(url: url("person?id=2")), .person(2)) }
    func testTopicParses() { XCTAssertEqual(MCPRecapLink.destination(url: url("topic?id=3")), .topic(3)) }
    func testMalformedAndUnknownLinksOpenNothing() throws {
        for path in ["conversation", "conversation?id=", "person?id=no", "topic?id=-1", "day?date=2026-02-30", "week?day=2026-11-09", "unknown?id=1", "conversation?id=1&id=2"] {
            XCTAssertNil(MCPRecapLink.destination(url: url(path)), path)
        }
        XCTAssertNil(MCPRecapLink.destination(url: URL(string: "https://conversation?id=1")!))
        let database = try RecapDatabase(path: ":memory:")
        for path in ["conversation?id=999", "person?id=999", "topic?id=999", "day?date=2026-11-13", "week?date=2026-11-09"] {
            XCTAssertNil(try MCPRecapLink.target(url: url(path), database: database), path)
        }
    }
    @MainActor func testDestinationSelectsItsTabAndRetainsColdLaunchRequest() {
        let router = SiriOpening()
        router.open(.person(2))
        XCTAssertEqual(router.tab, 1)
        guard case .person(2)? = router.destination else { return XCTFail("Retain person until the tab appears") }
        router.consumed()
        XCTAssertEqual(router.tab, 1, "Tab selection survives a page consuming the request")
        router.open(.topic(3))
        XCTAssertEqual(router.tab, 2)
        router.open(.day("2026-11-13"))
        XCTAssertEqual(router.tab, 0)
    }
    private func fixture() throws -> SearchFixture {
        let f = try SearchFixture()
        try f.chunk("The MCP link opens this conversation.", f.t(0), f.t(30), announce: false)
        let day = DayLine.dayKey(for: Date(timeIntervalSince1970: Double(f.t(0))/1000), timeZone: .current)
        try f.database.queue.write { db in
            try db.execute(sql: "INSERT INTO conversation(id,start_time,end_time,day,state) VALUES(41,?,?,?,'closed')", arguments: [f.t(0), f.t(30), day])
            try db.execute(sql: "INSERT INTO person(id,name,owner_named) VALUES(2,'Dana',1)")
            try db.execute(sql: "INSERT INTO thread(id,title,owner_named) VALUES(3,'Deck',1)")
        }
        try f.summary(41, body: #"{"title":"MCP destination","gist":"This is the linked conversation."}"#)
        return f
    }
    func testExistingRecordsResolveToNativeDestinations() throws {
        let f = try fixture()
        guard case .person(2)? = try MCPRecapLink.target(url: url("person?id=2"), database: f.database) else { return XCTFail("person") }
        guard case .topic(3)? = try MCPRecapLink.target(url: url("topic?id=3"), database: f.database) else { return XCTFail("topic") }
        let day = DayLine.dayKey(for: Date(timeIntervalSince1970: Double(f.t(0))/1000), timeZone: .current)
        guard case .day(let key)? = try MCPRecapLink.target(url: url("day?date=" + day), database: f.database) else { return XCTFail("day") }
        XCTAssertEqual(key, day)
    }
    @MainActor func testOpeningConversationLinkShowsThatConversation() async throws {
        let f = try fixture()
        let cards = try TranscriptRepository(database: f.database, root: FileManager.default.temporaryDirectory, rewriteAfterCommit: false).recapConversations()
        let router = SiriOpening()
        let home = RecapsList(conversations: cards, updatedAt: nil, playback: nil, sample: false, siriOpening: router)
            .environment(\.horizontalSizeClass, .compact)
        try await LiveAccessibility.host(home, size: CGSize(width: 466, height: 678)) { view in
            XCTAssertTrue(MCPRecapLink.open(self.url("conversation?id=41"), database: f.database, router: router))
            try await Task.sleep(for: .milliseconds(900))
            let nodes = LiveAccessibility.elements(in: view)
            XCTAssertTrue(nodes.contains { $0.label == "Playback position" }, "Conversation detail is visible: \(nodes)")
            XCTAssertTrue(nodes.contains { $0.label.contains("MCP destination") }, "The linked title is visible")
            XCTAssertNil(router.destination, "Home consumed the link")
        }
    }
}
