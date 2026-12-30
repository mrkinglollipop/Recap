import Foundation
import UserNotifications
import GRDB

/// Phone-local notification diagnostics. `connection_event` is deliberately outside the mirror; these rows contain
/// identifiers and counts only, never notification titles or bodies.
enum NotificationDiagnostics {
    static let presentedKind = "notification_presented"
    static let scheduledKind = "notification_scheduled"
    static let continuedKind = "continued_task"
    private static let retention: TimeInterval = 14 * 24 * 60 * 60

    static func presentedDetail(_ request: UNNotificationRequest,
                                options: UNNotificationPresentationOptions) -> String {
        let category = token(request.content.categoryIdentifier, limit: 64)
        let identifier = token(String(request.identifier.prefix(40)), limit: 40)
        return "category=\(category) request_prefix=\(identifier) trigger=\(triggerType(request.trigger)) options=\(optionNames(options))"
    }

    static func scheduleDetail(added: Int, removed: Int, skippedPast: Int, skippedDuplicate: Int,
                               soonest: TimeInterval?) -> String {
        let distance = soonest.map { String(Int($0.rounded())) } ?? "none"
        return "added=\(added) removed=\(removed) skipped_past=\(skippedPast) skipped_duplicate=\(skippedDuplicate) soonest_s=\(distance)"
    }

    /// One line for a local notification handed to the system (immediate or scheduled), in the `scheduled` shape plus
    /// the posting `source`. Call after `add` is accepted, from every code path that posts one.
    static func recordPosted(_ request: UNNotificationRequest, source: String, now: Date = Date()) {
        let lead = (request.trigger as? UNCalendarNotificationTrigger)?.nextTriggerDate().map { max(0, $0.timeIntervalSince(now)) } ?? 0
        record(kind: scheduledKind, detail: scheduleDetail(added: 1, removed: 0, skippedPast: 0, skippedDuplicate: 0, soonest: lead)
            + " source=\(token(source, limit: 32)) category=\(token(request.content.categoryIdentifier, limit: 64))"
            + " trigger=\(triggerType(request.trigger))")
    }

    /// Start and end lines for the "Transcribing audio" continued-processing task; `detail` is a few key=value words.
    static func recordContinued(_ event: String, detail: String = "") {
        record(kind: continuedKind, detail: ("event=" + event + " " + detail).trimmingCharacters(in: .whitespaces))
    }

    static func record(kind: String, detail: String) {
        Task {
            guard let database = try? RecapStorage.shared.get().database else { return }
            try? database.queue.write { db in
                let now = Date().timeIntervalSince1970
                try db.execute(sql: "DELETE FROM connection_event WHERE kind IN (?,?,?) AND time<?",
                               arguments: [Self.presentedKind, Self.scheduledKind, Self.continuedKind, now - Self.retention])
                try db.execute(sql: "INSERT INTO connection_event(time,kind,detail,app_state) VALUES(?,?,?,'unknown')",
                               arguments: [now, kind, detail])
            }
        }
    }

    private static func triggerType(_ trigger: UNNotificationTrigger?) -> String {
        switch trigger {
        case is UNCalendarNotificationTrigger: return "calendar"
        case is UNTimeIntervalNotificationTrigger: return "interval"
        #if os(iOS)
        case is UNLocationNotificationTrigger: return "location"
        #endif
        case nil: return "immediate"
        default: return "other"
        }
    }

    private static func optionNames(_ options: UNNotificationPresentationOptions) -> String {
        var names = [String]()
        if options.contains(.banner) { names.append("banner") }
        if options.contains(.list) { names.append("list") }
        if options.contains(.sound) { names.append("sound") }
        if options.contains(.badge) { names.append("badge") }
        return names.isEmpty ? "none" : names.joined(separator: ",")
    }

    private static func token(_ value: String, limit: Int) -> String {
        String(value.prefix(limit).map { $0.isLetter || $0.isNumber || "-_.".contains($0) ? $0 : "_" })
    }
}
