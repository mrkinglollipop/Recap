import SwiftUI

/// What the Files tab's list offers beyond folders (Organize part 1). Nil rows are left out, so the plain folder list
/// still renders on its own (render tests).
struct FilesLibraryRows {
    var unfiledCount: Int
    var openUnfiled: () -> Void
    var openTag: (ColorTag) -> Void
    var editTags: () -> Void
    /// Colours in use on shown conversations, with their counts.
    var tags: [FilingIndex.TagCount]
    var madeByAskCount: Int?
    var openMadeByAsk: (() -> Void)?
}

/// Files tab: Not in a Folder and Bookmarked first, then Folders, then the tags in use, then what
/// Ask made, as one row. Collections are called Folders in the UI; storage keeps its names.
struct CollectionsView: View {
    let model: CollectionsModel
    let open: (CollectionsStore.Collection) -> Void
    let openBookmarks: () -> Void
    var library: FilesLibraryRows? = nil
    @State private var adding = false
    @State private var newName = ""
    @State private var renaming: CollectionsStore.Collection?
    @State private var deleting: CollectionsStore.Collection?
    var body: some View {
        List { RecapRows {
            Section {
                if let library {
                    Button(action: library.openUnfiled) {
                        CollectionRow(name: "Not in a Folder", symbol: "tray", count: library.unfiledCount)
                    }.buttonStyle(.plain).accessibilityIdentifier("files.unfiled")
                }
                Button(action: openBookmarks) {
                    CollectionRow(name: "Bookmarked", symbol: "bookmark.fill", count: model.bookmarks)
                }.buttonStyle(.plain).accessibilityIdentifier("collections.bookmarked")
            }
            Section {
                ForEach(model.collections) { collection in
                    Button { open(collection) } label: {
                        CollectionRow(name: collection.name, symbol: "folder", count: collection.conversations, color: collection.color,
                                      colorName: collection.color.map { model.tagName($0) })
                    }.buttonStyle(.plain)
                        .contextMenu {
                            Button("Rename", systemImage: "pencil") { newName = collection.name; renaming = collection }
                            FolderColorMenu(model: model, collection: collection)
                            Button("Delete", systemImage: "trash", role: .destructive) { deleting = collection }
                        }
                        .swipeActions { Button("Delete", role: .destructive) { deleting = collection } }
                        .accessibilityActions {
                            Button("Rename") { newName = collection.name; renaming = collection }
                            Button("Delete", role: .destructive) { deleting = collection }
                        }
                        .accessibilityIdentifier("files.folder.\(collection.id)")
                }
            } header: {
                if library != nil { Text("Folders") }
            }
            if let library {
                Section {
                    ForEach(library.tags) { entry in
                        Button { library.openTag(entry.tag) } label: {
                            CollectionRow(name: model.tagName(entry.tag), symbol: "circle.fill", count: entry.count, color: entry.tag, isTag: true)
                        }.buttonStyle(.plain).accessibilityIdentifier("files.tag.\(entry.tag.rawValue)")
                    }
                    Button(action: library.editTags) {
                        Text("Edit Tags…").frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(.rect)
                    }.accessibilityIdentifier("files.editTags")
                } header: { Text("Tags") }
                if let count = library.madeByAskCount, let openMadeByAsk = library.openMadeByAsk {
                    Section {
                        Button(action: openMadeByAsk) {
                            CollectionRow(name: "Made by Ask", symbol: "doc.richtext", count: count)
                        }.buttonStyle(.plain).accessibilityIdentifier("files.madeByAsk")
                    } header: { Text("Charts and documents") } footer: {
                        Text("Charts, sheets and documents you asked Ask to make.")
                    }
                }
            }
        } }.recapGroupedList().listStyle(.insetGrouped)
        .navigationTitle(library == nil ? "Folders" : "Files").navigationBarTitleDisplayMode(library == nil ? .inline : .large)
        .toolbar { ToolbarItem(placement: .primaryAction) {
            Button("New Folder", systemImage: "folder.badge.plus") { newName = ""; adding = true }
                .accessibilityIdentifier("files.newFolder")
        } }
        .alert("New Folder", isPresented: $adding) {
            TextField("Name", text: $newName)
            Button("Cancel", role: .cancel) {}
            Button("Add") { model.perform { try $0.create(name: newName) } }
        }
        .modifier(CollectionEditAlerts(model: model, renaming: $renaming, deleting: $deleting, name: $newName))
        .collectionErrors(model)
    }
}

private struct CollectionRow: View {
    let name: String
    let symbol: String
    let count: Int
    var color: ColorTag? = nil
    var colorName: String? = nil
    var isTag = false
    @Environment(\.dynamicTypeSize) private var typeSize
    var body: some View {
        Group {
            if typeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        if let color { Circle().fill(color.color).frame(width: 12, height: 12).accessibilityHidden(true) }
                        Text(name).foregroundStyle(.primary).fixedSize(horizontal: false, vertical: true)
                    }
                    Text(conversationCount(count)).font(.footnote).foregroundStyle(.recapQuiet)
                }.frame(maxWidth: .infinity, alignment: .leading)
            } else {
                HStack(spacing: 12) {
                    Image(systemName: symbol).foregroundStyle(isTag ? (color?.color ?? .accentColor) : .accentColor).frame(width: 28).accessibilityHidden(true)
                    Text(name).foregroundStyle(.primary).fixedSize(horizontal: false, vertical: true)
                    if !isTag, let color { Circle().fill(color.color).frame(width: 9, height: 9).accessibilityHidden(true) }
                    Spacer(minLength: 8)
                    Text("\(count)").foregroundStyle(.recapQuiet).monospacedDigit()
                    Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary).accessibilityHidden(true)
                }
            }
        }.frame(minHeight: 44)
            // The rows use the plain button style, which hits only drawn content: a tap in the gap between a short name
            // ("Work", "Bookmarked") and the count did nothing. The whole row opens its page, as Edit Tags… already does.
            .contentShape(.rect)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("\(isTag ? "Tag, " : "")\(name), \(conversationCount(count))")
            .accessibilityValue(colorName.map { "Holds everything tagged \($0)" } ?? "")
    }
}

struct CollectionEditAlerts: ViewModifier {
    let model: CollectionsModel
    @Binding var renaming: CollectionsStore.Collection?
    @Binding var deleting: CollectionsStore.Collection?
    @Binding var name: String
    var onDeleted: () -> Void = {}
    func body(content: Content) -> some View {
        content.alert("Rename Folder", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } }), presenting: renaming) { collection in
            TextField("Name", text: $name)
            Button("Cancel", role: .cancel) { renaming = nil }
            Button("Save") { model.perform { try $0.rename(collection.id, to: name) }; renaming = nil }
        }
        .alert("Delete “\(deleting?.name ?? "")”?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), presenting: deleting) { collection in
            Button("Cancel", role: .cancel) { deleting = nil }
            Button("Delete", role: .destructive) {
                if model.perform({ try $0.delete(collection.id) }) != nil { onDeleted() }
                deleting = nil
            }
        } message: { _ in Text("Its conversations and tags stay.") }
    }
}

struct CollectionPage<Cards: View>: View {
    let model: CollectionsModel
    let collection: CollectionsStore.Collection
    let onDeleted: () -> Void
    var selectionCount: Int? = nil
    @ViewBuilder let cards: () -> Cards
    @State private var renaming: CollectionsStore.Collection?
    @State private var deleting: CollectionsStore.Collection?
    @State private var name = ""
    var body: some View {
        cards()
            .navigationTitle(selectionCount.map { "\($0) Selected" } ?? collection.name).navigationBarTitleDisplayMode(.inline)
            .navigationSubtitle(selectionCount == nil ? subtitle : "")
            .toolbar {
                if selectionCount == nil {
                    ToolbarItem(placement: .primaryAction) {
                        Menu {
                            Button("Rename", systemImage: "pencil") { name = collection.name; renaming = collection }
                            FolderColorMenu(model: model, collection: collection)
                            Button("Delete Folder", systemImage: "trash", role: .destructive) { deleting = collection }
                        } label: { Label("More", systemImage: "ellipsis") }
                    }
                }
            }
            .modifier(CollectionEditAlerts(model: model, renaming: $renaming, deleting: $deleting, name: $name, onDeleted: onDeleted))
            .collectionErrors(model)
    }
    private var subtitle: String {
        conversationCount(collection.conversations) + (collection.color.map { " · everything tagged \(model.tagName($0))" } ?? "")
    }
}

/// Add to Folder (section D): where it already is, ticks, recent first, search past eight folders; for a selection,
/// "1 of 3" with a dash, and a tap adds only the missing ones.
struct ConversationCollectionsSheet: View {
    let model: CollectionsModel
    /// Every stored row represented by the one card. Ongoing cards can fold several rows together.
    let conversations: Set<Int64>
    var selectedConversations: Set<Int64>? = nil
    var onAdded: () -> Void = {}
    init(model: CollectionsModel, conversationID: Int64) {
        self.init(model: model, conversations: [conversationID])
    }
    init(model: CollectionsModel, conversations: Set<Int64>) {
        self.model = model; self.conversations = conversations
    }
    init(model: CollectionsModel, selectedConversations: Set<Int64>, onAdded: @escaping () -> Void) {
        self.model = model; conversations = selectedConversations
        self.selectedConversations = selectedConversations; self.onAdded = onAdded
    }
    @Environment(\.dismiss) private var dismiss
    @State private var adding = false
    @State private var name = ""
    @State private var search = ""
    private var chosen: Set<Int64> { conversations }
    var body: some View {
        let picker = selectedConversations == nil ? model.filing.picker(forCard: chosen) : model.filing.picker(for: chosen)
        NavigationStack {
            List { RecapRows {
                Section {
                    ForEach(picker.filtered(search)) { row in
                        if let collection = model.collection(row.folder.id) {
                            FolderPickerRow(model: model, picker: picker, row: row) { tap(row, collection) }
                        }
                    }
                } header: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(picker.summary).font(.subheadline).foregroundStyle(.primary).textCase(nil)
                            .fixedSize(horizontal: false, vertical: true).accessibilityIdentifier("folders.picker.summary")
                        if !picker.rows.isEmpty { Text("Recent first").font(.footnote).foregroundStyle(.recapQuiet).textCase(nil) }
                    }
                }
                Section { Button("New Folder…", systemImage: "folder.badge.plus") { name = ""; adding = true } }
            } }.recapGroupedList()
            .modifier(FolderPickerSearch(enabled: picker.showsSearch, text: $search))
            .navigationTitle(picker.isBatch ? "Add \(picker.count) to a Folder" : "Add to Folder").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Close", systemImage: "xmark") { dismiss() } } }
            .alert("New Folder", isPresented: $adding) {
                TextField("Name", text: $name)
                Button("Cancel", role: .cancel) {}
                Button("Add") {
                    if let selectedConversations {
                        if model.create(name: name, adding: selectedConversations) { onAdded(); dismiss() }
                    } else { model.perform { try $0.create(name: name, adding: conversations) } }
                }
            }
            .collectionErrors(model)
        }.presentationSizing(.form)
    }
    /// One conversation: a tap adds or removes at once (the bar has Close, not Done). A folder that holds it only by
    /// its colour asks before taking the tag off. A selection: a tap files the missing ones and closes, with Undo.
    private func tap(_ row: FilingPicker.Row, _ collection: CollectionsStore.Collection) {
        if let selectedConversations {
            if model.add(selectedConversations, to: collection) { onAdded(); dismiss() }
        } else {
            if row.state == .all { model.remove(conversations, from: collection.id) }
            else { model.perform { try $0.add(conversations: conversations, to: collection.id) } }
        }
    }
}

private struct FolderPickerRow: View {
    let model: CollectionsModel
    let picker: FilingPicker
    let row: FilingPicker.Row
    let action: () -> Void
    var body: some View {
        let inside = row.state == .all
        let badge = picker.badge(row)
        Button(action: action) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(row.folder.name).foregroundStyle(.primary).fixedSize(horizontal: false, vertical: true)
                    Text(detail).font(.footnote).foregroundStyle(.recapQuiet).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                if let badge { Text(badge).font(.footnote).foregroundStyle(.recapQuiet).monospacedDigit() }
                if case .partial = row.state {
                    Image(systemName: "minus").fontWeight(.semibold).foregroundStyle(Color.accentColor).accessibilityHidden(true)
                } else if inside {
                    Image(systemName: "checkmark").fontWeight(.semibold).foregroundStyle(Color.accentColor).accessibilityHidden(true)
                }
            }.frame(minHeight: 44).contentShape(.rect)
        }.buttonStyle(.plain).accessibilityAddTraits(inside ? .isSelected : [])
            .accessibilityLabel(row.folder.name)
            .accessibilityValue(spokenState(badge))
            .accessibilityIdentifier("folders.picker.\(row.folder.id)")
    }
    private var detail: String {
        let count = model.collection(row.folder.id)?.conversations ?? 0
        if let tag = row.onlyByColor { return "Tagged \(model.tagName(tag))" }
        return conversationCount(count)
    }
    private func spokenState(_ badge: String?) -> String {
        switch row.state {
        case .all: return row.onlyByColor.map { "In folder, tagged \(model.tagName($0))" } ?? "In folder"
        case .partial: return badge.map { "\($0) in folder" } ?? "Partly in folder"
        case .absent: return "Not in folder"
        }
    }
}

private struct FolderPickerSearch: ViewModifier {
    let enabled: Bool
    @Binding var text: String
    func body(content: Content) -> some View {
        if enabled {
            content.searchable(text: $text, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search folders")
        } else { content }
    }
}
