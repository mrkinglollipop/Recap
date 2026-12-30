import Foundation

/// Keeps the open recap open while the conversation list is rebuilt underneath it.
///
/// A conversation's id is the id of its first part, so an audio-only "audio-N" conversation becomes
/// "text-N" once catch-up transcribes it. The span (start and end in milliseconds) is the only key
/// both versions share, so selection is carried over by overlapping time.
enum RecapSelection {
    struct Span: Equatable {
        let start: Int64
        let end: Int64
        init(start: Int64, end: Int64) { self.start = start; self.end = max(start, end) }
        init(_ conversation: RecapConversation) { self.init(start: conversation.startMilliseconds, end: conversation.endMilliseconds) }
        /// Spans are half-open, [start, end). Two spans that only touch end to start do not overlap,
        /// so the conversation right after the open one is never picked by contact alone.
        fileprivate func overlap(_ other: Span) -> UInt64? {
            if start == end || other.start == other.end {
                // A zero-length span matches only the span that contains its instant.
                let (instant, range) = start == end ? (start, other) : (other.start, self)
                if range.start == range.end { return instant == range.start ? 0 : nil }
                return range.start <= instant && instant < range.end ? 0 : nil
            }
            guard start < other.end, end > other.start else { return nil }
            return RecapSelection.gap(min(end, other.end), max(start, other.start))
        }
    }

    /// The conversation that should stay selected, or nil when the selection can no longer be resolved
    /// (the caller then clears it and shows the list).
    static func reconcile(id: String?, span: Span?, in conversations: [RecapConversation]) -> RecapConversation? {
        guard let id else { return nil }
        if let same = conversations.first(where: { $0.id == id }) { return same }
        guard !id.hasPrefix("import-"), let span else { return nil }
        var best: (conversation: RecapConversation, overlap: UInt64, distance: UInt64)?
        for conversation in conversations where conversation.importID == nil {
            guard let overlap = span.overlap(Span(conversation)) else { continue }
            let distance = gap(conversation.startMilliseconds, span.start)
            if let current = best, overlap < current.overlap || (overlap == current.overlap && distance >= current.distance) { continue }
            best = (conversation, overlap, distance)
        }
        return best?.conversation
    }

    /// |a - b| without overflow: the wrapped difference read as unsigned is exact for any two Int64 values.
    fileprivate static func gap(_ a: Int64, _ b: Int64) -> UInt64 {
        a >= b ? UInt64(bitPattern: a &- b) : UInt64(bitPattern: b &- a)
    }
}
