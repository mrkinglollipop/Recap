import Foundation
import GRDB

/// ASK-6: Keep Private material never reaches Ask's model. A conversation is kept private when a Keep Private
/// routine's interval overlaps it (`RuleProcessingIntervals.privateConversationSQL`); then its row, transcript lines,
/// items and their quotes, recap, links, and the day and week lines built from it are left out of every Ask tool
/// (`AskTools`) and of the sql sandbox (`AskSQLSandbox`), on the cloud and on-device paths alike: an on-device answer
/// becomes thread history that a later cloud turn sends on.
struct AskKeptPrivate {
    /// Keep Private stretches, milliseconds; a nil end is still open.
    private(set) var intervals: [(start: Int64, end: Int64?)] = []
    /// Conversations a Keep Private stretch overlaps, with their spans (end inclusive) and lane: the import they hold,
    /// nil for the pendant's. Retired (merged) rows are included, and so is every row retired into a kept-private
    /// one, whose own span need not touch the stretch: it is now part of the conversation it joined.
    private(set) var conversations: [(id: Int64, start: Int64, end: Int64, importID: Int64?)] = []
    private(set) var conversationIDs: Set<Int64> = []
    /// Topics linked to a kept-private conversation (`RuleProcessingIntervals.topicIsPrivate`).
    private(set) var topicIDs: Set<Int64> = []
    /// Day (YYYY-MM-DD) and ISO week (YYYY-Www) keys of the rollups built from a kept-private conversation.
    private(set) var rollupKeys: Set<String> = []

    init(_ db: Database) throws {
        for row in try Row.fetchAll(db, sql: "SELECT start_time,end_time FROM rule_processing_interval WHERE private_level IS NOT NULL") {
            let start: Int64 = row["start_time"], end: Int64? = row["end_time"]
            intervals.append((start: start, end: end))
        }
        guard !intervals.isEmpty else { return }
        for row in try Row.fetchAll(db, sql: """
            WITH RECURSIVE kept(id) AS (
              SELECT c.id FROM conversation c WHERE \(RuleProcessingIntervals.privateConversationSQL)
              UNION SELECT c.id FROM conversation c JOIN kept k ON c.merged_into=k.id WHERE c.state='merged')
            SELECT c.id,c.start_time,c.end_time,c.day,c.import_id FROM conversation c WHERE c.id IN (SELECT id FROM kept)
            """) {
            let id: Int64 = row["id"], start: Int64 = row["start_time"], end: Int64 = row["end_time"], day: String = row["day"]
            let importID: Int64? = row["import_id"]
            conversations.append((id: id, start: start, end: end, importID: importID))
            conversationIDs.insert(id)
            rollupKeys.formUnion(Self.rollupScopeKeys(day: day))
        }
        topicIDs = Set(try Int64.fetchAll(db, sql: """
            SELECT DISTINCT ct.thread_id FROM conversation_thread ct JOIN conversation c ON c.id=ct.conversation_id
            WHERE c.state!='merged' AND \(RuleProcessingIntervals.privateConversationSQL)
            """))
    }

    /// Whether a line spanning `start`...`end` (ms) in lane `importID` (nil: the pendant's) touches a Keep Private
    /// stretch or a kept-private conversation of the same lane. A kept-private import does not cover pendant lines
    /// recorded at the same time, nor a kept-private pendant conversation an import's lines.
    func covers(start: Int64, end: Int64, importID: Int64?) -> Bool {
        intervals.contains { $0.start <= end && ($0.end.map { $0 > start } ?? true) }
            || conversations.contains { $0.importID == importID && $0.start <= end && $0.end >= start }
    }
    /// `covers` for a line of segment `segment`, whose lane is the segment's import.
    func covers(_ db: Database, segment: Int64, start: Int64, end: Int64) throws -> Bool {
        guard !intervals.isEmpty else { return false }
        let importID = try Int64.fetchOne(db, sql: "SELECT import_id FROM segment WHERE id=?", arguments: [segment])
        return covers(start: start, end: end, importID: importID)
    }

    /// The day itself and its ISO week, as day and week rollups are keyed (`RollupScopes`). A date string names the
    /// same week in any one time zone, so UTC is used.
    static func rollupScopeKeys(day: String) -> [String] {
        guard let week = RollupScopes.scopes(day: day, timeZone: TimeZone(secondsFromGMT: 0)!)?.week else { return [day] }
        return [day, week]
    }
}
