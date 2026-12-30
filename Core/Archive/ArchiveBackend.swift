import Foundation
import GRDB

// Rows retain their store when the person changes the audio destination later.
enum StoreKind: String, Codable { case linode, icloud, r2 }
enum StoreStatus: String, Codable { case ready, signedOut, notWriter, full, proofRequired, verificationFailed, credentialsRefused, wrongBucket, unreachable, keyUnavailable }
struct ObjectDigest: Equatable { let size: Int64; let sha256: String; var md5: String? = nil }
enum PutOutcome { case started(transportID: String?), alreadyExists }
enum VerifyOutcome { case match, mismatch, missing }
enum ListOrder: String { case ascending = "asc", descending = "desc" }
enum ArchiveBackendError: Error, Equatable { case refused(Int, String), response, mismatch, unavailable }
struct BackendEvent { let objectKey: String; let error: (any Error)? }
struct ArchiveObjectRow: FetchableRecord {
    let id: Int64; let kind: String; let objectKey: String; let state: String
    let store: StoreKind; let ordinal: UInt8; let digest: ObjectDigest?
    let first: Int64?; let last: Int64?; let segmentID: Int64?; let forgetMark: Int64?
    let attempts: Int; let nextAttempt: Int64?; let transportID: String?
    init(row: Row) {
        id = row["id"]; kind = row["kind"]; objectKey = row["object_key"]; state = row["state"]
        store = StoreKind(rawValue: row["store"])!; ordinal = row["key_id"]
        if let size: Int64 = row["cipher_size"], let sha: String = row["cipher_sha256"] {
            digest = ObjectDigest(size: size, sha256: sha, md5: row["cipher_md5"])
        } else { digest = nil }
        first = row["first_action_id"]; last = row["last_action_id"]; segmentID = row["segment_id"]
        forgetMark = row["forget_mark"]; attempts = row["attempts"]; nextAttempt = row["next_attempt_at"]; transportID = row["transport_id"]
    }
}
@MainActor protocol ArchiveBackend: AnyObject {
    var kind: StoreKind { get }
    var events: AsyncStream<BackendEvent> { get }
    func status() async -> StoreStatus
    func put(objectKey: String, file: URL, digest: ObjectDigest, keyID: Data) async throws -> PutOutcome
    func verify(objectKey: String, expected: ObjectDigest) async throws -> VerifyOutcome
    func get(objectKey: String, into tmp: URL) async throws -> ObjectDigest
    func list(prefix: String, after: String?, order: ListOrder) async throws -> (items: [(key: String, size: Int64)], next: String?)
    func delete(objectKey: String) async throws -> Bool
    func reconcile(inFlight: [ArchiveObjectRow]) async throws
}
@MainActor struct ArchiveRouter {
    let backends: [StoreKind: any ArchiveBackend]
    func backend(for row: ArchiveObjectRow) throws -> any ArchiveBackend {
        guard let backend = backends[row.store] else { throw ArchiveBackendError.unavailable }; return backend
    }
    static func store(kind: String, audioStore: String?) throws -> StoreKind {
        if kind == "db" || kind == "journal" { return .linode }
        guard kind == "audio", let audioStore, let store = StoreKind(rawValue: audioStore), store != .linode else {
            throw ArchiveBackendError.unavailable
        }
        return store
    }
}
struct ArchiveAccountEvent: Codable, Equatable, Identifiable {
    let id: Int64; let kind: String; let at: Int64; let deviceLabel: String; let method: String?
}
struct ArchiveAccountState: Decodable {
    let accountId: String; let epoch: String; let writer: Bool; let events: [ArchiveAccountEvent]
}
