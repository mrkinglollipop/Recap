import SwiftUI

struct PendantSettingsScreen: View {
    init() {}
    var body: some View {
        Group {
            if let session = CaptureRuntime.shared.session {
                ConnectedPendantSettings(session: session)
            } else {
                PendantSettingsContent(model: .init(paired: false, connected: false))
            }
        }
        .navigationTitle("Pendant").navigationBarTitleDisplayMode(.inline)
        .task {
            while !Task.isCancelled {
                // The updater caches checks for a day, scoped to this pendant and firmware.
                FirmwareRuntime.shared.check()
                do { try await Task.sleep(for: .seconds(60)) } catch { break }
            }
        }
    }
}

struct PendantSettingsModel {
    var paired: Bool
    var connected: Bool
    var battery: UInt8? = nil
    var firmware: String? = nil
    var lightAvailable: Bool? = nil
    var lightReason: String? {
        let available = connected ? lightAvailable : nil
        return available == true ? nil : PendantLightSettingsRows.reason(available: available)
    }
    /// The hero when there is no live session to read (render fixtures, capture unavailable).
    func hero(now: Date = Date()) -> PendantHeroState {
        let status: SettingsPendantSummary.Status = !paired ? .notPaired : connected ? .connected : .disconnected
        let summary = SettingsPendantSummary(status: status, battery: connected && paired ? battery : nil, charging: false,
                                             lastSync: nil, lastSeen: nil, updateAvailable: false, detail: nil)
        return PendantHeroState(summary: summary, icon: .live(state: "", connected: connected && paired), lastAudio: nil,
                                firmware: paired ? firmware : nil, now: now)
    }
}

/// Pendant › hero (Settings redo, part 2): the app's animated pendant, its live state (the same words as the root
/// row), and battery, last audio and firmware.
struct PendantHeroState {
    let summary: SettingsPendantSummary
    let icon: PendantIconState
    /// Wall-clock milliseconds of the last audio packet.
    let lastAudio: UInt64?
    let firmware: String?
    let now: Date

    var paired: Bool { summary.status != .notPaired && summary.status != .unavailable }
    var batteryText: String { summary.battery.map { "\($0)%" } ?? "—" }
    /// "Just now", "4 min ago"; a dash before any audio.
    var lastAudioText: String {
        guard let lastAudio else { return "—" }
        let text = SettingsAge.text(milliseconds: lastAudio, now: now)
        return text.prefix(1).uppercased() + text.dropFirst()
    }
}

private struct ConnectedPendantSettings: View {
    @ObservedObject var session: CaptureSession
    @ObservedObject private var mic: MicMonitor
    init(session: CaptureSession) { self.session = session; mic = session.mic }
    var body: some View {
        PendantSettingsContent(model: .init(paired: session.device != nil, connected: session.connected,
            battery: session.battery, firmware: session.firmware, lightAvailable: session.pendantLightCharacteristicAvailable),
            session: session,
            light: PendantSettingsContent.lightSelection(session),
            gain: Binding(get: { mic.gain }, set: { mic.selectGain($0) }),
            batterySaver: Binding(get: { session.batterySaver }, set: { session.setBatterySaver($0) }))
    }
}

/// The same rows serve live hardware and isolated render fixtures. Layout only: every control keeps the binding
/// and action it had (Settings redo, part 2).
struct PendantSettingsContent: View {
    let model: PendantSettingsModel
    @ObservedObject var settings: AccountSettings = .standard
    @ObservedObject private var ruleStore = RecordingRuleStore.shared
    /// The live session for the hero's state; nil in fixtures, which draw `model.hero()`.
    var session: CaptureSession?
    @Binding var light: PendantLight
    @Binding var gain: MicGain
    @Binding var batterySaver: Bool
    var pair: () -> Void
    var pairAgain: () -> Void
    var forget: () -> Void
    @ObservedObject private var updater = FirmwareRuntime.shared
    @State private var confirmForget = false

    init(model: PendantSettingsModel, settings: AccountSettings = .standard, session: CaptureSession? = nil,
         light: Binding<PendantLight> = .constant(.normal), gain: Binding<MicGain> = .constant(.plus15),
         batterySaver: Binding<Bool> = .constant(false),
         pair: @escaping () -> Void = { CaptureRuntime.shared.pair() },
         pairAgain: @escaping () -> Void = { PendantSettingsContent.pairAgain() },
         forget: @escaping () -> Void = { CaptureRuntime.shared.forget() }) {
        self.model = model; self.settings = settings; self.session = session
        _light = light; _gain = gain; _batterySaver = batterySaver
        self.pair = pair; self.pairAgain = pairAgain; self.forget = forget
    }
    var body: some View {
        List { RecapRows {
            Section {
                if let session { PendantLiveHero(session: session, pair: pair) }
                else { PendantHero(state: model.hero(), pair: pair) }
            }.listRowBackground(Color.clear)
            // Battery Saver sits with Pause While Charging; the Lock Screen Card lives in Notifications.
            Section {
                if RuleTriggerKind.pendantChargingShown {
                    Toggle("Pause While Charging", isOn: Binding(
                        get: { ruleStore.pauseWhileChargingEnabled },
                        set: { ruleStore.setPauseWhileCharging($0) }))
                }
                // Battery Saver is optional and off by default.
                Toggle("Battery Saver", isOn: $batterySaver)
            } header: { Text("Recording") } footer: {
                Text("Battery Saver collects audio when you open Recap or charge, so recaps arrive later.")
            }
            PendantButtonSettingsSection(settings: settings)
            if session?.pendantHapticAvailable == true || ProcessInfo.processInfo.arguments.contains("-RecapTourPendant") {
                PendantFeedbackSettingsSection(settings: settings, play: { session?.previewHaptic($0) })
            }
            Section {
                // PAUSE1: no pause-length choice here; every length is one tap on the Pendant sheet. Siri's
                // Pause Recording still reads the stored `capture.pauseLength` (one hour when unset).
                // LED2: all three choices, Off included. A Dim switch here could not show or keep Off.
                Picker("Pendant Light", selection: $light) {
                    ForEach(PendantLight.allCases) { Text(Self.lightTitle($0)).tag($0) }
                }.pickerStyle(.menu)
                    .disabled(!model.connected || model.lightAvailable != true)
                    .sensoryFeedback(.selection, trigger: light)
                // Moved out of Advanced: it matters most to recording quality.
                Picker("Microphone Gain", selection: $gain) {
                    ForEach(MicGain.allCases) { Text($0.label).tag($0) }
                }.pickerStyle(.menu)
                    .sensoryFeedback(.selection, trigger: gain)
            } header: { Text("Light & Sound").textCase(nil) } footer: {
                Text(lightAndSoundFooter)
            }
            Section {
                NavigationLink {
                    FirmwareUpdateView(updater: updater)
                } label: {
                    LabeledContent("Firmware", value: firmwareValue)
                }
                Button("Pair Again", action: pairAgain)
                Button("Forget This Pendant", role: .destructive) { confirmForget = true }
                    .disabled(!model.paired)
                    .confirmationDialog("Forget this pendant?", isPresented: $confirmForget, titleVisibility: .visible) {
                        Button("Forget pendant", role: .destructive, action: forget)
                        Button("Cancel", role: .cancel) {}
                    } message: { Text("Capture stops. Stored audio, bookmarks and sync progress stay on this iPhone.") }
            }
        } }.recapGroupedList()
        .listStyle(.insetGrouped)
        .accessibilityIdentifier("settings.pendant.list")
        .onAppear {
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("-RecapTourCharging") {
                ruleStore.setPauseWhileCharging(true)
            }
            #endif
        }
    }
    private var lightAndSoundFooter: String {
        let light = model.lightReason ?? (self.light == .off ? "Off turns every pendant light off, including charging and warnings." : nil)
        return [light, "Raise the gain for quiet voices. Lower it if loud speech clips."].compactMap { $0 }.joined(separator: " ")
    }
    private var firmwareValue: String {
        let version = model.firmware ?? updater.installed ?? "Unknown"
        if case .available = updater.state, model.paired { return version + " · Update Available" }
        return version
    }
    static func lightTitle(_ light: PendantLight) -> String {
        switch light {
        case .normal: return "Normal"
        case .dimWhileRecording: return "Dim While Recording"
        case .off: return "Off"
        }
    }
    /// The live session's light choice, every value passed through unchanged.
    static func lightSelection(_ session: CaptureSession) -> Binding<PendantLight> {
        Binding(get: { session.pendantLight }, set: { session.selectPendantLight($0) })
    }
    private static func pairAgain() {
        let runtime = CaptureRuntime.shared
        guard let session = runtime.session, let pairing = runtime.pairing else { return }
        guard let device = session.device else { pairing.pair(); return }
        pairing.forget(device) { [weak session, weak pairing] error in
            if let error { session?.pairingFailed(error); return }
            session?.forget(); pairing?.pair()
        }
    }
}

/// The hero from the live session, refreshed like the root row and the Pendant sheet: each minute for relative
/// times, and at pause and rule boundaries.
private struct PendantLiveHero: View {
    @ObservedObject var session: CaptureSession
    @ObservedObject private var updater = FirmwareRuntime.shared
    let pair: () -> Void
    var body: some View {
        TimelineView(.periodic(from: .now, by: PendantRefreshDates.idleCadence)) { _ in
            TimelineView(.explicit(PendantRefreshDates.sheet(session: session, now: Date()))) { context in
                let _ = session.pauseRevision
                let status = PendantStatusModel(session: session, at: context.date, firmwareState: updater.state)
                let tourCharging = ProcessInfo.processInfo.arguments.contains("-RecapTourCharging")
                let summary = tourCharging
                    ? SettingsPendantSummary(status: .paused, battery: 64, charging: true, lastSync: nil, lastSeen: nil,
                                             updateAvailable: false, detail: "Pendant charging")
                    : SettingsPendantSummary.make(status, lastSync: session.lastSync)
                PendantHero(state: PendantHeroState(summary: summary, icon: status.iconState,
                                                    lastAudio: status.lastPacket, firmware: session.firmware ?? updater.installed,
                                                    now: context.date), pair: pair)
            }
        }
    }
}

/// Pendant › hero: picture, name, live state; paired, the battery, last audio and firmware strip; not paired, the
/// one prominent Pair Pendant button.
struct PendantHero: View {
    let state: PendantHeroState
    let pair: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        VStack(spacing: 6) {
            PendantIcon(state: state.icon).frame(width: 96, height: 96).accessibilityHidden(true)
                .padding(.bottom, 4)
            Text("Omi Pendant").font(.title2.weight(.bold))
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if state.summary.showsRecordingDot {
                    Circle().fill(Color.red).frame(width: 8, height: 8).accessibilityHidden(true)
                }
                Text(state.summary.text(now: state.now)).foregroundStyle(state.summary.tone.color)
                    .accessibilityIdentifier("settings.pendant.status")
            }.font(.subheadline)
            if state.paired {
                stats.padding(.top, 10)
            } else {
                Button("Pair Pendant", action: pair)
                    .buttonStyle(.borderedProminent).buttonBorderShape(.capsule).controlSize(.large)
                    .padding(.top, 10)
                Text("Turn the pendant on and keep it near this iPhone.").font(.footnote).foregroundStyle(.secondary)
            }
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 4)
    }
    private var stats: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .center, spacing: 10))
            : AnyLayout(HStackLayout(alignment: .top, spacing: 0))
        return layout {
            stat("Battery", state.batteryText)
            stat("Last Audio", state.lastAudioText)
            stat("Firmware", state.firmware ?? "—")
        }
        .padding(.vertical, 10)
        .background(Color(uiColor: .recapGroupedCard), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
    }
    private func stat(_ title: String, _ value: String) -> some View {
        VStack(spacing: 4) {
            Text(title).font(.footnote).foregroundStyle(.secondary)
            Text(value).font(.body.weight(.semibold)).monospacedDigit()
                .contentTransition(reduceMotion ? .identity : .numericText())
                .animation(reduceMotion ? nil : .default, value: value)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }
}
