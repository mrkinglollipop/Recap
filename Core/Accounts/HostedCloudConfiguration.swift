import Foundation
import GRDB

/// A build must opt in to both the endpoint and the approved disclosure. In particular, a development
/// endpoint by itself cannot accidentally enable enrollment in an otherwise ordinary build.
struct HostedCloudConfiguration {
    let origin: URL
    let processingDisclosure: String

    init?(info: [String: Any] = Bundle.main.infoDictionary ?? [:]) {
        guard info["RecapSignInWithApple"] as? Bool == true,
              let address = info["RecapHostedURL"] as? String, !address.isEmpty,
              let host = RecapServerChoice.normalized(address), let origin = URL(string: "https://" + host),
              let disclosure = (info["RecapHostedProcessingDisclosure"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !disclosure.isEmpty else { return nil }
        self.origin = origin
        self.processingDisclosure = disclosure
    }

    /// Validate locally without altering the code's case or treating it as an endpoint.
    static func invitationCode(_ typed: String) -> String? {
        let code = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...128).contains(code.utf8.count),
              code.utf8.allSatisfy({ (33...126).contains($0) }) else { return nil }
        return code
    }
}

enum HostedCloudEligibility {
    /// A chosen but not yet signed-in server and a profile waiting for restore are both bindings.
    static func mayJoin(server: RecapServerChoice.State, hasSession: Bool, hasProfile: Bool) -> Bool {
        server == .build && !hasSession && !hasProfile
    }
}

/// Recap Cloud never accepts material from an older, private, or forgotten conversation.
struct HostedConversationEligibility {
    let joinedAt: Int64

    static let beforeJoinNotice = "Conversations from before you joined Recap Cloud aren’t included."
    static let privateNotice = "Private or forgotten conversations aren’t included in Recap Cloud."

    // `c` is the conversation. Forgotten spans only cover their recording lane.
    static let eligibleConversationSQL = """
        c.state!='merged' AND c.start_time>:joinedAt
        AND (c.import_id IS NULL OR EXISTS(SELECT 1 FROM outside_import i
             WHERE i.id=c.import_id AND i.time_known=1 AND i.recorded_at>:joinedAt))
        AND NOT EXISTS(SELECT 1 FROM rule_processing_interval r WHERE r.private_level IS NOT NULL
                       AND r.start_time<=c.end_time AND (r.end_time IS NULL OR r.end_time>c.start_time))
        AND NOT EXISTS(SELECT 1 FROM forgotten_range f JOIN segment s ON s.id=f.segment_id
                       WHERE s.import_id IS c.import_id AND f.start_time<=c.end_time AND f.end_time>c.start_time)
        """

    func includes(_ db: Database, conversation id: Int64) throws -> Bool {
        try Bool.fetchOne(db, sql: "SELECT \(Self.eligibleConversationSQL) FROM conversation c WHERE id=:id",
                          arguments: ["joinedAt": joinedAt, "id": id]) == true
    }

    func includes(_ db: Database, _ inputs: ProcessingQueue.Inputs) throws -> Bool {
        guard inputs.isAfter(joinedAt), !inputs.spans.isEmpty || !inputs.segmentSpans.isEmpty else { return false }
        for span in inputs.spans {
            if try !safeSpan(db, start: span[0], end: span[1], segment: nil) { return false }
        }
        for span in inputs.segmentSpans {
            if try !safeSpan(db, start: span[1], end: span[2], segment: span[0]) { return false }
        }
        return true
    }

    func safeSpan(_ db: Database, start: Int64, end: Int64, segment: Int64?) throws -> Bool {
        guard start > joinedAt, end >= start, try !RuleProcessingIntervals.policy(db, start: start, end: end).isKeptPrivate else { return false }
        let lane: Int64?
        if let segment {
            guard let row = try Row.fetchOne(db, sql: "SELECT import_id FROM segment WHERE id=?", arguments: [segment]) else { return false }
            lane = row["import_id"]
            if let lane {
                guard try Bool.fetchOne(db, sql: """
                    SELECT time_known=1 AND recorded_at>? FROM outside_import WHERE id=?
                    """, arguments: [joinedAt, lane]) == true else { return false }
            }
        } else { lane = nil }
        return try Bool.fetchOne(db, sql: """
            SELECT NOT EXISTS(SELECT 1 FROM forgotten_range f JOIN segment s ON s.id=f.segment_id
              WHERE s.import_id IS ? AND f.start_time<=? AND f.end_time>?)
            AND NOT EXISTS(SELECT 1 FROM conversation c WHERE c.import_id IS ? AND c.state!='merged'
              AND c.start_time<=? AND c.end_time>=? AND \(RuleProcessingIntervals.privateConversationSQL))
            """, arguments: [lane, end, start, lane, end, start]) == true
    }
}
