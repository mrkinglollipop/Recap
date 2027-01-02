import Foundation

enum HostedCloudFeature: String, CaseIterable, Hashable {
    case audio, recap, ask, summary

    static let monthly: [Self] = [.audio, .recap, .ask]
}

/// The usage snapshot is read-only. Admission and reset decisions ultimately come from the server.
struct HostedCloudUsage: Decodable, Equatable {
    struct Allowance: Decodable, Equatable {
        let used: Int64
        let reserved: Int64
        let limit: Int64
        let resetAt: Int64?

        /// Subtract separately to avoid overflow when a response has a large hold or an exhausted bucket.
        var remaining: Int64 { max(0, max(0, limit - used) - reserved) }
        var fractionUsed: Double { limit == 0 ? 1 : Double(limit - remaining) / Double(limit) }

        private enum CodingKeys: String, CodingKey { case used, reserved, limit, resetAt = "reset_at_ms" }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            used = try values.decode(Int64.self, forKey: .used)
            reserved = try values.decode(Int64.self, forKey: .reserved)
            limit = try values.decode(Int64.self, forKey: .limit)
            resetAt = try values.decodeIfPresent(Int64.self, forKey: .resetAt)
            guard used >= 0, reserved >= 0, limit >= 0 else {
                throw DecodingError.dataCorruptedError(forKey: .limit, in: values, debugDescription: "Negative hosted allowance")
            }
        }
    }

    struct RequestLimit: Decodable, Equatable {
        let maxBodyBytes: Int
        let maxPartBytes: Int
        let maxInputTokens: Int
        let maxOutputTokens: Int
        let maxParts: Int

        private enum CodingKeys: String, CodingKey {
            case maxBodyBytes = "max_body_bytes", maxPartBytes = "max_part_bytes", maxInputTokens = "max_input_tokens"
            case maxOutputTokens = "max_output_tokens", maxParts = "max_parts"
        }

        var usable: Bool { maxBodyBytes > 0 && maxPartBytes > 0 && maxInputTokens > 0 && maxOutputTokens > 0 && maxParts > 0 }
    }

    enum Status: Equatable {
        case unavailable, available, near, paused(resetAt: Int64?), servicePaused, ended
    }

    let features: Set<String>
    private let stopReason: String?
    /// The end of the free period advertised by the server, when one is configured.
    let membershipEndsAt: Int64?
    private let requestLimits: [String: RequestLimit]
    private let audio: Allowance
    private let recap: Allowance
    private let ask: Allowance
    private let summary: Allowance

    private enum CodingKeys: String, CodingKey {
        case features, stopReason = "stop_reason", membershipEndsAt = "membership_ends_at_ms"
        case requestLimits = "request_limits", audio, recap, ask, summary
    }

    var membershipEnded: Bool { stopReason == "membership-ended" }
    /// True for any operator or spending stop; a stop is not evidence that a feature stopped being offered.
    var stopped: Bool { stopReason != nil }

    func allowance(for feature: HostedCloudFeature) -> Allowance? {
        guard features.contains(feature.rawValue) else { return nil }
        switch feature {
        case .audio: return audio
        case .recap: return recap
        case .ask: return ask
        case .summary: return summary
        }
    }

    func requestLimit(for feature: HostedCloudFeature) -> RequestLimit? {
        guard features.contains(feature.rawValue), let value = requestLimits[feature.rawValue], value.usable else { return nil }
        return value
    }

    var monthlyResetAt: Int64? {
        let rows = HostedCloudFeature.monthly.compactMap(allowance(for:))
        guard let reset = rows.first?.resetAt, rows.allSatisfy({ $0.resetAt == reset }) else { return nil }
        return reset
    }

    func status(for feature: HostedCloudFeature) -> Status {
        // The end is final and distinct from the operator's pauses.
        if stopReason == "membership-ended" { return .ended }
        // An account-wide stop still explains itself when the server advertises no features.
        if stopReason != nil { return .servicePaused }
        guard let row = allowance(for: feature) else { return .unavailable }
        if row.remaining == 0 { return .paused(resetAt: row.resetAt) }
        return row.remaining <= row.limit / 5 ? .near : .available
    }
}
