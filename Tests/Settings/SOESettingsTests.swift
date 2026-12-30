import XCTest
import SwiftUI
import GRDB
@testable import Recap

final class SOESettingsTests: XCTestCase {
    @MainActor func testKEY1SettingsReportsActualAccountKeyEvenWhenSignedOut() async throws {
        let f = try AccountTests.Fixture()
        await f.model.signIn(anchor: UIWindow())
        try f.model.saveProfile(name: "Sam", color: "Cyan")
        let key = StoredAccountKey(accountID: "fixture-account", keyID: String(repeating: "b", count: 32),
                                   ordinal: 1, bytes: Data(repeating: 18, count: 32))
        try await f.db.queue.write { try $0.execute(sql: "UPDATE profile SET account_key_id=? WHERE id=1", arguments: [key.keyID]) }
        let store = AccountKeyStore(items: f.items)
        let account = AccountCoordinator(database: f.db, sessions: AccountSessionStore(items: f.items),
            profileKeys: KeychainStore(secItems: f.items), transport: f.remote, apple: f.apple,
            defaults: f.defaults, restoreKeys: store)
        XCTAssertEqual(account.keyRecoveryStatus, .missing)
        try store.addDevice(key)
        XCTAssertEqual(account.keyRecoveryStatus, .deviceOnly)
        try store.addSynced(key)
        XCTAssertEqual(account.keyRecoveryStatus, .syncRequested)
        await account.signOut()
        XCTAssertEqual(account.keyRecoveryStatus, .syncRequested)
    }
    @MainActor func testConfirmedRecoveryCodeRemovesSetupRowAfterReload() async throws {
        let f = try AccountTests.Fixture()
        await f.model.signIn(anchor: UIWindow())
        try f.model.saveProfile(name: "Sam", color: "Cyan")
        XCTAssertNotNil(AccountSettingsSection.remaining(f.model.step))
        try await f.db.queue.write { try $0.execute(sql: "UPDATE profile SET recovery_verified_at=1 WHERE id=1") }
        f.model.reloadStep()
        XCTAssertEqual(f.model.step, .ready)
        XCTAssertNil(AccountSettingsSection.remaining(f.model.step))
        XCTAssertEqual(f.model.settingsName, "Sam")
    }

    func testBackupWarningsAndTodayValue() {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        XCTAssertTrue(AccountBackupState.date(now).hasPrefix("Today, "))
        XCTAssertEqual(AccountBackupState.date(nil), "Not Yet")
        XCTAssertTrue(AccountBackupState(lastSnapshot: now, usage: SnapshotBackup.budget * 4 / 5 - 1).warnings.isEmpty)
        let warning = AccountBackupState(lastSnapshot: now - 4 * SnapshotBackup.day, usage: SnapshotBackup.budget * 4 / 5)
        XCTAssertEqual(warning.warnings.count, 2)
        XCTAssertTrue(AccountBackupState(lastSnapshot: now - SnapshotBackup.day - 1).warnings(at: now)
            .contains { $0.contains("over a day old") })
        XCTAssertTrue(AccountBackupState(lastSnapshot: now - SnapshotBackup.day).warnings(at: now).isEmpty)
    }

    @MainActor func testBackfillCancelKeepsAcknowledgedProgressAndResumeFinishes() async throws {
        let f = try MirrorUploaderTests.Fixture()
        defer { f.uploader.stop() }
        for i in 0..<3 { _ = try f.seed(Int64(i)) }
        await f.uploader.bind(f.session)
        f.http.before = { request in if request.url?.path.hasPrefix("/v1/mirror/conversations/") == true { f.uploader.cancelBackfill() } }
        f.uploader.setEnabled(true)
        try await MirrorUploaderTests().eventually { f.uploader.completed == 1 && !f.uploader.busy }
        XCTAssertTrue(f.uploader.paused)
        XCTAssertEqual(f.uploader.total, 3)
        XCTAssertEqual(f.uploader.backfillFraction, 1.0 / 3.0, accuracy: 0.001)
        XCTAssertNil(f.uploader.estimatedSecondsRemaining)
        let requests = f.http.wire.requests.count
        f.http.before = nil
        f.uploader.resume()
        try await MirrorUploaderTests().eventually { f.uploader.completed == 3 && !f.uploader.busy }
        XCTAssertEqual(f.http.wire.requests.count - requests, 2)
        XCTAssertEqual(f.uploader.backfillFraction, 1)
        XCTAssertNil(f.uploader.estimatedSecondsRemaining)
    }

    @MainActor func testBackfillShowsCurrentWorkAndEstimatesAfterAcknowledgement() async throws {
        let f = try MirrorUploaderTests.Fixture()
        defer { f.uploader.stop() }
        for i in 0..<3 { _ = try f.seed(Int64(i)) }
        await f.uploader.bind(f.session)
        f.http.before = { _ in try? await Task.sleep(for: .milliseconds(1100)) }
        f.uploader.setEnabled(true)
        try await MirrorUploaderTests().eventually { f.uploader.completed == 1 }
        XCTAssertTrue(f.uploader.currentActivity?.contains("Garden") == true)
        XCTAssertGreaterThan(try XCTUnwrap(f.uploader.estimatedSecondsRemaining), 0)
        f.uploader.cancelBackfill()
        XCTAssertNil(f.uploader.estimatedSecondsRemaining)
    }

    @MainActor func testAudioBackfillCountsTextAndAcknowledgedChunks() async throws {
        let f = try MirrorAudioTests.Fixture()
        defer { f.close() }
        var fractionBeforeAudio: Double?
        var audioActivity: String?
        f.http.before = { request in
            if request.httpMethod == "GET", request.url?.path.hasSuffix("/audio") == true {
                fractionBeforeAudio = f.uploader.backfillFraction
                audioActivity = f.uploader.currentActivity
            }
        }
        await f.start()
        try await MirrorAudioTests().eventually { f.uploader.completed == 1 && !f.uploader.busy }
        XCTAssertEqual(try XCTUnwrap(fractionBeforeAudio), 0.5, accuracy: 0.001)
        XCTAssertTrue(audioActivity?.hasPrefix("Uploading Audio") == true)
        XCTAssertEqual(f.uploader.backfillFraction, 1)
    }

    /// Audio chunks take far longer than text. The pace of text uploads must not be used to
    /// predict the remaining audio (Include Audio is on by default, so audio is most of a backfill).
    @MainActor func testAudioTimeRemainingUsesChunkPaceNotTextPace() async throws {
        let f = try MirrorAudioTests.Fixture(duration: 360_000) // three 2-minute chunks
        defer { f.close() }
        var chunkStarts: [Date] = [] // PUT start times
        var estimateBeforeThirdChunk: TimeInterval??
        var estimateBeforeAudio: TimeInterval??
        f.http.before = { request in
            guard let path = request.url?.path else { return }
            if request.httpMethod == "PUT", !path.contains("/chunks/") { try? await Task.sleep(for: .milliseconds(1100)) }
            if request.httpMethod == "GET", path.hasSuffix("/audio"), estimateBeforeAudio == nil {
                estimateBeforeAudio = .some(f.uploader.estimatedSecondsRemaining)
            }
            if path.contains("/chunks/") {
                chunkStarts.append(Date())
                if chunkStarts.count == 3 { estimateBeforeThirdChunk = .some(f.uploader.estimatedSecondsRemaining) }
                try? await Task.sleep(for: .milliseconds(1200))
            }
        }
        await f.start()
        for _ in 0..<3000 where !(f.uploader.completed == 1 && !f.uploader.busy) { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(f.uploader.completed, 1)
        // Only the text pace is known when audio starts, so no time is shown yet.
        XCTAssertNil(try XCTUnwrap(estimateBeforeAudio))
        // One chunk remains before the third PUT, and every chunk PUT here takes at least 1.2 s.
        XCTAssertEqual(chunkStarts.count, 3)
        let estimate = try XCTUnwrap(try XCTUnwrap(estimateBeforeThirdChunk))
        XCTAssertGreaterThanOrEqual(estimate, 1.2, "estimate \(estimate)s for one chunk")
        XCTAssertNil(f.uploader.estimatedSecondsRemaining)
    }
}
