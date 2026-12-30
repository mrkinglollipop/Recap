import AppIntents
import XCTest
import GRDB
@testable import Recap

private final class RecordingIntentRig {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("siri1-" + UUID().uuidString)
    let suite = "Siri1Tests." + UUID().uuidString
    let defaults: UserDefaults
    let settings: AccountSettings
    let database: RecapDatabase
    let pauses: CapturePauseStore
    let clock = ManualScheduler()
    let transport = ScriptedTransport()
    let session: CaptureSession
    let device = UUID()

    init() throws {
        defaults = UserDefaults(suiteName: suite)!
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        database = try RecapDatabase(path: directory.appendingPathComponent("recap.sqlite").path)
        settings = try AccountSettings(database: database)
        pauses = try CapturePauseStore(database: database)
        session = CaptureSession(transport: transport, persistence: MemoryPersistence(), scheduler: clock,
                                 preferences: defaults, settings: settings, appState: { "background" }, pauses: pauses)
        session.start()
        transport.emit(.power(true))
        session.select(device)
        transport.emit(.restored(device, connected: true, connecting: false))
    }

    func cleanUp() {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: directory)
    }
}

@MainActor
final class RecordingIntentTests: XCTestCase {
    private func withRig(_ body: (RecordingIntentRig) async throws -> Void) async throws {
        let rig = try RecordingIntentRig()
        let original = RecordingIntentCapture.resolve
        RecordingIntentCapture.resolve = { rig.session }
        defer { RecordingIntentCapture.resolve = original; rig.cleanUp() }
        try await body(rig)
    }

    func testPauseUsesPreferredLengthAndPersistsThePendantPause() async throws {
        try await withRig { rig in
            rig.settings.set(CapturePauseLength.fifteenMinutes.rawValue, forKey: CapturePauseLength.preferenceKey)
            _ = try await PauseRecordingIntent().perform()
            XCTAssertEqual(rig.session.pauseStatus(at: rig.clock.now), .pausedUntil(rig.clock.now + 900_000))
            XCTAssertEqual(rig.session.pauseRevision, 1)
            let reopened = try CapturePauseStore(database: rig.database)
            XCTAssertEqual(reopened.intervals.count, 1)
            XCTAssertEqual(reopened.intervals.first?.source, .control)
            XCTAssertTrue(reopened.dropsLive(at: rig.clock.now))
            XCTAssertFalse(reopened.dropsLive(at: rig.clock.now + 900_000))
        }
    }

    func testMissingPreferenceUsesOneHour() async throws {
        try await withRig { rig in
            _ = try await PauseRecordingIntent().perform()
            XCTAssertEqual(rig.pauses.openPause(at: rig.clock.now)?.deadline, rig.clock.now + 3_600_000)
        }
    }

    func testExplicitLengthDoesNotReplaceThePendantPreference() async throws {
        try await withRig { rig in
            rig.settings.set(CapturePauseLength.oneHour.rawValue, forKey: CapturePauseLength.preferenceKey)
            _ = try await PauseRecordingIntent(length: .untilResume).perform()
            XCTAssertEqual(rig.session.pauseStatus(at: rig.clock.now), .pausedUntilResumed)
            XCTAssertEqual(rig.session.pauseLength, .oneHour)
            _ = try await ResumeRecordingIntent().perform()
            _ = try await PauseRecordingIntent(length: .fourHours).perform()
            XCTAssertEqual(rig.pauses.openPause(at: rig.clock.now)?.deadline, rig.clock.now + 14_400_000)
            XCTAssertEqual(rig.session.pauseLength, .oneHour)
        }
    }

    func testResumeEndsPauseWhileDisconnectedAndSurvivesReopen() async throws {
        try await withRig { rig in
            XCTAssertTrue(rig.session.pause(source: .app, length: .untilResume))
            rig.clock.advance(5_000)
            rig.transport.linkEnded()
            _ = try await ResumeRecordingIntent().perform()
            XCTAssertEqual(rig.session.pauseStatus(at: rig.clock.now), .recording)
            let reopened = try CapturePauseStore(database: rig.database)
            XCTAssertNil(reopened.openPause(at: rig.clock.now))
            XCTAssertEqual(reopened.intervals.first?.resumedAt, rig.clock.now)
            XCTAssertFalse(reopened.dropsLive(at: rig.clock.now))
            let revision = rig.session.pauseRevision
            _ = try await ResumeRecordingIntent().perform()
            XCTAssertEqual(rig.session.pauseRevision, revision, "already recording writes nothing")
        }
    }

    func testSecondPauseDoesNotStackOrExtendTheSheetsPause() async throws {
        try await withRig { rig in
            _ = try await PauseRecordingIntent(length: .fifteenMinutes).perform()
            let original = rig.pauses.intervals
            rig.clock.advance(1_000)
            _ = try await PauseRecordingIntent(length: .fourHours).perform()
            XCTAssertEqual(rig.pauses.intervals, original)
            XCTAssertFalse(rig.session.pause(source: .app))
            XCTAssertEqual(try CapturePauseStore(database: rig.database).intervals.count, 1)
            XCTAssertEqual(rig.session.pauseRevision, 1)
        }
    }

    func testColdBackgroundInvocationResolvesCaptureWithoutAScene() async throws {
        let original = RecordingIntentCapture.resolve
        var cold: RecordingIntentRig?
        var startupError: Error?
        RecordingIntentCapture.resolve = {
            do { cold = try RecordingIntentRig(); return cold?.session }
            catch { startupError = error; return nil }
        }
        defer { RecordingIntentCapture.resolve = original; cold?.cleanUp() }
        XCTAssertNil(cold)
        _ = try await PauseRecordingIntent().perform()
        XCTAssertNil(startupError)
        let rig = try XCTUnwrap(cold)
        XCTAssertEqual(rig.session.pauseStatus(at: rig.clock.now), .pausedUntil(rig.clock.now + 3_600_000))
        XCTAssertEqual(try CapturePauseStore(database: rig.database).intervals.count, 1)
    }

    func testFailedWritesKeepTheRealPauseStateAndReportTheFailure() async throws {
        try await withRig { rig in
            try await rig.database.queue.write { db in
                try db.execute(sql: "CREATE TRIGGER siri_pause_fail BEFORE INSERT ON capture_pause BEGIN SELECT RAISE(ABORT,'test pause failure'); END")
            }
            _ = try await PauseRecordingIntent().perform()
            XCTAssertEqual(rig.session.pauseStatus(at: rig.clock.now), .recording)
            XCTAssertTrue(rig.session.pauseOutcome?.text.hasPrefix("Pause failed") == true)
            try await rig.database.queue.write { db in
                try db.execute(sql: "DROP TRIGGER siri_pause_fail")
            }
            _ = try await PauseRecordingIntent().perform()
            XCTAssertNil(rig.session.pauseOutcome)
            try await rig.database.queue.write { db in
                try db.execute(sql: "CREATE TRIGGER siri_resume_fail BEFORE UPDATE ON capture_pause BEGIN SELECT RAISE(ABORT,'test resume failure'); END")
            }
            _ = try await ResumeRecordingIntent().perform()
            XCTAssertTrue(rig.session.pauseStatus(at: rig.clock.now)?.isPaused == true)
            XCTAssertTrue(rig.session.pauseOutcome?.text.hasPrefix("Resume failed") == true)
            XCTAssertNotNil(try CapturePauseStore(database: rig.database).openPause(at: rig.clock.now))
        }
    }

    func testUnavailableAndDisconnectedCaptureDoNotCreateAPause() async throws {
        try await withRig { rig in
            RecordingIntentCapture.resolve = { nil }
            _ = try await PauseRecordingIntent().perform()
            _ = try await ResumeRecordingIntent().perform()
            XCTAssertTrue(rig.pauses.intervals.isEmpty)
            RecordingIntentCapture.resolve = { rig.session }
            rig.transport.linkEnded()
            _ = try await PauseRecordingIntent().perform()
            XCTAssertEqual(rig.session.pauseOutcome?.text, "Pendant not connected")
            XCTAssertTrue(rig.pauses.intervals.isEmpty)
        }
    }
}
