import Foundation
import EventKit
import GRDB

@MainActor protocol ClaudeExternalDestination: RemindersDestinationStore {
    func ensureClaudeEvent(key: String, payload: ClaudeFeedPayload) async throws -> String
    func removeClaudeObject(kind: String, id: String) throws
}

extension EventKitPhoneActionStore: ClaudeExternalDestination {
    func ensureClaudeEvent(key: String, payload: ClaudeFeedPayload) async throws -> String {
        guard let start = ClaudeExternal.date(payload.start), let end = ClaudeExternal.date(payload.end), end > start else {
            throw ClaudeFeedRejection(reason:"The event dates are invalid.")
        }
        let status = EKEventStore.authorizationStatus(for:.event)
        if status == .notDetermined {
            guard isForeground() else { throw ClaudeFeedError.response }
            guard try await store.requestFullAccessToEvents() else { throw ClaudeFeedRejection(reason:"Calendar access was not allowed. Enable Calendar access in Settings to receive events from Claude.") }
        } else if status != .fullAccess {
            throw ClaudeFeedRejection(reason:"Calendar access was not allowed. Enable Calendar access in Settings to receive events from Claude.")
        }
        let marker = RemindersHandoff.link(itemUID:key)
        // A retry after an interrupted save adopts the same EventKit object.
        let predicate = store.predicateForEvents(withStart:start.addingTimeInterval(-86400),end:end.addingTimeInterval(86400),calendars:nil)
        if let existing = store.events(matching:predicate).first(where:{ $0.url == marker }) { return existing.calendarItemIdentifier }
        let event = EKEvent(eventStore:store)
        event.title = try ClaudeEdits.require(payload.title); event.startDate = start; event.endDate = end
        event.notes = payload.notes; event.location = payload.location; event.url = marker
        event.calendar = store.defaultCalendarForNewEvents
        guard event.calendar != nil else { throw ClaudeFeedRejection(reason:"No writable default calendar is available.") }
        do { try store.save(event,span:.thisEvent,commit:true) }
        catch { throw ClaudeFeedRejection(reason:"Calendar could not save this event.") }
        return event.calendarItemIdentifier
    }
    func removeClaudeObject(kind: String, id: String) throws {
        let entity: EKEntityType = kind == "create_event" ? .event : .reminder
        guard EKEventStore.authorizationStatus(for:entity) == .fullAccess else {
            throw ClaudeFeedRejection(reason:"Access is no longer allowed. Enable access in Settings before using Undo.")
        }
        guard let object = store.calendarItem(withIdentifier:id) else { return }
        if kind == "create_event", let event = object as? EKEvent { try store.remove(event,span:.thisEvent,commit:true) }
        else if let reminder = object as? EKReminder { try store.remove(reminder,commit:true) }
    }
}

enum ClaudeExternal {
    static func date(_ value: String?) -> Date? {
        guard let value else { return nil }
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime,.withFractionalSeconds]
        return f.date(from:value) ?? ISO8601DateFormatter().date(from:value)
    }
}

extension ClaudeFeedApplier {
    func applyExternal(_ item: ClaudeFeedItem, account: String, key: String) async throws {
        let database = repository.database, payload = item.payload
        let uid = payload.follow_up_id ?? "mcp-reminder:"+key
        // Stage only local work. 'applying' rows are never acknowledged or exposed as applied.
        var undo = try await database.queue.write { db -> ClaudeEditUndo in
            if let json = try String.fetchOne(db,sql:"SELECT undo_json FROM claude_feed_application WHERE account_id=? AND change_id=? AND state='applying'",arguments:[account,item.id]) {
                return try JSONDecoder().decode(ClaudeEditUndo.self,from:Data(json.utf8))
            }
            let conversation = try ClaudeEdits.conversation(db,payload), cid: Int64 = conversation["id"]
            _ = try ClaudeEdits.require(payload.title)
            if item.kind == "create_event" {
                guard let start = ClaudeExternal.date(payload.start), let end = ClaudeExternal.date(payload.end), end > start else { throw ClaudeFeedRejection(reason:"The event dates are invalid.") }
            }
            var value = ClaudeEditUndo(conversationID:cid,day:conversation["day"])
            if item.kind == "create_reminder" {
                if payload.follow_up_id != nil {
                    let followUp = try ClaudeEdits.followUp(db,uid)
                    guard (followUp["conversation_id"] as Int64) == cid else { throw ClaudeFeedRejection(reason:"The follow-up belongs to another conversation.") }
                } else {
                    try value.capture(db,table:"item",filter:"uid=?",values:[.string(uid)])
                    var follow = payload; follow.owner = "Me"
                    try ClaudeEdits.addItem(db,database:database,conversation:cid,uid:uid,text:ClaudeEdits.require(payload.title),kind:"promise",payload:follow)
                }
                let prior = try String.fetchOne(db,sql:"SELECT state FROM handoff WHERE item_uid=? AND destination='reminders'",arguments:[uid])
                if prior == nil || prior == "failed" { value.externalKind = item.kind }
                try value.capture(db,table:"handoff",filter:"item_uid=? AND destination='reminders'",values:[.string(uid)])
            }
            try value.freezeCapture(db,table:"item")
            try ClaudeFeedStore.record(db,account:account,item:item,importID:nil,title:payload.title,state:"applying")
            try ClaudeEdits.persistUndo(value,db:db,key:key)
            return value
        }
        var linked = false
        do {
            if item.kind == "create_event" {
                undo.externalID = try await external.ensureClaudeEvent(key:key,payload:payload)
            } else {
                let handoff = RemindersHandoff(database:database,phone:external)
                let outcome = try await handoff.send(itemUID:uid,listID:reminderList(),title:payload.title,due:ClaudeExternal.date(payload.due),notes:payload.notes,by:"Claude")
                if outcome == .uncertain { throw ClaudeFeedRejection(reason:"Reminders may have saved this follow-up. Check Reminders before sending it again.") }
                if outcome == .sent || undo.externalKind == item.kind {
                    undo.externalID = try await database.queue.read { try String.fetchOne($0,sql:"SELECT external_id FROM handoff WHERE item_uid=? AND destination='reminders'",arguments:[uid]) }
                }
                // Read "linked" from the durable row, not just this call's outcome: a retry after a crash
                // between the link and the receipt gets .alreadySent for a reminder the owner already had.
                let marker = try await database.queue.read { try String.fetchOne($0,sql:"SELECT error FROM handoff WHERE item_uid=? AND destination='reminders' AND state='sent'",arguments:[uid]) }
                linked = outcome == .linked || marker == "linked"
            }
            undo.externalKind = item.kind
            // A reminder the owner already had is linked, not created: Undo must never remove it.
            if linked { undo.externalKind = nil; undo.externalID = nil }
            let completed = undo
            try await database.queue.write { db in
                try db.execute(sql:"UPDATE claude_feed_application SET state='applied' WHERE account_id=? AND change_id=?",arguments:[account,item.id])
                var inverse = completed
                inverse.ownerChangedDuringExternalApply = try inverse.frozenCaptureChanged(db,table:"item")
                inverse.statements = []
                try inverse.finishCapture(db)
                try ClaudeEdits.persistUndo(inverse,db:db,key:key)
                try ClaudeEdits.journal(db,key:key,item:item)
                if let day = completed.day { try ProcessingStore(database:database).bumpScopes(db,day:day) }
            }
        } catch {
            let reason: String?
            if let rejection = error as? ClaudeFeedRejection { reason = rejection.reason }
            else if let error = error as? AskActionError { reason = error.localizedDescription }
            else if let error = error as? RemindersHandoff.HandoffError { reason = error.localizedDescription }
            else { reason = nil }
            guard let reason else { throw error }
            let previous = undo
            try await database.queue.write { db in
                // Refusal rolls back only provisional values the owner has not since changed.
                var inverse = previous
                inverse.statements = []
                try inverse.finishCapture(db)
                try inverse.run(db)
                try db.execute(sql:"DELETE FROM claude_feed_application WHERE account_id=? AND change_id=? AND state='applying'",arguments:[account,item.id])
            }
            throw ClaudeFeedRejection(reason:reason)
        }
    }
}
