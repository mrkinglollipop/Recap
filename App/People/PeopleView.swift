import SwiftUI

/// The People tab (PT1a, mocks pt01 and pt04): the list, Add, Select then Merge or Delete, and swipe to Delete.
/// PRF1: pets get their own section under People, found by the same search.
struct PeopleView: View {
    @ObservedObject var model: PeopleTopicsModel
    @ObservedObject var ask: AskCoordinator
    @State private var showingVoices = false
    @StateObject private var voices: UnknownVoicesModel
    @State private var search = ""
    @State private var selecting = false
    @State private var selected: Set<Int64> = []
    @State private var adding = false
    @State private var newEnrollment: NewEnrollment?
    @State private var pendingEnrollment: NewEnrollment?
    private struct NewEnrollment: Identifiable { let id: Int64; let name: String }
    @State private var merging: [MergeSheet.Option]?
    @State private var deleting: [PeopleTopicsStore.PersonRow]?
    /// Read outside the split view: regular means the list is the unfolded sidebar, not the full-width page.
    @Environment(\.horizontalSizeClass) private var sizeClass

    private var shown: [PeopleTopicsStore.PersonRow] {
        model.people.filter { search.isEmpty || $0.name.localizedCaseInsensitiveContains(search) || $0.aliases.contains { $0.localizedCaseInsensitiveContains(search) } }
    }
    @State private var detailID: Int64?
    /// A person's page fills the detail column (not Unknown voices or the empty "Select a Person").
    private var personOpen: Bool { detailID.map { $0 != Self.unknownVoicesRow } ?? false }
    /// The Unknown voices row's selection tag: no person has this id.
    static let unknownVoicesRow: Int64 = -1
    @State private var compactColumn: NavigationSplitViewColumn = .sidebar

    init(model: PeopleTopicsModel, ask: AskCoordinator, initialSelection: Int64? = nil) {
        self.model = model; self.ask = ask
        let voices = UnknownVoicesModel(store: ask.database.map { SpeakerStore(database: $0) })
        voices.onChange = { model.reload() }
        _voices = StateObject(wrappedValue: voices)
        _detailID = State(initialValue: initialSelection)
        _compactColumn = State(initialValue: initialSelection == nil ? .sidebar : .detail)
    }
    @ObservedObject private var opening = SiriOpening.shared
    @ObservedObject private var tabReselect = PeopleTabReselect.shared
    /// Re-tapping the People tab pops whatever is open (Unknown voices, a person, Select) back to the People list.
    private func popToRoot() {
        showingVoices = false
        selecting = false; selected = []
        detailID = nil; compactColumn = .sidebar
        model.reload()
    }
    private func openLink() {
        if case .screen(let screen) = opening.destination {
            switch screen {
            case .people: popToRoot()
            case .unknownVoices: popToRoot(); showingVoices = true
            default: return
            }
            opening.consumed()
            return
        }
        guard case .person(let id) = opening.destination else { return }
        model.reload()
        // Unknown Voices replaces the people page while it shows, so close it or the person would open behind it.
        showingVoices = false
        detailID = id
        compactColumn = .detail
        opening.consumed()
    }
    var body: some View {
        // Request handling lives here, not on peoplePage: that page is gone while Unknown Voices shows.
        content.onChange(of: tabReselect.request) { _, _ in popToRoot() }
            .task(id: opening.request) { openLink() }
            .onChange(of: opening.request) { _, _ in openLink() }
    }
    @ViewBuilder private var content: some View {
        if showingVoices {
            UnknownVoicesPage(model: voices,
                              playback: TranscriptsModel.shared.playback, onClose: { showingVoices = false; model.reload() }, closeLabel: "People")
        } else {
            peoplePage
                .modifier(FixToastHost(toasts: voices.toasts, bottomPadding: 72))
                .editToast(model, bottomPadding: 72, enabled: !personOpen)
        }
    }
    private var peoplePage: some View {
        ToggleOnlySplitView(preferredCompactColumn: $compactColumn) {
            List(selection: $detailID) { RecapRows {
                // Hidden only when the library behind it is empty (no unknown, to-confirm or dismissed voices); kept
                // when loading failed, so its Try Again is reachable.
                if !selecting && (voices.hasContent || voices.error != nil) {
                    Section {
                        Button { showingVoices = true } label: {
                            HStack(spacing: 12) {
                                VoiceGroupBadge()
                                // One line at default size: it takes the row's width before the count does.
                                Text("Unknown Voices").foregroundStyle(.primary).lineLimit(1).layoutPriority(1)
                                Spacer()
                                // No "0" when only dismissed or to-confirm voices remain: the count is unknown voices.
                                if !voices.groups.isEmpty { Text("\(voices.groups.count)").foregroundStyle(.secondary).monospacedDigit().lineLimit(1).fixedSize() }
                                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                            }.frame(minHeight: 52)
                        }.buttonStyle(.plain).accessibilityIdentifier("people.unknownVoices")
                            // In the unfolded split list, a plain Button row can swallow the tap as a selection.
                            // Tag it too, so selecting the row opens the page either way.
                            .tag(Self.unknownVoicesRow as Int64?)
                    }
                }
                let pets = shown.filter(\.isPet)
                // Audit F6: assistants (Grok, Siri) get their own last section, out of the people above.
                let assistants = shown.filter { $0.isAssistant && !$0.isPet }
                // PRF3: pets Recap keeps hearing about, offered under Pets; not while searching or selecting.
                // Show a spinner until the People list loads so suggestions do not look like the only entries.
                let suggested = selecting || !search.isEmpty || (!model.loaded && model.store != nil) ? [] : model.petSuggestions
                Section {
                    ForEach(shown.filter { !$0.isPet && !$0.isAssistant }) { person in row(person) }
                    if !model.loaded && model.store != nil {
                        ProgressView().frame(maxWidth: .infinity, minHeight: 52).accessibilityLabel("Loading people")
                            .accessibilityIdentifier("people.loading")
                    } else if model.loaded && model.people.isEmpty {
                        ContentUnavailableView("No People Yet", systemImage: "person.2", description: Text("Name a voice in a transcript to add someone."))
                    }
                } header: { if !pets.isEmpty || !suggested.isEmpty || !assistants.isEmpty { Text("People") } } footer: {
                    if !model.people.isEmpty, let footer = Self.learningFooter(model.learning, paused: model.learningPaused) {
                        Text(footer).accessibilityIdentifier("people.learning")
                    }
                }
                if !pets.isEmpty || !suggested.isEmpty {
                    Section("Pets") {
                        ForEach(pets) { pet in row(pet) }
                        ForEach(suggested) { suggestion in
                            PetSuggestionRow(suggestion: suggestion) { model.addPet(suggestion) } dismiss: { model.dismissPet(suggestion) }
                        }
                    }
                }
                if !assistants.isEmpty {
                    Section("Assistants") { ForEach(assistants) { assistant in row(assistant) } }
                }
            } }.recapGroupedList().listStyle(.insetGrouped)

                .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search people and pets")
                .navigationTitle(selecting ? "\(selected.count) Selected" : "People")
                .toolbar { toolbar }
                // Selecting owns the bottom bar: the tab bar steps aside and Ask is not shown over it.
                .hidesTabBarWhileSelecting(selecting)
                // Unfolded, an open person's page has its own Ask (about that person) in its top group, so the
                // sidebar's Ask shows only while no person is open; folded there is one column and one Ask.
                .askEntry(enabled: !selecting && !(sizeClass == .regular && personOpen))
                .sheet(isPresented: $adding, onDismiss: { newEnrollment = pendingEnrollment; pendingEnrollment = nil }) {
                    AddPersonWithSample { name, sample in
                        if let id = model.perform({ try $0.addPerson(name: name) }) {
                            if sample { pendingEnrollment = NewEnrollment(id: id, name: name) }
                            adding = false
                        }
                    }
                }
                .sheet(item: $newEnrollment) { person in
                    VoiceEnrollmentView(model: VoiceEnrollmentModel(personID: person.id, name: person.name, store: ask.database.map { SpeakerStore(database: $0) }))
                }
                .sheet(item: Binding(get: { merging.map { MergeRequest(options: $0) } }, set: { if $0 == nil { merging = nil } })) { request in
                    MergeSheet(noun: "people", options: request.options) { keep in merge(keep: keep, among: request.options) }
                }
                .alert(deleteTitle, isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), presenting: deleting) { people in
                    Button("Delete", role: .destructive) { delete(people) }
                    Button("Cancel", role: .cancel) { }
                } message: { people in Text(deleteMessage(people)) }
        } detail: {
            NavigationStack {
                if let detailID, detailID != Self.unknownVoicesRow {
                    PersonPage(model: model, ask: ask, personID: detailID, onClose: { self.detailID = nil; compactColumn = .sidebar }).id(detailID)
                } else {
                    ContentUnavailableView("Select a Person", systemImage: "person.2", description: Text("Choose someone to see your conversations."))
                        .background(Color.recapBackground)
                }
            }
        }
            .task(id: opening.request) { await model.reloadForPresentation() }
            // PRF1: the footer follows learning while the list shows; it stops once every recap is read.
            .task {
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(30))
                    await model.refreshLearning()
                }
            }
            .task(id: model.revision) { await voices.reload() }
            .onChange(of: detailID) { _, id in
                guard id == Self.unknownVoicesRow else { return }
                detailID = nil; compactColumn = .sidebar; showingVoices = true
            }
            .onChange(of: model.revision) { _, _ in
                if let detailID, detailID != Self.unknownVoicesRow, !model.people.contains(where: { $0.id == detailID }) {
                    self.detailID = nil; compactColumn = .sidebar
                }
            }
    }

    /// PRF1 backfill: one plain line under the people; nil (no line) until counted and once every recap has been read.
    static func learningFooter(_ progress: ProfileLearning.Progress?, paused: Bool) -> String? {
        guard let progress, progress.remaining > 0 else { return nil }
        let count = "\(progress.read.formatted()) of \(progress.total.formatted())"
        return paused ? "Learning details from your recaps is paused while On-Device Only is on (\(count) read)."
            : "Learning details from your recaps: \(count) read."
    }
    /// PRF1: show the relationship when known, otherwise the conversation count.
    /// For someone named in Footnote but not yet in a conversation, show where the name came from.
    static func subtitle(_ person: PeopleTopicsStore.PersonRow) -> String {
        if person.isSelf { return "You" }
        if let relationship = person.relationship { return relationship }
        return person.footnote && person.conversations == 0 ? "Named in Footnote" : conversationCount(person.conversations)
    }
    private struct MergeRequest: Identifiable { let options: [MergeSheet.Option]; var id: [Int64] { options.map(\.id) } }

    @ViewBuilder private func row(_ person: PeopleTopicsStore.PersonRow) -> some View {
        let content = HStack(spacing: 12) {
            if selecting && !person.isSelf {
                Image(systemName: selected.contains(person.id) ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(selected.contains(person.id) ? Color.accentColor : Color.recapQuiet).font(.title3).accessibilityHidden(true)
            }
            ProfileAvatar(name: person.name, personID: person.id, isSelf: person.isSelf, isPet: person.isPet)
            VStack(alignment: .leading, spacing: 2) {
                Text(person.name).lineLimit(2)
                // PRF1: the relationship (Wife, Deck contractor) is what a row is recognized by; else the count.
                Text(Self.subtitle(person)).font(.subheadline).foregroundStyle(.recapQuiet)
            }
        }
        if selecting {
            if person.isSelf { content.opacity(0.5) }
            else {
                Button { toggle(person.id) } label: { content.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle()) }.buttonStyle(.plain)
                    .accessibilityAddTraits(selected.contains(person.id) ? .isSelected : [])
                    .accessibilityIdentifier("person.\(person.name)")
            }
        } else {
            NavigationLink(value: person.id) { content }
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    if !person.isSelf { Button("Delete", systemImage: "trash", role: .destructive) { deleting = [person] } }
                    // Footnote voices: someone named in Footnote may be someone already here. Merge starts Select with
                    // them chosen; picking the other person and Merge finishes it, with the usual Undo.
                    if person.footnote && !person.isSelf {
                        Button("Merge", systemImage: "arrow.triangle.merge") { selected = [person.id]; selecting = true }.tint(.indigo)
                    }
                }
                .accessibilityIdentifier("person.\(person.name)")
        }
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        if selecting {
            ToolbarItem(placement: .topBarTrailing) {
                Button { selecting = false; selected = [] } label: { Label("Done", systemImage: "checkmark") }
            }
            ToolbarItemGroup(placement: .bottomBar) {
                Button { startMerge() } label: { Label("Merge", systemImage: "arrow.triangle.merge") }
                    .disabled(selected.count < 2).accessibilityIdentifier("people.merge")
                Spacer()
                Button(role: .destructive) { deleting = model.people.filter { selected.contains($0.id) } } label: { Label("Delete", systemImage: "trash") }
                    .disabled(selected.isEmpty).accessibilityIdentifier("people.delete")
            }
        } else if sizeClass == .regular {
            // Unfolded, the list is a narrow sidebar that also carries the Hide Sidebar button and Ask: four items cut
            // the title to "Peo…". Like Apple's sidebars, Add and Select move into one ⋯ menu there, with the same
            // identifiers; at full width (folded, Pro Max) they stay separate buttons.
            ToolbarItem(placement: .topBarTrailing) {
                Menu { addButton; selectButton } label: { Label("More", systemImage: "ellipsis.circle") }
                    .accessibilityIdentifier("people.more")
            }
        } else {
            ToolbarItem(placement: .topBarTrailing) { addButton }
            ToolbarItem(placement: .topBarTrailing) { selectButton }
        }
    }
    private var addButton: some View {
        Button { adding = true } label: { Label("Add Person", systemImage: "plus") }.accessibilityIdentifier("people.add")
    }
    private var selectButton: some View {
        Button { selecting = true } label: { Label("Select", systemImage: "checkmark.circle") }
            .disabled(model.people.allSatisfy(\.isSelf)).accessibilityIdentifier("people.select")
    }

    private func toggle(_ id: Int64) { if selected.contains(id) { selected.remove(id) } else { selected.insert(id) } }

    private func startMerge() {
        merging = model.people.filter { selected.contains($0.id) }
            .sorted { $0.conversations > $1.conversations }
            .map { .init(id: $0.id, title: $0.name, subtitle: conversationCount($0.conversations)) }
    }
    private func merge(keep: Int64, among options: [MergeSheet.Option]) {
        guard let kept = options.first(where: { $0.id == keep }) else { return }
        var undos: [PeopleTopicsStore.Undo] = []
        for option in options where option.id != keep {
            if let undo = model.perform({ try $0.mergePeople(keep: keep, remove: option.id) }) { undos.append(undo) }
        }
        selecting = false; selected = []
        guard !undos.isEmpty else { return }
        model.show("Merged into \(kept.title)") { [weak model] in
            // Last merged comes back first.
            for undo in undos.reversed() { model?.perform { try $0.undo(undo) } }
        }
    }

    private var deleteTitle: String {
        guard let people = deleting else { return "Delete?" }
        return people.count == 1 ? "Delete \(people[0].name)?" : "Delete \(people.count) people?"
    }
    private func deleteMessage(_ people: [PeopleTopicsStore.PersonRow]) -> String {
        let count = people.reduce(0) { $0 + $1.conversations }
        return people.count == 1 ? "The name comes off \(conversationCount(count)) and Recap forgets this voice. The conversations stay."
            : "Their names come off \(conversationCount(count)) and Recap forgets their voices. The conversations stay."
    }
    private func delete(_ people: [PeopleTopicsStore.PersonRow]) {
        if let undo = model.perform({ try $0.deletePeople(ids: people.map(\.id)) }) {
            model.undoable(people.count == 1 ? "Deleted \(people[0].name)" : "Deleted \(people.count) people", undo)
        }
        selecting = false; selected = []
    }
}

/// PRF3: a pet Recap keeps hearing about, with Add. Swipe or hold for Not a Pet.
struct PetSuggestionRow: View {
    let suggestion: PetSuggestions.Suggestion
    let add: () -> Void
    let dismiss: () -> Void
    var body: some View {
        HStack(spacing: 12) {
            ProfileAvatar(name: suggestion.name, isPet: true).opacity(0.6)
            VStack(alignment: .leading, spacing: 2) {
                Text(suggestion.name).lineLimit(2)
                Text(suggestion.subtitle).font(.subheadline).foregroundStyle(.recapQuiet)
            }
            Spacer(minLength: 8)
            Button("Add", action: add).buttonStyle(.bordered).controlSize(.small)
                .accessibilityLabel("Add \(suggestion.name) as a pet")
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button("Not a Pet", systemImage: "xmark", role: .destructive, action: dismiss)
        }
        .contextMenu {
            Button("Add as a Pet", systemImage: "plus", action: add)
            Button("Not a Pet", systemImage: "xmark", role: .destructive, action: dismiss)
        }
        .accessibilityIdentifier("people.petSuggestion.\(suggestion.name)")
    }
}
