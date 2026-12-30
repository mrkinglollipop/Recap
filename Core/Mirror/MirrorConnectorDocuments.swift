import Foundation
import GRDB

/// Privacy-filtered, optional connector fields carried by each conversation document.
/// Keeping these fields optional preserves compatibility with servers and phones predating the additions.
enum MirrorCollections {
    /// The folders the app shows the conversation in: filed by hand or tagged the folder's colour (`CollectionsStore`).
    /// Every colour table is in `MirrorDocument.changeRegion`, so a tag or folder colour change re-reads the documents
    /// and re-sends each one whose folders changed.
    static let membershipSQL = CollectionsStore.datedMembershipSQL()

    static func catalog(_ db: Database) throws -> [[String: Any]] {
        try Row.fetchAll(db, sql: "SELECT id,uid,name,created_at FROM collection ORDER BY id").map {
            ["id": String($0["id"] as Int64), "uid": $0["uid"] as String, "name": $0["name"] as String,
             "created_at": $0["created_at"] as Int64]
        }
    }

    static func folders(_ db: Database, conversationID: Int64) throws -> [[String: Any]] {
        try Row.fetchAll(db, sql: """
            SELECT f.id,f.uid,f.name,f.created_at,i.added_at FROM collection f
            JOIN (\(membershipSQL)) i ON i.collection_id=f.id WHERE i.conversation_id=? ORDER BY f.id
            """, arguments: [conversationID]).map {
                ["id": String($0["id"] as Int64), "uid": $0["uid"] as String, "name": $0["name"] as String,
                 "created_at": $0["created_at"] as Int64, "added_at": $0["added_at"] as Int64]
            }
    }
}

enum MirrorPlaces {
    /// Names only is the private default: the raw trail and even rounded coordinates stay on the phone.
    static func place(_ db: Database, conversationID: Int64) throws -> [String: Any]? {
        try Row.fetchOne(db, sql: """
            SELECT p.id,NULLIF(trim(p.name),'') AS name FROM conversation c JOIN place p ON p.id=c.place_id
            WHERE c.id=? AND NULLIF(trim(p.name),'') IS NOT NULL
            """, arguments: [conversationID]).map {
                ["id": String($0["id"] as Int64), "name": $0["name"] as String, "lat": NSNull(), "lon": NSNull()]
            }
    }
}

enum MirrorCalendar {
    /// The linked, not unlinked, meeting: title, times and invitee names. Event notes and invitee emails stay on the phone.
    static func meeting(_ db: Database, conversationID: Int64) throws -> [String: Any]? {
        // Use Calendar off: nothing reaches the connector, even before the next calendar refresh clears the copied events.
        guard (try AccountSettings.object(db, forKey: CalendarPreferences.enabledKey) as? NSNumber)?.boolValue == true,
              try db.tableExists("calendar_event"), let invite = try ConversationHints.invite(db, conversation: conversationID)
        else { return nil }
        let title = invite.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, invite.end >= invite.start else { return nil }
        return ["title": title, "started_at": invite.start, "ended_at": invite.end,
                // An invitee with no name or contact falls back to an email address (CalendarEventsSource.attendee); leave those out.
                "attendees": Array(invite.attendees.filter { !$0.contains("@") }.prefix(maxAttendees))]
    }
    /// The server refuses more (`mirror.CALENDAR_ATTENDEES`).
    static let maxAttendees = 50
}

enum MirrorRules {
    /// No-cloud intervals are deliberately absent (the private answer to the owner's open question).
    static func intervals(_ db: Database, now: Int64) throws -> [[String: Any]] {
        try Row.fetchAll(db, sql: """
            SELECT rule_id,start_time,end_time,private_level,transcriber FROM rule_processing_interval
            WHERE (end_time IS NULL OR end_time>=?)
              AND (private_level IS NULL OR private_level!='noCloudAIOrClaude') ORDER BY start_time,rule_id
            """, arguments: [now - 30 * 24 * 3_600_000]).map {
                ["rule_id": $0["rule_id"] as String, "start_time": $0["start_time"] as Int64,
                 "end_time": ($0["end_time"] as Int64?).map { $0 as Any } ?? NSNull(),
                 "private_level": ($0["private_level"] as String?).map { $0 as Any } ?? NSNull(),
                 "transcriber": ($0["transcriber"] as String?).map { $0 as Any } ?? NSNull()]
            }
    }
}

enum MirrorAskFiles {
    // Keep the complete account projection comfortably below the server's 1 MiB request cap,
    // even after the conversation document and JSON escaping are added.
    static let byteLimit = 65_536
    static let totalByteLimit = 131_072

    /// Only text-native documents are shared. Every anchored source, the file's own and those of the
    /// Ask exchange that made it (the answer's citations, `ask_exchange_source`), must still belong to a
    /// shareable conversation; rendered PDFs, Office files, images and arbitrary uploads stay local.
    static func files(_ db: Database) throws -> [[String: Any]] {
        var result: [[String: Any]] = []
        for row in try Row.fetchAll(db, sql: """
            SELECT m.id,m.uid,m.title,m.spec,m.created_at,m.exchange_id
            FROM made_item m
            WHERE m.kind='document' AND m.retained_until IS NULL
              AND length(CAST(m.spec AS BLOB))<=? ORDER BY m.created_at,m.id
            """, arguments: [byteLimit]) {
            guard try sourcesShareable(db, table: "made_item_source", owner: "made_item_id", id: row["id"]) else { continue }
            if let exchangeID = row["exchange_id"] as Int64? {
                guard try sourcesShareable(db, table: "ask_exchange_source", owner: "exchange_id", id: exchangeID) else { continue }
            }
            let content: String = row["spec"]
            guard result.reduce(0, { $0 + (($1["size"] as? Int) ?? 0) }) + content.utf8.count <= totalByteLimit else { break }
            result.append(["uid": row["uid"] as String, "name": "\(row["title"] as String).txt",
                           "mime_type": "text/plain", "created_at": row["created_at"] as Int64,
                           "size": content.utf8.count, "exchange_title": "",
                           "content": content])
        }
        return result
    }

    /// Whether every source row of `table` owned by `id` falls in a conversation of its import lane, and every
    /// such conversation is shareable. A source no conversation holds withholds the file.
    private static func sourcesShareable(_ db: Database, table: String, owner: String, id: Int64) throws -> Bool {
        let conversationIDs = try Int64.fetchAll(db, sql: """
            SELECT DISTINCT c.id FROM \(table) s
            JOIN segment source_segment ON source_segment.id=s.segment_id
            JOIN conversation c ON c.import_id IS source_segment.import_id
              AND s.start_time<c.end_time AND s.end_time>c.start_time
            WHERE s.\(owner)=? AND c.state!='merged'
            """, arguments: [id])
        let sourceCount = try Int.fetchOne(db, sql: "SELECT count(*) FROM \(table) WHERE \(owner)=?",
                                           arguments: [id]) ?? 0
        let mappedCount = try Int.fetchOne(db, sql: """
            SELECT count(DISTINCT s.ref) FROM \(table) s
            JOIN segment source_segment ON source_segment.id=s.segment_id
            JOIN conversation c ON c.import_id IS source_segment.import_id
              AND s.start_time<c.end_time AND s.end_time>c.start_time AND c.state!='merged'
            WHERE s.\(owner)=?
            """, arguments: [id]) ?? 0
        guard sourceCount == mappedCount else { return false }
        return try conversationIDs.allSatisfy { try MirrorDocument.shareable(db, conversationID: $0) }
    }
}

enum MirrorHealth {
    private static func field(_ name: String, in detail: String) -> Int64? {
        detail.split(separator: " ").first { $0.hasPrefix(name + "=") }
            .flatMap { Int64($0.dropFirst(name.count + 1)) }
    }

    static func read(_ db: Database, now: Int64) throws -> [String: Any] {
        let shareableOpen = try Row.fetchAll(db, sql: "SELECT id,start_time,end_time FROM conversation WHERE state='open'").filter {
            try MirrorDocument.shareable(db, conversationID: $0["id"])
        }
        // Completed and superseded jobs contribute to no health field. Skip their per-job privacy and input queries.
        let states = try Row.fetchAll(db, sql: """
            SELECT id,kind,target,state,created_at FROM job
            WHERE desired=1 AND state IN ('queued','held','sending','batched','received','failed')
            """).filter { job in
            let kind = job["kind"] as String
            let target = job["target"] as String
            if kind == "extract", let conversationID = Int64(target) {
                return try MirrorDocument.shareable(db, conversationID: conversationID)
            }
            // A rollup can be made private before its request is built, so it may not have any
            // job_input rows yet. Check its day/week scope as well as the inputs eventually recorded.
            if try RuleProcessingIntervals.jobIsPrivate(
                db, kind: kind, target: target, timeZone: TimeZone(secondsFromGMT: 0)!
            ) {
                return false
            }
            let conversations = try Int64.fetchAll(db, sql: """
                SELECT DISTINCT c.id FROM job_input i JOIN conversation c
                ON i.start_time<c.end_time AND i.end_time>=c.start_time WHERE i.job_id=?
                """, arguments: [job["id"] as Int64])
            return try conversations.allSatisfy { try MirrorDocument.shareable(db, conversationID: $0) }
        }
        func count(_ names: Set<String>) -> Int { states.filter { names.contains($0["state"] as String) }.count }
        let oldest = states.filter { ($0["state"] as String) == "queued" }.compactMap { $0["created_at"] as Int64? }.min()
        let recent = try Row.fetchAll(db, sql: """
            SELECT time,kind,detail FROM connection_event
            WHERE kind IN (?,?) AND time>=? ORDER BY time,id
            """, arguments: [CloseTiming.heldKind, CloseTiming.closedKind, Double(now - 24 * 3_600_000) / 1000])
        let eligible = try recent.filter { row in
            let detail: String = row["detail"]
            if let id = field("id", in: detail) {
                return try MirrorDocument.shareable(db, conversationID: id)
            }
            // Pendant backlog and tail holds apply to the open-conversation set as a whole, so their
            // producers have no single conversation id. Share the aggregate only when at least one
            // currently affected conversation is itself eligible; raw events and ids remain local.
            return (row["kind"] as String) == CloseTiming.heldKind &&
                (detail.hasPrefix("pendant_backlog ") || detail.hasPrefix("pendant_tail ")) &&
                !shareableOpen.isEmpty
        }
        let holds = Dictionary(grouping: eligible.filter { ($0["kind"] as String) == CloseTiming.heldKind }) {
            let words = ($0["detail"] as String).split(separator: " ")
            return String(words.first { !$0.hasPrefix("id=") } ?? "unknown")
        }.map { reason, rows -> [String: Any] in
            let last = rows.map { Int64((($0["time"] as Double) * 1000).rounded()) }.max() ?? now
            return ["reason": reason, "count_24h": rows.count,
                    "last_age_s": max(0, now - last) / 60_000 * 60]
        }.sorted { ($0["reason"] as? String ?? "") < ($1["reason"] as? String ?? "") }
        let lastClose = eligible.last { ($0["kind"] as String) == CloseTiming.closedKind }.map { row -> [String: Any] in
            let detail: String = row["detail"]
            return ["end_lag_s": field("end_lag_s", in: detail) ?? 0,
                    "coverage_lag_s": field("coverage_lag_s", in: detail) ?? 0]
        }
        return [
            "open_conversations": shareableOpen.map { ["age_s": max(0, now - ($0["start_time"] as Int64)) / 60_000 * 60] },
            "jobs": ["queued": count(["queued", "held"]), "running": count(["sending", "batched", "received"]),
                     "failed": count(["failed"]), "oldest_queued_age_s": oldest.map { max(0, now - $0) / 60_000 * 60 } as Any],
            "close_holds": holds, "last_close": lastClose.map { $0 as Any } ?? NSNull(), "generated_at": now
        ]
    }
}
