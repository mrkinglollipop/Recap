import Foundation
import GRDB

enum ImportLaneError: Error, Equatable {
    case derivedRowsExist
    case privateMadeFile

    static let deleteMessage = "This import couldn’t be deleted."

    var message: String {
        switch self {
        case .derivedRowsExist: return Self.deleteMessage
        case .privateMadeFile: return "This import is private, and a file made from it is saved. Delete the file in Files first."
        }
    }
}

/// IM3's part of "Delete this import" (IM-E's minimal delete; IM6 replaces it with flow 12's).
/// Now that an import has a conversation, Delete removes that conversation and its unsent jobs,
/// and refuses (fails closed) while anything derived from the import's words exists. None of
/// those rows can exist while live extraction is off (R127).
enum ImportLanes {
    /// Keep the source links while a saved file still needs them to stay private. An Ask answer by
    /// itself is not a blocker, but a made file can inherit the privacy of its exchange's sources.
    static func privateFileBlocksDelete(_ db: Database, importID: Int64) throws -> Bool {
        let hasFile = try Bool.fetchOne(db, sql: """
            WITH segs AS (SELECT id FROM segment WHERE import_id=:import)
            SELECT EXISTS(
                SELECT 1 FROM made_item m WHERE m.id IN (
                    SELECT made_item_id FROM made_item_source WHERE segment_id IN (SELECT id FROM segs)
                    UNION ALL
                    SELECT made_item_id FROM made_item_input WHERE segment_id IN (SELECT id FROM segs)
                ) OR m.exchange_id IN (
                    SELECT exchange_id FROM ask_exchange_source WHERE segment_id IN (SELECT id FROM segs)
                    UNION ALL
                    SELECT exchange_id FROM ask_exchange_input WHERE segment_id IN (SELECT id FROM segs)
                )
            )
            """, arguments: ["import": importID]) ?? true
        guard hasFile else { return false }
        guard let row = try Row.fetchOne(db, sql: "SELECT id,start_time,end_time FROM conversation WHERE import_id=?",
                                        arguments: [importID]) else { return true }
        return try !MirrorDocument.shareable(db, conversationID: row["id"])
            || RuleProcessingIntervals.policy(db, start: row["start_time"], end: row["end_time"]).isKeptPrivate
    }

    /// True when the import has derived rows that this delete cannot remove safely:
    /// an item or an applied extraction on its conversation, a source anchored on one of its
    /// segments, or any input row naming one of its segments other than its own extract jobs'.
    static func blocksDelete(_ db: Database, importID: Int64) throws -> Bool {
        try Bool.fetchOne(db, sql: """
            WITH segs AS (SELECT id FROM segment WHERE import_id=:import),
                 conv AS (SELECT id,run_id FROM conversation WHERE import_id=:import),
                 own AS (SELECT j.id FROM job j JOIN conv c ON j.kind='extract' AND j.target=CAST(c.id AS TEXT))
            SELECT EXISTS(SELECT 1 FROM item WHERE conversation_id IN (SELECT id FROM conv))
              OR EXISTS(SELECT 1 FROM conv WHERE run_id IS NOT NULL)
              OR EXISTS(SELECT 1 FROM run r JOIN conv c ON r.kind='extract' AND r.applied=1 AND r.target=CAST(c.id AS TEXT))
              OR EXISTS(SELECT 1 FROM item_source WHERE segment_id IN (SELECT id FROM segs))
              OR EXISTS(SELECT 1 FROM handoff_source WHERE segment_id IN (SELECT id FROM segs))
              OR EXISTS(SELECT 1 FROM ask_exchange_source WHERE segment_id IN (SELECT id FROM segs))
              OR EXISTS(SELECT 1 FROM made_item_source WHERE segment_id IN (SELECT id FROM segs))
              OR EXISTS(SELECT 1 FROM job_input WHERE segment_id IN (SELECT id FROM segs) AND job_id NOT IN (SELECT id FROM own))
              OR EXISTS(SELECT 1 FROM ask_exchange_input WHERE segment_id IN (SELECT id FROM segs))
              OR EXISTS(SELECT 1 FROM made_item_input WHERE segment_id IN (SELECT id FROM segs))
            """, arguments: ["import": importID]) ?? true
    }

    /// Read before the recap and turns disappear. Only entities this import supported are
    /// candidates; deleting an import must not sweep unrelated orphan rows.
    static func entityCandidates(_ db: Database, importID: Int64) throws -> (people: [Int64], topics: [Int64]) {
        let people = try Int64.fetchAll(db, sql: """
            WITH imported AS (SELECT id FROM conversation WHERE import_id=:import),
                 candidates AS (
                     SELECT person_id FROM conversation_person WHERE conversation_id IN imported
                     UNION SELECT person_id FROM item WHERE person_id IS NOT NULL AND conversation_id IN imported
                     UNION SELECT person_id FROM speaker_turn WHERE person_id IS NOT NULL
                           AND segment_id IN (SELECT id FROM segment WHERE import_id=:import)
                     UNION SELECT f.person_id FROM profile_fact f JOIN profile_fact_evidence e ON e.fact_id=f.id
                           WHERE e.conversation_id IN imported
                     UNION SELECT p.id FROM person p JOIN run r ON r.id=p.run_id
                           JOIN imported c ON r.kind='extract' AND r.target=CAST(c.id AS TEXT)
                 )
            SELECT person_id FROM candidates c
            WHERE NOT EXISTS(SELECT 1 FROM conversation_person WHERE person_id=c.person_id AND conversation_id IN imported AND owner_added=1)
              AND NOT EXISTS(SELECT 1 FROM profile_fact f JOIN profile_fact_evidence e ON e.fact_id=f.id
                             WHERE f.person_id=c.person_id AND e.conversation_id NOT IN imported)
            """, arguments: ["import": importID])
        let topics = try Int64.fetchAll(db, sql: """
            WITH imported AS (SELECT id FROM conversation WHERE import_id=:import)
            SELECT thread_id FROM conversation_thread WHERE conversation_id IN imported
            UNION SELECT thread_id FROM item WHERE thread_id IS NOT NULL AND conversation_id IN imported
            UNION SELECT t.id FROM thread t JOIN run r ON r.id=t.run_id
                  JOIN imported c ON r.kind='extract' AND r.target=CAST(c.id AS TEXT)
            """, arguments: ["import": importID])
        return (people, topics)
    }

    /// Removes the import's conversation inside the caller's transaction, before its segments go:
    /// every unfinished extract generation is stopped as Forget stops one (bodies gone, files marked
    /// for purge), its extract jobs' inputs are deleted, then its summary, links and the row. The
    /// job rows stay, with no bodies and no words. A no-op when the import has no conversation.
    static func removeConversation(_ db: Database, importID: Int64, at stamp: Int64) throws {
        guard let id = try Int64.fetchOne(db, sql: "SELECT id FROM conversation WHERE import_id=?", arguments: [importID]) else { return }
        guard try !blocksDelete(db, importID: importID) else { throw ImportLaneError.derivedRowsExist }
        let target = String(id)
        for generation in try String.fetchAll(db, sql: "SELECT DISTINCT generation FROM job WHERE kind='extract' AND target=? AND state!='done' ORDER BY generation", arguments: [target]) {
            try ForgetSteps.cancelGeneration(db, generation: generation, at: stamp)
        }
        try db.execute(sql: "DELETE FROM job_input WHERE job_id IN (SELECT id FROM job WHERE kind='extract' AND target=?)", arguments: [target])
        try db.execute(sql: "UPDATE job SET inputs_unknown=0 WHERE kind='extract' AND target=?", arguments: [target])
        try db.execute(sql: "DELETE FROM summary WHERE scope='conversation' AND scope_key=?", arguments: [target])
        try db.execute(sql: "DELETE FROM conversation_person WHERE conversation_id=?", arguments: [id])
        try db.execute(sql: "DELETE FROM conversation_thread WHERE conversation_id=?", arguments: [id])
        try db.execute(sql: "DELETE FROM conversation WHERE id=?", arguments: [id])
    }
}
