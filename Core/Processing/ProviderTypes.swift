import Foundation

/// Decimal JSON numbers preserve integer cost ticks past Double's exact range.
indirect enum ProviderJSON: Codable, Equatable {
    case object([String: ProviderJSON]), array([ProviderJSON]), string(String), number(Decimal), bool(Bool), null
    init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer()
        if value.decodeNil() { self = .null }
        else if let v = try? value.decode(Bool.self) { self = .bool(v) }
        else if let v = try? value.decode(Decimal.self) { self = .number(v) }
        else if let v = try? value.decode(String.self) { self = .string(v) }
        else if let v = try? value.decode([String: ProviderJSON].self) { self = .object(v) }
        else { self = .array(try value.decode([ProviderJSON].self)) }
    }
    func encode(to encoder: Encoder) throws {
        var value = encoder.singleValueContainer()
        switch self {
        case .object(let v): try value.encode(v)
        case .array(let v): try value.encode(v)
        case .string(let v): try value.encode(v)
        case .number(let v): try value.encode(v)
        case .bool(let v): try value.encode(v)
        case .null: try value.encodeNil()
        }
    }
    subscript(_ key: String) -> ProviderJSON? { if case .object(let v) = self { return v[key] }; return nil }
    var string: String? { if case .string(let v) = self { return v }; return nil }
    var array: [ProviderJSON]? { if case .array(let v) = self { return v }; return nil }
    var decimal: Decimal? { if case .number(let v) = self { return v }; return nil }
    var integer: Int64? {
        guard let v = decimal, v >= 0, v <= Decimal(Int64.max) else { return nil }
        let n = NSDecimalNumber(decimal: v).int64Value
        return Decimal(n) == v ? n : nil
    }
}

enum ProcessingRequestKind: String { case extract, day, week, ask }
enum ProcessingEffort: String, Codable, CaseIterable { case none, minimal, low, medium, high, xhigh, max }
struct StructuredRequest {
    var model: String
    var system: String
    var input: String
    var schemaName: String
    var schema: ProviderJSON
    var kind: ProcessingRequestKind = .extract
    var promptVersion = 1
    var schemaVersion = 1
    var effort: ProcessingEffort? = nil
    var outputCap: Int? = nil
    var supportedParameters: Set<String> = []
    var reasoning: ProviderReasoning? = nil
    /// The schema as written, sent byte for byte in its own key order (OFL 4). It must parse to
    /// exactly `schema`; the adapters refuse a mismatch. `nil` sends `schema` with sorted keys.
    var schemaText: String? = nil
    var provider: ProcessingProvider? = nil
    /// CTXI2: photos (`localIdentifier`s) whose image blocks go before the text. Empty sends the input
    /// as the plain string it always was.
    var photos: [String] = []
    /// Writer semantics beyond the transport’s JSON-object check, before saving or acknowledging a hosted result.
    var hostedSummaryValidation: ((ProviderJSON) -> Bool)? = nil
    /// Rebuild or check source evidence against the current library immediately before a hosted submission.
    var hostedSourceCheck: ((HostedConversationEligibility) throws -> Void)? = nil
    /// Stable across retries of one writer's input; unrelated writers may send identical text.
    var hostedWorkID: String? = nil
    /// A local privacy check for each request made by the selected personal summary route.
    var personalSummaryGate: (@Sendable () throws -> Bool)? = nil
    var cacheKey: String { "recap-\(kind.rawValue)-p\(promptVersion)-s\(schemaVersion)" }
    var effectiveEffort: ProcessingEffort { effort ?? (kind == .week ? .medium : .low) }
    var effectiveOutputCap: Int { outputCap ?? (kind == .ask ? 16000 : kind == .extract ? 8000 : 4000) }
}

struct ProviderUsage: Equatable {
    var inputTokens: Int64?
    var cachedTokens: Int64?
    var outputTokens: Int64?
    var reasoningTokens: Int64?
    var cacheWriteTokens: Int64? = nil
    var accountID: String? = nil
    var paidProvider: String? = nil
    var paidModel: String? = nil
}
enum ProviderCostSource: String { case provider, priceTable = "price_table", unknown }
struct ProviderCost: Equatable {
    let microUSD: Int64?
    let source: ProviderCostSource
    static let unknown = ProviderCost(microUSD: nil, source: .unknown)
}
struct StructuredResult {
    enum Outcome { case completed, incomplete, failed }
    let json: ProviderJSON?
    let usage: ProviderUsage
    let cost: ProviderCost
    let responseID: String?
    let outcome: Outcome
    /// Provider finish reason when the reply did not complete (for example `max_tokens`).
    let stopReason: String?

    init(json: ProviderJSON?, usage: ProviderUsage, cost: ProviderCost, responseID: String?, outcome: Outcome, stopReason: String? = nil) {
        self.json = json; self.usage = usage; self.cost = cost; self.responseID = responseID
        self.outcome = outcome; self.stopReason = stopReason
    }
}

/// Fixed messages only: never retain an upstream message, body, key, or transcript in an error.
enum ProviderError: Error, Equatable, LocalizedError {
    case invalidRequest, malformedResponse, transport, authentication, credits, modelUnavailable, unsupportedAttachment
    case retry(after: TimeInterval?), routingUnavailable(after: TimeInterval?), dataCollectionDenied, rejected(status: Int)
    var countsAttempt: Bool { self != .authentication }
    var pausesModel: Bool { self == .modelUnavailable || self == .dataCollectionDenied }
    var pausesProvider: Bool { self == .authentication || self == .credits }
    var errorDescription: String? {
        switch self {
        case .unsupportedAttachment: return "Claude supports text, images and PDFs. Convert this attachment and try again."
        case .invalidRequest: return "The request settings are invalid."
        case .malformedResponse: return "The provider returned an unreadable response."
        case .transport: return "Could not reach the provider. Try again later."
        case .authentication: return "Check your API key and provider permissions in Settings."
        case .credits: return "Cloud processing is paused. Check your provider credit balance or spending limit."
        case .modelUnavailable: return "This model is unavailable. Choose another model in Settings."
        case .routingUnavailable: return "The provider is busy. Try again after the waiting period."
        case .dataCollectionDenied: return "No provider for this model meets your setting to refuse providers that collect your data. Pick another model."
        case .retry: return "The provider is busy. Try again after the waiting period."
        case .rejected: return "The provider could not complete this request."
        }
    }
}

protocol ProviderAdapter {
    func request(for request: StructuredRequest, key: String) throws -> URLRequest
    func parse(status: Int, data: Data, headers: [String: String], request: StructuredRequest, batch: Bool, now: Date) throws -> StructuredResult
}

/// Paid failures still carry accounting to the P6 attempt ledger.
struct ProviderFailure: Error, LocalizedError {
    let error: ProviderError
    let usage: ProviderUsage
    let cost: ProviderCost
    let responseID: String?
    /// Provider-safe diagnostics only: never a request body, key, or conversation text.
    var detail: String? = nil
    var errorDescription: String? { error.errorDescription }
}

/// Ask has no answer schema or output-token cap (R157/R161).
struct AskWireRequest {
    var model: String
    var instructions: String
    var input: String
    var attachments: [AskAttachment] = []
    var cacheKey = "recap-ask-agent-v2"
    var snapshot: ProviderModel? = nil
    var provider: ProcessingProvider = .openrouter
    var effort: ProcessingEffort = .high
}
