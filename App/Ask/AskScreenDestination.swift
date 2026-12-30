import SwiftUI

private struct AskScreenHandoffKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    /// Ask entry suppresses automatic remote refreshes. Explicit destination controls still work.
    var askScreenHandoff: Bool {
        get { self[AskScreenHandoffKey.self] }
        set { self[AskScreenHandoffKey.self] = newValue }
    }
}

extension AskScreenRoute {
    var settingsPage: SettingsPage? {
        switch self {
        case .account, .backup: .accountBackup
        case .passkeys: .passkeys
        case .devices: .devices
        case .recovery: .recoveryCode
        case .deleteAccount: .deleteAccount
        case .keys: .ai
        case .pendant: .pendant
        case .firmware: .firmware
        case .transcription: .transcription
        case .spending: .spending
        case .improve: .improve
        case .mirror: .recapInClaude
        case .imports: .imports
        case .notifications: .notifications
        case .reminders: .followUps
        default: nil
        }
    }
}

/// Uses the same Settings selection and recap/file presenters as manual navigation.
struct AskScreenDestination: View {
    let action: AskAction
    @ObservedObject var model: AskCoordinator
    var settings: ProviderSettings? = nil
    var account: AccountCoordinator? = .shared
    var imports: ImportsModel? = nil
    var deleteRecap: ((RecapConversation, [ForgetRange]?) async throws -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        Group {
            if action.kind == "reminder" || action.kind == "event" || AskScreenRoute.resolve(action) == .reminders {
                NavigationStack { AskPhoneHandoffScreen(action: action, phone: model.phoneActions) }
            } else if let route = AskScreenRoute.resolve(action) {
                if action.kind == "redo_recap", let id = Int64(action.target), let database = model.database {
                    AskRedoDestination(conversationID: id, database: database, settings: settings)
                } else if let page = route.settingsPage {
                    ProviderSettingsView(settings: settings, importModel: imports, initialPage: page, account: account)
                } else if route == .deleteRecap {
                    AskRecapDeletionDestination(conversationID: Int64(action.target) ?? -1, model: model, delete: deleteRecap)
                        .presentationDragIndicator(.visible)
                } else {
                    NavigationStack {
                        destination(route)
                            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close", systemImage: "xmark", role: .close) { dismiss() } } }
                    }
                }
            }
        }.environment(\.askScreenHandoff, true)
    }
    @ViewBuilder private func destination(_ route: AskScreenRoute) -> some View {
        switch route {
        case .share where action.target.hasPrefix("file:"):
            if let file = model.files.first(where: { $0.uid == String(action.target.dropFirst(5)) }) {
                ScrollView { AskFileCard(file: file, model: model).padding() }.background(Color.recapBackground).navigationTitle("Share File")
            } else { ContentUnavailableView("File unavailable", systemImage: "doc").background(Color.recapBackground) }
        case .share:
            AskActionResultView(conversationID: Int64(action.target) ?? -1, model: model)
        case .export, .diagnostics:
            TranscriptsView()
        case .calendar:
            AskPhoneHandoffScreen(action: action, phone: model.phoneActions)
        default:
            ContentUnavailableView(route.title, systemImage: "gearshape").background(Color.recapBackground)
        }
    }
}

/// Ask's Redo handoff is deliberately a one-recap Improve confirmation, never the library scope.
private struct AskRedoDestination: View {
    @StateObject private var spending: SpendingModel
    init(conversationID: Int64, database: RecapDatabase, settings: ProviderSettings?) {
        _spending = StateObject(wrappedValue: SpendingModel(settings: settings, defaults: settings?.defaults ?? .standard,
            database: { database }, improveScope: .conversation(conversationID), forceImprove: true))
    }
    var body: some View { ImproveView(model: spending) }
}

/// Editable handoff, not an Ask executor. Permission and save happen only from this screen's Save button.
struct AskPhoneHandoffScreen: View {
    let action: AskAction
    private let phone: any PhoneActionStore
    @State private var title: String
    @State private var start: Date
    @State private var end: Date
    @State private var hasDue: Bool
    @State private var list: String
    @State private var busy = false
    @State private var saved = false
    @State private var message: String?
    @Environment(\.dismiss) private var dismiss
    init(action: AskAction, phone: (any PhoneActionStore)? = nil) {
        self.action = action; self.phone = phone ?? EventKitPhoneActionStore()
        _title = State(initialValue: action.kind == "event" || action.kind == "reminder" ? action.title : "")
        _start = State(initialValue: AskActionStore.date(action.start) ?? .now)
        _end = State(initialValue: AskActionStore.date(action.end) ?? .now.addingTimeInterval(3600))
        _hasDue = State(initialValue: !action.start.isEmpty)
        _list = State(initialValue: action.kind == "reminder" ? action.target : "")
    }
    private var reminder: Bool { AskScreenRoute.resolve(action) == .reminders }
    var body: some View {
        Form { RecapRows {
            Section {
                TextField("Title", text: $title)
                if reminder {
                    TextField("List (empty uses default)", text: $list)
                    Toggle("Due date", isOn: $hasDue)
                    if hasDue { DatePicker("Due", selection: $start) }
                } else {
                    DatePicker("Start", selection: $start)
                    DatePicker("End", selection: $end)
                }
            }
            Section {
                Text("Nothing has been sent. Save requests access and adds this to \(reminder ? "Reminders" : "Calendar"). Closing this screen saves nothing. Saved items must be changed in that app.")
                if let message { Text(message) }
                Button(saved ? "Saved" : "Save to \(reminder ? "Reminders" : "Calendar")") {
                    guard !busy, !saved else { return }
                    busy = true
                    Task {
                        defer { busy = false }
                        do {
                            let allowed = try await (reminder ? phone.requestReminders() : phone.requestEvents())
                            guard allowed else { throw AskActionError.denied }
                            if reminder { try phone.addReminder(title: title, due: hasDue ? start : nil, listID: list) }
                            else { try phone.addEvent(title: title, start: start, end: end) }
                            saved = true
                        } catch { message = error.localizedDescription }
                    }
                }.disabled(busy || saved || title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || (!reminder && end <= start))
            }
        } }.recapGroupedList().navigationTitle(reminder ? "Reminders" : "Calendar")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close", systemImage: "xmark", role: .close) { dismiss() }.disabled(busy) } }
    }
}

/// RecapsList owns the existing whole-recording confirmation and selected-line deletion flow.
private struct AskRecapDeletionDestination: View {
    let conversationID: Int64
    @ObservedObject var model: AskCoordinator
    var delete: ((RecapConversation, [ForgetRange]?) async throws -> Void)?
    @State private var conversation: RecapConversation?
    @State private var loaded = false
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        Group {
            if let conversation {
                RecapsList(conversations: [conversation], updatedAt: nil, playback: TranscriptsModel.shared.playback, sample: false,
                    needsPairing: false, onDelete: { card, ranges in
                        if let delete { try await delete(card, ranges) }
                        else { try await TranscriptsModel.shared.deleteRecap(card, ranges: ranges) }
                        let updated = try? await model.actionConversation(conversationID)
                        guard !Task.isCancelled else { return }
                        self.conversation = updated
                    }, initialSelection: conversation.id, showsToday: false)
            } else if loaded { ContentUnavailableView("Conversation unavailable", systemImage: "waveform").background(Color.recapBackground) }
            else { ProgressView() }
        }.environment(\.askCoordinator, model)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close", systemImage: "xmark", role: .close) { dismiss() } } }
            .task {
                let card = try? await model.actionConversation(conversationID)
                guard !Task.isCancelled else { return }
                conversation = card; loaded = true
            }
    }
}
