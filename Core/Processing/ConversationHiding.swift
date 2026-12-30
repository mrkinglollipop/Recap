import Foundation
import GRDB

/// CS2 (R173): "Not a conversation" with a reason, the pre-filter that runs before any model
/// call, and the soft-pause join test the model's "continues" must pass. The hide state is
/// CS1's `conversation.ambient` (what PT1b's "Not a conversation" and Show hidden read), with the
/// reason beside it in `conversation.hidden_reason`; every decision is a reversible
/// `conversation_adjustment` row of kind `ambient`, replayed by `applyAmbient`.
extension ConversationOperations {
    /// NC1: only a measured, confident local classifier can add a hide before extraction.
    /// Existing owner decisions, Undo and owner-kept items retain their CS2 precedence.
    static func learnedPrefilter(_ db: Database, conversation id: Int64, store: ProcessingStore, now: Int64,
                                 measure: ((Database, Row) throws -> ConversationLearning.Features)? = nil) throws -> Bool {
        guard let model = try ConversationLearning.model(db),
              let row = try Row.fetchOne(db, sql: "SELECT * FROM conversation WHERE id=? AND state!='merged' AND import_id IS NULL", arguments: [id]) else { return false }
        let start: Int64 = row["start_time"]
        guard try Int.fetchOne(db, sql: "SELECT count(*) FROM conversation_adjustment WHERE kind='ambient' AND \(ConversationRules.ambientCovers("?")) AND (origin='manual' OR undone_at IS NOT NULL)", arguments: [start, start, start]) == 0,
              try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM item WHERE conversation_id=? AND owner_state IN ('confirmed','edited'))", arguments: [id]) == false else { return false }
        let latest = try Row.fetchOne(db, sql: "SELECT * FROM conversation_adjustment WHERE kind='ambient' AND \(ConversationRules.ambientCovers("?")) AND undone_at IS NULL ORDER BY id DESC LIMIT 1", arguments: [start, start, start])
        let wasLearned = latest.map { ($0["origin"] as String) == "signal" && ($0["nc1_features"] as String?) != nil && ($0["value"] as Bool) } ?? false
        guard model.enabled || wasLearned else { return false }
        let features = try measure?(db, row) ?? ConversationLearning.features(db, conversation: row, root: store.database.storageRoot, timeZone: store.timeZone)
        var reason = ConversationLearning.reason(for: features, model: model, examples: try ConversationLearning.examples(db))
        // TRV1: a learned short-speech skip of a stretch with actual human words is not accepted
        // silently; the stretch goes through its normal extraction, which judges it on content.
        if reason == ConversationRules.Reason.brief.rawValue,
           try holdsHumanWords(db, conversation: id, words: ConversationRules.stats(db, start: start, end: row["end_time"]).words, store: store) {
            reason = nil
        }
        if reason != nil || wasLearned {
            if !wasLearned || reason != (row["hidden_reason"] as String?) {
                try db.execute(sql: """
                    INSERT INTO conversation_adjustment(kind,origin,start_time,end_time,value,previous_value,reason,created_at,nc1_features,nc1_conversation_id)
                    VALUES('ambient','signal',?,?,?,?,?,?,?,?)
                    """, arguments: [start, row["end_time"] as Int64, reason != nil, row["ambient"] as Bool, reason, now,
                                       String(decoding: try JSONEncoder().encode(features), as: UTF8.self), id])
            }
            try applyAmbient(db)
        }
        if reason != nil {
            try db.execute(sql: "UPDATE job SET desired=0 WHERE kind='extract' AND target=? AND state!='done'", arguments: [String(id)])
            try ExtractionJobs.supersedeUnsent(db, where: "kind='extract' AND target=?", arguments: [String(id)], now: now)
        }
        return reason != nil
    }
    /// The pre-filter. Hides a brief pendant conversation (under 15 s of speech or 20 words) with
    /// reason `brief` and stops its unsent extraction jobs; returns true when it did, so the
    /// caller queues no model call. Shows again a conversation it hid earlier that has since grown.
    /// The owner's own decision, or an item the owner kept, always stands.
    /// TRV1: true when the stretch has words that are not confirmed non-person speech (a TV or a
    /// suppressed voice). Without a store the non-person check is skipped: any words count.
    static func holdsHumanWords(_ db: Database, conversation id: Int64, words: Int, store: ProcessingStore?) throws -> Bool {
        guard words > 0 else { return false }
        guard let store else { return true }
        return try SpeakerStore(database: store.database).allNonPersonReason(db, conversationID: id) == nil
    }

    static func prefilter(_ db: Database, conversation id: Int64, brief: ConversationRules.Brief, now: Int64, store: ProcessingStore? = nil) throws -> Bool {
        guard let row = try Row.fetchOne(db, sql: "SELECT * FROM conversation WHERE id=? AND state!='merged' AND import_id IS NULL", arguments: [id]) else { return false }
        let start: Int64 = row["start_time"], end: Int64 = row["end_time"]
        let applicable = try Row.fetchAll(db, sql: "SELECT * FROM conversation_adjustment WHERE kind='ambient' AND \(ConversationRules.ambientCovers("?")) ORDER BY id", arguments: [start, start, start])
        let active = applicable.filter { ($0["undone_at"] as Int64?) == nil }
        if active.contains(where: { ($0["origin"] as String) == "manual" }) { return false }
        let kept = try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM item WHERE conversation_id=? AND owner_state IN ('confirmed','edited'))", arguments: [id]) ?? false
        let stats = try ConversationRules.stats(db, start: start, end: end)
        let latest = active.last
        let hiddenByFilter = latest.map { ($0["origin"] as String) == "signal" && ($0["value"] as Int?) == 1 && ($0["reason"] as String?) == ConversationRules.Reason.brief.rawValue } ?? false
        func record(_ value: Bool) throws {
            try db.execute(sql: """
                INSERT INTO conversation_adjustment(kind,origin,start_time,end_time,value,previous_value,reason,created_at)
                VALUES('ambient','signal',?,?,?,?,?,?)
                """, arguments: [start, end, value, row["ambient"] as Bool, value ? ConversationRules.Reason.brief.rawValue : nil, now])
        }
        // TRV1: a short stretch with actual human words is salvaged to the normal extraction route
        // (no length rule, no keyword exception); the model decides whether it is brief.
        let salvaged = try brief.salvagesSpeech && holdsHumanWords(db, conversation: id, words: stats.words, store: store)
        guard !kept, !salvaged, brief.isBrief(speech: stats.speech, words: stats.words) else {
            if hiddenByFilter { try record(false) }
            return false
        }
        if !hiddenByFilter { try record(true) }
        try db.execute(sql: "UPDATE job SET desired=0 WHERE kind='extract' AND target=? AND state!='done'", arguments: [String(id)])
        try ExtractionJobs.supersedeUnsent(db, where: "kind='extract' AND target=?", arguments: [String(id)], now: now)
        return true
    }

    /// The owner showed again a conversation that never had a model call (the pre-filter hid it):
    /// queue its first extraction now.
    static func queueIfNeverExtracted(_ db: Database, _ row: Row, settings: ConversationBuilder.JobSettings, now: Int64) throws {
        guard (row["state"] as String) == "closed", (row["run_id"] as Int64?) == nil else { return }
        let target = String(row["id"] as Int64)
        guard try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM job WHERE kind='extract' AND target=? AND desired=1 AND state!='superseded')", arguments: [target]) == false else { return }
        try ExtractionJobs.queue(db, target: target, rev: row["transcript_rev"], reason: "new", settings: settings, now: now)
    }

    /// R173: the model may join two pendant conversations only across a pause under 10 min with
    /// no place change, and never across a standing place or soft-maximum cut.
    static func joinable(_ db: Database, after end: Int64, before start: Int64) -> Bool {
        guard start >= end, start - end < ConversationRules.hardGap else { return false }
        // CALB1: a phone call or calendar edge between them would split them again.
        if (try? ConversationHints.splitsAt(db, start: start)) == true { return false }
        // R36 and stage ii: the owner moved, or the talk passed the soft maximum. Only the owner's Combine undoes those.
        for prefix in [PlaceBoundary.reasonPrefix, SoftMaximum.reasonPrefix] where (try? ContextBoundary.cuts(db, from: end, to: start, prefix: prefix))?.isEmpty == false {
            return false
        }
        let stops = (try? ConversationRules.stops(db, from: end - ConversationRules.hardGap, to: start + ConversationRules.hardGap)) ?? []
        return ConversationRules.boundary(gap: start - end, placeChanged: ConversationRules.placeChanged(stops, before: end, after: start)) != .split
    }

    /// The on-device model's classification (flow 7), with the cloud's precedence: the owner's
    /// decision and any Undo stand.
    static func applyDeviceClassification(_ db: Database, conversation id: Int64, reason: String?, now: Int64) throws {
        guard let row = try Row.fetchOne(db, sql: "SELECT * FROM conversation WHERE id=? AND state!='merged' AND import_id IS NULL", arguments: [id]) else { return }
        let start: Int64 = row["start_time"]
        let settled = try Int.fetchOne(db, sql: "SELECT count(*) FROM conversation_adjustment WHERE kind='ambient' AND \(ConversationRules.ambientCovers("?")) AND (origin='manual' OR undone_at IS NOT NULL)", arguments: [start, start, start]) ?? 0
        let hidden = reason != nil
        guard settled == 0, hidden != (row["ambient"] as Bool) || reason != (row["hidden_reason"] as String?) else { return }
        try db.execute(sql: """
            INSERT INTO conversation_adjustment(kind,origin,start_time,end_time,value,previous_value,reason,created_at)
            VALUES('ambient','model',?,?,?,?,?,?)
            """, arguments: [start, row["end_time"] as Int64, hidden, row["ambient"] as Bool, reason, now])
        try applyAmbient(db)
    }
}
