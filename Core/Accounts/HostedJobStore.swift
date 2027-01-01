import Foundation

struct HostedJobScope: Codable, Equatable {
    let origin: URL
    let accountID: String
}

struct HostedJobTarget: Codable, Equatable {
    let key: String
    /// A local input generation, not conversation text. The collector must recheck it in the apply transaction.
    let version: String
}

enum HostedJobKind: String, Codable { case recap, summary }
enum HostedJobState: String, Codable { case queued, sending, uncertain, ready, failed, acknowledged, expired, cancelled }
enum HostedJobOutcome: String, Codable { case applied, discarded }

struct HostedStoredJob: Codable, Equatable {
    let id: UUID
    let scope: HostedJobScope
    let target: HostedJobTarget
    let kind: HostedJobKind
    let replacesExpiredID: UUID?
    var retriesOutputRunawayOf: UUID? = nil
    var body: Data?
    var firstAttemptAt: Int64?
    var latestAttemptAt: Int64?
    var submissionCount = 0
    var serverAccepted = false
    var outcome: HostedJobOutcome?
    /// Set before a terminal failure closes the record, so a kill before the queue rows are
    /// failed can finish that transition on the next reconcile.
    var terminalFailure: String? = nil
    var closed = false
    var nextPollAt: Int64? = nil
    // A completed summary survives acknowledgement and remains available until its writer saves it.
    var summaryResult: ProviderJSON? = nil
}

/// Device-only outbox. Use one actor per app instance; no observer is started by opening it. Payloads
/// are kept out of the main database and its snapshots. Apply in the library with an atomic job-ID
/// marker before recording an outcome here so a kill between the two writes cannot apply twice.
actor HostedJobStore {
    enum Failure: Error { case conflictingBody }
    enum Lookup { case unknownHostedJob, otherFailure }
    enum Submission: Equatable { case started(HostedStoredJob), backoff, exhausted }

    private static let retryWindow: Int64 = 7 * 86_400_000
    private static let maximumSubmissions = 4
    private let root: URL

    init(root: URL) { self.root = root.standardizedFileURL }

    nonisolated func outboxGeneration() throws -> UInt64 { try HostedSummaryOutbox.generation(at: root) }

    func currentSummary(scope: HostedJobScope, target: HostedJobTarget) throws -> HostedStoredJob? {
        try first(scope: scope, matching: {
            $0.kind == .summary && $0.target == target && (!$0.closed || $0.summaryResult != nil)
        })
    }

    func prepare(scope: HostedJobScope, target: HostedJobTarget, kind: HostedJobKind, body: Data,
                 id: UUID = UUID(), outboxGeneration: UInt64? = nil) throws -> HostedStoredJob {
        if let outboxGeneration, try self.outboxGeneration() != outboxGeneration { throw HostedSummaryOutbox.Failure.erased }
        if let existing = try first(scope: scope, matching: {
            guard $0.kind == kind, $0.target == target else { return false }
            if kind == .summary { return !$0.closed || $0.summaryResult != nil }
            return !$0.closed && $0.replacesExpiredID == nil
        }) {
            if existing.replacesExpiredID == nil, let stored = existing.body, stored != body { throw Failure.conflictingBody }
            return existing
        }
        let job = HostedStoredJob(id: id, scope: scope, target: target, kind: kind, replacesExpiredID: nil, body: body)
        try save(job, new: true, generation: outboxGeneration)
        return job
    }

    func read(_ id: UUID, scope: HostedJobScope) throws -> HostedStoredJob? {
        guard let job = try read(at: path(id)), job.scope == scope, job.id == id else { return nil }
        return job
    }

    func allPendingIDs() throws -> [(id: UUID, scope: HostedJobScope)] {
        try files().compactMap { file in
            guard let job = try read(at: file), !job.closed else { return nil }
            return (job.id, job.scope)
        }
    }

    func pendingIDs(scope: HostedJobScope) throws -> [UUID] {
        try files().compactMap { file in
            guard let job = try read(at: file), job.scope == scope, !job.closed else { return nil }
            return job.id
        }
    }

    /// Writes the attempt marker before returning bytes, even if this process stops before URLSession starts.
    /// After that boundary caller must look the job up. Only the contract-specific absence permits a replay.
    /// Backoff is temporary; four attempts or seven days without admission is permanently exhausted.
    func nextSummaryAcknowledgements(scope: HostedJobScope, limit: Int) throws -> [HostedStoredJob] {
        var pending: [HostedStoredJob] = []
        for url in try files() {
            guard pending.count < limit else { break }
            guard let job = try read(at: url), job.kind == .summary, job.scope == scope,
                  !job.closed, job.outcome != nil else { continue }
            pending.append(job)
        }
        return pending
    }

    func beginSubmission(_ id: UUID, scope: HostedJobScope, now: Int64, after lookup: Lookup? = nil) throws -> Submission {
        guard now >= 0, var job = try read(id, scope: scope), job.body != nil, !job.closed, !job.serverAccepted,
              job.outcome == nil else { return .backoff }
        guard job.submissionCount < Self.maximumSubmissions else { return .exhausted }
        if let first = job.firstAttemptAt {
            guard lookup == .unknownHostedJob, let latest = job.latestAttemptAt,
                  now >= first, now >= latest else { return .backoff }
            guard now - first < Self.retryWindow else { return .exhausted }
            guard now - latest >= 15_000 << max(0, job.submissionCount - 1) else { return .backoff }
        } else if lookup != nil { return .backoff }
        job.firstAttemptAt = job.firstAttemptAt ?? now
        job.latestAttemptAt = now
        job.submissionCount += 1
        try save(job)
        return .started(job)
    }

    func deferPoll(_ id: UUID, scope: HostedJobScope, until: Int64) throws {
        guard var job = try read(id, scope: scope), !job.closed else { return }
        job.nextPollAt = until
        try save(job)
    }

    func accepted(_ id: UUID, scope: HostedJobScope) throws {
        guard var job = try read(id, scope: scope), !job.closed, !job.serverAccepted else { return }
        job.serverAccepted = true
        try save(job)
    }

    func recordOutcome(_ outcome: HostedJobOutcome, id: UUID, scope: HostedJobScope, terminalFailure: String? = nil) throws {
        guard var job = try read(id, scope: scope), !job.closed else { return }
        if let recorded = job.outcome {
            guard recorded == outcome else { throw Failure.conflictingBody }
        } else {
            job.outcome = outcome
            job.body = nil
        }
        if let terminalFailure { job.terminalFailure = terminalFailure }
        try save(job)
    }

    func recordSummaryResult(_ result: ProviderJSON, id: UUID, scope: HostedJobScope) throws {
        guard var job = try read(id, scope: scope), job.kind == .summary, !job.closed else { throw Failure.conflictingBody }
        if let saved = job.summaryResult, saved != result { throw Failure.conflictingBody }
        job.summaryResult = result
        job.outcome = .applied
        job.nextPollAt = nil
        job.body = nil
        try save(job)
    }

    func consumeSummaryResult(_ id: UUID, scope: HostedJobScope) throws {
        guard var job = try read(id, scope: scope), job.kind == .summary, job.summaryResult != nil else { return }
        job.summaryResult = nil
        try save(job)
    }

    func close(_ id: UUID, scope: HostedJobScope, terminalFailure: String? = nil) throws {
        guard var job = try read(id, scope: scope), !job.closed else { return }
        if let terminalFailure { job.terminalFailure = terminalFailure }
        job.closed = true
        job.body = nil
        try save(job)
    }

    func replacement(for id: UUID, scope: HostedJobScope, current target: HostedJobTarget,
                     serverState: HostedJobState, serverError: String?) throws -> HostedStoredJob? {
        guard serverState == .expired, serverError == "result-expired",
              let original = try read(id, scope: scope), original.target == target, original.outcome == nil else { return nil }
        if let existing = try first(scope: scope, matching: { $0.replacesExpiredID == id }) {
            try close(id, scope: scope)
            return existing
        }
        guard !original.closed, let body = original.body,
              var submission = try JSONSerialization.jsonObject(with: body) as? [String: Any] else { return nil }
        submission["replaces_expired_job_id"] = id.uuidString.lowercased()
        let newBody = try JSONSerialization.data(withJSONObject: submission, options: [.sortedKeys])
        let result = HostedStoredJob(id: UUID(), scope: scope, target: original.target, kind: original.kind,
                                     replacesExpiredID: id, body: newBody)
        // The successor itself is the durable claim. If killed before closing the original, it is still discoverable.
        try save(result, new: true, predecessor: id)
        try close(id, scope: scope)
        return result
    }

    /// A failed output-runaway job may be attempted once more under a fresh ID. The successor
    /// keeps the same request but is not a replaces_expired_job_id replacement; the marker on
    /// the stored job makes the one retry durable across a kill.
    func outputRunawayRetry(for id: UUID, scope: HostedJobScope, current target: HostedJobTarget) throws -> HostedStoredJob? {
        guard let original = try read(id, scope: scope), original.target == target, original.outcome == nil,
              original.retriesOutputRunawayOf == nil else { return nil }
        if let existing = try first(scope: scope, matching: { $0.retriesOutputRunawayOf == id }) {
            try close(id, scope: scope)
            return existing
        }
        guard !original.closed, let originalBody = original.body,
              var submission = try JSONSerialization.jsonObject(with: originalBody) as? [String: Any] else { return nil }
        var retryBody = originalBody
        if submission.removeValue(forKey: "replaces_expired_job_id") != nil {
            retryBody = try JSONSerialization.data(withJSONObject: submission, options: [.sortedKeys])
        }
        let result = HostedStoredJob(id: UUID(), scope: original.scope, target: original.target, kind: original.kind,
                                     replacesExpiredID: nil, retriesOutputRunawayOf: id, body: retryBody)
        try save(result, new: true, predecessor: id)
        try close(id, scope: scope)
        return result
    }

    private func first(scope: HostedJobScope, matching: (HostedStoredJob) -> Bool) throws -> HostedStoredJob? {
        for file in try files() {
            if let job = try read(at: file), job.scope == scope, matching(job) { return job }
        }
        return nil
    }

    private func files() throws -> [URL] {
        do {
            return try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
                .filter { $0.pathExtension == "json" }
        }
        catch where Self.isMissing(error) { return [] }
    }

    private func read(at file: URL) throws -> HostedStoredJob? {
        do { return try JSONDecoder().decode(HostedStoredJob.self, from: Data(contentsOf: file)) }
        catch where Self.isMissing(error) { return nil }
    }

    private static func isMissing(_ error: any Error) -> Bool {
        let failure = error as NSError
        return failure.domain == NSCocoaErrorDomain &&
            (failure.code == NSFileReadNoSuchFileError || failure.code == NSFileNoSuchFileError)
    }

    private func save(_ job: HostedStoredJob, new: Bool = false, predecessor: UUID? = nil,
                      generation: UInt64? = nil) throws {
        try HostedSummaryOutbox.write(job, at: root, new: new, generation: generation) { job in
            // Reads can race with synchronous privacy cleanup on a different executor. Never let
            // a late update or an expired job's replacement bring an erased payload back.
            if let prior = new ? predecessor : job.id,
               !FileManager.default.fileExists(atPath: path(prior).path) { throw HostedSummaryOutbox.Failure.erased }
            try ArchiveFiles.write(JSONEncoder().encode(job), to: path(job.id))
        }
    }

    private func path(_ id: UUID) -> URL { root.appendingPathComponent(id.uuidString.lowercased()).appendingPathExtension("json") }
}
