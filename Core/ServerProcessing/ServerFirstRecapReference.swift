import CryptoKit
import Foundation
import GRDB

/// The phone names the result it is allowed to accept. A restore starts a new namespace even
/// if the restored database has the same conversation IDs and transcript revisions.
struct ServerFirstRecapReference: Codable, Equatable {
    private static let libraryKey = "processing.firstRecapLibrary"
    let libraryID: String
    let conversationID: Int64
    let inputSHA256: String

    enum CodingKeys: String, CodingKey {
        case libraryID = "library_id"
        case conversationID = "conversation_id"
        case inputSHA256 = "input_sha256"
    }

    static func libraryID(_ db: Database) throws -> String? {
        if let restored = try String.fetchOne(db, sql: "SELECT value FROM setting WHERE key=?", arguments: [libraryKey]) {
            return restored
        }
        return try ServerProcessingSchema.libraryID(db)
    }

    /// The library to ask the server about this phone's purchases: nil after a restore, when attempts in this
    /// database may have been made under the earlier namespace, so the answer must cover every library.
    static func purchaseLibrary(_ db: Database) throws -> String? {
        guard try String.fetchOne(db, sql: "SELECT value FROM setting WHERE key=?", arguments: [libraryKey]) == nil else { return nil }
        return try ServerProcessingSchema.libraryID(db)?.lowercased()
    }

    static func resetForRestore(_ db: Database) throws {
        try db.execute(sql: "INSERT INTO setting(key,value) VALUES(?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value",
                       arguments: [libraryKey, UUID().uuidString.lowercased()])
    }

    /// Pass the ordered, final provider request bodies, after the phone has attached its photos.
    /// Keep the same reference for repeat submissions of that input. An existing written recap
    /// is ineligible, even if a local action queued a new extraction.
    static func make(_ db: Database, job: ProcessingQueue.Job, requestBodies: [Data]) throws -> Self? {
        guard let id = Int64(job.target), requestBodies.count == job.parts,
              let library = try libraryID(db), try isEligible(db, job: job) else { return nil }
        var hash = SHA256()
        var identity = Data()
        identity.appendInteger(id)
        identity.appendInteger(job.inputRev)
        identity.append(Data(job.generation.utf8))
        hash.update(data: identity)
        for body in requestBodies {
            var length = Data()
            length.appendInteger(UInt64(body.count))
            hash.update(data: length)
            hash.update(data: body)
        }
        return Self(libraryID: library, conversationID: id, inputSHA256: hash.finalize().map { String(format: "%02x", $0) }.joined())
    }

    static func isEligible(_ db: Database, job: ProcessingQueue.Job) throws -> Bool {
        guard job.kind == "extract", job.provider != ProcessingProvider.ownModel.rawValue, job.desired, !["ask", "improve", "owner_update"].contains(job.reason),
              let id = Int64(job.target) else { return false }
        return try Bool.fetchOne(db, sql: """
                SELECT EXISTS(SELECT 1 FROM conversation c JOIN job j ON j.id=? AND j.desired=1 AND j.input_rev=c.transcript_rev
                  WHERE c.id=? AND c.state='closed' AND c.transcript_rev=?
                  AND NOT EXISTS(SELECT 1 FROM summary s WHERE s.scope='conversation' AND s.scope_key=?))
                """, arguments: [job.id, id, job.inputRev, job.target]) == true
    }
}
