import CryptoKit
import Foundation
import GRDB

/// Who is asking: the live session's token and the server account id.
struct RecoveryAccount: Equatable, CustomStringConvertible {
    let token: String
    let accountID: String
    var description: String { "Recovery account (redacted)" }
}

/// A recovery code while it is on screen. Held only in memory: leaving the page discards it, and nothing here can show
/// it again. `typedBack` is set only by `AccountRecoveryService.typeBack` on an exact match, and every upload checks it,
/// so an unconfirmed code is never sent.
final class PendingRecoveryCode: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    enum Purpose: Equatable {
        case setUp
        case replace
        /// A new key (in the candidate item already), the key it follows, and the profile id for its key check.
        case startFresh(keyID: String, after: String?, profileID: String)
    }
    let code: AccountRecoveryCode
    let codeID: String
    /// One per code: a retry after a lost answer reuses it, so the server returns the first result.
    let opID: String
    let purpose: Purpose
    let expectedRevision: Int
    fileprivate let freshKey: Data?
    fileprivate(set) var typedBack = false

    fileprivate init(purpose: Purpose, expectedRevision: Int, freshKey: Data? = nil) throws {
        code = try AccountRecoveryCode.generate()
        codeID = try AccountRecoveryWrap.newID()
        opID = UUID().uuidString.lowercased()
        self.purpose = purpose; self.expectedRevision = expectedRevision; self.freshKey = freshKey
    }
    var description: String { "Pending recovery code (redacted)" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: [:]) }
}

enum RecoveryTypeBack: Equatable {
    /// Fewer than 28 characters so far.
    case incomplete
    /// The group (1 to 7) that differs from the code on screen; nil when the length is wrong.
    case wrongGroup(Int?)
    case match
}

enum RecoveryStoreOutcome: Equatable {
    /// Stored, opened again with the code in memory, compared with the key, and recorded.
    case stored(revision: Int)
    /// Fresh proof first; then call again with the same pending code (same operation id).
    case proofNeeded
    /// No answer. The code stays on the page; calling again resends the same operation id.
    case retryLater
    /// "A new code was just made on another phone. Use that one." The pending code is dead.
    case changedElsewhere
    /// This phone does not hold a Usable key for the account (K2a's adoption has not finished).
    case keyNotUsable
    case signedOut
    case failed
}

enum RecoveryTestOutcome: Equatable {
    case incomplete
    case typo(group: Int?)
    case works
    case doesNotOpen
    case noCode
    case noKey
    case offline
    case signedOut
}

struct LockedArchive: Equatable {
    let keyID: String
    let ordinal: Int
    let objectCount: Int
}

enum RecoveryLockStatus: Equatable {
    /// No answer, a refused read or a locked Keychain: nothing is known, so nobody is locked out.
    case offline
    case signedOut
    /// The server lists no anchored key: setup (K2a) makes one; this is never the locked page.
    case noKeyYet
    case unlocked(keyID: String)
    case locked(LockedArchive)
}

struct AcceptedRecoveryKey: Equatable {
    let keyID: String
    let ordinal: Int
    /// The server's current key, as opposed to an older one found after a Start fresh.
    let isCurrent: Bool
    /// An older key was linked under the current one held here (R144 (4)).
    let linked: Bool
    let objectCount: Int
}

enum RecoveryEntryOutcome: Equatable {
    case incomplete
    case typo(group: Int?)
    case doesNotOpen
    /// The key opened but its key check could not be read. Nothing was written.
    case cannotCheck
    /// The key belongs to another Recap profile than this iPhone's. Nothing was written.
    case differentProfile
    case offline
    case signedOut
    /// Written as the device copy only. The synced copy waits for `confirmOwnAccount`.
    case accepted(AcceptedRecoveryKey)
}

enum StartFreshPreparation: Equatable {
    case offline
    case signedOut
    /// This phone holds the current key: it re-registers what it holds instead. Not offered.
    case holdsKey
    /// A Start fresh killed after the server stored it: the candidate was adopted now, with its code already live.
    case resumed(ordinal: Int)
    case ready
}

enum StartFreshOutcome: Equatable {
    case done(ordinal: Int, keyCheckWritten: Bool)
    case store(RecoveryStoreOutcome)
}

struct RecoveryCodeStatus: Equatable {
    /// `code_confirmed_at`: the whole code was typed back and its wrap stored.
    let setUpAt: Int64?
    /// `recovery_verified_at`: the setup round trip or a later typed test passed.
    let lastTestedAt: Int64?
    let revision: Int?
    var isSetUp: Bool { setUpAt != nil }
}

/// K3 (addendum 3.6, 3.8, 8.1 step 5). The phone keeps no copy of a code, never uploads one that was not
/// typed back whole, and never writes a synced key item from a code until the person confirms their own Apple Account.
final class AccountRecoveryService {
    private let server: any RecoveryServer
    private let keys: any RecoveryKeyItems
    private let database: RecapDatabase
    private let now: () -> Int64

    init(server: any RecoveryServer, keys: any RecoveryKeyItems, database: RecapDatabase,
         now: @escaping () -> Int64 = { Int64((Date().timeIntervalSince1970 * 1000).rounded()) }) {
        self.server = server; self.keys = keys; self.database = database; self.now = now
    }

    // MARK: Local state

    private struct ProfileRow {
        let uid: String
        let accountID: String?
        let keyID: String?
        let ordinal: Int
        let confirmedAt: Int64?
        let verifiedAt: Int64?
        let revision: Int?
    }
    private func profile() throws -> ProfileRow? {
        try database.queue.read { db in
            try Row.fetchOne(db, sql: """
                SELECT uid, account_id, account_key_id, key_id, code_confirmed_at, recovery_verified_at, wrap_revision
                FROM profile WHERE id = 1
                """).map {
                ProfileRow(uid: $0["uid"], accountID: $0["account_id"], keyID: $0["account_key_id"], ordinal: ($0["key_id"] as Int?) ?? 1,
                           confirmedAt: $0["code_confirmed_at"], verifiedAt: $0["recovery_verified_at"], revision: $0["wrap_revision"])
            }
        }
    }

    func status() throws -> RecoveryCodeStatus {
        let row = try profile()
        return RecoveryCodeStatus(setUpAt: row?.confirmedAt, lastTestedAt: row?.verifiedAt, revision: row?.revision)
    }

    private struct UsableKey { let keyID: String; let key: Data }
    /// The current key as K2a records it: `profile.account_key_id` for this account, and its item on this phone.
    private func usableKey(_ account: RecoveryAccount) throws -> UsableKey? {
        guard let row = try profile(), row.accountID == account.accountID, let keyID = row.keyID,
              let key = try keys.readKeyBytes(accountID: account.accountID, keyID: keyID) else { return nil }
        return UsableKey(keyID: keyID, key: key)
    }

    // MARK: Making, showing and typing back a code

    enum MakeCodeError: Error, Equatable { case offline, signedOut, keyNotUsable, alreadySetUp }

    /// A new code for setup or for "Make a new one". Needs a connection (offline, the page is not shown). Setup on
    /// an account whose server already holds a wrap for this key (a kill after the upload) records it and answers
    /// `alreadySetUp` instead of a new code.
    func makeCode(_ purpose: PendingRecoveryCode.Purpose, account: RecoveryAccount) async throws -> PendingRecoveryCode {
        guard purpose == .setUp || purpose == .replace else { throw MakeCodeError.keyNotUsable }
        guard let usable = try usableKey(account) else { throw MakeCodeError.keyNotUsable }
        let state: RecoveryServerState
        do { state = try await server.recovery(token: account.token) }
        catch RecoveryServerError.signedOut { throw MakeCodeError.signedOut }
        catch { throw MakeCodeError.offline }
        if purpose == .setUp, state.wrap(for: usable.keyID) != nil {
            try recordServerCode(state, account: account)
            throw MakeCodeError.alreadySetUp
        }
        // A replacement names the revision this phone last confirmed, so a newer code from another phone refuses it.
        let expected = purpose == .replace ? (try profile()?.revision ?? state.revision) : state.revision
        return try PendingRecoveryCode(purpose: purpose, expectedRevision: expected)
    }

    /// The whole code typed or pasted back. Spaces, dashes and invisible characters do not count.
    @discardableResult
    func typeBack(_ typed: String, for pending: PendingRecoveryCode) -> RecoveryTypeBack {
        let cleaned = AccountRecoveryCode.clean(typed)
        if cleaned.count < AccountRecoveryCode.characterCount {
            // A character outside the alphabet is pointed out at once.
            if case .character(let group) = AccountRecoveryCode.parse(typed) { return .wrongGroup(group) }
            return .incomplete
        }
        guard cleaned.count == AccountRecoveryCode.characterCount else { return .wrongGroup(nil) }
        let expected = Array(pending.code.characters)
        if let index = cleaned.indices.first(where: { cleaned[$0] != expected[$0] }) {
            return .wrongGroup(index / AccountRecoveryCode.groupLength + 1)
        }
        pending.typedBack = true
        return .match
    }

    /// For setup and "Make a new one": only after the type-back, only for a Usable key. Then the round
    /// trip: fetch the wrap, open it with the code still in memory, compare with the key, and only then record
    /// `code_confirmed_at`, `recovery_verified_at` and the revision in one transaction. A kill before the server's
    /// answer leaves the old code working; after it, the new code (already typed back) is live and `reconcile` records it.
    func store(_ pending: PendingRecoveryCode, account: RecoveryAccount) async throws -> RecoveryStoreOutcome {
        guard pending.typedBack else { throw RecoveryFlowError.notTypedBack }
        guard pending.purpose == .setUp || pending.purpose == .replace else { throw RecoveryFlowError.wrongPurpose }
        guard let usable = try usableKey(account) else { return .keyNotUsable }
        let wrap = try AccountRecoveryWrap.seal(key: usable.key, code: pending.code, accountID: account.accountID,
                                                keyID: usable.keyID, codeID: pending.codeID)
        let revision: Int
        do {
            revision = try await server.putRecovery(token: account.token, keyID: usable.keyID, body: RecoveryWrapBody(
                codeId: pending.codeID, wrap: wrap.base64EncodedString(), expectedRevision: pending.expectedRevision,
                opId: pending.opID))
        } catch let error as RecoveryServerError { return Self.outcome(error) }
        return try await roundTrip(pending, keyID: usable.keyID, key: usable.key, revision: revision, account: account,
                                   setUpAt: now())
    }

    private func roundTrip(_ pending: PendingRecoveryCode, keyID: String, key: Data, revision: Int,
                           account: RecoveryAccount, setUpAt: Int64) async throws -> RecoveryStoreOutcome {
        let state: RecoveryServerState
        do { state = try await server.recovery(token: account.token) }
        catch let error as RecoveryServerError { return Self.outcome(error) }
        guard let stored = state.wrap(for: keyID), stored.codeId == pending.codeID, let bytes = stored.bytes,
              let opened = try? AccountRecoveryWrap.open(bytes, code: pending.code, accountID: account.accountID,
                                                         keyID: keyID, codeID: pending.codeID),
              ArchiveIdentity.constantTimeEqual(opened, key) else {
            // Another phone replaced it between our PUT and this read: its code is the live one.
            return .changedElsewhere
        }
        let at = now()
        try await database.queue.write { db in
            try db.execute(sql: """
                UPDATE profile SET code_confirmed_at = ?, recovery_verified_at = ?, wrap_revision = ?, recode_prompt_at = NULL
                WHERE id = 1 AND account_id = ?
                """, arguments: [setUpAt, at, revision, account.accountID])
        }
        return .stored(revision: revision)
    }

    private static func outcome(_ error: RecoveryServerError) -> RecoveryStoreOutcome {
        switch error {
        case .offline: return .retryLater
        case .proofNeeded: return .proofNeeded
        case .revisionChanged: return .changedElsewhere
        case .signedOut: return .signedOut
        case .keySuperseded, .unknownKey, .notWriter: return .keyNotUsable
        case .refused: return .failed
        }
    }

    /// Records what the server holds when this phone's record is behind: a code stored by a setup killed before its
    /// local commit, or a code replaced on another phone (whose test date no longer applies). Offline changes nothing.
    @discardableResult
    func reconcile(account: RecoveryAccount) async -> RecoveryCodeStatus? {
        guard let state = try? await server.recovery(token: account.token) else { return try? status() }
        try? recordServerCode(state, account: account)
        return try? status()
    }

    private func recordServerCode(_ state: RecoveryServerState, account: RecoveryAccount) throws {
        guard let row = try profile(), row.accountID == account.accountID, let keyID = row.keyID else { return }
        guard state.wrap(for: keyID) != nil else { return }
        let changedAt = state.changedAt ?? now()
        try database.queue.write { db in
            if row.confirmedAt == nil {
                try db.execute(sql: "UPDATE profile SET code_confirmed_at = ?, wrap_revision = ? WHERE id = 1 AND code_confirmed_at IS NULL",
                               arguments: [changedAt, state.revision])
            } else if row.revision != state.revision {
                try db.execute(sql: """
                    UPDATE profile SET code_confirmed_at = ?, wrap_revision = ?, recovery_verified_at = NULL WHERE id = 1
                    """, arguments: [changedAt, state.revision])
            }
        }
    }

    // MARK: Test recovery code

    /// Settings > Test recovery code: opens the server's wrap with a typed code and compares it with the key on this
    /// phone. Only a match writes anything (`recovery_verified_at`).
    func test(_ typed: String, account: RecoveryAccount) async throws -> RecoveryTestOutcome {
        let code: AccountRecoveryCode
        switch AccountRecoveryCode.parse(typed) {
        case .ok(let parsed): code = parsed
        case .length: return .incomplete
        case .character(let group): return .typo(group: group)
        case .checksum(let group): return .typo(group: group)
        }
        guard let usable = try usableKey(account) else { return .noKey }
        let state: RecoveryServerState
        do { state = try await server.recovery(token: account.token) }
        catch RecoveryServerError.signedOut { return .signedOut }
        catch { return .offline }
        guard let stored = state.wrap(for: usable.keyID), let bytes = stored.bytes else { return .noCode }
        guard let opened = try? AccountRecoveryWrap.open(bytes, code: code, accountID: account.accountID,
                                                         keyID: usable.keyID, codeID: stored.codeId),
              ArchiveIdentity.constantTimeEqual(opened, usable.key) else { return .doesNotOpen }
        let at = now()
        try await database.queue.write { db in
            try db.execute(sql: """
                UPDATE profile SET recovery_verified_at = ?, code_confirmed_at = coalesce(code_confirmed_at, ?), wrap_revision = ?
                WHERE id = 1 AND account_id = ?
                """, arguments: [at, state.changedAt ?? at, state.revision, account.accountID])
        }
        return .works
    }

    // MARK: The locked page (3.8)

    /// Locked only on a server answer that lists an anchored current key this phone does not hold. Any failure to
    /// ask, or to read the Keychain, is `offline`: a failed read is not "no key".
    func lockStatus(account: RecoveryAccount) async -> RecoveryLockStatus {
        let list: RecoveryServerKeyList
        do { list = try await server.keys(token: account.token) }
        catch RecoveryServerError.signedOut { return .signedOut }
        catch { return .offline }
        guard let current = list.currentKey, current.anchored else { return .noKeyYet }
        let locked = RecoveryLockStatus.locked(LockedArchive(keyID: current.keyId, ordinal: current.ordinal,
            objectCount: list.keys.filter { !$0.superseded }.reduce(0) { $0 + list.objectCount(of: $1.keyId) }))
        do {
            if let key = try keys.readKeyBytes(accountID: account.accountID, keyID: current.keyId) {
                guard let bytes = try await server.getObject(token: account.token, objectKey: AccountKeyCheck.objectKey(ordinal: current.ordinal)),
                      let record = try? ArchiveProfileRecord(parsing: bytes),
                      AccountKeyCheck.passes(key: key, ordinal: current.ordinal, record: record),
                      try keys.readProfileID().map({ $0 == record.profileID }) ?? true,
                      try profile().map({ $0.uid == record.profileID }) ?? true else { return locked }
                return .unlocked(keyID: current.keyId)
            }
        } catch { return .offline }
        return locked
    }

    /// Keys this phone does not hold, other than the current one: what a Start fresh left locked under the old key.
    func lockedOlderKeys(account: RecoveryAccount) async -> [LockedArchive]? {
        guard let list = try? await server.keys(token: account.token) else { return nil }
        return list.keys.filter { $0.keyId != list.current && !$0.superseded }.compactMap { key in
            // Only a key the Keychain answered "absent" for; a failed read is not "no key".
            let held: Data?
            do { held = try keys.readKeyBytes(accountID: account.accountID, keyID: key.keyId) } catch { return nil }
            guard held == nil else { return nil }
            return LockedArchive(keyID: key.keyId, ordinal: key.ordinal, objectCount: list.objectCount(of: key.keyId))
        }
    }

    /// Enter recovery code: the checksum first (no request for a typo), then every wrap the server holds is tried, the
    /// key that opens is checked against `meta/profile.rcp` or `meta/keycheck-<n>.rcp`, and only then written, as the
    /// device copy alone. An older key found while this phone holds the current one is linked under it.
    func enterCode(_ typed: String, account: RecoveryAccount) async throws -> RecoveryEntryOutcome {
        let code: AccountRecoveryCode
        switch AccountRecoveryCode.parse(typed) {
        case .ok(let parsed): code = parsed
        case .length: return .incomplete
        case .character(let group): return .typo(group: group)
        case .checksum(let group): return .typo(group: group)
        }
        let list: RecoveryServerKeyList, state: RecoveryServerState
        do {
            list = try await server.keys(token: account.token)
            state = try await server.recovery(token: account.token)
        } catch RecoveryServerError.signedOut { return .signedOut } catch { return .offline }
        var found: (keyID: String, key: Data)?
        for wrap in state.wraps {
            guard let bytes = wrap.bytes, let key = try? AccountRecoveryWrap.open(
                bytes, code: code, accountID: account.accountID, keyID: wrap.keyId, codeID: wrap.codeId) else { continue }
            found = (wrap.keyId, key); break
        }
        guard let found, let ordinal = list.ordinal(of: found.keyID) else { return .doesNotOpen }
        let record: ArchiveProfileRecord
        do {
            guard let body = try await server.getObject(token: account.token, objectKey: AccountKeyCheck.objectKey(ordinal: ordinal)),
                  let parsed = try? ArchiveProfileRecord(parsing: body) else { return .cannotCheck }
            record = parsed
        } catch RecoveryServerError.signedOut { return .signedOut } catch { return .offline }
        // A key that fails its check is never used and never written (2.4).
        guard AccountKeyCheck.passes(key: found.key, ordinal: ordinal, record: record) else { return .doesNotOpen }
        if let row = try profile(), row.uid != record.profileID { return .differentProfile }
        if let id = try keys.readProfileID() {
            guard id == record.profileID else { return .differentProfile }
        } else {
            try keys.addProfileID(record.profileID)
        }
        if let held = try keys.readKeyBytes(accountID: account.accountID, keyID: found.keyID) {
            guard ArchiveIdentity.constantTimeEqual(held, found.key) else { return .doesNotOpen }
        } else {
            try keys.addDevice(accountID: account.accountID, keyID: found.keyID, ordinal: ordinal, key: found.key)
        }
        var linked = false
        if let current = list.current, current != found.keyID,
           let newer = try keys.readKeyBytes(accountID: account.accountID, keyID: current) {
            let link = try AccountKeyLink.seal(older: found.key, olderID: found.keyID, newer: newer, newerID: current,
                                               accountID: account.accountID)
            linked = (try? await server.putLink(token: account.token, body: KeyLinkBody(
                olderKeyId: found.keyID, newerKeyId: current, link: link.base64EncodedString()))) != nil
        }
        return .accepted(AcceptedRecoveryKey(keyID: found.keyID, ordinal: ordinal, isCurrent: found.keyID == list.current,
                                             linked: linked, objectCount: list.objectCount(of: found.keyID)))
    }

    /// "This iPhone uses my own Apple Account": only now does a key that arrived by code get its synced copy (2.4 b).
    func confirmOwnAccount(keyID: String, ordinal: Int, account: RecoveryAccount) throws {
        guard let key = try keys.readKeyBytes(accountID: account.accountID, keyID: keyID) else { throw RecoveryFlowError.noKey }
        try keys.addSynced(accountID: account.accountID, keyID: keyID, ordinal: ordinal, key: key)
    }

    // MARK: Start fresh (3.8)

    /// Checks that Start fresh applies, then writes a new key to the candidate item (before the server hears of it)
    /// and makes its code. A candidate the server already stored is adopted instead (`resumed`).
    func prepareStartFresh(account: RecoveryAccount) async throws -> (StartFreshPreparation, PendingRecoveryCode?) {
        let list: RecoveryServerKeyList, state: RecoveryServerState, profileRecord: Data?
        do {
            list = try await server.keys(token: account.token)
            state = try await server.recovery(token: account.token)
            profileRecord = try await server.getObject(token: account.token, objectKey: ArchiveProfileRecord.objectKey)
        } catch RecoveryServerError.signedOut { return (.signedOut, nil) } catch { return (.offline, nil) }
        let profileID = try profileRecord.flatMap { try? ArchiveProfileRecord(parsing: $0).profileID }
            ?? keys.readProfileID() ?? ArchiveIdentity.newProfileID()
        if let current = list.currentKey {
            if try keys.readKeyBytes(accountID: account.accountID, keyID: current.keyId) != nil { return (.holdsKey, nil) }
            if let candidate = try keys.readCandidate(accountID: account.accountID, keyID: current.keyId) {
                _ = try await adoptFresh(keyID: current.keyId, key: candidate, ordinal: current.ordinal, profileID: profileID,
                                         revision: state.revision, setUpAt: state.changedAt ?? now(),
                                         account: account)
                return (.resumed(ordinal: current.ordinal), nil)
            }
        }
        let key = try ArchiveIdentity.newMasterKeyData()
        let keyID = try AccountRecoveryWrap.newID()
        try keys.addCandidate(accountID: account.accountID, keyID: keyID, ordinal: (list.keys.map(\.ordinal).max() ?? 0) + 1, key: key)
        let pending = try PendingRecoveryCode(purpose: .startFresh(keyID: keyID, after: list.current, profileID: profileID),
                                              expectedRevision: state.revision, freshKey: key)
        return (.ready, pending)
    }

    /// One request after the new code was typed back: the server adds the key and stores its wrap together, so a
    /// fresh key never exists without a confirmed code. Then the key items, `meta/keycheck-<n>.rcp`, the round trip and
    /// the profile row. Old objects, wraps and local rows are untouched.
    func finishStartFresh(_ pending: PendingRecoveryCode, account: RecoveryAccount) async throws -> StartFreshOutcome {
        guard pending.typedBack else { throw RecoveryFlowError.notTypedBack }
        guard case .startFresh(let keyID, let after, let profileID) = pending.purpose, let key = pending.freshKey else {
            throw RecoveryFlowError.wrongPurpose
        }
        let wrap = try AccountRecoveryWrap.seal(key: key, code: pending.code, accountID: account.accountID, keyID: keyID,
                                                codeID: pending.codeID)
        let reply: StartFreshReply
        do {
            reply = try await server.startFresh(token: account.token, body: StartFreshBody(
                keyId: keyID, after: after, codeId: pending.codeID, wrap: wrap.base64EncodedString(),
                expectedRevision: pending.expectedRevision, opId: pending.opID))
        } catch let error as RecoveryServerError { return .store(Self.outcome(error)) }
        let written = try await adoptFresh(keyID: keyID, key: key, ordinal: reply.ordinal, profileID: profileID,
                                           revision: reply.revision, setUpAt: now(), account: account)
        switch try await roundTrip(pending, keyID: keyID, key: key, revision: reply.revision, account: account, setUpAt: now()) {
        case .stored: return .done(ordinal: reply.ordinal, keyCheckWritten: written)
        case let other: return other == .retryLater ? .done(ordinal: reply.ordinal, keyCheckWritten: written) : .store(other)
        }
    }

    /// The fresh key becomes Usable here: device and synced items (normal adoption, 8.1 step 4), the profile id, the
    /// key check object, and the profile row if this phone has one. Returns whether the key check is on the server.
    private func adoptFresh(keyID: String, key: Data, ordinal: Int, profileID: String, revision: Int, setUpAt: Int64,
                            account: RecoveryAccount) async throws -> Bool {
        guard let keyOrdinal = UInt8(exactly: ordinal), keyOrdinal > 0 else { throw ArchiveKeychainError.invalidData }
        let keyCheck = try ArchiveMasterKey(keyData: key, profileID: profileID, keyID: keyOrdinal).keyCheck
        if try keys.readProfileID() == nil { try keys.addProfileID(profileID) }
        if try keys.readKeyBytes(accountID: account.accountID, keyID: keyID) == nil {
            try keys.addDevice(accountID: account.accountID, keyID: keyID, ordinal: ordinal, key: key)
            try keys.addSynced(accountID: account.accountID, keyID: keyID, ordinal: ordinal, key: key)
        }
        try await database.queue.write { db in
            try db.execute(sql: """
                UPDATE profile SET account_key_id = ?, key_id = ?, code_confirmed_at = ?, wrap_revision = ?,
                  recovery_verified_at = NULL, account_key_check = ? WHERE id = 1 AND account_id = ?
                """, arguments: [keyID, ordinal, setUpAt, revision, keyCheck, account.accountID])
        }
        return await writeKeyCheck(keyID: keyID, key: key, ordinal: ordinal, profileID: profileID, account: account)
    }

    /// MetaWriter's rule for `meta/keycheck-<n>.rcp`: PUT, then HEAD, done only when the server's hash is ours; a 412
    /// followed by a matching HEAD is done too. A non-writer session claims the role once (Start fresh just gave fresh
    /// proof). False leaves it for the next call or A4's re-seed.
    @discardableResult
    func writeKeyCheck(keyID: String, key: Data, ordinal: Int, profileID: String, account: RecoveryAccount) async -> Bool {
        guard ordinal >= 2, let id = UInt8(exactly: ordinal),
              let master = try? ArchiveMasterKey(keyData: key, profileID: profileID, keyID: id) else { return false }
        let body = ArchiveProfileRecord(masterKey: master).encoded
        let objectKey = AccountKeyCheck.objectKey(ordinal: ordinal)
        let sha = Data(SHA256Digest.of(body)).hex
        for attempt in 0..<2 {
            do {
                _ = try await server.putMeta(token: account.token, objectKey: objectKey, body: body, keyID: keyID)
                return try await server.headMeta(token: account.token, objectKey: objectKey) == sha
            } catch RecoveryServerError.notWriter where attempt == 0 {
                guard (try? await server.claimWriter(token: account.token)) != nil else { return false }
            } catch { return false }
        }
        return false
    }
}

enum RecoveryFlowError: Error, Equatable { case notTypedBack, wrongPurpose, noKey }

private enum SHA256Digest { static func of(_ data: Data) -> [UInt8] { Array(SHA256.hash(data: data)) } }
private extension Data { var hex: String { map { String(format: "%02x", $0) }.joined() } }
