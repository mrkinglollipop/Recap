import Foundation
import UserNotifications
import GRDB

/// RUL-C: "Notify When It Runs". A When rule that fires posts a local notification with its sentence; time rules
/// have theirs scheduled ahead, so they arrive on time even while Recap is suspended (RUL scope §1, Triggers).
/// Permission is asked when the owner turns the switch on (`requestIfNeeded`), never at launch.
final class LocalRuleNotifier: RuleNotifier {
    static let category = "recording-rule"
    static let scheduledPrefix = "recording-rule-at-"
    private let center: UNUserNotificationCenter
    private let calendar: () -> Calendar
    /// What the last call scheduled. Removed directly, so two quick reschedules never leave the older set behind;
    /// the first call also sweeps leftovers from an earlier launch.
    private var scheduledIDs: [String]?
    private let scheduleLock = NSLock()
    private let now: () -> Date
    /// A request this close to now would fire immediately, possibly while the app is open: never schedule it.
    static let minimumLead: TimeInterval = 10
    init(center: UNUserNotificationCenter = .current(), calendar: @escaping () -> Calendar = { .current }, now: @escaping () -> Date = Date.init) {
        self.center = center; self.calendar = calendar; self.now = now
    }

    struct SchedulePlan {
        let requests: [UNNotificationRequest]
        let preservedIDs: Set<String>
        let skippedPast: Int
        let skippedDuplicate: Int
        let soonest: TimeInterval?

        var scheduledIDs: [String] { requests.map(\.identifier) + Array(preservedIDs) }
    }

    private static func identifier(for firing: RuleMomentFiring) -> String {
        "\(scheduledPrefix)\(firing.rule.id.uuidString)-\(Int(firing.time.timeIntervalSince1970))"
    }

    /// One request per future firing, never for a time that has passed or is about to; one id per rule and moment.
    static func requests(for firings: [RuleMomentFiring], calendar: Calendar, now: Date) -> [UNNotificationRequest] {
        schedulePlan(for: firings, calendar: calendar, now: now, previouslyScheduled: []).requests
    }

    /// Rebuilding must not create an imminent request, but it must retain the same request if an earlier schedule
    /// already installed it. Past requests and duplicate moments are never retained or created.
    static func schedulePlan(for firings: [RuleMomentFiring], calendar: Calendar, now: Date,
                             previouslyScheduled: Set<String>) -> SchedulePlan {
        var seen = Set<String>()
        var requests = [UNNotificationRequest]()
        var preservedIDs = Set<String>()
        var skippedPast = 0
        var skippedDuplicate = 0
        var soonest: TimeInterval?
        for firing in firings {
            let lead = firing.time.timeIntervalSince(now)
            guard lead > 0 else { skippedPast += 1; continue }
            let id = identifier(for: firing)
            guard seen.insert(id).inserted else { skippedDuplicate += 1; continue }
            soonest = min(soonest ?? lead, lead)
            if lead < minimumLead {
                if previouslyScheduled.contains(id) { preservedIDs.insert(id) }
                continue
            }
            let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: firing.time)
            requests.append(UNNotificationRequest(identifier: id, content: content(firing.rule),
                                                  trigger: UNCalendarNotificationTrigger(dateMatching: parts, repeats: false)))
        }
        return SchedulePlan(requests: requests, preservedIDs: preservedIDs, skippedPast: skippedPast,
                            skippedDuplicate: skippedDuplicate, soonest: soonest)
    }

    static func content(_ rule: RecordingRule) -> UNMutableNotificationContent {
        let content = UNMutableNotificationContent()
        content.title = rule.headline()
        content.body = rule.actionSummary
        content.sound = rule.delivery == .notification ? .default : nil
        content.categoryIdentifier = category
        return content
    }

    func post(_ rule: RecordingRule, firedAt date: Date) {
        let request = UNNotificationRequest(identifier: "recording-rule-\(rule.id.uuidString)",
                                            content: Self.content(rule), trigger: nil)
        center.add(request) { _ in }
        NotificationDiagnostics.record(kind: NotificationDiagnostics.scheduledKind,
                                       detail: NotificationDiagnostics.scheduleDetail(added: 1, removed: 0,
                                                                                       skippedPast: 0, skippedDuplicate: 0,
                                                                                       soonest: 0))
    }

    func schedule(_ firings: [RuleMomentFiring]) {
        scheduleLock.lock()
        defer { scheduleLock.unlock() }
        let previous = scheduledIDs
        let plan = Self.schedulePlan(for: firings, calendar: calendar(), now: now(),
                                     previouslyScheduled: Set(previous ?? []))
        scheduledIDs = plan.scheduledIDs
        if let previous {
            let removed = previous.filter { !plan.preservedIDs.contains($0) }
            center.removePendingNotificationRequests(withIdentifiers: removed)
            for request in plan.requests { center.add(request) { _ in } }
            record(plan, removed: removed.count)
            return
        }
        center.getPendingNotificationRequests { [weak self, center] pending in
            guard let self else { return }
            self.scheduleLock.lock()
            defer { self.scheduleLock.unlock() }
            // An edit may have rescheduled while this query was in flight. Sweep against the latest set,
            // otherwise launch cleanup can remove the new requests that replaced these initial ones.
            let current = Set(self.scheduledIDs ?? [])
            let old = pending.map(\.identifier).filter { $0.hasPrefix(Self.scheduledPrefix) && !current.contains($0) }
            center.removePendingNotificationRequests(withIdentifiers: old)
            if !old.isEmpty {
                NotificationDiagnostics.record(kind: NotificationDiagnostics.scheduledKind,
                                               detail: NotificationDiagnostics.scheduleDetail(added: 0, removed: old.count,
                                                                                               skippedPast: 0, skippedDuplicate: 0,
                                                                                               soonest: nil))
            }
        }
        for request in plan.requests { center.add(request) { _ in } }
        record(plan, removed: 0)
    }

    private func record(_ plan: SchedulePlan, removed: Int) {
        NotificationDiagnostics.record(kind: NotificationDiagnostics.scheduledKind,
                                       detail: NotificationDiagnostics.scheduleDetail(added: plan.requests.count, removed: removed,
                                                                                       skippedPast: plan.skippedPast,
                                                                                       skippedDuplicate: plan.skippedDuplicate,
                                                                                       soonest: plan.soonest))
    }

    /// Asks once, when the owner turns Notify on; a denial is changed in iOS Settings.
    static func requestIfNeeded() async {
        let center = UNUserNotificationCenter.current()
        if await center.notificationSettings().authorizationStatus == .notDetermined {
            _ = try? await center.requestAuthorization(options: [.alert, .sound])
        }
    }
}
