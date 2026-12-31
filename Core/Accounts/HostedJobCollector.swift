import Foundation

/// One step per wake. The application decides whether a source still needs work and
/// applies validated results with a durable job-ID marker in its own transaction.
actor HostedJobCollector {
    enum Need { case needed, obsolete, alreadyApplied }
    enum Progress: Equatable { case pending, replacement(UUID), closed, notFound, failed(String?), refused(status: Int, code: String?) }
    private let store: HostedJobStore
    private let remote: any HostedJobRemote
    private var advancing: Set<UUID> = []

    init(store: HostedJobStore, remote: any HostedJobRemote) {
        self.store = store; self.remote = remote
    }

    func advance(id: UUID, scope: HostedJobScope, now: Int64, allowSubmit: Bool = true,
                 need: (HostedStoredJob) async throws -> Need,
                 applyIfCurrentOnce: (HostedStoredJob, [String]) async throws -> HostedJobOutcome) async throws -> Progress {
        guard advancing.insert(id).inserted else { return .pending }
        defer { advancing.remove(id) }
        guard let job = try await store.read(id, scope: scope), !job.closed else { return .closed }
        if let outcome = job.outcome { return try await acknowledge(job, outcome: outcome, terminalFailure: job.terminalFailure) }

        let receipt: HostedJobReceipt
        if job.firstAttemptAt == nil {
            guard try await need(job) == .needed else { return try await close(job) }
            guard allowSubmit else { return .notFound }
            switch try await store.beginSubmission(id, scope: scope, now: now) {
            case .started(let marked):
                do { receipt = try await remote.submit(marked) }
                catch HostedJobClient.Failure.refused(let status, let code) { return .refused(status: status, code: code) }
            case .backoff: return .pending
            case .exhausted:
                try await store.close(id, scope: scope)
                return .failed("submission-exhausted")
            }
        } else {
            do {
                receipt = try await remote.lookup(job)
            } catch HostedJobClient.Failure.unknownHostedJob {
                guard try await need(job) == .needed else { return try await close(job) }
                guard allowSubmit else { return .notFound }
                switch try await store.beginSubmission(id, scope: scope, now: now, after: .unknownHostedJob) {
                case .started(let marked):
                    do { receipt = try await remote.submit(marked) }
                    catch HostedJobClient.Failure.refused(let status, let code) { return .refused(status: status, code: code) }
                case .backoff: return .pending
                case .exhausted:
                    try await store.close(id, scope: scope)
                    return .failed("submission-exhausted")
                }
            }
        }
        try await store.accepted(id, scope: scope)
        switch receipt.state {
        case .queued, .sending, .uncertain:
            return try await need(job) == .obsolete ? discardPending(job) : .pending
        case .failed:
            let reason = receipt.error
            if reason == "output-runaway", try await need(job) == .needed,
               let successor = try await store.outputRunawayRetry(for: id, scope: scope, current: job.target) {
                return .replacement(successor.id)
            }
            let failure = reason ?? "hosted_failed"
            _ = try await close(job, terminalFailure: failure)
            return .failed(reason)
        case .acknowledged, .cancelled:
            return try await close(job)
        case .expired:
            if try await need(job) == .needed,
               let successor = try await store.replacement(for: id, scope: scope, current: job.target,
                                                             serverState: receipt.state, serverError: receipt.error) {
                return .replacement(successor.id)
            }
            return try await close(job)
        case .ready:
            var outcome: HostedJobOutcome
            var terminalFailure: String?
            switch try await need(job) {
            case .obsolete: outcome = .discarded
            case .alreadyApplied: outcome = .applied
            case .needed:
                var parts: [String] = []
                do {
                    for part in 1...receipt.partCount {
                        parts.append(try await remote.result(job, part: part))
                    }
                    outcome = try await applyIfCurrentOnce(job, parts)
                } catch HostedJobClient.Failure.invalidResult {
                    outcome = .discarded
                    terminalFailure = "hosted_invalid_result"
                } catch HostedJobClient.Failure.refused(status: 410, code: _) {
                    // The receipt may have expired after lookup. Follow it again before considering replacement.
                    return .pending
                }
            }
            try await store.recordOutcome(outcome, id: id, scope: scope, terminalFailure: terminalFailure)
            return try await acknowledge(job, outcome: outcome, terminalFailure: terminalFailure)
        }
    }

    private func acknowledge(_ job: HostedStoredJob, outcome: HostedJobOutcome, terminalFailure: String? = nil) async throws -> Progress {
        do {
            try await remote.acknowledge(job, outcome: outcome)
        } catch HostedJobClient.Failure.refused(status: 410, code: "result-expired") {
            // The local outcome is already durable; do not ask for a new result.
        }
        try await store.close(job.id, scope: job.scope, terminalFailure: terminalFailure)
        if let terminalFailure { return .failed(terminalFailure) }
        return .closed
    }

    private func discardPending(_ job: HostedStoredJob) async throws -> Progress {
        try await remote.cancel(job)
        return try await close(job)
    }

    private func close(_ job: HostedStoredJob, terminalFailure: String? = nil) async throws -> Progress {
        try await store.close(job.id, scope: job.scope, terminalFailure: terminalFailure)
        return .closed
    }
}
