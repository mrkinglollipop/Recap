#if DEBUG
import SwiftUI

/// Opt-in simulator fixtures. Uses the real Home toolbar, sheet and icon; no radio or provider.
enum PendantIconFixtures {
    static var requestedState: String? { argument("-PND1State") }
    private static func argument(_ name: String) -> String? {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: name), arguments.indices.contains(index + 1) else { return nil }
        return arguments[index + 1]
    }
    static let names = ["recording", "dim", "paused", "connecting", "disconnected", "charging", "charged", "low-battery", "updating", "error"]
    static func model(_ name: String) -> PendantStatusModel {
        var model = PendantStatusModel(state: "Capturing", connected: true, battery: 82,
            lastPacket: nil, storageStatus: "Up to date", warning: nil,
            pause: .recording, pauseLength: .oneHour, pauseOutcome: nil, now: 0)
        switch name {
        case "unpaired": model.paired = false; model.connected = false; model.battery = nil; model.pause = nil
        case "dim": model.dimRatio = 10
        case "paused": model.pause = .pausedUntilResumed
        case "connecting": model.connected = false; model.connecting = true; model.state = "Waiting for Omi"; model.battery = nil
        case "disconnected": model.connected = false; model.state = "Waiting for Omi"; model.battery = nil
        case "charging": model.charging = true
        case "charged": model.charging = true; model.battery = 100
        case "low-battery": model.battery = 8
        case "updating": model.firmwareState = .uploading(0.42); model.updating = true; model.connected = false; model.state = "Updating firmware"
        case "sync-failed": model.storageStatus = "Sync failed · storage read timed out"
        case "error": model.warning = "Connection failed. Try pairing again."; model.connected = false; model.state = "Connection failed"
        default: break
        }
        return model
    }
    static func screen(_ name: String) -> some View {
        RecapsList(conversations: RecapSampleDay.conversations(), updatedAt: nil, playback: nil,
                   sample: true, pendantPreview: model(name))
            .environment(\.pendantIconMotionDisabled, argument("-PND1ReduceMotion") == "YES")
            .tint(argument("-PND1Tint") == "YES" ? .purple : .accentColor)
    }
}
#endif
