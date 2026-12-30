import Foundation

/// Organize, part 1: the owner's seven colour tags, as in Finder. Storage spells it `color`.
enum ColorTag: String, CaseIterable, Identifiable, Hashable, Codable {
    case red, orange, yellow, green, blue, purple, gray
    var id: String { rawValue }
    /// What an unnamed tag is called.
    var defaultName: String {
        switch self {
        case .red: "Red"
        case .orange: "Orange"
        case .yellow: "Yellow"
        case .green: "Green"
        case .blue: "Blue"
        case .purple: "Purple"
        case .gray: "Grey"
        }
    }
    /// The SQL CHECK list every tag column uses.
    static let sqlList = allCases.map { "'\($0.rawValue)'" }.joined(separator: ",")
}

/// The owner's names for the seven tags. A tag with no name is called by its colour.
struct TagNames: Equatable {
    enum EditError: Error, Equatable { case nameTaken }
    static let maximumLength = 30
    private(set) var custom: [ColorTag: String]
    init(_ custom: [ColorTag: String] = [:]) {
        var kept: [ColorTag: String] = [:]
        for (tag, raw) in custom { if let name = Self.clean(raw, for: tag) { kept[tag] = name } }
        self.custom = kept
    }
    func name(_ tag: ColorTag) -> String { custom[tag] ?? tag.defaultName }
    func isNamed(_ tag: ColorTag) -> Bool { custom[tag] != nil }
    /// Trimmed, inner whitespace collapsed, at most `maximumLength` characters. Nil means "call it by its color": an
    /// empty name, or the colour's own name typed back in.
    static func clean(_ raw: String, for tag: ColorTag) -> String? {
        let words = raw.split(whereSeparator: { $0.isWhitespace || $0.isNewline })
        let name = String(words.joined(separator: " ").prefix(maximumLength))
        guard !name.isEmpty, name.caseInsensitiveCompare(tag.defaultName) != .orderedSame else { return nil }
        return name
    }
    /// The stored name after an edit, or nil to clear it. Two tags never share a name (VoiceOver and the menus would
    /// read them the same), including another tag's colour name.
    func validated(_ raw: String, for tag: ColorTag) throws -> String? {
        let name = Self.clean(raw, for: tag)
        let shown = name ?? tag.defaultName
        if ColorTag.allCases.contains(where: { $0 != tag && self.name($0).caseInsensitiveCompare(shown) == .orderedSame }) {
            throw EditError.nameTaken
        }
        return name
    }
    /// "Work", "Work and Kids", "Work, Kids and Health".
    func list(_ tags: [ColorTag]) -> String { FilingWords.join(tags.map(name)) }
}

enum FilingWords {
    static func join(_ words: [String]) -> String {
        switch words.count {
        case 0: return ""
        case 1: return words[0]
        default: return words.dropLast().joined(separator: ", ") + " and " + words[words.count - 1]
        }
    }
    static func folders(_ count: Int) -> String { count == 1 ? "1 folder" : "\(count) folders" }
}

/// Show up to three tag dots, then a folder glyph (stacked for several), in the time line.
/// Unfiled, untagged rows show nothing. Colour is not the only signal: `spoken` names the tags.
struct RowSignal: Equatable {
    static let maximumDots = 3
    let tags: [ColorTag]
    let folderCount: Int
    static let none = RowSignal(tags: [], folderCount: 0)
    var dots: [ColorTag] { Array(tags.prefix(Self.maximumDots)) }
    var isEmpty: Bool { tags.isEmpty && folderCount == 0 }
    /// "Tagged Work, in 2 folders"; "Tagged Work and Kids"; "In 1 folder"; nil when there is nothing to say.
    func spoken(_ names: TagNames) -> String? {
        let folders = folderCount > 0 ? "in " + FilingWords.folders(folderCount) : nil
        guard !tags.isEmpty else { return folders.map { $0.prefix(1).uppercased() + $0.dropFirst() } }
        return (["Tagged " + names.list(tags)] + [folders].compactMap { $0 }).joined(separator: ", ")
    }
}

/// A folder can include every conversation tagged with its colour, plus what was filed by hand.
/// Derive the membership rather than copying it, so untagging and recolouring need no bookkeeping.
struct FilingIndex: Equatable {
    struct Folder: Equatable, Identifiable, Hashable {
        let id: Int64
        let name: String
        let color: ColorTag?
        let createdAt: Int64
        /// The last time anything was filed here by hand (`collection_item.added_at`); the picker's "Recent first".
        let lastFiledAt: Int64?
    }
    /// Why a conversation is in a folder.
    enum Reason: Equatable {
        case filed
        case tagged(ColorTag)
        case both(ColorTag)
        var color: ColorTag? {
            switch self {
            case .filed: nil
            case .tagged(let tag), .both(let tag): tag
            }
        }
    }
    let folders: [Folder]
    let names: TagNames
    private let filed: [Int64: Set<Int64>]
    private let tagged: [Int64: Set<ColorTag>]
    private let byColor: [ColorTag: Set<Int64>]
    private let byID: [Int64: Folder]
    static let empty = FilingIndex(folders: [], filed: [], tags: [], names: TagNames())

    init(folders: [Folder], filed: [(folder: Int64, conversation: Int64)], tags: [(conversation: Int64, tag: ColorTag)], names: TagNames) {
        self.folders = folders; self.names = names
        let known = Set(folders.map(\.id))
        var filedMap: [Int64: Set<Int64>] = [:]
        for link in filed where known.contains(link.folder) { filedMap[link.conversation, default: []].insert(link.folder) }
        var tagMap: [Int64: Set<ColorTag>] = [:]
        for link in tags { tagMap[link.conversation, default: []].insert(link.tag) }
        var colorMap: [ColorTag: Set<Int64>] = [:]
        for folder in folders { if let color = folder.color { colorMap[color, default: []].insert(folder.id) } }
        self.filed = filedMap; tagged = tagMap; byColor = colorMap
        byID = Dictionary(uniqueKeysWithValues: folders.map { ($0.id, $0) })
    }

    func folder(_ id: Int64) -> Folder? { byID[id] }
    /// In the fixed colour order, so dots never shuffle.
    func tags(_ conversation: Int64) -> [ColorTag] { tags(rows: [conversation]) }
    func tags<S: Sequence>(rows: S) -> [ColorTag] where S.Element == Int64 {
        var found = Set<ColorTag>()
        for row in rows { found.formUnion(tagged[row] ?? []) }
        return ColorTag.allCases.filter(found.contains)
    }
    func hasTag(_ tag: ColorTag, _ conversation: Int64) -> Bool { tagged[conversation]?.contains(tag) == true }
    /// Every folder the conversation is in, by hand or by colour.
    func folderIDs(containing conversation: Int64) -> Set<Int64> {
        var ids = filed[conversation] ?? []
        for tag in tagged[conversation] ?? [] { ids.formUnion(byColor[tag] ?? []) }
        return ids
    }
    func folders(containing conversation: Int64) -> [Folder] {
        let ids = folderIDs(containing: conversation)
        return folders.filter { ids.contains($0.id) }
    }
    func contains(_ conversation: Int64, in folder: Int64) -> Bool { reason(conversation, in: folder) != nil }
    func reason(_ conversation: Int64, in folder: Int64) -> Reason? {
        let byHand = filed[conversation]?.contains(folder) == true
        let color = byID[folder]?.color.flatMap { hasTag($0, conversation) ? $0 : nil }
        switch (byHand, color) {
        case (true, nil): return .filed
        case (true, let tag?): return .both(tag)
        case (false, let tag?): return .tagged(tag)
        case (false, nil): return nil
        }
    }
    func isFiled(_ conversation: Int64) -> Bool { !folderIDs(containing: conversation).isEmpty }
    /// A card that holds several rows (an ongoing talk's parts) is filed when any part is.
    func isFiled<S: Sequence>(rows: S) -> Bool where S.Element == Int64 { rows.contains { isFiled($0) } }
    func contains<S: Sequence>(rows: S, in folder: Int64) -> Bool where S.Element == Int64 { rows.contains { contains($0, in: folder) } }

    /// The row's signal. Inside a folder, that folder is left out of the count (the page already says it).
    func signal<S: Sequence>(rows: S, excluding folder: Int64? = nil, showTags: Bool = true) -> RowSignal where S.Element == Int64 {
        let rows = Array(rows)
        var ids = Set<Int64>()
        for row in rows { ids.formUnion(folderIDs(containing: row)) }
        if let folder { ids.remove(folder) }
        return RowSignal(tags: showTags ? tags(rows: rows) : [], folderCount: ids.count)
    }

    /// The live "Not in a Folder" list: the cards given (already Home's shown list) that no folder holds.
    func notInAFolder<Card>(_ cards: [Card], rows: (Card) -> [Int64]) -> [Card] {
        cards.filter { !isFiled(rows: rows($0)) }
    }

    /// The Add to Folder picker for one conversation or a selection.
    func picker(for conversations: Set<Int64>) -> FilingPicker {
        picker(for: conversations, foldedCard: false)
    }

    /// The Add to Folder picker for one displayed card. An ongoing card can represent several stored rows, but it is
    /// in a folder as one card when any of those rows is in it.
    func picker(forCard conversations: Set<Int64>) -> FilingPicker {
        picker(for: conversations, foldedCard: true)
    }

    private func picker(for conversations: Set<Int64>, foldedCard: Bool) -> FilingPicker {
        let rows = folders.sorted(by: Self.recentFirst).map { folder -> FilingPicker.Row in
            let inside = conversations.filter { contains($0, in: folder.id) }
            let byHand = inside.filter { filed[$0]?.contains(folder.id) == true }
            let state: FilingPicker.State = inside.isEmpty ? .absent :
                (foldedCard || inside.count == conversations.count) ? .all : .partial(inside.count)
            // Only the colour keeps the contained rows here: a tap cannot take them out by hand.
            let onlyByColor = !inside.isEmpty && byHand.isEmpty ? folder.color : nil
            return FilingPicker.Row(folder: folder, state: state, onlyByColor: onlyByColor)
        }
        let filedCount = conversations.filter { isFiled($0) }.count
        let summary: String
        if foldedCard || conversations.count == 1 {
            let names = folders.filter { contains(rows: conversations, in: $0.id) }.map(\.name)
            summary = names.isEmpty ? "Not in a folder yet" : "In " + FilingWords.join(names)
        } else if filedCount == 0 {
            summary = "None of the \(conversations.count) is in a folder"
        } else if filedCount == conversations.count {
            summary = "Each of the \(conversations.count) is already in a folder"
        } else {
            summary = "\(filedCount) of \(conversations.count) are already in a folder"
        }
        return FilingPicker(count: foldedCard ? 1 : conversations.count, summary: summary, rows: rows)
    }
    /// "Recent first": the folder filed into last, then the newest folder.
    static func recentFirst(_ a: Folder, _ b: Folder) -> Bool {
        switch (a.lastFiledAt, b.lastFiledAt) {
        case let (x?, y?) where x != y: return x > y
        case (.some, nil): return true
        case (nil, .some): return false
        default: return (a.createdAt, a.id) > (b.createdAt, b.id)
        }
    }

    /// A colour across a selection: none, some (a dash) or all of them.
    func coverage(_ tag: ColorTag, _ conversations: Set<Int64>) -> FilingPicker.State {
        let count = conversations.filter { hasTag(tag, $0) }.count
        return count == 0 ? .absent : count == conversations.count ? .all : .partial(count)
    }
    /// A tap on a colour: gives it to all of them unless all already have it, which takes it off all of them.
    func tapAdds(_ tag: ColorTag, _ conversations: Set<Int64>) -> Bool { coverage(tag, conversations) != .all }
    /// The folders that file this colour automatically, by name.
    func folders(colored tag: ColorTag) -> [Folder] { folders.filter { $0.color == tag } }
    /// Colours in use on the cards given (each card's rows; the Files tab lists only these), with how many cards carry each.
    func tagCounts(_ cards: [[Int64]]) -> [TagCount] {
        var counts: [ColorTag: Int] = [:]
        for card in cards { for tag in tags(rows: card) { counts[tag, default: 0] += 1 } }
        return ColorTag.allCases.compactMap { tag in counts[tag].map { TagCount(tag: tag, count: $0) } }
    }
    struct TagCount: Equatable, Identifiable {
        let tag: ColorTag
        let count: Int
        var id: ColorTag { tag }
    }
}

struct FilingPicker: Equatable {
    enum State: Equatable { case absent, partial(Int), all }
    struct Row: Equatable, Identifiable {
        let folder: FilingIndex.Folder
        let state: State
        /// Set when every one of them is here only because it carries the folder's colour.
        let onlyByColor: ColorTag?
        var id: Int64 { folder.id }
    }
    /// Search appears once there are more than this many folders.
    static let searchThreshold = 8
    let count: Int
    let summary: String
    let rows: [Row]
    var isBatch: Bool { count > 1 }
    var showsSearch: Bool { rows.count > Self.searchThreshold }
    /// "1 of 3" beside a folder that holds some of a selection.
    func badge(_ row: Row) -> String? {
        guard isBatch, case .partial(let inside) = row.state else { return nil }
        return "\(inside) of \(count)"
    }
    func filtered(_ query: String) -> [Row] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return rows }
        return rows.filter { $0.folder.name.localizedCaseInsensitiveContains(query) }
    }
}
