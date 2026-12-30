import Foundation
import GRDB

/// Which conversations a "A Recap Is Written" routine step runs on. Every part is optional; an empty match takes
/// every conversation. Words are matched against the recap's title and summary, people against the names the
/// conversation's voices are tagged with, the place against the conversation's named place.
struct ConversationMatch: Equatable, Hashable {
    /// Comma-separated; any one is enough (like a calendar step's Title Has).
    var words: String = ""
    /// Any one of these people took part (a name or the start of one).
    var with: [String] = []
    /// The conversation's place name has this in it.
    var place: String = ""

    var wordList: [String] { words.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty } }
    var isEmpty: Bool { wordList.isEmpty && with.isEmpty && place.trimmingCharacters(in: .whitespaces).isEmpty }

    /// "a recap about “Budget”", "a recap with Dana", "any recap".
    var subject: String {
        var parts: [String] = []
        let list = wordList
        if !list.isEmpty { parts.append("about “" + list.joined(separator: "” or “") + "”") }
        if !with.isEmpty { parts.append("with " + with.joined(separator: " or ")) }
        let place = place.trimmingCharacters(in: .whitespaces)
        if !place.isEmpty { parts.append("at " + place) }
        return parts.isEmpty ? "any recap" : "a recap " + parts.joined(separator: ", ")
    }

    func matches(title: String, gist: String, people: [String], placeName: String?) -> Bool {
        let list = wordList
        if !list.isEmpty {
            let text = (title + " " + gist).lowercased()
            guard list.contains(where: { text.contains($0.lowercased()) }) else { return false }
        }
        if !with.isEmpty {
            guard with.contains(where: { wanted in people.contains { CalendarRule.namesMatch($0, wanted) } }) else { return false }
        }
        let place = place.trimmingCharacters(in: .whitespaces)
        if !place.isEmpty {
            guard let placeName, placeName.lowercased().contains(place.lowercased()) else { return false }
        }
        return true
    }
}

extension ConversationMatch: Codable {
    private enum Key: String, CodingKey { case words, with, place }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: Key.self)
        words = try values.decodeIfPresent(String.self, forKey: .words) ?? ""
        with = try values.decodeIfPresent([String].self, forKey: .with) ?? []
        place = try values.decodeIfPresent(String.self, forKey: .place) ?? ""
    }
    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: Key.self)
        if !words.isEmpty { try values.encode(words, forKey: .words) }
        if !with.isEmpty { try values.encode(with, forKey: .with) }
        if !place.isEmpty { try values.encode(place, forKey: .place) }
    }
}

/// After a conversation's first recap is written, each enabled "A Recap Is Written" step that matches runs
/// its filing actions once. `routine_filed` records them so a Redo never refiles and Undo knows what to take back.
enum RoutineFiling {
    /// A notification a Notify action asks for. The app posts it after the transaction commits.
    struct Notice: Equatable {
        let ruleID: String
        let conversationID: Int64
        let title: String
        let body: String
    }

    /// Only conversations that started this recently are considered, so a restore or a new routine never files
    /// months of old conversations by surprise (and the scan stays small).
    static let window: Int64 = 3 * 86_400_000

    static func migrate(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE routine_filed (
              rule_id TEXT NOT NULL,
              conversation_id INTEGER NOT NULL REFERENCES conversation(id) ON DELETE CASCADE,
              filed_at INTEGER NOT NULL,
              -- What this run changed, for Undo: {"folders":[id],"tags":["red"],"topics":[id],"mark":"matters","markWas":null}
              changes TEXT NOT NULL DEFAULT '{}',
              PRIMARY KEY(rule_id, conversation_id));
            CREATE INDEX routine_filed_conversation ON routine_filed(conversation_id);
            """)
    }

    static func migrateServerRecapWindow(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE routine_server_recap_commit (
              conversation_id INTEGER PRIMARY KEY REFERENCES conversation(id) ON DELETE CASCADE,
              committed_at INTEGER NOT NULL);
            CREATE INDEX routine_server_recap_commit_time ON routine_server_recap_commit(committed_at);
            """)
    }

    /// The enabled filing steps saved in the `rule` table, with when each was made or last turned back on.
    static func steps(_ db: Database) throws -> [(rule: RecordingRule, createdAt: Int64)] {
        try Row.fetchAll(db, sql: "SELECT body,created_at FROM rule WHERE enabled=1 ORDER BY position").compactMap { row in
            let body: Data = row["body"]
            guard let rule = try? JSONDecoder().decode(RecordingRule.self, from: body), rule.enabled,
                  case .recapWritten = rule.trigger.thing, rule.actions.contains(where: \.isFiling) else { return nil }
            return (rule, row["created_at"])
        }
    }

    /// A conversation with a written recap, as a filing step sees it.
    struct Candidate {
        let id: Int64, start: Int64, title: String, gist: String, people: [String], placeName: String?
    }

    /// Conversations with a written recap that started at or after `since`, oldest first. People carry their earlier
    /// names too (a rename or merge keeps the old name as an alias), so "With Dan" still matches after Dan becomes
    /// Daniel; the place is the name the app shows, Apple Maps' when the owner never named it.
    static func candidates(_ db: Database, since: Int64, includeLateServerRecaps: Bool = false) throws -> [Candidate] {
        let late = includeLateServerRecaps
            ? "UNION SELECT conversation_id FROM routine_server_recap_commit WHERE committed_at>=?"
            : ""
        let arguments: StatementArguments = includeLateServerRecaps ? [since, since] : [since]
        return try Row.fetchAll(db, sql: """
            WITH eligible AS (SELECT id FROM conversation WHERE start_time>=? \(late))
            SELECT c.id,c.start_time,s.body,\(PlaceStore.displayNameSQL) AS place_name,
                   (SELECT group_concat(n,char(31)) FROM (
                      SELECT pe.name AS n FROM conversation_person cp JOIN person pe ON pe.id=cp.person_id WHERE cp.conversation_id=c.id
                      UNION SELECT a.value FROM conversation_person cp JOIN person pe ON pe.id=cp.person_id, json_each(pe.aliases) a
                      WHERE cp.conversation_id=c.id AND json_valid(pe.aliases))) AS people
            FROM eligible e JOIN conversation c ON c.id=e.id
            JOIN summary s ON s.scope='conversation' AND s.scope_key=CAST(c.id AS TEXT)
            LEFT JOIN place p ON p.id=c.place_id
            WHERE c.state!='merged' AND c.ambient=0
            ORDER BY c.start_time,c.id
            """, arguments: arguments).map { row in
            let body = (try? JSONSerialization.jsonObject(with: Data((row["body"] as String).utf8))) as? [String: Any]
            return Candidate(id: row["id"], start: row["start_time"], title: body?["title"] as? String ?? "",
                             gist: body?["gist"] as? String ?? "",
                             people: ((row["people"] as String?) ?? "").split(separator: "\u{1F}").map(String.init),
                             placeName: row["place_name"])
        }
    }

    /// A place was renamed: steps matching its old name follow it, so "Where: Gym" keeps working after Gym becomes
    /// "Gold's Gym". Only an exact (case-insensitive) match of the whole old name moves; a partial word stays as typed.
    static func placeRenamed(_ db: Database, from old: String, to new: String) throws {
        let old = old.trimmingCharacters(in: .whitespaces), new = new.trimmingCharacters(in: .whitespaces)
        guard !old.isEmpty, !new.isEmpty, old.caseInsensitiveCompare(new) != .orderedSame else { return }
        for row in try Row.fetchAll(db, sql: "SELECT id,body FROM rule") {
            let body: Data = row["body"]
            guard var rule = try? JSONDecoder().decode(RecordingRule.self, from: body),
                  case .recapWritten(var match) = rule.trigger.thing,
                  match.place.trimmingCharacters(in: .whitespaces).caseInsensitiveCompare(old) == .orderedSame else { continue }
            match.place = new
            rule.trigger.thing = .recapWritten(match)
            try db.execute(sql: "UPDATE rule SET body=?,updated_at=? WHERE id=?",
                           arguments: [try JSONEncoder().encode(rule), Int64(Date().timeIntervalSince1970 * 1000), row["id"] as String])
        }
    }

    /// The step's match and its days and time conditions hold for this conversation.
    static func holds(_ rule: RecordingRule, on candidate: Candidate, calendar: Calendar) -> Bool {
        guard case .recapWritten(let match) = rule.trigger.thing,
              match.matches(title: candidate.title, gist: candidate.gist, people: candidate.people, placeName: candidate.placeName)
        else { return false }
        return clockConditionsHold(rule, at: Date(timeIntervalSince1970: Double(candidate.start) / 1000), calendar: calendar)
    }

    /// An Undo keeps the row, marked undone, so the automatic run never files that conversation (or notifies) again.
    /// Apply to Earlier Recaps may still file an undone one again on request (`countingUndone: false`).
    static let undoneSQL = "json_extract(changes,'$.undone')"
    private static func isFiled(_ db: Database, rule key: String, conversation id: Int64, countingUndone: Bool = true) throws -> Bool {
        try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM routine_filed WHERE rule_id=? AND conversation_id=?"
                            + (countingUndone ? ")" : " AND \(undoneSQL) IS NULL)"), arguments: [key, id]) == true
    }

    private static func file(_ db: Database, _ rule: RecordingRule, key: String, conversation id: Int64, now: Int64, start: Int64? = nil) throws {
        // Only a new recap's own run may send to Reminders or an agent; Apply to Earlier Recaps passes no start and never does.
        let sends = try start.map { try RoutineReminders.allowed(db, rule: rule, conversation: id, start: $0) } ?? false
        let sendsAgent = try start.map { try RoutineAgentSend.allowed(db, rule: rule, conversation: id, start: $0) } ?? false
        let changes = try apply(db, rule.actions, conversation: id, now: now, sendsReminders: sends, sendsAgent: sendsAgent)
        try db.execute(sql: "INSERT OR REPLACE INTO routine_filed(rule_id,conversation_id,filed_at,changes) VALUES(?,?,?,?)",
                       arguments: [key, id, now, changes.encoded])
    }

    /// Runs every filing step on the conversations whose first recap is written and that the step has not run on.
    /// Returns the notifications to post. Safe to call as often as recaps change: a conversation is filed once per step.
    @discardableResult
    static func run(_ db: Database, now: Int64, calendar: Calendar = .current) throws -> [Notice] {
        let steps = try steps(db)
        guard !steps.isEmpty else { return [] }
        var notices: [Notice] = []
        for candidate in try candidates(db, since: now - window, includeLateServerRecaps: true) {
            let id = candidate.id
            for (rule, createdAt) in steps where candidate.start >= createdAt && holds(rule, on: candidate, calendar: calendar) {
                let key = rule.id.uuidString.lowercased()
                guard try !isFiled(db, rule: key, conversation: id) else { continue }
                try file(db, rule, key: key, conversation: id, now: now, start: candidate.start)
                // A private conversation's title never goes on the lock screen.
                let isPrivate = try RuleProcessingIntervals.conversation(db, id: id).isKeptPrivate
                for case .notify(let text) in rule.actions where !isPrivate {
                    let routine = rule.routine?.name ?? rule.routineName()
                    notices.append(Notice(ruleID: key, conversationID: id, title: routine,
                                          body: text.isEmpty ? (candidate.title.isEmpty ? "New recap" : candidate.title) : text))
                }
            }
        }
        return notices
    }

    /// Earlier conversations this step matches and hasn't filed: the ones Apply to Earlier Recaps would file. New
    /// conversations are left to `run`, so the two never file the same one twice.
    static func pastMatches(_ db: Database, rule: RecordingRule, calendar: Calendar = .current) throws -> [Int64] {
        // A step that only sends (to Reminders or an agent) has nothing to file on earlier recaps, and never sends to them.
        guard rule.actions.contains(where: { $0.isFiling && !$0.sendsOut }) else { return [] }
        let key = rule.id.uuidString.lowercased()
        var ids: [Int64] = []
        for candidate in try candidates(db, since: 0) where holds(rule, on: candidate, calendar: calendar) {
            if try !isFiled(db, rule: key, conversation: candidate.id, countingUndone: false) { ids.append(candidate.id) }
        }
        return ids
    }

    /// Files these earlier conversations with the step, without notifications. Returns how many it filed; Undo
    /// takes them back with `undo(db, rule:, conversations:)`.
    @discardableResult
    static func applyToPast(_ db: Database, rule: RecordingRule, conversations: [Int64], now: Int64) throws -> Int {
        let key = rule.id.uuidString.lowercased()
        var count = 0
        for id in conversations {
            guard try !isFiled(db, rule: key, conversation: id, countingUndone: false) else { continue }
            try file(db, rule, key: key, conversation: id, now: now)
            count += 1
        }
        return count
    }

    /// How many conversations this step has filed and can still take back.
    static func filedCount(_ db: Database, rule: UUID) throws -> Int {
        try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM routine_filed WHERE rule_id=? AND \(undoneSQL) IS NULL",
                         arguments: [rule.uuidString.lowercased()]) ?? 0
    }

    /// Days and time-of-day conditions, at the conversation's start. Other conditions are states of the phone
    /// (charging, Focus, at a place) that a later recap can't know, so they don't apply to a filing step.
    static func clockConditionsHold(_ rule: RecordingRule, at time: Date, calendar: Calendar) -> Bool {
        rule.conditions.allSatisfy { condition in
            switch condition {
            case .days(let days): return days.contains(calendar.component(.weekday, from: time))
            case .timeRange(let start, let end):
                let minute = calendar.component(.hour, from: time) * 60 + calendar.component(.minute, from: time)
                return end <= start ? (minute >= start || minute < end) : (minute >= start && minute < end)
            default: return true
            }
        }
    }

    struct Changes: Equatable, Codable {
        var folders: [Int64] = []
        var tags: [String] = []
        var topics: [Int64] = []
        var mark: String?
        var markWas: String?
        /// Send Commitments to Reminders (`RoutineReminders`): pending, done, skipped or gave_up; why it waits; how many
        /// reminders it made; how many tries failed. Undo never takes a reminder back.
        var reminders: String?
        var remindersNote: String?
        var remindersSent: Int?
        var remindersTries: Int?
        /// Send to Agent (`RoutineAgentSend`): pending, sending, done, skipped, failed or unsure; why; when it last
        /// changed; how many sends provably never reached the agent; the agent's HTTP status. Undo never recalls a send.
        var agent: String?
        var agentNote: String?
        var agentAt: Int64?
        var agentTries: Int?
        var agentStatus: Int?
        /// Set when Undo took this filing back (the row stays so the automatic run never files it again).
        var undone: Bool?
        var encoded: String { (try? String(data: JSONEncoder().encode(self), encoding: .utf8)) ?? "{}" }
    }

    /// One step's filing on one conversation. Only what actually changed is recorded, so Undo never takes away a
    /// folder, tag or topic the conversation already had.
    static func apply(_ db: Database, _ actions: [RuleAction], conversation id: Int64, now: Int64, sendsReminders: Bool = false,
                      sendsAgent: Bool = false) throws -> Changes {
        var changes = Changes()
        for action in actions {
            switch action {
            case .addToFolder(let uid):
                guard let folder = try Int64.fetchOne(db, sql: "SELECT id FROM collection WHERE uid=?", arguments: [uid]) else { continue }
                try db.execute(sql: "INSERT OR IGNORE INTO collection_item(collection_id,conversation_id,added_at) VALUES(?,?,?)", arguments: [folder, id, now])
                if db.changesCount > 0 { changes.folders.append(folder) }
            case .colorTag(let raw):
                guard let tag = ColorTag(rawValue: raw) else { continue }
                try db.execute(sql: "INSERT OR IGNORE INTO conversation_color(conversation_id,color,added_at) VALUES(?,?,?)", arguments: [id, tag.rawValue, now])
                if db.changesCount > 0 { changes.tags.append(tag.rawValue) }
            case .addTopic(let title):
                guard let topic = try PeopleTopicsStore.topic(db, matching: title) else { continue }
                let was = try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM conversation_thread WHERE conversation_id=? AND thread_id=?)", arguments: [id, topic]) == true
                guard !was else { continue }
                try PeopleTopicsStore.routineAdd(db, conversation: id, toTopic: topic, at: now)
                changes.topics.append(topic)
            case .markImportance(let mark):
                guard ConversationImportance.values.contains(mark),
                      let current = try Row.fetchOne(db, sql: "SELECT owner_signal FROM conversation WHERE id=?", arguments: [id]) else { continue }
                let was: String? = current["owner_signal"]
                // The owner's own mark always wins: a routine only marks a conversation nobody has marked yet.
                guard was == nil else { continue }
                try db.execute(sql: "UPDATE conversation SET owner_signal=? WHERE id=?", arguments: [mark, id])
                changes.mark = mark; changes.markWas = was
            case .sendCommitments:
                // The send itself is async and outside the database: this only queues or closes it (`RoutineReminders`).
                changes.reminders = sendsReminders ? RoutineReminders.pending : RoutineReminders.skipped
            case .sendToAgent:
                // Queued here, sent by the runner (`RoutineAgentSend.run`), at most once.
                changes.agent = sendsAgent ? RoutineAgentSend.pending : RoutineAgentSend.skipped
                changes.agentAt = now
            default: continue
            }
        }
        return changes
    }

    /// Takes back what a step filed on these conversations (or all it filed, with nil). Returns how many it undid.
    @discardableResult
    static func undo(_ db: Database, rule: UUID, conversations: Set<Int64>? = nil) throws -> Int {
        let key = rule.uuidString.lowercased()
        var count = 0
        for row in try Row.fetchAll(db, sql: "SELECT conversation_id,changes,filed_at FROM routine_filed WHERE rule_id=? AND \(undoneSQL) IS NULL",
                                    arguments: [key]) {
            let id: Int64 = row["conversation_id"], at: Int64 = row["filed_at"]
            if let conversations, !conversations.contains(id) { continue }
            let changes = (try? JSONDecoder().decode(Changes.self, from: Data((row["changes"] as String).utf8))) ?? Changes()
            for folder in changes.folders {
                try db.execute(sql: "DELETE FROM collection_item WHERE collection_id=? AND conversation_id=? AND added_at=?", arguments: [folder, id, at])
            }
            for tag in changes.tags {
                try db.execute(sql: "DELETE FROM conversation_color WHERE conversation_id=? AND color=? AND added_at=?", arguments: [id, tag, at])
            }
            for topic in changes.topics {
                // Only while the routine's own link is still the one there: a later re-link by the AI or the owner stays.
                guard try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM topic_membership WHERE conversation_id=? AND thread_id=? AND at=?)",
                                        arguments: [id, topic, at]) == true else { continue }
                try db.execute(sql: "DELETE FROM conversation_thread WHERE conversation_id=? AND thread_id=?", arguments: [id, topic])
                try db.execute(sql: "DELETE FROM topic_membership WHERE conversation_id=? AND thread_id=? AND at=?", arguments: [id, topic, at])
            }
            if let mark = changes.mark {
                try db.execute(sql: "UPDATE conversation SET owner_signal=? WHERE id=? AND owner_signal=?", arguments: [changes.markWas, id, mark])
            }
            try db.execute(sql: "UPDATE routine_filed SET changes=? WHERE rule_id=? AND conversation_id=?",
                           arguments: [Changes(undone: true).encoded, key, id])
            count += 1
        }
        return count
    }

    /// A conversation whose importance mark a routine set (and the owner hasn't changed since). Such marks are kept out
    /// of the examples and the mirror's owner marks, so recap-eval only learns from marks the owner made.
    static func markIsFromRoutine(_ db: Database, conversation id: Int64) throws -> Bool {
        try Bool.fetchOne(db, sql: """
            SELECT EXISTS(SELECT 1 FROM routine_filed rf JOIN conversation c ON c.id=rf.conversation_id
              WHERE rf.conversation_id=? AND json_extract(rf.changes,'$.mark')=c.owner_signal)
            """, arguments: [id]) == true
    }
    static let routineMarkSQL = "EXISTS(SELECT 1 FROM routine_filed rf WHERE rf.conversation_id=c.id AND json_extract(rf.changes,'$.mark')=c.owner_signal)"
}
