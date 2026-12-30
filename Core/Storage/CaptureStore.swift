import Foundation

enum CaptureSource: UInt8 { case live = 0, ring = 1 }
struct CapturedFrame: Equatable {
    let arrivalUnixMilliseconds: UInt64
    let packetID: UInt16
    let lastPacketID: UInt16
    /// New value for each connection/session; avoids false losses after reconnect.
    let streamID: UInt64
    let source: CaptureSource
    let opus: Data
    init(arrivalUnixMilliseconds: UInt64, packetID: UInt16, lastPacketID: UInt16? = nil,
         streamID: UInt64 = 0, source: CaptureSource, opus: Data) {
        self.arrivalUnixMilliseconds = arrivalUnixMilliseconds; self.packetID = packetID
        self.lastPacketID = lastPacketID ?? packetID; self.streamID = streamID; self.source = source; self.opus = opus
    }
}
enum CaptureStoreError: Error { case closed, invalidHeader, invalidRecord, truncated, clockBeforeStart }

/// Append-only format v1: RCAPOPUS (8), version u16LE, codec u8, start unix-ms u64LE.
/// Each frame: arrival u64LE, first/last notification IDs u16LE, stream u64LE,
/// source u8, length u32LE, raw Opus. One private queue serializes timer/appends/close.
/// Files rotate at 600 s. Every frame is written to the file as it arrives (no in-memory buffer), so an app crash
/// or kill loses nothing. While a file is open the timer synchronizes it every `syncInterval` (5 s by default),
/// but only when bytes were appended since the last synchronization; with no file open the timer stays parked
/// until the next one opens. Rotation, `flush()`, `close()` and idle close always synchronize, so only a kernel
/// panic or power loss can lose the last unsynchronized `syncInterval` of audio.
final class CaptureStore: CaptureFileReporting {
    static let didCloseFile = Notification.Name("RecapCaptureFileClosed")
    private static var openPaths: Set<String> = []
    static func isOpen(_ url: URL) -> Bool {
        creationLock.lock(); defer { creationLock.unlock() }
        return openPaths.contains(url.resolvingSymlinksInPath().standardizedFileURL.path)
    }
    static var openFileURLs: [URL] {
        creationLock.lock(); defer { creationLock.unlock() }
        return openPaths.map { URL(fileURLWithPath: $0) }
    }
    static func markClosed(_ url: URL) {
        creationLock.lock(); defer { creationLock.unlock() }
        openPaths.remove(url.resolvingSymlinksInPath().standardizedFileURL.path)
    }
    static let magic = Data("RCAPOPUS".utf8)
    static let version: UInt16 = 1
    // Creation membership is independent of filesystem dates and requires no listing.
    private static let creationLock = NSLock()
    private static var creationSequence: UInt64 = 0
    private static var createdFiles: [String: UInt64] = [:]
    static var currentCreationSequence: UInt64 {
        creationLock.lock(); defer { creationLock.unlock() }; return creationSequence
    }
    static func noteCreatedFile(_ url: URL) {
        creationLock.lock(); defer { creationLock.unlock() }
        creationSequence += 1; createdFiles[url.resolvingSymlinksInPath().standardizedFileURL.path] = creationSequence
    }
    static func createTrackedFile(_ url: URL) throws {
        creationLock.lock(); defer { creationLock.unlock() }
        // Membership must publish atomically with creation: a concurrent listing
        // may see the empty file, but its membership check waits for this lock.
        guard FileManager.default.createFile(atPath: url.path, contents: nil,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]) else { throw CocoaError(.fileWriteUnknown) }
        let path = url.resolvingSymlinksInPath().standardizedFileURL.path
        creationSequence += 1; createdFiles[path] = creationSequence
        openPaths.insert(path)
    }
    static func wasCreated(_ url: URL, after sequence: UInt64) -> Bool {
        creationLock.lock(); defer { creationLock.unlock() }
        return (createdFiles[url.resolvingSymlinksInPath().standardizedFileURL.path] ?? 0) > sequence
    }
    static func filesCreated(after sequence: UInt64, under directory: URL) -> [URL] {
        creationLock.lock(); defer { creationLock.unlock() }
        let prefix = directory.resolvingSymlinksInPath().standardizedFileURL.path + "/"
        return createdFiles.compactMap { path, generation in
            generation > sequence && path.hasPrefix(prefix) ? URL(fileURLWithPath: path) : nil
        }
    }
    private let directory: URL
    private let queue = DispatchQueue(label: "recap.capture-store")
    private let rotationMilliseconds: UInt64
    private let synchronize: (FileHandle) throws -> Void
    private var handle: FileHandle?
    private var openURL: URL?
    private var lastAppendAt: Date?
    private let now: () -> Date
    var openFileURL: URL? { queue.sync { openURL } }
    var openFileURLs: [URL] { openFileURL.map { [$0] } ?? [] }
    private var segmentStart: UInt64?
    private var lastArrival: UInt64?
    private var timer: DispatchSourceTimer?
    private var timerParked = false
    /// Bytes were written to `handle` after its last successful synchronization.
    private var unsynchronized = false
    private var closed = false
    private var timerError: Error?
    private(set) var files: [URL] = []
    /// Production cadence of the streaming fsync. Each sync re-dirties the file's tail page, so a 1 s cadence was
    /// the heaviest disk writer in MetricKit's disk-write reports; 5 s bounds power-loss exposure to 5 s of audio.
    static let defaultSyncInterval: TimeInterval = 5
    private let syncInterval: TimeInterval

    init(directory: URL, rotationSeconds: UInt64 = 600, syncInterval: TimeInterval = CaptureStore.defaultSyncInterval,
         synchronize: @escaping (FileHandle) throws -> Void = { try $0.synchronize() }, now: @escaping () -> Date = Date.init) throws {
        guard rotationSeconds > 0, rotationSeconds <= UInt64.max / 1000 else { throw CaptureStoreError.invalidRecord }
        guard syncInterval > 0 else { throw CaptureStoreError.invalidRecord }
        self.synchronize = synchronize; self.now = now; self.syncInterval = syncInterval
        self.directory = directory; rotationMilliseconds = rotationSeconds * 1000
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                               attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + syncInterval, repeating: syncInterval)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            guard let handle = self.handle else { self.parkTimer(); return }
            do {
                if let last = self.lastAppendAt, self.now().timeIntervalSince(last) >= 60 { try self.closeCurrentFile() }
                else if self.unsynchronized { try self.synchronize(handle); self.unsynchronized = false }
            } catch { self.timerError = error }
        }
        self.timer = timer; timer.resume()
    }
    deinit {
        timer?.cancel(); try? handle?.close()
        if let openURL { Self.markClosed(openURL); NotificationCenter.default.post(name: Self.didCloseFile, object: openURL) }
    }
    func closeIfIdle(at date: Date) throws {
        try queue.sync {
            if let lastAppendAt, date.timeIntervalSince(lastAppendAt) >= 60 { try closeCurrentFile() }
        }
    }
    func append(_ frame: CapturedFrame) throws {
        try queue.sync {
            guard !closed else { throw CaptureStoreError.closed }
            if let timerError { throw timerError }
            guard !frame.opus.isEmpty, frame.opus.count <= 1275 else { throw CaptureStoreError.invalidRecord }
            if let lastArrival, frame.arrivalUnixMilliseconds < lastArrival { throw CaptureStoreError.clockBeforeStart }
            if let start = segmentStart, frame.arrivalUnixMilliseconds < start { throw CaptureStoreError.clockBeforeStart }
            if handle == nil || frame.arrivalUnixMilliseconds - (segmentStart ?? frame.arrivalUnixMilliseconds) >= rotationMilliseconds ||
                lastArrival.map({ frame.arrivalUnixMilliseconds - $0 >= 60_000 }) == true {
                try rotate(start: frame.arrivalUnixMilliseconds)
            }
            var record = Data()
            record.appendInteger(frame.arrivalUnixMilliseconds)
            record.appendInteger(frame.packetID); record.appendInteger(frame.lastPacketID)
            record.appendInteger(frame.streamID); record.append(frame.source.rawValue)
            record.appendInteger(UInt32(frame.opus.count)); record.append(frame.opus)
            let offset = try handle!.offset()
            do {
                unsynchronized = true
                try handle!.write(contentsOf: record); lastArrival = frame.arrivalUnixMilliseconds; lastAppendAt = now()
            }
            catch {
                // A short failed write must not poison the segment's parseable tail on retry.
                try? handle!.truncate(atOffset: offset); try? handle!.seek(toOffset: offset)
                throw error
            }
        }
    }
    func flush() throws {
        try queue.sync {
            if let timerError { throw timerError }
            if let handle { try synchronize(handle); unsynchronized = false }
        }
    }
    func close() throws {
        try queue.sync {
            guard !closed else { return }
            timer?.cancel(); timer = nil
            defer { closed = true }
            try closeCurrentFile()
        }
    }
    private func closeCurrentFile() throws {
        guard let handle else { return }
        var failure: Error?
        do { try synchronize(handle) } catch { failure = error }
        do { try handle.close() } catch { if failure == nil { failure = error } }
        self.handle = nil; unsynchronized = false
        if let url = openURL {
            openURL = nil; Self.markClosed(url)
            // Observers enqueue work; none synchronously re-enters the store queue or waits for the main thread. The
            // idle close runs here on the store's queue while the main thread may be waiting on it (`append`, `flush`),
            // so an observer uses `queue: nil` and hops (`Task { @MainActor … }`, its own queue), never `queue: .main`.
            NotificationCenter.default.post(name: Self.didCloseFile, object: url)
        }
        if let failure { throw failure }
    }
    func segmentURLs() -> [URL] { queue.sync { files } }
    private func rotate(start: UInt64) throws {
        try closeCurrentFile()
        // Resolve aliases again inside creation, after the leaf exists.
        let url = directory.resolvingSymlinksInPath().standardizedFileURL.appendingPathComponent("\(start)-\(UUID().uuidString).opuslog")
        // UUID prevents overwriting old segments, even when two captures share a timestamp.
        var opened = false
        defer { if !opened { Self.markClosed(url) } }
        try Self.createTrackedFile(url) // Published before registration can inspect the header.
        let newHandle = try FileHandle(forWritingTo: url)
        var header = Self.magic; header.appendInteger(Self.version); header.append(OmiGATT.cv1Codec); header.appendInteger(start)
        do { try newHandle.write(contentsOf: header); try synchronize(newHandle) }
        catch { try? newHandle.close(); throw error }
        handle = newHandle; openURL = url; opened = true; segmentStart = start; files.append(url)
        unsynchronized = false; resumeTimer()
    }
    /// Queue only. A parked timer costs no wakeups; nothing is open, so nothing can be lost.
    private func parkTimer() {
        guard !timerParked, let timer else { return }
        timerParked = true
        timer.schedule(deadline: .distantFuture, repeating: .never)
    }
    /// Queue only. A newly opened file is synchronized within `syncInterval` of its first append.
    private func resumeTimer() {
        guard timerParked, let timer else { return }
        timerParked = false
        timer.schedule(deadline: .now() + syncInterval, repeating: syncInterval)
    }
}

struct CaptureGap: Equatable {
    let afterPacketID: UInt16
    let beforePacketID: UInt16
    let missingNotifications: UInt16
}
/// Streaming reader: bounded memory, strict header/record lengths, explicit truncated-tail error.
final class CaptureFileReader {
    private let handle: FileHandle
    private static let bufferSize = 64 * 1024
    private var buffer = Data()
    private var bufferIndex = 0
    private var logicalOffset: UInt64 = 0
    private(set) var readSystemCallCount = 0
    let codec: UInt8
    let startUnixMilliseconds: UInt64
    private var previous: CapturedFrame?
    private let tolerateTruncatedFinalRecord: Bool
    private let byteLimit: UInt64?
    private(set) var completeByteCount: UInt64 = 19
    private(set) var gaps: [CaptureGap] = []
    // When a connector supplies a sealed digest, validate the same stream
    // used for frame selection, including the header and packet metadata.
    private var checksum: SHA256Stream?
    var observedSHA256: String? { checksum?.hex() }
    init(url: URL, tolerateTruncatedFinalRecord: Bool = false, byteLimit: UInt64? = nil, verifyBytes: Bool = false) throws {
        self.tolerateTruncatedFinalRecord = tolerateTruncatedFinalRecord; self.byteLimit = byteLimit
        handle = try FileHandle(forReadingFrom: url)
        let initialCount = Int(min(UInt64(Self.bufferSize), byteLimit ?? UInt64(Self.bufferSize)))
        let initial = try handle.read(upToCount: initialCount) ?? Data()
        readSystemCallCount = 1
        if verifyBytes {
            var hash = SHA256Stream()
            hash.update(initial)
            checksum = hash
        }
        let header = Data(initial.prefix(19))
        guard header.count == 19, header.prefix(8) == CaptureStore.magic,
              try header.integer(at: 8, as: UInt16.self) == CaptureStore.version,
              header.byte(10) == OmiGATT.cv1Codec else {
            try? handle.close(); throw CaptureStoreError.invalidHeader
        }
        codec = header.byte(10); startUnixMilliseconds = try header.integer(at: 11)
        buffer = initial; bufferIndex = 19; logicalOffset = 19
    }
    /// Opens the file at `offset`, the end of a complete record an earlier reader of the same file returned
    /// (`completeByteCount`), to read only the records appended since. The header is still checked.
    convenience init(url: URL, resumingAt offset: UInt64, tolerateTruncatedFinalRecord: Bool = false, byteLimit: UInt64? = nil) throws {
        try self.init(url: url, tolerateTruncatedFinalRecord: tolerateTruncatedFinalRecord, byteLimit: byteLimit)
        guard offset > 19 else { return }
        try handle.seek(toOffset: offset)
        buffer = Data(); bufferIndex = 0; logicalOffset = offset; completeByteCount = offset
    }
    deinit { try? handle.close() }
    private func read(_ count: Int) throws -> Data {
        let bounded = byteLimit.map { Int(min(UInt64(count), $0 > logicalOffset ? $0 - logicalOffset : 0)) } ?? count
        guard bounded > 0 else { return Data() }
        var result = Data(); result.reserveCapacity(bounded)
        while result.count < bounded {
            if bufferIndex == buffer.count {
                let remaining = byteLimit.map { $0 > logicalOffset ? $0 - logicalOffset : 0 } ?? UInt64(Self.bufferSize)
                guard remaining > 0 else { break }
                buffer = try handle.read(upToCount: Int(min(UInt64(Self.bufferSize), remaining))) ?? Data()
                checksum?.update(buffer)
                readSystemCallCount += 1
                bufferIndex = 0
                if buffer.isEmpty { break }
            }
            let amount = min(bounded - result.count, buffer.count - bufferIndex)
            result.append(buffer[bufferIndex..<(bufferIndex + amount)])
            bufferIndex += amount; logicalOffset += UInt64(amount)
        }
        return result
    }
    private func skip(_ count: Int) throws -> Bool {
        var remaining = count
        while remaining > 0 {
            if bufferIndex == buffer.count {
                let allowed = byteLimit.map { $0 > logicalOffset ? $0 - logicalOffset : 0 } ?? UInt64(Self.bufferSize)
                guard allowed > 0 else { return false }
                buffer = try handle.read(upToCount: Int(min(UInt64(Self.bufferSize), allowed))) ?? Data()
                checksum?.update(buffer)
                readSystemCallCount += 1; bufferIndex = 0
                if buffer.isEmpty { return false }
            }
            let amount = min(remaining, buffer.count - bufferIndex)
            bufferIndex += amount; logicalOffset += UInt64(amount); remaining -= amount
        }
        return true
    }
    private func truncated() throws -> CapturedFrame? {
        guard tolerateTruncatedFinalRecord else { throw CaptureStoreError.truncated }
        try handle.seek(toOffset: completeByteCount)
        logicalOffset = completeByteCount; buffer = Data(); bufferIndex = 0
        return nil
    }
    /// Records older than `minimumPayloadTime` are validated and consumed without
    /// retaining their payload, so callers can seek through history without decoding it.
    func next(minimumPayloadTime: UInt64? = nil) throws -> CapturedFrame? {
        let metadata = try read(25)
        if metadata.isEmpty { return nil }
        guard metadata.count == 25 else { return try truncated() }
        let size: UInt32 = try metadata.integer(at: 21)
        guard size > 0, size <= 1275, let source = CaptureSource(rawValue: metadata.byte(20)) else { throw CaptureStoreError.invalidRecord }
        let arrival: UInt64 = try metadata.integer(at: 0)
        let omitPayload = minimumPayloadTime.map { arrival < $0 } == true
        let payload: Data
        if omitPayload {
            guard try skip(Int(size)) else { return try truncated() }
            payload = Data()
        } else {
            payload = try read(Int(size))
            guard payload.count == size else { return try truncated() }
        }
        let frame = CapturedFrame(arrivalUnixMilliseconds: arrival,
                                  packetID: try metadata.integer(at: 8), lastPacketID: try metadata.integer(at: 10),
                                  streamID: try metadata.integer(at: 12), source: source,
                                  opus: payload)
        if let previous, source == .live, previous.source == .live, frame.streamID == previous.streamID {
            let distance = frame.packetID &- previous.lastPacketID
            if distance > 1, distance <= 32_768 {
                gaps.append(CaptureGap(afterPacketID: previous.lastPacketID, beforePacketID: frame.packetID,
                                       missingNotifications: distance - 1))
            }
        }
        completeByteCount = logicalOffset
        previous = frame; return frame
    }
}
