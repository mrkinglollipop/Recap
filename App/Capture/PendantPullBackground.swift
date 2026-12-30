import BackgroundTasks
import Foundation

/// Battery Saver's charger pull: while the pendant rests (`CaptureSession.restingSince`), one
/// processing request that needs external power is pending, so iOS wakes Recap once the phone is charging and the
/// pendant's storage is pulled. iOS picks the moment (usually while charging and idle), so this is a backstop, not a
/// clock; opening Recap always pulls at once. The connect it starts is an ordinary pending connection, which iOS keeps
/// after the task ends and which wakes Recap when the pendant answers.
@MainActor enum PendantPullBackground {
    static let identifier = RecapIdentity.id("pendant.pull")
    /// A rest that has only just begun is left alone: a phone already on the charger would otherwise pull straight away.
    static let minimumRest: TimeInterval = 15 * 60

    static func register() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: .main) { task in
            MainActor.assumeIsolated {
                HeatTelemetry.wake(.charging, .enter)
                let cost = HeatActivity.begin()
                // Running consumed the pending request. With capture open, ending the rest cancels it and the next
                // rest submits again (`onRestChanged`); without capture (storage not ready in this launch), the rest
                // kept in preferences is resubmitted here, so the chain never ends.
                if let session = CaptureRuntime.shared.session { session.chargingWake() } else { submit() }
                HeatActivity.end("pendant_charge_wake", cost)
                HeatTelemetry.wake(.charging, .leave)
                task.setTaskCompleted(success: true)
            }
        }
    }
    /// Keeps the pending request in line with the rest: one request while resting, none otherwise.
    static func submit(restStarted: Date? = CaptureSession.restStarted()) {
        guard let restStarted else { BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier); return }
        let request = BGProcessingTaskRequest(identifier: identifier)
        request.requiresExternalPower = true; request.requiresNetworkConnectivity = false
        request.earliestBeginDate = max(Date(), restStarted.addingTimeInterval(minimumRest))
        try? BGTaskScheduler.shared.submit(request)
    }
}
