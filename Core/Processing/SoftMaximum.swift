import Foundation
import GRDB

/// Conversation ending, stage ii (`docs/handoff/briefs/conversation-ending.md` §2e): the soft maximum. Without a maximum,
/// speech that never pauses for 3 min can keep a conversation open. Once an open chain's lines reach 3 h, it
/// is cut at the best pause between 2 h and 3 h, so the earlier part can settle and be written while the talk goes on.
///
/// The cut is a reversible `signal` split in the CS1 ledger (reason `length:`), like a contextual cut
/// (`ContextBoundary`): grouping honours it, `openChains` ends the chain there so the left side settles 3 min after
/// its last line, and the owner's Combine, join and Undo win. Once the owner has overridden a length cut inside a
/// chain, that chain gets no more of them; a point anyone already decided is never cut. Cuts are only ever
/// recorded, never retracted, and only inside open chains or unwritten continuations.
///
/// Only pause length scores a point: the brief's other scores (mode, participants, topic, media) are later stages
/// that are not built. The soft maximum applies in every Conversation Ending mode, including Shadow
/// (`ConversationRules.Settle.softMaximum`).
enum SoftMaximum {
    /// Ledger `reason` prefix of a soft-maximum cut.
    static let reasonPrefix = "length:"
    static let reason = reasonPrefix + "pause"

    struct Tuning: Equatable {
        /// An open chain whose lines reach this long is cut.
        var length: Int64 = 3 * 3_600_000
        /// The earliest a cut may sit after the chain's start: the brief scores line starts from 2 h to 3 h.
        var earliest: Int64 = 2 * 3_600_000
    }

    /// Where to cut a chain that started at `start`, or nil while its lines are under `tuning.length` or no line
    /// start yet has a pause before it. A candidate is a line start after a pause: every earlier line has ended, so
    /// a cut never falls in overlapping speech. The longest pause between `earliest` and `length` wins (the earliest
    /// of equals). When that window has none, the first one after it does: the talk ends at its next pause.
    /// Points in `skipping` (already decided) are never chosen.
    static func point(start: Int64, lines: [ConversationRules.Line], tuning: Tuning = .init(),
                      skipping: Set<Int64> = [], notBefore: Int64 = .min) -> Int64? {
        let ordered = lines.sorted { ($0.start, $0.end) < ($1.start, $1.end) }
        guard let last = ordered.map(\.end).max(), last - start >= tuning.length else { return nil }
        var latestEnd = Int64.min, inWindow: (point: Int64, pause: Int64)?, after: Int64?
        for line in ordered {
            defer { latestEnd = max(latestEnd, line.end) }
            guard latestEnd != .min, line.start > start, line.start > latestEnd,
                  line.start >= notBefore, !skipping.contains(line.start) else { continue }
            let pause = line.start - latestEnd
            if line.start - start <= tuning.length {
                guard line.start - start >= tuning.earliest else { continue }
                if pause > (inWindow?.pause ?? 0) { inWindow = (line.start, pause) }
            } else if after == nil {
                after = line.start
            }
        }
        return inWindow?.point ?? after
    }

    /// Length cuts in [lo, hi] the owner overrode: undone, or under a Combine or join that still stands.
    private static func overridden(_ db: Database, from lo: Int64, to hi: Int64) throws -> Bool {
        let all = try Int64.fetchAll(db, sql: """
            SELECT at_time FROM conversation_adjustment
            WHERE kind='split' AND origin='signal' AND substr(reason,1,?)=? AND at_time>=? AND at_time<=?
            """, arguments: [reasonPrefix.count, reasonPrefix, lo, hi])
        guard !all.isEmpty else { return false }
        let standing = Set(try ContextBoundary.cuts(db, from: lo, to: hi, prefix: reasonPrefix))
        return all.contains { !standing.contains($0) }
    }

    /// True when a standing length cut ends this chain (the first one at or after its last line, before the next open
    /// chain starts) and was chosen from this chain's start or earlier. Release review L5: when the cut falls on the
    /// first pause after 3 h, the part before it is itself 3 h or more and stays open until it settles; that cut was
    /// chosen with every line of this part in view and is the first undecided pause after 3 h, so these lines hold no
    /// other cut, and reading them again every drain only costs time and heat.
    private static func endsAtItsOwnCut(_ db: Database, _ chain: ConversationRules.Chain, nextStart: Int64) throws -> Bool {
        guard let cut = try ContextBoundary.cuts(db, from: chain.end, to: nextStart, prefix: reasonPrefix).first else { return false }
        return try Bool.fetchOne(db, sql: """
            SELECT EXISTS(SELECT 1 FROM conversation_adjustment
              WHERE kind='split' AND origin='signal' AND substr(reason,1,?)=? AND at_time=? AND start_time<=?)
            """, arguments: [reasonPrefix.count, reasonPrefix, cut, chain.start])!
    }

    /// One pass over the open pendant chains. Records the cuts each chain that has reached the soft maximum needs (one
    /// per soft maximum of its lines) and returns the [lo, hi] spans whose grouping changed. `lines` reads a chain's
    /// lines (tests count the reads).
    static func detect(_ db: Database, tuning: Tuning, publishedEnds: [Int64: Int64] = [:],
                       record: (_ start: Int64, _ end: Int64, _ point: Int64, _ reason: String) throws -> Void,
                       lines read: (Database, Int64, Int64) throws -> [ConversationRules.Line] = ConversationRules.lines(_:from:to:)) throws -> [(lo: Int64, hi: Int64)] {
        var changed: [(lo: Int64, hi: Int64)] = []
        let chains = try ConversationRules.boundaryChains(db, publishedEnds: publishedEnds)
        for (index, chain) in chains.enumerated() where chain.end - chain.start >= tuning.length {
            let nextStart = index + 1 < chains.count ? chains[index + 1].start : chain.end + ConversationRules.hardGap
            if try endsAtItsOwnCut(db, chain, nextStart: nextStart) { continue }
            guard try !overridden(db, from: chain.start, to: chain.end) else { continue }
            let lines = try read(db, chain.start, chain.end)
            // Every cut the chain needs, in this drain: a talk already open for 10 h when the build is installed (or
            // after hours with no drain) is cut every soft maximum, not left with one long rest that settles in the
            // same drain as a single conversation. Bounded: each cut moves `start` strictly later (a point is a
            // line start after `start`), and points under an owner's Combine are all decided, so at most 20 are tested.
            var start = chain.start, skipping: Set<Int64> = []
            while skipping.count < 20,
                  let point = Self.point(start: start, lines: lines.filter { $0.start >= start }, tuning: tuning,
                                         skipping: skipping, notBefore: chain.publishedEnd ?? .min) {
                guard try !ContextBoundary.decided(db, at: point) else { skipping.insert(point); continue }
                try record(start, chain.end, point, reason)
                start = point
            }
            if start != chain.start { changed.append((chain.start, chain.end)) }
        }
        return changed
    }
}
