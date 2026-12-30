import SwiftUI

struct FirmwareUpdateView: View {
    @Environment(\.askScreenHandoff) private var askHandoff
    @ObservedObject var updater: FirmwareUpdater
    var body: some View {
        FirmwareUpdateContent(state: updater.state, installed: updater.installed, needsPairing: updater.needsPairing,
                              check: { updater.check(force: true) }, update: { updater.update() },
                              acceptLoss: { updater.update(acceptLegacyAudioLoss: true) },
                              cancel: { updater.cancel() }, retry: { updater.retry() },
                              pair: { updater.pairAgain { CaptureRuntime.shared.pair() } })
            .navigationBarBackButtonHidden(updater.busy)
            .interactiveDismissDisabled(updater.busy)
            .task { if !askHandoff { updater.check() } }
    }
}

struct FirmwareRow: View {
    @ObservedObject var updater: FirmwareUpdater
    var installed: String?
    var body: some View {
        SettingsPageLink(.firmware) {
            FirmwareUpdateView(updater: updater)
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                LabeledContent("Firmware", value: installed ?? updater.installed ?? "Unknown")
                Text(updater.rowDetail).font(.subheadline).foregroundStyle(.recapQuiet)
            }.padding(.vertical, 4)
        }.frame(minHeight: 44)
    }
}

/// Value-only surface shared by the real coordinator and simulator evidence.
struct FirmwareUpdateContent: View {
    let state: FirmwareUpdateState
    var installed: String?
    var needsPairing = false
    var check: () -> Void = {}; var update: () -> Void = {}; var acceptLoss: () -> Void = {}
    var cancel: () -> Void = {}; var retry: () -> Void = {}; var pair: () -> Void = {}
    var body: some View {
        ScrollView {
            VStack(spacing: 24) {
                VStack(spacing: 12) {
                    Image(systemName: symbol).font(.largeTitle).accessibilityHidden(true)
                    Text(title).font(.title.bold()).multilineTextAlignment(.center).accessibilityAddTraits(.isHeader)
                    if let installed { Text("Installed: \(installed)").font(.subheadline).foregroundStyle(.recapQuiet) }
                    if let message { Text(message).foregroundStyle(.recapQuiet).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true) }
                }
                if let progress {
                    VStack(spacing: 8) {
                        ProgressView(value: progress).accessibilityLabel(title).accessibilityValue("\(Int(progress * 100)) percent")
                        Text("\(Int(progress * 100))%").font(.subheadline.monospacedDigit()).foregroundStyle(.recapQuiet)
                    }
                } else if state.busy { ProgressView().accessibilityLabel(title) }
                VStack(spacing: 12) {
                    switch state {
                    case .idle, .upToDate, .done: action("Check for updates", check)
                    case .available: action("Update", update)
                    case .legacyWarning: action("Update anyway, stored audio will be lost", acceptLoss)
                    case .failed, .cancelled:
                        action("Try Again", retry)
                        if needsPairing { secondaryAction("Pair pendant again", pair) }
                    default: EmptyView()
                    }
                    if state.canCancel { Button(role: .cancel, action: cancel) { Text("Cancel").frame(minHeight: 44) } }
                    if case .available = state { secondaryAction("Check for updates", check) }
                }
            }.frame(maxWidth: 540).padding(24).frame(maxWidth: .infinity)
        }
        .background(Color(uiColor: .recapBackground))
        .navigationTitle("Firmware").navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier("firmware.update")
    }
    private func secondaryAction(_ label: String, _ run: @escaping () -> Void) -> some View {
        Button(action: run) { Text(label).frame(minHeight: 44) }
    }
    private func action(_ label: String, _ run: @escaping () -> Void) -> some View {
        Button(action: run) {
            Text(label).font(.headline).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, minHeight: 52).padding(.horizontal, 16).padding(.vertical, 8)
        }.buttonStyle(.borderedProminent)
    }
    private var title: String {
        switch state {
        case .idle: return "Omi firmware"
        case .checking: return "Checking for updates"
        case .upToDate: return "Up to date"
        case .available(let v): return "Update available: \(v)"
        case .legacyWarning: return "Stored audio will be lost"
        case .downloading: return "Downloading update"
        case .savingAudio: return "Saving stored audio"
        case .preparing: return "Preparing update"
        case .uploading: return "Installing update"
        case .finishing: return "Finishing update"
        case .verifying: return "Reconnecting"
        case .done(let v): return "Updated to \(v)"
        case .cancelled: return "Update cancelled"
        case .failed: return "Couldn't update"
        }
    }
    private var message: String? {
        switch state {
        case .idle: return "Check for public updates from Omi."
        case .available: return "Stored audio saves to your phone first. Recording pauses during installation."
        case .legacyWarning: return "Recap can't save audio from this older firmware. Save it with the Omi app before updating."
        case .savingAudio: return "Keep the pendant nearby. Installation waits until nothing is unread."
        case .preparing: return "Keep the pendant near your phone."
        case .uploading: return "Recording is paused. Keep the pendant near your phone."
        case .finishing, .verifying: return "Keep the pendant near your phone."
        case .done: return "Recording and storage sync have resumed."
        case .cancelled: return "Your current firmware is still installed."
        case .failed(let text): return text
        default: return nil
        }
    }
    private var symbol: String {
        switch state { case .done, .upToDate: return "checkmark.circle"; case .failed, .legacyWarning: return "exclamationmark.triangle"; default: return "arrow.down.circle" }
    }
    private var progress: Double? {
        switch state { case .downloading(let p), .uploading(let p): return max(0, min(1, p)); default: return nil }
    }
}

#if DEBUG
enum FirmwareFixtures {
    static let names = ["idle", "checking", "current", "available", "legacy", "download", "sync", "prepare", "upload", "finish", "verify", "done", "cancelled", "battery", "offline", "bad-file", "sync-error", "install-error", "confirm-error"]
    static func state(_ name: String) -> FirmwareUpdateState {
        switch name {
        case "checking": return .checking
        case "current": return .upToDate("3.0.21")
        case "available": return .available("3.0.21")
        case "legacy": return .legacyWarning("3.0.21")
        case "download": return .downloading(0.42)
        case "sync": return .savingAudio
        case "prepare": return .preparing
        case "upload": return .uploading(0.63)
        case "finish": return .finishing
        case "verify": return .verifying
        case "done": return .done("3.0.21")
        case "cancelled": return .cancelled
        case "battery": return .failed(FirmwareProblem.battery.errorDescription!)
        case "offline": return .failed(FirmwareProblem.source.errorDescription!)
        case "bad-file": return .failed(FirmwareProblem.invalidImage.errorDescription!)
        case "sync-error": return .failed(FirmwareProblem.storage.errorDescription!)
        case "install-error": return .failed(FirmwareProblem.install.errorDescription!)
        case "confirm-error": return .failed(FirmwareProblem.confirmation.errorDescription!)
        default: return .idle
        }
    }
    static func screen(_ name: String) -> some View {
        NavigationStack {
            FirmwareUpdateContent(state: state(name), installed: name == "legacy" ? "3.0.19" : (["current", "done"].contains(name) ? "3.0.21" : "3.0.20"), needsPairing: name == "confirm-error")
        }.preferredColorScheme(.dark)
    }
}
#endif
