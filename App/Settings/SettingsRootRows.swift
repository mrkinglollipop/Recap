import SwiftUI
import GRDB

/// A root row's glyph: an SF Symbol the app already uses for that row, or Recap's own AI mark.
enum SettingsGlyph: Equatable {
    case symbol(String)
    case aiMark
}

/// Decision 1 (a): one neutral tile, the glyph in the label colour. Colour on the root then means something:
/// red for recording, green for working, orange for attention.
struct SettingsTile: View {
    let glyph: SettingsGlyph
    var body: some View {
        Group {
            switch glyph {
            case .symbol(let name): Image(systemName: name).font(.system(size: 16, weight: .medium))
            case .aiMark: RecapAIMark(size: 19)
            }
        }
        .foregroundStyle(.primary)
        .frame(width: 30, height: 30)
        .background(Color(uiColor: .tertiarySystemFill), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .accessibilityHidden(true)
    }
}

/// Every first-level root link: one accessibility shape (label = the row's title, value = its live state), so VoiceOver
/// reads "Transcription, On iPhone, Add an OpenRouter key to use Cloud". The root sets each row's selection background
/// (`settingsRowBackground`) on the row's outermost view, outside any TimelineView.
struct SettingsRootLink<Label: View>: View {
    let page: SettingsPage
    let title: String
    let value: String?
    let selected: Bool
    let label: () -> Label
    init(page: SettingsPage, title: String, value: String?, selected: Bool, @ViewBuilder label: @escaping () -> Label) {
        self.page = page; self.title = title; self.value = value; self.selected = selected; self.label = label
    }
    var body: some View {
        NavigationLink(value: page, label: label)
            .foregroundStyle(.primary)
            .accessibilityLabel(title)
            .accessibilityValue(value ?? "")
            .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

extension View {
    /// The wide layout's selected-row look, unchanged from the earlier root.
    func settingsRowBackground(selected: Bool) -> some View {
        listRowBackground(selected ? Color(uiColor: .systemGray5) : Color(uiColor: .recapGroupedCard))
    }
}

extension SettingsTone {
    var color: Color {
        switch self {
        case .attention: return .orange
        case .good, .normal: return .secondary
        }
    }
}

/// A tile, the title and the live value; the value moves under the title when it does not fit or at accessibility sizes.
struct SettingsSummaryRow: View {
    let title: String
    let glyph: SettingsGlyph
    var value: String? = nil
    var tone: SettingsTone = .normal
    /// 0...1 of a limit, drawn as a small meter before the value (Spending).
    var meter: Double? = nil
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        HStack(spacing: 12) {
            SettingsTile(glyph: glyph)
            if typeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 4) {
                    Text(title)
                    valueView
                }.fixedSize(horizontal: false, vertical: true)
            } else {
                // Every row keeps its value trailing on one line (the system's value cell); only accessibility sizes
                // stack it under the title. In the narrow unfolded sidebar "Transcription  On iPhone" fell a few points
                // short and moved under its label while its neighbours stayed on the right: the value now shrinks a
                // little first, and the title keeps priority.
                HStack(spacing: 8) {
                    Text(title).lineLimit(1).layoutPriority(1)
                    Spacer(minLength: 0)
                    valueView.lineLimit(1).minimumScaleFactor(0.8)
                }
            }
        }
    }
    @ViewBuilder private var valueView: some View {
        if value != nil || meter != nil {
            HStack(spacing: 8) {
                if let meter { SettingsMeter(fraction: meter, attention: tone == .attention) }
                if let value {
                    Text(value).foregroundStyle(tone.color).monospacedDigit()
                        .contentTransition(reduceMotion ? .identity : .numericText())
                        .animation(reduceMotion ? nil : .default, value: value)
                }
            }
        }
    }
}

/// The 32 pt capsule meter on the Spending row. Orange from 80% of the limit, as on Spending itself.
struct SettingsMeter: View {
    let fraction: Double
    var attention = false
    var body: some View {
        Capsule().fill(Color(uiColor: .tertiarySystemFill))
            .overlay(alignment: .leading) {
                Capsule().fill(attention ? Color.orange : Color.secondary)
                    .frame(width: 32 * min(1, max(0.08, fraction)))
            }
            .frame(width: 32, height: 6)
            .accessibilityHidden(true)
    }
}

// MARK: - Account card

/// Root › Account card: the profile name, and the backup state as its second line (proposal row 0).
struct SettingsAccountCard: View {
    @ObservedObject var account: AccountCoordinator
    var selected: Bool
    var body: some View {
        if account.session != nil, let archive = account.archive {
            SettingsAccountCardLive(account: account, archive: archive, selected: selected)
        } else {
            SettingsAccountCardBody(account: account, backup: nil, selected: selected)
        }
    }
}

private struct SettingsAccountCardLive: View {
    @ObservedObject var account: AccountCoordinator
    @ObservedObject var archive: ArchiveRuntime
    var selected: Bool
    var body: some View {
        SettingsAccountCardBody(account: account, backup: SettingsAccountStatus.Backup(status: archive.status,
            lastSnapshot: archive.lastSnapshot, backingUp: archive.backingUp, recodeNeeded: archive.recodeNeeded), selected: selected)
    }
}

private struct SettingsAccountCardBody: View {
    @ObservedObject var account: AccountCoordinator
    let backup: SettingsAccountStatus.Backup?
    var selected: Bool
    @State private var setup = false
    @State private var name: String?
    var body: some View {
        // A minute is enough for "today at 9:41" to become "yesterday at 9:41" after midnight.
        TimelineView(.periodic(from: .now, by: 60)) { context in
            let now = context.date
            let status = SettingsAccountStatus.make(signedIn: account.session != nil, step: account.step, backup: backup,
                                                    now: Int64(now.timeIntervalSince1970 * 1000))
            let line = account.isHostedAccount && account.step == .ready ? "Signed In" : status.text(now: now)
            let accountTitle = account.isHostedAccount ? "Account" : "Account & Backup"
            let detail = account.isHostedAccount ? nil : status.detail
            Group {
                if account.session != nil {
                    SettingsRootLink(page: .accountBackup, title: title + ", " + accountTitle,
                                     value: [line, detail].compactMap { $0 }.joined(separator: ". "), selected: selected) {
                        cardLabel(line: line, status: status)
                    }.accessibilityIdentifier("settings.account")
                } else {
                    Button { setup = true } label: { cardLabel(line: line, status: status) }
                        .foregroundStyle(.primary)
                        .accessibilityLabel("Sign In, " + accountTitle)
                        .accessibilityValue(line)
                        .accessibilityIdentifier("settings.account")
                }
            }
        }
        .onAppear { reload() }
        .onChange(of: account.session) { _, _ in reload() }
        .sheet(isPresented: $setup, onDismiss: { account.reloadStep(); reload() }) {
            NavigationStack {
                RecoveryLockGate(account: account) { AccountSetupView(account: account) }
                    .modifier(SettingsKeyboardDismissal())
                    .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close", systemImage: "xmark", role: .close) { setup = false } } }
            }
        }
    }
    private var title: String { account.session == nil ? "Sign In" : name ?? "Your Account" }
    private func cardLabel(line: String, status: SettingsAccountStatus) -> some View {
        HStack(spacing: 14) {
            Group {
                if account.session != nil, let name { Text(String(name.prefix(1)).uppercased()) }
                else { Image(systemName: "person.fill") }
            }
            .font(.system(size: 24, weight: .semibold)).foregroundStyle(.white)
            .frame(width: 56, height: 56)
            .background(LinearGradient(colors: [Color(uiColor: .systemGray2), Color(uiColor: .systemGray)], startPoint: .top, endPoint: .bottom),
                        in: Circle())
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.title3.weight(.semibold))
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Image(systemName: Self.shield(status.tone)).foregroundStyle(status.tone == .good ? Color.green : status.tone.color)
                        .accessibilityHidden(true)
                    Text(line).foregroundStyle(status.tone.color)
                }.font(.subheadline)
            }.fixedSize(horizontal: false, vertical: true)
        }.padding(.vertical, 4)
    }
    private static func shield(_ tone: SettingsTone) -> String {
        switch tone {
        case .good: return "checkmark.shield"
        case .attention: return "exclamationmark.shield"
        case .normal: return "shield"
        }
    }
    private func reload() {
        guard let session = account.session, let storage = try? RecapStorage.shared.get() else { name = nil; return }
        let saved = try? storage.database.queue.read {
            try String.fetchOne($0, sql: "SELECT display_name FROM profile WHERE id=1 AND account_id=?", arguments: [session.accountID])
        }
        name = SettingsRootValues.accountName(saved)
    }
}

// MARK: - Pendant device row

/// Root › Pendant: decision 4 (a), the app's animated pendant with its live state, last sync and battery.
struct SettingsPendantRow: View {
    var selected: Bool
    var body: some View {
        if let session = CaptureRuntime.shared.session {
            SettingsLivePendantRow(session: session, selected: selected)
        } else {
            SettingsPendantRowContent(summary: .unavailable, icon: .live(state: "", connected: false), now: Date(), selected: selected)
        }
    }
}

private struct SettingsLivePendantRow: View {
    @ObservedObject var session: CaptureSession
    @ObservedObject private var updater = FirmwareRuntime.shared
    var selected: Bool
    var body: some View {
        // The same refresh as the Pendant sheet: a minute for relative times, plus pause and rule boundaries.
        TimelineView(.periodic(from: .now, by: PendantRefreshDates.idleCadence)) { _ in
            TimelineView(.explicit(PendantRefreshDates.sheet(session: session, now: Date()))) { context in
                let _ = session.pauseRevision
                let model = PendantStatusModel(session: session, at: context.date, firmwareState: updater.state)
                SettingsPendantRowContent(summary: .make(model, lastSync: session.lastSync), icon: model.iconState,
                                          now: context.date, selected: selected)
            }
        }
    }
}

private struct SettingsPendantRowContent: View {
    let summary: SettingsPendantSummary
    let icon: PendantIconState
    let now: Date
    var selected: Bool
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        SettingsRootLink(page: .pendant, title: "Pendant", value: accessibilityValue, selected: selected) {
            let layout = typeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
                : AnyLayout(HStackLayout(alignment: .center, spacing: 12))
            layout {
                PendantIcon(state: icon).frame(width: 44, height: 44).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Omi Pendant").font(.body.weight(.semibold))
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        if summary.showsRecordingDot {
                            Circle().fill(Color.red).frame(width: 8, height: 8).accessibilityHidden(true)
                        }
                        Text(summary.text(now: now)).foregroundStyle(summary.tone.color)
                    }.font(.subheadline)
                    if summary.updateAvailable {
                        Text("Update Available").font(.caption).foregroundStyle(.orange)
                            .padding(.horizontal, 8).padding(.vertical, 3)
                            .background(.orange.opacity(0.12), in: Capsule())
                    }
                }.fixedSize(horizontal: false, vertical: true)
                if !typeSize.isAccessibilitySize { Spacer(minLength: 8) }
                if let battery = summary.battery {
                    HStack(spacing: 4) {
                        Image(systemName: Self.batterySymbol(battery, charging: summary.charging)).accessibilityHidden(true)
                        Text(verbatim: "\(battery)%").monospacedDigit()
                            .contentTransition(reduceMotion ? .identity : .numericText())
                            .animation(reduceMotion ? nil : .default, value: battery)
                    }.font(.subheadline).foregroundStyle(.secondary)
                }
            }.padding(.vertical, 2)
        }
    }
    private var accessibilityValue: String {
        var parts = [summary.text(now: now)]
        if let battery = summary.battery { parts.append("battery \(battery) percent" + (summary.charging ? ", charging" : "")) }
        if summary.updateAvailable { parts.append("update available") }
        return parts.joined(separator: ", ")
    }
    static func batterySymbol(_ level: UInt8, charging: Bool) -> String {
        if charging { return "battery.100.bolt" }
        switch level {
        case ..<13: return "battery.0"
        case ..<38: return "battery.25"
        case ..<63: return "battery.50"
        case ..<88: return "battery.75"
        default: return "battery.100"
        }
    }
}

// MARK: - Rows that observe their own source

struct SettingsRecapInClaudeRow: View {
    @ObservedObject var uploader: MirrorUploader
    var selected: Bool
    var body: some View {
        let value = uploader.enabled ? "On" : "Off"
        SettingsRootLink(page: .recapInClaude, title: "Recap in Claude", value: value, selected: selected) {
            SettingsSummaryRow(title: "Recap in Claude", glyph: .symbol("link"), value: value)
        }
    }
}

struct SettingsFamilyRow: View {
    @ObservedObject var model: RecapSharingModel
    var selected: Bool
    var body: some View {
        let value = SettingsRootValues.familyText(members: model.members.count, loaded: model.loaded)
        SettingsRootLink(page: .family, title: "Family", value: value, selected: selected) {
            SettingsSummaryRow(title: "Family", glyph: .symbol("person.2"), value: value)
        }
    }
}

struct SettingsNotificationsRow: View {
    @ObservedObject var eveningRecap: EveningRecap
    var selected: Bool
    var body: some View {
        let value = eveningRecap.isOn ? "Evening Recap" : "Off"
        SettingsRootLink(page: .notifications, title: "Notifications", value: value, selected: selected) {
            SettingsSummaryRow(title: "Notifications", glyph: .symbol("bell"), value: value)
        }
    }
}

struct SettingsTemplatesRow: View {
    @ObservedObject var model: RecapTemplatesModel
    var selected: Bool
    var body: some View {
        let value = SettingsRootValues.templatesText(custom: SettingsRootValues.customTemplates(model.templates))
        SettingsRootLink(page: .templates, title: "Templates", value: value, selected: selected) {
            SettingsSummaryRow(title: "Templates", glyph: .symbol("text.badge.checkmark"), value: value)
        }
    }
}

// MARK: - Search

/// What the root's search matches: each root row's title and the words for what lives behind it. Results open the
/// row's page; finding a control inside a page needs an index of every screen (part 2).
struct SettingsSearchEntry: Identifiable {
    let page: SettingsPage
    let title: String
    let glyph: SettingsGlyph
    /// The group the row sits in, shown as the result's path.
    let group: String
    let keywords: [String]
    var id: SettingsPage { page }

    func matches(_ query: String) -> Bool {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return false }
        return title.localizedCaseInsensitiveContains(query) || keywords.contains { $0.localizedCaseInsensitiveContains(query) }
    }

    static func all(family: Bool, hosted: Bool = false, hostedOnly: Bool = false) -> [SettingsSearchEntry] {
        var entries: [SettingsSearchEntry] = [
            .init(page: .accountBackup, title: "Account & Backup", glyph: .symbol("person.crop.circle"), group: "Account",
                  keywords: ["backup", "back up", "recovery code", "passkeys", "signed-in iPhones", "sign out", "delete account", "cellular", "restore",
                             "your name", "name", "profile"]),
            .init(page: .pendant, title: "Pendant", glyph: .symbol("circle.circle"), group: "Device",
                  keywords: ["Omi", "battery", "light", "LED", "firmware", "button", "tap", "double tap", "microphone", "gain", "pair", "forget",
                             "last audio", "sound", "battery saver", "record to pendant first"]),
            .init(page: .recordingRules, title: "Routines", glyph: .symbol("square.2.layers.3d"), group: "Recording",
                  keywords: ["routines", "rules", "automation", "shortcuts", "calendar", "place", "pause", "schedule", "meeting", "history", "delete all"]),
            .init(page: .transcription, title: "Transcription", glyph: .symbol("waveform"), group: "Recording",
                  keywords: ["speech", "cloud", "on iPhone", "Parakeet", "Apple", "skip silence", "names"]),
            // Search only: Imports has no root row (it moved to Home's menu), but searching Settings still finds it.
            .init(page: .imports, title: "Import Recording or Transcript", glyph: .symbol("square.and.arrow.down"), group: "Recording",
                  keywords: ["import", "imports", "file", "audio file", "recording", "transcript"]),
            .init(page: .sources, title: "Sources", glyph: .symbol("tray.2"), group: "Recording",
                  keywords: ["calendar", "contacts", "photos", "let AI see photos", "places", "your places", "remember places",
                             "location", "map", "forget all places", "motion", "conversation ends", "health", "sleep", "permission"]),
            .init(page: .ai, title: "AI", glyph: .aiMark, group: "Recaps",
                  keywords: ["model", "Opus", "Sonnet", "Claude", "ChatGPT", "OpenAI", "effort", "accounts", "key", "OpenRouter", "improve", "redo",
                             "add account", "switch automatically", "recent activity", "Claude activity", "questions", "half-price",
                             "catch-up", "cheaper route", "warn me below", "credit left", "other uses", "people", "related links",
                             "day summary", "week summary", "topic summaries", "Fable"]),
            .init(page: .templates, title: "Templates", glyph: .symbol("text.badge.checkmark"), group: "Recaps",
                  keywords: ["outline", "format", "nightly recap"]),
            .init(page: .spending, title: "Spending", glyph: .symbol("dollarsign"), group: "Recaps",
                  keywords: ["cost", "money", "limit", "budget", "credit", "price"]),
            .init(page: .recapInClaude, title: "Recap in Claude", glyph: .symbol("link"), group: "Sharing",
                  keywords: ["connector", "share audio", "upload", "changes from Claude"]),
            .init(page: .followUps, title: "Reminders", glyph: .symbol("checklist"), group: "Sharing",
                  keywords: ["reminders", "tasks", "list", "follow-ups", "follow ups", "commitments"]),
            .init(page: .notifications, title: "Notifications", glyph: .symbol("bell"), group: "Sharing",
                  keywords: ["evening recap", "alerts"]),
            .init(page: .privacy, title: "Privacy & Data", glyph: .symbol("hand.raised"), group: "Privacy & Data",
                  keywords: ["on-device only", "data", "where your data goes", "privacy", "share a copy", "export", "support"]),
            .init(page: .about, title: "About", glyph: .symbol("info.circle"), group: "About",
                  keywords: ["version", "diagnostics", "capture", "microphone", "smoothness"])
        ]
        if hostedOnly {
            entries.removeAll { $0.page == .recapInClaude }
            entries[0] = .init(page: .accountBackup, title: "Account", glyph: .symbol("person.crop.circle"), group: "Account",
                               keywords: ["sign out", "name", "profile"])
        }
        if family, !hostedOnly, let index = entries.firstIndex(where: { $0.page == .recapInClaude }) {
            entries.insert(.init(page: .family, title: "Family", glyph: .symbol("person.2"), group: "Sharing",
                                 keywords: ["share", "invite", "join", "your name"]), at: index + 1)
        }
        if hosted {
            entries.insert(.init(page: .hostedUsage, title: "Recap Cloud", glyph: .symbol("cloud"), group: "Account",
                                 keywords: ["monthly usage", "free test", "allowance"]), at: 1)
        }
        return entries
    }
}
