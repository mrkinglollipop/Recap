import CryptoKit
import Foundation
import GRDB

/// Durable identity of a first recap the phone prepared for the server. The local job and attempt
/// rows still own the recap. No provider key, photo bytes or wire body is stored in this journal.
struct ServerFirstRecapHandoff: Codable, Equatable {
    static let maximumAge: Int64 = 3 * 86_400_000 // first_recap_requests.MAX_QUEUE_AGE_MS

    struct Credential: Codable, Equatable {
        let provider: ProcessingProvider
        let account: String?
        private let authenticationCode: Data?

        init(request: URLRequest, provider: ProcessingProvider, account: String?, secret: SymmetricKey) throws {
            let key: String
            if provider == .anthropic, let header = request.value(forHTTPHeaderField: "x-api-key") {
                key = header
            } else if let header = request.value(forHTTPHeaderField: "Authorization"), header.hasPrefix("Bearer ") {
                key = String(header.dropFirst("Bearer ".count))
            } else { throw ProviderError.authentication }
            self.provider = provider
            self.account = account
            let signingKey = ServerFirstRecapSecretStore.authenticationKey(secret, for: .credential)
            authenticationCode = Data(HMAC<SHA256>.authenticationCode(for: Data(key.utf8), using: signingKey))
        }

        func matches(_ keys: ProviderKeyStoring, secret: SymmetricKey) throws -> Bool {
            let key: String?
            if let account, provider.hasAccounts { key = try keys.readAccountKey(account: account, vendor: provider) }
            else { key = try keys.read(for: provider) }
            guard let key, let authenticationCode else { return false }
            let signingKey = ServerFirstRecapSecretStore.authenticationKey(secret, for: .credential)
            return HMAC<SHA256>.isValidAuthenticationCode(authenticationCode, authenticating: Data(key.utf8), using: signingKey)
        }
    }

    struct Part: Codable, Equatable {
        let jobID: Int64
        let attemptID: Int64
        let requestDigest: String
        let envelopeAuthenticationCode: Data?
    }

    let id: UUID
    let accountID: String
    let generation: String
    let reference: ServerFirstRecapReference
    let parts: [Part]
    let credentials: [Credential]?
    let alternateCredentials: [Credential]?

    enum Disposition: Equatable { case waiting, cancel, acknowledge }
    enum Failure: String, Equatable {
        case unconfirmed = "server_send_unconfirmed"
        case expired = "server_handoff_expired"
        case writerChanged = "server_writer_changed"
        case writerUnconfirmed = "server_writer_unconfirmed"
        case notText = "server_not_text"

        var mayHaveBeenCharged: Bool { self == .unconfirmed || self == .writerUnconfirmed }
    }

    static func migrate(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE server_first_recap_handoff (
                id TEXT PRIMARY KEY NOT NULL,
                generation TEXT NOT NULL UNIQUE,
                body BLOB NOT NULL
            );
            """)
    }

    static func migrateExpiryAndAuthentication(_ db: Database) throws {
        try db.execute(sql: "ALTER TABLE server_first_recap_handoff ADD COLUMN expires_at INTEGER NOT NULL DEFAULT 0")
        for entry in try all(db) {
            let started = try entry.parts.compactMap { part in
                try Int64.fetchOne(db, sql: "SELECT started_at FROM job_attempt WHERE id=? AND job_id=?",
                                   arguments: [part.attemptID, part.jobID])
            }.min()
            // Re-encode without the old key and envelope hashes. Legacy records cannot authenticate.
            try db.execute(sql: "UPDATE server_first_recap_handoff SET body=?,expires_at=? WHERE id=?",
                           arguments: [try JSONEncoder().encode(entry), started.map { $0 + maximumAge } ?? 0, entry.id.uuidString])
        }
    }

    /// Reserve the remote ID before uploading anything. Repeating the same reservation after a process
    /// restart reuses the ID. A different request must first settle or cancel that reservation.
    static func reserve(_ db: Database, accountID: String, job: ProcessingQueue.Job,
                        prepared: [ProcessingQueue.Prepared], requestBodies: [Data], envelopeAuthenticationCodes: [Data]? = nil,
                        credentials: [Credential]? = nil, alternateCredentials: [Credential]? = nil) throws -> Self? {
        guard prepared.count == job.parts, !prepared.isEmpty,
              envelopeAuthenticationCodes == nil || envelopeAuthenticationCodes?.count == prepared.count,
              let reference = try ServerFirstRecapReference.make(db, job: job, requestBodies: requestBodies) else { return nil }
        var parts: [Part] = []
        var expiry = Int64.max
        for (index, part) in prepared.enumerated() {
            guard let row = try Row.fetchOne(db, sql: """
                SELECT j.request_body,a.started_at FROM job j JOIN job_attempt a ON a.job_id=j.id
                WHERE j.id=? AND a.id=? AND a.ended_at IS NULL AND j.generation=? AND j.target=? AND j.desired=1
                  AND j.state='sending' AND j.part=? AND j.parts=? AND j.input_rev=?
                """, arguments: [part.jobID, part.attemptID, job.generation, job.target, index + 1, job.parts, job.inputRev]),
                  let body: Data = row["request_body"] else { return nil }
            expiry = min(expiry, (row["started_at"] as Int64) + maximumAge)
            parts.append(Part(jobID: part.jobID, attemptID: part.attemptID, requestDigest: digest(body),
                              envelopeAuthenticationCode: envelopeAuthenticationCodes?[index]))
        }
        if let existing = try load(db, generation: job.generation) {
            guard existing.accountID == accountID, existing.reference == reference,
                  existing.parts == parts, existing.credentials == credentials,
                  existing.alternateCredentials == alternateCredentials else { return nil }
            return existing
        }
        let entry = Self(id: UUID(), accountID: accountID, generation: job.generation,
                         reference: reference, parts: parts, credentials: credentials, alternateCredentials: alternateCredentials)
        try db.execute(sql: "INSERT INTO server_first_recap_handoff(id,generation,body,expires_at) VALUES(?,?,?,?)",
                       arguments: [entry.id.uuidString, entry.generation, try JSONEncoder().encode(entry), expiry])
        // From here a crash is a handoff for reconciliation, never "local preparation only" (#942 item 5).
        for part in parts {
            try ProcessingQueue.clearStaging(db, attempt: part.attemptID)
            // This attempt may be a server purchase, so it can fence the conversation.
            try db.execute(sql: "UPDATE job_attempt SET server_purchase=1 WHERE id=?", arguments: [part.attemptID])
        }
        return entry
    }

    static func load(_ db: Database, generation: String) throws -> Self? {
        guard let data = try Data.fetchOne(db, sql: "SELECT body FROM server_first_recap_handoff WHERE generation=?",
                                           arguments: [generation]) else { return nil }
        return try JSONDecoder().decode(Self.self, from: data)
    }

    static func all(_ db: Database) throws -> [Self] {
        try Data.fetchAll(db, sql: "SELECT body FROM server_first_recap_handoff ORDER BY rowid").map {
            try JSONDecoder().decode(Self.self, from: $0)
        }
    }

    static func invalidated(_ db: Database) throws -> [UUID] {
        try all(db).compactMap { entry in
            try entry.disposition(db, accountID: entry.accountID) == .cancel ? entry.id : nil
        }
    }

    static func expired(_ db: Database, at stamp: Int64) throws -> [Self] {
        try Data.fetchAll(db, sql: "SELECT body FROM server_first_recap_handoff WHERE expires_at<=?", arguments: [stamp]).map {
            try JSONDecoder().decode(Self.self, from: $0)
        }
    }

    func remove(_ db: Database) throws {
        try db.execute(sql: "DELETE FROM server_first_recap_handoff WHERE id=?", arguments: [id.uuidString])
    }

    func matchesEnvelopes(_ envelopes: [Data], secret: SymmetricKey) -> Bool {
        let key = ServerFirstRecapSecretStore.authenticationKey(secret, for: .envelope)
        return parts.count == envelopes.count && zip(parts, envelopes).allSatisfy { part, envelope in
            guard let code = part.envelopeAuthenticationCode else { return false }
            return HMAC<SHA256>.isValidAuthenticationCode(code, authenticating: envelope, using: key)
        }
    }

    /// Read inside the caller's result transaction. The posted identity must agree with the
    /// reservation and the reservation must still describe the phone's outstanding inputs.
    func accepts(_ db: Database, _ remote: ServerProcessingWire.FirstRecapJob, accountID: String) throws -> Bool {
        guard remote.state == "ready", remote.jobId == id.uuidString.lowercased(),
              remote.libraryId == reference.libraryID, remote.conversationId == reference.conversationID,
              remote.inputSha256 == reference.inputSHA256 else { return false }
        return try disposition(db, accountID: accountID) == .waiting
    }

    func disposition(_ db: Database, accountID: String, recordsProviderRefusals: Bool = true) throws -> Disposition {
        guard self.accountID == accountID, try ServerFirstRecapReference.libraryID(db) == reference.libraryID,
              try Self.load(db, generation: generation) == self else { return .cancel }
        // The existing apply writes a run for every part in its recap transaction. Acknowledgement
        // can be retried after a crash, regardless of later changes to the selected provider.
        var applied = true
        for part in parts {
            if try Bool.fetchOne(db, sql: """
                SELECT EXISTS(SELECT 1 FROM run r JOIN job_attempt a ON a.job_id=r.job_id
                              WHERE r.job_id=? AND r.applied=1 AND a.id=? AND a.outcome='ok'
                                AND NOT EXISTS(SELECT 1 FROM job_attempt newer WHERE newer.job_id=r.job_id AND newer.id>a.id))
                """, arguments: [part.jobID, part.attemptID]) != true { applied = false; break }
        }
        if applied { return .acknowledge }
        // A reply cut short at the output limit settles the part on this phone: the cost is recorded and the part is queued
        // with a doubled cap. Its server copy is no longer needed. Otherwise `prepare` skips the generation until the handoff
        // expires. This applies only to single-part generations, matching `ProcessingQueue.receive`: multi-part generations
        // keep their fence and handoff.
        if parts.count == 1, try parts.contains(where: { try Bool.fetchOne(db, sql: """
                SELECT EXISTS(SELECT 1 FROM job_attempt WHERE id=? AND job_id=? AND ended_at IS NOT NULL AND outcome='incomplete')
                """, arguments: [$0.attemptID, $0.jobID]) == true }),
           try parts.allSatisfy({ try Bool.fetchOne(db, sql: """
                SELECT EXISTS(SELECT 1 FROM job_attempt a JOIN job j ON j.id=a.job_id
                  WHERE a.id=? AND a.job_id=? AND a.ended_at IS NOT NULL AND (a.outcome='incomplete'
                    OR (a.outcome='ok' AND (j.state='received' OR EXISTS(SELECT 1 FROM run r WHERE r.job_id=j.id AND r.applied=1)))))
                """, arguments: [$0.attemptID, $0.jobID]) == true }) {
            return .acknowledge
        }

        guard try Bool.fetchOne(db, sql: """
            SELECT EXISTS(SELECT 1 FROM conversation c WHERE c.id=? AND c.state='closed' AND
              NOT EXISTS(SELECT 1 FROM summary s WHERE s.scope='conversation' AND s.scope_key=CAST(c.id AS TEXT)))
            """, arguments: [reference.conversationID]) == true else { return .cancel }
        var allRefused = !parts.isEmpty
        let refusalColumn = recordsProviderRefusals ? "a.server_refused" : "0"
        for part in parts {
            guard let row = try Row.fetchOne(db, sql: """
                SELECT j.request_body,\(refusalColumn) AS server_refused FROM job j JOIN conversation c ON c.id=CAST(j.target AS INTEGER)
                JOIN job_attempt a ON a.job_id=j.id AND a.id=?
                WHERE j.id=? AND j.generation=? AND j.desired=1 AND j.input_rev=c.transcript_rev AND j.purge_files=0
                  AND ((j.state='sending' AND a.ended_at IS NULL) OR (j.state='received' AND a.outcome='ok')
                       OR (\(refusalColumn)=1 AND a.outcome='error'))
                  AND NOT EXISTS(SELECT 1 FROM job_attempt newer WHERE newer.job_id=j.id AND newer.id>a.id)
                """, arguments: [part.attemptID, part.jobID, generation]), let body: Data = row["request_body"],
                  Self.digest(body) == part.requestDigest else { return .cancel }
            if (row["server_refused"] as Int) == 0 { allRefused = false }
        }
        return allRefused ? .acknowledge : .waiting
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
