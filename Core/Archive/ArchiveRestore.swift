import Foundation
import GRDB
import Compression

enum ArchiveRestoreError: Error, Equatable {
    case keyUnavailable, keyCheck, differentAccount, changed, invalidJournal, invalidSnapshot, pendingCutover
    /// Snapshots exist, but none opens with this key or reads back whole.
    case noReadableSnapshot
}

/// A8a leaves audio verification and discovery to A8b. Downloads use the existing archive backend's
/// length/hash check; key metadata uses K2a's GET/HEAD proof.
@MainActor final class ArchiveRestore: ObservableObject {
    /// `readyToReopen`: staged with its durable marker; launch cutover installs it unless
    /// `finishInPlace` already has. `installed`: in place, nothing left for the next launch.
    enum Phase: Equatable { case idle, checking, staging, claiming, journal, readyToReopen, installed, failed }
    @Published private(set) var phase = Phase.idle
    @Published private(set) var failure: String?
    @Published private(set) var lockedObjects = 0
    private let live: RecapDatabase
    let root: URL
    private let backend: LinodeArchiveBackend
    private let keys: any AccountKeyStoring
    private let keyTransport: any AccountKeyTransport
    private let session: () throws -> AccountSession?
    private let now: () -> Int64
    private var running = false
    private var cancelled = false
    var beforeClaim: () async throws -> Void = {}
    var beforePending: () throws -> Void = {}
    var work: URL { root.appendingPathComponent("archive/restore/work") }
    var staged: URL { root.appendingPathComponent("archive/restore/staged.sqlite") }

    init(database: RecapDatabase, root: URL, backend: LinodeArchiveBackend,
         keys: any AccountKeyStoring, keyTransport: any AccountKeyTransport,
         session: @escaping () throws -> AccountSession?,
         now: @escaping () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }) {
        live = database; self.root = root; self.backend = backend; self.keys = keys
        self.keyTransport = keyTransport; self.session = session; self.now = now
        if FileManager.default.fileExists(atPath: root.appendingPathComponent("archive/restore/pending").path) { phase = .readyToReopen }
    }
    func cancel() { cancelled = true }
    /// A staged restore onto an install with nothing of its own finishes now, without a relaunch.
    /// Anything else stays staged for launch cutover. Never throws: a failure here leaves the
    /// durable marker, and launch cutover finishes the restore.
    @discardableResult func finishInPlace() -> Bool {
        guard phase == .readyToReopen, let captured = try? session() else { return false }
        guard (try? ArchiveRestoreCutover.installInPlace(root: root, live: live, session: captured, now: now())) == true else { return false }
        phase = .installed
        return true
    }
    private func current(_ captured: AccountSession) throws {
        try Task.checkCancellation()
        guard !cancelled, try session() == captured else { throw ArchiveRestoreError.changed }
    }
    /// Never creates a key. Code-arrived device-only keys remain device-only until K3's
    /// explicit own-Apple-Account confirmation; adoption's new-account sync path is not used.
    func checkedKey(_ captured: AccountSession, localProfile: String?) async throws -> (StoredAccountKey, ArchiveMasterKey) {
        let registry = try await keyTransport.registry(token: captured.token)
        try current(captured)
        let held = try keys.keys(accountID: captured.accountID)
        guard let key = held.filter({ held in registry.keys.contains {
            $0.keyId == held.keyID && $0.ordinal == held.ordinal && !$0.superseded
        } }).max(by: { $0.ordinal < $1.ordinal }) else { throw ArchiveRestoreError.keyUnavailable }
        let objectKey = key.ordinal == 1 ? "meta/profile.rcp" : "meta/keycheck-\(key.ordinal).rcp"
        guard let bytes = try await keyTransport.getMeta(objectKey, token: captured.token),
              let record = try? ArchiveProfileRecord(parsing: bytes) else { throw ArchiveRestoreError.keyCheck }
        try current(captured)
        let master = try ArchiveMasterKey(keyData: key.bytes, profileID: record.profileID, keyID: key.ordinal)
        guard record.isProven(by: master), localProfile.map({ $0 == master.profileID }) ?? true,
              try keys.readProfileID().map({ $0 == master.profileID }) ?? true else { throw ArchiveRestoreError.keyCheck }
        guard try await keyTransport.verifyMeta(bytes, objectKey: objectKey, token: captured.token) else { throw ArchiveRestoreError.keyCheck }
        try current(captured)
        try keys.addDevice(key)
        return (key, master)
    }
    private func listing(_ prefix: String, order: ListOrder, captured: AccountSession) async throws -> [String] {
        var result: [String] = [], after: String?
        repeat {
            let page = try await backend.list(prefix: prefix, after: after, order: order)
            try current(captured)
            guard page.items.allSatisfy({ $0.key.hasPrefix(prefix) }), page.next != after || page.next == nil else { throw ArchiveBackendError.response }
            result.append(contentsOf: page.items.map(\.key)); after = page.next
        } while after != nil
        return result
    }
    private func open(_ name: String, master: ArchiveMasterKey, captured: AccountSession) async throws -> URL? {
        let cipher = work.appendingPathComponent("object.rca"), plain = work.appendingPathComponent("object.plain")
        _ = try await backend.get(objectKey: name, into: cipher)
        try current(captured)
        let input = try FileHandle(forReadingFrom: cipher); defer { try? input.close() }
        let header = try RCA1Header(parsing: input.read(upToCount: RCA1Header.size) ?? Data())
        if header.keyID != master.keyID { lockedObjects += 1; return nil }
        try input.seek(toOffset: 0)
        let opener = try RCA1Opener(objectKey: name, masterKey: master)
        try ArchiveFiles.write(Data(), to: plain)
        let output = try FileHandle(forWritingTo: plain); defer { try? output.close() }
        while let bytes = try input.read(upToCount: 1 << 20), !bytes.isEmpty { try output.write(contentsOf: opener.update(bytes)) }
        try opener.finish(); try output.synchronize()
        return plain
    }
    private func removeDatabase(_ file: URL) throws {
        for suffix in ["", "-wal", "-shm"] {
            let url = URL(fileURLWithPath: file.path + suffix)
            if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
        }
    }
    private func snapshot(_ master: ArchiveMasterKey, captured: AccountSession) async throws -> RecapDatabase {
        let names = try await listing("db/", order: .descending, captured: captured)
        for name in names {
            do {
                guard let compressed = try await open(name, master: master, captured: captured) else { continue }
                try removeDatabase(staged)
                try ArchiveFiles.expand(compressed, to: staged)
                try ArchiveRestoreCutover.checkSQLite(staged)
                let database = try RecapDatabase(path: staged.path)
                do {
                    let row = try await database.queue.read { try Row.fetchOne($0, sql: "SELECT uid,account_id FROM profile WHERE id=1") }
                    guard let row, (row["uid"] as String) == master.profileID,
                          (row["account_id"] as String?).map({ $0 == captured.accountID }) ?? true else { throw ArchiveRestoreError.invalidSnapshot }
                } catch { try database.queue.close(); throw error }
                return database
            } catch {
                try current(captured)
                // Connectivity/auth failures are retryable, not evidence that the archive is empty.
                if let backendError = error as? ArchiveBackendError, backendError != .mismatch { throw error }
                if error is URLError { throw error }
            }
        }
        // Snapshots that are all locked under an older key, or all damaged, are not an empty archive.
        // Installing a blank database would put nothing in place of the owner's recaps. Only an account
        // that has never made a snapshot starts from an empty one.
        guard names.isEmpty else { throw ArchiveRestoreError.noReadableSnapshot }
        try removeDatabase(staged)
        let database = try RecapDatabase(path: staged.path)
        try await database.queue.write { db in
            try db.execute(sql: "INSERT INTO profile(id,uid,display_name,color,created_at,upload_on_cellular) VALUES(1,?,'Recap','Cyan',?,1)", arguments: [master.profileID, now()])
        }
        return database
    }
    /// FGT2: restores the recaps a delete's sweep wiped from the newest backup made before that delete
    /// (`RecapRecovery`). Returns nil when nothing waits or another restore is running. Throws on a
    /// connection failure, leaving everything held for the next launch. With no key, or no readable
    /// backup from before the delete, it throws `RecapRecovery.Problem` and everything stays held:
    /// rewriting them costs money, so only the owner can start it (FGT3, release review #770).
    /// FGT4: older backups fill what newer ones lack; only the delete's own day is then rewritten on
    /// its own, and older recaps in no backup wait for the owner (`Outcome.waiting`).
    func recoverSweptRecaps() async throws -> RecapRecovery.Outcome? {
        guard !running, phase == .idle || phase == .installed || phase == .failed, let captured = try session() else { return nil }
        guard let stamp = try await live.queue.read({ try RecapRecovery.forgetStamp($0) }) else { return nil }
        running = true; defer { running = false }
        let local = try await live.queue.read { try Row.fetchOne($0, sql: "SELECT uid,account_id FROM profile WHERE id=1") }
        guard let local, (local["account_id"] as String?) == captured.accountID else { return nil }
        let master: ArchiveMasterKey
        do { master = try await checkedKey(captured, localProfile: local["uid"]).1 }
        catch ArchiveRestoreError.keyUnavailable { throw RecapRecovery.Problem.backupUnreadable }
        catch ArchiveRestoreError.keyCheck { throw RecapRecovery.Problem.backupUnreadable }
        try ArchiveFiles.directory(work)
        let file = root.appendingPathComponent("archive/recover/snapshot.sqlite")
        try ArchiveFiles.directory(file.deletingLastPathComponent())
        defer { try? removeDatabase(file); try? FileManager.default.removeItem(at: work) }
        // FGT4: try backups from before the delete, newest first, until no older recap remains to restore,
        // whether its rewrite is held or has already landed.
        var outcome: RecapRecovery.Outcome?
        var restored = Set<Int64>()
        for name in try await listing("db/", order: .descending, captured: captured) {
            guard let taken = RecapRecovery.snapshotTime(name), taken < stamp else { continue }
            let snapshot: RecapDatabase
            do {
                guard let compressed = try await open(name, master: master, captured: captured) else { continue }
                try removeDatabase(file)
                try ArchiveFiles.expand(compressed, to: file)
                try ArchiveRestoreCutover.checkSQLite(file)
                snapshot = try RecapDatabase(path: file.path)
            } catch {
                try current(captured)
                if let backendError = error as? ArchiveBackendError, backendError != .mismatch { throw error }
                if error is URLError { throw error }
                continue
            }
            defer { try? snapshot.queue.close() }
            guard try await snapshot.queue.read({ try String.fetchOne($0, sql: "SELECT uid FROM profile WHERE id=1") }) == master.profileID else { continue }
            let live = self.live, now = self.now(), first = outcome == nil
            let before = restored
            let (part, found) = try await snapshot.queue.read { s in
                try live.queue.write { db in
                    var found = before
                    // FGT8: cards the AI rewrites cut apart are rebuilt whole before their originals go back.
                    let operations = ConversationOperations(store: ProcessingStore(database: live), now: { now })
                    let part = try RecapRecovery.restore(db, snapshot: s, takenAt: taken, timeZone: .current, now: now, first: first,
                                                         restored: &found, regroup: { try operations.rebuild($0) })
                    return (part, found)
                }
            }
            restored = found
            outcome = (outcome ?? .init()) + part
            if try await live.queue.read({ try !RecapRecovery.olderLeft($0, timeZone: .current, restored: found) }) { break }
        }
        guard let outcome else { throw RecapRecovery.Problem.noBackup }
        let now = self.now()
        let settled = try await live.queue.write { db in
            let settled = try RecapRecovery.settle(db, timeZone: .current, now: now)
            try RecapRecovery.rematchDone(db)
            return settled
        }
        return outcome + settled
    }
    struct JournalRow: Decodable {
        let id: Int64, uid: String, kind: String, at: Int64, item_uid: String?, payload: String
    }
    private func importJournal(_ file: URL, into database: RecapDatabase) throws {
        let input = try FileHandle(forReadingFrom: file); defer { try? input.close() }
        var pending = Data()
        try database.queue.write { db in
            func insert(_ bytes: Data) throws {
                guard !bytes.isEmpty else { return }
                let row = try JSONDecoder().decode(JournalRow.self, from: bytes)
                guard row.id > 0, !row.uid.isEmpty,
                      (try? JSONSerialization.jsonObject(with: Data(row.payload.utf8))) is [String: Any] else { throw ArchiveRestoreError.invalidJournal }
                // An action is the same action by its uid alone: the snapshot keeps every owner_action row it reflects.
                if try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM owner_action WHERE uid=?)", arguments: [row.uid])! { return }
                // Hunt 3 SYNC-3: `id` is the writing phone's own row number, so after a switch of backup writer two phones
                // number different actions alike. An action the snapshot lacks is never dropped for its number (it was,
                // at or below the snapshot's highest) and never fails Restore on a clash (it did): it takes the next number.
                // Always the next one, so replay (in id order) keeps the order the journals were read in; a phone's own
                // number could sit below an action read earlier from the other phone and replay ahead of it.
                let id = try Int64.fetchOne(db, sql: "SELECT coalesce(max(id),0)+1 FROM owner_action")!
                try db.execute(sql: "INSERT INTO owner_action(id,uid,kind,at,item_uid,payload,uploaded_at,replayed_at) VALUES(?,?,?,?,?,?,?,NULL)",
                               arguments: [id, row.uid, row.kind, row.at, row.item_uid, row.payload, now()])
            }
            while let bytes = try input.read(upToCount: 64 * 1024), !bytes.isEmpty {
                pending.append(bytes)
                while let newline = pending.firstIndex(of: 10) {
                    try insert(Data(pending[..<newline])); pending.removeSubrange(...newline)
                }
            }
            try insert(pending)
        }
    }
    nonisolated static func replay(database: RecapDatabase, root: URL) throws {
        let repository = try TranscriptRepository(database: database, root: root, rewriteAfterCommit: false)
        let store = ProcessingStore(database: database)
        let builder = ConversationBuilder(store: store, coverage: { try repository.coverage(in: $0) })
        try OwnerJournal(database: database, repository: repository, builder: builder, store: store,
                         settings: { ConversationBuilder.JobSettings.current() }).retryPending()
    }
    /// This explicit action authorizes replacement of local edits. Staging is disposable until
    /// the durable pending marker; live readers keep their current database until next launch.
    func restore(claim: () async throws -> Void) async {
        guard !running, phase != .readyToReopen else { return }
        running = true; cancelled = false; failure = nil; lockedObjects = 0
        defer { running = false }
        var database: RecapDatabase?
        do {
            guard let captured = try session() else { throw ArchiveRestoreError.differentAccount }
            phase = .checking
            let state = try await backend.state(); try current(captured)
            let generation = try await live.queue.read { try Int64.fetchOne($0, sql: "SELECT value FROM forget_clock WHERE id=1")! }
            let local = try await live.queue.read { try Row.fetchOne($0, sql: "SELECT uid,account_id FROM profile WHERE id=1") }
            if let local, (local["account_id"] as String?) != captured.accountID { throw ArchiveRestoreError.differentAccount }
            let (key, master) = try await checkedKey(captured, localProfile: local?["uid"])
            try ArchiveFiles.directory(work)
            phase = .staging
            // Read meta before any database download. Keep only decoded, non-secret store metadata.
            var storeMetadata: StoreMetadata?
            for name in try await listing("meta/stores/", order: .descending, captured: captured) {
                guard let plain = try await open(name, master: master, captured: captured) else { continue }
                let metadata = try JSONDecoder().decode(StoreMetadata.self, from: Data(contentsOf: plain))
                guard ["icloud", "r2", "none"].contains(metadata.audio_store) else { throw ArchiveRestoreError.invalidSnapshot }
                storeMetadata = metadata; break
            }
            database = try await snapshot(master, captured: captured)
            guard let database else { throw ArchiveRestoreError.invalidSnapshot }
            defer { try? database.queue.close() }
            if let metadata = storeMetadata {
                try await database.queue.write { db in
                    try db.execute(sql: "UPDATE profile SET audio_store=?,archive_endpoint=?,archive_bucket=?,icloud_user_hash=? WHERE id=1", arguments: [metadata.audio_store, metadata.archive_endpoint, metadata.archive_bucket, metadata.icloud_user_hash])
                }
            }
            try await beforeClaim(); try current(captured)
            guard try await live.queue.read({ try Int64.fetchOne($0, sql: "SELECT value FROM forget_clock WHERE id=1")! }) == generation else { throw ArchiveRestoreError.changed }
            try current(captured)
            phase = .claiming
            try await claim(); try current(captured)
            let claimed = try await backend.state(); try current(captured)
            guard claimed.writer, claimed.epoch == state.epoch else { throw ArchiveRestoreError.changed }
            phase = .journal
            for name in try await listing("journal/", order: .ascending, captured: captured) {
                guard let plain = try await open(name, master: master, captured: captured) else { continue }
                try importJournal(plain, into: database)
            }
            try Self.resetDeviceState(database, session: captured, key: key, master: master, epoch: state.epoch, now: now(), clearAudioPaths: true)
            // Keep a deletion inventory before replaying the journal. Cutover merges it again
            // from the previous database to catch later uploads, but the staged inventory survives
            // even if that database cannot be opened after restart.
            if let records = try? await live.queue.read({ try HostedAudioStorage.RestoreRecords($0) }) {
                try await database.queue.write { try HostedAudioStorage.carryForRestore(records, to: $0) }
            }
            try Self.replay(database: database, root: work)
            let final = try await backend.state(); try current(captured)
            guard final.writer, final.epoch == state.epoch else { throw ArchiveRestoreError.changed }
            if try keys.readProfileID() == nil { try keys.addProfileID(master.profileID) }
            // Pool close may leave WAL behind when read-only connections close last.
            // Cutover installs a standalone staged main file: first make every replay
            // and device-state reset durable there, or abandon this staging attempt.
            guard database.checkpoint()?.busy == 0 else { throw ArchiveRestoreError.invalidSnapshot }
            try database.queue.close()
            // Read-only cutover validation must not need to create WAL sidecars.
            // Reopen the closed staging file writable and restore its standalone header.
            let standalone = try DatabaseQueue(path: staged.path)
            do {
                try await standalone.writeWithoutTransaction { db in
                    guard try String.fetchOne(db, sql: "PRAGMA journal_mode=DELETE") == "delete" else { throw ArchiveRestoreError.invalidSnapshot }
                }
                try standalone.close()
            } catch { try? standalone.close(); throw error }
            for suffix in ["-wal", "-shm"] {
                let sidecar = URL(fileURLWithPath: staged.path + suffix)
                if FileManager.default.fileExists(atPath: sidecar.path) {
                    if suffix == "-wal" {
                        guard try sidecar.resourceValues(forKeys: [.fileSizeKey]).fileSize == 0 else { throw ArchiveRestoreError.invalidSnapshot }
                    }
                    try FileManager.default.removeItem(at: sidecar)
                }
            }
            try beforePending(); try current(captured)
            let marker = ArchiveRestoreCutover.Marker(accountID: captured.accountID, profileID: master.profileID,
                digest: try ArchiveFiles.digest(staged).sha256, forgetGeneration: generation, preparedAt: now())
            // Same lock as an owner write: a concurrent Forget cannot slip between comparison and marker.
            try await live.queue.write { db in
                guard try Int64.fetchOne(db, sql: "SELECT value FROM forget_clock WHERE id=1") == generation else { throw ArchiveRestoreError.changed }
                try ArchiveRestoreCutover.save(marker, root: root)
            }
            phase = .readyToReopen
        } catch {
            try? database?.queue.close()
            if (error as? ArchiveRestoreError) == .keyUnavailable { failure = "Give iCloud Keychain a minute, or enter your recovery code." }
            else if (error as? ArchiveRestoreError) == .keyCheck { failure = "This key couldn’t open your Recap archive. Nothing was replaced." }
            else if (error as? ArchiveRestoreError) == .noReadableSnapshot { failure = "None of your backups could be opened with this iPhone’s key. Nothing was replaced." }
            else { failure = "Couldn’t bring back your recaps. Your current data is unchanged. Try again when connected. If the writer role moved, use ‘Use this iPhone for Recap’ on the old iPhone to take it back." }
            phase = .failed
            try? removeDatabase(staged)
        }
        if FileManager.default.fileExists(atPath: work.path) { try? FileManager.default.removeItem(at: work) }
    }
    private struct StoreMetadata: Decodable {
        let audio_store: String
        let archive_endpoint: String?, archive_bucket: String?, icloud_user_hash: String?
    }
    static func resetDeviceState(_ database: RecapDatabase, session: AccountSession, key: StoredAccountKey,
                                 master: ArchiveMasterKey, epoch: String, now: Int64, clearAudioPaths: Bool,
                                 defaults: UserDefaults = .standard) throws {
        // The restored processing rows can predate either job feed's cursor.
        defer {
            ServerJobPoller.resetAfterRestore(defaults: defaults, account: session.accountID)
            // Footnote voices: the restored links are this iPhone's set now; nothing missing from them is let go.
            FootnotePeople.forget(defaults: defaults, account: session.accountID)
        }
        try database.queue.write { db in
            try ServerFirstRecapReference.resetForRestore(db)
            try db.execute(sql: """
                UPDATE profile SET account_id=?,account_key_id=?,account_key_check=?,key_id=?,server_epoch=?,
                  writer_lost_at=NULL,events_seen=NULL,archive_state_a4=NULL,audio_change_token=NULL,
                  late_audio_scan_until=?,snapshot_due_at=NULL,recovery_verified_at=?,setup_completed_at=coalesce(setup_completed_at,?) WHERE id=1;
                DELETE FROM snapshot_a7;
                DELETE FROM archive_delete;
                DELETE FROM archive_object WHERE kind!='audio' AND state!='verified';
                UPDATE archive_object SET task_id=NULL,transport_id=NULL,attempts=0,next_attempt_at=NULL;
                UPDATE archive_object SET state='pending' WHERE kind='audio' AND state IN ('staged','uploading');
                """, arguments: [session.accountID, key.keyID, master.keyCheck, key.ordinal, epoch, now + 30 * SnapshotBackup.day, now, now])
            // Capture creates these at runtime, so an archive made before first recording
            // legitimately has neither table.
            for table in ["capture_progress", "capture_overflow"] where try db.tableExists(table) {
                try db.execute(sql: "DELETE FROM \(table)")
            }
            if clearAudioPaths {
                try db.execute(sql: "UPDATE segment SET audio_path=NULL,local_state='archived' WHERE id IN (SELECT segment_id FROM archive_object WHERE kind='audio' AND state='verified')")
                try db.execute(sql: "UPDATE segment SET audio_path=NULL")
                // A snapshot can contain an unfinished draft. Its source is no longer local;
                // retire that device's cursor, without claiming the partial transcript is complete.
                try db.execute(sql: "DELETE FROM transcription_progress WHERE sealed=0 AND segment_id IN (SELECT id FROM segment WHERE audio_path IS NULL)")
                try db.execute(sql: "DELETE FROM transcription_checkpoint")
                try db.execute(sql: "DELETE FROM transcription_upgrade_request")
                try db.execute(sql: "DELETE FROM transcription_skip_file")
            }
        }
    }
}

extension ArchiveFiles {
    static func expand(_ input: URL, to output: URL) throws {
        let source = try FileHandle(forReadingFrom: input); defer { try? source.close() }
        try write(Data(), to: output)
        let target = try FileHandle(forWritingTo: output); defer { try? target.close() }
        let filter = try OutputFilter(.decompress, using: .lzfse) { bytes in if let bytes { try target.write(contentsOf: bytes) } }
        while let bytes = try source.read(upToCount: 1 << 20), !bytes.isEmpty { try filter.write(bytes) }
        try filter.finalize(); try target.synchronize()
    }
}
