import SwiftUI
import Observation
import UIKit

// SPIKE: Settings > About > Diagnostics > On-Device Recap Trial, on dev installs only
// (docs/handoff/briefs/ondevice-recap-trial.md). Spike-only, with Core/Processing/OnDeviceTrial/.
// It reads conversations and writes only its own file; it changes no recap and uploads nothing.

@MainActor @Observable final class OnDeviceTrialModel {
    private(set) var state: OnDeviceTrialState?
    private(set) var running = false
    private(set) var unavailable: String?
    private(set) var exportURL: URL?
    private(set) var callProgress: OnDeviceTrialCallProgress?
    var message: String?
    var limit = OnDeviceTrial.defaultLimit
    var alsoCurrent = false
    private var task: Task<Void, Never>?
    private let storage: RecapStorage?
    private let engine: any OnDeviceTrialEngine = AppleFMTrialEngine()

    init() {
        storage = try? RecapStorage.shared.get()
    }

    private var file: OnDeviceTrialFile? { storage.map { OnDeviceTrialFile(root: $0.root) } }

    var done: Int { state?.results.count ?? 0 }
    var total: Int { state?.planned.count ?? 0 }
    /// "Case 1 of 10 · call 3 of 22": the case being run and its model calls so far.
    var progressLine: String {
        let count = max(total, 1), number = min(done + 1, count)
        return callProgress?.text(caseNumber: number, caseCount: count) ?? "Case \(number) of \(count) · starting"
    }
    var canResume: Bool { !running && !(state?.remaining.isEmpty ?? true) }

    func load() async {
        unavailable = await engine.unavailableReason()
        guard let storage, let file else { message = "Recap's storage is not open."; return }
        do {
            guard let saved = try file.load() else { state = nil; return }
            let ids = Array(Set(saved.planned + saved.results.map(\.conversationID)))
            let database = storage.database
            let current = try await Task.detached { try OnDeviceTrialSelection.current(database: database, ids: ids) }.value
            let kept = saved.keeping(current: current)
            if kept != saved {
                try file.removeExport()
                try file.save(kept)
                exportURL = nil
            }
            state = kept
        } catch {
            message = "The trial file could not be read (\(OnDeviceTrial.code(error)))."
        }
    }

    func start() {
        guard !running, let storage, let file else { return }
        let limit = OnDeviceTrial.clampedLimit(self.limit)
        let variants: [OnDeviceTrialVariant] = alsoCurrent ? [.full, .current] : [.full]
        running = true
        UIApplication.shared.isIdleTimerDisabled = true
        task = Task {
            defer { self.finish() }
            do {
                let database = storage.database
                let planned = try await Task.detached { try OnDeviceTrialSelection.planShortestFirst(database: database, store: ProcessingStore(database: database), limit: limit) }.value
                try Task.checkCancellation()
                let fresh = OnDeviceTrialState(createdAt: Self.nowMs(), limit: limit, variants: variants, planned: planned)
                try file.deleteAll()
                try Task.checkCancellation()
                try file.save(fresh)
                state = fresh; exportURL = nil
                message = planned.isEmpty ? "No closed conversation has a Claude recap yet." : nil
                try await run(fresh, storage: storage, file: file)
            } catch is CancellationError {
                return
            } catch {
                message = "The trial could not start (\(OnDeviceTrial.code(error)))."
            }
        }
    }

    func resume() {
        guard !running, let storage, let file, let state, !state.remaining.isEmpty else { return }
        running = true
        UIApplication.shared.isIdleTimerDisabled = true
        task = Task {
            defer { self.finish() }
            do { try await run(state, storage: storage, file: file) }
            catch is CancellationError { return }
            catch { self.message = "Stopped: \(OnDeviceTrial.code(error)). Resume to carry on." }
        }
    }

    private func run(_ initial: OnDeviceTrialState, storage: RecapStorage, file: OnDeviceTrialFile) async throws {
        let engine = self.engine
        guard await engine.isAvailable() else {
            let reason = await engine.unavailableReason()
            message = "Apple's on-device model is not available: \(reason ?? "unknown")."
            return
        }
        let database = storage.database
        let store = ProcessingStore(database: database)
        for id in initial.remaining {
            try Task.checkCancellation()
            let trialCase = try await Task.detached { try OnDeviceTrialSelection.load(database: database, id: id, store: store) }.value
            try Task.checkCancellation()
            guard var current = state else { return }
            if let trialCase {
                let result = try await OnDeviceTrialWork.run(trialCase, variants: current.variants, engine: engine, progress: { [weak self] progress in
                    Task { @MainActor in self?.callProgress = progress }
                })
                callProgress = nil
                current.results.append(result)
            } else {
                // No longer a closed conversation with a Claude recap, or no lines: leave it out of the plan.
                current.planned.removeAll { $0 == id }
            }
            try file.save(current)
            state = current
        }
    }

    func cancel(_ note: String? = nil) {
        task?.cancel()
        if let note, running { message = note }
    }

    private func finish() {
        running = false
        callProgress = nil
        task = nil
        UIApplication.shared.isIdleTimerDisabled = false
    }

    func export() {
        guard let state, let file else { return }
        do {
            let data = try OnDeviceTrialExport.make(state, device: Self.device(), now: Self.nowMs()).encoded()
            exportURL = try file.writeExport(data)
        } catch {
            message = "The export could not be written (\(OnDeviceTrial.code(error)))."
        }
    }

    func delete() async {
        task?.cancel()
        _ = await task?.value
        do { try file?.deleteAll() } catch { message = "The trial data could not be deleted (\(OnDeviceTrial.code(error)))."; return }
        state = nil; exportURL = nil; message = "Trial data deleted."
    }

    private static func nowMs() -> Int64 { Int64((Date().timeIntervalSince1970 * 1000).rounded()) }

    private static func device() -> OnDeviceTrialExport.Device {
        var info = utsname()
        uname(&info)
        let hardware = withUnsafeBytes(of: &info.machine) { bytes in String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self) }
        let bundle = Bundle.main.infoDictionary
        let app = "\(bundle?["CFBundleShortVersionString"] as? String ?? "?") (\(bundle?["CFBundleVersion"] as? String ?? "?"))"
        return .init(hardware: hardware, system: "iOS " + UIDevice.current.systemVersion, app: app)
    }
}

struct OnDeviceTrialScreen: View {
    @State private var model = OnDeviceTrialModel()
    @State private var confirmDelete = false
    @Environment(\.scenePhase) private var scenePhase
    private static let footer = "Writes an on-device recap of your most recent conversations that already have a Claude recap, to compare them. "
        + "Keep Recap open: it stops when Recap goes to the background, and Resume carries on where it stopped. "
        + "Nothing is sent to Claude or anywhere else, and no recap changes. The second recap roughly doubles the time."

    var body: some View {
        List { RecapRows {
            Section {
                if let unavailable = model.unavailable {
                    Text("Apple's on-device model is not available on this iPhone right now (\(unavailable)).").foregroundStyle(.secondary)
                }
                if model.total > 0 {
                    ProgressView(value: Double(model.done), total: Double(max(model.total, 1))) {
                        Text("\(model.done) of \(model.total) conversations")
                    }
                }
                if model.running {
                    Text(model.progressLine).foregroundStyle(.secondary).monospacedDigit()
                    Button("Stop", role: .cancel) { model.cancel() }
                } else {
                    if model.canResume { Button("Resume") { model.resume() } }
                    Stepper("Conversations: \(model.limit)", value: $model.limit, in: 10...OnDeviceTrial.maxLimit, step: 10)
                    Toggle("Also Run Today's Device Recap", isOn: $model.alsoCurrent)
                    Button(model.total > 0 ? "Start Again" : "Start") { model.start() }
                }
                if let message = model.message { Text(message).foregroundStyle(.secondary) }
            } footer: {
                Text(Self.footer)
            }
            if let state = model.state, !state.results.isEmpty {
                ForEach(state.variants, id: \.self) { variant in
                    OnDeviceTrialMetricsSection(metrics: OnDeviceTrialMetrics.compute(state.results, variant: variant))
                }
                Section("Conversations") {
                    ForEach(state.results, id: \.conversationID) { result in
                        NavigationLink { OnDeviceTrialResultScreen(result: result) } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(result.runs.first?.output?.title ?? "No recap").lineLimit(2)
                                Text("Claude: " + result.stored.title).font(.footnote).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                    }
                }
            }
            Section {
                if model.state != nil {
                    Button("Export Results") { model.export() }.disabled(model.running || model.done == 0)
                    if let url = model.exportURL {
                        ShareLink(item: url) { Label("Share the Export", systemImage: "square.and.arrow.up") }
                    }
                    Button("Delete Trial Data", role: .destructive) { confirmDelete = true }
                }
            } footer: {
                Text("The trial and its export hold your conversation content. They stay on this iPhone unless you share the export. Delete removes both.")
            }
        } }.recapGroupedList()
        .listStyle(.insetGrouped)
        .navigationTitle("On-Device Recap Trial")
        .task { await model.load() }
        .onChange(of: scenePhase) { _, phase in
            // The on-device model is throttled or stopped in the background; stop cleanly and resume later.
            if phase == .background { model.cancel("Stopped when Recap went to the background. Resume to carry on.") }
        }
        .confirmationDialog("Delete the trial's recaps and export?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete Trial Data", role: .destructive) { Task { await model.delete() } }
        }
    }
}

private struct OnDeviceTrialMetricsSection: View {
    let metrics: OnDeviceTrialMetrics

    var body: some View {
        Section(metrics.variant == .full ? "Full Recap (Trial Prompt)" : "Today's Device Recap") {
            row("Conversations", "\(metrics.conversations) · \(metrics.withOutput) written · \(metrics.empty) empty · \(metrics.failed) failed")
            row("Kind agrees with Claude", percent(metrics.classification.agreementRate) + " of \(metrics.classification.compared)")
            row("Real conversation called not one", "\(metrics.classification.realCalledNot)")
            row("Not a conversation, kept as one", "\(metrics.classification.notCaught)")
            if metrics.classification.ownerCompared > 0 {
                row("Agrees with your own hides", "\(metrics.classification.ownerAgreed) of \(metrics.classification.ownerCompared)")
            }
            row("Time, median · 90% · longest", [metrics.timing.medianSeconds, metrics.timing.p90Seconds, metrics.timing.maxSeconds].map(seconds).joined(separator: " · "))
            row("Seconds per minute of talk", metrics.timing.medianSecondsPerMinute.map { String(format: "%.1f", $0) } ?? "–")
            row("Calls per conversation, median", metrics.timing.medianCalls.map { String(format: "%.0f", $0) } ?? "–")
            row("Any call refused", "\(metrics.anyRefused)")
            if !metrics.errorCodes.isEmpty {
                row("Errors", metrics.errorCodes.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", "))
            }
            row("Model", metrics.modelNames.keys.sorted().joined(separator: ", "))
            row("Context", metrics.contextSizes.keys.sorted().joined(separator: ", "))
        }
    }

    private func row(_ name: String, _ value: String) -> some View {
        LabeledContent(name) { Text(value).multilineTextAlignment(.trailing) }
    }
    private func percent(_ value: Double?) -> String { value.map { String(format: "%.0f%%", $0 * 100) } ?? "–" }
    private func seconds(_ value: Double?) -> String { value.map { String(format: "%.0f s", $0) } ?? "–" }
}

private struct OnDeviceTrialResultScreen: View {
    let result: OnDeviceTrialResult

    var body: some View {
        List { RecapRows {
            Section("Claude (\(result.stored.model))") {
                Text(result.stored.title).font(.headline)
                Text(result.stored.gist)
                LabeledContent("Kind", value: result.stored.classification ?? "Unavailable")
                LabeledContent("Items", value: "\(result.stored.items.count)")
                if !result.stored.headings.isEmpty { Text(result.stored.headings.joined(separator: " · ")).foregroundStyle(.secondary) }
            }
            ForEach(result.runs, id: \.variant) { run in
                Section(run.variant == .full ? "On device, full" : "On device, today's") {
                    LabeledContent("Time", value: String(format: "%.0f s · %ld calls", run.seconds, run.calls))
                    if let error = run.error { LabeledContent("Error", value: error) }
                    if let output = run.output {
                        Text(output.title).font(.headline)
                        Text(output.gist)
                        LabeledContent("Kind", value: output.classification)
                        ForEach(Array(output.items.enumerated()), id: \.offset) { _, item in
                            VStack(alignment: .leading, spacing: 2) {
                                Text((item.label.isEmpty ? "" : item.label + ": ") + item.text)
                                ForEach(item.subpoints, id: \.self) { Text("· " + $0).font(.footnote) }
                                Text(item.kind).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        if !output.sections.isEmpty { Text(output.sections.map(\.heading).joined(separator: " · ")).foregroundStyle(.secondary) }
                    } else if run.error == nil {
                        Text("Nothing came out (every part refused, or nothing usable).").foregroundStyle(.secondary)
                    }
                }
            }
        } }.recapGroupedList()
        .navigationTitle(Date(timeIntervalSince1970: Double(result.start) / 1000).formatted(date: .abbreviated, time: .shortened))
    }
}
