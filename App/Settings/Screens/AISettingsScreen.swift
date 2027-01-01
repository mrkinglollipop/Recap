import SwiftUI

/// Settings › AI (Settings redo, part 2): opens on Model and Effort (no header card), then Claude and OpenAI accounts
/// as one list, then Improve and Redo All, then Advanced. GPT1: the model can be Claude or ChatGPT (OpenAI); each
/// vendor keeps its own accounts, order and keys. Redo All lives only here (handoff rule).
struct AISettingsScreen: View {
    @ObservedObject private var provider: ProviderSettings
    @StateObject private var claude: ClaudeSettings
    @StateObject private var openAI: ClaudeSettings
    /// GEM1: Gemini Accounts (Google API keys).
    @StateObject private var google: ClaudeSettings
    @StateObject private var spending: SpendingModel
    @ObservedObject private var balance: OpenRouterBalance
    @State private var dictationService = ""
    @State private var ownModelTitle: String?
    private var ownModel: OwnModelSelection { OwnModelSelection(defaults: provider.defaults) }
    private var activeOwnModelTitle: String? { provider.onDeviceOnly ? nil : ownModelTitle }
    init() { self.init(provider: .shared) }
    init(provider: ProviderSettings, claude: ClaudeSettings? = nil, openAI: ClaudeSettings? = nil, google: ClaudeSettings? = nil,
         spending: SpendingModel? = nil, balance: OpenRouterBalance? = nil) {
        self.provider = provider
        _claude = StateObject(wrappedValue: claude ?? ClaudeSettings(defaults: provider.defaults, keys: provider.keys))
        _openAI = StateObject(wrappedValue: openAI ?? ClaudeSettings(defaults: provider.defaults, keys: provider.keys, vendor: .openai))
        _google = StateObject(wrappedValue: google ?? ClaudeSettings(defaults: provider.defaults, keys: provider.keys, vendor: .google))
        _spending = StateObject(wrappedValue: spending ?? SpendingModel(settings: provider, defaults: provider.defaults))
        self.balance = balance ?? .shared
    }
    var body: some View {
        List { RecapRows {
            if provider.onDeviceOnly {
                Section {
                    Label("On-Device Only is on. Recaps are written on this iPhone.", systemImage: "iphone")
                        .foregroundStyle(.secondary)
                }
            }
            // First Recap and Improve With each have their own model and effort.
            Section {
                NavigationLink { AIModelScreen(claude: claude, questions: false, firstRecap: true, provider: provider) } label: {
                    LabeledContent("First Recap", value: activeOwnModelTitle ?? AIModels.title(model: claude.firstRecapModel))
                }.accessibilityIdentifier("ai.firstRecap")
                if activeOwnModelTitle != nil {
                    SettingsDataRow("First Recap Effort", value: "Set by model")
                } else {
                    AIEffortPicker("First Recap Effort",
                                   selection: Binding(get: { claude.firstRecapEffort }, set: { claude.chooseFirstRecap(effort: $0) }),
                                   model: claude.firstRecapModel)
                }
                NavigationLink { AIModelScreen(claude: claude, questions: false, provider: provider) } label: {
                    LabeledContent("Improve With", value: activeOwnModelTitle ?? AIModels.title(model: claude.model))
                }.accessibilityIdentifier("ai.improveWith")
                if activeOwnModelTitle != nil {
                    SettingsDataRow("Improve Effort", value: "Set by model")
                } else {
                    AIEffortPicker("Improve Effort", selection: $claude.summaryEffort, model: claude.model)
                }
            } header: { Text("Recaps").textCase(nil) } footer: {
                Text("The wand rewrites a recap with Improve With and keeps the first version.")
            }
                .disabled(provider.manualOnDeviceOnly)
            Section {
                NavigationLink {
                    OwnModelSetupScreen(provider: provider, selection: ownModel)
                } label: {
                    if let ownModelTitle {
                        Label {
                            VStack(alignment: .leading, spacing: 4) {
                                SettingsDataRow("Your Own Model", value: provider.onDeviceOnly ? "Paused" : "In Use")
                                Text(ownModelTitle).font(.subheadline).foregroundStyle(.secondary).privacySensitive()
                            }
                        } icon: { Image(systemName: "server.rack") }
                        .accessibilityElement(children: .combine)
                    } else {
                        Label("Add Your Own Model", systemImage: "server.rack")
                    }
                }
                .accessibilityIdentifier("ai.ownModel")
            }
            AIAccountsSection(claude: claude, openAI: openAI, google: google, onDeviceOnly: provider.onDeviceOnly,
                              hasOwnModel: activeOwnModelTitle != nil)
            Section {
                NavigationLink { ImproveView(model: spending) } label: {
                    if spending.improveValue.isEmpty { Text("Improve Recaps") }
                    else { LabeledContent("Improve Recaps", value: spending.improveValue) }
                }
                // A bulk, paid action: last, behind its own plan-and-price screen (RedoAllRecapsScreen).
                NavigationLink("Redo All Recaps") { RedoAllRecapsScreen(provider: provider) }
            } header: { Text("Your Recaps").textCase(nil) } footer: {
                Text(activeOwnModelTitle == nil ? "Both show the price before anything runs." : "Your computer writes these recaps. No paid key is used.")
            }.disabled(provider.onDeviceOnly)
            // The single-row pages share one section, each with its current value and no footer.
            // Each other AI step has its own model, one row in.
            Section {
                NavigationLink { AIOtherUsesScreen(claude: claude, provider: provider) } label: { Text("Other Uses") }
                    .accessibilityIdentifier("ai.otherUses")
                    .disabled(provider.manualOnDeviceOnly)
                NavigationLink { DictationSettingsScreen() } label: {
                    LabeledContent("Dictation", value: dictationService)
                }
                    .accessibilityIdentifier("ai.dictation")
                    .disabled(provider.manualOnDeviceOnly)
                NavigationLink("Advanced") { AIAdvancedScreen(claude: claude, spending: spending, balance: balance) }
            }
        } }.recapGroupedList()
        .listStyle(.insetGrouped)
        .navigationTitle("AI")
        .onAppear { claude.refresh(); openAI.refresh(); google.refresh(); spending.refresh()
            dictationService = DictationChoice(defaults: provider.defaults).service.title
            refreshOwnModel()
        }
        .onReceive(NotificationCenter.default.publisher(for: OwnModelSelection.changed)) { _ in refreshOwnModel() }
        .onChange(of: provider.onDeviceOnly) { refreshOwnModel() }
        .onReceive(NotificationCenter.default.publisher(for: .claudeProviderNotice)) { _ in claude.refresh(); openAI.refresh(); google.refresh() }
    }
    private func refreshOwnModel() {
        guard ownModel.id != nil else { ownModelTitle = nil; return }
        ownModelTitle = (try? ownModel.profile())?.model.id ?? "Your Own Model"
    }
}

/// Effort as an inline menu: the vendor's levels for `model`, with the selection haptic.
struct AIEffortPicker: View {
    let title: String
    @Binding var selection: ProcessingEffort
    /// The model the effort is for; its vendor's levels are listed.
    var model: String
    init(_ title: String = "Effort", selection: Binding<ProcessingEffort>, model: String) {
        self.title = title; _selection = selection; self.model = model
    }
    var body: some View {
        Picker(title, selection: $selection) {
            ForEach(AIModels.efforts(model: model), id: \.self) { effort in
                Text(ClaudeAPI.title(effort)).tag(effort)
            }
        }
        .pickerStyle(.menu)
        .sensoryFeedback(.selection, trigger: selection)
    }
}

extension ClaudeSettings {
    /// This vendor's part of AI › Accounts.
    var accountListVendor: AIAccountList.Vendor {
        AIAccountList.Vendor(vendor: vendor, accounts: accounts, inUse: inUse, usedByRecaps: inUseForRecaps,
                             checking: checking, switchAutomatically: switchAutomatically)
    }
}

/// AI › Accounts: Claude and OpenAI accounts in one list with their status, Add Account, Switch Automatically, and
/// Manage Accounts for order, deleting and Recent Activity. Every row opens the same account page and key sheet
/// as before; how keys are stored, shown, added and removed is unchanged.
struct AIAccountsSection: View {
    @ObservedObject var claude: ClaudeSettings
    @ObservedObject var openAI: ClaudeSettings
    @ObservedObject var google: ClaudeSettings
    var onDeviceOnly = false
    var hasOwnModel = false
    @State private var adding: AIAccountVendor?
    var body: some View {
        let vendors = [claude.accountListVendor, openAI.accountListVendor, google.accountListVendor]
        let items = AIAccountList.items(vendors)
        let auto = AIAccountList.autoSwitch(vendors)
        Section {
            if items.isEmpty && !onDeviceOnly && !hasOwnModel {
                Text("Add an API key to write recaps.").foregroundStyle(.secondary)
            }
            ForEach(items) { item in
                switch item.kind {
                case .account(let account):
                    NavigationLink { ClaudeAccountScreen(model: settings(item.vendor), id: account.id) } label: {
                        AIAccountListRow(name: account.name, vendor: AIModels.name(item.vendor), status: account.status,
                                         inUse: item.inUse, checking: item.checking)
                    }
                case .noKey:
                    Button { adding = AIAccountVendor(item.vendor) } label: {
                        AIAccountListRow(name: ClaudeSettings.company(item.vendor), vendor: AIModels.name(item.vendor),
                                         status: nil, inUse: false, checking: false)
                    }.foregroundStyle(.primary)
                }
            }
            Menu {
                Button("Claude Account") { adding = .claude }
                Button("OpenAI Account") { adding = .openAI }
                Button("Gemini Account") { adding = .google }
            } label: { Label("Add Account", systemImage: "plus") }
                .accessibilityIdentifier("ai.addAccount")
                .hostedSheet(item: $adding) { vendor in ClaudeKeySheet(model: settings(vendor.provider), mode: .add) }
            if !auto.sets.isEmpty {
                Toggle("Switch Automatically", isOn: Binding(get: { auto.isOn }, set: { value in
                    // Each vendor keeps its own stored setting; the one switch sets only vendors that have accounts.
                    for vendor in auto.sets { settings(vendor).switchAutomatically = value }
                }))
            }
            NavigationLink("Manage Accounts") { AIAccountsManageScreen(claude: claude, openAI: openAI, google: google) }
                .accessibilityIdentifier("ai.manageAccounts")
        } header: { Text("Accounts").textCase(nil) } footer: {
            VStack(alignment: .leading, spacing: 4) {
                // Only true while Switch Automatically is shown and on: with no accounts, or with it off, it is not.
                if auto.isOn { Text("Recap uses the first account that works and moves to the next when one runs out.") }
                if !auto.offFor.isEmpty {
                    Text("Switch Automatically is off for \(auto.offFor.map { AIModels.name($0) }.joined(separator: " and ")). "
                         + "Turning it on here turns it on for all; set each in Manage Accounts.")
                        .accessibilityIdentifier("ai.switchMixed")
                }
            }
        }
    }
    private func settings(_ vendor: ProcessingProvider) -> ClaudeSettings {
        switch vendor { case .openai: openAI; case .google: google; default: claude }
    }
}

/// Which vendor's Add Account sheet is open.
enum AIAccountVendor: String, Identifiable {
    case claude, openAI, google
    init(_ provider: ProcessingProvider) {
        switch provider { case .openai: self = .openAI; case .google: self = .google; default: self = .claude }
    }
    var id: String { rawValue }
    var provider: ProcessingProvider {
        switch self { case .openAI: .openai; case .google: .google; case .claude: .anthropic }
    }
}

/// One account in AI › Accounts: its name, then "Claude · Working" with the status dot, and "In Use" when recaps or
/// questions run on it.
struct AIAccountListRow: View {
    let name: String
    let vendor: String
    /// Nil for a vendor with no account yet ("No Key").
    let status: ClaudeAccountStatus?
    let inUse: Bool
    let checking: Bool
    @Environment(\.dynamicTypeSize) private var type
    var body: some View {
        let layout = type.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2)) : AnyLayout(HStackLayout())
        layout {
            VStack(alignment: .leading, spacing: 2) {
                Text(name).foregroundStyle(.primary)
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    if checking {
                        ProgressView().controlSize(.mini)
                        Text(vendor + " · Checking…")
                    } else {
                        Circle().fill(status?.color ?? Color(uiColor: .tertiaryLabel)).frame(width: 8, height: 8).accessibilityHidden(true)
                        Text(vendor + " · " + (status?.title ?? "No Key"))
                    }
                }.font(.subheadline).foregroundStyle(.secondary)
            }
            if !type.isAccessibilitySize { Spacer(minLength: 8) }
            if inUse { Text("In Use").foregroundStyle(.secondary) }
        }
        .accessibilityElement(children: .combine)
    }
}

/// AI › Accounts › Manage Accounts: each vendor's accounts in its failover order (Edit to reorder within a vendor,
/// swipe to delete), and each vendor's Recent Activity. The same actions the two account screens had.
struct AIAccountsManageScreen: View {
    @ObservedObject var claude: ClaudeSettings
    @ObservedObject var openAI: ClaudeSettings
    @ObservedObject var google: ClaudeSettings
    @State private var adding: AIAccountVendor?
    var body: some View {
        List { RecapRows {
            vendorSection(claude, header: "Claude")
            vendorSection(openAI, header: "ChatGPT (OpenAI)")
            vendorSection(google, header: "Gemini (Google)")
            Section {
                NavigationLink("Claude Activity") { ClaudeActivityScreen(model: claude) }
                NavigationLink("ChatGPT Activity") { ClaudeActivityScreen(model: openAI) }
                NavigationLink("Gemini Activity") { ClaudeActivityScreen(model: google) }
            } header: { Text("Recent Activity").textCase(nil) }
        } }.recapGroupedList()
        .listStyle(.insetGrouped)
        .navigationTitle("Accounts")
        .hostedSheet(item: $adding) { vendor in ClaudeKeySheet(model: settings(vendor.provider), mode: .add) }
        .toolbar { if [claude, openAI, google].contains(where: { $0.accounts.count > 1 }) { EditButton() } }
        .task {
            claude.refresh(); openAI.refresh(); google.refresh()
            await claude.checkUnchecked(); await openAI.checkUnchecked(); await google.checkUnchecked()
        }
        .onReceive(NotificationCenter.default.publisher(for: .claudeProviderNotice)) { _ in claude.refresh(); openAI.refresh(); google.refresh() }
    }
    private func settings(_ vendor: ProcessingProvider) -> ClaudeSettings {
        switch vendor { case .openai: openAI; case .google: google; default: claude }
    }
    @ViewBuilder private func vendorSection(_ model: ClaudeSettings, header: String) -> some View {
        Section {
            if model.accounts.isEmpty {
                // The vendor named as its header and Recent Activity name it ("No ChatGPT Accounts"), and the same
                // Add Account the AI screen has, so an empty vendor is not a dead end.
                Text("No \(model.vendorName) Accounts").foregroundStyle(.secondary)
                Button { adding = AIAccountVendor(model.vendor) } label: { Label("Add Account", systemImage: "plus") }
                    .accessibilityIdentifier("ai.manage.addAccount.\(model.vendor.rawValue)")
            }
            ForEach(model.accounts) { account in
                NavigationLink { ClaudeAccountScreen(model: model, id: account.id) } label: {
                    ClaudeAccountRow(account: account, inUse: model.inUse == account.id, checking: model.checking.contains(account.id))
                }
            }
            .onDelete { offsets in
                let ids = offsets.map { model.accounts[$0].id }
                for id in ids { model.delete(id) }
            }
            .onMove { model.move(from: $0, to: $1) }
            if !model.accounts.isEmpty {
                // Each vendor's own setting; the AI screen's one switch sets every vendor that has accounts.
                Toggle("Switch Automatically", isOn: Binding(get: { model.switchAutomatically }, set: { model.switchAutomatically = $0 }))
                    .accessibilityIdentifier("ai.manage.switch.\(model.vendor.rawValue)")
            }
        } header: { Text(header).textCase(nil) } footer: {
            if model.accounts.count > 1 { Text("Recap uses the first account that works.") }
        }
    }
}

/// AI › First Recap, AI › Improve With, and AI › Advanced › Questions › Model (with "Same as Recaps").
struct AIModelScreen: View {
    @ObservedObject var claude: ClaudeSettings
    let questions: Bool
    /// AI › First Recap: the cloud model chooser leaves out On This iPhone.
    var firstRecap = false
    var provider: ProviderSettings?
    @State private var ownModelActive = false
    @State private var ownModelTitle: String?
    @State private var pendingCloudModel: String?
    @State private var changeFailed = false
    var body: some View {
        // GEM2: every vendor's models, questions included.
        AIModelList(claude: claude, vendors: AIModels.vendors, selected: isSelected,
                    detail: { claude.modelDetail($0, firstRecap: firstRecap) }, choose: choose,
                    footer: (claude.estimates.isEmpty ? "Costs appear after your first recaps." : "Costs are from your own recent recaps.")
                        + " Each company’s models use its own accounts."
                        + (firstRecap ? " Other AI steps have their own models in Other Uses." : "")) {
            if let provider {
                Section {
                    NavigationLink {
                        OwnModelSetupScreen(provider: provider, selection: OwnModelSelection(defaults: claude.defaults))
                    } label: {
                        Label(ownModelTitle ?? "Your Own Model", systemImage: "server.rack")
                            .privacySensitive(ownModelTitle != nil)
                    }
                } footer: {
                    Text("Apple’s model stays on this iPhone and is still available through On-Device Only.")
                }
            }
            if questions {
                Section {
                    AIModelChoiceRow(title: "Same as Recaps", detail: ownModelTitle ?? AIModels.title(model: claude.defaultAskModel),
                                     selected: ownModelActive || claude.askModelChoice == nil) {
                        if !ownModelActive { claude.askModelChoice = nil }
                    }
                }
            }
        }
        .navigationTitle(firstRecap ? "First Recap" : questions ? "Model" : "Improve With").navigationBarTitleDisplayMode(.inline)
        .onAppear { claude.refresh(); refreshOwnModel() }
        .onReceive(NotificationCenter.default.publisher(for: OwnModelSelection.changed)) { _ in refreshOwnModel() }
        .confirmationDialog("Stop using Your Own Model?", isPresented: Binding(
            get: { pendingCloudModel != nil }, set: { if !$0 { pendingCloudModel = nil } }
        ), titleVisibility: .visible) {
            Button("Switch Model") {
                guard let model = pendingCloudModel else { return }
                pendingCloudModel = nil
                do {
                    applyChoice(model)
                    let saved = firstRecap ? AIPreferences.firstRecapModel(claude.defaults, keys: claude.keys)
                        : questions ? AIPreferences.askModelChoice(claude.defaults) : AIPreferences.model(claude.defaults, keys: claude.keys)
                    guard saved == model else { throw OwnModelError.settingsUnavailable }
                    try OwnModelSelection(defaults: claude.defaults).deactivate()
                } catch { changeFailed = true }
            }
            Button("Cancel", role: .cancel) { pendingCloudModel = nil }
        } message: {
            Text("Recaps and Ask will return to your other AI settings. A cloud provider may charge for use.")
        }
        .alert("Couldn’t change your model settings.", isPresented: $changeFailed) {}
    }
    private func refreshOwnModel() {
        let choice = OwnModelSelection(defaults: claude.defaults)
        ownModelActive = provider?.onDeviceOnly == false && choice.id != nil
        ownModelTitle = ownModelActive ? (try? choice.profile())?.model.id ?? "Your Own Model" : nil
    }
    private func isSelected(_ id: String) -> Bool {
        guard !ownModelActive else { return false }
        if firstRecap { return claude.firstRecapModel == id }
        return questions ? claude.askModelChoice == id : claude.model == id
    }
    private func choose(_ id: String) {
        if ownModelActive { pendingCloudModel = id; return }
        applyChoice(id)
    }
    private func applyChoice(_ id: String) {
        if firstRecap { claude.chooseFirstRecap(model: id) }
        else if questions { claude.askModelChoice = id }
        else { claude.chooseImprove(model: id) }
    }
}

/// AI › Other Uses: one row into the model list for every AI step that is not a recap, including Questions.
struct AIOtherUsesScreen: View {
    @ObservedObject var claude: ClaudeSettings
    var provider: ProviderSettings?
    @State private var ownModelTitle: String?
    var body: some View {
        List { RecapRows {
            Section {
                NavigationLink { AIModelScreen(claude: claude, questions: true, provider: provider) } label: {
                    LabeledContent("Model", value: ownModelTitle ?? claude.askModelChoice.map(AIModels.title(model:)) ?? "Same as Recaps")
                }
                if ownModelTitle != nil { SettingsDataRow("Effort", value: "Set by model") }
                else { AIEffortPicker(selection: $claude.askEffort, model: claude.askModel) }
            } header: { Text("Questions").textCase(nil) } footer: { Text("Higher effort thinks longer and costs more.") }
            Section {
                ForEach(AIPreferences.Use.allCases) { use in
                    NavigationLink { AIUseModelScreen(claude: claude, use: use, provider: provider) } label: {
                        LabeledContent(use.title, value: (use.usesOwnModel ? ownModelTitle : nil) ?? claude.useModels[use].map(AIModels.title(model:)) ?? "")
                    }.accessibilityIdentifier("ai.use.\(use.rawValue)")
                }
            } footer: { Text("Fable is used only where you pick it.") }
        } }.recapGroupedList()
        .listStyle(.insetGrouped)
        .navigationTitle("Other Uses").navigationBarTitleDisplayMode(.inline)
        .onAppear { claude.refresh(); refreshOwnModel() }
        .onReceive(NotificationCenter.default.publisher(for: OwnModelSelection.changed)) { _ in refreshOwnModel() }
    }
    private func refreshOwnModel() {
        guard provider?.onDeviceOnly == false else { ownModelTitle = nil; return }
        let choice = OwnModelSelection(defaults: claude.defaults)
        ownModelTitle = choice.id == nil ? nil : (try? choice.profile())?.model.id ?? "Your Own Model"
    }
}

/// One use's page: its Effort, Default (what it runs on with nothing picked), then each vendor's models.
/// Every vendor's models are offered (`Use.vendors`, GEM2).
struct AIUseModelScreen: View {
    @ObservedObject var claude: ClaudeSettings
    let use: AIPreferences.Use
    var provider: ProviderSettings? = nil
    @State private var personalModel: String?

    var body: some View {
        Group {
            if let provider, let personalModel {
                List { RecapRows {
                    Section {
                        NavigationLink {
                            OwnModelSetupScreen(provider: provider, selection: OwnModelSelection(defaults: claude.defaults))
                        } label: {
                            Label {
                                SettingsDataRow("Your Own Model", value: personalModel).privacySensitive()
                            } icon: {
                                Image(systemName: "server.rack")
                            }
                        }
                        SettingsDataRow("Effort", value: "Set by model")
                    } footer: { Text(use.footer) }
                } }.recapGroupedList().listStyle(.insetGrouped)
            } else {
                ordinaryModels
            }
        }
        .navigationTitle(use.title).navigationBarTitleDisplayMode(.inline)
        .onAppear { claude.refresh(); refreshOwnModel() }
        .onReceive(NotificationCenter.default.publisher(for: OwnModelSelection.changed)) { _ in refreshOwnModel() }
    }

    private func refreshOwnModel() {
        guard use.usesOwnModel, provider?.onDeviceOnly == false else { personalModel = nil; return }
        let selection = OwnModelSelection(defaults: claude.defaults)
        personalModel = selection.id == nil ? nil : (try? selection.profile())?.model.id ?? "Your Own Model"
    }

    private var ordinaryModels: some View {
        AIModelList(claude: claude, vendors: use.vendors, selected: { claude.useChoices[use] == $0 },
                    detail: { AIModels.priceLine(model: $0) }, choose: { claude.choose($0, for: use) }) {
            Section {
                AIEffortPicker(selection: Binding(get: { claude.useEfforts[use] ?? .medium }, set: { claude.chooseEffort($0, for: use) }),
                               model: claude.useModels[use] ?? AIPreferences.sonnet)
                    .accessibilityIdentifier("ai.use.effort")
            } footer: { Text("Higher effort thinks longer and costs more.") }
            Section {
                AIModelChoiceRow(title: "Default", detail: use.defaultDetail(AIModels.title(model: AIPreferences.defaultModel(use, claude.defaults, keys: claude.keys))),
                                 selected: claude.useChoices[use] == nil) { claude.choose(nil, for: use) }
            } footer: { Text(use.footer) }
        }
    }
}

struct AIModelChoiceRow: View {
    let title: String
    let detail: String?
    let selected: Bool
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).foregroundStyle(.primary)
                    if let detail { Text(detail).font(.subheadline).foregroundStyle(.secondary) }
                }
                Spacer(minLength: 8)
                if selected { Image(systemName: "checkmark").foregroundStyle(.tint).accessibilityHidden(true) }
            }.contentShape(Rectangle())
        }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

extension AIPreferences.Use {
    var usesOwnModel: Bool { self == .summaries || self == .topics || self == .ideas }
    var title: String {
        switch self {
        case .summaries: "Day & Week Summaries"
        case .people: "People"
        case .links: "Related Links"
        case .topics: "Topic Summaries"
        case .ideas: "Topic & Template Ideas"
        }
    }
    /// The Default row's second line: what it runs on now, and what it follows.
    func defaultDetail(_ model: String) -> String {
        switch self {
        case .summaries, .topics: "\(model) · follows Improve With"
        default: model
        }
    }
    var footer: String {
        switch self {
        case .summaries: "The summary at the top of each day and week."
        case .people: "Learns details about people from your conversations and writes their About paragraphs."
        case .links: "Searches the web for links under a recap."
        case .topics: "The summary on each topic's page."
        case .ideas: "Topic groups, template ideas and Suggest Sections."
        }
    }
}

/// AI › Advanced (mock 5f): the OpenRouter backup and Half-Price Catch-Up. Questions moved to Other Uses.
struct AIAdvancedScreen: View {
    @ObservedObject var claude: ClaudeSettings
    @ObservedObject var spending: SpendingModel
    @ObservedObject var balance: OpenRouterBalance
    var body: some View {
        List { RecapRows {
            Section {
                NavigationLink { OpenRouterSettingsScreen(claude: claude, balance: balance) } label: {
                    LabeledContent("OpenRouter", value: claude.fallback ? "On" : "Off")
                }
            } footer: { Text("A backup for when every Claude account fails.") }
            Section {
                // SO-F's Cheaper Route switch on Claude batches (MRGM1: placed behind this row), renamed in the redo.
                NavigationLink { CheaperRouteScreen(spending: spending) } label: {
                    LabeledContent("Half-Price Catch-Up", value: spending.route.usable ? "On" : "Off")
                }
            } footer: { Text("Big jobs take about a day, at half price.") }
        } }.recapGroupedList()
        .listStyle(.insetGrouped)
        .navigationTitle("Advanced")
        .onAppear { claude.refresh(); spending.refresh() }
    }
}

struct CheaperRouteScreen: View {
    @ObservedObject var spending: SpendingModel
    var body: some View {
        List { RecapRows { CheaperRouteSection(settings: spending.settings, changed: { spending.refresh() }) } }.recapGroupedList()
            .listStyle(.insetGrouped)
            .navigationTitle("Half-Price Catch-Up").navigationBarTitleDisplayMode(.inline)
            .onAppear { spending.refresh() }
    }
}

/// AI › Advanced › OpenRouter (mock 5g). Off by default. The key also pays for cloud transcription.
struct OpenRouterSettingsScreen: View {
    @ObservedObject var claude: ClaudeSettings
    @ObservedObject var balance: OpenRouterBalance
    @State private var warning = false
    var body: some View {
        List { RecapRows {
            Section {
                Toggle("Use if Claude Fails", isOn: $claude.fallback)
            } footer: { Text("Runs the same Claude model through OpenRouter.") }
            Section {
                if claude.openRouterKeySaved {
                    LabeledContent("API Key", value: claude.openRouterKeyHint ?? "Saved")
                    LabeledContent("Credit Left", value: credit)
                    // Settings redo, part 2: the same Warn Me Below as Spending › OpenRouter, so everything OpenRouter is here.
                    if balance.hasKey {
                        Button { warning = true } label: { SpendLinkRow(title: "Warn Me Below", value: SpendUI.limit(balance.warningMicroUSD)) }
                            .foregroundStyle(.primary)
                    }
                } else {
                    AIFieldRow("API Key") {
                        SecureField("Paste from OpenRouter", text: $claude.openRouterDraft)
                            .textContentType(.oneTimeCode).textInputAutocapitalization(.never).autocorrectionDisabled().privacySensitive()
                            .accessibilityLabel("OpenRouter API key").onSubmit { claude.saveOpenRouterKey() }
                    }
                    Button("Save Key") { claude.saveOpenRouterKey() }
                        .disabled(claude.openRouterDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    if let message = claude.openRouterMessage {
                        Label(message, systemImage: "exclamationmark.circle").foregroundStyle(.red)
                    }
                    Text("Also pays for cloud transcription.")
                }
            }
            if claude.openRouterKeySaved {
                Section { Button("Remove Key", role: .destructive) { claude.removeOpenRouterKey() } }
            }
        } }.recapGroupedList()
        .listStyle(.insetGrouped)
        .navigationTitle("OpenRouter")
        .scrollDismissesKeyboard(.interactively)
        .toolbar { ToolbarItemGroup(placement: .keyboard) { Spacer(); Button("Done", systemImage: "keyboard.chevron.compact.down") { AIKeyboard.hide() } } }
        .task { claude.refresh(); claude.loadKeyHints(); await balance.refresh(screenOpen: true) }
        .hostedSheet(isPresented: $warning) { WarningAmountSheet(balance: balance) }
        .onDisappear { claude.openRouterDraft = "" }
    }
    private var credit: String {
        if let remaining = balance.remaining { return SpendOverview.dollars(remaining) }
        if balance.loading { return "Checking…" }
        return balance.message == "No credit limit on this key" ? "No Limit" : "Not Known"
    }
}

/// A label and a text field on one row, stacked at accessibility sizes.
struct AIFieldRow<Field: View>: View {
    let label: String
    @ViewBuilder let field: () -> Field
    @Environment(\.dynamicTypeSize) private var type
    init(_ label: String, @ViewBuilder field: @escaping () -> Field) { self.label = label; self.field = field }
    var body: some View {
        let layout = type.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4)) : AnyLayout(HStackLayout(spacing: 12))
        layout {
            Text(label).frame(minWidth: type.isAccessibilitySize ? nil : 86, alignment: .leading)
            field()
        }
    }
}

enum AIKeyboard {
    static func hide() { UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil) }
}
