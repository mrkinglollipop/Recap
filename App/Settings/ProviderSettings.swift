import Foundation
import Combine
import GRDB

/// Only non-secret preferences are persisted here. Catalog task ownership and cancellation stay in the model.
@MainActor final class ProviderSettings: ObservableObject {
    static let shared = ProviderSettings()
    let defaults: AccountSettings
    private var restoringPreference = false
    private var providerChanges: AnyCancellable?
    private var cloudSetup: AnyCancellable?
    private static let cloudSetupNotice = Notification.Name("recap.explicitCloudSetupSaved")
    private var applyingNewcomerDefault = false
    // This value reads as true to all existing privacy gates; a regular write replaces its provenance.
    nonisolated static func isAutomatic(_ defaults: AccountSettings) -> Bool { (defaults.object(forKey: ServerProcessingMode.onDeviceOnlyKey) as? NSNumber)?.intValue == 2 }
    var automaticOnDeviceOnly: Bool { onDeviceOnly && Self.isAutomatic(defaults) }
    var manualOnDeviceOnly: Bool { onDeviceOnly && !automaticOnDeviceOnly }
    static func cloudSetupSaved(_ defaults: AccountSettings, firstKey: ProcessingProvider? = nil) {
        guard isAutomatic(defaults) else { return }
        if firstKey == .openai || firstKey == .google,
           defaults.object(forKey: AIPreferences.firstRecapModelKey) == nil || AIPreferences.firstRecapWasSeeded(defaults) {
            guard defaults.set(AIPreferences.firstRecapFollowsImprove, forKey: AIPreferences.firstRecapModelKey) else { return }
        }
        if defaults === AccountSettings.standard { _ = shared }
        NotificationCenter.default.post(name: cloudSetupNotice, object: defaults)
    }
    static func offerNewcomerDefault() async {
        guard NormalLaunch.allowed, let storage = try? RecapStorage.shared.get(), RecapStorage.hasNewcomerMarker(storage.root),
              await AppleFMEngine().isAvailable(), !Task.isCancelled,
              !UserDefaults.standard.bool(forKey: AccountCoordinator.restoreRequestedKey) else { return }
        shared.offerNewcomerDefault(database: storage.database, root: storage.root, appleReady: true)
    }
    func offerNewcomerDefault(database: RecapDatabase, root: URL, items: any ArchiveSecItemAccess = SystemArchiveSecItems(), appleReady: Bool) {
        guard appleReady, !onDeviceOnly, let keys = keys as? KeyStore,
              Self.newcomerDefaultApplies(database: database, root: root, defaults: defaults, keys: keys, items: items) else { return }
        applyingNewcomerDefault = true; defer { applyingNewcomerDefault = false }
        onDeviceOnly = true
    }
    nonisolated static func newcomerDefaultApplies(database: RecapDatabase, root: URL, defaults: AccountSettings, keys: KeyStore,
                                                   items: any ArchiveSecItemAccess) -> Bool {
        !defaults.bool(forKey: ServerProcessingMode.onDeviceOnlyKey) && RecapStorage.hasNewcomerMarker(root)
            && OwnModelSelection(defaults: defaults, items: items).id == nil
            && (try? keys.allAIKeysAbsent()) == true
            && (try? AccountSessionStore(items: items).read() == nil && RecapServerChoiceStore(items: items).read() == nil) == true
            && ["archive/restore/pending", "archive/transfer-a8a"].allSatisfy({ RecapStorage.isAbsent(root.appendingPathComponent($0)) })
            && (try? hasExistingSetup(database, seeded: AIPreferences.firstRecapWasSeeded(defaults))) == false
    }
    nonisolated private static func hasExistingSetup(_ database: RecapDatabase, seeded: Bool) throws -> Bool? {
        try database.queue.read { db in
            if let mode = try AccountSettings.object(db, forKey: ServerProcessingMode.settingKey), mode as? String != "iphone" { return true }
            if try AccountSettings.object(db, forKey: "transcriber.choice") as? String == "cloud" { return true }
            for body in try Data.fetchAll(db, sql: "SELECT body FROM rule WHERE enabled != 0") {
                if try JSONDecoder().decode(RecordingRule.self, from: body).actions.contains(where: {
                    if case .recapModel = $0 { return true }
                    return $0 == .transcribeWith("cloud")
                }) { return true }
            }
            return try Bool.fetchOne(db, sql: """
                SELECT EXISTS(SELECT 1 FROM summary) OR EXISTS(SELECT 1 FROM run WHERE kind='extract' AND applied=1)
                    OR EXISTS(SELECT 1 FROM profile) OR EXISTS(SELECT 1 FROM server_processing WHERE job_id IS NOT NULL OR mode_at_close LIKE 'server_%')
                    OR EXISTS(SELECT 1 FROM rule_processing_interval p JOIN conversation c ON p.start_time<=c.start_time AND (p.end_time IS NULL OR p.end_time>c.start_time) WHERE p.recap_model IS NOT NULL)
                    OR EXISTS(SELECT 1 FROM rule_processing_interval p JOIN segment s ON p.start_time<=round(COALESCE(s.end_time,s.start_time)*1000) AND (p.end_time IS NULL OR p.end_time>round(s.start_time*1000)) WHERE p.transcriber='cloud')
                    OR EXISTS(SELECT 1 FROM setting WHERE key IN ('processing.onDeviceOnly','processing.provider','processing.ai.model',
                        'ask.ai.model','ask.model','dictation.service','transcriber.model')
                        OR key GLOB 'processing.model.*' OR key GLOB 'processing.useModel.*'
                        OR key GLOB 'ask.model.*' OR key GLOB 'dictation.model.*' OR (key='processing.firstRecapModel' AND NOT ?))
                """, arguments: [seeded])
        }
    }
    let keys: ProviderKeyStoring
    /// R175: Claude is the only provider. This starts as Claude on every launch and is never saved;
    /// processing and questions read `JobSettings.current`, which is always Claude. It stays settable
    /// only for the old OpenRouter model-list code until Settings stops showing it (SO-A).
    @Published var provider: ProcessingProvider {
        didSet {
            guard !restoringPreference else { return }
            invalidateModels(); clearDraft(); refreshKeyStatus(); announce(["change": "provider", "provider": provider.rawValue])
        }
    }
    @Published var onDeviceOnly: Bool {
        didSet {
            guard !restoringPreference else { return }
            let value = applyingNewcomerDefault ? NSNumber(value: 2) : NSNumber(value: onDeviceOnly)
            guard defaults.set(value, forKey: ServerProcessingMode.onDeviceOnlyKey, onlyIfMissing: applyingNewcomerDefault) else {
                restoringPreference = true; onDeviceOnly = oldValue; restoringPreference = false
                status = "Couldn’t save settings. Try again."; return
            }
            invalidateModels(); announce(["change": "onDeviceOnly"])
            // On-Device Only wins over Where Recap Does Its Work (STT-3): a round now hands the server's work back.
            ServerProcessingSettings.wake()
        }
    }
    /// Processing (P6) listens: a provider or model change replaces unfinished generations (R53),
    /// a saved key or a new model choice clears its pause, and the switch cancels transfers.
    nonisolated static let didChange = TranscriptionSettingsChanges.provider
    private func announce(_ info: [String: String]) { NotificationCenter.default.post(name: Self.didChange, object: nil, userInfo: info) }
    @Published private(set) var model: String
    @Published private(set) var keySaved = false
    /// Whether the selected Improve With model can send. Unlike `keySaved`, this deliberately does
    /// not include First Recap: a missing first-recap account must not disable an Improve run.
    @Published private(set) var improveKeySaved = false
    @Published private(set) var status: String?
    /// Each subscription hears subsequent failures only, including repeated identical failures.
    var newFailureAnnouncements: AnyPublisher<String, Never> {
        $status.dropFirst().compactMap { $0 }.eraseToAnyPublisher()
    }
    @Published var keyDraft = ""
    @Published private(set) var models: [ProviderModel] = []
    @Published private(set) var loadingModels = false
    @Published private(set) var modelStatus: String?
    private var modelLoadGeneration = 0
    private var modelLoadTask: Task<Void, Never>?
    private let catalog: ProviderModelLoading
    init(defaults: AccountSettings = .standard, keys: ProviderKeyStoring = KeyStore(), catalog: ProviderModelLoading = ProviderModelCatalog()) {
        self.defaults = defaults; self.keys = keys; self.catalog = catalog
        let selected = ProcessingProvider.anthropic
        provider = selected; onDeviceOnly = defaults.bool(forKey: "processing.onDeviceOnly")
        model = selected.selectedModel(defaults: defaults)
        refreshKeyStatus()
        // DEF1: a saved or removed Claude key refreshes Settings without persisting a provider.
        providerChanges = NotificationCenter.default.publisher(for: Self.didChange).sink { [weak self] _ in
            self?.refreshKeyStatus()
        }
        cloudSetup = NotificationCenter.default.publisher(for: Self.cloudSetupNotice).sink { [weak self] note in
            if (note.object as? AccountSettings) === self?.defaults, self?.automaticOnDeviceOnly == true { self?.onDeviceOnly = false }
        }
    }
    func reloadLocalPreferences() {
        restoringPreference = true
        provider = .anthropic // MRGM1/SO-B: Claude is the only provider; no saved choice is read.
        onDeviceOnly = defaults.bool(forKey: "processing.onDeviceOnly")
        restoringPreference = false
        invalidateModels(); refreshKeyStatus()
    }
    func refreshKeyStatus() {
        model = provider.selectedModel(defaults: defaults)
        do {
            if provider == .anthropic {
                // Keep the combined status for callers that require both recap choices to be sendable.
                let improveVendor = AIPreferences.vendor(defaults, keys: keys)
                func hasKey(_ vendor: ProcessingProvider) throws -> Bool {
                    try ClaudeAccounts(defaults: defaults, keys: keys, vendor: vendor).inUse.map {
                        try keys.containsAccountKey(account: $0, vendor: vendor)
                    } ?? false
                }
                improveKeySaved = try hasKey(improveVendor)
                let firstRecapKeySaved = try hasKey(AIPreferences.firstRecapVendor(defaults, keys: keys))
                keySaved = improveKeySaved && firstRecapKeySaved
            } else {
                improveKeySaved = try keys.contains(provider)
                keySaved = improveKeySaved
            }
            status = nil
        }
        catch { keySaved = false; improveKeySaved = false; status = keyMessage(error) }
    }
    func selectModel(_ id: String) {
        guard provider == .openrouter, let selected = models.first(where: { $0.id == id }) else { return }
        guard defaults.set(id, forKey: "processing.model.\(provider.rawValue)") else {
            status = "Couldn’t save settings. Try again."; return
        }
        model = id
        saveSnapshot(selected)
        announce(["change": "model", "provider": provider.rawValue, "model": id])
    }
    private func saveSnapshot(_ selected: ProviderModel) {
        if let data = try? JSONEncoder().encode(selected) { defaults.set(data, forKey: "processing.modelSnapshot.openrouter") }
    }
    var selectedModelSnapshot: ProviderModel? {
        guard provider == .openrouter else { return nil }
        if let data = defaults.data(forKey: "processing.modelSnapshot.openrouter"),
           let snapshot = try? JSONDecoder().decode(ProviderModel.self, from: data), snapshot.id == model { return snapshot }
        return ProviderModel.builtInSnapshot(for: model)
    }
    func cancelModelLoad() {
        modelLoadGeneration += 1
        modelLoadTask?.cancel(); modelLoadTask = nil
        loadingModels = false
    }
    private func invalidateModels() {
        cancelModelLoad()
        models = []; modelStatus = nil
    }
    func loadModels() async {
        guard provider == .openrouter, !onDeviceOnly, !loadingModels else { return }
        let generation = modelLoadGeneration
        loadingModels = true; modelStatus = nil
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.fetchModels(generation: generation)
        }
        modelLoadTask = task
        await withTaskCancellationHandler(operation: { await task.value }, onCancel: { task.cancel() })
    }
    private func fetchModels(generation: Int) async {
        defer {
            if generation == modelLoadGeneration { loadingModels = false; modelLoadTask = nil }
        }
        do {
            try Task.checkCancellation()
            guard let key = try keys.read(for: .openrouter), !key.isEmpty else { throw ProviderError.authentication }
            let result = try await catalog.models(key: key, shouldContinue: { [weak self] in
                guard let self else { return false }
                return generation == self.modelLoadGeneration && self.provider == .openrouter && !self.onDeviceOnly
            })
            try Task.checkCancellation()
            guard generation == modelLoadGeneration, provider == .openrouter, !onDeviceOnly else { return }
            models = result
            if let data = try? JSONEncoder().encode(result) { defaults.set(data, forKey: "processing.modelCatalog.openrouter") }
            if let current = result.first(where: { $0.id == model }) { saveSnapshot(current) }
            if result.isEmpty { modelStatus = "No compatible models are available. Try again later." }
        } catch is CancellationError { }
        catch {
            guard !Task.isCancelled, generation == modelLoadGeneration, provider == .openrouter, !onDeviceOnly else { return }
            if error is KeyStoreError { modelStatus = keyMessage(error) }
            else { modelStatus = (error as? ProviderError)?.errorDescription ?? "Could not load models. Try again later." }
        }
    }
    func saveKey() {
        defer { clearDraft() }
        do {
            try keys.save(ProviderKeyValidation.normalized(keyDraft), for: provider)
            invalidateModels()
            refreshKeyStatus()
            announce(["change": "key", "provider": provider.rawValue])
        }
        catch { status = keyMessage(error) }
    }
    func removeKey() {
        invalidateModels()
        clearDraft()
        do { try keys.delete(for: provider); refreshKeyStatus(); announce(["change": "keyRemoved", "provider": provider.rawValue]) }
        catch { status = keyMessage(error) }
    }
    private func keyMessage(_ error: Error) -> String {
        (error as? KeyStoreError)?.errorDescription ?? "Keychain is unavailable. Unlock your device and try again."
    }
    func clearDraft() { keyDraft = "" }
}
