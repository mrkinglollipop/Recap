import Foundation

/// Which line the open recap scrolls to and marks. Wall-clock, never a chunk id (R1).
struct RecapLineFocus: Equatable {
    let segmentID: Int64?
    let startMilliseconds: Int64
    /// Bumped on every search open. Two opens of the same hit are different focuses, so a view that restarts its
    /// scroll when the focus changes scrolls again for the second open.
    var request: Int = 0
}

/// How a transcript line is drawn: the playing line wins over the line a search opened.
enum RecapLineEmphasis: Equatable {
    case playing, marked, none
    static func of(isPlaying: Bool, isMarked: Bool) -> RecapLineEmphasis { isPlaying ? .playing : isMarked ? .marked : .none }
}

/// Finding the Home recap that holds a search hit, and the line inside it.
enum SearchOpening {
    /// The Home conversation that holds a hit, or nil. Home's cards come from the older grouping, not the
    /// `conversation` table, so a hit is matched by what Home holds:
    /// 1. an import hit opens its `import-<uid>` card, or nothing; it never falls through to a time match (R118);
    /// 2. a line the card holds, by segment and start (this finds a zero-length last line at a card's end);
    /// 3. the card whose span holds the line's instant. A non-nil id that matches no card makes `reconcile` run only its time match.
    static func conversation(segmentID: Int64?, startMilliseconds: Int64, importUID: String?,
                             in conversations: [RecapConversation]) -> RecapConversation? {
        if let importUID {
            return RecapSelection.reconcile(id: "import-" + importUID, span: nil, in: conversations)
        }
        if let segmentID, let held = conversations.first(where: { $0.importID == nil && $0.lines.contains { matches($0, segmentID, startMilliseconds) } }) {
            return held
        }
        return RecapSelection.reconcile(id: "search", span: RecapSelection.Span(start: startMilliseconds, end: startMilliseconds), in: conversations)
    }
    /// The focus after Home reconciled its selection: kept while the same recap stays open (a refresh of the list
    /// must not drop the line a search just opened), dropped when the selection changed or went away.
    static func focusAfterSync(_ focus: RecapLineFocus?, previousID: String?, currentID: String?) -> RecapLineFocus? {
        guard let currentID, currentID == previousID else { return nil }
        return focus
    }
    /// The line to mark: the one with the same segment and start, else the first line with that start alone.
    static func focusedLine(in lines: [TranscriptChunk], focus: RecapLineFocus?) -> TranscriptChunk.ID? {
        guard let focus else { return nil }
        let exact = focus.segmentID.flatMap { segment in lines.first { matches($0, segment, focus.startMilliseconds) } }
        return (exact ?? lines.first { startMilliseconds($0) == focus.startMilliseconds })?.id
    }
    private static func startMilliseconds(_ line: TranscriptChunk) -> Int64 { Int64((line.start * 1000).rounded()) }
    private static func matches(_ line: TranscriptChunk, _ segmentID: Int64, _ start: Int64) -> Bool {
        line.segmentID == segmentID && startMilliseconds(line) == start
    }
}
