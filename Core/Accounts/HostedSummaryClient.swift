import CryptoKit
import Foundation

/// A hosted summary writer failure. `unsent` means no usable hosted request was admitted, so the writer's own
/// attempt can be rolled back and tried again later without counting a purchase.
struct HostedSummaryError: Error, LocalizedError, Equatable {
    let message: String
    let unsent: Bool
    var errorDescription: String? { message }
    static func isUnsent(_ error: Error) -> Bool { (error as? HostedSummaryError)?.unsent == true }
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
         http: any AccountHTTPTransport = AccountURLSession(timeout: 20),
         now: @escaping () -> Int64 = { Int64((Date().timeIntervalSince1970 * 1000).rounded()) },
         onDeviceOnly: @escaping @Sendable () -> Bool = { false },
         pollInterval: Duration = .milliseconds(250), timeout: Duration = .seconds(300)) {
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

    func summarize(_ request: StructuredRequest) async throws -> StructuredResult {
        let membership: HostedCloudMembership
        do {
            guard let current = try membershipStore.read(), current.origin == configuration.origin, current.active else {
                throw HostedSummaryError(message: "Recap Cloud is off.", unsent: true)
            }
            membership = current
        } catch let error as HostedSummaryError {
            throw error
        } catch {
            throw HostedSummaryError(message: "Couldn’t check Recap Cloud on this iPhone. Try again.", unsent: true)
        }
        try Task.checkCancellation()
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
        switch usage.status(for: .summary) {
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
        let scope = HostedJobScope(origin: membership.origin, accountID: membership.session.accountID)
        let target = HostedJobTarget(key: "summary-writer:\(request.schemaName):\(Self.digest(body))", version: "1")
        let stored: HostedStoredJob
        do {
            stored = try await jobStore.prepare(scope: scope, target: target, kind: .summary, body: envelope)
        } catch {
            throw HostedSummaryError(message: "Couldn’t prepare this summary. Try again.", unsent: true)
        }
        let configuration = self.configuration
        let membershipStore = self.membershipStore
        let onDeviceOnly = self.onDeviceOnly
        let remote = HostedJobClient(configuration: configuration, http: http) { job in
            guard !onDeviceOnly() else { return nil }
            guard let current = try membershipStore.read(), current.origin == configuration.origin,
                  current.session.accountID == job.scope.accountID else { return nil }
            return current
        }
        let collector = HostedJobCollector(store: jobStore, remote: remote)
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        var currentID = stored.id
        var captured: ProviderJSON?
        var discarded = false

        func settleRefusal(_ status: Int, _ code: String?) async throws -> Bool {
            switch (status, code) {
            case (413, "too-large"), (422, "invalid"):
                try? await jobStore.close(currentID, scope: scope)
                throw HostedSummaryError(message: "This summary can’t be sent to Recap Cloud. Try again.", unsent: true)
            case (401, "signed-out"), (409, "not-writer"):
                try? await jobStore.close(currentID, scope: scope)
                throw HostedSummaryError(message: "Recap Cloud is paused. Try again later.", unsent: true)
            case (429, "quota-exceeded"), (503, "spending-paused"), (503, "hosted-disabled"):
                try? await jobStore.close(currentID, scope: scope)
                let notice = status == 429 ? HostedCloudUsageNotice.paused(.summary, resetAt: nil) : HostedCloudUsageNotice.servicePaused()
                throw HostedSummaryError(message: Self.noticeMessage(notice), unsent: true)
            default:
                return true
            }
        }

        loop: while true {
            try Task.checkCancellation()
            let membershipNow: HostedCloudMembership?
            do { membershipNow = try membershipStore.read() } catch { membershipNow = nil }
            let active = !onDeviceOnly() && membershipNow?.active == true && membershipNow?.origin == configuration.origin
            let progress: HostedJobCollector.Progress
            do {
                progress = try await collector.advance(id: currentID, scope: scope, now: now(), allowSubmit: active,
                    need: { _ in .needed },
                    applyIfCurrentOnce: { _, parts in
                        guard parts.count == 1, let json = try? JSONDecoder().decode(ProviderJSON.self, from: Data(parts[0].utf8)),
                              case .object = json else {
                            discarded = true
                            return .discarded
                        }
                        captured = json
                        return .applied
                    })
            } catch HostedJobClient.Failure.noAccess {
                throw HostedSummaryError(message: "Recap Cloud is paused.", unsent: stored.firstAttemptAt == nil)
            } catch let failure as HostedJobClient.Failure {
                if case HostedJobClient.Failure.refused(let status, let code) = failure {
                    _ = try await settleRefusal(status, code)
                    if clock.now >= deadline { throw HostedSummaryError(message: "Recap Cloud is taking longer than expected. Try again.", unsent: false) }
                    try await Task.sleep(for: pollInterval)
                    continue loop
                }
                throw HostedSummaryError(message: "Recap Cloud sent an unreadable reply. Try again.", unsent: false)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw HostedSummaryError(message: "The connection to Recap Cloud dropped. Try again.", unsent: false)
            }
            switch progress {
            case .closed:
                if let captured {
                    return StructuredResult(json: captured, usage: ProviderUsage(),
                                            cost: ProviderCost(microUSD: 0, source: .priceTable), responseID: currentID.uuidString,
                                            outcome: .completed, stopReason: "stop")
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
                if clock.now >= deadline { throw HostedSummaryError(message: "Recap Cloud is taking longer than expected. Try again.", unsent: false) }
                try await Task.sleep(for: pollInterval)
            case .refused(let status, let code):
                _ = try await settleRefusal(status, code)
                if clock.now >= deadline { throw HostedSummaryError(message: "Recap Cloud is taking longer than expected. Try again.", unsent: false) }
                try await Task.sleep(for: pollInterval)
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

    init(personal: TopicSummaryClient, hosted: HostedSummaryExecutor, configuration: HostedCloudConfiguration,
         membershipStore: HostedCloudMembershipStore, onDeviceOnly: @escaping @Sendable () -> Bool) {
        self.personal = personal; self.hosted = hosted; self.configuration = configuration
        self.membershipStore = membershipStore; self.onDeviceOnly = onDeviceOnly
    }

    func hostedSummaryActive(schemaName: String) async -> Bool {
        if schemaName == "topic_tidy" || onDeviceOnly() { return false }
        guard let membership = (try? membershipStore.read()) ?? nil, membership.origin == configuration.origin, membership.active else { return false }
        return true
    }

    func summarize(_ request: StructuredRequest) async throws -> StructuredResult {
        // Whole-library Topic Tidy is outside hosted v1; it keeps the existing own-key path.
        if request.schemaName == "topic_tidy" || onDeviceOnly() { return try await personal.summarize(request) }
        let membership: HostedCloudMembership?
        do { membership = try membershipStore.read() }
        catch { return try await hosted.summarize(request) }
        guard let membership, membership.origin == configuration.origin, membership.active else {
            return try await personal.summarize(request)
        }
        return try await hosted.summarize(request)
    }

    /// Wraps a personal client when this build has a hosted address and a durable storage root; otherwise returns it unchanged.
    static func wrap(_ personal: TopicSummaryClient, database: RecapDatabase, defaults: AccountSettings,
                     now: @escaping () -> Int64 = { Int64((Date().timeIntervalSince1970 * 1000).rounded()) },
                     info: [String: Any] = Bundle.main.infoDictionary ?? [:]) -> TopicSummaryClient {
        guard let configuration = HostedCloudConfiguration(info: info), let root = database.storageRoot else { return personal }
        let store = HostedCloudMembershipStore()
        let jobStore = HostedJobStore(root: root.appendingPathComponent("hosted-summary-jobs", isDirectory: true))
        let onDeviceOnly: @Sendable () -> Bool = { defaults.bool(forKey: "processing.onDeviceOnly") }
        let executor = HostedSummaryExecutor(configuration: configuration, membershipStore: store, jobStore: jobStore,
                                             now: now, onDeviceOnly: onDeviceOnly)
        return HostedSummaryRouter(personal: personal, hosted: executor, configuration: configuration,
                                   membershipStore: store, onDeviceOnly: onDeviceOnly)
    }
}
