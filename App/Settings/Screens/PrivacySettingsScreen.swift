import SwiftUI

struct PrivacySettingsScreen: View {
    @ObservedObject var settings: ProviderSettings = .shared
    var policyURL: URL? = RecapIdentity.privacyPolicyURL
    @ObservedObject private var transcriber = TranscriberSettings.shared
    /// Cloud stage 1: with a Recap server doing the work, its audio is kept there, encrypted (contract 7.5, mockup PR 406).
    @ObservedObject private var server = ServerProcessingSettings.shared
    @StateObject private var shareData = ShareDataExportModel()
    /// The server does the work now; when this iPhone has taken over (fallback) the phone's own wording applies.
    private var onServer: Bool { !settings.onDeviceOnly && server.hasServer && ServerProcessingWording.serverWorks(server.presence) }
    /// Audio goes to the server in either server mode, whether or not it is reachable right now.
    private var keepsAudio: Bool { server.hasServer && server.presence.mode.usesServer }
    private var cloudOnPhone: Bool { transcriber.choice == .cloud && !settings.onDeviceOnly }
    private var recapAndQuestionDestination: String {
        if settings.onDeviceOnly { return "On iPhone" }
        let defaults = settings.defaults, keys = settings.keys
        if OwnModelSelection(defaults: defaults).id != nil { return "Your computer" }
        let selected = [AIPreferences.firstRecapVendor(defaults, keys: keys), AIPreferences.vendor(defaults, keys: keys),
                        AIPreferences.askVendor(defaults, keys: keys)]
        var names = AIModels.vendors.filter { vendor in
            selected.contains(vendor) && ClaudeAccounts(defaults: defaults, keys: keys, vendor: vendor).savedKeyAvailable == true
        }.map(AIModels.name)
        if selected.contains(.anthropic), defaults.bool(forKey: ClaudeAccounts.fallbackKey), (try? keys.contains(.openrouter)) == true {
            names.append("OpenRouter backup")
        }
        return names.isEmpty ? "No AI account" : names.joined(separator: ", ")
    }
    var body: some View {
        List { RecapRows {
            Section {
                Toggle("On-Device Only", isOn: $settings.onDeviceOnly)
                    .accessibilityIdentifier("privacy.onDeviceOnly")
            } footer: {
                Text(onServer ? ServerProcessingWording.privacy(server.presence, cloudOnPhone: cloudOnPhone,
                                                                   recaps: ServerProcessingWording.recaps(settings.defaults, keys: settings.keys))
                     : "When this is on, transcripts and recaps are made on this iPhone. Backup, sharing and Recap in Claude keep their own settings.")
            }
            Section("Where Your Data Goes") {
                SettingsDataRow("Recaps and Questions", value: recapAndQuestionDestination)
                SettingsDataRow("Transcription", value: onServer ? "Recap server"
                                : settings.onDeviceOnly || transcriber.choice != .cloud ? "On iPhone" : "Cloud")
                if keepsAudio { SettingsDataRow("Recorded Audio", value: "Recap server, encrypted") }
                if let account = AccountCoordinator.shared { AccountBackupPrivacyDataRow(account: account) }
                else { SettingsDataRow("Backup", value: "Off") }
                if AccountCoordinator.shared?.isHostedAccount != true {
                    if let uploader = MirrorUploader.shared { MirrorPrivacyDataRow(uploader: uploader) }
                    else { SettingsDataRow("Recap in Claude", value: "Off") }
                }
                SettingsDataRow("Place Names", value: settings.onDeviceOnly ? "Off" : "Apple")
            }.headerProminence(.increased)
            // Settings redo, part 2: Places and Motion moved to Sources, which answers "what can Recap read?".
            Section {
                NavigationLink("Sources") { SourcesSettingsScreen() }.accessibilityIdentifier("privacy.sources")
            } footer: { Text("Calendar, contacts, photos, places, motion and sleep.") }
            if let policyURL {
                Section {
                    Link("Privacy Policy", destination: policyURL).accessibilityIdentifier("privacy.policy")
                }
            }
            // EXP1, reachable since the Settings redo, part 2: a copy of the data for support.
            ShareDataSettingsSection(model: shareData)
            // DIAG1: Claude can ask this iPhone for the same copy, only while this switch is on.
            if (AccountConfiguration.enabled && AccountCoordinator.shared?.isHostedAccount == false) || ClaudeDiagnostics.tourFixture {
                ClaudeDiagnosticsSection()
            }
        } }.recapGroupedList().listStyle(.insetGrouped).environment(\.defaultMinListRowHeight, 52)
            .modifier(ShareDataExportPresentation(model: shareData))
            .navigationTitle("Privacy & Data")
            .task { await server.watch() }
    }
}

/// Values move below their labels at accessibility sizes instead of squeezing them into two columns.
struct SettingsDataRow: View {
    let title: String
    let value: String
    @Environment(\.dynamicTypeSize) private var typeSize
    init(_ title: String, value: String) { self.title = title; self.value = value }
    var body: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 12))
        layout {
            Text(title).foregroundStyle(Color.primary)
            if !typeSize.isAccessibilitySize { Spacer(minLength: 8) }
            Text(value).foregroundStyle(Color.secondary)
        }.fixedSize(horizontal: false, vertical: true).accessibilityElement(children: .combine)
    }
}
private struct MirrorPrivacyDataRow: View {
    @ObservedObject var uploader: MirrorUploader
    var body: some View { SettingsDataRow("Recap in Claude", value: uploader.enabled ? "On" : "Off") }
}

private struct AccountBackupPrivacyDataRow: View {
    @ObservedObject var account: AccountCoordinator
    var body: some View { SettingsDataRow("Backup", value: account.ordinarySession == nil ? "Off" : "Recap, encrypted") }
}
