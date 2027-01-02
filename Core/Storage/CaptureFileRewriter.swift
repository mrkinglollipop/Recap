import Foundation
import GRDB
import Darwin

struct ForgottenRange: Equatable {
    let start: Int64
    let end: Int64
    let chosenStart: Int64
    let chosenEnd: Int64
    init(start: Int64, end: Int64, chosenStart: Int64? = nil, chosenEnd: Int64? = nil) {
        self.start = start; self.end = end
        self.chosenStart = chosenStart ?? start; self.chosenEnd = chosenEnd ?? end
    }
    enum ReadError: Error { case missingChosenBounds }
    /// Stored bounds must be explicit: falling back to a widened hull can select extra audio.
    init(databaseRow row: Row) throws {
        let chosenStart: Int64? = row["chosen_start"], chosenEnd: Int64? = row["chosen_end"]
        guard let chosenStart, let chosenEnd else { throw ReadError.missingChosenBounds }
        self.init(start: row["start_time"],end: row["end_time"],chosenStart: chosenStart,chosenEnd: chosenEnd)
    }
    func selectsFrame(arrival: UInt64, wall: UInt64) -> Bool {
        let arrival = Int64(clamping: arrival), wall = Int64(clamping: wall)
        return (chosenStart <= arrival && arrival < chosenEnd) || (chosenStart < wall + 20 && chosenEnd > wall)
    }
    func contains(_ time: UInt64) -> Bool { start <= Int64(clamping: time) && Int64(clamping: time) < end }
    func overlaps(start: UInt64, end: UInt64) -> Bool { self.start < Int64(clamping: end) && self.end > Int64(clamping: start) }
}

/// Cursor mapping precedes an atomic same-volume rename. Range IDs are the recovery journal.
final class CaptureFileRewriter {
    enum Stage { case filtered, cursorCommitted, renamed }
    struct FilterResult {
        struct Record { let originalIndex: Int; let originalEnd: UInt64; let newEnd: UInt64 }
        let records: [Record]
        let fileSize: UInt64
        let ranges: [ForgottenRange]
        let rewriteSHA256: String?
        func frameCount(before cursor: Int) -> Int { records.filter { $0.originalIndex <= cursor }.count }
        func fileSize(beforeFrameCount cursor: Int) -> UInt64 { records.last(where: { $0.originalIndex <= cursor })?.newEnd ?? 19 }
        func fileSize(before cursor: UInt64) -> UInt64 { records.last(where: { $0.originalEnd <= cursor })?.newEnd ?? 19 }
    }
    // All instances share the gate: another repository on the same root cannot swap a reader's file.
    private static let gate = NSRecursiveLock()
    private static var readers: [String: Int] = [:]
    private let database: RecapDatabase
    private let root: URL
    private let isFileOpen: (URL) -> Bool
    private let waitForLeases: (Int64) throws -> Void
    private let checkpoint: (Stage) throws -> Void
    private let work = DispatchQueue(label: "recap.forgotten-audio")
    private var asynchronousError: Error?
    init(database: RecapDatabase, root: URL, isFileOpen: @escaping (URL) -> Bool = CaptureStore.isOpen,
         waitForLeases: @escaping (Int64) throws -> Void = { _ in }, checkpoint: @escaping (Stage) throws -> Void = { _ in }) {
        self.database = database; self.root = root.resolvingSymlinksInPath().standardizedFileURL; self.isFileOpen = isFileOpen
        self.waitForLeases = waitForLeases; self.checkpoint = checkpoint
    }
    func beginRead(_ url: URL) {
        Self.gate.lock(); defer { Self.gate.unlock() }
        Self.readers[url.resolvingSymlinksInPath().standardizedFileURL.path, default: 0] += 1
    }
    func endRead(_ url: URL) {
        Self.gate.lock(); defer { Self.gate.unlock() }
        let path = url.resolvingSymlinksInPath().standardizedFileURL.path
        Self.readers[path, default: 1] -= 1
        if Self.readers[path] == 0 { Self.readers.removeValue(forKey: path) }
    }
    func schedule(segmentID: Int64) {
        work.async { [self] in
            do { try removeForgottenFrames(segmentID: segmentID) }
            catch { asynchronousError = error }
        }
    }
    func schedule(url: URL) {
        work.async { [self] in
            do {
                let prefix = root.path + "/", path = url.resolvingSymlinksInPath().standardizedFileURL.path
                guard path.hasPrefix(prefix) else { return }
                if let id = try database.queue.read({ try Int64.fetchOne($0, sql: "SELECT id FROM segment WHERE audio_path=?", arguments: [String(path.dropFirst(prefix.count))]) }) {
                    try removeForgottenFrames(segmentID: id)
                }
            } catch { asynchronousError = error }
        }
    }
    /// Playback waits for queued swaps without consuming the coordinator's error report.
    func waitForIdle() { work.sync {} }
    func drain() throws {
        try work.sync {
            if let error = asynchronousError { asynchronousError = nil; throw error }
        }
    }
    func recordFailure(segmentID: Int64, error: Error) {
        // A logging failure must not turn one damaged file into a global draft failure.
        try? database.queue.write { db in
            try db.execute(sql: "INSERT INTO connection_event(time,kind,detail,app_state) VALUES(?,'audio_rewrite_error',?,'active')",
                           arguments: [Date().timeIntervalSince1970, "segment \(segmentID): \(error)"])
        }
    }
    func recover() throws {
        var firstError: Error?
        do { try drain() } catch { firstError = error }
        let ids = try database.queue.read { db in
            try Int64.fetchAll(db, sql: "SELECT DISTINCT segment_id FROM forgotten_range WHERE local_audio IN ('pending','swapping') ORDER BY segment_id")
        }
        for id in ids {
            do { try removeForgottenFrames(segmentID: id) }
            catch { recordFailure(segmentID: id, error: error); if firstError == nil { firstError = error } }
        }
        if let firstError { throw firstError }
    }
    /// R63b selects once against immutable chosen bounds. The hull never selects frames.
    static func widenedRanges(from source: URL, ranges: [ForgottenRange],
                              requireComplete: Bool = false, sourceSHA256: String? = nil) throws -> [ForgottenRange] {
        try widenedRanges(from: source, ranges: ranges, requireComplete: requireComplete, sourceSHA256: sourceSHA256,
                          requiredSelections: requireComplete ? Set(ranges.indices) : [])
    }
    private static func widenedRanges(from source: URL, ranges: [ForgottenRange], requireComplete: Bool,
                                      sourceSHA256: String?, requiredSelections: Set<Int>) throws -> [ForgottenRange] {
        let byteLimit = UInt64(try source.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
        let reader = try CaptureFileReader(url: source, tolerateTruncatedFinalRecord: !requireComplete,
                                           byteLimit: byteLimit, verifyBytes: sourceSHA256 != nil)
        var widened = ranges
        var unmatched = requiredSelections
        var clock = CaptureWallClock()
        while true {
            let next: CapturedFrame?
            do { next = try reader.next() }
            catch CaptureStoreError.invalidRecord where !requireComplete { break }
            guard let frame = next else { break }
            let wall = clock.map(frame), end = wall + 20
            for index in ranges.indices where ranges[index].selectsFrame(arrival: frame.arrivalUnixMilliseconds, wall: wall) {
                unmatched.remove(index)
                widened[index] = ForgottenRange(start: min(widened[index].start, Int64(clamping: wall)),
                    end: max(widened[index].end, Int64(clamping: end)),
                    chosenStart: ranges[index].chosenStart, chosenEnd: ranges[index].chosenEnd)
            }
        }
        if (requireComplete && reader.completeByteCount != byteLimit) || !unmatched.isEmpty {
            throw CaptureStoreError.invalidRecord
        }
        if let sourceSHA256, reader.observedSHA256 != sourceSHA256 { throw CaptureStoreError.invalidRecord }
        return widened
    }
    /// Shared by local originals and the archive's filtered downloaded copies (R26).
    @discardableResult
    static func removeFrames(from source: URL, to destination: URL, ranges: [ForgottenRange],
                             sourceSHA256: String? = nil) throws -> FilterResult {
        try removeFrames(from: source, to: destination, ranges: ranges, sourceSHA256: sourceSHA256,
                         requiredSelections: sourceSHA256 == nil ? [] : Set(ranges.indices))
    }
    private static func removeFrames(from source: URL, to destination: URL, ranges: [ForgottenRange],
                                     sourceSHA256: String?, requiredSelections: Set<Int>) throws -> FilterResult {
        guard source.resolvingSymlinksInPath().standardizedFileURL != destination.resolvingSymlinksInPath().standardizedFileURL else { throw RecapStorage.StorageError.outsideRoot }
        let verify = sourceSHA256 != nil
        let ranges = try widenedRanges(from: source, ranges: ranges, requireComplete: verify, sourceSHA256: sourceSHA256,
                                       requiredSelections: requiredSelections)
        let reader = try CaptureFileReader(url: source, tolerateTruncatedFinalRecord: !verify, verifyBytes: verify)
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        let protection = try FileManager.default.attributesOfItem(atPath: source.path)[.protectionKey]
        var attributes: [FileAttributeKey: Any] = [:]
        if let protection { attributes[.protectionKey] = protection }
        // The caller recovers/discards a pre-existing temporary file before using this function.
        guard !FileManager.default.fileExists(atPath: destination.path),
              FileManager.default.createFile(atPath: destination.path, contents: nil, attributes: attributes) else {
            throw CocoaError(.fileWriteFileExists)
        }
        let output = try FileHandle(forWritingTo: destination)
        defer { try? output.close() }
        let header = try input.read(upToCount: 19) ?? Data()
        var original = verify ? SHA256Stream() : nil
        var rewritten = verify ? SHA256Stream() : nil
        original?.update(header)
        rewritten?.update(header)
        try output.write(contentsOf: header)
        var oldEnd: UInt64 = 19, newEnd: UInt64 = 19, index = 0
        var records: [FilterResult.Record] = []
        var clock = CaptureWallClock()
        while true {
            let next: CapturedFrame?
            do { next = try reader.next() }
            catch CaptureStoreError.invalidRecord where !verify { break } // closed-file unreadable remainder
            guard let frame = next else { break }
            let wall = clock.map(frame)
            index += 1
            let end = reader.completeByteCount
            let raw = try input.read(upToCount: Int(end - oldEnd)) ?? Data()
            guard raw.count == Int(end - oldEnd) else { throw CaptureStoreError.truncated }
            let record: Data
            if ranges.contains(where: { $0.selectsFrame(arrival: frame.arrivalUnixMilliseconds, wall: wall) }) {
                // R63 keeps the physical record and clocks, replacing only its payload and length.
                var silent = Data(raw.prefix(21))
                silent.appendInteger(UInt32(CaptureSilence.packet.count))
                silent.append(CaptureSilence.packet)
                record = silent
            } else { record = raw }
            original?.update(raw)
            rewritten?.update(record)
            try output.write(contentsOf: record); newEnd += UInt64(record.count)
            records.append(.init(originalIndex: index, originalEnd: end, newEnd: newEnd))
            oldEnd = end
        }
        if let sourceSHA256 {
            guard original?.hex() == sourceSHA256, reader.observedSHA256 == sourceSHA256,
                  try input.read(upToCount: 1)?.isEmpty != false else { throw CaptureStoreError.invalidRecord }
        }
        try output.synchronize()
        try syncDirectory(destination.deletingLastPathComponent())
        return FilterResult(records: records, fileSize: newEnd, ranges: ranges, rewriteSHA256: rewritten?.hex())
    }
    // Check the stored relative path before resolving it. On a later launch a
    // link can point at a different recording, even one with identical bytes.
    static func isConnectorRecordingPath(_ path: String, root: URL) -> Bool {
        let components = path.split(separator: "/").map(String.init)
        return !components.isEmpty && components.joined(separator: "/") == path
            && !components.contains(".") && !components.contains("..")
            && ProcessingForget.pathSafety(base: root, components: components, checkLast: true) == .safe
    }

    private struct ConnectorProof {
        let source: String
        let replacement: String?

        init?(_ rows: [Row], root: URL, path: String) throws {
            let bound = rows.filter { ($0["connector_source_sha256"] as String?) != nil }
            guard let first = bound.first else { return nil }
            guard CaptureFileRewriter.isConnectorRecordingPath(path, root: root) else {
                throw CaptureStoreError.invalidRecord
            }
            let digest: String = first["connector_source_sha256"]
            let output: String? = first["connector_rewrite_sha256"]
            guard digest.count == 64, bound.allSatisfy({
                ($0["connector_source_sha256"] as String?) == digest &&
                    ($0["connector_rewrite_sha256"] as String?) == output
            }) else { throw CaptureStoreError.invalidRecord }
            source = digest
            replacement = output
        }

        static func digest(_ url: URL) throws -> String {
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .linkCountKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true, values.linkCount == 1 else {
                throw CaptureStoreError.invalidRecord
            }
            return try AudioKeeping.sha256(of: url)
        }

        func verify(_ url: URL, replacingWith temporary: URL? = nil, expected: String? = nil) throws {
            guard try Self.digest(url) == source else { throw CaptureStoreError.invalidRecord }
            if let temporary {
                guard let output = expected ?? replacement, try Self.digest(temporary) == output else {
                    throw CaptureStoreError.invalidRecord
                }
            }
        }
    }

    func removeForgottenFrames(segmentID: Int64) throws {
        let pending = try database.queue.read { db in
            try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM forgotten_range WHERE segment_id=? AND local_audio IN ('pending','swapping'))", arguments: [segmentID])!
        }
        guard pending else { return }
        // A lease holder can need endRead() before releasing. Never wait with the gate held.
        try waitForLeases(segmentID)
        Self.gate.lock(); defer { Self.gate.unlock() }
        let path = try database.queue.read { try String.fetchOne($0, sql: "SELECT audio_path FROM segment WHERE id=?", arguments: [segmentID]) }
        guard let path else {
            try database.queue.write { db in
                guard try Bool.fetchOne(db, sql: """
                    SELECT EXISTS(SELECT 1 FROM forgotten_range WHERE segment_id=? AND local_audio IN ('pending','swapping')
                      AND connector_source_sha256 IS NOT NULL)
                    """, arguments: [segmentID]) == false else { throw CaptureStoreError.invalidRecord }
                try db.execute(sql: "UPDATE forgotten_range SET local_audio='none' WHERE segment_id=? AND local_audio='pending'", arguments: [segmentID])
            }
            return
        }
        let url = root.appendingPathComponent(path).resolvingSymlinksInPath().standardizedFileURL
        guard url.path.hasPrefix(root.path + "/") else { throw RecapStorage.StorageError.outsideRoot }
        guard !isFileOpen(url), Self.readers[url.path, default: 0] == 0 else { return }
        let temporary = url.appendingPathExtension("rewrite")
        let swapRows = try database.queue.read { db in
            try Row.fetchAll(db, sql: """
                SELECT id,connector_source_sha256,connector_rewrite_sha256 FROM forgotten_range
                WHERE segment_id=? AND local_audio='swapping'
                """, arguments: [segmentID])
        }
        let swapping: [Int64] = swapRows.map { $0["id"] }
        if !swapping.isEmpty {
            let proof = try ConnectorProof(swapRows, root: root, path: path)
            var swapCompleted = true
            if FileManager.default.fileExists(atPath: temporary.path) {
                try proof?.verify(url, replacingWith: temporary)
                try Self.replace(temporary, over: url)
            } else if let proof, let replacement = proof.replacement, try ConnectorProof.digest(url) == replacement {
                // The rename succeeded before the crash. Never filter the new file a second time.
                try Self.syncDirectory(url.deletingLastPathComponent())
            } else {
                try proof?.verify(url)
                let journal = try database.queue.read { try Row.fetchOne($0, sql: "SELECT rewrite_old_frames,rewrite_old_bytes FROM forgotten_range WHERE id=?", arguments: [swapping[0]])! }
                // Missing temporary bytes plus a matching size cannot establish a rename.
                // Restore the original cursor and refilter, even after a completed rename:
                // R63 is idempotent, and replace() fsyncs the directory before removed.
                try database.queue.write { db in
                    if let frames: Int = journal["rewrite_old_frames"] {
                        let bytes: UInt64? = journal["rewrite_old_bytes"]
                        try db.execute(sql: "UPDATE transcription_progress SET frame_count=?,consumed_file_size=? WHERE segment_id=?", arguments: [frames,bytes,segmentID])
                    }
                    try Self.setState("pending", ids: swapping, in: db)
                }
                swapCompleted = false // continue with the restored cursor in this call
            }
            if swapCompleted { try setState("removed", ids: swapping) }
        }
        let rows = try database.queue.read { db in
            try Row.fetchAll(db, sql: """
                SELECT id,start_time,end_time,chosen_start,chosen_end,local_audio,connector_source_sha256,connector_rewrite_sha256
                FROM forgotten_range WHERE segment_id=? AND local_audio IN ('pending','removed') ORDER BY id
                """, arguments: [segmentID])
        }
        let pendingIndices = rows.indices.filter { (rows[$0]["local_audio"] as String) == "pending" }
        let pendingRows = pendingIndices.map { rows[$0] }
        let ids: [Int64] = pendingRows.map { $0["id"] }
        guard !ids.isEmpty else { return }
        let proof = try ConnectorProof(pendingRows, root: root, path: path)
        try proof?.verify(url)
        if FileManager.default.fileExists(atPath: temporary.path) {
            if proof != nil {
                // A discarded intermediate file must not be another segment or a directory.
                guard try temporary.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true,
                      try database.queue.read({ db in
                          try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM segment WHERE audio_path=?)",
                                            arguments: [path + ".rewrite"]) == false
                      }) else { throw CaptureStoreError.invalidRecord }
            }
            try FileManager.default.removeItem(at: temporary)
        }
        guard FileManager.default.fileExists(atPath: url.path) else { try setState("none", ids: ids); return }
        let ranges = try rows.map { try ForgottenRange(databaseRow: $0) }
        // Reapply all historical redactions. Frame evidence is required for each pending connector proof.
        let requiredSelections = Set(pendingIndices.filter { (rows[$0]["connector_source_sha256"] as String?) != nil })
        let filtered = try Self.removeFrames(from: url, to: temporary, ranges: ranges, sourceSHA256: proof?.source,
                                             requiredSelections: requiredSelections)
        try checkpoint(.filtered)
        try proof?.verify(url, replacingWith: temporary, expected: filtered.rewriteSHA256)
        try database.queue.write { db in
            let progress = try Row.fetchOne(db, sql: "SELECT frame_count,consumed_file_size FROM transcription_progress WHERE segment_id=?", arguments: [segmentID])
            let oldFrames: Int? = progress?["frame_count"], oldBytes: UInt64? = progress?["consumed_file_size"]
            for (row, range) in zip(rows, filtered.ranges) {
                let id: Int64 = row["id"]
                try db.execute(sql: "UPDATE forgotten_range SET start_time=?,end_time=? WHERE id=?", arguments: [range.start,range.end,id])
                try db.execute(sql: "DELETE FROM transcript_chunk WHERE segment_id=? AND start_time<? AND end_time>?", arguments: [segmentID,Double(range.end)/1000,Double(range.start)/1000])
                let deleted = db.changesCount > 0
                let oldStart: Int64 = row["start_time"], oldEnd: Int64 = row["end_time"]
                if deleted || oldStart != range.start || oldEnd != range.end {
                    try TranscriptRepository.signalForget(in: db, segmentID: segmentID, start: range.start, end: range.end)
                }
            }
            for id in ids {
                try db.execute(sql: """
                    UPDATE forgotten_range SET rewrite_old_frames=?,rewrite_old_bytes=?,
                      connector_rewrite_sha256=CASE WHEN connector_source_sha256 IS NOT NULL THEN ? END WHERE id=?
                    """, arguments: [oldFrames, oldBytes, filtered.rewriteSHA256, id])
            }
            if let progress {
                let frames: Int = progress["frame_count"], bytes: UInt64? = progress["consumed_file_size"]
                // Frame positions survive R63; saved byte offsets may describe the pre-rename file.
                try db.execute(sql: "UPDATE transcription_progress SET frame_count=?,consumed_file_size=? WHERE segment_id=?",
                               arguments: [filtered.frameCount(before: frames), bytes.map { _ in filtered.fileSize(beforeFrameCount: frames) }, segmentID])
            }
            try Self.setState("swapping", ids: ids, in: db)
        }
        try checkpoint(.cursorCommitted)
        try proof?.verify(url, replacingWith: temporary, expected: filtered.rewriteSHA256)
        try Self.replace(temporary, over: url)
        try checkpoint(.renamed)
        try setState("removed", ids: ids)
    }
    private func setState(_ state: String, ids: [Int64]) throws {
        let purgedMadeItems = try database.queue.write { try Self.setState(state, ids: ids, in: $0) }
        if purgedMadeItems {
            MadeSweep.purge(root: root, temporaryDirectory: FileManager.default.temporaryDirectory, database: database)
        }
    }
    @discardableResult
    private static func setState(_ state: String, ids: [Int64], in db: Database) throws -> Bool {
        guard !ids.isEmpty else { return false }
        var purgedMadeItems = false
        let placeholders = Array(repeating: "?", count: ids.count).joined(separator: ",")
        var arguments: StatementArguments = [state]; arguments += StatementArguments(ids)
        if state == "removed" {
            let connectorHulls = try Row.fetchAll(db, sql: """
                SELECT f.id,f.segment_id,s.uid,f.start_time,f.end_time,f.chosen_start,f.chosen_end
                FROM forgotten_range f JOIN segment s ON s.id=f.segment_id
                WHERE f.id IN (\(placeholders)) AND f.connector_source_sha256 IS NOT NULL
                """, arguments: StatementArguments(ids)).map(ForgetSteps.hull)
            if !connectorHulls.isEmpty {
                RecapDatabase.checkpointAfterCommit(db)
                let made = try AskStore.redactForForget(db, ranges: connectorHulls,
                                                       at: Int64(Date().timeIntervalSince1970 * 1000))
                if !made.isEmpty {
                    purgedMadeItems = true
                    try ForgetSteps.blankJournal(db, anchors: [], names: [], titles: [], madeItems: made)
                }
            }
        }
        let clear = state == "removed" ? ", connector_source_sha256=NULL, connector_rewrite_sha256=NULL" : ""
        try db.execute(sql: "UPDATE forgotten_range SET local_audio=?\(clear) WHERE id IN (\(placeholders))", arguments: arguments)
        return purgedMadeItems
    }
    private static func replace(_ temporary: URL, over url: URL) throws {
        guard Darwin.rename(temporary.path, url.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        try syncDirectory(url.deletingLastPathComponent())
    }
    static func syncDirectory(_ url: URL) throws {
        let directory = Darwin.open(url.path, O_RDONLY)
        guard directory >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { Darwin.close(directory) }
        guard Darwin.fsync(directory) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }
}
