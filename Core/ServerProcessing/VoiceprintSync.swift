import CryptoKit
import Foundation
import GRDB

/// Cloud stage 1, track 1.5: sends the phone's voice profiles to the Recap server (contract 4.1 and 4.2).
///
/// Phone to server only; the phone stays the source of truth and the server's names are advisory (contract 0.4).
/// One pass reads every profile in one transaction (`VoiceprintDocument.read`), uploads each enrollment's audio before
/// the first document that needs it, PUTs every profile whose content changed since the receipt, and DELETEs every
/// profile the phone no longer has. The receipt (`Receipt`, like `MirrorUploader.State`) keeps ids, revisions and
/// hashes only, never a voiceprint.
///
/// A full pass (first switch-on, a Restore, a new server epoch) asks the server what it holds and resends everything.
/// A new local library (`server_library.library_id` changed) replaces the server's (`X-Recap-Library-Replace: 1`),
/// since `voice_profile.id` values of a fresh library name other people. Changes are debounced: `noteChange()` waits
/// `debounce` (30 s) and then runs one pass for a burst of edits. A pass that fails is tried again after 30 s, doubling
/// to at most 5 minutes, until one succeeds.
///
/// This iPhone only sends nothing, but deletions still reach the server (contract 6.2 and 7.2): while the receipt says
/// the server holds documents, a pass DELETEs every sent profile the phone no longer has (with its enrollment audio,
/// which the server drops with the last document that references it) and sends nothing else.
@MainActor final class VoiceprintSync {
    struct Receipt: Codable, Equatable {
        var libraryID: String?
        /// Revision last stored on the server, by profile key.
        var sent: [String: Int64] = [:]
        /// `VoiceprintDocument.contentHash()` of what was sent, by profile key.
        var hashes: [String: String] = [:]
        /// Enrollment audio the server holds: id to PCM sha256.
        var enrollments: [String: String] = [:]
        /// The profile whose document last carried each enrollment. When an enrollment moves to another profile (a
        /// merge or its Undo), the server may delete its audio as soon as the old owner's document arrives without it,
        /// so the audio is uploaded again before the new owner's document.
        var enrollmentOwners: [String: String] = [:]
        /// Sent revisions never go below this. Raised past the server's own after a `stale` or `conflict` answer (a
        /// restored library can start `change_seq` lower than what the server already holds).
        var revisionFloor: Int64 = 0
        var epoch: String?
        var fullPending = true
        /// Enrollment audio sent whose document has not landed (its profile PUT failed), by id: when it was last sent.
        /// It is not in `enrollments`, so a later pass sends it again, but the server holds it until its orphan sweep,
        /// so it still counts as a server copy (a Forget of its range must reach the server). Optional: older receipts
        /// have none.
        var unconfirmed: [String: Date]?
    }
    /// How long unconfirmed audio counts as a server copy after it was sent: well past the server's one-hour orphan
    /// grace and the maintenance pass that sweeps it.
    static let unconfirmedWindow: TimeInterval = 6 * 3600
    struct Report: Equatable {
        var sent: [String] = []
        var deleted: [String] = []
        var enrollments: [String] = []
        var skipped: [String] = []
    }
    enum SyncError: Error, Equatable { case status(Int, String?), badResponse }

    static let apiVersion = "1"

    private let database: RecapDatabase
    private let store: SpeakerStore
    private let http: any AccountHTTPTransport
    private var baseURL: URL { pinnedBaseURL ?? AccountConfiguration.serverURL }  // read per request: the server can be chosen after this was made
    private let pinnedBaseURL: URL?
    private let session: () -> AccountSession?
    private let libraryID: (Database) throws -> String?
    private let enabled: () -> Bool
    private let defaults: UserDefaults
    private let debounce: TimeInterval
    private let sleep: (TimeInterval) async throws -> Void
    private let now: () -> Date
    private var wake: Task<Void, Never>?
    /// The pass running now. Passes never overlap: a PUT of an older pass still in flight could otherwise recreate a
    /// profile a newer pass deleted. A change during a pass schedules another one after it.
    private var pass: Task<Report, Error>?
    /// Passes that failed in a row; the next wake waits `retryDelay(failures:)`.
    private(set) var failures = 0
    /// When the last pass failed: a retry is due `retryDelay(failures:)` after it, by the wall clock.
    private var failedAt: Date?
    private(set) var receipt = Receipt()
    private var loadedAccount: String?

    init(database: RecapDatabase, store: SpeakerStore? = nil, http: any AccountHTTPTransport = AccountURLSession(),
         baseURL: URL? = nil, session: @escaping () -> AccountSession?,
         libraryID: @escaping (Database) throws -> String? = VoiceprintSync.storedLibraryID,
         enabled: @escaping () -> Bool = VoiceprintSync.serverModeOn, defaults: UserDefaults = .standard,
         debounce: TimeInterval = 30, sleep: @escaping (TimeInterval) async throws -> Void = { try await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) },
         now: @escaping () -> Date = Date.init) {
        self.database = database; self.store = store ?? SpeakerStore(database: database); self.http = http; self.pinnedBaseURL = baseURL
        self.session = session; self.libraryID = libraryID; self.enabled = enabled; self.defaults = defaults
        self.debounce = debounce; self.sleep = sleep; self.now = now
    }

    /// 1.6's `server_library` row; nil until that migration ran (no table) or before a library id exists.
    nonisolated static func storedLibraryID(_ db: Database) throws -> String? {
        guard try db.tableExists("server_library") else { return nil }
        return try String.fetchOne(db, sql: "SELECT library_id FROM server_library WHERE id=1")
    }

    /// Voiceprint sync sends only in the two server modes (contract 7.2); This iPhone only sends nothing and deletes
    /// nothing on the server by switching, but a profile deleted on the phone is still deleted there. The mode is the one
    /// in force, so an owner who never chose syncs once the default is Server only (the server has been ready here and
    /// On-Device Only is off, `ServerProcessingMode.resolved`).
    nonisolated static func serverModeOn() -> Bool {
        let stored = AccountSettings.standard.string(forKey: ServerProcessingMode.settingKey)
        let onDeviceOnly = AccountSettings.standard.bool(forKey: ServerProcessingMode.onDeviceOnlyKey)
        let ready = (try? AccountConfiguration.ordinarySession()).map { ServerProcessingEngine.serverReady(account: $0.accountID) } ?? false
        return ServerProcessingMode.resolved(stored, serverReady: ready, onDeviceOnly: onDeviceOnly).usesServer
    }

    // MARK: Triggers

    /// A voice table changed: one pass after `debounce`, however many changes arrive meanwhile.
    func noteChange() {
        guard wake == nil else { return }
        let sleep = self.sleep, debounce = self.debounce
        wake = Task { [weak self] in
            do { try await sleep(debounce) } catch { return }
            await self?.wakeUp()
        }
    }
    private func wakeUp() async {
        wake = nil
        do {
            _ = try await sync()
            failures = 0; failedAt = nil
        } catch {
            BackgroundRetryDiagnostics.record("voiceprint_sync", error)
            failures += 1; failedAt = now()
            retryLater()
        }
    }
    /// 30 s after the first failure, doubling, at most 5 minutes.
    nonisolated static func retryDelay(failures: Int) -> TimeInterval {
        min(30 * pow(2, Double(max(failures, 1) - 1)), 300)
    }
    private func retryLater() {
        guard wake == nil else { return }
        let sleep = self.sleep, delay = Self.retryDelay(failures: failures)
        wake = Task { [weak self] in
            do { try await sleep(delay) } catch { return }
            await self?.wakeUp()
        }
    }
    /// The retry timer does not run while the app is suspended (and its sleep does not count time the device slept), so
    /// every engine round (a wake, app open, a file close) calls this: once the backoff has passed by the wall clock and no
    /// pass is running, the failed pass runs now, without the debounce. Before that it does nothing, so the backoff holds.
    func retryFailedPass() {
        guard failures > 0, pass == nil, let failedAt, now().timeIntervalSince(failedAt) >= Self.retryDelay(failures: failures) else { return }
        wake?.cancel()
        wake = Task { [weak self] in await self?.wakeUp() }
    }
    /// Whether voice table changes need a pass: in a server mode, and in This iPhone only while the server still holds
    /// documents this phone sent (so a deletion reaches it). 1.6's engine calls `noteChange()` while this is true.
    func wantsChanges() -> Bool {
        loadReceipt()
        return enabled() || !receipt.sent.isEmpty
    }
    /// `/v1/me` showed `epoch`: a different one than last time means the server's data was started fresh.
    func noteEpoch(_ epoch: String) {
        loadReceipt()
        guard receipt.epoch != epoch else { return }
        receipt.epoch = epoch; receipt.fullPending = true; saveReceipt()
        // A running voice-table watch sees no change from this (the epoch is not in those tables): schedule the pass.
        noteChange()
    }
    /// A Restore put the library back: send everything again.
    func libraryRestored() {
        loadReceipt()
        receipt.fullPending = true
        saveReceipt()
    }

    // MARK: One pass

    /// Runs one pass, after any pass already running.
    @discardableResult
    func sync() async throws -> Report {
        while let running = pass { _ = try? await running.value }
        // The pass clears itself before it finishes, so a waiter that resumes never finds a finished pass still set
        // (awaiting a finished task does not suspend; a waiter spinning on one would starve the main actor).
        let task = Task { () async throws -> Report in
            defer { self.pass = nil }
            return try await self.runPass()
        }
        pass = task
        return try await task.value
    }

    private func runPass() async throws -> Report {
        guard let session = session() else { return Report() }
        loadReceipt(account: session.accountID)
        guard enabled() else { return try await deletionsOnly(token: session.token) }
        let readLibrary = libraryID, store = self.store
        let (documents, library) = try await database.queue.read { db -> ([VoiceprintDocument], String?) in
            guard let library = try readLibrary(db)?.lowercased() else { return ([], nil) }
            return (try VoiceprintDocument.read(db, libraryID: library, store: store), library)
        }
        guard let library else { return Report() }
        var replace = false
        if receipt.libraryID != library {
            // A fresh library on this phone (or a first pass): the full pass below asks the server which library it has.
            receipt = Receipt(libraryID: library, revisionFloor: receipt.revisionFloor, epoch: receipt.epoch, fullPending: true)
        }
        var report = Report()
        var onServer = Set(receipt.sent.keys)
        let full = receipt.fullPending
        if full {
            let listing = try await list(token: session.token)
            onServer = Set(listing.profiles.keys)
            // The server holds another library: its documents are another library's numbering, and this phone is the
            // source of truth, so the first upload replaces it.
            replace = listing.library != nil && listing.library != library
            raiseFloor(over: listing.profiles.values.max())
            receipt.sent = listing.library == library ? listing.profiles : [:]
            receipt.hashes = [:]
            // A reset or restored server may hold none of the audio: send every enrollment again (the server answers an
            // identical one without storing it twice).
            receipt.enrollments = [:]
        }
        var owners: [String: String] = [:]
        for document in documents { for id in document.enrollmentIDs { owners[id] = document.profileKey } }
        for (id, owner) in owners where receipt.enrollmentOwners[id].map({ $0 != owner }) ?? false {
            receipt.enrollments[id] = nil
        }
        for document in documents {
            let hash = try document.contentHash()
            if !full, receipt.hashes[document.profileKey] == hash { continue }
            // Audio no profile on the server references yet is an orphan the server sweeps after an hour. Until this
            // document lands, audio sent for it in this pass is not counted as sent, so a later pass sends it again.
            var fresh: [String] = []
            do {
                for id in document.enrollmentIDs.sorted() where receipt.enrollments[id] == nil {
                    if try await uploadEnrollment(id, library: library, token: session.token, replace: &replace) {
                        report.enrollments.append(id); fresh.append(id)
                    }
                }
                for id in document.enrollmentIDs { receipt.enrollmentOwners[id] = document.profileKey }
                if try await put(document, hash: hash, token: session.token, replace: &replace) {
                    for id in document.enrollmentIDs { receipt.unconfirmed?[id] = nil }
                    report.sent.append(document.profileKey)
                } else {
                    unsent(fresh); report.skipped.append(document.profileKey)
                }
            } catch {
                unsent(fresh)
                throw error
            }
        }
        let local = Set(documents.map(\.profileKey))
        for key in onServer.subtracting(local).sorted(by: { ($0.count, $0) < ($1.count, $1) }) {
            try await delete(key, token: session.token)
            report.deleted.append(key)
        }
        // Enrollments no document references any more were deleted with their documents on the server.
        let referenced = documents.reduce(into: Set<String>()) { $0.formUnion($1.enrollmentIDs) }
        receipt.enrollments = receipt.enrollments.filter { referenced.contains($0.key) }
        receipt.enrollmentOwners = receipt.enrollmentOwners.filter { referenced.contains($0.key) }
        // Unconfirmed audio stays a server copy until the server has swept it, whether or not a document still uses it.
        let checked = now()
        receipt.unconfirmed = receipt.unconfirmed?.filter { checked.timeIntervalSince($0.value) < Self.unconfirmedWindow }
        if receipt.unconfirmed?.isEmpty == true { receipt.unconfirmed = nil }
        receipt.fullPending = false
        saveReceipt()
        return report
    }

    /// This iPhone only: DELETE every profile the receipt says the server holds and the phone no longer has (every one,
    /// when the phone's library was replaced: its ids name other people). No PUT, no audio upload, no listing.
    private func deletionsOnly(token: String) async throws -> Report {
        guard !receipt.sent.isEmpty else { return Report() }
        let readLibrary = libraryID
        let (local, library) = try await database.queue.read { db -> (Set<String>, String?) in
            (try VoiceprintDocument.profileKeys(db), try readLibrary(db)?.lowercased())
        }
        let keep = library != nil && library != receipt.libraryID ? Set<String>() : local
        var report = Report()
        for key in Set(receipt.sent.keys).subtracting(keep).sorted(by: { ($0.count, $0) < ($1.count, $1) }) {
            try await delete(key, token: token)
            report.deleted.append(key)
        }
        // The server dropped the audio of every enrollment whose document was deleted. Audio with no known owner stays
        // in the receipt, so the server is still treated as holding it.
        receipt.enrollments = receipt.enrollments.filter { receipt.enrollmentOwners[$0.key].map { receipt.sent[$0] != nil } ?? true }
        saveReceipt()
        return report
    }

    private func raiseFloor(over revision: Int64?) {
        if let revision { receipt.revisionFloor = max(receipt.revisionFloor, revision + 1) }
    }

    /// PUTs one document. A `stale` or `conflict` answer raises the floor past the server's revision and sends once
    /// more; `library-changed` sends once more replacing the server's library. Answers false when the server keeps
    /// refusing (left for the next pass).
    private func put(_ document: VoiceprintDocument, hash: String, token: String, replace: inout Bool) async throws -> Bool {
        var document = document
        for attempt in 0..<2 {
            document.revision = max(document.revision, receipt.revisionFloor)
            var request = request("v1/processing/voices/profiles/\(document.profileKey)", method: "PUT", token: token)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            if replace { request.setValue("1", forHTTPHeaderField: "X-Recap-Library-Replace") }
            request.httpBody = try document.body()
            let (status, error, _) = try await send(request)
            if status == 200 {
                if replace { replace = false; receipt.sent = [:]; receipt.hashes = [:]; receipt.enrollments = [:] }
                receipt.sent[document.profileKey] = document.revision
                receipt.hashes[document.profileKey] = hash
                saveReceipt()
                return true
            }
            guard status == 409, attempt == 0 else { throw SyncError.status(status, error) }
            switch error {
            case "stale", "conflict":
                let listing = try await list(token: token)
                raiseFloor(over: max(listing.profiles[document.profileKey] ?? 0, document.revision))
            case "library-changed":
                replace = true
            default:
                throw SyncError.status(status, error)
            }
        }
        return false
    }

    /// Uploads one enrollment's PCM. A forgotten enrollment (`segment-deleted`) is never sent again; `conflict` means
    /// the server holds other audio under this id, which never happens for the phone's own ids, so it is left alone.
    private func uploadEnrollment(_ id: String, library: String, token: String, replace: inout Bool) async throws -> Bool {
        guard let pcm = try await database.queue.read({ try VoiceprintDocument.enrollmentAudio($0, id: id) }) else { return false }
        let digest = SHA256.hash(data: pcm).map { String(format: "%02x", $0) }.joined()
        for attempt in 0..<2 {
            var request = request("v1/processing/voices/enrollments/\(id)/audio", method: "PUT", token: token)
            request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            request.setValue(digest, forHTTPHeaderField: "X-Pcm-Sha256")
            request.setValue(library, forHTTPHeaderField: "X-Recap-Library-Id")
            if replace { request.setValue("1", forHTTPHeaderField: "X-Recap-Library-Replace") }
            request.httpBody = pcm
            let (status, error, _) = try await send(request)
            if status == 200 {
                if replace { replace = false; receipt.sent = [:]; receipt.hashes = [:]; receipt.enrollments = [:] }
                receipt.enrollments[id] = digest
                saveReceipt()
                return true
            }
            if status == 409, error == "segment-deleted" || error == "conflict" { return false }
            if status == 409, error == "library-changed", attempt == 0 { replace = true; continue }
            throw SyncError.status(status, error)
        }
        return false
    }

    private func unsent(_ enrollments: [String]) {
        guard !enrollments.isEmpty else { return }
        let sentAt = now()
        for id in enrollments {
            receipt.enrollments[id] = nil
            receipt.unconfirmed = (receipt.unconfirmed ?? [:]).merging([id: sentAt]) { _, new in new }
        }
        saveReceipt()
    }

    private func delete(_ key: String, token: String) async throws {
        let (status, error, _) = try await send(request("v1/processing/voices/profiles/\(key)", method: "DELETE", token: token))
        guard status == 200 else { throw SyncError.status(status, error) }
        receipt.sent[key] = nil
        receipt.hashes[key] = nil
        let enrollments = receipt.enrollmentOwners.filter { $0.value == key }.map(\.key)
        for id in enrollments {
            receipt.enrollments[id] = nil
            receipt.enrollmentOwners[id] = nil
        }
        saveReceipt()
    }

    private func list(token: String) async throws -> (library: String?, profiles: [String: Int64]) {
        let (status, error, body) = try await send(request("v1/processing/voices", method: "GET", token: token))
        guard status == 200, let object = body else { throw SyncError.status(status, error) }
        var profiles: [String: Int64] = [:]
        for item in object["profiles"] as? [[String: Any]] ?? [] {
            guard let key = item["profile_key"] as? String, let revision = (item["revision"] as? NSNumber)?.int64Value else { throw SyncError.badResponse }
            profiles[key] = revision
        }
        return ((object["library_id"] as? String)?.lowercased(), profiles)
    }

    // MARK: HTTP

    private func request(_ path: String, method: String, token: String) -> URLRequest {
        var request = URLRequest(url: baseURL.appendingPathComponent(path))
        request.httpMethod = method
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue(Self.apiVersion, forHTTPHeaderField: "X-Recap-Processing-Api")
        return request
    }

    private func send(_ request: URLRequest) async throws -> (Int, String?, [String: Any]?) {
        let (data, response) = try await http.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw SyncError.badResponse }
        let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        return (http.statusCode, object?["error"] as? String, object)
    }

    // MARK: Receipt

    private var receiptKey: String? { loadedAccount.map { "voiceprints.\($0)" } }

    /// Whether the server may hold voiceprints this phone sent for `account`: a profile document or enrollment audio
    /// (enrollment audio comes from a recording, so a Forget of its range must reach the server, contract 7.2). Stored
    /// per account on every receipt save; the engine reads it so a Forget in This iPhone only still goes out.
    nonisolated static func hasServerCopy(defaults: UserDefaults, account: String) -> Bool {
        let key = onServerKey(account)
        if defaults.object(forKey: key) != nil { return defaults.bool(forKey: key) }
        // Receipts written before the explicit marker was introduced still prove that this account has a server copy.
        return defaults.data(forKey: "voiceprints.\(account)")
            .flatMap { try? JSONDecoder().decode(Receipt.self, from: $0) }
            .map(holdsServerCopy) ?? false
    }
    nonisolated static func onServerKey(_ account: String) -> String { "voiceprints.onServer.\(account)" }
    nonisolated private static func holdsServerCopy(_ receipt: Receipt) -> Bool {
        !receipt.sent.isEmpty || !receipt.enrollments.isEmpty || !(receipt.unconfirmed ?? [:]).isEmpty
    }

    private func loadReceipt(account: String? = nil) {
        let account = account ?? session()?.accountID
        guard let account, account != loadedAccount else { return }
        loadedAccount = account
        receipt = defaults.data(forKey: "voiceprints.\(account)").flatMap { try? JSONDecoder().decode(Receipt.self, from: $0) } ?? Receipt()
    }

    private func saveReceipt() {
        if let receiptKey, let loadedAccount, let data = try? JSONEncoder().encode(receipt) {
            defaults.set(data, forKey: receiptKey)
            defaults.set(Self.holdsServerCopy(receipt), forKey: Self.onServerKey(loadedAccount))
        }
    }
}
