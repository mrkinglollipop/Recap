import CryptoKit
import Foundation

/// A hosted summary writer failure. `unsent` means no usable hosted request was admitted, so the writer's own
/// attempt can be rolled back and tried again later without counting a purchase.
struct HostedSummaryError: Error, LocalizedError, Equatable {
    let message: String
    let unsent: Bool
    var pending = false
    var errorDescription: String? { message }
    static let unverifiableSource = Self(message: "These sources couldn’t be checked for Recap Cloud. Nothing was sent.", unsent: true)
    static let routeChanged = Self(message: "Processing settings changed. This summary wasn’t sent.", unsent: true)
    static let sourcesChanged = Self(message: "This summary was stopped because its sources may have changed.", unsent: false, pending: true)

    static func releaseWriterClaim(_ error: Error) -> Bool {
        guard let hosted = error as? HostedSummaryError else { return false }
        // Work admitted by the relay stays in its outbox. Only the writer’s local claim is released.
        return hosted.unsent || hosted.pending
    }
}

/// Keeps a summary request inside the relay's advertised input, output and byte limits without changing prompts.
enum HostedSummaryFitting {
    static func body(for request: StructuredRequest, limits: HostedCloudUsage.RequestLimit) -> Data? {
        if let body = fitted(request, limits: limits) { return body }
        if let body = shrinkJSON(request, limits: limits) { return body }
        return shrinkText(request, limits: limits)
    }

    private static func fitted(_ request: StructuredRequest, limits: HostedCloudUsage.RequestLimit) -> Data? {
        guard request.effectiveOutputCap > 0, limits.maxOutputTokens > 0,
              let body = try? HostedChatWire.body(for: request, maxOutputTokens: limits.maxOutputTokens),
              let format = try? HostedChatWire.responseFormat(schemaName: request.schemaName, schema: request.schema),
              let formatBytes = try? HostedChatWire.encodedByteCount(format),
              let envelope = try? HostedChatWire.envelope(kind: .summary, requestBodies: [body]) else { return nil }
        let estimate = HostedChatWire.inputTokenEstimate(system: request.system, input: request.input, responseFormatBytes: formatBytes)
        let inputMargin = max(256, limits.maxInputTokens / 64)
        let partMargin = max(1024, limits.maxPartBytes / 100)
        guard limits.maxInputTokens > inputMargin, limits.maxPartBytes > partMargin, limits.maxBodyBytes > 64,
              estimate <= limits.maxInputTokens - inputMargin,
              body.count <= limits.maxPartBytes - partMargin,
              envelope.count <= limits.maxBodyBytes - 64 else { return nil }
        return body
    }

    private static func jsonString(_ object: [String: Any]) -> String? {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    private static func shortened(_ value: Any, limit: Int) -> Any {
        if let text = value as? String { return text.count > limit ? String(text.prefix(limit)) : text }
        if let list = value as? [Any] { return list.map { shortened($0, limit: limit) } }
        if let dictionary = value as? [String: Any] {
            return dictionary.mapValues { shortened($0, limit: limit) }
        }
        return value
    }

    private static func shrinkJSON(_ request: StructuredRequest, limits: HostedCloudUsage.RequestLimit) -> Data? {
        guard let raw = try? JSONSerialization.jsonObject(with: Data(request.input.utf8)),
              let object = raw as? [String: Any] else { return nil }
        var candidate = request
        let trimmed = shortened(object, limit: 2_000)
        if let trimmedObject = trimmed as? [String: Any], let text = jsonString(trimmedObject) {
            candidate.input = text
            if let body = fitted(candidate, limits: limits) { return body }
        }
        guard let rawCandidate = try? JSONSerialization.jsonObject(with: Data(candidate.input.utf8)),
              var root = rawCandidate as? [String: Any] else { return nil }
        if var conversations = root["conversations"] as? [[String: Any]] {
            conversations = conversations.map { entry in
                var entry = entry
                for key in ["title", "summary"] {
                    if let text = entry[key] as? String, text.count > 600 { entry[key] = String(text.prefix(600)) }
                }
                return entry
            }
            while true {
                root["conversations"] = conversations
                if let text = jsonString(root) {
                    candidate.input = text
                    if let body = fitted(candidate, limits: limits) { return body }
                }
                guard !conversations.isEmpty else { return nil }
                conversations.removeLast()
            }
        }
        if var topics = root["topics"] as? [[String: Any]] {
            topics = topics.map { entry in
                var entry = entry
                entry.removeValue(forKey: "summary")
                return entry
            }
            while true {
                root["topics"] = topics
                if let text = jsonString(root) {
                    candidate.input = text
                    if let body = fitted(candidate, limits: limits) { return body }
                }
                guard !topics.isEmpty else { return nil }
                topics.removeLast()
            }
        }
        return nil
    }

    private static func shrinkText(_ request: StructuredRequest, limits: HostedCloudUsage.RequestLimit) -> Data? {
        var candidate = request
        candidate.input = ""
        guard fitted(candidate, limits: limits) != nil else { return nil }
        let characters = Array(request.input)
        var low = 0, high = characters.count
        while low < high {
            let middle = (low + high + 1) / 2
            candidate.input = String(characters[0..<middle])
            if fitted(candidate, limits: limits) != nil { low = middle } else { high = middle - 1 }
        }
        candidate.input = String(characters[0..<low])
        return fitted(candidate, limits: limits)
    }
}

/// Sends one writer's request as a hosted summary job, waits for its receipt and follows the same reservation
/// rules as processing jobs (same ID after a lost reply, one refunded replacement for an expired unread result).
final class HostedSummaryExecutor: @unchecked Sendable {
    let configuration: HostedCloudConfiguration
    let membershipStore: HostedCloudMembershipStore
    let jobStore: HostedJobStore
    let http: any AccountHTTPTransport
    let now: () -> Int64
    let onDeviceOnly: @Sendable () -> Bool
    let pollInterval: Duration
    let timeout: Duration

    init(configuration: HostedCloudConfiguration, membershipStore: HostedCloudMembershipStore, jobStore: HostedJobStore,
         http: any AccountHTTPTransport = AccountURLSession(timeout: 8),
         now: @escaping () -> Int64 = { Int64((Date().timeIntervalSince1970 * 1000).rounded()) },
         onDeviceOnly: @escaping @Sendable () -> Bool = { false },
         pollInterval: Duration = .seconds(1), timeout: Duration = .seconds(10)) {
        self.configuration = configuration; self.membershipStore = membershipStore; self.jobStore = jobStore
        self.http = http; self.now = now; self.onDeviceOnly = onDeviceOnly
        self.pollInterval = pollInterval; self.timeout = timeout
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func unreadable(_ reason: String?) -> String {
        switch reason {
        case "provider-refused": return "Recap Cloud’s AI provider declined this summary."
        case "output-truncated": return "This summary was too long for Recap Cloud."
        case "output-runaway": return "Recap Cloud’s summary reply went wrong. Try again."
        case "send-unconfirmed": return "The connection dropped before Recap Cloud finished."
        default: return "Recap Cloud couldn’t finish this summary. Try again."
        }
    }

    private static func noticeMessage(_ notice: HostedCloudUsageNotice) -> String {
        "\(notice.title). \(notice.detail)"
    }

    /// Background wakes can close a durable receipt without revisiting the writer or submitting a job.
    func retryAcknowledgements(membership: HostedCloudMembership) async {
        let scope = HostedJobScope(origin: membership.origin, accountID: membership.session.accountID)
        let mode = onDeviceOnly, memberships = membershipStore
        guard !mode(), (try? memberships.read()) == membership,
              let jobs = try? await jobStore.nextSummaryAcknowledgements(scope: scope, limit: 4) else { return }
        let remote = HostedJobClient(configuration: configuration, http: http) { _ in
            guard !mode(), (try? memberships.read()) == membership else { return nil }
            return membership
        }
        for job in jobs {
            guard !Task.isCancelled, let outcome = job.outcome else { return }
            do {
                try await remote.acknowledge(job, outcome: outcome)
            } catch HostedJobClient.Failure.refused(status: 410, code: "result-expired") {
                // The checked result or discard is already durable on the phone.
            } catch {
                return
            }
            try? await jobStore.close(job.id, scope: scope)
        }
    }

    private static func result(_ json: ProviderJSON, id: UUID) -> StructuredResult {
        StructuredResult(json: json, usage: ProviderUsage(), cost: ProviderCost(microUSD: 0, source: .priceTable),
                         responseID: id.uuidString, outcome: .completed, stopReason: "stop")
    }

    private struct QuotaRefusal: Decodable {
        let resetAt: Int64?
        private enum CodingKeys: String, CodingKey { case resetAt = "reset_at_ms" }
    }

    private static let stillWorking = HostedSummaryError(
        message: "Recap Cloud is still writing this summary. Check back later.", unsent: false, pending: true)

    private static func retryAfter(_ value: String?, now: Int64) -> Duration? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        if let seconds = Int64(value), seconds >= 0 {
            return .seconds(min(seconds, Int64.max / 1000))
        }
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = TimeZone(secondsFromGMT: 0)
        format.dateFormat = "EEE, dd MMM yyyy HH:mm:ss z"
        guard let date = format.date(from: value) else { return nil }
        return .seconds(max(0, date.timeIntervalSince1970 - Double(now) / 1000))
    }

    func summarize(_ request: StructuredRequest, membership: HostedCloudMembership, authorizing authorize: @escaping () throws -> Void = {}) async throws -> StructuredResult {
        try Task.checkCancellation()
        guard !onDeviceOnly(), (try? membershipStore.read()) == membership else { throw HostedSummaryError.routeChanged }
        try authorize()
        let jobStore = self.jobStore
        guard let outboxGeneration = try? jobStore.outboxGeneration() else { throw HostedSummaryError.sourcesChanged }
        func authorizeOutbox() throws {
            guard (try? jobStore.outboxGeneration()) == outboxGeneration else { throw HostedSummaryError.sourcesChanged }
        }
        let eligibility = HostedConversationEligibility(joinedAt: membership.joinedAt)
        guard let check = request.hostedSourceCheck else { throw HostedSummaryError.unverifiableSource }
        try check(eligibility)
        let scope = HostedJobScope(origin: membership.origin, accountID: membership.session.accountID)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let requestIdentity: [String: ProviderJSON] = [
            "system": .string(request.system), "input": .string(request.input),
            "schema": request.schema, "schemaText": .string(request.schemaText ?? ""),
            "cap": .string(String(request.effectiveOutputCap)), "work": .string(request.hostedWorkID ?? "")
        ]
        let fingerprint = Self.digest(try encoder.encode(requestIdentity))
        let target = HostedJobTarget(key: "summary-writer:\(request.schemaName):\(fingerprint)", version: "2:\(membership.joinedAt)")
        let stored: HostedStoredJob
        if let existing = try await jobStore.currentSummary(scope: scope, target: target) {
            // Quota and service pauses block new admissions, not delivery of a previously admitted result.
            stored = existing
        } else {
            guard !onDeviceOnly(), (try? membershipStore.read()) == membership else { throw HostedSummaryError.routeChanged }
            try authorize()
            let usage: HostedCloudUsage
            do {
                usage = try await HostedCloudUsageClient(http: http).read(configuration: configuration, membership: membership, onDeviceOnly: onDeviceOnly())
            } catch HostedCloudUsageClient.Failure.signedOut {
                throw HostedSummaryError(message: "Recap Cloud is paused until you sign in again on this iPhone.", unsent: true)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw HostedSummaryError(message: "Couldn’t reach Recap Cloud. Check your connection and try again.", unsent: true)
            }
            self.membershipStore.record(usage, origin: configuration.origin,
                                        accountID: membership.session.accountID, now: self.now())
            switch usage.status(for: .summary) {
            case .ended:
                throw HostedSummaryError(message: Self.noticeMessage(HostedCloudUsageNotice.membershipEnded), unsent: true)
            case .servicePaused:
                throw HostedSummaryError(message: Self.noticeMessage(HostedCloudUsageNotice.servicePaused()), unsent: true)
            case .paused(let reset):
                throw HostedSummaryError(message: Self.noticeMessage(HostedCloudUsageNotice.paused(.summary, resetAt: reset)), unsent: true)
            case .unavailable:
                throw HostedSummaryError(message: "Background summaries aren’t available in Recap Cloud right now.", unsent: true)
            case .available, .near:
                break
            }
            guard let limit = usage.requestLimit(for: .summary),
                  let body = HostedSummaryFitting.body(for: request, limits: limit),
                  let envelope = try? HostedChatWire.envelope(kind: .summary, requestBodies: [body]),
                  envelope.count <= limit.maxBodyBytes else {
                throw HostedSummaryError(message: "This summary is too large for Recap Cloud.", unsent: true)
            }
            do {
                try authorizeOutbox()
                try check(eligibility)
                stored = try await jobStore.prepare(scope: scope, target: target, kind: .summary, body: envelope,
                                                    outboxGeneration: outboxGeneration)
            } catch let error as HostedSummaryError {
                throw error
            } catch is HostedSummaryOutbox.Failure {
                throw HostedSummaryError.sourcesChanged
            } catch {
                throw HostedSummaryError(message: "Couldn’t prepare this summary. Try again.", unsent: true)
            }
        }
        let configuration = self.configuration
        let membershipStore = self.membershipStore
        let onDeviceOnly = self.onDeviceOnly
        try authorizeOutbox()
        if stored.closed, let result = stored.summaryResult { return Self.result(result, id: stored.id) }
        if stored.outcome == nil, let nextPollAt = stored.nextPollAt, nextPollAt > now() { throw Self.stillWorking }
        var remote = HostedJobClient(configuration: configuration, http: http) { job in
            guard !onDeviceOnly() else { return nil }
            guard let current = try membershipStore.read(), current == membership,
                  current.session.accountID == job.scope.accountID else { return nil }
            try check(eligibility)
            try authorizeOutbox()
            try authorize()
            guard !onDeviceOnly(), (try? membershipStore.read()) == current else { return nil }
            return current
        }
        remote.authorizeSubmission = { _ in
            try authorizeOutbox()
            return true
        }
        var retryHeader: String?
        var quotaReset: Int64?
        remote.onResponse = { response, data in
            retryHeader = response.value(forHTTPHeaderField: "Retry-After")
            if response.statusCode == 429 { quotaReset = (try? JSONDecoder().decode(QuotaRefusal.self, from: data))?.resetAt }
        }
        let collector = HostedJobCollector(store: jobStore, remote: remote)
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        var currentID = stored.id
        var discarded = false
        var backoff = min(pollInterval, .seconds(8))

        func pauseBeforePoll() async throws {
            let timestamp = now()
            let delay = max(backoff, Self.retryAfter(retryHeader, now: timestamp) ?? .zero)
            let seconds = min(delay.components.seconds, (Int64.max - timestamp) / 1000 - 1)
            let milliseconds = seconds * 1000 + delay.components.attoseconds / 1_000_000_000_000_000
            try await jobStore.deferPoll(currentID, scope: scope, until: timestamp + milliseconds)
            guard delay < clock.now.duration(to: deadline) else { throw Self.stillWorking }
            backoff = min(backoff * 2, .seconds(8))
            try await Task.sleep(for: delay)
        }

        func settleRefusal(_ status: Int, _ code: String?) async throws -> Bool {
            switch (status, code) {
            case (413, "too-large"), (422, "invalid"):
                try? await jobStore.close(currentID, scope: scope)
                throw HostedSummaryError(message: "This summary can’t be sent to Recap Cloud. Try again.", unsent: true)
            case (401, "signed-out"), (409, "not-writer"):
                try? await jobStore.close(currentID, scope: scope)
                throw HostedSummaryError(message: "Recap Cloud is paused. Try again later.", unsent: true)
            case (_, "membership-ended"):
                self.membershipStore.markEnded(origin: scope.origin, accountID: scope.accountID, at: self.now())
                try? await jobStore.close(currentID, scope: scope)
                throw HostedSummaryError(message: Self.noticeMessage(HostedCloudUsageNotice.membershipEnded), unsent: true)
            case (429, "quota-exceeded"), (503, "spending-paused"), (503, "hosted-disabled"):
                try? await jobStore.close(currentID, scope: scope)
                let notice = status == 429 ? HostedCloudUsageNotice.paused(.summary, resetAt: quotaReset) : HostedCloudUsageNotice.servicePaused()
                throw HostedSummaryError(message: Self.noticeMessage(notice), unsent: true)
            default:
                return true
            }
        }

        loop: while true {
            try Task.checkCancellation()
            try authorizeOutbox()
            let membershipNow: HostedCloudMembership?
            do { membershipNow = try membershipStore.read() } catch { membershipNow = nil }
            guard !onDeviceOnly(), membershipNow == membership else { throw HostedSummaryError.routeChanged }
            retryHeader = nil
            quotaReset = nil
            let progress: HostedJobCollector.Progress
            do {
                progress = try await collector.advance(id: currentID, scope: scope, now: now(),
                    need: { _ in .needed },
                    applyIfCurrentOnce: { job, parts in
                        guard parts.count == 1, let json = try? JSONDecoder().decode(ProviderJSON.self, from: Data(parts[0].utf8)),
                              case .object = json, request.hostedSummaryValidation?(json) != false else {
                            discarded = true
                            return .discarded
                        }
                        guard !onDeviceOnly(), (try? membershipStore.read()) == membership else { throw HostedSummaryError.routeChanged }
                        try check(eligibility)
                        try authorizeOutbox()
                        // Persist payload and outcome atomically under the job ID before the collector can acknowledge.
                        try await self.jobStore.recordSummaryResult(json, id: job.id, scope: job.scope)
                        return .applied
                    })
            } catch {
                try authorizeOutbox()
                // ACK is the only remaining remote step after this save. Hand the checked reply to its
                // writer now; the outbox retains the acknowledgement even if the writer commits and returns.
                if let saved = try? await jobStore.read(currentID, scope: scope)?.summaryResult {
                    try authorizeOutbox()
                    return Self.result(saved, id: currentID)
                }
                if let failure = error as? HostedSummaryError { throw failure }
                if error is CancellationError { throw CancellationError() }
                if let failure = error as? HostedJobClient.Failure {
                    switch failure {
                    case .noAccess:
                        throw HostedSummaryError(message: "Recap Cloud is paused.", unsent: stored.firstAttemptAt == nil)
                    case .refused(let status, let code):
                        _ = try await settleRefusal(status, code)
                        try await pauseBeforePoll()
                        continue loop
                    default:
                        throw HostedSummaryError(message: "Recap Cloud sent an unreadable reply. Try again.", unsent: false)
                    }
                }
                throw HostedSummaryError(message: "The connection to Recap Cloud dropped. Try again.", unsent: false)
            }
            try authorizeOutbox()
            switch progress {
            case .closed:
                if let saved = try await jobStore.read(currentID, scope: scope)?.summaryResult {
                    try authorizeOutbox()
                    return Self.result(saved, id: currentID)
                }
                throw HostedSummaryError(message: "Recap Cloud sent an unreadable reply. Try again.", unsent: discarded)
            case .failed(let reason):
                throw HostedSummaryError(message: Self.unreadable(reason), unsent: false)
            case .replacement(let newID):
                currentID = newID
            case .notFound:
                try? await jobStore.close(currentID, scope: scope)
                throw HostedSummaryError(message: "Recap Cloud is paused.", unsent: true)
            case .pending:
                try await pauseBeforePoll()
            case .refused(let status, let code):
                _ = try await settleRefusal(status, code)
                try await pauseBeforePoll()
            }
        }
    }
}

/// Sends summary writers (topic summaries, Organize, profiles, template ideas/results) through hosted summary jobs
/// while an active membership is present; otherwise the exact existing personal-key client stays in use.
final class HostedSummaryRouter: TopicSummaryClient, @unchecked Sendable {
    let personal: TopicSummaryClient
    let hosted: HostedSummaryExecutor
    let configuration: HostedCloudConfiguration
    let membershipStore: HostedCloudMembershipStore
    let onDeviceOnly: @Sendable () -> Bool
    let now: () -> Int64
    private static let storesLock = NSLock()
    private static var stores: [URL: HostedJobStore] = [:]

    init(personal: TopicSummaryClient, hosted: HostedSummaryExecutor, configuration: HostedCloudConfiguration,
         membershipStore: HostedCloudMembershipStore, onDeviceOnly: @escaping @Sendable () -> Bool,
         now: @escaping () -> Int64 = { HostedCloudMembership.nowMilliseconds() }) {
        self.personal = personal; self.hosted = hosted; self.configuration = configuration
        self.membershipStore = membershipStore; self.onDeviceOnly = onDeviceOnly; self.now = now
    }

    func claimSummaryRoute(schemaName: String) -> SummaryRoute {
        guard !onDeviceOnly() else { return .blocked }
        // Whole-library Topic Tidy is outside hosted v1; it keeps the existing own-key path.
        if schemaName == "topic_tidy" { return .personal }
        do {
            guard let membership = try membershipStore.read(), membership.origin == configuration.origin,
                  membership.offers(.summary, at: now()) else { return .personal }
            return .hosted(membership)
        } catch {
            // An unreadable membership must not become permission to use a personal key.
            return .blocked
        }
    }

    func summarize(_ request: StructuredRequest) async throws -> StructuredResult {
        try await summarize(request, route: claimSummaryRoute(schemaName: request.schemaName))
    }

    func summarize(_ request: StructuredRequest, authorizing authorize: @escaping () throws -> Void) async throws -> StructuredResult {
        try await summarize(request, route: claimSummaryRoute(schemaName: request.schemaName), authorizing: authorize)
    }

    func summarize(_ request: StructuredRequest, route: SummaryRoute) async throws -> StructuredResult {
        try await summarize(request, route: route, authorizing: {})
    }

    func summarize(_ request: StructuredRequest, route: SummaryRoute, authorizing additional: @escaping () throws -> Void) async throws -> StructuredResult {
        try Task.checkCancellation()
        func authorize() throws {
            guard route != .blocked, route == claimSummaryRoute(schemaName: request.schemaName) else {
                throw HostedSummaryError.routeChanged
            }
            try additional()
        }
        try authorize()
        switch route {
        case .blocked:
            throw HostedSummaryError.routeChanged
        case .personal:
            return try await personal.summarize(request, route: .personal, authorizing: authorize)
        case .hosted(let membership):
            return try await hosted.summarize(request, membership: membership, authorizing: authorize)
        }
    }

    func retrySummaryAcknowledgements() async {
        guard case .hosted(let membership) = claimSummaryRoute(schemaName: "topic_summary") else { return }
        await hosted.retryAcknowledgements(membership: membership)
    }

    func didSaveSummary(_ result: StructuredResult, route: SummaryRoute) async {
        guard case .hosted(let membership) = route, let id = result.responseID.flatMap(UUID.init(uuidString:)) else { return }
        let scope = HostedJobScope(origin: membership.origin, accountID: membership.session.accountID)
        try? await hosted.jobStore.consumeSummaryResult(id, scope: scope)
    }

    /// Wrap the saved provider-key route for both personal models and eligible hosted builds.
    static func wrap(_ personal: TopicSummaryClient, database: RecapDatabase, defaults: AccountSettings,
                     now: @escaping () -> Int64 = { Int64((Date().timeIntervalSince1970 * 1000).rounded()) },
                     info: [String: Any] = Bundle.main.infoDictionary ?? [:],
                     personalCanStart: @escaping @Sendable () async -> Bool = { true }) -> TopicSummaryClient {
        let onDeviceOnly: @Sendable () -> Bool = { defaults.bool(forKey: "processing.onDeviceOnly") }
        let selection = OwnModelSelection(defaults: defaults)
        guard let configuration = HostedCloudConfiguration(info: info), let root = database.storageRoot else {
            return OwnModelSummaryRouter(next: personal, selection: selection, onDeviceOnly: onDeviceOnly, canStart: personalCanStart)
        }
        let store = HostedCloudMembershipStore()
        let outbox = HostedSummaryOutbox.directory(in: root)
        let jobStore = storesLock.withLock {
            if let existing = stores[outbox] { return existing }
            let store = HostedJobStore(root: outbox)
            stores[outbox] = store
            return store
        }
        let executor = HostedSummaryExecutor(configuration: configuration, membershipStore: store, jobStore: jobStore,
                                             now: now, onDeviceOnly: onDeviceOnly)
        let hosted = HostedSummaryRouter(personal: personal, hosted: executor, configuration: configuration,
                                         membershipStore: store, onDeviceOnly: onDeviceOnly, now: now)
        return OwnModelSummaryRouter(next: hosted, selection: selection, onDeviceOnly: onDeviceOnly, canStart: personalCanStart)
    }
}
