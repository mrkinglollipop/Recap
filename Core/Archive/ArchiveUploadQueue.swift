import Foundation
import GRDB

struct ArchiveUploadIdentity {
    let session: AccountSession
    let master: ArchiveMasterKey
    let registryID: String
    let heldKeys: [StoredAccountKey]
}
struct ArchiveNetworkPolicy {
    var connected = true; var wifi = true; var constrained = false
    var lowPower = false; var batteryLow = false; var pluggedIn = true
    func permits(kind: String, cellular: Bool) -> Bool {
        connected && (kind == "journal" || (!constrained && (wifi || cellular) && !(lowPower && batteryLow && !pluggedIn)))
    }
}
/// What one tap of Back Up Now ended with. Success carries the server-confirmed snapshot time.
enum ManualBackupResult: Equatable {
    case succeeded(at: Int64)
    case failed(String)
    case stillUploading

    static let retryMessage = "The backup didn’t finish. Check your internet connection, then tap Back Up Now again."
    static let stillUploadingMessage = "Still uploading. Keep Recap open. Last Backup updates when Recap’s server confirms it."
    static func message(status: StoreStatus) -> String {
        switch status {
        case .signedOut: return "Recap is signed out on this iPhone. Sign in, then tap Back Up Now again."
        case .notWriter: return "Another iPhone is backing up this account. Tap Use This iPhone for Recap, then back up again."
        case .proofRequired: return "Confirm your Apple Account, then tap Back Up Now again."
        case .full: return "Recap’s server is full, so the backup didn’t finish. Your history is still on this iPhone."
        case .verificationFailed: return "Recap couldn’t verify the server’s copy, so the backup didn’t count. Your history is still on this iPhone. Tap Back Up Now to try again."
        case .unreachable: return "Couldn’t reach Recap’s server. Check your internet connection, then tap Back Up Now again."
        case .keyUnavailable: return "Finish setting up your account, then tap Back Up Now."
        default: return "Backups are paused. Tap Back Up Now to try again."
        }
    }
    static func message(code: String?) -> String {
        switch code {
        case "signed-out": return message(status: .signedOut)
        case "not-writer": return message(status: .notWriter)
        case "proof-needed": return message(status: .proofRequired)
        case "full": return message(status: .full)
        case "key-unavailable": return message(status: .keyUnavailable)
        case "digest-mismatch": return message(status: .verificationFailed)
        default: return retryMessage
        }
    }
    static func message(policy: ArchiveNetworkPolicy, kind: String, cellular: Bool) -> String {
        if !policy.connected { return "You’re offline. Connect to the internet, then tap Back Up Now again." }
        if kind != "journal", policy.constrained { return "Low Data Mode is on, so Recap won’t upload the backup. Turn it off for this network, then tap Back Up Now." }
        if kind != "journal", !policy.wifi, !cellular { return "Back Up Over Cellular is off. Connect to Wi-Fi or turn on Back Up Over Cellular, then tap Back Up Now." }
        if kind != "journal", policy.lowPower, policy.batteryLow, !policy.pluggedIn { return "Your battery is low and Low Power Mode is on. Plug in your iPhone, then tap Back Up Now." }
        return retryMessage
    }
    var message: String {
        switch self {
        case .succeeded: return "Backed up."
        case .failed(let text): return text
        case .stillUploading: return Self.stillUploadingMessage
        }
    }
}
struct ArchiveProgress: Codable {
    var status = StoreStatus.keyUnavailable
    var failedSince: Int64?
    var lastSuccess: Int64?
    var notices: [ArchiveAccountEvent] = []
    var reseedEpoch: String?
    var phase = 0
    var cursor: Int64 = 0
    var snapshotKey: String?
    var storesKey: String?
}
/// One serialized driver owns queue transitions. The transport never writes owner_action.
@MainActor final class ArchiveUploadQueue {
    let database: RecapDatabase
    let root: URL
    let router: ArchiveRouter
    let linode: LinodeArchiveBackend
    let snapshots: SnapshotBackup
    let scheduledSnapshots: Bool
    private var backupRequested = false
    /// Database sequence that Back Up Now promised to include. The request remains latched while
    /// an older sealed snapshot finishes, then schedules a new copy.
    private var manualSequence: Int64?
    private let identity: () throws -> ArchiveUploadIdentity?
    private let currentSession: () throws -> AccountSession?
    private let keyTransport: any AccountKeyTransport
    private let now: () -> Int64
    var policy = ArchiveNetworkPolicy()
    var changed: (() -> Void)?
    var sessionEnded: ((AccountSession) -> Void)?
    var beforeJournalCommit: () throws -> Void = {}
    var beforeSend: () throws -> Void = {}
    private var running = false
    private var events: [BackendEvent] = []
    private(set) var progress = ArchiveProgress()
    init(database: RecapDatabase, root: URL, router: ArchiveRouter, linode: LinodeArchiveBackend,
         keyTransport: any AccountKeyTransport, currentSession: @escaping () throws -> AccountSession?,
         identity: @escaping () throws -> ArchiveUploadIdentity?, scheduledSnapshots: Bool = true,
         now: @escaping () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }) throws {
        self.database = database; self.root = root; self.router = router; self.linode = linode
        self.keyTransport = keyTransport; self.currentSession = currentSession; self.identity = identity; self.now = now
        self.scheduledSnapshots = scheduledSnapshots; self.snapshots = SnapshotBackup(database: database, now: now)
        if let data = try read({ try String.fetchOne($0, sql: "SELECT archive_state_a4 FROM profile WHERE id=1") })?.data(using: .utf8) {
            progress = try JSONDecoder().decode(ArchiveProgress.self, from: data)
        }
        try ArchiveFiles.directory(outbox)
        // Fixed plaintext work paths may have survived a kill during a re-seed snapshot.
        for name in ["snapshot.tmp.sqlite", "snapshot.a4.lzfse", "journal.a4.jsonl"] {
            let url = outbox.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
        }
    }
    var outbox: URL { root.appendingPathComponent("archive/outbox", isDirectory: true) }
    func file(_ row: ArchiveObjectRow) -> URL { outbox.appendingPathComponent("a4-\(row.id).rca") }
    func read<T>(_ body: (Database) throws -> T) throws -> T { try database.queue.read(body) }
    func write(_ body: (Database) throws -> Void) throws { try database.queue.write(body) }
    func rows(_ condition: String = "1", arguments: StatementArguments = []) throws -> [ArchiveObjectRow] {
        try read { try ArchiveObjectRow.fetchAll($0, sql: "SELECT * FROM archive_object WHERE \(condition) ORDER BY CASE kind WHEN 'journal' THEN 0 ELSE 1 END,first_action_id,id", arguments: arguments) }
    }
    /// DB-3: the 10-s tick ends here, so wait for the writer lock off the main thread.
    private func save() async throws {
        let json = String(decoding: try JSONEncoder().encode(progress), as: UTF8.self)
        try await database.queue.write { try $0.execute(sql: "UPDATE profile SET archive_state_a4=? WHERE id=1", arguments: [json]) }
        changed?()
    }
    /// DB-3: snapshot copy, integrity check, compression, digest and sealing read or write the
    /// whole file, so they run on a background thread while the main actor waits without blocking.
    nonisolated private static func offMain<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await Task.detached(priority: .utility) { try work() }.value
    }
    private func isCurrent(_ captured: ArchiveUploadIdentity) throws -> Bool {
        guard let current = try identity() else { return false }
        return current.session == captured.session && current.registryID == captured.registryID
    }
    private enum SnapshotStagingAbort: Error {
        case cancelled
        case superseded
    }
    private func requireCurrent(_ captured: ArchiveUploadIdentity) throws {
        guard try isCurrent(captured) else { throw ArchiveBackendError.unavailable }
    }
    /// In-memory guard scoped to DB snapshot staging before PUT; durable account/epoch/row predicates
    /// live inside the snapshot writer transactions so unrelated uploads add no extra reads.
    private func requireCurrentSnapshotStaging(_ captured: ArchiveUploadIdentity, epoch: String) throws {
        if Task.isCancelled { throw SnapshotStagingAbort.cancelled }
        try requireCurrent(captured)
        guard !epoch.isEmpty,
              let accountState = linode.accountState,
              accountState.accountId == captured.session.accountID,
              accountState.epoch == epoch else {
            throw SnapshotStagingAbort.superseded
        }
    }
    /// Removes `file(row)` only when SQLite confirms no live staged or uploading row owns `row.id`.
    /// A failed read is never treated as proof that the file is unowned.
    private func removeUnownedStagedFile(for row: ArchiveObjectRow) {
        guard let owned = try? read({
            try Bool.fetchOne(
                $0,
                sql: "SELECT EXISTS(SELECT 1 FROM archive_object WHERE id=? AND state IN ('staged','uploading'))",
                arguments: [row.id]
            ) ?? true
        }), !owned else { return }
        if FileManager.default.fileExists(atPath: file(row).path) { try? FileManager.default.removeItem(at: file(row)) }
    }
    func receive(_ event: BackendEvent) { events.append(event) }
    func backUpNow() async {
        backupRequested = true
        manualSequence = (try? read { try Int64.fetchOne($0, sql: "SELECT value FROM change_seq WHERE id=1") }) ?? manualSequence
        // A concurrent tick consumes the request, or the next serialized tick does.
        while running { do { try await Task.sleep(for: .milliseconds(20)) } catch { return } }
        await tick()
    }
    /// The Back Up Now button: request a forced snapshot and journal, then follow those objects
    /// until the server confirms them (HEAD match), something refuses them, or the wait runs out.
    /// The upload itself runs in the background session, so the first tick alone only starts it.
    func manualBackup(timeout: Duration = .seconds(120), poll: Duration = .milliseconds(500), tickEvery: Int = 10) async -> ManualBackupResult {
        let start = (try? read { try Int64.fetchOne($0, sql: "SELECT MAX(id) FROM archive_object") }) ?? nil
        await backUpNow()
        let clock = ContinuousClock(), deadline = clock.now.advanced(by: timeout)
        var polls = 0, tracked = Set<Int64>()
        while true {
            if let result = manualOutcome(since: start ?? 0, tracked: &tracked) { return result }
            guard clock.now < deadline else { return .stillUploading }
            do { try await Task.sleep(for: poll) } catch { return .stillUploading }
            polls += 1
            // Completions arrive through the backend's events and the runtime's own tick;
            // an occasional tick here also catches a completion that was lost.
            if polls % max(tickEvery, 1) == 0 { await tick() }
        }
    }
    /// nil while the manual backup is still in flight. `tracked` keeps an older in-flight object
    /// this run picked up (a retried snapshot reuses its row) after it reaches 'verified'.
    func manualOutcome(since start: Int64, tracked: inout Set<Int64>) -> ManualBackupResult? {
        if progress.status != .ready { return .failed(ManualBackupResult.message(status: progress.status)) }
        let known = tracked.map(String.init).joined(separator: ",")
        guard let targets = try? rows("kind IN ('db','journal') AND store='linode' AND (id>? OR state NOT IN ('verified','failed') OR id IN (\(known.isEmpty ? "NULL" : known)))", arguments: [start]) else {
            return .failed(ManualBackupResult.retryMessage)
        }
        tracked.formUnion(targets.map(\.id))
        guard !targets.isEmpty else {
            return progress.reseedEpoch == nil ? .failed(ManualBackupResult.retryMessage) : nil
        }
        let details = (try? read { db in
            try Row.fetchAll(db, sql: "SELECT id,last_error,verified_at FROM archive_object WHERE id IN (\(targets.map { String($0.id) }.joined(separator: ",")))")
        }) ?? []
        let errors = Dictionary(uniqueKeysWithValues: details.map { ($0["id"] as Int64, $0["last_error"] as String?) })
        let activeTargets = targets.filter {
            !($0.kind == "db" && $0.state == "failed" && (errors[$0.id] ?? nil) == "epoch-superseded")
        }
        guard !activeTargets.isEmpty else {
            return progress.reseedEpoch == nil ? .failed(ManualBackupResult.retryMessage) : nil
        }
        if activeTargets.contains(where: { $0.state == "failed" }) { return .failed(ManualBackupResult.message(status: .verificationFailed)) }
        // handle() leaves a refused object waiting with a backoff; Back Up Now cleared older backoffs first.
        if let refused = activeTargets.first(where: { ["pending", "staged", "uploaded"].contains($0.state) && ($0.nextAttempt ?? 0) > now() && (errors[$0.id] ?? nil) != nil }) {
            return .failed(ManualBackupResult.message(code: errors[refused.id] ?? nil))
        }
        let requiredSequence = manualSequence ?? 0
        let covered = (try? read { db in
            try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM archive_object a JOIN snapshot_a7 s USING(object_key) WHERE a.kind='db' AND a.state='verified' AND s.copied_seq>=?)", arguments: [requiredSequence]) ?? false
        }) ?? false
        if activeTargets.allSatisfy({ $0.state == "verified" }), covered {
            let snapshot = details.filter { row in activeTargets.contains { $0.id == row["id"] as Int64 && $0.kind == "db" } }.compactMap { $0["verified_at"] as Int64? }.max()
            return .succeeded(at: snapshot ?? details.compactMap { $0["verified_at"] as Int64? }.max() ?? now())
        }
        let cellular = (try? read { try Bool.fetchOne($0, sql: "SELECT upload_on_cellular FROM profile WHERE id=1") ?? false }) ?? false
        if let blocked = activeTargets.first(where: { ($0.state == "pending" || $0.state == "staged") && !policy.permits(kind: $0.kind, cellular: cellular) }) {
            return .failed(ManualBackupResult.message(policy: policy, kind: blocked.kind, cellular: cellular))
        }
        return nil
    }
    func drainBackgroundEvents() async {
        while running { do { try await Task.sleep(for: .milliseconds(20)) } catch { return } }
        await tick()
    }
    func tick() async {
        guard !running else { return }; running = true; defer { running = false }
        let tickSession = try? currentSession()
        do {
            guard try currentSession() != nil else { progress.status = .signedOut; try await save(); return }
            guard let context = try identity() else { progress.status = .keyUnavailable; try await save(); return }
            let state = try await linode.state(); try requireCurrent(context)
            guard state.accountId == context.session.accountID else { throw ArchiveBackendError.response }
            progress.notices = Array(Dictionary((progress.notices + state.events).map { ($0.id, $0) }, uniquingKeysWith: { old, _ in old }).values).sorted { $0.id < $1.id }
            if !state.writer {
                progress.status = .notWriter
                let lostAt = now()
                try await database.queue.write { try $0.execute(sql: "UPDATE profile SET writer_lost_at=COALESCE(writer_lost_at,?) WHERE id=1", arguments: [lostAt]) }
                try await save(); return
            }
            progress.status = .ready; progress.failedSince = nil; progress.lastSuccess = now()
            try await database.queue.write { try $0.execute(sql: "UPDATE profile SET writer_lost_at=NULL WHERE id=1") }
            let previousEpoch = try read { try String.fetchOne($0, sql: "SELECT server_epoch FROM profile WHERE id=1") }
            if previousEpoch != state.epoch {
                if previousEpoch == nil && progress.reseedEpoch == nil {
                    try write { try $0.execute(sql: "UPDATE profile SET server_epoch=? WHERE id=1", arguments: [state.epoch]) }
                } else if progress.reseedEpoch != state.epoch {
                    for row in try rows("kind='db' AND state IN ('pending','staged')") {
                        if FileManager.default.fileExists(atPath: file(row).path) { try FileManager.default.removeItem(at: file(row)) }
                        try write { try $0.execute(sql: "UPDATE archive_object SET state='failed',last_error='epoch-superseded' WHERE id=?", arguments: [row.id]) }
                    }
                    progress.reseedEpoch = state.epoch; progress.phase = 0; progress.cursor = 0; progress.snapshotKey = nil; progress.storesKey = nil
                    try await save()
                }
            } else if progress.reseedEpoch != nil {
                // A live transfer/reset can align stored `server_epoch` with `state.epoch` while an older
                // in-memory reseed is still active; clear it and retire any leftover unsent DB rows.
                for row in try rows("kind='db' AND state IN ('pending','staged')") {
                    if FileManager.default.fileExists(atPath: file(row).path) { try FileManager.default.removeItem(at: file(row)) }
                    try write { try $0.execute(sql: "UPDATE archive_object SET state='failed',last_error='epoch-superseded' WHERE id=?", arguments: [row.id]) }
                }
                progress.reseedEpoch = nil; progress.phase = 0; progress.cursor = 0; progress.snapshotKey = nil; progress.storesKey = nil
                try await save()
            }
            if progress.reseedEpoch != nil, progress.phase < 3 {
                try await reseedFoundation(context); try requireCurrent(context)
            }
            // HEAD first, including after a kill between server commit and local journal commit.
            try await linode.reconcile(inFlight: rows("store='linode' AND state IN ('uploading','uploaded')")); try requireCurrent(context)
            let completions = events; events.removeAll()
            for event in completions {
                guard let row = try rows("object_key=? AND state IN ('uploading','uploaded')", arguments: [event.objectKey]).first else { continue }
                do {
                    if let error = event.error { try handle(error, row: row) }
                    else {
                        try write { try $0.execute(sql: "UPDATE archive_object SET state='uploaded' WHERE id=?", arguments: [row.id]) }
                        try await verify(row, context: context)
                    }
                } catch { try requireCurrent(context); try handle(error, row: try rows("id=?", arguments: [row.id]).first) }
                if progress.status != .ready { if progress.status == .signedOut { sessionEnded?(context.session) }; try await save(); return }
            }
            for row in try rows("state='uploaded'") {
                if row.nextAttempt.map({ $0 > now() }) == true { continue }
                do { try await verify(row, context: context) }
                catch { try requireCurrent(context); try handle(error, row: row) }
                if progress.status != .ready { break }
            }
            if progress.reseedEpoch == nil || progress.phase >= 3 {
                try Task.checkCancellation()
                let manual = backupRequested
                if scheduledSnapshots, progress.reseedEpoch == nil {
                    try await snapshots.schedule(ordinal: context.master.keyID, force: manual, epoch: state.epoch)
                }
                try buildJournal(context, force: manual)
                try scanAudio(context)
                if manual {
                    try write { try $0.execute(sql: "UPDATE archive_object SET next_attempt_at=NULL WHERE state IN ('pending','staged','uploaded') AND last_error!='digest-mismatch'") }
                    let required = manualSequence ?? 0
                    let freshSnapshotExists = try read { db in
                        try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM archive_object a JOIN snapshot_a7 s USING(object_key) WHERE a.kind='db' AND a.state NOT IN ('failed') AND (s.copied_seq>=? OR (s.copied_seq IS NULL AND a.state='pending')))", arguments: [required]) ?? false
                    }
                    if freshSnapshotExists { backupRequested = false }
                }
                for row in try rows("state IN ('pending','staged')") {
                    try Task.checkCancellation()
                    if row.nextAttempt.map({ $0 > now() }) == true { continue }
                    // A journal failure blocks later journal objects, not audio or snapshots. A failed (mismatched)
                    // journal no longer does: its actions go up again in a fresh object (`buildJournal`).
                    if row.kind == "journal", try rows("kind='journal' AND state NOT IN ('verified','failed')").first?.id != row.id { continue }
                    if progress.reseedEpoch != nil && row.kind != "journal" && row.objectKey != progress.snapshotKey { continue }
                    do { try await send(row, context: context, epoch: state.epoch) }
                    catch let abort as SnapshotStagingAbort { throw abort }
                    catch { try requireCurrent(context); try handle(error, row: row) }
                    if progress.status != .ready { break }
                }
            }
            if progress.status == .ready { try await finishReseed(context) }
            if scheduledSnapshots, progress.status == .ready, progress.reseedEpoch == nil {
                try await snapshots.prune(backend: linode, epoch: state.epoch, requireCurrent: { try self.requireCurrent(context) })
            }
            if progress.status == .ready, !(try rows("last_error='full' AND state!='verified' AND next_attempt_at>?", arguments: [now()])).isEmpty { progress.status = .full }
            // It stays shown after a failed journal's actions went up again: the server still holds those other bytes.
            if progress.status == .ready, !(try rows("state='failed' AND last_error='digest-mismatch'")).isEmpty { progress.status = .verificationFailed }
            if progress.status == .signedOut { sessionEnded?(context.session) }
            try await save()
        } catch is SnapshotStagingAbort {
            return
        } catch {
            if case ArchiveBackendError.refused(401, _) = error, let tickSession, tickSession == (try? currentSession()) { sessionEnded?(tickSession) }
            if (try? currentSession()) == nil { progress.status = .signedOut }
            else { try? handle(error, row: nil) }
            try? await save()
        }
    }
    private func handle(_ error: Error, row: ArchiveObjectRow?) throws {
        BackgroundRetryDiagnostics.record("archive_upload", error)
        let code: String
        switch error {
        case ArchiveBackendError.refused(401, _), AccountKeyServerError.refused("signed-out"): progress.status = .signedOut; code = "signed-out"
        case ArchiveBackendError.refused(409, "not-writer"), AccountKeyServerError.refused("not-writer"): progress.status = .notWriter; code = "not-writer"
            try write { try $0.execute(sql: "UPDATE profile SET writer_lost_at=COALESCE(writer_lost_at,?) WHERE id=1", arguments: [now()]) }
        case AccountKeyServerError.refused("proof-needed"), ArchiveBackendError.refused(403, "proof-needed"): progress.status = .proofRequired; code = "proof-needed"
        case ArchiveBackendError.refused(507, _), AccountKeyServerError.refused("quota"), AccountKeyServerError.refused("disk-low"): progress.status = .full; code = "full"
        case ArchiveBackendError.refused(409, "unknown-key"), ArchiveBackendError.refused(409, "key-superseded"):
            progress.status = .keyUnavailable; code = "key-unavailable"
        case ArchiveBackendError.mismatch: progress.status = .verificationFailed; code = "digest-mismatch"
        default:
            code = "retry"; if row == nil { progress.status = .unreachable; progress.failedSince = progress.failedSince ?? now() }
        }
        if let row {
            let delay = min(21_600_000, 60_000 * Int64(1 << min(row.attempts, 9)))
            try write { try $0.execute(sql: "UPDATE archive_object SET state=CASE WHEN state IN ('uploaded','failed') THEN state ELSE 'staged' END,attempts=attempts+1,next_attempt_at=?,last_error=?,transport_id=NULL,task_id=NULL WHERE id=?", arguments: [now() + delay, code, row.id]) }
        }
    }
    private func verify(_ row: ArchiveObjectRow, context: ArchiveUploadIdentity) async throws {
        guard let expected = row.digest else { return }
        let backend = try router.backend(for: row)
        let result = try await backend.verify(objectKey: row.objectKey, expected: expected); try requireCurrent(context)
        switch result {
        case .match:
            try write { db in
                if row.kind == "journal" {
                    try beforeJournalCommit()
                    try db.execute(sql: "UPDATE owner_action SET uploaded_at=? WHERE id BETWEEN ? AND ?", arguments: [now(), row.first, row.last])
                }
                try db.execute(sql: "UPDATE archive_object SET state='verified',verified_at=?,next_attempt_at=NULL,last_error=NULL,transport_id=NULL,task_id=NULL WHERE id=?", arguments: [now(), row.id])
                if row.kind == "db" { try snapshots.verified(row.objectKey, serverTime: linode.serverTime, db: db) }
            }
            if FileManager.default.fileExists(atPath: file(row).path) { try FileManager.default.removeItem(at: file(row)) }
        case .missing:
            try write { try $0.execute(sql: "UPDATE archive_object SET state=?,transport_id=NULL,task_id=NULL WHERE id=?", arguments: [FileManager.default.fileExists(atPath: file(row).path) ? "staged" : "pending", row.id]) }
        case .mismatch:
            try write { try $0.execute(sql: "UPDATE archive_object SET state='failed',last_error='digest-mismatch',transport_id=NULL,task_id=NULL WHERE id=?", arguments: [row.id]) }
            throw ArchiveBackendError.mismatch
        }
    }
    func protectedThrough() throws -> Int64? {
        try read { db in
            try Int64.fetchOne(db, sql: "SELECT at FROM owner_action WHERE uploaded_at IS NOT NULL AND id<COALESCE((SELECT MIN(id) FROM owner_action WHERE uploaded_at IS NULL),9223372036854775807) ORDER BY id DESC LIMIT 1")
        }
    }
    func acknowledgeNotices() async throws {
        guard let last = progress.notices.last else { return }
        let captured = try currentSession(); try await linode.acknowledge(upTo: last.id)
        guard captured == (try currentSession()) else { return }
        progress.notices.removeAll { $0.id <= last.id }
        try write { try $0.execute(sql: "UPDATE profile SET events_seen=MAX(COALESCE(events_seen,0),?) WHERE id=1", arguments: [last.id]) }; try await save()
    }
    private func buildJournal(_ context: ArchiveUploadIdentity, force: Bool = false) throws {
        guard try rows("kind='journal' AND state NOT IN ('verified','failed')").isEmpty else { return }
        let batch = try read { try Row.fetchAll($0, sql: "SELECT id,at,payload FROM owner_action WHERE uploaded_at IS NULL ORDER BY id LIMIT 500") }
        guard let first = batch.first else { return }
        // A journal the server holds different bytes for is never retried under its key, so its actions (Forget
        // receipts among them) go up again under a new one. Twice at most from the same action, then it waits for the owner.
        let firstID: Int64 = first["id"]
        guard try rows("kind='journal' AND state='failed' AND first_action_id=?", arguments: [firstID]).count < 2 else { return }
        // Ten seconds while active; pre-sign-in history is naturally included by uploaded_at, never a sign-in date.
        guard force || (first["at"] as Int64) <= now() - 10_000 else { return }
        var count = 0, end: Int64 = first["id"]
        for entry in batch {
            let size = (entry["payload"] as String).utf8.count + 512
            if count + size > 900_000 { break }; count += size; end = entry["id"]
        }
        guard count > 0 else { throw ArchiveBackendError.refused(413, "journal-row-too-large") }
        let start: Int64 = first["id"]
        let key = ArchiveFiles.prefix("journal", now()) + ArchiveFiles.stamp(now()) + "-\(start)-\(end).rcj"
        try write { db in
            try db.execute(sql: "INSERT INTO archive_object(kind,first_action_id,last_action_id,object_key,key_id,created_at,store) VALUES('journal',?,?,?,?,?,'linode')", arguments: [start, end, key, context.master.keyID, now()])
        }
    }
    private func scanAudio(_ context: ArchiveUploadIdentity) throws {
        let audioStore = try read { try String.fetchOne($0, sql: "SELECT audio_store FROM profile WHERE id=1") }
        guard let store = try? ArchiveRouter.store(kind: "audio", audioStore: audioStore), router.backends[store] != nil else { return }
        let segments = try read { try Row.fetchAll($0, sql: "SELECT id,uid,start_time,audio_path FROM segment WHERE local_state='local' AND audio_path IS NOT NULL AND uid IS NOT NULL AND NOT EXISTS(SELECT 1 FROM archive_object a WHERE a.segment_id=segment.id) ORDER BY id") }
        for row in segments {
            let url = root.appendingPathComponent(row["audio_path"])
            guard !CaptureStore.isOpen(url), let modified = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                  modified.timeIntervalSince1970 * 1000 <= Double(now() - 3_600_000) else { continue }
            let id: Int64 = row["id"]
            let blocked = try read { try Bool.fetchOne($0, sql: "SELECT EXISTS(SELECT 1 FROM forgotten_range WHERE segment_id=? AND local_audio IN ('pending','swapping'))", arguments: [id])! }
            guard !blocked else { continue }
            let at = Int64((row["start_time"] as Double) * 1000), uid: String = row["uid"]
            let key = ArchiveFiles.prefix("audio", at) + ArchiveFiles.stamp(at) + "-" + uid + ".rca"
            try write { try $0.execute(sql: "INSERT OR IGNORE INTO archive_object(kind,segment_id,object_key,key_id,created_at,store) VALUES('audio',?,?,?,?,?)", arguments: [id, key, context.master.keyID, now(), store.rawValue]) }
        }
    }
    private func stage(_ row: ArchiveObjectRow, context: ArchiveUploadIdentity, epoch: String) async throws -> ArchiveObjectRow {
        let generation = try read { try Int64.fetchOne($0, sql: "SELECT value FROM forget_clock WHERE id=1")! }
        let dbEpochMatches: Bool
        if row.kind == "db", row.state == "staged" {
            dbEpochMatches = try read {
                try Bool.fetchOne($0, sql: "SELECT EXISTS(SELECT 1 FROM snapshot_a7 WHERE object_key=? AND epoch=?)", arguments: [row.objectKey, epoch]) ?? false
            }
        } else {
            dbEpochMatches = true
        }
        if row.kind != "audio", (row.forgetMark != nil && row.forgetMark != generation) || !dbEpochMatches {
            if FileManager.default.fileExists(atPath: file(row).path) { try FileManager.default.removeItem(at: file(row)) }
            try write { try $0.execute(sql: "UPDATE archive_object SET state='pending',cipher_size=NULL,cipher_sha256=NULL WHERE id=?", arguments: [row.id]) }
        } else if row.kind != "audio", row.state == "staged", FileManager.default.fileExists(atPath: file(row).path), row.digest != nil { return row }
        let total = try FileManager.default.contentsOfDirectory(at: outbox, includingPropertiesForKeys: [.fileSizeKey]).filter { $0.pathExtension == "rca" }.reduce(0) { $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
        // One snapshot may itself exceed the audio staging budget. It must not starve
        // the journal's independent slot while the background daemon owns that file.
        guard row.kind != "audio" || total < 100 * 1024 * 1024 else { throw ArchiveBackendError.unavailable }
        let key: ArchiveMasterKey
        if row.ordinal == context.master.keyID { key = context.master }
        else {
            guard let held = context.heldKeys.first(where: { $0.ordinal == row.ordinal }) else { throw ArchiveBackendError.unavailable }
            key = try ArchiveMasterKey(keyData: held.bytes, profileID: context.master.profileID, keyID: held.ordinal)
        }
        let source: URL
        if row.kind == "journal" {
            let entries = try read { try Row.fetchAll($0, sql: "SELECT id,uid,kind,at,item_uid,payload FROM owner_action WHERE id BETWEEN ? AND ? ORDER BY id", arguments: [row.first, row.last]) }
            var data = Data()
            for entry in entries {
                var json: [String: Any] = ["id": entry["id"] as Int64, "uid": entry["uid"] as String, "kind": entry["kind"] as String, "at": entry["at"] as Int64, "payload": entry["payload"] as String]
                json["item_uid"] = (entry["item_uid"] as String?).map { $0 as Any } ?? NSNull()
                data.append(try JSONSerialization.data(withJSONObject: json, options: [.sortedKeys])); data.append(10)
            }
            source = outbox.appendingPathComponent("journal.a4.jsonl"); try ArchiveFiles.write(data, to: source)
        } else if row.kind == "audio" {
            guard let relative = try read({ try String.fetchOne($0, sql: "SELECT audio_path FROM segment WHERE id=?", arguments: [row.segmentID]) }) else { throw ArchiveBackendError.unavailable }
            source = root.appendingPathComponent(relative)
            guard !CaptureStore.isOpen(source), let modified = try source.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                  modified.timeIntervalSince1970 * 1000 <= Double(now() - 3_600_000),
                  try !read({ try Bool.fetchOne($0, sql: "SELECT EXISTS(SELECT 1 FROM forgotten_range WHERE segment_id=? AND local_audio IN ('pending','swapping'))", arguments: [row.segmentID])! }) else {
                if FileManager.default.fileExists(atPath: file(row).path) { try FileManager.default.removeItem(at: file(row)) }
                try write { try $0.execute(sql: "UPDATE archive_object SET state='pending',cipher_size=NULL,cipher_sha256=NULL WHERE id=?", arguments: [row.id]) }
                throw ArchiveBackendError.unavailable
            }
        } else {
            try requireCurrentSnapshotStaging(context, epoch: epoch)
            let copy = try await snapshotSource()
            source = copy.source
            do {
                try requireCurrentSnapshotStaging(context, epoch: epoch)
                let recorded = try await snapshots.recordCopy(
                    rowID: row.id,
                    key: row.objectKey,
                    copy: copy,
                    accountID: context.session.accountID,
                    epoch: epoch,
                    reseedEpoch: progress.reseedEpoch
                )
                guard recorded else { throw SnapshotStagingAbort.superseded }
                try requireCurrentSnapshotStaging(context, epoch: epoch)
            } catch is CancellationError {
                try? FileManager.default.removeItem(at: source)
                throw SnapshotStagingAbort.cancelled
            } catch {
                try? FileManager.default.removeItem(at: source)
                throw error
            }
        }
        defer {
            if row.kind != "audio" { try? FileManager.default.removeItem(at: source) }
        }
        if row.kind == "audio", row.state == "staged", FileManager.default.fileExists(atPath: file(row).path), row.digest != nil { return row }
        let output = file(row), objectKey = row.objectKey
        if row.kind == "db" {
            do {
                let (plain, digest) = try await Self.offMain { try ArchiveFiles.seal(source, into: output, objectKey: objectKey, master: key) }
                try requireCurrentSnapshotStaging(context, epoch: epoch)
                let reseedEpoch = progress.reseedEpoch
                var committed = false
                try write { db in
                    let profile = try Row.fetchOne(db, sql: "SELECT account_id,server_epoch FROM profile WHERE id=1")
                    guard (profile?["account_id"] as String?) == context.session.accountID,
                          (reseedEpoch ?? (profile?["server_epoch"] as String?)) == epoch else { return }
                    let hasMeta = try Bool.fetchOne(
                        db,
                        sql: "SELECT EXISTS(SELECT 1 FROM snapshot_a7 WHERE object_key=? AND epoch=?)",
                        arguments: [objectKey, epoch]
                    )
                    guard hasMeta == true else { return }
                    try db.execute(
                        sql: "UPDATE archive_object SET state='staged',plain_size=?,cipher_size=?,cipher_sha256=?,cipher_md5=?,forget_mark=? "
                            + "WHERE id=? AND kind='db' AND object_key=? AND state IN ('pending','staged')",
                        arguments: [plain, digest.size, digest.sha256, nil, generation, row.id, objectKey]
                    )
                    committed = db.changesCount == 1
                }
                guard committed, let staged = try rows("id=?", arguments: [row.id]).first else {
                    throw SnapshotStagingAbort.superseded
                }
                return staged
            } catch {
                try? FileManager.default.removeItem(at: output.appendingPathExtension("tmp"))
                try? FileManager.default.removeItem(at: output)
                throw error
            }
        }
        let (plain, digest) = try await Self.offMain { try ArchiveFiles.seal(source, into: output, objectKey: objectKey, master: key) }
        try write { try $0.execute(sql: "UPDATE archive_object SET state='staged',plain_size=?,cipher_size=?,cipher_sha256=?,cipher_md5=?,forget_mark=? WHERE id=?", arguments: [plain, digest.size, digest.sha256, row.store == .r2 ? digest.md5 : nil, generation, row.id]) }
        return try rows("id=?", arguments: [row.id])[0]
    }
    private func snapshotSource() async throws -> SnapshotCopy {
        let database = database, outbox = outbox
        return try await Self.offMain { try Self.buildSnapshot(database: database, outbox: outbox) }
    }
    nonisolated private static func buildSnapshot(database: RecapDatabase, outbox: URL) throws -> SnapshotCopy {
        let heatCost = HeatActivity.begin(); defer { HeatActivity.end("snapshot_build", heatCost) } // CPU per step (cloud-only audit)
        // Heat telemetry: copy, integrity check and compression of the whole library, every few hours.
        HeatActivity.mark("snapshot_build", started: true)
        defer { HeatActivity.mark("snapshot_build", started: false) }
        let plain = outbox.appendingPathComponent("snapshot.tmp.sqlite"), compressed = outbox.appendingPathComponent("snapshot.a4.lzfse")
        var complete = false
        defer { try? FileManager.default.removeItem(at: plain); if !complete { try? FileManager.default.removeItem(at: compressed) } }
        if FileManager.default.fileExists(atPath: plain.path) { try FileManager.default.removeItem(at: plain) }
        try database.backup(to: plain)
        try FileManager.default.setAttributes([.protectionKey: ArchiveFiles.protection], ofItemAtPath: plain.path)
        let copy = try DatabaseQueue(path: plain.path)
        let (ok, sequence) = try copy.read { db in
            (try String.fetchOne(db, sql: "PRAGMA integrity_check") == "ok", try Int64.fetchOne(db, sql: "SELECT value FROM change_seq WHERE id=1")!)
        }; try copy.close()
        guard ok else { throw ArchiveBackendError.mismatch }
        try ArchiveFiles.compress(plain, to: compressed)
        let size = try ArchiveFiles.digest(compressed).size
        complete = true
        return SnapshotCopy(sequence: sequence, size: size, source: compressed)
    }
    private func send(_ initial: ArchiveObjectRow, context: ArchiveUploadIdentity, epoch: String) async throws {
        let cellular = try read { try Bool.fetchOne($0, sql: "SELECT upload_on_cellular FROM profile WHERE id=1") ?? false }
        guard policy.permits(kind: initial.kind, cellular: cellular) else { return }
        linode.allowsCellular = cellular
        let backend = try router.backend(for: initial)
        if initial.store != .linode, await backend.status() != .ready { return }
        try requireCurrent(context)
        let active = try rows(initial.kind == "journal" ? "kind='journal' AND state='uploading'" : "kind!='journal' AND state='uploading'").count
        guard active < (initial.kind == "journal" ? 1 : 2) else { return }
        let row = try await stage(initial, context: context, epoch: epoch)
        if row.kind == "db" {
            try requireCurrentSnapshotStaging(context, epoch: epoch)
            if scheduledSnapshots, progress.reseedEpoch == nil {
                do {
                    try await snapshots.prune(
                        backend: linode,
                        epoch: epoch,
                        reserve: SnapshotBackup.charged(row.digest!.size),
                        force: true,
                        requireCurrent: { try self.requireCurrentSnapshotStaging(context, epoch: epoch) }
                    )
                } catch is CancellationError {
                    throw SnapshotStagingAbort.cancelled
                }
            }
            try requireCurrentSnapshotStaging(context, epoch: epoch)
            let recorded: Bool
            do {
                recorded = try await snapshots.willSend(
                    rowID: row.id,
                    key: row.objectKey,
                    serverTime: linode.serverTime,
                    accountID: context.session.accountID,
                    epoch: epoch,
                    reseedEpoch: progress.reseedEpoch
                )
            } catch is CancellationError {
                removeUnownedStagedFile(for: row)
                throw SnapshotStagingAbort.cancelled
            }
            guard recorded else {
                removeUnownedStagedFile(for: row)
                throw SnapshotStagingAbort.superseded
            }
            do {
                try requireCurrentSnapshotStaging(context, epoch: epoch)
            } catch SnapshotStagingAbort.cancelled {
                removeUnownedStagedFile(for: row)
                throw SnapshotStagingAbort.cancelled
            }
        }
        try beforeSend()
        // Forget and the send decision serialize on the same write lock. Once this commits,
        // a later Forget sees an in-flight object (R14); an earlier Forget forces a fresh stage.
        var maySend = false
        var removeStagedFile = false
        let reseedEpoch = progress.reseedEpoch
        try write { db in
            let generation = try Int64.fetchOne(db, sql: "SELECT value FROM forget_clock WHERE id=1")!
            let rewritePending: Bool
            if row.kind == "audio" {
                rewritePending = try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM forgotten_range WHERE segment_id=? AND local_audio IN ('pending','swapping'))", arguments: [row.segmentID])!
            } else { rewritePending = false }
            if (row.kind != "audio" && row.forgetMark != generation) || rewritePending {
                try db.execute(sql: "UPDATE archive_object SET state='pending',cipher_size=NULL,cipher_sha256=NULL WHERE id=?", arguments: [row.id])
                removeStagedFile = true
            } else if row.kind == "db" {
                let profile = try Row.fetchOne(db, sql: "SELECT account_id,server_epoch FROM profile WHERE id=1")
                let hasMeta = try Bool.fetchOne(
                    db,
                    sql: "SELECT EXISTS(SELECT 1 FROM snapshot_a7 WHERE object_key=? AND epoch=?)",
                    arguments: [row.objectKey, epoch]
                )
                if (profile?["account_id"] as String?) == context.session.accountID,
                   (reseedEpoch ?? (profile?["server_epoch"] as String?)) == epoch,
                   hasMeta == true {
                    try db.execute(
                        sql: "UPDATE archive_object SET state='uploading',last_error=NULL "
                            + "WHERE id=? AND kind='db' AND object_key=? AND state='staged' AND forget_mark=?",
                        arguments: [row.id, row.objectKey, generation]
                    )
                    maySend = db.changesCount == 1
                }
                if !maySend {
                    let owned = try Bool.fetchOne(
                        db,
                        sql: "SELECT EXISTS(SELECT 1 FROM archive_object WHERE id=? AND state IN ('staged','uploading'))",
                        arguments: [row.id]
                    )
                    removeStagedFile = owned == false
                }
            } else {
                try db.execute(sql: "UPDATE archive_object SET state='uploading',last_error=NULL WHERE id=?", arguments: [row.id])
                maySend = true
            }
        }
        guard maySend else {
            if removeStagedFile, FileManager.default.fileExists(atPath: file(row).path) { try FileManager.default.removeItem(at: file(row)) }
            return
        }
        let registryID = context.heldKeys.first(where: { $0.ordinal == row.ordinal })?.keyID ?? context.registryID
        let result = try await backend.put(objectKey: row.objectKey, file: file(row), digest: row.digest!, keyID: ArchiveFiles.keyID(registryID))
        try requireCurrent(context)
        switch result {
        case .alreadyExists: try await verify(row, context: context)
        case .started(let transportID):
            try write { try $0.execute(sql: "UPDATE archive_object SET transport_id=?,task_id=? WHERE id=? AND state='uploading'", arguments: [transportID, transportID.flatMap(Int.init), row.id]) }
        }
    }
    private func reseedFoundation(_ context: ArchiveUploadIdentity) async throws {
        let registry = try await keyTransport.registry(token: context.session.token); try requireCurrent(context)
        // K2a intentionally retains add-only copies of an unanchored race loser. Such a key
        // cannot have an object to re-seed and must not block the adopted key's history.
        let keys = context.heldKeys.filter { key in !registry.keys.contains { $0.keyId == key.keyID && $0.superseded } }.sorted { $0.ordinal < $1.ordinal }
        guard keys.contains(where: { $0.keyID == context.registryID }) else { throw ArchiveBackendError.refused(409, "key-superseded") }
        if progress.phase == 0 {
            for key in keys {
                let registered = try await keyTransport.register(.init(keyId: key.keyID, supersedes: nil, held: true, ordinal: key.ordinal), token: context.session.token)
                try requireCurrent(context)
                guard registered.ordinal == key.ordinal else { throw ArchiveBackendError.response }
            }
            progress.phase = 1; try await save()
        }
        if progress.phase == 1 {
            for key in keys {
                let master = try ArchiveMasterKey(keyData: key.bytes, profileID: context.master.profileID, keyID: key.ordinal)
                let name = key.ordinal == 1 ? "meta/profile.rcp" : "meta/keycheck-\(key.ordinal).rcp"
                try await MetaWriter(transport: keyTransport).write(ArchiveProfileRecord(masterKey: master).encoded, objectKey: name, keyID: key.keyID, token: context.session.token)
                try requireCurrent(context)
            }
            let profile = try read { try Row.fetchOne($0, sql: "SELECT audio_store,archive_endpoint,archive_bucket,icloud_user_hash FROM profile WHERE id=1")! }
            if let audio: String = profile["audio_store"], audio != "none" {
                if progress.storesKey == nil { progress.storesKey = "meta/stores/" + ArchiveFiles.stamp(now()) + ".rcs"; try await save() }
                let key = progress.storesKey!, cache = outbox.appendingPathComponent("meta-a4-" + RecapAccountTransport.metaDigest(Data(key.utf8)))
                if !FileManager.default.fileExists(atPath: cache.path) {
                    var json: [String: Any] = ["audio_store": audio]
                    for field in audio == "r2" ? ["archive_endpoint", "archive_bucket"] : ["icloud_user_hash"] { if let value: String = profile[field] { json[field] = value } }
                    try ArchiveFiles.write(ArchiveCrypto.seal(JSONSerialization.data(withJSONObject: json, options: [.sortedKeys]), objectKey: key, masterKey: context.master), to: cache)
                }
                let bytes = try Data(contentsOf: cache)
                try await MetaWriter(transport: keyTransport).write(bytes, objectKey: key, keyID: context.registryID, token: context.session.token); try requireCurrent(context)
            }
            progress.phase = 2; try await save()
        }
        if progress.phase == 2 {
            for row in try rows("store='linode' AND state='verified' AND id>?", arguments: [progress.cursor]).sorted(by: { $0.id < $1.id }) {
                guard let digest = row.digest else { throw ArchiveBackendError.response }
                let outcome = try await linode.verify(objectKey: row.objectKey, expected: digest); try requireCurrent(context)
                if case .missing = outcome {
                    try write { db in
                        try db.execute(sql: "UPDATE archive_object SET state='pending',verified_at=NULL,cipher_size=NULL,cipher_sha256=NULL WHERE id=?", arguments: [row.id])
                        if row.kind == "journal" { try db.execute(sql: "UPDATE owner_action SET uploaded_at=NULL WHERE id BETWEEN ? AND ?", arguments: [row.first, row.last]) }
                        // A missing old snapshot is replaced by the immediate fresh snapshot, not its old plaintext.
                        if row.kind == "db" { try db.execute(sql: "UPDATE archive_object SET state='failed',last_error='epoch-missing' WHERE id=?", arguments: [row.id]) }
                    }
                } else if case .mismatch = outcome {
                    try write { db in
                        try db.execute(sql: "UPDATE archive_object SET state='failed',last_error='digest-mismatch' WHERE id=?", arguments: [row.id])
                        if row.kind == "journal" { try db.execute(sql: "UPDATE owner_action SET uploaded_at=NULL WHERE id BETWEEN ? AND ?", arguments: [row.first, row.last]) }
                    }
                    throw ArchiveBackendError.mismatch
                }
                progress.cursor = row.id; try await save()
            }
            progress.phase = 3; try await save()
        }
    }
    private func finishReseed(_ context: ArchiveUploadIdentity) async throws {
        guard let epoch = progress.reseedEpoch else { return }
        try requireCurrent(context)
        if progress.phase == 3 {
            guard try read({ try Int.fetchOne($0, sql: "SELECT count(*) FROM owner_action WHERE uploaded_at IS NULL")! }) == 0 else { return }
            progress.phase = 4; try await save()
        }
        if progress.phase == 4 {
            if progress.snapshotKey == nil { progress.snapshotKey = ArchiveFiles.prefix("db", now()) + ArchiveFiles.stamp(now()) + "-a4-reseed-" + RecapAccountTransport.metaDigest(Data(epoch.utf8)).prefix(16) + ".rcdb"; try await save() }
            try write { try $0.execute(sql: "INSERT OR IGNORE INTO archive_object(kind,object_key,key_id,created_at,store) VALUES('db',?,?,?,'linode')", arguments: [progress.snapshotKey, context.master.keyID, now()]) }
            guard try rows("object_key=? AND state='verified'", arguments: [progress.snapshotKey]).count == 1 else { return }
            try write { try $0.execute(sql: "UPDATE profile SET server_epoch=?,recode_prompt_at=?,snapshot_due_at=NULL WHERE id=1", arguments: [epoch, now()]) }
            progress.reseedEpoch = nil; progress.phase = 0; progress.cursor = 0; progress.snapshotKey = nil; progress.storesKey = nil; try await save()
        }
    }
}
