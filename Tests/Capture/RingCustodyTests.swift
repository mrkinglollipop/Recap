import XCTest
import Combine
import UIKit
import GRDB
@testable import Recap

/// Models the actual 3.0.24 contract: READ retains, ADVANCE_ID reclaims idempotently.
private final class CustodyPendant {
    let transport = ScriptedTransport()
    var ringID: UInt64 = 0x0102030405060708
    var readSequence: UInt64 = 4
    var records: [Data] = []
    var legacy = false
    var dropConfirm = false
    var failNegotiation = false
    var truncateRead = false
    var dropDone = false
    /// Answers nothing on the storage channel, like a pendant whose storage sync has stopped.
    var silent = false
    var dropReadResponse = false
    var doneStatus: UInt8 = 0
    var readResponseStartOffset: UInt64 = 0
    var confirmations = 0
    var reads = 0
    var infos = 0
    /// The pendant's lifetime count of records it overwrote before they were read.
    var dropped: UInt64 = 0
    /// Records the ring holds; the real pendant reports its whole SD card.
    var capacity: UInt32 = 1000
    var beforeConfirm: (() -> Void)?
    var beforeRead: (() -> Void)?
    init() {
        transport.onWrite = { [unowned self] data, characteristic in
            guard characteristic == OmiGATT.storageControl, !silent else { return }
            switch data[0] {
            case 0x10: infos += 1; info()
            case 0x14: send(Data([1, 0, failNegotiation ? 1 : 15]))
            case 0x11:
                reads += 1; beforeRead?()
                let start: UInt64 = try! data.integer(at: 1, bigEndian: true)
                let count: UInt32 = try! data.integer(at: 9, bigEndian: true)
                if dropReadResponse { return }
                var begin = Data([5]); begin.appendInteger(start + readResponseStartOffset, bigEndian: true); begin.appendInteger(count, bigEndian: true); send(begin)
                if readResponseStartOffset != 0 { return }
                let offset = Int(start - 4)
                var payload = records[offset..<(offset + Int(count))].reduce(Data(), +)
                if truncateRead { payload.removeLast() }
                // Deliberately cross both BLE and record boundaries.
                for index in stride(from: 0, to: payload.count, by: 173) {
                    send(Data([3]) + payload.subdata(in: index..<min(index + 173, payload.count)))
                }
                let next = start + UInt64(count)
                if legacy { readSequence = next } // Old TX completion is destructive.
                if !dropDone { var done = Data([4, doneStatus]); done.appendInteger(next, bigEndian: true); send(done) }
            case 0x15:
                confirmations += 1; beforeConfirm?()
                if dropConfirm { return }
                let identity: UInt64 = try! data.integer(at: 1, bigEndian: true)
                let next: UInt64 = try! data.integer(at: 9, bigEndian: true)
                guard identity == ringID else { send(Data([1, 11])); return }
                readSequence = max(readSequence, next); send(Data([1, 0]))
            default: break
            }
        }
    }
    func send(_ data: Data) { transport.emit(.value(OmiGATT.storageControl, data)) }
    func info() {
        var data = Data([2]); data.appendInteger(readSequence, bigEndian: true)
        data.appendInteger(UInt64(4 + records.count), bigEndian: true)
        data.appendInteger(capacity, bigEndian: true); data.appendInteger(dropped, bigEndian: true)
        data.appendInteger(UInt16(444), bigEndian: true)
        if !legacy { data.append(contentsOf: [15, 1]); data.appendInteger(ringID, bigEndian: true) }
        send(data)
    }
    static func record(_ value: UInt8 = 1, timestamp: UInt32 = 1_800_000_000) -> Data {
        var data = Data(); data.appendInteger(timestamp, bigEndian: true)
        data.append(contentsOf: [2, 0x98, value, 2, 0x98, value + 1])
        data.append(Data(repeating: 0, count: 444 - data.count)); return data
    }
}

final class RingCustodyTests: XCTestCase {
    private let device = UUID(uuidString: "22222222-2222-2222-2222-222222222222")!
    private var sessions: [CaptureSession] = []
    private var roots: [URL] = []
    override func tearDown() {
        sessions.removeAll()
        for root in roots { try? FileManager.default.removeItem(at: root) }
        roots.removeAll()
    }
    private func root() -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        roots.append(url); return url
    }
    @discardableResult
    private func connect(_ pendant: CustodyPendant, persistence: CapturePersistence, version: String = "3.0.24", clock: ManualScheduler = ManualScheduler(),
                         pauses: CapturePauseStore? = nil, batterySaver: Bool = false, battery: Bool = false,
                         timeSync: Bool = false, clockAckDelay: UInt64 = 0,
                         defaults: UserDefaults = UserDefaults(suiteName: "RingCustody.\(UUID().uuidString)")!,
                         appState: @escaping () -> String = { "unknown" }) -> CaptureSession {
        defaults.set(batterySaver, forKey: SyncOnlyCapture.preference)
        let session = CaptureSession(transport: pendant.transport, persistence: persistence, scheduler: clock, preferences: defaults,
                                     appState: appState, pauses: pauses)
        sessions.append(session)
        session.start(); pendant.transport.emit(.power(true)); session.select(device)
        link(pendant, version: version, battery: battery, timeSync: timeSync, clockAck: { if clockAckDelay > 0 { clock.advance(clockAckDelay) } })
        return session
    }
    /// One connection of an existing session: discovery, firmware, storage.
    private func link(_ pendant: CustodyPendant, version: String = "3.0.24", battery: Bool = false, timeSync: Bool = false,
                      clockAck: () -> Void = {}) {
        pendant.transport.emit(.connected(device))
        pendant.transport.emit(.characteristics(timeSync ? [OmiGATT.timeWrite, OmiGATT.audioData, OmiGATT.firmware]
                                                         : [OmiGATT.audioData, OmiGATT.firmware], primary: true))
        if timeSync { clockAck(); pendant.transport.emit(.written(OmiGATT.timeWrite)) }
        pendant.transport.emit(.value(OmiGATT.firmware, Data(version.utf8)))
        pendant.transport.emit(.characteristics(battery ? [OmiGATT.storageControl, OmiGATT.battery] : [OmiGATT.storageControl], primary: false))
        pendant.transport.emit(.subscribed(OmiGATT.storageControl))
    }
    private func frames(_ directory: URL) throws -> [CapturedFrame] {
        try RecapStorage.audioFiles(directory).filter { $0.pathExtension == "opuslog" }.flatMap { url in
            let reader = try CaptureFileReader(url: url)
            var frames: [CapturedFrame] = []
            while let frame = try reader.next() { frames.append(frame) }
            return frames
        }
    }
    /// A real pause table holding one "until I resume" pause that began a minute before `clock.now` and is still open.
    private func openPause(_ clock: ManualScheduler) throws -> CapturePauseStore {
        let pauses = try pauseStore()
        XCTAssertNotNil(try pauses.pause(length: .untilResume, source: .app, now: clock.now - 60_000))
        return pauses
    }
    /// A real, empty pause table.
    private func pauseStore() throws -> CapturePauseStore {
        let directory = root(); try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return try CapturePauseStore(database: try RecapDatabase(path: directory.appendingPathComponent("recap.sqlite").path))
    }
    func testVersionGateAndExactCustodyWire() throws {
        for version in ["3.0.20", "3.0.21", "3.0.23", "3.0.24-beta", "3.0.24.1", "garbage"] {
            XCTAssertFalse(RingProtocol.supportsCustody(firmware: version), version)
        }
        for version in ["3.0.24", "3.0.25", "3.1.0", "4.0.0"] { XCTAssertTrue(RingProtocol.supportsCustody(firmware: version)) }
        XCTAssertEqual(RingProtocol.enableCustody(), Data([0x14, 1, 15]))
        XCTAssertEqual(RingProtocol.confirm(ringID: 0x0102030405060708, next: 9), Data([0x15,1,2,3,4,5,6,7,8,0,0,0,0,0,0,0,9]))
        let pendant = CustodyPendant()
        var replies: [Data] = []
        pendant.transport.onEvent = { event in
            if case .value(_, let bytes) = event { replies.append(bytes) }
        }
        pendant.info()
        let bytes = try XCTUnwrap(replies.first)
        XCTAssertNoThrow(try RingProtocol.decode(bytes, custody: true))
        XCTAssertThrowsError(try RingProtocol.decode(bytes))
        var missingID = bytes; missingID.replaceSubrange(33..<41, with: Data(repeating: 0, count: 8))
        XCTAssertThrowsError(try RingProtocol.decode(missingID, custody: true))
        XCTAssertThrowsError(try RingProtocol.decode(Data([1, 0, 15])))
        XCTAssertEqual(try RingProtocol.decode(Data([1, 0, 15]), custody: true), .custodyEnabled(status: 0, capabilities: 15))
    }
    func testConfirmOnlyAfterRealCaptureFileFsyncAndDirectoryPublication() throws {
        let pendant = CustodyPendant(); pendant.records = [CustodyPendant.record()]
        let directory = root(); var synchronized = 0
        let disk = try DiskCapturePersistence(directory: directory, synchronizeRetiredRing: { handle in
            try handle.synchronize(); synchronized += 1
            XCTAssertEqual(pendant.confirmations, 0)
        })
        pendant.beforeConfirm = {
            XCTAssertGreaterThan(synchronized, 0)
            XCTAssertEqual(try? self.frames(directory).map(\.opus), [Data([0x98,1]), Data([0x98,2])])
        }
        connect(pendant, persistence: disk)
        XCTAssertEqual(pendant.readSequence, 5); XCTAssertEqual(pendant.confirmations, 1)
        XCTAssertFalse(pendant.transport.writes.contains { $0.1.first == 0x12 })
    }
    func testCrashAfterDurableWriteBeforeConfirmResendsAndDedupesEvenWithLargerRead() throws {
        let directory = root()
        let first = CustodyPendant(); first.records = [CustodyPendant.record()]; first.dropConfirm = true
        connect(first, persistence: try DiskCapturePersistence(directory: directory))
        XCTAssertEqual(first.readSequence, 4); XCTAssertEqual(try frames(directory).count, 2)
        // A fresh session and persistence object model process loss. The pendant retains the record,
        // and adds another before recovery, changing the batch range without changing record identity.
        let second = CustodyPendant(); second.records = first.records + [CustodyPendant.record(3)]
        connect(second, persistence: try DiskCapturePersistence(directory: directory))
        XCTAssertEqual(second.reads, 1); XCTAssertEqual(second.readSequence, 6)
        XCTAssertEqual(try frames(directory).count, 4)
        XCTAssertEqual(Set(try frames(directory).map(\.opus)), Set([1,2,3,4].map { Data([0x98, UInt8($0)]) }))
        second.transport.write(RingProtocol.confirm(ringID: second.ringID, next: 6), to: OmiGATT.storageControl)
        XCTAssertEqual(second.readSequence, 6); XCTAssertEqual(try frames(directory).count, 4)
    }
    func testCrashBeforeAnyWriteKeepsAudioOnPendantAndRetryRecovers() {
        let first = CustodyPendant(); first.records = [CustodyPendant.record()]
        let failed = MemoryPersistence(); failed.failRingAppend = true
        connect(first, persistence: failed)
        XCTAssertEqual(first.readSequence, 4); XCTAssertEqual(first.confirmations, 0)
        let second = CustodyPendant(); second.records = first.records
        let recovered = MemoryPersistence(); connect(second, persistence: recovered)
        XCTAssertEqual(second.readSequence, 5); XCTAssertEqual(recovered.ring.count, 2)
    }
    func testFsyncFailureNeverConfirmsAndFreshProcessCanRecover() throws {
        let directory = root(); var failSync = true
        let disk = try DiskCapturePersistence(directory: directory, synchronizeRetiredRing: { handle in
            if failSync { throw CocoaError(.fileWriteUnknown) }; try handle.synchronize()
        })
        let pendant = CustodyPendant(); pendant.records = [CustodyPendant.record()]
        connect(pendant, persistence: disk)
        XCTAssertEqual(pendant.confirmations, 0); XCTAssertEqual(pendant.readSequence, 4)
        XCTAssertEqual(try frames(directory).count, 0)
        failSync = false
        let recovered = CustodyPendant(); recovered.records = pendant.records
        connect(recovered, persistence: try DiskCapturePersistence(directory: directory))
        XCTAssertEqual(try frames(directory).count, 2); XCTAssertEqual(recovered.readSequence, 5)
    }
    func testSameSequenceInNewRingIncarnationIsNotDeduped() throws {
        let directory = root(); let first = CustodyPendant(); first.records = [CustodyPendant.record()]
        connect(first, persistence: try DiskCapturePersistence(directory: directory))
        let second = CustodyPendant(); second.ringID += 1; second.records = [CustodyPendant.record(7)]
        connect(second, persistence: try DiskCapturePersistence(directory: directory))
        XCTAssertEqual(try frames(directory).count, 4); XCTAssertEqual(second.readSequence, 5)
    }
    func testConnectedStorageNegotiatesBeforeAudioAndPollRecoversAcrossDisconnect() {
        let pendant = CustodyPendant(); let memory = MemoryPersistence(); let clock = ManualScheduler()
        connect(pendant, persistence: memory, clock: clock)
        let commands = pendant.transport.commands
        XCTAssertLessThan(commands.firstIndex(of: "write:\(OmiGATT.storageControl)")!, commands.firstIndex(of: "subscribe:\(OmiGATT.audioData)")!)
        XCTAssertTrue(pendant.transport.writes.contains { $0.1 == RingProtocol.enableCustody() })
        pendant.records = [CustodyPendant.record()]
        pendant.transport.emit(.value(OmiGATT.audioData, Data([1,0,0,0x98,1])))
        XCTAssertTrue(memory.live.isEmpty) // The retained ring is the canonical connected copy.
        clock.advance(10_000)
        XCTAssertEqual(memory.ring.count, 2); XCTAssertEqual(pendant.readSequence, 5)
        pendant.transport.emit(.disconnected("brief range loss"))
        let reconnected = CustodyPendant(); reconnected.records = pendant.records + [CustodyPendant.record(3)]; reconnected.readSequence = 5
        connect(reconnected, persistence: memory)
        XCTAssertEqual(memory.ring.count, 4); XCTAssertEqual(reconnected.readSequence, 6)
        XCTAssertTrue(reconnected.transport.writes.contains { $0.1 == RingProtocol.enableCustody() })
    }
    /// Streaming: each poll finds only the last seconds of audio unread, all in one read. That is no backlog, so the
    /// pendant-backlog close hold is not set and conversations close under the usual rules while the pendant streams.
    func testStreamingTailThatFitsOneReadIsNotABacklog() {
        let pendant = CustodyPendant(); let memory = MemoryPersistence(); let clock = ManualScheduler()
        pendant.records = [CustodyPendant.record()]
        connect(pendant, persistence: memory, clock: clock)
        XCTAssertNil(memory.backlogFirstSeen)
        XCTAssertEqual(memory.tailFrom, clock.now, "an empty ring: the phone holds everything up to this INFO")
        // Ten seconds of streaming arrive; the poll's INFO sees them and the read is still in flight.
        pendant.records += (0..<100).map { _ in CustodyPendant.record(5) }
        pendant.dropReadResponse = true
        clock.advance(10_000)
        XCTAssertTrue(pendant.transport.writes.contains { $0.1 == RingProtocol.read(start: 5, count: 100) })
        XCTAssertNil(memory.backlogFirstSeen, "a tail that one read takes holds no close")
        XCTAssertEqual(memory.tailFrom, clock.now - 10_000, "closes wait at the last INFO whose audio is on the phone")
    }
    /// A read fails on a live connection after earlier reads succeeded (a few speech records, then the mic slept, so no
    /// later poll moves the tail). The failure holds closes, the hold stays through every retry (each retry's read
    /// counts as a first read), and it ends once a read persists the records.
    func testFailedStreamingReadHoldsThroughRetriesUntilPersisted() {
        let memory = MemoryPersistence(); let clock = ManualScheduler()
        let pendant = CustodyPendant(); pendant.records = [CustodyPendant.record()]
        connect(pendant, persistence: memory, clock: clock)
        XCTAssertNil(memory.backlogFirstSeen)
        pendant.records += (0..<3).map { _ in CustodyPendant.record(5) }
        pendant.dropReadResponse = true
        clock.advance(10_000)
        XCTAssertEqual(pendant.reads, 2)
        XCTAssertNil(memory.backlogFirstSeen, "a streaming read holds nothing while it is healthy")
        clock.advance(15_000)
        let failed = clock.now
        XCTAssertEqual(memory.backlogFirstSeen, failed, "the read timed out with its records unread")
        clock.advance(30_000)
        XCTAssertEqual(pendant.reads, 3, "the retry reads again")
        clock.advance(15_000)
        XCTAssertEqual(memory.backlogFirstSeen, failed, "the hold keeps its first start through failed retries")
        pendant.dropReadResponse = false
        clock.advance(60_000)
        XCTAssertEqual(pendant.reads, 4)
        XCTAssertNil(memory.backlogFirstSeen, "the records are persisted, so the hold ends")
        XCTAssertEqual(memory.tailFrom, clock.now)
    }
    /// After a reconnect the few unread records can hold audio from minutes ago (recorded while away, or before the mic
    /// slept), and the record count says nothing about their age. The drop's hold stays through the first read and ends
    /// only once its records are persisted; then the tail is that INFO's time, never one estimated from the count.
    func testReconnectHoldsCloseUntilItsFirstReadIsPersisted() {
        let memory = MemoryPersistence(); let clock = ManualScheduler()
        let pendant = CustodyPendant()
        connect(pendant, persistence: memory, clock: clock)
        XCTAssertNil(memory.backlogFirstSeen)
        clock.advance(1_000)
        let dropped = clock.now
        pendant.transport.emit(.disconnected("range loss"))
        XCTAssertEqual(memory.backlogFirstSeen, dropped)
        clock.advance(300_000)
        // Three records recorded while away, then the mic slept: well within one read.
        let reconnected = CustodyPendant(); reconnected.records = (0..<3).map { _ in CustodyPendant.record(5) }
        var seen: [UInt64?] = []
        reconnected.beforeRead = { seen.append(memory.backlogFirstSeen); seen.append(memory.tailFrom) }
        let info = clock.now
        connect(reconnected, persistence: memory, clock: clock)
        XCTAssertEqual(reconnected.reads, 1)
        XCTAssertEqual(seen, [dropped, nil], "while the read is in flight the hold stands; the drop cleared the old connection's tail")
        XCTAssertNil(memory.backlogFirstSeen, "the read persisted, so the hold ends")
        XCTAssertEqual(memory.tailFrom, info)

        // The same records arriving on a first read with nothing held still hold until persisted.
        let fresh = MemoryPersistence(); let late = CustodyPendant(); late.records = reconnected.records; late.dropReadResponse = true
        connect(late, persistence: fresh, clock: clock)
        XCTAssertEqual(fresh.backlogFirstSeen, clock.now, "a connection's first read holds: no tail bounds its records yet")
        XCTAssertNil(fresh.tailFrom)
    }
    /// Custody firmware: the storage status notification never sets the backlog hold (its count's units and cadence are
    /// unknown, and it re-armed the hold right after an INFO cleared it); the ring INFO decides. Legacy keeps it.
    func testStorageStatusNotificationSetsNoHoldOnCustodyFirmware() {
        for legacy in [false, true] {
            let pendant = CustodyPendant(); pendant.legacy = legacy
            let memory = MemoryPersistence(); let clock = ManualScheduler()
            connect(pendant, persistence: memory, version: legacy ? "3.0.21" : "3.0.24", clock: clock)
            XCTAssertNil(memory.backlogFirstSeen, "legacy \(legacy)")
            var status = Data()
            for value: UInt32 in [4_000, 500, 1_000_000, 1] { status.appendInteger(value) }
            pendant.transport.emit(.value(OmiGATT.storageStatus, status))
            XCTAssertEqual(memory.backlogFirstSeen, legacy ? clock.now : nil, "legacy \(legacy)")
        }
    }
    /// A real backlog (more than one read) holds closes from its first sighting. Later reads keep that start, so the
    /// 2-hour cap counts from it, and the hold ends once the rest fits in one read.
    func testRealBacklogKeepsItsFirstStartAcrossReads() {
        for legacy in [false, true] {
            let pendant = CustodyPendant(); pendant.legacy = legacy
            pendant.records = (0..<300).map { _ in CustodyPendant.record() }
            let memory = MemoryPersistence(); let clock = ManualScheduler(); let start = clock.now
            var seen: [UInt64?] = []
            pendant.beforeRead = { seen.append(memory.backlogFirstSeen); clock.now += 60_000 }
            connect(pendant, persistence: memory, version: legacy ? "3.0.21" : "3.0.24", clock: clock)
            XCTAssertEqual(seen, [start, start, start], "legacy \(legacy): 300, then 172 unread hold from the first read; the last 44 hold until persisted")
            XCTAssertNil(memory.backlogFirstSeen, "legacy \(legacy)")
            XCTAssertEqual(pendant.reads, 3, "legacy \(legacy)")
        }
    }
    func testCustodyLiveMetricsStayAtFiftyFPSWithoutDuplicatingStoredAudio() {
        let pendant = CustodyPendant(); let memory = MemoryPersistence(); let clock = ManualScheduler()
        let session = connect(pendant, persistence: memory, clock: clock)
        pendant.transport.emit(.subscribed(OmiGATT.audioData))
        for id in UInt16(1)...UInt16(200) {
            var bytes = Data(); bytes.appendInteger(id); bytes.append(contentsOf: [0, 0x98, 1])
            pendant.transport.emit(.value(OmiGATT.audioData, bytes)); clock.advance(20)
            if id % 50 == 0 { XCTAssertTrue((45...55).contains(session.fps), "fps \(session.fps)") }
        }
        XCTAssertLessThan(clock.now - (session.lastPacket ?? 0), 1000)
        XCTAssertTrue(memory.live.isEmpty); XCTAssertTrue(memory.ring.isEmpty)
        XCTAssertEqual(session.framesToday, 0) // Count canonical frames only when recovered durably.
        XCTAssertEqual(session.state, "Capturing"); XCTAssertEqual(session.gapCount, 0)
        pendant.records = [CustodyPendant.record()]; session.syncNow()
        XCTAssertEqual(memory.ring.count, 2); XCTAssertEqual(session.framesToday, 2)
    }
    func testIncompleteCapabilitiesNeverSubscribeOrRead() {
        let pendant = CustodyPendant(); pendant.failNegotiation = true; pendant.records = [CustodyPendant.record()]
        connect(pendant, persistence: MemoryPersistence())
        XCTAssertEqual(pendant.reads, 0); XCTAssertEqual(pendant.confirmations, 0)
        XCTAssertFalse(pendant.transport.commands.contains("subscribe:\(OmiGATT.audioData)"))
    }
    func testTruncatedCustodyBatchCannotConfirmOrPublish() throws {
        let directory = root(); let pendant = CustodyPendant()
        pendant.records = [CustodyPendant.record()]; pendant.truncateRead = true
        connect(pendant, persistence: try DiskCapturePersistence(directory: directory))
        XCTAssertEqual(pendant.confirmations, 0); XCTAssertEqual(pendant.readSequence, 4)
        XCTAssertTrue(try frames(directory).isEmpty)
    }
    func testDisconnectBeforeDoneDiscardsOnlyMemoryAndPendantResends() throws {
        let directory = root(); let first = CustodyPendant()
        first.records = [CustodyPendant.record()]; first.dropDone = true
        connect(first, persistence: try DiskCapturePersistence(directory: directory))
        first.transport.emit(.disconnected("crash before DONE"))
        XCTAssertEqual(first.confirmations, 0); XCTAssertEqual(first.readSequence, 4)
        XCTAssertTrue(try frames(directory).isEmpty)
        let recovered = CustodyPendant(); recovered.records = first.records
        connect(recovered, persistence: try DiskCapturePersistence(directory: directory))
        XCTAssertEqual(recovered.readSequence, 5); XCTAssertEqual(try frames(directory).count, 2)
    }
    func testRestoredCustodyConnectionDoesNotPersistLiveBeforeFreshFirmwareRead() {
        let pendant = CustodyPendant(); pendant.records = [CustodyPendant.record()]
        let memory = MemoryPersistence(); let clock = ManualScheduler()
        let defaults = UserDefaults(suiteName: "RingRestore.\(UUID().uuidString)")!
        defaults.set(device.uuidString, forKey: "capture.device"); defaults.set(true, forKey: "capture.intent")
        defaults.set("3.0.24", forKey: "capture.firmware.\(device)")
        let session = CaptureSession(transport: pendant.transport, persistence: memory, scheduler: clock, preferences: defaults)
        sessions.append(session); session.start(); pendant.transport.emit(.restored(device, connected: true))
        pendant.transport.emit(.value(OmiGATT.audioData, Data([1,0,0,0x98,1])))
        clock.advance(100); XCTAssertTrue(memory.live.isEmpty)
        pendant.transport.emit(.power(true))
        pendant.transport.emit(.characteristics([OmiGATT.audioData, OmiGATT.firmware], primary: true))
        pendant.transport.emit(.value(OmiGATT.firmware, Data("3.0.24".utf8)))
        pendant.transport.emit(.characteristics([OmiGATT.storageControl], primary: false))
        pendant.transport.emit(.subscribed(OmiGATT.storageControl))
        XCTAssertEqual(memory.ring.count, 2); XCTAssertTrue(memory.live.isEmpty)
    }
    func testLegacyPendantStillUsesDestructiveReadAndUnscopedAdvance() {
        let pendant = CustodyPendant(); pendant.legacy = true; pendant.records = [CustodyPendant.record()]
        let memory = MemoryPersistence(); connect(pendant, persistence: memory, version: "3.0.21")
        XCTAssertEqual(memory.ring.count, 2)
        XCTAssertTrue(pendant.transport.writes.contains { $0.1 == RingProtocol.read(start: 4, count: 1) })
        XCTAssertTrue(pendant.transport.writes.contains { $0.1 == RingProtocol.advance(to: 5) })
        XCTAssertFalse(pendant.transport.writes.contains { [0x14,0x15].contains($0.1.first ?? 0) })
        XCTAssertEqual(memory.operations, ["cursor:4", "append", "append", "flush", "cursor:5", "cursor:5"])
    }

    // MARK: RING1 — delayed notifications from a stopped transaction

    func testLateDataAfterStopIsIgnoredAndRetrySavesNextRead() {
        let pendant = CustodyPendant(); pendant.records = [CustodyPendant.record()]; pendant.dropDone = true
        let memory = MemoryPersistence(); let clock = ManualScheduler()
        connect(pendant, persistence: memory, clock: clock)
        var failedDone = Data([4, 7]); failedDone.appendInteger(UInt64(5), bigEndian: true); pendant.send(failedDone)
        pendant.send(Data([3, 0xff])) // Notification already queued when STOP was handled.
        XCTAssertEqual(memory.events.filter { $0.kind == "ring_stray_packet" }.count, 1)
        pendant.dropDone = false; clock.advance(30_000)
        XCTAssertEqual(memory.ring.count, 2); XCTAssertEqual(pendant.readSequence, 5)
    }

    func testDoneToConfirmUsesFreshTimeoutUnaffectedByOldReadTimer() {
        let pendant = CustodyPendant()
        pendant.records = [CustodyPendant.record()]
        pendant.dropDone = true
        pendant.dropConfirm = true
        let memory = MemoryPersistence(), clock = ManualScheduler()
        connect(pendant, persistence: memory, clock: clock)
        XCTAssertEqual(pendant.reads, 1)
        // Advance 10 s into READ, then send DONE to transition to CONFIRM (fresh 15 s ACK timeout).
        clock.advance(10_000)
        var done = Data([4, 0]); done.appendInteger(UInt64(5), bigEndian: true); pendant.send(done)
        XCTAssertEqual(pendant.confirmations, 1)
        // Old READ timeout instant (T0 + 15 s) passes without stopping or logging timeout.
        clock.advance(5_000)
        XCTAssertFalse(pendant.transport.writes.contains { $0.1 == RingProtocol.stop() })
        XCTAssertFalse(memory.events.contains { $0.kind == "capture_error" && $0.detail.contains("timed out") })
        clock.advance(9_999)
        XCTAssertFalse(pendant.transport.writes.contains { $0.1 == RingProtocol.stop() })
        clock.advance(1)
        XCTAssertEqual(pendant.transport.writes.last?.1, RingProtocol.stop())
        XCTAssertTrue(memory.events.contains { $0.kind == "capture_error" && $0.detail.contains("timed out") })
    }

    func testLateDataAndDoneAfterTimeoutAreIgnoredAndRetryCompletes() {
        let pendant = CustodyPendant(); pendant.records = [CustodyPendant.record()]; pendant.dropDone = true
        let memory = MemoryPersistence(); let clock = ManualScheduler()
        connect(pendant, persistence: memory, clock: clock)
        clock.advance(15_000)
        pendant.send(Data([3, 0xaa]))
        var done = Data([4, 0]); done.appendInteger(UInt64(5), bigEndian: true); pendant.send(done)
        XCTAssertEqual(memory.events.filter { $0.kind == "ring_stray_packet" }.count, 1,
                       "DATA and DONE from one stopped attempt produce one diagnostic")
        XCTAssertFalse(memory.events.contains { $0.kind == "capture_error" && $0.detail.contains("invalidValue") })
        pendant.dropDone = false; clock.advance(30_000)
        XCTAssertEqual(memory.ring.count, 2); XCTAssertEqual(pendant.readSequence, 5)
    }

    func testDoneWhileIdleIsIgnored() {
        let pendant = CustodyPendant(); let memory = MemoryPersistence()
        connect(pendant, persistence: memory)
        var done = Data([4, 0]); done.appendInteger(UInt64(4), bigEndian: true); pendant.send(done)
        XCTAssertEqual(memory.events.filter { $0.kind == "ring_stray_packet" }.count, 1)
        XCTAssertFalse(memory.events.contains { $0.kind == "capture_error" })
    }

    func testReadStartMismatchStillFailsWithOpcodeStateAndCheckDetail() {
        let pendant = CustodyPendant(); pendant.records = [CustodyPendant.record()]; pendant.readResponseStartOffset = 1
        let memory = MemoryPersistence(); connect(pendant, persistence: memory)
        let error = memory.events.last { $0.kind == "capture_error" }?.detail ?? ""
        XCTAssertTrue(error.contains("readBegin"), error)
        XCTAssertTrue(error.contains("requested(start: 4, count: 1)"), error)
        XCTAssertTrue(error.contains("read response start mismatch"), error)
        XCTAssertEqual(pendant.readSequence, 4)
    }

    func testStorageWarmingAckInRequestedStateQuietlyRetriesAfterSixSeconds() {
        let pendant = CustodyPendant(); pendant.records = [CustodyPendant.record()]; pendant.dropReadResponse = true
        let memory = MemoryPersistence(); let clock = ManualScheduler()
        connect(pendant, persistence: memory, clock: clock)
        XCTAssertEqual(pendant.reads, 1)

        pendant.send(Data([1, 9]))
        XCTAssertFalse(memory.events.contains { $0.kind == "capture_error" })
        XCTAssertFalse(memory.events.contains { $0.kind == "ring_stray_packet" })
        clock.advance(5_999); XCTAssertEqual(pendant.reads, 1)
        pendant.dropReadResponse = false
        clock.advance(1); XCTAssertEqual(pendant.reads, 2)
        XCTAssertEqual(pendant.readSequence, 5)
    }

    func testRepeatedFailuresBackOffAndSuccessResetsDelay() {
        let pendant = CustodyPendant(); pendant.records = [CustodyPendant.record()]; pendant.doneStatus = 7
        let memory = MemoryPersistence(); let clock = ManualScheduler()
        connect(pendant, persistence: memory, clock: clock)
        XCTAssertEqual(pendant.reads, 1)

        for delay in [30_000, 60_000, 120_000, 120_000, 120_000, 120_000] as [UInt64] {
            clock.advance(delay - 1)
            let readsBeforeRetry = pendant.reads
            clock.advance(1)
            XCTAssertEqual(pendant.reads, readsBeforeRetry + 1, "retry after \(delay / 1_000) seconds")
        }

        pendant.doneStatus = 0
        clock.advance(120_000)
        XCTAssertEqual(pendant.readSequence, 5)

        pendant.records.append(CustodyPendant.record(3)); pendant.doneStatus = 7
        clock.advance(10_000) // The successful custody sync's poll starts the next failing attempt.
        let readsBeforeResetRetry = pendant.reads
        clock.advance(29_999); XCTAssertEqual(pendant.reads, readsBeforeResetRetry)
        clock.advance(1); XCTAssertEqual(pendant.reads, readsBeforeResetRetry + 1, "success resets retry delay to 30 seconds")
    }

    // MARK: BLZ1 — records with no UTC (uptime flag set, or below the firmware's UTC floor)

    /// BLZ1 #1: a record with no UTC stamp carries the recovery time, not its recording time. A pause open at sync
    /// proves nothing about it, so it is kept. A record stamped inside the pause is discarded. One confirm frees both.
    func testCustodyRecordWithNoUTCSurvivesAPauseOpenAtSyncTime() throws {
        let clock = ManualScheduler(); let memory = MemoryPersistence()
        let pauses = try openPause(clock)
        let pendant = CustodyPendant()
        let pausedUTC = UInt32((clock.now - 30_000) / 1000) // A real UTC stamp inside the open pause.
        pendant.records = [CustodyPendant.record(1, timestamp: 0x8000_0000 | 3_600), CustodyPendant.record(5, timestamp: pausedUTC)]
        let syncTime = clock.now
        connect(pendant, persistence: memory, clock: clock, pauses: pauses)
        XCTAssertEqual(pendant.confirmations, 1); XCTAssertEqual(pendant.readSequence, 6)
        XCTAssertEqual(memory.ring.count, 2, "the clockless record's two frames are kept; the UTC-paused record is discarded")
        XCTAssertTrue(memory.ring.allSatisfy { $0.arrivalUnixMilliseconds >= syncTime })
        XCTAssertTrue(memory.events.contains { $0.kind == ConversationHints.unknownTime })
    }
    /// BLZ1 #2. The legacy READ path (3.0.20–3.0.23; 3.0.23 already writes uptime-flagged stamps) must not read a flagged
    /// or pre-floor stamp as UTC, and must never pause-discard it before ADVANCE frees it.
    func testLegacyRecordsWithNoUTCUseRecoveryTimeAndAreNeverPauseDiscarded() throws {
        let clock = ManualScheduler(); let memory = MemoryPersistence()
        let pauses = try openPause(clock)
        let pendant = CustodyPendant(); pendant.legacy = true
        pendant.records = [CustodyPendant.record(1, timestamp: 0x8000_0000 | 3_600), CustodyPendant.record(5, timestamp: 1_000)]
        let syncTime = clock.now
        connect(pendant, persistence: memory, version: "3.0.23", clock: clock, pauses: pauses)
        XCTAssertTrue(pendant.transport.writes.contains { $0.1 == RingProtocol.advance(to: 6) })
        XCTAssertEqual(memory.ring.count, 4)
        XCTAssertTrue(memory.ring.allSatisfy { $0.arrivalUnixMilliseconds >= syncTime })
        XCTAssertTrue(memory.events.contains { $0.kind == ConversationHints.unknownTime })
    }

    // MARK: Battery saver capture (sync-only)
    private var subscribeAudio: String { "subscribe:\(OmiGATT.audioData)" }
    private var unsubscribeAudio: String { "unsubscribe:\(OmiGATT.audioData)" }
    /// The audio subscription commands only, in order.
    private func audioCommands(_ pendant: CustodyPendant) -> [String] {
        pendant.transport.commands.filter { $0 == subscribeAudio || $0 == unsubscribeAudio }
    }
    func testBatterySaverKeepsLiveAudioOffAndTheRingStillCapturesEveryRecord() {
        let pendant = CustodyPendant(); pendant.records = [CustodyPendant.record()]
        let memory = MemoryPersistence(); let clock = ManualScheduler()
        let session = connect(pendant, persistence: memory, clock: clock, batterySaver: true)
        XCTAssertEqual(audioCommands(pendant), [unsubscribeAudio]) // Also clears a subscription restored from a past launch.
        XCTAssertEqual(session.state, "Capturing")
        XCTAssertEqual(memory.ring.count, 2); XCTAssertEqual(pendant.readSequence, 5)
        XCTAssertEqual(session.lastPacket, clock.now) // Synced audio is what Last Audio follows now.
        XCTAssertEqual(session.recentAudioWindow, 25)
        // A late notification already in flight is ignored, never stored twice.
        pendant.transport.emit(.value(OmiGATT.audioData, Data([1,0,0,0x98,1]))); clock.advance(200)
        XCTAssertTrue(memory.live.isEmpty); XCTAssertEqual(session.fps, 0)
        pendant.records.append(CustodyPendant.record(3)); clock.advance(10_000)
        XCTAssertEqual(memory.ring.count, 4); XCTAssertEqual(pendant.readSequence, 6)
        XCTAssertEqual(audioCommands(pendant), [unsubscribeAudio])
    }
    func testBatterySaverOnOlderFirmwareStillStreams() {
        let pendant = CustodyPendant(); pendant.legacy = true
        let session = connect(pendant, persistence: MemoryPersistence(), version: "3.0.21", batterySaver: true)
        XCTAssertEqual(audioCommands(pendant), [subscribeAudio])
        XCTAssertEqual(session.liveAudioStatus, "Streaming · Battery Saver lets go of the pendant off screen once its storage is read")
        XCTAssertNil(session.restingSince, "on screen (appState unknown) Recap keeps the pendant")
    }
    func testBatterySaverSwitchesAtOnceWhileConnected() {
        let pendant = CustodyPendant(); let memory = MemoryPersistence()
        let session = connect(pendant, persistence: memory)
        XCTAssertEqual(audioCommands(pendant), [subscribeAudio])
        session.setBatterySaver(true)
        XCTAssertEqual(audioCommands(pendant), [subscribeAudio, unsubscribeAudio])
        session.setBatterySaver(false)
        XCTAssertEqual(audioCommands(pendant), [subscribeAudio, unsubscribeAudio, subscribeAudio])
        XCTAssertEqual(memory.events.filter { $0.kind == "battery_saver" }.map(\.detail).first, "Turned on")
    }
    func testVoiceSampleHoldStreamsLiveFramesThenReleases() {
        let pendant = CustodyPendant(); let clock = ManualScheduler()
        let session = connect(pendant, persistence: MemoryPersistence(), clock: clock, batterySaver: true)
        var posted = 0
        let token = NotificationCenter.default.addObserver(forName: CaptureSession.enrollmentFrame, object: session, queue: nil) { _ in posted += 1 }
        defer { NotificationCenter.default.removeObserver(token) }
        session.holdLiveAudio("voice sample", active: true)
        XCTAssertEqual(audioCommands(pendant), [unsubscribeAudio, subscribeAudio])
        pendant.transport.emit(.subscribed(OmiGATT.audioData))
        pendant.transport.emit(.value(OmiGATT.audioData, Data([1,0,0,0x98,1]))); clock.advance(200)
        XCTAssertEqual(posted, 1)
        XCTAssertEqual(session.liveAudioStatus, "Streaming for a voice sample")
        // A held stream never needs a mic check, however long the ring stays still.
        clock.advance(120_000)
        XCTAssertEqual(audioCommands(pendant), [unsubscribeAudio, subscribeAudio])
        session.holdLiveAudio("voice sample", active: false)
        XCTAssertEqual(audioCommands(pendant), [unsubscribeAudio, subscribeAudio, unsubscribeAudio])
    }
    func testBatterySaverFallsBackToLiveAudioWhenStorageSyncStops() {
        let pendant = CustodyPendant(); let memory = MemoryPersistence(); let clock = ManualScheduler()
        let session = connect(pendant, persistence: memory, clock: clock, batterySaver: true)
        pendant.silent = true
        clock.advance(59_000)
        XCTAssertEqual(audioCommands(pendant), [unsubscribeAudio])
        clock.advance(6_000)
        XCTAssertEqual(audioCommands(pendant), [unsubscribeAudio, subscribeAudio])
        XCTAssertTrue(memory.events.contains { $0.kind == "battery_saver_fallback" && $0.detail.contains("sync stopped") })
        XCTAssertTrue(session.liveAudioStatus.hasPrefix("Streaming · battery saver off until reconnect"))
        // The fallback holds for the rest of this connection.
        pendant.silent = false; clock.advance(300_000)
        XCTAssertEqual(audioCommands(pendant), [unsubscribeAudio, subscribeAudio])
        // The next connection of the same session tries battery saver again.
        pendant.transport.emit(.disconnected("range"))
        pendant.transport.commands.removeAll()
        pendant.transport.emit(.connected(device))
        pendant.transport.emit(.characteristics([OmiGATT.audioData, OmiGATT.firmware], primary: true))
        pendant.transport.emit(.value(OmiGATT.firmware, Data("3.0.24".utf8)))
        pendant.transport.emit(.characteristics([OmiGATT.storageControl], primary: false))
        pendant.transport.emit(.subscribed(OmiGATT.storageControl))
        XCTAssertEqual(audioCommands(pendant), [unsubscribeAudio])
        XCTAssertEqual(session.liveAudioStatus, "Off · battery saver, pendant storage sync only")
    }
    func testQuietRingProbesTheMicAndReturnsToSyncOnlyWhenTheMicSleeps() {
        let pendant = CustodyPendant(); let memory = MemoryPersistence(); let clock = ManualScheduler()
        let session = connect(pendant, persistence: memory, clock: clock, batterySaver: true)
        clock.advance(55_000)
        XCTAssertEqual(audioCommands(pendant), [unsubscribeAudio])
        clock.advance(5_000)
        XCTAssertEqual(audioCommands(pendant), [unsubscribeAudio, subscribeAudio])
        XCTAssertEqual(session.liveAudioStatus, "Streaming briefly to check the mic")
        pendant.transport.emit(.subscribed(OmiGATT.audioData))
        clock.advance(15_000) // No live audio: the mic is asleep, so a still ring is expected.
        XCTAssertEqual(audioCommands(pendant), [unsubscribeAudio, subscribeAudio, unsubscribeAudio])
        XCTAssertEqual(session.gapCount, 0)
        XCTAssertTrue(memory.events.contains { $0.kind == "battery_saver_probe" && $0.detail.hasPrefix("Mic asleep") })
    }
    func testRingGrowthDefersTheMicCheck() {
        let pendant = CustodyPendant(); let clock = ManualScheduler()
        connect(pendant, persistence: MemoryPersistence(), clock: clock, batterySaver: true)
        for value in UInt8(1)...UInt8(6) {
            clock.advance(15_000); pendant.records.append(CustodyPendant.record(value * 2))
        }
        XCTAssertEqual(audioCommands(pendant), [unsubscribeAudio])
    }
    func testMicAwakeWhileTheRingStaysStillFallsBackAndCountsAGap() {
        let pendant = CustodyPendant(); let memory = MemoryPersistence(); let clock = ManualScheduler()
        let session = connect(pendant, persistence: memory, clock: clock, batterySaver: true)
        clock.advance(60_000)
        XCTAssertEqual(audioCommands(pendant), [unsubscribeAudio, subscribeAudio])
        pendant.transport.emit(.subscribed(OmiGATT.audioData))
        clock.advance(100)
        pendant.transport.emit(.value(OmiGATT.audioData, Data([1,0,0,0x98,1])))
        clock.advance(15_000)
        XCTAssertEqual(audioCommands(pendant), [unsubscribeAudio, subscribeAudio]) // Stays on for this connection.
        XCTAssertEqual(session.gapCount, 1)
        XCTAssertTrue(memory.events.contains { $0.kind == "battery_saver_fallback" && $0.detail.contains("mic was awake") })
        // Hunt 3 REC-2: the ring is not recording, so live audio after the fallback is the only copy and is kept.
        XCTAssertTrue(memory.live.isEmpty, "the check's own frame was the ring's to keep")
        pendant.transport.emit(.value(OmiGATT.audioData, Data([2,0,0,0x98,2])))
        pendant.transport.emit(.value(OmiGATT.audioData, Data([3,0,0,0x98,3])))
        clock.advance(200)
        XCTAssertEqual(memory.live.count, 2, "speech after the fallback is stored from live audio")
    }
    /// Release review R1 (#1054): the ring grows again while the mic-awake fallback still stores live frames. Ring records
    /// the stored live audio surely holds are skipped (after the live copy is flushed); records at its edges are kept.
    private func ringResumesDuringTheFallback(timeSync: Bool, failLiveFlush: Bool = false, clockAckDelay: UInt64 = 0)
        -> (memory: MemoryPersistence, pendant: CustodyPendant, kept: [UInt8]) {
        let pendant = CustodyPendant(); let memory = MemoryPersistence(); let clock = ManualScheduler()
        connect(pendant, persistence: memory, clock: clock, batterySaver: true, timeSync: timeSync, clockAckDelay: clockAckDelay)
        clock.advance(60_000)
        pendant.transport.emit(.subscribed(OmiGATT.audioData))
        clock.advance(100)
        pendant.transport.emit(.value(OmiGATT.audioData, Data([1,0,0,0x98,1])))
        clock.advance(15_000)
        XCTAssertTrue(memory.events.contains { $0.kind == "battery_saver_fallback" && $0.detail.contains("mic was awake") })
        // 15 s of speech stored from live audio, one frame every 100 ms.
        let liveStart = clock.now
        for id in UInt16(2)..<UInt16(152) {
            pendant.transport.emit(.value(OmiGATT.audioData, Data([UInt8(id & 0xff), UInt8(id >> 8), 0, 0x98, 7])))
            clock.advance(100)
        }
        XCTAssertEqual(memory.live.count, 150)
        XCTAssertTrue(memory.ring.isEmpty)
        // The ring grows again with the same seconds: one record from before live audio began, one well inside it, and
        // one whose second could run past the last live frame.
        let base = UInt32(liveStart / 1000)
        pendant.records = [CustodyPendant.record(10, timestamp: base), CustodyPendant.record(20, timestamp: base + 5),
                           CustodyPendant.record(30, timestamp: base + 13)]
        memory.failLive = failLiveFlush
        clock.advance(20_000)
        return (memory, pendant, memory.ring.map { $0.opus.last! })
    }
    func testRingRecordsTheFallbackLiveAudioHoldsAreNotStoredTwice() {
        let run = ringResumesDuringTheFallback(timeSync: true)
        XCTAssertEqual(run.pendant.readSequence, 7, "every record is confirmed, skipped or not")
        XCTAssertEqual(run.kept, [10, 11, 30, 31], "the record inside the live stretch is a second copy; edge records are kept")
        XCTAssertTrue(run.memory.events.contains { $0.kind == "ring_live_duplicate_skipped" && $0.detail.hasPrefix("Skipped 2 frames") })
        // The live copy is flushed once more than without the skip, before the pendant is told it may free the record.
        let without = ringResumesDuringTheFallback(timeSync: false)
        XCTAssertEqual(run.memory.liveFlushesAtCustodyWrite, without.memory.liveFlushesAtCustodyWrite.map { $0 + 1 })
    }
    func testRingRecordsAreAllKeptWhenThisConnectionDidNotSetThePendantClock() {
        let run = ringResumesDuringTheFallback(timeSync: false)
        XCTAssertEqual(run.pendant.readSequence, 7)
        XCTAssertEqual(run.kept, [10, 11, 20, 21, 30, 31], "without a clock this connection set, stamps prove nothing")
        XCTAssertFalse(run.memory.events.contains { $0.kind == "ring_live_duplicate_skipped" })
    }
    /// Release review #1062 B1: a clock write the pendant acknowledged slowly may have set its clock further behind than
    /// the trailing margin allows for, so no ring record is skipped.
    func testRingRecordsAreAllKeptWhenTheClockWriteWasAcknowledgedSlowly() {
        let run = ringResumesDuringTheFallback(timeSync: true, clockAckDelay: 1_500)
        XCTAssertEqual(run.pendant.readSequence, 7)
        XCTAssertEqual(run.kept, [10, 11, 20, 21, 30, 31], "a slow clock write proves nothing about the stamps")
        XCTAssertFalse(run.memory.events.contains { $0.kind == "ring_live_duplicate_skipped" })
    }
    func testAFailedLiveFlushNeverLetsTheRingCopyBeFreed() {
        let run = ringResumesDuringTheFallback(timeSync: true, failLiveFlush: true)
        XCTAssertFalse(run.memory.events.contains { $0.kind == "ring_live_duplicate_skipped" })
        // The record inside the live stretch is either stored from the ring or still on the pendant, never freed unstored.
        XCTAssertTrue(run.kept.contains(20) || run.pendant.readSequence <= 5, "kept \(run.kept), pendant read \(run.pendant.readSequence)")
    }
    @MainActor func testVoiceSampleScreenRedrawsWhenHeldLiveAudioArrives() {
        let pendant = CustodyPendant(); let clock = ManualScheduler()
        let session = connect(pendant, persistence: MemoryPersistence(), clock: clock, batterySaver: true)
        let model = VoiceEnrollmentModel(personID: 1, name: "Sam", store: nil, stage: .ready, captureSession: session)
        var redraws = 0
        let watch = model.objectWillChange.sink { redraws += 1 }
        defer { watch.cancel() }
        model.holdPendantLiveAudio(true)
        XCTAssertEqual(audioCommands(pendant), [unsubscribeAudio, subscribeAudio])
        clock.advance(5_000) // The first frame can come later than any fixed wait.
        XCTAssertEqual(redraws, 0)
        pendant.transport.emit(.subscribed(OmiGATT.audioData))
        pendant.transport.emit(.value(OmiGATT.audioData, Data([1,0,0,0x98,1])))
        XCTAssertEqual(redraws, 1) // The Pendant choice is re-evaluated the moment live audio is back.
        XCTAssertEqual(session.lastPacket, clock.now)
        model.holdPendantLiveAudio(false)
        XCTAssertEqual(audioCommands(pendant), [unsubscribeAudio, subscribeAudio, unsubscribeAudio])
    }
    func testRefusedLiveSubscriptionIsRetriedThenReconnects() {
        let pendant = CustodyPendant(); let memory = MemoryPersistence(); let clock = ManualScheduler()
        let session = connect(pendant, persistence: memory, clock: clock, batterySaver: true)
        session.holdLiveAudio("voice sample", active: true)
        XCTAssertEqual(audioCommands(pendant), [unsubscribeAudio, subscribeAudio])
        pendant.transport.emit(.operationError(OmiGATT.audioData, "busy"))
        pendant.transport.emit(.value(OmiGATT.battery, Data([80]))) // Pendant events re-check, but retries are paced.
        XCTAssertEqual(audioCommands(pendant), [unsubscribeAudio, subscribeAudio])
        clock.advance(10_000)
        XCTAssertEqual(audioCommands(pendant), [unsubscribeAudio, subscribeAudio, subscribeAudio])
        pendant.transport.emit(.subscribed(OmiGATT.audioData))
        var posted = 0
        let token = NotificationCenter.default.addObserver(forName: CaptureSession.enrollmentFrame, object: session, queue: nil) { _ in posted += 1 }
        defer { NotificationCenter.default.removeObserver(token) }
        pendant.transport.emit(.value(OmiGATT.audioData, Data([1,0,0,0x98,1]))); clock.advance(200)
        XCTAssertEqual(posted, 1)
        XCTAssertFalse(pendant.transport.commands.contains("disconnect"))
        // Live audio that is needed and keeps being refused ends in a reconnect, like a failed setup.
        for _ in 1...3 {
            pendant.transport.emit(.operationError(OmiGATT.audioData, "busy")); clock.advance(10_000)
        }
        XCTAssertTrue(pendant.transport.commands.contains("disconnect"))
        XCTAssertEqual(memory.events.filter { $0.kind == "capture_error" && $0.detail.hasPrefix("Live audio subscribe failed") }.count, 4)
    }
    func testTurningBatterySaverOffDuringARetryWaitStreamsAtOnce() {
        let pendant = CustodyPendant(); let clock = ManualScheduler()
        let session = connect(pendant, persistence: MemoryPersistence(), clock: clock, batterySaver: true)
        session.holdLiveAudio("voice sample", active: true)
        pendant.transport.emit(.operationError(OmiGATT.audioData, "busy"))
        XCTAssertEqual(audioCommands(pendant), [unsubscribeAudio, subscribeAudio])
        clock.advance(1_000)
        session.setBatterySaver(false)
        XCTAssertEqual(audioCommands(pendant), [unsubscribeAudio, subscribeAudio, subscribeAudio])
        XCTAssertEqual(session.liveAudioStatus, "Streaming")
        clock.advance(30_000) // Nothing further is owed once streaming was asked for again.
        XCTAssertEqual(audioCommands(pendant), [unsubscribeAudio, subscribeAudio, subscribeAudio])
    }

    // MARK: PAUSE-BLE: a pause stops the Bluetooth wakes; sync-only stays light off screen
    private var subscribeBattery: String { "subscribe:\(OmiGATT.battery)" }
    private var unsubscribeBattery: String { "unsubscribe:\(OmiGATT.battery)" }
    private func batteryCommands(_ pendant: CustodyPendant) -> [String] {
        pendant.transport.commands.filter { $0 == subscribeBattery || $0 == unsubscribeBattery }
    }
    private func seconds(_ milliseconds: UInt64) -> UInt32 { UInt32(milliseconds / 1000) }
    func testPauseTurnsLiveAudioOffAfterOneFinalReadAndResumeReadsTheRing() throws {
        let pendant = CustodyPendant(); let memory = MemoryPersistence(); let clock = ManualScheduler()
        let pauses = try pauseStore()
        let session = connect(pendant, persistence: memory, clock: clock, pauses: pauses)
        pendant.transport.emit(.subscribed(OmiGATT.audioData))
        clock.advance(25_000) // Polls at 10 s and 20 s; the next one is due at 30 s.
        let start = clock.now
        // Recorded before the pause (and outside its 10 s ring margin), not yet read.
        pendant.records = [CustodyPendant.record(1, timestamp: seconds(start - 12_000))]
        XCTAssertTrue(session.pause(source: .app, length: .untilResume))
        XCTAssertEqual(memory.ring.count, 2, "the final read stores what was recorded before the pause")
        XCTAssertEqual(pendant.readSequence, 5)
        XCTAssertEqual(audioCommands(pendant), [subscribeAudio, unsubscribeAudio])
        XCTAssertEqual(session.liveAudioStatus, "Off while paused")
        XCTAssertNil(memory.tailFrom, "nothing recorded from here on is kept, so no close waits for the ring")
        // The pendant keeps writing its ring while paused. Nothing polls it.
        let infos = pendant.infos, reads = pendant.reads
        pendant.records += (0..<20).map { _ in CustodyPendant.record(3, timestamp: seconds(start + 30_000)) }
        clock.advance(10 * 60_000)
        XCTAssertEqual(pendant.infos, infos); XCTAssertEqual(pendant.reads, reads)
        XCTAssertEqual(audioCommands(pendant), [subscribeAudio, unsubscribeAudio])
        // A paused frame already in flight is ignored.
        pendant.transport.emit(.value(OmiGATT.audioData, Data([1,0,0,0x98,1]))); clock.advance(200)
        XCTAssertTrue(memory.live.isEmpty)
        let resumed = clock.now
        XCTAssertTrue(session.resume(source: .app))
        XCTAssertEqual(audioCommands(pendant), [subscribeAudio, unsubscribeAudio, subscribeAudio])
        XCTAssertEqual(pendant.readSequence, 25, "the read after the pause frees what the pendant recorded meanwhile")
        XCTAssertEqual(memory.ring.count, 2, "paused records are dropped when read (R96)")
        XCTAssertNil(memory.backlogFirstSeen, "the hold set at the end of the pause clears once the read persists")
        XCTAssertNotNil(memory.tailFrom)
        pendant.transport.emit(.subscribed(OmiGATT.audioData))
        XCTAssertEqual(session.liveAudioStatus, "Streaming")
        pendant.records.append(CustodyPendant.record(7, timestamp: seconds(resumed + 20_000)))
        clock.advance(30_000)
        XCTAssertEqual(memory.ring.count, 4, "recording after Resume is kept as before")
        XCTAssertEqual(memory.events.filter { $0.kind == "pause_live_audio" }.count, 2)
    }
    /// Codex review: a pause with more than two reads of audio unread, while the pendant keeps recording during the
    /// drain. The drain stops at the first INFO taken while paused, short of what the last INFO saw; the hold and tail
    /// must still clear, or the conversation before the pause waits for Resume or the 2-hour cap.
    func testAPauseDrainOverSeveralReadsReleasesTheCloseHoldWhileThePendantKeepsRecording() throws {
        let pendant = CustodyPendant(); let memory = MemoryPersistence(); let clock = ManualScheduler()
        let pauses = try pauseStore()
        let session = connect(pendant, persistence: memory, clock: clock, pauses: pauses)
        pendant.transport.emit(.subscribed(OmiGATT.audioData))
        clock.advance(25_000)
        let start = clock.now, stored = memory.ring.count
        pendant.records = (0..<256).map { _ in CustodyPendant.record(1, timestamp: seconds(start - 12_000)) }
        var added = false
        let paused = CustodyPendant.record(3, timestamp: seconds(start + 1_000))
        pendant.beforeRead = { // The pendant records one more (paused) packet while the first read runs.
            if !added { added = true; pendant.records.append(paused) }
        }
        XCTAssertTrue(session.pause(source: .app, length: .untilResume))
        XCTAssertEqual(pendant.reads, 2)
        XCTAssertEqual(pendant.readSequence, 260, "the drain stops at what the first paused INFO saw")
        XCTAssertGreaterThan(memory.ring.count, stored)
        XCTAssertEqual(audioCommands(pendant), [subscribeAudio, unsubscribeAudio])
        XCTAssertNil(memory.backlogFirstSeen, "everything recorded before the pause is on the phone")
        XCTAssertNil(memory.tailFrom)
        let reads = pendant.reads
        clock.advance(10 * 60_000)
        XCTAssertEqual(pendant.reads, reads)
        XCTAssertNil(memory.backlogFirstSeen)
        XCTAssertTrue(session.resume(source: .app))
        XCTAssertEqual(pendant.readSequence, 261)
        XCTAssertNil(memory.backlogFirstSeen)
    }
    /// Release review of #481: a firmware update started while paused waits for the ring to be empty. Sync Now reads
    /// through a drained pause (more than one read here), drops the paused records and reports the ring empty; the
    /// poll stays off and no close is held.
    func testSyncNowReadsThroughADrainedPauseSoAFirmwareUpdateSeesTheRingEmpty() throws {
        let pendant = CustodyPendant(); let memory = MemoryPersistence(); let clock = ManualScheduler()
        let pauses = try pauseStore()
        let session = connect(pendant, persistence: memory, clock: clock, pauses: pauses)
        pendant.transport.emit(.subscribed(OmiGATT.audioData))
        clock.advance(25_000)
        let start = clock.now
        XCTAssertTrue(session.pause(source: .app, length: .untilResume))
        let stored = memory.ring.count
        pendant.records += (0..<200).map { _ in CustodyPendant.record(3, timestamp: seconds(start + 30_000)) }
        clock.advance(10 * 60_000)
        let empty = session.firmwareEmptyRevision, reads = pendant.reads, failures = session.firmwareSyncFailureRevision
        session.syncNow()
        XCTAssertEqual(pendant.reads - reads, 2)
        XCTAssertEqual(pendant.readSequence, 204, "the pendant frees what it recorded while paused")
        XCTAssertGreaterThan(session.firmwareEmptyRevision, empty, "what FirmwareCapture.saveStoredAudio waits for")
        XCTAssertEqual(session.firmwareSyncFailureRevision, failures)
        XCTAssertEqual(session.storageStatus, "Up to date")
        XCTAssertEqual(memory.ring.count, stored, "paused records are dropped when read (R96)")
        XCTAssertNil(memory.backlogFirstSeen); XCTAssertNil(memory.tailFrom)
        let infos = pendant.infos
        pendant.records += (0..<5).map { _ in CustodyPendant.record(3, timestamp: seconds(clock.now)) }
        clock.advance(10 * 60_000)
        XCTAssertEqual(pendant.infos, infos, "still paused: nothing polls the ring")
        XCTAssertEqual(audioCommands(pendant), [subscribeAudio, unsubscribeAudio])
        XCTAssertTrue(session.resume(source: .app))
        XCTAssertEqual(pendant.readSequence, 209)
        XCTAssertEqual(memory.ring.count, stored)
    }
    /// A pause that ends while a read for an INFO taken in the pause is in flight (here Sync Now reading through a
    /// drained pause) keeps the resume hold: that read cannot cover what the pendant records after the pause, so no
    /// close may run until a later read persists it.
    func testAPauseEndingDuringAReadThroughKeepsTheResumeHold() throws {
        let pendant = CustodyPendant(); let memory = MemoryPersistence(); let clock = ManualScheduler()
        let pauses = try pauseStore()
        let session = connect(pendant, persistence: memory, clock: clock, pauses: pauses)
        pendant.transport.emit(.subscribed(OmiGATT.audioData))
        clock.advance(25_000)
        let start = clock.now
        XCTAssertTrue(session.pause(source: .app, length: .untilResume))
        pendant.records += (0..<50).map { _ in CustodyPendant.record(3, timestamp: seconds(start + 30_000)) }
        clock.advance(10 * 60_000)
        var resumedAt: UInt64?
        pendant.beforeRead = {
            pendant.beforeRead = nil
            resumedAt = clock.now
            XCTAssertTrue(session.resume(source: .app))
            // Recorded after the pause ended: the read already asked for does not reach it.
            pendant.records += (0..<5).map { _ in CustodyPendant.record(4, timestamp: self.seconds(clock.now)) }
        }
        // The pendant stops answering once that read is confirmed, so nothing reads the post-pause audio yet.
        pendant.beforeConfirm = { pendant.silent = true }
        session.syncNow()
        XCTAssertNotNil(resumedAt)
        XCTAssertEqual(pendant.readSequence, 54, "the in-flight read of paused records was confirmed")
        XCTAssertEqual(memory.backlogFirstSeen, resumedAt, "post-pause audio is still on the pendant: closes stay held")
        XCTAssertNil(memory.tailFrom, "an INFO taken in the pause is no tail for audio recorded after it")
    }
    /// Release review of #481: a pause that holds more than the ring overwrites only records recorded in the pause,
    /// which would be dropped when read; no gap or warning. The oldest surviving record decides: one without a clock
    /// time proves nothing, so that overflow is still reported as lost audio.
    func testRingOverflowInsideADrainedPauseIsNotReportedButAnUnprovenOneIs() throws {
        for provable in [true, false] {
            let pendant = CustodyPendant(); let memory = MemoryPersistence(); let clock = ManualScheduler()
            let pauses = try pauseStore()
            let session = connect(pendant, persistence: memory, clock: clock, pauses: pauses)
            pendant.transport.emit(.subscribed(OmiGATT.audioData))
            clock.advance(25_000)
            let start = clock.now
            XCTAssertTrue(session.pause(source: .app, length: .untilResume))
            pendant.records += (0..<300).map { index in
                CustodyPendant.record(3, timestamp: !provable && index == 100 ? 5 : seconds(start + 30_000 + UInt64(index) * 100))
            }
            // The ring filled: the pendant overwrote the oldest 100 unread records.
            pendant.readSequence += 100; pendant.dropped = 100
            clock.advance(60 * 60_000)
            XCTAssertTrue(session.resume(source: .app))
            XCTAssertEqual(pendant.readSequence, 304)
            XCTAssertEqual(memory.dropped[device], 100, "\(provable)")
            let gaps = memory.events.filter { $0.kind == "capture_gap" }
            if provable {
                XCTAssertTrue(gaps.isEmpty); XCTAssertNil(session.warning)
                XCTAssertTrue(memory.events.contains { $0.kind == "ring_overflow_paused" })
            } else {
                XCTAssertEqual(gaps.map(\.detail), ["Ring overflow: 100 records overwritten (about 10 s of audio)"])
                XCTAssertEqual(session.warning, "Ring overflow: 100 records overwritten (about 10 s of audio)")
            }
        }
    }
    func testTimedPauseEndResubscribesOnTheNextPendantWake() throws {
        let pendant = CustodyPendant(); let memory = MemoryPersistence(); let clock = ManualScheduler()
        let pauses = try pauseStore()
        let session = connect(pendant, persistence: memory, clock: clock, pauses: pauses, battery: true)
        pendant.transport.emit(.subscribed(OmiGATT.audioData))
        let start = clock.now
        XCTAssertTrue(session.pause(source: .app, length: .fifteenMinutes))
        let deadline = start + 15 * 60_000
        XCTAssertEqual(audioCommands(pendant), [subscribeAudio, unsubscribeAudio])
        pendant.records = (0..<3).map { _ in CustodyPendant.record(3, timestamp: seconds(start + 60_000)) }
        clock.advance(deadline - 1_000 - clock.now)
        XCTAssertEqual(audioCommands(pendant), [subscribeAudio, unsubscribeAudio])
        XCTAssertEqual(batteryCommands(pendant), [subscribeBattery], "a pause that ends on the clock keeps the pendant's 5 s wake")
        // The app slept through the end (no timer ran); the next battery notification wakes it.
        clock.now = deadline + 500
        pendant.transport.emit(.value(OmiGATT.battery, Data([80])))
        XCTAssertEqual(audioCommands(pendant), [subscribeAudio, unsubscribeAudio, subscribeAudio])
        XCTAssertEqual(pendant.readSequence, 7); XCTAssertTrue(memory.ring.isEmpty, "paused records are dropped")
        pendant.transport.emit(.subscribed(OmiGATT.audioData))
        pendant.records.append(CustodyPendant.record(5, timestamp: seconds(deadline + 20_000)))
        clock.advance(30_000)
        XCTAssertEqual(memory.ring.count, 2, "audio after the timed end is kept")
    }
    /// PAUSE-BLE2: firmware 3.0.21 has no custody, and connected it drops unsubscribed frames instead of storing them.
    /// A pause still turns live audio off, so its 50 notifications a second stop waking the app all night. The frame
    /// held from before the pause is kept, the pendant's battery wake ends a timed pause, and the stream after it gets
    /// a fresh id (a pause is not packet loss).
    func testOlderFirmwarePauseTurnsLiveAudioOffAndTheNextWakeTurnsItBackOn() throws {
        let pendant = CustodyPendant(); pendant.legacy = true
        let memory = MemoryPersistence(); let clock = ManualScheduler()
        let pauses = try pauseStore()
        let session = connect(pendant, persistence: memory, version: "3.0.21", clock: clock, pauses: pauses, battery: true)
        pendant.transport.emit(.subscribed(OmiGATT.audioData))
        XCTAssertEqual(audioCommands(pendant), [subscribeAudio])
        pendant.transport.emit(.value(OmiGATT.audioData, Data([1, 0, 0, 0x98, 1])))
        pendant.transport.emit(.value(OmiGATT.audioData, Data([2, 0, 0, 0x98, 2])))
        XCTAssertEqual(memory.live.count, 1, "the second frame is held until the next one or quiet")
        let connection = session.liveStreamID
        let start = clock.now
        XCTAssertTrue(session.pause(source: .app, length: .fifteenMinutes))
        XCTAssertEqual(audioCommands(pendant), [subscribeAudio, unsubscribeAudio])
        XCTAssertEqual(memory.live.count, 2, "the frame held from before the pause is kept")
        XCTAssertEqual(session.liveAudioStatus, "Off while paused")
        XCTAssertEqual(batteryCommands(pendant).last, subscribeBattery, "a pause that ends on the clock keeps the pendant's 5 s wake")
        // A notification already in flight is ignored.
        pendant.transport.emit(.value(OmiGATT.audioData, Data([3, 0, 0, 0x98, 3]))); clock.advance(200)
        XCTAssertEqual(memory.live.count, 2)
        // Ticks run up to just before the end; the app then sleeps through it and the next battery notification wakes it.
        clock.advance(start + 15 * 60_000 - 1_000 - clock.now)
        XCTAssertEqual(audioCommands(pendant), [subscribeAudio, unsubscribeAudio], "no tick turns live audio on during the pause")
        clock.now = start + 15 * 60_000 + 500
        pendant.transport.emit(.value(OmiGATT.battery, Data([80])))
        XCTAssertEqual(audioCommands(pendant), [subscribeAudio, unsubscribeAudio, subscribeAudio])
        pendant.transport.emit(.subscribed(OmiGATT.audioData))
        XCTAssertEqual(session.liveAudioStatus, "Streaming")
        pendant.transport.emit(.value(OmiGATT.audioData, Data([9, 0, 0, 0x98, 4])))
        pendant.transport.emit(.value(OmiGATT.audioData, Data([10, 0, 0, 0x98, 5])))
        clock.advance(200)
        XCTAssertEqual(memory.live.count, 4, "audio after the pause is kept")
        XCTAssertNotEqual(memory.live.last?.streamID, connection, "a pause is not packet loss")
        XCTAssertEqual(session.gapCount, 0)
        XCTAssertEqual(memory.events.filter { $0.kind == "pause_live_audio" }.count, 2)
    }
    /// A flush failure after the held frame is appended must not disconnect during a privacy pause: stock firmware
    /// stores audio when disconnected, but discards it while connected and unsubscribed.
    func testOlderFirmwarePauseFlushFailureKeepsLinkUntilResumeAndProbesBeforeSubscribing() throws {
        let pendant = CustodyPendant(); pendant.legacy = true
        let memory = MemoryPersistence(); let clock = ManualScheduler()
        let session = connect(pendant, persistence: memory, version: "3.0.21", clock: clock, pauses: try pauseStore())
        let start = clock.now
        pendant.transport.emit(.subscribed(OmiGATT.audioData))
        pendant.transport.emit(.value(OmiGATT.audioData, Data([1, 0, 0, 0x98, 1])))
        pendant.transport.emit(.value(OmiGATT.audioData, Data([2, 0, 0, 0x98, 2])))
        memory.failLiveFlush = true
        XCTAssertTrue(session.pause(source: .app, length: .untilResume))
        XCTAssertEqual(memory.live.count, 2, "the held frame was appended before the flush failed")
        XCTAssertFalse(pendant.transport.commands.contains("disconnect"), "a pause must not cause stock firmware to store private audio")
        XCTAssertEqual(audioCommands(pendant), [subscribeAudio, unsubscribeAudio])
        clock.advance(2_000)
        XCTAssertEqual(session.pauseStatus(at: clock.now)?.isPaused, true)
        let prepares = memory.livePrepares
        memory.failLive = true
        XCTAssertTrue(session.resume(source: .app))
        XCTAssertGreaterThan(memory.livePrepares, prepares, "resume must probe the failed storage before enabling live audio")
        XCTAssertEqual(audioCommands(pendant), [subscribeAudio, unsubscribeAudio], "a failed probe must not subscribe")
        pendant.transport.emit(.written(OmiGATT.timeWrite))
        XCTAssertEqual(audioCommands(pendant), [subscribeAudio, unsubscribeAudio], "a wake before disconnect must not subscribe")
        XCTAssertEqual(pendant.transport.commands.filter { $0 == "disconnect" }.count, 1)
        pendant.transport.linkEnded()
        clock.advance(2_000)
        pendant.records = [CustodyPendant.record(10, timestamp: seconds(start + 1_000)),
                           CustodyPendant.record(20, timestamp: seconds(start + 3_000))]
        memory.failLive = false; memory.failLiveFlush = false
        session.resume()
        link(pendant, version: "3.0.21")
        XCTAssertEqual(memory.ring.map(\.opus), [Data([0x98, 20]), Data([0x98, 21])],
                       "keep the first words after resume, but still discard stamps inside the pause")
    }

    func testOlderFirmwareLinkLossDuringPauseKeepsTheTrailingMargin() throws {
        let pendant = CustodyPendant(); pendant.legacy = true
        let memory = MemoryPersistence(); let clock = ManualScheduler()
        let session = connect(pendant, persistence: memory, version: "3.0.21", clock: clock, pauses: try pauseStore())
        let start = clock.now
        XCTAssertTrue(session.pause(source: .app, length: .untilResume))
        clock.advance(1_000)
        pendant.transport.linkEnded()
        clock.advance(1_000)
        XCTAssertTrue(session.resume(source: .app))
        clock.advance(20_000)
        pendant.records = [CustodyPendant.record(10, timestamp: seconds(start + 3_000)),
                           CustodyPendant.record(20, timestamp: seconds(start + 20_000))]
        link(pendant, version: "3.0.21")
        XCTAssertEqual(memory.ring.map(\.opus), [Data([0x98, 20]), Data([0x98, 21])],
                       "an interrupted pause still uses its ordinary ring margin")
    }

    func testOlderFirmwarePauseFlushFailureRecoversWhenStorageProbeSucceeds() throws {
        let pendant = CustodyPendant(); pendant.legacy = true
        let memory = MemoryPersistence(); let clock = ManualScheduler()
        let session = connect(pendant, persistence: memory, version: "3.0.21", clock: clock, pauses: try pauseStore())
        pendant.transport.emit(.subscribed(OmiGATT.audioData))
        pendant.transport.emit(.value(OmiGATT.audioData, Data([1, 0, 0, 0x98, 1])))
        pendant.transport.emit(.value(OmiGATT.audioData, Data([2, 0, 0, 0x98, 2])))
        memory.failLiveFlush = true
        XCTAssertTrue(session.pause(source: .app, length: .untilResume))
        clock.advance(1_000)
        memory.failLiveFlush = false
        let prepares = memory.livePrepares
        XCTAssertTrue(session.resume(source: .app))
        XCTAssertGreaterThan(memory.livePrepares, prepares, "a successful probe re-arms storage")
        XCTAssertFalse(pendant.transport.commands.contains("disconnect"))
        XCTAssertNil(session.warning)
        XCTAssertEqual(audioCommands(pendant), [subscribeAudio, unsubscribeAudio, subscribeAudio])
        pendant.transport.emit(.subscribed(OmiGATT.audioData))
        pendant.transport.emit(.value(OmiGATT.audioData, Data([3, 0, 0, 0x98, 3])))
        clock.advance(200)
        XCTAssertEqual(memory.live.count, 3, "new live audio is saved after recovery")
    }

    func testOlderFirmwareHeldAppendFailureDoesNotDisconnectDuringPause() throws {
        let pendant = CustodyPendant(); pendant.legacy = true
        let memory = MemoryPersistence()
        let session = connect(pendant, persistence: memory, version: "3.0.21", pauses: try pauseStore())
        pendant.transport.emit(.subscribed(OmiGATT.audioData))
        pendant.transport.emit(.value(OmiGATT.audioData, Data([1, 0, 0, 0x98, 1])))
        memory.failLive = true
        XCTAssertTrue(session.pause(source: .app, length: .untilResume))
        XCTAssertFalse(pendant.transport.commands.contains("disconnect"))
        XCTAssertEqual(audioCommands(pendant), [subscribeAudio, unsubscribeAudio])
    }

    /// PAUSE-BLE2: connecting to 3.0.21 while paused subscribes for the version read, then turns live audio off.
    func testOlderFirmwareConnectWhilePausedTurnsLiveAudioOffAndStaysCapturing() throws {
        let pendant = CustodyPendant(); pendant.legacy = true; let clock = ManualScheduler()
        let pauses = try openPause(clock)
        let session = connect(pendant, persistence: MemoryPersistence(), version: "3.0.21", clock: clock, pauses: pauses)
        XCTAssertEqual(audioCommands(pendant), [subscribeAudio, unsubscribeAudio])
        XCTAssertEqual(session.state, "Capturing")
        XCTAssertEqual(session.liveAudioStatus, "Off while paused")
        clock.advance(30 * 60_000)
        XCTAssertFalse(pendant.transport.commands.contains("disconnect"), "silence while paused is not a stall")
        XCTAssertTrue(session.resume(source: .app))
        XCTAssertEqual(audioCommands(pendant), [subscribeAudio, unsubscribeAudio, subscribeAudio])
    }
    /// PAUSE-BLE2: older firmware drops audio while live audio is off, so a pause that does not end on the clock
    /// (a charging or Bluetooth rule, Shortcuts) keeps the pendant's 5 s wake; otherwise capture stays off until Recap opens.
    func testOlderFirmwareOpenPauseKeepsThePendantWake() throws {
        let pendant = CustodyPendant(); pendant.legacy = true; let clock = ManualScheduler()
        let pauses = try openPause(clock)
        let session = connect(pendant, persistence: MemoryPersistence(), version: "3.0.21", clock: clock, pauses: pauses,
                              battery: true, appState: { "background" })
        XCTAssertEqual(audioCommands(pendant), [subscribeAudio, unsubscribeAudio])
        clock.advance(30 * 60_000)
        XCTAssertEqual(batteryCommands(pendant).last, subscribeBattery, "the 5 s wake stays on through the whole pause")
        XCTAssertTrue(session.resume(source: .app))
        XCTAssertEqual(audioCommands(pendant), [subscribeAudio, unsubscribeAudio, subscribeAudio])
    }
    func testOpenPauseAndReconnectWhilePausedKeepLiveAudioAndBatteryNotificationsOff() throws {
        let pendant = CustodyPendant(); let clock = ManualScheduler()
        let pauses = try openPause(clock)
        let session = connect(pendant, persistence: MemoryPersistence(), clock: clock, pauses: pauses, battery: true,
                              appState: { "background" })
        XCTAssertEqual(audioCommands(pendant), [unsubscribeAudio])
        XCTAssertEqual(batteryCommands(pendant), [subscribeBattery, unsubscribeBattery], "on only until the final read is done")
        XCTAssertEqual(session.state, "Capturing")
        let infos = pendant.infos
        clock.advance(30 * 60_000)
        XCTAssertEqual(pendant.infos, infos, "no ring polls while paused")
        XCTAssertLessThanOrEqual(pendant.transport.commands.filter { $0 == "read:\(OmiGATT.battery)" }.count, 4,
                                 "a paused session is not streaming: background battery reads stay slow")
        pendant.transport.emit(.disconnected("range"))
        pendant.transport.commands.removeAll()
        link(pendant, battery: true)
        XCTAssertEqual(audioCommands(pendant), [unsubscribeAudio])
        XCTAssertEqual(batteryCommands(pendant), [subscribeBattery, unsubscribeBattery])
        XCTAssertEqual(session.state, "Capturing")
        XCTAssertFalse(pendant.transport.commands.contains("disconnect"))
    }
    /// Sync-only keeps the pendant's 5 s battery notification on (live audio is off, so it is the only regular wake of a
    /// suspended app), polls the ring in batches, and turns the notification off only for an open-ended pause.
    func testSyncOnlyOffScreenPollsInBatchesKeepsThePendantWakeAndLosesNothing() throws {
        let pendant = CustodyPendant(); pendant.capacity = 10_000_000 // About 11 days of audio, like an SD card.
        let memory = MemoryPersistence(); let clock = ManualScheduler()
        let pauses = try pauseStore()
        let session = connect(pendant, persistence: memory, clock: clock, pauses: pauses, batterySaver: true, battery: true,
                              appState: { "background" })
        XCTAssertEqual(batteryCommands(pendant), [subscribeBattery], "the wake that runs the ring batches")
        XCTAssertEqual(audioCommands(pendant), [unsubscribeAudio])
        let infos = pendant.infos
        for _ in 1...30 { // Half an hour of recording, written to the pendant ring.
            pendant.records += (0..<10).map { _ in CustodyPendant.record(2, timestamp: seconds(clock.now)) }
            clock.advance(60_000)
        }
        XCTAssertEqual(pendant.infos - infos, 12, "six 5-minute batches, each an INFO, a read and the INFO that finds the ring empty")
        XCTAssertEqual(pendant.readSequence, 304); XCTAssertEqual(memory.ring.count, 600, "every record is kept")
        XCTAssertEqual(audioCommands(pendant), [unsubscribeAudio], "no mic check or fallback while the ring grows")
        XCTAssertEqual(batteryCommands(pendant), [subscribeBattery])
        XCTAssertGreaterThanOrEqual(pendant.transport.commands.filter { $0 == "read:\(OmiGATT.battery)" }.count, 25,
                                    "the level is read about every minute while recording")
        XCTAssertFalse(memory.events.contains { $0.kind == "battery_saver_fallback" })
        // Suspended for three hours (no timer runs) while the pendant keeps recording; a pendant event wakes the app.
        pendant.records += (0..<50).map { _ in CustodyPendant.record(4, timestamp: seconds(clock.now + 60_000)) }
        clock.now += 3 * 3_600_000
        pendant.transport.emit(.value(OmiGATT.chargingStatus, Data([0])))
        XCTAssertEqual(pendant.readSequence, 354); XCTAssertEqual(memory.ring.count, 700, "the overdue batch runs on wake")
        XCTAssertFalse(memory.events.contains { $0.kind == "battery_saver_fallback" }, "a suspension is not a stalled sync")
        XCTAssertEqual(audioCommands(pendant), [unsubscribeAudio])
        // The mic sleeps for two hours: the wake stays on, since nothing else would tell the app when the mic wakes.
        clock.advance(2 * 3_600_000)
        XCTAssertEqual(batteryCommands(pendant), [subscribeBattery])
        // An open-ended pause two hours after the last audio: off after its final read; Resume turns it back on.
        XCTAssertTrue(session.pause(source: .app, length: .untilResume))
        XCTAssertEqual(batteryCommands(pendant), [subscribeBattery, unsubscribeBattery])
        XCTAssertEqual(session.liveAudioStatus, "Off while paused", "live audio was already off; the label follows the pause")
        clock.advance(30 * 60_000)
        XCTAssertEqual(batteryCommands(pendant), [subscribeBattery, unsubscribeBattery])
        XCTAssertTrue(session.resume(source: .app))
        XCTAssertEqual(batteryCommands(pendant), [subscribeBattery, unsubscribeBattery, subscribeBattery])
        XCTAssertNotEqual(session.liveAudioStatus, "Off while paused")
        // Bugbot review: a pause right after talking keeps the wake until 15 min after that audio, so the conversation
        // before the pause closes and gets its recap with the screen off; then it goes.
        clock.advance(60_000) // Past the 10 s after the pause that a ring read still drops (R131).
        let talked = clock.now, before = memory.ring.count
        pendant.records += (0..<10).map { _ in CustodyPendant.record(5, timestamp: seconds(talked)) }
        clock.advance(5 * 60_000 + 10_000) // The next batch stores it.
        let kept = memory.ring.count
        XCTAssertGreaterThan(kept, before)
        XCTAssertTrue(session.pause(source: .app, length: .untilResume))
        XCTAssertEqual(memory.ring.count, kept)
        XCTAssertEqual(batteryCommands(pendant), [subscribeBattery, unsubscribeBattery, subscribeBattery])
        clock.advance(talked + 14 * 60_000 - clock.now)
        XCTAssertEqual(batteryCommands(pendant), [subscribeBattery, unsubscribeBattery, subscribeBattery])
        clock.advance(2 * 60_000)
        XCTAssertEqual(batteryCommands(pendant), [subscribeBattery, unsubscribeBattery, subscribeBattery, unsubscribeBattery])
    }
    /// Bugbot review: an Ask pause or resume (the store changed, then `didChangePause`) goes through the same Bluetooth
    /// policy as the Pause sheet.
    func testAnAskPauseAndResumeFollowTheBluetoothPolicy() throws {
        let pendant = CustodyPendant(); let memory = MemoryPersistence(); let clock = ManualScheduler()
        let directory = root(); try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let database = try RecapDatabase(path: directory.appendingPathComponent("recap.sqlite").path)
        let pauses = try CapturePauseStore(database: database)
        let session = connect(pendant, persistence: memory, clock: clock, pauses: pauses)
        pendant.transport.emit(.subscribed(OmiGATT.audioData))
        let ask = session.askCaptureActions(database: database)
        func askSet(paused: Bool) throws {
            let now = clock.now
            try database.queue.write { db in try CapturePauseStore.askSet(db, paused: paused, deadline: nil, now: now) }
            try pauses.reloadAfterAsk(); ask.didChangePause()
        }
        try askSet(paused: true)
        XCTAssertEqual(audioCommands(pendant), [subscribeAudio, unsubscribeAudio])
        XCTAssertEqual(session.liveAudioStatus, "Off while paused")
        clock.advance(1_000)
        try askSet(paused: false)
        XCTAssertEqual(audioCommands(pendant), [subscribeAudio, unsubscribeAudio, subscribeAudio])
        XCTAssertNotEqual(session.liveAudioStatus, "Off while paused")
    }
    /// Codex review: a mic check that starts right after an empty batch INFO brings the next poll forward, so speech
    /// that begins during the check is seen growing the ring and is not taken for a mic awake while storage stood still.
    func testMicCheckOffScreenPollsSoonSoSpeechDuringItIsNotAFault() {
        let pendant = CustodyPendant(); pendant.capacity = 10_000_000
        let memory = MemoryPersistence(); let clock = ManualScheduler()
        let session = connect(pendant, persistence: memory, clock: clock, batterySaver: true, appState: { "background" })
        clock.advance(300_000)
        XCTAssertEqual(audioCommands(pendant), [unsubscribeAudio, subscribeAudio], "the first still batch starts a mic check")
        pendant.transport.emit(.subscribed(OmiGATT.audioData))
        clock.advance(1_000)
        pendant.transport.emit(.value(OmiGATT.audioData, Data([1,0,0,0x98,1]))) // The owner starts talking at once...
        pendant.records.append(CustodyPendant.record(6, timestamp: seconds(clock.now))) // ...and the pendant stores it.
        clock.advance(15_000)
        XCTAssertFalse(memory.events.contains { $0.kind == "battery_saver_fallback" })
        XCTAssertEqual(session.gapCount, 0)
        XCTAssertEqual(memory.ring.count, 2)
        XCTAssertEqual(audioCommands(pendant), [unsubscribeAudio, subscribeAudio, unsubscribeAudio])
    }
    func testSyncOnlyQuietOwnerGetsFewMicChecksAndNoFallback() {
        let pendant = CustodyPendant(); pendant.capacity = 10_000_000
        let memory = MemoryPersistence(); let clock = ManualScheduler()
        connect(pendant, persistence: memory, clock: clock, batterySaver: true, appState: { "background" })
        clock.advance(30 * 60_000) // Silence: the ring never grows and the mic is asleep.
        let checks = memory.events.filter { $0.kind == "battery_saver_probe" && $0.detail.hasPrefix("No new pendant audio") }.count
        XCTAssertGreaterThanOrEqual(checks, 1)
        XCTAssertLessThanOrEqual(checks, 4, "each check that finds the mic asleep doubles the wait for the next")
        XCTAssertFalse(memory.events.contains { $0.kind == "battery_saver_fallback" })
        XCTAssertEqual(audioCommands(pendant).last, unsubscribeAudio)
    }

    // MARK: Battery Saver on 3.0.21
    // Delayed iOS reconnects are unreliable. Opening Recap or charging the phone triggers a pull; an iOS wake
    // triggers one only after a rest of at least an hour.

    private func disconnects(_ pendant: CustodyPendant) -> Int { pendant.transport.commands.filter { $0 == "disconnect" }.count }
    private func connects(_ pendant: CustodyPendant) -> Int { pendant.transport.commands.filter { $0.hasPrefix("connect") }.count }

    /// The real capture writer and conversation builder share a disk database. Inject only Bluetooth
    /// and the transcript chunks that would be produced from the live and offline audio.
    private struct RestRecaps {
        let persistence: DiskCapturePersistence
        let builder: ConversationBuilder

        init(_ directory: URL, _ clock: ManualScheduler) throws {
            persistence = try DiskCapturePersistence(directory: directory)
            var settle = ConversationRules.Settle.standard
            settle.aim = { .none }
            builder = ConversationBuilder(store: ProcessingStore(database: persistence.database), coverage: { _ in nil },
                                          now: { Int64(clock.now) },
                                          settings: { .init(provider: "xai", model: "grok-4.7", effort: "low") },
                                          tuning: .init(brief: nil, settle: settle), context: nil)
        }

        func words(_ start: UInt64, _ end: UInt64) throws {
            try persistence.database.queue.write { db in
                try db.execute(sql: "INSERT OR IGNORE INTO segment(id,start_time,uid) VALUES(1,0,'00000000-0000-0000-0000-000000000001')")
                try db.execute(sql: "INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine) VALUES(1,?,?,'some spoken words','fixture')",
                               arguments: [Double(start) / 1000, Double(end) / 1000])
                try db.execute(sql: "INSERT INTO transcript_change(segment_id,kind,start_time,end_time,words_changed,created_at) VALUES(1,'added',?,?,1,0)",
                               arguments: [Int64(start), Int64(end)])
            }
        }

        func recapEnds() throws -> [Int64] {
            try builder.drain()
            return try persistence.database.queue.read { db in
                try Int64.fetchAll(db, sql: """
                    SELECT conversation.end_time FROM job JOIN conversation ON CAST(job.target AS INTEGER)=conversation.id
                    WHERE job.kind='extract' ORDER BY job.id
                    """)
            }
        }
    }

    func testLongBatterySaverRestProducesOneRecapAfterThePull() throws {
        let pendant = CustodyPendant(); pendant.legacy = true
        let clock = ManualScheduler(), recaps = try RestRecaps(root(), clock)
        let rest = clock.now
        try recaps.words(rest - 80_000, rest - 10_000)
        var appState = "background"
        let session = connect(pendant, persistence: recaps.persistence, version: "3.0.21", clock: clock, batterySaver: true, appState: { appState })
        pendant.transport.linkEnded()
        clock.now += 4 * 3_600_000
        XCTAssertEqual(try recaps.recapEnds(), [], "nothing is written from just the start of the conversation")

        pendant.records.append(CustodyPendant.record(1, timestamp: seconds(rest + 10_000)))
        appState = "active"; session.becameActive()
        link(pendant, version: "3.0.21")
        XCTAssertEqual(pendant.readSequence, 5)
        let tailEnd = rest + 50_000
        try recaps.words(rest + 10_000, tailEnd)
        XCTAssertEqual(try recaps.recapEnds(), [Int64(tailEnd)], "one first recap covers both parts")
    }

    private func pullAfterBatterySaverRest(_ pendant: CustodyPendant, _ recaps: RestRecaps, _ clock: ManualScheduler,
                                           elapsed: UInt64, beforePull: () -> Void) {
        pendant.legacy = true
        var appState = "background"
        let session = connect(pendant, persistence: recaps.persistence, version: "3.0.21", clock: clock,
                              batterySaver: true, appState: { appState })
        pendant.transport.linkEnded()
        clock.now += elapsed
        beforePull()
        appState = "active"; session.becameActive()
        link(pendant, version: "3.0.21")
    }

    func testOvernightBatterySaverRestHoldsRecapBetweenMorningPullBatches() throws {
        try assertBatterySaverPullHoldsBetweenBatches(restDuration: 9 * 3_600_000, timeBeforeNextBatch: 0)
    }

    func testBatterySaverPullStartingJustBeforeEightHoursHoldsPastEightHours() throws {
        try assertBatterySaverPullHoldsBetweenBatches(restDuration: (7 * 60 + 55) * 60_000, timeBeforeNextBatch: 6 * 60_000)
    }

    private func assertBatterySaverPullHoldsBetweenBatches(restDuration: UInt64, timeBeforeNextBatch: UInt64) throws {
        let pendant = CustodyPendant()
        let clock = ManualScheduler(), recaps = try RestRecaps(root(), clock)
        let rest = clock.now, start = rest - 70_000
        let batchEnds = [rest + 10_000, rest + 20_000, rest + 30_000]
        try recaps.words(start, rest - 10_000)

        pullAfterBatterySaverRest(pendant, recaps, clock, elapsed: restDuration) {
            // READ takes at most 128 records; draft the previous batch before the next one is delivered.
            pendant.records = (0..<257).map { CustodyPendant.record(timestamp: seconds(rest) + UInt32($0 / 10)) }
            pendant.beforeRead = { [weak pendant] in
                guard let reads = pendant?.reads, reads == 2 || reads == 3 else { return }
                if reads == 2 { clock.now += timeBeforeNextBatch }
                let end = batchEnds[reads - 2]
                do {
                    try recaps.words(end - 8_000, end)
                    let recapEnds = try recaps.recapEnds()
                    XCTAssertEqual(recapEnds, [], "a partial transcript must not queue a recap mid-pull")
                } catch { XCTFail("Could not drain the previous batch: \(error)") }
            }
        }

        XCTAssertEqual(pendant.reads, 3)
        let end = batchEnds[2]
        try recaps.words(end - 8_000, end)
        XCTAssertEqual(try recaps.recapEnds(), [Int64(end)])
        let starts = try recaps.persistence.database.queue.read { db in
            try Int64.fetchAll(db, sql: "SELECT start_time FROM conversation WHERE state='closed'")
        }
        XCTAssertEqual(starts, [Int64(start)], "the one recap also includes the speech from before the rest")
    }

    func testStalledMorningPullAfterOvernightRestUsesOnlyTwoHoursFromReconnect() throws {
        let pendant = CustodyPendant()
        let clock = ManualScheduler(), recaps = try RestRecaps(root(), clock)
        let end = clock.now - 20_000
        try recaps.words(end - 50_000, end)
        pullAfterBatterySaverRest(pendant, recaps, clock, elapsed: 9 * 3_600_000) { pendant.silent = true }
        try recaps.persistence.setPendantBacklog(firstSeen: nil) // A status notification is not a completed read.

        clock.now += 2 * 3_600_000 - 1
        XCTAssertEqual(try recaps.recapEnds(), [], "the connection came back, but its storage did not answer")
        clock.now += 1
        XCTAssertEqual(try recaps.recapEnds(), [Int64(end)], "the morning pull cannot hold the recap beyond two hours")
    }

    func testBatterySaverRestWithoutAPullReleasesAtEightHours() throws {
        let pendant = CustodyPendant(); pendant.legacy = true
        let clock = ManualScheduler(), recaps = try RestRecaps(root(), clock)
        let end = clock.now - 20_000
        try recaps.words(end - 50_000, end)
        connect(pendant, persistence: recaps.persistence, version: "3.0.21", clock: clock, batterySaver: true, appState: { "background" })
        pendant.transport.linkEnded()
        clock.now += 8 * 3_600_000 - 1
        XCTAssertEqual(try recaps.recapEnds(), [])
        clock.now += 1
        XCTAssertEqual(try recaps.recapEnds(), [Int64(end)], "a missing pendant cannot hold the recap forever")
    }

    func testBatterySaverRestDoesNotDelayTalkThatFinishedBeforeIt() throws {
        let pendant = CustodyPendant(); pendant.legacy = true
        let clock = ManualScheduler(), recaps = try RestRecaps(root(), clock)
        let quietEnd = clock.now - 15 * 60_000, tapEnd = clock.now - 90_000
        try recaps.words(quietEnd - 50_000, quietEnd)
        try recaps.words(tapEnd - 50_000, tapEnd)
        try recaps.persistence.newConversation(at: clock.now - 70_000)
        try recaps.words(clock.now - 60_000, clock.now - 1_000)
        connect(pendant, persistence: recaps.persistence, version: "3.0.21", clock: clock, batterySaver: true, appState: { "background" })
        pendant.transport.linkEnded()
        clock.now += 30_000
        XCTAssertEqual(try recaps.recapEnds(), [Int64(quietEnd)], "the explicit end still gets its usual three minutes to settle")
        clock.now += 19 * 60_000 + 30_000
        XCTAssertEqual(try recaps.recapEnds(), [Int64(quietEnd), Int64(tapEnd)], "quiet or an explicit end before the rest can still settle")
    }

    func testStuckBatterySaverPullKeepsTheTwoHourLimit() throws {
        let pendant = CustodyPendant(); pendant.legacy = true
        let clock = ManualScheduler(), recaps = try RestRecaps(root(), clock)
        let end = clock.now - 20_000
        try recaps.words(end - 50_000, end)
        var appState = "background"
        let session = connect(pendant, persistence: recaps.persistence, version: "3.0.21", clock: clock, batterySaver: true, appState: { appState })
        pendant.transport.linkEnded()
        clock.now += 3 * 3_600_000
        pendant.silent = true  // The connection comes up but storage never answers.
        appState = "active"; session.becameActive()
        link(pendant, version: "3.0.21")
        clock.now += 2 * 3_600_000 - 1
        XCTAssertEqual(try recaps.recapEnds(), [])
        clock.now += 1
        XCTAssertEqual(try recaps.recapEnds(), [Int64(end)])
    }

    func testBatterySaverPullRetryDoesNotExtendTheFirstReconnectDeadline() throws {
        try assertBatterySaverPullRetryKeepsDeadline(restDuration: (7 * 60 + 55) * 60_000)
    }

    func testBatterySaverPullAtSixHoursDoesNotRestartItsClockOnRetry() throws {
        // The transfer deadline coincides with the original rest deadline.
        try assertBatterySaverPullRetryKeepsDeadline(restDuration: 6 * 3_600_000)
    }

    func testBatterySaverPullRetryUsesTheSavedStartFromAnOlderBuild() throws {
        let clock = ManualScheduler(), recaps = try RestRecaps(root(), clock)
        let rest = clock.now, end = rest - 20_000
        let firstPull = rest + (7 * 60 + 55) * 60_000
        try recaps.words(end - 50_000, end)
        // The older build saw unread audio but kept the original eight-hour deadline.
        try recaps.persistence.database.queue.write { db in
            try db.execute(sql: "INSERT INTO pendant_backlog(id,first_seen,tail_from,rest_until) VALUES(1,?,?,?)",
                           arguments: [Int64(firstPull), Int64(rest), Int64(rest + 8 * 3_600_000)])
        }
        try recaps.persistence.updatePendantTail(.connected(at: firstPull + 60_000))

        clock.now = firstPull + 2 * 3_600_000 - 1
        XCTAssertEqual(try recaps.recapEnds(), [])
        clock.now += 1
        XCTAssertEqual(try recaps.recapEnds(), [Int64(end)], "an upgrade must not start the transfer clock over")
    }

    private func assertBatterySaverPullRetryKeepsDeadline(restDuration: UInt64) throws {
        let pendant = CustodyPendant()
        let clock = ManualScheduler(), recaps = try RestRecaps(root(), clock)
        let end = clock.now - 20_000
        try recaps.words(end - 50_000, end)
        pullAfterBatterySaverRest(pendant, recaps, clock, elapsed: restDuration) { pendant.silent = true }

        clock.now += 115 * 60_000
        XCTAssertEqual(try recaps.recapEnds(), [], "the first transfer still has five minutes left")
        try recaps.persistence.setPendantBacklog(firstSeen: nil) // A storage status notification is not a completed read.
        pendant.transport.linkEnded()
        link(pendant, version: "3.0.21")
        clock.now += 5 * 60_000 - 1
        XCTAssertEqual(try recaps.recapEnds(), [], "a retry does not shorten the first transfer's wait")
        clock.now += 1
        XCTAssertEqual(try recaps.recapEnds(), [Int64(end)], "only the first reconnect starts the transfer clock")
    }

    func testLongBatterySaverRestStillHoldsTheRecapAfterRelaunch() throws {
        let directory = root(), clock = ManualScheduler()
        let defaults = UserDefaults(suiteName: "RingCustody.\(UUID().uuidString)")!
        let pendant = CustodyPendant(); pendant.legacy = true
        do {
            let recaps = try RestRecaps(directory, clock)
            try recaps.words(clock.now - 60_000, clock.now - 10_000)
            connect(pendant, persistence: recaps.persistence, version: "3.0.21", clock: clock,
                    batterySaver: true, defaults: defaults, appState: { "background" })
            XCTAssertEqual(disconnects(pendant), 1)
            // The process exits before Bluetooth delivers the disconnect callback.
            sessions.removeAll()
        }
        clock.now += 4 * 3_600_000
        let recaps = try RestRecaps(directory, clock), transport = ScriptedTransport()
        let relaunched = CaptureSession(transport: transport, persistence: recaps.persistence, scheduler: clock,
                                        preferences: defaults, appState: { "background" })
        relaunched.start(); transport.emit(.power(true))
        XCTAssertFalse(transport.commands.contains("connect"), "relaunch does not end the rest")
        XCTAssertEqual(try recaps.recapEnds(), [], "the close reads the saved hold, not a timer in the old process")
    }

    func testOrdinaryDropAfterAnExpiredRestUsesItsOwnTwoHours() throws {
        let pendant = CustodyPendant(); pendant.legacy = true
        let clock = ManualScheduler(), recaps = try RestRecaps(root(), clock)
        var appState = "background"
        let session = connect(pendant, persistence: recaps.persistence, version: "3.0.21", clock: clock, batterySaver: true, appState: { appState })
        pendant.transport.linkEnded()
        clock.now += 3 * 3_600_000
        pendant.silent = true
        appState = "active"; session.becameActive()
        link(pendant, version: "3.0.21")

        clock.now += 2 * 3_600_000 + 1
        let end = clock.now - 1_000
        try recaps.words(end - 60_000, end)
        pendant.transport.linkEnded() // A new loss of the active link, not part of the planned rest.
        clock.now += 2 * 3_600_000 - 1
        XCTAssertEqual(try recaps.recapEnds(), [])
        clock.now += 1
        XCTAssertEqual(try recaps.recapEnds(), [Int64(end)])
    }

    /// Off screen, once the storage read finds nothing unread, Recap lets go so the pendant records to its storage and
    /// asks for no reconnect. The rest is no drop: no gap, no failure. Opening Recap pulls what the pendant recorded;
    /// leaving the screen with the storage read rests again.
    func testBatterySaverOnOlderFirmwareRestsOffScreenAndPullsWhenRecapOpens() throws {
        let pendant = CustodyPendant(); pendant.legacy = true
        let memory = MemoryPersistence(); let clock = ManualScheduler(); var appState = "background"
        let session = connect(pendant, persistence: memory, version: "3.0.21", clock: clock, batterySaver: true,
                              appState: { appState })
        XCTAssertEqual(disconnects(pendant), 1, "the empty storage read lets go of the pendant")
        XCTAssertEqual(session.restingSince, clock.now)
        pendant.transport.linkEnded()
        XCTAssertEqual(connects(pendant), 1, "only Pair's connect: a rest asks iOS for nothing")
        XCTAssertFalse(pendant.transport.commands.contains { $0.hasPrefix("connect after") })
        XCTAssertFalse(session.connected)
        XCTAssertEqual(session.gapCount, 0, "a rest is not lost audio")
        XCTAssertEqual(memory.events.filter { $0.kind == "battery_saver_rest" }.count, 1)
        XCTAssertNil(memory.backlogFirstSeen, "a rest never stops every recap closing with the phone locked")
        XCTAssertEqual(memory.tailFrom, clock.now, "talk that ended before the rest closes; talk still going waits for the pull")
        // The owner opens Recap two hours later; the pendant recorded two records meanwhile.
        clock.advance(2 * 3_600_000)
        XCTAssertNotNil(session.restingSince, "no timer ends a rest")
        appState = "active"; session.becameActive()
        XCTAssertNil(session.restingSince)
        XCTAssertEqual(pendant.transport.commands.last, "connect")
        pendant.records.append(CustodyPendant.record(1)); pendant.records.append(CustodyPendant.record(3))
        link(pendant, version: "3.0.21")
        XCTAssertFalse(memory.ring.isEmpty, "the two hours on the pendant are pulled")
        XCTAssertEqual(pendant.readSequence, 6)
        XCTAssertNil(memory.tailFrom, "the pull settles the tail")
        XCTAssertEqual(session.gapCount, 0)
        XCTAssertEqual(disconnects(pendant), 1, "on screen Recap keeps the pendant")
        appState = "background"
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        XCTAssertEqual(disconnects(pendant), 2, "leaving the screen rests again")
        XCTAssertEqual(session.restingSince, clock.now)
    }
    /// On screen Recap keeps the pendant and streams: opening the app is a pull plus live audio.
    func testBatterySaverKeepsThePendantWhileOnScreenAndRestsWhenLeaving() throws {
        let pendant = CustodyPendant(); pendant.legacy = true
        var appState = "active"
        let session = connect(pendant, persistence: MemoryPersistence(), version: "3.0.21", batterySaver: true,
                              appState: { appState })
        XCTAssertEqual(disconnects(pendant), 0)
        XCTAssertNil(session.restingSince)
        appState = "background"
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        XCTAssertEqual(disconnects(pendant), 1, "leaving the screen with the storage read lets go")
    }
    /// Must-pass (recording), hunt 3 item 3: leaving the screen mid-conversation does not let go of the pendant.
    /// The rest waits for two minutes without live audio, so the rest of the talk is not left on the pendant (where a
    /// pull after the 2-hour tail cap would leave its recap written from the start alone).
    func testBatterySaverWaitsForAQuietStretchBeforeLettingGo() throws {
        let pendant = CustodyPendant(); pendant.legacy = true
        let memory = MemoryPersistence(); let clock = ManualScheduler(); var appState = "active"
        let session = connect(pendant, persistence: memory, version: "3.0.21", clock: clock, batterySaver: true, battery: true,
                              appState: { appState })
        pendant.transport.emit(.value(OmiGATT.audioData, Data([1, 0, 0, 0x98, 1])))
        appState = "background"
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        XCTAssertEqual(disconnects(pendant), 0, "talk heard just now keeps the pendant")
        XCTAssertNil(session.restingSince)
        clock.advance(60_000)
        pendant.transport.emit(.value(OmiGATT.audioData, Data([2, 0, 0, 0x98, 1])))
        clock.advance(110_000); pendant.transport.emit(.value(OmiGATT.battery, Data([80])))
        XCTAssertEqual(disconnects(pendant), 0, "the talk went on a minute later: still connected")
        clock.advance(15_000); pendant.transport.emit(.value(OmiGATT.battery, Data([80])))
        XCTAssertEqual(disconnects(pendant), 1, "two quiet minutes: it lets go")
        XCTAssertNotNil(session.restingSince)
        XCTAssertEqual(memory.events.filter { $0.kind == "battery_saver_rest_wait" }.count, 1)
    }
    /// Steady sound (a car, a TV) cannot hold the pendant forever: the wait for quiet ends after five minutes.
    func testBatterySaverRestsAfterFiveMinutesOfSteadySound() throws {
        let pendant = CustodyPendant(); pendant.legacy = true
        let clock = ManualScheduler(); var appState = "active"
        let session = connect(pendant, persistence: MemoryPersistence(), version: "3.0.21", clock: clock, batterySaver: true, battery: true,
                              appState: { appState })
        var id: UInt8 = 1
        pendant.transport.emit(.value(OmiGATT.audioData, Data([id, 0, 0, 0x98, 1])))
        appState = "background"
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        for _ in 0..<9 {
            clock.advance(30_000); id += 1
            pendant.transport.emit(.value(OmiGATT.audioData, Data([id, 0, 0, 0x98, 1])))
            pendant.transport.emit(.value(OmiGATT.battery, Data([80])))
        }
        XCTAssertEqual(disconnects(pendant), 0, "four and a half minutes of sound: still waiting")
        clock.advance(31_000); id += 1
        pendant.transport.emit(.value(OmiGATT.audioData, Data([id, 0, 0, 0x98, 1])))
        pendant.transport.emit(.value(OmiGATT.battery, Data([80])))
        XCTAssertEqual(disconnects(pendant), 1, "five minutes: it rests anyway")
        XCTAssertNotNil(session.restingSince)
    }
    /// Locking the phone while a firmware update downloads or saves stored audio must not let go of the pendant
    /// before the updater takes the link.
    func testNoRestWhileAFirmwareUpdateIsBeingPrepared() throws {
        let pendant = CustodyPendant(); pendant.legacy = true
        var appState = "active"
        let session = connect(pendant, persistence: MemoryPersistence(), version: "3.0.21", batterySaver: true,
                              appState: { appState })
        session.holdRestForFirmware()
        appState = "background"
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        XCTAssertEqual(disconnects(pendant), 0)
        XCTAssertNil(session.restingSince)
    }
    /// The charger pull ends a rest of any age, once; nothing else off screen does.
    func testChargingPullsARestOfAnyAge() throws {
        let pendant = CustodyPendant(); pendant.legacy = true; let clock = ManualScheduler()
        let session = connect(pendant, persistence: MemoryPersistence(), version: "3.0.21", clock: clock, batterySaver: true,
                              appState: { "background" })
        pendant.transport.linkEnded()
        clock.now += 5 * 3_600_000
        XCTAssertNotNil(session.restingSince, "only opening Recap or charging ends a rest")
        XCTAssertEqual(connects(pendant), 1)
        session.chargingWake()
        XCTAssertNil(session.restingSince)
        XCTAssertEqual(pendant.transport.commands.last, "connect")
        session.chargingWake()
        XCTAssertEqual(connects(pendant), 2, "no second connect while one is outstanding")
        let other = CustodyPendant(); other.legacy = true
        let second = connect(other, persistence: MemoryPersistence(), version: "3.0.21", batterySaver: true, appState: { "background" })
        other.transport.linkEnded()
        second.chargingWake()
        XCTAssertNil(second.restingSince)
        XCTAssertEqual(other.transport.commands.last, "connect")
    }
    /// The rest's start, for the charger pull; nil when not resting.
    func testRestStartedReadsTheSavedRest() {
        let defaults = UserDefaults(suiteName: "RestStarted.\(UUID().uuidString)")!
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertNil(CaptureSession.restStarted(preferences: defaults))
        defaults.set(Double(1_800_000_000_000), forKey: CaptureSession.restPreference)
        XCTAssertEqual(CaptureSession.restStarted(preferences: defaults), now)
    }
    /// Opening Recap after a rest asked for the disconnect but before the link closed: the disconnect is still a rest,
    /// not a drop (no Pendant Connection gap), and Recap reconnects at once.
    func testARestEndedBeforeTheLinkClosesReconnectsAtOnceWithoutAGap() throws {
        let pendant = CustodyPendant(); pendant.legacy = true
        let memory = MemoryPersistence(); var appState = "background"
        let session = connect(pendant, persistence: memory, version: "3.0.21", batterySaver: true, appState: { appState })
        XCTAssertEqual(disconnects(pendant), 1, "the rest asked to let go")
        appState = "active"
        session.becameActive()
        XCTAssertNil(session.restingSince)
        pendant.transport.linkEnded()
        XCTAssertEqual(pendant.transport.commands.last, "connect", "reconnects once the rest has ended")
        XCTAssertNil(session.restingSince)
        XCTAssertEqual(memory.events.filter { $0.kind == "disconnected" }.map(\.detail),
                       ["Battery Saver rest ended before the link closed; reconnecting"])
    }
    func testAnIntentionalRestNeverFiresDisconnectRoutinesWhileWaitingForThePull() throws {
        for endsRestBeforeDisconnect in [false, true] {
            let pendant = CustodyPendant(); pendant.legacy = true
            let memory = MemoryPersistence(), clock = ManualScheduler(), pauses = try pauseStore()
            let session = connect(pendant, persistence: memory, version: "3.0.21", clock: clock, pauses: pauses,
                                  appState: { "background" })
            let defaults = UserDefaults(suiteName: "RestRoutine.\(UUID().uuidString)")!
            let rules = RecordingRuleStore(defaults: defaults)
            rules.save(RecordingRule(trigger: RuleTrigger(thing: .pendantConnected, moment: .ends), actions: [.stop, .bookmark]))
            let controller = RecordingRuleController(store: rules, target: session, calendarSource: nil, places: nil,
                                                     scheduler: clock, defaults: defaults)
            session.rules = controller
            controller.start(); controller.signal(.pendantConnected, true)

            session.setBatterySaver(true)
            XCTAssertNotNil(session.restingSince)
            if endsRestBeforeDisconnect { session.chargingWake() }
            pendant.transport.linkEnded()
            if !endsRestBeforeDisconnect { session.chargingWake() }
            XCTAssertEqual(connects(pendant), 2)
            clock.advance(UInt64(CaptureSession.pendantLinkGrace * 1000) + 1_000)
            XCTAssertFalse(session.connected)
            XCTAssertEqual(controller.currentState.signals[.pendantConnected], true)
            XCTAssertTrue(pauses.intervals.isEmpty, "a planned disconnect cannot pause recording")
            XCTAssertTrue(memory.bookmarks.isEmpty, "a planned disconnect cannot fire a bookmark")

            let speech = UInt32(clock.now / 1000)
            pendant.records.append(CustodyPendant.record(timestamp: speech))
            link(pendant, version: "3.0.21")
            XCTAssertEqual(memory.ring.map(\.arrivalUnixMilliseconds), [UInt64(speech) * 1000, UInt64(speech) * 1000 + 20])
        }
    }
    /// A pause during a rest (a tap on the card or a rule) is kept and connects at once, so the pendant stops storing
    /// audio; connected and paused, Recap does not rest again until the pause ends.
    func testAPauseDuringARestConnectsAndStaysConnected() throws {
        let pendant = CustodyPendant(); pendant.legacy = true
        let pauses = try CapturePauseStore(database: try RecapDatabase(path: ":memory:"))
        let session = connect(pendant, persistence: MemoryPersistence(), version: "3.0.21", pauses: pauses, batterySaver: true,
                              appState: { "background" })
        pendant.transport.linkEnded()
        XCTAssertNotNil(session.restingSince)
        XCTAssertTrue(session.pause(source: .app, length: .untilResume), "a pause is not refused while the pendant rests")
        XCTAssertNil(session.restingSince)
        XCTAssertEqual(pendant.transport.commands.last, "connect")
        let before = disconnects(pendant)
        link(pendant, version: "3.0.21")
        XCTAssertNil(session.restingSince)
        XCTAssertEqual(disconnects(pendant), before, "paused, the pendant stays connected with live audio off")
    }

    func testPauseDuringARestResumesLiveBeforeReturningToRest() throws {
        for speaksAfterResume in [false, true] {
            let pendant = CustodyPendant(); pendant.legacy = true
            let memory = MemoryPersistence(); let clock = ManualScheduler()
            let session = connect(pendant, persistence: memory, version: "3.0.21", clock: clock, pauses: try pauseStore(),
                                  batterySaver: true, appState: { "background" })
            pendant.transport.linkEnded()
            let end = clock.now + 15 * 60_000 + 500
            XCTAssertTrue(session.pause(source: .app, until: end))
            clock.advance(2_000)
            pendant.records = [CustodyPendant.record(10, timestamp: seconds(clock.now - 1_000))]
            link(pendant, version: "3.0.21", battery: true)
            XCTAssertTrue(memory.ring.isEmpty, "discard paused audio stored before reconnect")

            clock.advance(end - clock.now)
            pendant.transport.emit(.value(OmiGATT.battery, Data([80])))
            XCTAssertEqual(audioCommands(pendant).last, subscribeAudio, "live capture resumes at expiry")
            XCTAssertNil(session.restingSince, "do not let the pendant store speech inside the trailing discard margin")
            let speech = Data([0x98, 20])
            if speaksAfterResume {
                // A stock pendant only records this speech to the ring if Battery Saver lets go.
                if session.restingSince != nil {
                    pendant.transport.linkEnded()
                    pendant.records.append(CustodyPendant.record(20, timestamp: seconds(clock.now + 1_000)))
                } else {
                    pendant.transport.emit(.subscribed(OmiGATT.audioData))
                    pendant.transport.emit(.value(OmiGATT.audioData, Data([1, 0, 0]) + speech))
                }
            }
            clock.advance(10_999)
            pendant.transport.emit(.value(OmiGATT.battery, Data([80])))
            XCTAssertNil(session.restingSince, "leave one second for whole-second ring stamps")
            clock.advance(speaksAfterResume ? 120_000 : 1)
            pendant.transport.emit(.value(OmiGATT.battery, Data([80])))
            XCTAssertNotNil(session.restingSince, "the normal rest still happens after the margin and any speech")
            if session.connected { pendant.transport.linkEnded() }
            session.chargingWake()
            pendant.records.append(CustodyPendant.record(30, timestamp: seconds(clock.now)))
            link(pendant, version: "3.0.21")
            XCTAssertEqual(memory.live.map(\.opus), speaksAfterResume ? [speech] : [])
            XCTAssertEqual(memory.ring.map(\.opus), [Data([0x98, 30]), Data([0x98, 31])],
                           "the next pull keeps speech recorded during the later rest")
        }
    }
    /// Turning Battery Saver off during a rest connects at once.
    func testTurningBatterySaverOffDuringARestConnectsNow() throws {
        let pendant = CustodyPendant(); pendant.legacy = true
        let session = connect(pendant, persistence: MemoryPersistence(), version: "3.0.21", batterySaver: true, appState: { "background" })
        pendant.transport.linkEnded()
        session.setBatterySaver(false)
        XCTAssertNil(session.restingSince)
        XCTAssertEqual(pendant.transport.commands.last, "connect")
    }
    /// Never rests while paused (3.0.21 keeps nothing while connected with live audio off, but would store paused audio
    /// while disconnected), nor on custody firmware, where Battery Saver keeps the connection with live audio off.
    func testBatterySaverDoesNotRestWhilePausedOrOnCustodyFirmware() throws {
        let pendant = CustodyPendant(); pendant.legacy = true; let clock = ManualScheduler()
        let session = connect(pendant, persistence: MemoryPersistence(), version: "3.0.21", clock: clock, pauses: try openPause(clock),
                              batterySaver: true, appState: { "background" })
        clock.advance(10 * 60_000)
        XCTAssertEqual(disconnects(pendant), 0)
        XCTAssertNil(session.restingSince)
        let custody = CustodyPendant()
        let other = connect(custody, persistence: MemoryPersistence(), batterySaver: true, appState: { "background" })
        XCTAssertEqual(disconnects(custody), 0)
        XCTAssertNil(other.restingSince)
    }
}
