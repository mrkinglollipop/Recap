import AppIntents
import Foundation
import WidgetKit

/// The Pause/Resume control in Control Center, the Lock Screen and the Action button. Built into the app and the
/// RecapWidgets extension. The extension only reads the shared status; the tap runs in the app (LiveActivityIntent),
/// where capture lives, through the same pause the Pendant sheet and Siri use (R93, R96).
enum RecordingControl {
    static let kind = RecapIdentity.id("recording-control")
    static let appGroup = RecapIdentity.appGroup
    private static let statusKey = "recordingControl.status"
    private static var shared: UserDefaults? { UserDefaults(suiteName: appGroup) }
    typealias Status = RecordingActivityAttributes.ContentState.Status

    /// What the control shows, nil before the app first wrote it or with no pendant. Status only (R94).
    static var status: Status? { shared?.string(forKey: statusKey).flatMap(Status.init(rawValue:)) }

    /// App side: records the current status and refreshes the control only when it changed.
    static func publish(_ status: Status?) {
        guard let shared, shared.string(forKey: statusKey) != status?.rawValue else { return }
        shared.set(status?.rawValue, forKey: statusKey)
        reload()
    }

    /// Redraws the control from the shared status, also after a refused tap so the tile flips back.
    static func reload() { ControlCenter.shared.reloadControls(ofKind: kind) }

    /// Set by the app at launch. Nil in the extension, which never performs the tap itself.
    static var apply: ((Bool) -> Void)?
}

/// Turns recording on (Resume) or off (Pause). Hidden from Shortcuts, which already has Pause and Resume Recording.
struct SetRecordingIntent: SetValueIntent, LiveActivityIntent {
    static var title: LocalizedStringResource = "Recording"
    static var isDiscoverable = false
    static var authenticationPolicy: IntentAuthenticationPolicy = .alwaysAllowed

    @Parameter(title: "Recording")
    var value: Bool

    init() {}
    init(value: Bool) { self.value = value }

    @MainActor
    func perform() async throws -> some IntentResult {
        RecordingControl.apply?(value)
        return .result()
    }
}
