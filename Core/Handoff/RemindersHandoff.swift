import Foundation
import GRDB

struct ReminderList: Identifiable, Equatable {
    let id: String
    let title: String
}

/// ACT1's EventKit wrapper also supplies FU1's explicit list and backlink writes.
@MainActor protocol RemindersDestinationStore {
    func requestReminders() async throws -> Bool
    func reminderLists() -> [ReminderList]
    func saveReminder(title: String, listID: String, url: URL) throws -> String
    func saveReminder(title: String, listID: String, url: URL, due: Date?, notes: String?) throws -> String
    /// CTXI1 reads. Never ask for access: with anything less than full access they return nothing.
    var remindersFullAccess: Bool { get }
    func incompleteReminders() async -> [ReminderSnapshot]
    /// The reminders that still exist, by id. An id missing from the result was deleted.
    func reminders(ids: [String]) async -> [String: ReminderSnapshot]
}

extension RemindersDestinationStore {
    var remindersFullAccess: Bool { false }
    func incompleteReminders() async -> [ReminderSnapshot] { [] }
    func reminders(ids: [String]) async -> [String: ReminderSnapshot] { [:] }
    func saveReminder(title: String, listID: String, url: URL, due: Date?, notes: String?) throws -> String {
        try saveReminder(title:title,listID:listID,url:url)
    }
}

@MainActor final class RemindersHandoff {
    /// `linked`: a matching reminder already existed, so none was created.
    enum Outcome: Equatable { case sent, alreadySent, uncertain, linked }
    enum HandoffError: LocalizedError {
        case noList, missingItem
        var errorDescription: String? {
            switch self {
            case .noList: return "Choose a Reminders list in Settings."
            case .missingItem: return "This commitment is no longer available."
            }
        }
    }
    let database: RecapDatabase
    let phone: any RemindersDestinationStore
    init(database: RecapDatabase, phone: any RemindersDestinationStore) {
        self.database = database; self.phone = phone
    }
    nonisolated static func link(itemUID: String) -> URL {
        var parts = URLComponents()
        parts.scheme = RecapIdentity.urlScheme; parts.host = "follow-up"
        parts.queryItems = [URLQueryItem(name: "item", value: itemUID)]
        return parts.url!
    }
    nonisolated static func itemUID(in url: URL) -> String? {
        guard url.scheme == RecapIdentity.urlScheme, url.host == "follow-up",
              let uid = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "item" })?.value,
              !uid.isEmpty else { return nil }
        return uid
    }
    func states() throws -> [String: String] { try database.queue.read(Self.states) }
    /// Follow-ups tied to a reminder the owner already had, not one Recap created.
    func linkedUIDs() throws -> Set<String> { try database.queue.read(Self.linkedUIDs) }
    /// Read states and linked follow-ups without blocking the caller. The recap summary and the send run on the
    /// main actor, where a synchronous read would wait if other work holds every reader.
    func snapshot() async throws -> (states: [String: String], linked: Set<String>) {
        try await database.queue.read { db in (try Self.states(db), try Self.linkedUIDs(db)) }
    }
    private func loadStates() async throws -> [String: String] { try await database.queue.read { db in try Self.states(db) } }
    private nonisolated static func states(_ db: Database) throws -> [String: String] {
        Dictionary(uniqueKeysWithValues: try Row.fetchAll(db, sql: "SELECT item_uid,state FROM handoff WHERE destination='reminders'")
            .map { ($0["item_uid"] as String, $0["state"] as String) })
    }
    private nonisolated static func linkedUIDs(_ db: Database) throws -> Set<String> {
        Set(try String.fetchAll(db, sql: "SELECT item_uid FROM handoff WHERE destination='reminders' AND state='sent' AND error='linked'"))
    }
    func send(itemUID: String, listID: String, title: String? = nil, due: Date? = nil, notes: String? = nil, by: String? = nil) async throws -> Outcome {
        guard !listID.isEmpty else { throw HandoffError.noList }
        // Check completed/uncertain sends before asking EventKit for access again.
        if let state = try await loadStates()[itemUID], state != "failed" {
            return state == "sent" ? .alreadySent : .uncertain
        }
        guard try await phone.requestReminders() else { throw AskActionError.denied }
        try Task.checkCancellation()
        guard phone.reminderLists().contains(where: { $0.id == listID }) else { throw HandoffError.noList }
        let at = Int64((Date().timeIntervalSince1970 * 1000).rounded())
        let item = try reserve(itemUID: itemUID, listID: listID, at: at)
        guard let item else { return try await loadStates()[itemUID] == "sent" ? .alreadySent : .uncertain }
        // CTXI1: a reminder the owner already has for this follow-up is linked, never duplicated.
        let match: ReminderSnapshot? = phone.remindersFullAccess ? await existingMatch(title: title ?? item.text, due: due ?? ReminderMatcher.dueDate(item.dueDate)) : nil
        if Task.isCancelled {
            // Nothing was written to EventKit: release the reservation so a later Send simply retries.
            try markFailed(itemUID: itemUID, error: "cancelled")
            throw CancellationError()
        }
        if let match {
            try finish(item: item, externalID: match.id, at: at, by: by, linked: true)
            return .linked
        }
        let externalID: String
        do { externalID = try phone.saveReminder(title: title ?? item.text, listID: listID, url: Self.link(itemUID: item.uid), due:due, notes:notes) }
        catch {
            try markFailed(itemUID: itemUID)
            throw error
        }
        try finish(item: item, externalID: externalID, at: at, by:by)
        return .sent
    }

    /// An incomplete reminder that is already this follow-up, unless another follow-up claimed it.
    private func existingMatch(title: String, due: Date?) async -> ReminderSnapshot? {
        let candidates = await phone.incompleteReminders()
        guard !candidates.isEmpty else { return nil }
        let claimed: Set<String> = (try? await database.queue.read { db in
            Set(try String.fetchAll(db, sql: "SELECT external_id FROM handoff WHERE destination='reminders' AND external_id IS NOT NULL"))
        }) ?? []
        return ReminderMatcher.match(title: title, due: due, in: candidates.filter { !claimed.contains($0.id) })
    }

    private func reserve(itemUID: String, listID: String, at: Int64) throws -> ProcessingStore.Item? {
        let database = self.database
        return try database.queue.write { db in
            if let state = try String.fetchOne(db, sql: "SELECT state FROM handoff WHERE item_uid=? AND destination='reminders'", arguments: [itemUID]), state != "failed" { return nil }
            guard let item = try ProcessingStore(database: database).readItem(db, uid: itemUID),
                  item.kind == "promise", item.ownerState != "dropped", item.dupOf == nil else { throw HandoffError.missingItem }
            try db.execute(sql: """
                INSERT INTO handoff(uid,item_id,item_uid,destination,target_id,sent_text,created_at)
                VALUES(?,?,?,'reminders',?,?,?)
                ON CONFLICT(item_uid,destination) DO UPDATE SET state='sending',target_id=excluded.target_id,
                  sent_text=excluded.sent_text,error=NULL,completion_synced=0
                """, arguments: [UUID().uuidString, item.id, item.uid, listID, item.text, at])
            let id = try Int64.fetchOne(db, sql: "SELECT id FROM handoff WHERE item_uid=? AND destination='reminders'", arguments: [itemUID])!
            try db.execute(sql: "DELETE FROM handoff_source WHERE handoff_id=?", arguments: [id])
            for source in item.sources {
                try db.execute(sql: "INSERT OR IGNORE INTO handoff_source(handoff_id,segment_id,start_time,end_time) VALUES(?,?,?,?)",
                               arguments: [id, source.segmentID, source.startTime, source.endTime])
            }
            return item
        }
    }

    private func markFailed(itemUID: String, error: String = "save_failed") throws {
        try database.queue.write { db in
            try db.execute(sql: "UPDATE handoff SET state='failed',error=? WHERE item_uid=? AND destination='reminders'", arguments: [error, itemUID])
        }
    }

    private func finish(item: ProcessingStore.Item, externalID: String, at: Int64, by: String?, linked: Bool = false) throws {
        let itemUID = item.uid
        // If this commit fails, the durable 'sending' row stays uncertain. Never auto-send it again.
        try database.queue.write { db in
            try db.execute(sql: "UPDATE handoff SET state='sent',external_id=?,sent_at=?,error=? WHERE item_uid=? AND destination='reminders'", arguments: [externalID, at, linked ? "linked" : nil, itemUID])
            let row = try Row.fetchOne(db, sql: "SELECT uid FROM handoff WHERE item_uid=? AND destination='reminders'", arguments: [itemUID])!
            var payload: [String: Any] = ["uid": item.uid, "kind": item.kind, "text": item.text,
                "evidence": item.evidence, "direction": item.direction, "person_name": item.personName ?? "",
                "thread_title": item.threadTitle ?? "", "due_date": item.dueDate, "confidence": item.confidence,
                "sources": item.sources.map { ["segment_uid": $0.segmentUID, "start_time": $0.startTime, "end_time": $0.endTime, "quote": $0.quote] as [String: Any] },
                "handoff": ["handoff_uid": row["uid"] as String, "destination": "reminders", "external_id": externalID, "sent_at": at, "linked": linked]]
            if let by { payload["by"] = by }
            let json = String(decoding: try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]), as: UTF8.self)
            try db.execute(sql: "INSERT INTO owner_action(uid,kind,at,item_uid,payload,replayed_at) VALUES(?,'handoff',?,?,?,?)", arguments: [UUID().uuidString, at, itemUID, json, at])
        }
    }
}
