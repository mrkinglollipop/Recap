import Foundation

/// Only the usual versioned recap inputs are durable. The destination and credentials are
/// retrieved separately at the last possible moment and cannot leak into the processing queue.
struct OwnModelRecapWire: Codable, Equatable {
    let system: String
    let input: String
    let schema: String

    func result(_ kind: ProcessingRequestKind, client: OwnModelClient, profile: OwnModelProfile, cap: Int) async throws -> Data {
        let data = try await client.recap(profile.endpoint, key: profile.key, model: profile.model.id,
                                          context: profile.model.context, system: system, input: input,
                                          schema: schema, outputCap: cap, runtime: profile.model.runtime)
        do {
            switch kind {
            case .extract:
                _ = try ExtractionValidator().validate(data, sourceMap: [:], people: [], threads: [], existingPeople: [])
            case .day, .week:
                _ = try RollupValidator().validate(data, kind: kind.rawValue)
            case .ask:
                throw OwnModelError.invalidReply
            }
        } catch {
            throw OwnModelError.invalidReply
        }
        return data
    }
}

enum OwnModelRecapRetry {
    static let waiting = "own_model_waiting"
    static func isWaiting(_ error: String?) -> Bool {
        error == waiting || error?.hasPrefix(waiting + ";") == true
    }
    static let context = "own_model_context"
    static let connection = "own_model_connection"
    static let settings = "own_model_settings"
    static let thinking = "own_model_thinking"

    /// An asleep computer is not a failed generation. A single quick retry, followed by
    /// at most one attempt per fifteen foreground minutes, gives it time to come back.
    static func waitMilliseconds(previousWait: Bool) -> Int64 {
        previousWait ? 900_000 : 60_000
    }
}
/// Deliberately has no vendor HTTP wire. A stale or unrelated cloud code path cannot turn a
/// queued personal-model job into a paid API request.
struct OwnModelRejectedProvider: ProviderAdapter {
    func request(for request: StructuredRequest, key: String) throws -> URLRequest { throw ProviderError.invalidRequest }
    func parse(status: Int, data: Data, headers: [String: String], request: StructuredRequest, batch: Bool, now: Date) throws -> StructuredResult {
        throw ProviderError.invalidRequest
    }
}