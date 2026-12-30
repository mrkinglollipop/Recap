import Foundation
import Combine

/// These names are the durable adoption contract shared with K3 / A8a.
enum AccountKeyAdoptionState: Equatable { case none, candidate, registering, usable, waiting }
enum AccountKeyAdoptionFailure: Equatable { case keychain, connection, keyCheck }
enum AccountKeyAdoptionError: Error { case notUsable, profileMismatch }

@MainActor final class AccountKeyAdoption: ObservableObject {
    @Published private(set) var state: AccountKeyAdoptionState = .none
    @Published private(set) var failure: AccountKeyAdoptionFailure?
    @Published private(set) var busy = false
    private(set) var adopted: StoredAccountKey?
    private var checkedMaster: ArchiveMasterKey?
    private var generation = 0
    private var pending: StoredAccountKey?
    private let store: any AccountKeyStoring
    private let transport: any AccountKeyTransport
    private let now: () -> Int64
    private let makeKey: () throws -> Data
    private let makeID: () throws -> String
    init(store: any AccountKeyStoring, transport: any AccountKeyTransport,
         now: @escaping () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) },
         makeKey: @escaping () throws -> Data = ArchiveIdentity.newMasterKeyData,
         makeID: @escaping () throws -> String = ArchiveIdentity.newProfileID) {
        self.store = store; self.transport = transport; self.now = now; self.makeKey = makeKey; self.makeID = makeID
    }
    /// Every arrival, including every foreground/retry, must cross the key check again.
    func masterKey() throws -> ArchiveMasterKey {
        guard state == .usable, let checkedMaster else { throw AccountKeyAdoptionError.notUsable }
        return checkedMaster
    }
    func reset() { generation += 1; adopted = nil; checkedMaster = nil; pending = nil; state = .none; failure = nil }

    /// `boundKeyCheck` is independent profile proof for re-seed after server rollback; the id alone proves nothing.
    /// No profile is required on a new phone: the checked meta record supplies its add-only id.
    func arrive(session: AccountSession, profileID: String?, boundKeyID: String? = nil, boundKeyCheck: Data? = nil) async {
        guard !busy else { return }
        let attempt = generation
        busy = true; state = .none; failure = nil; checkedMaster = nil; adopted = nil
        defer { busy = false }
        do {
            let held: [StoredAccountKey]
            let candidates: [StoredAccountKey]
            do {
                held = try store.keys(accountID: session.accountID)
                candidates = try store.candidates(accountID: session.accountID)
                if let saved = try store.readProfileID(), let profileID, saved != profileID { throw AccountKeyAdoptionError.profileMismatch }
            } catch { failure = .keychain; return }
            let registry = try await transport.registry(token: session.token)
            guard attempt == generation else { return }
            // A promoted copy may survive a pause before anchoring. Supersede removes only its candidate.
            for candidate in candidates where registry.keys.contains(where: { $0.keyId == candidate.keyID && $0.superseded }) {
                try store.deleteCandidate(accountID: session.accountID, keyID: candidate.keyID)
                if pending?.keyID == candidate.keyID { pending = nil }
            }
            // A held key is never replaced with a freshly generated one, even after supersede/rollback.
            if let key = held.filter({ held in !registry.keys.contains { $0.keyId == held.keyID && $0.superseded } })
                .max(by: { $0.ordinal < $1.ordinal }) {
                let row = registry.keys.first { $0.keyId == key.keyID }
                if let row, row.ordinal != key.ordinal { failure = .keyCheck; state = .waiting; return }
                pending = candidates.first { $0.keyID == key.keyID }
                let ownCandidate = candidates.contains { $0.keyID == key.keyID && ArchiveIdentity.constantTimeEqual($0.bytes, key.bytes) }
                let hasLocalProof = boundKeyID == key.keyID && boundKeyCheck?.count == 16
                // A registry id alone is not a key check. A missing server object needs independent local proof.
                // Check before registering an arriving synced key or writing any copy.
                let master = try await checked(key, profileID: profileID,
                    allowMissing: ownCandidate || hasLocalProof, token: session.token, expectedCheck: hasLocalProof ? boundKeyCheck : nil)
                guard attempt == generation else { return }
                if row == nil {
                    let reply = try await transport.register(AccountKeyRegistration(keyId: key.keyID, supersedes: nil,
                        held: true, ordinal: key.ordinal), token: session.token)
                    guard reply.ordinal == key.ordinal else { throw AccountKeyServerError.response }
                }
                try await finish(key, master: master, session: session, attempt: attempt)
                return
            }
            if !held.isEmpty { state = .waiting; return }
            if let candidate = candidates.first(where: { candidate in !registry.keys.contains { $0.keyId == candidate.keyID && $0.superseded } }) ?? pending {
                pending = candidate
                try await registerCandidate(candidate, supersedes: registry.keys.first(where: { $0.keyId == registry.current && !$0.anchored && now() >= $0.registeredAt + 600_000 })?.keyId, profileID: profileID, session: session, attempt: attempt)
                return
            }
            if let current = registry.current {
                guard let row = registry.keys.first(where: { $0.keyId == current }) else { throw AccountKeyServerError.response }
                // Never supersede an anchored key; server enforces the time atomically.
                guard !row.anchored, now() >= row.registeredAt + 600_000 else { state = .waiting; return }
                guard let profileID, ArchiveIdentity.isValidProfileID(profileID) else { state = .waiting; return }
                let key = StoredAccountKey(accountID: session.accountID, keyID: try makeID(), ordinal: 1, bytes: try makeKey())
                pending = key
                try await registerCandidate(key, supersedes: current, profileID: profileID, session: session, attempt: attempt)
            } else {
                // Lost registry rows are still locked data. Never silently create a fresh archive over them.
                guard registry.objects.allSatisfy({ $0.count == 0 }), let profileID,
                      ArchiveIdentity.isValidProfileID(profileID) else { state = .waiting; return }
                let key = StoredAccountKey(accountID: session.accountID, keyID: try makeID(), ordinal: 1, bytes: try makeKey())
                pending = key
                try await registerCandidate(key, supersedes: registry.keys.first(where: { $0.keyId == registry.current && !$0.anchored && now() >= $0.registeredAt + 600_000 })?.keyId, profileID: profileID, session: session, attempt: attempt)
            }
        } catch AccountKeyServerError.refused(let reason) where reason == "conflict" || reason == "key-superseded" {
            guard attempt == generation else { return }
            do {
                if let pending { try store.deleteCandidate(accountID: session.accountID, keyID: pending.keyID) }
                pending = nil; state = .waiting
            } catch { failure = .keychain }
        } catch AccountKeyServerError.metaMismatch {
            guard attempt == generation else { return }
            state = .waiting; failure = .keyCheck
        } catch AccountKeyAdoptionError.profileMismatch {
            guard attempt == generation else { return }
            state = .waiting; failure = .keyCheck
        } catch is ArchiveKeychainError {
            guard attempt == generation else { return }
            failure = .keychain
        } catch {
            guard attempt == generation else { return }
            // No server answer is not a locked archive. Recording/local work remains available.
            failure = .connection
        }
    }
    private func registerCandidate(_ candidate: StoredAccountKey, supersedes: String?, profileID: String?, session: AccountSession, attempt: Int) async throws {
        state = .candidate
        try store.addCandidate(candidate) // Must land before any registration request, including retries.
        state = .registering
        let reply = try await transport.register(AccountKeyRegistration(keyId: candidate.keyID,
            supersedes: supersedes, held: nil, ordinal: nil), token: session.token)
        guard attempt == generation else { return }
        let key = StoredAccountKey(accountID: candidate.accountID, keyID: candidate.keyID, ordinal: reply.ordinal, bytes: candidate.bytes)
        let master = try await checked(key, profileID: profileID, allowMissing: true, token: session.token)
        try await finish(key, master: master, session: session, attempt: attempt)
    }
    private func checked(_ key: StoredAccountKey, profileID: String?, allowMissing: Bool, token: String, expectedCheck: Data? = nil) async throws -> ArchiveMasterKey {
        let objectKey = key.ordinal == 1 ? ArchiveProfileRecord.objectKey : "meta/keycheck-\(key.ordinal).rcp"
        if let data = try await transport.getMeta(objectKey, token: token) {
            guard let record = try? ArchiveProfileRecord(parsing: data) else { throw AccountKeyServerError.metaMismatch }
            if let profileID, record.profileID != profileID { throw AccountKeyServerError.metaMismatch }
            if let saved = try store.readProfileID(), saved != record.profileID { throw AccountKeyServerError.metaMismatch }
            let master = try ArchiveMasterKey(keyData: key.bytes, profileID: record.profileID, keyID: key.ordinal)
            guard expectedCheck.map({ ArchiveIdentity.constantTimeEqual($0, master.keyCheck) }) ?? true else { throw AccountKeyServerError.metaMismatch }
            guard record.isProven(by: master) else { throw AccountKeyServerError.metaMismatch }
            return master
        }
        guard allowMissing, let profileID else { throw AccountKeyServerError.metaMismatch }
        let master = try ArchiveMasterKey(keyData: key.bytes, profileID: profileID, keyID: key.ordinal)
        guard expectedCheck.map({ ArchiveIdentity.constantTimeEqual($0, master.keyCheck) }) ?? true else { throw AccountKeyServerError.metaMismatch }
        return master
    }
    private func finish(_ key: StoredAccountKey, master: ArchiveMasterKey, session: AccountSession, attempt: Int) async throws {
        guard attempt == generation else { return }
        // The device copy precedes all use, then sync. Neither operation ever replaces an item.
        try store.addDevice(key)
        do { try store.addSynced(key) }
        catch let error as ArchiveKeychainError where error.syncUnavailable {
            // Local encryption and recovery codes still work without iCloud Keychain.
            // Keep the device item; Settings reports the missing synced copy.
        }
        let objectKey = key.ordinal == 1 ? ArchiveProfileRecord.objectKey : "meta/keycheck-\(key.ordinal).rcp"
        // Existing checked meta needs no writer role on a restoring phone. New/resumed setup anchors immediately.
        let existing = try await transport.getMeta(objectKey, token: session.token)
        guard attempt == generation else { return }
        if existing == nil {
            try await MetaWriter(transport: transport).write(ArchiveProfileRecord(masterKey: master).encoded,
                objectKey: objectKey, keyID: key.keyID, token: session.token)
        } else {
            // Re-fetch closes the check-to-copy interval; mismatching meta never enables sealing.
            _ = try await checked(key, profileID: master.profileID, allowMissing: false, token: session.token)
            guard try await transport.verifyMeta(existing!, objectKey: objectKey, token: session.token) else { throw AccountKeyServerError.metaMismatch }
        }
        guard attempt == generation else { return }
        if try store.readProfileID() == nil { try store.addProfileID(master.profileID) }
        try store.deleteCandidate(accountID: session.accountID, keyID: key.keyID)
        pending = nil; adopted = key; checkedMaster = master; state = .usable
    }
}
