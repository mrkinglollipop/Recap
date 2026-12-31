import Foundation
import GRDB

struct TranscriptChunk: Identifiable, Equatable {
    let id: Int64
    let segmentID: Int64
    let start: Double
    let end: Double
    let text: String
    let audioPath: String
    var importID: Int64? = nil
    var providerSpeakerHints: [TimedTranscript.ProviderSpeakerHint]? = nil
    var words: [TimedTranscript.Word]? = nil
    /// Where this line starts in its chunk's words: 0 unless a conversation edge inside the chunk cut it (`TranscriptCut`).
    var firstWord = 0
}
struct TranscriptConversation: Identifiable {
    var id: Int64 { chunks[0].id }
    let chunks: [TranscriptChunk]
    var start: Double { chunks.map(\.start).min()! }
    var end: Double { chunks.map(\.end).max()! }
    static func group(_ chunks: [TranscriptChunk]) -> [Self] {
        let lanes = Dictionary(grouping: chunks, by: \.importID)
        var result: [Self] = []
        for (lane, chunks) in lanes {
            let sorted = chunks.sorted { ($0.start, $0.id) < ($1.start, $1.id) }
            if lane != nil { result.append(Self(chunks: sorted)); continue }
            var groups: [[TranscriptChunk]] = [], end = -Double.infinity
            for chunk in sorted {
                if groups.isEmpty || chunk.start - end >= 120 { groups.append([]) }
                groups[groups.count - 1].append(chunk); end = max(end, chunk.end)
            }
            result += groups.map { Self(chunks: $0) }
        }
        return result.sorted { ($0.start, $0.id) < ($1.start, $1.id) }
    }
}

/// Transcript writes, provenance and processing notifications share one transaction.
final class TranscriptRepository {
    let database: RecapDatabase
    let root: URL
    let rewriter: CaptureFileRewriter
    private let isFileOpen: (URL) -> Bool
    private let rewriteAfterCommit: Bool
    /// Tests: stands in for the capture file's frame widening of a forget range (no audio file there).
    var widenForTests: ((ForgottenRange) -> ForgottenRange)?
    private var closeObserver: NSObjectProtocol?
    enum WriteError: Error { case missingSegment, forgottenAudioChanged, higherRank, transactionRequired, staleTranscript, invalidReplacement, ownerEdited, recapInFlight }
    struct ForgetSnapshot { let revision: Int64; let ranges: [ForgottenRange] }
    private let registrationLock = NSLock()
    private var registeredPaths: Set<String> = []
    private var historicalIDs: Set<Int64> = [] // Protected by the leaf holdLock; pool reads are concurrent.
    private let isCurrentLaunchFile: (URL) -> Bool
    private var registrationLoaded = false
    private let historicalSegmentCeiling: Int64
    /// Leaf lock for the launch hold and the failed-file set. `coverage(in:)` runs inside the
    /// drain's write transaction while `register(url:)` holds `registrationLock` and then waits
    /// for the database queue, so coverage must never take `registrationLock`. Nothing is
    /// awaited under this lock: copy out, release, then query.
    private let holdLock = NSLock()
    private var holdUntilFirstListing: Bool
    /// Relative path -> start (ms) of files a listing could neither register nor record as skipped.
    private var failedFiles: [String: Int64] = [:]
    convenience init(storage: RecapStorage, isFileOpen: ((URL) -> Bool)? = nil, holdCoverageUntilFirstListing: Bool = false, waitForLeases: @escaping (Int64) throws -> Void = { _ in }) throws {
        try self.init(database: storage.database, root: storage.root, isCurrentLaunchFile: storage.isCurrentLaunchFile,
                      historicalSegmentCeiling: storage.historicalSegmentCeiling, isFileOpen: isFileOpen,
                      holdCoverageUntilFirstListing: holdCoverageUntilFirstListing, waitForLeases: waitForLeases)
    }
    init(database: RecapDatabase, root: URL, isCurrentLaunchFile: ((URL) -> Bool)? = nil, historicalSegmentCeiling: Int64? = nil, isFileOpen: ((URL) -> Bool)? = nil, rewriteAfterCommit: Bool = true, holdCoverageUntilFirstListing: Bool = false, waitForLeases: @escaping (Int64) throws -> Void = { _ in }) throws {
        holdUntilFirstListing = holdCoverageUntilFirstListing
        let creationSequence = CaptureStore.currentCreationSequence
        self.isCurrentLaunchFile = isCurrentLaunchFile ?? { CaptureStore.wasCreated($0, after: creationSequence) }
        self.historicalSegmentCeiling = try historicalSegmentCeiling ?? database.queue.read { try Int64.fetchOne($0, sql: "SELECT COALESCE(MAX(id),0) FROM segment")! }
        self.database = database; self.root = root.resolvingSymlinksInPath().standardizedFileURL
        self.isFileOpen = isFileOpen ?? CaptureStore.isOpen
        self.rewriteAfterCommit = rewriteAfterCommit
        rewriter = CaptureFileRewriter(database: database, root: root, isFileOpen: isFileOpen ?? CaptureStore.isOpen, waitForLeases: waitForLeases)
        if rewriteAfterCommit {
            closeObserver = NotificationCenter.default.addObserver(forName: CaptureStore.didCloseFile, object: nil, queue: nil) { [weak self] notification in
                guard let self, let url = notification.object as? URL, url.resolvingSymlinksInPath().standardizedFileURL.path.hasPrefix(self.root.path + "/") else { return }
                self.rewriter.schedule(url: url)
            }
        }
    }
    deinit { if let closeObserver { NotificationCenter.default.removeObserver(closeObserver) } }
    func isOpen(_ url: URL) -> Bool { isFileOpen(url) }
    /// Invoked by the coordinator actor, never during main-actor construction.
    func prepareForCatchUp() throws {
        registrationLock.lock(); defer { registrationLock.unlock() }
        guard !registrationLoaded else { return }
        let paths = try database.queue.write { db -> [String] in
            try db.execute(sql: "INSERT OR IGNORE INTO transcription_progress(segment_id) SELECT id FROM segment WHERE audio_path IS NOT NULL")
            return try String.fetchAll(db, sql: "SELECT audio_path FROM segment WHERE audio_path IS NOT NULL")
        }
        registeredPaths.formUnion(paths.map { root.appendingPathComponent($0).resolvingSymlinksInPath().standardizedFileURL.path })
        registrationLoaded = true
    }
    func isHistorical(segment: Int64) throws -> Bool {
        holdLock.lock(); defer { holdLock.unlock() }
        return segment <= historicalSegmentCeiling || historicalIDs.contains(segment)
    }
    /// There is no pre-release user data, so old absolute paths need no migration.
    static func audioURL(path: String, root: URL) -> URL { root.appendingPathComponent(path) }
    func audioURL(path: String) -> URL { Self.audioURL(path: path, root: root) }
    private func relativePath(_ url: URL) throws -> String {
        let normalized = url.resolvingSymlinksInPath().standardizedFileURL.path, prefix = root.path + "/"
        guard normalized.hasPrefix(prefix) else { throw RecapStorage.StorageError.outsideRoot }
        return String(normalized.dropFirst(prefix.count))
    }
    func isRegisteredThisProcess(_ url: URL) -> Bool {
        registrationLock.lock(); defer { registrationLock.unlock() }
        return registeredPaths.contains(url.resolvingSymlinksInPath().standardizedFileURL.path)
    }
    func ignoreHistoricalFile(_ url: URL) {
        registrationLock.lock(); defer { registrationLock.unlock() }
        registeredPaths.insert(url.resolvingSymlinksInPath().standardizedFileURL.path)
    }
    func register(url: URL) throws {
        let normalized = url.resolvingSymlinksInPath().standardizedFileURL.path
        registrationLock.lock()
        let alreadyRegistered = registeredPaths.contains(normalized)
        registrationLock.unlock()
        guard !alreadyRegistered else { return }
        let path = try relativePath(url)
        let components = path.split(separator: "/")
        let external = components.first == "audio" && components.dropFirst().first == "external"
        let uid = external && components.count == 4 ? String(components[2]) : nil
        let custody = CustodyRecordingIdentity(path: path)
        if external {
            guard let uid, try database.queue.read({ try Bool.fetchOne($0, sql: "SELECT EXISTS(SELECT 1 FROM outside_import WHERE uid=? AND state IN ('converting','ready'))", arguments: [uid])! }) else { return }
        }
        // AUDKEEP1: a recording that left this iPhone keeps its path in `audio_offload`; a file found there is that
        // recording coming back (`AudioKeeping.restore`), never a new one.
        let exists = try database.queue.read {
            try Int64.fetchOne($0, sql: "SELECT id FROM segment WHERE audio_path=?", arguments: [path]) != nil
                || Bool.fetchOne($0, sql: "SELECT EXISTS(SELECT 1 FROM audio_offload WHERE audio_path=?)", arguments: [path]) == true
        }
        if !exists {
            let reader = try CaptureFileReader(url: url, tolerateTruncatedFinalRecord: !external)
            var end = reader.startUnixMilliseconds
            if external { while let frame = try reader.next() { end = max(end,frame.arrivalUnixMilliseconds + 20) } }
            let historical = !isCurrentLaunchFile(url)
            var historicalID: Int64?
            let inserted = try database.queue.write { db -> Bool in
                if let uid {
                    try db.execute(sql: "INSERT OR IGNORE INTO segment(start_time,end_time,audio_path,import_id) SELECT ?,?,?,id FROM outside_import WHERE uid=? AND state IN ('converting','ready')", arguments: [Double(reader.startUnixMilliseconds)/1000,Double(end)/1000,path,uid])
                } else if let custody {
                    // A held or duplicate receipt should not be retried as an unreadable file.
                    guard try registerCustody(db, identity: custody, path: path, url: url, start: reader.startUnixMilliseconds) else { return true }
                } else {
                    try db.execute(sql: "INSERT OR IGNORE INTO segment(start_time,audio_path) VALUES(?,?)",
                                   arguments: [Double(reader.startUnixMilliseconds)/1000,path])
                }
                guard let id = try Int64.fetchOne(db, sql: "SELECT id FROM segment WHERE audio_path=?", arguments: [path]) else { return false }
                try db.execute(sql: "INSERT OR IGNORE INTO transcription_progress(segment_id) VALUES(?)", arguments: [id])
                if historical { historicalID = id }
                return true
            }
            // Never acquire holdLock while the database writer is held. coverage(in:) is called
            // by that writer and snapshots hold state before doing SQL, so the inverse order can
            // otherwise deadlock a concurrent registration.
            if let historicalID {
                holdLock.lock(); historicalIDs.insert(historicalID); holdLock.unlock()
            }
            guard inserted else { return }
        }
        registrationLock.lock()
        registeredPaths.insert(normalized)
        registrationLock.unlock()
    }

    /// Publish the path and the rearmed redactions in the same transaction. A file held for
    /// ambiguous identity stays on disk as a receipt, but has no new row for a consumer to read.
    private func registerCustody(_ db: Database, identity: CustodyRecordingIdentity, path: String, url: URL, start: UInt64) throws -> Bool {
        guard start == identity.startMilliseconds else { return false }
        let canonical = try Row.fetchOne(db, sql: "SELECT id,audio_path,import_id,kind,start_time FROM segment WHERE uid=?", arguments: [identity.uid])
        let legacy = try Row.fetchOne(db, sql: """
            SELECT id,start_time FROM segment
            WHERE uid=? AND audio_path IS NULL AND import_id IS NULL AND kind='audio'
            """, arguments: [identity.legacyUID])
        let id: Int64
        if let canonical {
            if (canonical["audio_path"] as String?) == path { return true }
            guard legacy == nil, (canonical["audio_path"] as String?) == nil,
                  (canonical["import_id"] as Int64?) == nil, (canonical["kind"] as String) == "audio",
                  ((canonical["start_time"] as Double) * 1_000).rounded() == Double(start) else { return false }
            id = canonical["id"]
        } else if let legacy {
            guard identity.matchesLegacyRow(uid: identity.legacyUID, start: legacy["start_time"]) else { return false }
            let candidates = try CustodyRecordingIdentity.receipts(in: url.deletingLastPathComponent()).map(\.identity)
            guard candidates.filter({ $0.legacyKey == identity.legacyKey || $0.uid == identity.uid }).count == 1 else { return false }
            id = legacy["id"]
            guard try identity.repair(db, id: id) else { return false }
        } else {
            guard try !CustodyRecordingIdentity.pathlessForgottenUIDs(db).contains(where: identity.couldOverlapLegacy) else { return false }
            let journal = try CustodyRecordingIdentity.pendingForgets(db)
            if journal[identity.uid] == nil {
                if journal.keys.contains(where: { $0 != identity.legacyUID && identity.couldOverlapLegacy($0) }) { return false }
                if let ranges = journal[identity.legacyUID] {
                    let candidates = try CustodyRecordingIdentity.receipts(in: url.deletingLastPathComponent())
                    guard candidates.filter({ $0.identity.legacyKey == identity.legacyKey }).count == 1,
                          try CustodyRecordingIdentity.hasForgottenFrame(in: url, ranges: ranges) else { return false }
                }
            }
            try db.execute(sql: "INSERT OR IGNORE INTO segment(start_time,audio_path,uid) VALUES(?,?,?)",
                           arguments: [Double(start) / 1_000, path, identity.uid])
            guard db.changesCount == 1 else { return false }
            let inserted = db.lastInsertedRowID
            let needsRewrite = try identity.protectRegisteredSegment(db, id: inserted, journal: journal)
            scheduleCustodyRewrite(db, id: inserted, needed: needsRewrite)
            return true
        }
        // Archives discard incomplete cursors; don't draft a partial transcript twice.
        guard try Bool.fetchOne(db, sql: """
            SELECT EXISTS(SELECT 1 FROM transcript_chunk WHERE segment_id=?)
               AND NOT EXISTS(SELECT 1 FROM transcription_progress WHERE segment_id=?)
            """, arguments: [id, id]) == false else { return false }
        try db.execute(sql: """
            UPDATE forgotten_range SET local_audio='pending',rewrite_expected_size=NULL,rewrite_old_frames=NULL,rewrite_old_bytes=NULL
            WHERE segment_id=?
            """, arguments: [id])
        let needsRewrite = db.changesCount > 0
        try db.execute(sql: "UPDATE segment SET audio_path=?,local_state='local' WHERE id=? AND audio_path IS NULL", arguments: [path, id])
        let journal = try CustodyRecordingIdentity.pendingForgets(db, matching: identity)
        let addedRanges = try identity.protectRegisteredSegment(db, id: id, journal: journal)
        scheduleCustodyRewrite(db, id: id, needed: addedRanges || needsRewrite)
        return true
    }

    private func scheduleCustodyRewrite(_ db: Database, id: Int64, needed: Bool) {
        if needed && rewriteAfterCommit {
            db.afterNextTransaction(onCommit: { [rewriter] _ in rewriter.schedule(segmentID: id) })
        }
    }
    func recordSkip(url: URL, reason: String) throws {
        let path = try relativePath(url)
        try database.queue.write { db in
            try db.execute(sql: "INSERT OR IGNORE INTO transcription_skip_file(audio_path) VALUES(?)", arguments: [path])
            if db.changesCount > 0 {
                try db.execute(sql: "INSERT INTO connection_event(time,kind,detail,app_state) VALUES(?,'transcription_skip',?,'active')", arguments: [Date().timeIntervalSince1970, path + ": " + reason])
            }
        }
    }
    /// CTX1: a better transcript stops the draft, except a chosen-engine draft still being written
    /// (it records `wants_rank`), which must keep going until its file seals. Cloud stage 1: a segment the
    /// Recap server owns (`server_processing`, contract 7.2) is not drafted here until the phone takes it back.
    static let pendingSegmentsSQL = "SELECT s.id,s.audio_path,p.frame_count AS progress,p.consumed_file_size FROM transcription_progress p INDEXED BY transcription_pending JOIN segment s ON s.id=p.segment_id WHERE p.sealed=0 AND s.audio_path IS NOT NULL AND (s.import_id IS NULL OR EXISTS(SELECT 1 FROM outside_import i WHERE i.id=s.import_id AND i.state='ready' AND i.local_only=0)) AND NOT EXISTS (SELECT 1 FROM transcript_run r JOIN stt_engine e ON e.id=r.engine_id WHERE r.segment_id=s.id AND r.state='current' AND e.rank>10 AND (r.finished_at IS NOT NULL OR r.wants_rank IS NULL)) AND \(ServerProcessingSchema.notServerOwned("s.id")) ORDER BY s.start_time,s.id"
    static func chunksSQL(searching: Bool) -> String {
        "SELECT t.id,t.segment_id,t.start_time,t.end_time,t.text,t.provider_speaker_hints,s.audio_path,s.import_id FROM transcript_chunk t INDEXED BY transcript_chunk_start JOIN segment s ON s.id=t.segment_id WHERE t.start_time >= ? AND t.start_time < ? AND t.end_time > ?" +
        (searching ? " AND EXISTS (SELECT 1 FROM transcript_fts WHERE rowid=t.id AND transcript_fts MATCH ?)" : "") + " ORDER BY t.start_time,t.id"
    }
    func segments() throws -> [(Int64, URL, Int, UInt64?)] {
        try database.queue.read { db in
            try Row.fetchAll(db, sql: Self.pendingSegmentsSQL)
                .map { ($0["id"], audioURL(path: $0["audio_path"]), $0["progress"], $0["consumed_file_size"]) }
        }
    }
    /// True when `segments()` would return something: exactly what catch-up would pick up.
    func hasPendingAudio() throws -> Bool {
        try database.queue.read { db in
            try Bool.fetchOne(db, sql: "SELECT EXISTS(\(Self.pendingSegmentsSQL) LIMIT 1)")!
        }
    }
    /// True when catch-up still has a first pass to do on a file that is no longer being written
    /// (skipped for a pending forget rewrite, failed, or closed mid-pass). The file the pendant is
    /// still recording does not count: it stays pending until it closes.
    func hasPendingClosedAudio() throws -> Bool {
        try segments().contains { !isFileOpen($0.1) }
    }
    func forgetSnapshot(segmentID: Int64) throws -> ForgetSnapshot {
        try database.queue.read { db in
            let rows = try Row.fetchAll(db, sql: "SELECT id,start_time,end_time,chosen_start,chosen_end FROM forgotten_range WHERE segment_id=? ORDER BY id", arguments: [segmentID])
            return ForgetSnapshot(revision: try Self.forgetRevision(in: db, segmentID: segmentID),
                                  ranges: try rows.map { try ForgottenRange(databaseRow: $0) })
        }
    }
    func hasPendingRewrite(segmentID: Int64) throws -> Bool {
        try database.queue.read { db in
            try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM forgotten_range WHERE segment_id=? AND local_audio IN ('pending','swapping'))", arguments: [segmentID])!
        }
    }
    /// Caller owns the transaction (including an outer journal/owner-action transaction).
    /// Staged restores disable after-commit actions until their first launch after cutover.
    func forget(segmentID: Int64, start: Int64, end: Int64, in db: Database,
                sourceSHA256: String? = nil, validateHull: ((ForgottenRange) throws -> Void)? = nil) throws {
        guard db.isInsideTransaction else { throw WriteError.transactionRequired }
        guard end > start else { throw TranscriptionError.invalidResult }
        let path = try String.fetchOne(db, sql: "SELECT audio_path FROM segment WHERE id=?", arguments: [segmentID])
        let hasLocal = path.map { FileManager.default.fileExists(atPath: audioURL(path: $0).path) } ?? false
        let chosen = ForgottenRange(start: start,end: end)
        // Owner deletion and the frame-granular privacy envelope share this transaction.
        // The rewriter repeats this at close to include frames appended after an open-file forget.
        let widened: ForgottenRange
        if sourceSHA256 != nil && !hasLocal { throw ForgetError.unreadableRecording }
        if (validateHull != nil || sourceSHA256 != nil), let path, widenForTests == nil {
            guard let checked = try? CaptureFileRewriter.widenedRanges(
                from: audioURL(path: path), ranges: [chosen], requireComplete: true, sourceSHA256: sourceSHA256
            ).first else { throw ForgetError.unreadableRecording }
            widened = checked
        } else {
            widened = widenForTests?(chosen) ?? path.flatMap { try? CaptureFileRewriter.widenedRanges(from: audioURL(path: $0),ranges: [chosen]).first } ?? chosen
        }
        try validateHull?(widened)
        try db.execute(sql: "DELETE FROM transcript_chunk WHERE segment_id=? AND start_time<? AND end_time>?", arguments: [segmentID, Double(widened.end)/1000, Double(widened.start)/1000])
        try db.execute(sql: "INSERT INTO forgotten_range(segment_id,start_time,end_time,chosen_start,chosen_end,local_audio) VALUES(?,?,?,?,?,?)", arguments: [segmentID,widened.start,widened.end,start,end,hasLocal ? "pending" : "none"])
        if let sourceSHA256 {
            try db.execute(sql: "UPDATE forgotten_range SET connector_source_sha256=? WHERE id=?",
                           arguments: [sourceSHA256, db.lastInsertedRowID])
        }
        try Self.signalForget(in: db, segmentID: segmentID, start: widened.start, end: widened.end, insertedRange: true)
        if rewriteAfterCommit {
            db.afterNextTransaction(onCommit: { [rewriter] _ in rewriter.schedule(segmentID: segmentID) })
        }
    }
    /// Pending local audio holds coverage; unavailable audio cannot block healthy siblings.
    func coverage() throws -> Int64? {
        try database.queue.read { try coverage(in: $0) }
    }
    /// `coverage()` read on a connection the caller already holds, such as the conversation
    /// builder's drain transaction (R3), so a closure never runs on a value older than that
    /// transaction's own view. The open-file part is read at call time as well.
    func coverage(in db: Database) throws -> Int64? {
        // Files of earlier launches are unknown until the launch's first listing has run: pending
        // audio of unknown time (0) closes nothing. Copy the state out, then query.
        let (held, failed) = holdState()
        if held { return 0 }
        // A recording Server only holds for the owner (a failed server job, a file this iPhone cannot upload) waits for a
        // mode change and cannot pin every later conversation, like unavailable audio below (hunt 3 STT-8).
        let rows = try Row.fetchAll(db, sql: "SELECT s.start_time,s.audio_path,p.consumed_through_ms,p.consumed_file_size,p.draft_failures FROM transcription_progress p JOIN segment s ON s.id=p.segment_id WHERE p.sealed=0 AND s.import_id IS NULL AND s.audio_path IS NOT NULL AND NOT EXISTS (SELECT 1 FROM server_processing sp WHERE sp.segment_id=s.id AND \(ServerProcessingEngine.heldCondition))")
        var earliest: Int64?
        for row in rows {
            let path: String = row["audio_path"]
            let url = audioURL(path: path)
            // Only a failed draft with a missing source is explicitly unavailable. Untouched
            // pending work still holds. Keep its cursor so a returning file resumes normally.
            if (row["draft_failures"] as Int) > 0, !isFileOpen(url),
               !FileManager.default.fileExists(atPath: url.path) { continue }
            if isFileOpen(url) {
                let size = try audioURL(path: path).resourceValues(forKeys: [.fileSizeKey]).fileSize.map(UInt64.init)
                let consumed: UInt64? = row["consumed_file_size"]
                if size == consumed { continue }
            }
            let consumed: Int64? = row["consumed_through_ms"]
            let start: Double = row["start_time"]
            let time = consumed ?? Int64((start * 1000).rounded())
            earliest = min(earliest ?? time, time)
        }
        // Capture files without a segment row: the ones this process created (open or closed but
        // not yet registered) and the ones a listing failed on. Each counts from its name's start.
        let prefix = root.path + "/", external = prefix + "audio/external/"
        var candidates: [String: (url: URL, start: Int64, failed: Bool)] = [:]
        for url in CaptureStore.filesCreated(after: 0, under: root) where url.path.hasPrefix(prefix) && !url.path.hasPrefix(external) {
            let path = String(url.path.dropFirst(prefix.count))
            if let start = Self.nameStart(url) { candidates[path] = (url, start, false) }
        }
        for (path, start) in failed where candidates[path] == nil && !(prefix + path).hasPrefix(external) {
            candidates[path] = (URL(fileURLWithPath: prefix + path), start, true)
        }
        for (path, candidate) in candidates {
            // Cheapest first; the first yes skips the file.
            if try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM segment WHERE audio_path=?)", arguments: [path])! { continue }
            if try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM transcription_skip_file WHERE audio_path=?)", arguments: [path])! { continue }
            guard let size = (try? candidate.url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize else { continue }
            // Not open and shorter than a header: no audio, and registration never takes it.
            // "Open" is the global state, as for the open-file case before this step existed.
            if size < 19, !CaptureStore.isOpen(candidate.url) { continue }
            earliest = min(earliest ?? candidate.start, candidate.start)
        }
        // Failed-file bookkeeping is deliberately not mutated here: callers commonly own a
        // database write transaction, while registration owns its leaf lock before entering the
        // database. Keeping a now-settled entry is harmless (the SQL checks above ignore it) and
        // avoids taking the leaf lock in the opposite order.
        return earliest
    }
    /// The start in a capture file name (`<unix ms>-<uuid>.opuslog`), nil when it does not parse.
    private static func nameStart(_ url: URL) -> Int64? { Int64(url.lastPathComponent.split(separator: "-", maxSplits: 1).first ?? "") }
    private func holdState() -> (held: Bool, failed: [String: Int64]) {
        holdLock.lock(); defer { holdLock.unlock() }
        return (holdUntilFirstListing, failedFiles)
    }
    private func dropFailed(_ paths: [String]) {
        holdLock.lock(); defer { holdLock.unlock() }
        for path in paths { failedFiles[path] = nil }
    }
    /// The launch's first full directory listing has finished, even when some files failed.
    func firstListingFinished() {
        holdLock.lock(); defer { holdLock.unlock() }
        holdUntilFirstListing = false
    }
    /// A file the listing could neither register nor record as skipped keeps holding coverage
    /// from its name's start until it gets a segment row or a skip record (no timeout).
    func noteRegistrationFailed(url: URL) {
        guard let path = try? relativePath(url), !path.hasPrefix("audio/external/"), let start = Self.nameStart(url) else { return }
        holdLock.lock(); defer { holdLock.unlock() }
        failedFiles[path] = start
    }
    /// Shared forget generation for stale transcript writes, Ask forget_mark and archive cache keys.
    /// MAX(forgotten_range.id) + segment.forget_mutations includes inserts and in-place hull changes.
    /// Read it in the same transaction as the data it protects.
    static func forgetRevision(in db: Database, segmentID: Int64) throws -> Int64 {
        guard let revision = try Int64.fetchOne(db, sql: "SELECT COALESCE((SELECT MAX(id) FROM forgotten_range WHERE segment_id=s.id),0)+forget_mutations FROM segment s WHERE id=?", arguments: [segmentID]) else { throw WriteError.missingSegment }
        return revision
    }
    static func signalForget(in db: Database, segmentID: Int64, start: Int64, end: Int64, insertedRange: Bool = false) throws {
        guard db.isInsideTransaction else { throw WriteError.transactionRequired }
        try db.execute(sql: "UPDATE outside_import SET content_hash=NULL WHERE id=(SELECT import_id FROM segment WHERE id=?)", arguments: [segmentID])
        try db.execute(sql: "UPDATE segment SET forget_mutations=forget_mutations+1 WHERE id=?", arguments: [segmentID])
        // R107: one tick per range insert and per mutation bump, in their transaction.
        try db.execute(sql: "UPDATE forget_clock SET value=value+? WHERE id=1", arguments: [insertedRange ? 2 : 1])
        let now = Int64((Date().timeIntervalSince1970 * 1000).rounded())
        try db.execute(sql: "INSERT INTO transcript_change(segment_id,kind,start_time,end_time,created_at) VALUES(?,'replaced',?,?,?)", arguments: [segmentID,start,end,now])
    }
    private func checkForget(_ db: Database, segment: Int64, expected: Int64) throws {
        let actual = try Self.forgetRevision(in: db, segmentID: segment)
        guard actual == expected else { throw WriteError.forgottenAudioChanged }
    }
    /// `wanted` (CTX1) is the rank of the engine chosen for this draft. With it, a draft still being
    /// written may mix engines: the run records the weakest engine that wrote it. Only a fallback
    /// keeps an outstanding higher target; successful batches from a deliberate engine switch are
    /// already finished. A run sealed or swapped in is never lowered.
    private func currentRun(_ db: Database, segment: Int64, provenance: STTProvenance, wanted: Int? = nil, now: Int64) throws -> (Int64, Int64) {
        try db.execute(sql: "INSERT OR IGNORE INTO stt_engine(engine,model,quantization,version,rank) VALUES(?,?,?,?,?)", arguments: [provenance.engine,provenance.model,provenance.quantization,provenance.version,provenance.rank])
        let engine = try Int64.fetchOne(db, sql: "SELECT id FROM stt_engine WHERE engine=? AND model=? AND quantization=? AND version=?", arguments: [provenance.engine,provenance.model,provenance.quantization,provenance.version])!
        if let row = try Row.fetchOne(db, sql: "SELECT r.id,e.rank,r.finished_at,r.wants_rank FROM transcript_run r JOIN stt_engine e ON e.id=r.engine_id WHERE r.segment_id=? AND r.state='current'", arguments: [segment]) {
            let id: Int64 = row["id"]
            let oldRank: Int = row["rank"], oldWanted: Int? = row["wants_rank"]
            if (row["rank"] as Int) > provenance.rank {
                guard wanted != nil, (row["finished_at"] as Int64?) == nil else { throw WriteError.higherRank }
                try db.execute(sql: "UPDATE transcript_run SET engine_id=? WHERE id=?", arguments: [engine, id])
            }
            if let wanted {
                // A deliberate switch is not a fallback. If every batch used its chosen engine,
                // the mixed run is finished even though its aggregate engine is the weakest one.
                // Preserve an outstanding fallback (including an older build's Apple draft).
                let hadFallback = oldWanted.map { $0 > oldRank } ?? (oldRank <= STTProvenance.apple.rank)
                let wants = hadFallback || wanted > provenance.rank
                    ? max(oldWanted ?? oldRank, wanted) : min(oldRank, provenance.rank)
                try db.execute(sql: "UPDATE transcript_run SET wants_rank=? WHERE id=?", arguments: [wants, id])
            }
            // A resumed v1 run keeps its historical group identity. Each new chunk
            // records the actual engine version, rather than claiming it is unrecorded.
            return (id, engine)
        }
        try db.execute(sql: "INSERT INTO transcript_run(segment_id,engine_id,state,started_at,wants_rank) VALUES(?,?,'current',?,?)", arguments: [segment,engine,now,wanted])
        return (db.lastInsertedRowID,engine)
    }
    func sealIfHistorical(segment: Int64) throws {
        // Compatibility entry point: file openness, never launch membership, decides sealing.
        let size = try database.queue.read { try UInt64.fetchOne($0, sql: "SELECT consumed_file_size FROM transcription_progress WHERE segment_id=?", arguments: [segment]) }
        if let size { try finish(segment: segment, consumedFileSize: size, expectedForgetID: forgetSnapshot(segmentID: segment).revision) }
    }
    private func finish(_ db: Database, segment: Int64, consumedFileSize: UInt64, now: Int64, run: Int64) throws {
        let path = try String.fetchOne(db, sql: "SELECT audio_path FROM segment WHERE id=?", arguments: [segment])
        let sealed: Bool
        if let path {
            let url = audioURL(path: path)
            let size = UInt64(try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
            sealed = !isFileOpen(url) && size == consumedFileSize
        } else { sealed = false }
        try db.execute(sql: "INSERT INTO transcription_progress(segment_id,frame_count,consumed_file_size,sealed) VALUES(?,0,?,?) ON CONFLICT(segment_id) DO UPDATE SET consumed_file_size=excluded.consumed_file_size,sealed=excluded.sealed", arguments: [segment,consumedFileSize,sealed])
        if sealed { try db.execute(sql: "UPDATE transcript_run SET finished_at=? WHERE id=?", arguments: [now,run]) }
    }
    func progress(segment: Int64) throws -> (frames: Int, bytes: UInt64?) {
        try database.queue.read { db in
            let row = try Row.fetchOne(db, sql: "SELECT frame_count,consumed_file_size FROM transcription_progress WHERE segment_id=?", arguments: [segment])!
            return (row["frame_count"],row["consumed_file_size"])
        }
    }
    /// The wall time drafts have reached in this segment (`consumed_through_ms`), nil before the first commit.
    func consumedThrough(segment: Int64) throws -> Int64? {
        try database.queue.read { db in
            try Int64.fetchOne(db, sql: "SELECT consumed_through_ms FROM transcription_progress WHERE segment_id=?", arguments: [segment])
        }
    }
    func finish(segment: Int64, consumedFileSize: UInt64, expectedForgetID: Int64 = 0) throws {
        try database.queue.write { db in
            try checkForget(db, segment: segment, expected: expectedForgetID)
            let now = Int64((Date().timeIntervalSince1970 * 1000).rounded())
            let run: Int64
            if let existing = try Int64.fetchOne(db, sql: "SELECT id FROM transcript_run WHERE segment_id=? AND state='current'", arguments: [segment]) { run = existing }
            else { run = try currentRun(db, segment: segment, provenance: .apple, now: now).0 }
            try finish(db, segment: segment, consumedFileSize: consumedFileSize, now: now, run: run)
        }
    }
    func recordDraftFailure(segment: Int64) throws {
        try database.queue.write { db in try db.execute(sql: "UPDATE transcription_progress SET draft_failures=draft_failures+1 WHERE segment_id=?", arguments: [segment]) }
    }
    /// Chunks, provenance, outbox and consumed cursor are atomic, including silence.
    func commit(segment: Int64, frameCount: Int, results: [TimedTranscript], consumedThrough: Int64? = nil,
                expectedForgetID: Int64 = 0, provenance: STTProvenance = .apple, wanted: Int? = nil,
                batchStart: Int64? = nil, finishingFileSize: UInt64? = nil, skipReason: String? = nil) throws {
        try database.queue.write { db in
            try commit(db, segment: segment, frameCount: frameCount, results: results, consumedThrough: consumedThrough,
                       expectedForgetID: expectedForgetID, provenance: provenance, wanted: wanted, batchStart: batchStart,
                       finishingFileSize: finishingFileSize, skipReason: skipReason)
        }
    }
    struct DraftCommit {
        let frameCount: Int
        let results: [TimedTranscript]
        let consumedThrough: Int64
        let provenance: STTProvenance
        let wanted: Int?
        let batchStart: Int64
        var checkedNoSpeech: String? = nil
        /// LCL2: why a Cloud batch was written on this iPhone (OfflineCloudRetry).
        var cloudFallback: CloudFallbackCause? = nil
    }
    /// Rule splits retain the original batch's atomic cursor, including packet-loss concealment.
    func commitDraft(_ batches: [DraftCommit], segment: Int64, expectedForgetID: Int64,
                     finishingFileSize: UInt64?, skipReason: String?) throws {
        try database.queue.write { db in
            for (index, batch) in batches.enumerated() {
                let last = index == batches.count - 1
                if let reason = batch.checkedNoSpeech {
                    try Self.recordNoSpeech(db, segment: segment, start: batch.batchStart, end: batch.consumedThrough, reason: reason)
                }
                try commit(db, segment: segment, frameCount: batch.frameCount, results: batch.results,
                           consumedThrough: batch.consumedThrough, expectedForgetID: expectedForgetID,
                           provenance: batch.provenance, wanted: batch.wanted, batchStart: batch.batchStart,
                           finishingFileSize: last ? finishingFileSize : nil, skipReason: last ? skipReason : nil,
                           cloudFallback: batch.cloudFallback)
            }
        }
    }
    /// Cloud stage 1 (contract 3.5): the draft commit and its seal in the caller's transaction, so a Recap server
    /// result lands text and voice turns together. The same statements as a draft batch that seals its closed file:
    /// chunks, provenance, cursor, the segment's end and the `added` change, then `sealed=1` and the run finished. The
    /// file was closed before upload, so the seal does not depend on the file still being here (it may be archived).
    func commitSealed(_ db: Database, segment: Int64, frameCount: Int, results: [TimedTranscript], consumedThrough: Int64,
                      batchStart: Int64, provenance: STTProvenance, consumedFileSize: UInt64?, expectedForgetID: Int64) throws {
        guard db.isInsideTransaction else { throw WriteError.transactionRequired }
        try commit(db, segment: segment, frameCount: frameCount, results: results, consumedThrough: consumedThrough,
                   expectedForgetID: expectedForgetID, provenance: provenance, batchStart: batchStart)
        let now = Int64((Date().timeIntervalSince1970 * 1000).rounded())
        try db.execute(sql: "UPDATE transcription_progress SET consumed_file_size=?,sealed=1 WHERE segment_id=?", arguments: [consumedFileSize, segment])
        try db.execute(sql: "UPDATE transcript_run SET finished_at=? WHERE segment_id=? AND state='current'", arguments: [now, segment])
    }
    static func recordNoSpeech(_ db: Database, segment: Int64, start: Int64, end: Int64, reason: String) throws {
        try db.execute(sql: "INSERT INTO connection_event(time,kind,detail,app_state) VALUES(?,'transcription_no_speech',?,'active')",
                       arguments: [Date().timeIntervalSince1970, "segment=\(segment) start_ms=\(start) end_ms=\(end) checked=no_speech reason=\(reason)"])
    }
    private func commit(_ db: Database, segment: Int64, frameCount: Int, results: [TimedTranscript], consumedThrough: Int64? = nil,
                expectedForgetID: Int64 = 0, provenance: STTProvenance = .apple, wanted: Int? = nil,
                batchStart: Int64? = nil, finishingFileSize: UInt64? = nil, skipReason: String? = nil,
                cloudFallback: CloudFallbackCause? = nil) throws {
        try checkForget(db, segment: segment, expected: expectedForgetID)
        let now = Int64((Date().timeIntervalSince1970 * 1000).rounded())
        let (run,engine) = try currentRun(db, segment: segment, provenance: provenance, wanted: wanted, now: now)
        try OfflineCloudRetry.record(db, segment: segment, cause: cloudFallback, now: now)
        for result in results {
            try db.execute(sql: "INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine,run_id,engine_id,created_at,provider_speaker_hints,words) VALUES(?,?,?,?,?,?,?,?,?,?)", arguments: [segment,Double(result.startUnixMilliseconds)/1000,Double(result.endUnixMilliseconds)/1000,result.text,result.engine,run,engine,Double(now)/1000,try result.providerSpeakerHints.map { String(decoding: try JSONEncoder().encode($0), as: UTF8.self) },try TranscriptWordCodec.encode(result.words, chunkStart: result.startUnixMilliseconds)])
        }
        let through = consumedThrough ?? results.map { Int64(clamping: $0.endUnixMilliseconds) }.max()
        try db.execute(sql: "INSERT INTO transcription_progress(segment_id,frame_count,consumed_through_ms) VALUES(?,?,?) ON CONFLICT(segment_id) DO UPDATE SET frame_count=excluded.frame_count,consumed_file_size=NULL,consumed_through_ms=COALESCE(MAX(consumed_through_ms,excluded.consumed_through_ms),consumed_through_ms,excluded.consumed_through_ms)", arguments: [segment,frameCount,through])
        if let through { try db.execute(sql: "UPDATE segment SET end_time=MAX(COALESCE(end_time,0),?) WHERE id=?", arguments: [Double(through)/1000,segment]) }
        if let skipReason, let path = try String.fetchOne(db, sql: "SELECT audio_path FROM segment WHERE id=?", arguments: [segment]) {
            try db.execute(sql: "INSERT OR IGNORE INTO transcription_skip_file(audio_path) VALUES(?)", arguments: [path])
            if db.changesCount > 0 {
                try db.execute(sql: "INSERT INTO connection_event(time,kind,detail,app_state) VALUES(?,'transcription_skip',?,'active')", arguments: [Double(now)/1000,path + ": " + skipReason])
            }
        }
        if let finishingFileSize { try finish(db, segment: segment, consumedFileSize: finishingFileSize, now: now, run: run) }
        if let start = batchStart ?? results.map({ Int64(clamping: $0.startUnixMilliseconds) }).min(), !results.isEmpty, let through {
            try db.execute(sql: "INSERT INTO transcript_change(segment_id,kind,start_time,end_time,created_at) VALUES(?,'added',?,?,?)", arguments: [segment,start,through,now])
        }
    }
    /// Stable, wall-clock citation. Disposable chunk IDs never cross this boundary.
    struct Anchor: Equatable {
        let segmentID: Int64
        let start: Int64
        let end: Int64
        let quote: String
    }
    struct ReplacementSnapshot {
        let segmentID: Int64
        let buildingRunID: Int64
        let engineID: Int64
        let currentRunID: Int64?
        let frameCount: Int
        let forgotten: ForgetSnapshot
        let chunks: [TranscriptChunk]
        let start: Int64
        let end: Int64?
    }
    enum ReplacementError: Error { case rejectedPiece, missingPiece, invalidPiece, engineFailure, emptyReplacement }
    /// UPG1: a replacement that heard a whole segment yet returned no words is refused when the draft
    /// had at least this many, so a provider returning empty text for everything cannot wipe transcripts.
    static let emptyReplacementDraftWords = 20
    /// Call after obtaining the audio read hold and before opening its reader.
    /// Eligibility, retry timing and pending rewrites belong to the S6 caller.
    func beginReplacement(segment: Int64, provenance: STTProvenance, now: Int64 = Int64((Date().timeIntervalSince1970 * 1000).rounded())) throws -> ReplacementSnapshot {
        try database.queue.write { db in
            guard let row = try Row.fetchOne(db,sql: "SELECT s.start_time,s.end_time,p.frame_count FROM segment s JOIN transcription_progress p ON p.segment_id=s.id WHERE s.id=?",arguments: [segment]) else { throw WriteError.invalidReplacement }
            let old = try Int64.fetchOne(db,sql: "SELECT id FROM transcript_run WHERE segment_id=? AND state='current'",arguments: [segment])
            let rank = try Int.fetchOne(db,sql: "SELECT e.rank FROM transcript_run r JOIN stt_engine e ON e.id=r.engine_id WHERE r.segment_id=? AND r.state='current'",arguments: [segment]) ?? 0
            guard rank <= provenance.rank else { throw WriteError.higherRank }
            try db.execute(sql: "INSERT OR IGNORE INTO stt_engine(engine,model,quantization,version,rank) VALUES(?,?,?,?,?)",arguments: [provenance.engine,provenance.model,provenance.quantization,provenance.version,provenance.rank])
            let engine = try Int64.fetchOne(db,sql: "SELECT id FROM stt_engine WHERE engine=? AND model=? AND quantization=? AND version=?",arguments: [provenance.engine,provenance.model,provenance.quantization,provenance.version])!
            try db.execute(sql: "INSERT INTO transcript_run(segment_id,engine_id,state,started_at) VALUES(?,?,'building',?)",arguments: [segment,engine,now])
            let building = db.lastInsertedRowID
            let ranges = try Row.fetchAll(db,sql: "SELECT id,start_time,end_time,chosen_start,chosen_end FROM forgotten_range WHERE segment_id=? ORDER BY id",arguments: [segment])
            let chunks = try Row.fetchAll(db,sql: "SELECT t.*,s.audio_path,s.import_id FROM transcript_chunk t JOIN segment s ON s.id=t.segment_id WHERE t.segment_id=? ORDER BY t.start_time,t.id",arguments: [segment]).map(Self.chunk)
            let end: Double? = row["end_time"]
            let start: Double = row["start_time"]
            return ReplacementSnapshot(segmentID: segment,buildingRunID: building,engineID: engine,currentRunID: old,
                frameCount: row["frame_count"],forgotten: ForgetSnapshot(revision: try Self.forgetRevision(in: db,segmentID: segment),ranges: try ranges.map { try ForgottenRange(databaseRow: $0) }),
                chunks: chunks,start: Int64((start * 1000).rounded()),end: end.map { Int64(($0 * 1000).rounded()) })
        }
    }
    private static func hints(_ row: Row) -> [TimedTranscript.ProviderSpeakerHint]? {
        guard let json: String = row["provider_speaker_hints"] else { return nil }
        return try? JSONDecoder().decode([TimedTranscript.ProviderSpeakerHint].self, from: Data(json.utf8))
    }
    private static func words(_ row: Row) -> [TimedTranscript.Word]? {
        let start: Double = row["start_time"]
        return TranscriptWordCodec.decode(row["words"], chunkStart: UInt64((start * 1000).rounded()))
    }
    private static func chunk(_ row: Row) -> TranscriptChunk {
        TranscriptChunk(id: row["id"],segmentID: row["segment_id"],start: row["start_time"],end: row["end_time"],text: row["text"],audioPath: row["audio_path"] ?? "", importID: row["import_id"], providerSpeakerHints: Self.hints(row), words: Self.words(row))
    }
    static func wordsChanged(_ old: String, _ new: String) -> Bool {
        func words(_ text: String) -> [Substring] {
            let stripped = text.lowercased().unicodeScalars.filter { !CharacterSet.punctuationCharacters.contains($0) }
            return String(String.UnicodeScalarView(stripped)).split(whereSeparator: { $0.isWhitespace })
        }
        return words(old) != words(new)
    }
    /// No awaits inside this write transaction. A guard refusal discards only the
    /// building run; the caller re-reads audio and begins a fresh replacement.
    /// UPG1: `covered` is the wall-clock span the new engine actually heard. A draft line inside it
    /// with no new line is the engine judging that audio empty (silence, noise, a draft hallucination),
    /// not a dropped piece, so it no longer refuses the whole segment. Lines outside it still do.
    /// `failureDetail` is a short, key-free reason stored with an engine failure.
    func swapReplacement(_ snapshot: ReplacementSnapshot, accepted: [TimedTranscript], rejected: [Range<UInt64>],
                         frameCount: Int, consumedFileSize: UInt64, consumedThrough: Int64,
                         computeSeconds: Double? = nil, engineFailed: Bool = false, skipReason: String? = nil,
                         covered: Range<Int64>? = nil, failureDetail: String? = nil, wantedRank: Int? = nil,
                         offlineRetry: Bool = false,
                         now: Int64 = Int64((Date().timeIntervalSince1970 * 1000).rounded())) throws {
        let ordered = accepted.sorted { $0.startUnixMilliseconds < $1.startUnixMilliseconds }
        let changed = Self.wordsChanged(snapshot.chunks.map(\.text).joined(separator: " "),ordered.map(\.text).joined(separator: " "))
        let refusal: Error? = try database.queue.write { db -> Error? in
            let segment = snapshot.segmentID
            // Forget wins over rejection bookkeeping: stale private audio never
            // counts as a failed engine attempt, even if its pieces were rejected.
            let revision = try Self.forgetRevision(in: db,segmentID: segment)
            let current = try Int64.fetchOne(db,sql: "SELECT id FROM transcript_run WHERE segment_id=? AND state='current'",arguments: [segment])
            let frames = try Int.fetchOne(db,sql: "SELECT frame_count FROM transcription_progress WHERE segment_id=?",arguments: [segment])
            let path = try String.fetchOne(db,sql: "SELECT audio_path FROM segment WHERE id=?",arguments: [segment])
            let open = path.map { isFileOpen(audioURL(path: $0)) } ?? false
            let building = try Bool.fetchOne(db,sql: "SELECT EXISTS(SELECT 1 FROM transcript_run WHERE id=? AND segment_id=? AND engine_id=? AND state='building')",arguments: [snapshot.buildingRunID,segment,snapshot.engineID])!
            if revision != snapshot.forgotten.revision || current != snapshot.currentRunID || frames != snapshot.frameCount || !building || open {
                try db.execute(sql: "DELETE FROM transcript_run WHERE id=? AND state='building'",arguments: [snapshot.buildingRunID])
                return revision != snapshot.forgotten.revision ? WriteError.forgottenAudioChanged : WriteError.staleTranscript
            }
            // A first-transcript swap may seal only the exact closed snapshot.
            // Skipped tails count as consumed only when the caller supplies their
            // reason below and passes the full snapshot size, never the prefix offset.
            let unsealed = try Bool.fetchOne(db,sql: "SELECT sealed=0 FROM transcription_progress WHERE segment_id=?",arguments: [segment]) ?? true
            if unsealed {
                let actualSize = try path.map { path -> UInt64 in
                    let attributes = try FileManager.default.attributesOfItem(atPath: audioURL(path: path).path)
                    guard let size = attributes[.size] as? NSNumber else { throw TranscriptionError.invalidAudio }
                    return size.uint64Value
                }
                guard actualSize == consumedFileSize else {
                    try db.execute(sql: "DELETE FROM transcript_run WHERE id=? AND state='building'",arguments: [snapshot.buildingRunID])
                    return WriteError.staleTranscript
                }
            }
            let overlapping = zip(ordered,ordered.dropFirst()).contains { $0.endUnixMilliseconds > $1.startUnixMilliseconds }
            let invalid = overlapping || frameCount < snapshot.frameCount || consumedThrough < snapshot.start || ordered.contains { piece in
                piece.endUnixMilliseconds <= piece.startUnixMilliseconds || !piece.isFinal || piece.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                piece.startUnixMilliseconds < UInt64(max(0,snapshot.start)) || piece.endUnixMilliseconds > UInt64(max(0,consumedThrough)) ||
                snapshot.forgotten.ranges.contains { $0.overlaps(start: piece.startUnixMilliseconds,end: piece.endUnixMilliseconds) }
            }
            let draft = snapshot.chunks.filter { chunk in
                guard !chunk.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
                let start = UInt64(max(0,(chunk.start * 1000).rounded())), end = UInt64(max(0,(chunk.end * 1000).rounded()))
                return !snapshot.forgotten.ranges.contains(where: { $0.overlaps(start: start,end: end) })
            }
            let missing = draft.contains { chunk in
                let start = UInt64(max(0,(chunk.start * 1000).rounded())), end = UInt64(max(0,(chunk.end * 1000).rounded()))
                if let covered, Int64(start) < covered.upperBound, Int64(end) > covered.lowerBound { return false }
                return !ordered.contains { $0.startUnixMilliseconds < end && $0.endUnixMilliseconds > start }
            }
            let draftWords = draft.reduce(0) { $0 + $1.text.split(whereSeparator: { $0.isWhitespace }).count }
            let empty = covered != nil && ordered.isEmpty && rejected.isEmpty && draftWords >= Self.emptyReplacementDraftWords
            let engineCode = failureDetail.map { "engine_error: " + $0 } ?? "engine_error"
            let failure: (String,ReplacementError)? = engineFailed ? (engineCode,.engineFailure) : !rejected.isEmpty ? ("rejected_piece",.rejectedPiece) : invalid ? ("invalid_piece",.invalidPiece) : missing ? ("missing_piece",.missingPiece) : empty ? ("empty_replacement",.emptyReplacement) : nil
            if let (code,error) = failure {
                try db.execute(sql: "UPDATE transcript_run SET state='failed',finished_at=?,pieces=?,rejected_pieces=?,error=? WHERE id=?",arguments: [now,ordered.count + rejected.count,rejected.count,code,snapshot.buildingRunID])
                return error
            }
            // Owner corrections hold across every pass, including edits already present in the snapshot.
            // Keep FXC's in-flight text comparison as well. Rows retain their ids so Undo still works;
            // automatic pieces overlapping an owner's line are omitted, while untouched lines refresh.
            let before = Dictionary(snapshot.chunks.map { ($0.id, $0.text) }, uniquingKeysWith: { first, _ in first })
            let corrected = try Row.fetchAll(db,sql: "SELECT id,start_time,end_time,text,owner_edited FROM transcript_chunk WHERE segment_id=?",arguments: [segment]).compactMap { row -> (id: Int64, start: UInt64, end: UInt64)? in
                let id: Int64 = row["id"]
                let editedDuringPass = before[id].map { $0 != (row["text"] as String) } ?? false
                guard (row["owner_edited"] as Bool) || editedDuringPass else { return nil }
                let start: Double = row["start_time"], end: Double = row["end_time"]
                return (id, UInt64(max(0,(start * 1000).rounded())), UInt64(max(0,(end * 1000).rounded())))
            }
            // LCL2: an automatic send of offline audio never replaces a transcript the owner edited,
            // even during the pass, and never lands while a recap of this audio is asked for and not
            // written (the builder would then buy it again). The paid result keeps its checkpoint.
            if offlineRetry {
                let held: WriteError?
                if !corrected.isEmpty { held = .ownerEdited }
                else if try OfflineCloudRetry.recapDeferral(db, segment: segment) != nil { held = .recapInFlight }
                else { held = nil }
                if let held {
                    try db.execute(sql: "DELETE FROM transcript_run WHERE id=? AND state='building'",arguments: [snapshot.buildingRunID])
                    return held
                }
            }
            try db.execute(sql: "UPDATE transcript_run SET state='superseded' WHERE id=?",arguments: [snapshot.currentRunID])
            try db.execute(sql: "UPDATE transcript_run SET state='current',finished_at=?,pieces=?,rejected_pieces=0,audio_seconds=?,compute_seconds=?,wants_rank=? WHERE id=?",arguments: [now,ordered.count,Double(consumedThrough-snapshot.start)/1000,computeSeconds,wantedRank,snapshot.buildingRunID])
            // Hunt 3 STT-2: a piece that overlaps an owner's line is cut around it by its word timings, so the speech
            // beside that line is replaced, not dropped. A piece with no usable timings is left out, and the earlier
            // lines under it stay instead: every earlier automatic line used to go, taking that speech with it.
            let touchesCorrected = { (start: UInt64, end: UInt64) -> Bool in corrected.contains { start < max($0.end, $0.start + 1) && end > $0.start } }
            var inserts: [TimedTranscript] = [], keptUnder: [(start: UInt64, end: UInt64)] = []
            for piece in ordered where !piece.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                guard touchesCorrected(piece.startUnixMilliseconds, piece.endUnixMilliseconds) else { inserts.append(piece); continue }
                if let parts = Self.parts(of: piece, outside: touchesCorrected) { inserts += parts }
                else { keptUnder.append((piece.startUnixMilliseconds, piece.endUnixMilliseconds)) }
            }
            var kept = corrected.map(\.id)
            if !keptUnder.isEmpty {
                // An earlier line kept under an uncut piece can reach past it; a new piece over that line's other part
                // gives way to it too, so no stretch is written twice. Repeat until nothing more gives way.
                let earlier = try Row.fetchAll(db, sql: "SELECT id,start_time,end_time FROM transcript_chunk WHERE segment_id=?", arguments: [segment]).map { row -> (id: Int64, start: UInt64, end: UInt64) in
                    let start: Double = row["start_time"], end: Double = row["end_time"]
                    return (row["id"], UInt64(max(0, (start * 1000).rounded())), UInt64(max(0, (end * 1000).rounded())))
                }
                func overlaps(_ a: (start: UInt64, end: UInt64), _ b: (start: UInt64, end: UInt64)) -> Bool {
                    a.start < max(b.end, b.start + 1) && max(a.end, a.start + 1) > b.start
                }
                while true {
                    let keptRows = earlier.filter { row in !corrected.contains { $0.id == row.id } && keptUnder.contains { overlaps((row.start, row.end), $0) } }
                    let spans = keptRows.map { (start: $0.start, end: $0.end) }
                    let yielding = inserts.filter { piece in spans.contains { overlaps((piece.startUnixMilliseconds, piece.endUnixMilliseconds), $0) } }
                    guard !yielding.isEmpty else { kept += keptRows.map(\.id).filter { !kept.contains($0) }; break }
                    keptUnder += yielding.map { (start: $0.startUnixMilliseconds, end: $0.endUnixMilliseconds) }
                    inserts.removeAll { piece in spans.contains { overlaps((piece.startUnixMilliseconds, piece.endUnixMilliseconds), $0) } }
                }
            }
            try db.execute(sql: "DELETE FROM transcript_chunk WHERE segment_id=? AND id NOT IN (SELECT value FROM json_each(?))",arguments: [segment,String(decoding: try JSONEncoder().encode(kept), as: UTF8.self)])
            for id in kept { try db.execute(sql: "UPDATE transcript_chunk SET run_id=? WHERE id=?",arguments: [snapshot.buildingRunID,id]) }
            for piece in inserts {
                try db.execute(sql: "INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine,run_id,engine_id,created_at,provider_speaker_hints,words) VALUES(?,?,?,?,?,?,?,?,?,?)",arguments: [segment,Double(piece.startUnixMilliseconds)/1000,Double(piece.endUnixMilliseconds)/1000,piece.text,piece.engine,snapshot.buildingRunID,snapshot.engineID,Double(now)/1000,try piece.providerSpeakerHints.map { String(decoding: try JSONEncoder().encode($0), as: UTF8.self) },try TranscriptWordCodec.encode(piece.words, chunkStart: piece.startUnixMilliseconds)])
            }
            if let skipReason, let path {
                try db.execute(sql: "INSERT OR IGNORE INTO transcription_skip_file(audio_path) VALUES(?)",arguments: [path])
                if db.changesCount > 0 {
                    try db.execute(sql: "INSERT INTO connection_event(time,kind,detail,app_state) VALUES(?,'transcription_skip',?,'active')",arguments: [Double(now)/1000,path + ": " + skipReason])
                }
            }
            // Partial Apple runs are first-transcript work too: sealing depends on
            // the progress flag, not whether a current run happens to exist.
            try db.execute(sql: "UPDATE transcription_progress SET frame_count=?,consumed_file_size=?,consumed_through_ms=?,sealed=1 WHERE segment_id=? AND sealed=0",arguments: [frameCount,consumedFileSize,consumedThrough,segment])
            try db.execute(sql: "UPDATE segment SET end_time=MAX(COALESCE(end_time,0),?) WHERE id=?",arguments: [Double(consumedThrough)/1000,segment])
            try db.execute(sql: "INSERT INTO transcript_change(segment_id,kind,start_time,end_time,words_changed,created_at) VALUES(?,?,?,?,?,?)",arguments: [segment,snapshot.currentRunID == nil ? "added" : "replaced",snapshot.start,max(snapshot.end ?? consumedThrough,consumedThrough),changed,now])
            if offlineRetry { try OfflineCloudRetry.replaced(db, segment: segment, now: now) }
            return nil
        }
        if let refusal { throw refusal }
    }
    /// Hunt 3 STT-2: the runs of a piece's words that `touches` (an owner's corrected lines) leaves alone, each as its
    /// own piece with its own text, times and words. Nil when the words cannot place the cut: none, not matching
    /// the text, out of order or outside the piece. An empty list when every word touches.
    static func parts(of piece: TimedTranscript, outside touches: (UInt64, UInt64) -> Bool) -> [TimedTranscript]? {
        guard let words = piece.words, !words.isEmpty,
              zip(words, words.dropFirst()).allSatisfy({ $0.0.startUnixMilliseconds <= $0.1.startUnixMilliseconds }),
              words.allSatisfy({ $0.startUnixMilliseconds >= piece.startUnixMilliseconds && $0.endUnixMilliseconds <= piece.endUnixMilliseconds
                  && $0.startUnixMilliseconds <= $0.endUnixMilliseconds }),
              let ranges = SpeakerStore.textRanges(for: words, in: piece.text) else { return nil }
        var parts: [TimedTranscript] = [], run: Range<Int>?
        func close(_ range: Range<Int>) {
            let text = TranscriptCut.text(piece.text, ranges: ranges, words: range)
            guard !text.isEmpty else { return }
            let start = words[range.lowerBound].startUnixMilliseconds, end = max(start, words[range.upperBound - 1].endUnixMilliseconds)
            parts.append(TimedTranscript(startUnixMilliseconds: start, endUnixMilliseconds: end, text: text, engine: piece.engine, isFinal: piece.isFinal,
                                         words: Array(words[range]),
                                         providerSpeakerHints: piece.providerSpeakerHints?.filter { $0.startUnixMilliseconds < max(end, start + 1) && $0.endUnixMilliseconds > start }))
        }
        for (index, word) in words.enumerated() {
            if touches(word.startUnixMilliseconds, max(word.endUnixMilliseconds, word.startUnixMilliseconds + 1)) {
                if let current = run { close(current) }
                run = nil
            } else if let current = run, index > 0,
                      touches(words[index - 1].endUnixMilliseconds, max(word.startUnixMilliseconds, words[index - 1].endUnixMilliseconds + 1)) {
                // An owner's line sits in the pause between two words: cut there too, so no part spans that line.
                close(current)
                run = index..<(index + 1)
            } else {
                run = (run?.lowerBound ?? index)..<(index + 1)
            }
        }
        if let current = run { close(current) }
        return parts
    }
    /// CTX1: owner-facing names of the engines that wrote these lines, most lines first.
    static func engineLabels(chunkIDs: [Int64], database: RecapDatabase) throws -> [String] {
        guard !chunkIDs.isEmpty else { return [] }
        let json = String(decoding: try JSONEncoder().encode(chunkIDs), as: UTF8.self)
        let rows = try database.queue.read { db in
            try Row.fetchAll(db, sql: """
                SELECT e.engine,e.model,count(*) AS lines FROM transcript_chunk t JOIN stt_engine e ON e.id=t.engine_id
                WHERE t.id IN (SELECT value FROM json_each(?)) GROUP BY e.engine,e.model ORDER BY lines DESC
                """, arguments: [json])
        }
        var seen: Set<String> = []
        return rows.map { row -> String in
            let engine: String = row["engine"], model: String = row["model"]
            switch engine {
            case "openrouter-stt": return "Cloud · " + TranscriberRoute.modelName(model)
            case "parakeet": return "Parakeet on this iPhone"
            case "apple-speech": return "Apple on this iPhone"
            default: return TranscriptionUpgradeFailure.engineLabel(engine: engine, model: model)
            }
        }.filter { seen.insert($0).inserted }
    }
    /// Recording segments represented by lines made on this iPhone. Replacement is atomic per
    /// segment, so the explicit Cloud improvement sends each affected recording segment in full;
    /// it never purchases another pass for a wholly Cloud-written segment.
    static func onDeviceSegmentIDs(chunkIDs: [Int64], database: RecapDatabase) throws -> Set<Int64> {
        guard !chunkIDs.isEmpty else { return [] }
        let json = String(decoding: try JSONEncoder().encode(chunkIDs), as: UTF8.self)
        return try database.queue.read { db in
            Set(try Int64.fetchAll(db, sql: """
                SELECT DISTINCT t.segment_id FROM transcript_chunk t JOIN stt_engine e ON e.id=t.engine_id
                WHERE t.id IN (SELECT value FROM json_each(?)) AND e.engine IN ('apple-speech','parakeet')
                """, arguments: [json]))
        }
    }
    func cancelReplacement(_ snapshot: ReplacementSnapshot) throws {
        try database.queue.write { try $0.execute(sql: "DELETE FROM transcript_run WHERE id=? AND state='building'",arguments: [snapshot.buildingRunID]) }
    }
    func resolve(_ anchor: Anchor) throws -> [TranscriptChunk] {
        try database.queue.read { db in
            try Row.fetchAll(db,sql: "SELECT t.*,s.audio_path,s.import_id FROM transcript_chunk t JOIN segment s ON s.id=t.segment_id WHERE t.segment_id=? AND t.start_time<? AND t.end_time>? ORDER BY t.start_time,t.id",arguments: [anchor.segmentID,Double(anchor.end)/1000,Double(anchor.start)/1000]).map(Self.chunk)
        }
    }
    func searchAnchors(_ query: String) throws -> [Anchor] {
        let terms = query.split(whereSeparator: { $0.isWhitespace }).map { "\"" + $0.replacingOccurrences(of: "\"",with: "\"\"") + "\"" }
        guard !terms.isEmpty else { return [] }
        return try database.queue.read { db in
            try Row.fetchAll(db,sql: "SELECT t.segment_id,t.start_time,t.end_time,t.text FROM transcript_chunk t JOIN transcript_fts ON transcript_fts.rowid=t.id WHERE transcript_fts MATCH ? ORDER BY t.start_time,t.id",arguments: [terms.joined(separator: " AND ")]).map {
                let start: Double = $0["start_time"], end: Double = $0["end_time"]
                return Anchor(segmentID: $0["segment_id"],start: Int64((start * 1000).rounded()),end: Int64((end * 1000).rounded()),quote: $0["text"])
            }
        }
    }
    /// Read-only Home snapshot. Pending and speechless audio belongs only in overall progress.
    /// Quiet Today: what a folded recap keeps in view, in item order, as Siri reads it: its key details and, since
    /// prompt 47 lets a recap with a commitment fold (QN1), its open commitments (the owner's or owed to them).
    /// Never dropped items or duplicates.
    static func keyDetails(_ db: Database, conversationID: Int64) throws -> [QuietConversations.Detail] {
        let layout = RecapLayout.decode(try String.fetchOne(db, sql: "SELECT layout FROM summary WHERE scope='conversation' AND scope_key=?",
                                                            arguments: [String(conversationID)]))
        let keys = Set((layout?.notes ?? [:]).filter { $0.value.key == true }.map(\.key))
        return try Row.fetchAll(db, sql: """
            SELECT uid,text,owner_state,kind FROM item WHERE conversation_id=? AND dup_of IS NULL AND owner_state!='dropped'
              AND (kind!='promise' OR (direction IN ('i_owe','owed_to_me') AND follow_up_status!='done'))
            ORDER BY id
            """, arguments: [conversationID]).compactMap { row -> QuietConversations.Detail? in
            guard let uid = row["uid"] as String?, keys.contains(uid) || (row["kind"] as String) == "promise" else { return nil }
            let text: String = row["text"]
            return .init(uid: uid, text: (row["owner_state"] as String) == "edited" ? text : SummaryNames.clean(text))
        }
    }
    func recapConversations() throws -> [RecapConversation] { try recapSnapshot().conversations }
    func recapSnapshot() throws -> (conversations: [RecapConversation], warning: String?) {
        let snapshot = try database.queue.read { db in
            let chunks = try Row.fetchAll(db, sql: "SELECT t.id,t.segment_id,t.start_time,t.end_time,t.text,t.provider_speaker_hints,s.audio_path,s.import_id FROM transcript_chunk t JOIN segment s ON s.id=t.segment_id WHERE s.import_id IS NULL OR EXISTS(SELECT 1 FROM outside_import i WHERE i.id=s.import_id AND i.state='ready') ORDER BY t.start_time,t.id").map {
                TranscriptChunk(id: $0["id"], segmentID: $0["segment_id"], start: $0["start_time"], end: $0["end_time"], text: $0["text"], audioPath: $0["audio_path"] ?? "", importID: $0["import_id"], providerSpeakerHints: Self.hints($0))
            }
            let segments = try Row.fetchAll(db, sql: "SELECT s.end_time,s.audio_path FROM segment s WHERE s.audio_path IS NOT NULL AND s.import_id IS NULL AND NOT EXISTS (SELECT 1 FROM transcript_chunk t WHERE t.segment_id=s.id)").map { row in
                (row["end_time"] as Double?, row["audio_path"] as String)
            }
            // The receipt needs an activity label even when no subject was supplied. Let the recap
            // name those recordings, including old receipts, without changing the activity or summary.
            let imports = try Row.fetchAll(db, sql: """
                SELECT i.*, COALESCE(
                  (SELECT json_extract(s.body,'$.title') FROM conversation c JOIN summary s
                   ON s.scope='conversation' AND s.scope_key=CAST(c.id AS TEXT)
                   WHERE c.import_id=i.id AND c.state!='merged' AND (s.title_owner_edited=1 OR EXISTS(
                     SELECT 1 FROM claude_feed_application a WHERE a.kind='update_recap' AND a.state='applied'
                     AND a.undone=0 AND json_extract(a.undo_json,'$.conversationID')=c.id
                     AND json_extract(a.undo_json,'$.recapTitleChanged')=1)) LIMIT 1),
                  (SELECT title FROM claude_feed_application a WHERE a.import_id=i.id
                   AND NOT (a.kind='import_audio' AND a.title=? AND a.import_title_supplied=0) LIMIT 1),
                  (SELECT json_extract(s.body,'$.title') FROM conversation c JOIN summary s
                   ON s.scope='conversation' AND s.scope_key=CAST(c.id AS TEXT)
                   WHERE c.import_id=i.id AND c.state!='merged' LIMIT 1)) AS claude_title,
                  (SELECT json_extract(s.body,'$.gist') FROM conversation c JOIN summary s
                   ON s.scope='conversation' AND s.scope_key=CAST(c.id AS TEXT)
                   WHERE c.import_id=i.id AND c.state!='merged' LIMIT 1) AS summary_gist,
                  EXISTS(SELECT 1 FROM claude_feed_application a WHERE a.import_id=i.id) AS from_claude,
                  NOT EXISTS(SELECT 1 FROM segment s LEFT JOIN transcription_progress p ON p.segment_id=s.id
                             WHERE s.import_id=i.id AND COALESCE(p.sealed,0)=0) AS sealed
                FROM outside_import i WHERE i.state='ready'
                """, arguments: [ClaudeFeedStore.audioActivityTitle]).map {
                RecapImportLane(id: $0["id"], uid: $0["uid"], start: $0["recorded_at"], duration: $0["duration_ms"] ?? 0, allSealed: $0["sealed"], timeKnown: ($0["time_known"] as Int) != 0, fromClaude:$0["from_claude"], claudeTitle:$0["claude_title"], summaryGist: ($0["summary_gist"] as String?).map(RecapEmphasis.plain), isText: ($0["kind"] as String) == "text", estimated: ($0["timing"] as String?) == "estimated")
            }
            let rows = try Row.fetchAll(db, sql: """
                SELECT c.id,c.start_time,c.end_time,c.state,c.ambient,c.hidden_reason,\(PlaceStore.displayNameSQL) AS place_name, \(ConversationBookmarks.effectiveSQL) AS bookmarked,
                  (c.bookmark_override IS NULL AND \(ConversationBookmarks.pendantSQL)) AS marked_on_pendant,s.body AS summary_body,
                  (s.body IS NULL
                   AND EXISTS(SELECT 1 FROM job j WHERE j.kind='extract' AND j.target=CAST(c.id AS TEXT) AND j.desired=1
                              AND j.state IN ('held','queued','sending','batched','received'))
                   AND EXISTS(SELECT 1 FROM conversation_adjustment a WHERE a.kind!='ambient' AND a.origin='manual'
                              AND a.end_time>=c.start_time AND a.start_time<=c.end_time)) AS updating,
                  (s.body IS NOT NULL AND \(try ProcessingStore.rewritingSQL("c.id", in: db))) AS rewriting,
                  CASE WHEN json_valid(s.layout) THEN \(RecapSignal.quietSQL(conversation: "c", layout: "s.layout")) ELSE 0 END AS quiet_signal,
                  c.owner_signal
                FROM conversation c LEFT JOIN place p ON p.id=c.place_id LEFT JOIN summary s
                  ON s.scope='conversation' AND s.scope_key=CAST(c.id AS TEXT)
                WHERE c.state!='merged' AND c.import_id IS NULL
                ORDER BY c.start_time,c.id
                """)
            let pendant = chunks.filter { $0.importID == nil }
            var next = 0
            var claimed = Set<Int64>()
            let aim = UpgradeAim.current
            let failures = try TranscriptionUpgradeFailure.latest(db)
            let ranges: [(id: Int64, start: Int64, end: Int64)] = rows.map { ($0["id"], $0["start_time"], $0["end_time"]) }
            let unfinished = try TranscriptionUpgradeQueue.unfinished(db, conversations: ranges, aim: aim)
            // TDY1: which open rows settle together, so Today folds only parts of the same talk.
            var chainOf: [Int64: Int64] = [:]
            for chain in try ConversationRules.openChains(db) { for id in chain.ids { chainOf[id] = chain.ids[0] } }
            let ownerSplits = try ConversationRules.ownerSplits(db)
            var previousEnd = Int64.min
            // A chunk an owner's Separate cut gives each side its own words (TranscriptCut), read
            // only for such a chunk: the snapshot holds no words otherwise.
            let stored: (Int64) throws -> (words: [TimedTranscript.Word]?, ownerEdited: Bool)? = { id in
                guard let row = try Row.fetchOne(db, sql: "SELECT start_time,words,owner_edited FROM transcript_chunk WHERE id=?", arguments: [id]) else { return nil }
                let edited: Bool = row["owner_edited"]
                return (words: Self.words(row), ownerEdited: edited)
            }
            let owned = try TranscriptCut.ownedCuts(db)
            // VF1: only recent rows can show the glyph, so older rows cost no voice query.
            let voiceStore = SpeakerStore(database: database)
            let stamp = Int64((Date().timeIntervalSince1970 * 1000).rounded())
            let cards = try rows.enumerated().map { (index, row) -> RecapConversation in
                let id: Int64 = row["id"], start: Int64 = row["start_time"], end: Int64 = row["end_time"]
                // The same span the processing reader uses (`ConversationTranscript.pendantEndExclusive`).
                let following: Int64? = index + 1 < rows.count ? (rows[index + 1]["start_time"] as Int64) : nil
                let endExclusive = following.map { $0 > start && $0 <= end ? $0 : end + 1 } ?? end + 1
                // Builder spans are non-overlapping, in integer milliseconds. A single pass keeps
                // long histories linear; imports never enter this span match.
                while next < pendant.count && Int64((pendant[next].start * 1000).rounded()) < start { next += 1 }
                let first = next
                while next < pendant.count && Int64((pendant[next].start * 1000).rounded()) < endExclusive { next += 1 }
                var earlier = first
                while earlier > 0 && Int64((pendant[earlier - 1].start * 1000).rounded()) > start - TranscriptCut.lookback { earlier -= 1 }
                let lines = try pendant[earlier..<next].compactMap { try TranscriptCut.line($0, start: start, end: endExclusive, cuts: owned[$0.id] ?? [], stored: stored) }
                claimed.formUnion(lines.map(\.id))
                let body: [String: Any]
                if let json: String = row["summary_body"],
                   let decoded = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] {
                    body = decoded
                } else { body = [:] }
                var card = RecapConversation(id: lines.first.map { $0.firstWord == 0 ? "text-\($0.id)" : "text-\($0.id).\($0.firstWord)" } ?? "conversation-\(id)",
                    startMilliseconds: start, endMilliseconds: end, lines: lines,
                    conversationID: id, aiTitle: body["title"] as? String, aiGist: (body["gist"] as? String).map(RecapEmphasis.plain), placeName: row["place_name"],
                    isAmbient: (row["ambient"] as Int) == 1, bookmarked: row["bookmarked"], markedOnPendant: row["marked_on_pendant"], isUpdating: (row["updating"] as Int? ?? 0) == 1, hiddenReason: row["hidden_reason"])
                card.canSeparate = try TranscriptCut.canSeparate(db, lines: lines)
                card.isRewriting = (row["rewriting"] as Int? ?? 0) == 1
                card.quietSignal = (row["quiet_signal"] as Int? ?? 0) == 1
                card.ownerSignal = row["owner_signal"]
                if card.quietSignal || card.ownerSignal == ConversationImportance.noise { card.quietDetails = try Self.keyDetails(db, conversationID: id) }
                card.isOpen = (row["state"] as String) == "open"
                // When a first recap fails for good, its row shows that failure just like the recap page does.
                // Only rows with no recap pay for the read.
                if !card.isOpen, !card.isAmbient, (row["summary_body"] as String?) == nil {
                    var written = ProcessingStore.RecapDetail()
                    try ProcessingStore.writer(db, conversation: id, into: &written)
                    card.recapFailed = written.failure != nil
                    card.waitingOnRecapServer = written.waitingOnRecapServer
                }
                if !card.isOpen { card.voices = try VoiceFill.status(db, speakers: voiceStore, conversationID: id, end: end, now: stamp) }
                card.ongoingChain = chainOf[id]
                card.ownerSplitBefore = ConversationRules.ownerSplit(ownerSplits, after: previousEnd, atOrBefore: start)
                previousEnd = end
                card.draftSpans = (unfinished[id] ?? []).map {
                    RecapDraftSpan(segmentID: $0.segmentID, startMilliseconds: $0.start, endMilliseconds: $0.end,
                                   stopped: $0.retry.stopped, failureDetails: failures[$0.segmentID] ?? [])
                }
                return card
            }
            let importBookmarks = try Row.fetchAll(db, sql: "SELECT c.id,c.import_id,COALESCE(c.bookmark_override,0) AS bookmarked,\(PlaceStore.displayNameSQL) AS place_name FROM conversation c LEFT JOIN place p ON p.id=c.place_id WHERE c.import_id IS NOT NULL AND c.state!='merged'")
            let unwrittenImports = Set(imports.filter { $0.summaryGist == nil }.map(\.id))
            var importServerStatus: [Int64: ProcessingStore.RecapDetail] = [:]
            for row in importBookmarks {
                let importID: Int64 = row["import_id"]
                guard unwrittenImports.contains(importID), importServerStatus[importID] == nil else { continue }
                var status = ProcessingStore.RecapDetail()
                try ProcessingStore.writer(db, conversation: row["id"], into: &status)
                if status.waitingOnRecapServer || status.failure != nil { importServerStatus[importID] = status }
            }
            return (chunks.filter { !claimed.contains($0.id) }, segments, imports, cards, importBookmarks, importServerStatus)
        }
        // Keep the existing unreadable-audio warning without constructing placeholder cards.
        // Pending audio and its clocks are counted independently by TranscriptionProgressReader.
        var unreadable = 0
        for (storedEnd, path) in snapshot.1 where storedEnd == nil {
            do {
                let reader = try CaptureFileReader(url: audioURL(path: path), tolerateTruncatedFinalRecord: true)
                while try reader.next() != nil { }
            } catch { unreadable += 1 }
        }
        let fallback = ConversationGrouping.group(chunks: snapshot.0, imports: snapshot.2).map { card in
            var card = card
            // TDY1: pendant lines the builder has not drained yet belong to a talk that has not settled.
            if card.importID == nil { card.isOpen = true }
            if let importID = card.importID, let row = snapshot.4.first(where: { ($0["import_id"] as Int64) == importID }) {
                card.conversationID = row["id"]; card.bookmarked = row["bookmarked"]; card.placeName = row["place_name"]
                card.waitingOnRecapServer = snapshot.5[importID]?.waitingOnRecapServer == true
                card.recapFailed = snapshot.5[importID]?.failure != nil
            }
            return card
        }
        return ((snapshot.3 + fallback).filter { !$0.lines.isEmpty }.sorted { ($0.startMilliseconds, $0.id) < ($1.startMilliseconds, $1.id) },
                unreadable == 0 ? nil : "Some captured audio could not be read (\(unreadable) segments). Available transcripts are shown.")
    }
    func chunks(day: Date, query: String = "", calendar: Calendar = .current) throws -> [TranscriptChunk] {
        let start = calendar.startOfDay(for: day).timeIntervalSince1970
        let end = calendar.date(byAdding: .day, value: 1, to: Date(timeIntervalSince1970: start))!.timeIntervalSince1970
        let words = query.split(whereSeparator: { $0.isWhitespace }).map { "\"" + $0.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }
        return try database.queue.read { db in
            var args: StatementArguments = [start - 600, end, start]
            if !words.isEmpty { args += [words.joined(separator: " AND ")] }
            return try Row.fetchAll(db, sql: Self.chunksSQL(searching: !words.isEmpty), arguments: args).map {
                TranscriptChunk(id: $0["id"], segmentID: $0["segment_id"], start: $0["start_time"], end: $0["end_time"], text: $0["text"], audioPath: $0["audio_path"] ?? "", importID: $0["import_id"], providerSpeakerHints: Self.hints($0))
            }
        }
    }
    /// Caller owns the coordinator exclusion, two drains and folder rename.
    func deleteImportRows(id: Int64, in db: Database, journal: Bool) throws {
        guard db.isInsideTransaction else { throw WriteError.transactionRequired }
        // IM3: the import's conversation goes first, or refuses while derived rows exist. Only a
        // `ready` import has one, so the `journal: false` callers (fail, recover) reach a no-op.
        // DEL-4: the Claude, Ask and owner edits of the import's card are read first and blanked once it is gone.
        let cards = try Int64.fetchAll(db, sql: "SELECT id FROM conversation WHERE import_id=?", arguments: [id])
        let edits = try ForgetSteps.ForgottenEdits.read(db, conversations: Set(cards), deletedLines: [], goneOnly: true)
        try ImportLanes.removeConversation(db, importID: id, at: Int64(Date().timeIntervalSince1970 * 1000))
        try ForgetSteps.blankEdits(db, edits)
        let segments = try Row.fetchAll(db, sql: "SELECT id,uid,start_time,end_time,audio_path FROM segment WHERE import_id=?", arguments: [id])
        try ForgetSteps.blankJournal(db, anchors: segments.map {
            .init(segmentUID: $0["uid"], start: Int64.min, end: Int64.max)
        }, names: [], titles: [], madeItems: [])
        if journal {
            let spans: [[String: Any]] = segments.map { ["segment_uid":$0["uid"] as String, "start_time":Int64(($0["start_time"] as Double)*1000), "end_time":Int64(($0["end_time"] as Double)*1000), "chosen_start":Int64(($0["start_time"] as Double)*1000), "chosen_end":Int64(($0["end_time"] as Double)*1000)] }
            let payload = String(decoding: try JSONSerialization.data(withJSONObject: ["ranges":spans], options: [.sortedKeys]), as: UTF8.self)
            let at = Int64(Date().timeIntervalSince1970 * 1000)
            try db.execute(sql: "INSERT INTO owner_action(uid,kind,at,payload,replayed_at) VALUES(?,'forget',?,?,?)", arguments: [UUID().uuidString.lowercased(),at,payload,at])
            try db.execute(sql: "UPDATE forget_clock SET value=value+1 WHERE id=1")
        }
        for row in segments {
            let sid: Int64 = row["id"]
            if let path: String = row["audio_path"] {
                try db.execute(sql: "DELETE FROM transcription_skip_file WHERE audio_path=?", arguments: [path])
                try db.execute(sql: "DELETE FROM connection_event WHERE kind='transcription_skip' AND substr(detail,1,?)=?", arguments: [path.count+2,path+": "])
            }
            for table in ["bookmark","transcript_chunk","transcript_run","transcription_progress","transcript_change","forgotten_range"] {
                try db.execute(sql: "DELETE FROM \(table) WHERE segment_id=?", arguments: [sid])
            }
        }
        try db.execute(sql: "DELETE FROM segment WHERE import_id=?", arguments: [id])
    }

}
