import SwiftUI
import Observation
import GRDB

/// Folders (stored as collections) and colour tags. Folder contents are derived (`FilingIndex`): what was filed by hand
/// plus whatever carries the folder's colour right now.
@MainActor @Observable final class CollectionsModel {
    private(set) var collections: [CollectionsStore.Collection] = []
    private(set) var memberships: [CollectionsStore.Membership] = []
    private(set) var bookmarks = 0
    private(set) var filing = FilingIndex.empty
    var errorText: String?
    /// "Remove from Folder" on a conversation that is there because of its colour: the confirmation that offers to take
    /// the tag off (`collectionErrors` presents it).
    var colorRemoval: ColorRemoval?
    let store: CollectionsStore
    let toasts: FixToasts
    struct ColorRemoval: Identifiable, Equatable {
        /// Every stored row represented by the card. Ongoing conversations can fold several rows into one card.
        let conversations: Set<Int64>
        let folder: CollectionsStore.Collection
        let tag: ColorTag
        var id: String { "\(conversations.sorted())-\(folder.id)" }
    }
    init(database: RecapDatabase, toasts: FixToasts = .shared) {
        store = CollectionsStore(database: database); self.toasts = toasts
        reload()
    }
    func reload() {
        do {
            let (snapshot, count) = try store.database.queue.read { db in (try CollectionsStore.snapshot(db), try CollectionsStore.bookmarkCount(db)) }
            apply(snapshot); bookmarks = count
        }
        catch { errorText = "Couldn’t load folders. Try again." }
    }
    private func apply(_ value: CollectionsStore.Snapshot) {
        collections = value.collections; memberships = value.memberships
        filing = value.filing
    }
    func observe() async {
        // OBS1: the bookmark count watches itself, at most one update every 2 s.
        let bookmarkWatch = Task { [weak self, queue = store.database.queue] in
            do {
                for try await count in CollectionsStore.bookmarkCountObservation.removeDuplicates().values(in: queue) {
                    guard !Task.isCancelled, let self else { return }
                    if self.bookmarks != count { self.bookmarks = count }
                    try await Task.sleep(for: .seconds(2))
                }
            } catch { }
        }
        defer { bookmarkWatch.cancel() }
        let observation = ValueObservation.tracking { db in try CollectionsStore.snapshot(db) }.removeDuplicates()
        do {
            for try await value in observation.values(in: store.database.queue) {
                guard !Task.isCancelled else { return }
                apply(value)
            }
        } catch is CancellationError { }
        catch { errorText = "Couldn’t load folders. Try again." }
    }
    var names: TagNames { filing.names }
    func tagName(_ tag: ColorTag) -> String { filing.names.name(tag) }
    /// In the folder by hand or by its colour.
    func contains(_ conversation: Int64, in collection: Int64) -> Bool { filing.contains(conversation, in: collection) }
    func collections(for conversation: Int64) -> [CollectionsStore.Collection] {
        let ids = filing.folderIDs(containing: conversation)
        return collections.filter { ids.contains($0.id) }
    }
    func collection(_ id: Int64) -> CollectionsStore.Collection? { collections.first { $0.id == id } }
    @discardableResult func perform<T>(_ work: (CollectionsStore) throws -> T) -> T? {
        do { let value = try work(store); reload(); return value }
        catch CollectionsStore.EditError.emptyName { errorText = "Type a name." }
        catch CollectionsStore.EditError.nameTaken { errorText = "That name is already in use." }
        catch TagNames.EditError.nameTaken { errorText = "Another tag already has that name." }
        catch { errorText = "Couldn’t save. Try again." }
        return nil
    }
    @discardableResult func add(_ conversations: Set<Int64>, to collection: CollectionsStore.Collection) -> Bool {
        let missing = conversations.filter { !filing.contains($0, in: collection.id) }
        guard !missing.isEmpty else { return true }
        guard let changed = perform({ try $0.add(conversations: missing, to: collection.id) }) else { return false }
        membershipToast(changed, collection: collection.id, added: true, title: "Filed \(missing.count) in \(collection.name)")
        return true
    }
    @discardableResult func create(name: String, adding conversations: Set<Int64>) -> Bool {
        guard let (id, changed) = perform({ try $0.create(name: name, adding: conversations) }) else { return false }
        membershipToast(changed, collection: id, added: true, title: "Filed \(conversations.count) in \(collection(id)?.name ?? name)")
        return true
    }
    /// Hand links go; a conversation that carries the folder's colour stays, and the toast says why.
    @discardableResult func remove(_ conversations: Set<Int64>, from collection: CollectionsStore.Collection) -> Bool {
        guard let changed = perform({ try $0.remove(conversations: conversations, from: collection.id) }) else { return false }
        let staying = conversations.filter { filing.contains($0, in: collection.id) }.count
        let detail = staying > 0 ? collection.color.map { "\(staying) \(staying == 1 ? "stays" : "stay"): tagged \(tagName($0))" } : nil
        toasts.show(FixToast(title: "Removed \(changed.count) from \(collection.name)", detail: detail, undo: { [weak self] in
            self?.perform { try $0.undoMembership(changed, in: collection.id, added: false) }
        }))
        return true
    }
    private func membershipToast(_ changed: [Int64: Int64], collection: Int64, added: Bool, title: String) {
        toasts.show(FixToast(title: title, undo: { [weak self] in
            self?.perform { try $0.undoMembership(changed, in: collection, added: added) }
        }))
    }
    /// One card's "Remove from Folder". A card may fold several stored rows; all of them must leave together.
    func remove(_ conversations: Set<Int64>, from collection: Int64) {
        if let folder = self.collection(collection), let tag = folder.color,
           conversations.contains(where: { filing.hasTag(tag, $0) }) {
            colorRemoval = ColorRemoval(conversations: conversations, folder: folder, tag: tag)
            return
        }
        guard let changed = perform({ try $0.remove(conversations: conversations, from: collection) }), !changed.isEmpty else { return }
        toasts.show(FixToast(title: "Removed from Folder", undo: { [weak self] in
            self?.perform { try $0.undoMembership(changed, in: collection, added: false) }
        }))
    }
    func remove(_ conversation: Int64, from collection: Int64) { remove([conversation], from: collection) }
    /// The confirmed colour removal: the hand link (if any) and the tag, with one Undo for both.
    func confirm(_ removal: ColorRemoval) {
        colorRemoval = nil
        guard let filed = perform({ try $0.remove(conversations: removal.conversations, from: removal.folder.id) }) else { return }
        guard let changed = perform({ try $0.setTag(removal.tag, false, conversations: removal.conversations) }) else { return }
        toasts.show(FixToast(title: "Removed from \(removal.folder.name)", detail: "\(tagName(removal.tag)) tag removed", undo: { [weak self] in
            self?.perform { (store: CollectionsStore) throws -> Void in
                try store.undoTag(changed, tag: removal.tag, added: false)
                try store.undoMembership(filed, in: removal.folder.id, added: false)
            }
        }))
    }

    // MARK: - Tags

    /// A tap on a colour for one conversation or a selection: adds it to all of them unless all have it already, which
    /// takes it off all of them.
    func toggle(_ tag: ColorTag, on conversations: Set<Int64>) {
        guard !conversations.isEmpty else { return }
        setTag(tag, filing.tapAdds(tag, conversations), on: conversations)
    }
    func setTag(_ tag: ColorTag, _ on: Bool, on conversations: Set<Int64>) {
        guard let changed = perform({ try $0.setTag(tag, on, conversations: conversations) }), !changed.isEmpty else { return }
        let name = tagName(tag)
        let count = changed.count == 1 ? "" : " \(changed.count)"
        let title = on ? "Tagged\(count) \(name)" : "Removed \(name)" + (changed.count == 1 ? "" : " from \(changed.count)")
        let filesInto = on ? filing.folders(colored: tag).map(\.name) : []
        let detail = filesInto.isEmpty ? nil : "In " + FilingWords.join(filesInto)
        toasts.show(FixToast(title: title, detail: detail, undo: { [weak self] in
            self?.perform { try $0.undoTag(changed, tag: tag, added: on) }
        }))
    }
    /// A folder's colour. Everything tagged it is in the folder at once.
    func setColor(_ tag: ColorTag?, for collection: CollectionsStore.Collection) {
        guard let previous = perform({ try $0.setColor(tag, collection: collection.id) }), previous != tag else {
            return
        }
        let title = tag.map { "\(collection.name) holds everything tagged \(tagName($0))" } ?? "\(collection.name) has no color"
        toasts.show(FixToast(title: title, undo: { [weak self] in
            self?.perform { _ = try $0.setColor(previous, collection: collection.id) }
        }))
    }
    @discardableResult func renameTag(_ tag: ColorTag, to name: String) -> Bool {
        perform { try $0.renameTag(tag, to: name) } != nil
    }
}

private struct CollectionsKey: EnvironmentKey { static let defaultValue: CollectionsModel? = nil }
extension EnvironmentValues {
    var collections: CollectionsModel? {
        get { self[CollectionsKey.self] }
        set { self[CollectionsKey.self] = newValue }
    }
}

extension View {
    func collectionErrors(_ model: CollectionsModel) -> some View {
        alert("Couldn’t save", isPresented: Binding(get: { model.errorText != nil }, set: { if !$0 { model.errorText = nil } })) {
            Button("OK", role: .cancel) { model.errorText = nil }
        } message: { Text(model.errorText ?? "") }
            .confirmationDialog(model.colorRemoval.map { "Remove from \($0.folder.name)?" } ?? "",
                                isPresented: Binding(get: { model.colorRemoval != nil }, set: { if !$0 { model.colorRemoval = nil } }),
                                titleVisibility: .visible, presenting: model.colorRemoval) { removal in
                Button("Remove \(model.tagName(removal.tag)) Tag", role: .destructive) { model.confirm(removal) }
                Button("Cancel", role: .cancel) { model.colorRemoval = nil }
            } message: { removal in
                Text("It is tagged \(model.tagName(removal.tag)), and everything tagged \(model.tagName(removal.tag)) is in \(removal.folder.name). Taking the tag off removes it.")
            }
    }
}

/// Destinations live in the list column; opening a folder keeps the current detail beside it. The Files tab's own list
/// is the root there (`unfiled`, `tag` and `editTags` are pushed from it).
enum CollectionsDestination: Hashable { case list, collection(Int64), bookmarked, hidden, shared, unfiled, tag(ColorTag), editTags }
