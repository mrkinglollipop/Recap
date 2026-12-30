import Foundation
import GRDB

/// SEP5: Separate keeps each cut exactly where the owner places it.
///
/// - No automatic cut (a place move, the soft maximum, a contextual cut, the recap writer's split) stands within
///   `ownerCutClearance` of a Separate cut. Separate retracts any earlier automatic cut to avoid leaving a sliver,
///   and no later cut is recorded (`ContextBoundary.decided`, `applyModel`). Undo restores retracted cuts.
/// - Separate closes its parts at once, so each gets the same place-departure cut as a fresh conversation
///   (`PlaceBoundary`, LEAVE1). Undo removes those cuts.
/// - On a part made by Separate, the recap writer's split within the clearance of a place departure moves to
///   the departure.
extension ConversationOperations {
    /// How close to an owner's cut no automatic cut may stand.
    static let ownerCutClearance: Int64 = 5 * 60_000
    /// Ledger reason of a place cut made inside the parts of an owner's Separate; the number is that Separate's token.
    static func separatePlaceReason(_ token: UndoToken) -> String { PlaceBoundary.reasonPrefix + "separate:\(token.id)" }
    private static let supersedesPrefix = "supersedes:"

    /// True when a standing owner cut other than one exactly at `point` is within the clearance of it.
    static func nearOwnerCut(_ db: Database, _ point: Int64) throws -> Bool {
        try Bool.fetchOne(db, sql: """
            SELECT EXISTS(SELECT 1 FROM conversation_adjustment WHERE kind='split' AND origin='manual' AND undone_at IS NULL
                          AND at_time IS NOT NULL AND at_time!=? AND abs(at_time-?)<?)
            """, arguments: [point, point, ownerCutClearance])!
    }

    /// True when the conversation from `start` to `end` begins or ends at a standing owner cut.
    static func ownerMade(_ db: Database, start: Int64, end: Int64) throws -> Bool {
        try Bool.fetchOne(db, sql: """
            SELECT EXISTS(SELECT 1 FROM conversation_adjustment WHERE kind='split' AND origin='manual' AND undone_at IS NULL
                          AND at_time IS NOT NULL AND (abs(at_time-?)<? OR abs(at_time-?)<?))
            """, arguments: [start, ownerCutClearance, end, ownerCutClearance])!
    }

    /// After recording an owner's Separate at `cuts` inside the card from `start` to `end`: retract automatic cuts too
    /// close to them, rebuild, then give each part its place-departure cut and rebuild again if one was made.
    func settleSeparate(_ db: Database, start: Int64, end: Int64, cuts: [(point: Int64, token: UndoToken)]) throws {
        let cuts = cuts.sorted { $0.point < $1.point }
        for cut in cuts {
            let near = try Int64.fetchAll(db, sql: """
                SELECT id FROM conversation_adjustment WHERE kind='split' AND origin!='manual' AND undone_at IS NULL
                  AND at_time IS NOT NULL AND at_time>=? AND at_time<=? AND at_time!=? AND abs(at_time-?)<?
                """, arguments: [start, end, cut.point, cut.point, Self.ownerCutClearance])
            guard !near.isEmpty else { continue }
            let list = near.map(String.init).joined(separator: ",")
            try db.execute(sql: "UPDATE conversation_adjustment SET undone_at=? WHERE id IN (\(list))", arguments: [now()])
            try db.execute(sql: "UPDATE conversation_adjustment SET reason=? WHERE id=?", arguments: [Self.supersedesPrefix + list, cut.token.id])
        }
        try rebuild(db)
        guard let first = cuts.first else { return }
        let moves = try ConversationRules.moves(ConversationRules.stops(db, from: start - ConversationRules.hardGap,
                                                                       to: end + ConversationRules.hardGap, now: now()))
        guard !moves.isEmpty else { return }
        let bounds = [start] + cuts.map(\.point) + [end]
        var made = false
        for index in bounds.indices.dropLast() {
            let lo = bounds[index], hi = bounds[index + 1]
            let lines = try ConversationRules.lines(db, from: lo, to: hi).filter { $0.start >= lo && $0.start < hi }
            guard let last = lines.map(\.end).max() else { continue }
            // The part's own cut (at its start), or for the first part the cut that ends it.
            let token = index == 0 ? first.token : cuts[index - 1].token
            for move in moves where move.left > lo && move.left < hi {
                guard try !PlaceBoundary.cut(db, for: move),
                      let point = PlaceBoundary.point(move: move, start: lo, lines: lines),
                      // Never a sliver: not within the clearance of either end of the part.
                      point - lo >= Self.ownerCutClearance, last - point >= Self.ownerCutClearance,
                      try !ContextBoundary.decided(db, at: point) else { continue }
                try record(db, kind: "split", start: lo, end: hi, point: point, reason: Self.separatePlaceReason(token), origin: .signal)
                made = true
            }
        }
        if made { try rebuild(db) }
    }

    /// Undo of an owner's Separate: the place cuts it made go with it and the automatic cuts it retracted come back.
    func undoSeparateSideEffects(_ db: Database, _ rows: [Row]) throws {
        for row in rows where (row["kind"] as String) == "split" && (row["origin"] as String) == "manual" {
            let id: Int64 = row["id"]
            try db.execute(sql: "UPDATE conversation_adjustment SET undone_at=? WHERE kind='split' AND origin='signal' AND reason=? AND undone_at IS NULL",
                           arguments: [now(), Self.separatePlaceReason(UndoToken(id: id))])
            guard let reason = row["reason"] as String?, reason.hasPrefix(Self.supersedesPrefix) else { continue }
            let ids = reason.dropFirst(Self.supersedesPrefix.count).split(separator: ",").compactMap { Int64($0) }
            guard !ids.isEmpty else { continue }
            try db.execute(sql: "UPDATE conversation_adjustment SET undone_at=NULL WHERE id IN (\(ids.map(String.init).joined(separator: ",")))")
        }
    }

    /// On a part the owner made, the recap writer's split near a place departure moves to where the departure cuts
    /// (`PlaceBoundary.point`). Nil when no departure is near it.
    func departureCut(_ db: Database, near point: Int64, start: Int64, end: Int64) throws -> Int64? {
        let moves = try ConversationRules.moves(ConversationRules.stops(db, from: start - ConversationRules.hardGap,
                                                                       to: end + ConversationRules.hardGap, now: now()))
            .filter { $0.left > start && $0.left < end && abs($0.left - point) <= Self.ownerCutClearance }
        guard !moves.isEmpty else { return nil }
        let lines = try ConversationRules.lines(db, from: start, to: end).filter { $0.start >= start && $0.start <= end }
        for move in moves.sorted(by: { abs($0.left - point) < abs($1.left - point) }) {
            if let cut = PlaceBoundary.point(move: move, start: start, lines: lines) { return cut }
        }
        return nil
    }
}
