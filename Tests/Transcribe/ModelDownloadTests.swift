import XCTest
import UserNotifications
@testable import Recap

@MainActor final class FakeModelDownloadSession: ModelDownloadSession {
    var event: ((ModelDownloadEvent) -> Void)?
    var surviving: [ModelDownloadTask] = []
    var started: [(key: String, url: URL, resume: Data?)] = []
    var cancelled: [String] = []
    func tasks() async -> [ModelDownloadTask] { surviving }
    func start(key: String, url: URL, resumeData: Data?) { started.append((key, url, resumeData)) }
    func cancel(key: String) { cancelled.append(key) }
}
@MainActor final class ModelDownloadTestNotifications: EveningNotificationCenter {
    var status: UNAuthorizationStatus = .authorized
    var requests: [UNNotificationRequest] = []
    var asked = 0
    func authorization() async -> UNAuthorizationStatus { status }
    func requestAuthorization() async throws -> Bool { asked += 1; return true }
    func add(_ request: UNNotificationRequest) async throws { requests.append(request) }
    func pendingRequests() async -> [UNNotificationRequest] { [] }
    func removePending(_ identifiers: [String]) {}
}
final class ModelDownloadTests: XCTestCase {
    @MainActor func root() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("dlm1-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }
    @MainActor static func listing(model: ParakeetModel) -> Data {
        let prefix = model.repo.subPath.map { $0 + "/" } ?? ""
        let paths = ["Preprocessor.mlmodelc/coremldata.bin", "Encoder.mlmodelc/coremldata.bin",
                     "Decoder.mlmodelc/coremldata.bin", "JointDecisionv3.mlmodelc/coremldata.bin", "parakeet_vocab.json"]
        return try! JSONSerialization.data(withJSONObject: paths.map { ["type": "file", "path": prefix + $0, "size": 100] as [String: Any] })
    }
    @MainActor static func finish(_ store: ModelDownloadStore, key: String, data: Data, status: Int = 200, headers: [String: String]? = nil) throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try data.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        store.receive(.finished(key, file, HTTPURLResponse(url: URL(string: "https://huggingface.co/test")!, statusCode: status, httpVersion: nil, headerFields: headers)))
    }
    @MainActor func testProgressCompletionAndRelaunchReattachesWithoutDuplicates() async throws {
        let root = try root(), first = FakeModelDownloadSession()
        let store = try ModelDownloadStore(root: root, session: first)
        try await store.start(.ultra)
        XCTAssertEqual(store.records[.ultra]?.phase, .preparing)
        try Self.finish(store, key: first.started[0].key, data: Self.listing(model: .ultra))
        XCTAssertEqual(first.started.count, 6)
        let payload = Array(first.started.dropFirst())
        store.receive(.progress(payload[0].key, 50, 50)) // Remaining response length on a resumed transfer.
        XCTAssertEqual(store.records[.ultra]!.size, 500, "the full manifest size stays authoritative")
        XCTAssertEqual(store.records[.ultra]!.fraction, 0.1, accuracy: 0.001)
        XCTAssertFalse(store.isReady(.ultra))
        let second = FakeModelDownloadSession()
        second.surviving = payload.map { .init(key: $0.key, received: $0.key == payload[0].key ? 60 : 0, expected: 100) }
        let relaunched = try ModelDownloadStore(root: root, session: second)
        await relaunched.reattach()
        XCTAssertTrue(second.started.isEmpty, "surviving system tasks must not be duplicated")
        XCTAssertEqual(relaunched.records[.ultra]!.fraction, 0.12, accuracy: 0.001)
        for task in payload { try Self.finish(relaunched, key: task.key, data: Data(repeating: 1, count: 100)) }
        XCTAssertEqual(relaunched.records[.ultra]?.phase, .downloaded)
        XCTAssertTrue(relaunched.isReady(.ultra))
        let third = try ModelDownloadStore(root: root, session: FakeModelDownloadSession())
        await third.reattach()
        XCTAssertTrue(third.isReady(.ultra))
    }
    @MainActor func testCancelResumePersistsDataAndRejectsLateFailure() async throws {
        let root = try root(), session = FakeModelDownloadSession()
        let store = try ModelDownloadStore(root: root, session: session)
        try await store.start(.bark3Clean)
        try Self.finish(store, key: session.started[0].key, data: Self.listing(model: .bark3Clean))
        let old = session.started[1].key, data = Data("resume".utf8)
        store.cancel(.bark3Clean)
        store.receive(.resume(old, data))
        XCTAssertEqual(store.records[.bark3Clean]?.phase, .paused)
        let restoredSession = FakeModelDownloadSession()
        let restored = try ModelDownloadStore(root: root, session: restoredSession)
        await restored.reattach()
        XCTAssertTrue(restoredSession.started.isEmpty, "Cancel survives relaunch")
        try await restored.start(.bark3Clean)
        XCTAssertEqual(restoredSession.started.first?.resume, data)
        XCTAssertNotEqual(restoredSession.started.first?.key, old)
        restored.receive(.failed(old, URLError(.cancelled)))
        XCTAssertEqual(restored.records[.bark3Clean]?.phase, .downloading)
        XCTAssertTrue(restoredSession.started.allSatisfy { !$0.url.path.contains("bark-3.0-clean/bark-3.0-clean") })
    }
    @MainActor func testRelaunchRestartsMissingTaskAndHTTPFailureStaysRetryable() async throws {
        let root = try root(), session = FakeModelDownloadSession()
        let store = try ModelDownloadStore(root: root, session: session)
        try await store.start(.standard)
        let relaunchedSession = FakeModelDownloadSession()
        let relaunched = try ModelDownloadStore(root: root, session: relaunchedSession)
        await relaunched.reattach()
        XCTAssertEqual(relaunchedSession.started.count, 1)
        try Self.finish(relaunched, key: relaunchedSession.started[0].key, data: Data(), status: 503)
        XCTAssertEqual(relaunched.records[.standard]?.phase, .failed)
        try await relaunched.start(.standard)
        XCTAssertEqual(relaunchedSession.started.count, 2)
        XCTAssertEqual(relaunched.records[.standard]?.phase, .preparing)
    }
    @MainActor func testDownloadDoesNotSelectAndSelectionWaitsForDownload() async throws {
        let settings = TranscriberSettings(defaults: try AccountSettings(database: RecapDatabase(path: ":memory:")))
        settings.choice = .parakeet
        var cached: Set<ParakeetModel> = [.standard]
        var release: CheckedContinuation<Void, Never>?
        settings.configureDownloads(cached: { cached.contains($0) }, fetch: { model in
            await withCheckedContinuation { release = $0 }; cached.insert(model)
        }, remove: { cached.remove($0) })
        let download = Task { try await settings.downloadModel(.ultra) }
        while release == nil { await Task.yield() }
        XCTAssertEqual(settings.phoneModel, .standard)
        let select = Task { await settings.selectPhoneModel(.ultra) }
        await Task.yield()
        XCTAssertEqual(settings.phoneModel, .standard, "an incomplete model must not replace the selected model")
        release?.resume(); try await download.value; await select.value
        XCTAssertEqual(settings.phoneModel, .ultra)
        settings.removeModel(.ultra); XCTAssertTrue(cached.contains(.ultra))
        settings.removeModel(.standard); XCTAssertFalse(cached.contains(.standard))
    }
    @MainActor func testCancelledTranscriptionWaitKeepsSystemDownloadRunning() async throws {
        let settings = TranscriberSettings(defaults: try AccountSettings(database: RecapDatabase(path: ":memory:")))
        settings.choice = .parakeet
        let session = FakeModelDownloadSession()
        settings.configureModels(root: try root(), session: session)
        let waiter = Task { try await settings.ensureDownloaded(.standard, wifi: true) }
        for _ in 0..<100 where session.started.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(session.started.count, 1)
        waiter.cancel()
        do { try await waiter.value; XCTFail("the waiter must stop promptly") } catch is CancellationError { }
        XCTAssertEqual(settings.downloads[.standard], .downloading)
        XCTAssertTrue(session.cancelled.isEmpty)
        settings.choice = .apple
        XCTAssertEqual(settings.downloads[.standard], .downloading)
        settings.cancelDownload(.standard)
        XCTAssertEqual(session.cancelled.count, 1)
    }
    @MainActor func testDownloadAloneAndChoiceChangeKeepSelectionIndependent() async throws {
        let settings = TranscriberSettings(defaults: try AccountSettings(database: RecapDatabase(path: ":memory:")))
        settings.choice = .parakeet
        var cached: Set<ParakeetModel> = []
        settings.configureDownloads(cached: { cached.contains($0) }, fetch: { cached.insert($0) }, remove: { _ in })
        try await settings.downloadModel(.bark3Clean)
        XCTAssertEqual(settings.phoneModel, .standard)
        XCTAssertEqual(settings.downloads[.bark3Clean], .downloaded)
        settings.choice = .apple
        XCTAssertEqual(settings.downloads[.bark3Clean], .downloaded)
    }
    @MainActor func testCancelRemainsPausedAcrossAutomaticTranscriptionAttempts() async throws {
        let settings = TranscriberSettings(defaults: try AccountSettings(database: RecapDatabase(path: ":memory:")))
        settings.choice = .parakeet
        let session = FakeModelDownloadSession()
        settings.configureModels(root: try root(), session: session)
        let first = Task { try await settings.ensureDownloaded(.standard, wifi: true) }
        for _ in 0..<100 where session.started.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(session.started.count, 1)
        settings.cancelDownload(.standard)
        do { try await first.value; XCTFail("Cancel must stop the transcription waiter") }
        catch is CancellationError { }
        catch { XCTFail("User cancellation must not count as a transcription failure: \(error)") }
        let attemptCount = session.started.count
        let next = Task { try await settings.ensureDownloaded(.standard, wifi: true) }
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(session.started.count, attemptCount, "automatic catch-up must not resume an owner's cancelled download")
        XCTAssertEqual(settings.progress[.standard]?.phase, .paused)
        next.cancel()
        do { try await next.value; XCTFail("A paused download cannot prepare transcription") }
        catch is CancellationError { }
        // The explicit Resume control can still restart the transfer.
        settings.cancelDownload(.standard)
        let beforeResume = session.started.count
        let resume = Task { try await settings.downloadModel(.standard) }
        for _ in 0..<100 where session.started.count == beforeResume { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertGreaterThan(session.started.count, beforeResume)
        XCTAssertEqual(settings.progress[.standard]?.phase, .preparing)
        settings.cancelDownload(.standard)
        _ = try? await resume.value
    }
    @MainActor func testNotificationsOnlyOutsideForegroundForSuccessAndFailure() async {
        let center = ModelDownloadTestNotifications()
        var foreground = true
        let notifications = ModelDownloadNotifications(foreground: { foreground }, center: center)
        await notifications.completed(model: .standard, success: true)
        await notifications.completed(model: .standard, success: false)
        XCTAssertTrue(center.requests.isEmpty)
        foreground = false
        await notifications.completed(model: .standard, success: true)
        await notifications.completed(model: .standard, success: false)
        XCTAssertEqual(center.requests.map { $0.content.title }, ["Model downloaded", "Model download failed"])
        center.status = .denied
        await notifications.completed(model: .standard, success: true)
        XCTAssertEqual(center.requests.count, 2)
        XCTAssertEqual(center.asked, 0, "completion must never prompt")
    }
    @MainActor func testCompletionNotificationIsSilentAndPassiveButFailureKeepsItsSound() {
        let done = ModelDownloadNotifications.content(model: .standard, success: true)
        XCTAssertNil(done.sound)
        XCTAssertEqual(done.interruptionLevel, .passive)
        let failed = ModelDownloadNotifications.content(model: .standard, success: false)
        XCTAssertEqual(failed.sound, .default)
        XCTAssertEqual(failed.interruptionLevel, .active)
    }
    @MainActor func testRepeatedCompletionsReuseOneIdentifierPerModel() async {
        let center = ModelDownloadTestNotifications()
        let notifications = ModelDownloadNotifications(foreground: { false }, center: center)
        await notifications.completed(model: .standard, success: true)
        await notifications.completed(model: .standard, success: true)
        XCTAssertEqual(Set(center.requests.map(\.identifier)).count, 1)
    }
    func testRuleNotificationKeepsItsSoundForTheOwnersExplicitNotifySwitch() {
        let rule = RecordingRule(trigger: .init(thing: .charging, moment: .starts), actions: [.start], notify: true)
        let content = LocalRuleNotifier.content(rule)
        XCTAssertEqual(content.sound, .default)
        XCTAssertEqual(content.categoryIdentifier, LocalRuleNotifier.category)
    }
    @MainActor func testBackgroundHandoffWaitsForDrainAndNotifiesOnce() async throws {
        let session = FakeModelDownloadSession(), center = ModelDownloadTestNotifications()
        let store = try ModelDownloadStore(root: root(), session: session, notifications: .init(foreground: { false }, center: center))
        try await store.start(.standard)
        try Self.finish(store, key: session.started[0].key, data: Self.listing(model: .standard))
        var finished = false
        store.handleBackgroundEvents { finished = true }
        for job in Array(session.started.dropFirst()) { try Self.finish(store, key: job.key, data: Data(repeating: 0, count: 100)) }
        XCTAssertFalse(finished)
        store.receive(.drained)
        for _ in 0..<30 where !finished { await Task.yield() }
        XCTAssertTrue(finished)
        XCTAssertEqual(center.requests.count, 1)
        store.receive(.drained)
        await Task.yield()
        XCTAssertEqual(center.requests.count, 1)
        let config = BackgroundModelSession.configuration()
        XCTAssertEqual(config.identifier, BackgroundModelSession.identifier)
        XCTAssertTrue(config.sessionSendsLaunchEvents)
        XCTAssertFalse(config.allowsCellularAccess)
    }
}
