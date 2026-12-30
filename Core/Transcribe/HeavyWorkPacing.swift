import Foundation

/// TSK1 heat: on-device heavy work (speaker diarization and embeddings, and Parakeet or Apple
/// transcription when they stand in for the cloud) slows down when the iPhone is hot or on
/// battery. It never pauses: each batch waits a little longer, then runs.
enum HeavyWorkPacing {
    struct Conditions: Equatable {
        var thermal: ProcessInfo.ThermalState
        var onBattery: Bool
    }
    /// The wait before one on-device heavy batch.
    static func delay(_ conditions: Conditions) -> TimeInterval {
        switch conditions.thermal {
        case .critical: return 15
        case .serious: return 5
        default: return conditions.onBattery ? 1 : 0
        }
    }
    private static let lock = NSLock()
    private static var batteryValue = false
    /// The app reports the charger state; Core has no UIDevice. Unknown counts as plugged in.
    static var onBattery: Bool {
        get { lock.lock(); defer { lock.unlock() }; return batteryValue }
        set { lock.lock(); batteryValue = newValue; lock.unlock() }
    }
    static func current() -> Conditions { .init(thermal: ProcessInfo.processInfo.thermalState, onBattery: onBattery) }
    /// Waits as long as the current conditions ask. Cancellation ends the wait like any other.
    static func pace(conditions: Conditions = current(),
                     sleep: (TimeInterval) async throws -> Void = { try await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) }) async throws {
        let wait = delay(conditions)
        if wait > 0 { try await sleep(wait) }
    }
}
