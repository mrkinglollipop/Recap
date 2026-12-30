import SwiftUI

extension ClaudeAccountStatus {
    var color: Color {
        switch self {
        case .working: return .green
        case .outOfCredit: return .orange
        case .keyRejected: return .red
        case .unknown: return .gray
        }
    }
}

/// One account in AI › Accounts › Manage Accounts (formerly the Claude and OpenAI Accounts screens): the order is the
/// failover order; the first account that works is In Use.
struct ClaudeAccountRow: View {
    let account: ClaudeAccount
    let inUse: Bool
    let checking: Bool
    @Environment(\.dynamicTypeSize) private var type
    var body: some View {
        let layout = type.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2)) : AnyLayout(HStackLayout())
        layout {
            VStack(alignment: .leading, spacing: 2) {
                Text(account.name).foregroundStyle(.primary)
                ClaudeStatusLabel(status: account.status, checking: checking).font(.subheadline)
            }
            if !type.isAccessibilitySize { Spacer(minLength: 8) }
            if inUse { Text("In Use").foregroundStyle(.secondary) }
        }
        .accessibilityElement(children: .combine)
    }
}

struct ClaudeStatusLabel: View {
    let status: ClaudeAccountStatus
    let checking: Bool
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            if checking {
                ProgressView().controlSize(.mini)
                Text("Checking…")
            } else {
                Circle().fill(status.color).frame(width: 8, height: 8).accessibilityHidden(true)
                Text(status.title)
            }
        }.foregroundStyle(.secondary)
    }
}

/// One account (mock 5d). The key is never shown in full after saving.
struct ClaudeAccountScreen: View {
    @ObservedObject var model: ClaudeSettings
    let id: String
    @State private var name = ""
    @State private var replacing = false
    @State private var confirmingDelete = false
    @Environment(\.dismiss) private var dismiss
    private var account: ClaudeAccount? { model.accounts.first { $0.id == id } }
    var body: some View {
        List { RecapRows {
            Section {
                AIFieldRow("Name") {
                    TextField("Name", text: $name)
                        .multilineTextAlignment(.trailing).foregroundStyle(.secondary)
                        .textInputAutocapitalization(.words).submitLabel(.done)
                        .onSubmit { model.rename(id, to: name) }
                }
                LabeledContent("API Key", value: model.keyHints[id] ?? "Saved")
            }
            Section {
                LabeledContent("Status") { ClaudeStatusLabel(status: account?.status ?? .unknown, checking: model.checking.contains(id)) }
                LabeledContent("Spent This Month", value: SpendOverview.dollars(model.monthSpend[id] ?? 0))
            } footer: {
                if let message = model.checkMessages[id] { Text(message) }
            }
            Section {
                Button("Check Again") { Task { await model.check(id) } }.disabled(model.checking.contains(id))
                Button("Replace Key") { replacing = true }
            }
            Section {
                Button("Delete Account", role: .destructive) { confirmingDelete = true }
            } footer: { Text("Removes the key from this iPhone.") }
        } }.recapGroupedList()
        .listStyle(.insetGrouped)
        .navigationTitle(account?.name ?? model.accountNoun)
        .scrollDismissesKeyboard(.interactively)
        .toolbar { ToolbarItemGroup(placement: .keyboard) { Spacer(); Button("Done", systemImage: "keyboard.chevron.compact.down") { AIKeyboard.hide() } } }
        .onAppear { name = account?.name ?? ""; model.refresh(); model.loadKeyHints() }
        .onChange(of: name) { _, value in model.rename(id, to: value) }
        .confirmationDialog("Delete \(account?.name ?? "this account")?", isPresented: $confirmingDelete, titleVisibility: .visible) {
            Button("Delete Account", role: .destructive) { model.delete(id); dismiss() }
        } message: { Text("Removes the key from this iPhone.") }
        .hostedSheet(isPresented: $replacing) { ClaudeKeySheet(model: model, mode: .replace(id)) }
    }
}

/// Add Claude Account (mock 5e), also used for Replace Key. Recap checks the key before saving it;
/// nothing is saved when Anthropic refuses it, and the key stays in the field to fix.
struct ClaudeKeySheet: View {
    enum Mode: Equatable { case add, replace(String) }
    @ObservedObject var model: ClaudeSettings
    let mode: Mode
    @State private var name = ""
    @State private var key = ""
    @State private var checking = false
    @State private var saveTask: Task<Void, Never>?
    @State private var problem: String?
    @Environment(\.dismiss) private var dismiss
    init(model: ClaudeSettings, mode: Mode, name: String = "", key: String = "", checking: Bool = false, problem: String? = nil) {
        self.model = model; self.mode = mode
        _name = State(initialValue: name); _key = State(initialValue: key)
        _checking = State(initialValue: checking); _problem = State(initialValue: problem)
    }
    private var ready: Bool {
        !checking && !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && (mode != .add || !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }
    var body: some View {
        NavigationStack {
            List { RecapRows {
                Section {
                    if mode == .add {
                        AIFieldRow("Name") {
                            TextField("Personal", text: $name).textInputAutocapitalization(.words).disabled(checking)
                        }
                    }
                    AIFieldRow("API Key") {
                        SecureField(model.keyPlaceholder, text: $key)
                            .textContentType(.oneTimeCode).textInputAutocapitalization(.never).autocorrectionDisabled().privacySensitive()
                            .accessibilityLabel("\(model.company) API key").disabled(checking)
                            .onSubmit { if ready { save() } }
                    }
                } footer: {
                    if let problem {
                        Label(problem, systemImage: "exclamationmark.circle").foregroundStyle(.red)
                            .accessibilityIdentifier("claude-key-result")
                    } else { Text("Kept in the Keychain on this iPhone.") }
                }
                Section {
                    if checking {
                        HStack(spacing: 10) { ProgressView(); Text("Checking key…").foregroundStyle(.secondary) }
                    } else {
                        Link(model.consoleTitle, destination: model.consoleURL)
                    }
                }
            } }.recapGroupedList()
            .listStyle(.insetGrouped)
            .navigationTitle(mode == .add ? "Add \(model.accountNoun)" : "Replace Key")
            .navigationBarTitleDisplayMode(.inline)
            .scrollDismissesKeyboard(.interactively)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel", systemImage: "xmark", role: .cancel) { saveTask?.cancel(); dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", systemImage: "checkmark", role: .confirm) { save() }.disabled(!ready)
                }
                ToolbarItemGroup(placement: .keyboard) { Spacer(); Button("Done", systemImage: "keyboard.chevron.compact.down") { AIKeyboard.hide() } }
            }
        }
        .interactiveDismissDisabled(checking)
        .onDisappear { saveTask?.cancel(); key = "" }
    }
    private func save() {
        guard ready else { return }
        checking = true; problem = nil
        saveTask = Task {
            let result: String?
            switch mode {
            case .add: result = await model.addAccount(name: name, key: key)
            case .replace(let id): result = await model.replaceKey(id, key: key)
            }
            guard !Task.isCancelled else { return }
            checking = false; saveTask = nil
            if let result { problem = result } else { key = ""; dismiss() }
        }
    }
}

/// Today's Claude activity: requests by kind and account, then switches, failures and key checks; then the kept
/// events from earlier days, so last night's failover or refused key is still there in the morning.
struct ClaudeActivityScreen: View {
    @ObservedObject var model: ClaudeSettings
    var body: some View {
        List { RecapRows {
            if model.todayUsage.isEmpty && model.todayActivity.isEmpty {
                Text("No \(model.vendorName) activity today.").foregroundStyle(.secondary)
            }
            if !model.todayUsage.isEmpty {
                Section("Today") {
                    ForEach(Array(model.todayUsage.enumerated()), id: \.offset) { _, item in
                        LabeledContent {
                            Text(item.count, format: .number)
                        } label: {
                            Text(item.kind)
                            if model.accounts.count > 1, let account = item.account { Text(model.name(account)) }
                        }
                    }
                }
            }
            if !model.todayActivity.isEmpty {
                Section("Events") {
                    ForEach(Array(model.todayActivity.enumerated()), id: \.offset) { _, item in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.text)
                            Text(item.date, style: .time).font(.subheadline).foregroundStyle(.secondary)
                        }.accessibilityElement(children: .combine)
                    }
                }
            }
            ForEach(Array(model.earlierActivity.enumerated()), id: \.offset) { index, day in
                Section {
                    ForEach(Array(day.items.enumerated()), id: \.offset) { _, item in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.text)
                            Text(item.date, style: .time).font(.subheadline).foregroundStyle(.secondary)
                        }.accessibilityElement(children: .combine)
                    }
                } header: {
                    VStack(alignment: .leading, spacing: 2) {
                        if index == 0 { Text("Earlier").font(.headline).foregroundStyle(.primary) }
                        Text(day.day, format: .dateTime.weekday(.wide).month(.abbreviated).day())
                    }.textCase(nil)
                }
            }
        } }.recapGroupedList()
        .listStyle(.insetGrouped)
        .navigationTitle("Recent Activity")
        .onAppear { model.refresh() }
    }
}
