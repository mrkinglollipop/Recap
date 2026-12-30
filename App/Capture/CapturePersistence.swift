import Foundation
import GRDB
import Darwin

struct CustodyCaptureRecord {
    let sequence: UInt64
    let timestamp: UInt64
    let frames: [CapturedFrame]
}

enum PendantTailUpdate: Sendable {
    case resetLink
    case beganRest(at: UInt64)
    case connected(at: UInt64)
    case dropped(at: UInt64)
    case settled(from: UInt64?)
    case forgotPendant
}

protocol CapturePersistence: AnyObject {
    func prepareLive() throws
    func flushLive() throws
    func closeLive() throws
    func prepareRing(byteCount: Int) throws
    /// The pendant's overwritten-record counter as last seen for this device, or nil before the first sync on this install.
    func droppedCount(for device: UUID) throws -> UInt64?
    func saveDroppedCount(_ count: UInt64, for device: UUID) throws
    func appendLive(_ frame: CapturedFrame) throws
    func appendRing(_ frame: CapturedFrame) throws
    func storeCustodyRecords(_ records: [CustodyCaptureRecord], device: UUID, ringID: UInt64) throws -> [CapturedFrame]
    func flushRing() throws
    /// Which read the ring frames queued now belong to: `prepareRing` starts a new one.
    var ringReadEpoch: Int { get }
    /// `flushRing`, failing also when a write queued during read `epoch` failed, even if `prepareRing` has since
    /// started another read. A checkpoint flushed later on another queue uses it, so its cursor never passes them.
    func flushRing(readEpoch epoch: Int) throws
    func cursor(for device: UUID) throws -> UInt64?
    func saveCursor(_ cursor: UInt64, for device: UUID) throws
    /// Commit the legacy replay cursor and any changed drop baseline together.
    func saveRingCheckpoint(cursor: UInt64, dropped: UInt64?, for device: UUID) throws
    func record(_ event: CaptureEvent) throws
    func recordDiagnostic(_ event: CaptureEvent, onFailure: @escaping (Error) -> Void)
    /// A bookmark row at a wall time. The pendant button writes "Pendant tap"; a When rule writes "Rule" (RUL-C).
    func bookmark(at milliseconds: UInt64, label: String) throws
    func newConversation(at milliseconds: UInt64) throws
    func saveMicSleep(_ span: MicSleepSpan) throws
    func micSleeps(from lower: UInt64, to upper: UInt64) throws -> [MicSleepSpan]
    func setPendantBacklog(firstSeen: UInt64?) throws
    /// Track what audio may still be on the pendant, whether during a deliberate rest or a ring-streaming link.
    func updatePendantTail(_ update: PendantTailUpdate) throws
}

extension CapturePersistence {
    func recordDiagnostic(_ event: CaptureEvent, onFailure: @escaping (Error) -> Void) {
        do { try record(event) } catch { onFailure(error) }
    }
    func bookmark(at milliseconds: UInt64) throws { try bookmark(at: milliseconds, label: "Pendant tap") }
    func setPendantBacklog(firstSeen: UInt64?) throws {}
    func updatePendantTail(_ update: PendantTailUpdate) throws {}
    func closeLive() throws { try flushLive() }
    var ringReadEpoch: Int { 0 }
    func flushRing(readEpoch epoch: Int) throws { try flushRing() }
}

/// Separate stores prevent historical ring timestamps from colliding with today's live segment.
final class DiskCapturePersistence: CapturePersistence {
    let database: RecapDatabase
    func setPendantBacklog(firstSeen: UInt64?) throws {
        database.queue.asyncWrite({ db in
            // Ordinary backlog updates must not replace the rest's first reconnect time.
            if let firstSeen {
                try Self.holdBacklog(db, from: firstSeen)
            } else {
                try db.execute(sql: "UPDATE pendant_backlog SET first_seen=NULL WHERE id=1 AND rest_until IS NULL")
            }
        }, completion: { _, _ in })
    }
    func updatePendantTail(_ update: PendantTailUpdate) throws {
        database.queue.asyncWrite({ db in
            switch update {
            case .resetLink:
                // Reset a streaming link's tail; an unresolved rest belongs to the audio, not this connection.
                try db.execute(sql: "UPDATE pendant_backlog SET tail_from=NULL WHERE id=1 AND rest_until IS NULL")
            case .beganRest(let at):
                let start = Int64(clamping: at)
                try db.execute(sql: """
                    INSERT INTO pendant_backlog(id,tail_from,rest_until) VALUES(1,?,?)
                    ON CONFLICT(id) DO UPDATE SET first_seen=NULL,tail_from=excluded.tail_from,rest_until=excluded.rest_until
                    WHERE pendant_backlog.rest_until IS NULL
                    """, arguments: [start, start + ConversationBuilder.pendantRestMaximum])
            case .connected(let at):
                let start = Int64(clamping: at)
                // The first pull gets two hours even after the rest deadline. At exactly six hours
                // the deadlines coincide, so reuse first_seen if this is a retry. This also honors
                // the first recorded backlog time saved by older builds that kept the rest deadline.
                try db.execute(sql: """
                    UPDATE pendant_backlog SET rest_until=COALESCE(first_seen,?)+?,first_seen=COALESCE(first_seen,?)
                    WHERE id=1 AND rest_until=tail_from+?
                    """, arguments: [start, ConversationBuilder.pendantBacklogMaximum, start, ConversationBuilder.pendantRestMaximum])
            case .dropped(let at):
                // An expired rest no longer governs a new link loss. Don't let its old transfer hold
                // swallow the new drop, or let a retry of an active rest move its deadline.
                try db.execute(sql: """
                    UPDATE pendant_backlog SET first_seen=NULL,tail_from=NULL,rest_until=NULL WHERE id=1 AND rest_until<=?
                    """, arguments: [Int64(clamping: at)])
                try Self.holdBacklog(db, from: at)
            case .settled(let from):
                // Publish the new known-audio cutoff and release both holds in the same write.
                try db.execute(sql: """
                    INSERT INTO pendant_backlog(id,tail_from) VALUES(1,?)
                    ON CONFLICT(id) DO UPDATE SET first_seen=NULL,tail_from=excluded.tail_from,rest_until=NULL
                    """, arguments: [from.map { Int64(clamping: $0) }])
            case .forgotPendant:
                try db.execute(sql: """
                    UPDATE pendant_backlog SET first_seen=NULL,tail_from=NULL,rest_until=NULL WHERE id=1 AND rest_until IS NOT NULL
                    """)
            }
        }, completion: { _, _ in })
    }
    private static func holdBacklog(_ db: Database, from firstSeen: UInt64) throws {
        try db.execute(sql: """
            INSERT INTO pendant_backlog(id,first_seen) VALUES(1,?)
            ON CONFLICT(id) DO UPDATE SET first_seen=COALESCE(first_seen,excluded.first_seen)
            WHERE pendant_backlog.rest_until IS NULL
            """, arguments: [Int64(clamping: firstSeen)])
    }
    private var live: CaptureStore
    private let liveDirectory: URL
    /// Owned by `ringLane`: only touched inside it (`onRingLane`, or a queued write).
    private var ring: CaptureStore?
    /// Serial lane that owns the ring store, so the session's progress queue can flush while main appends.
    private let ringLane = DispatchQueue(label: "recap.ring-writes", qos: .userInitiated)
    /// Queue ring (pendant storage) frame writes on `ringLane` and return, so a backlog transfer does not write every
    /// frame on the main thread. Frames keep their order (one FIFO lane), and `flushRing`/`prepareRing` wait for
    /// every frame queued before them, so the saved cursor never leads written audio. Off: each write waits on the lane,
    /// as tests expect.
    private let queuesRingWrites: Bool
    /// The first failure of a queued ring write. `appendRing` and `flushRing` throw it until `prepareRing` starts the
    /// next read, so the read stops as it did when the write failed inline. `failedReads` keeps it per read for a
    /// checkpoint flushed after the next read began (`flushRing(readEpoch:)`). Locked: set on the lane, read on main.
    private let ringFailureLock = NSLock()
    private var ringFailureValue: Error?
    private var failedReads: [Int: Error] = [:]
    private var epochValue = 0
    private var ringFailure: Error? {
        ringFailureLock.lock(); defer { ringFailureLock.unlock() }; return ringFailureValue
    }
    var ringReadEpoch: Int { ringFailureLock.lock(); defer { ringFailureLock.unlock() }; return epochValue }
    private func noteRingFailure(_ error: Error, read epoch: Int) {
        ringFailureLock.lock(); defer { ringFailureLock.unlock() }
        if ringFailureValue == nil { ringFailureValue = error }
        if failedReads[epoch] == nil { failedReads[epoch] = error }
    }
    private let ringDirectory: URL
    private let storeFactory: (URL) throws -> CaptureStore
    private let synchronizeRetiredRing: (FileHandle) throws -> Void
    private var pendingRingFiles: Set<URL> = [] // Same owner as `ring`.
    private var custodyFiles: [String: [(range: Range<UInt64>, url: URL)]] = [:]
    private let availableCapacity: (URL) throws -> Int64?
    convenience init(directory: URL, storeFactory: @escaping (URL) throws -> CaptureStore = { try CaptureStore(directory: $0) },
                     synchronizeRetiredRing: @escaping (FileHandle) throws -> Void = { try $0.synchronize() },
                     availableCapacity: @escaping (URL) throws -> Int64? = DiskCapturePersistence.volumeCapacity,
                     queuesRingWrites: Bool = false) throws {
        try self.init(storage: RecapStorage(root: directory), storeFactory: storeFactory, synchronizeRetiredRing: synchronizeRetiredRing,
                      availableCapacity: availableCapacity, queuesRingWrites: queuesRingWrites)
    }
    init(storage: RecapStorage, storeFactory: @escaping (URL) throws -> CaptureStore = { try CaptureStore(directory: $0) },
         synchronizeRetiredRing: @escaping (FileHandle) throws -> Void = { try $0.synchronize() },
         availableCapacity: @escaping (URL) throws -> Int64? = DiskCapturePersistence.volumeCapacity,
         queuesRingWrites: Bool = false) throws {
        self.storeFactory = storeFactory; self.synchronizeRetiredRing = synchronizeRetiredRing
        self.availableCapacity = availableCapacity; self.queuesRingWrites = queuesRingWrites
        database = storage.database
        liveDirectory = storage.liveDirectory
        live = try storeFactory(liveDirectory)
        ringDirectory = storage.ringDirectory
        try database.queue.write { db in
            try db.execute(sql: "CREATE TABLE IF NOT EXISTS capture_progress (device TEXT PRIMARY KEY, next_sequence TEXT NOT NULL)")
            try db.execute(sql: "CREATE TABLE IF NOT EXISTS capture_overflow (device TEXT PRIMARY KEY, dropped TEXT NOT NULL)")
        }
    }
    func appendLive(_ frame: CapturedFrame) throws {
        let heatCost = HeatActivity.begin(); defer { HeatActivity.end("audio_write", heatCost) } // CPU per step (cloud-only audit)
        do { try live.append(frame) }
        catch {
            // Closing always releases the failed handle, even for sticky timer errors. If closing cannot make the
            // old file durable either, the new frame is still kept, then the failure is reported: swallowing it
            // would hide unsaved live audio from the session's storage-failure path.
            var unsaved: Error?
            do { try live.close() } catch { unsaved = error }
            live = try storeFactory(liveDirectory)
            try live.append(frame)
            if let unsaved { throw unsaved }
        }
    }
    /// With `queuesRingWrites`, queues the frame and returns; a failed write is thrown by a later `appendRing` or
    /// `flushRing`, and the frames queued after it are not written (the read stops before its cursor passes them).
    func appendRing(_ frame: CapturedFrame) throws {
        guard queuesRingWrites else { return try onRingLane { try writeRing(frame) } }
        if let ringFailure { throw ringFailure }
        let epoch = ringReadEpoch
        ringLane.async { [self] in
            guard ringFailure == nil else { return }
            do { try writeRing(frame) } catch { noteRingFailure(error, read: epoch) }
        }
    }
    /// Ring owner only.
    private func writeRing(_ frame: CapturedFrame) throws {
        let heatCost = HeatActivity.begin(); defer { HeatActivity.end("audio_write", heatCost) } // CPU per step (cloud-only audit)
        do {
            if ring == nil { ring = try storeFactory(ringDirectory) }
            try ring!.append(frame)
        } catch {
            retireRing(); ring = try storeFactory(ringDirectory)
            try ring!.append(frame)
        }
    }
    /// Runs `body` as the ring owner, after every frame queued before it.
    private func onRingLane<T>(_ body: () throws -> T) rethrows -> T {
        try ringLane.sync(execute: body)
    }
    /// Atomically publish bounded READ batches in the capture format. Filename ranges
    /// are the durable record identities; a receipt cannot commit ahead of its audio.
    /// Replay may change the READ size, so subtract existing ranges record by record.
    func storeCustodyRecords(_ records: [CustodyCaptureRecord], device: UUID, ringID: UInt64) throws -> [CapturedFrame] {
        let heatCost = HeatActivity.begin(); defer { HeatActivity.end("audio_write", heatCost) } // CPU per step (cloud-only audit)
        guard let firstRecord = records.first, let lastRecord = records.last, records.count <= 128,
              lastRecord.sequence < UInt64.max,
              records.enumerated().allSatisfy({ $0.element.sequence == firstRecord.sequence + UInt64($0.offset) }) else { throw WireError.invalidValue }
        let prefix = "-custody-\(device.uuidString)-\(ringID)-"
        if custodyFiles[prefix] == nil {
            let files = try FileManager.default.contentsOfDirectory(at: ringDirectory, includingPropertiesForKeys: nil)
            custodyFiles[prefix] = try files.filter { $0.lastPathComponent.contains(prefix) && $0.pathExtension == "opuslog" }.map { url in
                guard let marker = url.lastPathComponent.range(of: prefix) else { throw WireError.invalidValue }
                let components = url.deletingPathExtension().lastPathComponent[marker.upperBound...].split(separator: "-")
                guard components.count == 2, let start = UInt64(components[0]), let end = UInt64(components[1]), start < end else { throw WireError.invalidValue }
                return (start..<end, url)
            }
        }
        let requested = firstRecord.sequence..<(lastRecord.sequence + 1)
        let existing = (custodyFiles[prefix] ?? []).filter { $0.range.overlaps(requested) }
        let saved = existing.map(\.range)
        for file in existing {
            // A previous attempt may have renamed but failed its final durability barrier.
            let handle = try FileHandle(forWritingTo: file.url)
            do { try synchronizeRetiredRing(handle); try handle.close() }
            catch { try? handle.close(); throw error }
        }
        var inserted: [CapturedFrame] = [], run: [CustodyCaptureRecord] = []
        func publish() throws {
            guard let first = run.first, let last = run.last else { return }
            let url = ringDirectory.appendingPathComponent("\(first.timestamp)" + prefix + "\(first.sequence)-\(last.sequence + 1).opuslog")
            let temporary = ringDirectory.appendingPathComponent(".custody-\(UUID().uuidString).tmp")
            defer { try? FileManager.default.removeItem(at: temporary) }
            var bytes = CaptureStore.magic
            bytes.appendInteger(CaptureStore.version); bytes.append(OmiGATT.cv1Codec); bytes.appendInteger(first.timestamp)
            for record in run {
                for frame in record.frames {
                    bytes.appendInteger(frame.arrivalUnixMilliseconds); bytes.appendInteger(frame.packetID)
                    bytes.appendInteger(frame.lastPacketID); bytes.appendInteger(frame.streamID); bytes.append(frame.source.rawValue)
                    bytes.appendInteger(UInt32(frame.opus.count)); bytes.append(frame.opus)
                }
            }
            try bytes.write(to: temporary, options: .completeFileProtectionUntilFirstUserAuthentication)
            let handle = try FileHandle(forWritingTo: temporary)
            do { try synchronizeRetiredRing(handle); try handle.close() }
            catch { try? handle.close(); throw error }
            try FileManager.default.moveItem(at: temporary, to: url)
            custodyFiles[prefix, default: []].append((first.sequence..<(last.sequence + 1), url))
            try synchronizeRingDirectory()
            CaptureStore.noteCreatedFile(url)
            NotificationCenter.default.post(name: CaptureStore.didCloseFile, object: url)
            inserted += run.flatMap(\.frames); run.removeAll()
        }
        for record in records {
            if saved.contains(where: { $0.contains(record.sequence) }) { try publish() }
            else { run.append(record) }
        }
        try publish()
        try synchronizeRingDirectory()
        for file in existing {
            CaptureStore.noteCreatedFile(file.url)
            NotificationCenter.default.post(name: CaptureStore.didCloseFile, object: file.url)
        }
        return inserted
    }
    private func synchronizeRingDirectory() throws {
        let descriptor = open(ringDirectory.path, O_RDONLY)
        guard descriptor >= 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { Darwin.close(descriptor) }
        guard fsync(descriptor) == 0 else { throw CocoaError(.fileWriteUnknown) }
    }
    func flushLive() throws {
        do { try live.flush() }
        catch {
            try? live.close()
            // Reopen so a later real capture can continue, then surface the durability failure:
            // swallowing it would hide unsaved live audio from the session's storage-failure path.
            live = try storeFactory(liveDirectory)
            throw error
        }
    }
    func closeLive() throws {
        do { try live.close() }
        catch {
            // The closed file was still published to observers. Reopen the writer before
            // surfacing its durability failure so a later real capture can continue.
            live = try storeFactory(liveDirectory)
            throw error
        }
        live = try storeFactory(liveDirectory)
    }
    func prepareLive() throws {
        do { try live.flush() }
        catch { try live.close(); live = try storeFactory(liveDirectory) }
        try probe(directory: liveDirectory, byteCount: 1)
    }
    private func retireRing() {
        guard let ring else { return }
        do { try ring.close() }
        catch { pendingRingFiles.formUnion(ring.segmentURLs()) }
        self.ring = nil
    }
    func prepareRing(byteCount: Int) throws {
        try onRingLane {
            // A new read starts clean: the failed store is retired below, as an inline failure's was. The old read's
            // failure stays in `failedReads`, so a checkpoint of it still queued elsewhere cannot pass its frames.
            ringFailureLock.lock()
            // Never pruned: entries come only from real write failures, and a checkpoint of any of those reads may
            // still be queued.
            ringFailureValue = nil; epochValue += 1
            ringFailureLock.unlock()
            if ring == nil { ring = try storeFactory(ringDirectory) }
            do { try ring!.flush() }
            catch { retireRing(); ring = try storeFactory(ringDirectory) }
            try synchronizeRing()
        }
        try probe(directory: ringDirectory, byteCount: byteCount)
    }
    /// Plain free space is a quick file-system read. "Important usage" capacity also counts space iOS could
    /// purge and asks the CacheDelete service, which can stall the main thread for seconds. Space that is
    /// already free is usable, so ask the slower question only when the disk is nearly full.
    static let ampleFreeSpace: Int64 = 1 << 30
    static func volumeCapacity(_ directory: URL) throws -> Int64? {
        if let free = try directory.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity,
           Int64(free) >= ampleFreeSpace {
            return Int64(free)
        }
        let values = try directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        return values.volumeAvailableCapacityForImportantUsage ?? values.volumeAvailableCapacity.map(Int64.init)
    }
    private func probe(directory: URL, byteCount: Int) throws {
        // Unknown capacity cannot prove that a destructive READ's entire batch will fit.
        guard let available = try availableCapacity(directory), available >= Int64(byteCount) else {
            throw CocoaError(.fileWriteOutOfSpace)
        }
        let url = directory.appendingPathComponent(".storage-probe-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data([0]).write(to: url)
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.synchronize()
    }
    /// Waits for every ring frame queued before it, then makes them durable. Throws a queued write's failure.
    func flushRing() throws {
        try onRingLane {
            if let ringFailure { throw ringFailure }
            try synchronizeRing()
        }
    }
    func flushRing(readEpoch epoch: Int) throws {
        try onRingLane {
            ringFailureLock.lock(); let failed = failedReads[epoch] ?? ringFailureValue; ringFailureLock.unlock()
            if let failed { throw failed }
            try synchronizeRing()
        }
    }
    /// Ring owner only.
    private func synchronizeRing() throws {
        let heatCost = HeatActivity.begin(); defer { HeatActivity.end("audio_write", heatCost) } // CPU per step (cloud-only audit)
        // Reopening a writer cannot erase an old file's failed durability barrier.
        for url in pendingRingFiles {
            let handle = try FileHandle(forWritingTo: url)
            do { try synchronizeRetiredRing(handle); try handle.close() }
            catch { try? handle.close(); throw error }
        }
        try ring?.flush()
        pendingRingFiles.removeAll()
    }
    func droppedCount(for device: UUID) throws -> UInt64? {
        try database.queue.read { db in
            guard let value = try String.fetchOne(db, sql: "SELECT dropped FROM capture_overflow WHERE device = ?", arguments: [device.uuidString]) else { return nil }
            guard let count = UInt64(value) else { throw WireError.invalidValue }; return count
        }
    }
    func saveDroppedCount(_ count: UInt64, for device: UUID) throws {
        try database.queue.write { try writeDroppedCount(count, for: device, in: $0) }
    }
    private func writeDroppedCount(_ count: UInt64, for device: UUID, in db: Database) throws {
        try db.execute(sql: "INSERT INTO capture_overflow(device,dropped) VALUES(?,?) ON CONFLICT(device) DO UPDATE SET dropped=excluded.dropped",
                       arguments: [device.uuidString, String(count)])
    }
    func cursor(for device: UUID) throws -> UInt64? {
        try database.queue.read { db in
            if let value = try String.fetchOne(db, sql: "SELECT next_sequence FROM capture_progress WHERE device = ?", arguments: [device.uuidString]) {
                guard let number = UInt64(value) else { throw WireError.invalidValue }; return number
            }
            return nil
        }
    }
    func saveCursor(_ cursor: UInt64, for device: UUID) throws {
        try saveRingCheckpoint(cursor: cursor, dropped: nil, for: device)
    }
    func saveRingCheckpoint(cursor: UInt64, dropped: UInt64?, for device: UUID) throws {
        try database.queue.write { db in
            if let dropped { try writeDroppedCount(dropped, for: device, in: db) }
            try db.execute(sql: "INSERT INTO capture_progress(device,next_sequence) VALUES(?,?) ON CONFLICT(device) DO UPDATE SET next_sequence=excluded.next_sequence",
                           arguments: [device.uuidString, String(cursor)])
        }
    }
    func saveMicSleep(_ span: MicSleepSpan) throws { try MicSleepStore.save(span, database: database) }
    func micSleeps(from lower: UInt64, to upper: UInt64) throws -> [MicSleepSpan] {
        try MicSleepStore.spans(database: database, from: lower, to: upper)
    }
    func record(_ event: CaptureEvent) throws { try database.record(event) }
    func recordDiagnostic(_ event: CaptureEvent, onFailure: @escaping (Error) -> Void) {
        database.enqueueCaptureEvent(event, onFailure: onFailure)
    }
    /// R50's durable hard boundary also applies to late/offline transcript drains.
    func newConversation(at milliseconds: UInt64) throws {
        guard milliseconds <= UInt64(Int64.max) else { throw WireError.invalidValue }
        try database.queue.write { db in
            try db.execute(sql: "INSERT INTO conversation_separation(uid,at_time) VALUES(?,?)",
                           arguments: [UUID().uuidString, Int64(milliseconds)])
            let builder = ConversationBuilder(store: ProcessingStore(database: database), coverage: { _ in nil })
            try builder.rebuildAll(db, preserveExistingAutomaticTemplateEligibility: true)
        }
    }
    func bookmark(at milliseconds: UInt64, label: String) throws {
        try database.queue.write { db in
            try CaptureBookmarkStore.add(db, at: milliseconds, label: label)
        }
    }
}

final class MainCaptureScheduler: CaptureScheduler {
    var now: UInt64 { UInt64(max(0, Date().timeIntervalSince1970 * 1000)) }
    var uptime: UInt64 { DispatchTime.now().uptimeNanoseconds / 1_000_000 }
    /// CLOCK_MONOTONIC on Apple platforms continues while the system is asleep (unlike `uptime`).
    var continuousTime: UInt64 { clock_gettime_nsec_np(CLOCK_MONOTONIC) / 1_000_000 }
    func after(_ seconds: TimeInterval, _ action: @escaping () -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { HeatTelemetry.observeBurst(.timer, action) }
    }
}
