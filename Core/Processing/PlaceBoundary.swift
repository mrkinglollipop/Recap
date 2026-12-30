import Foundation
import GRDB

/// R36: a talk ends where the owner moved to another place. The evidence is the stops `ConversationRules.stops`
/// derives from `boundary_place_observation` (iOS's visits, and runs of significant-change fixes once the owner
/// has stayed 10 min by the drain's clock). The old `place_fix` cue has no writer.
///
/// One move, one cut: where an open talk was going on when the owner left a stop and they reached another stop surely
/// elsewhere (`ConversationRules.moves`: within 10 min, or LEAVE1 within 3 h of a stop they stayed at 30 min), the talk
/// is cut at the first line start at or after the departure that follows a pause of at least R36's 30 s, if that line
/// starts within R36's windows (left no more than 10 min before the talk paused, resumed within 20 min of leaving).
/// Comparing every pause instead would cut at every pause near a move; talk during the drive itself never splits on
/// place, and a short stop on the way (fuel, a red light) is no move.
///
/// The cut is a reversible `signal` split in the CS1 ledger (reason `place:`), like a contextual cut
/// (`ContextBoundary`): grouping honours it, `openChains` ends the chain there so the left side settles 3 min after
/// its last line, and the owner's Combine, join and Undo win; a point anyone already decided is never cut. Cuts are
/// only recorded inside open chains or unwritten continuations.
enum PlaceBoundary {
    /// Ledger `reason` prefix of a place cut.
    static let reasonPrefix = "place:"
    static let reason = reasonPrefix + "moved"

    /// Where a move cuts a talk that began at `start` with these lines, or nil (R36's windows not met, the talk began
    /// after the owner left, or no qualifying pause yet).
    static func point(move: ConversationRules.Move, start: Int64, lines: [ConversationRules.Line]) -> Int64? {
        guard start < move.left else { return nil }
        var latestEnd = Int64.min
        for line in lines.sorted(by: { ($0.start, $0.end) < ($1.start, $1.end) }) {
            defer { latestEnd = max(latestEnd, line.end) }
            guard latestEnd != .min, line.start > start, line.start >= move.left,
                  line.start - latestEnd >= ConversationRules.placePause else { continue }
            // The talk was going on at the stop (it paused no more than 10 min before the departure) and resumed
            // within 20 min of it. LEAVE1: when they arrive no longer matters; the move already proved they left.
            let inWindows = move.left >= latestEnd - ConversationRules.hardGap
                && line.start <= move.left + 2 * ConversationRules.hardGap
            return inWindows ? line.start : nil
        }
        return nil
    }

    /// True when a place cut was already recorded for this move: `point` only ever cuts from the departure to at most
    /// two hard gaps after it (the talk paused within 10 min of leaving and resumed within 10 min of that).
    static func cut(_ db: Database, for move: ConversationRules.Move) throws -> Bool {
        try Bool.fetchOne(db, sql: """
            SELECT EXISTS(SELECT 1 FROM conversation_adjustment WHERE kind='split' AND origin='signal' AND substr(reason,1,?)=?
                          AND at_time>=? AND at_time<=?)
            """, arguments: [reasonPrefix.count, reasonPrefix, move.left, move.left + 2 * ConversationRules.hardGap])!
    }

    /// One pass over the open pendant chains. Records the cut for each move inside one and returns the [lo, hi] spans
    /// whose grouping changed.
    static func detect(_ db: Database, now: Int64, publishedEnds: [Int64: Int64] = [:],
                       record: (_ start: Int64, _ end: Int64, _ point: Int64, _ reason: String) throws -> Void) throws -> [(lo: Int64, hi: Int64)] {
        let chains = try ConversationRules.boundaryChains(db, publishedEnds: publishedEnds)
        guard let lo = chains.map(\.start).min(), let hi = chains.map(\.end).max() else { return [] }
        let moves = try ConversationRules.moves(ConversationRules.stops(db, from: lo - ConversationRules.hardGap, to: hi + ConversationRules.hardGap, now: now))
        guard !moves.isEmpty else { return [] }
        var changed: [(lo: Int64, hi: Int64)] = []
        for chain in chains {
            let inside = moves.filter { $0.left > chain.start && $0.left < chain.end }
            guard !inside.isEmpty else { continue }
            let lines = try ConversationRules.lines(db, from: chain.start, to: chain.end)
            for move in inside {
                // One move, one cut: once any place cut (standing or undone) was made for it, a late line that lands in
                // the gap before it never adds a second one.
                guard try !cut(db, for: move) else { continue }
                guard let point = Self.point(move: move, start: chain.start, lines: lines),
                      point >= chain.publishedEnd ?? .min, try !ContextBoundary.decided(db, at: point) else { continue }
                try record(chain.start, chain.end, point, reason)
                changed.append((chain.start, chain.end))
            }
        }
        return changed
    }
}
