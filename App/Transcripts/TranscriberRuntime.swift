import Foundation
import Combine
import UIKit
import OSLog

/// Holds Parakeet's heavy-model lease across one draft pass's batches.
private actor DraftLease {
    private var token: HeavyModelLease.Token?
    var held: Bool { token != nil }
    func take() async throws -> Bool {
        if token != nil { return true }
        // Never wait behind another heavy model during the draft: this batch uses Apple instead. The refusal is
        // recorded, so an upgrade pass holding the model yields the lease at its next segment boundary.
        guard let granted = await HeavyModelLease.shared.tryAcquire() else { return false }
        token = granted
        return true
    }
    func release() async {
        if let token { await HeavyModelLease.shared.release(token) }
        token = nil
    }
}

@MainActor enum TranscriberRuntime {
    private static let log = Logger(subsystem: RecapIdentity.logSubsystem, category: "Transcription")
    /// The runtime's routing seam also lets fake engines prove offline/keyless behavior.
    static func cloudPlan(cloudAllowed: Bool, hasNetwork: Bool, hasKey: Bool,
                          local: () -> TranscriptionUpgradeQueue.Plan,
                          cloud: () -> TranscriptionUpgradeQueue.Plan) -> TranscriptionUpgradeQueue.Plan {
        cloudAllowed ? cloud() : local()
    }

    /// Tries each downloaded Parakeet model before using Apple. A model can still be unusable after
    /// `isCached` succeeds (for example ModelLoadGuard may have disabled it after Core ML crashes).
    /// Cancellation is the one failure that must stop the pass rather than silently changing engines.
    static func phoneFallback(useApple: Bool,
                              parakeetCandidates: [() async throws -> (any STTEngine)?],
                              apple: () -> any STTEngine) async throws -> any STTEngine {
        guard !useApple else { return apple() }
        for candidate in parakeetCandidates {
            do {
                if let engine = try await candidate() { return engine }
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as URLError where error.code == .cancelled {
                throw CancellationError()
            } catch {
                continue
            }
        }
        return apple()
    }

    // MARK: Route (CTX1)

    /// Whether an OpenRouter key is saved. Read from the keychain once and again only after the
    /// provider settings change: it used to be read on the main actor once per segment per refresh.
    private static var keyPresence: Bool?
    private static var keyObserver: NSObjectProtocol?
    static var hasKey: Bool {
        if keyObserver == nil {
            keyObserver = NotificationCenter.default.addObserver(forName: ProviderSettings.didChange, object: nil, queue: .main) { note in
                MainActor.assumeIsolated {
                    let change = note.userInfo?["change"] as? String
                    let provider = note.userInfo?["provider"] as? String
                    guard (provider == "openrouter" && ["key", "keyRemoved"].contains(change ?? ""))
                            || change == "onDeviceOnly" else { return }
                    keyPresence = nil
                    resetCloudFailure()
                }
            }
        }
        if let keyPresence { return keyPresence }
        let present = (try? ProviderSettings.shared.keys.contains(.openrouter)) == true
        keyPresence = present
        return present
    }
    /// Tests and the settings screen's key editor call this after saving or removing a key.
    static func forgetKeyPresence() { keyPresence = nil }
    /// Transient refusals get three real provider attempts before local failover. Permanent
    /// refusals fail over immediately. Offline time is not an attempt.
    private static var cloudFailedAt: Date?
    private static var cloudFailures = 0
    private static var cloudFailureKind: CloudFailureKind?
    private static var cloudFailureStatus: Int?
    private static var routeSignature: TranscriptionRouteSignature?
    static var activeCloudFailure: CloudFailureKind? { cloudFailureIsActive ? cloudFailureKind : nil }
    static let cloudCooldown: TimeInterval = 1_800
    static func cloudCooldown(failures: Int) -> TimeInterval {
        failures >= 3 ? min(600 * pow(2, Double(failures - 3)), cloudCooldown) : 0
    }
    static func shouldFallback(kind: CloudFailureKind, failures: Int) -> Bool { kind.isPermanent || failures >= 3 }
    private static var cloudFailureIsActive: Bool {
        cloudFailureIsActive(at: .now)
    }
    static func cloudFailureIsActive(at now: Date) -> Bool {
        guard let cloudFailedAt else { return false }
        let interval = cloudFailureKind?.isPermanent == true ? cloudCooldown : cloudCooldown(failures: max(3, cloudFailures))
        return now.timeIntervalSince(cloudFailedAt) < interval
    }
    static var cloudFailureCount: Int { cloudFailures }
    @discardableResult static func cloudFailed(_ error: Error) -> Bool {
        let kind = CloudFailureKind.from(error)
        if kind == .noConnection { refreshRoute(); return true }
        cloudFailures += 1
        cloudFailureKind = kind
        cloudFailureStatus = (error as? CloudTranscriptionError).flatMap {
            if case let .http(status, _) = $0 { return status }; return nil
        }
        cloudFailedAt = shouldFallback(kind: kind, failures: cloudFailures) ? .now : nil
        let detail = TranscriptionUpgradeFailure.detail(error)
        log.info("cloud draft failed: \(detail, privacy: .public)")
        if let database = routeDatabase {
            let status = (error as? CloudTranscriptionError).map { error in
                if case let .http(status, _) = error { return String(status) }; return "unknown"
            } ?? "unknown"
            Task.detached(priority: .utility) {
                try? await database.queue.write { db in
                    try db.execute(sql: "INSERT INTO connection_event(time,kind,detail,app_state) VALUES(?,'transcription_cloud_failure',?,'active')",
                                   arguments: [Date().timeIntervalSince1970, "status=\(status) category=\(kind.rawValue)"])
                }
            }
        }
        refreshRoute()
        return shouldFallback(kind: kind, failures: cloudFailures)
    }
    static func cloudSucceeded() {
        guard cloudFailures > 0 || cloudFailedAt != nil else { return }
        cloudFailures = 0; cloudFailedAt = nil; cloudFailureKind = nil; cloudFailureStatus = nil
        refreshRoute()
    }
    static func resetCloudFailure() {
        cloudFailures = 0; cloudFailedAt = nil; cloudFailureKind = nil; cloudFailureStatus = nil
        refreshRoute()
    }
    /// Tells Core's heavy-work pacing whether the iPhone is on battery.
    private static var batteryObserver: NSObjectProtocol?
    static func watchBattery() {
        guard batteryObserver == nil else { return }
        UIDevice.current.isBatteryMonitoringEnabled = true
        let read = { HeavyWorkPacing.onBattery = UIDevice.current.batteryState == .unplugged }
        read()
        batteryObserver = NotificationCenter.default.addObserver(forName: UIDevice.batteryStateDidChangeNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { read() }
        }
    }
    private static var parakeetCached: (ParakeetModel) -> Bool = { _ in false }
    private static var routeDatabase: RecapDatabase?
    private static var settingsObserver: NSObjectProtocol?

    /// Cached server presence for `presentCloudBlocker` display wording. Refreshed off the main thread
    /// so `route` and `refreshRoute` never block `@MainActor` on `ServerProcessingSettings.liveRead()`.
    private static var serverPresence: ServerProcessingPresence?
    private static var serverPresenceGeneration = 0
    private static var serverPresenceAccountGeneration = 0
    private static var serverPresenceTask: Task<Void, Never>?
    private static var cancelServerPresenceWork: (() -> Void)?
    private static var serverPresenceReader: () -> ServerProcessingPresence = { ServerProcessingSettings.liveRead().presence }
    private static var serverPresenceNotifications: NotificationCenter = .default
    private static var serverPresenceProviderObserver: NSObjectProtocol?
    private static var serverPresenceAccountObserver: AnyCancellable?

    private static var cachedServerPresence: ServerProcessingPresence {
        serverPresence ?? ServerProcessingSettings.defaultPresence
    }
    static var cachedServerWaits: Bool {
        TranscriberRoute.serverWaits(cachedServerPresence)
    }

    private static func ensureServerPresenceObservers() {
        if serverPresenceProviderObserver == nil {
            serverPresenceProviderObserver = serverPresenceNotifications.addObserver(
                forName: ProviderSettings.didChange, object: nil, queue: nil
            ) { note in
                let change = note.userInfo?["change"] as? String
                guard change == "onDeviceOnly" else { return }
                let handle: @MainActor () -> Void = {
                    invalidateServerPresence(clearCache: true)
                }
                if Thread.isMainThread { MainActor.assumeIsolated(handle) }
                else { Task { @MainActor in handle() } }
            }
        }
        if serverPresenceAccountObserver == nil,
           UIApplication.shared.applicationState == .active,
           let account = AccountCoordinator.shared {
            serverPresenceAccountObserver = account.$session
                .map { $0?.accountID }
                .removeDuplicates()
                .dropFirst()
                .sink { accountID in
                    handleServerPresenceAccountChange(signedIn: accountID != nil)
                }
        }
    }

    private static func invalidateServerPresence(clearCache: Bool) {
        serverPresenceGeneration += 1
        serverPresenceTask?.cancel()
        serverPresenceTask = nil
        cancelServerPresenceWork?()
        cancelServerPresenceWork = nil
        if clearCache { serverPresence = nil }
    }

    static func updateCachedServerPresence(_ presence: ServerProcessingPresence) {
        invalidateServerPresence(clearCache: false)
        serverPresence = presence
    }

    static func handleServerPresenceAccountChange(signedIn: Bool, settings: TranscriberSettings = .shared) {
        serverPresenceAccountGeneration += 1
        invalidateServerPresence(clearCache: true)
        if signedIn {
            _ = refreshRoute(settings: settings)
        } else {
            publishRoute(route(settings: settings), to: settings)
        }
    }

    static func configureServerPresenceForTesting(reader: (() -> ServerProcessingPresence)? = nil,
                                                  notificationCenter: NotificationCenter = .default) {
        if let serverPresenceProviderObserver {
            serverPresenceNotifications.removeObserver(serverPresenceProviderObserver)
            self.serverPresenceProviderObserver = nil
        }
        serverPresenceNotifications = notificationCenter
        if let reader { serverPresenceReader = reader }
    }

    static func resetServerPresenceForTesting() {
        invalidateServerPresence(clearCache: true)
        serverPresenceAccountGeneration += 1
        if let serverPresenceProviderObserver {
            serverPresenceNotifications.removeObserver(serverPresenceProviderObserver)
            self.serverPresenceProviderObserver = nil
        }
        serverPresenceAccountObserver?.cancel()
        serverPresenceAccountObserver = nil
        serverPresenceNotifications = .default
        serverPresenceReader = { ServerProcessingSettings.liveRead().presence }
    }

    static func waitForServerPresenceRefreshForTesting() async {
        await serverPresenceTask?.value
    }

    private static func shouldRefreshServerPresence(for route: TranscriberRoute) -> Bool {
        guard case .cloud = route.engine else { return false }
        return route.reason != nil || serverPresence == nil
    }

    private static func scheduleServerPresenceRefresh(settings: TranscriberSettings) {
        invalidateServerPresence(clearCache: false)
        let token = serverPresenceGeneration
        serverPresenceTask = Task { @MainActor in
            await runServerPresenceRefresh(token: token, settings: settings, clearTask: true)
        }
    }

    static func refreshServerPresenceNow(settings: TranscriberSettings = .shared) async {
        ensureServerPresenceObservers()
        guard !Task.isCancelled else { return }
        invalidateServerPresence(clearCache: false)
        let token = serverPresenceGeneration
        await runServerPresenceRefresh(token: token, settings: settings, clearTask: false)
    }

    private static func runServerPresenceRefresh(token: Int, settings: TranscriberSettings, clearTask: Bool) async {
        guard !Task.isCancelled, token == serverPresenceGeneration else { return }
        let accountToken = serverPresenceAccountGeneration
        let readPresence = serverPresenceReader
        let work = Task.detached(priority: .userInitiated) { () -> ServerProcessingPresence? in
            guard !Task.isCancelled else { return nil }
            let presence = readPresence()
            guard !Task.isCancelled else { return nil }
            return presence
        }
        cancelServerPresenceWork = { work.cancel() }
        let presence = await withTaskCancellationHandler(operation: {
            await work.value
        }, onCancel: {
            work.cancel()
        })
        if token == serverPresenceGeneration {
            cancelServerPresenceWork = nil
            if clearTask { serverPresenceTask = nil }
        }
        guard !Task.isCancelled,
              token == serverPresenceGeneration,
              accountToken == serverPresenceAccountGeneration,
              let presence else { return }
        serverPresence = presence
        publishRoute(route(settings: settings), to: settings)
    }

    private static func publishRoute(_ route: TranscriberRoute, to settings: TranscriberSettings) {
        guard settings.activeRoute != route else { return }
        settings.activeRoute = route
        log.info("transcriber route: \(route.line, privacy: .public)")
        if let database = routeDatabase {
            // Diagnostics keep the provider's status code; the screen shows only the plain words.
            let line = route.reason.map { route.line + " [" + $0 + "]" } ?? route.line
            Task.detached(priority: .utility) {
                try? await database.queue.write { db in
                    try db.execute(sql: "INSERT INTO connection_event(time,kind,detail,app_state) VALUES(?,'transcriber_route',?,'active')",
                                   arguments: [Date().timeIntervalSince1970, line])
                }
            }
        }
    }

    /// The engine new audio goes to now. `override` is a recording rule's transcriber choice.
    static func route(override: TranscriberSettings.Choice? = nil, settings: TranscriberSettings = .shared,
                      provider: ProviderSettings = .shared) -> TranscriberRoute {
        ensureServerPresenceObservers()
        let choice = override ?? settings.choice
        let onDeviceOnly = provider.onDeviceOnly
        var route = TranscriberRoute.resolve(choice: choice, onDeviceOnly: onDeviceOnly,
            hasNetwork: TranscriberWiFi.shared.hasNetwork || !TranscriberWiFi.shared.pathKnown, hasKey: hasKey,
            parakeetCached: parakeetCached(settings.phoneModel), appleFallback: settings.appleFallback,
            cloudFailure: cloudFailureIsActive ? cloudFailureKind : nil, cloudFailureStatus: cloudFailureStatus,
            model: settings.model, modelName: TranscriberRoute.modelName(settings.model, catalog: settings.models))
        route.allowsPhoneFallback = settings.cloudPhoneFallback
        route.presentCloudBlocker(fallback: settings.cloudPhoneFallback,
                                  serverWaits: TranscriberRoute.serverWaits(cachedServerPresence))
        return route
    }
    /// Publishes the setting's route on Transcription settings and logs every change, with its
    /// reason, to the device log and the support export's connection events.
    @discardableResult static func refreshRoute(settings: TranscriberSettings = .shared) -> TranscriberRoute {
        let current = route(settings: settings)
        publishRoute(current, to: settings)
        if shouldRefreshServerPresence(for: current) {
            scheduleServerPresenceRefresh(settings: settings)
        } else {
            invalidateServerPresence(clearCache: false)
        }
        return current
    }

    // MARK: Wiring

    static func queue(repository: TranscriptRepository, background: TranscriptionBackgroundRun) -> TranscriptionUpgradeQueue {
        make(repository: repository, background: background).queue
    }

    static func make(repository: TranscriptRepository, background: TranscriptionBackgroundRun) -> (queue: TranscriptionUpgradeQueue, draft: DraftTranscriber) {
        let settings = TranscriberSettings.shared
        watchBattery()
        settings.configureModels(root: repository.root.appendingPathComponent("models"))
        let parakeet = ParakeetRuntime(directory: repository.root.appendingPathComponent("models/parakeet-tdt-0.6b-v3"), database: repository.database)
        let cloud = OpenRouterTranscriber(database: repository.database)
        _ = TranscriberWiFi.shared
        parakeetCached = { parakeet.isCached($0) }
        routeDatabase = repository.database
        Task { @MainActor in await TranscriberWiFi.shared.waitForPath(); refreshRoute() }
        if settingsObserver == nil {
            routeSignature = TranscriptionRouteSignature.current
            settingsObserver = NotificationCenter.default.addObserver(forName: TranscriberSettings.didChange, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated {
                    let next = TranscriptionRouteSignature.current
                    guard next != routeSignature else { refreshRoute(); return }
                    routeSignature = next
                    resetCloudFailure()
                }
            }
        }
        /// `forRule`: a rule's own transcriber choice (RUL-E1) uses the model as it is, without starting a download.
        func localPlan(allowCloudFallback: Bool = false, forRule: Bool = false, wanted: Int? = nil, reason: String? = nil) -> TranscriptionUpgradeQueue.Plan {
            if allowCloudFallback && settings.appleFallback {
                return .init(provenance: .apple, makeEngines: { _ in { SpeechAnalyzerEngine() } }, wantedRank: wanted, routeReason: reason)
            }
            let model = settings.phoneModel
            if !parakeet.isCached(model) && !TranscriberWiFi.shared.isAvailable {
                settings.report("Parakeet needs Wi-Fi to download. Using Apple.")
            }
            return .init(provenance: model.provenance, needsHeavyLease: true, maxChunkSeconds: 30,
                isReady: { parakeet.isCached(model) || TranscriberWiFi.shared.isAvailable },
                unavailableReason: "Parakeet needs Wi-Fi to download. Connect to Wi-Fi to continue.",
                status: { text in await MainActor.run { settings.report(text) } }, makeEngines: { _ in
                do {
                    if !forRule { try await settings.ensureDownloaded(model, wifi: TranscriberWiFi.shared.isAvailable, allowCloudFallback: allowCloudFallback) }
                    try await parakeet.prepare(model: model, wifi: TranscriberWiFi.shared.isAvailable, allowCloudFallback: allowCloudFallback) { text in
                        await MainActor.run { settings.report(text) }
                    }
                } catch is CancellationError { throw CancellationError() }
                // prepare already said this model can't run on this iOS; retrying on Wi-Fi won't help.
                catch let error as ModelLoadGuard.Disabled { throw error }
                catch {
                    await MainActor.run { settings.report("Parakeet unavailable. Keeping Apple drafts; retry on Wi-Fi.") }
                    throw error
                }
                return { ParakeetEngine(transcribeDetailed: { audio in
                    try await HeavyWorkPacing.pace()
                    return try await parakeet.transcribeDetailed(audio)
                }, provenance: model.provenance) }
            }, unload: { await parakeet.unload() }, wantedRank: wanted, routeReason: reason)
        }
        // `override` is a recording rule's transcriber for this audio (RUL-E1); nil uses the setting.
        let makePlan: (String?) async -> TranscriptionUpgradeQueue.Plan? = { override in
            await TranscriberWiFi.shared.waitForPath()
            return await MainActor.run {
                let choice = override.flatMap(TranscriberSettings.Choice.init(rawValue:)) ?? settings.choice
                // A rule may pick Cloud while the setting is something else; On-device only still wins.
                let cloudAllowed = override != nil ? !ProviderSettings.shared.onDeviceOnly : settings.cloudAllowed
                switch choice {
                case .apple: return .init(provenance: .apple, makeEngines: { _ in { SpeechAnalyzerEngine() } })
                case .parakeet: return localPlan(forRule: override != nil)
                case .cloud:
                    let route = override == nil ? refreshRoute() : self.route(override: .cloud)
                    // A Cloud selection stays Cloud while offline, keyless, or retrying.
                    return cloudPlan(cloudAllowed: cloudAllowed, hasNetwork: TranscriberWiFi.shared.hasNetwork || !TranscriberWiFi.shared.pathKnown,
                        hasKey: hasKey, local: {
                            // CTX1: the stand-in keeps wanting Cloud, and says why on Home and in Settings.
                            localPlan(allowCloudFallback: true, wanted: TranscriberRoute.cloudRank,
                                      reason: route.reason ?? "Cloud unavailable. Using this iPhone")
                        }, cloud: {
                            let model = settings.model
                            let provenance = OpenRouterTranscriber.provenance(model: model)
                            return .init(provenance: provenance, maxChunkSeconds: 30, status: { text in await MainActor.run { settings.report(text) } }, makeEngines: { canUseAudio in
                                let key = try await MainActor.run { () throws -> String in
                                    guard (override != nil ? !ProviderSettings.shared.onDeviceOnly : settings.cloudAllowed), settings.model == model,
                                          let key = try ProviderSettings.shared.keys.read(for: .openrouter), !key.isEmpty else { throw ProviderError.authentication }
                                    return key
                                }
                                return { ParakeetEngine(transcribeDetailed: { audio in
                                    try await cloud.transcribeDetailed(audio, model: model, key: key, allowed: {
                                        let enabled = await MainActor.run { (override != nil ? !ProviderSettings.shared.onDeviceOnly : settings.cloudAllowed) && settings.model == model && hasKey }
                                        guard enabled else { return false }; return await canUseAudio()
                                    }, keep: {
                                        // Paid already: drop only for revoked cloud consent or a forget.
                                        guard await MainActor.run(body: { !ProviderSettings.shared.onDeviceOnly }) else { return false }
                                        return await canUseAudio.keep()
                                    })
                                }, provenance: provenance, speechCheck: { raw in
                                    guard await MainActor.run(body: { settings.skipSilence }) else { return nil }
                                    return CloudSpeechCheck.reason(raw)
                                }) }
                            // LCL2: offline audio waits for the network rather than spending its attempts.
                            }, reachable: { await MainActor.run { TranscriberWiFi.shared.hasNetwork || !TranscriberWiFi.shared.pathKnown } })
                    })
                }
            }
        }
        let lease = DraftLease()
        let draft = DraftTranscriber(database: repository.database, engines: .init(
            route: { override in
                await TranscriberWiFi.shared.waitForPath()
                return await MainActor.run { override == nil ? refreshRoute() : route(override: override) }
            },
            cloud: { model in
                let key = try await MainActor.run { () throws -> String in
                    guard !ProviderSettings.shared.onDeviceOnly, let key = try ProviderSettings.shared.keys.read(for: .openrouter), !key.isEmpty else { throw ProviderError.authentication }
                    return key
                }
                let provenance = OpenRouterTranscriber.provenance(model: model)
                return ParakeetEngine(transcribeDetailed: { audio in
                    try await cloud.transcribeDetailed(audio, model: model, key: key, allowed: {
                        await MainActor.run { !ProviderSettings.shared.onDeviceOnly && hasKey }
                    }, keep: { await MainActor.run { !ProviderSettings.shared.onDeviceOnly } })
                }, provenance: provenance, speechCheck: { raw in
                    guard await MainActor.run(body: { settings.skipSilence }) else { return nil }
                    return CloudSpeechCheck.reason(raw)
                })
            },
            parakeet: {
                let selected = await MainActor.run { settings.phoneModel }
                guard let model = ([selected] + ParakeetModel.allCases.filter { $0 != selected })
                    .first(where: { parakeet.isCached($0) }), try await lease.take() else { return nil }
                try await parakeet.prepare(model: model, wifi: false) { _ in }
                return ParakeetEngine(transcribeDetailed: { audio in
                    try await HeavyWorkPacing.pace()
                    return try await parakeet.transcribeDetailed(audio)
                }, provenance: model.provenance)
            },
            apple: { SpeechAnalyzerEngine() },
            phoneFallback: {
                let useApple = await MainActor.run { settings.appleFallback }
                let selected = await MainActor.run { settings.phoneModel }
                let candidates: [() async throws -> (any STTEngine)?] = ([selected] + ParakeetModel.allCases.filter { $0 != selected })
                    .filter { parakeet.isCached($0) }
                    .map { model in
                        {
                            guard try await lease.take() else { return nil }
                            try await parakeet.prepare(model: model, wifi: false) { _ in }
                            return ParakeetEngine(transcribeDetailed: { audio in
                                try await HeavyWorkPacing.pace()
                                return try await parakeet.transcribeDetailed(audio)
                            }, provenance: model.provenance) as (any STTEngine)
                        }
                    }
                return try await phoneFallback(useApple: useApple, parakeetCandidates: candidates,
                                               apple: { SpeechAnalyzerEngine() })
            },
            cloudFailed: { error in await MainActor.run { cloudFailed(error) } },
            cloudSucceeded: { await MainActor.run { cloudSucceeded() } },
            release: {
                guard await lease.held else { return }
                await parakeet.unload(); await lease.release()
            }))
        let queue = TranscriptionUpgradeQueue(repository: repository, mayRun: {
            await MainActor.run { UIApplication.shared.applicationState == .active || background.isRunning }
        }, rulePlan: { await makePlan($0) }, plan: { await makePlan(nil) })
        return (queue, draft)
    }
}

// The phone retains the existing shared settings download path.
extension ParakeetRuntime {
    init(directory: URL, database: RecapDatabase? = nil) {
        self.init(directory: directory, database: database, ensureDownloaded: { model, wifi, fallback in
            try await TranscriberSettings.shared.ensureDownloaded(model, wifi: wifi, allowCloudFallback: fallback)
        })
    }
}
