import BackgroundTasks
import Foundation

/// What the snapshot task drives; `ArchiveRuntime` in the app, a fake in tests.
@MainActor protocol SnapshotTicking: AnyObject {
    func tick() async
    var snapshotReady: Bool { get }
}
extension ArchiveRuntime: SnapshotTicking {
    var snapshotReady: Bool { status == .ready }
}

@MainActor enum SnapshotBackground {
    static let identifier = RecapIdentity.id("snapshot")
    static func register() {
        guard AccountConfiguration.enabled else { return }
        BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: .main) { task in
            let work = Task { @MainActor in
                HeatActivity.mark("snapshot_wake", started: true)
                HeatTelemetry.wake(.snapshot, .enter)
                // The running task consumed the pending request, so the next submit must go through (BLZ7).
                memo.reset()
                let success = await handle(archive: AccountCoordinator.shared?.archive, resubmit: { submit(due: $0) }, storedDue: { storedDue() })
                HeatActivity.mark("snapshot_wake", started: false)
                HeatTelemetry.wake(.snapshot, .leave)
                await HeatTelemetry.checkpoint()
                task.setTaskCompleted(success: success)
            }
            task.expirationHandler = { work.cancel() }
        }
    }
    /// Compatibility seam for the focused CC6 test. Production uses `handle`, which preserves
    /// the durable due time when an archive is unavailable.
    static func run(tick: (() async -> Bool)?, reschedule: () -> Void, complete: (Bool) -> Void) async {
        guard let tick else { reschedule(); complete(false); return }
        let ready = await tick()
        complete(!Task.isCancelled && ready)
    }
    /// The handler's body. `tick()` resubmits the request itself, cancelled or not. BLZ7: without
    /// an archive in this launch (storage or the account not ready yet), the request is still
    /// resubmitted at the durable due time in SQLite, so the snapshot chain never ends here.
    static func handle(archive: SnapshotTicking?, resubmit: (Int64?) -> Void, storedDue: () -> Int64?) async -> Bool {
        guard let archive else { resubmit(storedDue()); return false }
        await archive.tick()
        return !Task.isCancelled && archive.snapshotReady
    }
    /// `profile.snapshot_due_at`, read straight from the app database; nil when it cannot open.
    static func storedDue() -> Int64? {
        do {
            let storage = try RecapStorage.shared.get()
            return try storage.database.queue.read { try Int64.fetchOne($0, sql: "SELECT snapshot_due_at FROM profile WHERE id=1") }
        } catch {
            BackgroundRetryDiagnostics.record("snapshot_deadline", error, dataErrorsOnly: false)
            return nil
        }
    }
    /// What this process last submitted. `ArchiveRuntime.tick()` calls `submit` after every upload
    /// queue pass, including background URL session wakes. Cancelling and resubmitting each time
    /// makes dasd drop and re-plan the request.
    static var memo = SnapshotSubmitMemo()
    static func submit(due: Int64?) {
        guard AccountConfiguration.enabled else { return }
        if AccountCoordinator.shared?.isHostedAccount == true {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier)
            memo.reset()
            return
        }
        let now = Date()
        guard memo.shouldSubmit(due: due, now: now) else { return }
        let request = BGProcessingTaskRequest(identifier: identifier)
        request.requiresNetworkConnectivity = true; request.requiresExternalPower = true
        request.earliestBeginDate = max(Date().addingTimeInterval(3600), due.map { Date(timeIntervalSince1970: Double($0) / 1000) } ?? Date())
        // Replacing the pending request preserves the durable due time in SQLite.
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier)
        do { try BGTaskScheduler.shared.submit(request); memo.submitted(due: due, at: now) } catch { memo.reset() }
    }
}

/// Skips a resubmit when this process already submitted the same durable due time within the last
/// ten minutes. The pending request then keeps a begin date at most ten minutes earlier than a fresh
/// one would get, which only lets it start sooner; a changed due time, a failed submit, a new process
/// or the task itself starting always submits again, so the chain never ends.
struct SnapshotSubmitMemo {
    static let window: TimeInterval = 600
    private(set) var lastDue: Int64?
    private(set) var lastAt: Date?
    func shouldSubmit(due: Int64?, now: Date) -> Bool {
        guard let lastAt else { return true }
        let age = now.timeIntervalSince(lastAt)
        return due != lastDue || age >= Self.window || age < 0
    }
    mutating func submitted(due: Int64?, at: Date) { lastDue = due; lastAt = at }
    mutating func reset() { lastDue = nil; lastAt = nil }
}
