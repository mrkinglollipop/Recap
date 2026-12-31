import Combine
import SwiftUI

struct ProviderSettingsView: View {
    static func hideKeyboard() { UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil) }
    @ObservedObject private var firmwareUpdater = FirmwareRuntime.shared
    @ObservedObject var settings: ProviderSettings
    @ObservedObject private var preferences: AccountSettings
    @ObservedObject private var transcriber = TranscriberSettings.shared
    @ObservedObject private var server = ServerProcessingSettings.shared
    @ObservedObject private var rules = RecordingRuleStore.shared
    @ObservedObject private var importModel: ImportsModel
    @ObservedObject private var importRouter = ImportURLRouter.shared
    private let account: AccountCoordinator?
    @State private var hostedOnly: Bool
    private var accountSessions: AnyPublisher<AccountSession?, Never> {
        account?.$session.eraseToAnyPublisher() ?? Empty().eraseToAnyPublisher()
    }
    private let target: SettingsTarget?
    @Environment(\.hostedCloudSettings) private var hostedCloudSettings
    @StateObject private var spending: SpendingModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var selection: SettingsPage?
    @State private var compactColumn = NavigationSplitViewColumn.sidebar
    @State private var query = ""
    @StateObject private var templates = RecapTemplatesModel()
    /// Presents the Routines editor from here, not from the detail column, so folding or unfolding never closes it.
    @StateObject private var routineEditing = RoutineEditingHost()
    /// The same for the other Settings sheets that take typed input (a key, an amount, a template).
    @StateObject private var sheetHost = SettingsSheetHost()
    /// Models behind those sheets live here too, so a sheet opened before a fold or unfold saves into the model the
    /// rebuilt page shows, not into the one it replaced.
    @StateObject private var claudeAccounts: ClaudeSettings
    @StateObject private var openAIAccounts: ClaudeSettings
    @StateObject private var googleAccounts: ClaudeSettings
    @StateObject private var templateIdeas = TemplateIdeasModel()
    @ObservedObject private var eveningRecap = EveningRecap.shared
    init(settings: ProviderSettings? = nil, importModel: ImportsModel? = nil, showImports: Bool = false, spendingModel: SpendingModel? = nil, initialPage: SettingsPage? = nil, target: SettingsTarget? = nil, account: AccountCoordinator? = .shared) {
        self.target = target
        let provider = settings ?? .shared
        self.account = account
        _hostedOnly = State(initialValue: account?.isHostedAccount == true)
        self.settings = provider
        preferences = provider.defaults
        _spending = StateObject(wrappedValue: spendingModel ?? SpendingModel(settings: provider))
        _claudeAccounts = StateObject(wrappedValue: ClaudeSettings(defaults: provider.defaults, keys: provider.keys))
        _openAIAccounts = StateObject(wrappedValue: ClaudeSettings(defaults: provider.defaults, keys: provider.keys, vendor: .openai))
        _googleAccounts = StateObject(wrappedValue: ClaudeSettings(defaults: provider.defaults, keys: provider.keys, vendor: .google))
        self.importModel = importModel ?? TranscriptsModel.shared.importsModel
        _selection = State(initialValue: showImports ? .imports : initialPage)
        _compactColumn = State(initialValue: showImports || initialPage != nil ? .detail : .sidebar)
    }
    var body: some View {
        ToggleOnlySplitView(preferredCompactColumn: $compactColumn) {
            List(selection: $selection) { RecapRows {
                if searching { searchResults } else { rootRows }
            } }.recapGroupedList().listStyle(.insetGrouped)
                .listSectionSpacing(.compact)
                // Rows pass under the search field's glass with the soft edge (blurred and faded), as on Home (B10), so
                // the row behind it never reads through it.
                .scrollEdgeEffectStyle(.soft, for: .vertical)
                .environment(\.defaultMinListRowHeight, 52)
                .environment(\.settingsSelectionEnabled, true)
                .modifier(SettingsKeyboardDismissal())
                .overlay {
                    if searching && searchMatches.isEmpty { ContentUnavailableView.search(text: query) }
                }
                // Folded, the field sits in the bottom bar (the proposal's glass search); unfolded, atop the sidebar.
                .searchable(text: $query, placement: sizeClass == .regular ? SearchFieldPlacement.sidebar : .toolbar, prompt: "Search Settings")
                .disabled(importModel.screen != nil).accessibilityHidden(importModel.screen != nil)
                .interactiveDismissDisabled(firmwareUpdater.busy)
                .navigationTitle("Settings")
                .onReceive(settings.newFailureAnnouncements) { AccessibilityNotification.Announcement($0).post() }
                .toolbar {
                    // Regular width keeps Close in the detail, which stays on screen when the sidebar is hidden.
                    if sizeClass != .regular {
                        ToolbarItem(placement: .cancellationAction) { closeButton }
                        DefaultToolbarItem(kind: .search, placement: .bottomBar)
                    }
                }
        } detail: {
            NavigationStack {
                detail
                    .toolbar { if sizeClass == .regular { ToolbarItem(placement: .cancellationAction) { closeButton } } }
            }.id(selection)
        }
            .onReceive(accountSessions.receive(on: DispatchQueue.main)) { _ in
                hostedOnly = account?.isHostedAccount == true
                if hostedOnly, let selection, [.recapInClaude, .family, .devices, .passkeys, .recoveryCode, .deleteAccount].contains(selection) {
                    self.selection = .accountBackup
                }
            }
            .onChange(of: selection) { _, _ in spending.refresh(); templates.load(); server.refresh() }
            .modifier(RoutineEditingSheet(host: routineEditing))
            .modifier(SettingsSheetPresentation(host: sheetHost))
            .modifier(ImportPresentation(model: importModel, showsListUnfolded: true))
            .presentationDragIndicator(.visible)
            .task { spending.refresh(); server.refresh() }
            .onAppear {
                settings.refreshKeyStatus()
                if importModel.screen != nil { showImportsPage() }
                else if sizeClass == .regular && selection == nil { selection = .accountBackup }
            }
            .onChange(of: sizeClass) { _, value in
                if value == .regular && selection == nil { selection = .accountBackup }
            }
            .onChange(of: importRouter.request) { _, _ in showImportsPage() }
            .onChange(of: target) { _, new in
                guard let new else { return }
                query = ""
                selection = new.page ?? (sizeClass == .regular ? .accountBackup : nil)
                compactColumn = new.page == nil ? .sidebar : .detail
            }
            .onDisappear { importModel.close(); settings.cancelModelLoad(); settings.clearDraft() }
            .onChange(of: scenePhase) { _, phase in
                if phase != .active { settings.cancelModelLoad(); settings.clearDraft() }
            }
    }

    /// Settings redo, part 1 (docs/design/settings-redo/proposal.md): account, device, then Recording, Recaps,
    /// Sharing, Privacy & Data and About. No section headers: each group is two to four rows and the spacing shows it.
    @ViewBuilder private var rootRows: some View {
        Section {
            if let account {
                SettingsAccountCard(account: account, selected: isSelected(.accountBackup))
                    .settingsRowBackground(selected: isSelected(.accountBackup))
            } else {
                Label("Sign In", systemImage: "person.crop.circle").foregroundStyle(.secondary)
            }
        }
        if hostedCloudSettings?.model.hasSettingsPage == true { Section { page(.hostedUsage, "Recap Cloud", .symbol("cloud"), value: hostedCloudSettings?.model.isActive == true ? "Free test" : "Off") } }
        Section { SettingsPendantRow(selected: isSelected(.pendant)).settingsRowBackground(selected: isSelected(.pendant)) }
        Section {
            page(.recordingRules, "Routines", .symbol("square.2.layers.3d"), value: rulesValue)
                .accessibilityIdentifier("recordingRules.settings")
            page(.transcription, "Transcription", .symbol("waveform"), value: transcription.text, tone: transcription.tone,
                 detail: transcription.detail)
            SettingsSourcesRow(preferences: preferences, motion: .shared, selected: isSelected(.sources))
                .settingsRowBackground(selected: isSelected(.sources))
            // Imports left the root for Home's ⋯ menu (decision 2); its page stays for that menu, Siri and incoming files.
        }
        Section {
            page(.ai, "AI", .aiMark, value: aiValue)
            SettingsTemplatesRow(model: templates, selected: isSelected(.templates)).settingsRowBackground(selected: isSelected(.templates))
            page(.spending, "Spending", .symbol("dollarsign"), value: spend?.text, tone: spend?.tone ?? .normal, meter: spend?.fraction,
                 detail: spend?.fraction.map { "\(Int(($0 * 100).rounded())) percent of the monthly limit" })
        }
        Section {
            if !hostedOnly {
                if let uploader = MirrorUploader.shared {
                    SettingsRecapInClaudeRow(uploader: uploader, selected: isSelected(.recapInClaude))
                        .settingsRowBackground(selected: isSelected(.recapInClaude))
                } else { page(.recapInClaude, "Recap in Claude", .symbol("link"), value: "Off") }
                if let sharing = RecapSharingModel.shared {
                    SettingsFamilyRow(model: sharing, selected: isSelected(.family)).settingsRowBackground(selected: isSelected(.family))
                }
            }
            page(.followUps, "Reminders", .symbol("checklist"), value: followUpsValue)
            SettingsNotificationsRow(eveningRecap: eveningRecap, selected: isSelected(.notifications))
                .settingsRowBackground(selected: isSelected(.notifications))
        }
        Section {
            page(.privacy, "Privacy & Data", .symbol("hand.raised"), value: settings.onDeviceOnly ? "On-Device Only" : nil)
            page(.about, "About", .symbol("info.circle"), value: AboutSettingsScreen.version())
        }
    }
    private var searching: Bool { !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private var searchMatches: [SettingsSearchEntry] {
        SettingsSearchEntry.all(family: RecapSharingModel.shared != nil, hosted: hostedCloudSettings?.model.hasSettingsPage == true,
                                hostedOnly: hostedOnly).filter { $0.matches(query) }
    }
    @ViewBuilder private var searchResults: some View {
        Section {
            ForEach(searchMatches) { entry in
                page(entry.page, entry.title, entry.glyph, value: entry.group)
            }
        }
    }
    private var rulesValue: String {
        SettingsRootValues.text(SettingsRootValues.rules(total: rules.routines.count, enabled: rules.routines.filter(\.enabled).count))
    }
    /// CTX1: what transcribes new audio right now, as the transcriber decided it; the root says what the screen says.
    private var transcription: SettingsTranscriptionStatus {
        let route = transcriber.activeRoute ?? TranscriberRuntime.route(settings: transcriber, provider: settings)
        let now = server.hasServer ? ServerProcessingWording.now(server.presence) : nil
        return SettingsTranscriptionStatus.make(route: route, onDeviceOnly: settings.onDeviceOnly, server: now)
    }
    private var spend: SettingsSpendSummary? {
        spending.overview.map { SettingsSpendSummary(spentMicroUSD: $0.month.totalMicroUSD, thresholdMicroUSD: $0.thresholdMicroUSD) }
    }
    private var followUpsValue: String {
        SettingsRootValues.text(SettingsRootValues.followUps(listID: preferences.string(forKey: RemindersPreferences.listID),
                                                             listTitle: preferences.string(forKey: RemindersPreferences.listTitle)))
    }
    private var aiValue: String {
        guard !settings.onDeviceOnly else { return "On-Device" }
        let first = AIModels.title(model: AIPreferences.firstRecapModel(preferences, keys: settings.keys))
        let improve = AIModels.title(model: AIPreferences.model(preferences, keys: settings.keys))
        return first == improve ? first : "\(first) · \(improve)"
    }
    private var closeButton: some View {
        Button("Close", systemImage: "xmark", role: .close) { dismiss() }.disabled(firmwareUpdater.busy)
    }
    private func isSelected(_ page: SettingsPage) -> Bool { selection == page && sizeClass == .regular }
    private func page(_ page: SettingsPage, _ title: String, _ glyph: SettingsGlyph, value: String? = nil, tone: SettingsTone = .normal,
                      meter: Double? = nil, detail: String? = nil) -> some View {
        SettingsRootLink(page: page, title: title, value: [value, detail].compactMap { $0 }.joined(separator: ", "),
                         selected: isSelected(page)) {
            SettingsSummaryRow(title: title, glyph: glyph, value: value, tone: tone, meter: meter)
        }.settingsRowBackground(selected: isSelected(page))
    }
    private func showImportsPage() { selection = .imports; compactColumn = .detail }
    @ViewBuilder private var detail: some View {
        switch selection {
        case .accountBackup:
            if let account { AccountBackupScreen(account: account) }
            else { ContentUnavailableView("Sign In", systemImage: "person.crop.circle").background(Color.recapBackground) }
        case .pendant: PendantSettingsScreen()
        case .recordingRules: RecordingRulesView(store: .shared)
        case .sources: SourcesSettingsScreen(settings: preferences)
        case .ai: AISettingsScreen(provider: settings, claude: claudeAccounts, openAI: openAIAccounts, google: googleAccounts, spending: spending)
        case .transcription: TranscriptionSettingsScreen()
        case .spending: SpendingView(model: spending)
        case .hostedUsage:
            if let hostedCloudSettings {
                HostedCloudUsageScreen(model: hostedCloudSettings.model.usage, changeSetup: hostedCloudSettings.model.changeSetup)
            }
        case .recapInClaude:
            if hostedOnly { AccountRouteUnavailable() } else { RecapInClaudeScreen() }
        case .family:
            if !hostedOnly, let sharing = RecapSharingModel.shared { FamilySettingsScreen(model: sharing) }
            else { AccountRouteUnavailable() }
        case .followUps: FollowUpsSettingsScreen()
        case .templates: TemplatesSettingsScreen(model: templates, ideas: templateIdeas, onDeviceOnly: settings.onDeviceOnly)
        case .imports: ImportsView(model: importModel, presentsFlow: false)
        case .notifications: NotificationsSettingsScreen()
        case .privacy: PrivacySettingsScreen(settings: settings)
        case .about: AboutSettingsScreen()
        case .improve: ImproveView(model: spending)
        case .firmware: FirmwareUpdateView(updater: firmwareUpdater)
        case .passkeys:
            if let passkeys = account?.passkeys { PasskeysView(model: passkeys) }
            else { AccountRouteUnavailable() }
        case .devices:
            if let devices = account?.devices { SignedInIPhonesView(model: devices) }
            else { AccountRouteUnavailable() }
        case .deleteAccount:
            if !hostedOnly, let deletion = account?.deletion { AccountDeletionView(model: deletion) }
            else { ContentUnavailableView("Sign in to manage your account", systemImage: "person.crop.circle").background(Color.recapBackground) }
        case .recoveryCode:
            if let account, account.ordinarySession != nil { RecoveryCodeSettingsScreen(account: account) }
            else { AccountRouteUnavailable() }
        case nil: ContentUnavailableView("Settings", systemImage: "gearshape").background(Color.recapBackground)
        }
    }
}

private struct AccountRouteUnavailable: View {
    var body: some View { ContentUnavailableView("Sign in to manage your account", systemImage: "person.crop.circle").background(Color.recapBackground) }
}
