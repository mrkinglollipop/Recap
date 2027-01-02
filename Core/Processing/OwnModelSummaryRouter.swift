import Foundation
import GRDB

/// A personal model is chosen before the hosted and provider-key lanes. The request carries
/// only the selection's UUID, so a later settings change cannot redirect an already-built prompt.
struct OwnModelSummaryRouter: TopicSummaryClient {
    let next: TopicSummaryClient
    let selection: OwnModelSelection
    let onDeviceOnly: @Sendable () -> Bool
    var client = OwnModelClient()
    var canStart: @Sendable () async -> Bool = { true }

    private static let kinds = ["topic_summary", "template_idea", "template_result", "topic_groups"]
    static let free = ProviderCost(microUSD: 0, source: .provider)

    func claimSummaryRoute(schemaName: String) -> SummaryRoute {
        if Self.kinds.contains(schemaName), selection.id != nil {
            return onDeviceOnly() ? .blocked : .personal
        }
        return next.claimSummaryRoute(schemaName: schemaName)
    }

    func hostedSummaryActive(schemaName: String) async -> Bool {
        claimSummaryRoute(schemaName: schemaName) != .personal
    }

    func retrySummaryAcknowledgements() async {
        await next.retrySummaryAcknowledgements()
    }

    func didSaveSummary(_ result: StructuredResult, route: SummaryRoute) async {
        await next.didSaveSummary(result, route: route)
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
        let supported = Self.kinds.contains(request.schemaName)
        // `.personal` covers both an own-model selection and a provider-key send. Capture the
        // UUID (or its absence) so activating, removing or replacing the selection still stops retries.
        let selected = selection.id
        func authorize() throws {
            guard route != .blocked, route == claimSummaryRoute(schemaName: request.schemaName) else {
                throw HostedSummaryError.routeChanged
            }
            if supported, selection.id != selected { throw HostedSummaryError.routeChanged }
            try additional()
        }
        try authorize()
        if request.provider == .ownModel {
            return try await summarizeOwnModel(request)
        }
        // Stale prepared work must not go to a paid or hosted provider after the user switches.
        if supported, selection.id != nil { throw OwnModelError.selectionChanged }
        return try await next.summarize(request, route: route, authorizing: authorize)
    }

    private func summarizeOwnModel(_ request: StructuredRequest) async throws -> StructuredResult {
        guard await canStart() else { throw CancellationError() }
        let supported = Self.kinds.contains(request.schemaName)
        guard supported, !onDeviceOnly(), let profile = try? selection.profile(),
              request.model == OwnModelSelection.modelID(profile.id) else { throw OwnModelError.selectionChanged }
        let privacyGate = request.personalSummaryGate
        let permits: @Sendable () throws -> Bool = { [selection, onDeviceOnly] in
            guard !onDeviceOnly(), selection.id == profile.id, (try? selection.profile()?.id) == profile.id
            else { throw OwnModelError.selectionChanged }
            guard try privacyGate?() ?? true else { throw OwnModelError.unavailable }
            return true
        }
        let client = client.gated(by: permits)
        let schema = try request.schemaText ?? String(decoding: JSONEncoder().encode(request.schema), as: UTF8.self)
        let description = try await client.metadata(profile.model, endpoint: profile.endpoint, key: profile.key, allowWarmup: true)
        do {
            let data = try await client.recap(profile.endpoint, key: profile.key, model: description.id, context: description.context,
                                              system: request.system, input: request.input, schema: schema,
                                              outputCap: request.effectiveOutputCap, runtime: description.runtime)
            _ = try permits()
            return .init(json: try JSONDecoder().decode(ProviderJSON.self, from: data), usage: .init(), cost: Self.free,
                         responseID: nil, outcome: .completed)
        } catch OwnModelError.outputLimit {
            _ = try permits()
            return .init(json: nil, usage: .init(), cost: Self.free, responseID: nil, outcome: .incomplete, stopReason: "max_tokens")
        }
    }

    static func privateIntervals(_ db: Database) throws -> [String] {
        try String.fetchAll(db, sql: """
            SELECT start_time || ':' || COALESCE(end_time,'open') || ':' || private_level
              FROM rule_processing_interval WHERE private_level IS NOT NULL ORDER BY start_time,end_time,private_level
            """)
    }

    static func didNotComplete(_ error: Error) -> Bool {
        switch error as? OwnModelError {
        case .unreachable?, .selectionChanged?, .localNetworkDenied?, .secureConnection?, .authentication?, .contextLimit?, .unavailable?: true
        default: error is CancellationError
        }
    }
}
