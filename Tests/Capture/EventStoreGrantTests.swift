import XCTest
@testable import Recap

/// BLZ2 #2: a calendar reader resets its `EKEventStore` once on its first read after access turns
/// granted, wherever the grant happened, and never otherwise.
final class EventStoreGrantTests: XCTestCase {
    func testResetsOnceWhenAccessIsGrantedAfterTheStoreWasMade() {
        var granted = false
        var resets = 0
        let grant = EventStoreGrant(granted: { granted })
        XCTAssertFalse(grant.check { resets += 1 })
        XCTAssertEqual(resets, 0)
        granted = true
        XCTAssertTrue(grant.check { resets += 1 })
        XCTAssertEqual(resets, 1, "the store predates the grant: reset before reading")
        XCTAssertTrue(grant.check { resets += 1 })
        XCTAssertEqual(resets, 1, "once is enough")
    }

    func testStoreMadeAfterTheGrantIsNotReset() {
        var resets = 0
        let grant = EventStoreGrant(granted: { true })
        XCTAssertTrue(grant.check { resets += 1 })
        XCTAssertEqual(resets, 0)
    }

    func testAccessRevokedAndGrantedAgainResetsAgain() {
        var granted = true
        var resets = 0
        let grant = EventStoreGrant(granted: { granted })
        granted = false
        XCTAssertFalse(grant.check { resets += 1 })
        granted = true
        XCTAssertTrue(grant.check { resets += 1 })
        XCTAssertEqual(resets, 1)
    }
}
