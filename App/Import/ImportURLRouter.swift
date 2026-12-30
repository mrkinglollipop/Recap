import SwiftUI
import UIKit
import OSLog

/// Scene callbacks and SwiftUI share the same model and presentation request.
@MainActor final class ImportURLRouter: ObservableObject {
    static let shared = ImportURLRouter()
    @Published private(set) var request = 0
    private let staging: ImportStaging
    private let model: @MainActor () -> ImportsModel
    private let sample: () -> Bool
    private let now: () -> Date
    private var recent: [URL: Date] = [:]
    private var swept = false
    private var pendingSwiftUI: [URL: Task<Void, Never>] = [:]
    init(staging: ImportStaging = ImportStaging(), model: @escaping @MainActor () -> ImportsModel = { TranscriptsModel.shared.importsModel },
         sample: @escaping () -> Bool = { ImportURLRouter.suppressed() }, now: @escaping () -> Date = Date.init) {
        self.staging = staging; self.model = model; self.sample = sample; self.now = now
    }
    /// Sample day and the DEBUG import bench both ignore every file hand-off (and never sweep staging).
    nonisolated static func suppressed(sampleDay: Bool = RecapLaunch.sampleDay, normalLaunch: Bool = NormalLaunch.allowed) -> Bool { sampleDay || !normalLaunch }
    func connect(_ handoffs: [(URL, Bool)]) {
        guard !sample() else { return }
        if !swept { staging.sweep(preserving: handoffs.map { $0.0 } + Array(pendingSwiftUI.keys)); swept = true }
        for (url, inPlace) in handoffs { open(url, openInPlace: inPlace) }
    }
    /// SwiftUI supplies no ownership metadata and may arrive just before the scene callback.
    /// Give the authoritative scene delivery a short window, retaining a fallback for SwiftUI-only delivery.
    @discardableResult func openFromSwiftUI(_ url: URL) -> Bool {
        guard url.isFileURL, !sample() else { return false }
        let key = url.standardizedFileURL
        if let delivered = recent[key], now().timeIntervalSince(delivered) < 2 { return true }
        guard pendingSwiftUI[key] == nil else { return true }
        pendingSwiftUI[key] = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(150)) }
            catch { return }
            guard let self else { return }
            self.pendingSwiftUI.removeValue(forKey: key)
            self.open(url)
        }
        return true
    }
    @discardableResult func open(_ url: URL, openInPlace: Bool? = nil) -> Bool {
        guard url.isFileURL, !sample() else { return false }
        let time = now(), key = url.standardizedFileURL
        pendingSwiftUI.removeValue(forKey: key)?.cancel()
        recent = recent.filter { time.timeIntervalSince($0.value) < 2 }
        guard recent[key] == nil else { return true }
        recent[key] = time
        // Expire even if no more URLs arrive; do not retain a source path for the rest of the app session.
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            if self?.recent[key] == time { self?.recent.removeValue(forKey: key) }
        }
        let imports = model()
        let copy = openInPlace == false || (openInPlace == nil && staging.isInboxCopy(url))
        do {
            if copy {
                let staged = try staging.stage(url)
                imports.pick(staged.url, cleanup: staged.release, door: "open_in")
            } else { imports.pick(url, door: "open_in") }
        } catch {
            if copy { staging.discardCopy(url) }
            imports.rejectIncomingFile()
        }
        request += 1
        return true
    }
}

/// Apple's UIApplicationDelegateAdaptor scene-delegate pattern preserves SwiftUI's window hosting.
final class RecapAppDelegate: NSObject, UIApplicationDelegate {
    private let archiveDelegate = ArchiveAppDelegate()
    // Instance seam: launch tests replace the unrelated process-global registrations.
    var startLaunchServices: () -> Void = {
        let modelsConfigured: Bool
        if let storage = try? RecapStorage.shared.get() {
            TranscriberSettings.shared.configureModels(root: storage.root.appendingPathComponent("models"))
            modelsConfigured = true
        } else { modelsConfigured = false }
        SiriRuntime.start()
        BackgroundTranscriptionTask.register()
        ClaudeFeedRuntime.registerForPush()
        // BKG1: a background launch (the pendant reconnecting, a place event) also starts
        // transcription, conversation closing and recaps, which used to wait for the first
        // screen. Only when capture opened storage.
        guard CaptureBootstrap.started else { return }
        if CaptureRuntime.shared.startupError == nil {
            MainActor.assumeIsolated { _ = TranscriptsModel.shared }
        } else {
            // P25-1: a launch before first unlock starts capture later, once storage opens; the same work follows it.
            CaptureRuntime.shared.onLateStart = {
                if !modelsConfigured, let storage = try? RecapStorage.shared.get() {
                    TranscriberSettings.shared.configureModels(root: storage.root.appendingPathComponent("models"))
                }
                MainActor.assumeIsolated { _ = TranscriptsModel.shared }
            }
        }
    }
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        let source: AwakeCPUProbe.Source
        if launchOptions?[.location] != nil { source = .location }
        else if launchOptions?[.bluetoothCentrals] != nil { source = .bluetoothLink }
        else if launchOptions?[.remoteNotification] != nil { source = .push }
        else { source = .launch }
        HeatTelemetry.wake(source, .enter, background: application.applicationState == .background)
        defer { HeatTelemetry.wake(source, .leave) }
        ColdLaunchRevealPolicy.launchedAt = Date()
        CaptureBootstrap.startCapture() // Includes location-event background launches, before any scene exists.
        startLaunchServices()
        return true
    }

    // SwiftUI supports one app-delegate adaptor. Preserve the archive callback on that same delegate.
    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        HeatTelemetry.wake(.urlSession, .enter)
        let complete = {
            HeatTelemetry.wake(.urlSession, .leave)
            completionHandler()
        }
        if identifier == BackgroundModelSession.identifier {
            if let storage = try? RecapStorage.shared.get() {
                TranscriberSettings.shared.configureModels(root: storage.root.appendingPathComponent("models"))
            }
            TranscriberSettings.shared.handleBackgroundEvents(completion: complete)
        } else if identifier == ServerUploadURLSession.identifier {
            // Recap server chunks finished while the app slept: the engine sends the next chunk or completes the upload.
            ServerUploadURLSession.handleEvents(complete)
        } else {
            archiveDelegate.application(application, handleEventsForBackgroundURLSession: identifier, completionHandler: complete)
        }
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        Task { @MainActor in await ClaudeFeedRuntime.shared?.receivedPushToken(deviceToken) }
    }
    func application(_ application: UIApplication, didReceiveRemoteNotification userInfo: [AnyHashable:Any],
                     fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void) {
        HeatTelemetry.wake(.push, .enter)
        guard ClaudeFeedRuntime.pushEnabled, let aps = userInfo["aps"] as? [String:Any], (aps["content-available"] as? Int) == 1 else {
            HeatTelemetry.wake(.push, .leave)
            completionHandler(.noData); return
        }
        Task { @MainActor in
            // Cloud stage 1: the same silent push means "a processing result may be ready" (contract decision 9).
            async let processing: Void = ServerProcessingEngine.wake()
            async let recapResults: Void = ProcessingRuntime.serverRecapPushWake()
            let success = await ClaudeFeedRuntime.silentWake()
            await processing
            await recapResults
            HeatTelemetry.wake(.push, .leave)
            await HeatTelemetry.checkpoint()
            completionHandler(success ? .newData : .failed)
        }
    }

    func application(_ application: UIApplication, configurationForConnecting session: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(name: nil, sessionRole: session.role)
        configuration.delegateClass = RecapSceneDelegate.self
        return configuration
    }
}
final class RecapSceneDelegate: NSObject, UIWindowSceneDelegate {
    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
        Logger(subsystem: RecapIdentity.logSubsystem, category: "FileHandoff").info("scene connect")
        ImportURLRouter.shared.connect(options.urlContexts.map { context in
            logMode(context); return (context.url, context.options.openInPlace)
        })
    }
    func scene(_ scene: UIScene, openURLContexts contexts: Set<UIOpenURLContext>) {
        Logger(subsystem: RecapIdentity.logSubsystem, category: "FileHandoff").info("scene URLs")
        open(contexts)
    }
    private func logMode(_ context: UIOpenURLContext) {
        guard context.url.isFileURL else { return }
        let log = Logger(subsystem: RecapIdentity.logSubsystem, category: "FileHandoff")
        if context.options.openInPlace { log.info("scene file in place") }
        else { log.info("scene file copy") }
    }
    private func open(_ contexts: Set<UIOpenURLContext>) {
        for context in contexts {
            logMode(context)
            ImportURLRouter.shared.open(context.url, openInPlace: context.options.openInPlace)
        }
    }
}
