import SwiftUI

struct AboutSettingsScreen: View {
    static func version(bundle: Bundle = .main) -> String {
        let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
        let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "—"
        return "\(version) (\(build))"
    }
    var body: some View {
        List { RecapRows {
            Section { SettingsDataRow("Version", value: Self.version()) }
            Section { NavigationLink("Diagnostics") { SettingsDiagnosticsScreen() } }
        } }.recapGroupedList().listStyle(.insetGrouped).environment(\.defaultMinListRowHeight, 52).navigationTitle("About")
    }
}
struct SettingsDiagnosticsScreen: View {
    var body: some View {
        List { RecapRows {
            NavigationLink("Capture") { CaptureStatusView() }
            NavigationLink("Microphone") { SettingsMicrophoneDiagnosticsScreen() }
            NavigationLink("Transcription") { TranscriptsView() }
            NavigationLink("Smoothness") { SettingsSmoothnessDiagnosticsScreen() }
            NavigationLink("Conversation Ending") { ConversationEndingDiagnosticsScreen() }
            NavigationLink("Refresh Causes") { RefreshCausesScreen() }
            // SPIKE (docs/handoff/briefs/ondevice-recap-trial.md): dev installs only; delete with App/Settings/OnDeviceTrial/.
            if OnDeviceTrial.isDevInstall { NavigationLink("On-Device Recap Trial") { OnDeviceTrialScreen() } }
        } }.recapGroupedList().listStyle(.insetGrouped).environment(\.defaultMinListRowHeight, 52).navigationTitle("Diagnostics")
    }
}
struct SettingsSmoothnessDiagnosticsScreen: View {
    @ObservedObject private var telemetry = SmoothnessTelemetry.shared
    var body: some View {
        List { RecapRows {
            Section("On-device MetricKit (daily)") {
                if telemetry.days.isEmpty { Text("No smoothness payloads yet") }
                ForEach(telemetry.days) { day in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(day.day).font(.headline)
                        SettingsDataRow("Scroll hitch time", value: day.scrollHitchTimeRatio.map { String(format: "%.2f ms/s", $0 * 1_000) } ?? "—")
                        SettingsDataRow("App hangs", value: day.hangHistogram ?? "—")
                    }.accessibilityElement(children: .contain)
                }
            }
        } }.recapGroupedList().navigationTitle("Smoothness")
    }
}
private struct SettingsMicrophoneDiagnosticsScreen: View {
    var body: some View {
        ScrollView {
            if let session = CaptureRuntime.shared.session {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    MicDiagnosticsRows(mic: session.mic, now: UInt64(max(0, context.date.timeIntervalSince1970 * 1000))).padding()
                }
            } else { ContentUnavailableView("Microphone Unavailable", systemImage: "mic.slash") }
        }.navigationTitle("Microphone")
    }
}
