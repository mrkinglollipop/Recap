import Foundation
import UserNotifications

/// Where the pendant reminder is scheduled. The app uses `UNUserNotificationCenter`; tests use a fake.
protocol PendantSyncReminderCenter: AnyObject {
    func schedule(at date: Date, identifier: String, title: String, body: String)
    func cancel(identifier: String)
}

/// The pendant records into its ring whenever Recap is not connected. A full ring overwrites its oldest audio,
/// and swiping the app away prevents Bluetooth from waking it. Each contact with the pendant moves one local
/// notification to `delay` later. It fires even if Recap is no longer running, once per silence. The next contact
/// moves it again. Forget cancels it. Permission is never asked for here: without it nothing is shown.
final class PendantSyncReminder {
    static let identifier = "pendant-sync-reminder"
    static let delay: TimeInterval = 12 * 3_600
    /// Moving the request on every pendant event would rewrite it every few seconds; within this slack it stays.
    static let slack: TimeInterval = 15 * 60
    static let title = "Your pendant hasn't synced in 12 hours"
    static let body = "Open Recap with your pendant nearby so its audio is saved before its storage fills."
    private let center: PendantSyncReminderCenter
    private var scheduledFor: Date?
    init(center: PendantSyncReminderCenter = SystemPendantSyncReminderCenter()) { self.center = center }

    /// Recap heard from the pendant at `date`.
    func heard(at date: Date) {
        let target = date.addingTimeInterval(Self.delay)
        if let scheduledFor, target.timeIntervalSince(scheduledFor) < Self.slack, target >= scheduledFor { return }
        scheduledFor = target
        center.schedule(at: target, identifier: Self.identifier, title: Self.title, body: Self.body)
    }
    /// The pendant was forgotten: nothing to remind about.
    func cancel() {
        scheduledFor = nil
        center.cancel(identifier: Self.identifier)
    }
}

final class SystemPendantSyncReminderCenter: PendantSyncReminderCenter {
    private let center: UNUserNotificationCenter
    init(center: UNUserNotificationCenter = .current()) { self.center = center }
    func schedule(at date: Date, identifier: String, title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let seconds = max(1, date.timeIntervalSinceNow)
        // Same identifier: adding replaces the pending request.
        center.add(UNNotificationRequest(identifier: identifier, content: content,
                                         trigger: UNTimeIntervalNotificationTrigger(timeInterval: seconds, repeats: false)))
    }
    func cancel(identifier: String) {
        center.removePendingNotificationRequests(withIdentifiers: [identifier])
    }
}
