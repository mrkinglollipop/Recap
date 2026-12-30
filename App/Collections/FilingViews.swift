import SwiftUI
import UIKit

/// Organize part 1: subtle dots and a folder glyph in the row's time line, never a coloured edge.
/// Colour is never the only signal: VoiceOver names the tags, and menus mark state by shape.
extension ColorTag {
    var color: Color { Color(uiColor: uiColor) }
    var uiColor: UIColor {
        switch self {
        case .red: .systemRed
        case .orange: .systemOrange
        case .yellow: .systemYellow
        case .green: .systemGreen
        case .blue: .systemBlue
        case .purple: .systemPurple
        case .gray: .systemGray
        }
    }
}

/// A folder drawn in Recap's line style (not the stock symbol): a body with a tab on its upper left.
struct FolderGlyphShape: Shape {
    func path(in rect: CGRect) -> Path {
        let tabHeight = rect.height * 0.2, radius = min(rect.width, rect.height) * 0.16
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.maxY - radius))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + radius))
        path.addQuadCurve(to: CGPoint(x: rect.minX + radius, y: rect.minY), control: CGPoint(x: rect.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.minX + rect.width * 0.34, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.minX + rect.width * 0.44, y: rect.minY + tabHeight))
        path.addLine(to: CGPoint(x: rect.maxX - radius, y: rect.minY + tabHeight))
        path.addQuadCurve(to: CGPoint(x: rect.maxX, y: rect.minY + tabHeight + radius), control: CGPoint(x: rect.maxX, y: rect.minY + tabHeight))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - radius))
        path.addQuadCurve(to: CGPoint(x: rect.maxX - radius, y: rect.maxY), control: CGPoint(x: rect.maxX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX + radius, y: rect.maxY))
        path.addQuadCurve(to: CGPoint(x: rect.minX, y: rect.maxY - radius), control: CGPoint(x: rect.minX, y: rect.maxY))
        path.closeSubpath()
        return path
    }
}

/// One folder, or a stacked pair for several. No number on the row; the names are one tap away.
struct FolderGlyph: View {
    var stacked = false
    var tint: Color
    var background: Color
    @ScaledMetric(relativeTo: .subheadline) private var height: CGFloat = 9
    var body: some View {
        let width = height * 1.3, line = max(1, height / 8)
        ZStack(alignment: .bottomLeading) {
            if stacked {
                FolderGlyphShape().stroke(tint.opacity(0.75), lineWidth: line)
                    .frame(width: width, height: height).offset(x: height * 0.3, y: -height * 0.3)
            }
            FolderGlyphShape().fill(background)
                .overlay(FolderGlyphShape().stroke(tint, lineWidth: line))
                .frame(width: width, height: height)
        }
        .frame(width: width + (stacked ? height * 0.3 : 0), height: height + (stacked ? height * 0.3 : 0), alignment: .bottomLeading)
        .accessibilityHidden(true)
    }
}

/// Up to three tag dots, overlapped by a hairline of the row's own colour, as Finder draws them.
struct TagDots: View {
    let tags: [ColorTag]
    var background: Color
    @ScaledMetric(relativeTo: .subheadline) private var size: CGFloat = 8
    var body: some View {
        HStack(spacing: -size * 0.3) {
            ForEach(tags) { tag in
                Circle().fill(tag.color).frame(width: size, height: size)
                    .overlay(Circle().stroke(background, lineWidth: 1))
            }
        }.accessibilityHidden(true)
    }
}

/// The row's whole signal, for the time line. Draws nothing for an unfiled, untagged row.
struct RowFilingSignal: View {
    let signal: RowSignal
    var selected = false
    var body: some View {
        let background = Color(uiColor: .recapGroupedCard)
        if !signal.isEmpty {
            HStack(spacing: 4) {
                if !signal.dots.isEmpty { TagDots(tags: signal.dots, background: background) }
                if signal.folderCount > 0 {
                    FolderGlyph(stacked: signal.folderCount > 1, tint: .recapQuiet, background: background)
                }
            }.accessibilityHidden(true)
        }
    }
}

/// The organize actions every conversation menu starts with (the hold menu and the recap's ⋯): Bookmark · Folder · Topic
/// in one compact row, then Colour. An iPhone-width menu holds six palette cells and treats a swipe on them as a tap.
/// Colour opens `TagSheet`, where all seven dots fit in one horizontally scrollable row.
struct ConversationOrganizeItems: View {
    let conversation: RecapConversation
    let fixer: ConversationFixer?
    let collections: CollectionsModel?
    let topics: PeopleTopicsModel?
    let addToFolder: () -> Void
    let moveToTopic: () -> Void
    let colour: () -> Void
    var body: some View {
        if conversation.conversationID != nil, fixer != nil || collections != nil || topics != nil {
            ControlGroup {
                if let fixer { ConversationBookmarkButton(conversation: conversation, fixer: fixer) }
                if collections != nil {
                    // A menu row shows its title ("Folder"); VoiceOver hears what it does, as on the row's own action.
                    Button(action: addToFolder) { Label("Folder", systemImage: "folder.badge.plus") }
                        .accessibilityLabel("Add to Folder…")
                }
                if topics != nil {
                    Button(action: moveToTopic) { Label("Topic", systemImage: "tag") }
                        .accessibilityLabel("Move to Topic")
                }
            }
        }
        if let collections, conversation.conversationID != nil, !conversation.rowIDs.isEmpty {
            TagMenuButton(model: collections, conversations: Set(conversation.rowIDs), action: colour)
        }
        if let fixer, conversation.conversationID != nil, conversation.importID == nil, !conversation.rowIDs.isEmpty {
            ImportanceMenu(conversation: conversation, fixer: fixer)
        }
    }
}

/// IMP1: the Importance row, with the owner's mark under its title like Colour. Matters keeps the conversation shown;
/// Not Important folds it into the quiet line. Choosing the checked one clears it. Recap learns from these marks.
struct ImportanceMenu: View {
    let conversation: RecapConversation
    let fixer: ConversationFixer
    var body: some View {
        Menu {
            choice("Matters", mark: ConversationImportance.matters)
            choice("Not Important", mark: ConversationImportance.noise)
        } label: {
            Label {
                Text("Importance")
                if let current = conversation.importanceTitle { Text(current) }
            } icon: { Image(systemName: "exclamationmark.circle") }
        }
        .accessibilityLabel("Importance")
        .accessibilityValue(conversation.importanceTitle ?? "Not marked")
    }
    private func choice(_ title: String, mark: String) -> some View {
        let checked: Bool = conversation.ownerSignal == mark
        return Button { Task { await fixer.setImportance(conversation, mark) } } label: {
            if checked { Label(title, systemImage: "checkmark") } else { Text(title) }
        }
    }
}

/// The Colour row in a menu, with the colours it has now under its title.
struct TagMenuButton: View {
    let model: CollectionsModel
    let conversations: Set<Int64>
    let action: () -> Void
    var body: some View {
        let current = TagSheet.current(model, conversations)
        Button(action: action) {
            Label {
                Text("Color")
                Text(current)
            } icon: { Image(systemName: "circle.lefthalf.filled") }
        }
        .accessibilityLabel("Color")
        .accessibilityValue(current)
    }
}

/// What the Colour sheet is open for: one card's stored rows, or a selection.
struct TagTarget: Identifiable, Equatable {
    let conversations: Set<Int64>
    var id: [Int64] { conversations.sorted() }
}

/// Presents the Colour sheet for whichever menu asked for it.
struct TagSheetHost: ViewModifier {
    let model: CollectionsModel?
    @Binding var target: TagTarget?
    func body(content: Content) -> some View {
        content.sheet(item: $target) { target in
            if let model { TagSheet(model: model, conversations: target.conversations) }
        }
    }
}

/// A small sheet: the colours it has now, then the seven dots in one row that scrolls sideways. A tap adds the colour (or
/// takes it off when all of them have it) and closes the sheet, as the menu's colour row did; the Undo toast is behind it.
struct TagSheet: View {
    let model: CollectionsModel
    let conversations: Set<Int64>
    @Environment(\.dismiss) private var dismiss
    @State private var height: CGFloat = 0
    var body: some View {
        VStack(alignment: .leading, spacing: RecapSpacing.small) {
            HStack(alignment: .firstTextBaseline) {
                Text("Color").font(.headline).accessibilityAddTraits(.isHeader)
                Spacer(minLength: RecapSpacing.small)
                Button("Done", systemImage: "xmark", role: .close) { dismiss() }.labelStyle(.iconOnly).accessibilityIdentifier("tags.done")
            }
            .padding(.horizontal, RecapSpacing.page)
            Text(Self.current(model, conversations))
                .font(.subheadline).foregroundStyle(.recapQuiet).fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, RecapSpacing.page)
                .accessibilityIdentifier("tags.current")
            TagScrollRow(model: model, conversations: conversations) { dismiss() }
        }
        .padding(.top, RecapSpacing.section).padding(.bottom, RecapSpacing.medium)
        // Its own height, whatever the sheet offers: the detent is set from this, so measuring the space the sheet
        // already gives would keep a too-short first detent and clip the dots (large text especially).
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { height = $0 }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("tags.sheet")
        .presentationDetents([.height(max(height, 120))])
        .presentationDragIndicator(.visible)
        .presentationSizing(.form.fitted(horizontal: false, vertical: true))
    }
    /// "Red and Blue", "Red; Blue on 2 of 3", or "No color".
    static func current(_ model: CollectionsModel, _ conversations: Set<Int64>) -> String {
        var all: [String] = [], some: [String] = []
        for tag in ColorTag.allCases {
            switch model.filing.coverage(tag, conversations) {
            case .all: all.append(model.tagName(tag))
            case .partial(let count): some.append("\(model.tagName(tag)) on \(count) of \(conversations.count)")
            case .absent: break
            }
        }
        let parts = (all.isEmpty ? [] : [FilingWords.join(all)]) + some
        return parts.isEmpty ? "No color" : parts.joined(separator: "; ")
    }
}

/// The seven colours in one row, Red first, that scrolls sideways when it does not fit (a narrow screen, large text);
/// the next dot showing at the edge says there is more. Each dot is a 44-point target named for VoiceOver.
struct TagScrollRow: View {
    let model: CollectionsModel
    let conversations: Set<Int64>
    let chose: () -> Void
    @ScaledMetric(relativeTo: .body) private var dot: CGFloat = 22
    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: RecapSpacing.xSmall) {
                ForEach(ColorTag.allCases) { tag in
                    let state = model.filing.coverage(tag, conversations)
                    Button {
                        model.toggle(tag, on: conversations)
                        chose()
                    } label: {
                        Image(systemName: Self.symbol(state))
                            .font(.system(size: dot, weight: .semibold))
                            .foregroundStyle(tag.color)
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(model.tagName(tag))
                    .accessibilityValue(Self.spoken(state, count: conversations.count))
                    .accessibilityIdentifier("tag.\(tag.rawValue)")
                }
            }
            .padding(.horizontal, RecapSpacing.page - RecapSpacing.small)
        }
        .scrollIndicators(.hidden)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Colors")
        .accessibilityIdentifier("tags.row")
    }
    /// State shows by shape too, not only colour: a tick for all, a dash for some.
    static func symbol(_ state: FilingPicker.State) -> String {
        switch state {
        case .absent: "circle.fill"
        case .partial: "minus.circle.fill"
        case .all: "checkmark.circle.fill"
        }
    }
    static func spoken(_ state: FilingPicker.State, count: Int) -> String {
        switch state {
        case .absent: "Not tagged"
        case .partial(let some): "\(some) of \(count) tagged"
        case .all: "Tagged"
        }
    }
}

/// The recap's "filed" line under the title: folder chips, then tag chips. Unfiled and untagged: nothing at all.
struct RecapFiledLine: View {
    let model: CollectionsModel
    let conversations: [Int64]
    let openFolder: (CollectionsStore.Collection) -> Void
    var openTag: ((ColorTag) -> Void)? = nil
    var body: some View {
        let ids = Set(conversations.flatMap { model.filing.folderIDs(containing: $0) })
        let folders = model.collections.filter { ids.contains($0.id) }
        let tags = model.filing.tags(rows: conversations)
        if !folders.isEmpty || !tags.isEmpty {
            ChipFlow(spacing: RecapSpacing.small) {
                ForEach(folders) { folder in
                    Button { openFolder(folder) } label: { Chip(folder.name, systemImage: "folder") }
                        .buttonStyle(.plain).accessibilityIdentifier("recap.collection.\(folder.id)")
                        .accessibilityHint("Opens this folder")
                }
                ForEach(tags) { tag in
                    let chip = TagChip(name: model.tagName(tag), tag: tag)
                    if let openTag {
                        Button { openTag(tag) } label: { chip }.buttonStyle(.plain)
                            .accessibilityHint("Shows everything tagged \(model.tagName(tag))")
                    } else { chip }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Filed")
            .accessibilityIdentifier("recap.filed")
        }
    }
}

/// The shared chip with the tag's colour as its dot (44 pt target); VoiceOver reads "Tag, Work".
struct TagChip: View {
    let name: String
    let tag: ColorTag
    var body: some View {
        Chip(name, speakerColor: tag.color)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Tag, \(name)")
    }
}

/// A folder's one colour: None or one of the seven, in the folder's ⋯ menu.
struct FolderColorMenu: View {
    let model: CollectionsModel
    let collection: CollectionsStore.Collection
    var body: some View {
        Menu {
            Picker("Color", selection: Binding(get: { collection.color }, set: { model.setColor($0, for: collection) })) {
                Text("None").tag(ColorTag?.none)
                ForEach(ColorTag.allCases) { tag in
                    Label(model.tagName(tag), systemImage: "circle.fill").tint(tag.color).tag(ColorTag?.some(tag))
                }
            }
        } label: {
            Label {
                Text("Color")
                Text(collection.color.map { "Holds everything tagged \(model.tagName($0))" } ?? "None")
            } icon: { Image(systemName: "circle.lefthalf.filled") }
        }
        .accessibilityLabel("Color")
        .accessibilityValue(collection.color.map { model.tagName($0) } ?? "None")
        .accessibilityIdentifier("folder.color")
    }
}

/// Files › Tags › Edit Tags: the seven names, how many each holds, which folders file each automatically, and whether
/// rows show the dots.
struct EditTagsView: View {
    let model: CollectionsModel
    /// Shown cards (each card's rows), so counts match what the lists show.
    let shown: [[Int64]]
    @AccountFlag(TagRowSetting.key) private var showOnRows = true
    @State private var editing: ColorTag?
    @State private var name = ""
    var body: some View {
        let counts = Dictionary(uniqueKeysWithValues: model.filing.tagCounts(shown).map { ($0.tag, $0.count) })
        List { RecapRows {
            Section {
                ForEach(ColorTag.allCases) { tag in
                    Button { name = model.filing.names.isNamed(tag) ? model.tagName(tag) : ""; editing = tag } label: {
                        EditTagRow(tag: tag, name: model.tagName(tag), count: counts[tag] ?? 0,
                                   files: model.filing.folders(colored: tag).map(\.name))
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint("Renames this tag")
                    .accessibilityIdentifier("tags.edit.\(tag.rawValue)")
                }
            } footer: {
                Text("A tag without a name goes by its color.")
            }
            Section {
                Toggle("Show Tags on Rows", isOn: $showOnRows).accessibilityIdentifier("tags.showOnRows")
            } footer: {
                Text("Dots still show on each recap.")
            }
        } }.recapGroupedList()
        .navigationTitle("Tags").navigationBarTitleDisplayMode(.inline)
        .alert("Name Tag", isPresented: Binding(get: { editing != nil }, set: { if !$0 { editing = nil } }), presenting: editing) { tag in
            TextField(tag.defaultName, text: $name)
            Button("Cancel", role: .cancel) { editing = nil }
            Button("Save") { model.renameTag(tag, to: name); editing = nil }
        } message: { tag in Text("Leave it empty to call it \(tag.defaultName).") }
        .collectionErrors(model)
    }
}

private struct EditTagRow: View {
    let tag: ColorTag
    let name: String
    let count: Int
    let files: [String]
    @Environment(\.dynamicTypeSize) private var typeSize
    var body: some View {
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6)) : AnyLayout(HStackLayout(spacing: 12))
        layout {
            Circle().fill(tag.color).frame(width: 14, height: 14).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(name).foregroundStyle(.primary).fixedSize(horizontal: false, vertical: true)
                if !files.isEmpty {
                    Text("Files into " + FilingWords.join(files)).font(.footnote).foregroundStyle(.recapQuiet)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if !typeSize.isAccessibilitySize { Spacer(minLength: 8) }
            Text("\(count)").foregroundStyle(.recapQuiet).monospacedDigit()
        }
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(.rect)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(name + (name == tag.defaultName ? "" : ", \(tag.defaultName)"))
        .accessibilityValue(([conversationCount(count)] + (files.isEmpty ? [] : ["files into " + FilingWords.join(files)])).joined(separator: ", "))
    }
}

/// "Show Tags on Rows" (Edit Tags): the owner's display choice, an account setting (`AccountFlag`), so Restore keeps it.
enum TagRowSetting {
    static let key = "organize.showTagsOnRows"
}
