import Foundation
import EventKit
#if os(iOS)
import UIKit
#endif
import GRDB

/// The only phone writes Ask can request. Implementations never look up existing items.
@MainActor protocol PhoneActionStore {
    func requestReminders() async throws -> Bool
    func requestEvents() async throws -> Bool
    func addReminder(title: String, due: Date?, listID: String?) throws -> String
    func addEvent(title: String, start: Date, end: Date) throws -> String
    func deleteReminder(identifier: String) throws
    func deleteEvent(identifier: String) throws
}

@MainActor final class EventKitPhoneActionStore: PhoneActionStore, RemindersDestinationStore {
    let isForeground: @MainActor () -> Bool
    init(isForeground: (@MainActor () -> Bool)? = nil) {
        #if os(iOS)
        self.isForeground = isForeground ?? { UIApplication.shared.applicationState == .active }
        #else
        self.isForeground = isForeground ?? { true }
        #endif
    }
    lazy var store = EKEventStore()
    func requestReminders() async throws -> Bool { try await store.requestFullAccessToReminders() }
    func requestEvents() async throws -> Bool { try await store.requestWriteOnlyAccessToEvents() }
    func reminderLists() -> [ReminderList] {
        store.calendars(for: .reminder).filter(\.allowsContentModifications)
            .map { ReminderList(id: $0.calendarIdentifier, title: $0.title) }
            .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }
    func saveReminder(title: String, listID: String, url: URL) throws -> String {
        guard let calendar = store.calendar(withIdentifier: listID), calendar.allowsContentModifications,
              calendar.allowedEntityTypes.contains(.reminder) else { throw AskActionError.noCalendar }
        let reminder = EKReminder(eventStore: store)
        reminder.title = title; reminder.calendar = calendar; reminder.url = url
        try store.save(reminder, commit: true)
        return reminder.calendarItemIdentifier
    }
    func saveReminder(title: String, listID: String, url: URL, due: Date?, notes: String?) throws -> String {
        guard let calendar = store.calendar(withIdentifier:listID), calendar.allowsContentModifications,
              calendar.allowedEntityTypes.contains(.reminder) else { throw AskActionError.noCalendar }
        let reminder = EKReminder(eventStore:store)
        reminder.title = title; reminder.calendar = calendar; reminder.url = url; reminder.notes = notes
        if let due { reminder.dueDateComponents = Calendar.autoupdatingCurrent.dateComponents([.year,.month,.day,.hour,.minute],from:due) }
        try store.save(reminder,commit:true)
        return reminder.calendarItemIdentifier
    }
    var remindersFullAccess: Bool { EKEventStore.authorizationStatus(for: .reminder) == .fullAccess }
    nonisolated static func snapshot(_ reminder: EKReminder) -> ReminderSnapshot {
        ReminderSnapshot(id: reminder.calendarItemIdentifier, title: reminder.title ?? "",
                         due: reminder.dueDateComponents.flatMap { Calendar.autoupdatingCurrent.date(from: $0) },
                         isCompleted: reminder.isCompleted)
    }
    func incompleteReminders() async -> [ReminderSnapshot] {
        guard remindersFullAccess else { return [] }
        let store = self.store
        let predicate = store.predicateForIncompleteReminders(withDueDateStarting: nil, ending: nil, calendars: nil)
        return await withCheckedContinuation { continuation in
            store.fetchReminders(matching: predicate) { reminders in
                continuation.resume(returning: (reminders ?? []).map { Self.snapshot($0) })
            }
        }
    }
    func reminders(ids: [String]) async -> [String: ReminderSnapshot] {
        guard remindersFullAccess else { return [:] }
        store.refreshSourcesIfNecessary()
        var found: [String: ReminderSnapshot] = [:]
        for id in ids {
            if let reminder = store.calendarItem(withIdentifier: id) as? EKReminder { found[id] = Self.snapshot(reminder) }
        }
        return found
    }
    func addReminder(title: String, due: Date?, listID: String?) throws -> String {
        let reminder = EKReminder(eventStore: store)
        reminder.title = title
        reminder.calendar = listID.flatMap { store.calendar(withIdentifier: $0) } ?? store.defaultCalendarForNewReminders()
        guard reminder.calendar != nil else { throw AskActionError.noCalendar }
        if let due {
            var calendar = Calendar(identifier: .gregorian); calendar.timeZone = .autoupdatingCurrent
            var components = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: due)
            components.timeZone = calendar.timeZone
            reminder.dueDateComponents = components
        }
        try store.save(reminder, commit: true)
        return reminder.calendarItemIdentifier
    }
    func addEvent(title: String, start: Date, end: Date) throws -> String {
        let event = EKEvent(eventStore: store)
        event.title = title; event.startDate = start; event.endDate = end
        event.timeZone = .autoupdatingCurrent
        event.calendar = store.defaultCalendarForNewEvents
        guard event.calendar != nil else { throw AskActionError.noCalendar }
        try store.save(event, span: .thisEvent, commit: true)
        return event.eventIdentifier
    }
    func deleteReminder(identifier: String) throws {
        guard let reminder = store.calendarItem(withIdentifier: identifier) as? EKReminder else { return }
        try store.remove(reminder, commit: true)
    }
    func deleteEvent(identifier: String) throws {
        guard let event = store.event(withIdentifier: identifier) else { return }
        try store.remove(event, span: .thisEvent, commit: true)
    }
}

enum AskActionError: LocalizedError {
    case badArguments, denied, noCalendar
    var errorDescription: String? {
        switch self {
        case .badArguments: return "Check the title and local date and time."
        case .denied: return "Access was not allowed."
        case .noCalendar: return "No default calendar or reminder list is available."
        }
    }
}

struct AskAction: Identifiable, FetchableRecord {
    let uid: String
    let exchangeID: Int64
    let kind: String
    let title: String
    let start: String
    let end: String
    let target: String
    let state: String
    let detail: String
    var id: String { uid }
    init(row: Row) {
        uid = row["uid"]; exchangeID = row["exchange_id"]; kind = row["kind"]; title = row["title"]
        start = row["start"]; end = row["end"]; target = row["target"]; state = row["state"]; detail = row["detail"]
    }
    var timing: String {
        guard let date = AskActionStore.date(start) else { return "No due date" }
        let first = date.formatted(date: .abbreviated, time: .shortened)
        guard kind == "event", let last = AskActionStore.date(end) else { return first }
        return first + " – " + last.formatted(date: .abbreviated, time: .shortened)
    }
}

struct AskActionStore {
    let database: RecapDatabase
    static func formatter(_ zone: TimeZone) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = zone; formatter.dateFormat = "yyyy-MM-dd'T'HH:mm"; formatter.isLenient = false
        return formatter
    }
    static func date(_ text: String, timeZone: TimeZone = .autoupdatingCurrent) -> Date? {
        let formatter = formatter(timeZone)
        guard text.count == 16, let date = formatter.date(from: text), formatter.string(from: date) == text else { return nil }
        return date
    }
    func propose(kind: String, title: String, start: String, end: String, target: String,
                 exchangeID: Int64, exchangeUID: String, timeZone: TimeZone) throws -> String {
        guard !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw AskActionError.badArguments }
        let first = Self.date(start, timeZone: timeZone)
        var last = end
        if kind == "event" {
            guard let first else { throw AskActionError.badArguments }
            if last.isEmpty { last = Self.formatter(timeZone).string(from: first.addingTimeInterval(3600)) }
            guard let finish = Self.date(last, timeZone: timeZone), finish > first else { throw AskActionError.badArguments }
        } else if !start.isEmpty && first == nil { throw AskActionError.badArguments }
        let uid = UUID().uuidString
        try database.queue.write { db in
            guard try Bool.fetchOne(db, sql: "SELECT 1 FROM ask_exchange WHERE id=? AND uid=? AND state='asking'", arguments: [exchangeID, exchangeUID]) == true else { throw AskStore.StoreError.notFound }
            try db.execute(sql: "INSERT INTO ask_action(uid,exchange_id,kind,title,start,end,target) VALUES(?,?,?,?,?,?,?)", arguments: [uid, exchangeID, kind, title, start, last, target])
        }
        return uid
    }
    func actions(threadID: Int64) throws -> [AskAction] {
        try database.queue.read { db in
            try AskAction.fetchAll(db, sql: """
                SELECT a.* FROM ask_action a JOIN ask_exchange e ON e.id=a.exchange_id
                WHERE e.thread_id=? ORDER BY a.rowid
                """, arguments: [threadID]).filter { try !AskStore.awaitingForget(db, exchangeID: $0.exchangeID) }
        }
    }
    func action(uid: String) throws -> AskAction? {
        try database.queue.read { db in
            guard let action = try AskAction.fetchOne(db, sql: "SELECT * FROM ask_action WHERE uid=?", arguments: [uid]),
                  try !AskStore.awaitingForget(db, exchangeID: action.exchangeID) else { return nil }
            return action
        }
    }
    func finish(uid: String, state: String, detail: String = "") throws {
        try database.queue.write {
            let target = state == "cancelled" ? "{}" : nil
            try $0.execute(sql: "UPDATE ask_action SET state=?,detail=?,target=coalesce(?,target) WHERE uid=? AND state='proposed'",
                           arguments: [state, detail, target, uid])
        }
    }

    @MainActor func create(kind: String, title: String, start: String, end: String, exchangeID: Int64,
                           exchangeUID: String, timeZone: TimeZone, phone: any PhoneActionStore,
                           reminderListID: String?) async throws -> String {
        guard !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw AskActionError.badArguments }
        let first = Self.date(start, timeZone: timeZone)
        var last = end
        if kind == "event" {
            guard let first else { throw AskActionError.badArguments }
            if last.isEmpty { last = Self.formatter(timeZone).string(from: first.addingTimeInterval(3600)) }
            guard let finish = Self.date(last, timeZone: timeZone), finish > first else { throw AskActionError.badArguments }
            guard try await phone.requestEvents() else { throw AskActionError.denied }
        } else {
            guard start.isEmpty || first != nil else { throw AskActionError.badArguments }
            guard try await phone.requestReminders() else { throw AskActionError.denied }
        }
        let identifier: String
        if kind == "event" {
            identifier = try phone.addEvent(title: title, start: first!, end: Self.date(last, timeZone: timeZone)!)
        } else {
            identifier = try phone.addReminder(title: title, due: first, listID: reminderListID)
        }
        return try recordCreated(kind: kind, title: title, start: start, end: last, identifier: identifier, exchangeID: exchangeID, exchangeUID: exchangeUID)
    }

    /// Synchronous on purpose: from an async function GRDB's async `write` overload would be chosen and need `await`.
    private func recordCreated(kind: String, title: String, start: String, end: String, identifier: String,
                               exchangeID: Int64, exchangeUID: String) throws -> String {
        let uid = UUID().uuidString
        try database.queue.write { db in
            guard try Bool.fetchOne(db, sql: "SELECT 1 FROM ask_exchange WHERE id=? AND uid=? AND state='asking'", arguments: [exchangeID, exchangeUID]) == true else { throw AskStore.StoreError.notFound }
            try db.execute(sql: "INSERT INTO ask_action(uid,exchange_id,kind,title,start,end,target,state,detail) VALUES(?,?,?,?,?,?,?,'added','Done · Undo available')", arguments: [uid, exchangeID, kind, title, start, end, identifier])
        }
        return uid
    }

    @MainActor func undoExternal(_ action: AskAction, phone: any PhoneActionStore) throws {
        if action.kind == "reminder" { try phone.deleteReminder(identifier: action.target) }
        else if action.kind == "event" { try phone.deleteEvent(identifier: action.target) }
        else { return }
        try database.queue.write { try $0.execute(sql: "UPDATE ask_action SET state='undone',detail='Undone' WHERE uid=? AND state='added'", arguments: [action.uid]) }
    }
}
