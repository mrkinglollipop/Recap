import SwiftUI

/// Pushed by Settings and Ask; the presenting screen owns navigation.
struct CaptureStatusView: View {
    private let runtime = CaptureRuntime.shared
    var body: some View {
        Group {
            if let session = runtime.session {
                CaptureDashboard(session: session, pair: { runtime.pair() }, forget: { runtime.forget() })
            } else {
                List { RecapRows {
                    Section {
                        ContentUnavailableView("Capture Unavailable", systemImage: "externaldrive.badge.exclamationmark",
                                               description: Text("Recording could not start."))
                    }
                    if let error = runtime.startupError {
                        Section("Technical Details") { Text(error).textSelection(.enabled) }
                    }
                } }.recapGroupedList().listStyle(.insetGrouped)
            }
        }.navigationTitle("Capture").navigationBarTitleDisplayMode(.inline)
    }
}

struct CaptureDashboard: View {
    @ObservedObject var session: CaptureSession
    var pair: () -> Void
    var forget: () -> Void
    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let now = UInt64(max(0, context.date.timeIntervalSince1970 * 1000))
            let status = PendantStatusModel(session: session, at: context.date)
            List { RecapRows {
                Section("Pendant") {
                    CaptureDataRow("State", value: status.title)
                    CaptureDataRow("Battery", value: session.battery.map { "\($0)%" } ?? "Unknown")
                    CaptureDataRow("Firmware", value: session.firmware ?? "Unknown")
                    CaptureDataRow("Audio Format", value: session.codec.map { $0 == 21 ? "Opus" : "Unsupported" } ?? "Unknown")
                }
                Section("Microphone") { MicDiagnosticsRows(mic: session.mic, now: now, grouped: true) }
                Section("Today") {
                    CaptureDataRow("Recorded", value: duration(Double(session.framesToday) * 0.020))
                    CaptureDataRow("Gaps", value: "\(session.gapCount)")
                    CaptureDataRow("Longest Gap", value: duration(session.longestGap))
                    CaptureDataRow("Last Audio", value: session.lastPacket.map { age($0, now: context.date) } ?? "None yet")
                    CaptureDataRow("Last Sync", value: session.lastSync.map { age($0, now: context.date) } ?? "Not synced yet")
                    if let rules = session.rules, let summary = rules.summary(at: now) {
                        CaptureDataRow("Routines", value: summary)
                    }
                }
                Section {
                    Text(status.storageDetail)
                    Button("Pair Pendant", action: pair).frame(minHeight: RecapStyle.minimumTapTarget).disabled(session.connected)
                    Button("Sync Now") { session.syncNow() }
                        .frame(minHeight: RecapStyle.minimumTapTarget).disabled(!session.connected)
                } header: { Text("Still on the Pendant") } footer: {
                    Text("Older firmware may lose stored audio if a transfer is interrupted.")
                }
                Section {
                    CaptureDataRow("Capture State", value: session.state)
                    CaptureDataRow("Storage Status", value: session.storageStatus)
                    CaptureDataRow("Audio Frames per Second", value: "\(session.fps)")
                    CaptureDataRow("Live Audio", value: session.liveAudioStatus)
                    if let codec = session.codec { CaptureDataRow("Audio Format Code", value: "\(codec)") }
                    if let warning = session.warning { Text(warning).textSelection(.enabled) }
                    if let error = session.lastSyncError { CaptureDataRow("Last Sync Error", value: error) }
                    if let outcome = session.pauseOutcome { Text(outcome.text).textSelection(.enabled) }
                } header: { Text("Technical Details") } footer: {
                    Text("Audio times show when this iPhone received it. Some missing audio has no known duration.")
                }
            } }.recapGroupedList().listStyle(.insetGrouped)
        }
    }
    private func age(_ milliseconds: UInt64, now: Date) -> String {
        let seconds = max(0, now.timeIntervalSince1970 - Double(milliseconds) / 1000)
        return seconds < 2 ? "Just now" : "\(Int(seconds)) seconds ago"
    }
    private func duration(_ seconds: Double) -> String {
        if seconds < 60 { return "\(Int(seconds)) s" }
        return "\(Int(seconds) / 60) min \(Int(seconds) % 60) s"
    }
}

/// A system-list data row that can wrap at the largest accessibility sizes.
struct CaptureDataRow: View {
    let title: String
    let value: String
    @Environment(\.dynamicTypeSize) private var typeSize
    init(_ title: String, value: String) { self.title = title; self.value = value }
    var body: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: RecapSpacing.xSmall))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: RecapSpacing.medium))
        layout {
            Text(title)
            if !typeSize.isAccessibilitySize { Spacer(minLength: 0) }
            Text(value).foregroundStyle(.recapQuiet)
                .multilineTextAlignment(typeSize.isAccessibilitySize ? .leading : .trailing)
        }.fixedSize(horizontal: false, vertical: true).accessibilityElement(children: .combine)
    }
}
