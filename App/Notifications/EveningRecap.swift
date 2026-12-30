import SwiftUI
import UserNotifications
import GRDB
import OSLog

@MainActor
final class EveningRecap: NSObject, ObservableObject, UNUserNotificationCenterDelegate {
    static let shared = EveningRecap()
    static let enabledKey = "notifications.eveningRecap.enabled"
    static let askedKey = "notifications.eveningRecap.asked"
    nonisolated static let category = "evening-recap"
    @Published private(set) var authorization: UNAuthorizationStatus = .notDetermined
    @Published private(set) var changing = false
    @Published private(set) var message: String?
    @Published private var enabled: Bool
    private let defaults: AccountSettings
    private let permissions: UserDefaults
    private let center: any EveningNotificationCenter
    private let database: () throws -> RecapDatabase
    private let now: () -> Int64
    private let openDay: @MainActor (String) -> Void
    private let timeZone: () -> TimeZone
    private var reconciliation: Task<Void, Never>?
    private var reconcileAgain = false
    // Leave room for the app's other local notifications. Refilled on every foreground.
    static let scheduledDays = 30
    private static let prefix = "evening-recap-"

    init(defaults: AccountSettings = .standard, permissions: UserDefaults = .standard, center: any EveningNotificationCenter = SystemEveningNotificationCenter(),
         database: @escaping () throws -> RecapDatabase = { try RecapStorage.shared.get().database },
         now: @escaping () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) },
         timeZone: @escaping () -> TimeZone = { .current },
         openDay: @escaping @MainActor (String) -> Void = { SiriOpening.shared.open(.day($0)) }) {
        self.defaults = defaults; self.permissions = permissions; self.center = center; self.database = database; self.now = now; self.openDay = openDay; self.timeZone = timeZone
        enabled = defaults.object(forKey: Self.enabledKey) as? Bool ?? false
        super.init()
    }

    /// App.init runs before didFinishLaunching, retaining the delegate for cold notification taps.
    static func install() { UNUserNotificationCenter.current().delegate = shared }
    func reloadLocalPreferences() { enabled = defaults.bool(forKey: Self.enabledKey) }
    var isOn: Bool { enabled && Self.allowed(authorization) }
    static func allowed(_ status: UNAuthorizationStatus) -> Bool {
        NotificationAuthorization.allowed(status)
    }
    func refresh() async {
        // Serialize OS requests, including a switch-off arriving while add() is suspended.
        if let reconciliation {
            reconcileAgain = true
            await reconciliation.value
            return
        }
        let task = Task { @MainActor in
            repeat {
                reconcileAgain = false
                await reconcile()
            } while reconcileAgain
        }
        reconciliation = task
        await task.value
        reconciliation = nil
    }

    /// The root owns this cancellable observation. Ready content replaces the pending request
    /// under the same identifier; after 21:00 no new request is ever posted for that day.
    /// OBS1: the database observation only runs while the alert is on; off, a commit costs nothing here.
    func observe() async {
        await refresh()
        var watcher: Task<Void, Never>?
        defer { watcher?.cancel() }
        // Bugbot on #1042: refresh() assigns `enabled` on every pass, so only a real change restarts the observation.
        for await on in $enabled.removeDuplicates().values {
            guard !Task.isCancelled else { return }
            watcher?.cancel(); watcher = nil
            if on { watcher = Task { await observeDatabase() } }
        }
    }

    /// OBS1: the dates reconcile() schedules (today through today + scheduledDays - 1), as day keys.
    nonisolated static func observedDayRange(now: Int64, timeZone: TimeZone) -> (from: String, to: String) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let today = calendar.startOfDay(for: Date(timeIntervalSince1970: Double(now) / 1000))
        func key(_ offset: Int) -> String {
            let date = calendar.date(byAdding: .day, value: offset, to: today) ?? today
            let parts = calendar.dateComponents([.year, .month, .day], from: date)
            return String(format: "%04d-%02d-%02d", parts.year!, parts.month!, parts.day!)
        }
        return (key(0), key(scheduledDays - 1))
    }

    private func observeDatabase() async {
        do {
            let database = try database()
            // OBS1: bounds are taken at start; didBecomeActive refreshes and each enable restarts this.
            let range = Self.observedDayRange(now: now(), timeZone: timeZone())
            let observation = ValueObservation.tracking { db in
                try Row.fetchAll(db, sql: """
                    SELECT r.scope_key,r.rev,s.input_rev,
                      (SELECT COUNT(*) FROM conversation c WHERE c.day=r.scope_key AND \(DayLine.countedConversation)) AS conversations,
                      (SELECT COUNT(*) FROM job j JOIN conversation c ON CAST(c.id AS TEXT)=j.target
                       WHERE c.day=r.scope_key AND j.kind='extract' AND j.desired=1
                         AND j.state IN ('queued','sending','batched','received')) AS pending
                    FROM rollup_input r LEFT JOIN summary s ON s.scope='day' AND s.scope_key=r.scope_key
                    WHERE r.scope_key BETWEEN ? AND ? AND r.scope_key NOT LIKE '%-W%'
                    """, arguments: [range.from, range.to])
            }.removeDuplicates()
            for try await _ in observation.values(in: database.queue) {
                guard !Task.isCancelled else { return }
                await refresh()
            }
        } catch is CancellationError { }
        catch { logFailure() }
    }

    /// Only a direct Settings interaction asks. A denial is changed in iOS Settings, never re-asked.
    func setEnabled(_ value: Bool) async {
        guard !changing else { return }
        changing = true; message = nil
        defer { changing = false }
        if value {
            authorization = await center.authorization()
            if authorization == .notDetermined && !permissions.bool(forKey: Self.askedKey) {
                permissions.set(true, forKey: Self.askedKey)
                do { _ = try await center.requestAuthorization() }
                catch { message = "Couldn’t enable notifications. Try iOS Settings." }
                authorization = await center.authorization()
            }
        }
        enabled = value
        defaults.set(value, forKey: Self.enabledKey)
        await refresh()
    }

    /// Legacy due hooks now only reconcile future requests. A completed recap never causes
    /// a second alert for a day whose scheduled notification has already fired.
    func post(day: String) async {
        guard RollupScopes.date(day, timeZone: timeZone()) != nil else { return }
        await refresh()
    }

    private func reconcile() async {
        enabled = defaults.object(forKey: Self.enabledKey) as? Bool ?? false
        authorization = await center.authorization()
        let pending = await center.pendingRequests().filter { $0.identifier.hasPrefix(Self.prefix) }
        let canSchedule = enabled && Self.allowed(authorization)
        if !canSchedule {
            center.removePending(pending.map(\.identifier))
            if pending.isEmpty {
                if !enabled { message = nil }
                return
            }
        }
        do {
            let database = try database()
            let stamp = now()
            guard canSchedule else {
                // Only future reservations can be released. Past markers remain deduplicated.
                try await database.queue.write { db in
                    for request in pending {
                        let day = String(request.identifier.dropFirst(Self.prefix.count))
                        if let due = RollupScopes.scopes(day: day, timeZone: timeZone())?.dayDue, due > stamp {
                            try db.execute(sql: "UPDATE rollup_input SET notified_at=NULL WHERE scope_key=?", arguments: [day])
                        }
                    }
                }
                message = nil
                return
            }
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = timeZone()
            let today = calendar.startOfDay(for: Date(timeIntervalSince1970: Double(stamp) / 1000))
            let pendingByID = Dictionary(uniqueKeysWithValues: pending.map { ($0.identifier, $0) })
            for offset in 0..<Self.scheduledDays {
                guard enabled, let date = calendar.date(byAdding: .day, value: offset, to: today) else { continue }
                let parts = calendar.dateComponents([.year, .month, .day], from: date)
                let day = String(format: "%04d-%02d-%02d", parts.year!, parts.month!, parts.day!)
                guard let due = RollupScopes.scopes(day: day, timeZone: calendar.timeZone)?.dayDue, due > now() else { continue }
                let identifier = Self.prefix + day
                let state = try await database.queue.read { db -> (Int64?, String) in
                    let marker = try Int64.fetchOne(db, sql: "SELECT notified_at FROM rollup_input WHERE scope_key=?", arguments: [day])
                    let ready = try Bool.fetchOne(db, sql: """
                        SELECT EXISTS(SELECT 1 FROM summary s JOIN rollup_input r ON r.scope_key=s.scope_key
                          WHERE s.scope='day' AND s.scope_key=? AND s.input_rev>=r.rev)
                        """, arguments: [day]) == true
                    let waiting = try RollupJobs.extractionPending(db, key: day, timeZone: calendar.timeZone, now: stamp)
                    // Hidden audio (TV, background, brief) never reaches the day recap, so it does not count as a conversation here.
                    let conversations = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM conversation c WHERE c.day=? AND \(DayLine.countedConversation)", arguments: [day]) ?? 0
                    let body = ready && !waiting ? "Your day is ready to review." :
                        (offset == 0 && conversations == 0 ? "No conversations recorded today. Tap to view your day." : "Your evening recap is still being put together. Tap to view your day.")
                    return (marker, body)
                }
                // A marker already reached with no pending request delivered (possibly in another
                // zone): never recreate it. A reservation still ahead with no request (a restored
                // or reinstalled database on a new phone) is rescheduled. Pending requests can
                // safely be replaced before local 21:00.
                guard state.0 == nil || pendingByID[identifier] != nil || state.0! > stamp else { continue }
                let unchanged: Bool
                if let old = pendingByID[identifier], let trigger = old.trigger as? UNCalendarNotificationTrigger {
                    unchanged = old.content.body == state.1 && trigger.dateComponents.timeZone == nil && !trigger.repeats
                } else { unchanged = false }
                if unchanged, state.0 != nil { continue }
                let content = UNMutableNotificationContent()
                content.title = "Your evening recap"
                content.body = state.1
                content.sound = .default
                content.categoryIdentifier = Self.category
                content.userInfo = ["day": day]
                // Floating local date/time: traveling does not leave 21:00 pinned to the old zone.
                var matching = DateComponents()
                matching.year = parts.year; matching.month = parts.month; matching.day = parts.day
                matching.hour = 21; matching.minute = 0; matching.second = 0
                let trigger = UNCalendarNotificationTrigger(dateMatching: matching, repeats: false)
                guard enabled, due > now() else { continue }
                if !unchanged {
                    let request = UNNotificationRequest(identifier: identifier, content: content, trigger: trigger)
                    try await center.add(request)
                    NotificationDiagnostics.recordPosted(request, source: "evening_recap")
                }
                // notified_at now reserves the accepted delivery time, rather than the app's
                // execution time. Cancellation releases future reservations, never delivered ones.
                try await database.queue.write { db in
                    try db.execute(sql: """
                        INSERT INTO rollup_input(scope_key,rev,notified_at) VALUES(?,0,?)
                        ON CONFLICT(scope_key) DO UPDATE SET notified_at=COALESCE(rollup_input.notified_at,excluded.notified_at)
                        """, arguments: [day, due])
                }
                if !enabled { reconcileAgain = true; return }
            }
            message = nil
        } catch { logFailure() }
    }

    private func logFailure() {
        message = "Couldn’t schedule evening recaps. Try again."
        Logger(subsystem: RecapIdentity.logSubsystem, category: "EveningRecap").error("Evening notification could not be recorded or scheduled.")
    }

    @discardableResult
    func handleTap(category: String, day: String?, action: String) -> Bool {
        guard category == Self.category, action == UNNotificationDefaultActionIdentifier,
              let day, RollupScopes.date(day, timeZone: .current) != nil else { return false }
        openDay(day)
        return true
    }
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        let content = response.notification.request.content
        let category = content.categoryIdentifier, day = content.userInfo["day"] as? String, action = response.actionIdentifier
        Task { @MainActor in
            handleTap(category: category, day: day, action: action)
            completionHandler()
        }
    }
    /// Owner-enabled alerts show a banner and a list entry with their sound, never sound alone; everything else stays silent.
    nonisolated static func presentation(category: String) -> UNNotificationPresentationOptions {
        [Self.category, "openrouter-balance", LocalRuleNotifier.category].contains(category) ? [.banner, .list, .sound] : []
    }
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        let options = Self.presentation(category: notification.request.content.categoryIdentifier)
        NotificationDiagnostics.record(kind: NotificationDiagnostics.presentedKind,
                                       detail: NotificationDiagnostics.presentedDetail(notification.request, options: options))
        completionHandler(options)
    }
}
