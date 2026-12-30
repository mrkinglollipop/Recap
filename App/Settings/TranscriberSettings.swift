import Foundation
import Combine
import FluidAudio

struct TranscriptionRouteSignature: Equatable {
    let choice: TranscriberChoice
    let phoneModel: ParakeetModel
    let appleFallback: Bool
    let cloudPhoneFallback: Bool
    let cloudModel: String
    @MainActor static var current: Self {
        let settings = TranscriberSettings.shared
        return .init(choice: settings.choice, phoneModel: settings.phoneModel,
                     appleFallback: settings.appleFallback, cloudPhoneFallback: settings.cloudPhoneFallback,
                     cloudModel: settings.model)
    }
}

@MainActor final class TranscriberSettings: ObservableObject {
    typealias Choice = TranscriberChoice
    static let shared = TranscriberSettings()
    nonisolated static let didChange = TranscriptionSettingsChanges.transcriber
    private let defaults: AccountSettings
    private let preferenceKeys: ProviderKeyStoring
    private var updatingDefault = false
    private var restoringLocal = false
    @Published var choice: Choice {
        didSet {
            guard !restoringLocal else { return }
            if !updatingDefault, !defaults.set(choice.rawValue, forKey: "transcriber.choice") { restoringLocal = true; choice = oldValue; restoringLocal = false; return }
            selectionRequest = UUID()
            if !updatingDefault, choice == .cloud { ProviderSettings.cloudSetupSaved(defaults) }
            status = choice == .cloud ? "Uses your saved OpenRouter key." : "Transcribes on this iPhone."; changed()
        }
    }
    @Published var skipSilence = true {
        didSet { defaults.set(skipSilence, forKey: "transcriber.skipSilence"); changed() }
    }
    enum DownloadState: String { case notDownloaded = "Not downloaded", partial = "Incomplete download", waiting = "Waiting for Wi-Fi", downloading = "Downloading…", downloaded = "Downloaded", failed = "Download failed" }
    @Published var phoneModel: ParakeetModel {
        didSet {
            guard !restoringLocal, phoneModel != oldValue else { return }
            defaults.set(phoneModel.rawValue, forKey: "transcriber.phoneModel"); changed()
        }
    }
    @Published var appleFallback = false {
        didSet { guard !restoringLocal else { return }; defaults.set(appleFallback, forKey: "transcriber.appleFallback"); changed() }
    }
    /// A Cloud refusal may finish the waiting audio privately instead of stalling the day.
    /// This is deliberately independent of `appleFallback`, which selects the phone engine.
    @Published var cloudPhoneFallback = true {
        didSet { guard !restoringLocal else { return }; defaults.set(cloudPhoneFallback, forKey: "transcriber.cloudPhoneFallback"); changed() }
    }
    private var samples: [ParakeetModel: (Date, Int64)] = [:]
    @Published private(set) var remaining: [ParakeetModel: TimeInterval] = [:]
    @Published private(set) var downloads: [ParakeetModel: DownloadState] = [:]
    @Published private(set) var progress: [ParakeetModel: ModelDownloadStore.Record] = [:]
    private var downloadTasks: [ParakeetModel: Task<Void, Error>] = [:]
    private var downloadIDs: [ParakeetModel: UUID] = [:]
    private var store: ModelDownloadStore?
    private var selectionRequest = UUID()
    private var modelsRoot: URL?
    private var cached: (ParakeetModel) -> Bool = { _ in false }
    private var fetch: (ParakeetModel) async throws -> Void = { _ in throw TranscriptionError.unavailable }
    private var remove: (ParakeetModel) throws -> Void = { _ in }
    @Published private(set) var model: String
    @Published private(set) var models: [CloudTranscriberModel] = []
    @Published private(set) var loading = false
    @Published var status = "Uses your saved OpenRouter key."
    /// CTX1: what transcribes new audio right now; Transcription settings shows its line.
    @Published var activeRoute: TranscriberRoute?
    /// Sets `status` only when it changes. Each assignment re-renders every screen observing these
    /// settings, and the transcriber reports on every plan resolution and model step.
    func report(_ text: String) { if status != text { status = text } }
    init(defaults: AccountSettings = .standard, keys: ProviderKeyStoring = KeyStore()) {
        self.defaults = defaults; self.preferenceKeys = keys
        choice = defaults.string(forKey: "transcriber.choice").flatMap(Choice.init(rawValue:)) ?? ((try? keys.contains(.openrouter)) == true ? .cloud : .parakeet)
        phoneModel = defaults.string(forKey: "transcriber.phoneModel").flatMap(ParakeetModel.init(rawValue:)) ?? .standard
        model = defaults.string(forKey: "transcriber.model") ?? "x-ai/grok-stt-2.0"
        skipSilence = defaults.object(forKey: "transcriber.skipSilence") as? Bool ?? true
        appleFallback = defaults.bool(forKey: "transcriber.appleFallback") || choice == .apple
        cloudPhoneFallback = defaults.object(forKey: "transcriber.cloudPhoneFallback") as? Bool ?? true
        status = choice == .cloud ? "Uses your saved OpenRouter key." : "Transcribes on this iPhone."
    }
    func reloadLocalPreferences() {
        restoringLocal = true
        defer { restoringLocal = false }
        selectionRequest = UUID()
        choice = defaults.string(forKey: "transcriber.choice").flatMap(Choice.init(rawValue:)) ?? ((try? preferenceKeys.contains(.openrouter)) == true ? .cloud : .parakeet)
        phoneModel = defaults.string(forKey: "transcriber.phoneModel").flatMap(ParakeetModel.init(rawValue:)) ?? .standard
        appleFallback = defaults.bool(forKey: "transcriber.appleFallback") || choice == .apple
        cloudPhoneFallback = defaults.object(forKey: "transcriber.cloudPhoneFallback") as? Bool ?? true
        model = defaults.string(forKey: "transcriber.model") ?? "x-ai/grok-stt-2.0"
    }
    func refreshDefaultChoice(keys: ProviderKeyStoring) {
        guard defaults.string(forKey: "transcriber.choice") == nil else { return }
        let next: Choice = (try? keys.contains(.openrouter)) == true ? .cloud : .parakeet
        guard choice != next else { return }
        updatingDefault = true; choice = next; updatingDefault = false
    }
    func configureModels(root: URL, session: (any ModelDownloadSession)? = nil) {
        guard modelsRoot != root else { return }
        modelsRoot = root
        do {
            let store = try ModelDownloadStore(root: root, session: session ?? BackgroundModelSession())
            self.store = store
            configureDownloads(cached: { store.isReady($0) }, fetch: { model in
                try await store.start(model)
                while store.records[model]?.active == true { try await Task.sleep(for: .milliseconds(150)) }
                guard store.isReady(model) else { throw TranscriptionError.unavailable }
            }, remove: { try store.remove($0) })
            store.changed = { [weak self] in self?.refreshDownloads() }
            Task { await store.reattach(); refreshDownloads() }
        } catch { status = "Couldn’t restore downloads. Try again."; modelsRoot = nil }
    }
    func handleBackgroundEvents(completion: @escaping () -> Void) {
        guard let store else { completion(); return }
        store.handleBackgroundEvents(completion: completion)
    }
    func configureDownloads(cached: @escaping (ParakeetModel) -> Bool,
                            fetch: @escaping (ParakeetModel) async throws -> Void,
                            remove: @escaping (ParakeetModel) throws -> Void) {
        self.cached = cached; self.fetch = fetch; self.remove = remove; refreshDownloads()
    }
    func refreshDownloads() {
        if let store { progress = store.records }
        for (model, record) in progress {
            guard record.active else { samples[model] = nil; remaining[model] = nil; continue }
            let now = Date()
            if let (start, bytes) = samples[model], now.timeIntervalSince(start) >= 2, record.received > bytes {
                remaining[model] = Double(record.size - record.received) * now.timeIntervalSince(start) / Double(record.received - bytes)
            } else if samples[model] == nil { samples[model] = (now, record.received) }
        }
        for model in ParakeetModel.allCases {
            if let record = store?.records[model] {
                switch record.phase {
                case .preparing, .downloading: downloads[model] = .downloading
                case .paused: downloads[model] = .partial
                case .failed: downloads[model] = .failed
                case .downloaded: downloads[model] = cached(model) ? .downloaded : .partial
                }
            } else if downloadTasks[model] == nil {
                downloads[model] = cached(model) ? .downloaded : (hasDownload(model) ? .partial : .notDownloaded)
            }
        }
    }
    func cancelDownload(_ model: ParakeetModel? = nil) {
        for item in model.map({ [$0] }) ?? ParakeetModel.allCases {
            store?.cancel(item)
            downloadTasks[item]?.cancel(); downloadTasks[item] = nil; downloadIDs[item] = nil
            downloads[item] = cached(item) ? .downloaded : (hasDownload(item) ? .partial : .notDownloaded)
        }
        refreshDownloads()
    }
    /// Used by transcription: cancellation/selection changes stop the waiter, never the system transfer.
    func ensureDownloaded(_ selected: ParakeetModel, wifi: Bool, allowCloudFallback: Bool = false) async throws {
        func selectionAllowed() -> Bool { (choice == .parakeet || (allowCloudFallback && choice == .cloud)) && phoneModel == selected }
        guard selectionAllowed() else { throw CancellationError() }
        if cached(selected) { downloads[selected] = .downloaded; return }
        guard wifi else { downloads[selected] = .waiting; throw TranscriptionError.unavailable }
        if let store {
            guard store.records[selected]?.phase != .paused else { throw CancellationError() }
            try await store.start(selected)
            while store.records[selected]?.active == true {
                try Task.checkCancellation()
                guard selectionAllowed() else { throw CancellationError() }
                try await Task.sleep(for: .milliseconds(150))
            }
            guard store.records[selected]?.phase != .paused else { throw CancellationError() }
            guard store.isReady(selected) else { throw TranscriptionError.unavailable }
        } else { try await downloadModel(selected) }
        try Task.checkCancellation()
        guard selectionAllowed() else { throw CancellationError() }
    }
    /// Explicit Download never writes the selected model.
    func downloadModel(_ model: ParakeetModel) async throws {
        if cached(model) { downloads[model] = .downloaded; return }
        if let task = downloadTasks[model] { try await task.value; return }
        let id = UUID(), fetch = fetch
        downloadIDs[model] = id; downloads[model] = .downloading
        let task = Task { try await fetch(model); try Task.checkCancellation() }
        downloadTasks[model] = task
        do {
            try await task.value
            guard downloadIDs[model] == id else { throw CancellationError() }
            guard cached(model) else { throw TranscriptionError.unavailable }
            downloads[model] = .downloaded
            downloadTasks[model] = nil; downloadIDs[model] = nil
        } catch {
            if downloadIDs[model] == id {
                downloads[model] = cached(model) ? .downloaded : .failed
                downloadTasks[model] = nil; downloadIDs[model] = nil
            }
            throw error
        }
    }
    func requestDownload(_ model: ParakeetModel) async {
        // Ask from the user's tap, without delaying the transfer behind the permission sheet.
        Task { await store?.requestPermission() }
        do { try await downloadModel(model) }
        catch is CancellationError { }
        catch { status = "Download failed. Try again." }
    }
    func selectPhoneModel(_ model: ParakeetModel) async {
        let request = UUID(); selectionRequest = request
        if !cached(model) { await requestDownload(model) }
        guard choice != .apple, selectionRequest == request, cached(model), !Task.isCancelled else { return }
        appleFallback = false
        phoneModel = model
    }
    func selectApple() {
        selectionRequest = UUID(); appleFallback = true
        if choice != .cloud { choice = .apple }
    }
    func selectOnPhone() { choice = appleFallback ? .apple : .parakeet }
    func downloadSelected() async { await requestDownload(phoneModel) }
    func hasDownload(_ model: ParakeetModel) -> Bool {
        cached(model) || (modelsRoot.map { model.hasFiles(in: $0) } ?? false)
    }
    func removeModel(_ model: ParakeetModel) {
        guard (appleFallback || model != phoneModel), downloads[model] != .downloading else { return }
        do { try remove(model); refreshDownloads() }
        catch { status = "Could not remove this model. Try again." }
    }
    func selectModel(_ id: String) {
        guard models.contains(where: { $0.id == id }) else { return }
        model = id; defaults.set(id, forKey: "transcriber.model"); changed()
    }
    private func changed() { NotificationCenter.default.post(name: Self.didChange, object: nil) }
    var cloudAllowed: Bool { choice == .cloud && !ProviderSettings.shared.onDeviceOnly }
    func loadModels(client: OpenRouterTranscriber = OpenRouterTranscriber(), keys: ProviderKeyStoring? = nil) async {
        // The owning settings screen enforces its injected ProviderSettings privacy state.
        // Do not consult the process-wide singleton here: independent settings scenes and
        // render fixtures may use a different account database.
        guard !loading else { return }
        loading = true; defer { loading = false }
        do {
            guard let key = try (keys ?? ProviderSettings.shared.keys).read(for: .openrouter), !key.isEmpty else { throw ProviderError.authentication }
            let result = try await client.models(key: key)
            guard !Task.isCancelled else { return }
            models = result
            if let data = try? JSONEncoder().encode(result.map(\.id)) { defaults.set(data, forKey: "transcriber.modelCatalog") }
            status = result.isEmpty ? "No audio transcription models available." : "Uses your saved OpenRouter key."
        } catch { status = "Could not load transcription models. Check your saved key and try again." }
    }
}
