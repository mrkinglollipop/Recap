import Foundation

/// Battery: when a transcription pass may start while Recap is off screen. On the charger every
/// closed file starts one, as before, and while audio is still waiting (the file the pendant is
/// recording counts) another pass looks about every 5 minutes (`chargingLook`). On battery the work
/// is batched, one pass for every half hour of audio, and in Low Power Mode or below 30% it waits for
/// the charger or for Recap to open. Passes on screen and the overnight charger task never ask.
enum BackgroundPowerPolicy {
    struct Conditions: Equatable {
        var charging: Bool
        var lowPower: Bool
        /// 0...1, or -1 when the level is unknown.
        var batteryLevel: Float
    }
    enum Decision: Equatable {
        case runNow
        /// Start the pass at this time; a file closing before then asks again.
        case waitUntil(Date)
        /// Nothing starts off screen until the charger is connected or Recap opens.
        case waitForCharger
    }
    /// How long the oldest waiting audio waits on battery before a pass takes the whole backlog.
    static let batchInterval: TimeInterval = 30 * 60
    /// On the charger, off screen, how soon after a pass the next one looks at audio still waiting.
    static let chargingInterval: TimeInterval = 5 * 60
    /// Below this level nothing heavy starts off screen. An unknown level does not count as low.
    static let lowBattery: Float = 0.30

    /// `oldestWaitingSince` is when the oldest audio still waiting started waiting; nil counts as now.
    static func decide(_ conditions: Conditions, oldestWaitingSince: Date?, now: Date) -> Decision {
        if conditions.charging { return .runNow }
        let low = conditions.batteryLevel >= 0 && conditions.batteryLevel < lowBattery
        if conditions.lowPower || low { return .waitForCharger }
        let due = (oldestWaitingSince ?? now).addingTimeInterval(batchInterval)
        return now >= due ? .runNow : .waitUntil(due)
    }
    /// After an off-screen pass that left audio waiting: the wait before the next pass looks again,
    /// or nil for no timed look. Only on the charger, and never in Low Power Mode or while the phone
    /// is hot (`cool` false at serious or critical heat), so charging never makes the phone run hot.
    /// On battery nil: the next file close asks `decide`, which batches the work as before.
    static func chargingLook(_ conditions: Conditions, cool: Bool) -> TimeInterval? {
        conditions.charging && !conditions.lowPower && cool ? chargingInterval : nil
    }
}
