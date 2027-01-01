import Foundation
import GRDB
import Darwin

struct OutsideImport: Identifiable, Equatable {
    let id: Int64
    let uid: String
    let start: Int64
    let duration: Int64
    let timeKnown: Bool
    let state: String
    let createdAt: Int64
    let hasForgotten: Bool
    var kind = "audio"
    var timing: String? = nil
    /// An Ask placement (ASKA8): nothing processes it until the owner starts it in Imports.
    var localOnly = false
    var isEstimatedText: Bool { kind == "text" && timing == "estimated" }
    var detail: String { isEstimatedText ? "Text · " + stateLabel : timeKnown ? "\(length) · \(stateLabel)" : "Time unknown · \(length)" }
    var date: Date { Date(timeIntervalSince1970: Double(start) / 1000) }
    var length: String { importLength(Double(duration) / 1000) }
    var heading: String { timeKnown ? ImportDateText.heading(date) : "Time unknown" }
    var stateLabel: String { state == "ready" ? "Added" : state == "converting" ? "Adding" : "Didn't finish. Nothing was added." }
}
func importLength(_ seconds: TimeInterval) -> String {
    let minutes = max(0, Int(seconds / 60))
    return minutes >= 60 ? "\(minutes / 60) hr \(minutes % 60) min" : "\(minutes) min"
}

struct PlacedImportNeedsRecovery: Error { let id: Int64 }

/// Durable import state machine. All filesystem transitions share a gate across repository instances.
final class OutsideAudioPlacement {
    enum Stage: String, CaseIterable { case rowWritten, converted, filtered, renamed, registered, ready }
    private static let gate = NSRecursiveLock()
    private static var activeRoots: Set<String> = []
    let repository: TranscriptRepository
    let stagingRoot: URL
    let deletingRoot: URL
    var externalRoot: URL { repository.root.appendingPathComponent("audio/external") }
    private let checkpoint: (Stage) throws -> Void
    private let now: () -> Date
    init(repository: TranscriptRepository, temporaryRoot: URL = FileManager.default.temporaryDirectory,
         now: @escaping () -> Date = Date.init, checkpoint: @escaping (Stage) throws -> Void = { _ in }) {
        self.repository = repository; self.now = now; self.checkpoint = checkpoint
        stagingRoot = temporaryRoot.appendingPathComponent("converting")
        deletingRoot = temporaryRoot.appendingPathComponent("deleting")
    }
    static func protect(_ url: URL, modification: Date? = nil) throws {
        var attributes: [FileAttributeKey: Any] = [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
        if let modification { attributes[.modificationDate] = modification }
        try FileManager.default.setAttributes(attributes, ofItemAtPath: url.path)
        var target = url, values = URLResourceValues(); values.isExcludedFromBackup = true; try target.setResourceValues(values)
    }
    private func directory(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        try Self.protect(url)
    }
    func imports() throws -> [OutsideImport] {
        try repository.database.queue.read { db in
            try Row.fetchAll(db, sql: "SELECT i.*,EXISTS(SELECT 1 FROM forgotten_range f JOIN segment s ON s.id=f.segment_id WHERE s.import_id=i.id) AS forgotten FROM outside_import i ORDER BY created_at DESC,id DESC").map {
                OutsideImport(id: $0["id"], uid: $0["uid"], start: $0["recorded_at"], duration: $0["duration_ms"] ?? 0,
                    timeKnown: ($0["time_known"] as Int) != 0, state: $0["state"], createdAt: $0["created_at"], hasForgotten: $0["forgotten"], kind: $0["kind"], timing: $0["timing"], localOnly: $0["local_only"])
            }
        }
    }
    func duplicate(hash: String) throws -> OutsideImport? {
        let id = try repository.database.queue.read { try Int64.fetchOne($0, sql: "SELECT id FROM outside_import WHERE content_hash=? AND state IN ('converting','ready') ORDER BY created_at LIMIT 1", arguments: [hash]) }
        return try imports().first { $0.id == id }
    }
    func availableCapacity() throws -> Int64 {
        try repository.root.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage ?? 0
    }
    @discardableResult
    func add(session: OutsideFileSession, probe: OutsideAudioProbe, hash: String, evidence: ImportTimeEvidence?, control: ImportControl,
             capacity: (() throws -> Int64)? = nil, allowDuplicate: Bool = false, door: String = "picker", progress: @escaping (Int64) -> Void = { _ in }, placementUID: String? = nil, localOnly: Bool = false) throws -> OutsideImport {
        Self.gate.lock()
        if Self.activeRoots.contains(repository.root.path) { Self.gate.unlock(); throw OutsideImportError.busy }
        Self.activeRoots.insert(repository.root.path); Self.gate.unlock()
        defer { Self.gate.lock(); Self.activeRoots.remove(repository.root.path); Self.gate.unlock(); session.close() }
        try control.check()
        let available = try capacity?() ?? availableCapacity()
        if let message = ImportTimeEvidence.spaceMessage(duration: probe.duration, available: available) { throw OutsideImportError.space(message) }
        if !allowDuplicate, try duplicate(hash: hash) != nil { throw OutsideImportError.busy }
        let added = now(), start = Int64(((evidence?.start ?? added.addingTimeInterval(-probe.duration)).timeIntervalSince1970 * 1000).rounded())
        guard evidence == nil || (evidence!.start >= ImportTimeEvidence.earliest && evidence!.start.addingTimeInterval(probe.duration) <= added) else { throw OutsideImportError.future }
        let uid = placementUID ?? UUID().uuidString.lowercased(), staging = stagingRoot.appendingPathComponent(uid)
        let id = try repository.database.queue.write { db -> Int64 in
            try db.execute(sql: "INSERT INTO outside_import(uid,kind,door,content_hash,bytes,recorded_at,time_source,time_known,duration_ms,state,created_at,local_only) VALUES(?,'audio',?,?,?,?,?,?,?,'converting',?,?)",
                arguments: [uid,door,hash,probe.bytes,start,evidence?.source ?? "now",evidence == nil ? 0 : 1,Int64((probe.duration * 1000).rounded()),Int64(added.timeIntervalSince1970 * 1000),localOnly])
            return db.lastInsertedRowID
        }
        do {
            progress(0); try checkpoint(.rowWritten); try control.check()
            try directory(staging)
            let output = try session.read {
                let values = try session.url.resourceValues(forKeys: [.fileSizeKey,.contentModificationDateKey])
                guard Int64(values.fileSize ?? 0) == probe.bytes, values.contentModificationDate == probe.modified else { throw OutsideImportError.changed }
                return try OutsideAudioConverter.convert(directory: staging, start: start, control: control, progress: progress) { consume in
                    try OutsideAudioReader.stream(url: session.url, consume: consume)
                }
            }
            try checkpoint(.converted); try control.check()
            // No-time imports end near Add by construction; probe/decode drift is not owner evidence.
            if evidence != nil, start + output.durationMilliseconds > Int64(now().timeIntervalSince1970 * 1000) {
                throw OutsideImportError.future
            }
            Self.gate.lock(); defer { Self.gate.unlock() }
            _ = try filter(folder: staging, start: start, end: start + output.durationMilliseconds)
            try checkpoint(.filtered); try control.check()
            try directory(externalRoot)
            let placed = externalRoot.appendingPathComponent(uid)
            let placementTime = now()
            for file in output.files { try Self.protect(file, modification: placementTime) }
            try Self.protect(staging, modification: placementTime)
            try control.rename {
                guard Darwin.rename(staging.path, placed.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            }
            try CaptureFileRewriter.syncDirectory(externalRoot); try CaptureFileRewriter.syncDirectory(stagingRoot)
            progress(-1)
            try checkpoint(.renamed)
            try finish(id: id, uid: uid, folder: placed, placementTime: placementTime)
            return try imports().first { $0.id == id }!
        } catch {
            if !control.finishing {
                try? FileManager.default.removeItem(at: staging)
                try fail(id: id)
            }
            // A placed folder is recoverable; never claim that nothing was added after rename.
            if control.finishing { throw PlacedImportNeedsRecovery(id: id) }
            throw error
        }
    }
    private func forgetState(start: Int64, end: Int64) throws -> (Int64, [ForgottenRange]) {
        try repository.database.queue.read { db in
            (try Int64.fetchOne(db, sql: "SELECT value FROM forget_clock WHERE id=1")!,
             try Row.fetchAll(db, sql: "SELECT * FROM forgotten_range WHERE chosen_start<? AND chosen_end>?", arguments: [end,start]).map { try ForgottenRange(databaseRow: $0) })
        }
    }
    @discardableResult
    private func filter(folder: URL, start: Int64, end: Int64) throws -> (Int64, [ForgottenRange]) {
        let state = try forgetState(start: start, end: end)
        if !state.1.isEmpty {
            for file in try files(folder) {
                let temporary = file.appendingPathExtension("filter")
                if FileManager.default.fileExists(atPath: temporary.path) { try FileManager.default.removeItem(at: temporary) }
                try CaptureFileRewriter.removeFrames(from: file, to: temporary, ranges: state.1)
                guard Darwin.rename(temporary.path, file.path) == 0 else { throw POSIXError(.EIO) }
            }
            try CaptureFileRewriter.syncDirectory(folder)
        }
        return state
    }
    private func files(_ folder: URL) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).filter { $0.pathExtension == "opuslog" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }
    private func finish(id: Int64, uid: String, folder: URL, placementTime: Date) throws {
        let row = try imports().first { $0.id == id }!
        let audioFiles = try files(folder)
        guard !audioFiles.isEmpty else { throw OutsideImportError.empty }
        var duration: Int64 = 0
        for file in audioFiles {
            let reader = try CaptureFileReader(url: file)
            while let frame = try reader.next() { duration = max(duration, Int64(frame.arrivalUnixMilliseconds) + 20 - row.start) }
        }
        while true {
            let state = try filter(folder: folder, start: row.start, end: row.start + duration)
            for file in audioFiles {
                try Self.protect(file, modification: placementTime)
                CaptureStore.noteCreatedFile(file); try repository.register(url: file)
            }
            try Self.protect(folder, modification: placementTime)
            try checkpoint(.registered)
            let committed = try repository.database.queue.write { db -> Bool in
                guard try Int64.fetchOne(db, sql: "SELECT value FROM forget_clock WHERE id=1") == state.0 else { return false }
                let segments = try Row.fetchAll(db, sql: "SELECT id,start_time,end_time FROM segment WHERE import_id=?", arguments: [id])
                for segment in segments {
                    let sid: Int64 = segment["id"], lo = Int64((segment["start_time"] as Double) * 1000), hi = Int64((segment["end_time"] as Double) * 1000)
                    for range in state.1 where range.chosenStart < hi && range.chosenEnd > lo {
                        let a = max(lo, range.chosenStart), b = min(hi, range.chosenEnd)
                        try db.execute(sql: "INSERT INTO forgotten_range(segment_id,start_time,end_time,chosen_start,chosen_end,local_audio) VALUES(?,?,?,?,?,'removed')", arguments: [sid,max(lo,range.start),min(hi,range.end),a,b])
                        try TranscriptRepository.signalForget(in: db, segmentID: sid, start: a, end: b, insertedRange: true)
                    }
                }
                try db.execute(sql: "UPDATE outside_import SET state='ready',duration_ms=? WHERE id=? AND state='converting'", arguments: [duration,id])
                try journalImport(db, id: id)
                return true
            }
            if committed { break }
        }
        try checkpoint(.ready)
    }
    func journalImport(_ db: Database, id: Int64) throws {
        try Self.journalImport(db, id: id, at: Int64(now().timeIntervalSince1970 * 1000))
    }
    /// The import's owner action. Also written by a restore that carries a local import across
    /// (ArchiveRestoreCutover.carryImports), which has no repository.
    static func journalImport(_ db: Database, id: Int64, at: Int64) throws {
        guard let row = try Row.fetchOne(db, sql: "SELECT * FROM outside_import WHERE id=? AND state='ready'", arguments: [id]) else { return }
        let uid: String = row["uid"]
        let actionUID = "import-" + uid
        let segments = try String.fetchAll(db, sql: "SELECT uid FROM segment WHERE import_id=? ORDER BY start_time,id", arguments: [id])
        let duration: Int64? = row["duration_ms"]
        var payload: [String: Any] = ["uid":uid,"kind":row["kind"] as String,"recorded_at":row["recorded_at"] as Int64,"duration_ms":duration.map { $0 as Any } ?? NSNull(),"time_known":row["time_known"] as Int,"segment_uids":segments]
        // MCP7's stable import key carries attribution into the original atomic owner action,
        // including launch recovery; the append-only action never needs a later rewrite.
        if let key: String = row["content_hash"], key.hasPrefix("claude:"),
           let separator = key.lastIndex(of: ":"), let change = Int64(key[key.index(after:separator)...]) {
            payload["by"] = "Claude"; payload["change_id"] = change
            payload["account_id"] = String(key[key.index(key.startIndex,offsetBy:7)..<separator])
        }
        let json = String(decoding: try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]), as: UTF8.self)
        try db.execute(sql: "INSERT OR IGNORE INTO owner_action(uid,kind,at,payload,replayed_at) VALUES(?,'import',?,?,?)", arguments: [actionUID,at,json,at])
    }
    private func fail(id: Int64) throws {
        try repository.database.queue.write { db in
            try repository.deleteImportRows(id: id, in: db, journal: false)
            try db.execute(sql: "UPDATE outside_import SET state='failed',content_hash=NULL,error_code='interrupted' WHERE id=?", arguments: [id])
        }
    }
    /// Called before the launch's first registration and before Add becomes available.
    @discardableResult
    func recover() throws -> Int {
        Self.gate.lock(); defer { Self.gate.unlock() }
        guard !Self.activeRoots.contains(repository.root.path) else { return 0 }
        try directory(stagingRoot); try directory(deletingRoot); try directory(externalRoot)
        var rows = try imports()
        for folder in try FileManager.default.contentsOfDirectory(at: deletingRoot, includingPropertiesForKeys: nil) {
            let name = folder.lastPathComponent
            if let marker = name.range(of: Self.quarantineMarker) {
                // A quarantined copy a Delete moved: back to where the restore put it unless the delete committed.
                let uid = String(name[..<marker.lowerBound]), digest = String(name[marker.upperBound...])
                if rows.contains(where: { $0.uid == uid }) {
                    let parent = quarantineRoot.appendingPathComponent(digest, isDirectory: true).appendingPathComponent("external", isDirectory: true)
                    try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
                    guard Darwin.rename(folder.path, parent.appendingPathComponent(uid).path) == 0 else { throw POSIXError(.EIO) }
                } else { try FileManager.default.removeItem(at: folder) }
                continue
            }
            if rows.contains(where: { $0.uid == folder.lastPathComponent }) {
                let target = externalRoot.appendingPathComponent(folder.lastPathComponent)
                guard Darwin.rename(folder.path, target.path) == 0 else { throw POSIXError(.EIO) }
            } else { try FileManager.default.removeItem(at: folder) }
        }
        for row in rows where row.state == "converting" {
            let folder = externalRoot.appendingPathComponent(row.uid)
            if FileManager.default.fileExists(atPath: folder.path) { try finish(id: row.id, uid: row.uid, folder: folder, placementTime: now()) }
            else {
                let staging = stagingRoot.appendingPathComponent(row.uid)
                if FileManager.default.fileExists(atPath: staging.path) { try FileManager.default.removeItem(at: staging) }
                try fail(id: row.id)
            }
        }
        rows = try imports()
        for folder in try FileManager.default.contentsOfDirectory(at: stagingRoot, includingPropertiesForKeys: nil) where !rows.contains(where: { $0.uid == folder.lastPathComponent && $0.state == "converting" }) { try FileManager.default.removeItem(at: folder) }
        try repository.database.queue.write { db in
            for row in try Row.fetchAll(db, sql: "SELECT DISTINCT import_id FROM segment WHERE import_id IS NOT NULL AND NOT EXISTS(SELECT 1 FROM outside_import i WHERE i.id=segment.import_id AND i.state IN ('converting','ready'))") { try repository.deleteImportRows(id: row["import_id"], in: db, journal: false) }
            for row in rows where row.state == "ready" { try journalImport(db, id: row.id) }
        }
        return try FileManager.default.contentsOfDirectory(at: externalRoot, includingPropertiesForKeys: nil).filter { folder in !rows.contains { $0.uid == folder.lastPathComponent } }.count
    }
    /// `beforeWrite` runs after the busy check and before the write transaction opens (a test seam for a
    /// writer, such as an extraction apply, landing in that window).
    func delete(id: Int64, prepareRows: (Database) throws -> Void = { _ in }, beforeWrite: () throws -> Void = {}, afterRename: () throws -> Void = {}, afterCommit: () throws -> Void = {}) throws {
        Self.gate.lock(); defer { Self.gate.unlock() }
        try repository.rewriter.drain()
        guard let row = try imports().first(where: { $0.id == id }), row.state != "converting" else { throw OutsideImportError.busy }
        try beforeWrite()
        let source = externalRoot.appendingPathComponent(row.uid), target = deletingRoot.appendingPathComponent(row.uid)
        try repository.database.queue.write { db in
            // R137: every refusal is decided in the same write transaction as the deletes, before the folder
            // moves, so a refused Delete moves no file. Preparation removes the recap; still refuse
            // if anything remains that this delete cannot clean safely.
            if try ImportLanes.privateFileBlocksDelete(db, importID: id) { throw ImportLaneError.privateMadeFile }
            let entities = try ImportLanes.entityCandidates(db, importID: id)
            let hostedGenerations = try String.fetchAll(db, sql: """
                SELECT j.generation FROM job j WHERE j.kind='extract' AND j.target IN
                  (SELECT CAST(id AS TEXT) FROM conversation WHERE import_id=:id)
                  AND (EXISTS(SELECT 1 FROM setting WHERE key='hosted.current.' || j.generation)
                    OR EXISTS(SELECT 1 FROM setting WHERE key>='hosted.id.' AND key<'hosted.id/' AND value=j.generation))
                UNION
                SELECT j.generation FROM job j JOIN job_input i ON i.job_id=j.id
                  JOIN segment s ON s.id=i.segment_id WHERE s.import_id=:id
                  AND (EXISTS(SELECT 1 FROM setting WHERE key='hosted.current.' || j.generation)
                    OR EXISTS(SELECT 1 FROM setting WHERE key>='hosted.id.' AND key<'hosted.id/' AND value=j.generation))
                """, arguments: ["id": id])
            let stamp = Int64(Date().timeIntervalSince1970 * 1000)
            for generation in hostedGenerations { try ForgetSteps.cancelGeneration(db, generation: generation, at: stamp) }
            try prepareRows(db)
            if try ImportLanes.blocksDelete(db, importID: id) { throw ImportLaneError.derivedRowsExist }
            let version = try String.fetchOne(db, sql: "SELECT sqlite_version()")!.split(separator: ".").compactMap { Int($0) }
            guard version.lexicographicallyPrecedes([3,42,0]) == false else { throw OutsideImportError.unreadable }
            // The rename happens inside the transaction; a failure after it rolls the rows back, and launch
            // recovery puts the folder back (T33).
            try directory(deletingRoot)
            if FileManager.default.fileExists(atPath: source.path) {
                guard Darwin.rename(source.path,target.path) == 0 else { throw POSIXError(.EIO) }
                try CaptureFileRewriter.syncDirectory(externalRoot); try CaptureFileRewriter.syncDirectory(deletingRoot)
            }
            // A restore moved the old audio tree aside (ArchiveRestoreCutover), so this import's
            // original recording can sit there too. It goes with the import: the rows that name it are
            // about to be deleted, and nothing else could find it afterwards. Same rename-in-transaction
            // rule, so launch recovery puts it back if the delete never commits.
            for (digest, folder) in try quarantinedFolders(uid: row.uid) {
                guard Darwin.rename(folder.path, deletingRoot.appendingPathComponent(row.uid + Self.quarantineMarker + digest).path) == 0 else { throw POSIXError(.EIO) }
                try CaptureFileRewriter.syncDirectory(folder.deletingLastPathComponent()); try CaptureFileRewriter.syncDirectory(deletingRoot)
            }
            try afterRename()
            try db.execute(sql: "INSERT INTO transcript_fts(transcript_fts,rank) VALUES('secure-delete',1)")
            try repository.deleteImportRows(id: id, in: db, journal: true)
            try PeopleTopicsStore.removeUnsupported(db, people: entities.people, topics: entities.topics)
            try db.execute(sql: "DELETE FROM outside_import WHERE id=?", arguments: [id])
            RecapDatabase.checkpointAfterCommit(db)
        }
        try afterCommit()
        if FileManager.default.fileExists(atPath: target.path) { try FileManager.default.removeItem(at: target) }
        for folder in try FileManager.default.contentsOfDirectory(at: deletingRoot, includingPropertiesForKeys: nil)
        where folder.lastPathComponent.hasPrefix(row.uid + Self.quarantineMarker) { try FileManager.default.removeItem(at: folder) }
        try repository.rewriter.drain()
    }
    /// Separates the import UID from the restore digest in a quarantined folder moved to `deleting`.
    static let quarantineMarker = ".before-restore-"
    var quarantineRoot: URL { repository.root.appendingPathComponent(ProcessingForget.quarantineFolder, isDirectory: true) }
    /// Every `audio-before-restore/<digest>/external/<uid>` folder, by digest.
    private func quarantinedFolders(uid: String) throws -> [(String, URL)] {
        let digests: [URL]
        do { digests = try FileManager.default.contentsOfDirectory(at: quarantineRoot, includingPropertiesForKeys: nil) }
        catch where ProcessingForget.isMissing(error) { return [] }
        return digests.compactMap { digest in
            let folder = digest.appendingPathComponent("external", isDirectory: true).appendingPathComponent(uid)
            return FileManager.default.fileExists(atPath: folder.path) ? (digest.lastPathComponent, folder) : nil
        }
    }
}
