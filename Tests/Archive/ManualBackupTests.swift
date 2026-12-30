import XCTest
import GRDB
@testable import Recap

/// Back Up Now follows its objects to a server-confirmed result, and the status reads that result.
@MainActor final class ManualBackupTests: XCTestCase {
    typealias Fixture = A4UploadTests.Fixture
    func fixture() throws -> Fixture {
        let f = try Fixture()
        f.remote.serverClock = { [weak f] in f?.clock ?? 0 }
        try f.reopen(snapshots: true)
        return f
    }
    func backUp(_ f: Fixture, timeout: Duration = .seconds(5), tickEvery: Int = 1) async -> ManualBackupResult {
        await f.queue.manualBackup(timeout: timeout, poll: .milliseconds(5), tickEvery: tickEvery)
    }

    func testSuccessWaitsForServerConfirmationAndReportsSnapshotTime() async throws {
        let f = try fixture()
        // No owner actions: the old status source (protectedThrough) stays nil after a real backup.
        let result = await backUp(f)
        let verified = try XCTUnwrap(f.queue.snapshots.lastVerified)
        XCTAssertEqual(result, .succeeded(at: verified))
        XCTAssertEqual(try f.queue.rows("kind='db' AND state='verified'").count, 1)
        XCTAssertTrue(f.remote.operations.contains { $0.hasPrefix("HEAD db/") })
        XCTAssertNil(try f.queue.protectedThrough())
        XCTAssertNotEqual(AccountBackupState.date(f.queue.snapshots.lastVerified), "Not Yet")
        XCTAssertTrue(ManualBackupResultText.text(result).hasPrefix("Backed up "))
    }

    func testSuccessIncludesOwnerActionsInTheSameRun() async throws {
        let f = try fixture(); try f.action()
        try f.queue.write { try $0.execute(sql: "UPDATE owner_action SET at=?", arguments: [f.clock]) }
        let result = await backUp(f)
        XCTAssertEqual(result, .succeeded(at: try XCTUnwrap(f.queue.snapshots.lastVerified)))
        XCTAssertNotNil(try f.queue.protectedThrough())
        XCTAssertEqual(try f.queue.rows("kind='journal' AND state='verified'").count, 1)
    }

    func testRefusedUploadFailsWithPlainErrorThenRetrySucceeds() async throws {
        let f = try fixture()
        f.remote.uploadError = URLError(.networkConnectionLost)
        let failed = await backUp(f)
        XCTAssertEqual(failed, .failed(ManualBackupResult.retryMessage))
        XCTAssertNil(f.queue.snapshots.lastVerified)
        XCTAssertEqual(AccountBackupState.date(f.queue.snapshots.lastVerified), "Not Yet")
        // The tap clears the backoff the failure left, so trying again works at once.
        f.remote.uploadError = nil
        let retried = await backUp(f)
        XCTAssertEqual(retried, .succeeded(at: try XCTUnwrap(f.queue.snapshots.lastVerified)))
    }

    func testServerStateFailuresAreActionable() async throws {
        let f = try fixture(); f.remote.writer = false
        let moved = await backUp(f)
        XCTAssertEqual(moved, .failed(ManualBackupResult.message(status: .notWriter)))
        f.remote.writer = true; f.session = nil
        let signedOut = await backUp(f)
        XCTAssertEqual(signedOut, .failed(ManualBackupResult.message(status: .signedOut)))
        XCTAssertNil(f.queue.snapshots.lastVerified)
    }

    func testNetworkPolicyThatHoldsTheSnapshotIsSaidOutLoud() async throws {
        let f = try fixture(); f.queue.policy.wifi = false
        try f.queue.write { try $0.execute(sql: "UPDATE profile SET upload_on_cellular=0 WHERE id=1") }
        let result = await backUp(f)
        XCTAssertEqual(result, .failed(ManualBackupResult.message(policy: f.queue.policy, kind: "db", cellular: false)))
        XCTAssertTrue(result.message.contains("Wi-Fi"))
        XCTAssertFalse(f.remote.operations.contains { $0.hasPrefix("UPLOAD db/") })
        f.queue.policy.wifi = true; f.queue.policy.constrained = true
        let lowData = await backUp(f)
        XCTAssertTrue(lowData.message.contains("Low Data Mode"))
        f.queue.policy.constrained = false; f.queue.policy.connected = false
        let offline = await backUp(f)
        XCTAssertTrue(offline.message.contains("offline"))
    }

    func testStillUploadingThenStatusRefreshesWhenTheServerConfirms() async throws {
        let f = try fixture()
        var refreshed: [Int64?] = []
        f.queue.changed = { [weak f] in refreshed.append(f?.queue.snapshots.lastVerified) }
        // No completion arrives inside the wait: report it as still running, never as a backup.
        let pending = await backUp(f, timeout: .milliseconds(40), tickEvery: 10_000)
        XCTAssertEqual(pending, .stillUploading)
        XCTAssertNil(f.queue.snapshots.lastVerified)
        XCTAssertEqual(try f.queue.rows("kind='db' AND state='uploading'").count, 1)
        // The completion's tick saves progress, which is what ArchiveRuntime.refresh() listens to.
        refreshed.removeAll()
        await f.queue.tick()
        let verified = try XCTUnwrap(f.queue.snapshots.lastVerified)
        XCTAssertEqual(refreshed.last ?? nil, verified)
        var tracked = Set<Int64>()
        XCTAssertEqual(f.queue.manualOutcome(since: 0, tracked: &tracked), .succeeded(at: verified))
    }
}
