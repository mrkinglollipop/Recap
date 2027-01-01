import SwiftUI
import GRDB

/// PT1a: what the People and Topics screens share: the lists, the Undo toast and the error line.
/// Every edit goes through `PeopleTopicsStore`, the same operations Claude's edits use (MCP4p).
@MainActor final class PeopleTopicsModel: ObservableObject {
    @Published private(set) var people: [PeopleTopicsStore.PersonRow] = []
    @Published private(set) var topics: [PeopleTopicsStore.TopicRow] = []
    @Published private(set) var hidden: [PeopleTopicsStore.TopicRow] = []
    let toasts = FixToasts()
    @Published var errorText: String?
    /// Bumped by every edit refresh, so an open page reloads its own rows after the new rows are in place.
    @Published private(set) var revision = 0
    /// False until the lists have been read once, so screens don't claim an empty library while the read is in flight.
    @Published private(set) var loaded = false
    let store: PeopleTopicsStore?
    @Published private(set) var updatingSummaries: Set<Int64> = []
    /// PRF1: how far profile learning has read the recaps, for the People list's footer; nil until read.
    @Published private(set) var learning: ProfileLearning.Progress?
    @Published private(set) var learningPaused = false
    /// PRF3: pets Recap keeps hearing about that have no profile, for the People list's Pets section.
    @Published private(set) var petSuggestions: [PetSuggestions.Suggestion] = []
    let summaries: TopicSummaryService?
    /// TGRP1: draws topic groups when the owner taps Organize or Reorganize; nil without a database.
    let grouper: TopicGrouper?
    /// The groups waiting for the owner's OK in the preview sheet.
    @Published var groupProposal: TopicGroupProposal?
    @Published private(set) var organizing = false
    @Published var tidyProposal: TopicTidy.Proposal?
    @Published private(set) var tidying = false
    @Published private(set) var canUndoTidy = false
    private var loadSequence = 0
    /// Bumped by edits and explicit reloads, so a read started before them cannot overwrite newer rows.
    private var loadVersion = 0
    /// Start order of the newest read whose rows were applied.
    private var publishedSequence = 0
    /// Photo invalidation requested by an accepted read; injectable for tests.
    var photoRefresh: @MainActor () -> Void = { PersonPhotoLibrary.shared.refresh() }
    /// Snapshot reader; injectable for tests that hold one read open to control completion order.
    var snapshotReader: @MainActor (PeopleTopicsStore) async -> PeopleTopicsSnapshot = { await PeopleTopicsModel.readSnapshot($0) }
    init(database: RecapDatabase?, summaries: TopicSummaryService? = nil, grouper: TopicGrouper? = nil) {
        store = database.map { PeopleTopicsStore(database: $0) }
        self.summaries = summaries ?? database.flatMap { db in
            (try? AccountSettings(database: db)).map { defaults in
                let personal = CloudTopicSummaryClient(defaults: defaults)
                return TopicSummaryService(database: db, defaults: defaults,
                                           client: HostedSummaryRouter.wrap(personal, database: db, defaults: defaults))
            }
        }
        self.grouper = grouper ?? database.flatMap { db in
            (try? AccountSettings(database: db)).map { defaults in
                let personal = CloudTopicSummaryClient(defaults: defaults)
                return TopicGrouper(database: db, defaults: defaults,
                                    client: HostedSummaryRouter.wrap(personal, database: db, defaults: defaults))
            }
        }
        footnoteObserver = NotificationCenter.default.addObserver(forName: FootnotePeople.addedNotification, object: nil, queue: .main) { [weak self] note in
            guard let added = note.userInfo?["added"] as? [FootnotePeople.Added], !added.isEmpty else { return }
            MainActor.assumeIsolated { self?.footnoteAdded(added) }
        }
    }
    deinit { if let footnoteObserver { NotificationCenter.default.removeObserver(footnoteObserver) } }
    nonisolated(unsafe) private var footnoteObserver: NSObjectProtocol?

    /// Footnote voices: people named in Footnote just joined People. Undo deletes them (with their link, so the server
    /// stops naming them); Delete's own Undo can still bring them back.
    func footnoteAdded(_ added: [FootnotePeople.Added]) {
        refreshAfterEdit()
        show(FootnotePeople.toastText(added)) { [weak self] in
            self?.perform { _ = try $0.deletePeople(ids: added.map(\.personID)) }
        }
    }

    /// TGRP1: one call, then the preview; nothing changes until the owner applies it.
    func organizeTopics() async {
        guard let grouper, !organizing, !tidying, tidyProposal == nil else { return }
        organizing = true
        defer { organizing = false }
        do { groupProposal = try await grouper.proposal() }
        catch { errorText = error.localizedDescription }
    }

    func tidyTopics() async {
        guard let grouper, !organizing, !tidying, groupProposal == nil, tidyProposal == nil else { return }
        tidying = true
        defer { tidying = false }
        do { tidyProposal = try await TopicTidy.proposal(using: grouper) }
        catch TopicGrouper.Failure.disabled { errorText = "Turn off On-Device Only to tidy topics." }
        catch TopicGrouper.Failure.invalidReply { errorText = "Couldn’t tidy topics. Try again." }
        catch TopicGrouper.Failure.tooFew { errorText = "Nothing to tidy yet." }
        catch { errorText = error.localizedDescription }
    }

    /// Keep a failed review open so a conflicting name can be corrected in place.
    func applyTidy(_ proposal: TopicTidy.Proposal) async throws {
        guard let store, !tidying, proposal.canApply else { return }
        tidying = true
        defer { tidying = false }
        try await store.database.queue.write { try store.applyTidy($0, proposal: proposal) }
        tidyProposal = nil
        await refreshAfterEditAndWait()
        show("Merged \(proposal.affected) topics into \(proposal.results)") { [weak self] in
            Task { await self?.undoTidy() }
        }
    }

    func undoTidy() async {
        guard let store, !tidying else { return }
        tidying = true
        defer { tidying = false }
        toasts.dismiss()
        do { try await store.database.queue.write { try store.undoTidy($0) } }
        catch { errorText = Self.tidyMessage(error) }
        await refreshAfterEditAndWait()
    }

    static func tidyMessage(_ error: Error) -> String {
        switch error {
        case PeopleTopicsStore.EditError.nameTaken: return "That name is already in use."
        case PeopleTopicsStore.EditError.emptyName: return "Type a name."
        case TopicTidy.Failure.changed: return error.localizedDescription
        default: return "Try again."
        }
    }

    func applyGroups(_ proposal: TopicGroupProposal) {
        groupProposal = nil
        guard let undo = perform({ try $0.applyGroups(proposal) }) else { return }
        undoable("Organized into \(proposal.groups.count) groups", undo)
    }
    /// Read off the main thread: the count checks each waiting conversation's recording rules.
    func refreshLearning() async {
        guard let database = store?.database else { return }
        let value = await Task.detached(priority: .utility) { () -> (ProfileLearning.Progress?, Bool, [PetSuggestions.Suggestion]) in
            let progress = try? database.queue.read { try ProfileLearning.progress($0) }
            let paused = (try? AccountSettings(database: database))?.bool(forKey: "processing.onDeviceOnly") ?? false
            let pets = (try? database.queue.read { try PetSuggestions.suggestions($0) }) ?? []
            return (progress, paused, pets)
        }.value
        guard !Task.isCancelled else { return }
        if learning != value.0 { learning = value.0 }
        if learningPaused != value.1 { learningPaused = value.1 }
        if petSuggestions != value.2 { withAnimation { petSuggestions = value.2 } }
    }

    /// PRF3 Add: the pet joins People, and the conversations that named it are read again for its details. Undo deletes it.
    func addPet(_ suggestion: PetSuggestions.Suggestion) {
        guard let store, let profiles else { return }
        let stamp = Int64(Date().timeIntervalSince1970 * 1000)
        guard let added = perform({ _ in try store.database.queue.write { db in
            try PetSuggestions.add(db, suggestion, people: store, profiles: profiles, now: stamp)
        } }) else { return }
        petSuggestions.removeAll { $0.key == suggestion.key }
        // Someone already has the name (added since the row was shown): nothing changes, the stale row just goes.
        guard let id = added else { return }
        show("Added \(suggestion.name)") { [weak self] in
            guard let self else { return }
            self.perform { try $0.deletePeople(ids: [id]) }
            try? store.database.queue.write { try PetSuggestions.cancelRereads($0, conversations: suggestion.conversations) }
            Task { await self.refreshLearning() }
        }
    }

    /// PRF3 Not a Pet: the name is never offered again, with Undo.
    func dismissPet(_ suggestion: PetSuggestions.Suggestion) {
        guard let database = store?.database else { return }
        let stamp = Int64(Date().timeIntervalSince1970 * 1000)
        do { try database.queue.write { try PetSuggestions.dismiss($0, key: suggestion.key, now: stamp) } }
        catch { errorText = error.localizedDescription; return }
        withAnimation { petSuggestions.removeAll { $0.key == suggestion.key } }
        show("Won’t suggest \(suggestion.name) again") { [weak self] in
            try? database.queue.write { try PetSuggestions.undoDismiss($0, key: suggestion.key) }
            Task { await self?.refreshLearning() }
        }
    }

    func updateSummary(_ id: Int64) async {
        guard let summaries, updatingSummaries.insert(id).inserted else { return }
        defer { updatingSummaries.remove(id); refreshAfterEdit() }
        do { try await summaries.regenerate(topic: id) }
        catch { errorText = error.localizedDescription }
    }


    func reload() {
        loadSequence += 1
        guard let store else { return }
        loadVersion += 1
        let request = loadSequence
        let value = PeopleTopicsSnapshot(store: store)
        publishedSequence = request
        publish(value, refreshPhotos: true, bumpsRevision: true)
    }

    /// Screen transitions never wait synchronously on the DatabaseQueue. Edits read the shared lists off main too;
    /// `placingTopics`: only the Topics list, the one screen that shows groups, files new topics into them.
    func reloadForPresentation(placingTopics: Bool = false) async {
        let version = loadVersion
        guard await reloadSnapshot(expectedVersion: version, ignoringCancellation: false, refreshPhotos: true, bumpsRevision: true) else { return }
        await refreshLearning()
        if placingTopics, !Task.isCancelled { await placeNewTopics() }
    }

    /// Reads the shared lists off main. A read started before an edit cannot publish after it, and a read finishing after
    /// a newer same-version read already published leaves those newer rows alone. Returns true when the lists match its
    /// version (it published them or a newer same-version read already did), so later steps such as topic placement
    /// still run after losing to a newer same-version read.
    @discardableResult
    func reloadSnapshot(expectedVersion: Int, ignoringCancellation: Bool, refreshPhotos: Bool, bumpsRevision: Bool) async -> Bool {
        guard let store, expectedVersion == loadVersion else { return false }
        loadSequence += 1
        let request = loadSequence
        let value = await snapshotReader(store)
        if !ignoringCancellation, Task.isCancelled { return false }
        guard expectedVersion == loadVersion else { return false }
        guard request > publishedSequence else {
            // A newer same-version read (topic placement) already published these rows, but the edit's photo invalidation still matters.
            if refreshPhotos { photoRefresh() }
            return true
        }
        publishedSequence = request
        publish(value, refreshPhotos: refreshPhotos, bumpsRevision: bumpsRevision)
        return true
    }

    private static func readSnapshot(_ store: PeopleTopicsStore) async -> PeopleTopicsSnapshot {
        await Task.detached(priority: .userInitiated) { PeopleTopicsSnapshot(store: store) }.value
    }

    private func publish(_ value: PeopleTopicsSnapshot, refreshPhotos: Bool, bumpsRevision: Bool) {
        if people != value.people { people = value.people }
        if topics != value.topics { topics = value.topics }
        if hidden != value.hidden { hidden = value.hidden }
        if canUndoTidy != value.canUndoTidy { canUndoTidy = value.canUndoTidy }
        loaded = true
        if bumpsRevision { revision += 1 }
        // PPH1: a merge or delete moves or removes a photo; the faces read again (off main, only when changed).
        if refreshPhotos { photoRefresh() }
    }

    /// Edits are committed on the main actor. Read the shared lists off main and bump `revision` when the new rows are
    /// in place, as before. The read is allowed to finish even if the initiating screen task cancels.
    private func refreshAfterEdit() {
        guard let version = beginEditRefresh() else { return }
        Task { [weak self] in
            _ = await self?.reloadSnapshot(expectedVersion: version, ignoringCancellation: true, refreshPhotos: true, bumpsRevision: true)
        }
    }

    private func refreshAfterEditAndWait() async {
        guard let version = beginEditRefresh() else { return }
        _ = await reloadSnapshot(expectedVersion: version, ignoringCancellation: true, refreshPhotos: true, bumpsRevision: true)
    }

    private func beginEditRefresh() -> Int? {
        guard store != nil else { return nil }
        loadVersion += 1
        return loadVersion
    }

    /// One placement at a time: overlapping runs each compared the whole backlog again.
    private static var placing = false
    /// TGRP1: a topic made since the last Organize joins the group it reads most like (on the phone, no AI call).
    /// The result is shown even if the screen's task was cancelled meanwhile: the model outlives it (Topics and People
    /// share one), so the list must not keep the pre-placement rows.
    private func placeNewTopics() async {
        guard let store, !Self.placing else { return }
        Self.placing = true
        defer { Self.placing = false }
        let moved = await Task.detached(priority: .utility) { (try? store.placeUngroupedTopics(using: TopicGroupPlacer.shared)) ?? 0 }.value
        guard moved > 0 else { return }
        // Placement changes the database too: a newer edit must win, and a cancelled screen task must not hide it.
        _ = await reloadSnapshot(expectedVersion: loadVersion, ignoringCancellation: true, refreshPhotos: false, bumpsRevision: true)
    }

    func duplicateSuggestion(_ personID: Int64) -> PeopleTopicsStore.DuplicateSuggestion? {
        try? store?.duplicateSuggestion(person: personID)
    }

    func mergeOptions(person: PeopleTopicsStore.PersonRow, suggestion: PeopleTopicsStore.DuplicateSuggestion) -> [MergeSheet.Option] {
        mergeOptions(people: [person, suggestion.other])
    }

    func mergeOptions(people candidates: [PeopleTopicsStore.PersonRow]) -> [MergeSheet.Option] {
        let preferred = try? store?.preferredMergePerson(among: candidates.map(\.id))
        return candidates.sorted {
            if ($0.id == preferred) != ($1.id == preferred) { return $0.id == preferred }
            if $0.conversations != $1.conversations { return $0.conversations > $1.conversations }
            return $0.id < $1.id
        }.map { .init(id: $0.id, title: $0.name, subtitle: conversationCount($0.conversations), isSelf: $0.isSelf) }
    }

    /// Runs one edit, refreshes off main, and says so if it could not be done.
    @discardableResult func perform<T>(_ work: (PeopleTopicsStore) throws -> T) -> T? {
        guard let store else { return nil }
        do {
            let value = try work(store)
            refreshAfterEdit()
            return value
        } catch PeopleTopicsStore.EditError.nameTaken { errorText = "That name is already in use."
        } catch PeopleTopicsStore.EditError.emptyName { errorText = "Type a name."
        } catch PeopleTopicsStore.EditError.isSelf { errorText = "That one is you."
        } catch let error as ProfileStore.ProfileError { errorText = Self.message(error)
        } catch { errorText = "Try again." }
        refreshAfterEdit()
        return nil
    }

    /// PRF1: the profile store, on the same database as `store`.
    var profiles: ProfileStore? { store.map { ProfileStore(database: $0.database) } }

    /// Runs one profile change, refreshes off main, and says so if it could not be done.
    @discardableResult func performProfile<T>(_ work: (ProfileStore) throws -> T) -> T? {
        guard let profiles else { return nil }
        do {
            let value = try work(profiles)
            refreshAfterEdit()
            return value
        } catch let error as ProfileStore.ProfileError { errorText = Self.message(error)
        } catch { errorText = "Try again." }
        refreshAfterEdit()
        return nil
    }

    /// Applied already; the toast offers Undo, which puts back exactly what the change touched.
    func profileUndoable(_ text: String, _ receipt: ProfileStore.Receipt) {
        show(text) { [weak self] in self?.performProfile { try $0.undo(receipt) } }
    }

    private static func message(_ error: ProfileStore.ProfileError) -> String {
        switch error {
        case .emptyValue: return "Type a value."
        case .isSelf: return "That one is you."
        case .kindsDiffer: return "Mark both as people or both as pets first."
        case .petHasNoVoice: return "A pet has no voice."
        case .changed: return "This changed since. Your newer changes stay."
        case .notFound, .sameEntity: return "Try again."
        }
    }

    func show(_ text: String, undo: (@MainActor () -> Void)? = nil) {
        toasts.show(FixToast(title: text, undo: undo.map { action in { @MainActor in action() } }), seconds: 7)
    }

    func undoable(_ text: String, _ undo: PeopleTopicsStore.Undo) {
        show(text) { [weak self] in self?.perform { try $0.undo(undo) } }
    }
}

/// One read of the shared People and Topics lists, all on the same background hop.
struct PeopleTopicsSnapshot {
    let people: [PeopleTopicsStore.PersonRow]
    let topics: [PeopleTopicsStore.TopicRow]
    let hidden: [PeopleTopicsStore.TopicRow]
    let canUndoTidy: Bool

    init(store: PeopleTopicsStore) {
        people = (try? store.people()) ?? []
        topics = (try? store.topics()) ?? []
        hidden = (try? store.topics(hidden: true)) ?? []
        canUndoTidy = (try? store.hasTidyReceipt()) ?? false
    }
}

private struct PeopleTopicsKey: EnvironmentKey { static let defaultValue: PeopleTopicsModel? = nil }
extension EnvironmentValues {
    /// Set by `AskRoot`; absent in screens built outside it (previews, tests).
    var peopleTopics: PeopleTopicsModel? {
        get { self[PeopleTopicsKey.self] }
        set { self[PeopleTopicsKey.self] = newValue }
    }
}

/// "1 conversation", "14 conversations".
func conversationCount(_ count: Int) -> String { count == 1 ? "1 conversation" : "\(count) conversations" }

/// "Today", "Yesterday", "Mon, Nov 9" for a millisecond timestamp.
func dayLabel(_ milliseconds: Int64) -> String {
    let date = Date(timeIntervalSince1970: Double(milliseconds) / 1000)
    let calendar = Calendar.current
    if calendar.isDateInToday(date) { return "Today" }
    if calendar.isDateInYesterday(date) { return "Yesterday" }
    return date.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day())
}

extension View {
    func editToast(_ model: PeopleTopicsModel, bottomPadding: CGFloat = 12, enabled: Bool = true) -> some View {
        modifier(FixToastHost(toasts: model.toasts, bottomPadding: bottomPadding, enabled: enabled, identifier: "edit.toast"))
            .alert("Couldn’t save", isPresented: Binding(get: { enabled && model.errorText != nil }, set: { if !$0 { model.errorText = nil } })) {
                Button("OK", role: .cancel) { }
            } message: { Text(model.errorText ?? "") }
    }
}

/// One conversation row on a person or topic page: its title and day, opening the recap when it is on screen.
/// `inCard`: the person page's rows, which share one card with separators (person profile refinement); otherwise each
/// row is its own card, as on a topic page. A gist that only repeats the title is left out either way.
struct ConversationLinkRow: View {
    let row: PeopleTopicsStore.ConversationRow
    var inCard = false
    private var title: String { row.title.isEmpty ? "Conversation" : row.title }
    private var meta: String {
        "\(dayLabel(row.startTime)) · \(Date(timeIntervalSince1970: Double(row.startTime) / 1000).formatted(date: .omitted, time: .shortened)) · \(max(1, (row.endTime - row.startTime) / 60_000)) min"
    }
    private var gist: String { ConversationGist.shown(title: title, gist: row.gist) }
    var body: some View {
        if inCard {
            NavigationLink {
                RecapOpening(conversationID: row.id)
            } label: {
                // D4: title first, then time and length, then the gist in two lines.
                VStack(alignment: .leading, spacing: RecapSpacing.xSmall) {
                    Text(title).font(.headline).foregroundStyle(.primary).lineLimit(2)
                    Text(meta).font(.subheadline).foregroundStyle(.recapQuiet).monospacedDigit()
                    if !gist.isEmpty { Text(gist).font(.subheadline).foregroundStyle(.recapQuiet).lineLimit(2) }
                }.padding(.vertical, RecapSpacing.xSmall).frame(maxWidth: .infinity, minHeight: RecapStyle.minimumTapTarget, alignment: .leading)
            }
            .navigationLinkIndicatorVisibility(.hidden)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("person.conversation.\(row.id)")
        } else {
            NavigationLink {
                RecapOpening(conversationID: row.id)
            } label: {
                RecapCard(meta: meta, title: title, gist: gist, surface: .grouped)
            }.buttonStyle(.plain)
                .navigationLinkIndicatorVisibility(.hidden)
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
                .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                .accessibilityElement(children: .combine)
        }
    }
}

private struct RecapOpening: View {
    let conversationID: Int64
    @ObservedObject private var transcripts = TranscriptsModel.shared
    private var conversation: RecapConversation? {
        #if DEBUG
        if PerformanceLibrary.requested {
            return PerformanceLibrary.shared.conversations.first { $0.conversationID == conversationID }
        }
        #endif
        return transcripts.conversations.first { $0.conversationID == conversationID }
    }
    var body: some View {
        if let conversation {
            RecapView(conversation: conversation, playback: transcripts.playback,
                      onDelete: { ranges in try await transcripts.deleteRecap(conversation, ranges: ranges) })
        } else {
            ContentUnavailableView("Recap not loaded", systemImage: "waveform").background(Color.recapBackground)
        }
    }
}

/// The round letter beside a name. It drops out at accessibility text sizes, so the names keep the row.
struct Avatar: View {
    let name: String
    var personID: Int64? = nil
    var isSelf = false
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
        if typeSize.isAccessibilitySize && !large && !header {
            EmptyView()
        } else if let image = photos.image(for: personID) {
            // PPH1: the person's photo, or their contact's, takes the letter's place.
            PersonPhotoCircle(image: image, size: size)
        } else {
            Text(String(name.trimmingCharacters(in: .whitespaces).first.map { String($0).uppercased() } ?? "?"))
                .font(header ? .title.bold() : large ? .largeTitle.bold() : .headline)
                .foregroundStyle(speakerColor(personID: personID, isMe: isSelf))
                .frame(width: size, height: size)
                .background(speakerColor(personID: personID, isMe: isSelf).opacity(RecapStyle.avatarOpacity), in: Circle())
                .accessibilityHidden(true)
        }
    }
}

/// "Keep the name": the choice sheet for merging two or more people or topics.
struct MergeSheet: View {
    struct Option: Identifiable { let id: Int64; let title: String; let subtitle: String; var isSelf = false }
    let noun: String
    let options: [Option]
    let onMerge: (Int64) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var keep: Int64
    init(noun: String, options: [Option], onMerge: @escaping (Int64) -> Void) {
        self.noun = noun; self.options = options; self.onMerge = onMerge
        _keep = State(initialValue: options.first?.id ?? 0)
    }
    var body: some View {
        NavigationStack {
            List { RecapRows {
                Section {
                    ForEach(options) { option in
                        Button { keep = option.id } label: {
                            HStack(spacing: 12) {
                                if noun == "people" { Avatar(name: option.title, personID: option.id, isSelf: option.isSelf) }
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(option.title).foregroundStyle(Color.primary)
                                    Text(option.subtitle).font(.subheadline).foregroundStyle(.recapQuiet)
                                }
                                Spacer(minLength: 8)
                                if keep == option.id { Image(systemName: "checkmark").foregroundStyle(Color.accentColor).accessibilityHidden(true) }
                            }
                        }.buttonStyle(.plain).accessibilityAddTraits(keep == option.id ? .isSelected : [])
                    }
                } header: { Text("Keep the name") } footer: {
                    if noun == "people" {
                        Text("Name after merge: \(options.first { $0.id == keep }?.title ?? ""). Conversations, saved voices and corrections stay together. You can undo this merge.")
                            .accessibilityIdentifier("merge.survivor")
                    } else {
                        Text("Conversations move to \(options.first { $0.id == keep }?.title ?? "it").")
                    }
                }
                Section {
                    Button { dismiss(); onMerge(keep) } label: { Text(noun == "people" ? "Merge into \(options.first { $0.id == keep }?.title ?? "")" : "Merge").font(.headline).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, minHeight: 36) }
                        .buttonStyle(.borderedProminent).listRowInsets(EdgeInsets()).listRowBackground(Color.clear)
                        .accessibilityIdentifier("merge.confirm")
                }
            } }.recapGroupedList().navigationTitle("Merge \(options.count) \(noun)").navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel", systemImage: "xmark", role: .cancel) { dismiss() } } }
        }.presentationDetents(typeSize.isAccessibilitySize ? [.large] : [.medium, .large])
    }
}

/// "Merge with…": pick the other one first; the keep-which-name sheet follows.
struct PickOtherSheet: View {
    let title: String
    let options: [MergeSheet.Option]
    let onPick: (MergeSheet.Option) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""
    var body: some View {
        NavigationStack {
            List(options.filter { search.isEmpty || $0.title.localizedCaseInsensitiveContains(search) }) { option in
                Button { dismiss(); onPick(option) } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(option.title).foregroundStyle(Color.primary)
                        Text(option.subtitle).font(.subheadline).foregroundStyle(.recapQuiet)
                    }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }.buttonStyle(.plain)
            }.overlay { if options.isEmpty { ContentUnavailableView("Nothing to merge with", systemImage: "arrow.triangle.merge") } }
                .searchable(text: $search, prompt: "Search")
                .navigationTitle(title).navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel", systemImage: "xmark", role: .cancel) { dismiss() } } }
        }
    }
}
