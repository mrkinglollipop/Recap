import Foundation
import GRDB

/// Where first-launch setup stands, derived only from the Keychain and the `profile` row, so a kill at any
/// point resumes at the first missing step with the existing id and key (accounts-and-archive.md 2.6).
enum ArchiveSetupStep: Equatable {
    /// Nothing in the Keychain and no profile row: "Set up as a new person" or "Restore from archive".
    case start
    /// The master key exists (and maybe the profile id) but no profile row: ask name and colour (again), then
    /// `createIdentity()` completes the Keychain items and `insertProfile` writes the row with that id.
    case profileDetails
    /// Show the recovery code; the last two groups typed back set `code_confirmed_at`.
    case confirmCode
    /// Endpoint, bucket and key pair; `meta/profile.rcp` matching sets `setup_completed_at`.
    case connectArchive
    case complete
    /// Setup cannot continue on its own and never makes a key to get past this.
    case blocked(ArchiveSetupBlock)
}

enum ArchiveSetupBlock: Equatable {
    /// The Keychain's profile id is not the profile row's: a database from another phone or person.
    case differentProfile
    /// A profile id (Keychain or row) exists without a master key, as after a Quick Start transfer or a restore
    /// killed between its Keychain adds. Only the recovery code fills it (restore, slice A8).
    case missingMasterKey
    /// A profile row and a master key exist but the Keychain has no profile id.
    case missingProfileID
}

enum ArchiveSetupError: Error, Equatable {
    case wrongStep(ArchiveSetupStep)
    case invalidDisplayName, invalidColor, invalidEndpoint, invalidBucket, invalidKeyPair
    /// `meta/profile.rcp` names another profile id: the wrong bucket. Setup stops.
    case wrongBucket
    /// `meta/profile.rcp` names this profile id with another key check. Setup stops.
    case keyCheckMismatch
    case unreadableProfileRecord
    /// The create said the object exists, then a read found none.
    case profileRecordMissing
    /// Another `connectArchive` for this profile is still running in this process. Nothing was sent or written.
    case connectionInProgress
}

/// Endpoint, bucket and R2 key pair as entered at setup step 5. Never described or mirrored.
struct ArchiveConnection: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    /// `https://<host>` with no user, port, path, query or fragment.
    let endpoint: URL
    let bucket: String
    let keyPair: R2KeyPair

    init(endpoint: String, bucket: String, keyPair: R2KeyPair) throws {
        guard let parts = URLComponents(string: endpoint.trimmingCharacters(in: .whitespacesAndNewlines)),
              parts.scheme?.lowercased() == "https", let host = parts.host?.lowercased(), !host.isEmpty,
              host.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == ".") }),
              parts.user == nil, parts.password == nil, parts.port == nil,
              parts.path.isEmpty || parts.path == "/", parts.query == nil, parts.fragment == nil,
              let url = URL(string: "https://" + host) else { throw ArchiveSetupError.invalidEndpoint }
        // R2 bucket names: 3 to 63 lower-case letters, digits and hyphens, starting and ending with a letter or digit.
        let name = Array(bucket.utf8)
        func alnum(_ c: UInt8) -> Bool { (48...57).contains(c) || (97...122).contains(c) }
        guard (3...63).contains(name.count), name.allSatisfy({ alnum($0) || $0 == UInt8(ascii: "-") }),
              alnum(name[0]), alnum(name[name.count - 1]) else { throw ArchiveSetupError.invalidBucket }
        guard let access = try? ProviderKeyValidation.normalized(keyPair.accessKeyID),
              let secret = try? ProviderKeyValidation.normalized(keyPair.secretAccessKey) else {
            throw ArchiveSetupError.invalidKeyPair
        }
        self.endpoint = url
        self.bucket = bucket
        self.keyPair = R2KeyPair(accessKeyID: access, secretAccessKey: secret)
    }

    var description: String { "Archive connection (redacted)" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: [:]) }
}

/// The two bucket calls setup makes on `meta/profile.rcp`. Built on the SigV4 signer by the slice that adds the
/// R2 client; tests use a fake.
protocol ArchiveProfileRemote {
    /// `GET meta/profile.rcp`: the body, or nil on 404. Throws on any other status or a network failure.
    func fetchProfileRecord(_ connection: ArchiveConnection) async throws -> Data?
    /// `PUT meta/profile.rcp` with `If-None-Match: *`: true when written, false when the object already exists (412).
    func createProfileRecord(_ body: Data, _ connection: ArchiveConnection) async throws -> Bool
}

/// The non-UI half of first-launch setup. Each call commits its step before returning.
///
/// The screens keep one instance for the whole setup run, from launch: it remembers whether this run generated
/// the master key, which is the only case in which the recovery code is shown without device owner
/// authentication. A new instance (a relaunch, a kill, a reinstall over surviving Keychain items) asks for it.
final class ArchiveSetup {
    private let keyStore: any ArchiveKeyStoring
    private let database: RecapDatabase
    private let authenticator: any DeviceOwnerAuthenticating
    private let now: () -> Int64
    /// True only after `createIdentity()` on this instance added the master key itself. A key found already in
    /// the Keychain (a resumed setup, or items that survived deleting the app) leaves it false.
    private var generatedMasterKey = false

    /// Profile ids with a `connectArchive` in flight in this process, across every instance (X1).
    private static let connectingLock = NSLock()
    private static var connecting: Set<String> = []

    init(keyStore: any ArchiveKeyStoring, database: RecapDatabase, authenticator: any DeviceOwnerAuthenticating,
         now: @escaping () -> Int64 = { Int64((Date().timeIntervalSince1970 * 1000).rounded()) }) {
        self.keyStore = keyStore
        self.database = database
        self.authenticator = authenticator
        self.now = now
    }

    private struct ProfileState {
        let uid: String
        let keyID: Int64
        let codeConfirmed: Bool
        let setupCompleted: Bool
    }

    private func profileState() throws -> ProfileState? {
        try database.queue.read { db in
            try Row.fetchOne(db, sql: "SELECT uid, key_id, code_confirmed_at, setup_completed_at FROM profile WHERE id = 1")
                .map { ProfileState(uid: $0["uid"], keyID: $0["key_id"],
                                    codeConfirmed: $0["code_confirmed_at"] as Int64? != nil,
                                    setupCompleted: $0["setup_completed_at"] as Int64? != nil) }
        }
    }

    func step() throws -> ArchiveSetupStep {
        let hasKey = try keyStore.readMasterKey() != nil
        let keychainID = try keyStore.readProfileID()
        guard let profile = try profileState() else {
            switch (hasKey, keychainID) {
            case (false, nil): return .start
            // Setup adds the master key first, so a key alone is setup's own kill between its two adds.
            case (true, _): return .profileDetails
            // An id alone is never setup's: generating a key beside it could lock out the person's real key.
            case (false, .some): return .blocked(.missingMasterKey)
            }
        }
        guard let keychainID else { return .blocked(hasKey ? .missingProfileID : .missingMasterKey) }
        guard keychainID == profile.uid else { return .blocked(.differentProfile) }
        guard hasKey else { return .blocked(.missingMasterKey) }
        if !profile.codeConfirmed { return .confirmCode }
        if !profile.setupCompleted { return .connectArchive }
        return .complete
    }

    private func require(_ expected: ArchiveSetupStep) throws {
        let current = try step()
        guard current == expected else { throw ArchiveSetupError.wrongStep(current) }
    }

    /// Step 2: adds a new master key, then a new profile id, each only if missing (both add-only).
    /// Never runs when a profile row exists, so it never makes a second key for a profile.
    func createIdentity() throws {
        let current = try step()
        guard current == .start || current == .profileDetails else { throw ArchiveSetupError.wrongStep(current) }
        if try keyStore.readMasterKey() == nil {
            try keyStore.addMasterKey(try ArchiveIdentity.newMasterKeyData())
            generatedMasterKey = true // only after the add succeeded: the Keychain is add-only, so it is this key
        }
        if try keyStore.readProfileID() == nil {
            try keyStore.addProfileID(try ArchiveIdentity.newProfileID())
        }
    }

    /// Step 3: the `profile` row, with the Keychain's profile id. Also recreates a missing row after a kill.
    func insertProfile(displayName: String, color: String) throws {
        let name = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 64,
              !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw ArchiveSetupError.invalidDisplayName
        }
        guard !color.isEmpty, color.utf8.count <= 32,
              color.unicodeScalars.allSatisfy({ $0.isASCII && !CharacterSet.controlCharacters.contains($0) }) else {
            throw ArchiveSetupError.invalidColor
        }
        try require(.profileDetails)
        // createIdentity has not finished if the id is still missing.
        guard let id = try keyStore.readProfileID() else { throw ArchiveSetupError.wrongStep(.profileDetails) }
        try database.queue.write { db in
            try db.execute(sql: """
                INSERT INTO profile(id, uid, display_name, color, created_at, key_id, upload_on_cellular) VALUES (1, ?, ?, ?, ?, ?, 1)
                """, arguments: [id, name, color, now(), Int64(ArchiveMasterKey.currentKeyID)])
        }
    }

    private func masterKey() throws -> ArchiveMasterKey {
        guard let profile = try profileState(), let id = try keyStore.readProfileID(), id == profile.uid,
              let keyData = try keyStore.readMasterKey(), let keyID = UInt8(exactly: profile.keyID) else {
            throw ArchiveSetupError.wrongStep(try step())
        }
        return try ArchiveMasterKey(keyData: keyData, profileID: id, keyID: keyID)
    }

    /// Step 4's code, only while it is unconfirmed. Shown without authentication only when this instance generated
    /// the master key in this setup run. Any other key already existed before this run (a resume after a kill, or
    /// Keychain items that survived deleting and reinstalling the app or an iCloud backup restore, while the
    /// database did not), so showing it is a redisplay and goes through the same gate as Settings >
    /// Recovery code > Show: device owner authentication first, and no Keychain read of the key before success.
    func recoveryCodeForSetup(reason: String) async throws -> RecoveryCodeRedisplay.Outcome {
        try require(.confirmCode)
        if generatedMasterKey {
            guard let keyData = try keyStore.readMasterKey() else { throw ArchiveSetupError.wrongStep(try step()) }
            return .shown(try RecoveryCode(masterKey: keyData))
        }
        let outcome = try await RecoveryCodeRedisplay(keyStore: keyStore, authenticator: authenticator).reveal(reason: reason)
        if case .shown = outcome { try require(.confirmCode) } // still unconfirmed after the prompt
        return outcome
    }

    /// Step 4: true and `code_confirmed_at` set when the typed groups match; false and nothing written otherwise.
    /// It compares only and returns nothing of the code, so it needs no authentication.
    func confirmCode(lastTwoGroups typed: String) throws -> Bool {
        try require(.confirmCode)
        guard let keyData = try keyStore.readMasterKey() else { throw ArchiveSetupError.wrongStep(try step()) }
        guard try RecoveryCode(masterKey: keyData).confirms(lastTwoGroups: typed) else { return false }
        let id = try masterKey().profileID
        try database.queue.write { db in
            try db.execute(sql: "UPDATE profile SET code_confirmed_at = ? WHERE id = 1 AND uid = ? AND code_confirmed_at IS NULL",
                           arguments: [now(), id])
            guard db.changesCount == 1 else { throw ArchiveSetupError.wrongStep(.confirmCode) }
        }
        return true
    }

    /// Step 5. Reads `meta/profile.rcp`: missing → writes it with `If-None-Match: *`; this profile id with this
    /// key check → a resumed setup already wrote it; another profile id → `wrongBucket`; this id with another key
    /// check → `keyCheckMismatch`. On success saves the key pair, then records endpoint, bucket and
    /// `setup_completed_at` in one transaction.
    ///
    /// One attempt per profile at a time in this process: an overlapping call throws `connectionInProgress` before
    /// any request or Keychain write, and the step is checked again after the remote calls, before the key pair is
    /// replaced, so a connection that completed cannot have its credentials swapped by a later attempt.
    func connectArchive(_ connection: ArchiveConnection, remote: any ArchiveProfileRemote) async throws {
        try require(.connectArchive)
        let key = try masterKey()
        try Self.beginConnecting(key.profileID)
        defer { Self.endConnecting(key.profileID) }
        try require(.connectArchive)
        var existing = try await remote.fetchProfileRecord(connection)
        if existing == nil {
            let created = try await remote.createProfileRecord(ArchiveProfileRecord(masterKey: key).encoded, connection)
            if !created {
                existing = try await remote.fetchProfileRecord(connection)
                guard existing != nil else { throw ArchiveSetupError.profileRecordMissing }
            }
        }
        if let existing {
            guard let record = try? ArchiveProfileRecord(parsing: existing) else {
                throw ArchiveSetupError.unreadableProfileRecord
            }
            guard record.profileID == key.profileID else { throw ArchiveSetupError.wrongBucket }
            guard record.isProven(by: key) else { throw ArchiveSetupError.keyCheckMismatch }
        }
        try require(.connectArchive)
        try keyStore.replaceR2KeyPair(connection.keyPair)
        try await database.queue.write { db in
            try db.execute(sql: """
                UPDATE profile SET archive_endpoint = ?, archive_bucket = ?, setup_completed_at = ?
                WHERE id = 1 AND uid = ? AND code_confirmed_at IS NOT NULL AND setup_completed_at IS NULL
                """, arguments: [connection.endpoint.absoluteString, connection.bucket, now(), key.profileID])
            guard db.changesCount == 1 else { throw ArchiveSetupError.wrongStep(.connectArchive) }
        }
    }

    private static func beginConnecting(_ profileID: String) throws {
        connectingLock.lock()
        defer { connectingLock.unlock() }
        guard connecting.insert(profileID).inserted else { throw ArchiveSetupError.connectionInProgress }
    }

    private static func endConnecting(_ profileID: String) {
        connectingLock.lock()
        connecting.remove(profileID)
        connectingLock.unlock()
    }
}
