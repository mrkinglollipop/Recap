import Foundation
import BackgroundTasks

/// One assertion follows the running foreground pass; the handler never starts a competing pass.
///
/// TSK1: one Live Activity row covers a whole catch-up. iOS expires a continued task whose
/// `completedUnitCount` has not moved for about 30 s (Apple DTS, forums thread 805554), and an
/// expired or failed task leaves a "Task failed" row the app cannot remove (thread 808756).
/// So the row (1) refreshes its truthful status while its catch-up is really running, (2) is reused by the
/// next pass instead of submitting a second request, and (3) after a failure no new row is
/// submitted while the failed one may still be on screen. Transcription itself keeps going.
///
/// TASKFAIL1: iOS draws "Task failed" for any expired continued task, whatever the app passes to
/// `setTaskCompleted`, so the only fix is not to expire. Durable checkpoints arrive per committed
/// segment, which can be minutes apart, so while a pass is really working each heartbeat adds one
/// liveness unit to both the completed and total counts. The visible percentage stays truthful
/// (a unit is a millisecond of audio against hours of total), and a pass with no real activity
/// for `stallLimit` stops ticking so a truly stuck row still expires.
///
/// Rows only for real backlog: frequent short passes while the pendant streams would create rows
/// that appear briefly and may buzz. A new row needs at least `rowBacklog` of audio to transcribe.
/// A smaller pass is covered, if Recap leaves the screen mid-pass, by the background time
/// it already holds (`BackgroundTime.hold`), normally enough for that much audio; if that time runs
/// out the pass checkpoints and the rest waits for the next pass, as any off-screen pass does. The
/// request is still made at the start of the pass, while Recap is on screen: iOS refuses a continued
/// task submitted from the background, so asking only when Recap leaves the screen could leave a
/// long catch-up with no row at all.
@MainActor final class ContinuedTranscription {
    static let permittedIdentifier = RecapIdentity.id("transcription.continued.*")
    /// How often a live row reports that the catch-up is still working.
    static let heartbeatInterval: TimeInterval = 5
    /// Liveness stops this long after the last real checkpoint or batch start.
    static let stallLimit: TimeInterval = 10 * 60
    /// A failed row stays on screen for as long as the system keeps it. No new row is started
    /// during this window, so a retry never stacks a second row beside a failed one.
    static let failedRowHold: TimeInterval = 15 * 60
    /// Seconds of audio still to transcribe before an on-screen pass submits a new row: four times
    /// what the 30 s on-screen cadence leaves per pass, so passes that follow live audio never ask.
    static let rowBacklog: TimeInterval = 120
    static let pausedTitle = "Transcription paused"
    static let pausedSubtitle = "Open Recap to continue. Your audio is saved."
    struct Handle {
        let progress: Progress
        let expiration: (@escaping @Sendable () -> Void) -> Void
        let subtitle: (String) -> Void
        let retitle: (String, String) -> Void
        let complete: (Bool) -> Void
        init(task: BGContinuedProcessingTask) {
            progress = task.progress
            expiration = { task.expirationHandler = $0 }
            subtitle = { task.updateTitle("Transcribing audio", subtitle: $0) }
            retitle = { task.updateTitle($0, subtitle: $1) }
            complete = { task.setTaskCompleted(success: $0) }
        }
        init(progress: Progress, expiration: @escaping (@escaping @Sendable () -> Void) -> Void,
             subtitle: @escaping (String) -> Void, retitle: @escaping (String, String) -> Void = { _, _ in },
             complete: @escaping (Bool) -> Void) {
            self.progress = progress; self.expiration = expiration; self.subtitle = subtitle
            self.retitle = retitle; self.complete = complete
        }
    }
    typealias Launch = @MainActor (Handle) -> Void
    /// Calls the beat every `heartbeatInterval` until the returned stop is called.
    typealias Pulse = @MainActor (@escaping @MainActor () -> Void) -> () -> Void
    private final class Run {
        let id = RecapIdentity.id("transcription.continued.") + UUID().uuidString
        var handle: Handle?
        var value = TranscriptionProgress(completed: 0, total: 1)
        /// Heartbeat units added to both sides of the system Progress; never shown as audio.
        var liveness: Int64 = 0
        var lastActivity = Date.distantPast
        var expired = false
        var completed = false
        var outcome: ContinuedTaskOutcome = .handedOff
        var stopPulse: (() -> Void)?
        var expire: @MainActor () -> Void = {}
        var launched: @MainActor () -> Void = {}
    }
    private var run: Run?
    private var failedAt: Date?
    var isRunning: Bool { run?.handle != nil && run?.expired == false }
    /// A row is submitted or showing for the current catch-up.
    var hasActivity: Bool { run != nil && run?.expired == false }
    private let register: (String, @escaping Launch) -> Bool
    private let submit: (BGContinuedProcessingTaskRequest) async throws -> Void
    private let cancel: (String) -> Void
    private let now: () -> Date
    private let pulse: Pulse
    private let minimumBacklog: TimeInterval
    init(register: @escaping (String, @escaping Launch) -> Bool = { id, launch in
        BGTaskScheduler.shared.register(forTaskWithIdentifier: id, using: .main) { task in
            guard let task = task as? BGContinuedProcessingTask else { task.setTaskCompleted(success: false); return }
            MainActor.assumeIsolated { launch(Handle(task: task)) }
        }
    }, submit: @escaping (BGContinuedProcessingTaskRequest) async throws -> Void = { request in
        try await Task.detached { try await BGTaskScheduler.shared.submitTaskRequest(request) }.value
    }, cancel: @escaping (String) -> Void = { BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: $0) },
         now: @escaping () -> Date = Date.init,
         pulse: @escaping Pulse = { beat in
        let task = Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(ContinuedTranscription.heartbeatInterval))
                if Task.isCancelled { return }
                beat()
            }
        }
        return { task.cancel() }
    }, minimumBacklog: TimeInterval = ContinuedTranscription.rowBacklog) {
        self.register = register; self.submit = submit; self.cancel = cancel; self.now = now; self.pulse = pulse
        self.minimumBacklog = minimumBacklog
    }
    /// Enough audio is waiting for a pass to be worth a row of its own.
    func isRealBacklog(_ value: TranscriptionProgress) -> Bool {
        max(0, value.total - value.completed) >= minimumBacklog
    }
    /// Call in the foreground when real work is queued, before the first engine starts. A pass
    /// that follows one still holding the row reuses it; no second request is submitted. Without a
    /// row, a new one is submitted only for real backlog (`rowBacklog`); false means no row.
    func start(value: TranscriptionProgress, expire: @escaping @MainActor () -> Void, launched: @escaping @MainActor () -> Void = {}) async -> Bool {
        if let current = run, !current.expired {
            current.expire = expire; current.launched = launched
            update(value)
            if current.handle != nil { launched() }
            return true
        }
        end(.handedOff)
        if let failedAt, now().timeIntervalSince(failedAt) < Self.failedRowHold { return false }
        guard isRealBacklog(value) else { return false }
        let current = Run(); current.value = value; current.expire = expire; current.launched = launched
        current.lastActivity = now(); run = current
        guard register(current.id, { [weak self] handle in
            guard let self, self.run === current, !current.expired else {
                Self.complete(handle, outcome: current.outcome)
                return
            }
            current.handle = handle; self.update(current.value)
            NotificationDiagnostics.recordContinued("started", detail: "audio_s=\(String(format: "%.0f", current.value.total))")
            handle.expiration { Task { @MainActor [weak self] in
                guard let self, self.run === current, !current.expired else { return }
                current.expired = true; current.stopPulse?(); current.stopPulse = nil
                NotificationDiagnostics.recordContinued("expired")
                // The coordinator has already checkpointed the audio and `expire` queues the
                // next pass. Report the handoff before the system takes over the expired row,
                // and keep the row hold so a foreground retry cannot stack another activity.
                Self.complete(handle, outcome: .handedOff)
                current.completed = true; self.failedAt = self.now()
                current.expire()
            } }
            current.stopPulse = self.pulse { [weak self, weak current] in
                guard let self, let current else { return }
                self.beat(current)
            }
            current.launched()
        }) else { run = nil; NotificationDiagnostics.recordContinued("register_failed"); return false }
        let request = BGContinuedProcessingTaskRequest(identifier: current.id, title: "Transcribing audio", subtitle: subtitle(value))
        request.strategy = .fail // Rejected requests fall back; no invisible queued duplicate.
        do {
            try await submit(request)
            NotificationDiagnostics.recordContinued("submitted", detail: "audio_s=\(String(format: "%.0f", value.total))")
            return run === current && !current.expired
        } catch {
            NotificationDiagnostics.recordContinued("submit_failed", detail: "error=\(String(describing: type(of: error)))")
            if run === current { end(.handedOff) }
            return false
        }
    }
    func update(_ value: TranscriptionProgress) {
        guard let run, !run.expired else { return }
        if value.completed != run.value.completed || value.total != run.value.total { run.lastActivity = now() }
        run.value = value
        apply(run)
        run.handle?.subtitle(subtitle(value))
    }
    /// Refresh the row with a liveness unit while the displayed audio percentage stays put.
    private func beat(_ current: Run) {
        guard run === current, !current.expired, current.handle != nil else { return }
        if now().timeIntervalSince(current.lastActivity) < Self.stallLimit {
            current.liveness += 1; apply(current)
        }
        current.handle?.subtitle(subtitle(current.value))
    }
    /// The engine started another batch: the pass is alive even though no segment has committed.
    func noteActivity() {
        guard let run, !run.expired else { return }
        run.lastActivity = now()
    }
    private func apply(_ run: Run) {
        guard let progress = run.handle?.progress else { return }
        // Audio milliseconds from the durable transcription checkpoint only.
        // Reserve enough terminal units to keep iOS below 100% even if it rounds to a whole percent.
        let audioTotal = max(1, Int64(run.value.total * 1000))
        let activeTotal = audioTotal + run.liveness
        let terminalUnits = 1 + (activeTotal - 1) / 99
        let total = activeTotal + terminalUnits
        let completed = min(audioTotal, max(0, Int64(run.value.completed * 1000))) + run.liveness
        // Shrinking the total first could temporarily put the old completed count above the cap.
        if total < progress.totalUnitCount {
            progress.completedUnitCount = completed
            progress.totalUnitCount = total
        } else {
            progress.totalUnitCount = total
            progress.completedUnitCount = completed
        }
    }
    private func subtitle(_ value: TranscriptionProgress) -> String {
        value.completed >= value.total && value.total > 0
            ? "Finishing transcription…"
            : [value.percent, value.timeLeft].compactMap { $0 }.joined(separator: " · ")
    }
    private static func complete(_ handle: Handle, outcome: ContinuedTaskOutcome) {
        NotificationDiagnostics.recordContinued("ended", detail: "outcome=\(outcome)")
        switch outcome {
        case .finished:
            handle.retitle("Transcription complete", "100%")
            if handle.progress.totalUnitCount < 1 { handle.progress.totalUnitCount = 1 }
            handle.progress.completedUnitCount = handle.progress.totalUnitCount
        case .handedOff, .failed:
            // Closed audio is still waiting. Success on handoff describes the system task window;
            // transcription continues later. No transcription pass ends `.failed` today: failed
            // passes retry and hand off, so `.failed` only reports the system result.
            handle.retitle(pausedTitle, pausedSubtitle)
        }
        handle.complete(outcome != .failed)
    }
    func end(_ outcome: ContinuedTaskOutcome) {
        guard let current = run else { return }
        run = nil; current.outcome = outcome
        current.stopPulse?(); current.stopPulse = nil
        // Expiration already completed the system task successfully and handed its durable work
        // to the queue. The cancelled foreground pass will still call `end`, but it must not
        // reinterpret that completed handoff as a failure or start the failed-row hold window.
        if !current.completed {
            // Expiry sets `completed` itself, so an expired run never reaches here.
            if let handle = current.handle {
                if outcome == .failed { failedAt = now() }
                Self.complete(handle, outcome: outcome)
            }
            current.completed = true
        }
        cancel(current.id)
    }
}
