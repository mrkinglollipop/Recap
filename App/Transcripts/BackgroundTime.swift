#if os(iOS)
import Foundation
import UIKit

/// BKG1: the time iOS lets a running app keep working after it leaves the screen, or while the
/// pendant keeps it awake over Bluetooth. Transcription, conversation closing and recap sends each
/// hold one while they run, so a pass that started is not frozen halfway, and a pass may start in
/// the background when the system has actually given the app time (a file closing while the
/// pendant streams, a reconnect, a background launch). When the time runs out the owner stops
/// its work (every pass checkpoints as it goes) and the time is handed back at once, as Apple
/// requires. Nothing here keeps the app awake on its own.
@MainActor
enum BackgroundTime {
    /// The system calls, injectable so tests never depend on the host app's state.
    @MainActor struct System {
        var begin: @MainActor (String, @escaping @MainActor () -> Void) -> UIBackgroundTaskIdentifier
        var end: @MainActor (UIBackgroundTaskIdentifier) -> Void
        /// Seconds left before iOS suspends the app; very large while it is on screen.
        var remaining: @MainActor () -> TimeInterval
        /// False while the phone is hot: background work then waits for the screen or the charger.
        var cool: @MainActor () -> Bool

        static let live = System(
            begin: { name, expired in
                UIApplication.shared.beginBackgroundTask(withName: name) { MainActor.assumeIsolated { expired() } }
            },
            end: { UIApplication.shared.endBackgroundTask($0) },
            remaining: { UIApplication.shared.backgroundTimeRemaining },
            cool: { ![.serious, .critical].contains(ProcessInfo.processInfo.thermalState) })
    }

    /// Less than this left is not worth starting a pass in the background: it would be cut off
    /// before its first batch commits.
    static let minimumToStart: TimeInterval = 10

    /// One claim on background time. `release()` is safe to call more than once.
    @MainActor final class Hold {
        private var id: UIBackgroundTaskIdentifier
        private let end: @MainActor (UIBackgroundTaskIdentifier) -> Void
        fileprivate init(id: UIBackgroundTaskIdentifier, end: @escaping @MainActor (UIBackgroundTaskIdentifier) -> Void) {
            self.id = id; self.end = end
        }
        var isHeld: Bool { id != .invalid }
        func release() {
            guard id != .invalid else { return }
            let held = id; id = .invalid
            end(held)
        }
        /// The handler fires the owner's `expired` first, then hands the time back.
        fileprivate func expire(_ expired: @MainActor () -> Void) {
            guard isHeld else { return }
            expired(); release()
        }
    }

    /// Claims background time for one piece of work. Nil when iOS refuses.
    static func hold(_ name: String, system: System, expired: @escaping @MainActor () -> Void = {}) -> Hold? {
        var made: Hold?
        let id = system.begin(name) { made?.expire(expired) }
        guard id != .invalid else { return nil }
        let hold = Hold(id: id, end: system.end)
        made = hold
        return hold
    }

    /// Claims time for work that starts while the app is off screen. Nil when the phone is hot or
    /// too little time is left to finish a batch; the work then waits for the next wake, the
    /// screen, or the overnight charger task.
    static func holdToStart(_ name: String, system: System, expired: @escaping @MainActor () -> Void) -> Hold? {
        guard system.cool(), system.remaining() >= minimumToStart else { return nil }
        guard let hold = hold(name, system: system, expired: expired) else { return nil }
        guard system.remaining() >= minimumToStart else { hold.release(); return nil }
        return hold
    }
}

/// The phone's power, read for `BackgroundPowerPolicy`; injectable so tests never read the device.
@MainActor
struct BackgroundPower {
    var conditions: @MainActor () -> BackgroundPowerPolicy.Conditions
    var now: @MainActor () -> Date

    static let live = BackgroundPower(conditions: {
        let device = UIDevice.current
        // Without monitoring the state and level read as unknown.
        device.isBatteryMonitoringEnabled = true
        return BackgroundPowerPolicy.Conditions(charging: device.batteryState == .charging || device.batteryState == .full,
                                                lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled,
                                                batteryLevel: device.batteryLevel)
    }, now: { Date() })
}
#endif
