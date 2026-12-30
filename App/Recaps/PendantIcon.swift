import SwiftUI

// The live icon: adapts CaptureSession and the firmware updater to PendantIconState,
// then draws PendantArtwork (PendantIconArt.swift). Firmware evidence and the app-only
// signals (breath, red, amber, violet): docs/design/pendant-icon/NOTES.md.

extension PendantIconState {
    init(session: CaptureSession, at date: Date, firmwareState: FirmwareUpdateState = .idle) {
        self = Self.live(state: session.state, connected: session.connected,
                         connecting: session.connectOutstanding,
                         paused: session.pauseStatus(at: UInt64(max(0, date.timeIntervalSince1970 * 1000)), fromView: true)?.isPaused == true,
                         charging: session.charging, battery: session.battery,
                         updating: session.firmwareUpdateHeld || firmwareState.pendantUpdating,
                         warning: session.warning ?? firmwareState.pendantError,
                         dimRatio: session.pendantDimRatio)
    }
}

extension CaptureSession {
    /// LED1's ratio while "Dim while recording" is on; nil is normal brightness.
    var pendantDimRatio: UInt8? { pendantLight == .dimWhileRecording ? PendantLight.dimRatio : nil }
}

extension FirmwareUpdateState {
    var pendantUpdating: Bool {
        switch self {
        case .downloading, .savingAudio, .preparing, .uploading, .finishing, .verifying: return true
        default: return false
        }
    }
    var pendantError: String? { if case .failed(let text) = self { return text }; return nil }
}

private struct PendantIconVisibility: EnvironmentKey { static let defaultValue = true }
private struct PendantIconMotionDisabled: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    /// Can only remove motion; never overrides the owner's Reduce Motion preference.
    var pendantIconMotionDisabled: Bool {
        get { self[PendantIconMotionDisabled.self] }
        set { self[PendantIconMotionDisabled.self] = newValue }
    }
    var pendantIconIsVisible: Bool {
        get { self[PendantIconVisibility.self] }
        set { self[PendantIconVisibility.self] = newValue }
    }
}

/// The pendant as a small grey domed puck with its light. Moves (breath, charge swap, sweep)
/// only while on screen, unobscured, in an active scene and with motion allowed; at most 15 fps.
struct PendantIcon: View {
    let state: PendantIconState
    var variant: PendantIconVariant = .bare

    var bodyAssetName: String {
        if variant == .holder { return "PendantBodyHolder" }
        return [.charging, .charged].contains(state.status) ? "PendantBodyDock" : "PendantBody"
    }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.pendantIconIsVisible) private var unobscured
    @Environment(\.pendantIconMotionDisabled) private var motionDisabled
    @State private var visible = false

    private var still: Bool { reduceMotion || motionDisabled }
    private var running: Bool { visible && unobscured && scenePhase == .active && !still && state.animates }

    var body: some View {
        // One stable TimelineView; pausing it never swaps the view, so lifecycle callbacks don't loop.
        TimelineView(.animation(minimumInterval: 1.0 / 15, paused: !running)) { context in
            PendantArtwork(frame: state.frame(at: context.date.timeIntervalSinceReferenceDate, reduceMotion: still || !running),
                           variant: variant, bodyAssetName: bodyAssetName)
        }
        .aspectRatio(1, contentMode: .fit)
        .onAppear { visible = true }.onDisappear { visible = false }
        .accessibilityElement(children: .ignore).accessibilityLabel(state.accessibilityLabel)
    }
}
