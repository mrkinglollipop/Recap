import SwiftUI

struct MicGainSettingsSection: View {
    @AppStorage(MicGain.preference) private var level = MicGain.plus15.rawValue
    let session: CaptureSession?
    init(session: CaptureSession? = CaptureRuntime.shared.session) { self.session = session }
    var body: some View {
        Section {
            Picker("Mic gain", selection: Binding(get: { MicGain(rawValue: level) ?? .plus15 }, set: {
                level = $0.rawValue
                session?.mic.selectGain($0)
            })) {
                ForEach(MicGain.allCases) { Text($0.label).tag($0) }
            }
            if let session {
                ConnectedPendantLightSettingsRows(session: session)
            } else {
                PendantLightSettingsRows(available: nil, selection: .constant(.normal))
            }
        } header: { Text("Pendant") } footer: {
            Text("Lower gain if loud speech clips. Off hides charging and warning lights too.")
        }
    }
}

/// Rows shared by Capture and Settings' microphone diagnostics.
struct MicDiagnosticsRows: View {
    @ObservedObject var mic: MicMonitor
    let now: UInt64
    var grouped = false
    var body: some View {
        if grouped { rows }
        else { VStack(alignment: .leading, spacing: RecapSpacing.medium) { rows } }
    }
    @ViewBuilder private var rows: some View {
        let today = mic.today(at: now)
        Group {
            CaptureDataRow("Gain", value: mic.gain.label)
            Text(mic.gainStatus).font(.footnote).foregroundStyle(.recapQuiet)
            CaptureDataRow("Asleep Today", value: today.count == 0 ? "None" : "\(today.count) \(today.count == 1 ? "time" : "times") · \(MicSleepPresentation.duration(today.seconds)) total")
            if let start = mic.asleepSince {
                Label("Microphone asleep now · \(MicSleepPresentation.duration(Double(now >= start ? now - start : 0) / 1000))", systemImage: "mic.slash")
                    .font(.subheadline).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            CaptureDataRow("Clipping", value: mic.clipping.count(at: now) == 0 ? "None" : "\(mic.clipping.count(at: now)) samples this minute")
            Text("Lower the microphone gain if loud speech sounds distorted.")
                .font(.footnote).foregroundStyle(.recapQuiet).fixedSize(horizontal: false, vertical: true)
            if let error = mic.error { Text(error).font(.footnote).textSelection(.enabled) }
        }
    }
}

struct PendantLightSettingsRows: View {
    let available: Bool?
    @Binding var selection: PendantLight
    var status: String? = nil
    @Environment(\.dynamicTypeSize) private var typeSize
    static func reason(available: Bool?) -> String {
        switch available {
        case true: return ""
        case false: return "This firmware has no light control."
        case nil: return "Connect your pendant to check light control."
        }
    }
    var body: some View {
        Group {
            if typeSize.isAccessibilitySize {
                Picker("Pendant light", selection: $selection) {
                    ForEach(PendantLight.allCases) { Text($0.label).fixedSize(horizontal: false, vertical: true).tag($0) }
                }.pickerStyle(.inline)
            } else {
                Picker("Pendant light", selection: $selection) {
                    ForEach(PendantLight.allCases) { Text($0.label).tag($0) }
                }
            }
        }.disabled(available != true)
        if available != true {
            Text(Self.reason(available: available))
                .font(.footnote).foregroundStyle(.recapQuiet).fixedSize(horizontal: false, vertical: true)
        } else if let status {
            Text(status).font(.footnote).foregroundStyle(.recapQuiet).fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct ConnectedPendantLightSettingsRows: View {
    @ObservedObject var session: CaptureSession
    var body: some View {
        PendantLightSettingsRows(available: session.pendantLightCharacteristicAvailable,
            selection: Binding(get: { session.pendantLight }, set: { session.selectPendantLight($0) }),
            status: session.pendantLightStatus)
    }
}
