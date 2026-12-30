import Foundation
import GRDB

/// "Mine" sends what the owner owes (`i_owe`), the same set the Send Commitments to Reminders button and intent use.
/// "All" also sends what is owed to them (`owed_to_me`).
enum RoutineRemindersScope: String, CaseIterable {
    case mine, all
    var title: String { self == .mine ? "Only Mine" : "Mine and Owed to Me" }
    var directions: [String] { self == .mine ? ["i_owe"] : ["i_owe", "owed_to_me"] }
    init(raw: String) { self = RoutineRemindersScope(rawValue: raw) ?? .mine }
}

/// Send Commitments to Reminders: when a matching conversation gets a recap, send its commitments to the list
/// chosen in Settings. Use the same `RemindersHandoff` as the Send button: same list, same `handoff` row and
/// same match against existing reminders. Enabling the routine authorizes sends without prompting each time.
///
/// The guards, because this writes outside Recap:
/// - once per routine and conversation (`routine_filed`), so a Redo, a restore, a rejoin or an edited routine never
///   sends again; a commitment already in `handoff` (by row, or by the same words from the same or a combined
///   conversation) is never sent twice;
/// - new recaps only: the conversation must have started after the routine was made or turned on AND after this
///   action was added (`since`), and Apply to Earlier Recaps never sends;
/// - the recovery gate (`RecapRecovery`) stops any conversation it holds;
/// - a missing Reminders permission or list leaves the filing "pending" with a note the editor shows. Nothing prompts
///   from here, and nothing retries on a timer: a pass runs only when a recap or routine changes.
enum RoutineReminders {
    /// What the step's row in `routine_filed` says about the send (`Changes.reminders`).
    static let pending = "pending", done = "done", skipped = "skipped", gaveUp = "gave_up"
    /// Why a pending send is waiting (`Changes.remindersNote`).
    static let needsAccess = "needs_access", noList = "no_list", failed = "failed", uncertain = "uncertain"
    static let maxTries = 3

    static func sinceKey(_ rule: UUID) -> String { "routine.reminders.since." + rule.uuidString.lowercased() }

    /// The scope of the rule's Send Commitments action, if it has one.
    static func scope(of rule: RecordingRule) -> RoutineRemindersScope? {
        for case .sendCommitments(let raw) in rule.actions { return RoutineRemindersScope(raw: raw) }
        return nil
    }

    /// Keeps `since` in step with the saved rules (called in the rules' save transaction): a rule with the action and no
    /// stamp gets one now; a rule without the action loses its stamp, so adding the action again starts from that moment.
    static func syncSince(_ db: Database, rules: [RecordingRule], now: Int64) throws {
        let wanted = Set(rules.filter { scope(of: $0) != nil }.map { sinceKey($0.id) })
        for key in try String.fetchAll(db, sql: "SELECT key FROM setting WHERE key LIKE 'routine.reminders.since.%'") where !wanted.contains(key) {
            try db.execute(sql: "DELETE FROM setting WHERE key=?", arguments: [key])
        }
        for key in wanted { try db.execute(sql: "INSERT OR IGNORE INTO setting(key,value) VALUES(?,?)", arguments: [key, String(now)]) }
    }

    /// Whether this conversation may be sent for this routine. No stamp means no send.
    static func allowed(_ db: Database, rule: RecordingRule, conversation id: Int64, start: Int64) throws -> Bool {
        guard scope(of: rule) != nil,
              let since = try String.fetchOne(db, sql: "SELECT value FROM setting WHERE key=?", arguments: [sinceKey(rule.id)]).flatMap({ Int64($0) }),
              start >= since else { return false }
        return try !RecapRecovery.gatesConversation(db, id: id)
    }

    struct Job: Equatable {
        let key: String
        let conversationID: Int64
        let scope: RoutineRemindersScope
        let tries: Int
    }

    /// Sends waiting to run. A filing whose routine lost the action or was turned off is closed as skipped, and one
    /// the recovery gate now holds is too.
    static func pendingJobs(_ db: Database) throws -> [Job] {
        var jobs: [Job] = []
        for row in try Row.fetchAll(db, sql: """
            SELECT rf.rule_id,rf.conversation_id,rf.changes,r.body,r.enabled,c.start_time
            FROM routine_filed rf LEFT JOIN rule r ON r.id=rf.rule_id JOIN conversation c ON c.id=rf.conversation_id
            WHERE json_extract(rf.changes,'$.reminders')='\(pending)' AND \(RoutineFiling.undoneSQL) IS NULL
            ORDER BY c.start_time,c.id
            """) {
            let key: String = row["rule_id"], id: Int64 = row["conversation_id"]
            let body: Data? = row["body"]
            let changes = (try? JSONDecoder().decode(RoutineFiling.Changes.self, from: Data((row["changes"] as String).utf8))) ?? RoutineFiling.Changes()
            guard let body, (row["enabled"] as Bool?) == true, let rule = try? JSONDecoder().decode(RecordingRule.self, from: body),
                  let chosen = scope(of: rule), try !RecapRecovery.gatesConversation(db, id: id) else {
                try record(db, key: key, conversation: id, state: skipped)
                continue
            }
            jobs.append(Job(key: key, conversationID: id, scope: chosen, tries: changes.remindersTries ?? 0))
        }
        return jobs
    }

    struct Item: Equatable { let uid: String, text: String }

    /// The conversation's commitments this step would send: not yet in Reminders (a failed earlier try is retried), and
    /// not the same words as one already sent from this conversation or one it was combined from.
    static func items(_ db: Database, conversation id: Int64, scope: RoutineRemindersScope) throws -> [Item] {
        let marks = scope.directions.map { "'\($0)'" }.joined(separator: ",")
        return try Row.fetchAll(db, sql: """
            SELECT i.uid,i.text FROM item i JOIN conversation c ON c.id=i.conversation_id
            LEFT JOIN handoff h ON h.item_uid=i.uid AND h.destination='reminders'
            WHERE i.conversation_id=? AND i.kind='promise' AND i.direction IN (\(marks)) AND i.dup_of IS NULL AND i.owner_state!='dropped'
              AND \(DayLine.countedConversation) AND (h.id IS NULL OR h.state='failed')
              AND NOT EXISTS(SELECT 1 FROM handoff h2 JOIN item i2 ON i2.id=h2.item_id
                WHERE h2.destination='reminders' AND h2.state!='failed' AND i2.id!=i.id AND h2.sent_text!=''
                  AND lower(trim(h2.sent_text))=lower(trim(i.text))
                  AND (i2.conversation_id=i.conversation_id OR i2.conversation_id IN (SELECT id FROM conversation WHERE merged_into=i.conversation_id)))
            ORDER BY i.id
            """, arguments: [id]).map { Item(uid: $0["uid"], text: $0["text"]) }
    }

    private static func record(_ db: Database, key: String, conversation id: Int64, state: String, note: String? = nil, sent: Int = 0, tries: Int? = nil) throws {
        guard let raw = try String.fetchOne(db, sql: "SELECT changes FROM routine_filed WHERE rule_id=? AND conversation_id=?", arguments: [key, id]),
              var changes = try? JSONDecoder().decode(RoutineFiling.Changes.self, from: Data(raw.utf8)) else { return }
        changes.reminders = state
        changes.remindersNote = note
        changes.remindersSent = (changes.remindersSent ?? 0) + sent
        if let tries { changes.remindersTries = tries }
        try db.execute(sql: "UPDATE routine_filed SET changes=? WHERE rule_id=? AND conversation_id=? AND \(RoutineFiling.undoneSQL) IS NULL",
                       arguments: [changes.encoded, key, id])
    }

    /// Runs one waiting send. `access` says whether Reminders access is already granted (it is never asked for here);
    /// `listID` is the list chosen in Settings. Returns how many reminders were created or linked.
    @MainActor @discardableResult
    static func run(_ job: Job, database: RecapDatabase, phone: any RemindersDestinationStore, listID: String, access: Bool) async -> Int {
        let key = job.key, id = job.conversationID
        func note(_ note: String?, state: String = pending, sent: Int = 0, tries: Int? = nil) async {
            try? await database.queue.write { try record($0, key: key, conversation: id, state: state, note: note, sent: sent, tries: tries) }
        }
        guard !listID.isEmpty else { await note(noList); return 0 }
        guard access else { await note(needsAccess); return 0 }
        let found = try? await database.queue.read { db -> [Item]? in
            // An earlier send in this batch may have taken time. Recheck Undo and the current action.
            guard let body = try Data.fetchOne(db, sql: """
                SELECT r.body FROM routine_filed rf JOIN rule r ON r.id=rf.rule_id
                WHERE rf.rule_id=? AND rf.conversation_id=? AND r.enabled=1
                  AND json_extract(rf.changes,'$.reminders')=? AND \(RoutineFiling.undoneSQL) IS NULL
                """, arguments: [key, id, pending]),
                  let rule = try? JSONDecoder().decode(RecordingRule.self, from: body), scope(of: rule) == job.scope,
                  try !RecapRecovery.gatesConversation(db, id: id) else { return nil }
            return try items(db, conversation: id, scope: job.scope)
        }
        guard let found else { return 0 }
        let handoff = RemindersHandoff(database: database, phone: phone)
        var sent = 0, problems = 0, blocked: String?
        sending: for item in found {
            do {
                switch try await handoff.send(itemUID: item.uid, listID: listID) {
                case .sent, .linked: sent += 1
                case .alreadySent, .uncertain: break
                }
            } catch is CancellationError {
                // Item-level handoff receipts keep earlier successes from being sent again on the next pass.
                await note(nil, sent: sent)
                return sent
            } catch AskActionError.denied {
                blocked = needsAccess; break sending
            } catch RemindersHandoff.HandoffError.noList {
                blocked = noList; break sending
            } catch AskActionError.noCalendar {
                blocked = noList; break sending
            } catch RemindersHandoff.HandoffError.missingItem {
                continue
            } catch {
                problems += 1
            }
        }
        if let blocked { await note(blocked, sent: sent); return sent }
        if problems > 0 {
            let tries = job.tries + 1
            await note(failed, state: tries >= maxTries ? gaveUp : pending, sent: sent, tries: tries)
            return sent
        }
        try? await database.queue.write { try record($0, key: key, conversation: id, state: done, sent: sent) }
        return sent
    }

    /// What the editor says about a routine's sends so far.
    struct Status: Equatable {
        var sent = 0
        var waiting = 0
        var note: String?
        var line: String {
            if note == RoutineReminders.uncertain { return "A commitment may have been sent. Check Reminders before sending it again." }
            if waiting > 0, let note {
                switch note {
                case RoutineReminders.needsAccess: return "Waiting: allow Recap to use Reminders in Settings."
                case RoutineReminders.noList: return "Waiting: choose a Reminders list in Settings."
                default: return "Some commitments couldn’t be sent. Recap will try again with the next recap."
                }
            }
            if sent > 0 { return sent == 1 ? "1 commitment sent so far." : "\(sent) commitments sent so far." }
            return "Nothing sent yet."
        }
    }
    static func status(_ db: Database, rule: UUID) throws -> Status {
        var status = Status()
        for row in try Row.fetchAll(db, sql: """
            SELECT rf.changes, EXISTS(SELECT 1 FROM handoff h JOIN item i ON i.uid=h.item_uid
                  WHERE i.conversation_id=rf.conversation_id AND h.destination='reminders' AND h.state='sending') AS unresolved
            FROM routine_filed rf WHERE rule_id=? AND \(RoutineFiling.undoneSQL) IS NULL
            """,
                                    arguments: [rule.uuidString.lowercased()]) {
            guard let changes = try? JSONDecoder().decode(RoutineFiling.Changes.self, from: Data((row["changes"] as String).utf8)) else { continue }
            status.sent += changes.remindersSent ?? 0
            if changes.reminders == pending {
                status.waiting += 1
                if status.note != uncertain { status.note = changes.remindersNote ?? status.note }
            }
            if changes.reminders != nil, (row["unresolved"] as Bool) { status.note = uncertain }
        }
        return status
    }
}
