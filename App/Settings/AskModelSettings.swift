import Foundation
import Combine

@MainActor final class AskModelSettings: ObservableObject {
    static let shared = AskModelSettings()
    static let defaultModel = "x-ai/grok-4.7"
    @Published private(set) var model: String
    @Published private(set) var models: [ProviderModel] = []
    @Published private(set) var loading = false
    @Published private(set) var message: String?
    private var providerChanges: AnyCancellable?
    var provider: ProcessingProvider { AIPreferences.askVendor(defaults, keys: keys) }
    private let defaults: AccountSettings
    private let keys: any ProviderKeyStoring
    private let catalog: any ProviderModelLoading
    init(defaults: AccountSettings = .standard, keys: any ProviderKeyStoring = KeyStore(), catalog: any ProviderModelLoading = ProviderModelCatalog(requiresStructuredOutput: false)) {
        self.defaults = defaults; self.keys = keys; self.catalog = catalog
        // Questions can follow Improve With or have their own model under AI › Other Uses.
        model = AIPreferences.askModel(defaults, keys: keys)
        providerChanges = NotificationCenter.default.publisher(for: ProviderSettings.didChange).sink { [weak self] _ in
            guard let self else { return }
            self.model = AIPreferences.askModel(self.defaults, keys: self.keys)
            self.models = self.provider == .openrouter ? [] : (self.provider == .anthropic ? ClaudeAPI.models : [self.provider.defaultModel]).compactMap(ProviderModel.builtInSnapshot)
        }
    }
    func reloadLocalPreferences() {
        model = AIPreferences.askModel(defaults, keys: keys)
        models = []
    }
    var snapshot: ProviderModel? {
        if provider != .openrouter { return ProviderModel.builtInSnapshot(for: model) }
        if let data = defaults.data(forKey: "ask.modelSnapshot"), let saved = try? JSONDecoder().decode(ProviderModel.self, from: data), saved.id == model, saved.supportedParameters.contains("tools") { return saved }
        return ProviderModel.builtInSnapshot(for: model)
    }
    func select(_ id: String) {
        if provider != .openrouter {
            guard (provider == .anthropic ? ClaudeAPI.models.contains(id) : id == provider.defaultModel), defaults.set(id, forKey: "ask.model.\(provider.rawValue)") else { return }
            model = id; return
        }
        guard let selected = models.first(where: { $0.id == id && $0.supportedParameters.contains("tools") }) ?? ProviderModel.builtInSnapshot(for: id) else { return }
        guard defaults.set(selected.id, forKey: "ask.model") else {
            message = "Couldn’t save settings. Try again."; return
        }
        model = selected.id
        if let data = try? JSONEncoder().encode(selected) { defaults.set(data, forKey: "ask.modelSnapshot") }
    }
    func load() async {
        guard !loading else { return }
        if provider != .openrouter { models = (provider == .anthropic ? ClaudeAPI.models : [provider.defaultModel]).compactMap(ProviderModel.builtInSnapshot); return }
        loading = true; message = nil; defer { loading = false }
        do {
            guard let key = try keys.read(for: .openrouter) else { throw ProviderError.authentication }
            let result = try await catalog.models(key: key, shouldContinue: { !Task.isCancelled })
            try Task.checkCancellation()
            models = result.filter { $0.supportedParameters.contains("tools") }
            if let data = try? JSONEncoder().encode(models) { defaults.set(data, forKey: "ask.modelCatalog") }
            if models.isEmpty { message = "No models available." }
        } catch is CancellationError {} catch { message = (error as? ProviderError)?.errorDescription ?? "Could not load models." }
    }
}
