import Foundation
import GRDB
import SQLite3

/// Called before opening the process-wide database. No live queue is ever closed or swapped
/// underneath capture, transcription, widgets or SwiftUI readers.
enum ArchiveRestoreCutover {
    struct Marker: Codable {
        let accountID: String, profileID: String, digest: String
        let forgetGeneration: Int64, preparedAt: Int64
        var moving = false
        var installed = false
        var hostedRecoveryID: UUID? = nil
    }
    static func save(_ marker: Marker, root: URL) throws {
        try ArchiveFiles.write(JSONEncoder().encode(marker), to: root.appendingPathComponent("archive/restore/pending"))
    }
    static func checkSQLite(_ url: URL) throws {
        var config = Configuration(); config.readonly = true
        let queue = try DatabaseQueue(path: url.path, configuration: config)
        defer { try? queue.close() }
        guard try queue.read({ try String.fetchAll($0, sql: "PRAGMA integrity_check") }) == ["ok"] else { throw ArchiveRestoreError.invalidSnapshot }
    }
    private static func generation(_ url: URL) throws -> Int64 {
        guard FileManager.default.fileExists(atPath: url.path) else { return 0 }
        var config = Configuration(); config.readonly = true
        let queue = try DatabaseQueue(path: url.path, configuration: config)
        defer { try? queue.close() }
        return try queue.read { db in
            try db.tableExists("forget_clock") ? Int64.fetchOne(db, sql: "SELECT value FROM forget_clock WHERE id=1") ?? 0 : 0
        }
    }
    private static func isDamagedDatabase(_ error: Error) -> Bool {
        guard let error = error as? DatabaseError else { return false }
        return error.resultCode == .SQLITE_CORRUPT || error.resultCode == .SQLITE_NOTADB
    }
    /// `afterStep` is a process-kill seam. Every durable boundary can be retried at launch.
    @discardableResult static func apply(root: URL, session: AccountSession?,
        now: Int64 = Int64(Date().timeIntervalSince1970 * 1000), afterStep: (String) throws -> Void = { _ in }) throws -> Bool {
        let fm = FileManager.default, folder = root.appendingPathComponent("archive/restore")
        let pending = folder.appendingPathComponent("pending"), staged = folder.appendingPathComponent("staged.sqlite")
        let previous = folder.appendingPathComponent("previous"), live = root.appendingPathComponent("recap.sqlite")
        let installed = folder.appendingPathComponent("installed")
        let audio = root.appendingPathComponent("audio", isDirectory: true)
        guard fm.fileExists(atPath: pending.path) else {
            // No restore runs before storage opens, so a staged copy without its marker is left over
            // (an attempt closed before its marker, or an in-place install closed before cleanup).
            for suffix in ["", "-wal", "-shm"] where fm.fileExists(atPath: staged.path + suffix) {
                try? fm.removeItem(atPath: staged.path + suffix)
            }
            if let bytes = try? Data(contentsOf: installed), let stamp = Int64(String(decoding: bytes, as: UTF8.self)),
               now >= stamp + 7 * SnapshotBackup.day {
                if fm.fileExists(atPath: previous.path) { try fm.removeItem(at: previous) }
                try fm.removeItem(at: installed)
            }
            return false
        }
        var marker = try JSONDecoder().decode(Marker.self, from: Data(contentsOf: pending))
        guard session?.accountID == marker.accountID else { throw ArchiveRestoreError.differentAccount }
        // Footnote voices: the old database may have sent its links again since the restore was staged; the restored
        // one starts with nothing sent, so a voice missing from it is never let go (`FootnotePeople.forget`).
        FootnotePeople.forget(defaults: .standard, account: marker.accountID)
        let quarantined = root.appendingPathComponent(ProcessingForget.quarantineFolder + "/" + String(marker.digest.prefix(16)), isDirectory: true)
        if fm.fileExists(atPath: staged.path) {
            guard try ArchiveFiles.digest(staged).sha256 == marker.digest else { throw ArchiveRestoreError.invalidSnapshot }
            if !marker.moving {
                let currentGeneration: Int64?
                do { currentGeneration = try generation(live) }
                catch where isDamagedDatabase(error) { currentGeneration = nil }
                if let currentGeneration, currentGeneration > marker.forgetGeneration {
                    // A committed local Forget invalidates the complete staging tree, including its plaintext.
                    try fm.removeItem(at: folder)
                    return false
                }
                try checkSQLite(staged)
                // A completed earlier restore owns this previous copy. The new explicit restore
                // replaces it; an interrupted current cutover has no installed receipt yet.
                if fm.fileExists(atPath: installed.path) {
                    _ = try Data(contentsOf: installed)
                    if fm.fileExists(atPath: previous.path) { try fm.removeItem(at: previous) }
                    try fm.removeItem(at: installed)
                }
                marker.moving = true; try save(marker, root: root)
                try afterStep("moving")
            }
            try ArchiveFiles.directory(previous)
            // Move the main file last, so a partially moved old database is never opened.
            for suffix in ["-wal", "-shm", ""] {
                let from = URL(fileURLWithPath: live.path + suffix)
                let to = previous.appendingPathComponent("recap.sqlite" + suffix)
                if fm.fileExists(atPath: from.path) {
                    guard !fm.fileExists(atPath: to.path) else { throw ArchiveRestoreError.pendingCutover }
                    try fm.moveItem(at: from, to: to)
                }
                try afterStep("previous" + suffix)
            }
            // The restored database has every audio_path cleared, so launch registration would
            // import each old capture file again as a new segment. Move the old audio tree aside
            // instead. Recordings the backup lacks come back out of it below (carryOver); the rest
            // is kept with no expiry (outside archive/restore, which the 7-day cleanup and Forget
            // clear); account erase removes it. Forget's cleanup silences every forgotten range in it
            // (ProcessingForget.silenceQuarantinedAudio).
            try ArchiveFiles.directory(quarantined.deletingLastPathComponent())
            if fm.fileExists(atPath: audio.path) {
                guard !fm.fileExists(atPath: quarantined.path) else { throw ArchiveRestoreError.pendingCutover }
                try fm.moveItem(at: audio, to: quarantined)
            }
            try afterStep("previous-audio")
            try fm.moveItem(at: staged, to: live)
            try afterStep("installed")
        } else if !marker.installed {
            guard marker.moving, fm.fileExists(atPath: live.path),
                  try ArchiveFiles.digest(live).sha256 == marker.digest else { throw ArchiveRestoreError.invalidSnapshot }
        }
        // Created after the staged install, so a resumed cutover never finds a fresh empty tree
        // beside the quarantined one. Storage open recreates the live/ring/import/external folders.
        try ArchiveFiles.directory(audio)
        try afterStep("audio")
        marker.installed = true; try save(marker, root: root)
        let database = try RecapDatabase(path: live.path)
        do {
            guard try database.queue.read({ try String.fetchOne($0, sql: "SELECT uid FROM profile WHERE id=1 AND account_id=?", arguments: [marker.accountID]) }) == marker.profileID else { throw ArchiveRestoreError.differentAccount }
            try database.queue.write { try $0.execute(sql: "UPDATE profile SET recovery_verified_at=? WHERE id=1", arguments: [now]) }
            let previousDB = previous.appendingPathComponent("recap.sqlite")
            // Best effort, like carryOver: a previous database that can't be read (or a handoff row
            // that won't decode) must not stop storage from opening on every launch. The write rolls
            // back as a whole; the cost is a server job that isn't cancelled, never lost data.
            if fm.fileExists(atPath: previousDB.path) {
                do {
                    var config = Configuration(); config.readonly = true
                    let old = try DatabaseQueue(path: previousDB.path, configuration: config)
                    defer { try? old.close() }
                    try old.read { source in
                        try database.queue.write { destination in
                            try ServerFirstRecapCancellation.copy(from: source, to: destination, account: marker.accountID, now: now)
                        }
                    }
                } catch {
                    BackgroundRetryDiagnostics.record("restore_cancellations", error, dataErrorsOnly: false)
                }
            }
            let records: HostedAudioStorage.RestoreRecords?
            if fm.fileExists(atPath: previousDB.path) {
                do {
                    var config = Configuration(); config.readonly = true
                    let old = try DatabaseQueue(path: previousDB.path, configuration: config)
                    defer { try? old.close() }
                    records = try old.read { try HostedAudioStorage.RestoreRecords($0) }
                } catch where isDamagedDatabase(error) {
                    records = nil
                    let id = UUID()
                    marker.hostedRecoveryID = id
                    try save(marker, root: root)
                    let recovery = hostedRecoveryFolder(root).appendingPathComponent(id.uuidString, isDirectory: true)
                    // A damaged database has no trustworthy deletion inventory. Keep the original
                    // (including WAL) outside the routine restore cleanup; never guess which audio to delete.
                    try ArchiveFiles.directory(recovery.deletingLastPathComponent())
                    try fm.moveItem(at: previous, to: recovery)
                    BackgroundRetryDiagnostics.record("restore_hosted_forgets", error, dataErrorsOnly: false)
                    try afterStep("hosted-forget-recovery")
                }
            } else { records = nil }
            // A destination write failure must retry cutover rather than opening without this inventory.
            try database.queue.write { try HostedAudioStorage.carryForRestore(records, to: $0) }

            // Without a trustworthy previous Forget history, leave old audio aside, also on resumption.
            if marker.hostedRecoveryID == nil {
                carryOver(from: quarantined, into: audio, restored: database, previous: previousDB)
                carryImports(from: quarantined, into: audio, restored: database, previous: previousDB, now: now)
            }
            try database.queue.close()
        } catch { try? database.queue.close(); throw error }
        try ArchiveFiles.write(Data(String(now).utf8), to: installed)
        try afterStep("receipt")
        try fm.removeItem(at: pending)
        return true
    }
    /// Finishes a staged restore without a relaunch when this install has nothing of its own yet:
    /// no profile, no recordings, no conversations and no audio files. That is the reinstall case:
    /// the owner deleted Recap, opened it again and brought their recaps back during setup.
    /// The staged database is copied into the open database with SQLite's backup API under the
    /// writer barrier, so every open reader keeps the same pool and sees the restored data once it
    /// commits. The marker is removed inside the same barrier, before any other write can land, so
    /// a kill at any point either leaves the live database untouched (launch cutover finishes it)
    /// or leaves it restored with no pending marker. Returns false, changing nothing, whenever the
    /// install is not fresh; launch cutover (`apply`) then finishes it, which moves local audio aside.
    @discardableResult static func installInPlace(root: URL, live: RecapDatabase, session: AccountSession?,
        now: Int64 = Int64(Date().timeIntervalSince1970 * 1000), afterStep: (String) throws -> Void = { _ in }) throws -> Bool {
        let fm = FileManager.default, folder = root.appendingPathComponent("archive/restore")
        let pending = folder.appendingPathComponent("pending"), staged = folder.appendingPathComponent("staged.sqlite")
        guard fm.fileExists(atPath: pending.path) else { return false }
        let marker = try JSONDecoder().decode(Marker.self, from: Data(contentsOf: pending))
        guard session?.accountID == marker.accountID, !marker.moving, !marker.installed,
              fm.fileExists(atPath: staged.path) else { return false }
        guard try ArchiveFiles.digest(staged).sha256 == marker.digest else { throw ArchiveRestoreError.invalidSnapshot }
        try checkSQLite(staged)
        let audio = root.appendingPathComponent("audio", isDirectory: true)
        guard !containsFiles(audio) else { return false }
        var config = Configuration(); config.readonly = true
        let source = try DatabaseQueue(path: staged.path, configuration: config)
        defer { try? source.close() }
        let installed = try live.queue.barrierWriteWithoutTransaction { db -> Bool in
            // Checked again under the barrier: nothing can be written between this and the copy.
            guard try isFresh(db), !containsFiles(audio) else { return false }
            let generation = try db.tableExists("forget_clock") ? Int64.fetchOne(db, sql: "SELECT value FROM forget_clock WHERE id=1") ?? 0 : 0
            let changeSequence = try db.tableExists("change_seq") ? Int64.fetchOne(db, sql: "SELECT value FROM change_seq WHERE id=1") ?? 0 : 0
            guard generation <= marker.forgetGeneration else { return false }
            try afterStep("checked")
            try source.read { from in try copy(from: from, to: db) }
            try afterStep("copied")
            guard try String.fetchOne(db, sql: "SELECT uid FROM profile WHERE id=1 AND account_id=?", arguments: [marker.accountID]) == marker.profileID else {
                throw ArchiveRestoreError.differentAccount
            }
            // The backup API bypasses GRDB's change tracking: tell every open observation the whole
            // database changed, so screens already observing (empty) data show the restored data.
            try db.inTransaction {
                if try db.tableExists("change_seq") {
                    let restoredSequence = try Int64.fetchOne(db, sql: "SELECT value FROM change_seq WHERE id=1") ?? 0
                    try db.execute(sql: "UPDATE change_seq SET value=? WHERE id=1", arguments: [max(changeSequence, restoredSequence) + 1])
                }
                try db.execute(sql: "UPDATE profile SET recovery_verified_at=? WHERE id=1", arguments: [now])
                try db.notifyChanges(in: .fullDatabase)
                return .commit
            }
            // Before the barrier is released: a later launch must never install the staged copy over
            // writes made after this point.
            try fm.removeItem(at: pending)
            try afterStep("marker")
            return true
        }
        guard installed else { return false }
        try? fm.removeItem(at: staged)
        try ArchiveFiles.directory(audio)
        return true
    }
    static func hostedRecoveryFolder(_ root: URL) -> URL {
        root.appendingPathComponent("archive/hosted-forget-recovery", isDirectory: true)
    }
    /// Nothing on this install that a restore would replace.
    static func isFresh(_ db: Database) throws -> Bool {
        for table in ["profile", "segment", "conversation"] where try db.tableExists(table) {
            if try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM \(table))")! { return false }
        }
        return try !HostedAudioStorage.hasRestoreObligations(db)
    }
    /// Any regular file anywhere under `folder` (capture, ring, import or outside audio).
    static func containsFiles(_ folder: URL) -> Bool {
        guard let walker = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.isRegularFileKey]) else { return false }
        for case let url as URL in walker where (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true { return true }
        return false
    }
    /// One SQLite backup step over the whole file. The destination commits atomically (it stays in WAL
    /// mode), so readers see either the old or the restored database, never a mix.
    private static func copy(from source: Database, to destination: Database) throws {
        guard let backup = sqlite3_backup_init(destination.sqliteConnection, "main", source.sqliteConnection, "main") else {
            throw ArchiveRestoreError.invalidSnapshot
        }
        let step = sqlite3_backup_step(backup, -1)
        let finish = sqlite3_backup_finish(backup)
        guard step == SQLITE_DONE, finish == SQLITE_OK else { throw ArchiveRestoreError.invalidSnapshot }
        destination.clearSchemaCache()
    }
    /// Keeps the promise that recordings made on this iPhone survive a restore. A capture file whose
    /// segment the restored backup lacks goes back into the live audio tree at the same place, and
    /// normal processing transcribes and recaps it again. Forgotten ranges from both databases are
    /// silenced in it first and written onto its new segment, so transcription masks them too (packet
    /// loss concealment would otherwise fill the silenced frames) and nothing forgotten before the
    /// restore comes back. Outside imports stay aside (their rows are their own lane,
    /// OutsideAudioPlacement). Never throws, because a throw here would fail storage on every launch:
    /// a file that can't be checked or moved stays in the moved-aside folder, which never expires.
    static func carryOver(from quarantined: URL, into audio: URL, restored: RecapDatabase, previous: URL) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: quarantined.path) else { return }
        var known: [String: String] = [:], knownWithoutPath: Set<String> = []
        // Segments the backup lists without a verified audio copy: this file is their only audio, so it goes back
        // onto the restored row instead of staying aside (hunt 3 SYNC-1, earlier capture-audio-2).
        // Only a row with no transcript, or with a sealed one: the restore dropped unsealed draft cursors, and launch
        // catch-up would redraft a partial transcript from the start, so such a file stays aside as before.
        var reattach: [String: (id: Int64, localState: String)] = [:]
        var starts: [String: Double] = [:]
        var journalRanges: [String: [ForgottenRange]] = [:]
        var restoredJournal: [OwnerJournal.JournalRange] = []
        var previousJournal: [OwnerJournal.JournalRange] = []
        var ranges: [ForgottenRange] = []
        var pathlessForgotten: Set<String> = []
        var legacyReceipts: [CustodyRecordingIdentity.LegacyKey: Set<String>] = [:]
        var canonicalReceipts: [String: Set<String>] = [:]
        var custodyInventoryReady = false
        do {
            for row in try restored.queue.read({ db in try Row.fetchAll(db, sql: """
                SELECT s.id,s.uid,s.audio_path,s.local_state,s.start_time,
                  EXISTS(SELECT 1 FROM archive_object a WHERE a.segment_id=s.id AND a.kind='audio' AND a.state='verified') AS archived,
                  EXISTS(SELECT 1 FROM transcript_chunk c WHERE c.segment_id=s.id) AS transcribed,
                  EXISTS(SELECT 1 FROM transcription_progress p WHERE p.segment_id=s.id AND p.sealed=1) AS sealed
                FROM segment s WHERE s.uid IS NOT NULL
                """) }) {
                let uid: String = row["uid"]
                starts[uid] = row["start_time"]
                if let path = row["audio_path"] as String? { known[uid] = path }
                else if row["archived"] as Bool || (row["transcribed"] as Bool && !(row["sealed"] as Bool)) { knownWithoutPath.insert(uid) }
                else { reattach[uid] = (row["id"], row["local_state"]) }
            }
            var all = try restored.queue.read { db in try ProcessingForget.forgottenCaptureRanges(db) }
            restoredJournal = try restored.queue.read { try CustodyRecordingIdentity.pendingForgets($0) }
            pathlessForgotten.formUnion(try restored.queue.read { try CustodyRecordingIdentity.pathlessForgottenUIDs($0) })
            if fm.fileExists(atPath: previous.path) {
                var config = Configuration(); config.readonly = true
                let queue = try DatabaseQueue(path: previous.path, configuration: config)
                defer { try? queue.close() }
                let before = try queue.read { db in try db.tableExists("forgotten_range") ? ProcessingForget.forgottenCaptureRanges(db) : [] }
                all += before
                try queue.read { db in
                    pathlessForgotten.formUnion(try CustodyRecordingIdentity.pathlessForgottenUIDs(db))
                    if try db.tableExists("owner_action") {
                        previousJournal = try CustodyRecordingIdentity.pendingForgets(db)
                    }
                }
            }
            journalRanges = CustodyRecordingIdentity.forgetRanges(restoredJournal + previousJournal)
            for range in all where !ranges.contains(range) { ranges.append(range) }
        } catch { return }  // Without the forgotten ranges nothing is safe to bring back.
        do {
            // Count live receipts too so a resumed cutover doesn't forget a candidate already moved.
            for folder in [quarantined, audio] {
                for (name, identity) in try CustodyRecordingIdentity.receipts(in: folder.appendingPathComponent("ring")) {
                    legacyReceipts[identity.legacyKey, default: []].insert(name)
                    canonicalReceipts[identity.uid, default: []].insert(name)
                }
            }
            custodyInventoryReady = true
        } catch { /* Only custody needs the receipt inventory. Leave those files aside. */ }
        guard let walker = fm.enumerator(atPath: quarantined.path) else { return }
        var files: [(relative: String, uid: String, custody: CustodyRecordingIdentity?)] = []
        while let relative = walker.nextObject() as? String {
            if relative == "external" { walker.skipDescendants(); continue }
            let custody = CustodyRecordingIdentity(path: "audio/" + relative)
            guard !relative.hasPrefix("external/"), let canonical = custody?.uid ?? segmentUID(relative) else { continue }
            var uid = canonical
            if let custody {
                guard custodyInventoryReady else { continue }
                guard known[canonical] == "audio/" + relative || canonicalReceipts[canonical]?.count == 1 else { continue }
                if known[canonical] == nil && reattach[canonical] == nil && !knownWithoutPath.contains(canonical) {
                    if let start = starts[custody.legacyUID] {
                        guard custody.matchesLegacyRow(uid: custody.legacyUID, start: start),
                              legacyReceipts[custody.legacyKey]?.count == 1 else { continue }
                        uid = custody.legacyUID
                    } else {
                        if pathlessForgotten.contains(where: custody.couldOverlapLegacy) { continue }
                        if journalRanges[canonical] == nil {
                            if restoredJournal.contains(where: custody.couldOverlapUnmatchedJournal)
                                || previousJournal.contains(where: custody.couldOverlapUnmatchedJournal) { continue }
                            if journalRanges[custody.legacyUID] != nil && legacyReceipts[custody.legacyKey]?.count != 1 { continue }
                        }
                    }
                } else if let start = starts[canonical], (start * 1_000).rounded() != Double(custody.startMilliseconds) {
                    continue
                }
            }
            guard !knownWithoutPath.contains(uid),
                  // A row naming this very path is a carry a kill interrupted before its move.
                  known[uid].map({ $0 == "audio/" + relative }) ?? true,
                  (walker.fileAttributes?[.type] as? FileAttributeType) == .typeRegular else { continue }
            files.append((relative, uid, custody))
        }
        let custodyRepository = journalRanges.isEmpty ? nil : try? TranscriptRepository(
            database: restored, root: audio.deletingLastPathComponent(), rewriteAfterCommit: false)
        for (relative, uid, custody) in files {
            let from = quarantined.appendingPathComponent(relative), to = audio.appendingPathComponent(relative)
            let path = "audio/" + relative
            guard !fm.fileExists(atPath: to.path) else { continue }
            var inserted: Int64?, preexisting = false
            do {
                // A backup can have a Forget journal for a segment it hasn't seen. Apply it
                // before reintroducing this file under either custody identity.
                var fileRanges = ranges
                var custodyJournalApplies = false
                if let custody {
                    let pending = (journalRanges[custody.uid] ?? []) + (journalRanges[custody.legacyUID] ?? [])
                    custodyJournalApplies = !pending.isEmpty
                    if custodyJournalApplies && custodyRepository == nil { continue }
                    for range in pending where !fileRanges.contains(range) { fileRanges.append(range) }
                }
                let (start, low, high) = try span(from)
                if let custody, UInt64(start) != custody.startMilliseconds { continue }
                if let custody, starts[uid] == nil, journalRanges[custody.uid] == nil, let old = journalRanges[custody.legacyUID],
                   try !CustodyRecordingIdentity.hasForgottenFrame(in: from, ranges: old) { continue }
                // Silencing preserves frame timestamps; verify the source before touching it.
                try ProcessingForget.silence(from, ranges: fileRanges)
                // The segment and its forgotten ranges commit before the move, so registration never
                // finds the file without its ranges; a kill in between is finished by the next launch.
                let existingRow = reattach[uid]?.id
                let written = try restored.queue.write { db -> (id: Int64, preexisting: Bool) in
                    // A kill after this commit and before the move: the row is already whole.
                    if let existing = try Int64.fetchOne(db, sql: "SELECT id FROM segment WHERE audio_path=?", arguments: [path]) { return (existing, true) }
                    let id: Int64
                    if let existingRow {
                        // The backup's own row, with no other copy of its audio: point it back at this file. A
                        // transcript the backup already holds is kept as it is; only a segment with none is drafted.
                        try db.execute(sql: "UPDATE segment SET audio_path=?,local_state='local' WHERE id=? AND audio_path IS NULL", arguments: [path, existingRow])
                        guard db.changesCount == 1 else { throw ArchiveRestoreError.pendingCutover }
                        if let custody, uid == custody.legacyUID, try !custody.repair(db, id: existingRow) {
                            throw ArchiveRestoreError.pendingCutover
                        }
                        id = existingRow
                        if try !Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM transcript_chunk WHERE segment_id=?)", arguments: [id])! {
                            try db.execute(sql: "INSERT OR IGNORE INTO transcription_progress(segment_id) VALUES(?)", arguments: [id])
                        }
                    } else {
                        // The same row registration writes (TranscriptRepository.register).
                        try db.execute(sql: "INSERT INTO segment(start_time,audio_path,uid) VALUES(?,?,?)",
                                       arguments: [Double(start) / 1000, path, custody?.uid])
                        id = db.lastInsertedRowID
                        try db.execute(sql: "INSERT OR IGNORE INTO transcription_progress(segment_id) VALUES(?)", arguments: [id])
                    }
                    if custodyJournalApplies, let custody, let custodyRepository {
                        try OwnerJournal.replayCustodyForgets(db, identity: custody, segment: id, repository: custodyRepository, previous: previousJournal)
                    }
                    // Pending journal ranges went through full Forget above. Materialize only
                    // already-applied ranges here, so replay can never mistake the two.
                    for range in ranges where min(range.start, range.chosenStart) < high && max(range.end, range.chosenEnd) > low {
                        if try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM forgotten_range WHERE segment_id=? AND chosen_start=? AND chosen_end=?)",
                                                                 arguments: [id, range.chosenStart, range.chosenEnd])! { continue }
                        // The backup's transcript of a range forgotten here after that backup goes too, as `forget` does.
                        if existingRow != nil {
                            try db.execute(sql: "DELETE FROM transcript_chunk WHERE segment_id=? AND start_time<? AND end_time>?",
                                           arguments: [id, Double(max(range.end, range.chosenEnd)) / 1000, Double(min(range.start, range.chosenStart)) / 1000])
                        }
                        // Already silenced in the file, so its local rewrite is done.
                        try db.execute(sql: "INSERT INTO forgotten_range(segment_id,start_time,end_time,chosen_start,chosen_end,local_audio) VALUES(?,?,?,?,?,'removed')",
                                       arguments: [id, range.start, range.end, range.chosenStart, range.chosenEnd])
                        try TranscriptRepository.signalForget(in: db, segmentID: id, start: range.chosenStart, end: range.chosenEnd, insertedRange: true)
                    }
                    return (id, false)
                }
                inserted = written.id; preexisting = written.preexisting
                try ArchiveFiles.directory(to.deletingLastPathComponent())
                try fm.moveItem(at: from, to: to)
            } catch {
                // A row with no file would never transcribe; drop it and leave the file aside. The backup's own row
                // stays, back to having no local audio, and so does a row found already pointing here (a kill
                // between commit and move): it may be the backup's, and the next launch tries it again.
                if let inserted, custody != nil {
                    // A full Forget may already have replayed. Keep its segment and tombstones
                    // if the move failed; do not turn an applied journal into an orphan.
                    let state = reattach[uid]?.localState ?? "lost"
                    try? restored.queue.write { db in
                        try db.execute(sql: "UPDATE segment SET audio_path=NULL,local_state=? WHERE id=?", arguments: [state, inserted])
                    }
                } else if let inserted, let existing = reattach[uid], inserted == existing.id {
                    try? restored.queue.write { db in
                        try db.execute(sql: "UPDATE segment SET audio_path=NULL,local_state=? WHERE id=?", arguments: [existing.localState, inserted])
                    }
                } else if let inserted, preexisting {
                    try? restored.queue.write { db in try db.execute(sql: "UPDATE segment SET audio_path=NULL WHERE id=?", arguments: [inserted]) }
                } else if let inserted {
                    try? restored.queue.write { db in
                        try db.execute(sql: "DELETE FROM forgotten_range WHERE segment_id=?", arguments: [inserted])
                        try db.execute(sql: "DELETE FROM transcript_change WHERE segment_id=?", arguments: [inserted])
                        try db.execute(sql: "DELETE FROM transcription_progress WHERE segment_id=?", arguments: [inserted])
                        try db.execute(sql: "DELETE FROM segment WHERE id=?", arguments: [inserted])
                    }
                }
                continue
            }
        }
    }
    /// Keeps imports made on this iPhone that the restored backup lacks (hunt #800: Set Up Later,
    /// import, then restore). Import rows are only ever restored from a snapshot (their journal
    /// action is not replayed), so without this a pasted transcript lived only in the moved-aside
    /// database, deleted after seven days, and an audio import's folder stayed aside with no row.
    /// A text import is copied whole (import, segments, transcript, forgotten ranges) and told to
    /// processing as added, the way Imports commits one. An audio import's row goes back as
    /// 'converting' and its folder back into the live tree, so launch import recovery
    /// (OutsideAudioPlacement.recover) registers, filters and finishes it like any interrupted
    /// import. An import the backup already has is left as the restore made it. Never throws, for
    /// the same reason as carryOver: anything not carried stays in the moved-aside copies.
    static func carryImports(from quarantined: URL, into audio: URL, restored: RecapDatabase, previous: URL, now: Int64) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: previous.path) else { return }
        var config = Configuration(); config.readonly = true
        guard let old = try? DatabaseQueue(path: previous.path, configuration: config) else { return }
        defer { try? old.close() }
        let rows = (try? old.read { db in
            try db.tableExists("outside_import") ? Row.fetchAll(db, sql: "SELECT * FROM outside_import WHERE state IN ('converting','ready') ORDER BY id") : []
        }) ?? []
        for row in rows {
            if (row["kind"] as String) == "text" {
                guard (row["state"] as String) == "ready" else { continue }
                try? carryText(row, from: old, into: restored, now: now)
            } else {
                carryAudio(row, from: old, quarantined: quarantined, audio: audio, restored: restored)
            }
        }
    }
    private static func carryText(_ row: Row, from old: DatabaseQueue, into restored: RecapDatabase, now: Int64) throws {
        let uid: String = row["uid"], oldID: Int64 = row["id"]
        struct Piece { let segment: Row; let runs: [Row]; let chunks: [Row]; let progress: Row?; let ranges: [Row] }
        let (pieces, engines) = try old.read { db -> ([Piece], [Int64: Row]) in
            let pieces = try Row.fetchAll(db, sql: "SELECT * FROM segment WHERE import_id=? ORDER BY id", arguments: [oldID]).map { segment -> Piece in
                let id: Int64 = segment["id"]
                return Piece(segment: segment,
                    runs: try Row.fetchAll(db, sql: "SELECT * FROM transcript_run WHERE segment_id=? ORDER BY id", arguments: [id]),
                    chunks: try Row.fetchAll(db, sql: "SELECT * FROM transcript_chunk WHERE segment_id=? ORDER BY id", arguments: [id]),
                    progress: try Row.fetchOne(db, sql: "SELECT * FROM transcription_progress WHERE segment_id=?", arguments: [id]),
                    ranges: try Row.fetchAll(db, sql: "SELECT * FROM forgotten_range WHERE segment_id=? ORDER BY id", arguments: [id]))
            }
            var engines: [Int64: Row] = [:]
            for engine in try Row.fetchAll(db, sql: "SELECT * FROM stt_engine") { let id: Int64 = engine["id"]; engines[id] = engine }
            return (pieces, engines)
        }
        guard !pieces.isEmpty else { return }
        try restored.queue.write { db in
            // Already carried (a kill after this commit), or already in the backup.
            guard try Bool.fetchOne(db, sql: "SELECT NOT EXISTS(SELECT 1 FROM outside_import WHERE uid=?)", arguments: [uid])! else { return }
            let importID = try insert(db, into: "outside_import", row: row)
            func engine(_ id: Int64?) throws -> DatabaseValue {
                guard let id, let e = engines[id] else { return .null }
                let key: [DatabaseValue] = ["engine", "model", "quantization", "version"].map { e[$0] as DatabaseValue }
                if let found = try Int64.fetchOne(db, sql: "SELECT id FROM stt_engine WHERE engine=? AND model=? AND quantization=? AND version=?", arguments: StatementArguments(key)) {
                    return found.databaseValue
                }
                return try insert(db, into: "stt_engine", row: e).databaseValue
            }
            for piece in pieces {
                let segment = try insert(db, into: "segment", row: piece.segment, set: ["import_id": importID.databaseValue])
                var runs: [Int64: Int64] = [:]
                for run in piece.runs {
                    let id: Int64 = run["id"]
                    runs[id] = try insert(db, into: "transcript_run", row: run,
                                                 set: ["segment_id": segment.databaseValue, "engine_id": try engine(run["engine_id"])])
                }
                var low: Int64?, high: Int64?
                for chunk in piece.chunks {
                    let run: Int64? = chunk["run_id"]
                    try insert(db, into: "transcript_chunk", row: chunk, set: ["segment_id": segment.databaseValue,
                        "run_id": run.flatMap { runs[$0] }?.databaseValue ?? .null, "engine_id": try engine(chunk["engine_id"])])
                    let start = Int64(((chunk["start_time"] as Double) * 1000).rounded()), end = Int64(((chunk["end_time"] as Double) * 1000).rounded())
                    low = min(low ?? start, start); high = max(high ?? end, end)
                }
                if let progress = piece.progress {
                    try insert(db, into: "transcription_progress", row: progress, skip: [], set: ["segment_id": segment.databaseValue])
                }
                for range in piece.ranges { try insert(db, into: "forgotten_range", row: range, set: ["segment_id": segment.databaseValue]) }
                // Processing writes the import's conversation and recap again, as for a new import.
                if let low, let high {
                    try db.execute(sql: "INSERT INTO transcript_change(segment_id,kind,start_time,end_time,created_at) VALUES(?,'added',?,?,?)", arguments: [segment, low, high, now])
                }
            }
            try OutsideAudioPlacement.journalImport(db, id: importID, at: now)
        }
    }
    private static func carryAudio(_ row: Row, from old: DatabaseQueue, quarantined: URL, audio: URL, restored: RecapDatabase) {
        let fm = FileManager.default, uid: String = row["uid"], oldID: Int64 = row["id"]
        // Import folders are named by their uid; a name that could leave the folder is never moved.
        guard !uid.isEmpty, !uid.contains("/"), uid != ".", uid != ".." else { return }
        let aside = quarantined.appendingPathComponent("external/" + uid, isDirectory: true)
        let live = audio.appendingPathComponent("external/" + uid, isDirectory: true)
        var inserted: Int64?
        do {
            let state = try restored.queue.read { try String.fetchOne($0, sql: "SELECT state FROM outside_import WHERE uid=?", arguments: [uid]) }
            if state == nil {
                guard fm.fileExists(atPath: aside.path) else { return }
                inserted = try restored.queue.write { db in try insert(db, into: "outside_import", row: row, set: ["state": "converting".databaseValue]) }
            } else if state != "converting" { return }  // the backup's own import stays as the restore made it
            guard fm.fileExists(atPath: aside.path), !fm.fileExists(atPath: live.path) else { return }
            // Forgotten here before the restore and not yet rewritten in the file: silenced before it goes back.
            let ranges = try old.read { db in
                try Row.fetchAll(db, sql: "SELECT f.start_time,f.end_time,f.chosen_start,f.chosen_end FROM forgotten_range f JOIN segment s ON s.id=f.segment_id WHERE s.import_id=? ORDER BY f.id", arguments: [oldID]).map {
                    ForgottenRange(start: $0["start_time"], end: $0["end_time"], chosenStart: $0["chosen_start"], chosenEnd: $0["chosen_end"])
                }
            }
            for file in try fm.contentsOfDirectory(at: aside, includingPropertiesForKeys: nil) where file.pathExtension == "opuslog" {
                try ProcessingForget.silence(file, ranges: ranges)
            }
            try ArchiveFiles.directory(live.deletingLastPathComponent())
            try fm.moveItem(at: aside, to: live)
        } catch {
            // A converting row with no folder would read as an import that never finished; drop it and leave the folder aside.
            if let inserted { try? restored.queue.write { try $0.execute(sql: "DELETE FROM outside_import WHERE id=?", arguments: [inserted]) } }
        }
    }
    /// Inserts `row` into `table`, copying the columns both databases have except `skip`, with `set` overriding.
    @discardableResult
    private static func insert(_ db: Database, into table: String, row: Row, skip: Set<String> = ["id"], set: [String: DatabaseValue] = [:]) throws -> Int64 {
        var names: [String] = [], values: [DatabaseValue] = []
        for column in try db.columns(in: table) where !skip.contains(column.name) {
            if let value = set[column.name] { names.append(column.name); values.append(value) }
            else if row.hasColumn(column.name) { names.append(column.name); values.append(row[column.name]) }
        }
        let list = names.map { "\"\($0)\"" }.joined(separator: ","), marks = Array(repeating: "?", count: names.count).joined(separator: ",")
        try db.execute(sql: "INSERT INTO \(table)(\(list)) VALUES(\(marks))", arguments: StatementArguments(values))
        return db.lastInsertedRowID
    }
    /// A capture file's header start and the wall-clock span its frames cover, in milliseconds.
    private static func span(_ url: URL) throws -> (start: Int64, low: Int64, high: Int64) {
        let reader = try CaptureFileReader(url: url, tolerateTruncatedFinalRecord: true)
        let start = Int64(clamping: reader.startUnixMilliseconds)
        var clock = CaptureWallClock(), low = start, high = start
        while let frame = try reader.next() {
            let arrival = Int64(clamping: frame.arrivalUnixMilliseconds), wall = Int64(clamping: clock.map(frame))
            low = min(low, arrival, wall); high = max(high, arrival + 20, wall + 20)
        }
        return (start, low, high)
    }
    /// The segment uid a capture file name carries: '<start>-<UUID>.opuslog', lowercased (R11).
    static func segmentUID(_ path: String) -> String? {
        let name = (path as NSString).lastPathComponent
        guard name.hasSuffix(".opuslog") else { return nil }
        let stem = name.dropLast(".opuslog".count)
        guard stem.count >= 36 else { return nil }
        let uid = String(stem.suffix(36))
        return UUID(uuidString: uid) == nil ? nil : uid.lowercased()
    }
}
