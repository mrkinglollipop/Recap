import SwiftUI

/// AI › Dictation: which cloud service turns the Ask microphone into text.
@MainActor final class DictationSettings: ObservableObject {
    @Published var service: DictationService { didSet {
        if choice.defaults.set(service.rawValue, forKey: "dictation.service") { ProviderSettings.cloudSetupSaved(choice.defaults) }
        model = choice.model(for: service); refreshKey()
    } }
    @Published var model: String
    @Published private(set) var hasKey = false
    @Published var message: String?
    private let choice: DictationChoice
    private let keys: any ProviderKeyStoring
    init(defaults: AccountSettings = .standard, keys: any ProviderKeyStoring = KeyStore()) {
        choice = DictationChoice(defaults: defaults); self.keys = keys
        service = choice.service; model = choice.model(for: choice.service)
        refreshKey()
    }
    func refreshKey() { hasKey = choice.key(for: service, keys: keys) != nil }
    func select(model id: String) {
        model = id
        if choice.setModel(id, for: service) { ProviderSettings.cloudSetupSaved(choice.defaults) }
    }
    func saveGroqKey(_ key: String) {
        do { try DictationKeyStore().save(key); ProviderSettings.cloudSetupSaved(choice.defaults); message = nil }
        catch { message = error.localizedDescription }
        refreshKey()
    }
    func removeGroqKey() { DictationKeyStore().delete(); refreshKey() }
}

struct DictationSettingsScreen: View {
    @StateObject private var settings = DictationSettings()
    @State private var groqKey = ""
    var body: some View {
        List {
            Section {
                ForEach(DictationService.allCases) { service in
                    Button { settings.service = service } label: {
                        HStack {
                            Text(service.title).foregroundStyle(.primary)
                            Spacer(minLength: 8)
                            if settings.service == service { Image(systemName: "checkmark").foregroundStyle(.tint).accessibilityHidden(true) }
                        }.contentShape(Rectangle())
                    }.accessibilityAddTraits(settings.service == service ? .isSelected : [])
                        .accessibilityIdentifier("dictation.service.\(service.rawValue)")
                }
            } header: { Text("Service").textCase(nil) } footer: {
                Text("Recordings go only to this service and aren’t kept.")
            }
            Section {
                ForEach(settings.service.models, id: \.id) { entry in
                    Button { settings.select(model: entry.id) } label: {
                        HStack {
                            Text(entry.title).foregroundStyle(.primary)
                            Spacer(minLength: 8)
                            if settings.model == entry.id { Image(systemName: "checkmark").foregroundStyle(.tint).accessibilityHidden(true) }
                        }.contentShape(Rectangle())
                    }.accessibilityAddTraits(settings.model == entry.id ? .isSelected : [])
                }
            } header: { Text("Model").textCase(nil) }
            Section {
                if settings.service == .groq {
                    if settings.hasKey {
                        LabeledContent("Groq key", value: "Saved")
                        Button("Remove Key", role: .destructive) { settings.removeGroqKey() }
                    } else {
                        SecureField("Groq API key", text: $groqKey).textInputAutocapitalization(.never).autocorrectionDisabled()
                        Button("Save Key") { settings.saveGroqKey(groqKey); groqKey = "" }.disabled(groqKey.isEmpty)
                    }
                } else {
                    LabeledContent("Key", value: settings.hasKey ? "Saved in AI settings" : "Not added yet")
                }
                if let message = settings.message { Text(message).font(.footnote).foregroundStyle(.red) }
            } header: { Text("Key").textCase(nil) } footer: {
                if settings.service != .groq {
                    Text("Uses the \(settings.service.title) key from AI › Accounts or Advanced.")
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Dictation").navigationBarTitleDisplayMode(.inline)
        .onAppear { settings.refreshKey() }
    }
}
