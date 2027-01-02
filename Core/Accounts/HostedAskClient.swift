import Foundation

/// Plain failure text for a hosted Ask exchange, with the existing usage notice when a limit or pause caused it.
struct HostedAskFailure: Error, Equatable {
    let message: String
    let notice: HostedCloudUsageNotice?
}

struct HostedAskRoute {
    let configuration: HostedCloudConfiguration
    let membershipStore: HostedCloudMembershipStore

    static func live(info: [String: Any] = Bundle.main.infoDictionary ?? [:]) -> HostedAskRoute? {
        guard let configuration = HostedCloudConfiguration(info: info) else { return nil }
        return HostedAskRoute(configuration: configuration, membershipStore: HostedCloudMembershipStore())
    }
}

/// One hosted Ask exchange. The phone owns the question, tools and history; the server only relays the model.
struct HostedAskContext {
    let configuration: HostedCloudConfiguration
    let membershipStore: HostedCloudMembershipStore
    let exchangeID: UUID
    let accountID: String
    let joinedAt: Int64
    let limit: HostedCloudUsage.RequestLimit
    let onDeviceOnly: @Sendable () -> Bool
    let http: any AskHTTP

    enum Gate {
        case proceed(token: String)
        case stopped(HostedAskFailure)
    }

    /// Rechecked immediately before every hosted send and every phone tool answer. Leaving or On-Device Only stops at once.
    func gate() -> Gate {
        if onDeviceOnly() {
            return .stopped(.init(message: "On-Device Only was turned on. Your question was stopped.", notice: nil))
        }
        do {
            guard let membership = try membershipStore.read(), membership.origin == configuration.origin else {
                return .stopped(.init(message: "Recap Cloud is off. Your question was stopped.", notice: nil))
            }
            guard membership.session.accountID == accountID, membership.joinedAt == joinedAt else {
                return .stopped(.init(message: "Recap Cloud changed on this iPhone. Your question was stopped.", notice: nil))
            }
            guard membership.active else {
                return .stopped(.init(message: "Recap Cloud is off. Your question was stopped.", notice: nil))
            }
            return .proceed(token: membership.session.token)
        } catch {
            return .stopped(.init(message: "Couldn’t check Recap Cloud on this iPhone. Try again.", notice: nil))
        }
    }
}

struct HostedAskHTTPTransport: AccountHTTPTransport {
    let http: any AskHTTP
    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let (data, response) = try await http.send(request)
        return (data, response)
    }
}

enum HostedAskWire {
    static let note = "\nWeb search isn’t available in Recap Cloud. Use the available phone tools to find eligible conversations. If a kind of record isn’t available, say so without guessing."

    static func route(configuration: HostedCloudConfiguration, membershipStore: HostedCloudMembershipStore,
                      http: any AskHTTP, exchangeID: UUID, onDeviceOnly: @escaping @Sendable () -> Bool,
                      claimed: HostedCloudMembership? = nil) async throws -> HostedAskContext? {
        if onDeviceOnly() { return nil }
        let membership: HostedCloudMembership?
        do { membership = try membershipStore.read() }
        catch { throw HostedAskFailure(message: "Couldn’t check Recap Cloud on this iPhone. Try again.", notice: nil) }
        guard let membership, membership.origin == configuration.origin,
              membership.offers(.ask, at: HostedCloudMembership.nowMilliseconds()),
              claimed == nil || claimed == membership else { return nil }
        try Task.checkCancellation()
        let usage: HostedCloudUsage
        do {
            usage = try await HostedCloudUsageClient(http: HostedAskHTTPTransport(http: http))
                .read(configuration: configuration, membership: membership, onDeviceOnly: onDeviceOnly())
        } catch HostedCloudUsageClient.Failure.signedOut {
            throw HostedAskFailure(message: "Recap Cloud is paused until you sign in again on this iPhone. Your question wasn’t sent.", notice: nil)
        } catch HostedCloudUsageClient.Failure.notEnrolled {
            throw HostedAskFailure(message: "Ask isn’t available in Recap Cloud right now. Your question wasn’t sent.", notice: nil)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw HostedAskFailure(message: "Couldn’t reach Recap Cloud. Check your connection and try again.", notice: nil)
        }
        membershipStore.record(usage, origin: configuration.origin, accountID: membership.session.accountID,
                               now: HostedCloudMembership.nowMilliseconds())
        switch usage.status(for: .ask) {
        case .ended:
            let notice = HostedCloudUsageNotice.membershipEnded
            throw HostedAskFailure(message: "\(notice.title). \(notice.detail)", notice: notice)
        case .servicePaused:
            let notice = HostedCloudUsageNotice.servicePaused()
            throw HostedAskFailure(message: "\(notice.title). \(notice.detail)", notice: notice)
        case .paused(let reset):
            let notice = HostedCloudUsageNotice.paused(.ask, resetAt: reset)
            throw HostedAskFailure(message: "\(notice.title). \(notice.detail)", notice: notice)
        case .unavailable:
            throw HostedAskFailure(message: "Ask isn’t available in Recap Cloud right now. Your question wasn’t sent.", notice: nil)
        case .available, .near:
            break
        }
        guard let limit = usage.requestLimit(for: .ask) else {
            throw HostedAskFailure(message: "Ask isn’t available in Recap Cloud right now. Your question wasn’t sent.", notice: nil)
        }
        // Recheck the privacy switch and membership immediately before the first send.
        do {
            guard let current = try membershipStore.read(), current.origin == configuration.origin,
                  current.session.accountID == membership.session.accountID, current.joinedAt == membership.joinedAt else {
                throw HostedAskFailure(message: "Recap Cloud is off. Your question was stopped.", notice: nil)
            }
            guard current.active else { throw HostedAskFailure(message: "Recap Cloud is off. Your question was stopped.", notice: nil) }
            guard !onDeviceOnly() else { throw HostedAskFailure(message: "On-Device Only was turned on. Your question was stopped.", notice: nil) }
            return HostedAskContext(configuration: configuration, membershipStore: membershipStore, exchangeID: exchangeID,
                                    accountID: current.session.accountID, joinedAt: current.joinedAt, limit: limit,
                                    onDeviceOnly: onDeviceOnly, http: http)
        } catch let failure as HostedAskFailure {
            throw failure
        } catch {
            throw HostedAskFailure(message: "Couldn’t check Recap Cloud on this iPhone. Try again.", notice: nil)
        }
    }

    static func messages(request: AskWireRequest, priorTurns: [ProviderToolTurn]) throws -> [[String: Any]] {
        var messages: [[String: Any]] = [["role": "system", "content": request.instructions],
                                         ["role": "user", "content": request.input]]
        for turn in priorTurns {
            for raw in turn.rawOutputs {
                guard let object = try JSONSerialization.jsonObject(with: raw) as? [String: Any] else { throw ProviderError.invalidRequest }
                messages.append(object)
            }
            for output in turn.outputs {
                messages.append(["role": "tool", "tool_call_id": output.callID, "content": output.output])
            }
        }
        return messages
    }

    static func functionTools(_ tools: [ProviderToolDefinition]) throws -> [[String: Any]] {
        try tools.map { tool in
            ["type": "function", "function": ["name": tool.name, "description": tool.description,
                                              "parameters": try ClaudeAPI.foundation(tool.parameters)]]
        }
    }

    static func body(request: AskWireRequest, priorTurns: [ProviderToolTurn], tools: [ProviderToolDefinition],
                     maxTokens: Int) throws -> Data {
        let messages = try messages(request: request, priorTurns: priorTurns)
        let functions = try functionTools(tools)
        let body: [String: Any] = ["messages": messages, "tools": functions, "max_tokens": max(1, maxTokens)]
        return try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
    }

    static func fits(body: Data, messages: [[String: Any]], tools: [[String: Any]], limit: HostedCloudUsage.RequestLimit) -> Bool {
        guard let messagesData = try? JSONSerialization.data(withJSONObject: messages, options: [.sortedKeys]),
              let toolsData = try? JSONSerialization.data(withJSONObject: tools, options: [.sortedKeys]) else { return false }
        let estimate = 256 + 16 * messages.count + (messagesData.count + toolsData.count + 2) / 3
        let inputMargin = max(256, limit.maxInputTokens / 64)
        let partMargin = max(1024, limit.maxPartBytes / 100)
        return estimate <= max(1, limit.maxInputTokens - inputMargin)
            && body.count <= max(1, limit.maxPartBytes - partMargin)
            && body.count <= limit.maxBodyBytes
    }

    static func request(context: HostedAskContext, token: String, round: Int, body: Data) -> URLRequest {
        let path = "v1/hosted/ask/\(context.exchangeID.uuidString.lowercased())/rounds/\(round)"
        var request = URLRequest(url: context.configuration.origin.appendingPathComponent(path), cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 900)
        request.httpMethod = "PUT"
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        return request
    }

    private struct APIError: Decodable {
        let error: String
        let feature: String?
        let resetAt: Int64?
        private enum CodingKeys: String, CodingKey { case error, feature, resetAt = "reset_at_ms" }
    }

    static func failure(status: Int, body: Data) -> HostedAskFailure {
        let api = try? JSONDecoder().decode(APIError.self, from: body)
        return failure(status: status, code: api?.error, resetAt: api?.resetAt)
    }

    static func failure(status: Int, code: String?, resetAt: Int64? = nil) -> HostedAskFailure {
        if status == 429 || code == "quota-exceeded" {
            let notice = HostedCloudUsageNotice.paused(.ask, resetAt: resetAt)
            return HostedAskFailure(message: "\(notice.title). \(notice.detail)", notice: notice)
        }
        switch code ?? "" {
        case "membership-ended":
            let notice = HostedCloudUsageNotice.membershipEnded
            return HostedAskFailure(message: "\(notice.title). \(notice.detail)", notice: notice)
        case "spending-paused", "hosted-disabled":
            let notice = HostedCloudUsageNotice.servicePaused()
            return HostedAskFailure(message: "\(notice.title). \(notice.detail)", notice: notice)
        case "busy":
            return HostedAskFailure(message: "Recap Cloud is busy right now. Try again in a minute.", notice: nil)
        case "signed-out":
            return HostedAskFailure(message: "Recap Cloud is paused until you sign in again on this iPhone. Your question wasn’t sent.", notice: nil)
        case "too-large":
            return HostedAskFailure(message: "This question is too long for Recap Cloud. Ask about a shorter span.", notice: nil)
        case "invalid":
            return HostedAskFailure(message: "Recap Cloud couldn’t accept this question. This is a Recap problem, not your question.", notice: nil)
        case "provider-refused":
            return HostedAskFailure(message: "Recap Cloud’s AI provider declined this request. Try again.", notice: nil)
        case "provider-invalid-reply":
            return HostedAskFailure(message: "Recap Cloud sent an unreadable answer. Try again.", notice: nil)
        case "output-truncated":
            return HostedAskFailure(message: "The answer was too long for Recap Cloud. Try again.", notice: nil)
        case "output-runaway":
            return HostedAskFailure(message: "Recap Cloud’s answer was interrupted. Try again.", notice: nil)
        case "send-unconfirmed":
            return HostedAskFailure(message: "The connection dropped before Recap Cloud finished. Try again.", notice: nil)
        case "not-found":
            return HostedAskFailure(message: "Recap Cloud couldn’t find this question. Ask again.", notice: nil)
        case "round-already-accepted", "idempotency-conflict", "round-out-of-order", "round-limit":
            return HostedAskFailure(message: "Recap Cloud couldn’t continue this question. Ask again.", notice: nil)
        default:
            if (500...599).contains(status) {
                return HostedAskFailure(message: "Recap Cloud is busy right now. Try again in a minute.", notice: nil)
            }
            return HostedAskFailure(message: "Couldn’t finish the answer. Try again.", notice: nil)
        }
    }

    static func acknowledge(http: any AskHTTP, configuration: HostedCloudConfiguration, membershipStore: HostedCloudMembershipStore,
                            exchangeID: UUID, accountID: String, outcome: HostedJobOutcome) async {
        guard let membership = (try? membershipStore.read()) ?? nil, membership.origin == configuration.origin,
              membership.session.accountID == accountID else { return }
        let path = "v1/hosted/ask/\(exchangeID.uuidString.lowercased())/ack"
        var request = URLRequest(url: configuration.origin.appendingPathComponent(path), cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer " + membership.session.token, forHTTPHeaderField: "Authorization")
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["outcome": outcome.rawValue], options: [.sortedKeys])
        _ = try? await http.send(request)
    }
}

/// Parses the relay's Chat Completions SSE frames. Content is kept only when [DONE] has arrived after a receipt.
struct HostedChatStream {
    private(set) var text = ""
    private(set) var reasoning = ""
    private(set) var finishReason: String?
    private(set) var errorCode: String?
    private var order: [Int] = []
    private var ids: [Int: String] = [:]
    private var names: [Int: String] = [:]
    private var arguments: [Int: String] = [:]

    mutating func accept(_ payload: Data) throws {
        guard payload.count <= 2 * 1024 * 1024,
              let raw = try? JSONSerialization.jsonObject(with: payload),
              let root = raw as? [String: Any] else { throw ProviderError.malformedResponse }
        if let code = root["error"] as? String { errorCode = code; return }
        if let object = root["error"] as? [String: Any] {
            errorCode = object["code"] as? String ?? object["type"] as? String ?? "provider-refused"
            return
        }
        guard let choices = root["choices"] as? [[String: Any]] else { throw ProviderError.malformedResponse }
        guard let choice = choices.first else { return }
        if let delta = choice["delta"] as? [String: Any] {
            if let value = delta["content"] as? String { text += value }
            if let value = delta["reasoning_content"] as? String { reasoning += value }
            for call in delta["tool_calls"] as? [[String: Any]] ?? [] {
                let index = max(0, call["index"] as? Int ?? 0)
                if !order.contains(index) { order.append(index) }
                if let value = call["id"] as? String { ids[index, default: ""] += value }
                if let function = call["function"] as? [String: Any] {
                    if let value = function["name"] as? String { names[index, default: ""] += value }
                    if let value = function["arguments"] as? String { arguments[index, default: ""] += value }
                }
            }
        }
        if let value = choice["finish_reason"] as? String, !value.isEmpty { finishReason = value }
    }

    func calls() throws -> [ProviderToolCall] {
        try order.map { index in
            guard let id = ids[index], !id.isEmpty, let name = names[index], !name.isEmpty else { throw ProviderError.malformedResponse }
            return ProviderToolCall(callID: id, name: name, arguments: arguments[index] ?? "")
        }
    }

    func assistantMessage(calls: [ProviderToolCall]) throws -> Data {
        var message: [String: Any] = ["role": "assistant"]
        if calls.isEmpty {
            message["content"] = text
        } else {
            message["content"] = text.isEmpty ? NSNull() : text
            message["tool_calls"] = calls.map { call in
                ["id": call.callID, "type": "function", "function": ["name": call.name, "arguments": call.arguments]]
            }
        }
        if !reasoning.isEmpty { message["reasoning_content"] = reasoning }
        return try JSONSerialization.data(withJSONObject: message, options: [.sortedKeys])
    }
}
