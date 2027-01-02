import Foundation
import GRDB

/// Synchronous ownership check shared by live hosted picking and personal batch admission.
struct HostedOwnership {
    let queue: ProcessingQueue
    let configuration: HostedCloudConfiguration
    let membershipStore: HostedCloudMembershipStore
    let onDeviceOnly: @Sendable () -> Bool
    var now: @escaping () -> Int64 = { HostedCloudMembership.nowMilliseconds() }

    private static func feature(for job: ProcessingQueue.Job) -> HostedCloudFeature {
        job.kind == "extract" ? .recap : .summary
    }

    func owns(_ db: Database, _ job: ProcessingQueue.Job) -> Bool {
        guard !onDeviceOnly(), job.provider != ProcessingProvider.ownModel.rawValue, job.desired, job.state == "queued",
              ["extract", "day", "week"].contains(job.kind), job.reason != "ask" else { return false }
        do {
            guard let membership = try membershipStore.read(), membership.origin == configuration.origin,
                  membership.offers(Self.feature(for: job), at: now()) else { return false }
            return try HostedRecapRuntime.eligible(db, job, membership: membership, queue: queue, onDeviceOnly: false)
        } catch { return true }
    }
}

/// Submits and collects recap and summary jobs through the hosted relay. Only new conversations of an active
/// member are owned; anything older, private or on-device-only stays with the phone's existing path.
actor HostedRecapRuntime {
    private let queue: ProcessingQueue
    private let configuration: HostedCloudConfiguration
    private let membershipStore: HostedCloudMembershipStore
    private let jobStore: HostedJobStore
    private let http: any AccountHTTPTransport
    private let now: () -> Int64
    private let onDeviceOnly: @Sendable () -> Bool
    private let pollDelay: Int64 = 30_000
    private let retryDelay: Int64 = 60_000
    /// The last local refusal while preparing a test or diagnosing a submit; never contains content or credentials.
    private(set) var lastFailure: String?

    init(queue: ProcessingQueue, configuration: HostedCloudConfiguration,
         membershipStore: HostedCloudMembershipStore = HostedCloudMembershipStore(),
         jobStore: HostedJobStore, http: any AccountHTTPTransport = AccountURLSession(timeout: 20),
         now: @escaping () -> Int64 = { Int64((Date().timeIntervalSince1970 * 1000).rounded()) },
         onDeviceOnly: @escaping @Sendable () -> Bool = { false }) {
        self.queue = queue; self.configuration = configuration; self.membershipStore = membershipStore
        self.jobStore = jobStore; self.http = http; self.now = now; self.onDeviceOnly = onDeviceOnly
    }

    private enum MembershipRead { case present(HostedCloudMembership), absent, failed }

    private func membershipState() -> MembershipRead {
        do {
            guard let membership = try membershipStore.read(), membership.origin == configuration.origin else { return .absent }
            return .present(membership)
        } catch { return .failed }
    }

    private func currentMembership() -> HostedCloudMembership? {
        if case .present(let membership) = membershipState() { return membership }
        return nil
    }

    /// True when hosted routing is responsible for this queued job. It must not fall back to a personal key
    /// while membership is active, even if the relay is offline or a limit is currently paused.
    func owns(_ job: ProcessingQueue.Job) -> Bool {
        guard !onDeviceOnly(), job.provider != ProcessingProvider.ownModel.rawValue, job.desired, job.state == "queued",
              ["extract", "day", "week"].contains(job.kind), job.reason != "ask" else { return false }
        switch membershipState() {
        case .failed:
            // A locked Keychain is not proof the membership was deleted; keep ownership to avoid paying twice.
            return (try? !queue.isKeptPrivate(job)) ?? false
        case .absent:
            return false
        case .present(let membership):
            guard membership.offers(job.kind == "extract" ? .recap : .summary, at: now()) else { return false }
            do {
                guard try !queue.isKeptPrivate(job) else { return false }
                return try queue.store.database.queue.read { db in
                    try Self.eligible(db, job, membership: membership, queue: queue, onDeviceOnly: false)
                }
            } catch { return false }
        }
    }

    static func eligible(_ db: Database, _ job: ProcessingQueue.Job, membership: HostedCloudMembership,
                         queue: ProcessingQueue, onDeviceOnly: Bool) throws -> Bool {
        guard !onDeviceOnly, job.provider != ProcessingProvider.ownModel.rawValue, job.desired, ["extract", "day", "week"].contains(job.kind), job.reason != "ask",
              try !queue.isKeptPrivate(db, job),
              try ProcessingQueue.storedHostedInputsAreAfter(db, generation: job.generation, cutoff: membership.joinedAt) else { return false }
        let eligibility = HostedConversationEligibility(joinedAt: membership.joinedAt)
        if job.kind == "extract" {
            guard let id = Int64(job.target), try eligibility.includes(db, conversation: id),
                  let conv = try Row.fetchOne(db, sql: "SELECT state,start_time,transcript_rev FROM conversation WHERE id=?", arguments: [id]),
                  (conv["state"] as String) == "closed",
                  (conv["start_time"] as Int64) > membership.joinedAt,
                  job.inputRev >= (conv["transcript_rev"] as Int64) else { return false }
            return true
        }
        // Summary inputs must not include any conversation that predates joining this phone.
        guard let material = try RollupInputBuilder.collect(db, key: job.target, timeZone: queue.store.timeZone),
              !material.isEmpty else { return false }
        let ids = Set(material.items.map(\.conversationID) + material.conversations.map(\.id))
        guard !ids.isEmpty, try ids.allSatisfy({ try eligibility.includes(db, conversation: $0) }),
              material.items.allSatisfy({ $0.sources.allSatisfy { $0[0] > membership.joinedAt } }) else { return false }
        // A newer recap or item may carry source text from an older conversation.
        for run in Set(material.items.map(\.runID) + material.conversations.map(\.runID)) {
            if try !eligibility.includes(db, queue.runInputs(db, run: run)) { return false }
        }
        return true
    }

    private enum UsageRead { case usage(HostedCloudUsage), signedOut, unavailable }

    private func readUsage(_ membership: HostedCloudMembership) async -> UsageRead {
        do {
            return .usage(try await HostedCloudUsageClient(http: http).read(configuration: configuration, membership: membership,
                                                                             onDeviceOnly: false))
        } catch HostedCloudUsageClient.Failure.signedOut {
            return .signedOut
        } catch { return .unavailable }
    }

    /// Called by the processing transport for one picked hosted job. True means this path owns the job now,
    /// including when it stays queued for a paused limit or an unavailable relay.
    func submit(_ picked: ProcessingQueue.Job, settings: (() -> ConversationBuilder.JobSettings)?) async -> Bool {
        let read = membershipState()
        if case .failed = read {
            try? queue.deferHosted(generation: picked.generation, until: now() + retryDelay)
            return true
        }
        guard case .present(let membership) = read, !onDeviceOnly() else { return false }
        let feature: HostedCloudFeature = picked.kind == "extract" ? .recap : .summary
        guard membership.offers(feature, at: now()) else { return false }
        do {
            let eligible = try await queue.store.database.queue.read { db in
                try Self.eligible(db, picked, membership: membership, queue: queue, onDeviceOnly: onDeviceOnly())
            }
            guard eligible else { lastFailure = "not eligible at submit"; return false }
        } catch {
            lastFailure = "eligibility: \(error)"
            return false
        }
        let usage: HostedCloudUsage
        switch await readUsage(membership) {
        case .usage(let value):
            usage = value
            membershipStore.record(value, origin: membership.origin, accountID: membership.session.accountID, now: now())
        case .signedOut:
            lastFailure = "usage signed out"
            try? queue.deferHosted(generation: picked.generation, until: now() + 3_600_000)
            return true
        case .unavailable:
            lastFailure = "usage unavailable"
            try? queue.deferHosted(generation: picked.generation, until: now() + retryDelay)
            return true
        }
        let status = usage.status(for: feature)
        switch status {
        case .available, .near:
            break
        case .paused(let reset):
            let until = min(max(now() + retryDelay, reset ?? 0), now() + 3_600_000)
            try? queue.deferHosted(generation: picked.generation, until: until)
            return true
        case .ended, .unavailable:
            // .unavailable here is a reply with no stop that omits the feature; a temporary stop is .servicePaused
            // and keeps waiting. Only an ended month or a genuinely unoffered feature goes back to the phone now.
            try? queue.releaseUnsentHosted(generation: picked.generation)
            return false
        case .servicePaused:
            try? queue.deferHosted(generation: picked.generation, until: now() + 5 * retryDelay)
            return true
        }
        guard let limit = usage.requestLimit(for: feature) else {
            lastFailure = "no usable limit for \(feature.rawValue)"
            try? queue.deferHosted(generation: picked.generation, until: now() + 5 * retryDelay)
            return true
        }
        let hostedID = UUID()
        let onDevice = onDeviceOnly()
        let prepared: (ProcessingQueue.Job, [ProcessingQueue.Prepared])?
        do {
            prepared = try queue.prepareHosted(picked, limits: limit, hostedID: hostedID, joinedAfter: membership.joinedAt, gate: { db in
                try Self.eligible(db, picked, membership: membership, queue: queue, onDeviceOnly: onDevice)
            })
        } catch {
            lastFailure = "prepare: \(error)"
            return true
        }
        guard let (job, parts) = prepared else { lastFailure = "prepare returned nil"; return true }
        let kind: HostedJobKind = picked.kind == "extract" ? .recap : .summary
        do {
            let envelope = try HostedChatWire.envelope(kind: kind, requestBodies: parts.map(\.body))
            let scope = HostedJobScope(origin: membership.origin, accountID: membership.session.accountID)
            let target = HostedJobTarget(key: "\(picked.kind):\(job.target)", version: job.generation)
            let stored = try await jobStore.prepare(scope: scope, target: target, kind: kind, body: envelope, id: hostedID)
            if (try? queue.retireDisabledCalendarHosted(hostedID: hostedID)) == true {
                try? await jobStore.close(stored.id, scope: scope)
                try? queue.clearHosted(hostedID: hostedID)
                return true
            }
            let progress = try await advance(stored, scope: scope, allowSubmit: true)
            switch progress {
            case .pending:
                try? queue.scheduleHostedPoll(hostedID: hostedID, until: now() + pollDelay)
            case .replacement(let newID):
                try? queue.rebindHosted(generation: job.generation, to: newID)
                try? queue.scheduleHostedPoll(hostedID: newID, until: now() + pollDelay)
            case .closed:
                try? queue.settleClosedHosted(generation: job.generation)
                try? queue.clearHosted(hostedID: hostedID)
            case .failed(let reason):
                try? queue.failHosted(generation: job.generation, reason: reason ?? "hosted_failed")
                try? queue.clearHosted(hostedID: hostedID)
            case .refused(let status, let code):
                await settleRefusal(generation: job.generation, hostedID: hostedID, storedID: stored.id, scope: scope,
                                    status: status, code: code)
            case .notFound:
                try? queue.releaseUnsentHosted(generation: job.generation)
                try? await jobStore.close(stored.id, scope: scope)
            }
        } catch {
            lastFailure = "advance: \(error)"
            try? queue.scheduleHostedPoll(hostedID: hostedID, until: now() + pollDelay)
        }
        return true
    }

    private func advance(_ stored: HostedStoredJob, scope: HostedJobScope, allowSubmit: Bool) async throws -> HostedJobCollector.Progress {
        let membershipStore = self.membershipStore
        let onDeviceOnly = self.onDeviceOnly
        let queue = self.queue
        let joinedAfter = currentMembership()?.joinedAt
        // Legacy stored bodies may contain now-ineligible topics or relationships. A paid request
        // keeps its ID for lookup, but its old context must not be resent or used to apply a recap.
        func hasCurrentContext(_ job: HostedStoredJob) -> Bool {
            guard let joinedAfter, job.kind == .recap, job.target.key.hasPrefix("extract:") else { return true }
            guard let body = job.body else { return false }
            return (try? queue.store.database.queue.read { db in
                try ProcessingQueue.hostedContextEligible(db, envelope: body, joinedAfter: joinedAfter)
            }) ?? false
        }
        var remote = HostedJobClient(configuration: configuration, http: http) { job in
            // Recheck the privacy switch before every hosted network call, including a lost-reply recovery PUT.
            guard !onDeviceOnly(), let membership = (try? membershipStore.read()) ?? nil else { return nil }
            guard try !queue.retireDisabledCalendarHosted(hostedID: job.id) else { return nil }
            return membership
        }
        remote.authorizeSubmission = { job in
            guard !onDeviceOnly(), let joinedAfter, let current = try membershipStore.read(),
                  current.active, current.joinedAt == joinedAfter, current.origin == job.scope.origin,
                  current.session.accountID == job.scope.accountID else { return false }
            guard try queue.hostedNeed(forHostedID: job.id, joinedAfter: joinedAfter)?.need == .needed else { return false }
            return hasCurrentContext(job) && !onDeviceOnly() && (try? membershipStore.read()) == current
        }
        let collector = HostedJobCollector(store: jobStore, remote: remote)
        return try await collector.advance(id: stored.id, scope: scope, now: now(), allowSubmit: allowSubmit && hasCurrentContext(stored), need: { _ in
            guard let state = try? queue.hostedNeed(forHostedID: stored.id, joinedAfter: joinedAfter) else { return .obsolete }
            switch state.need {
            case .needed: return .needed
            case .obsolete: return .obsolete
            case .alreadyApplied: return .alreadyApplied
            }
        }, applyIfCurrentOnce: { job, parts in
            guard let state = try? queue.hostedNeed(forHostedID: job.id, joinedAfter: joinedAfter) else { return .discarded }
            switch state.need {
            case .alreadyApplied: return .applied
            case .obsolete: return .discarded
            case .needed:
                guard hasCurrentContext(job) else { return .discarded }
                let outcome = try queue.receiveHosted(generation: state.generation, hostedID: job.id, parts: parts)
                return outcome == .applied ? .applied : .discarded
            }
        })
    }

    /// Only an explicit rejection from the hosted API can release a reservation. Other outcomes
    /// need lookup under the same ID, including busy and proxy errors after a possibly committed PUT.
    private func settleRefusal(generation: String, hostedID: UUID, storedID: UUID, scope: HostedJobScope,
                               status: Int, code: String?) async {
        let delay: Int64
        switch (status, code) {
        case (413, "too-large"), (422, "invalid"):
            try? queue.failHosted(generation: generation, reason: code ?? "hosted_refused")
            try? queue.clearHosted(hostedID: hostedID)
            try? await jobStore.close(storedID, scope: scope)
            return
        case (_, "membership-ended"):
            membershipStore.markEnded(origin: scope.origin, accountID: scope.accountID, at: now())
            try? queue.releaseUnsentHosted(generation: generation)
            try? await jobStore.close(storedID, scope: scope)
            try? queue.clearHosted(hostedID: hostedID)
            return
        case (429, "quota-exceeded"), (503, "spending-paused"), (503, "hosted-disabled"):
            delay = 15 * 60_000
        case (409, "not-writer"), (401, "signed-out"):
            delay = 3_600_000
        default:
            try? queue.scheduleHostedPoll(hostedID: hostedID, until: now() + retryDelay)
            return
        }
        try? queue.releaseUnsentHosted(generation: generation)
        try? await jobStore.close(storedID, scope: scope)
        try? queue.deferHosted(generation: generation, until: now() + delay)
    }

    /// At every wake, recover any reservation first, then follow its original ID. A per-job lock is implicit
    /// in this actor; a task cancelled by iOS stops before a new ID could ever be minted.
    func reconcile() async {
        let read = membershipState()
        if case .failed = read { return }
        guard case .present(let membership) = read else {
            // Hosted enrollment was deleted (or this build no longer points at it): give any local rows back
            // to the phone's ordinary path and close the device outbox. Nothing is sent hosted again.
            try? queue.clearHostedWaits()
            for pending in (try? await jobStore.allPendingIDs()) ?? [] where !Task.isCancelled {
                if let route = try? queue.hostedNeed(forHostedID: pending.id) { try? queue.releaseUnsentHosted(generation: route.generation) }
                try? await jobStore.close(pending.id, scope: pending.scope)
            }
            return
        }
        if !membership.active || onDeviceOnly() { try? queue.clearHostedWaits() }
        if onDeviceOnly() { return }
        let scope = HostedJobScope(origin: membership.origin, accountID: membership.session.accountID)
        let pendingNow = (try? await jobStore.pendingIDs(scope: scope)) ?? []
        var openJobs: [(id: UUID, job: HostedStoredJob)] = []
        for id in pendingNow where !Task.isCancelled {
            if let job = try? await jobStore.read(id, scope: scope), !job.closed { openJobs.append((id, job)) }
        }
        if let routes = try? queue.hostedRouteIDs() {
            for route in routes where !Task.isCancelled {
                // A save-then-rebind crash leaves the successor pending while the database still
                // points at its closed predecessor. Recover that mapping before advancing.
                if let successor = openJobs.first(where: { $0.job.replacesExpiredID == route.id || $0.job.retriesOutputRunawayOf == route.id }) {
                    try? queue.rebindHosted(generation: route.generation, to: successor.id)
                    continue
                }
                if let stored = try? await jobStore.read(route.id, scope: scope), stored.closed {
                    // A kill after the collector closed this terminal record but before the queue
                    // rows changed leaves the reservation visible here; finish that transition now.
                    if let failure = stored.terminalFailure {
                        try? queue.failHosted(generation: route.generation, reason: failure)
                    } else {
                        try? queue.settleClosedHosted(generation: route.generation)
                    }
                    try? queue.clearHosted(hostedID: route.id)
                    continue
                }
                if (try? await jobStore.read(route.id, scope: scope)) == nil,
                   let snapshot = try? queue.hostedSnapshot(hostedID: route.id) {
                    let kind: HostedJobKind = snapshot.kind == "extract" ? .recap : .summary
                    if let envelope = try? HostedChatWire.envelope(kind: kind, requestBodies: snapshot.requestBodies) {
                        let target = HostedJobTarget(key: "\(snapshot.kind):\(snapshot.target)", version: snapshot.generation)
                        _ = try? await jobStore.prepare(scope: scope, target: target, kind: kind, body: envelope, id: route.id)
                    }
                }
            }
        }
        let ids = (try? await jobStore.pendingIDs(scope: scope)) ?? []
        for id in ids where !Task.isCancelled {
            guard let stored = try? await jobStore.read(id, scope: scope), !stored.closed else { continue }
            let active = currentMembership()?.active == true && !onDeviceOnly()
            // Calendar consent is checked before any saved hosted bytes are replayed, including after a lost reply.
            _ = try? queue.retireDisabledCalendarHosted(hostedID: id)
            guard let route = try? queue.hostedNeed(forHostedID: id) else {
                // A predecessor whose successor now owns the mapping is no longer needed.
                try? await jobStore.close(id, scope: scope)
                continue
            }
            do {
                let progress = try await advance(stored, scope: scope, allowSubmit: active)
                switch progress {
                case .replacement(let newID):
                    if active {
                        try? queue.rebindHosted(generation: route.generation, to: newID)
                        try? queue.scheduleHostedPoll(hostedID: newID, until: now() + pollDelay)
                    } else {
                        try? queue.releaseUnsentHosted(generation: route.generation)
                        try? await jobStore.close(newID, scope: scope)
                    }
                case .notFound:
                    try? queue.releaseUnsentHosted(generation: route.generation)
                    try? await jobStore.close(id, scope: scope)
                case .pending:
                    try? queue.scheduleHostedPoll(hostedID: id, until: now() + pollDelay)
                case .closed:
                    try? queue.settleClosedHosted(generation: route.generation)
                    try? queue.clearHosted(hostedID: id)
                case .failed(let reason):
                    try? queue.failHosted(generation: route.generation, reason: reason ?? "hosted_failed")
                    try? queue.clearHosted(hostedID: id)
                case .refused(let status, let code):
                    await settleRefusal(generation: route.generation, hostedID: id, storedID: id, scope: scope,
                                        status: status, code: code)
                }
            } catch {
                // Keep the same identity and bytes. A network error or interrupted wake only postpones lookup.
                try? queue.scheduleHostedPoll(hostedID: id, until: now() + max(pollDelay, retryDelay))
            }
        }
    }
}
