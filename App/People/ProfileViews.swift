import SwiftUI

/// PRF1: a person's or a pet's details, each tied to the sentences it came from, and the owner's corrections.
/// Every correction applies at once through `ProfileStore` and shows the app's Undo toast.

/// The round badge beside a name. A pet gets a paw print, so the difference never rests on color.
struct ProfileAvatar: View {
    let name: String
    var personID: Int64? = nil
    var isSelf = false
    var isPet = false
    var large = false
    /// Person profile refinement: the page header's 72 pt badge rather than the 96 pt one.
    var header = false
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .title3) private var small = 40.0
    @ScaledMetric(relativeTo: .largeTitle) private var big = 96.0
    @ScaledMetric(relativeTo: .largeTitle) private var medium = 72.0
    @ObservedObject private var photos = PersonPhotoLibrary.shared
    var body: some View {
        let size = header ? min(medium, 96) : large ? min(big, 128) : min(small, 52)
        if !isPet {
            Avatar(name: name, personID: personID, isSelf: isSelf, large: large, header: header)
        } else if typeSize.isAccessibilitySize && !large && !header {
            EmptyView()
        } else if let image = photos.image(for: personID) {
            // PPH1: a pet's photo takes the paw print's place.
            PersonPhotoCircle(image: image, size: size)
        } else {
            Image(systemName: "pawprint.fill")
                .font(header ? .title : large ? .largeTitle : .headline)
                .foregroundStyle(speakerColor(personID: personID))
                .frame(width: size, height: size)
                .background(speakerColor(personID: personID).opacity(RecapStyle.avatarOpacity), in: Circle())
                .accessibilityHidden(true)
        }
    }
}

/// The owner's profile corrections for one page: add, edit, move, remove and never learn again.
@MainActor final class ProfileEditor: ObservableObject {
    @Published var adding = false
    @Published var editing = false
    @Published var moving: ProfileStore.Fact?
    @Published var draft = ""
    private(set) var editTarget: ProfileStore.Fact?
    let model: PeopleTopicsModel
    let personID: Int64
    /// The detail a change left on this page, or nil when it went to someone else or away.
    var onResult: ((Int64?) -> Void)?

    init(model: PeopleTopicsModel, personID: Int64) {
        self.model = model; self.personID = personID
    }

    func startAdding() { draft = ""; adding = true }
    func startEditing(_ fact: ProfileStore.Fact) { editTarget = fact; draft = fact.displayValue; editing = true }

    func add() {
        let id = personID
        guard let (field, value) = ProfileStore.ownerEntry(draft) else { return }
        guard let receipt = model.performProfile({ try $0.addOwnerFact(person: id, field: field, value: value) }) else { return }
        model.profileUndoable("Detail added", receipt)
    }
    func saveEdit() {
        guard let fact = editTarget else { return }
        let value = draft
        editTarget = nil
        guard value.trimmingCharacters(in: .whitespacesAndNewlines) != fact.displayValue,
              let receipt = model.performProfile({ try $0.editFact(id: fact.id, value: value) }) else { return }
        model.profileUndoable("Detail updated", receipt)
        onResult?(receipt.factID ?? fact.id)
    }
    func remove(_ fact: ProfileStore.Fact) {
        guard let receipt = model.performProfile({ try $0.removeFact(id: fact.id) }) else { return }
        model.profileUndoable("Detail removed", receipt)
        onResult?(nil)
    }
    func move(_ fact: ProfileStore.Fact, to target: PeopleTopicsStore.PersonRow) {
        moving = nil
        guard let receipt = model.performProfile({ try $0.moveFact(id: fact.id, to: target.id) }) else { return }
        model.profileUndoable("Moved to \(target.isSelf ? "you" : target.name)", receipt)
        onResult?(nil)
    }
    func stopLearning(_ fact: ProfileStore.Fact) {
        guard let receipt = model.performProfile({ try $0.stopLearning(person: fact.personID, field: fact.field) }) else { return }
        model.profileUndoable("Won’t learn \(ProfileStore.label(fact.field)) again", receipt)
        // An owner value stays; a learned one went with the field.
        onResult?(fact.author == .owner ? fact.id : nil)
    }
}

/// The corrections a detail offers, on touch and hold and under Correct Detail.
struct ProfileFactActions: View {
    let fact: ProfileStore.Fact
    let editor: ProfileEditor
    var body: some View {
        Button("Edit", systemImage: "pencil") { editor.startEditing(fact) }
        Button("Move to someone else", systemImage: "person.2") { editor.moving = fact }
        Button("Remove", systemImage: "minus.circle", role: .destructive) { editor.remove(fact) }
        Button("Never learn this again", systemImage: "hand.raised", role: .destructive) { editor.stopLearning(fact) }
    }
}

/// The alerts and the person picker behind `ProfileEditor`.
struct ProfileEditing: ViewModifier {
    @ObservedObject var editor: ProfileEditor
    func body(content: Content) -> some View {
        content
            .alert("Add detail", isPresented: $editor.adding) {
                TextField("Detail", text: $editor.draft)
                Button("Cancel", role: .cancel) { }
                Button("Add") { editor.add() }.disabled(ProfileStore.ownerEntry(editor.draft) == nil)
            } message: {
                Text("Like Loves gardening, or start with a label: Work: Nurse at the clinic.")
            }
            .alert(editor.editTarget.map { ProfileStore.label($0.field) } ?? "Edit", isPresented: $editor.editing) {
                TextField("Value", text: $editor.draft)
                Button("Cancel", role: .cancel) { }
                Button("Save") { editor.saveEdit() }
            }
            .sheet(item: $editor.moving) { fact in
                ProfileMovePicker(people: editor.model.people.filter { $0.id != fact.personID }) { target in editor.move(fact, to: target) }
            }
    }
}

extension View {
    func profileEditing(_ editor: ProfileEditor) -> some View { modifier(ProfileEditing(editor: editor)) }
    /// The Undo toast alone, for pages pushed above a page that already shows the error alert.
    func profileToast(_ model: PeopleTopicsModel) -> some View { modifier(ProfileToast(model: model)) }
}

private struct ProfileToast: ViewModifier {
    @ObservedObject var model: PeopleTopicsModel
    func body(content: Content) -> some View {
        content.modifier(FixToastHost(toasts: model.toasts, bottomPadding: 12, identifier: "edit.toast"))
    }
}

/// "Move to someone else": who the detail is about.
struct ProfileMovePicker: View {
    let people: [PeopleTopicsStore.PersonRow]
    let onPick: (PeopleTopicsStore.PersonRow) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""
    var body: some View {
        NavigationStack {
            List(people.filter { search.isEmpty || $0.name.localizedCaseInsensitiveContains(search) }) { person in
                Button { dismiss(); onPick(person) } label: {
                    HStack(spacing: 12) {
                        ProfileAvatar(name: person.name, personID: person.id, isSelf: person.isSelf, isPet: person.isPet)
                        Text(person.isSelf ? "Me" : person.name).foregroundStyle(.primary)
                    }.frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(Rectangle())
                }.buttonStyle(.plain)
            }.overlay { if people.isEmpty { ContentUnavailableView("No one else yet", systemImage: "person.2") } }
                .searchable(text: $search, prompt: "Search people and pets")
                .navigationTitle("Who is this about?").navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel", systemImage: "xmark", role: .cancel) { dismiss() } } }
        }.presentationDetents([.medium, .large])
    }
}

/// What the profile pages read: the current details, the values an owner edit replaced, the conversations their
/// sentences came from, and (PRF2) the linked contact card's details and the section paragraphs.
struct ProfileSnapshot: Equatable {
    var current: [ProfileStore.Fact] = []
    var history: [ProfileStore.Fact] = []
    var conversations: [Int64: ProfileStore.SourceConversation] = [:]
    /// The linked contact card's details, read now; empty with Contacts off or no link.
    var contact: [ProfileEntry] = []
    /// The section paragraphs, only while they match these details.
    var summary: ProfileSummary?
    /// Where the last reply placed details that would otherwise be in More. Kept while new paragraphs are
    /// written, so a placed detail stays in its section when another detail changes.
    var placements: [String: ProfileSectionKind] = [:]
    /// PRF3: learned details the last reply found repeated or replaced (`ProfileSummary.earlier`). Kept, like
    /// `placements`, while new paragraphs are written, so a detail does not jump back for a moment.
    var earlierIDs: Set<String> = []
    var isPet = false

    /// The page's sections, with the placements for details that would otherwise be in More.
    var groups: [ProfileGroup] {
        ProfileSections.group(current, contact: contact, isPet: isPet, placements: placements, earlier: earlierIDs)
    }
    /// PRF3: the details under Earlier on the All details page, newest said first. Still details: they open their sources.
    var earlierEntries: [ProfileEntry] {
        current.map(ProfileEntry.init(fact:)).filter { earlierIDs.contains($0.id) && $0.fact?.author == .learned }
            .sorted { ($0.fact?.lastSeen ?? 0) > ($1.fact?.lastSeen ?? 0) }
    }

    struct Subject: Equatable {
        var name: String
        var isPet = false
        var isSelf = false
    }

    static func load(_ profiles: ProfileStore?, person id: Int64, subject: Subject? = nil,
                     contacts: ContactsSource = .shared, defaults: AccountSettings = .standard) async -> ProfileSnapshot? {
        guard let profiles else { return nil }
        return await Task.detached(priority: .userInitiated) { () -> ProfileSnapshot? in
            guard let all = try? profiles.facts(person: id, includeHistory: true) else { return nil }
            let ids = all.flatMap { $0.sources.map(\.conversationID) }
            let conversations = (try? profiles.sourceConversations(ids)) ?? [:]
            // Relationship first: it is what a row is recognized by.
            let current = all.filter { $0.isCurrent && $0.field == "relationship" } + all.filter { $0.isCurrent && $0.field != "relationship" }
            var snapshot = ProfileSnapshot(current: current, history: all.filter { !$0.isCurrent }, conversations: conversations)
            guard let subject else { return snapshot }
            snapshot.isPet = subject.isPet
            let read = try? profiles.database.queue.read { db -> (String?, ProfileSummary?) in
                let link = try PersonContactLinks.link(db, person: id)
                let stored = try ProfileSummaries.stored(db, person: id)
                return (subject.isPet ? nil : link.contactID, stored)
            }
            if let contactID = read?.0, let card = contacts.card(for: contactID) {
                snapshot.contact = ProfileSections.contactEntries(card)
            }
            // Paragraphs written from other details (one was learned since, or the card changed) wait for new ones.
            let groups = ProfileSections.group(current, contact: snapshot.contact, isPet: subject.isPet)
            let input = ProfileSummaries.input(name: subject.name, isPet: subject.isPet, isSelf: subject.isSelf, groups: groups)
            snapshot.placements = read?.1?.placementKinds ?? [:]
            snapshot.earlierIDs = Set(read?.1?.earlier ?? [])
            // Same details, written by any model: keep showing it, so a changed People model (#684) never
            // hides every About paragraph until a paid rewrite.
            let models = [AIPreferences.model(for: .people, defaults)] + AIModels.all
            if let stored = read?.1, models.contains(where: { stored.hash == ProfileSummaries.hash(input, model: $0) }) {
                snapshot.summary = stored
            }
            return snapshot
        }.value
    }

    /// The earlier values this detail replaced, newest first.
    func earlier(_ fact: ProfileStore.Fact) -> [ProfileStore.Fact] {
        var found: [ProfileStore.Fact] = [], next: Int64? = fact.id
        while let id = next, let previous = history.first(where: { $0.supersededBy == id }), !found.contains(where: { $0.id == previous.id }) {
            found.append(previous); next = previous.id
        }
        return found
    }

    func provenance(_ fact: ProfileStore.Fact) -> String {
        if fact.author == .learned { return "From conversations" }
        return fact.sources.isEmpty && earlier(fact).isEmpty ? "Added by you" : "Edited by you"
    }
}

/// Person profile refinement, change 3: the profile as one card. The first details in page order (section order,
/// the card's own first within a section), then "All N details", which holds every detail and every section
/// paragraph. With no details, one row offers to add the first.
struct ProfileSection: View {
    let model: PeopleTopicsModel
    let personID: Int64
    let subject: ProfileSnapshot.Subject
    let card: PersonProfileCard
    let editor: ProfileEditor
    var body: some View {
        Section {
            if card.isEmpty {
                Button { editor.startAdding() } label: {
                    Label(PersonProfileCard.emptyTitle(name: subject.name, isSelf: subject.isSelf), systemImage: "plus")
                        .frame(maxWidth: .infinity, minHeight: RecapStyle.minimumTapTarget, alignment: .leading)
                }.accessibilityIdentifier("profile.add")
            }
            ForEach(card.entries) { entry in
                ProfileEntryRow(model: model, personID: personID, name: subject.name, entry: entry, editor: editor)
            }
            if card.showsAll {
                NavigationLink {
                    ProfileAllDetailsPage(model: model, personID: personID, subject: subject)
                } label: {
                    Text(card.allTitle).foregroundStyle(Color.accentColor).frame(minHeight: RecapStyle.minimumTapTarget)
                }.accessibilityIdentifier("profile.all")
            }
        } header: {
            RecapSectionHeader("Profile", count: card.isEmpty ? nil : card.total).textCase(nil)
        }
    }
}

/// A stored detail opens its sources; a contact card's detail is read from the card and changes there.
struct ProfileEntryRow: View {
    let model: PeopleTopicsModel
    let personID: Int64
    let name: String
    let entry: ProfileEntry
    let editor: ProfileEditor
    var body: some View {
        if let fact = entry.fact {
            ProfileFactRow(model: model, personID: personID, name: name, fact: fact, editor: editor)
        } else {
            LabeledContent {
                HStack(spacing: 6) {
                    Text(entry.value)
                    Image(systemName: "person.crop.circle").font(.footnote).foregroundStyle(.tertiary).accessibilityHidden(true)
                }
            } label: { Text(entry.label) }
                .accessibilityElement(children: .combine)
                .accessibilityHint("From Contacts. Edit it in the Contacts app.")
                .accessibilityIdentifier("profile.contact.\(entry.field)")
        }
    }
}

struct ProfileFactRow: View {
    let model: PeopleTopicsModel
    let personID: Int64
    let name: String
    let fact: ProfileStore.Fact
    let editor: ProfileEditor
    var body: some View {
        NavigationLink {
            ProfileFactPage(model: model, personID: personID, name: name, factID: fact.id)
        } label: {
            if let asOf = ProfileAsOf.text(fact) {
                LabeledContent {
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(fact.displayValue)
                        Text(asOf).font(.footnote).foregroundStyle(.tertiary)
                    }
                } label: { Text(ProfileStore.label(fact.field)) }
            } else {
                LabeledContent(ProfileStore.label(fact.field), value: fact.displayValue)
            }
        }
        .contextMenu { ProfileFactActions(fact: fact, editor: editor) }
        .accessibilityIdentifier("profile.fact.\(fact.field)")
    }
}

/// Every detail in one section (or, without a section, every detail by section).
struct ProfileAllDetailsPage: View {
    @ObservedObject var model: PeopleTopicsModel
    let personID: Int64
    let subject: ProfileSnapshot.Subject
    var kind: ProfileSectionKind? = nil
    @StateObject private var editor: ProfileEditor
    @State private var snapshot = ProfileSnapshot()
    init(model: PeopleTopicsModel, personID: Int64, subject: ProfileSnapshot.Subject, kind: ProfileSectionKind? = nil) {
        self.model = model; self.personID = personID; self.subject = subject; self.kind = kind
        _editor = StateObject(wrappedValue: ProfileEditor(model: model, personID: personID))
    }
    var body: some View {
        List { RecapRows {
            ForEach(snapshot.groups.filter { kind == nil || $0.kind == kind }) { group in
                Section {
                    // Person profile refinement: each section's paragraph sits here, above its details.
                    if let paragraph = snapshot.summary?.paragraph(group.kind) {
                        Text(paragraph).font(.body).foregroundStyle(.primary).padding(.vertical, 4)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("profile.summary.\(group.kind.rawValue)")
                    }
                    ForEach(group.entries) { entry in
                        ProfileEntryRow(model: model, personID: personID, name: subject.name, entry: entry, editor: editor)
                    }
                } header: {
                    if kind == nil { Text(group.kind.title) }
                }
            }
            // PRF3: details another one repeats or a newer one replaced, last and quiet; nothing is dropped.
            if kind == nil, !snapshot.earlierEntries.isEmpty {
                Section {
                    ForEach(snapshot.earlierEntries) { entry in
                        ProfileEntryRow(model: model, personID: personID, name: subject.name, entry: entry, editor: editor)
                            .foregroundStyle(.secondary)
                    }
                } header: { Text("Earlier") }
            }
        } }.recapGroupedList().listStyle(.insetGrouped)
            .navigationTitle(kind?.title ?? "All details").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { editor.startAdding() } label: { Label("Add detail", systemImage: "plus") }
                }
            }
            .task(id: model.revision) { await load() }
            .onReceive(NotificationCenter.default.publisher(for: ContactDirectory.didChange).receive(on: RunLoop.main)) { _ in Task { await load() } }
            .profileEditing(editor)
            .profileToast(model)
    }
    private func load() async {
        if let value = await ProfileSnapshot.load(model.profiles, person: personID, subject: subject) { snapshot = value }
    }
}

/// One detail: its value, who it comes from, and every sentence that says it. A sentence opens its
/// transcript at that line.
struct ProfileFactPage: View {
    @ObservedObject var model: PeopleTopicsModel
    let personID: Int64
    let name: String
    @State private var factID: Int64
    @State private var snapshot: ProfileSnapshot?
    @StateObject private var editor: ProfileEditor
    @Environment(\.dismiss) private var dismiss
    init(model: PeopleTopicsModel, personID: Int64, name: String, factID: Int64) {
        self.model = model; self.personID = personID; self.name = name
        _factID = State(initialValue: factID)
        _editor = StateObject(wrappedValue: ProfileEditor(model: model, personID: personID))
    }
    private var fact: ProfileStore.Fact? { snapshot?.current.first { $0.id == factID } }
    var body: some View {
        List { RecapRows {
            if let fact, let snapshot {
                Section {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(fact.displayValue).font(.title2.bold())
                        Text(snapshot.provenance(fact)).font(.footnote).foregroundStyle(.secondary)
                    }.padding(.vertical, 4).accessibilityElement(children: .combine)
                }
                if !fact.sources.isEmpty {
                    Section("Sources") { sources(fact.sources, snapshot: snapshot) }
                }
                let earlier = snapshot.earlier(fact).flatMap(\.sources)
                if !earlier.isEmpty {
                    Section("Earlier sources") { sources(earlier, snapshot: snapshot) }
                }
                Section {
                    Menu {
                        ProfileFactActions(fact: fact, editor: editor)
                    } label: {
                        Label("Correct Detail", systemImage: "pencil").frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    }.accessibilityIdentifier("profile.correct")
                }
            }
        } }.recapGroupedList().listStyle(.insetGrouped)
            .navigationTitle(fact.map { ProfileStore.label($0.field) } ?? "")
            .navigationBarTitleDisplayMode(.inline)
            .task(id: model.revision) {
                guard let value = await ProfileSnapshot.load(model.profiles, person: personID) else { return }
                snapshot = value
                // Removed, moved, or replaced elsewhere: this detail is gone from this page.
                if !value.current.contains(where: { $0.id == factID }) { dismiss() }
            }
            .onAppear { editor.onResult = { id in if let id { factID = id } else { dismiss() } } }
            .profileEditing(editor)
            .profileToast(model)
    }

    @ViewBuilder private func sources(_ sources: [ProfileStore.Source], snapshot: ProfileSnapshot) -> some View {
        ForEach(Array(sources.enumerated()), id: \.offset) { _, source in
            ProfileSourceRow(source: source, conversation: snapshot.conversations[source.conversationID]) {
                if let database = model.store?.database { ProfileSourceOpening.open(source, database: database) }
            }
        }
    }
}

/// A sentence, its conversation, and who said it when.
struct ProfileSourceRow: View {
    let source: ProfileStore.Source
    let conversation: ProfileStore.SourceConversation?
    let open: () -> Void
    private var meta: String {
        var parts: [String] = []
        if let speaker = source.speakerLabel, !speaker.isEmpty { parts.append(speaker) }
        if let conversation {
            parts.append(dayLabel(conversation.start))
            if let start = source.start, start >= conversation.start {
                let seconds = Int((start - conversation.start) / 1000)
                parts.append(seconds >= 3600 ? String(format: "%ld:%02ld:%02ld", seconds / 3600, seconds / 60 % 60, seconds % 60)
                                             : String(format: "%ld:%02ld", seconds / 60, seconds % 60))
            }
        }
        return parts.joined(separator: " · ")
    }
    var body: some View {
        Button(action: open) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 5) {
                    Text("“" + source.sentence + "”").foregroundStyle(.primary)
                    Text(conversation.map { $0.title.isEmpty ? "Conversation" : $0.title } ?? "Conversation")
                        .font(.subheadline).foregroundStyle(.secondary)
                    if !meta.isEmpty { Text(meta).font(.footnote).foregroundStyle(.secondary).monospacedDigit() }
                }.frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
            }.padding(.vertical, 4).contentShape(Rectangle())
        }.buttonStyle(.plain)
            .accessibilityElement(children: .combine)
            .accessibilityHint("Opens the transcript at this line")
    }
}

/// Opens a source sentence's conversation at its line, the way a reminder or a Siri link does.
enum ProfileSourceOpening {
    @MainActor static func open(_ source: ProfileStore.Source, database: RecapDatabase) {
        let id = String(source.conversationID)
        let anchor = source.segmentID.flatMap { segment in
            source.start.map { RollupStore.Anchor(segmentID: segment, startTime: $0, endTime: source.end ?? $0) }
        }
        Task {
            let entity = await Task.detached { try? SiriEntityStore(database: database).conversations(identifiers: [id]).first }.value
            if let entity { SiriOpening.shared.open(.conversation(entity), at: anchor) }
        }
    }
}

/// ⋯ › Profile type (audit F6): person, pet or assistant. A pet has no voice, so marking a voice-tagged
/// person clears the tags (Undo brings them back). An assistant (Grok, Siri) keeps its voice but stays out of Today and
/// the people list's main section.
struct ProfileTypeSheet: View {
    enum Choice: CaseIterable { case person, pet, assistant
        var title: String { switch self { case .person: "Person"; case .pet: "Pet"; case .assistant: "Assistant" } }
    }
    let name: String
    let current: Choice
    let voiceTags: Int
    let onChange: (Choice) -> Void
    @Environment(\.dismiss) private var dismiss
    private var footer: String {
        switch current {
        case .pet: return "A person or an assistant can have a voice."
        case .assistant:
            guard voiceTags > 0 else { return "An assistant keeps its voice but stays out of Today and your people." }
            return petWarning
        case .person:
            guard voiceTags > 0 else { return "Pets have no voice. An assistant stays out of Today and your people." }
            return petWarning
        }
    }
    private var petWarning: String {
        "Marking as a pet clears \(name)’s voice tags on \(voiceTags == 1 ? "1 clip" : "\(voiceTags) clips"). You can undo this."
    }
    var body: some View {
        NavigationStack {
            List { RecapRows {
                Section {
                    ForEach(Choice.allCases, id: \.self) { choice in
                        Button {
                            dismiss()
                            if choice != current { onChange(choice) }
                        } label: {
                            HStack {
                                Text(choice.title).foregroundStyle(.primary)
                                Spacer()
                                if choice == current { Image(systemName: "checkmark").foregroundStyle(Color.accentColor).accessibilityHidden(true) }
                            }.frame(minHeight: 44).contentShape(.rect)
                        }
                        .accessibilityAddTraits(choice == current ? .isSelected : [])
                        .accessibilityIdentifier("profile.type.\(choice.title.lowercased())")
                    }
                } footer: { Text(footer) }
            } }.recapGroupedList().listStyle(.insetGrouped)
                .navigationTitle(name).navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .principal) {
                        Text(name).font(.headline).lineLimit(1).accessibilityAddTraits(.isHeader)
                    }
                    // Audit P5: X closes a sheet.
                    ToolbarItem(placement: .cancellationAction) { Button(role: .close) { dismiss() } }
                }
        }.presentationDetents([.medium, .large]).presentationDragIndicator(.visible)
    }
}
