import XCTest
@testable import Recap

/// JANK1: background work keeps its own priority even when a higher-priority task waits for it.
final class PriorityWorkTests: XCTestCase {
    func testWorkRunsAtItsOwnPriorityWhenAUserInitiatedTaskWaits() async throws {
        let observed = try await Task(priority: .userInitiated) {
            try await PriorityWork.run(.utility) { qos_class_self().rawValue }
        }.value
        XCTAssertEqual(observed, QOS_CLASS_UTILITY.rawValue)
    }

    func testErrorsReachTheCaller() async {
        struct Failure: Error {}
        do {
            _ = try await PriorityWork.run(.utility) { () throws -> Int in throw Failure() }
            XCTFail("expected the error")
        } catch { XCTAssertTrue(error is Failure) }
    }
}
