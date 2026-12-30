import Foundation

/// Heat and battery: when the mirror may export its next 2-minute audio chunk (an Opus decode and an
/// AAC encode, the mirror's only heavy work). It follows the rules the other heavy work already uses:
/// - serious or critical heat: nothing exports until the iPhone cools (`SpeakerDiarizationPass.mustDefer`);
/// - fair heat: chunks are spaced out, each export starting at least `warmSpacing` after the last one ended;
/// - on battery while the pendant records: wait for the capture file to close or the charger;
/// - off screen on battery: batched like an off-screen transcription pass (`BackgroundPowerPolicy`): the
///   backlog starts once the oldest waiting audio has waited half an hour, and in Low Power Mode or below
///   30% it waits for the charger or the screen. On screen or on the charger it does not wait for power.
/// A wait only delays the next chunk. Nothing is skipped: every chunk still exports, in order, later.
enum MirrorExportPolicy {
    struct Conditions: Equatable {
        var thermal: ProcessInfo.ThermalState
        var onScreen: Bool
        var power: BackgroundPowerPolicy.Conditions
        /// A pendant capture file is open: audio is being written now.
        var recording: Bool
        /// Cool, on screen, on the charger, not recording: nothing waits.
        static let idle = Conditions(thermal: .nominal, onScreen: true,
                                     power: .init(charging: true, lowPower: false, batteryLevel: 1), recording: false)
    }
    /// Why the next chunk waits. The raw value is what the log line says.
    enum Reason: String, CaseIterable {
        /// Serious or critical heat.
        case hot
        /// Fair heat: spacing between chunks.
        case warm
        /// On battery while the pendant records.
        case recording
        /// Off screen on battery: waiting for the batch.
        case batch
        /// Off screen in Low Power Mode or below 30%: waiting for the charger or the screen.
        case charger
    }
    enum Decision: Equatable {
        case run
        /// Look again at this time.
        case waitUntil(Date, Reason)
        /// Look again when something changes: the iPhone cools, the charger or Low Power Mode changes,
        /// a capture file closes or Recap comes on screen.
        case waitForChange(Reason)

        var reason: Reason? {
            switch self {
            case .run: return nil
            case .waitUntil(_, let reason), .waitForChange(let reason): return reason
            }
        }
    }
    /// At fair heat, the least time between the end of one chunk's export and the start of the next.
    /// A chunk takes about 15 s to export, so the export runs at most about a tenth of the time.
    static let warmSpacing: TimeInterval = 120

    /// `lastExportEnded`: when the last chunk export ended (nil: none this launch). `oldestWaitingSince`:
    /// when the oldest audio waiting off screen on battery started waiting; nil counts as now.
    static func decide(_ conditions: Conditions, lastExportEnded: Date?, oldestWaitingSince: Date?, now: Date) -> Decision {
        if SpeakerDiarizationPass.mustDefer(conditions.thermal) { return .waitForChange(.hot) }
        if !conditions.power.charging {
            if conditions.recording { return .waitForChange(.recording) }
            if !conditions.onScreen {
                switch BackgroundPowerPolicy.decide(conditions.power, oldestWaitingSince: oldestWaitingSince, now: now) {
                case .runNow: break
                case .waitUntil(let due): return .waitUntil(due, .batch)
                case .waitForCharger: return .waitForChange(.charger)
                }
            }
        }
        if conditions.thermal == .fair, let last = lastExportEnded {
            let due = last.addingTimeInterval(warmSpacing)
            if now < due { return .waitUntil(due, .warm) }
        }
        return .run
    }
}
