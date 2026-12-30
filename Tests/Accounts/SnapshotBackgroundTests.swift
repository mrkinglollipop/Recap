import XCTest
@testable import Recap

final class SnapshotBackgroundTests: XCTestCase {
    @MainActor func testMissingArchiveResubmitsBeforeCompletingFailure() async {
        var events: [String] = []
        await SnapshotBackground.run(tick: nil, reschedule: { events.append("submit") },
                                     complete: { events.append("complete-\($0)") })
        XCTAssertEqual(events, ["submit", "complete-false"])
    }
    /// Archive ticks must not cancel and resubmit the snapshot request each time. A changed due time,
    /// a stale or failed submission, or a task starting must still submit a new request.
    func testSubmitMemoSkipsOnlyARecentIdenticalSubmit() {
        let start = Date(timeIntervalSince1970: 1_794_430_000)
        var memo = SnapshotSubmitMemo()
        XCTAssertTrue(memo.shouldSubmit(due: nil, now: start), "nothing submitted in this process yet")
        memo.submitted(due: 1_794_430_800_000, at: start)
        XCTAssertFalse(memo.shouldSubmit(due: 1_794_430_800_000, now: start.addingTimeInterval(30)))
        XCTAssertFalse(memo.shouldSubmit(due: 1_794_430_800_000, now: start.addingTimeInterval(599)))
        XCTAssertTrue(memo.shouldSubmit(due: 1_794_430_800_000, now: start.addingTimeInterval(600)), "ten minutes on, refresh")
        XCTAssertTrue(memo.shouldSubmit(due: 1_794_434_400_000, now: start.addingTimeInterval(30)), "a new due time")
        XCTAssertTrue(memo.shouldSubmit(due: nil, now: start.addingTimeInterval(30)), "the due time cleared")
        XCTAssertTrue(memo.shouldSubmit(due: 1_794_430_800_000, now: start.addingTimeInterval(-1)), "the clock went back")
        memo.reset()
        XCTAssertTrue(memo.shouldSubmit(due: 1_794_430_800_000, now: start.addingTimeInterval(30)), "the task started or a submit failed")
        memo.submitted(due: nil, at: start)
        XCTAssertFalse(memo.shouldSubmit(due: nil, now: start.addingTimeInterval(30)), "no due time is a value too")
    }
}
