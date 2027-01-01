import SwiftUI

/// The connection check and choosing a model are deliberately separate from enabling the route.
struct OwnModelSetupScreen: View {
    enum Stage {
        case address, checking, models(OwnModelEndpoint, String?, [OwnModelDescription]), permission, noModels, saved
    }

    @ObservedObject var provider: ProviderSettings
    let selection: OwnModelSelection
    let client: OwnModelClient
    @Environment(\.openURL) private var openURL
    @State private var stage: Stage
    @State private var address = ""
    @State private var key = ""
    @State private var selected: OwnModelDescription?
    @State private var saved: OwnModelProfile?
    @State private var reuseKey = true
    @State private var problem: String?
    @State private var checkID: UUID?
    @State private var confirmingRemoval = false

    init(provider: ProviderSettings, selection: OwnModelSelection, client: OwnModelClient = OwnModelClient(), stage: Stage = .address) {
        self.provider = provider
        self.selection = selection
        self.client = client
        _stage = State(initialValue: stage)
    }

    private let disclosure = "Recap sends text for recaps and Ask to the address you enter. Your model receives text, not recordings."

    /// A manual On-Device Only choice blocks setup; the automatic startup setting does not.
    nonisolated static func checkAllowed(defaults: AccountSettings) -> Bool {
        !defaults.bool(forKey: ServerProcessingMode.onDeviceOnlyKey) || ProviderSettings.isAutomatic(defaults)
    }

    var body: some View {
        List { RecapRows { content } }
            .recapGroupedList()
            .listStyle(.insetGrouped)
            .navigationTitle("Your Own Model")
            .navigationBarTitleDisplayMode(.inline)
            .scrollDismissesKeyboard(.interactively)
            .task(id: checkID) {
                if checkID != nil { await check() }
            }
            .onAppear {
                if let profile = try? selection.profile() {
                    saved = profile
                    address = profile.endpoint.base.absoluteString
                    stage = .saved
                }
            }
            .onDisappear {
                checkID = nil
                key = ""
                if case .checking = stage { stage = .address }
            }
            .confirmationDialog("Stop using your model?", isPresented: $confirmingRemoval, titleVisibility: .visible) {
                Button("Stop Using This Model", role: .destructive, action: remove)
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Recap will return to your other AI settings.")
            }
    }

    @ViewBuilder private var content: some View {
        switch stage {
        case .address: addressForm(checking: false)
        case .checking: addressForm(checking: true)
        case .permission:
            titleRow("Allow Local Network Access", subtitle: "Turn on Local Network for Recap in iPhone Settings, then try again.")
            Section {
                fullWidthButton("Open iPhone Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                }
                Button("Back to Address", action: editAddress).listRowBackground(Color.clear)
            }
        case .noModels:
            titleRow("No Models Found", subtitle: "Your computer answered. Load a model on it, then check again.")
            Section {
                fullWidthButton("Check Again", action: beginCheck)
                Button("Change Address", action: editAddress).listRowBackground(Color.clear)
            }
        case .models(let endpoint, let checkedKey, let models):
            titleRow("Choose a Model")
            Section {
                ForEach(models) { model in
                    AIModelChoiceRow(title: model.id, detail: nil, selected: selected?.id == model.id) { selected = model }
                        .privacySensitive()
                }
            } header: { Text("Models Found").textCase(nil) }
            footer: { Text("Recap uses this model for new recaps, rewrites, summaries, and Ask.") }
            Section {
                fullWidthButton("Use Model") { activate(endpoint: endpoint, key: checkedKey) }
                    .disabled(selected == nil || provider.manualOnDeviceOnly)
                Button("Change Address", action: editAddress).listRowBackground(Color.clear)
            } footer: { problemFooter }
        case .saved:
            if let saved {
                titleRow("Your Own Model")
                Section {
                    SettingsDataRow("Address", value: saved.endpoint.base.absoluteString).privacySensitive()
                    SettingsDataRow("Model", value: saved.model.id).privacySensitive()
                    SettingsDataRow("Use for", value: "First Recap, Improve With, Summaries and Ask")
                } header: { Text(provider.onDeviceOnly ? "On-Device Only Is On" : "In Use").textCase(nil) }
                footer: { Text(disclosure) }
                Section {
                    Button("Change Model", action: editAddress)
                    Button("Stop Using This Model", role: .destructive) { confirmingRemoval = true }
                } footer: {
                    if provider.onDeviceOnly {
                        Text("Recap won’t use your computer while On-Device Only is on.")
                    } else {
                        Text("If your computer doesn’t answer, recaps wait. Recap won’t switch to a paid key.")
                    }
                    problemFooter
                }
            }
        }
    }

    private func addressForm(checking: Bool) -> some View {
        Group {
            titleRow("Your Own Model", subtitle: "Use a model on your computer.")
            Section {
                stackedField("Address") {
                    TextField("192.168.1.20:1234", text: $address)
                        .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                        .accessibilityLabel("Address").accessibilityIdentifier("ownModel.address").privacySensitive()
                }
                stackedField("Key (optional)") {
                    SecureField(saved?.key != nil && reuseKey ? "Saved for this address" : "Only if your computer asks for one", text: $key)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .accessibilityLabel("Key (optional)").accessibilityIdentifier("ownModel.key").privacySensitive()
                }
                if saved?.key != nil && reuseKey {
                    Button("Don’t Use Saved Key") { reuseKey = false }
                }
            } footer: { Text(disclosure) }
                .disabled(checking)
            Section {
                if checking {
                    HStack {
                        Spacer()
                        ProgressView()
                        Text("Checking…")
                        Spacer()
                    }
                    .accessibilityElement(children: .combine)
                } else {
                    fullWidthButton("Check", action: beginCheck)
                        .accessibilityIdentifier("ownModel.check")
                        .disabled(address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || provider.manualOnDeviceOnly)
                }
            } footer: {
                if provider.manualOnDeviceOnly { Text("Turn off On-Device Only to connect to your computer.") }
                problemFooter
            }
        }
    }

    private var problemFooter: some View {
        Group {
            if let problem {
                Label(problem, systemImage: "exclamationmark.circle")
                    .foregroundStyle(.red)
            }
        }
    }

    private func titleRow(_ title: String, subtitle: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: RecapSpacing.small) {
            Text(title).font(.largeTitle.bold()).accessibilityAddTraits(.isHeader)
            if let subtitle { Text(subtitle).foregroundStyle(.secondary) }
        }
        .fixedSize(horizontal: false, vertical: true)
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    }

    private func stackedField<Field: View>(_ label: String, @ViewBuilder contents: () -> Field) -> some View {
        VStack(alignment: .leading, spacing: RecapSpacing.small) {
            Text(label).font(.subheadline).foregroundStyle(.secondary).accessibilityHidden(true)
            contents().frame(minHeight: 44)
        }
        .padding(.vertical, RecapSpacing.xSmall)
    }

    private func fullWidthButton(_ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Text(label).fontWeight(.semibold).frame(maxWidth: .infinity, minHeight: 28) }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.capsule)
            .controlSize(.large)
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
    }

    private func editAddress() {
        checkID = nil
        stage = .address
        problem = nil
        selected = nil
    }

    private func beginCheck() {
        guard !provider.manualOnDeviceOnly else { return }
        AIKeyboard.hide()
        problem = nil
        selected = nil
        stage = .checking
        checkID = UUID()
    }

    private func check() async {
        do {
            let endpoint = try OwnModelEndpoint(address)
            let typed = key.trimmingCharacters(in: .whitespacesAndNewlines)
            // A saved key is never sent to any new address, even on the same host and another port/path.
            let checkedKey = if !typed.isEmpty { try ProviderKeyValidation.normalized(typed) }
                else if reuseKey, saved?.endpoint.base == endpoint.base { saved?.key }
                else { nil as String? }
            let defaults = provider.defaults
            let models = try await client.gated { Self.checkAllowed(defaults: defaults) }.check(endpoint, key: checkedKey)
            try Task.checkCancellation()
            stage = .models(endpoint, checkedKey, models)
        } catch is CancellationError {
            if !Task.isCancelled, case .checking = stage { stage = .address }
            return
        } catch let error as OwnModelError {
            guard !Task.isCancelled else { return }
            switch error {
            case .localNetworkDenied: stage = .permission
            case .noModels: stage = .noModels
            default: stage = .address; problem = error.errorDescription
            }
        } catch {
            guard !Task.isCancelled else { return }
            stage = .address
            problem = "Enter a key without spaces or new lines."
        }
    }

    private func activate(endpoint: OwnModelEndpoint, key checkedKey: String?) {
        guard let selected, !provider.manualOnDeviceOnly else { return }
        do {
            try selection.activate(endpoint: endpoint, model: selected, key: checkedKey)
            ProviderSettings.cloudSetupSaved(provider.defaults)
            key = ""
            saved = try selection.profile()
            stage = .saved
        } catch {
            problem = "Couldn’t save your model settings. Try again."
        }
    }

    private func remove() {
        do {
            try selection.deactivate()
            saved = nil
            address = ""
            key = ""
            reuseKey = true
            editAddress()
        } catch {
            problem = "Couldn’t change your model settings. Try again."
        }
    }
}