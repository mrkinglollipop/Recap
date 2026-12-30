import SwiftUI

/// Saved agent connections for the routine editor (`AgentConnectionStore`: Keychain, this iPhone only).
enum RoutineAgentChoices {
    static var store: AgentConnectionStoring = AgentConnectionStore.standard
    static func connections() -> [AgentConnection] { (try? store.all()) ?? [] }
    static func connection(_ id: String) -> AgentConnection? {
        guard !id.isEmpty else { return nil }
        return connections().first { $0.id == id }
    }
    static func name(_ id: String) -> String? { connection(id)?.name }
    /// Only a read that worked and found nothing counts as missing (a locked Keychain is not).
    static func isMissing(_ id: String) -> Bool {
        guard let all = try? store.all() else { return false }
        return !all.contains { $0.id == id }
    }
}

/// The Send to Agent action's token: the agent's name, opening the action's own editor.
struct RuleAgentToken: View {
    @Binding var action: RuleAction
    @State private var editing = false
    // SwiftUI can recreate the sheet's content without dismissing its presentation.
    @State private var form = AgentConnectionFormState()
    var body: some View {
        Button { editing = true } label: {
            Text(action.token ?? "Choose").fontWeight(.semibold).foregroundStyle(Color.accentColor)
                .padding(.horizontal, 8).padding(.vertical, 3)
                .background(Color.accentColor.opacity(0.14), in: RoundedRectangle(cornerRadius: 7))
                .frame(minHeight: 44)
        }
        .buttonStyle(.borderless)
        .accessibilityLabel("Send to agent")
        .accessibilityValue(action.token ?? "Choose")
        .sheet(isPresented: $editing, onDismiss: { form = AgentConnectionFormState() }) {
            RoutineAgentSendEditor(send: Binding(get: { current }, set: { action = .sendToAgent($0) }), form: $form)
                .interactiveDismissDisabled(form.isOpen)
        }
    }
    private var current: AgentSend {
        if case .sendToAgent(let send) = action { return send }
        return AgentSend()
    }
}

/// Which agent, what goes, and the owner's instructions; the footer says plainly what leaves the iPhone.
struct RoutineAgentSendEditor: View {
    @Binding var send: AgentSend
    @Binding var form: AgentConnectionFormState
    @State private var connections = RoutineAgentChoices.connections()
    @State private var removing: AgentConnection?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            if form.isOpen {
                AgentConnectionForm(draft: $form.draft, back: closeForm, saved: finish)
            } else {
                agentList
            }
        }
    }

    private var agentList: some View {
        Form { RecapRows {
            Section {
                ForEach(connections) { connectionRow($0) }
                Button("Add Agent", systemImage: "plus") { openForm() }.frame(minHeight: 44)
            } header: { Text("Agent") } footer: {
                Text("The address and key stay in this iPhone’s Keychain. They are never synced or sent to Recap’s server.")
            }
            Section("Send") {
                Picker("Send", selection: $send.content) {
                    ForEach(AgentContent.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .pickerStyle(.inline).labelsHidden()
            }
            Section {
                TextField("Optional, like “Suggest reminders for my commitments”", text: $send.instructions, axis: .vertical)
                    .lineLimit(3...8)
            } header: { Text("Instructions") } footer: {
                Text(whatIsSent)
            }
        } }.recapGroupedList()
        .accessibilityIdentifier("agent.connections")
        .navigationTitle("Send to Agent").navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done", systemImage: "checkmark") { dismiss() } } }
        .confirmationDialog(removing.map { "Remove \($0.name)?" } ?? "", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                            titleVisibility: .visible) {
            Button("Remove Agent", role: .destructive) {
                if let removing { try? RoutineAgentChoices.store.delete(id: removing.id) }
                if send.connection == removing?.id { send.connection = "" }
                connections = RoutineAgentChoices.connections()
                removing = nil
            }
        } message: {
            Text("Its address and key are deleted from this iPhone. Routines that send to it stop until you choose another.")
        }
    }

    private func connectionRow(_ connection: AgentConnection) -> some View {
        HStack(spacing: 8) {
            Button { send.connection = connection.id } label: {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(connection.name).foregroundStyle(.primary)
                        Text("\(connection.kind.title) · \(connection.host)").font(.subheadline).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    if send.connection == connection.id {
                        Image(systemName: "checkmark").fontWeight(.semibold).foregroundStyle(Color.accentColor)
                            .accessibilityHidden(true)
                    }
                }
                .frame(minHeight: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(send.connection == connection.id ? .isSelected : [])

            Button { openForm(connection) } label: {
                Image(systemName: "pencil").frame(minWidth: 44, minHeight: 44)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Edit \(connection.name)")
        }
        .swipeActions {
            Button("Remove", role: .destructive) { removing = connection }
            Button("Edit", systemImage: "pencil") { openForm(connection) }
        }
    }

    private func openForm(_ connection: AgentConnection? = nil) {
        form = AgentConnectionFormState(isOpen: true, draft: AgentConnectionDraft(connection: connection))
    }

    private func closeForm() {
        form = AgentConnectionFormState()
    }

    private func finish(_ saved: AgentConnection) {
        // The store already confirmed this write. Use the result rather than depending on a second Keychain read.
        connections.removeAll { $0.id == saved.id }
        connections.append(saved)
        connections.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        if form.draft.id == nil { send.connection = saved.id }
        closeForm()
    }

    private var whatIsSent: String {
        let to = connections.first { $0.id == send.connection }.map { "to \($0.host)" } ?? "to the agent"
        return "Each new recap this step matches is sent once \(to): \(send.content.phrase), your instructions, and its ID so the agent "
            + "can read more through the Recap connector. Never the transcript, audio or private conversations, and never earlier recaps."
    }
}

/// The form route and unsaved credential live only as long as the token's sheet presentation.
struct AgentConnectionFormState {
    var isOpen = false
    var draft = AgentConnectionDraft()
}

/// The unsaved form is kept in memory only. Editing never reads the saved key into the draft.
struct AgentConnectionDraft {
    private let original: AgentConnection?
    var id: String? { original?.id }
    var kind: AgentKind
    var name: String
    var url: String
    var key = ""

    init(connection: AgentConnection? = nil) {
        original = connection
        let kind = connection?.kind ?? .claude
        self.kind = kind
        name = connection?.name ?? kind.title
        url = connection?.url ?? ""
    }

    var canSave: Bool {
        !name.trimmingCharacters(in: .whitespaces).isEmpty && !url.isEmpty && (keepsSavedKey || !key.isEmpty)
    }

    var keyHint: String {
        guard original != nil else { return kind.setupHint }
        guard validURL != nil else { return "Enter a valid HTTPS address." }
        if keepsSavedKey { return "Leave the \(kind.keyTitle.lowercased()) blank to keep the saved one." }
        return "Enter a new \(kind.keyTitle.lowercased()) for this address or kind."
    }

    private var validURL: URL? { AgentConnection.validURL(url) }

    private var keepsSavedKey: Bool {
        guard let original, let validURL else { return false }
        return original.canReuseKey(kind: kind, url: validURL)
    }

    func save(to store: AgentConnectionStoring) throws -> AgentConnection {
        try store.save(id: id, name: name, kind: kind, url: url, key: key)
    }
}

/// Adds or edits an agent: what kind it is, a name, its HTTPS address and an optional key replacement when editing.
struct AgentConnectionForm: View {
    @Binding var draft: AgentConnectionDraft
    let back: () -> Void
    let saved: (AgentConnection) -> Void
    @State private var problem: String?

    var body: some View {
        Form { RecapRows {
            Section {
                Picker("Kind", selection: kind) {
                    ForEach(AgentKind.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                TextField("Name", text: $draft.name)
            }
            Section {
                TextField(draft.kind.urlPrompt, text: $draft.url)
                    .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                SecureField(draft.kind.keyTitle, text: $draft.key)
                    // This is an API credential, not a login the Passwords app should offer to save.
                    .textContentType(.oneTimeCode).textInputAutocapitalization(.never).autocorrectionDisabled().privacySensitive()
            } header: { Text("Address and \(draft.kind.keyTitle)") } footer: {
                Text(problem ?? draft.keyHint)
                    .foregroundStyle(problem == nil ? Color.secondary : Color.red)
            }
        } }.recapGroupedList()
        .navigationTitle(draft.id == nil ? "Add Agent" : "Edit Agent").navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button("Back", systemImage: "chevron.backward", action: back)
                    .labelStyle(.iconOnly)
                    .accessibilityIdentifier("BackButton")
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Save", systemImage: "checkmark", action: save).disabled(!draft.canSave)
                    .accessibilityIdentifier("agent.connection.save")
            }
        }
    }

    private var kind: Binding<AgentKind> {
        Binding(get: { draft.kind }, set: { new in
            if draft.name.isEmpty || draft.name == draft.kind.title { draft.name = new.title }
            draft.kind = new
        })
    }

    private func save() {
        do {
            saved(try draft.save(to: RoutineAgentChoices.store))
        } catch {
            problem = (error as? LocalizedError)?.errorDescription ?? "Couldn’t save the agent."
        }
    }
}
