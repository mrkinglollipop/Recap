import Foundation
import BackgroundTasks

#if os(iOS)
final class BackgroundTranscriptionScheduler: TranscriptionCatchUpScheduling {
    func submit(_ request: BGProcessingTaskRequest) throws { try BGTaskScheduler.shared.submit(request) }
}
#endif

/// The deferred catch-up fallback. iOS controls launch time; this is not a continuation assertion.
enum BackgroundTranscriptionTask {
    @MainActor private final class State {
        var completed = false
        var rescheduled = false
    }
    struct Handle {
        let expiration: (@escaping @Sendable () -> Void) -> Void
        let complete: (Bool) -> Void
    }
    static func register() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: TranscriptionCatchUp.identifier, using: .main) { task in
            guard let task = task as? BGProcessingTask else { task.setTaskCompleted(success: false); return }
            MainActor.assumeIsolated {
                HeatActivity.mark("transcription_wake", started: true)
                HeatTelemetry.wake(.transcription, .enter)
                let model = TranscriptsModel.shared
                handle(.init(expiration: { task.expirationHandler = $0 }, complete: {
                    HeatActivity.mark("transcription_wake", started: false)
                    HeatTelemetry.wake(.transcription, .leave)
                    task.setTaskCompleted(success: $0)
                }),
                       run: { await model.runBackgroundCatchUp() }, reschedule: { model.submitBackgroundCatchUp() })
            }
        }
    }
    /// Fake handles exercise the same expiry/completion path as the system's BGProcessingTask.
    @MainActor @discardableResult static func handle(_ task: Handle,
        run: @escaping @MainActor () async -> Bool, reschedule: @escaping @MainActor () -> Void) -> Task<Void, Never> {
        let state = State()
        func complete(_ success: Bool) {
            guard !state.completed else { return }
            state.completed = true; task.complete(success)
        }
        func queueNext() {
            guard !state.rescheduled else { return }
            state.rescheduled = true; reschedule()
        }
        let work = Task { @MainActor in
            let remaining = await run()
            if remaining || Task.isCancelled { queueNext() }
            // Remaining work is queued, not failed. `false` is reserved for a real task error.
            complete(true)
        }
        task.expiration {
            Task { @MainActor in
                // The coordinator checkpoints each batch. Queue the next pass and dismiss the
                // system task as a successful handoff instead of showing "Task failed".
                queueNext(); complete(true); work.cancel()
            }
        }
        return work
    }
}
