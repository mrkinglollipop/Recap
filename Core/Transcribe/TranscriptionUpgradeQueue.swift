import Foundation
import CryptoKit
import GRDB

/// SET1: what the upgrade pass is aiming for, so processing can hold a settled conversation's
/// extraction until its segments reach it. The app's queue sets it whenever it resolves a plan.
enum UpgradeAim: Equatable {
    /// No plan resolved since launch: hold, a run is on its way.
    case unknown
    /// Nothing to wait for (upgrade disabled or no plan).
    case none
    case engine(STTProvenance)
    case rules(base: STTProvenance, privateTarget: STTProvenance?)

    private static let lock = NSLock()
    private static var stored = UpgradeAim.unknown
    static var current: UpgradeAim {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
}

/// Apple commits first. A completed segment's replacement is built off to the side,
/// then the repository atomically swaps provenance, chunks and the processing outbox.
/// What a cloud engine checks before and after a paid send (COST1 audit). `send` (also
/// `gate()`) is the full check before audio leaves the phone. `keep` decides whether a reply
/// that has already been paid for is kept: only a forget of that audio drops it, never a
/// route, model or key change, so the queue never pays twice for the same chunk.
struct AudioGate: Sendable {
    let send: @Sendable () async -> Bool
    var keep: @Sendable () async -> Bool = { true }
    func callAsFunction() async -> Bool { await send() }
}

actor TranscriptionUpgradeQueue {
    struct Plan {
        let provenance: STTProvenance
        var routeIntervals = false
        var needsHeavyLease = false
        var maxChunkSeconds = 600
        var isReady: () -> Bool = { true }
        var unavailableReason = "Waiting for the transcription model. Open Settings to check its download."
        var status: (String) async -> Void = { _ in }
        let makeEngines: (AudioGate) async throws -> (() -> any STTEngine)
        var unload: () async -> Void = {}
        var fallback: (() async -> Plan?)? = nil
        /// CTX1: the rank of the engine the owner chose. Higher than `provenance.rank` when this plan
        /// stands in for it (Cloud chosen, but no key or network): its output still wants that engine.
        var wantedRank: Int? = nil
        /// CTX1: why the chosen engine is not the one running, for audio only it could improve.
        var routeReason: String? = nil
        /// LCL2: whether this plan's engine can be reached now. Only an automatic send of offline
        /// audio waits on it, so being offline never uses up its attempts.
        var reachable: () async -> Bool = { true }
        var wanted: Int { max(wantedRank ?? provenance.rank, provenance.rank) }
    }
    /// CTX1: one eligibility rule for the worker, Home progress and processing's hold. An explicit
    /// re-transcribe request always qualifies. Otherwise only a run below the engine it was written
    /// for (a fallback, or an earlier build's Apple draft) gets a pass; a finished run is never redone
    /// because the owner picked another engine later.
    static func needsPass(rank: Int, wants: Int?, requested: Bool, target: Int) -> Bool {
        if requested { return rank <= target }
        guard rank < target else { return false }
        return wants.map { $0 > rank } ?? (rank <= STTProvenance.apple.rank)
    }
    /// What Home shows for a segment the queue will work on: the target engine and, when the work
    /// cannot run now, a short reason (retry wait, model download, no key or network).
    struct PendingPass: Equatable {
        let rank: Int
        let engine: String
        var blocked: String? = nil
        /// Waiting for the chosen engine to become usable; the worker does nothing about it now.
        var routeBlocked = false
    }
    private let repository: TranscriptRepository
    private let plan: () async -> Plan?
    private let rulePlan: ((String) async -> Plan?)?
    private let mayRun: () async -> Bool
    private let accept: (TimedTranscript) -> Bool
    private let now: () -> Date
    /// SET1: with a settle rule, only segments of settled, visible conversations are upgraded.
    private let settle: ConversationRules.Settle?
    private let brief: ConversationRules.Brief?
    private var running = false
    private(set) var waitingReason: String?
    /// Segments of an owner-paid Improve (`enqueueOldConversations(oneShot:)`): one attempt per tap, and its failed
    /// request is removed by `finishOneShot`, so the failure never says it is retrying.
    private var oneShot: Set<Int64> = []
    init(repository: TranscriptRepository, mayRun: @escaping () async -> Bool = { true },
         now: @escaping () -> Date = Date.init, accept: @escaping (TimedTranscript) -> Bool = { _ in true },
         rulePlan: ((String) async -> Plan?)? = nil,
         settle: ConversationRules.Settle? = ConversationRules.Settle.automatic,
         brief: ConversationRules.Brief? = ConversationRules.Brief.automatic,
         plan: @escaping () async -> Plan?) {
        self.repository = repository; self.plan = plan; self.rulePlan = rulePlan; self.mayRun = mayRun; self.accept = accept; self.now = now
        self.settle = settle; self.brief = brief
    }
    /// Resolves the plan and publishes its aim for processing's hold.
    private func resolvePlan() async -> Plan? {
        let selected = await plan()
        if settle != nil {
            if let selected, let rulePlan {
                let local = await rulePlan("apple")
                UpgradeAim.current = .rules(base: selected.provenance, privateTarget: local?.provenance)
            } else { UpgradeAim.current = selected.map { .engine($0.provenance) } ?? .none }
        }
        return selected
    }
    /// SP2 seam. Selection is in segment IDs, never disposable transcript chunk IDs.
    /// nil requests all retained, completed conversations. The normal worker drains it.
    /// `oneShot`: an owner-paid Improve, finished with `finishOneShot` (one attempt, never a background retry).
    func enqueueOldConversations(segmentIDs: Set<Int64>? = nil, oneShot: Bool = false) throws {
        let ids = try repository.database.queue.read { try Int64.fetchAll($0, sql: "SELECT segment_id FROM transcription_progress WHERE sealed=1") }
        let chosen = ids.filter { segmentIDs?.contains($0) ?? true }
        if oneShot { self.oneShot.formUnion(chosen) } else { self.oneShot.subtract(chosen) }
        try repository.database.queue.write { db in
            for id in chosen {
                try TranscriptionRetry.reset(db, segment: id)
                try db.execute(sql: "INSERT INTO transcription_upgrade_request(segment_id,requested_at) VALUES(?,?) ON CONFLICT(segment_id) DO UPDATE SET requested_at=excluded.requested_at",
                    arguments: [id,Int64(now().timeIntervalSince1970 * 1000)])
            }
        }
    }
    /// An owner-paid transcript improvement is one attempt per tap. Failed requests are removed
    /// rather than becoming the background upgrade queue's next paid retry.
    func finishOneShot(segmentIDs: Set<Int64>) throws -> Bool {
        oneShot.subtract(segmentIDs)
        return try repository.database.queue.write { db in
            let placeholders = segmentIDs.map { _ in "?" }.joined(separator: ",")
            guard !placeholders.isEmpty else { return false }
            let arguments = StatementArguments(segmentIDs.sorted())
            let failed = try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM transcription_upgrade_request WHERE segment_id IN (\(placeholders)))", arguments: arguments) ?? false
            try db.execute(sql: "DELETE FROM transcription_upgrade_request WHERE segment_id IN (\(placeholders))", arguments: arguments)
            return failed
        }
    }
    func catchUp() async throws {
        guard !running else { return }
        running = true; waitingReason = nil
        defer {
            running = false
            NotificationCenter.default.post(name: TranscriptionCoordinator.didFinishRun, object: nil)
        }
        guard await mayRun(), let initial = await resolvePlan() else { return }
        let candidates = try await candidatesForCatchUp(for: initial.provenance)
        var lease: HeavyModelLease.Token?
        var lastPlan: Plan?
        var base = initial
        do {
            for row in candidates {
                try Task.checkCancellation()
                guard await mayRun() else { break }
                let (id, rank, wants) = (row.id, row.rank, row.wants)
                // CTX1: finished runs are skipped without resolving anything; the plan is resolved
                // again only for a segment that may run, so a setting change is still noticed.
                guard row.requested || Self.needsPass(rank: rank, wants: wants, requested: false, target: Self.highestRank) else { continue }
                if let fresh = await plan() { base = fresh } else { break }
                guard let selected = try await resolvedPlan(segment: id, base: base) else { continue }
                guard selected.isReady() else {
                    waitingReason = selected.unavailableReason
                    TranscriptionActivity.post(repository, segmentID: id, reason: waitingReason)
                    continue
                }
                // Keep the loaded on-device model and its lease for the next segment on the same engine, so a
                // catch-up pass loads (and on a Core ML cache miss, compiles) it once rather than once per segment.
                // Unload and release as before when the engine changes, the last attempt failed, or someone else
                // wants the lease (a heavy task waiting, or a draft that was refused it); the pass still unloads when it ends.
                var keepLoaded = lastPlan?.provenance == selected.provenance && selected.needsHeavyLease && lease != nil
                if keepLoaded {
                    let wanted = await HeavyModelLease.shared.isWanted
                    keepLoaded = !wanted
                }
                if !keepLoaded {
                    await lastPlan?.unload(); lastPlan = nil
                    if let held = lease { await HeavyModelLease.shared.release(held); lease = nil }
                }
                let requested = row.requested
                guard Self.needsPass(rank: rank, wants: wants, requested: requested, target: selected.provenance.rank) else { continue }
                let budget = try retryState(segment: id, provenance: selected.provenance)
                if budget.stopped {
                    try removeRequest(id)
                    waitingReason = TranscriptionRetry.stoppedMessage
                    continue
                }
                let wait = budget.wait(at: Int64(now().timeIntervalSince1970 * 1000))
                guard wait == 0 else {
                    let minutes = max(1, Int(ceil(Double(wait) / 60_000)))
                    waitingReason = "Transcription will retry in about \(minutes) min. Your draft is saved."
                    continue
                }
                let url = repository.audioURL(path: row.path)
                guard !repository.isOpen(url) else {
                    waitingReason = "Waiting for the recording to finish before improving its transcript."
                    continue
                }
                do {
                    try repository.rewriter.removeForgottenFrames(segmentID: id)
                    guard try !repository.hasPendingRewrite(segmentID: id) else { continue }
                } catch {
                    repository.rewriter.recordFailure(segmentID: id, error: error)
                    continue
                }
                lastPlan = selected
                if selected.needsHeavyLease, lease == nil {
                    TranscriptionActivity.post(repository, segmentID: id, reason: "Waiting for another on-device task to finish.")
                    lease = try await HeavyModelLease.shared.acquire()
                }
                // Recheck after waiting for another heavy model.
                guard await mayRun(), let current = try await resolvedPlan(segment: id), current.provenance == selected.provenance else { break }
                // LCL2: audio this iPhone wrote while Cloud could not be reached goes to Cloud once it
                // can, within OfflineCloudRetry's age, attempt and recap limits.
                guard let offlineRetry = try await offlineGate(id, requested: requested, plan: selected) else { continue }
                do {
                    TranscriptionActivity.post(repository, segmentID: id)
                    try await attemptReplacement(id: id, url: url, plan: selected, offlineRetry: offlineRetry)
                    try removeRequest(id)
                    try await offlineFinished(id, automatic: offlineRetry, plan: selected, error: nil)
                } catch is CancellationError {
                    if offlineRetry { await offlineCancelled(id) }
                    throw CancellationError()
                }
                catch {
                    if offlineRetry { try await offlineFinished(id, automatic: true, plan: selected, error: error) }
                    // Retry the entire segment locally, never stamp a cloud run on local output.
                    var fallbackNote: String?
                    if try !hasCheckpoint(segment: id, engine: selected.provenance.checkpointKey),
                       let fallback = await selected.fallback?(),
                       rank < fallback.provenance.rank || (requested && rank <= fallback.provenance.rank) {
                        if fallback.isReady() {
                            await selected.status("Cloud failed. Using this iPhone.")
                            if fallback.needsHeavyLease, lease == nil { lease = try await HeavyModelLease.shared.acquire() }
                            do {
                                try await attemptReplacement(id: id, url: url, plan: fallback, selection: selected.provenance)
                                await fallback.unload()
                                try removeRequest(id)
                                continue
                            } catch is CancellationError {
                                await fallback.unload()
                                // UPG1: only a real stop (task cancelled, app backgrounded, setting changed)
                                // ends the pass. A model that declined to start (paused download) is a
                                // fallback failure for this segment, not a reason to stop every upgrade.
                                if Task.isCancelled { throw CancellationError() }
                                guard await mayRun(), let current = try await resolvedPlan(segment: id),
                                      current.provenance == selected.provenance || current.provenance == fallback.provenance else { throw CancellationError() }
                                fallbackNote = "The on-iPhone model could not start."
                            } catch {
                                await fallback.unload()
                                fallbackNote = "The on-iPhone model also failed."
                            }
                        } else {
                            fallbackNote = fallback.unavailableReason
                        }
                    }
                    let retry = try retryState(segment: id, provenance: selected.provenance)
                    if retry.stopped { try removeRequest(id) }
                    let cannotFinish = "Transcription could not finish. " + (fallbackNote.map { $0 + " " } ?? "")
                    // An owner-paid Improve is one attempt: `finishOneShot` removes its request, so nothing retries it.
                    waitingReason = retry.stopped ? TranscriptionRetry.stoppedMessage
                        : oneShot.contains(id) ? cannotFinish + "Your draft is saved."
                        : cannotFinish + "Your draft is saved; retrying in about \(retry.delay / 60_000) min."
                    await selected.status(waitingReason!)
                    // A segment failure retains its complete Apple draft and never stops siblings.
                    NotificationCenter.default.post(name: TranscriptionCoordinator.didCommitSegment, object: nil)
                    // A failed engine is not reused: the next segment loads it fresh, as before.
                    await lastPlan?.unload(); lastPlan = nil
                }
            }
            await lastPlan?.unload()
            if let lease { await HeavyModelLease.shared.release(lease) }
        } catch {
            await lastPlan?.unload()
            if let lease { await HeavyModelLease.shared.release(lease) }
            throw error
        }
    }
    /// The same candidates and effective plans used by catchUp, including retry-backoff work.
    /// Progress consumes this set rather than inventing a second queue from the global rank.
    func pendingTargets() async throws -> [Int64: Int] {
        try await pendingWork().filter { !$0.value.routeBlocked }.mapValues(\.rank)
    }
    /// The highest rank any engine has (Cloud and rule routing); nothing above it can be wanted.
    static let highestRank = 30
    /// CTX1: resolves the plan once (never once per segment: each resolution hops to the main
    /// actor and reads the key), then applies the worker's own rule to every candidate. Work that
    /// waits for a retry, a model or the chosen engine carries its reason instead of a percentage.
    func pendingWork() async throws -> [Int64: PendingPass] {
        guard let base = await resolvePlan() else { return [:] }
        let repository = repository, settle = settle, stamp = nowMilliseconds(), rules = rulePlan != nil
        let (rows, policies, offline) = try await repository.database.queue.read { db in
            let endings = try OfflineCloudRetry.endings(db, now: stamp) {
                FileManager.default.fileExists(atPath: repository.audioURL(path: $0).path)
            }
            // Every ending (expired or edited) lowers the wanted rank when the sweep commits it (`lowerWanted`).
            let ended = Set(endings.map(\.segment))
            let rows = try Self.candidates(db, repository: repository, provenance: base.provenance,
                                           settle: settle, stamp: stamp, endedOffline: ended)
            let policies = try rows.map { try Self.segmentPlan(db, id: $0.id, base: base.provenance, rules: rules) }
            // Report the sweep's result without committing it. A recap deferral is no work now.
            var offline: [Int64: String?] = [:]
            for id in try OfflineCloudRetry.waitingSegments(db).subtracting(endings.map(\.segment)) {
                offline.updateValue(try OfflineCloudRetry.recapDeferral(db, segment: id), forKey: id)
            }
            return (rows, policies, offline)
        }
        var privateLocal: Plan??
        let ready = base.isReady()
        var reachable = true
        if !offline.isEmpty { reachable = await base.reachable() }
        var work: [Int64: PendingPass] = [:]
        for (row, policy) in zip(rows, policies) {
            let (id, rank, wants, requested) = (row.id, row.rank, row.wants, row.requested)
            let target: Plan?
            switch policy {
            case .selected: target = base
            case .privateLocal:
                if privateLocal == nil { privateLocal = .some(await rulePlan?("apple") ?? (Self.localTarget(base.provenance) != nil ? base : nil)) }
                target = privateLocal!
            case .intervals(let provenance): target = Plan(provenance: provenance, makeEngines: { _ in throw TranscriptionError.unavailable })
            }
            guard let target else { continue }
            if Self.needsPass(rank: rank, wants: wants, requested: requested, target: target.provenance.rank) {
                var pass = PendingPass(rank: target.provenance.rank, engine: target.provenance.checkpointKey)
                if !requested, let deferral = offline[id] {
                    if deferral != nil { continue }
                    if !reachable { pass.blocked = TranscriberRoute.offlineReason; work[id] = pass; continue }
                }
                if case .selected = policy, !ready { pass.blocked = target.unavailableReason }
                else {
                    let retry = try await repository.database.queue.read {
                        try Self.retryState($0, segment: id, provenance: target.provenance)
                    }
                    if retry.stopped {
                        pass.blocked = TranscriptionRetry.stoppedMessage
                        pass.routeBlocked = true
                    } else {
                        let wait = retry.wait(at: Int64(now().timeIntervalSince1970 * 1000))
                        if wait > 0 {
                            let minutes = max(1, Int(ceil(Double(wait) / 60_000)))
                            pass.blocked = (target.provenance.engine == "openrouter-stt" ? "Cloud failed. Using this iPhone" : "Transcription failed")
                                + ". Retrying in about \(minutes) min."
                        }
                    }
                }
                work[id] = pass
            } else if case .selected = policy, let reason = target.routeReason, target.wanted > target.provenance.rank,
                      Self.needsPass(rank: rank, wants: wants, requested: false, target: target.wanted) {
                work[id] = PendingPass(rank: target.wanted, engine: "", blocked: reason, routeBlocked: true)
            }
        }
        return work
    }
    /// Work the worker will do, now or after a retry wait. Waiting for a key or network is not.
    func hasPendingWork() async throws -> Bool { try await pendingWork().contains { !$0.value.routeBlocked } }
    private func retryState(segment: Int64, provenance: STTProvenance) throws -> TranscriptionRetry.State {
        try repository.database.queue.read { try Self.retryState($0, segment: segment, provenance: provenance) }
    }
    /// One retry clock for the worker and the recovery gate, including pre-COST1 failures.
    private static func retryState(_ db: Database, segment: Int64, provenance: STTProvenance) throws -> TranscriptionRetry.State {
        if let saved = try TranscriptionRetry.read(db, segment: segment, engine: provenance.checkpointKey) { return saved }
        if try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM setting WHERE key=?)", arguments: ["cost1.transcription.reset." + String(segment)]) == true { return .init() }
        let row = try Row.fetchOne(db, sql: """
            SELECT count(*) AS count,MAX(f.finished_at) AS last FROM transcript_run f JOIN stt_engine e ON e.id=f.engine_id
            WHERE f.segment_id=? AND f.state='failed' AND e.engine=? AND e.model=? AND e.version=?
            """, arguments: [segment,provenance.engine,provenance.model,provenance.version])!
        let count: Int = row["count"], last: Int64? = row["last"]
        return .init(attempts: count, lastAt: last ?? 0, failures: count)
    }
    private func hasCheckpoint(segment: Int64, engine: String) throws -> Bool {
        try repository.database.queue.read {
            try Bool.fetchOne($0, sql: "SELECT EXISTS(SELECT 1 FROM transcription_checkpoint WHERE segment_id=? AND engine=?)", arguments: [segment, engine])!
        }
    }
    private func attemptReplacement(id: Int64, url: URL, plan: Plan, selection: STTProvenance? = nil, offlineRetry: Bool = false) async throws {
        var state = try retryState(segment: id, provenance: plan.provenance)
        guard !state.stopped else { throw TranscriptionError.unavailable }
        let previous = state
        state.attempts += 1; state.lastAt = Int64(now().timeIntervalSince1970 * 1000)
        let startedState = state
        try await repository.database.queue.write { try TranscriptionRetry.write($0, segment: id, engine: plan.provenance.checkpointKey, state: startedState) }
        do {
            try await TranscriptionRetry.$isRetry.withValue(previous.attempts > 0) {
                try await replace(id: id, url: url, plan: plan, selection: selection, offlineRetry: offlineRetry)
            }
        } catch is CancellationError {
            // Expiration/model switches preserve progress and do not consume a failure retry.
            try await repository.database.queue.write { db in
                var saved = try TranscriptionRetry.read(db, segment: id, engine: plan.provenance.checkpointKey) ?? startedState
                saved.attempts = previous.attempts; saved.lastAt = previous.lastAt
                try TranscriptionRetry.write(db, segment: id, engine: plan.provenance.checkpointKey, state: saved)
            }
            throw CancellationError()
        } catch {
            let failureAt = Int64(now().timeIntervalSince1970 * 1000)
            // A refused result drops its checkpoint, so its retry re-buys the whole segment.
            let refused = (error as? TranscriptRepository.ReplacementError).map { $0 != .engineFailure } ?? false
            try await repository.database.queue.write { db in
                var saved = try TranscriptionRetry.read(db, segment: id, engine: plan.provenance.checkpointKey) ?? startedState
                saved.lastAt = failureAt
                saved.failures = (saved.failures ?? previous.attempts) + 1
                if refused { saved.refusals = (saved.refusals ?? 0) + 1 }
                try TranscriptionRetry.write(db, segment: id, engine: plan.provenance.checkpointKey, state: saved)
            }
            throw error
        }
    }
    private func checkpointSafety(segment: Int64, engine: String, unsafe: Bool) throws {
        try repository.database.queue.write { db in
            var saved = try TranscriptionRetry.read(db, segment: segment, engine: engine) ?? .init()
            saved.unsafe = unsafe
            try TranscriptionRetry.write(db, segment: segment, engine: engine, state: saved)
        }
    }
    private enum SegmentPlan {
        case selected, privateLocal, intervals(STTProvenance)
    }
    /// Shared by the worker and the synchronous settlement hold. Segment policy deliberately
    /// includes private overlaps in other conversations sharing this capture file.
    private static func segmentPlan(_ db: Database, id: Int64, base: STTProvenance, rules: Bool) throws -> SegmentPlan {
        let policy = try RuleProcessingIntervals.segment(db, id: id)
        if policy.isKeptPrivate { return .privateLocal }
        guard policy.transcriber != nil, rules else { return .selected }
        let rows = try Row.fetchAll(db, sql: """
            SELECT rp.* FROM rule_processing_interval rp JOIN segment s ON s.id=?
            WHERE rp.start_time<=CAST(round(COALESCE(s.end_time,s.start_time)*1000) AS INTEGER)
              AND (rp.end_time IS NULL OR rp.end_time>CAST(round(s.start_time*1000) AS INTEGER)) ORDER BY rp.id
            """, arguments: [id])
        let signature = rows.map { String(describing: $0) }.joined(separator: "|") + String(describing: Optional(base))
        let version = SHA256.hash(data: Data(signature.utf8)).map { String(format: "%02x", $0) }.joined()
        return .intervals(.init(engine: "recording-rules", model: "interval-routing", quantization: "mixed", version: version, rank: 30))
    }
    private static func localTarget(_ base: STTProvenance) -> STTProvenance? {
        base.engine == "apple-speech" || base.engine == "parakeet" ? base : nil
    }
    private func resolvedPlan(segment id: Int64, base known: Plan? = nil) async throws -> Plan? {
        let resolved: Plan?
        if let known { resolved = known } else { resolved = await plan() }
        guard let base = resolved else { return nil }
        let rules = rulePlan != nil
        let selection = try await repository.database.queue.read { try Self.segmentPlan($0, id: id, base: base.provenance, rules: rules) }
        switch selection {
        case .selected: return base
        case .privateLocal:
            if let local = await rulePlan?("apple") { return local }
            return Self.localTarget(base.provenance) != nil ? base : nil
        case .intervals(let provenance):
            return Plan(provenance: provenance, routeIntervals: true, maxChunkSeconds: 30,
                        makeEngines: { _ in throw TranscriptionError.unavailable }, reachable: base.reachable)
        }
    }
    private func frameChoice(_ frame: DecodedAudioFrame) throws -> String? {
        try repository.database.queue.read { db in
            try RuleProcessingIntervals.policy(db, start: Int64(clamping: frame.wallMilliseconds), end: Int64(clamping: frame.wallMilliseconds + 19)).transcriber
        }
    }
    /// Cut at the 20 ms audio-frame boundary so one segment can honor successive transcriber stretches.
    private func transcribeRouted(_ batch: [DecodedAudioFrame], id: Int64, rootPlan: Plan,
                                  forgotten: TranscriptRepository.ForgetSnapshot, forceCloudSend: Bool,
                                  checkedNoSpeech: (Int64, Int64, String) throws -> Void,
                                  willTranscribe: () throws -> Void,
                                  checkpoint: ([TimedTranscript], [DecodedAudioFrame]) throws -> Void) async throws -> [TimedTranscript] {
        var groups: [(String?, [DecodedAudioFrame])] = []
        for frame in batch {
            let choice = try frameChoice(frame)
            if groups.last?.0 == choice, !groups.isEmpty { groups[groups.count - 1].1.append(frame) }
            else { groups.append((choice,[frame])) }
        }
        var result: [TimedTranscript] = []
        for (choice, frames) in groups {
            guard let current = try await resolvedPlan(segment: id), current.provenance == rootPlan.provenance else { throw CancellationError() }
            let child: Plan?
            if let choice { child = await rulePlan?(choice) } else { child = await plan() }
            guard let child, child.isReady() else { throw TranscriptionError.unavailable }
            var lease: HeavyModelLease.Token?
            if child.needsHeavyLease { lease = try await HeavyModelLease.shared.acquire() }
            do {
                let repository = repository
                let make = try await child.makeEngines(AudioGate(send: {
                    guard (try? repository.forgetSnapshot(segmentID: id).revision) == forgotten.revision,
                          let active = try? await self.resolvedPlan(segment: id) else { return false }
                    return active.provenance == rootPlan.provenance
                }, keep: { (try? repository.forgetSnapshot(segmentID: id).revision) == forgotten.revision }))
                result += try await SegmentBatcher.transcribe(frames, makeEngine: make, forgotten: forgotten.ranges, forceCloudSend: forceCloudSend, checkedNoSpeech: checkedNoSpeech,
                    willTranscribe: willTranscribe, checkpoint: checkpoint)
                await child.unload()
                if let lease { await HeavyModelLease.shared.release(lease) }
            } catch {
                await child.unload()
                if let lease { await HeavyModelLease.shared.release(lease) }
                throw error
            }
        }
        return result
    }
    /// UPG1: batch boundaries can put one engine line's end a few milliseconds past the next line's
    /// start (wall clocks that drift or step back). Trim the later line, or fold it into the earlier
    /// one when it ends inside it, instead of refusing the whole segment as overlapping.
    static func nonOverlapping(_ pieces: [TimedTranscript]) -> [TimedTranscript] {
        var result: [TimedTranscript] = []
        for piece in pieces.sorted(by: { ($0.startUnixMilliseconds, $0.endUnixMilliseconds) < ($1.startUnixMilliseconds, $1.endUnixMilliseconds) }) {
            guard let last = result.last, piece.startUnixMilliseconds < last.endUnixMilliseconds else { result.append(piece); continue }
            if piece.endUnixMilliseconds > last.endUnixMilliseconds {
                result.append(TimedTranscript(startUnixMilliseconds: last.endUnixMilliseconds, endUnixMilliseconds: piece.endUnixMilliseconds,
                    text: piece.text, engine: piece.engine, isFinal: piece.isFinal,
                    words: piece.words?.filter { $0.startUnixMilliseconds >= last.endUnixMilliseconds },
                    providerSpeakerHints: piece.providerSpeakerHints))
            } else {
                result[result.count - 1] = TimedTranscript(startUnixMilliseconds: last.startUnixMilliseconds, endUnixMilliseconds: last.endUnixMilliseconds,
                    text: [last.text, piece.text].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.joined(separator: " "),
                    engine: last.engine, isFinal: last.isFinal && piece.isFinal, words: nil,
                    providerSpeakerHints: last.providerSpeakerHints.map { $0 + (piece.providerSpeakerHints ?? []) } ?? piece.providerSpeakerHints)
            }
        }
        return result
    }
    private func nowMilliseconds() -> Int64 { Int64((now().timeIntervalSince1970 * 1000).rounded()) }
    private func isOfflineWaiting(_ id: Int64) throws -> Bool {
        try repository.database.queue.read { try OfflineCloudRetry.state($0, segment: id) == .waiting }
    }
    /// LCL2: nil leaves the segment for a later pass (no network, its recap, or its retry ended);
    /// true is an automatic send of offline audio, counted before it starts; false is any other pass.
    private func offlineGate(_ id: Int64, requested: Bool, plan: Plan) async throws -> Bool? {
        guard !requested, try isOfflineWaiting(id) else { return false }
        guard await plan.reachable() else {
            waitingReason = "Waiting for network."
            return nil
        }
        let stamp = nowMilliseconds()
        let attempt = try await repository.database.queue.write { try OfflineCloudRetry.begin($0, segment: id, now: stamp) }
        return attempt == nil ? nil : true
    }
    /// After a pass of a segment that may have offline audio waiting. The owner's own Cloud Improve
    /// ends its automatic retry too; an automatic send's success was recorded in the swap itself.
    private func offlineFinished(_ id: Int64, automatic: Bool, plan: Plan, error: Error?) async throws {
        let stamp = nowMilliseconds()
        if let error {
            try await repository.database.queue.write { try OfflineCloudRetry.failed($0, segment: id, error: error, now: stamp) }
        } else if !automatic, plan.provenance.rank >= TranscriberRoute.cloudRank, try isOfflineWaiting(id) {
            try await repository.database.queue.write { try OfflineCloudRetry.replaced($0, segment: id, now: stamp) }
        }
    }
    private func offlineCancelled(_ id: Int64) async {
        let stamp = nowMilliseconds()
        try? await repository.database.queue.write { try OfflineCloudRetry.cancelled($0, segment: id, now: stamp) }
    }
    private func removeRequest(_ id: Int64) throws {
        try repository.database.queue.write { try $0.execute(sql: "DELETE FROM transcription_upgrade_request WHERE segment_id=?", arguments: [id]) }
    }
    private struct Candidate: Sendable {
        let id: Int64
        let path: String
        let importID: Int64?
        let rank: Int
        let wants: Int?
        let requested: Bool
    }

    private func candidatesForCatchUp(for provenance: STTProvenance) async throws -> [Candidate] {
        let repository = repository, stamp = nowMilliseconds(), settle = settle, brief = brief
        return try await repository.database.queue.write { db in
            // End offline retries before reading the wanted rank. Only the worker changes state.
            try OfflineCloudRetry.sweep(db, now: stamp) { FileManager.default.fileExists(atPath: repository.audioURL(path: $0).path) }
            return try Self.candidates(db, repository: repository, provenance: provenance, settle: settle, stamp: stamp) { settled in
                guard let brief else { return }
                // The worker may run before the builder. Apply the same pre-filter before handing audio to an upgrade.
                for id in settled { _ = try ConversationOperations.prefilter(db, conversation: id, brief: brief, now: stamp) }
                try ConversationOperations.applyAmbient(db)
            }
        }
    }

    private static func candidates(_ db: Database, repository: TranscriptRepository, provenance: STTProvenance,
                                   settle: ConversationRules.Settle?, stamp: Int64, endedOffline: Set<Int64> = [],
                                   prepareSettled: ((Set<Int64>) throws -> Void)? = nil) throws -> [Candidate] {
        let rows = try Row.fetchAll(db, sql: """
            SELECT s.id,s.audio_path,s.import_id,COALESCE(e.rank,0) AS rank,r.wants_rank AS wants,
                   EXISTS(SELECT 1 FROM transcription_upgrade_request u WHERE u.segment_id=s.id) AS requested
            FROM segment s JOIN transcription_progress p ON p.segment_id=s.id
            LEFT JOIN transcript_run r ON r.segment_id=s.id AND r.state='current'
            LEFT JOIN stt_engine e ON e.id=r.engine_id
            WHERE p.sealed=1 AND s.audio_path IS NOT NULL AND NOT EXISTS(
                SELECT 1 FROM outside_import i WHERE i.id=s.import_id AND i.local_only=1)
            ORDER BY s.id
            """).compactMap { row -> Candidate? in
                let id: Int64 = row["id"], rank: Int = row["rank"], requested: Bool = row["requested"]
                var wants: Int? = row["wants"]
                if endedOffline.contains(id), let wanted = wants, wanted > rank { wants = rank }
                guard requested || needsPass(rank: rank, wants: wants, requested: false, target: highestRank) else { return nil }
                return Candidate(id: id, path: row["audio_path"], importID: row["import_id"], rank: rank, wants: wants, requested: requested)
            }
        guard let settle else { return rows }
        // SET1: automatic pendant upgrades wait for settled, visible words. Explicit requests and imports are unchanged.
        let limit = try repository.coverage(in: db) ?? stamp
        var settled: Set<Int64>?
        return try rows.filter { row in
            guard row.rank < provenance.rank, !row.requested, row.importID == nil else { return true }
            if settled == nil {
                let ids = Set(try ConversationRules.settledChains(db, limit: limit, settle: settle).flatMap(\.ids))
                try prepareSettled?(ids)
                settled = ids
            }
            return try holdsVisibleWords(db, segment: row.id, settled: settled!)
        }
    }
    /// True when the segment has words inside a visible pendant conversation that is closed or
    /// in `settled` (open and settled, waiting for this upgrade).
    private static func holdsVisibleWords(_ db: Database, segment: Int64, settled: Set<Int64>) throws -> Bool {
        try Row.fetchAll(db, sql: """
            SELECT DISTINCT c.id,c.state FROM transcript_chunk t JOIN conversation c
              ON c.import_id IS NULL AND c.state!='merged' AND c.ambient=0
             AND c.start_time<=CAST(round(t.start_time*1000) AS INTEGER) AND CAST(round(t.start_time*1000) AS INTEGER)<=c.end_time
            WHERE t.segment_id=?
            """, arguments: [segment]).contains { ($0["state"] as String) == "closed" || settled.contains($0["id"]) }
    }
    /// SET1's hold: true while a pendant segment holding words in [start, end] is still short of
    /// the upgrade's engine, including while failed attempts wait for retry. `.unknown` holds;
    /// `.none` never does. Age and temporary model unavailability never release the hold.
    static func pending(_ db: Database, start: Int64, end: Int64, aim: UpgradeAim) throws -> Bool {
        switch aim {
        case .unknown: return true
        case .none: return false
        case .engine(let base):
            return try pending(db, start: start, end: end, base: base, privateTarget: localTarget(base), rules: false)
        case .rules(let base, let privateTarget):
            return try pending(db, start: start, end: end, base: base, privateTarget: privateTarget ?? localTarget(base), rules: true)
        }
    }
    private static func pending(_ db: Database, start: Int64, end: Int64, base: STTProvenance,
                                privateTarget: STTProvenance?, rules: Bool) throws -> Bool {
        try unfinished(db, start: start, end: end, base: base, privateTarget: privateTarget, rules: rules)
            .contains { !$0.retry.releasesHold }
    }

    struct UnfinishedUpgrade {
        let segmentID: Int64
        let start: Int64
        let end: Int64
        let retry: TranscriptionRetry.State
        let target: STTProvenance
    }
    /// Same effective target and membership as pending(), including released failures.
    static func unfinished(_ db: Database, start: Int64, end: Int64, aim: UpgradeAim) throws -> [UnfinishedUpgrade] {
        switch aim {
        case .none, .unknown: return []
        case .engine(let base):
            return try unfinished(db, start: start, end: end, base: base, privateTarget: localTarget(base), rules: false)
        case .rules(let base, let privateTarget):
            return try unfinished(db, start: start, end: end, base: base, privateTarget: privateTarget ?? localTarget(base), rules: true)
        }
    }

    /// Reads upgrade state once for a Home snapshot instead of repeating the transcript scan and
    /// segment policy reads for every card. Conversation ranges do not overlap, but clipping here
    /// keeps this safe for repaired or legacy rows that touch a segment boundary.
    static func unfinished(_ db: Database, conversations: [(id: Int64, start: Int64, end: Int64)], aim: UpgradeAim) throws -> [Int64: [UnfinishedUpgrade]] {
        guard let first = conversations.map(\.start).min(), let last = conversations.map(\.end).max() else { return [:] }
        let upgrades = try unfinished(db, start: first, end: last, aim: aim)
        var result: [Int64: [UnfinishedUpgrade]] = [:]
        for conversation in conversations {
            let matches = upgrades.compactMap { upgrade -> UnfinishedUpgrade? in
                guard upgrade.start < conversation.end, upgrade.end > conversation.start else { return nil }
                return UnfinishedUpgrade(segmentID: upgrade.segmentID, start: max(upgrade.start, conversation.start),
                    end: min(upgrade.end, conversation.end), retry: upgrade.retry, target: upgrade.target)
            }
            if !matches.isEmpty { result[conversation.id] = matches }
        }
        return result
    }
    private static func unfinished(_ db: Database, start: Int64, end: Int64, base: STTProvenance,
                                   privateTarget: STTProvenance?, rules: Bool) throws -> [UnfinishedUpgrade] {
        let upper = try ConversationTranscript.pendantEndExclusive(db, start: start, end: end)
        let rows = try Row.fetchAll(db, sql: """
            SELECT s.id,s.start_time,s.end_time,COALESCE(e.rank,0) AS rank,r.wants_rank AS wants FROM segment s
            JOIN transcription_progress p ON p.segment_id=s.id AND p.sealed=1
            LEFT JOIN transcript_run r ON r.segment_id=s.id AND r.state='current'
            LEFT JOIN stt_engine e ON e.id=r.engine_id
            WHERE s.import_id IS NULL AND s.audio_path IS NOT NULL
              AND s.id IN (SELECT t.segment_id FROM transcript_chunk t
                           WHERE t.start_time >= (? - 1)/1000.0 AND t.start_time < (? + 1)/1000.0
                             AND CAST(round(t.start_time*1000) AS INTEGER)>=?
                             AND CAST(round(t.start_time*1000) AS INTEGER)<?)
            ORDER BY s.start_time,s.id
            """, arguments: [start, upper, start, upper])
        return try rows.compactMap { row in
            let target: STTProvenance?
            switch try segmentPlan(db, id: row["id"], base: base, rules: rules) {
            case .selected: target = base
            case .privateLocal: target = privateTarget
            case .intervals(let provenance): target = provenance
            }
            guard let target, needsPass(rank: row["rank"], wants: row["wants"], requested: false, target: target.rank) else { return nil }
            // LCL2: offline audio whose send waits for a recap does not hold its conversations open.
            guard try !OfflineCloudRetry.heldBack(db, segment: row["id"]) else { return nil }
            let lo: Double = row["start_time"], hi: Double? = row["end_time"]
            return UnfinishedUpgrade(segmentID: row["id"], start: max(start, Int64((lo * 1000).rounded())),
                end: min(end, hi.map { Int64(($0 * 1000).rounded()) } ?? end),
                retry: try TranscriptionRetry.read(db, segment: row["id"], engine: target.checkpointKey) ?? .init(), target: target)
        }
    }

    /// Only replacement refreshes wait; a new draft recap may apply during retry backoff.
    /// No upgrade target, no due retry and no building run means no new hold.
    static let recoveryHoldDuration: Int64 = 5 * 60 * 1_000
    struct RecoveryActivity { let active: Bool; let progressAt: Int64? }
    static func recoveryActivity(_ db: Database, conversation: Int64, now: Int64, aim: UpgradeAim) throws -> RecoveryActivity {
        guard let row = try Row.fetchOne(db, sql: "SELECT start_time,end_time,import_id FROM conversation WHERE id=? AND state!='merged'", arguments: [conversation]),
              (row["import_id"] as Int64?) == nil else { return RecoveryActivity(active: false, progressAt: nil) }
        let start: Int64 = row["start_time"], end: Int64 = row["end_time"]
        let upper = try ConversationTranscript.pendantEndExclusive(db, start: start, end: end)
        let progress = try Int64.fetchOne(db, sql: """
            SELECT MAX(r.started_at) FROM transcript_run r JOIN transcript_chunk t ON t.segment_id=r.segment_id
              JOIN segment s ON s.id=t.segment_id WHERE r.state='building' AND s.import_id IS NULL
              AND CAST(round(t.start_time*1000) AS INTEGER)>=? AND CAST(round(t.start_time*1000) AS INTEGER)<?
            """, arguments: [start,upper])
        // A building row can survive a process kill. Only recent durable progress represents a
        // live pass; stale rows must fall through so a due retry still receives its own hold.
        if let progress, progress > now - recoveryHoldDuration {
            return RecoveryActivity(active: true, progressAt: progress)
        }
        let retryDue = try unfinished(db, start: start, end: end, aim: aim).contains { upgrade in
            let retry = try retryState(db, segment: upgrade.segmentID, provenance: upgrade.target)
            return retry.attempts > 0 && !retry.stopped && retry.wait(at: now) == 0
        }
        return RecoveryActivity(active: retryDue, progressAt: nil)
    }
    static func recoveryActive(_ db: Database, conversation: Int64, now: Int64, aim: UpgradeAim) throws -> Bool {
        try recoveryActivity(db, conversation: conversation, now: now, aim: aim).active
    }

    private func replace(id: Int64, url: URL, plan: Plan, selection: STTProvenance? = nil, offlineRetry: Bool = false) async throws {
        repository.rewriter.beginRead(url)
        defer { repository.rewriter.endRead(url); repository.rewriter.schedule(segmentID: id) }
        let snapshot = try repository.beginReplacement(segment: id, provenance: plan.provenance, now: Int64((now().timeIntervalSince1970 * 1000).rounded()))
        let forceCloudSend = try await repository.database.queue.read {
            try Bool.fetchOne($0, sql: "SELECT EXISTS(SELECT 1 FROM transcription_upgrade_request WHERE segment_id=?)", arguments: [id])!
        }
        let start = now()
        // Connectivity can route the original cloud choice to this same local plan
        // while the failed request is returning. An unrelated model/engine still cancels.
        var pieces: [TimedTranscript] = [], rejected: [Range<UInt64>] = []
        var frames = snapshot.frameCount, through = snapshot.start
        var batcher: SegmentBatcher?
        var checkpointFailed = false
        do {
            let repository = repository
            let make: (() -> any STTEngine)? = plan.routeIntervals ? nil : try await plan.makeEngines(AudioGate(send: {
                guard (try? repository.forgetSnapshot(segmentID: id).revision) == snapshot.forgotten.revision else { return false }
                guard let current = try? await self.resolvedPlan(segment: id) else { return false }
                return current.provenance == plan.provenance
            }, keep: { (try? repository.forgetSnapshot(segmentID: id).revision) == snapshot.forgotten.revision }))
            let identity = try TranscriptionCheckpoint.identity(snapshot: snapshot, provenance: plan.provenance, url: url, chunkSeconds: plan.maxChunkSeconds)
            let engineKey = plan.provenance.checkpointKey
            var checkpoint = try repository.replacementCheckpoint(segment: id, identity: identity, engine: engineKey) ?? TranscriptionCheckpoint(through: snapshot.start)
            pieces = checkpoint.pieces; rejected = checkpoint.rejected
            through = max(through, checkpoint.through)
            let reader = try SegmentBatcher(url: url, cursor: checkpoint.frames, maxChunkSeconds: plan.maxChunkSeconds)
            batcher = reader
            let resumeFrames = checkpoint.frames, resumeThrough = checkpoint.through
            while let readBatch = try reader.nextBatch() {
                // Packet-loss concealment shares a physical cursor with the preceding packet.
                // A rule/forget boundary can checkpoint inside that group; don't replay its
                // already-transcribed prefix when the reader reopens the containing group.
                let batch = readBatch.filter { $0.consumedFrames > resumeFrames || Int64(clamping: $0.wallMilliseconds) >= resumeThrough }
                guard !batch.isEmpty else { continue }
                TranscriptionActivity.post(repository, segmentID: id, at: batch.first.map { Int64(clamping: $0.wallMilliseconds) })
                try Task.checkCancellation()
                guard await mayRun(), let current = try await self.resolvedPlan(segment: id), (current.provenance == (selection ?? plan.provenance) || (selection != nil && current.provenance == plan.provenance)) else { throw CancellationError() }
                guard try repository.forgetSnapshot(segmentID: id).revision == snapshot.forgotten.revision else { throw CancellationError() }
                let checked: (Int64, Int64, String) throws -> Void = { start, end, reason in
                    try repository.database.queue.write { try TranscriptRepository.recordNoSpeech($0, segment: id, start: start, end: end, reason: reason) }
                }
                // Checkpoint every completed provider span, including rule/forget splits inside
                // one reader batch. A later span failing must not replay earlier paid audio.
                func save(_ result: [TimedTranscript], _ completed: [DecodedAudioFrame]) throws {
                    for piece in result {
                        if accept(piece) { pieces.append(piece) }
                        else { rejected.append(piece.startUnixMilliseconds..<piece.endUnixMilliseconds) }
                    }
                    frames = max(frames, completed.last!.consumedFrames)
                    through = max(through, Int64(clamping: completed.last!.wallMilliseconds + 20))
                    checkpoint = TranscriptionCheckpoint(frames: completed.last!.consumedFrames, through: through, pieces: pieces, rejected: rejected)
                    do {
                        try repository.checkpointReplacement(checkpoint, snapshot: snapshot, identity: identity, engine: engineKey,
                            progressAt: Int64((now().timeIntervalSince1970 * 1000).rounded()))
                        try checkpointSafety(segment: id, engine: engineKey, unsafe: false)
                    } catch {
                        checkpointFailed = true
                        throw error
                    }
                }
                let willSend = { try self.checkpointSafety(segment: id, engine: engineKey, unsafe: true) }
                if plan.routeIntervals {
                    _ = try await transcribeRouted(batch, id: id, rootPlan: plan, forgotten: snapshot.forgotten,
                        forceCloudSend: forceCloudSend, checkedNoSpeech: checked, willTranscribe: willSend, checkpoint: save)
                } else {
                    _ = try await SegmentBatcher.transcribe(batch, makeEngine: make!, forgotten: snapshot.forgotten.ranges,
                        forceCloudSend: forceCloudSend, checkedNoSpeech: checked, willTranscribe: willSend, checkpoint: save)
                }
                // Forgotten/skipped tails are consumed too, after every audible span is durable.
                try save([], batch)
            }
            try Task.checkCancellation()
            guard await mayRun(), let current = try await self.resolvedPlan(segment: id), (current.provenance == (selection ?? plan.provenance) || (selection != nil && current.provenance == plan.provenance)) else { throw CancellationError() }
            // UPG1: every frame from the segment start to `through` went to the engine, so a draft
            // line there without a new line is audio the engine heard and judged empty.
            try repository.swapReplacement(snapshot, accepted: Self.nonOverlapping(pieces), rejected: rejected, frameCount: frames,
                consumedFileSize: reader.snapshotFileSize, consumedThrough: through,
                computeSeconds: now().timeIntervalSince(start), skipReason: reader.skipReason,
                covered: through > snapshot.start ? snapshot.start..<through : nil,
                wantedRank: max(selection?.rank ?? 0, plan.wanted), offlineRetry: offlineRetry,
                now: Int64((now().timeIntervalSince1970 * 1000).rounded()))
            try repository.clearReplacementCheckpoint(segment: id)
            NotificationCenter.default.post(name: TranscriptionCoordinator.didCommitSegment, object: nil)
        } catch is CancellationError {
            // A cloud response cancelled before checkpointing may already be billed. Keep its
            // pre-send marker for diagnosis; the next retry resumes from the saved checkpoint.
            if plan.provenance.engine != "openrouter-stt" && !plan.routeIntervals {
                try checkpointSafety(segment: id, engine: plan.provenance.checkpointKey, unsafe: false)
            }
            try repository.cancelReplacement(snapshot); throw CancellationError()
        } catch {
            // CTX1: a refused result drops this engine's checkpoint; an engine or network failure
            // keeps it, so the retry resumes instead of resending the whole segment. Other
            // engines' checkpoints always stay.
            if !checkpointFailed && !(error is DatabaseError) {
                try checkpointSafety(segment: id, engine: plan.provenance.checkpointKey, unsafe: false)
            }
            if let refusal = error as? TranscriptRepository.ReplacementError, refusal != .engineFailure {
                try repository.clearReplacementCheckpoint(segment: id, engine: plan.provenance.checkpointKey)
            }
            // Record load/inference failures using the same all-or-nothing repository path.
            // A swap refusal has already finalized or discarded its building row.
            let building = try await repository.database.queue.read { try Bool.fetchOne($0, sql: "SELECT EXISTS(SELECT 1 FROM transcript_run WHERE id=? AND state='building')", arguments: [snapshot.buildingRunID])! }
            if building {
                _ = try? repository.swapReplacement(snapshot, accepted: [], rejected: [], frameCount: frames,
                    consumedFileSize: batcher?.snapshotFileSize ?? 0, consumedThrough: through, engineFailed: true,
                    failureDetail: TranscriptionUpgradeFailure.detail(error),
                    now: Int64((now().timeIntervalSince1970 * 1000).rounded()))
            }
            throw error
        }
    }
}
