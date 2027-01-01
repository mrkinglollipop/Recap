import CryptoKit
import Foundation
import GRDB

/// Ownership of the Batch API's POST. Once the phone knows the provider batch ID,
/// the existing BatchWorker handles polling, results and spend at the batch price.
struct ServerFirstRecapBatch {
    struct Entry: Codable, Equatable {
        let id: UUID
        let submission: Int64
        let accountID: String
        let reference: ServerFirstRecapReference
        let credential: ServerFirstRecapHandoff.Credential
        let authentication: Data
        let inputDigests: [String]
        let photoRequestDigests: [String: String]?
        let expiry: Int64
    }

    enum State {
        case waiting
        case reply(ServerProcessingWire.FirstRecapReply, refused: Bool, mayPublish: Bool)
        case unsent(invalidated: Bool)
        case writerChanged
        case unconfirmed
    }

    let queue: ProcessingQueue
    let keys: ProviderKeyStoring
    var secrets = ServerFirstRecapSecretStore()
    var session: () throws -> AccountSession? = { try AccountConfiguration.ordinarySession() }
    var api: (AccountSession) -> ServerFirstRecapAPI = { ServerProcessingClient(token: $0.token) }
    var pilot: ServerFirstRecapPilot?

    func available(account: String) -> Bool {
        guard (try? enabled()) == true, let session = try? session(),
              pilot?.permits(session) != false else { return false }
        return (try? keys.readClaude(account: account)) != nil
    }

    /// The server may take this batch's create: then no photo goes in it.
    func mayTakeCreates() -> Bool { (try? enabled()) == true }

    private func enabled() throws -> Bool {
        try queue.store.database.queue.read { try ServerFirstRecapPolicy.dispatchEnabled($0) }
    }

    static func migrate(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE server_first_recap_batch(
                submission_id INTEGER PRIMARY KEY REFERENCES batch_submission(id) ON DELETE CASCADE,
                id TEXT NOT NULL UNIQUE, account_id TEXT NOT NULL, expires_at INTEGER NOT NULL,
                body BLOB NOT NULL, saved INTEGER NOT NULL DEFAULT 0
            )
            """)
    }

    func reserve(submission: Int64, account: String, request: URLRequest, jobIDs: Set<Int64>, now: Int64) throws -> Entry? {
        guard try enabled(), let session = try? session(), pilot?.permits(session) != false,
              let wire = try? ServerFirstRecapDelivery.Wire(request: request, provider: .anthropic, account: account, secrets: secrets)
        else { return nil }
        return try queue.store.database.queue.write { db in
            guard try ServerFirstRecapPolicy.dispatchEnabled(db), try !ServerProcessingMode.onDeviceOnly(db),
                  let library = try ServerFirstRecapReference.libraryID(db),
                  let selected = try members(db, submission: submission), selected.ids == jobIDs,
                  let conversation = Int64(selected.first.target),
                  let secret = try secrets.read(), try wire.credential.matches(keys, secret: secret) else { return nil }
            // No photo goes to the server: BatchWorker offers the members' text-only copies.
            guard !Self.carriesImages(wire.body) else { return nil }
            let photoDigests: [String: String] = [:]
            let digest = Self.digest(wire.body)
            let entry = Entry(id: UUID(), submission: submission, accountID: session.accountID,
                              reference: .init(libraryID: library, conversationID: conversation, inputSHA256: digest),
                              credential: wire.credential, authentication: wire.envelopeAuthenticationCode,
                              inputDigests: selected.lines.map(Self.digest), photoRequestDigests: photoDigests, expiry: now + ServerFirstRecapHandoff.maximumAge)
            try db.execute(sql: "INSERT INTO server_first_recap_batch(submission_id,id,account_id,expires_at,body) VALUES(?,?,?,?,?)",
                           arguments: [submission, entry.id.uuidString, entry.accountID, entry.expiry, try JSONEncoder().encode(entry)])
            return entry
        }
    }

    func entries() throws -> [(entry: Entry, saved: Bool)] {
        try queue.store.database.queue.read { db in
            try Row.fetchAll(db, sql: "SELECT body,saved FROM server_first_recap_batch ORDER BY submission_id").map { row in
                (try JSONDecoder().decode(Entry.self, from: row["body"]), row["saved"])
            }
        }
    }

    static func invalidated(_ db: Database) throws -> [UUID] {
        try String.fetchAll(db, sql: """
            SELECT b.id FROM server_first_recap_batch b WHERE b.saved=0 AND EXISTS (
                SELECT 1 FROM batch_member m JOIN job j ON j.id=m.job_id
                LEFT JOIN conversation c ON c.id=CAST(j.target AS INTEGER)
                WHERE m.submission_id=b.submission_id AND
                  (j.desired=0 OR j.purge_files=1 OR c.id IS NULL OR c.state!='closed' OR j.input_rev!=c.transcript_rev)
            ) ORDER BY b.submission_id
            """).compactMap(UUID.init(uuidString:))
    }

    func admitted(_ db: Database, _ entry: Entry, forUpload: Bool = true) throws -> Bool {
        if forUpload, try !ServerFirstRecapPolicy.dispatchEnabled(db) { return false }
        guard try !ServerProcessingMode.onDeviceOnly(db),
              try ServerFirstRecapReference.libraryID(db) == entry.reference.libraryID,
              let current = try session(), current.accountID == entry.accountID,
              !forUpload || pilot?.permits(current) != false,
              let secret = try secrets.read(), try entry.credential.matches(keys, secret: secret),
              let selected = try members(db, submission: entry.submission)
        else { return false }
        return selected.lines.map(Self.digest) == entry.inputDigests
    }

    private func members(_ db: Database, submission: Int64) throws -> (first: ProcessingQueue.Job, ids: Set<Int64>, lines: [Data])? {
        guard try Bool.fetchOne(db, sql: "SELECT state='creating' AND purge_remote=0 AND creates=1 FROM batch_submission WHERE id=?",
                                arguments: [submission]) == true else { return nil }
        let rows = try Row.fetchAll(db, sql: """
            SELECT j.*, bm.custom_id FROM batch_member bm JOIN job j ON j.id=bm.job_id
            WHERE bm.submission_id=? AND bm.result_at IS NULL ORDER BY j.id
            """, arguments: [submission])
        guard rows.allSatisfy({ AnthropicBatchWire.isRecoveryID($0["custom_id"]) }) else { return nil }
        let jobs = rows.map(ProcessingQueue.Job.init)
        let lines = try queue.batchFileLines(db, submission: submission)
        guard let first = jobs.first, jobs.map(\.id) == lines.map(\.jobID),
              try jobs.allSatisfy({ job in
                  try job.provider == ProcessingProvider.anthropic.rawValue && ServerFirstRecapReference.isEligible(db, job: job)
                      && !ServerFirstRecapPolicy.chosePhone(db, generation: job.generation)
              }) else { return nil }
        let photoIDs = lines.flatMap { PhotoAttachments.identifiers(in: $0.line) }
        if !photoIDs.isEmpty {
            let show = try AccountSettings.object(db, forKey: PhotoPreferences.showKey) as? NSNumber
            let claude = try AccountSettings.object(db, forKey: PhotoPreferences.claudeKey) as? NSNumber
            guard show?.boolValue == true, claude?.boolValue == true else { return nil }
        }
        return (first, Set(jobs.map(\.id)), lines.map(\.line))
    }

    func advance(_ entry: Entry, now: Int64, makeRequest: () async throws -> URLRequest?) async throws -> State {
        guard let current = try? session(), current.accountID == entry.accountID else {
            return .waiting
        }
        let client = api(current)
        let alreadySealing = try sealStarted(entry)
        let job: ServerProcessingWire.FirstRecapJob
        if let existing = try await client.lookupFirstRecap(entry.id) {
            job = existing
        } else {
            guard !alreadySealing else { return .unconfirmed }
            if try waitingForPilot(current) { return .waiting }
            guard try isAdmitted(entry), now < entry.expiry else { return try await cancel(entry, api: client) }
            job = try await client.submitFirstRecap(entry.id, reference: entry.reference)
        }
        if job.state == "cancelled" { return try cancellation(job, entry) }
        guard identifies(job, entry) else { throw ServerFirstRecapDelivery.DeliveryError.invalidReply }
        if job.state == "ready" {
            guard job.requestParts == 1, let reply = try await client.firstRecapReply(entry.id, part: 1) else { return .waiting }
            return .reply(reply, refused: job.providerRefused == true, mayPublish: try isAdmitted(entry, forUpload: false))
        }
        if try waitingForPilot(current) { return .waiting }
        guard try isAdmitted(entry) else { return try await cancel(entry, api: client, invalidated: true) }
        // A late-started provider batch can take 24 hours to end. Let the server
        // finish its read-only recovery window even when the upload deadline has passed.
        if now >= entry.expiry, ["queued", "claimed"].contains(job.state) {
            return try await cancel(entry, api: client)
        }
        guard job.state == "queued", job.requestParts == nil else { return .waiting }
        // Unsealed on the server: the part goes up again before the seal, even after an interrupted seal, because
        // the server drops an unsealed upload's part after an hour. The same bytes are accepted as already stored.
        guard let request = try await makeRequest(),
              let wire = try? ServerFirstRecapDelivery.Wire(request: request, provider: .anthropic,
                                                           account: entry.credential.account, secrets: secrets),
              wire.envelopeAuthenticationCode == entry.authentication
        else { return try await cancel(entry, api: client, invalidated: true) }
        try Task.checkCancellation()
        if try waitingForPilot(current) { return .waiting }
        guard try isAdmitted(entry) else { return try await cancel(entry, api: client, invalidated: true) }
        do {
            try await client.putFirstRecapRequest(entry.id, part: 1, envelope: wire.envelope)
        } catch ServerProcessingError.answer(let status, let code) where status == 422 && code == "text-only" {
            // Text only, and no retry changes that: never back to the server. The phone takes it if the owner allows
            // phone writing (BatchWorker records that), else it fails.
            return try await cancel(entry, api: client, invalidated: false)
        }
        if try waitingForPilot(current) { return .waiting }
        guard try isAdmitted(entry) else { return try await cancel(entry, api: client, invalidated: true) }
        try Task.checkCancellation()
        try await queue.store.database.queue.write { db in
            try db.execute(sql: "UPDATE server_first_recap_batch SET seal_started=1 WHERE id=?", arguments: [entry.id.uuidString])
            guard db.changesCount == 1 else { throw ServerFirstRecapDelivery.DeliveryError.changed }
        }
        try await client.completeFirstRecapUpload(entry.id, parts: 1)
        return .waiting
    }

    /// The batch creation acknowledgement releases the server's copy of the ID.
    /// The local batch row retains the credential fingerprint and photo provenance for result collection.
    func mayPublish(submission: Int64, customID: String) async throws -> Bool {
        let state: (Bool, Data?, Int64, Data)? = try await queue.store.database.queue.read { db in
            guard let row = try Row.fetchOne(db, sql: """
                SELECT b.server_created,b.server_context,j.id,j.request_body FROM batch_submission b
                  JOIN batch_member m ON m.submission_id=b.id JOIN job j ON j.id=m.job_id
                WHERE b.id=? AND m.custom_id=? AND j.request_body IS NOT NULL
                """, arguments: [submission, customID]) else { return nil }
            return (row["server_created"], row["server_context"], row["id"], row["request_body"])
        }
        guard let (serverCreated, context, job, body) = state else { return false }
        guard serverCreated else { return true }
        guard let context, let current = try session(), let secret = try secrets.read() else { return false }
        let entry = try JSONDecoder().decode(Entry.self, from: context)
        guard current.accountID == entry.accountID, try entry.credential.matches(keys, secret: secret),
              try queue.calendarPermits(body), let expectedDigests = entry.photoRequestDigests else { return false }
        // The server was sent this member's text-only copy; its stored photos were never part of the request.
        guard let expected = expectedDigests[customID] else { return true }
        guard queue.photosPermitted(), let library = PhotoContext.shared.library else { return false }
        let line = ProcessingQueue.batchLine(key: customID, body: body)
        let hidden = try queue.hiddenPhotos(in: line, job: job)
        let expanded = await PhotoAttachments.expandReporting(PhotoAttachments.removing(hidden, from: line), library: library)
        guard expanded.missing.isEmpty,
              let rebuilt = try AnthropicBatchWire.create(key: "fixture", lines: [expanded.body]).httpBody
        else { return false }
        return try Self.requestDigests(rebuilt)[customID] == expected
    }

    private static func requestDigests(_ body: Data) throws -> [String: String] {
        let json = try JSONSerialization.jsonObject(with: body) as? [String: Any]
        guard let requests = json?["requests"] as? [[String: Any]] else { throw ServerFirstRecapDelivery.DeliveryError.changed }
        var digests: [String: String] = [:]
        for request in requests {
            guard let id = request["custom_id"] as? String, digests[id] == nil else {
                throw ServerFirstRecapDelivery.DeliveryError.changed
            }
            digests[id] = Self.digest(try JSONSerialization.data(withJSONObject: request, options: [.sortedKeys]))
        }
        return digests
    }

    func acknowledge(_ entry: Entry) async throws {
        guard let current = try? session(), current.accountID == entry.accountID else { return }
        try await api(current).acknowledgeFirstRecap(entry.id)
        try remove(entry)
    }

    func remove(_ entry: Entry) throws {
        try queue.store.database.queue.write { try Self.remove($0, entry) }
    }

    static func remove(_ db: Database, _ entry: Entry) throws {
        try db.execute(sql: "DELETE FROM server_first_recap_batch WHERE id=?", arguments: [entry.id.uuidString])
    }

    static func markSaved(_ db: Database, _ entry: Entry) throws {
        try db.execute(sql: "UPDATE server_first_recap_batch SET saved=1 WHERE id=?", arguments: [entry.id.uuidString])
    }

    private func isAdmitted(_ entry: Entry, forUpload: Bool = true) throws -> Bool {
        try queue.store.database.queue.read { try admitted($0, entry, forUpload: forUpload) }
    }

    private func waitingForPilot(_ current: AccountSession) throws -> Bool {
        try queue.store.database.queue.read { db in
            try ServerProcessingEngine.modeInForce(db, session: { current }) == .serverOnly
                && ServerFirstRecapPolicy.pilotAdmission(db) == .unknown
        }
    }

    private func cancel(_ entry: Entry, api: ServerFirstRecapAPI, invalidated: Bool = false) async throws -> State {
        let job = try await api.cancelFirstRecap(entry.id)
        if identifies(job, entry), ["sending", "uncertain", "ready"].contains(job.state) { return .waiting }
        return try cancellation(job, entry, invalidated: invalidated)
    }

    private func cancellation(_ job: ServerProcessingWire.FirstRecapJob, _ entry: Entry, invalidated: Bool = false) throws -> State {
        let tombstone = job.libraryId == nil && job.conversationId == nil && job.inputSha256 == nil
        guard job.jobId == entry.id.uuidString.lowercased(), job.state == "cancelled", identifies(job, entry) || tombstone
        else { throw ServerFirstRecapDelivery.DeliveryError.invalidReply }
        guard job.cancelledBeforeSend == true, job.resolution == nil else { return .unconfirmed }
        if job.requestParts == nil, try sealStarted(entry) { return .unconfirmed }
        if job.writerChangedBeforeSend == true { return .writerChanged }
        return .unsent(invalidated: invalidated)
    }

    /// Image content blocks in a Messages batch create body (`"type":"image"` sources).
    static func carriesImages(_ body: Data) -> Bool {
        // Lenient decoding: an upload envelope starts with a binary length prefix, which is not valid UTF-8.
        String(decoding: body, as: UTF8.self).range(of: #""type"\s*:\s*"image""#, options: .regularExpression) != nil
    }

    private func sealStarted(_ entry: Entry) throws -> Bool {
        try queue.store.database.queue.read { db in
            try Bool.fetchOne(db, sql: "SELECT seal_started FROM server_first_recap_batch WHERE id=?",
                              arguments: [entry.id.uuidString]) == true
        }
    }

    private func identifies(_ job: ServerProcessingWire.FirstRecapJob, _ entry: Entry) -> Bool {
        job.jobId == entry.id.uuidString.lowercased() && job.libraryId == entry.reference.libraryID &&
            job.conversationId == entry.reference.conversationID && job.inputSha256 == entry.reference.inputSHA256
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
