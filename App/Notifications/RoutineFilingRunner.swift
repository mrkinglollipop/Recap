import Foundation
import GRDB
import UIKit
import UserNotifications

/// Runs filing routines ("A Recap Is Written", Routines slice 5) whenever recaps or routines change. The work is one
/// small read when no routine files anything, and each conversation is filed once per routine (`RoutineFiling`).
final class RoutineFilingRunner {
    private let database: RecapDatabase
    private let center: UNUserNotificationCenter
    private let queue = DispatchQueue(label: "recap.routine-filing", qos: .utility)
    private var observation: AnyDatabaseCancellable?
    private var pending = false

    init(database: RecapDatabase, center: UNUserNotificationCenter = .current()) {
        self.database = database; self.center = center
    }

    func start() {
        guard observation == nil else { return }
        observation = DatabaseRegionObservation(tracking: Table("summary"), Table("rule")).start(in: database.queue, onError: { _ in },
            onChange: { [weak self] _ in self?.schedule() })
        schedule()
    }

    /// Coalesces a burst of recap writes into one pass, off the writer's queue (writing from inside its change
    /// callback would wait on itself).
    private func schedule() {
        queue.async { [weak self] in
            guard let self, !self.pending else { return }
            self.pending = true
            self.queue.asyncAfter(deadline: .now() + 2) { [weak self] in
                guard let self else { return }
                self.pending = false
                self.runOnce()
            }
        }
    }

    @MainActor private var sending = false
    @MainActor private var sendAgain = false

    /// Send Commitments to Reminders (`RoutineReminders`): the sends the pass just queued, one pass at a time. It never
    /// asks for Reminders access (the routine editor does, when the action is added) and never loops on its own: a
    /// send that can't finish waits for the next recap or routine change.
    private func sendReminders() {
        let database = self.database
        Task { @MainActor [weak self] in
            guard let self else { return }
            guard !self.sending else { self.sendAgain = true; return }
            self.sending = true
            defer { self.sending = false }
            repeat {
                self.sendAgain = false
                guard let jobs = try? await database.queue.write({ try RoutineReminders.pendingJobs($0) }), !jobs.isEmpty else { return }
                let phone = EventKitPhoneActionStore()
                let listID = AccountSettings.standard.string(forKey: RemindersPreferences.listID) ?? ""
                for job in jobs {
                    await RoutineReminders.run(job, database: database, phone: phone, listID: listID, access: phone.remindersFullAccess)
                }
            } while self.sendAgain
        }
    }

    @MainActor private var sendingAgents = false
    @MainActor private var sendAgentsAgain = false
    private let transport = URLSessionAgentTransport()

    /// Send to Agent (`RoutineAgentSend`): the sends the pass just queued, one at a time, each at most one request.
    /// Like Reminders, nothing loops or retries on a timer: a send that couldn't reach the agent waits for the next
    /// recap or routine change. A short background-task window lets a send finish if the app leaves the screen.
    private func sendAgents() {
        let database = self.database, transport = self.transport
        Task { @MainActor [weak self] in
            guard let self else { return }
            guard !self.sendingAgents else { self.sendAgentsAgain = true; return }
            self.sendingAgents = true
            // When the time runs out the time is handed back at once, as Apple requires (else iOS ends the app and
            // pendant capture with it). A send cut off there stays "sending" and closes as "unsure": never resent.
            var window: UIBackgroundTaskIdentifier = .invalid
            window = UIApplication.shared.beginBackgroundTask(withName: "recap.routine-agent-send") {
                MainActor.assumeIsolated {
                    guard window != .invalid else { return }
                    UIApplication.shared.endBackgroundTask(window); window = .invalid
                }
            }
            defer {
                self.sendingAgents = false
                if window != .invalid { UIApplication.shared.endBackgroundTask(window); window = .invalid }
            }
            repeat {
                self.sendAgentsAgain = false
                let now = Int64(Date().timeIntervalSince1970 * 1000)
                // Reads On-device Only itself, and `run` reads it again before each request (Hunt 3 SET-3).
                guard let jobs = try? await database.queue.write({ try RoutineAgentSend.pendingJobs($0, now: now) }), !jobs.isEmpty else { return }
                for job in jobs {
                    await RoutineAgentSend.run(job, database: database, store: AgentConnectionStore.standard, transport: transport)
                }
            } while self.sendAgentsAgain
        }
    }

    private func runOnce() {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        guard let notices = try? database.queue.write({ db in
            try HeatActivity.measure("routines_filing") { try RoutineFiling.run(db, now: now) }
        }) else { return }
        sendReminders()
        sendAgents()
        for notice in notices {
            let content = UNMutableNotificationContent()
            content.title = notice.title
            content.body = notice.body
            content.sound = .default
            content.userInfo = ["conversation": notice.conversationID]
            center.add(UNNotificationRequest(identifier: "routine-\(notice.ruleID)-\(notice.conversationID)", content: content, trigger: nil))
        }
    }
}
