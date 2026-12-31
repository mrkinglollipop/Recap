import SwiftUI
import PhotosUI
import AppIntents
import os

/// One person or pet (PT1a, mock pt02; PRF1), as the person profile refinement lays it out
/// (`docs/design/person-profile/`). Layer 1, no scroll: the header (avatar, name, relationship, one stat line), the
/// duplicate card, the About paragraph and the latest three conversations. Layer 2: one profile card, then the voice
/// rows. Layer 3: Contact and Files, and the ⋯ menu (Add Detail, Rename, Merge With…, Profile Type, Link Contact…,
/// Delete). Ask is in the bar beside ⋯. A pet has no voice and no contact.
struct PersonPage: View {
    @ObservedObject var model: PeopleTopicsModel
    @ObservedObject var ask: AskCoordinator
    let personID: Int64
    var onClose: (() -> Void)? = nil
    @StateObject private var voice: PersonVoiceModel
    @StateObject private var contact: PersonContactLink
    @ObservedObject private var accountSettings = AccountSettings.standard
    @Environment(\.dismiss) private var dismiss
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var rows: [PeopleTopicsStore.ConversationRow] = []
    /// Rows are read off main; until then show no count and no empty state.
    @State private var rowsLoaded = false
    /// A failed read is said, never shown as "No Conversations Yet" (that hid every person's list).
    @State private var rowsError: String?
    @State private var rowsRequest = 0
    @State private var renaming = false
    @State private var newName = ""
    @State private var picking = false
    @State private var merging: [MergeSheet.Option]?
    @State private var confirmDelete = false
    @State private var duplicate: PeopleTopicsStore.DuplicateSuggestion?
    @State private var profile = ProfileSnapshot()
    @State private var summaries: ProfileSummaryService?
    @StateObject private var profileEditor: ProfileEditor
    /// Profile type, with the voice-tag count read when it opens. An item, not a flag beside a separate count: the
    /// sheet's content read the count before it was set (Verify showed "Pets have no voice." for a tagged person).
    @State private var typeChoice: TypeChoice?
    /// The header's detail (relationship, or a pet's breed) opens its sources page.
    @State private var openedFact: Int64?
    /// The name moves into the bar once the header has scrolled away.
    @State private var titleShown = false
    /// PPH1: the face's photo, chosen with the system picker (no Photos permission).
    @ObservedObject private var photos = PersonPhotoLibrary.shared
    @State private var choosingPhoto = false
    @State private var pickedPhoto: PhotosPickerItem?

    init(model: PeopleTopicsModel, ask: AskCoordinator, personID: Int64, onClose: (() -> Void)? = nil) {
        self.model = model; self.ask = ask; self.personID = personID; self.onClose = onClose
        let person = model.people.first { $0.id == personID }
        _voice = StateObject(wrappedValue: PersonVoiceModel(personID: personID, store: ask.database.map { SpeakerStore(database: $0) },
                                                          name: person?.name ?? "", isSelf: person?.isSelf ?? false))
        _contact = StateObject(wrappedValue: PersonContactLink(personID: personID, database: ask.database))
        _profileEditor = StateObject(wrappedValue: ProfileEditor(model: model, personID: personID))
    }
    private var person: PeopleTopicsStore.PersonRow? { model.people.first { $0.id == personID } }
    /// Reads off main. A newer edit restarts the read, but a finished read is still applied unless a
    /// newer one has started, so frequent revisions can't leave the list unloaded.
    private func loadRows() async {
        rowsRequest += 1
        let request = rowsRequest, store = model.store, id = personID
        let started = Date()
        let result: Result<[PeopleTopicsStore.ConversationRow], Error>
        do { result = .success(try await RecapSpeakers.background { try store?.conversations(person: id) ?? [] }) }
        catch { result = .failure(error) }
        let seconds = Date().timeIntervalSince(started)
        if seconds > 1 { Self.log.notice("person conversations took \(seconds, format: .fixed(precision: 1), privacy: .public) s") }
        guard request == rowsRequest else { return }
        switch result {
        case .success(let value): withAnimation { rows = value }; rowsError = nil
        case .failure(let error):
            Self.log.error("person conversations failed: \(String(describing: error), privacy: .public)")
            rowsError = "Recap couldn’t read this list. Your conversations and voice tags are still saved."
        }
        withAnimation { rowsLoaded = true }
        duplicate = model.duplicateSuggestion(personID)
    }
    private static let log = Logger(subsystem: RecapIdentity.logSubsystem, category: "People")

    private func subject(_ person: PeopleTopicsStore.PersonRow) -> ProfileSnapshot.Subject {
        ProfileSnapshot.Subject(name: person.name, isPet: person.isPet, isSelf: person.isSelf)
    }

    /// The details and paragraphs; when the details changed since the paragraphs were written, new ones are asked
    /// for and the page reads them once they arrive.
    private func loadProfile() async {
        guard let person else { return }
        let subject = subject(person)
        guard let value = await ProfileSnapshot.load(model.profiles, person: personID, subject: subject) else { return }
        profile = value
        guard value.summary == nil, let database = model.store?.database else { return }
        if summaries == nil {
            let personal = CloudTopicSummaryClient()
            summaries = ProfileSummaryService(database: database,
                                              client: HostedSummaryRouter.wrap(personal, database: database, defaults: .standard))
        }
        guard let summaries, await summaries.refresh(person: personID, name: subject.name, isPet: subject.isPet, isSelf: subject.isSelf,
                                                     facts: value.current, contact: value.contact) else { return }
        if let fresh = await ProfileSnapshot.load(model.profiles, person: personID, subject: subject) {
            withAnimation { profile = fresh }
        }
    }
    var body: some View {
        List { RecapRows {
            if let person {
                // PRF3: a detail under Earlier never heads the page.
                let headerFact = PersonHeaderSubtitle.fact(profile.current.filter { !profile.earlierIDs.contains("f\($0.id)") },
                                                           isPet: person.isPet, isSelf: person.isSelf)
                let card = PersonProfileCard.make(groups: profile.groups, summary: profile.summary, header: headerFact,
                                                  earlier: profile.earlierEntries.count)
                // Layer 1: who this is, a possible duplicate, the lede, and what you last talked about. It reads as one
                // group (design: 16 to 18 pt between header, duplicate card and lede); the List's default section gap
                // plus the clear rows' own padding left about 50 pt around the card.
                Section { header(person, fact: headerFact) }
                    .listRowBackground(Color.clear)
                    .listSectionSpacing(RecapSpacing.medium)
                if let duplicate { duplicateCard(person, duplicate).listSectionSpacing(RecapSpacing.medium) }
                if let lede = card.lede {
                    Section { PersonLede(text: lede) }
                        .listRowBackground(Color.clear)
                }
                recentSection(person)
                // Layer 2: what Recap has learned, then the voice. PRF1: a pet has no voice.
                ProfileSection(model: model, personID: personID, subject: subject(person), card: card, editor: profileEditor)
                if !person.isPet {
                    voiceSection(person)
                    // Layer 3.
                    PersonContactSection(contact: contact)
                }
                filesSection
            }
        } }.recapGroupedList()
        .onScrollGeometryChange(for: Bool.self) { geometry in
            geometry.contentOffset.y + geometry.contentInsets.top > 140
        } action: { _, scrolled in titleShown = scrolled }
        .navigationTitle(titleShown ? (person?.name ?? "") : "")
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(item: $openedFact) { factID in
            ProfileFactPage(model: model, personID: personID, name: person?.name ?? "", factID: factID)
        }
            .task {
                // Confirm, Not them, Remove and Unlink change who is linked here: reload the list and counts.
                voice.onEdited = { [weak model] in await model?.reloadForPresentation() }
                ask.reload(); await voice.reload()
            }
            .task(id: personID) { await contact.load() }
            .onChange(of: person?.name) { _, name in voice.name = name ?? "" }
            // Mark as Pet (or its Undo) clears or restores voice tags.
            .onChange(of: person?.kind) { _, _ in Task { await voice.reload(); await contact.load() } }
            .modifier(FixToastHost(toasts: voice.toasts, bottomPadding: 12))
            .task(id: model.revision) { await loadRows() }
            .task(id: model.revision) { await loadProfile() }
            // PRF2: a contact edit shows at once on the page.
            .onReceive(NotificationCenter.default.publisher(for: ContactDirectory.didChange).receive(on: RunLoop.main)) { _ in
                Task { await loadProfile(); await contact.load() }
            }
            // Change 5: Ask is a top-bar item beside ⋯ (home decision D3); it never covers a row.
            .askEntry(scope: .person(id: personID), hint: person?.name ?? "")
            .appEntityIdentifier(EntityIdentifier(for: PersonEntity.self, identifier: String(personID)))
            .userActivity(RecapIdentity.id("person"), element: String(personID)) { _, activity in
                activity.title = person?.name
                activity.appEntityIdentifier = EntityIdentifier(for: PersonEntity.self, identifier: String(personID))
            }
            .task(id: personID) {
                guard let database = ask.database,
                      let entity = try? await PersonEntityQuery(database: database).entities(for: [String(personID)]).first else { return }
                SiriDonations.donate(OpenPersonIntent(target: entity))
            }
            .editToast(model)
            .toolbar {
                if let person {
                    ToolbarItem(placement: .topBarTrailing) {
                        Menu {
                            let canLink = !person.isPet && contact.available(accountSettings) && !contact.linked
                            ForEach(PersonMenuItem.items(isSelf: person.isSelf, canLinkContact: canLink), id: \.self) { item in
                                menuButton(item, person: person)
                            }
                        } label: { Label("More", systemImage: "ellipsis") }.accessibilityIdentifier("person.more")
                    }
                }
            }
            .profileEditing(profileEditor)
            .photosPicker(isPresented: $choosingPhoto, selection: $pickedPhoto, matching: .images, preferredItemEncoding: .compatible)
            .onChange(of: pickedPhoto) { _, item in
                guard let item else { return }
                pickedPhoto = nil
                Task { await setPhoto(item) }
            }
            .sheet(item: $typeChoice) { choice in
                if let person {
                    ProfileTypeSheet(name: person.name, current: person.isPet ? .pet : person.isAssistant ? .assistant : .person,
                                     voiceTags: choice.voiceTags) { choice in setKind(choice) }
                }
            }
            .alert("Rename", isPresented: $renaming) {
                TextField("Name", text: $newName).textInputAutocapitalization(.words)
                Button("Cancel", role: .cancel) { }
                Button("Save") { let name = newName; model.perform { try $0.renamePerson(id: personID, to: name) } }
            }
            .sheet(isPresented: $picking) {
                // A person and a pet are never merged.
                PickOtherSheet(title: "Merge with…", options: model.people.filter { $0.id != personID && !$0.isSelf && $0.kind == person?.kind }
                    .map { .init(id: $0.id, title: $0.name, subtitle: conversationCount($0.conversations)) }) { other in
                    guard let person else { return }
                    merging = model.mergeOptions(people: model.people.filter { $0.id == person.id || $0.id == other.id })
                }
            }
            .sheet(item: Binding(get: { merging.map { Request(options: $0) } }, set: { if $0 == nil { merging = nil } })) { request in
                MergeSheet(noun: "people", options: request.options) { keep in
                    guard let removed = request.options.first(where: { $0.id != keep }), let kept = request.options.first(where: { $0.id == keep }),
                          let undo = model.perform({ try $0.mergePeople(keep: keep, remove: removed.id) }) else { return }
                    model.undoable("Merged into \(kept.title)", undo)
                    if keep != personID { close() }
                }
            }
            .alert("Delete \(person?.name ?? "")?", isPresented: $confirmDelete) {
                Button("Delete", role: .destructive) {
                    let name = person?.name ?? ""
                    if let undo = model.perform({ try $0.deletePeople(ids: [personID]) }) { model.undoable("Deleted \(name)", undo); close() }
                }
                Button("Cancel", role: .cancel) { }
            } message: { Text("The name comes off \(conversationCount(rows.count)) and Recap forgets this voice. The conversations stay.") }
    }
    private func close() { if let onClose { onClose() } else { dismiss() } }

    // MARK: Layer 1

    /// Change 2: 72 pt avatar, name, the relationship line, one stat line. Side by side on a regular width.
    @ViewBuilder private func header(_ person: PeopleTopicsStore.PersonRow, fact: ProfileStore.Fact?) -> some View {
        let horizontal = PersonHeaderSubtitle.horizontal(regularWidth: sizeClass == .regular, accessibilitySize: typeSize.isAccessibilitySize)
        let alignment: HorizontalAlignment = horizontal ? .leading : .center
        let textAlignment: TextAlignment = horizontal ? .leading : .center
        let layout = horizontal ? AnyLayout(HStackLayout(alignment: .center, spacing: RecapSpacing.large))
                                : AnyLayout(VStackLayout(alignment: .center, spacing: RecapSpacing.small))
        layout {
            // PPH1: a tap on the face offers Add Photo, Use Contact Photo and Remove Photo, as Contacts does.
            Menu { photoActions(person) } label: {
                ProfileAvatar(name: person.name, personID: person.id, isSelf: person.isSelf, isPet: person.isPet, header: true)
                    .animation(.smooth(duration: 0.25), value: photos.revision)
                    .contentShape(Circle())
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .accessibilityLabel(photos.source(for: person.id) == .none ? "Add Photo" : "Photo")
            .accessibilityHint("Choose, change or remove the photo")
            .accessibilityIdentifier("person.photo")
            VStack(alignment: alignment, spacing: 2) {
                Text(person.name).font(.title2.bold()).multilineTextAlignment(textAlignment).accessibilityAddTraits(.isHeader)
                subtitle(person, fact: fact, alignment: textAlignment)
                Text(PersonStatLine.keepingPhrasesTogether(PersonStatLine.text(count: rows.count, newest: rows.first?.startTime,
                                                                               oldest: rows.last?.startTime, isSelf: person.isSelf)))
                    .font(.subheadline).foregroundStyle(.recapQuiet).multilineTextAlignment(textAlignment).monospacedDigit()
                    .contentTransition(.numericText())
                    .opacity(rowsLoaded && rowsError == nil ? 1 : 0).accessibilityHidden(!rowsLoaded || rowsError != nil)
                    .accessibilityIdentifier("person.stats")
            }.frame(maxWidth: horizontal ? CGFloat.infinity : nil, alignment: horizontal ? .leading : .center)
        }
        .frame(maxWidth: .infinity, alignment: horizontal ? .leading : .center)
        .accessibilityElement(children: .contain)
    }

    /// "You", or the relationship (a pet's breed), which opens its sources and keeps a detail's hold menu.
    @ViewBuilder private func subtitle(_ person: PeopleTopicsStore.PersonRow, fact: ProfileStore.Fact?, alignment: TextAlignment) -> some View {
        if person.isSelf {
            Text("You").font(.body).foregroundStyle(.primary)
        } else if let fact {
            Button { openedFact = fact.id } label: {
                Text(fact.displayValue).font(.body).foregroundStyle(.primary).multilineTextAlignment(alignment)
                    .frame(minHeight: RecapStyle.minimumTapTarget).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .contextMenu { ProfileFactActions(fact: fact, editor: profileEditor) }
            .accessibilityLabel("\(ProfileStore.label(fact.field)), \(fact.displayValue)")
            .accessibilityHint("Opens where this came from")
            .accessibilityIdentifier("profile.fact.\(fact.field)")
        }
    }

    /// Change 6: "Might be the same person as …" with Merge…, which opens the existing merge sheet.
    private func duplicateCard(_ person: PeopleTopicsStore.PersonRow, _ duplicate: PeopleTopicsStore.DuplicateSuggestion) -> some View {
        Section {
            let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: RecapSpacing.small))
                                                      : AnyLayout(HStackLayout(alignment: .center, spacing: RecapSpacing.medium))
            layout {
                VStack(alignment: .leading, spacing: 2) {
                    Text(PersonDuplicateCard.text(other: duplicate.other.name)).font(.subheadline).foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(conversationCount(duplicate.other.conversations)).font(.footnote).foregroundStyle(.recapQuiet)
                }.frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityElement(children: .combine)
                Button("Merge…") { merging = model.mergeOptions(person: person, suggestion: duplicate) }
                    .buttonStyle(.bordered).buttonBorderShape(.capsule)
                    .frame(minHeight: RecapStyle.minimumTapTarget)
                    .accessibilityHint("Choose which name to keep. You can undo a merge.")
                    .accessibilityIdentifier("person.duplicate.merge")
            }.padding(.vertical, RecapSpacing.xSmall)
        }
    }

    /// Change 1: the latest three, then "All N"; one quiet line when there are none.
    private func recentSection(_ person: PeopleTopicsStore.PersonRow) -> some View {
        Section {
            if let rowsError, rows.isEmpty {
                ContentUnavailableView {
                    Label("Couldn’t Load Conversations", systemImage: "exclamationmark.triangle")
                } description: { Text(rowsError) } actions: {
                    Button("Try Again") { Task { await loadRows() } }
                }
            } else if rowsLoaded && rows.isEmpty {
                Text(PersonRecent.emptyLine(name: person.name, isSelf: person.isSelf))
                    .font(.subheadline).foregroundStyle(.recapQuiet)
                    .frame(maxWidth: .infinity, minHeight: RecapStyle.minimumTapTarget, alignment: .leading)
                    .accessibilityIdentifier("person.conversations.empty")
            }
            ForEach(PersonRecent.visible(rows)) { ConversationLinkRow(row: $0, inCard: true) }
            if PersonRecent.showsAll(rows.count) {
                NavigationLink {
                    PersonConversationsPage(model: model, personID: personID, name: person.name)
                } label: {
                    Text(PersonRecent.allTitle(rows.count)).foregroundStyle(Color.accentColor).frame(minHeight: RecapStyle.minimumTapTarget)
                }
                .accessibilityLabel("All \(conversationCount(rows.count))")
                .accessibilityIdentifier("person.conversations.all")
            }
        } header: {
            RecapSectionHeader("Recent", count: rowsLoaded && !rows.isEmpty ? rows.count : nil).textCase(nil)
        }
    }

    // MARK: Layer 2

    /// Change 4: "4 clips might be Theo · Review" only while clips wait, then the one Voice row. Record a voice sample,
    /// the samples and Unlink are on the Voice page.
    private func voiceSection(_ person: PeopleTopicsStore.PersonRow) -> some View {
        Section {
            if let title = PersonVoiceRows.reviewTitle(count: voice.checks.count, name: person.name, isSelf: person.isSelf) {
                NavigationLink {
                    VoicePage(name: person.name, model: voice, playback: TranscriptsModel.shared.playback, focusReview: true)
                } label: {
                    let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: RecapSpacing.xSmall))
                                                              : AnyLayout(HStackLayout(spacing: RecapSpacing.medium))
                    layout {
                        Text(title).foregroundStyle(.primary).frame(maxWidth: .infinity, alignment: .leading)
                        Text("Review").font(.subheadline.weight(.semibold)).foregroundStyle(Color.accentColor)
                            .padding(.horizontal, RecapSpacing.medium).padding(.vertical, 6)
                            .background(Color.accentColor.opacity(0.12), in: Capsule())
                    }.frame(minHeight: RecapStyle.minimumTapTarget)
                }
                .accessibilityElement(children: .combine)
                .accessibilityHint("Opens the voice page to check them")
                .accessibilityIdentifier("person.voice.review")
            }
            PersonVoiceSection(name: person.name, model: voice, playback: TranscriptsModel.shared.playback, showsChevron: false)
        }
    }

    // MARK: Layer 3

    /// Change 6: every action in one place. Labels in Title Case, as in the Settings redo.
    @ViewBuilder private func menuButton(_ item: PersonMenuItem, person: PeopleTopicsStore.PersonRow) -> some View {
        switch item {
        case .addDetail:
            Button { profileEditor.startAdding() } label: { Label("Add Detail", systemImage: "plus") }
        case .photo:
            Button { choosingPhoto = true } label: {
                Label(photos.source(for: person.id) == .none ? "Add Photo" : "Choose Photo", systemImage: "photo.on.rectangle")
            }
            .accessibilityIdentifier("person.photo.choose")
        case .rename:
            Button { newName = person.name; renaming = true } label: { Label("Rename", systemImage: "pencil") }
        case .merge:
            Button { picking = true } label: { Label("Merge With…", systemImage: "arrow.triangle.merge") }
        case .profileType:
            Button { showType() } label: { Label("Profile Type", systemImage: person.isPet ? "pawprint" : person.isAssistant ? "waveform.circle" : "person.crop.circle") }
                .accessibilityIdentifier("person.type")
        case .linkContact:
            Button { contact.pick() } label: { Label("Link Contact…", systemImage: "person.crop.circle.badge.plus") }
                .accessibilityIdentifier("person.contact.link")
        case .delete:
            Divider()
            Button(role: .destructive) { confirmDelete = true } label: { Label("Delete", systemImage: "trash") }
        }
    }

    // MARK: Photo (PPH1)

    @ViewBuilder private func photoActions(_ person: PeopleTopicsStore.PersonRow) -> some View {
        let source = photos.source(for: person.id)
        Button { choosingPhoto = true } label: {
            Label(source == .none ? "Add Photo" : "Choose Photo", systemImage: "photo.on.rectangle")
        }
        if source != .contact && photos.hasContactPhoto(person.id) {
            Button { useContactPhoto() } label: { Label("Use Contact Photo", systemImage: "person.crop.circle") }
                .accessibilityIdentifier("person.photo.contact")
        }
        if source != .none {
            Button(role: .destructive) { removePhoto() } label: { Label("Remove Photo", systemImage: "trash") }
                .accessibilityIdentifier("person.photo.remove")
        }
    }

    /// The pick is made small and square, then saved; a photo it replaced comes back with Undo.
    private func setPhoto(_ item: PhotosPickerItem) async {
        guard let data = try? await item.loadTransferable(type: Data.self) else {
            model.errorText = "Recap couldn’t read that photo. Try another one."
            return
        }
        guard let previous = await photos.set(data, for: personID) else {
            model.errorText = "Recap couldn’t use that photo. Try another one."
            return
        }
        if previous.row?.image != nil { model.show("Photo changed") { Task { await photos.restore(previous) } } }
    }

    private func removePhoto() {
        Task {
            guard let previous = await photos.remove(for: personID) else { return }
            model.show("Photo removed") { Task { await photos.restore(previous) } }
        }
    }

    private func useContactPhoto() {
        Task {
            guard let previous = await photos.useContactPhoto(for: personID) else { return }
            if previous.row?.image != nil { model.show("Using contact photo") { Task { await photos.restore(previous) } } }
        }
    }

    private func showType() {
        typeChoice = TypeChoice(voiceTags: (try? model.profiles?.voiceTagCount(person: personID)) ?? 0)
    }
    private func setKind(_ choice: ProfileTypeSheet.Choice) {
        guard let receipt = model.performProfile({ try $0.setKind(person: personID, choice == .pet ? .pet : .person,
                                                                  assistant: choice == .assistant) }) else { return }
        model.profileUndoable("Marked as \(choice.title.lowercased())", receipt)
        Task { await voice.reload() }
    }

    /// R41: what Ask made from this page, in a last section called Files.
    @ViewBuilder private var filesSection: some View {
        let files = ask.files.filter { $0.originPersonID == personID }
        if !files.isEmpty { Section("Files") { ForEach(files, id: \.uid) { AskFileCard(file: $0, model: ask) } } }
    }
    private struct TypeChoice: Identifiable {
        let voiceTags: Int
        let id = UUID()
    }
    private struct Request: Identifiable { let options: [MergeSheet.Option]; var id: [Int64] { options.map(\.id) } }
}

/// Change 3: the About paragraph as the page's lede, four lines, then More. "More" shows only when the paragraph is
/// cut; VoiceOver reads the whole paragraph either way.
private struct PersonLede: View {
    let text: String
    @State private var expanded = false
    @State private var fullHeight: CGFloat = 0
    @State private var shownHeight: CGFloat = 0
    var body: some View {
        VStack(alignment: .leading, spacing: RecapSpacing.xSmall) {
            Text(text).font(.body).foregroundStyle(.primary)
                .lineLimit(expanded ? nil : 4)
                .frame(maxWidth: .infinity, alignment: .leading)
                .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { shownHeight = $0 }
                .background(alignment: .top) {
                    Text(text).font(.body).fixedSize(horizontal: false, vertical: true).hidden()
                        .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { fullHeight = $0 }
                        .accessibilityHidden(true)
                }
                .accessibilityIdentifier("profile.summary.about")
            if !expanded && fullHeight > shownHeight + 1 {
                Button("More") { withAnimation { expanded = true } }
                    .buttonStyle(.borderless).frame(minHeight: RecapStyle.minimumTapTarget)
                    .accessibilityHint("Shows the whole paragraph")
            }
        }
    }
}
