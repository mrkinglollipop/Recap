import XCTest
@testable import Recap

/// BLZ7: each background task requests its next run, even when no account or archive is ready.
/// Only a known "off" stops the chain.
@MainActor
final class BackgroundChainTests: XCTestCase {
    @MainActor private final class FakeArchive: SnapshotTicking {
        var ticks = 0
        var snapshotReady = true
        var duringTick: () -> Void = {}
        func tick() async { ticks += 1; duringTick() }
    }

    /// Catches: the Claude feed refresh cancelled (chain ended) when the mirror could not be
    /// built in this launch, or kept when the owner turned it off or accounts are off.
    func testClaudeFeedKeepsItsRefreshUnlessTheMirrorIsKnownToBeOff() {
        XCTAssertEqual(ClaudeFeedRuntime.plan(accountsEnabled: true, mirrorEnabled: true), .submit)
        XCTAssertEqual(ClaudeFeedRuntime.plan(accountsEnabled: true, mirrorEnabled: nil), .submit,
                       "storage did not open in this background launch: keep the chain")
        XCTAssertEqual(ClaudeFeedRuntime.plan(accountsEnabled: true, mirrorEnabled: false), .cancel)
        XCTAssertEqual(ClaudeFeedRuntime.plan(accountsEnabled: false, mirrorEnabled: nil), .cancel)
        XCTAssertEqual(ClaudeFeedRuntime.plan(accountsEnabled: false, mirrorEnabled: true), .cancel)
    }

    /// Catches: the snapshot task completing without resubmitting when no archive exists in
    /// this launch, or resubmitting without the durable due time saved in SQLite.
    func testSnapshotTaskWithoutAnArchiveResubmitsAtTheStoredDueTime() async {
        var resubmitted: [Int64?] = []
        let success = await SnapshotBackground.handle(archive: nil, resubmit: { resubmitted.append($0) }, storedDue: { 1_794_430_800_000 })
        XCTAssertFalse(success)
        XCTAssertEqual(resubmitted, [1_794_430_800_000])
        resubmitted = []
        _ = await SnapshotBackground.handle(archive: nil, resubmit: { resubmitted.append($0) }, storedDue: { nil })
        XCTAssertEqual(resubmitted, [nil], "with no stored due time it still resubmits (an hour out)")
    }

    /// Catches: the archive path resubmitting twice (tick() submits itself), or an expired task
    /// reported as a success.
    func testSnapshotTaskWithAnArchiveLeavesResubmittingToTickAndReportsExpiry() async {
        let archive = FakeArchive()
        var resubmitted = 0
        let ok = await SnapshotBackground.handle(archive: archive, resubmit: { _ in resubmitted += 1 }, storedDue: { nil })
        XCTAssertTrue(ok)
        XCTAssertEqual(archive.ticks, 1)
        XCTAssertEqual(resubmitted, 0)
        archive.duringTick = { withUnsafeCurrentTask { $0?.cancel() } }  // the expiration handler
        let expired = await Task { @MainActor in
            await SnapshotBackground.handle(archive: archive, resubmit: { _ in resubmitted += 1 }, storedDue: { nil })
        }.value
        XCTAssertFalse(expired)
        XCTAssertEqual(archive.ticks, 2)
    }
}
