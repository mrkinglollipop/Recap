import Foundation
import CryptoKit
import GRDB
@testable import Recap

/// The minimal in-memory conformance to the K2a seam: add-only items, keyed as addendum 3.6 names them.
final class InMemoryRecoveryKeys: RecoveryKeyItems {
    var synced: [String: Data] = [:]
    var device: [String: Data] = [:]
    var candidates: [String: Data] = [:]
    var profileID: String?
    var readError: Error?
    private func name(_ account: String, _ key: String) -> String { "recap.account-key.\(account).\(key)" }

    func readKeyBytes(accountID: String, keyID: String) throws -> Data? {
        if let readError { throw readError }
        return synced[name(accountID, keyID)] ?? device[name(accountID, keyID) + ".device"]
    }
    func addDevice(accountID: String, keyID: String, ordinal: Int = 1, key: Data) throws {
        let item = name(accountID, keyID) + ".device"
        guard device[item] == nil else { throw ArchiveKeychainError.duplicateItem }
        device[item] = key
    }
    func addSynced(accountID: String, keyID: String, ordinal: Int = 1, key: Data) throws {
        let item = name(accountID, keyID)
        guard synced[item] == nil else { throw ArchiveKeychainError.duplicateItem }
        synced[item] = key
    }
    func addCandidate(accountID: String, keyID: String, ordinal: Int, key: Data) throws {
        guard candidates[keyID] == nil else { throw ArchiveKeychainError.duplicateItem }
        candidates[keyID] = key
    }
    func readCandidate(accountID: String, keyID: String) throws -> Data? { candidates[keyID] }
    func readProfileID() throws -> String? { profileID }
    func addProfileID(_ id: String) throws {
        guard profileID == nil else { throw ArchiveKeychainError.duplicateItem }
        profileID = id
    }
}

/// The server's registry and recovery rules (server/recap_server/registry.py), in memory, with failure injection.
final class FakeRecoveryServer: RecoveryServer {
    struct Key { var keyId: String; var ordinal: Int; var anchored: Bool; var superseded = false }
    var keyRows: [Key] = []
    var objectCounts: [String: Int] = [:]
    var revision = 0
    var lastOpID: String?
    var changedAt: Int64?
    var wraps: [String: (codeId: String, wrap: Data)] = [:]
    var links: [String: (newer: String, link: Data)] = [:]
    var objects: [String: Data] = [:]
    var writer = true
    var freshProof = false
    /// Every call fails with `.offline`.
    var offline = false
    /// The named call's next attempt runs on the server, then its answer is lost.
    var loseAnswer: Set<String> = []
    /// The named call's next attempt fails before reaching the server.
    var failBefore: [String: RecoveryServerError] = [:]
    var calls: [String] = []
    var puts: [RecoveryWrapBody] = []

    private func enter(_ name: String) throws {
        calls.append(name)
        if offline { throw RecoveryServerError.offline }
        if let error = failBefore.removeValue(forKey: name) { throw error }
    }
    private func leave(_ name: String) throws { if loseAnswer.remove(name) != nil { throw RecoveryServerError.offline } }
    private var current: String? { keyRows.filter { !$0.superseded }.max { $0.ordinal < $1.ordinal }?.keyId }

    func keys(token: String) async throws -> RecoveryServerKeyList {
        try enter("keys")
        return RecoveryServerKeyList(
            keys: keyRows.map { RecoveryServerKey(keyId: $0.keyId, ordinal: $0.ordinal, anchored: $0.anchored, superseded: $0.superseded) },
            current: current, objects: objectCounts.sorted { $0.key < $1.key }.map { .init(keyId: $0.key, count: $0.value) })
    }
    func recovery(token: String) async throws -> RecoveryServerState {
        try enter("recovery")
        return RecoveryServerState(revision: revision, changedAt: changedAt, wraps: wraps.sorted { $0.key < $1.key }.map {
            RecoveryServerWrap(keyId: $0.key, codeId: $0.value.codeId, wrap: $0.value.wrap.base64EncodedString()) })
    }
    private func store(keyID: String, codeID: String, wrap: Data, op: String) {
        wraps[keyID] = (codeID, Data(wrap)); revision += 1; lastOpID = op; changedAt = 1_000 + Int64(revision)
        if let index = keyRows.firstIndex(where: { $0.keyId == keyID }) { keyRows[index].anchored = true }
    }
    func putRecovery(token: String, keyID: String, body: RecoveryWrapBody) async throws -> Int {
        try enter("putRecovery"); puts.append(body)
        if lastOpID == body.opId { try leave("putRecovery"); return revision }
        guard revision == body.expectedRevision else { throw RecoveryServerError.revisionChanged }
        if revision > 0 { guard freshProof else { throw RecoveryServerError.proofNeeded } }
        else { guard writer else { throw RecoveryServerError.notWriter } }
        guard let row = keyRows.first(where: { $0.keyId == keyID }) else { throw RecoveryServerError.unknownKey }
        guard !row.superseded else { throw RecoveryServerError.keySuperseded }
        store(keyID: keyID, codeID: body.codeId, wrap: Data(base64Encoded: body.wrap)!, op: body.opId)
        try leave("putRecovery")
        return revision
    }
    func startFresh(token: String, body: StartFreshBody) async throws -> StartFreshReply {
        try enter("startFresh")
        if let row = keyRows.first(where: { $0.keyId == body.keyId }) {
            if wraps[body.keyId]?.codeId == body.codeId { try leave("startFresh"); return StartFreshReply(keyId: row.keyId, ordinal: row.ordinal, revision: revision) }
            throw RecoveryServerError.revisionChanged
        }
        guard freshProof else { throw RecoveryServerError.proofNeeded }
        guard current == body.after else { throw RecoveryServerError.revisionChanged }
        guard revision == body.expectedRevision else { throw RecoveryServerError.revisionChanged }
        let ordinal = (keyRows.map(\.ordinal).max() ?? 0) + 1
        keyRows.append(Key(keyId: body.keyId, ordinal: ordinal, anchored: false))
        store(keyID: body.keyId, codeID: body.codeId, wrap: Data(base64Encoded: body.wrap)!, op: body.opId)
        try leave("startFresh")
        return StartFreshReply(keyId: body.keyId, ordinal: ordinal, revision: revision)
    }
    func putLink(token: String, body: KeyLinkBody) async throws {
        try enter("putLink")
        links[body.olderKeyId] = (body.newerKeyId, Data(base64Encoded: body.link)!)
        if wraps[body.newerKeyId] != nil { wraps[body.olderKeyId] = nil }
    }
    func getObject(token: String, objectKey: String) async throws -> Data? { try enter("get " + objectKey); return objects[objectKey] }
    func putMeta(token: String, objectKey: String, body: Data, keyID: String) async throws -> MetaPutOutcome {
        try enter("putMeta")
        guard writer else { throw RecoveryServerError.notWriter }
        guard keyRows.contains(where: { $0.keyId == keyID && !$0.superseded }) else { throw RecoveryServerError.unknownKey }
        if objects[objectKey] != nil { return .exists }
        objects[objectKey] = body
        return .created
    }
    func headMeta(token: String, objectKey: String) async throws -> String? {
        try enter("headMeta")
        return objects[objectKey].map { SHA256.hash(data: $0).map { String(format: "%02x", $0) }.joined() }
    }
    func claimWriter(token: String) async throws {
        try enter("claimWriter")
        guard freshProof else { throw RecoveryServerError.proofNeeded }
        writer = true
    }
    func proofNonce(token: String) async throws -> AppleNonce { try enter("proofNonce"); return AppleNonce(nonce: "fixture-proof-nonce", expiresAt: .max) }
    func proveWithApple(token: String, identityToken: String, nonce: String, user: String) async throws {
        try enter("proveWithApple"); freshProof = true
    }
}

/// One account with key 1 set up on "the old phone": its key, profile id, `meta/profile.rcp` and (optionally) a code.
struct RecoveryWorld {
    let account = RecoveryAccount(token: "fixture-session", accountID: "6f1c2d3e-0000-4000-8000-00000000abcd")
    let server = FakeRecoveryServer()
    let key1 = Data((0..<32).map { UInt8($0) })
    let key1ID = String(repeating: "1", count: 32)
    let profileID = String(repeating: "a", count: 32)
    var oldCode: AccountRecoveryCode?

    init(withCode: Bool = true, objects: Int = 1_240) throws {
        server.keyRows = [.init(keyId: key1ID, ordinal: 1, anchored: true)]
        server.objectCounts[key1ID] = objects
        let master = try ArchiveMasterKey(keyData: key1, profileID: profileID, keyID: 1)
        server.objects[ArchiveProfileRecord.objectKey] = ArchiveProfileRecord(masterKey: master).encoded
        if withCode {
            let code = try AccountRecoveryCode.generate()
            let codeID = try AccountRecoveryWrap.newID()
            server.wraps[key1ID] = (codeID, try AccountRecoveryWrap.seal(key: key1, code: code, accountID: account.accountID,
                                                                         keyID: key1ID, codeID: codeID))
            server.revision = 1; server.changedAt = 500
            oldCode = code
        }
    }

    /// A phone: a database and key items. `holdingKey` puts key 1 and a profile row on it (the old phone).
    func phone(holdingKey: Bool, profileRow: Bool? = nil, now: Int64 = 1_731_400_000_000) throws
        -> (service: AccountRecoveryService, keys: InMemoryRecoveryKeys, db: RecapDatabase) {
        let db = try RecapDatabase(path: ":memory:")
        let keys = InMemoryRecoveryKeys()
        if profileRow ?? holdingKey {
            try db.queue.write { db in
                try db.execute(sql: """
                    INSERT INTO profile(id, uid, display_name, color, created_at, account_id, account_key_id, key_id)
                    VALUES (1, ?, 'Mark', 'Cyan', 0, ?, ?, 1)
                    """, arguments: [profileID, account.accountID, key1ID])
            }
        }
        if holdingKey {
            keys.profileID = profileID
            try keys.addDevice(accountID: account.accountID, keyID: key1ID, key: key1)
            try keys.addSynced(accountID: account.accountID, keyID: key1ID, key: key1)
        }
        return (AccountRecoveryService(server: server, keys: keys, database: db, now: { now }), keys, db)
    }

    /// Whether `code` opens the server's wrap for `keyID` to `key`.
    func opens(_ code: AccountRecoveryCode?, keyID: String? = nil, key: Data? = nil) -> Bool {
        let keyID = keyID ?? key1ID
        guard let code, let stored = server.wraps[keyID],
              let opened = try? AccountRecoveryWrap.open(stored.wrap, code: code, accountID: account.accountID,
                                                         keyID: keyID, codeID: stored.codeId) else { return false }
        return opened == (key ?? key1)
    }
}
