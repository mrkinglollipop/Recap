import XCTest
@testable import Recap

@MainActor final class FirmwareUpdaterTests: XCTestCase {
    private func setup(version: String = "3.0.20") -> (FirmwareUpdater, FakeFirmwareSource, FakeFirmwareInstaller, FakeFirmwareCapture, UserDefaults, FirmwareTestLog) {
        let log = FirmwareTestLog(), defaults = UserDefaults(suiteName: "FW1.\(UUID())")!
        let source = FakeFirmwareSource(log: log), installer = FakeFirmwareInstaller(log: log), capture = FakeFirmwareCapture(version: version, log: log)
        let model = FirmwareUpdater(source: source, installer: installer, capture: capture, defaults: defaults, awake: { log.events.append("awake:\($0)") })
        return (model, source, installer, capture, defaults, log)
    }
    private func settle(_ model: FirmwareUpdater) async {
        for _ in 0..<300 { if !model.busy { return }; await Task.yield() }
        XCTFail("Coordinator did not settle: \(model.state)")
    }
    private func available(_ model: FirmwareUpdater) async { model.check(force: true); await settle(model); XCTAssertEqual(model.state, .available("3.0.21")) }
    func testSuccessPreservesAudioBeforeInstallThenFreshConfirmationAndResume() async {
        let (m, _, _, _, defaults, log) = setup()
        await available(m); m.update(); await settle(m)
        XCTAssertEqual(m.state, .done("3.0.21")); XCTAssertNil(defaults.data(forKey: "firmware.pending"))
        XCTAssertEqual(log.events, ["check", "battery", "download", "battery", "save", "light-normal", "release", "awake:true", "install", "confirm", "resume:true", "light-finished", "awake:false"])
    }
    func testUnconfirmedNormalLightPreventsReleaseAndInstall() async {
        let (m, _, _, capture, defaults, log) = setup()
        await available(m); capture.lightConfirmed = false; m.update(); await settle(m)
        XCTAssertEqual(m.state, .failed(FirmwareProblem.releaseLink.errorDescription!))
        XCTAssertFalse(log.events.contains("release")); XCTAssertFalse(log.events.contains("install"))
        XCTAssertTrue(log.events.contains("light-finished")); XCTAssertNil(defaults.data(forKey: "firmware.pending"))
    }
    func testAlreadyCurrentAndDailyManualCheck() async {
        let (m, source, _, _, _, log) = setup(version: "3.0.21")
        source.release = nil
        m.check(); await settle(m); XCTAssertEqual(m.state, .upToDate("3.0.21"))
        m.check(); await settle(m); XCTAssertEqual(log.events.filter { $0 == "check" }.count, 1)
        m.check(force: true); await settle(m); XCTAssertEqual(log.events.filter { $0 == "check" }.count, 2)
    }
    func testDailyCacheScopedToDeviceAndInstalledVersion() async {
        let (m, _, _, capture, _, log) = setup()
        m.check(); await settle(m); capture.current = FirmwarePendant(id: UUID(), version: FirmwareVersion("3.0.20")!)
        m.check(); await settle(m); XCTAssertEqual(log.events.filter { $0 == "check" }.count, 2)
    }
    func testExpiredDayAndBackwardsClockBothRecheck() async {
        let (_, source, installer, capture, defaults, log) = setup()
        var date = Date(timeIntervalSince1970: 100000)
        let m = FirmwareUpdater(source: source, installer: installer, capture: capture, defaults: defaults, now: { date }, awake: { _ in })
        m.check(); await settle(m); date.addTimeInterval(86401); m.check(); await settle(m)
        date.addTimeInterval(-200000); m.check(); await settle(m)
        XCTAssertEqual(log.events.filter { $0 == "check" }.count, 3)
    }
    /// AUD-CC7: a pre-3.0.20 pendant can't be drained by Recap. Update must stop at the loss warning (nothing
    /// downloaded or released), and after the owner's explicit tap an empty pendant must still update. CC7 made
    /// every pre-3.0.20 update fail with a storage error, leaving retail pendants stuck below the ring protocol.
    func testLegacyWarnsBeforeAnyLinkChangeThenExplicitTapStillUpdates() async {
        let (m, _, _, _, _, log) = setup(version: "3.0.19")
        await available(m); m.update(); await settle(m)
        XCTAssertEqual(m.state, .legacyWarning("3.0.21"))
        XCTAssertEqual(log.events, ["check"], "the warning comes before download, drain, light, release or install")
        m.update(acceptLegacyAudioLoss: true); await settle(m)
        XCTAssertEqual(m.state, .done("3.0.21"))
        XCTAssertEqual(log.events, ["check", "battery", "download", "battery", "light-normal", "release", "awake:true", "install", "confirm", "resume:true", "light-finished", "awake:false"])
    }
    /// The loss override never skips the drain on ring firmware: a failed drain still blocks release and install.
    func testRingFirmwareIgnoresTheLossOverride() async {
        let (m, _, _, capture, _, log) = setup(version: "3.0.20")
        await available(m); capture.failure = .storage; m.update(acceptLegacyAudioLoss: true); await settle(m)
        XCTAssertEqual(m.state, .failed(FirmwareProblem.storage.errorDescription!))
        XCTAssertTrue(log.events.contains("save")); XCTAssertFalse(log.events.contains("release")); XCTAssertFalse(log.events.contains("install"))
    }
    func testBatteryAndStorageFailureNeverStartInstaller() async {
        for problem in [FirmwareProblem.battery, .storage] {
            let (m, _, _, capture, _, log) = setup()
            await available(m); capture.failure = problem; m.update(); await settle(m)
            XCTAssertEqual(m.state, .failed(problem.errorDescription!)); XCTAssertFalse(log.events.contains("install")); XCTAssertFalse(log.events.contains("release"))
        }
    }
    func testSecondBatteryGatePreventsLowChargeAfterDownload() async {
        let (m, _, _, capture, _, log) = setup()
        await available(m); capture.secondBatteryFails = true; m.update(); await settle(m)
        XCTAssertEqual(m.state, .failed(FirmwareProblem.battery.errorDescription!)); XCTAssertFalse(log.events.contains("release"))
    }
    func testDownloadErrorAndIdentityChangePreventInstall() async {
        let (m, source, _, capture, _, log) = setup()
        await available(m); source.downloadFailure = true; m.update(); await settle(m)
        XCTAssertFalse(log.events.contains("release")); XCTAssertFalse(log.events.contains("install"))
        source.downloadFailure = false; capture.current = FirmwarePendant(id: UUID(), version: capture.current.version)
        m.update(); await settle(m); XCTAssertEqual(m.state, .failed(FirmwareProblem.disconnected.errorDescription!))
    }
    func testUploadCancellationResumesWithoutConfirmationAndCannotCancelFinish() async {
        let (m, _, installer, _, defaults, log) = setup()
        await available(m); installer.hold = true; m.update()
        for _ in 0..<200 { if case .uploading = m.state { break }; await Task.yield() }
        XCTAssertTrue(m.state.canCancel); m.cancel(); await settle(m)
        XCTAssertEqual(m.state, .cancelled); XCTAssertTrue(log.events.contains("resume:true")); XCTAssertFalse(log.events.contains("confirm")); XCTAssertNil(defaults.data(forKey: "firmware.pending"))
        m.update(); for _ in 0..<200 { if case .uploading = m.state { break }; await Task.yield() }
        installer.emit?(.finishing); XCTAssertFalse(m.state.canCancel); m.cancel(); XCTAssertEqual(installer.cancels, 1)
        installer.finish(); await settle(m); XCTAssertEqual(m.state, .done("3.0.21"))
    }
    func testInstallErrorDuringUploadCanRetryUpload() async {
        let (m, _, installer, _, defaults, log) = setup()
        await available(m); installer.failure = true; m.update(); await settle(m)
        XCTAssertNil(defaults.data(forKey: "firmware.pending")); XCTAssertTrue(log.events.contains("resume:true"))
        installer.failure = false; m.retry(); await settle(m); XCTAssertEqual(m.state, .done("3.0.21"))
        XCTAssertEqual(log.events.filter { $0 == "install" }.count, 2)
    }
    func testConfirmationFailureRetriesReadWithoutAnotherFlashAndSurvivesNewCoordinator() async {
        let (m, source, installer, capture, defaults, log) = setup()
        await available(m); capture.failure = .confirmation; m.update(); await settle(m)
        XCTAssertEqual(m.state, .failed(FirmwareProblem.confirmation.errorDescription!)); XCTAssertTrue(m.needsPairing)
        XCTAssertNotNil(defaults.data(forKey: "firmware.pending")); XCTAssertEqual(log.events.filter { $0.hasPrefix("resume:") }, ["resume:true"])
        capture.failure = nil
        let reopened = FirmwareUpdater(source: source, installer: installer, capture: capture, defaults: defaults, awake: { _ in })
        reopened.check(); await settle(reopened)
        XCTAssertEqual(reopened.state, .done("3.0.21")); XCTAssertEqual(log.events.filter { $0 == "install" }.count, 1)
    }
    /// Catches a timed-out confirmation leaving storage sync off (and, on custody firmware, all audio unsaved) until
    /// relaunch: capture resumes with storage, and the sheet's periodic check confirms once the target image is seen.
    func testConfirmationTimeoutKeepsStorageAndRechecksWhenPendantShowsTarget() async {
        let (m, _, _, capture, defaults, log) = setup()
        await available(m); capture.failure = .confirmation; m.update(); await settle(m)
        XCTAssertEqual(m.state, .failed(FirmwareProblem.confirmation.errorDescription!))
        XCTAssertEqual(log.events.filter { $0.hasPrefix("resume:") }, ["resume:true"])
        m.check(); await settle(m)
        XCTAssertEqual(log.events.filter { $0 == "confirm" }.count, 1, "still on the old image: no new confirmation")
        capture.failure = nil; capture.current = FirmwarePendant(id: capture.current.id, version: FirmwareVersion("3.0.21")!)
        m.check(); await settle(m)
        XCTAssertEqual(m.state, .done("3.0.21")); XCTAssertNil(defaults.data(forKey: "firmware.pending"))
        XCTAssertEqual(log.events.filter { $0 == "install" }.count, 1)
    }
    func testReleaseFailureResumesCaptureAndClearsPending() async {
        let (m, _, _, capture, defaults, log) = setup()
        await available(m); capture.failure = .releaseLink; m.update(); await settle(m)
        XCTAssertTrue(log.events.contains("resume:true")); XCTAssertNil(defaults.data(forKey: "firmware.pending"))
    }
    func testDownloadCancellationNeverPausesCaptureOrStartsInstall() async {
        let (m, source, _, _, _, log) = setup(); await available(m)
        source.holdDownload = true; m.update()
        for _ in 0..<300 { if case .downloading = m.state { break }; await Task.yield() }
        XCTAssertTrue(m.state.canCancel); m.cancel(); await settle(m)
        XCTAssertEqual(m.state, .cancelled); XCTAssertFalse(log.events.contains("release")); XCTAssertFalse(log.events.contains("install"))
    }
    func testFailedManualRecheckRetriesCheckRatherThanInstalling() async {
        let (m, source, _, _, _, log) = setup(); await available(m)
        source.checkFailure = true; m.check(force: true); await settle(m)
        XCTAssertEqual(m.state, .failed(FirmwareProblem.source.errorDescription!))
        source.checkFailure = false; m.retry(); await settle(m)
        XCTAssertEqual(m.state, .available("3.0.21")); XCTAssertFalse(log.events.contains("install"))
    }
    func testResetErrorRetainsPendingUntilFreshOriginalVersionIsConfirmed() async {
        let (m, _, installer, capture, defaults, log) = setup(); await available(m)
        installer.resetFailure = true; m.update(); await settle(m)
        XCTAssertNotNil(defaults.data(forKey: "firmware.pending")); XCTAssertFalse(log.events.contains("resume:false"))
        capture.failure = .notInstalled; m.retry(); await settle(m)
        XCTAssertNil(defaults.data(forKey: "firmware.pending")); XCTAssertTrue(log.events.contains("resume:true")); XCTAssertFalse(m.needsPairing)
    }
    func testExplicitExistingRepairFlowCanRebindTheAccessoryThenRequiresFreshConfirmation() async {
        let (m, _, _, capture, _, log) = setup(); await available(m)
        capture.failure = .confirmation; m.update(); await settle(m)
        let repairedID = UUID(); capture.failure = nil
        m.pairAgain { capture.current = FirmwarePendant(id: repairedID, version: FirmwareVersion("3.0.21")!) }
        m.retry(); await settle(m)
        XCTAssertEqual(capture.confirmedID, repairedID); XCTAssertEqual(m.state, .done("3.0.21"))
        XCTAssertEqual(log.events.filter { $0 == "install" }.count, 1)
    }
    func testNordicStateMappingRemovesCancelBeforeConfirmationAndReset() {
        XCTAssertEqual(NordicFirmwareTransport.event(for: .upload), .uploading(0))
        XCTAssertEqual(NordicFirmwareTransport.event(for: .eraseAppSettings), .finishing)
        XCTAssertEqual(NordicFirmwareTransport.event(for: .confirm), .finishing)
        XCTAssertEqual(NordicFirmwareTransport.event(for: .reset), .resetting)
        XCTAssertNil(NordicFirmwareTransport.event(for: .cancelled))
        XCTAssertNil(NordicFirmwareTransport.event(for: .success))
    }
    func testMultiImageProgressDoesNotRestartForNetworkCore() {
        var progress = FirmwareUploadProgress(sizes: [300, 200])
        XCTAssertEqual(progress.record(bytes: 150, imageSize: 300), 0.3)
        XCTAssertEqual(progress.record(bytes: 300, imageSize: 300), 0.6)
        XCTAssertEqual(progress.record(bytes: 0, imageSize: 200), 0.6)
        XCTAssertEqual(progress.record(bytes: 100, imageSize: 200), 0.8)
        XCTAssertEqual(progress.record(bytes: 200, imageSize: 200), 1)
        var resumed = FirmwareUploadProgress(sizes: [300, 200])
        XCTAssertEqual(resumed.record(bytes: 100, imageSize: 200), 0.8)
    }
    func testEqualSizedCoreProgressAdvancesAtImageBoundary() {
        var progress = FirmwareUploadProgress(sizes: [200, 200])
        XCTAssertEqual(progress.record(bytes: 200, imageSize: 200), 0.5)
        XCTAssertEqual(progress.record(bytes: 0, imageSize: 200), 0.5)
        XCTAssertEqual(progress.record(bytes: 200, imageSize: 200), 1)
    }
    func testFailedAutomaticCheckTriesAgainTheNextDayWithoutRepeatedMinuteRequests() async {
        let (_, source, installer, capture, defaults, log) = setup()
        var date = Date(timeIntervalSince1970: 100000)
        let m = FirmwareUpdater(source: source, installer: installer, capture: capture, defaults: defaults, now: { date }, awake: { _ in })
        source.checkFailure = true; m.check(); await settle(m)
        m.check(); await settle(m); XCTAssertEqual(log.events.filter { $0 == "check" }.count, 1)
        date.addTimeInterval(86400); source.checkFailure = false; m.check(); await settle(m)
        XCTAssertEqual(log.events.filter { $0 == "check" }.count, 2); XCTAssertEqual(m.state, .available("3.0.21"))
        XCTAssertFalse(log.events.contains("install"))
    }
    func testNordicConfigurationAndCancelVisibility() {
        let c = NordicFirmwareTransport.configuration
        XCTAssertEqual(c.pipelineDepth, 1); XCTAssertEqual(c.estimatedSwapTime, 0); XCTAssertTrue(c.eraseAppSettings)
        XCTAssertEqual(c.upgradeMode, .confirmOnly)
        XCTAssertTrue(FirmwareUpdateState.uploading(0).canCancel); XCTAssertTrue(FirmwareUpdateState.downloading(0).canCancel)
        for s: FirmwareUpdateState in [.savingAudio, .preparing, .finishing, .verifying, .done("3.0.21")] { XCTAssertFalse(s.canCancel) }
    }
}

@MainActor final class FirmwareTestLog { var events: [String] = [] }
@MainActor final class FakeFirmwareCapture: FirmwareCapture {
    var current: FirmwarePendant
    var lightConfirmed = true
    var confirmedID: UUID?
    var failure: FirmwareProblem?; var secondBatteryFails = false; var batteries = 0
    let log: FirmwareTestLog
    init(version: String, log: FirmwareTestLog) { current = FirmwarePendant(id: UUID(), version: FirmwareVersion(version)!); self.log = log }
    func pendant() throws -> FirmwarePendant { current }
    func checkBattery() async throws { batteries += 1; log.events.append("battery"); if failure == .battery || (secondBatteryFails && batteries == 2) { throw FirmwareProblem.battery } }
    func saveStoredAudio() async throws { log.events.append("save"); if failure == .storage { throw FirmwareProblem.storage } }
    func prepareForFirmwareUpdate() async -> Bool { log.events.append("light-normal"); return lightConfirmed }
    func firmwareUpdateFinished() { log.events.append("light-finished") }
    func releaseConnection() async throws { log.events.append("release"); if failure == .releaseLink { throw FirmwareProblem.releaseLink } }
    func confirm(_ pendant: FirmwarePendant, target: FirmwareVersion) async throws { confirmedID = pendant.id; log.events.append("confirm"); if let failure, [.confirmation, .notInstalled].contains(failure) { throw failure } }
    func resumeCapture(allowStorage: Bool) { log.events.append("resume:\(allowStorage)") }
}
@MainActor final class FakeFirmwareInstaller: FirmwareInstalling {
    let log: FirmwareTestLog; var failure = false, hold = false, resetFailure = false, cancels = 0
    var continuation: CheckedContinuation<Void, Error>?
    var emit: ((FirmwareTransferEvent) -> Void)?
    init(log: FirmwareTestLog) { self.log = log }
    func install(file: URL, device: UUID, event: @escaping (FirmwareTransferEvent) -> Void) async throws {
        log.events.append("install"); emit = event; event(.uploading(0.5))
        if failure { throw FirmwareProblem.install }
        if resetFailure { event(.resetting); throw FirmwareProblem.install }
        if hold { try await withCheckedThrowingContinuation { continuation = $0 } }
        else { event(.finishing) }
    }
    func cancelUpload() { cancels += 1; continuation?.resume(throwing: CancellationError()); continuation = nil }
    func finish() { continuation?.resume(); continuation = nil }
}
@MainActor final class FakeFirmwareSource: FirmwareProviding {
    let log: FirmwareTestLog; var downloadFailure = false, checkFailure = false, holdDownload = false
    var release: FirmwareRelease? = FirmwareRelease(version: FirmwareVersion("3.0.21")!, url: URL(string: "https://github.com/BasedHardware/omi/example.zip")!, sha256: "fake", notes: "")
    init(log: FirmwareTestLog) { self.log = log }
    func latest(installed: FirmwareVersion) async throws -> FirmwareRelease? { log.events.append("check"); if checkFailure { throw FirmwareProblem.source }; return release }
    func download(_ release: FirmwareRelease, progress: @escaping (Double) -> Void) async throws -> URL { log.events.append("download"); if holdDownload { try await Task.sleep(nanoseconds: 60_000_000_000) }; if downloadFailure { throw FirmwareProblem.download }; progress(1); return URL(fileURLWithPath: "/fake.zip") }
}
