import Foundation
import CloudKit
import Security

struct AccountDeletionState: Codable, Equatable {
    let requestedAt: Int64?
    let scheduledFor: Int64?
    let reason: String?
    var pending: Bool { requestedAt != nil }
}
/// Durable record that Recap's server accepted this iPhone's deletion request and the phone is not erased yet.
/// Write it as soon as the server accepts and update it as iCloud goes. Keep it inside the data root so the
/// final erase (or its launch-time resume) removes it with the data.
struct AccountDeletionRequestMarker: Codable, Equatable {
    static let fileName = "account-deletion-requested.json"
    let accountID: String
    let state: AccountDeletionState?
    /// The iCloud audio still has to go before the erase.
    let cloudOwed: Bool
    static func read(_ url: URL) -> AccountDeletionRequestMarker? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }
    /// Never in a device backup: restored from one, it would erase the restored data on launch without the server's
    /// say (the deletion may have been cancelled from another iPhone since). Set after every write, since an atomic
    /// write replaces the file.
    func write(to url: URL) throws {
        try JSONEncoder().encode(self).write(to: url, options: .atomic)
        var values = URLResourceValues(); values.isExcludedFromBackup = true
        var excluded = url
        try excluded.setResourceValues(values)
    }
}
struct AccountDeletionEvent: Decodable {
    let kind: String
    let deviceLabel: String?
}
struct AccountDeletionStatus: Decodable {
    /// `GET /v1/me` `methods`: whether a live Apple identity is linked (deleting such an account always needs a fresh
    /// Apple confirmation for it, even from a passkey session, so the server can revoke Apple's tokens) and how many
    /// passkeys the account still has (none left: a passkey session proves itself with Apple instead).
    struct Methods: Decodable { let apple: Bool; var passkeys: Int? = nil }
    let deletion: AccountDeletionState
    let events: [AccountDeletionEvent]
    var methods: Methods? = nil
}
protocol AccountDeletionServer {
    func status(token: String) async throws -> AccountDeletionStatus
    func proofNonce(token: String) async throws -> AppleNonce
    func prove(token: String, credential: AppleAccountCredential, nonce: String) async throws
    func passkeyProofOptions(token: String) async throws -> PasskeyAssertionOptions
    func proveWithPasskey(_ credential: PasskeyCredential, token: String) async throws
    /// `body` is the Apple confirmation; nil for an account with no Apple identity, where the server reads none.
    func request(token: String, body: AppleSignInBody?) async throws -> AccountDeletionState
    func cancel(token: String) async throws
}
struct RecapAccountDeletionServer: AccountDeletionServer {
    var baseURL: URL { pinnedBaseURL ?? AccountConfiguration.serverURL }  // read per request: the server can be chosen after this was made
    private let pinnedBaseURL: URL?
    let http: any AccountHTTPTransport
    init(baseURL: URL? = nil, http: any AccountHTTPTransport = AccountURLSession()) {
        self.pinnedBaseURL = baseURL; self.http = http
    }
    private func send(_ path: String, method: String, token: String, body: Data? = nil) async throws -> Data {
        var request = URLRequest(url: baseURL.appendingPathComponent(path))
        request.httpMethod = method; request.httpBody = body
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let (data, response) = try await http.data(for: request)
        guard let response = response as? HTTPURLResponse, (200..<300).contains(response.statusCode) else { throw AccountError.response }
        return data
    }
    func status(token: String) async throws -> AccountDeletionStatus {
        try JSONDecoder().decode(AccountDeletionStatus.self, from: await send("v1/me", method: "GET", token: token))
    }
    func proofNonce(token: String) async throws -> AppleNonce {
        try JSONDecoder().decode(AppleNonce.self, from: await send("v1/me/proof/apple/nonce", method: "POST", token: token))
    }
    func prove(token: String, credential: AppleAccountCredential, nonce: String) async throws {
        struct Body: Encodable { let identityToken: String; let nonce: String; let user: String }
        _ = try await send("v1/me/proof/apple", method: "POST", token: token,
                          body: JSONEncoder().encode(Body(identityToken: credential.identityToken, nonce: nonce, user: credential.user)))
    }
    func passkeyProofOptions(token: String) async throws -> PasskeyAssertionOptions {
        try JSONDecoder().decode(PasskeyAssertionOptions.self, from: await send("v1/me/proof/options", method: "POST", token: token))
    }
    func proveWithPasskey(_ credential: PasskeyCredential, token: String) async throws {
        struct Body: Encodable { let credential: PasskeyCredential }
        _ = try await send("v1/me/proof", method: "POST", token: token, body: JSONEncoder().encode(Body(credential: credential)))
    }
    func request(token: String, body: AppleSignInBody?) async throws -> AccountDeletionState {
        let data = try body.map { try JSONEncoder().encode($0) } ?? Data("{}".utf8)
        return try JSONDecoder().decode(AccountDeletionState.self, from: await send("v1/me/deletion", method: "POST", token: token, body: data))
    }
    func cancel(token: String) async throws { _ = try await send("v1/me/deletion", method: "DELETE", token: token) }
}
protocol AccountAudioZoneDeleting { func deleteZone() async throws }
struct CloudKitAccountAudioZone: AccountAudioZoneDeleting {
    func deleteZone() async throws {
        let database = CKContainer(identifier: RecapIdentity.iCloudContainer).privateCloudDatabase
        do { _ = try await database.deleteRecordZone(withID: CKRecordZone.ID(zoneName: "RecapAudio", ownerName: CKCurrentUserDefaultName)) }
        catch let error as CKError where error.code == .zoneNotFound || error.code == .unknownItem { /* Already empty. */ }
    }
}

/// Account deletion is the only phone flow allowed to remove the synced account keys.
/// No tombstones, backup, recovery queue or replacement database: delete just deletes (R155).
struct AccountLocalEraser {
    /// Durable record that a local erase started. It lives outside `storage.root` so it survives the erase itself and
    /// a kill between the last credential and the last data directory can be finished on the next launch.
    struct PendingMarker: Codable, Equatable {
        let accountID: String
        let directories: [String]
        /// Set once a pass has removed some directories: only these failed ones are retried, never
        /// today's whole data root, so a retry can't erase what a new sign-in has saved since.
        var remainingOnly: Bool? = nil
    }
    let storage: RecapStorage
    let items: any ArchiveSecItemAccess
    let resetPreferences: () -> Void
    let extraDirectories: [URL]
    let markerURL: URL
    let closeDatabase: () throws -> Void
    init(storage: RecapStorage, items: any ArchiveSecItemAccess = SystemArchiveSecItems(),
         extraDirectories: [URL] = [], markerURL: URL = AccountLocalEraser.defaultMarkerURL(),
         closeDatabase: (() throws -> Void)? = nil, resetPreferences: @escaping () -> Void) {
        self.storage = storage; self.items = items; self.extraDirectories = extraDirectories; self.resetPreferences = resetPreferences
        self.markerURL = markerURL; self.closeDatabase = closeDatabase ?? { try storage.database.queue.close() }
    }
    static func defaultMarkerURL() -> URL {
        let support = (try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true))
            ?? FileManager.default.temporaryDirectory
        return support.appendingPathComponent("recap-local-erase-pending.json")
    }
    /// `accountID` nil (an unreadable marker) skips only the account-scoped keys; fixed-name and service-wide
    /// credentials are always removed.
    private static func eraseCredentials(accountID: String?, items: any ArchiveSecItemAccess, attempt: (() throws -> Void) -> Void) {
        defer { AccountKeyWrites.bump() } // drops any in-memory copy of account keys (AccountKeyReadCache)
        if let accountID { attempt { try AccountKeyEraser(items: items).eraseAll(accountID: accountID) } }
        // Legacy archive credentials have fixed names. Other accounts' synced keys belong to those accounts.
        for name in ["master-key", "profile-id", "r2-key-pair"] {
            for synced in [false, true] {
                attempt {
                    let status = items.delete([kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "recap.archive-key",
                        kSecAttrAccount as String: name, kSecAttrSynchronizable as String: synced])
                    guard status == errSecSuccess || status == errSecItemNotFound else { throw ArchiveKeychainError.status(status) }
                }
            }
        }
        // Full local erasure also resets this device's hosted enrollment and its pending deletion.
        attempt { try HostedCloudMembershipStore(items: items).remove() }
        attempt { try HostedDeletionReceiptStore(items: items).remove() }
        // Provider keys sync through iCloud Keychain; remove every one, including per-account items.
        attempt { try KeyStore(secItems: items).deleteEveryKey() }
        attempt { try OwnModelSelection.erase(items: items) }
        for service in ["recap.session", "recap.provider-key", "recap.notion-token"] {
            for synced in [false, true] {
                attempt {
                    let status = items.delete([kSecClass as String: kSecClassGenericPassword,
                        kSecAttrService as String: service, kSecAttrSynchronizable as String: synced])
                    guard status == errSecSuccess || status == errSecItemNotFound else { throw ArchiveKeychainError.status(status) }
                }
            }
        }
    }
    /// Returns what could not be removed, as the deepest paths that failed. A folder that fails is taken apart
    /// so only its stubborn contents stay in the marker: the folder itself (today's data root, say) is reopened by
    /// storage before the next launch, and a retry of the whole folder would erase what a new sign-in saved there.
    private static func removeDirectories(_ directories: [URL], attempt: (() throws -> Void) -> Void) -> [URL] {
        var left: [URL] = []
        for directory in directories {
            attempt {
                var error: Error?
                let rest = removeTree(directory, isRoot: true, firstError: &error)
                left += rest
                if !rest.isEmpty, let error { throw error }
            }
        }
        return left
    }
    /// Never follows a symbolic link (its target is not Recap's to erase) and never lists a folder it cannot take apart.
    /// A folder whose contents all went is left alone even if it will not unlink: it holds nothing, and storage may
    /// reopen it before the next launch, so it must not stay in the marker for a retry to remove.
    private static func removeTree(_ url: URL, isRoot: Bool, firstError: inout Error?) -> [URL] {
        let manager = FileManager.default
        guard (try? manager.attributesOfItem(atPath: url.path)) != nil else { return [] } // lstat: a dangling link still counts
        do { try manager.removeItem(at: url); return [] } catch { if firstError == nil { firstError = error } }
        if (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == true { return [url] }
        guard let children = try? manager.contentsOfDirectory(at: url, includingPropertiesForKeys: nil) else { return [url] }
        return children.flatMap { removeTree($0, isRoot: false, firstError: &firstError) }
    }
    /// A saved path from before an iOS container move, placed under today's directory with the same name, keeping
    /// what follows it. The outermost matching folder name wins, so a nested item never maps onto a whole root.
    private static func rebased(_ saved: URL, onto directories: [URL]) -> URL {
        if FileManager.default.fileExists(atPath: saved.path) { return saved }
        let parts = saved.pathComponents
        for (index, part) in parts.enumerated() {
            guard let today = directories.first(where: { $0.lastPathComponent == part }) else { continue }
            return parts[(index + 1)...].reduce(today) { $0.appendingPathComponent($1) }
        }
        return saved
    }
    /// Narrows the marker to what is left, so the next pass retries only that.
    private static func narrow(_ markerURL: URL, accountID: String?, to left: [URL]) throws {
        try JSONEncoder().encode(PendingMarker(accountID: accountID ?? "", directories: left.map(\.path), remainingOnly: true))
            .write(to: markerURL, options: .atomic)
    }
    /// The marker means "data still needs erasing". It is removed once every data directory is gone, even if a
    /// credential failed: keeping it would let a later launch erase data from a new sign-in. A credential failure
    /// is still reported to the caller.
    func erase(accountID: String) throws {
        var failure: Error?, dataFailure: Error?
        func attempt(_ action: () throws -> Void) { do { try action() } catch { if failure == nil { failure = error } } }
        func attemptData(_ action: () throws -> Void) { do { try action() } catch { if dataFailure == nil { dataFailure = error } } }
        let directories = [storage.root] + extraDirectories
        // Written before any credential goes. If this fails nothing has been erased yet and the caller can retry.
        try FileManager.default.createDirectory(at: markerURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(PendingMarker(accountID: accountID, directories: directories.map(\.path))).write(to: markerURL, options: .atomic)
        AccountLocalEraser.eraseCredentials(accountID: accountID, items: items, attempt: attempt)
        resetPreferences() // Includes account settings and mirror opt-in, even before its database slice lands.
        do { try closeDatabase() }
        catch { throw failure ?? error }
        let left = AccountLocalEraser.removeDirectories(directories, attempt: attemptData)
        if dataFailure == nil {
            attempt { if FileManager.default.fileExists(atPath: markerURL.path) { try FileManager.default.removeItem(at: markerURL) } }
        } else {
            attempt { try AccountLocalEraser.narrow(markerURL, accountID: accountID, to: left) }
        }
        if let error = dataFailure ?? failure { throw error }
    }
    /// Launch-time resume, run before storage opens. Finishes an erase that was interrupted after it started.
    /// Does nothing when no marker exists. The caller passes today's data directories: absolute paths saved in the
    /// marker go stale when iOS moves the app container (an update), so they are only used alongside these.
    /// Failures never block the launch: the marker stays and the next launch tries again.
    static func resumePendingErase(markerURL: URL = AccountLocalEraser.defaultMarkerURL(), directories: [URL],
                                   items: any ArchiveSecItemAccess = SystemArchiveSecItems(),
                                   resetPreferences: () -> Void) throws {
        guard FileManager.default.fileExists(atPath: markerURL.path) else { return }
        var failure: Error?
        func attempt(_ action: () throws -> Void) { do { try action() } catch { if failure == nil { failure = error } } }
        // An unreadable marker still means an erase started: remove the data and every credential except the
        // account-scoped keys, whose account it can't name.
        let marker = try? JSONDecoder().decode(PendingMarker.self, from: Data(contentsOf: markerURL))
        // Credentials get one best-effort pass per resume and never keep the marker, so a retry can't delete
        // a session or keys made by a later sign-in.
        // A narrowed marker had its credential and preference pass already; repeating it could remove
        // a new sign-in's session or settings.
        if marker?.remainingOnly != true {
            eraseCredentials(accountID: marker?.accountID, items: items) { action in try? action() }
            resetPreferences()
        }
        let saved = (marker?.directories ?? []).map { URL(fileURLWithPath: $0) }
        // A narrowed marker names exactly what is left; today's paths are added only on the first pass.
        // Its saved paths may predate a container move (an update), so each is mapped to today's directory
        // with the same name; only what is left is ever retried.
        let remapped = saved.map { rebased($0, onto: directories) }
        let targets = marker?.remainingOnly == true ? remapped : directories + saved.filter { path in !directories.contains { $0.path == path.path } }
        let left = removeDirectories(targets, attempt: attempt)
        // Never block the launch: what is left stays in the marker for the next launch, and only that.
        guard failure == nil else {
            try? narrow(markerURL, accountID: marker?.accountID, to: left)
            return
        }
        try FileManager.default.removeItem(at: markerURL)
    }
}
