import SwiftUI

struct PendantSheet: View {
    let sample: Bool
    var previewModel: PendantStatusModel? = nil
    /// PAUSE1: opened from the pendant button's Until… or Change End Time…: start on the time picker.
    var startOnPicker = false
    @ObservedObject private var firmwareUpdater = FirmwareRuntime.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    var body: some View {
        NavigationStack {
            Group {
                if let previewModel {
                    PendantStatus(model: previewModel, startOnPicker: startOnPicker)
                } else if sample {
                    ScrollView {
                    VStack(spacing: 24) {
                        PendantIcon(state: .live(state: "", connected: false), variant: .holder).frame(width: 112, height: 112)
                        Text("Sample day").font(.title2.bold())
                        Text("This preview uses sample conversations. No pendant is connected.").foregroundStyle(.primary).multilineTextAlignment(.center)
                    }.padding(24).frame(maxWidth: .infinity, alignment: .top)
                    }
                } else if let session = CaptureRuntime.shared.session {
                    SessionPendantStatus(session: session, startOnPicker: startOnPicker)
                } else {
                    ContentUnavailableView {
                        PendantIcon(state: .live(state: "", connected: false), variant: .holder).frame(width: 112, height: 112)
                        Text("Not Connected")
                    } description: { Text("Recording could not start.") } actions: {
                        NavigationLink("Capture Diagnostics") { CaptureStatusView() }.accessibilityIdentifier("pendant.diagnostics")
                    }
                }
            }.background(Color(uiColor: .recapGroupedBackground))
                .navigationTitle("Pendant").navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done", systemImage: "xmark", role: .close) { dismiss() }.disabled(firmwareUpdater.busy) } }
        }.interactiveDismissDisabled(firmwareUpdater.busy).presentationDetents(sample && previewModel == nil && !typeSize.isAccessibilitySize ? [.medium, .large] : [.large]).presentationDragIndicator(.visible).presentationSizing(.form)
    }
}

/// A pendant warning in plain words, and the sheet title that matches it.
struct PendantWarning: Equatable {
    /// True when recording is not happening because of the warning.
    let stopsRecording: Bool
    let text: String
    var title: String { stopsRecording ? "Recording Stopped" : "Needs Attention" }
}

/// Everything the Pendant sheet shows, as a value: renders from fixtures without a `CaptureSession`.
struct PendantStatusModel: Equatable {
    var state: String
    var connected: Bool
    var battery: UInt8?
    var lastPacket: UInt64?
    var storageStatus: String
    var warning: String?
    /// Nil when pause is unavailable.
    var pause: CapturePauseStatus?
    var pauseLength: CapturePauseLength
    var pauseOutcome: CapturePauseOutcome?
    /// The time the sheet is drawn for, in wall-clock milliseconds.
    var now: UInt64
    var paired = true
    /// The next Pair tap drops the remembered pendant and shows the picker.
    var pairAgain = false
    /// SCH: why a recording rule paused recording; replaces "Until you resume" under Paused.
    var ruleReason: RulePauseReason? = nil

    var charging: Bool? = nil
    var connecting = false
    var updating = false
    var dimRatio: UInt8? = nil
    var firmwareState: FirmwareUpdateState = .idle
    var iconState: PendantIconState {
        .live(state: state, connected: connected, connecting: connecting, paused: paused,
              charging: charging, battery: battery, updating: updating || firmwareState.pendantUpdating,
              warning: warning ?? firmwareState.pendantError, dimRatio: dimRatio)
    }

    var storageDetail: String {
        switch storageStatus {
        case "Up to date", "Sync complete": return "None"
        case "Waiting for pendant": return "Connect to check"
        case "Checking pendant storage", "Waiting for firmware revision": return "Checking"
        case "Syncing stored audio": return "Syncing audio"
        case "Phone storage full · pendant keeps audio": return "Free space on your iPhone to sync audio."
        case "Sync stopped · stored progress retained": return "Syncs when the pendant reconnects."
        case "Storage warming up · retry in 6 seconds": return "Syncing audio"
        case CaptureSession.storageStuck: return "Restart the pendant to sync: hold its button for 3 seconds, then turn it on."
        default:
            // Show the next automatic retry time. The audio stays on the pendant.
            if storageStatus.hasPrefix("Sync retrying at ") {
                return "Audio waiting to sync; retrying at \(storageStatus.dropFirst("Sync retrying at ".count))."
            }
            if let count = storageStatus.split(separator: " ").first.flatMap({ Int($0) }), storageStatus.contains("unread records") {
                return count == 0 ? "None" : "Audio waiting to sync"
            }
            return Self.syncUnavailable
        }
    }
    static let syncUnavailable = "Sync unavailable"
    /// A warning, or a sync that cannot run, puts Capture Diagnostics right under the status rows; otherwise it sits
    /// with Pendant Settings. The destination opens from the sheet, not Settings › About.
    var needsDiagnostics: Bool { activeWarning != nil || storageDetail == Self.syncUnavailable }
    var isUpdating: Bool { updating || firmwareState.pendantUpdating }
    var title: String {
        if isUpdating { return "Updating" }
        if paused { return "Paused" }
        if !paired { return "Pair Your Pendant" }
        guard connected else { return "Not Connected" }
        // HDR2: a warning names the title, so the sheet never says "Recording" above "Recording stopped…".
        if let warning = activeWarning { return warning.title }
        return state == "Capturing" ? "Recording" : "Not Connected"
    }
    var detail: String {
        if isUpdating { return "Recording is paused. Keep the pendant nearby." }
        if paused {
            // PAUSE1: "Until 5:00 PM · 2 h 15 min left"; a rule's reason still wins.
            if ruleReason == nil, let deadline = pauseDeadline {
                return (untilText() ?? "") + " · " + PauseChoices.remaining(from: nowDate, to: deadline, short: true) + " left"
            }
            return untilText() ?? "Until you resume"
        }
        // Bluetooth off or not allowed: pendant advice cannot help, so name the cause.
        if !connected && state == "Bluetooth unavailable" { return "Turn on Bluetooth and allow Recap to use it." }
        if !paired { return "Turn it on and hold it near your iPhone." }
        return connected && state == "Capturing" ? "Omi pendant" : "Hold the pendant near your iPhone."
    }
    /// Nil while recording: PAUSE1's pause choices replace the single Pause button.
    var mainButtonTitle: String? {
        if paused { return "Resume Now" }
        if !paired { return "Pair Pendant" }
        if !connected || state != "Capturing" { return "Try Again" }
        return nil
    }
    /// PAUSE1: the 15 min / 1 hour / 4 hours group, Until… and Until I resume. Disabled (not hidden) while pause is
    /// unavailable, with the note saying so.
    var offersPauseChoices: Bool { !paused && !isUpdating && mainButtonTitle == nil }
    /// PAUSE1: Change end time and Until I resume while paused.
    var offersPauseChanges: Bool { paused && !isUpdating }
    var nowDate: Date { Date(timeIntervalSince1970: Double(now) / 1000) }
    /// The end of the current pause, nil while recording or paused until resumed.
    var pauseDeadline: Date? {
        if case .pausedUntil(let deadline) = pause { return Date(timeIntervalSince1970: Double(deadline) / 1000) }
        return nil
    }
    /// Raw transport and storage errors remain on CaptureSession for diagnostics.
    var warningText: String? { activeWarning?.text }
    var activeWarning: PendantWarning? {
        Self.warning(for: warning ?? firmwareState.pendantError, connected: connected, paused: paused)
    }
    static func warningText(for warning: String?, connected: Bool, paused: Bool) -> String? {
        self.warning(for: warning, connected: connected, paused: paused)?.text
    }
    /// The plain words for a raw warning, with the sheet title that goes above them: "Recording Stopped" when
    /// recording is not happening because of it, "Needs Attention" (the button's own word) for everything else.
    static func warning(for warning: String?, connected: Bool, paused: Bool) -> PendantWarning? {
        guard let warning else { return nil }
        if paused && warning.contains("still paused") {
            return PendantWarning(stopsRecording: true, text: "Recording is still paused because Resume could not be saved.")
        }
        if warning.localizedCaseInsensitiveContains("codec") {
            return PendantWarning(stopsRecording: false, text: "The audio format could not be read; captured audio has been kept.")
        }
        if warning.hasPrefix("Live storage failed") || warning.hasPrefix("Phone storage unavailable") {
            return PendantWarning(stopsRecording: true,
                                  text: "Recording stopped because iPhone storage is full or unavailable; the pendant keeps your audio.")
        }
        if warning.hasPrefix("Offline audio sync failed") { return PendantWarning(stopsRecording: false, text: warning) }
        if warning.hasPrefix("Ring overflow"), CaptureSession.suggestsOtherReader(warning) {
            return PendantWarning(stopsRecording: false,
                                  text: "Some audio was overwritten. Another phone or app may also have read from this pendant. Check which phones are paired.")
        }
        if warning.hasPrefix("Irrecoverable ring records"), CaptureSession.suggestsOtherReader(warning) {
            return PendantWarning(stopsRecording: false,
                                  text: "Some audio is missing. Another phone or app may have read from this pendant. Check which phones are paired.")
        }
        if warning.hasPrefix("Irrecoverable ring records") {
            return PendantWarning(stopsRecording: false,
                                  text: "Some stored pendant audio could not be recovered. Recap will sync any audio still on the pendant.")
        }
        if warning.hasPrefix("Ring overflow") {
            return PendantWarning(stopsRecording: false,
                                  text: "Some stored pendant audio was overwritten before it could sync; keep the pendant nearby to sync more often.")
        }
        if warning.hasPrefix("Event log could not be saved") {
            return PendantWarning(stopsRecording: false, text: "Capture diagnostics could not be saved; free iPhone storage, then try again.")
        }
        if !connected { return PendantWarning(stopsRecording: true, text: "The pendant could not connect; try pairing it again.") }
        return PendantWarning(stopsRecording: true, text: "Pendant recording failed; Recap will retry automatically.")
    }

    var paused: Bool { pause?.isPaused == true }
    /// The sheet's way back to a paired pendant that is not connected. Capture stops asking the radio after its failure
    /// limits (5 failed connects, 3 setup failures, 10 early drops) and waits for a foreground or this tap, so the sheet
    /// must always offer one (PAIR). "Pair Again" once a retry already failed; nothing while Bluetooth is off or the
    /// firmware is updating, where a tap cannot help.
    var reconnectTitle: String? {
        guard paired, !connected else { return nil }
        // Checked before Pair Again: removing the authorization mid-update or with Bluetooth off strands the pendant.
        guard !updating, !firmwareState.pendantUpdating, state != "Updating firmware", state != "Bluetooth unavailable" else { return nil }
        return pairAgain ? "Pair Again" : "Try Again"
    }
    /// The line under the button, by state.
    var pauseNote: String? {
        if paused { return "A pause is not counted as lost audio." }
        if pause == nil { return "Pause unavailable" }
        return connected ? nil : "Pendant not connected"
    }
    /// A pause or resume error, shown only while the state it describes still holds: a failed resume
    /// only while paused, a failed pause only while not paused. The refusals are already the note.
    var visibleOutcome: String? {
        guard let outcome = pauseOutcome, outcome.whilePaused == paused,
              outcome.text != "Pendant not connected", outcome.text != "Pause unavailable" else { return nil }
        if outcome.text.hasPrefix("Change failed") { return "The new end time could not be saved; the pause keeps its old end." }
        return paused ? "Recording is still paused because Resume could not be saved." : "Recording continues because Pause could not be saved."
    }
    /// Show the end time, adding tomorrow or the weekday as needed, or "Until you resume" if there is no end time.
    func untilText(calendar: Calendar = .current, locale: Locale = .current) -> String? {
        if paused, let ruleReason {
            return ruleReason.detail(now: Date(timeIntervalSince1970: Double(now) / 1000), calendar: calendar, locale: locale)
        }
        switch pause {
        case .pausedUntilResumed: return "Until you resume"
        case .pausedUntil(let deadline):
            let date = Date(timeIntervalSince1970: Double(deadline) / 1000)
            return "Until " + PauseChoices.clock(date, now: nowDate, calendar: calendar, locale: locale)
        default: return nil
        }
    }
}

extension PendantStatusModel {
    init(session: CaptureSession, at date: Date, firmwareState: FirmwareUpdateState = .idle) {
        let now = UInt64(max(0, date.timeIntervalSince1970 * 1000))
        self.init(state: session.state, connected: session.connected, battery: session.battery, lastPacket: session.lastPacket,
                  // The session keeps its last storage line after a disconnect ("Up to date", "Syncing stored audio");
                  // offline, what is still on the pendant is unknown and growing.
                  storageStatus: session.connected ? session.storageStatus : "Waiting for pendant",
                  warning: session.warning, pause: session.pauseStatus(at: now, fromView: true),
                  pauseLength: session.pauseLength, pauseOutcome: session.pauseOutcome, now: now, paired: session.device != nil,
                  pairAgain: !session.connected && (session.pairRetryPending || session.unreachable),
                  ruleReason: session.rules?.reason(at: now), charging: session.charging,
                  connecting: session.connectOutstanding, updating: session.firmwareUpdateHeld, dimRatio: session.pendantDimRatio,
                  firmwareState: firmwareState)
    }
}

enum PendantRefreshDates {
    static let idleCadence: TimeInterval = 60
    /// Schedules precise visible-state boundaries; the minute timeline is only a backstop.
    static func home(lastPacket: UInt64?, connected: Bool, pause: CapturePauseStatus?, ruleBoundary: Date? = nil,
                     recentWindow: TimeInterval = 3, now: Date) -> [Date] {
        var dates = [now]
        if case .pausedUntil(let deadline) = pause { dates.append(Date(timeIntervalSince1970: Double(deadline) / 1000)) }
        if connected, let lastPacket { dates.append(Date(timeIntervalSince1970: Double(lastPacket) / 1000 + recentWindow)) }
        if let ruleBoundary { dates.append(ruleBoundary) }
        return dates.filter { $0 >= now }.sorted()
    }
    static func home(session: CaptureSession, now: Date) -> [Date] {
        let milliseconds = UInt64(max(0, now.timeIntervalSince1970 * 1000))
        return home(lastPacket: session.lastPacket, connected: session.connected,
                    pause: session.pauseStatus(at: milliseconds, fromView: true), ruleBoundary: session.rules?.scheduledDisplayBoundary(after: now),
                    recentWindow: session.recentAudioWindow, now: now)
    }
    static func sheet(lastPacket: UInt64? = nil, pause: CapturePauseStatus?, ruleBoundary: Date? = nil, now: Date) -> [Date] {
        var dates = [now]
        if let lastPacket { dates.append(Date(timeIntervalSince1970: Double(lastPacket) / 1000 + 2)) }
        if case .pausedUntil(let deadline) = pause { dates.append(Date(timeIntervalSince1970: Double(deadline) / 1000)) }
        if let ruleBoundary { dates.append(ruleBoundary) }
        return dates.filter { $0 >= now }.sorted()
    }
    static func sheet(session: CaptureSession, now: Date) -> [Date] {
        let milliseconds = UInt64(max(0, now.timeIntervalSince1970 * 1000))
        return sheet(lastPacket: session.lastPacket, pause: session.pauseStatus(at: milliseconds, fromView: true),
                     ruleBoundary: session.rules?.nextBoundary(after: now), now: now)
    }
}

/// Refreshes once a minute for relative Last Audio and rule text, plus at a finite pause deadline.
private struct SessionPendantStatus: View {
    @ObservedObject var session: CaptureSession
    var startOnPicker = false
    @ObservedObject private var updater = FirmwareRuntime.shared
    var body: some View {
        TimelineView(.periodic(from: .now, by: PendantRefreshDates.idleCadence)) { _ in
            TimelineView(.explicit(PendantRefreshDates.sheet(session: session, now: Date()))) { context in
                let _ = session.pauseRevision
                PendantStatus(model: PendantStatusModel(session: session, at: context.date, firmwareState: updater.state),
                              request: { session.perform($0) }, resume: { session.resume(source: .app) },
                              pair: { CaptureRuntime.shared.pair() }, retry: { session.reconnect() },
                              sync: { session.syncNow() }, cancelUpdate: { updater.cancel() }, startOnPicker: startOnPicker)
            }
        }.onAppear { session.clearPauseOutcome() }
            .task {
                while !Task.isCancelled {
                    FirmwareRuntime.shared.check()
                    try? await Task.sleep(nanoseconds: 60_000_000_000)
                }
            }
    }
}

struct PendantStatus: View {
    let model: PendantStatusModel
    var request: (PendantPauseRequest) -> Void
    var resume: () -> Void
    var pair: () -> Void
    var retry: () -> Void
    var sync: () -> Void
    var cancelUpdate: () -> Void
    /// PAUSE1: the Until… picker is showing in place of the pause choices.
    @State private var picking: Bool
    @State private var pick: Date
    init(model: PendantStatusModel, request: @escaping (PendantPauseRequest) -> Void = { _ in }, resume: @escaping () -> Void = {},
         pair: @escaping () -> Void = {}, retry: @escaping () -> Void = {}, sync: @escaping () -> Void = {},
         cancelUpdate: @escaping () -> Void = {}, startOnPicker: Bool = false) {
        self.model = model; self.request = request; self.resume = resume; self.pair = pair
        self.retry = retry; self.sync = sync; self.cancelUpdate = cancelUpdate
        _picking = State(initialValue: startOnPicker)
        _pick = State(initialValue: PauseChoices.initialPick(now: model.nowDate, current: model.pauseDeadline))
    }
    var body: some View {
        List { RecapRows {
            Section {
                VStack(spacing: RecapSpacing.small) {
                    PendantIcon(state: model.iconState).frame(width: 96, height: 96)
                    PendantPauseControl(model: model, resume: resume, pair: pair,
                                        retry: retry, cancelUpdate: cancelUpdate)
                }.frame(maxWidth: .infinity).padding(.top, RecapSpacing.medium)
            }.listRowBackground(Color.clear).listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))
            if picking && (model.offersPauseChoices || model.offersPauseChanges) {
                PauseUntilSection(model: model, pick: $pick, cancel: { picking = false }) { date in
                    picking = false
                    request(model.paused ? .changeEnd(date) : .until(date))
                }
            } else if model.offersPauseChoices {
                PauseChoicesSection(model: model, request: request, openPicker: openPicker)
            } else if model.offersPauseChanges {
                PauseChangesSection(model: model, request: request, openPicker: openPicker)
            }
            Section {
                if let battery = model.battery { CaptureDataRow("Battery", value: "\(battery)%") }
                if let packet = model.lastPacket {
                    let date = Date(timeIntervalSince1970: Double(packet) / 1000)
                    CaptureDataRow("Last Audio", value: model.paused || !model.connected
                        ? date.formatted(date: .omitted, time: .shortened)
                        : (model.now >= packet && model.now - packet < 2_000 ? "Just now" : date.formatted(.relative(presentation: .named))))
                }
                CaptureDataRow("Still on the Pendant", value: model.storageDetail)
                if model.needsDiagnostics { diagnosticsLink }
            }
            Section {
                if model.paired {
                    // int2: V14's main button already offers Try Again while disconnected; this row only adds
                    // Pair Again after a failed retry, through the model's guard (no update, Bluetooth on).
                    if model.reconnectTitle == "Pair Again" { Button("Pair Again", action: pair).frame(minHeight: 44) }
                    Button("Sync Now", action: sync).disabled(!model.connected)
                }
                NavigationLink("Pendant Settings") { PendantSettingsScreen() }
                if !model.needsDiagnostics { diagnosticsLink }
            } footer: { Text("Audio moves to the phone over Bluetooth whenever the pendant is nearby.") }
        } }.recapGroupedList().listStyle(.insetGrouped).listSectionSpacing(RecapSpacing.large)
    }
    private var diagnosticsLink: some View {
        NavigationLink("Capture Diagnostics") { CaptureStatusView() }.accessibilityIdentifier("pendant.diagnostics")
    }
    private func openPicker() {
        pick = PauseChoices.initialPick(now: model.nowDate, current: model.pauseDeadline)
        picking = true
    }
}

/// PAUSE1, while recording: three one-tap lengths with their end times, then Until… and Until I resume.
private struct PauseChoicesSection: View {
    let model: PendantStatusModel
    let request: (PendantPauseRequest) -> Void
    let openPicker: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.locale) private var locale
    var body: some View {
        Section {
            let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: RecapSpacing.small))
                : AnyLayout(HStackLayout(spacing: RecapSpacing.small))
            layout {
                ForEach(PauseChoices.lengths, id: \.self) { length in
                    Button { request(.length(length)) } label: {
                        VStack(spacing: 2) {
                            Text(PauseChoices.shortTitle(length)).font(.headline)
                            if let line = PauseChoices.lengthEndLine(length, now: model.nowDate, locale: locale) {
                                Text(line).font(.footnote).foregroundStyle(.secondary)
                            }
                        }.multilineTextAlignment(.center).frame(maxWidth: .infinity, minHeight: 52)
                    }.buttonStyle(.bordered).buttonBorderShape(.roundedRectangle(radius: 12))
                        .accessibilityIdentifier("pendant.pause.\(length.rawValue)")
                }
            }.padding(.vertical, RecapSpacing.small)
            Button(action: openPicker) {
                HStack {
                    Text("Until…")
                    Spacer()
                    Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                }.contentShape(Rectangle())
            }.frame(minHeight: 44).accessibilityIdentifier("pendant.pause.until")
            Button("Until I resume") { request(.length(.untilResume)) }
                .frame(minHeight: 44).accessibilityIdentifier("pendant.pause.untilResume")
        } header: { Text("Pause recording") }
            .disabled(model.pause == nil)
    }
}

/// PAUSE1, while paused: change the end time, or drop it.
private struct PauseChangesSection: View {
    let model: PendantStatusModel
    let request: (PendantPauseRequest) -> Void
    let openPicker: () -> Void
    @Environment(\.locale) private var locale
    var body: some View {
        Section {
            Button(action: openPicker) {
                HStack {
                    Text("Change end time")
                    Spacer()
                    if let deadline = model.pauseDeadline {
                        Text(PauseChoices.capitalizedFirst(PauseChoices.clock(deadline, now: model.nowDate, locale: locale)))
                            .foregroundStyle(.secondary)
                    }
                    Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                }.contentShape(Rectangle())
            }.frame(minHeight: 44).accessibilityIdentifier("pendant.pause.changeEnd")
            if model.pauseDeadline != nil {
                Button("Until I resume") { request(.changeEnd(nil)) }
                    .frame(minHeight: 44).accessibilityIdentifier("pendant.pause.untilResume")
            }
        }
    }
}

/// PAUSE1: Until… — shortcut chips, a five-minute time wheel, and the button that pauses (or moves the end).
private struct PauseUntilSection: View {
    let model: PendantStatusModel
    @Binding var pick: Date
    let cancel: () -> Void
    let confirm: (Date) -> Void
    @Environment(\.locale) private var locale
    var body: some View {
        let now = model.nowDate
        let resolved = PauseChoices.resolve(pick, now: now)
        let label = PauseChoices.capitalizedFirst(PauseChoices.clock(resolved, now: now, locale: locale))
        Section {
            let shortcuts = PauseChoices.shortcuts(now: now, locale: locale)
            if !shortcuts.isEmpty {
                ChipFlow(spacing: RecapSpacing.small) {
                    ForEach(shortcuts) { shortcut in
                        PauseShortcutChip(title: shortcut.title, selected: shortcut.date == resolved) { pick = shortcut.date }
                    }
                }.padding(.vertical, RecapSpacing.small)
            }
            FiveMinuteTimeWheel(date: $pick).frame(maxWidth: .infinity)
                .accessibilityLabel("Pause until")
            VStack(spacing: RecapSpacing.small) {
                Button { confirm(resolved) } label: {
                    Text("Pause Until " + label).font(.headline).multilineTextAlignment(.center).frame(maxWidth: .infinity)
                }.buttonStyle(.borderedProminent).buttonBorderShape(.capsule).controlSize(.large).frame(minHeight: 50)
                    .accessibilityIdentifier("pendant.pause.confirm")
                Text(PauseChoices.remaining(from: now, to: resolved, short: false))
                    .font(.footnote).foregroundStyle(.secondary)
            }.padding(.vertical, RecapSpacing.small)
        } header: {
            HStack {
                Text("Pause until")
                Spacer()
                Button("Cancel", action: cancel).textCase(nil).font(.subheadline)
            }
        }
    }
}

private struct PauseShortcutChip: View {
    let title: String
    let selected: Bool
    let action: () -> Void
    var body: some View {
        if selected {
            Button(title, action: action).buttonStyle(.borderedProminent).buttonBorderShape(.capsule)
                .accessibilityAddTraits(.isSelected)
        } else {
            Button(title, action: action).buttonStyle(.bordered).buttonBorderShape(.capsule)
        }
    }
}

/// Five user-facing states; capture's raw state stays in diagnostics.
struct PendantPauseControl: View {
    let model: PendantStatusModel
    var resume: () -> Void = {}
    var pair: () -> Void = {}
    var retry: () -> Void = {}
    var cancelUpdate: () -> Void = {}
    var body: some View {
        VStack(spacing: RecapSpacing.large) {
            VStack(spacing: RecapSpacing.small) {
                Text(model.title).font(.title2.bold()).accessibilityAddTraits(.isHeader)
                Text(model.detail).font(.subheadline).foregroundStyle(.recapQuiet)
            }.multilineTextAlignment(.center).accessibilityElement(children: .combine)
            // HDR1: Home no longer shows a pendant warning row; the button's badge leads here, so the
            // problem and its fix sit right under the title, above the action.
            if let warning = model.warningText {
                // The words stay primary for contrast; only the symbol is orange, like the button's badge.
                Label {
                    Text(warning).foregroundStyle(.primary)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                }.font(.subheadline).multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("pendant.warning")
            }
            if model.isUpdating {
                updateProgress
            } else {
                // While recording the pause choices below take the place of a main button.
                if let title = model.mainButtonTitle {
                    Button(action: mainAction) {
                        Text(title).font(.headline).multilineTextAlignment(.center)
                            .frame(maxWidth: .infinity)
                    }.buttonStyle(.borderedProminent).buttonBorderShape(.capsule).controlSize(.large)
                        .frame(minHeight: 50)
                }
                if model.paused || (model.connected && model.pause == nil), let text = model.pauseNote {
                    Text(text).font(.subheadline).foregroundStyle(.recapQuiet).multilineTextAlignment(.center)
                }
                if let outcome = model.visibleOutcome {
                    Label(outcome, systemImage: "exclamationmark.triangle").font(.footnote).foregroundStyle(.orange)
                }
            }
        }.frame(maxWidth: .infinity).padding(.vertical, RecapSpacing.medium)
    }
    private func mainAction() {
        if model.paused { resume() }
        else if !model.paired { pair() }
        else { retry() }
    }
    @ViewBuilder private var updateProgress: some View {
        switch model.firmwareState {
        case .downloading(let progress), .uploading(let progress):
            LongTaskRow(title: model.firmwareState.isDownloading ? "Downloading Update" : "Installing Update",
                        progress: max(0, min(1, progress)), detail: "\(Int(max(0, min(1, progress)) * 100))%",
                        timeRemaining: "Keep the pendant nearby.", surface: .grouped,
                        cancel: model.firmwareState.canCancel ? cancelUpdate : nil)
        default:
            ProgressView("Updating Pendant").foregroundStyle(.recapQuiet)
        }
    }
}

private extension FirmwareUpdateState {
    var isDownloading: Bool { if case .downloading = self { return true }; return false }
}
