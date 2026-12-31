import SwiftUI

/// Owned outside the page so leaving Settings does not cancel the check. SO-F: Claude's route is
/// tested on Claude's Message Batches (`ClaudeBatchCheck`); xAI keeps `BatchLiveCheck`. A test that
/// does not pass turns the switch back off and leaves one line saying so.
@MainActor final class BatchRouteCheck: ObservableObject {
    static let shared = BatchRouteCheck()
    @Published private(set) var testing = false
    /// The last test failed and turned Cheaper Route off; cleared when the switch is next turned on.
    @Published private(set) var failed = false
    private var task: Task<Void, Never>?
    private let defaults: AccountSettings
    private var observer: NSObjectProtocol?
    init(defaults: AccountSettings = .standard) {
        self.defaults = defaults
        // A relaunch resumes the checkpointed batch instead of sending it again.
        if defaults.object(forKey: "processing.batch.testingSince") != nil {
            Task { @MainActor in
                let settings = ProviderSettings.shared
                if Self.testable(settings) {
                    start(settings: settings, route: BatchRouteState(defaults: defaults, appVersion: BatchRouteState.currentAppVersion))
                } else { defaults.removeObject(forKey: "processing.batch.testingSince") }
            }
        }
        observer = NotificationCenter.default.addObserver(forName: ProviderSettings.didChange, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in if !Self.testable(ProviderSettings.shared) { self?.cancel() } }
        }
    }
    deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }

    /// Claude with a key for the account in use, or xAI with its key; never On-device only.
    static func testable(_ settings: ProviderSettings) -> Bool {
        guard !settings.onDeviceOnly else { return false }
        switch settings.provider {
        case .anthropic: return (try? settings.keys.containsClaude(account: ClaudeBatchAccounts.current(defaults: settings.defaults, keys: settings.keys))) == true
        case .xai: return settings.keySaved
        case .openrouter, .openai, .google, .ownModel: return false
        }
    }

    func start(settings: ProviderSettings, route: BatchRouteState) {
        guard !testing, Self.testable(settings) else { return }
        testing = true; failed = false; defaults.set(Date(), forKey: "processing.batch.testingSince")
        let claude = settings.provider == .anthropic
        let allowed: @Sendable () async -> Bool = {
            await MainActor.run { Self.testable(settings) && (settings.provider == .anthropic) == claude }
        }
        task = Task {
            let verified: Bool
            if claude {
                var check = ClaudeBatchCheck(http: URLSessionBatchHTTP(), keys: settings.keys, route: route, model: settings.model,
                                             account: ClaudeBatchAccounts.current(defaults: settings.defaults, keys: settings.keys))
                check.allowed = allowed
                verified = await check.run() == .verified
            } else {
                var check = BatchLiveCheck(http: URLSessionBatchHTTP(), keys: settings.keys, route: route, model: settings.model,
                                           tmp: ProcessingQueue.defaultUploads.deletingLastPathComponent())
                check.allowed = allowed
                verified = await check.run() == .verified
            }
            if Task.isCancelled { route.set(.unverified) }
            else if !verified { route.setOwnerEnabled(false); failed = true }
            testing = false; defaults.removeObject(forKey: "processing.batch.testingSince"); task = nil
        }
    }
    func cancel() { task?.cancel() }
    func clearFailure() { failed = false }
}

/// Half-Price Catch-Up, formerly Cheaper Route (R175 decision 4; SO-B's AI › Advanced shows this view). Off by default, green
/// like every switch (R176 decision 1). Turning it on runs the one-time route test the first time;
/// a test that fails turns it back off with one line. Only catch-up work (Improve and transcript
/// upgrades) takes the route; new conversations and questions always go right away.
struct CheaperRouteSection: View {
    @ObservedObject var settings: ProviderSettings
    @ObservedObject private var check: BatchRouteCheck
    /// Called after the switch changes, so a screen showing estimates can refresh them.
    var changed: () -> Void
    @State private var revision = 0
    init(settings: ProviderSettings = .shared, check: BatchRouteCheck = .shared, changed: @escaping () -> Void = {}) {
        self.settings = settings; self.check = check; self.changed = changed
    }
    private var route: BatchRouteState { BatchRouteState(defaults: settings.defaults, appVersion: BatchRouteState.currentAppVersion) }
    private var available: Bool { settings.provider != .openrouter && !settings.onDeviceOnly }
    var isOn: Bool { _ = revision; return !route.ownerOff && (route.state == .verified || check.testing) }

    var body: some View {
        Section {
            Toggle("Half-Price Catch-Up", isOn: Binding(get: { isOn }, set: set)).tint(.green).disabled(!available)
        } footer: {
            Text(footer)
        }
        .onChange(of: check.testing) { _, _ in revision += 1; changed() }
    }

    var footer: String {
        if settings.provider == .openrouter { return "OpenRouter has no cheaper route." }
        if check.testing { return "Testing the route. Under 1¢, usually a few minutes." }
        if check.failed { return "The route test failed, so Half-Price Catch-Up is off." }
        if route.state == .verified && route.paused && !route.ownerOff { return SpendOverview.pausedLine }
        return "Big jobs take about a day, at half price."
    }

    private func set(_ on: Bool) {
        let route = self.route
        if on {
            check.clearFailure()
            route.setOwnerEnabled(true)
            if route.state != .verified { check.start(settings: settings, route: route) }
        } else {
            route.setOwnerEnabled(false)
            if check.testing { check.cancel() }
        }
        revision += 1
        changed()
    }
}
