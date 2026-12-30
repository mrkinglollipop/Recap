import XCTest
import UIKit
@testable import Recap

/// BKG1: background time is claimed only when iOS grants it, handed back exactly once, and on
/// expiry the owner stops its work before the time is returned.
@MainActor
final class BKG1Tests: XCTestCase {
    @MainActor final class FakeSystem {
        var granted = true
        var remaining: TimeInterval = 30
        var cool = true
        var next = 1
        var ended: [Int] = []
        var expirations: [Int: @MainActor () -> Void] = [:]
        /// Weak, not unowned: a model whose pass outlives its test (a failed wait) must not crash the test process
        /// and every test after it in that process (pass 20261213). Once the fake is gone it grants nothing.
        var system: BackgroundTime.System {
            BackgroundTime.System(begin: { [weak self] _, expired in
                guard let self, self.granted else { return .invalid }
                let id = self.next; self.next += 1
                self.expirations[id] = expired
                return UIBackgroundTaskIdentifier(rawValue: id)
            }, end: { [weak self] in self?.ended.append($0.rawValue) },
               remaining: { [weak self] in self?.remaining ?? 0 }, cool: { [weak self] in self?.cool ?? false })
        }
        func expire(_ id: Int) { expirations[id]?() }
    }

    func testReleaseHandsTheTimeBackOnce() throws {
        let fake = FakeSystem()
        let hold = try XCTUnwrap(BackgroundTime.hold("test", system: fake.system))
        XCTAssertTrue(hold.isHeld)
        hold.release(); hold.release()
        XCTAssertFalse(hold.isHeld)
        XCTAssertEqual(fake.ended, [1])
        // A late expiry after release neither calls the owner nor ends the task again.
        var stopped = 0
        let second = try XCTUnwrap(BackgroundTime.hold("test", system: fake.system, expired: { stopped += 1 }))
        second.release(); fake.expire(2)
        XCTAssertEqual(stopped, 0)
        XCTAssertEqual(fake.ended, [1, 2])
    }

    func testExpiryStopsTheOwnerThenHandsTheTimeBack() throws {
        let fake = FakeSystem()
        var events: [String] = []
        let hold = try XCTUnwrap(BackgroundTime.hold("test", system: fake.system, expired: {
            events.append("stop \(fake.ended.count)")
        }))
        fake.expire(1)
        XCTAssertEqual(events, ["stop 0"])
        XCTAssertEqual(fake.ended, [1])
        XCTAssertFalse(hold.isHeld)
        hold.release()
        XCTAssertEqual(fake.ended, [1])
    }

    func testRefusedTimeIsNil() {
        let fake = FakeSystem(); fake.granted = false
        XCTAssertNil(BackgroundTime.hold("test", system: fake.system))
        XCTAssertNil(BackgroundTime.holdToStart("test", system: fake.system, expired: {}))
    }

    func testBackgroundStartNeedsTimeToCommitABatchAndACoolPhone() throws {
        let fake = FakeSystem()
        fake.remaining = BackgroundTime.minimumToStart - 1
        XCTAssertNil(BackgroundTime.holdToStart("test", system: fake.system, expired: {}))
        fake.remaining = 30; fake.cool = false
        XCTAssertNil(BackgroundTime.holdToStart("test", system: fake.system, expired: {}))
        XCTAssertTrue(fake.ended.isEmpty, "nothing was claimed")
        fake.cool = true
        let hold = try XCTUnwrap(BackgroundTime.holdToStart("test", system: fake.system, expired: {}))
        XCTAssertTrue(hold.isHeld)
        hold.release()
    }
}
