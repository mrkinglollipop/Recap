import XCTest
import Combine
import GRDB
import CoreBluetooth
import UIKit
@testable import Recap

final class CaptureSessionTests: XCTestCase {
    private var transport: ScriptedTransport!
    private var persistence: MemoryPersistence!
    private var clock: ManualScheduler!
    private var defaults: UserDefaults!
    private var accountSettings: AccountSettings!
    private var session: CaptureSession!
    /// What the main session reports as the app state; tests of on-screen behavior set "active".
    private var screen = "background"
    private let device = UUID(uuidString: "11111111-1111-1111-1111-111111111111")!
    override func setUpWithError() throws {
        transport = ScriptedTransport(); persistence = MemoryPersistence(); clock = ManualScheduler()
        defaults = UserDefaults(suiteName: "CaptureTests.\(UUID().uuidString)")!
        accountSettings = try AccountSettings(database: RecapDatabase(path: ":memory:"))
        session = CaptureSession(transport: transport, persistence: persistence, scheduler: clock, preferences: defaults,
                                 settings: accountSettings, appState: { [unowned self] in self.screen })
        session.start(); transport.emit(.power(true)); session.select(device); transport.emit(.connected(device))
    }
    private func primary(firmware: Bool = true) {
        var chars: Set<UUID> = [OmiGATT.timeWrite, OmiGATT.codec, OmiGATT.audioData]
        if firmware { chars.insert(OmiGATT.firmware) }
        transport.emit(.characteristics(chars, primary: true))
    }
    private func storage(firmware: Bool = true) {
        primary(firmware: firmware)
        transport.emit(.characteristics([OmiGATT.storageControl], primary: false))
        if firmware { transport.emit(.value(OmiGATT.firmware, Data("3.0.21".utf8))) }
        transport.emit(.subscribed(OmiGATT.storageControl))
    }
    private func info(read: UInt64, write: UInt64, dropped: UInt64 = 0) {
        var data = Data([2]); data.appendInteger(read, bigEndian: true); data.appendInteger(write, bigEndian: true)
        data.appendInteger(UInt32(1000), bigEndian: true); data.appendInteger(dropped, bigEndian: true); data.appendInteger(UInt16(444), bigEndian: true)
        transport.emit(.value(OmiGATT.storageControl, data))
    }
    private func begin(_ start: UInt64, count: UInt32) {
        var data = Data([5]); data.appendInteger(start, bigEndian: true); data.appendInteger(count, bigEndian: true)
        transport.emit(.value(OmiGATT.storageControl, data))
    }
    private func record() -> Data {
        var data = Data(); data.appendInteger(UInt32(clock.now / 1000), bigEndian: true)
        data.append(contentsOf: [2, 0x98, 1, 2, 0x98, 2]); data.append(Data(repeating: 0, count: 444 - data.count)); return data
    }
    private func done(_ next: UInt64, status: UInt8 = 0) {
        var data = Data([4, status]); data.appendInteger(next, bigEndian: true); transport.emit(.value(OmiGATT.storageControl, data))
    }
    private func live(id: UInt16, index: UInt8 = 0) {
        var data = Data(); data.appendInteger(id); data.append(contentsOf: [index, 0x98, 1])
        transport.emit(.value(OmiGATT.audioData, data))
    }
    func testHundredPacketsInsideOneSecondPublishLastPacketAtMostTwice() {
        primary()
        var publications = 0
        let observation = session.$lastPacket.dropFirst().sink { _ in publications += 1 }
        for id in 0..<100 {
            live(id: UInt16(id))
            if id < 99 { clock.advance(10) }
        }
        withExtendedLifetime(observation) {
            XCTAssertLessThanOrEqual(publications, 2)
            XCTAssertEqual(session.lastPacket, 1_800_000_000_500)
        }
    }
    @MainActor
    func testCaptureLoggingReturnsWhileWriterIsHeldAndCommitsInOrder() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let disk = try DiskCapturePersistence(directory: directory)
        let local = CaptureSession(transport: ScriptedTransport(), persistence: disk, scheduler: ManualScheduler(),
                                   preferences: defaults, settings: accountSettings)
        let entered = expectation(description: "the database writer is in a transaction")
        let release = DispatchSemaphore(value: 0)
        disk.database.queue.asyncWrite({ _ in
            entered.fulfill()
            XCTAssertEqual(release.wait(timeout: .now() + 3), .success, "capture logging waited for the held writer")
        }, completion: { _, result in
            if case .failure(let error) = result { XCTFail("Holding the writer failed: \(error)") }
        })
        await fulfillment(of: [entered], timeout: 3)
        local.receive(.signal("first"))
        local.receive(.signal("second"))
        release.signal()

        // A write behind both log submissions observes what committed, in submission order.
        let details = try await disk.database.queue.write {
            try String.fetchAll($0, sql: "SELECT detail FROM connection_event WHERE kind='link_signal' ORDER BY id")
        }
        XCTAssertEqual(details, ["first", "second"])
    }
    func testConnectOrderReadsFirmwareBeforeAudioSubscriptionAndLegacyStillStartsAudio() {
        primary()
        XCTAssertFalse(transport.commands.contains("subscribe:\(OmiGATT.audioData)"))
        transport.emit(.value(OmiGATT.firmware, Data("3.0.21".utf8)))
        let commands = transport.commands
        let time = commands.firstIndex(of: "write:\(OmiGATT.timeWrite)")!
        let codec = commands.firstIndex(of: "read:\(OmiGATT.codec)")!
        let fw = commands.firstIndex(of: "read:\(OmiGATT.firmware)")!
        let audio = commands.firstIndex(of: "subscribe:\(OmiGATT.audioData)")!
        XCTAssertLessThan(time, fw); XCTAssertLessThan(codec, fw); XCTAssertLessThan(fw, audio)
        XCTAssertNotNil(commands.firstIndex(of: "optional"))
        XCTAssertEqual(transport.writes.first?.1.count, 4)
        transport.emit(.value(OmiGATT.codec, Data([20])))
        XCTAssertEqual(session.codec, 20); XCTAssertTrue(session.warning?.contains("expected 21") == true)
    }
    func testOptionalDeviceInformationAndBatteryMayBeAbsentIncludingRingSync() {
        storage(firmware: false)
        XCTAssertNil(session.battery); XCTAssertNil(session.firmware)
        XCTAssertEqual(transport.writes.last?.1, RingProtocol.info())
        info(read: 3, write: 4)
        XCTAssertEqual(transport.writes.last?.1, RingProtocol.read(start: 3, count: 1))
        transport.emit(.subscribed(OmiGATT.audioData)); XCTAssertEqual(session.state, "Capturing")
    }
    func testOldOrAmbiguousFirmwareDoesNotStartRing() {
        primary(); transport.emit(.characteristics([OmiGATT.storageControl], primary: false))
        transport.emit(.value(OmiGATT.firmware, Data("3.0.19".utf8))); transport.emit(.subscribed(OmiGATT.storageControl))
        XCTAssertFalse(transport.writes.contains { $0.1 == RingProtocol.info() })
    }
    func testFirstNotificationArrivalSurvivesNextFrameEmissionAndQuietFlush() {
        primary(); let first = clock.now
        live(id: 1); clock.advance(20); live(id: 2)
        XCTAssertEqual(persistence.live.count, 1); XCTAssertEqual(persistence.live[0].arrivalUnixMilliseconds, first)
        clock.advance(99); XCTAssertEqual(persistence.live.count, 1)
        clock.advance(1); XCTAssertEqual(persistence.live.count, 2)
        XCTAssertEqual(persistence.live[1].arrivalUnixMilliseconds, first + 20)
        clock.advance(100); XCTAssertEqual(persistence.live.count, 2)
    }
    func testFragmentedFrameUsesFirstFragmentTimeAndDisconnectFlushesFollowingSingleFrame() {
        primary(); let first = clock.now
        live(id: 1); clock.advance(20); live(id: 2, index: 1); clock.advance(20); live(id: 3)
        XCTAssertEqual(persistence.live.count, 1)
        XCTAssertEqual(persistence.live[0].arrivalUnixMilliseconds, first)
        XCTAssertEqual(persistence.live[0].packetID, 1); XCTAssertEqual(persistence.live[0].lastPacketID, 2)
        transport.emit(.disconnected("range")); clock.advance(200)
        XCTAssertEqual(persistence.live.count, 2)
        XCTAssertEqual(persistence.live[1].packetID, 3)
        XCTAssertEqual(persistence.live[1].arrivalUnixMilliseconds, first + 40)
    }
    func testDisconnectFlushesHeldSingleNotificationBeforeQuietTimer() {
        primary(); live(id: 1); transport.emit(.disconnected("range")); clock.advance(200)
        XCTAssertEqual(persistence.live.map(\.packetID), [1])
    }
    @MainActor
    func testRecordDurabilityPrecedesCursorAndAdvanceAndTimestampSteps20ms() async {
        let writes = DispatchQueue(label: "test.ring-order")
        await startQueuedRing(read: 4, write: 5, on: writes)
        begin(4, count: 1)
        persistence.operations.removeAll()
        let payload = record()
        transport.emit(.value(OmiGATT.storageControl, Data([3]) + payload.prefix(100)))
        XCTAssertTrue(persistence.ring.isEmpty)
        transport.emit(.value(OmiGATT.storageControl, Data([3]) + payload.dropFirst(100)))
        XCTAssertEqual(persistence.operations, ["append", "append"])
        XCTAssertEqual(persistence.ring.map(\.source), [.ring, .ring])
        XCTAssertEqual(persistence.ring[1].arrivalUnixMilliseconds - persistence.ring[0].arrivalUnixMilliseconds, 20)
        XCTAssertFalse(transport.writes.contains { $0.1 == RingProtocol.advance(to: 5) })
        let blocked = expectation(description: "the cursor lane is held")
        let release = DispatchSemaphore(value: 0)
        writes.async {
            blocked.fulfill()
            XCTAssertEqual(release.wait(timeout: .now() + 3), .success)
        }
        await fulfillment(of: [blocked], timeout: 3)
        let advanced = expectAdvance(5) { [self] in
            XCTAssertEqual(persistence.cursors[device], 5)
            XCTAssertEqual(persistence.operations, ["append", "append", "flush", "cursor:5"])
        }
        done(5)
        // DONE's audio flush runs on the progress lane, right before the cursor save: nothing is flushed
        // or saved while the lane is held, and the order after release is still flush, cursor, ADVANCE.
        XCTAssertEqual(persistence.operations, ["append", "append"])
        XCTAssertEqual(persistence.cursors[device], 4)
        XCTAssertFalse(transport.writes.contains { $0.1 == RingProtocol.advance(to: 5) })
        release.signal()
        await fulfillment(of: [advanced], timeout: 3)
        transport.onWrite = nil
        XCTAssertEqual(persistence.operations, ["append", "append", "flush", "cursor:5"])
        XCTAssertTrue(transport.writes.contains { $0.1 == RingProtocol.advance(to: 5) })
    }

    @MainActor
    private func startQueuedRing(read: UInt64, write: UInt64, on queue: DispatchQueue) async {
        transport = ScriptedTransport()
        session = CaptureSession(transport: transport, persistence: persistence, scheduler: clock,
                                 preferences: defaults, settings: accountSettings, ringDatabaseQueue: queue)
        session.start(); transport.emit(.power(true)); session.select(device); transport.emit(.connected(device))
        storage()
        let readStarted = expectation(description: "initial cursor committed before READ")
        let request = RingProtocol.read(start: read, count: UInt32(write - read))
        transport.onWrite = { data, _ in if data == request { readStarted.fulfill() } }
        info(read: read, write: write)
        await fulfillment(of: [readStarted], timeout: 3)
        transport.onWrite = nil
    }

    private func expectAdvance(_ cursor: UInt64, check: @escaping () -> Void) -> XCTestExpectation {
        let advanced = expectation(description: "ADVANCE after the committed cursor")
        transport.onWrite = { data, _ in
            guard data == RingProtocol.advance(to: cursor) else { return }
            check()
            advanced.fulfill()
        }
        return advanced
    }
    @MainActor
    func testLegacyReadWaitsForCursorCommitBeforeAdvance() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let disk = try DiskCapturePersistence(directory: directory, availableCapacity: { _ in 1_000_000 })
        transport = ScriptedTransport()
        session = CaptureSession(transport: transport, persistence: disk, scheduler: clock, preferences: defaults,
                                 settings: accountSettings, ringDatabaseQueue: DispatchQueue(label: "test.ring-progress"))
        session.start(); transport.emit(.power(true)); session.select(device); transport.emit(.connected(device))
        storage()
        let read = expectation(description: "READ follows the initial cursor commit")
        transport.onWrite = { data, _ in
            if data == RingProtocol.read(start: 4, count: 1) { read.fulfill() }
        }
        info(read: 4, write: 5)
        await fulfillment(of: [read], timeout: 3)
        XCTAssertEqual(try disk.cursor(for: device), 4)
        begin(4, count: 1)
        transport.emit(.value(OmiGATT.storageControl, Data([3]) + record()))

        let entered = expectation(description: "the database writer is in a transaction")
        let advanced = expectation(description: "ADVANCE follows the final cursor commit")
        let release = DispatchSemaphore(value: 0)
        disk.database.queue.asyncWrite({ _ in
            entered.fulfill()
            XCTAssertEqual(release.wait(timeout: .now() + 3), .success, "DONE waited for the held writer")
        }, completion: { _, result in
            if case .failure(let error) = result { XCTFail("Holding the writer failed: \(error)") }
        })
        transport.onWrite = { [device] data, _ in
            if data == RingProtocol.advance(to: 5) {
                XCTAssertEqual(try? disk.cursor(for: device), 5)
                advanced.fulfill()
            }
        }
        await fulfillment(of: [entered], timeout: 3)
        done(5)
        XCTAssertFalse(transport.writes.contains { $0.1 == RingProtocol.advance(to: 5) })
        release.signal()
        await fulfillment(of: [advanced], timeout: 3)
        XCTAssertEqual(try disk.cursor(for: device), 5)
    }
    private func ringFrames(in directory: URL) throws -> [CapturedFrame] {
        let urls = try FileManager.default.contentsOfDirectory(at: directory.appendingPathComponent("audio/ring"), includingPropertiesForKeys: nil)
        var frames: [CapturedFrame] = []
        for url in urls where url.pathExtension == "opuslog" {
            let reader = try CaptureFileReader(url: url)
            while let frame = try reader.next() { frames.append(frame) }
        }
        return frames.sorted { $0.arrivalUnixMilliseconds < $1.arrivalUnixMilliseconds }
    }
    /// With queued ring writes (production), a legacy read's frames are written off the main thread in
    /// arrival order, and the cursor (mid-read checkpoint at 32 records, then DONE) never leads the audio on disk.
    @MainActor
    func testQueuedRingWritesKeepOrderAndCursorNeverLeadsAudio() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let disk = try DiskCapturePersistence(directory: directory, availableCapacity: { _ in 1_000_000_000 }, queuesRingWrites: true)
        transport = ScriptedTransport()
        session = CaptureSession(transport: transport, persistence: disk, scheduler: clock, preferences: defaults,
                                 settings: accountSettings, ringDatabaseQueue: DispatchQueue(label: "test.ring-progress"))
        session.start(); transport.emit(.power(true)); session.select(device); transport.emit(.connected(device))
        storage()
        let read = expectation(description: "READ follows the initial cursor commit")
        transport.onWrite = { data, _ in if data == RingProtocol.read(start: 0, count: 40) { read.fulfill() } }
        info(read: 0, write: 40)
        await fulfillment(of: [read], timeout: 3)
        begin(0, count: 40)
        let advanced = expectation(description: "ADVANCE follows the flushed audio and the final cursor")
        transport.onWrite = { [device] data, _ in
            guard data == RingProtocol.advance(to: 40) else { return }
            XCTAssertEqual(try? disk.cursor(for: device), 40)
            XCTAssertEqual((try? self.ringFrames(in: directory))?.count, 80, "every frame is on disk before ADVANCE")
            advanced.fulfill()
        }
        for _ in 0..<40 { transport.emit(.value(OmiGATT.storageControl, Data([3]) + record())) }
        done(40)
        await fulfillment(of: [advanced], timeout: 5)
        let frames = try ringFrames(in: directory)
        XCTAssertEqual(frames.map(\.packetID), (0..<40).flatMap { [UInt16($0), UInt16($0)] })
        XCTAssertEqual(frames.map(\.opus), Array(repeating: [Data([0x98, 1]), Data([0x98, 2])], count: 40).flatMap { $0 })
    }
    /// A queued ring write that fails stops the frames queued after it, and `appendRing`/`flushRing` keep failing (so
    /// no cursor passes them) until `prepareRing` starts the next read.
    func testQueuedRingWriteFailureHoldsUntilTheNextRead() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let lock = NSLock(); var refuse = false
        let disk = try DiskCapturePersistence(directory: directory, storeFactory: { url in
            lock.lock(); let refused = refuse && url.lastPathComponent == "ring"; lock.unlock()
            if refused { throw CocoaError(.fileWriteOutOfSpace) }
            return try CaptureStore(directory: url)
        }, availableCapacity: { _ in 1_000_000_000 }, queuesRingWrites: true)
        func frame(_ time: UInt64) -> CapturedFrame {
            CapturedFrame(arrivalUnixMilliseconds: time, packetID: UInt16(time / 1000), source: .ring, opus: Data([0x98, 1]))
        }
        try disk.appendRing(frame(2000))
        try disk.flushRing()
        lock.lock(); refuse = true; lock.unlock()
        // Earlier than the stored frame: the open store refuses it, and no replacement store can be made.
        try disk.appendRing(frame(1000))
        try? disk.appendRing(frame(3000)) // Queued behind the failure, or refused at once: never written.
        XCTAssertThrowsError(try disk.flushRing())
        XCTAssertThrowsError(try disk.appendRing(frame(4000)))
        XCTAssertThrowsError(try disk.flushRing())
        let failedRead = disk.ringReadEpoch
        lock.lock(); refuse = false; lock.unlock()
        try disk.prepareRing(byteCount: 1)
        try disk.appendRing(frame(5000))
        try disk.flushRing()
        // A checkpoint of the failed read that runs only now (on the progress queue) still cannot pass its frames.
        XCTAssertThrowsError(try disk.flushRing(readEpoch: failedRead))
        XCTAssertNoThrow(try disk.flushRing(readEpoch: disk.ringReadEpoch))
        XCTAssertEqual(try ringFrames(in: directory).map(\.packetID), [2, 5])
    }
    func testFlushFailureNeverPersistsCursorOrSendsAdvance() {
        storage(); info(read: 4, write: 5); begin(4, count: 1); persistence.failFlush = true
        transport.emit(.value(OmiGATT.storageControl, Data([3]) + record())); done(5)
        XCTAssertEqual(persistence.cursors[device], 4)
        XCTAssertFalse(transport.writes.contains { $0.1 == RingProtocol.advance(to: 5) })
        XCTAssertNotNil(session.warning)
    }
    func testRingReplayAfterCursorFailurePreservesAudioEvenWhenDuplicated() {
        storage(); info(read: 4, write: 5); begin(4, count: 1)
        persistence.failCursor = true
        transport.emit(.value(OmiGATT.storageControl, Data([3]) + record())); done(5)
        XCTAssertEqual(persistence.ring.count, 2); XCTAssertEqual(persistence.cursors[device], 4)
        persistence.failCursor = false
        transport.emit(.disconnected("restart after cursor failure")); transport.emit(.connected(device))
        storage(); info(read: 4, write: 5); begin(4, count: 1)
        transport.emit(.value(OmiGATT.storageControl, Data([3]) + record())); done(5)
        XCTAssertEqual(persistence.ring.count, 4)
        XCTAssertEqual(persistence.cursors[device], 5)
    }
    func testCursorPersistenceFailureNeverSendsAdvance() {
        storage(); info(read: 4, write: 5); begin(4, count: 1); persistence.failCursor = true
        transport.emit(.value(OmiGATT.storageControl, Data([3]) + record())); done(5)
        XCTAssertEqual(persistence.cursors[device], 4)
        XCTAssertFalse(transport.writes.contains { $0.1 == RingProtocol.advance(to: 5) })
    }
    func testDroppedRingTransferRestartsInfoFromDurableCursorAndReportsLostTail() {
        storage(); info(read: 4, write: 7); begin(4, count: 3)
        transport.emit(.value(OmiGATT.storageControl, Data([3]) + record()))
        transport.emit(.value(OmiGATT.storageControl, Data([3, 1, 2, 3])))
        transport.emit(.disconnected("range")); XCTAssertEqual(persistence.cursors[device], 5)
        transport.emit(.connected(device)); storage()
        XCTAssertEqual(transport.writes.last?.1, RingProtocol.info())
        info(read: 6, write: 7)
        XCTAssertEqual(transport.writes.last?.1, RingProtocol.read(start: 6, count: 1))
        let model = PendantStatusModel(session: session, at: Date(timeIntervalSince1970: Double(clock.now) / 1000))
        XCTAssertEqual(model.activeWarning, PendantWarning(stopsRecording: false,
            text: "Some stored pendant audio could not be recovered. Recap will sync any audio still on the pendant."))

        begin(6, count: 1)
        transport.emit(.value(OmiGATT.storageControl, Data([3]) + record()))
        done(7)
        info(read: 7, write: 7)
        // Caught up seconds after the loss: the owner still has to see that audio was lost.
        XCTAssertNotNil(PendantStatusModel(session: session, at: Date(timeIntervalSince1970: Double(clock.now) / 1000)).activeWarning)
        XCTAssertEqual(session.storageStatus, "Up to date")

        clock.advance(3_600_000); session.syncNow(); info(read: 7, write: 7)
        XCTAssertNil(session.warning)
        XCTAssertEqual(persistence.events.filter {
            $0.kind == "capture_gap" && $0.detail.contains("Irrecoverable ring records 5..<6")
        }.count, 1)
    }
    func testFreedRecordsFoundOnAnEmptyRingKeepTheWarningForTheHold() {
        storage(); info(read: 10, write: 10)
        session.syncNow(); info(read: 610, write: 610)
        XCTAssertEqual(session.storageStatus, "Up to date")
        XCTAssertTrue(session.warning?.hasPrefix("Irrecoverable ring records") == true)
        XCTAssertNotNil(PendantStatusModel(session: session, at: Date(timeIntervalSince1970: Double(clock.now) / 1000)).activeWarning)

        clock.advance(5_000); session.syncNow(); info(read: 610, write: 610)
        XCTAssertTrue(session.warning?.hasPrefix("Irrecoverable ring records") == true)

        clock.advance(3_600_000); session.syncNow(); info(read: 610, write: 610)
        XCTAssertNil(session.warning)
        XCTAssertEqual(persistence.events.filter { $0.kind == "capture_gap" }.count, 1)
    }
    /// The counters can suggest another reader without identifying one.
    func testFreedRangeBeyondTwoReadsIsNamedAsAnotherDevice() {
        storage(); info(read: 10, write: 10)
        session.syncNow(); info(read: 10 + CaptureSession.otherReaderRecords + 1, write: 10 + CaptureSession.otherReaderRecords + 1)
        let gap = persistence.events.first { $0.kind == "capture_gap" }
        XCTAssertTrue(gap?.detail.hasPrefix("Irrecoverable ring records 10..<267") == true)
        XCTAssertTrue(gap.map { CaptureSession.suggestsOtherReader($0.detail) } == true)
        let model = PendantStatusModel(session: session, at: Date(timeIntervalSince1970: Double(clock.now) / 1000))
        XCTAssertEqual(model.activeWarning?.stopsRecording, false)
        XCTAssertTrue(model.activeWarning?.text.contains("may have read") == true)
    }
    func testResetDropCounterCannotIdentifyAnotherReader() {
        storage(); info(read: 10, write: 10, dropped: 30)
        session.syncNow(); info(read: 610, write: 610, dropped: 20)
        let gap = persistence.events.first { $0.kind == "capture_gap" }
        XCTAssertNotNil(gap)
        XCTAssertFalse(gap?.detail.hasSuffix(CaptureSession.otherReaderMarker) == true)
    }
    func testFreedRangeWithinTwoReadsStaysThisPhonesOwnLoss() {
        storage(); info(read: 10, write: 10)
        session.syncNow(); info(read: 10 + CaptureSession.otherReaderRecords, write: 10 + CaptureSession.otherReaderRecords)
        let gap = persistence.events.first { $0.kind == "capture_gap" }
        XCTAssertEqual(gap?.detail, "Irrecoverable ring records 10..<266; stock firmware already freed them")
        let model = PendantStatusModel(session: session, at: Date(timeIntervalSince1970: Double(clock.now) / 1000))
        XCTAssertEqual(model.activeWarning?.text,
                       "Some stored pendant audio could not be recovered. Recap will sync any audio still on the pendant.")
    }
    func testSettledFreedRecordsWarningClearsAsSoonAsBacklogEmptiesWithoutNewLoss() {
        storage(); info(read: 10, write: 10)
        session.syncNow(); info(read: 610, write: 610)
        clock.advance(3_600_000)

        // No new loss: the cursor matches the pendant's read position, so the hold is not restarted.
        session.syncNow(); info(read: 610, write: 611)
        XCTAssertTrue(session.warning?.hasPrefix("Irrecoverable ring records") == true)
        begin(610, count: 1)
        transport.emit(.value(OmiGATT.storageControl, Data([3]) + record()))
        done(611)
        info(read: 611, write: 611)
        XCTAssertNil(session.warning)
        XCTAssertEqual(persistence.events.filter { $0.kind == "capture_gap" }.count, 1)
    }
    func testOrdinaryRingResumeStartsAtFirstNotDurablyStoredRecord() {
        storage(); info(read: 10, write: 13); begin(10, count: 3)
        transport.emit(.value(OmiGATT.storageControl, Data([3]) + record()))
        transport.emit(.disconnected("range")); XCTAssertEqual(persistence.cursors[device], 11)
        transport.emit(.connected(device)); storage(); info(read: 11, write: 13)
        XCTAssertEqual(transport.writes.last?.1, RingProtocol.read(start: 11, count: 2))
        begin(11, count: 2)
        transport.emit(.value(OmiGATT.storageControl, Data([3]) + record() + record())); done(13)
        XCTAssertTrue(transport.writes.contains { $0.1 == RingProtocol.advance(to: 13) })
        XCTAssertFalse(persistence.events.contains { $0.detail.contains("Irrecoverable ring") })
    }
    func testACK9WaitsAtLeastSixSecondsAndDisconnectInvalidatesRetry() {
        storage(); transport.emit(.value(OmiGATT.storageControl, Data([1, 9])))
        let count = transport.writes.count
        clock.advance(5999); session.syncNow(); XCTAssertEqual(transport.writes.count, count)
        clock.advance(1); XCTAssertEqual(transport.writes.count, count + 1)
        XCTAssertEqual(transport.writes.last?.1, RingProtocol.info())
        transport.emit(.value(OmiGATT.storageControl, Data([1, 9])))
        transport.emit(.disconnected("range")); let afterDrop = transport.writes.count
        clock.advance(6000); XCTAssertEqual(transport.writes.count, afterDrop)
    }
    func testPartialAndInvalidDoneNeverAdvance() {
        storage(); info(read: 4, write: 5); begin(4, count: 1)
        transport.emit(.value(OmiGATT.storageControl, Data([3, 1, 2, 3])))
        done(5); XCTAssertFalse(transport.writes.contains { $0.1 == RingProtocol.advance(to: 5) })
        session.syncNow(); info(read: 4, write: 5); begin(4, count: 1)
        transport.emit(.value(OmiGATT.storageControl, Data([3]) + record())); done(6)
        XCTAssertFalse(transport.writes.contains { $0.1.first == 0x12 })
    }
    func testDoneWithPartialRecordTailAndErrorStatusDoNotAdvance() {
        storage(); info(read: 4, write: 5); begin(4, count: 1)
        transport.emit(.value(OmiGATT.storageControl, Data([3]) + record() + Data([1, 2, 3])))
        done(5)
        XCTAssertFalse(transport.writes.contains { $0.1.first == 0x12 })
        session.syncNow(); info(read: 5, write: 6); begin(5, count: 1)
        transport.emit(.value(OmiGATT.storageControl, Data([3]) + record())); done(6, status: 6)
        XCTAssertFalse(transport.writes.contains { $0.1.first == 0x12 })
    }
    func testTapBookmarksAndConnectionEventsIncludeAppState() {
        var tap = Data(); tap.appendInteger(Int32(1)); tap.appendInteger(Int32(0))
        let pressedAt = clock.now
        transport.emit(.value(OmiGATT.button, tap)); clock.advance(300)
        XCTAssertEqual(persistence.bookmarks, [pressedAt])
        transport.emit(.disconnected("range")); transport.emit(.failed("unavailable"))
        XCTAssertTrue(persistence.events.contains { $0.kind == "connected" })
        XCTAssertTrue(persistence.events.contains { $0.kind == "disconnected" })
        XCTAssertTrue(persistence.events.contains { $0.kind == "connect_failed" })
        XCTAssertTrue(persistence.events.allSatisfy { $0.appState == "background" })
    }
    func testExactlyOneParkedConnectAndRestorationIdentifierPersists() {
        let firstID = transport.identifiers[0]
        transport.emit(.disconnected("range")); transport.emit(.power(true)); transport.emit(.power(true))
        XCTAssertEqual(transport.commands.filter { $0 == "connect" }.count, 2)
        transport.emit(.restored(device, connected: false, connecting: true)); transport.emit(.power(true))
        XCTAssertEqual(transport.commands.filter { $0 == "connect" }.count, 2)
        let secondTransport = ScriptedTransport()
        let second = CaptureSession(transport: secondTransport, persistence: persistence, scheduler: clock, preferences: defaults)
        second.start(); secondTransport.emit(.restored(device, connected: true)); secondTransport.emit(.power(true))
        XCTAssertEqual(secondTransport.identifiers, [firstID])
        XCTAssertEqual(secondTransport.commands.filter { $0 == "connect" }.count, 0)
        XCTAssertEqual(secondTransport.commands.filter { $0 == "primary" }.count, 1)
    }
    func testRestoredDisconnectedPeripheralParksOnceWhenPoweredOn() {
        let restoredTransport = ScriptedTransport()
        let restored = CaptureSession(transport: restoredTransport, persistence: persistence, scheduler: clock, preferences: defaults)
        restored.start(); restoredTransport.emit(.restored(device, connected: false, connecting: false))
        XCTAssertFalse(restored.connectOutstanding)
        restoredTransport.emit(.power(true)); restoredTransport.emit(.power(true))
        XCTAssertEqual(restoredTransport.commands.filter { $0 == "connect" }.count, 1)
    }
    func testRestoredConnectionAcceptsQueuedAudioButDefersDiscoveryUntilPoweredOn() {
        let restoredTransport = ScriptedTransport()
        let restored = CaptureSession(transport: restoredTransport, persistence: persistence,
                                      scheduler: clock, preferences: defaults)
        restored.start()
        restoredTransport.emit(.restored(device, connected: true))
        XCTAssertTrue(restored.connected)
        XCTAssertFalse(restoredTransport.commands.contains("primary"))
        let arrival = clock.now
        var packet = Data(); packet.appendInteger(UInt16(500)); packet.append(contentsOf: [0, 0x98, 1])
        restoredTransport.emit(.value(OmiGATT.audioData, packet))
        clock.advance(100)
        XCTAssertEqual(persistence.live.last?.arrivalUnixMilliseconds, arrival)
        restoredTransport.emit(.power(true)); restoredTransport.emit(.power(true))
        XCTAssertEqual(restoredTransport.commands.filter { $0 == "primary" }.count, 1)
        XCTAssertFalse(restoredTransport.commands.contains("connect"))
    }
    func testMalformedSideChannelDoesNotAbortRingTransfer() {
        storage(); info(read: 4, write: 5); begin(4, count: 1)
        transport.emit(.value(OmiGATT.battery, Data([255])))
        transport.emit(.value(OmiGATT.button, Data([1])))
        transport.emit(.value(OmiGATT.audioData, Data([1])))
        transport.emit(.value(OmiGATT.storageControl, Data([3]) + record())); done(5)
        XCTAssertTrue(transport.writes.contains { $0.1 == RingProtocol.advance(to: 5) })
        XCTAssertFalse(transport.writes.contains { $0.1 == RingProtocol.stop() })
    }
    func testForgetStopsReconnectButRetainsDurablePerPendantProgress() {
        persistence.cursors[device] = 99; session.forget(); transport.emit(.disconnected("forgotten")); transport.emit(.power(true))
        XCTAssertFalse(defaults.bool(forKey: "capture.intent")); XCTAssertNil(defaults.string(forKey: "capture.device"))
        XCTAssertEqual(persistence.cursors[device], 99)
        XCTAssertEqual(transport.commands.filter { $0 == "connect" }.count, 1)
    }

    func testPrimaryPhaseErrorDisconnectsSoPendantFallsBackToRing() {
        transport.emit(.error("discovery failed"))
        XCTAssertEqual(transport.commands.last, "disconnect")
        transport.emit(.disconnected("primary failure", requested: true))
        XCTAssertEqual(transport.commands.filter { $0 == "connect" }.count, 2)
        transport.emit(.connected(device))
        transport.emit(.characteristics([OmiGATT.codec], primary: true))
        XCTAssertEqual(transport.commands.last, "disconnect")
    }
    func testPrimaryFailuresStopAfterThreeUnsubscribedConnections() {
        for _ in 0..<3 {
            transport.emit(.error("CCCD rejected")); transport.emit(.disconnected("failed setup", requested: true))
            if transport.commands.last == "connect" { transport.emit(.connected(device)) }
        }
        XCTAssertEqual(transport.commands.filter { $0 == "connect" }.count, 3)
        XCTAssertFalse(session.connectOutstanding)
    }
    func testLiveStoreFailureDisconnectsInsteadOfStreamingIntoTheVoid() {
        primary(); live(id: 1); persistence.failLive = true; live(id: 2)
        XCTAssertEqual(transport.commands.last, "disconnect")
        let connects = transport.commands.filter { $0 == "connect" }.count
        transport.emit(.disconnected("storage full"))
        XCTAssertEqual(transport.commands.filter { $0 == "connect" }.count, connects)
        persistence.failLive = false; transport.emit(.power(false)); transport.emit(.power(true))
        XCTAssertEqual(transport.commands.filter { $0 == "connect" }.count, connects + 1)
    }
    func testRingPreflightFailureSendsNoDestructiveRead() {
        storage(); persistence.failPrepare = true; info(read: 4, write: 10)
        XCTAssertFalse(transport.writes.contains { $0.1.first == 0x11 })
    }
    func testRingStorageFailureNeverIssuesAnotherDestructiveRead() {
        storage(); info(read: 4, write: 10); begin(4, count: 6)
        persistence.failRingAppend = true
        transport.emit(.value(OmiGATT.storageControl, Data([3]) + record()))
        transport.emit(.disconnected("range")); transport.emit(.connected(device)); storage()
        let reads = transport.writes.filter { $0.1.first == 0x11 }.count
        info(read: 5, write: 10)
        XCTAssertEqual(transport.writes.filter { $0.1.first == 0x11 }.count, reads)
    }
    func testRingSequenceResetReadsFromPendantReadPointer() {
        persistence.cursors[device] = 50; storage(); info(read: 0, write: 60)
        XCTAssertEqual(transport.writes.last?.1, RingProtocol.read(start: 0, count: 60))
        transport.emit(.disconnected("range")); transport.emit(.connected(device)); storage()
        persistence.cursors[device] = 50; info(read: 0, write: 20)
        XCTAssertEqual(transport.writes.last?.1, RingProtocol.read(start: 0, count: 20))
        XCTAssertTrue(persistence.events.contains { $0.detail.contains("reset") })
    }
    /// Audit P45-1: asking for the right READ is not enough. A cursor past the pendant's write pointer belongs to a ring
    /// the pendant has since cleared, so every record the pendant then sends is new and must be kept, not skipped as
    /// "already saved", before the cursor advance lets the pendant free it.
    func testRingSequenceResetKeepsEveryFreshRecordBeforeTheCursorAdvances() {
        persistence.cursors[device] = 50; storage(); info(read: 0, write: 3)
        XCTAssertEqual(transport.writes.last?.1, RingProtocol.read(start: 0, count: 3))
        begin(0, count: 3)
        transport.emit(.value(OmiGATT.storageControl, Data([3]) + record(marker: 1) + record(marker: 2) + record(marker: 3)))
        XCTAssertEqual(persistence.ring.map(\.opus), ([1, 1, 2, 2, 3, 3] as [UInt8]).map { Data([0x98, $0]) }, "no fresh record is skipped as already saved")
        XCTAssertEqual(persistence.cursors[device], 0, "the stale cursor is replaced by the pendant's read pointer, never ahead of what is saved")
        done(3)
        XCTAssertEqual(persistence.ring.count, 6)
        XCTAssertEqual(persistence.cursors[device], 3, "the cursor follows the pendant's new numbering only after the records are saved")
        XCTAssertFalse(persistence.events.contains { $0.kind == "ring_replay_skipped" })
    }
    /// A lower drop count is ambiguous: metadata may have restarted or the ring may have been cleared. A cursor
    /// inside the new range cannot prove that any of these fresh records are already durable.
    func testFallingDropCountKeepsAmbiguousFreshPrefixBeforeAdvance() {
        persistence.cursors[device] = 2; persistence.dropped[device] = 5
        transport.onWrite = { [unowned self] data, characteristic in
            if characteristic == OmiGATT.storageControl, data == RingProtocol.read(start: 0, count: 3) {
                XCTAssertEqual(self.persistence.cursors[self.device], 0, "replace the ambiguous cursor before READ")
                XCTAssertEqual(self.persistence.dropped[self.device], 0, "commit the replacement drop count with the cursor")
            }
            guard characteristic == OmiGATT.storageControl, data == RingProtocol.advance(to: 3) else { return }
            XCTAssertEqual(self.persistence.ring.map(\.opus), ([1, 1, 2, 2, 3, 3] as [UInt8]).map { Data([0x98, $0]) },
                           "all fresh records must be saved before the pendant frees them")
        }
        storage(); info(read: 0, write: 3, dropped: 0)
        XCTAssertEqual(transport.writes.last?.1, RingProtocol.read(start: 0, count: 3))
        begin(0, count: 3)
        transport.emit(.value(OmiGATT.storageControl, Data([3]) + record(marker: 1) + record(marker: 2) + record(marker: 3)))
        done(3)
        XCTAssertEqual(persistence.ring.map(\.opus), ([1, 1, 2, 2, 3, 3] as [UInt8]).map { Data([0x98, $0]) })
        XCTAssertTrue(transport.writes.contains { $0.1 == RingProtocol.advance(to: 3) })
    }

    func testFailedCursorWriteLeavesThePreviousDropCountOnDisk() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let disk = try DiskCapturePersistence(directory: directory)
        try disk.saveCursor(2, for: device)
        try disk.saveDroppedCount(5, for: device)
        try disk.database.queue.write { db in
            try db.execute(sql: """
                CREATE TRIGGER reject_cursor BEFORE UPDATE ON capture_progress
                BEGIN SELECT RAISE(ABORT, 'cursor write failed'); END
                """)
        }
        session = CaptureSession(transport: transport, persistence: disk, scheduler: clock,
                                 preferences: defaults, settings: accountSettings)
        session.start(); transport.emit(.power(true)); transport.emit(.connected(device))
        storage(); info(read: 0, write: 3, dropped: 0)
        XCTAssertFalse(transport.writes.contains { $0.1 == RingProtocol.read(start: 0, count: 3) })
        XCTAssertEqual(try disk.cursor(for: device), 2)
        XCTAssertEqual(try disk.droppedCount(for: device), 5, "a failed checkpoint cannot hide the rollback from the next INFO")
    }

    /// The genuine replay control for the test above: a cursor inside the unread range means the phone already holds
    /// those records (the link dropped after saving, before the pendant freed them), so only the rest is saved.
    func testRingCursorInsideUnreadRangeSkipsOnlyWhatIsAlreadySaved() {
        persistence.cursors[device] = 1; persistence.dropped[device] = 5
        persistence.ring = (0..<2).map { _ in
            CapturedFrame(arrivalUnixMilliseconds: clock.now, packetID: 0, source: .ring, opus: Data([0x98, 1]))
        }
        storage(); info(read: 0, write: 3, dropped: 5)
        begin(0, count: 3)
        transport.emit(.value(OmiGATT.storageControl, Data([3]) + record(marker: 1) + record(marker: 2) + record(marker: 3)))
        done(3)
        XCTAssertEqual(persistence.ring.map(\.opus), ([1, 1, 2, 2, 3, 3] as [UInt8]).map { Data([0x98, $0]) }, "the one record already held is not stored twice")
        XCTAssertEqual(persistence.cursors[device], 3)
        XCTAssertTrue(persistence.events.contains { $0.kind == "ring_replay_skipped" })
    }
    func testCompleteFrameBeforeMissingNotificationIsKept() {
        primary(); let arrival = clock.now; live(id: 1); clock.advance(20); live(id: 3)
        XCTAssertEqual(persistence.live.count, 1)
        XCTAssertEqual(persistence.live.first?.packetID, 1)
        XCTAssertEqual(persistence.live.first?.arrivalUnixMilliseconds, arrival)
    }
    func testDropLogsTheReconnectRequestAndWhyTheNextRequestWasSkipped() {
        let before = persistence.events.count
        let connects = transport.commands.filter { $0 == "connect" }.count
        transport.emit(.disconnected("range"))
        transport.emit(.power(true))

        let decisions = persistence.events.dropFirst(before).filter { $0.kind.hasPrefix("connect_") }
        XCTAssertEqual(decisions.map(\.kind), ["connect_request", "connect_skipped"])
        XCTAssertEqual(decisions.last?.detail, "request_already_pending")
        XCTAssertEqual(transport.commands.filter { $0 == "connect" }.count, connects + 1)
    }
    func testFailedConnectReparksOnceAndCapsRepeatedFailures() {
        screen = "active"
        transport.emit(.disconnected("range"))
        transport.emit(.failed("Connection failed"))
        XCTAssertEqual(transport.commands.filter { $0 == "connect" }.count, 3)
        for _ in 0..<5 { transport.emit(.failed("Connection failed")) }
        XCTAssertEqual(transport.commands.filter { $0 == "connect" }.count, 6)
        XCTAssertFalse(session.connectOutstanding)
        XCTAssertNotNil(session.warning)
    }
    /// Catches automatic recovery ending in the background: past the failure caps nothing called resume(), so capture
    /// never asked the radio again. It now retries after a backoff that doubles to ten minutes and resets on live audio.
    func testFailureCapsBackOffAndKeepRetryingWithoutResume() {
        screen = "active"
        transport.emit(.disconnected("range"))
        for _ in 0..<5 { transport.emit(.failed("Connection failed")) }
        XCTAssertFalse(session.connectOutstanding)
        let connects = { self.transport.commands.filter { $0 == "connect" }.count }
        let capped = connects()
        clock.advance(29_000); XCTAssertEqual(connects(), capped)
        clock.advance(1_000); XCTAssertEqual(connects(), capped + 1, "retries after 30 seconds")
        for _ in 0..<5 { transport.emit(.failed("Connection failed")) }
        clock.advance(59_000); XCTAssertEqual(connects(), capped + 5)
        clock.advance(1_000); XCTAssertEqual(connects(), capped + 6, "the second wait doubles")
        transport.emit(.connected(device)); primary(); transport.emit(.subscribed(OmiGATT.audioData))
        transport.emit(.disconnected("range"))
        for _ in 0..<5 { transport.emit(.failed("Connection failed")) }
        let afterAudio = connects()
        clock.advance(30_000); XCTAssertEqual(connects(), afterAudio + 1, "live audio starts the backoff over")
    }
    /// Data loss: off screen iOS suspends Recap, so the recovery timer never runs and, with no pending connection,
    /// nothing wakes the app. The pendant then records into its ring until the owner opens Recap and a full ring
    /// overwrites its oldest audio. Off screen, link failures past the caps keep one connection request parked.
    func testOffScreenConnectFailuresPastTheCapKeepAConnectionParked() {
        transport.emit(.disconnected("range"))
        for _ in 0..<5 { transport.emit(.failed("Connection failed")) }
        XCTAssertEqual(transport.commands.last, "connect")
        XCTAssertTrue(session.connectOutstanding, "connect failures past the cap still leave a request parked")
    }
    /// Caps that tripped on screen leave no parked request; leaving the screen parks one (Bugbot, #516).
    func testCapsTrippedOnScreenParkAConnectionWhenRecapLeavesTheScreen() {
        screen = "active"
        transport.emit(.disconnected("range"))
        for _ in 0..<5 { transport.emit(.failed("Connection failed")) }
        XCTAssertFalse(session.connectOutstanding)
        screen = "background"
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        XCTAssertTrue(session.connectOutstanding)
        XCTAssertEqual(transport.commands.last, "connect")
    }
    func testOffScreenPreAudioDropsPastTheCapKeepAConnectionParked() {
        for _ in 0..<12 {
            transport.emit(.disconnected("range"))
            XCTAssertEqual(transport.commands.last, "connect")
            XCTAssertTrue(session.connectOutstanding, "pre-audio drops past the cap still leave a request parked")
            transport.emit(.connected(device))
        }
    }
    func testLostRingReplyTimesOutAndRetries() {
        storage(); clock.advance(15_000)
        XCTAssertEqual(transport.writes.last?.1, RingProtocol.stop())
        clock.advance(30_000)
        XCTAssertEqual(transport.writes.last?.1, RingProtocol.info())
        XCTAssertEqual(transport.writes.filter { $0.1 == RingProtocol.info() }.count, 2)
    }
    func testRingErrorDoneRetriesAndDisconnectInvalidatesOldRetry() {
        storage(); info(read: 4, write: 5); begin(4, count: 1)
        transport.emit(.value(OmiGATT.storageControl, Data([3]) + record())); done(5, status: 6)
        clock.advance(30_000)
        XCTAssertEqual(transport.writes.last?.1, RingProtocol.info())
        let infos = transport.writes.filter { $0.1 == RingProtocol.info() }.count
        transport.emit(.disconnected("range")); transport.emit(.connected(device)); storage(); info(read: 5, write: 5)
        clock.advance(30_000)
        XCTAssertEqual(transport.writes.filter { $0.1 == RingProtocol.info() }.count, infos + 1)
    }
    func testConnectedStreamingPendantClearsOldRingFailureAfterRetrySucceeds() {
        storage(); transport.emit(.subscribed(OmiGATT.audioData))
        info(read: 4, write: 5); begin(4, count: 1)
        transport.emit(.value(OmiGATT.storageControl, Data([3]) + record())); done(5, status: 6)
        XCTAssertEqual(session.state, "Capturing")
        // A single failed sync retries on its own: a status, never a warning.
        XCTAssertNil(session.warning)
        XCTAssertTrue(session.storageStatus.hasPrefix("Sync retrying at"), session.storageStatus)
        XCTAssertTrue(session.lastSyncError?.contains("done status 6") == true)

        clock.advance(30_000)
        info(read: 5, write: 5)

        XCTAssertEqual(session.storageStatus, "Up to date")
        XCTAssertNil(session.warning)
        XCTAssertNil(PendantStatusModel(session: session,
                                        at: Date(timeIntervalSince1970: Double(clock.now) / 1000)).warningText)
    }
    func testRingFailureWarnsOnlyAfterThirtyMinutesOfFailedRetriesAndSuccessClearsIt() {
        storage(); transport.emit(.subscribed(OmiGATT.audioData))
        info(read: 4, write: 5); begin(4, count: 1); done(5, status: 6)
        XCTAssertNil(session.warning)
        // Every retry fails the same way for just under 30 minutes: still no warning.
        for _ in 0..<14 { clock.advance(120_000); info(read: 4, write: 5); begin(4, count: 1); done(5, status: 6) }
        XCTAssertNil(session.warning)
        clock.advance(120_000); info(read: 4, write: 5); begin(4, count: 1); done(5, status: 6)
        XCTAssertTrue(session.warning?.hasPrefix("Offline audio sync failed for over 30 minutes") == true)
        XCTAssertEqual(PendantStatusModel(session: session, at: Date(timeIntervalSince1970: Double(clock.now) / 1000)).title, "Needs Attention")
        // The retry that succeeds delivers record 4. (A pendant read pointer that moved past it with
        // nothing saved is real loss and rightly warns "Irrecoverable ring records".)
        clock.advance(120_000); info(read: 4, write: 5); begin(4, count: 1)
        transport.emit(.value(OmiGATT.storageControl, Data([3]) + record())); done(5)
        info(read: 5, write: 5)
        XCTAssertNil(session.warning); XCTAssertNil(session.lastSyncError)
        XCTAssertEqual(session.storageStatus, "Up to date")
    }
    func testDoneStorageBusyKeepsSavedRecordsAndRetriesQuietly() {
        storage(); info(read: 4, write: 6); begin(4, count: 2)
        transport.emit(.value(OmiGATT.storageControl, Data([3]) + record())); done(5, status: 9)
        XCTAssertNil(session.warning); XCTAssertNil(session.lastSyncError)
        XCTAssertFalse(persistence.events.contains { $0.kind == "capture_error" })
        XCTAssertEqual(persistence.cursors[device], 5)
        XCTAssertFalse(transport.writes.contains { $0.1 == RingProtocol.advance(to: 5) })
        let infos = transport.writes.filter { $0.1 == RingProtocol.info() }.count
        clock.advance(6_000)
        XCTAssertEqual(transport.writes.filter { $0.1 == RingProtocol.info() }.count, infos + 1)
    }
    func testRepeatedStorageBusyBecomesAnOrdinaryFailure() {
        storage()
        for _ in 0..<5 { transport.emit(.value(OmiGATT.storageControl, Data([1, 9]))); clock.advance(6_000) }
        XCTAssertNil(session.lastSyncError)
        transport.emit(.value(OmiGATT.storageControl, Data([1, 9])))
        XCTAssertTrue(session.lastSyncError?.contains("still not ready") == true)
        XCTAssertTrue(session.storageStatus.hasPrefix("Sync retrying at"), session.storageStatus)
    }
    /// After a link drops mid-read, a 3.0.21 pendant can reply "busy" to INFO until restarted. After five
    /// minutes Recap asks the owner to restart it. Retries continue and a successful INFO reply clears the notice.
    func testStorageBusyForFiveMinutesAsksForAPendantRestartAndAnInfoClearsIt() {
        storage()
        for _ in 0..<20 { transport.emit(.value(OmiGATT.storageControl, Data([1, 9]))); clock.advance(6_000) }
        XCTAssertNil(session.warning)
        XCTAssertNotEqual(session.storageStatus, CaptureSession.storageStuck)
        // Reconnecting does not reset the clock: the stall is on the pendant.
        transport.emit(.disconnected("range")); transport.emit(.connected(device)); storage()
        for _ in 0..<40 { transport.emit(.value(OmiGATT.storageControl, Data([1, 9]))); clock.advance(6_000) }
        XCTAssertEqual(session.warning, CaptureSession.storageStuckWarning)
        XCTAssertEqual(session.storageStatus, CaptureSession.storageStuck)
        XCTAssertTrue(persistence.events.contains { $0.kind == "storage_stuck" })
        // Whichever retry is due asks INFO again, and the restart status stays up while it waits for the reply.
        let initialQueries = transport.writes.filter { $0.1 == RingProtocol.info() }.count
        // Worst case: an outstanding INFO times out (15 s), then the retry waits the longest backoff (120 s).
        let retryDeadline = clock.now + 140_000
        while transport.writes.filter({ $0.1 == RingProtocol.info() }).count == initialQueries,
              let next = clock.tasks.map(\.0).min(), next <= retryDeadline { clock.advance(next - clock.now) }
        XCTAssertEqual(transport.writes.filter { $0.1 == RingProtocol.info() }.count, initialQueries + 1)
        XCTAssertEqual(session.storageStatus, CaptureSession.storageStuck)
        let caughtUp = session.firmwareEmptyRevision
        info(read: 5, write: 5)
        XCTAssertNil(session.warning)
        XCTAssertEqual(session.firmwareEmptyRevision, caughtUp + 1)
    }
    func testReadOutOfRangeAckRechecksInfoWithoutWaitingForTimeout() {
        storage(); info(read: 4, write: 10)
        XCTAssertEqual(transport.writes.last?.1, RingProtocol.read(start: 4, count: 6))
        transport.emit(.value(OmiGATT.storageControl, Data([1, 10])))
        XCTAssertNil(session.lastSyncError)
        clock.advance(1_000)
        XCTAssertEqual(transport.writes.last?.1, RingProtocol.info())
        info(read: 6, write: 10)
        XCTAssertEqual(transport.writes.last?.1, RingProtocol.read(start: 6, count: 4))
        XCTAssertFalse(transport.writes.contains { $0.1 == RingProtocol.stop() })
    }
    func testRefusedReadFailsAtOnceInsteadOfTimingOut() {
        storage(); info(read: 4, write: 10)
        transport.emit(.value(OmiGATT.storageControl, Data([1, 6])))
        XCTAssertTrue(session.lastSyncError?.contains("status 6") == true)
        XCTAssertTrue(session.storageStatus.hasPrefix("Sync retrying at"), session.storageStatus)
    }
    func testAdvanceAckBehindTheNextInfoIsNotTakenAsItsReply() {
        storage(); info(read: 4, write: 5); begin(4, count: 1)
        transport.emit(.value(OmiGATT.storageControl, Data([3]) + record())); done(5)
        XCTAssertEqual(transport.writes.last?.1, RingProtocol.info())
        transport.emit(.value(OmiGATT.storageControl, Data([1, 10])))
        XCTAssertNil(session.lastSyncError)
        info(read: 5, write: 5)
        XCTAssertEqual(session.storageStatus, "Up to date")
    }
    func testRingFramesSharingAnEpochSecondGetMonotonic20msSteps() {
        storage(); info(read: 4, write: 6); begin(4, count: 2)
        let t = clock.now / 1000 * 1000
        transport.emit(.value(OmiGATT.storageControl, Data([3]) + record() + record()))
        XCTAssertEqual(persistence.ring.map(\.arrivalUnixMilliseconds), [t, t + 20, t + 40, t + 60])
    }
    func testUnexpectedDataWhileIdleSendsStopOnlyOnce() {
        storage(); info(read: 4, write: 4)
        for _ in 0..<3 { transport.emit(.value(OmiGATT.storageControl, Data([3]) + record())) }
        XCTAssertEqual(transport.writes.filter { $0.1 == RingProtocol.stop() }.count, 1)
    }
    func testForgetDuringSyncFlushesCursorAndSendsStopBeforeDisconnect() {
        storage(); info(read: 4, write: 6); begin(4, count: 2)
        transport.emit(.value(OmiGATT.storageControl, Data([3]) + record()))
        let before = transport.commands.count; session.forget()
        let commands = Array(transport.commands.dropFirst(before))
        XCTAssertEqual(commands.first, "write:\(OmiGATT.storageControl)")
        XCTAssertEqual(transport.writes.last?.1, RingProtocol.stop())
        XCTAssertEqual(persistence.cursors[device], 5)
    }
    func testRingOverflowIsLoggedAndNotRepeatedAcrossReconnect() {
        storage(); info(read: 4, write: 4)
        transport.emit(.disconnected("range")); transport.emit(.connected(device)); storage()
        info(read: 10, write: 10, dropped: 6)
        transport.emit(.disconnected("range")); transport.emit(.connected(device)); storage()
        info(read: 10, write: 10, dropped: 6)
        let overflow = persistence.events.filter { $0.kind == "capture_gap" && $0.detail.contains("overflow") }
        XCTAssertEqual(overflow.count, 1); XCTAssertTrue(overflow.first?.detail.contains("6 records") == true)
    }
    func testLegacyCursorGapKeepsSimultaneousOverflowWarning() {
        storage(); info(read: 10, write: 10)
        session.syncNow(); info(read: 610, write: 610, dropped: 600)

        XCTAssertEqual(session.warning, "Ring overflow: 600 records overwritten (about 60 s of audio)")
        XCTAssertEqual(session.storageStatus, "Up to date")
        let gaps = persistence.events.filter { $0.kind == "capture_gap" }
        XCTAssertEqual(gaps.count, 2)
        // The pendant overwrote those records itself, so no other device is blamed.
        XCTAssertTrue(gaps.contains { $0.detail == "Irrecoverable ring records 10..<610; stock firmware already freed them" })

        clock.advance(3_600_000); session.syncNow(); info(read: 610, write: 610, dropped: 600)
        XCTAssertNil(session.warning)
    }
    func testOverflowAndUnexplainedReadsBothSurviveReconnectWithoutRepeatingLoss() throws {
        storage(); info(read: 10, write: 10, dropped: 0)
        session.syncNow(); info(read: 1210, write: 1210, dropped: 600)
        let warning = try XCTUnwrap(session.warning)
        XCTAssertTrue(warning.hasPrefix("Ring overflow"))
        XCTAssertTrue(warning.hasSuffix(CaptureSession.otherReaderMarker))
        let model = PendantStatusModel(session: session, at: Date(timeIntervalSince1970: Double(clock.now) / 1000))
        let notice = try XCTUnwrap(model.activeWarning)
        XCTAssertFalse(notice.stopsRecording)
        XCTAssertTrue(notice.text.contains("overwritten"))
        XCTAssertTrue(notice.text.contains("may also have read"))
        func gaps() -> [String] { persistence.events.filter { $0.kind == "capture_gap" }.map(\.detail) }
        let first = gaps()
        XCTAssertEqual(first.count, 2)
        XCTAssertTrue(first.first?.hasPrefix("Ring overflow") == true)
        XCTAssertTrue(first.last?.hasSuffix(CaptureSession.otherReaderMarker) == true)
        transport.emit(.disconnected("range")); clock.advance(1_000)
        transport.emit(.connected(device)); storage()
        info(read: 1210, write: 1210, dropped: 600)
        XCTAssertEqual(session.warning, warning)
        // The reconnect records its own live gap. The two stored-audio losses stay single.
        XCTAssertEqual(gaps(), first + ["Disconnected for 1.0 seconds"])
        XCTAssertEqual(try persistence.cursor(for: device), 1210)
        clock.advance(3_600_000); session.syncNow(); info(read: 1210, write: 1210, dropped: 600)
        XCTAssertNil(session.warning)
    }
    func testPendantDropsFromBeforeThisInstallAreAdoptedNotReported() {
        // A reinstall or re-pair has no saved count; the pendant's lifetime counter is already nonzero.
        storage(); info(read: 10, write: 10, dropped: 5_000)
        XCTAssertFalse(persistence.events.contains { $0.kind == "capture_gap" })
        XCTAssertNil(session.warning)
        XCTAssertTrue(persistence.events.contains { $0.kind == "ring_overflow_baseline" && $0.detail.contains("5000") })
        XCTAssertEqual(try persistence.droppedCount(for: device), 5_000)
    }
    func testRealOverflowWarnsWithLostTimeAndClearsOnceCaughtUpForAnHour() {
        storage(); info(read: 10, write: 10, dropped: 0)
        session.syncNow(); info(read: 10, write: 10, dropped: 600)
        let gap = persistence.events.first { $0.kind == "capture_gap" }
        XCTAssertEqual(gap?.detail, "Ring overflow: 600 records overwritten (about 60 s of audio)")
        XCTAssertTrue(session.warning?.hasPrefix("Ring overflow") == true)
        clock.advance(60_000); session.syncNow(); info(read: 10, write: 10, dropped: 600)
        XCTAssertNotNil(session.warning, "an overflow stays visible for an hour")
        clock.advance(3_600_000); session.syncNow(); info(read: 10, write: 10, dropped: 600)
        XCTAssertNil(session.warning)
        XCTAssertEqual(persistence.events.filter { $0.kind == "capture_gap" }.count, 1)
    }
    @MainActor
    func testRingFlushesEvery32CompleteRecordsAndDoneFlushesTail() async {
        let writes = DispatchQueue(label: "test.ring-checkpoints")
        await startQueuedRing(read: 4, write: 38, on: writes)
        begin(4, count: 34); persistence.operations.removeAll()
        for _ in 0..<31 { transport.emit(.value(OmiGATT.storageControl, Data([3]) + record())) }
        XCTAssertFalse(persistence.operations.contains("flush")); XCTAssertEqual(persistence.cursors[device], 4)
        transport.emit(.value(OmiGATT.storageControl, Data([3]) + record()))
        let checkpoint = expectation(description: "the 32-record checkpoint has committed")
        writes.async { checkpoint.fulfill() }
        await fulfillment(of: [checkpoint], timeout: 3)
        XCTAssertEqual(persistence.operations.filter { $0 == "flush" }.count, 1)
        XCTAssertEqual(persistence.operations.suffix(2), ["flush", "cursor:36"])
        XCTAssertEqual(persistence.cursors[device], 36)
        XCTAssertFalse(transport.writes.contains { $0.1 == RingProtocol.advance(to: 36) })
        for _ in 0..<2 { transport.emit(.value(OmiGATT.storageControl, Data([3]) + record())) }
        XCTAssertEqual(persistence.cursors[device], 36)
        let advanced = expectAdvance(38) { [self] in
            XCTAssertEqual(persistence.cursors[device], 38)
            XCTAssertEqual(persistence.operations.suffix(2), ["flush", "cursor:38"])
        }
        done(38)
        await fulfillment(of: [advanced], timeout: 3)
        transport.onWrite = nil
        XCTAssertEqual(persistence.cursors[device], 38)
        XCTAssertEqual(persistence.operations.suffix(2), ["flush", "cursor:38"])
        XCTAssertTrue(transport.writes.contains { $0.1 == RingProtocol.advance(to: 38) })
    }
    func testCoreBluetoothBaseUUIDEqualityIsPinned() {
        // Measured on the simulator: the Bluetooth-base full UUID compares equal to its short form.
        XCTAssertEqual(CBUUID(nsuuid: OmiGATT.batteryService), CBUUID(string: "180F"))
    }

    func testBluetoothUUIDMappingNormalizesAllStandardAndVendorFormsWithoutRadio() {
        for (short, full) in [("180F", OmiGATT.batteryService), ("180A", OmiGATT.deviceInfoService),
                              ("2A19", OmiGATT.battery), ("2A26", OmiGATT.firmware)] {
            XCTAssertEqual(BluetoothUUID.foundation(CBUUID(string: short)), full)
            XCTAssertEqual(BluetoothUUID.foundation(CBUUID(nsuuid: full)), full)
            XCTAssertEqual(BluetoothUUID.coreBluetooth(full).uuidString, short)
        }
        for uuid in [OmiGATT.audioService, OmiGATT.audioData, OmiGATT.storageControl] {
            XCTAssertEqual(BluetoothUUID.foundation(BluetoothUUID.coreBluetooth(uuid)), uuid)
        }
        XCTAssertEqual(BluetoothUUID.foundation(CBUUID(string: "12345678")), UUID(uuidString: "12345678-0000-1000-8000-00805F9B34FB"))
    }
    func testDisconnectPowerOffAndForgetDiscardOnlyGenuinelyFragmentedPendingFrame() {
        primary(); live(id: 1); live(id: 2, index: 1)
        transport.emit(.disconnected("range")); clock.advance(200)
        XCTAssertTrue(persistence.live.isEmpty)
        transport.emit(.connected(device)); primary(); live(id: 3)
        transport.emit(.power(false)); XCTAssertEqual(persistence.live.map(\.packetID), [3])
        transport.emit(.power(true)); transport.emit(.connected(device)); primary(); live(id: 4)
        session.forget(); XCTAssertEqual(persistence.live.map(\.packetID), [3, 4])
    }
    func testUnavailableDoesNotSynchronouslyRetryAndResumeRearmsFailureCap() {
        screen = "active" // The caps stop reconnecting on screen; off screen see testOffScreen*.
        transport.emit(.disconnected("range"))
        transport.emit(.unavailable("not retrieved"))
        let connects = transport.commands.filter { $0 == "connect" }.count
        clock.advance(120_000)
        XCTAssertEqual(transport.commands.filter { $0 == "connect" }.count, connects)
        session.resume(); XCTAssertEqual(transport.commands.filter { $0 == "connect" }.count, connects + 1)
        for _ in 0..<5 { transport.emit(.failed("range")) }
        XCTAssertFalse(session.connectOutstanding)
        session.resume(); XCTAssertTrue(session.connectOutstanding)
    }
    func testSuccessfulAudioSubscriptionResetsPrimaryFailureCounter() {
        for _ in 0..<2 {
            transport.emit(.error("setup")); transport.emit(.disconnected("setup", requested: true)); transport.emit(.connected(device))
        }
        primary(); transport.emit(.subscribed(OmiGATT.audioData))
        transport.emit(.disconnected("range")); transport.emit(.connected(device)); transport.emit(.error("setup"))
        transport.emit(.disconnected("setup", requested: true)); XCTAssertTrue(session.connectOutstanding)
    }
    func testRingWriteErrorStopsAndFirmwareReadErrorRetriesFirmwareSafely() {
        storage(); transport.emit(.subscribed(OmiGATT.audioData))
        transport.emit(.operationError(OmiGATT.storageControl, "write failed"))
        XCTAssertEqual(transport.writes.last?.1, RingProtocol.stop())
        clock.advance(30_000); XCTAssertEqual(transport.writes.last?.1, RingProtocol.info())
        transport.emit(.operationError(OmiGATT.firmware, "read failed"))
        let reads = transport.commands.filter { $0 == "read:\(OmiGATT.firmware)" }.count
        clock.advance(30_000)
        XCTAssertEqual(transport.commands.filter { $0 == "read:\(OmiGATT.firmware)" }.count, reads + 1)
        let infos = transport.writes.filter { $0.1 == RingProtocol.info() }.count
        transport.emit(.value(OmiGATT.firmware, Data("3.0.19".utf8)))
        XCTAssertEqual(transport.writes.filter { $0.1 == RingProtocol.info() }.count, infos)
        transport.emit(.value(OmiGATT.firmware, Data("3.0.21".utf8)))
        XCTAssertEqual(transport.writes.last?.1, RingProtocol.info())
    }
    func testRingTimeoutRearmsOnDataAndDoesNotLeakAcrossReconnect() {
        storage(); info(read: 4, write: 6); begin(4, count: 2)
        clock.advance(14_000)
        transport.emit(.value(OmiGATT.storageControl, Data([3]) + record()))
        clock.advance(14_999)
        XCTAssertFalse(transport.writes.contains { $0.1 == RingProtocol.stop() })
        clock.advance(1); XCTAssertEqual(persistence.cursors[device], 5)
        XCTAssertEqual(transport.writes.last?.1, RingProtocol.stop())
        transport.emit(.disconnected("range")); transport.emit(.connected(device)); storage(); info(read: 5, write: 5)
        let count = transport.writes.count; clock.advance(60_000)
        XCTAssertEqual(transport.writes.count, count)
    }
    func testRingDataBurstCoalescesTimeoutAndStillStopsAtExtendedDeadline() {
        let counting = CountingScheduler(), localTransport = ScriptedTransport(), memory = MemoryPersistence()
        let local = CaptureSession(transport: localTransport, persistence: memory, scheduler: counting, preferences: defaults)
        local.start(); localTransport.emit(.power(true)); local.select(device); localTransport.emit(.connected(device))
        localTransport.emit(.characteristics([OmiGATT.timeWrite, OmiGATT.codec, OmiGATT.audioData, OmiGATT.firmware], primary: true))
        localTransport.emit(.characteristics([OmiGATT.storageControl], primary: false))
        localTransport.emit(.value(OmiGATT.firmware, Data("3.0.21".utf8)))
        localTransport.emit(.subscribed(OmiGATT.storageControl))
        var infoData = Data([2]); infoData.appendInteger(UInt64(4), bigEndian: true); infoData.appendInteger(UInt64(6), bigEndian: true)
        infoData.appendInteger(UInt32(1000), bigEndian: true); infoData.appendInteger(UInt64(0), bigEndian: true); infoData.appendInteger(UInt16(444), bigEndian: true)
        localTransport.emit(.value(OmiGATT.storageControl, infoData))
        var beginData = Data([5]); beginData.appendInteger(UInt64(4), bigEndian: true); beginData.appendInteger(UInt32(2), bigEndian: true)
        localTransport.emit(.value(OmiGATT.storageControl, beginData))
        counting.base.advance(10_000)
        let scheduledBefore = counting.scheduled
        // 24 fragments (432 < 444 bytes): no record completes, so no metrics timer runs.
        let payload = record()
        for index in 0..<24 {
            if index > 0 { counting.base.advance(20) }
            let start = index * 18
            localTransport.emit(.value(OmiGATT.storageControl, Data([3]) + payload.subdata(in: start..<(start + 18))))
        }
        XCTAssertEqual(counting.scheduled - scheduledBefore, 0, "DATA burst reuses the active READ timeout timer")
        counting.base.advance(14_999)
        XCTAssertFalse(localTransport.writes.contains { $0.1 == RingProtocol.stop() })
        XCTAssertEqual(counting.scheduled - scheduledBefore, 1, "original timer reschedules once to the extended deadline")
        counting.base.advance(1)
        XCTAssertEqual(localTransport.writes.last?.1, RingProtocol.stop())
        _ = local
    }
    func testRingDataTimeoutUsesUptimeWhenWallClockJumps() {
        let stepping = SteppingScheduler(), localTransport = ScriptedTransport(), memory = MemoryPersistence()
        let local = CaptureSession(transport: localTransport, persistence: memory, scheduler: stepping, preferences: defaults)
        local.start(); localTransport.emit(.power(true)); local.select(device); localTransport.emit(.connected(device))
        localTransport.emit(.characteristics([OmiGATT.timeWrite, OmiGATT.codec, OmiGATT.audioData, OmiGATT.firmware], primary: true))
        localTransport.emit(.characteristics([OmiGATT.storageControl], primary: false))
        localTransport.emit(.value(OmiGATT.firmware, Data("3.0.21".utf8)))
        localTransport.emit(.subscribed(OmiGATT.storageControl))
        var infoData = Data([2]); infoData.appendInteger(UInt64(4), bigEndian: true); infoData.appendInteger(UInt64(6), bigEndian: true)
        infoData.appendInteger(UInt32(1000), bigEndian: true); infoData.appendInteger(UInt64(0), bigEndian: true); infoData.appendInteger(UInt16(444), bigEndian: true)
        localTransport.emit(.value(OmiGATT.storageControl, infoData))
        var beginData = Data([5]); beginData.appendInteger(UInt64(4), bigEndian: true); beginData.appendInteger(UInt32(2), bigEndian: true)
        localTransport.emit(.value(OmiGATT.storageControl, beginData))
        stepping.base.advance(10_000)
        localTransport.emit(.value(OmiGATT.storageControl, Data([3]) + record().subdata(in: 0..<18)))
        stepping.wallOffset = 60_000
        stepping.base.advance(14_999)
        XCTAssertFalse(localTransport.writes.contains { $0.1 == RingProtocol.stop() })
        stepping.base.advance(1)
        XCTAssertEqual(localTransport.writes.last?.1, RingProtocol.stop())
        _ = local
    }
    func testOverdueRingTimeoutAfterStallCannotFireOrCancelReplacementTimer() {
        storage(); info(read: 4, write: 6); begin(4, count: 2)
        let readBeginTaskIndex = clock.tasks.count - 1
        // Simulate a main-queue stall past the original due + one timeout window without draining tasks.
        clock.now += 40_000
        let staleCount = clock.tasks.count
        transport.emit(.value(OmiGATT.storageControl, Data([3]) + record().subdata(in: 0..<18)))
        XCTAssertEqual(clock.tasks.count, staleCount + 1, "far-overdue timer is replaced cleanly")
        // Drain only the original READ_BEGIN task directly; it must not stop or cancel the replacement timer.
        let staleTask = clock.tasks.remove(at: readBeginTaskIndex)
        staleTask.1()
        XCTAssertFalse(transport.writes.contains { $0.1 == RingProtocol.stop() })
        clock.advance(14_999)
        XCTAssertFalse(transport.writes.contains { $0.1 == RingProtocol.stop() })
        clock.advance(1)
        XCTAssertEqual(transport.writes.last?.1, RingProtocol.stop())
    }
    func testSupersededRingTimeoutYieldsAtFixedUptimeBeforeQueuedData() {
        let base = clock.now
        storage(); info(read: 4, write: 6); begin(4, count: 2)
        let oldTimerIndex = clock.tasks.count - 1
        let payload = record()
        // DATA at t=10 s slides deadline to t=25 s while leaving the t=15 s timer armed.
        clock.now = base + 10_000
        transport.emit(.value(OmiGATT.storageControl, Data([3]) + payload.subdata(in: 0..<18)))
        // Main stalls to fixed uptime t=26 s; old t=15 s callback drains ahead of queued DATA(t=24 s).
        clock.now = base + 26_000
        let oldTimer = clock.tasks.remove(at: oldTimerIndex)
        let tasksBeforeYield = clock.tasks.count
        oldTimer.1()
        XCTAssertFalse(transport.writes.contains { $0.1 == RingProtocol.stop() }, "superseded timer yields before stopping")
        XCTAssertEqual(clock.tasks.count, tasksBeforeYield + 1)
        let yieldedTimerIndex = clock.tasks.count - 1
        // Queued DATA(t=24 s) runs next on the same fixed uptime t=26 s and extends deadline to t=41 s.
        transport.emit(.value(OmiGATT.storageControl, Data([3]) + payload.subdata(in: 18..<36)))
        let yieldedTimer = clock.tasks.remove(at: yieldedTimerIndex)
        yieldedTimer.1()
        XCTAssertFalse(transport.writes.contains { $0.1 == RingProtocol.stop() })
        clock.advance(14_999)
        XCTAssertFalse(transport.writes.contains { $0.1 == RingProtocol.stop() })
        clock.advance(1)
        XCTAssertEqual(transport.writes.last?.1, RingProtocol.stop())
    }
    func testSupersededRingTimeoutStillTimesOutWhenNoQueuedDataArrives() {
        let base = clock.now
        storage(); info(read: 4, write: 6); begin(4, count: 2)
        let oldTimerIndex = clock.tasks.count - 1
        clock.now = base + 10_000
        transport.emit(.value(OmiGATT.storageControl, Data([3]) + record().subdata(in: 0..<18)))
        clock.now = base + 26_000
        let oldTimer = clock.tasks.remove(at: oldTimerIndex)
        oldTimer.1()
        XCTAssertFalse(transport.writes.contains { $0.1 == RingProtocol.stop() })
        let yieldedTimer = clock.tasks.removeLast()
        yieldedTimer.1()
        XCTAssertEqual(transport.writes.last?.1, RingProtocol.stop())
    }
    func testSupersededRingTimeoutYieldsAcrossMultipleExtensions() {
        let base = clock.now
        storage(); info(read: 4, write: 6); begin(4, count: 2)
        let oldTimerIndex = clock.tasks.count - 1
        let taskCount = clock.tasks.count
        let payload = record()
        for step in 0..<3 {
            clock.now = base + UInt64(10_000 + step * 2_000)
            let start = step * 18
            transport.emit(.value(OmiGATT.storageControl, Data([3]) + payload.subdata(in: start..<(start + 18))))
        }
        XCTAssertEqual(clock.tasks.count, taskCount, "multiple extensions reuse the single armed timer")
        // Final deadline is t=29 s; stall to t=30 s and run old t=15 s timer before queued DATA.
        clock.now = base + 30_000
        clock.tasks.remove(at: oldTimerIndex).1()
        XCTAssertFalse(transport.writes.contains { $0.1 == RingProtocol.stop() })
        let yieldedIndex = clock.tasks.count - 1
        transport.emit(.value(OmiGATT.storageControl, Data([3]) + payload.subdata(in: 54..<72)))
        clock.tasks.remove(at: yieldedIndex).1()
        XCTAssertFalse(transport.writes.contains { $0.1 == RingProtocol.stop() })
        clock.advance(14_999)
        XCTAssertFalse(transport.writes.contains { $0.1 == RingProtocol.stop() })
        clock.advance(1)
        XCTAssertEqual(transport.writes.last?.1, RingProtocol.stop())
    }
    func testYieldedRingTimeoutDoesNotFireAcrossReconnectOrNewCommand() {
        // Reconnect before yielded timer drains.
        let base = clock.now
        storage(); info(read: 4, write: 6); begin(4, count: 2)
        let oldTimerIndex = clock.tasks.count - 1
        clock.now = base + 10_000
        transport.emit(.value(OmiGATT.storageControl, Data([3]) + record().subdata(in: 0..<18)))
        clock.now = base + 26_000
        clock.tasks.remove(at: oldTimerIndex).1()
        let yieldedReconnectIndex = clock.tasks.count - 1
        transport.emit(.disconnected("range")); transport.emit(.connected(device)); storage(); info(read: 5, write: 5)
        let writesBeforeStale = transport.writes.count
        clock.tasks.remove(at: yieldedReconnectIndex).1()
        XCTAssertEqual(transport.writes.count, writesBeforeStale)

        // Complete READ and start a new INFO command before yielded timer drains.
        let base2 = clock.now
        let payload2 = record()
        info(read: 5, write: 7); begin(5, count: 2)
        let oldTimerIndex2 = clock.tasks.count - 1
        clock.now = base2 + 10_000
        transport.emit(.value(OmiGATT.storageControl, Data([3]) + payload2.subdata(in: 0..<18)))
        clock.now = base2 + 26_000
        clock.tasks.remove(at: oldTimerIndex2).1()
        let yieldedCommandIndex = clock.tasks.count - 1
        transport.emit(.value(OmiGATT.storageControl, Data([3]) + payload2.subdata(in: 18..<444)))
        transport.emit(.value(OmiGATT.storageControl, Data([3]) + record()))
        done(7)
        XCTAssertEqual(transport.writes.last?.1, RingProtocol.info(), "new INFO command started")
        let writesAfterNewCommand = transport.writes.count
        clock.tasks.remove(at: yieldedCommandIndex).1()
        XCTAssertEqual(transport.writes.count, writesAfterNewCommand)
    }
    func testACK9RetryCannotRestartAReconnectedIdleSession() {
        storage(); transport.emit(.value(OmiGATT.storageControl, Data([1, 9])))
        transport.emit(.disconnected("range")); transport.emit(.connected(device)); storage(); info(read: 4, write: 4)
        let count = transport.writes.count; clock.advance(6000)
        XCTAssertEqual(transport.writes.count, count)
    }
    func testRingTimestampsNeverPrecedeOwnRecordSecondAndContinueAcrossReads() {
        storage(); info(read: 4, write: 6); begin(4, count: 2)
        transport.emit(.value(OmiGATT.storageControl, Data([3]) + record()))
        clock.advance(1000); let second = clock.now / 1000 * 1000
        transport.emit(.value(OmiGATT.storageControl, Data([3]) + record())); done(6)
        XCTAssertEqual(persistence.ring.suffix(2).map(\.arrivalUnixMilliseconds), [second, second + 20])
        info(read: 6, write: 7); begin(6, count: 1)
        transport.emit(.value(OmiGATT.storageControl, Data([3]) + record()))
        XCTAssertEqual(persistence.ring.suffix(2).map(\.arrivalUnixMilliseconds), [second + 40, second + 60])
    }
    func testDiskReopensAfterStickyTimerSyncFailureAndPreservesFrames() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let lock = NSLock(); var fail = false; var syncCalls = 0
        let disk = try DiskCapturePersistence(directory: directory, storeFactory: { url in
            try CaptureStore(directory: url, syncInterval: 1, synchronize: { handle in
                lock.lock(); let shouldFail = fail; syncCalls += 1; lock.unlock()
                if shouldFail { throw CocoaError(.fileWriteOutOfSpace) }; try handle.synchronize()
            })
        })
        let frame = CapturedFrame(arrivalUnixMilliseconds: 1000, packetID: 1, source: .live, opus: Data([0x98, 1]))
        try disk.appendLive(frame)
        lock.lock(); fail = true; let before = syncCalls; lock.unlock()
        let timer = expectation(description: "timer error")
        DispatchQueue.global().asyncAfter(deadline: .now() + 1.2) { timer.fulfill() }
        wait(for: [timer], timeout: 3)
        lock.lock(); let after = syncCalls; fail = false; lock.unlock()
        XCTAssertGreaterThan(after, before)
        try disk.appendLive(CapturedFrame(arrivalUnixMilliseconds: 1020, packetID: 2, source: .live, opus: Data([0x98, 2])))
        try disk.flushLive()
        let urls = try FileManager.default.contentsOfDirectory(at: directory.appendingPathComponent("audio/live"), includingPropertiesForKeys: nil)
        var frames: [CapturedFrame] = []
        for url in urls where url.pathExtension == "opuslog" {
            let reader = try CaptureFileReader(url: url)
            while let frame = try reader.next() { frames.append(frame) }
        }
        XCTAssertEqual(frames.map(\.packetID).sorted(), [1, 2])
        try disk.saveDroppedCount(UInt64.max, for: device)
        let reopened = try DiskCapturePersistence(directory: directory)
        XCTAssertEqual(try reopened.droppedCount(for: device), UInt64.max)
    }

    func testLateAudioSubscriptionCannotRearmFailedPrimaryConnection() {
        for _ in 0..<3 {
            transport.emit(.error("setup failed"))
            transport.emit(.subscribed(OmiGATT.audioData))
            XCTAssertNotEqual(session.state, "Capturing")
            transport.emit(.disconnected("setup failed", requested: true))
            if session.connectOutstanding { transport.emit(.connected(device)) }
        }
        XCTAssertFalse(session.connectOutstanding)
        XCTAssertEqual(transport.commands.filter { $0 == "connect" }.count, 3)
        transport.emit(.subscribed(OmiGATT.audioData))
        XCTAssertNotEqual(session.state, "Capturing")
    }
    func testRetiredRingFileMustSyncBeforeCursorOrAdvanceCanMove() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let lock = NSLock(); var failOld = false; var ringStores = 0
        let disk = try DiskCapturePersistence(directory: directory, storeFactory: { url in
            let isFirstRing: Bool
            if url.lastPathComponent == "ring" { ringStores += 1; isFirstRing = ringStores == 1 } else { isFirstRing = false }
            return try CaptureStore(directory: url, syncInterval: 1, synchronize: { handle in
                lock.lock(); let failed = failOld && isFirstRing; lock.unlock()
                if failed { throw CocoaError(.fileWriteOutOfSpace) }; try handle.synchronize()
            })
        }, synchronizeRetiredRing: { handle in
            lock.lock(); let failed = failOld; lock.unlock()
            if failed { throw CocoaError(.fileWriteOutOfSpace) }; try handle.synchronize()
        })
        let localTransport = ScriptedTransport(), localClock = ManualScheduler()
        let localSession = CaptureSession(transport: localTransport, persistence: disk, scheduler: localClock, preferences: defaults)
        localTransport.emit(.power(true)); localTransport.emit(.connected(device))
        localTransport.emit(.characteristics([OmiGATT.audioData], primary: true))
        localTransport.emit(.subscribed(OmiGATT.audioData))
        localTransport.emit(.characteristics([OmiGATT.storageControl], primary: false))
        localTransport.emit(.subscribed(OmiGATT.storageControl))
        var info = Data([2]); info.appendInteger(UInt64(4), bigEndian: true); info.appendInteger(UInt64(6), bigEndian: true)
        info.appendInteger(UInt32(1000), bigEndian: true); info.appendInteger(UInt64(0), bigEndian: true); info.appendInteger(UInt16(444), bigEndian: true)
        localTransport.emit(.value(OmiGATT.storageControl, info))
        var begin = Data([5]); begin.appendInteger(UInt64(4), bigEndian: true); begin.appendInteger(UInt32(2), bigEndian: true)
        localTransport.emit(.value(OmiGATT.storageControl, begin))
        localTransport.emit(.value(OmiGATT.storageControl, Data([3]) + record()))
        lock.lock(); failOld = true; lock.unlock()
        let timer = expectation(description: "old ring timer failure")
        DispatchQueue.global().asyncAfter(deadline: .now() + 1.2) { timer.fulfill() }
        wait(for: [timer], timeout: 3)
        localTransport.emit(.value(OmiGATT.storageControl, Data([3]) + record()))
        var done = Data([4, 0]); done.appendInteger(UInt64(6), bigEndian: true)
        localTransport.emit(.value(OmiGATT.storageControl, done))
        XCTAssertGreaterThan(ringStores, 1)
        XCTAssertEqual(try disk.cursor(for: device), 4)
        XCTAssertFalse(localTransport.writes.contains { $0.1 == RingProtocol.advance(to: 6) })
        XCTAssertThrowsError(try disk.prepareRing(byteCount: 444 * 2))
        lock.lock(); failOld = false; lock.unlock()
        try disk.prepareRing(byteCount: 444 * 2)
        XCTAssertEqual(try disk.cursor(for: device), 4)
        XCTAssertNotNil(localSession.warning)
    }

    func testStorageRearmRequiresSuccessfulProbeAndKeepsNewHeldTimestamp() {
        primary(); live(id: 1); clock.advance(20)
        persistence.failLive = true; live(id: 2)
        let connects = transport.commands.filter { $0 == "connect" }.count
        transport.emit(.disconnected("storage failure")); session.resume()
        XCTAssertEqual(transport.commands.filter { $0 == "connect" }.count, connects)
        persistence.failLive = false; session.resume()
        XCTAssertEqual(transport.commands.filter { $0 == "connect" }.count, connects + 1)
        transport.emit(.connected(device)); primary()
        let first = clock.now; live(id: 3); clock.advance(20)
        persistence.failLive = true; live(id: 4)
        persistence.failLive = false; transport.emit(.disconnected("recovering storage"))
        XCTAssertEqual(persistence.live.last?.packetID, 4)
        XCTAssertEqual(persistence.live.last?.arrivalUnixMilliseconds, first + 20)
        let saved = persistence.live.count; clock.advance(200)
        XCTAssertEqual(persistence.live.count, saved)
    }
    func testUnknownOrInsufficientDiskCapacityFailsPreflightClosed() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        var capacity: Int64? = nil
        let disk = try DiskCapturePersistence(directory: directory, availableCapacity: { _ in capacity })
        XCTAssertThrowsError(try disk.prepareRing(byteCount: 888))
        capacity = 887; XCTAssertThrowsError(try disk.prepareRing(byteCount: 888))
        capacity = 888; XCTAssertNoThrow(try disk.prepareRing(byteCount: 888))
    }
    func testPowerOffDuringRingSyncFlushesWholeRecordsButNotPartialTail() {
        storage(); info(read: 4, write: 6); begin(4, count: 2)
        transport.emit(.value(OmiGATT.storageControl, Data([3]) + record() + Data([1, 2, 3])))
        XCTAssertEqual(persistence.cursors[device], 4)
        transport.emit(.power(false))
        XCTAssertEqual(persistence.cursors[device], 5)
        XCTAssertFalse(transport.writes.contains { $0.1.first == 0x12 })
        transport.emit(.power(true)); transport.emit(.connected(device)); storage(); info(read: 5, write: 6)
        XCTAssertEqual(transport.writes.last?.1, RingProtocol.read(start: 5, count: 1))
    }
    func testDiskBookmarkAndDurableCursorSurviveReopenAndClockRollback() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let disk = try DiskCapturePersistence(directory: directory)
        try disk.bookmark(at: 123_000); try disk.saveCursor(UInt64.max - 1, for: device)
        let reopened = try DiskCapturePersistence(directory: directory)
        XCTAssertEqual(try reopened.cursor(for: device), UInt64.max - 1)
        XCTAssertEqual(try disk.database.queue.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM bookmark WHERE time=123 AND label='Pendant tap'") }, 1)
        for source in [CaptureSource.live, .ring] {
            for time: UInt64 in [2000, 1000] {
                let frame = CapturedFrame(arrivalUnixMilliseconds: time, packetID: 1, source: source, opus: Data([0x98, 1]))
                if source == .live { try disk.appendLive(frame) } else { try disk.appendRing(frame) }
            }
        }
        try disk.flushRing()
    }
    func testUnexpectedRingDataBeforeDiscoveryIsStoppedOnceStorageIsWritable() {
        let relaunched = ScriptedTransport()
        let revived = CaptureSession(transport: relaunched, persistence: persistence, scheduler: clock, preferences: defaults)
        revived.start()
        relaunched.emit(.restored(device, connected: true))
        relaunched.emit(.value(OmiGATT.storageControl, Data([3]) + record()))
        let undeliverable = relaunched.writes.count
        relaunched.emit(.power(true))
        relaunched.emit(.characteristics([OmiGATT.timeWrite, OmiGATT.codec, OmiGATT.audioData], primary: true))
        relaunched.emit(.characteristics([OmiGATT.storageControl], primary: false))
        XCTAssertTrue(relaunched.writes.dropFirst(undeliverable).contains { $0.1 == RingProtocol.stop() })
        relaunched.emit(.value(OmiGATT.storageControl, Data([3]) + record()))
        XCTAssertEqual(relaunched.writes.filter { $0.1 == RingProtocol.stop() }.count, 1)
        _ = revived
    }
    /// If an update ends Recap after it sends READ, the reply can arrive on relaunch during restored setup.
    /// Here setup has already asked for the firmware revision. The split reply is kept and advanced, and the
    /// next INFO is quiet. Dropping this reply as unrequested could lose audio that stock firmware already freed.
    func testReadAnsweredAfterRelaunchIsKeptEvenAfterSetupStarted() throws {
        try persistence.saveCursor(10, for: device)
        let relaunched = ScriptedTransport()
        let revived = CaptureSession(transport: relaunched, persistence: persistence, scheduler: clock, preferences: defaults)
        revived.start(); restoreWithStorage(relaunched)
        XCTAssertTrue(relaunched.commands.contains("read:\(OmiGATT.firmware)"))

        relaunched.emit(.value(OmiGATT.storageControl, Self.readBegin(10, count: 2)))
        let records = record(marker: 1) + record(marker: 2)
        relaunched.emit(.value(OmiGATT.storageControl, Data([3]) + records.prefix(300)))
        relaunched.emit(.value(OmiGATT.storageControl, Data([3]) + records.dropFirst(300)))
        relaunched.emit(.value(OmiGATT.storageControl, Self.readDone(12)))

        XCTAssertEqual(persistence.ring.map(\.opus), [Data([0x98, 1]), Data([0x98, 1]), Data([0x98, 2]), Data([0x98, 2])])
        XCTAssertEqual(persistence.cursors[device], 12)
        XCTAssertTrue(relaunched.writes.contains { $0.1 == RingProtocol.advance(to: 12) })
        XCTAssertFalse(relaunched.writes.contains { $0.1 == RingProtocol.stop() })

        let beforeFirmware = relaunched.writes.count
        relaunched.emit(.value(OmiGATT.firmware, Data("3.0.21".utf8)))
        XCTAssertTrue(relaunched.writes.dropFirst(beforeFirmware).contains { $0.1 == RingProtocol.info() })
        let beforeInfo = relaunched.writes.count
        relaunched.emit(.value(OmiGATT.storageControl, Self.infoReply(read: 12, write: 12)))
        XCTAssertFalse(persistence.events.contains { $0.kind == "capture_gap" })
        XCTAssertNil(revived.warning)
        XCTAssertFalse(relaunched.writes.dropFirst(beforeInfo).contains { $0.1.first == RingProtocol.read(start: 0).first }, "no further READ")
    }
    /// Stock firmware answers INFO before a pending READ, so the old process's BEGIN can arrive while this one is
    /// still saving the INFO checkpoint on the production (asynchronous) cursor queue, before it has sent any READ.
    func testReadAnsweredWhileSavingTheInfoCheckpointIsKept() throws {
        try persistence.saveCursor(10, for: device)
        let queue = DispatchQueue(label: "CaptureTests.ringDatabase")
        let relaunched = ScriptedTransport()
        let revived = CaptureSession(transport: relaunched, persistence: persistence, scheduler: clock, preferences: defaults,
                                     ringDatabaseQueue: queue)
        revived.start(); restoreWithStorage(relaunched)
        relaunched.emit(.value(OmiGATT.firmware, Data("3.0.21".utf8)))
        XCTAssertEqual(relaunched.writes.last?.1, RingProtocol.info())
        relaunched.emit(.value(OmiGATT.storageControl, Self.infoReply(read: 10, write: 200)))
        queue.sync {} // INFO's DB work is done; its main-thread completion (which would send READ) has not run.

        relaunched.emit(.value(OmiGATT.storageControl, Self.readBegin(10, count: 2)))
        relaunched.emit(.value(OmiGATT.storageControl, Data([3]) + record(marker: 1) + record(marker: 2)))
        relaunched.emit(.value(OmiGATT.storageControl, Self.readDone(12)))
        queue.sync {}
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))

        XCTAssertEqual(persistence.ring.count, 4)
        XCTAssertEqual(persistence.cursors[device], 12)
        let writes = relaunched.writes.map(\.1)
        XCTAssertFalse(writes.contains(RingProtocol.stop()))
        XCTAssertFalse(writes.contains(RingProtocol.read(start: 10, count: 128)))
        let advance = try XCTUnwrap(writes.firstIndex(of: RingProtocol.advance(to: 12)))
        XCTAssertEqual(writes.dropFirst(advance + 1).first, RingProtocol.info())
    }
    /// A replay READ starts at the pendant's read pointer, before what the phone already saved. Only the saved prefix
    /// is skipped, even when a fragment crosses the saved boundary.
    func testReplayAnsweredAfterRelaunchKeepsOnlyTheUnsavedSuffix() throws {
        try persistence.saveCursor(12, for: device)
        let relaunched = ScriptedTransport()
        let revived = CaptureSession(transport: relaunched, persistence: persistence, scheduler: clock, preferences: defaults)
        revived.start()
        relaunched.emit(.restored(device, connected: true))
        relaunched.emit(.value(OmiGATT.storageControl, Self.readBegin(10, count: 3)))
        let records = record(marker: 1) + record(marker: 2) + record(marker: 3)
        relaunched.emit(.value(OmiGATT.storageControl, Data([3]) + records.prefix(444 * 2 - 100)))
        relaunched.emit(.value(OmiGATT.storageControl, Data([3]) + records.dropFirst(444 * 2 - 100).prefix(250)))
        relaunched.emit(.value(OmiGATT.storageControl, Data([3]) + records.dropFirst(444 * 2 + 150)))
        relaunched.emit(.value(OmiGATT.storageControl, Self.readDone(13)))

        XCTAssertEqual(persistence.ring.map(\.opus), [Data([0x98, 3]), Data([0x98, 3])])
        XCTAssertEqual(persistence.ring.map(\.packetID), [12, 12])
        XCTAssertEqual(persistence.cursors[device], 13)
        _ = revived
    }
    /// The old process got BEGIN and part of the data before it ended; the rest cannot be framed and is refused.
    /// The loss is still reported, and the warning survives a further relaunch within the hour.
    func testRelaunchBetweenFragmentsReportsTheLossAndKeepsTheWarningAcrossRelaunch() throws {
        storage(); info(read: 10, write: 13); begin(10, count: 3)
        let records = record(marker: 1) + record(marker: 2) + record(marker: 3)
        transport.emit(.value(OmiGATT.storageControl, Data([3]) + records.prefix(500)))
        XCTAssertEqual(persistence.cursors[device], 10)
        let keptByOldProcess = persistence.ring.count

        let relaunched = ScriptedTransport()
        let revived = CaptureSession(transport: relaunched, persistence: persistence, scheduler: clock, preferences: defaults)
        revived.start(); restoreWithStorage(relaunched)
        relaunched.emit(.value(OmiGATT.storageControl, Data([3]) + records.dropFirst(500)))
        relaunched.emit(.value(OmiGATT.storageControl, Self.readDone(13)))
        XCTAssertEqual(persistence.ring.count, keptByOldProcess)
        XCTAssertTrue(relaunched.writes.contains { $0.1 == RingProtocol.stop() })
        relaunched.emit(.value(OmiGATT.firmware, Data("3.0.21".utf8)))
        relaunched.emit(.value(OmiGATT.storageControl, Self.infoReply(read: 13, write: 13)))
        XCTAssertTrue(persistence.events.contains { $0.kind == "capture_gap" && $0.detail.contains("Irrecoverable ring records 10..<13") })
        XCTAssertEqual(revived.warning?.hasPrefix("Irrecoverable ring records"), true)

        let third = ScriptedTransport()
        let again = CaptureSession(transport: third, persistence: persistence, scheduler: clock, preferences: defaults)
        again.start(); third.emit(.restored(device, connected: true))
        XCTAssertEqual(again.warning?.hasPrefix("Irrecoverable ring records"), true)
        clock.advance(3_600_000)
        let fourth = ScriptedTransport()
        let later = CaptureSession(transport: fourth, persistence: persistence, scheduler: clock, preferences: defaults)
        later.start(); fourth.emit(.restored(device, connected: true))
        XCTAssertNil(later.warning)
        _ = (revived, again, later)
    }
    private func restoreWithStorage(_ relaunched: ScriptedTransport) {
        relaunched.emit(.restored(device, connected: true))
        relaunched.emit(.power(true))
        relaunched.emit(.characteristics([OmiGATT.timeWrite, OmiGATT.codec, OmiGATT.audioData, OmiGATT.firmware], primary: true))
        relaunched.emit(.characteristics([OmiGATT.storageControl], primary: false))
        relaunched.emit(.subscribed(OmiGATT.storageControl))
    }
    private func record(marker: UInt8) -> Data {
        var data = Data(); data.appendInteger(UInt32(clock.now / 1000), bigEndian: true)
        data.append(contentsOf: [2, 0x98, marker, 2, 0x98, marker]); data.append(Data(repeating: 0, count: 444 - data.count)); return data
    }
    private static func readBegin(_ start: UInt64, count: UInt32) -> Data {
        var data = Data([5]); data.appendInteger(start, bigEndian: true); data.appendInteger(count, bigEndian: true); return data
    }
    private static func readDone(_ next: UInt64) -> Data {
        var data = Data([4, 0]); data.appendInteger(next, bigEndian: true); return data
    }
    private static func infoReply(read: UInt64, write: UInt64) -> Data {
        var data = Data([2]); data.appendInteger(read, bigEndian: true); data.appendInteger(write, bigEndian: true)
        data.appendInteger(UInt32(1000), bigEndian: true); data.appendInteger(UInt64(0), bigEndian: true); data.appendInteger(UInt16(444), bigEndian: true)
        return data
    }
    func testReadAfterRelaunchNotAtTheSavedCursorIsStillRefused() throws {
        try persistence.saveCursor(10, for: device)
        let relaunched = ScriptedTransport()
        let revived = CaptureSession(transport: relaunched, persistence: persistence, scheduler: clock, preferences: defaults)
        revived.start()
        relaunched.emit(.restored(device, connected: true))
        relaunched.emit(.value(OmiGATT.storageControl, Self.readBegin(7, count: 1)))
        relaunched.emit(.value(OmiGATT.storageControl, Data([3]) + record()))

        XCTAssertTrue(persistence.ring.isEmpty)
        XCTAssertEqual(persistence.cursors[device], 10)
        XCTAssertFalse(persistence.events.contains { $0.kind == "ring_read_adopted" })
        _ = revived
    }
    func testScriptedTransportDropsUnannouncedWritesAndSubscriptions() {
        let scripted = ScriptedTransport()
        scripted.write(RingProtocol.stop(), to: OmiGATT.storageControl)
        scripted.subscribe(OmiGATT.audioData)
        XCTAssertTrue(scripted.writes.isEmpty); XCTAssertTrue(scripted.commands.isEmpty)
        scripted.emit(.characteristics([OmiGATT.storageControl, OmiGATT.audioData], primary: false))
        scripted.write(RingProtocol.stop(), to: OmiGATT.storageControl)
        scripted.subscribe(OmiGATT.audioData)
        XCTAssertEqual(scripted.writes.count, 1); XCTAssertEqual(scripted.commands.count, 2)
    }
    func testLinkLossDuringSetupDoesNotLatchCaptureOff() {
        for _ in 0..<3 {
            transport.emit(.error("The specified device has disconnected from us."))
            transport.emit(.disconnected("The connection has timed out unexpectedly.", requested: false))
            if transport.commands.last == "connect" { transport.emit(.connected(device)) }
        }
        transport.emit(.disconnected("The connection has timed out unexpectedly.", requested: false))
        XCTAssertTrue(session.connectOutstanding)
    }
    private func assertPreAudioDropLimit(priorError: Bool, file: StaticString = #filePath, line: UInt = #line) {
        screen = "active" // The caps stop reconnecting on screen; off screen see testOffScreen*.
        for index in 1...10 {
            if priorError { transport.emit(.error("GATT setup timed out")) }
            transport.emit(.disconnected("unrequested setup drop", requested: false))
            XCTAssertEqual(session.connectOutstanding, index < 10, "Drop \(index)", file: file, line: line)
            if index < 10 { transport.emit(.connected(device)) }
        }
        XCTAssertEqual(transport.commands.filter { $0 == "connect" }.count, 10, file: file, line: line)
        XCTAssertTrue(session.warning?.contains("10") == true, file: file, line: line)
    }
    func testUnrequestedErroredSetupDropsLatchOnlyOnTenthConnectionEnd() {
        assertPreAudioDropLimit(priorError: true)
    }
    func testUnrequestedSetupDropsWithoutPriorErrorLatchOnlyOnTenthConnectionEnd() {
        assertPreAudioDropLimit(priorError: false)
    }
    func testAudioSubscriptionResetsUnrequestedSetupDropCounter() {
        screen = "active" // The caps stop reconnecting on screen; off screen see testOffScreen*.
        for _ in 0..<9 {
            transport.emit(.disconnected("range", requested: false)); transport.emit(.connected(device))
        }
        primary(); transport.emit(.subscribed(OmiGATT.audioData))
        transport.emit(.disconnected("subscribed range drop", requested: false)); transport.emit(.connected(device))
        let connects = transport.commands.filter { $0 == "connect" }.count
        for index in 1...10 {
            transport.emit(.disconnected("setup range drop", requested: false))
            XCTAssertEqual(session.connectOutstanding, index < 10)
            if index < 10 { transport.emit(.connected(device)) }
        }
        XCTAssertEqual(transport.commands.filter { $0 == "connect" }.count, connects + 9)
    }
    func testSubscribedLinkDropsNeverCountTowardSetupDropLimit() {
        for _ in 0..<12 {
            primary(); transport.emit(.subscribed(OmiGATT.audioData))
            transport.emit(.disconnected("subscribed range drop", requested: false))
            XCTAssertTrue(session.connectOutstanding)
            transport.emit(.connected(device))
        }
        assertPreAudioDropLimitAfterExistingConnections()
    }
    private func assertPreAudioDropLimitAfterExistingConnections() {
        screen = "active" // The caps stop reconnecting on screen; off screen see testOffScreen*.
        for index in 1...10 {
            transport.emit(.disconnected("setup drop", requested: false))
            XCTAssertEqual(session.connectOutstanding, index < 10)
            if index < 10 { transport.emit(.connected(device)) }
        }
    }
    func testResumeReleasesUnrequestedSetupDropLatchAndResetsCounter() {
        assertPreAudioDropLimitAfterExistingConnections()
        XCTAssertFalse(session.connectOutstanding)
        session.resume(); XCTAssertTrue(session.connectOutstanding)
        transport.emit(.connected(device))
        assertPreAudioDropLimitAfterExistingConnections()
    }
    func testDisconnectWithoutEstablishedConnectionDoesNotCountTowardSetupDropLimit() {
        transport.emit(.power(false)); transport.emit(.power(true))
        for _ in 0..<12 { transport.emit(.disconnected("pending request ended", requested: false)) }
        XCTAssertTrue(session.connectOutstanding)
        transport.emit(.connected(device))
        assertPreAudioDropLimitAfterExistingConnections()
    }
    func testScriptedTransportNewParkedConnectClearsProductionDisconnectIntent() {
        let scripted = ScriptedTransport()
        var requested: [Bool] = []
        scripted.onEvent = { if case .disconnected(_, let flag) = $0 { requested.append(flag) } }
        scripted.disconnect() // Cancellation never calls back.
        scripted.connect(device)
        scripted.linkEnded()
        XCTAssertEqual(requested, [false])
        scripted.disconnect(); scripted.linkEnded()
        XCTAssertEqual(requested, [false, true])
    }
    func testScriptedTransportEstablishedLinkClearsProductionDisconnectIntent() {
        let scripted = ScriptedTransport()
        var requested: [Bool] = []
        scripted.onEvent = { if case .disconnected(_, let flag) = $0 { requested.append(flag) } }
        scripted.disconnect() // Cancellation never calls back.
        scripted.emit(.connected(device)); scripted.linkEnded()
        scripted.disconnect()
        scripted.emit(.restored(device, connected: true)); scripted.linkEnded()
        scripted.disconnect(); scripted.linkEnded(error: WireError.invalidValue)
        scripted.linkEnded()
        scripted.disconnect(); scripted.linkEnded()
        XCTAssertEqual(requested, [false, false, false, false, true])
    }

    func testReReadAfterRingRetryRestartsAtRecordsOwnSecond() {
        let epoch = UInt32(clock.now / 1000)
        func rec() -> Data { var d = Data(); d.appendInteger(epoch, bigEndian: true)
            d.append(contentsOf: [2, 0x98, 1, 2, 0x98, 2]); d.append(Data(repeating: 0, count: 444 - d.count)); return d }
        storage(); info(read: 4, write: 6); begin(4, count: 2)
        transport.emit(.value(OmiGATT.storageControl, Data([3]) + rec()))
        clock.advance(15_000); clock.advance(30_000)
        info(read: 4, write: 6); begin(4, count: 2)
        transport.emit(.value(OmiGATT.storageControl, Data([3]) + rec() + rec()))
        XCTAssertEqual(persistence.ring.suffix(4).first?.arrivalUnixMilliseconds, UInt64(epoch) * 1000)
    }
    func testBadFutureRingClockDoesNotShiftLaterRecord() {
        storage(); info(read: 4, write: 6); begin(4, count: 2)
        var future = record(); var epoch = Data(); epoch.appendInteger(UInt32(clock.now / 1000 + 86_400), bigEndian: true)
        future.replaceSubrange(0..<4, with: epoch)
        transport.emit(.value(OmiGATT.storageControl, Data([3]) + future + record()))
        let own = clock.now / 1000 * 1000
        XCTAssertEqual(persistence.ring.suffix(2).map(\.arrivalUnixMilliseconds), [own, own + 20])
    }
    func testDiskFlushLiveRecoversStickyTimerFailureWhileIdle() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let lock = NSLock(); var fail = false; var calls = 0; var stores = 0
        let disk = try DiskCapturePersistence(directory: directory, storeFactory: { url in
            stores += 1
            return try CaptureStore(directory: url, syncInterval: 1, synchronize: { handle in
                lock.lock(); let broken = fail; calls += 1; lock.unlock()
                if broken { throw CocoaError(.fileWriteOutOfSpace) }; try handle.synchronize()
            })
        })
        try disk.appendLive(CapturedFrame(arrivalUnixMilliseconds: 1000, packetID: 1, source: .live, opus: Data([0x98, 1])))
        lock.lock(); fail = true; let before = calls; lock.unlock()
        let timer = expectation(description: "sticky timer failure")
        DispatchQueue.global().asyncAfter(deadline: .now() + 1.2) { timer.fulfill() }
        wait(for: [timer], timeout: 3)
        lock.lock(); XCTAssertGreaterThan(calls, before); fail = false; lock.unlock()
        XCTAssertThrowsError(try disk.flushLive())
        XCTAssertEqual(stores, 2)
        try disk.appendLive(CapturedFrame(arrivalUnixMilliseconds: 1020, packetID: 2, source: .live, opus: Data([0x98, 2])))
        try disk.flushLive()
        var ids: [UInt16] = []
        for url in try RecapStorage.audioFiles(directory) where url.pathExtension == "opuslog" {
            let reader = try CaptureFileReader(url: url)
            while let frame = try reader.next() { ids.append(frame.packetID) }
        }
        XCTAssertEqual(ids.sorted(), [1, 2])
    }

    func testLiveAppendReportsAnOldFileThatCouldNotBeMadeDurableAndKeepsTheNewFrame() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let lock = NSLock(); var failOld = false; var stores = 0
        let disk = try DiskCapturePersistence(directory: directory, storeFactory: { url in
            stores += 1; let first = stores == 1
            return try CaptureStore(directory: url, syncInterval: 1, synchronize: { handle in
                lock.lock(); let failed = first && failOld; lock.unlock()
                if failed { throw CocoaError(.fileWriteOutOfSpace) }; try handle.synchronize()
            })
        })
        try disk.appendLive(CapturedFrame(arrivalUnixMilliseconds: 1000, packetID: 1, source: .live, opus: Data([0x98, 1])))
        lock.lock(); failOld = true; lock.unlock()
        let timer = expectation(description: "sticky timer failure")
        DispatchQueue.global().asyncAfter(deadline: .now() + 1.2) { timer.fulfill() }
        wait(for: [timer], timeout: 3)
        // The old file's final sync fails again at close: the owner's session must hear about it.
        XCTAssertThrowsError(try disk.appendLive(CapturedFrame(arrivalUnixMilliseconds: 1020, packetID: 2, source: .live, opus: Data([0x98, 2]))))
        XCTAssertEqual(stores, 2)
        try disk.flushLive()
        var ids: [UInt16] = []
        for url in try RecapStorage.audioFiles(directory) where url.pathExtension == "opuslog" {
            let reader = try CaptureFileReader(url: url)
            while let frame = try reader.next() { ids.append(frame.packetID) }
        }
        XCTAssertEqual(ids.sorted(), [1, 2])
    }

    func testFailedLiveFlushThrowsReplacesWriterAndSessionReportsStorageFailure() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let lock = NSLock(); var failOld = false; var stores = 0
        let disk = try DiskCapturePersistence(directory: directory, storeFactory: { url in
            stores += 1; let first = stores == 1
            return try CaptureStore(directory: url, synchronize: { handle in
                lock.lock(); let failed = first && failOld; lock.unlock()
                if failed { throw CocoaError(.fileWriteOutOfSpace) }; try handle.synchronize()
            })
        })
        try disk.appendLive(CapturedFrame(arrivalUnixMilliseconds: 1000, packetID: 1, source: .live, opus: Data([0x98, 1])))
        lock.lock(); failOld = true; lock.unlock()
        XCTAssertThrowsError(try disk.flushLive())
        XCTAssertEqual(stores, 2)
        // The replacement writer is usable and flushes cleanly.
        try disk.appendLive(CapturedFrame(arrivalUnixMilliseconds: 1020, packetID: 2, source: .live, opus: Data([0x98, 2])))
        try disk.flushLive()

        let secondDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: secondDirectory) }
        let sessionLock = NSLock(); var failSync = false
        let sessionDisk = try DiskCapturePersistence(directory: secondDirectory, storeFactory: { url in
            try CaptureStore(directory: url, synchronize: { handle in
                sessionLock.lock(); let failed = failSync; sessionLock.unlock()
                if failed { throw CocoaError(.fileWriteOutOfSpace) }; try handle.synchronize()
            })
        })
        let localTransport = ScriptedTransport(), localClock = ManualScheduler()
        let localSession = CaptureSession(transport: localTransport, persistence: sessionDisk, scheduler: localClock, preferences: defaults)
        localTransport.emit(.power(true)); localTransport.emit(.connected(device))
        try sessionDisk.appendLive(CapturedFrame(arrivalUnixMilliseconds: 1000, packetID: 1, source: .live, opus: Data([0x98, 1])))
        sessionLock.lock(); failSync = true; sessionLock.unlock()
        localTransport.emit(.disconnected("link lost"))
        XCTAssertEqual(localSession.warning?.hasPrefix("Live storage failed"), true)
    }

    func testOwedStopUsesRestoredStorageCharacteristicAtPowerOn() {
        let relaunched = ScriptedTransport()
        let revived = CaptureSession(transport: relaunched, persistence: persistence, scheduler: clock, preferences: defaults)
        revived.start(); relaunched.emit(.restored(device, connected: true))
        // Restoration announces characteristics which CoreBluetooth already discovered.
        relaunched.emit(.restoredCharacteristics([OmiGATT.storageControl]))
        relaunched.emit(.value(OmiGATT.storageControl, Data([3]) + record()))
        XCTAssertTrue(relaunched.writes.isEmpty)
        relaunched.emit(.power(true))
        XCTAssertEqual(relaunched.writes.map { $0.1 }, [RingProtocol.stop()])
        relaunched.emit(.characteristics([OmiGATT.audioData], primary: true))
        relaunched.emit(.characteristics([OmiGATT.storageControl], primary: false))
        XCTAssertEqual(relaunched.writes.filter { $0.1 == RingProtocol.stop() }.count, 1)
        _ = revived
    }

    func testDiskFlushLiveReopensWhenOldHandleFinalSyncAlsoFails() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let lock = NSLock(); var failOld = false; var stores = 0; var oldFailures = 0
        let disk = try DiskCapturePersistence(directory: directory, storeFactory: { url in
            stores += 1; let first = stores == 1
            return try CaptureStore(directory: url, synchronize: { handle in
                lock.lock(); let failed = first && failOld
                if failed { oldFailures += 1 }; lock.unlock()
                if failed { throw CocoaError(.fileWriteOutOfSpace) }; try handle.synchronize()
            })
        })
        try disk.appendLive(CapturedFrame(arrivalUnixMilliseconds: 1000, packetID: 1, source: .live, opus: Data([0x98, 1])))
        lock.lock(); failOld = true; lock.unlock()
        XCTAssertThrowsError(try disk.flushLive())
        XCTAssertEqual(stores, 2)
        lock.lock(); XCTAssertGreaterThanOrEqual(oldFailures, 2); lock.unlock()
        try disk.appendLive(CapturedFrame(arrivalUnixMilliseconds: 1020, packetID: 2, source: .live, opus: Data([0x98, 2])))
        try disk.flushLive()
        var ids: [UInt16] = []
        for url in try RecapStorage.audioFiles(directory) where url.pathExtension == "opuslog" {
            let reader = try CaptureFileReader(url: url)
            while let frame = try reader.next() { ids.append(frame.packetID) }
        }
        XCTAssertEqual(ids.sorted(), [1, 2])
    }

    func testUnexpectedDataStopsNewActiveRetryAfterEarlierIdleStop() {
        storage(); info(read: 4, write: 4)
        for _ in 0..<3 { transport.emit(.value(OmiGATT.storageControl, Data([3]) + record())) }
        XCTAssertEqual(transport.writes.filter { $0.1 == RingProtocol.stop() }.count, 1)
        clock.advance(30_000)
        XCTAssertEqual(transport.writes.last?.1, RingProtocol.info())
        // Old READ data arriving during this new INFO must stop the active transfer.
        transport.emit(.value(OmiGATT.storageControl, Data([3]) + record()))
        XCTAssertEqual(transport.writes.filter { $0.1 == RingProtocol.stop() }.count, 2)
        for _ in 0..<3 { transport.emit(.value(OmiGATT.storageControl, Data([3]) + record())) }
        XCTAssertEqual(transport.writes.filter { $0.1 == RingProtocol.stop() }.count, 2)
    }

    func testPoweredRestoredCharacteristicsOnlyEnableStopUntilPrimaryDiscovery() {
        let relaunched = ScriptedTransport()
        let revived = CaptureSession(transport: relaunched, persistence: persistence, scheduler: clock, preferences: defaults)
        revived.start(); relaunched.emit(.power(true)); relaunched.emit(.restored(device, connected: true))
        let before = relaunched.commands.count
        relaunched.emit(.restoredCharacteristics([OmiGATT.storageControl, OmiGATT.battery, OmiGATT.audioData]))
        XCTAssertEqual(relaunched.commands.count, before)
        relaunched.emit(.value(OmiGATT.storageControl, Data([3]) + record()))
        XCTAssertEqual(relaunched.writes.map { $0.1 }, [RingProtocol.stop()])
        relaunched.emit(.characteristics([OmiGATT.audioData], primary: true))
        relaunched.emit(.characteristics([OmiGATT.storageControl], primary: false))
        let audio = relaunched.commands.firstIndex(of: "subscribe:\(OmiGATT.audioData)")
        let storage = relaunched.commands.firstIndex(of: "subscribe:\(OmiGATT.storageControl)")
        XCTAssertNotNil(audio); XCTAssertNotNil(storage)
        if let audio, let storage { XCTAssertLessThan(audio, storage) }
        _ = revived
    }


    // LIVE1: a realistic CV1 stream (firmware transport.c push_to_gatt: one 20 ms Opus frame per
    // notification at a normal MTU, index 0, id +1 per notification) through the scripted transport.
    // The dashboard samples `fps` and `lastPacket` once a second; both must read a healthy stream.
    private func cv1Notification(id: UInt16, index: UInt8 = 0, bytes: Int = 80) -> Data {
        var data = Data(); data.appendInteger(id); data.append(index)
        data.append(0x78); data.append(Data((1..<bytes).map { UInt8(truncatingIfNeeded: $0 &* 37) })); return data
    }
    /// Drives `seconds` of audio, one connection event every `interval` ms, sampling once a second like the dashboard.
    private func stream(seconds: Int, eventEvery interval: UInt64, fragments: Int = 1,
                        sample: (_ fps: Int, _ age: UInt64) -> Void) {
        primary(); transport.emit(.subscribed(OmiGATT.audioData))
        let start = clock.now
        var id: UInt16 = 40_000, frame = 0, nextSample = start + 1000
        while clock.now < start + UInt64(seconds) * 1000 {
            // Every frame the pendant produced by this connection event goes out in it.
            while UInt64(frame) * 20 <= clock.now - start {
                for index in 0..<fragments {
                    transport.emit(.value(OmiGATT.audioData, cv1Notification(id: id, index: UInt8(index), bytes: 80 / fragments)))
                    id &+= 1
                }
                frame += 1
            }
            clock.advance(interval)
            if clock.now >= nextSample {
                sample(session.fps, clock.now - (session.lastPacket ?? 0)); nextSample += 1000
            }
        }
    }
    func testRealisticCV1StreamReadsFiftyFramesPerSecondAndFreshLastPacket() {
        var samples: [(Int, UInt64)] = []
        stream(seconds: 10, eventEvery: 20) { samples.append(($0, $1)) }
        XCTAssertEqual(samples.count, 10)
        for (fps, age) in samples { XCTAssertTrue((45...55).contains(fps), "fps \(fps)"); XCTAssertLessThan(age, 1000) }
        XCTAssertGreaterThanOrEqual(persistence.live.count, 495)
        XCTAssertEqual(session.gapCount, 0)
        XCTAssertEqual(session.state, "Capturing")
    }
    func testClumpedConnectionEventsStillReadFiftyFramesPerSecond() {
        // iOS often hands several notifications over in one connection event (here every 45 ms).
        var samples: [(Int, UInt64)] = []
        stream(seconds: 10, eventEvery: 45) { samples.append(($0, $1)) }
        for (fps, age) in samples.dropFirst() { XCTAssertTrue((44...56).contains(fps), "fps \(fps)"); XCTAssertLessThan(age, 1000) }
        XCTAssertEqual(session.gapCount, 0)
    }
    func testSmallMTUFragmentedFramesStillCountOncePerFrame() {
        var samples: [(Int, UInt64)] = []
        stream(seconds: 5, eventEvery: 10, fragments: 2) { samples.append(($0, $1)) }
        for (fps, age) in samples { XCTAssertTrue((45...55).contains(fps), "fps \(fps)"); XCTAssertLessThan(age, 1000) }
        XCTAssertEqual(session.gapCount, 0)
        XCTAssertEqual(persistence.live.first?.opus.count, 80)
    }
    func testLiveRateLogsOncePerMinuteWithCountsAndLongestWait() {
        stream(seconds: 61, eventEvery: 20) { _, _ in }
        let rates = persistence.events.filter { $0.kind == "live_rate" }
        XCTAssertEqual(rates.count, 1)
        XCTAssertTrue(rates.first?.detail.hasPrefix("3000 notifications, 2999 frames, 0 paused in 60.0 s; longest wait 20 ms") == true,
                      rates.first?.detail ?? "none")
    }

    /// v14-audit: the Pendant sheet's plain words must still say why recording stopped.
    func testPendantSheetNamesBluetoothAndPhoneStorageInsteadOfPendantAdvice() {
        primary(); live(id: 1); persistence.failLive = true; live(id: 2)
        transport.emit(.disconnected("storage full"))
        var sheet = PendantStatusModel(session: session, at: Date(timeIntervalSince1970: Double(clock.now) / 1000))
        XCTAssertEqual(sheet.title, "Not Connected")
        let storage = sheet.warningText ?? ""
        XCTAssertTrue(storage.contains("iPhone storage"), storage)
        XCTAssertFalse(storage.contains("pairing"), "re-pairing cannot fix phone storage: \(storage)")

        persistence.failLive = false; session.resume(); transport.emit(.power(false))
        sheet = PendantStatusModel(session: session, at: Date(timeIntervalSince1970: Double(clock.now) / 1000))
        XCTAssertEqual(sheet.title, "Not Connected")
        XCTAssertTrue(sheet.detail.contains("Bluetooth"), "Bluetooth off or denied must be named: \(sheet.detail)")
        transport.emit(.power(true))
        sheet = PendantStatusModel(session: session, at: Date(timeIntervalSince1970: Double(clock.now) / 1000))
        XCTAssertFalse(sheet.detail.contains("Bluetooth"), sheet.detail)
    }
    // MARK: battery: capture hot path

    func testLegacyEnrollmentOnlyReceivesFramesWhileHeld() {
        primary(firmware: false)
        var received: [Data] = []
        let observer = NotificationCenter.default.publisher(for: CaptureSession.enrollmentFrame, object: session)
            .sink { notification in
                if let opus = notification.userInfo?["opus"] as? Data { received.append(opus) }
            }
        defer { observer.cancel() }

        live(id: 1); clock.advance(100)
        XCTAssertTrue(received.isEmpty)
        session.holdLiveAudio("voice sample", active: true)
        live(id: 2); clock.advance(100)
        XCTAssertEqual(received, [Data([0x98, 1])])
        session.holdLiveAudio("voice sample", active: false)
        live(id: 3); clock.advance(100)
        XCTAssertEqual(received.count, 1)
        XCTAssertEqual(persistence.live.map(\.packetID), [1, 2, 3])
    }
    func testFPSExcludesFutureFramesAndFramesExactlyOneSecondOld() {
        primary(firmware: false)
        let start = clock.now
        live(id: 1); clock.advance(20); live(id: 2); clock.advance(20); live(id: 3)

        XCTAssertEqual(session.fps, 2)
        clock.now = start + 20
        XCTAssertEqual(session.fps, 1, "the clock moved back before the second stored frame")
        clock.now = start + 1_020
        XCTAssertEqual(session.fps, 1, "the first stored frame has left the window")
        clock.now = start + 1_040
        XCTAssertEqual(session.fps, 0)
    }

    /// One quiet-flush timer follows the stream instead of one per notification, and the held frame is still
    /// flushed exactly 100 ms after the last notification.
    func testContinuousStreamArmsAboutOneQuietTimerPerTenthOfASecond() {
        let counting = CountingScheduler(), localTransport = ScriptedTransport(), memory = MemoryPersistence()
        let local = CaptureSession(transport: localTransport, persistence: memory, scheduler: counting, preferences: defaults)
        local.start(); localTransport.emit(.power(true)); local.select(device); localTransport.emit(.connected(device))
        localTransport.emit(.characteristics([OmiGATT.audioData], primary: true))
        localTransport.emit(.subscribed(OmiGATT.audioData))
        let before = counting.scheduled
        let clockReadsBefore = counting.nowReads
        var last: UInt64 = 0
        for id in 0..<50 {
            if id > 0 { counting.base.advance(20) }
            last = counting.now
            var data = Data(); data.appendInteger(UInt16(id)); data.append(contentsOf: [0, 0x98, 1])
            localTransport.emit(.value(OmiGATT.audioData, data))
        }
        // About thirteen quiet timers and the metrics tick; it was one timer per notification (50).
        XCTAssertLessThanOrEqual(counting.scheduled - before, 16)
        // Sampling the wall clock for each retained FPS timestamp took over 2,000 reads in these 50 packets.
        XCTAssertLessThan(counting.nowReads - clockReadsBefore, 1_000)
        let clockReadsBeforeFPS = counting.nowReads
        XCTAssertEqual(local.fps, 49)
        XCTAssertEqual(counting.nowReads - clockReadsBeforeFPS, 1)
        XCTAssertEqual(memory.live.count, 49)
        counting.base.advance(99); XCTAssertEqual(memory.live.count, 49)
        counting.base.advance(1); XCTAssertEqual(memory.live.count, 50)
        XCTAssertEqual(memory.live.last?.arrivalUnixMilliseconds, last)
        XCTAssertEqual(memory.live.map(\.packetID), (0..<50).map { UInt16($0) })
        _ = local
    }
    /// A wall-clock jump while a frame is held must not flush it before 100 ms of real quiet.
    func testQuietFlushWaitsForRealQuietWhenTheWallClockJumps() {
        let stepping = SteppingScheduler(), localTransport = ScriptedTransport(), memory = MemoryPersistence()
        let local = CaptureSession(transport: localTransport, persistence: memory, scheduler: stepping, preferences: defaults)
        local.start(); localTransport.emit(.power(true)); local.select(device); localTransport.emit(.connected(device))
        localTransport.emit(.characteristics([OmiGATT.audioData], primary: true))
        localTransport.emit(.subscribed(OmiGATT.audioData))
        func emit(_ id: UInt16) {
            var data = Data(); data.appendInteger(id); data.append(contentsOf: [0, 0x98, 1])
            localTransport.emit(.value(OmiGATT.audioData, data))
        }
        emit(1); stepping.base.advance(80); emit(2)
        XCTAssertEqual(memory.live.count, 1)
        stepping.wallOffset = 10_000
        stepping.base.advance(20)
        XCTAssertEqual(memory.live.count, 1, "only 20 ms of quiet so far")
        stepping.base.advance(79); XCTAssertEqual(memory.live.count, 1)
        stepping.base.advance(1); XCTAssertEqual(memory.live.count, 2)
        _ = local
    }
    func testQuietFlushStillRunsAfterAPendingTimerIsLost() {
        primary(); live(id: 1)
        clock.tasks.removeAll(); clock.advance(300)
        live(id: 2); clock.advance(100)
        XCTAssertEqual(persistence.live.map(\.packetID), [1, 2])
    }
    /// Frames are counted as they are stored, but the session announces the count at most once a second.
    func testStoredFramesDoNotInvalidateObserversPerFrame() {
        primary()
        var changes = 0
        let observation = session.objectWillChange.sink { _ in changes += 1 }
        for id in 0..<100 {
            live(id: UInt16(id))
            if id < 99 { clock.advance(10) }
        }
        withExtendedLifetime(observation) {
            XCTAssertEqual(session.framesToday, 99)
            // At most two `lastPacket` publications; before this, every stored frame published `framesToday`.
            XCTAssertLessThanOrEqual(changes, 3)
            let streamed = changes
            clock.advance(1000)
            XCTAssertGreaterThan(changes, streamed, "the once-a-second metrics save announces the new count")
        }
    }
    /// The day is looked up once and kept until the clock leaves it; frames stamped yesterday are not counted today.
    func testFrameCountFollowsTheLocalDayAcrossMidnight() {
        primary()
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date(timeIntervalSince1970: Double(clock.now) / 1000))
        let midnight = UInt64(calendar.date(byAdding: .day, value: 1, to: today)!.timeIntervalSince1970 * 1000)
        clock.now = midnight - 60
        live(id: 1); clock.advance(20); live(id: 2); clock.advance(20); live(id: 3)
        XCTAssertEqual(session.framesToday, 2)
        clock.advance(20); live(id: 4) // Stores frame 3, stamped before midnight, after the day changed.
        XCTAssertEqual(session.framesToday, 0)
        clock.advance(100)
        XCTAssertEqual(session.framesToday, 1)
        XCTAssertEqual(persistence.live.map(\.arrivalUnixMilliseconds), [midnight - 60, midnight - 40, midnight - 20, midnight])
    }
    /// Durability: a suspended app's store timer does not fire, so entering the background synchronizes live audio.
    func testEnteringBackgroundSynchronizesLiveStorage() {
        primary(); live(id: 1)
        let before = persistence.liveFlushes
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        let drained = expectation(description: "main queue drained")
        OperationQueue.main.addOperation { drained.fulfill() }
        wait(for: [drained], timeout: 3)
        XCTAssertEqual(persistence.liveFlushes, before + 1)
    }
    /// Durability: bytes appended before a tick are synchronized by it; a tick with nothing new does not synchronize
    /// again; closing synchronizes; a file opened after the timer parked is synchronized within a second.
    func testStoreSynchronizesAppendedBytesEverySecondButNotIdleFiles() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let lock = NSLock(); var syncs = 0
        func count() -> Int { lock.lock(); defer { lock.unlock() }; return syncs }
        func pause(_ label: String) {
            let tick = expectation(description: label)
            DispatchQueue.global().asyncAfter(deadline: .now() + 1.2) { tick.fulfill() }
            wait(for: [tick], timeout: 3)
        }
        func frame(_ id: UInt8, at time: UInt64) -> CapturedFrame {
            CapturedFrame(arrivalUnixMilliseconds: time, packetID: UInt16(id), source: .live, opus: Data([0x98, id]))
        }
        let store = try CaptureStore(directory: directory, syncInterval: 1, synchronize: { handle in
            lock.lock(); syncs += 1; lock.unlock(); try handle.synchronize()
        })
        try store.append(frame(1, at: 1_000))
        XCTAssertEqual(count(), 1, "the new file's header is synchronized when it opens")
        pause("first tick")
        XCTAssertEqual(count(), 2, "bytes appended before a tick are synchronized by it")
        pause("idle tick")
        XCTAssertEqual(count(), 2, "a tick with nothing new appended does not synchronize")
        try store.append(frame(2, at: 1_020))
        pause("tick after more audio")
        XCTAssertEqual(count(), 3)
        try store.closeIfIdle(at: Date().addingTimeInterval(61))
        XCTAssertEqual(count(), 4, "closing synchronizes")
        pause("timer parks with no file open")
        try store.append(frame(3, at: 70_000))
        XCTAssertEqual(count(), 5)
        pause("tick after reopening")
        XCTAssertEqual(count(), 6, "a file opened after the timer parked is synchronized within a second")
        try store.close()
        var ids: [UInt16] = []
        for url in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) where url.pathExtension == "opuslog" {
            let reader = try CaptureFileReader(url: url)
            while let next = try reader.next() { ids.append(next.packetID) }
        }
        XCTAssertEqual(ids.sorted(), [1, 2, 3])
    }

    // MARK: Pendant battery refresh and logging

    /// A connected session with the battery characteristic discovered, on the shared manual clock.
    private func batterySession(appState: @escaping () -> String, streaming: Bool = false) -> (CaptureSession, ScriptedTransport, MemoryPersistence) {
        let localTransport = ScriptedTransport(), memory = MemoryPersistence()
        let local = CaptureSession(transport: localTransport, persistence: memory, scheduler: clock, preferences: defaults, appState: appState)
        local.start(); localTransport.emit(.power(true)); local.select(device); localTransport.emit(.connected(device))
        localTransport.emit(.characteristics([OmiGATT.audioData], primary: true))
        if streaming { localTransport.emit(.subscribed(OmiGATT.audioData)) }
        localTransport.emit(.characteristics([OmiGATT.battery], primary: false))
        return (local, localTransport, memory)
    }
    private func batteryReads(_ transport: ScriptedTransport) -> Int {
        transport.commands.filter { $0 == "read:\(OmiGATT.battery)" }.count
    }
    func testBatteryIsReReadEveryMinuteWhileConnectedAndStopsAfterDisconnect() {
        let (local, localTransport, _) = batterySession(appState: { "active" })
        XCTAssertEqual(batteryReads(localTransport), 1, "read once on discovery")
        clock.advance(59_000); XCTAssertEqual(batteryReads(localTransport), 1)
        clock.advance(1_000); XCTAssertEqual(batteryReads(localTransport), 2)
        clock.advance(60_000); XCTAssertEqual(batteryReads(localTransport), 3)
        localTransport.linkEnded()
        clock.advance(300_000); XCTAssertEqual(batteryReads(localTransport), 3, "no reads after the link ends")
        _ = local
    }
    func testBatteryRefreshStopsAfterForget() {
        let (local, localTransport, _) = batterySession(appState: { "active" })
        local.forget(); localTransport.linkEnded()
        clock.advance(300_000)
        XCTAssertEqual(batteryReads(localTransport), 1)
        XCTAssertNil(local.battery); XCTAssertNil(local.batteryUpdatedAt)
    }
    func testBackgroundBatteryRefreshReadsOnlyWhileLiveAudioStreams() {
        let (quiet, quietTransport, _) = batterySession(appState: { "background" })
        clock.advance(300_000)
        XCTAssertEqual(batteryReads(quietTransport), 1, "a backgrounded session without live audio adds no reads")
        let (streaming, streamingTransport, _) = batterySession(appState: { "background" }, streaming: true)
        clock.advance(30_000)
        streamingTransport.emit(.value(OmiGATT.audioData, Data([0, 0, 0, 0x98, 1]))) // The mic is awake.
        clock.advance(30_000)
        XCTAssertEqual(batteryReads(streamingTransport), 2)
        clock.advance(120_000) // Subscribed, but the mic is asleep: not streaming, so no minute reads.
        XCTAssertEqual(batteryReads(streamingTransport), 2)
        _ = (quiet, streaming)
    }
    private func batteryNotifications(_ transport: ScriptedTransport) -> [String] {
        transport.commands.filter { $0 == "subscribe:\(OmiGATT.battery)" || $0 == "unsubscribe:\(OmiGATT.battery)" }
    }
    /// The pendant's battery notifications (every 5 s) keep the app awake. They stop once nothing has been recorded
    /// for longer than the conversation close, and return with the first kept frame.
    func testBatteryNotificationsStopWhileTheMicSleepsAndReturnWithAudio() {
        let (local, localTransport, memory) = batterySession(appState: { "background" }, streaming: true)
        let on = "subscribe:\(OmiGATT.battery)", off = "unsubscribe:\(OmiGATT.battery)"
        XCTAssertEqual(batteryNotifications(localTransport), [on])
        localTransport.emit(.value(OmiGATT.audioData, Data([0, 0, 0, 0x98, 1])))
        clock.advance(14 * 60_000)
        XCTAssertEqual(batteryNotifications(localTransport), [on], "kept for the 10-minute conversation close")
        clock.advance(2 * 60_000)
        XCTAssertEqual(batteryNotifications(localTransport), [on, off])
        localTransport.emit(.value(OmiGATT.audioData, Data([1, 0, 0, 0x98, 1]))) // The mic wakes.
        XCTAssertEqual(batteryNotifications(localTransport), [on, off, on])
        XCTAssertEqual(memory.events.filter { $0.kind == "battery_notify" }.map(\.detail).first, "On")
        XCTAssertEqual(memory.events.filter { $0.kind == "battery_notify" }.count, 3)
        _ = local
    }
    /// A paused stream must not count as streaming or trigger minute battery reads. On 3.0.21 the pendant's
    /// 5 s notification stays on through the pause so it can restart capture when a pause ends off the clock (#832).
    func testAPausedStreamIsNotStreaming() throws {
        let pauses = try CapturePauseStore(database: try RecapDatabase(path: ":memory:"))
        let localTransport = ScriptedTransport()
        let local = CaptureSession(transport: localTransport, persistence: MemoryPersistence(), scheduler: clock, preferences: defaults,
                                   appState: { "background" }, pauses: pauses)
        local.start(); localTransport.emit(.power(true)); local.select(device); localTransport.emit(.connected(device))
        localTransport.emit(.characteristics([OmiGATT.audioData], primary: true))
        localTransport.emit(.subscribed(OmiGATT.audioData))
        localTransport.emit(.characteristics([OmiGATT.battery], primary: false))
        XCTAssertTrue(local.pause(source: .app, length: .untilResume))
        let on = "subscribe:\(OmiGATT.battery)"
        XCTAssertEqual(batteryNotifications(localTransport), [on], "the pause keeps the 5 s wake on older firmware")
        for id in UInt16(0)..<120 { // Ten minutes of paused live audio from firmware without pendant storage custody.
            var data = Data(); data.appendInteger(id); data.append(contentsOf: [0, 0x98, 1])
            localTransport.emit(.value(OmiGATT.audioData, data)); clock.advance(5_000)
        }
        XCTAssertEqual(batteryReads(localTransport), 2, "one read on discovery and one slow background read, not one a minute")
        XCTAssertEqual(batteryNotifications(localTransport), [on])
        XCTAssertTrue(local.resume(source: .app))
        XCTAssertEqual(batteryNotifications(localTransport), [on])
    }
    /// A refused battery read during reconnect, before audio is set up, waits for its retry. It used to fall through to
    /// the setup-failure path, which dropped the pendant's connection.
    func testRefusedBatteryReadDuringSetupKeepsTheConnection() {
        let (local, localTransport, _) = batterySession(appState: { "active" })
        localTransport.emit(.operationError(OmiGATT.battery, "Read not permitted"))
        XCTAssertFalse(localTransport.commands.contains("disconnect"), "an optional battery read never tears down setup")
        localTransport.emit(.subscribed(OmiGATT.audioData))
        let shown = local.warning
        localTransport.emit(.operationError(OmiGATT.battery, "Read not permitted"))
        XCTAssertFalse(localTransport.commands.contains("disconnect"))
        XCTAssertEqual(local.warning, shown, "nor does it show as a capture error once capture is ready")
    }
    func testForegroundReadsBatteryOnlyWhenConnected() {
        let (local, localTransport, _) = batterySession(appState: { "active" })
        local.becameActive()
        XCTAssertEqual(batteryReads(localTransport), 2)
        localTransport.linkEnded()
        local.becameActive()
        XCTAssertEqual(batteryReads(localTransport), 2)
    }
    func testBatteryValueRecordsWhenItArrivedAndInvalidValuesKeepTheLevel() {
        let (local, localTransport, memory) = batterySession(appState: { "active" })
        XCTAssertNil(local.batteryUpdatedAt)
        localTransport.emit(.value(OmiGATT.battery, Data([80])))
        XCTAssertEqual(local.battery, 80); XCTAssertEqual(local.batteryUpdatedAt, clock.now)
        clock.advance(5_000)
        localTransport.emit(.value(OmiGATT.battery, Data([79])))
        let received = clock.now
        XCTAssertEqual(local.batteryUpdatedAt, received)
        clock.advance(5_000)
        localTransport.emit(.value(OmiGATT.battery, Data([101])))
        localTransport.emit(.value(OmiGATT.battery, Data([50, 0])))
        localTransport.emit(.value(OmiGATT.battery, Data()))
        XCTAssertEqual(local.battery, 79, "an invalid value keeps the last good level")
        XCTAssertEqual(local.batteryUpdatedAt, received)
        XCTAssertEqual(memory.events.filter { $0.kind == "battery_invalid" }.count, 3)
        localTransport.emit(.value(OmiGATT.battery, Data([78])))
        XCTAssertEqual(local.battery, 78, "the handler keeps working after an invalid value")
        localTransport.linkEnded()
        XCTAssertNil(local.battery); XCTAssertNil(local.batteryUpdatedAt)
    }
    func testLowBatteryHapticWaitsForMotorCapability() {
        accountSettings.set(true, forKey: "pendant.haptic.lowBattery")
        transport.emit(.characteristics([OmiGATT.battery, OmiGATT.features, OmiGATT.haptic], primary: false))
        transport.emit(.value(OmiGATT.battery, Data([20])))
        XCTAssertTrue(transport.writes.filter { $0.0 == OmiGATT.haptic }.isEmpty)
        var features = Data(); features.appendInteger(UInt32(1 << 5))
        transport.emit(.value(OmiGATT.features, features))
        XCTAssertEqual(transport.writes.filter { $0.0 == OmiGATT.haptic }.map(\.1), [Data([3])])
        transport.emit(.value(OmiGATT.battery, Data([20])))
        XCTAssertEqual(transport.writes.filter { $0.0 == OmiGATT.haptic }.count, 1)
    }
    func testLowBatteryCapabilityRetryRemainsSuppressedWhileCharging() {
        accountSettings.set(true, forKey: "pendant.haptic.lowBattery")
        transport.emit(.characteristics(
            [OmiGATT.chargingStatus, OmiGATT.battery, OmiGATT.features, OmiGATT.haptic], primary: false))
        transport.emit(.value(OmiGATT.chargingStatus, Data([1])))
        transport.emit(.value(OmiGATT.battery, Data([20])))
        var features = Data(); features.appendInteger(UInt32(1 << 5))
        transport.emit(.value(OmiGATT.features, features))
        XCTAssertTrue(transport.writes.filter { $0.0 == OmiGATT.haptic }.isEmpty)
    }
    func testChargingContactFlappingDoesNotRearmLowBatteryHaptic() {
        accountSettings.set(true, forKey: "pendant.haptic.lowBattery")
        let optional: Set<UUID> = [OmiGATT.chargingStatus, OmiGATT.battery, OmiGATT.features, OmiGATT.haptic]
        var features = Data(); features.appendInteger(UInt32(1 << 5))
        transport.emit(.characteristics(optional, primary: false))
        transport.emit(.value(OmiGATT.features, features))
        transport.emit(.value(OmiGATT.battery, Data([19])))

        for charging in [true, false, true, false, true, false] {
            transport.emit(.value(OmiGATT.chargingStatus, Data([charging ? 1 : 0])))
            transport.emit(.value(OmiGATT.battery, Data([19])))
        }

        XCTAssertEqual(transport.writes.filter { $0.0 == OmiGATT.haptic }.map(\.1), [Data([3])])
    }
    func testLowBatteryHapticDoesNotRepeatAfterReconnectAtSameLevel() {
        accountSettings.set(true, forKey: "pendant.haptic.lowBattery")
        let optional: Set<UUID> = [OmiGATT.battery, OmiGATT.features, OmiGATT.haptic]
        var features = Data(); features.appendInteger(UInt32(1 << 5))
        transport.emit(.characteristics(optional, primary: false))
        transport.emit(.value(OmiGATT.features, features))
        transport.emit(.value(OmiGATT.battery, Data([20])))
        XCTAssertEqual(transport.writes.filter { $0.0 == OmiGATT.haptic }.count, 1)

        transport.emit(.disconnected("range")); transport.emit(.connected(device))
        transport.emit(.characteristics(optional, primary: false))
        transport.emit(.value(OmiGATT.features, features))
        transport.emit(.value(OmiGATT.battery, Data([20])))
        XCTAssertEqual(transport.writes.filter { $0.0 == OmiGATT.haptic }.count, 1)

        transport.emit(.value(OmiGATT.battery, Data([21])))
        transport.emit(.value(OmiGATT.battery, Data([20])))
        XCTAssertEqual(transport.writes.filter { $0.0 == OmiGATT.haptic }.count, 1, "21% is inside the hysteresis band")
        transport.emit(.value(OmiGATT.battery, Data([25])))
        transport.emit(.value(OmiGATT.battery, Data([20])))
        XCTAssertEqual(transport.writes.filter { $0.0 == OmiGATT.haptic }.count, 2)
    }
    func testLowBatteryHapticPersistsAcrossRelaunchAndTenPercentBuzzesOnce() throws {
        accountSettings.set(true, forKey: "pendant.haptic.lowBattery")
        let optional: Set<UUID> = [OmiGATT.battery, OmiGATT.features, OmiGATT.haptic]
        var features = Data(); features.appendInteger(UInt32(1 << 5))
        transport.emit(.characteristics(optional, primary: false)); transport.emit(.value(OmiGATT.features, features))
        transport.emit(.value(OmiGATT.battery, Data([9])))
        XCTAssertEqual(transport.writes.filter { $0.0 == OmiGATT.haptic }.map(\.1), [Data([3])])

        let nextTransport = ScriptedTransport()
        let next = CaptureSession(transport: nextTransport, persistence: MemoryPersistence(), scheduler: clock,
                                  preferences: defaults, settings: accountSettings, appState: { "background" })
        next.start(); nextTransport.emit(.power(true)); next.select(device); nextTransport.emit(.connected(device))
        nextTransport.emit(.characteristics(optional, primary: false)); nextTransport.emit(.value(OmiGATT.features, features))
        nextTransport.emit(.value(OmiGATT.battery, Data([9])))
        XCTAssertTrue(nextTransport.writes.filter { $0.0 == OmiGATT.haptic }.isEmpty,
                      "a relaunched app remembers the warning for this pendant")
    }

    func testUnchangedBatteryValuesAreLoggedOnlyEveryFewMinutes() {
        let (local, localTransport, memory) = batterySession(appState: { "active" })
        let lines = { memory.events.filter { $0.kind == "battery" }.count }
        for index in 0...60 {
            localTransport.emit(.value(OmiGATT.battery, Data([80])))
            XCTAssertEqual(lines(), index < 60 ? 1 : 2)
            clock.advance(5_000)
        }
        localTransport.emit(.value(OmiGATT.battery, Data([79])))
        XCTAssertEqual(lines(), 3, "a changed value is logged at once")
        clock.advance(5_000)
        localTransport.emit(.value(OmiGATT.battery, Data([79])))
        XCTAssertEqual(lines(), 3)
        _ = local
    }
    /// If the link drops after some records are saved but before the pendant read pointer advances, the next read
    /// can contain records already saved. Do not store them a second time.
    func testRingReReadAfterADropDoesNotStoreSavedRecordsTwice() {
        storage(); info(read: 10, write: 13); begin(10, count: 3)
        transport.emit(.value(OmiGATT.storageControl, Data([3]) + record() + record()))
        transport.emit(.disconnected("The connection has timed out unexpectedly."))
        XCTAssertEqual(persistence.cursors[device], 12); XCTAssertEqual(persistence.ring.count, 4)
        transport.emit(.connected(device)); storage(); info(read: 10, write: 13)
        XCTAssertEqual(transport.writes.last?.1, RingProtocol.read(start: 10, count: 3))
        begin(10, count: 3)
        transport.emit(.value(OmiGATT.storageControl, Data([3]) + record() + record() + record())); done(13)
        XCTAssertEqual(persistence.ring.count, 6, "records 10 and 11 are on the phone already; only 12 is new")
        XCTAssertTrue(transport.writes.contains { $0.1 == RingProtocol.advance(to: 13) })
        XCTAssertEqual(persistence.cursors[device], 13)
        XCTAssertTrue(persistence.events.contains { $0.kind == "ring_replay_skipped" && $0.detail.hasPrefix("Skipped 2 records") })
        XCTAssertFalse(persistence.events.contains { $0.detail.contains("Irrecoverable ring") })
    }
    /// A second drop inside the skipped records keeps what the phone has: the cursor never falls back below it.
    func testRingReReadDroppedAgainStillKnowsWhatIsSaved() {
        storage(); info(read: 10, write: 14); begin(10, count: 4)
        transport.emit(.value(OmiGATT.storageControl, Data([3]) + record() + record() + record()))
        transport.emit(.disconnected("range")); XCTAssertEqual(persistence.cursors[device], 13)
        transport.emit(.connected(device)); storage(); info(read: 10, write: 14); begin(10, count: 4)
        transport.emit(.value(OmiGATT.storageControl, Data([3]) + record()))
        transport.emit(.disconnected("range")); XCTAssertEqual(persistence.cursors[device], 13)
        transport.emit(.connected(device)); storage(); info(read: 10, write: 14); begin(10, count: 4)
        transport.emit(.value(OmiGATT.storageControl, Data([3]) + record() + record() + record() + record())); done(14)
        XCTAssertEqual(persistence.ring.count, 8, "three saved records and the one new record, each once")
    }
    /// A cursor far ahead of the pendant's unread range belongs to a ring the pendant has since cleared: nothing is skipped.
    func testRingCursorBeyondOneReplayNeverSkipsAudio() {
        storage(); persistence.cursors[device] = 10 + CaptureSession.maxStoredReplayRecords + 1
        info(read: 10, write: 1_000); begin(10, count: 1)
        transport.emit(.value(OmiGATT.storageControl, Data([3]) + record())); done(11)
        XCTAssertEqual(persistence.ring.count, 2)
        XCTAssertFalse(persistence.events.contains { $0.kind == "ring_replay_skipped" })
    }
    func testLinkSignalIsLoggedAsIsWithoutChangingTheConnection() {
        primary(); let state = session.state
        transport.emit(.signal("CBErrorDomain 6; connected 41 s; RSSI -91 dBm 3 s before, min -96, median -89 of 2"))
        XCTAssertEqual(persistence.events.last?.kind, "link_signal")
        XCTAssertEqual(persistence.events.last?.detail, "CBErrorDomain 6; connected 41 s; RSSI -91 dBm 3 s before, min -96, median -89 of 2")
        XCTAssertEqual(session.state, state)
    }
    func testLinkSignalLogReadsAtMostEvery30SecondsAndSummarizesTheDrop() {
        XCTAssertFalse(LinkSignalLog().started, "a log made at a drop waits for the next connection")
        var log = LinkSignalLog(connectedAt: 100)
        XCTAssertTrue(log.started)
        XCTAssertTrue(log.readDue(at: 100)); XCTAssertFalse(log.readDue(at: 129.9)); XCTAssertTrue(log.readDue(at: 130))
        log.record(127, at: 101) // not available
        XCTAssertEqual(log.summary(error: nil, at: 102), "no error; connected 2 s; no RSSI read")
        for (time, value) in [(110.0, -80), (140.0, -95), (170.0, -88)] { log.record(value, at: time) }
        let timeout = NSError(domain: CBErrorDomain, code: CBError.connectionTimeout.rawValue)
        XCTAssertEqual(log.summary(error: timeout, at: 173), "\(CBErrorDomain) 6; connected 73 s; RSSI -88 dBm 3 s before, min -95, median -88 of 3")
        for index in 0..<30 { log.record(-70, at: 200 + Double(index)) }
        XCTAssertEqual(log.samples.count, 20)
    }
}

/// Timers and uptime follow the wrapped manual clock; the wall clock can be stepped on its own.
private final class SteppingScheduler: CaptureScheduler {
    let base = ManualScheduler()
    var wallOffset: UInt64 = 0
    var now: UInt64 { base.now + wallOffset }
    var uptime: UInt64 { base.now }
    func after(_ seconds: TimeInterval, _ action: @escaping () -> Void) { base.after(seconds, action) }
}

/// Counts timers and clock reads; time is the wrapped manual clock's.
private final class CountingScheduler: CaptureScheduler {
    let base = ManualScheduler()
    private(set) var scheduled = 0
    private(set) var nowReads = 0
    var now: UInt64 {
        nowReads += 1
        return base.now
    }
    func after(_ seconds: TimeInterval, _ action: @escaping () -> Void) { scheduled += 1; base.after(seconds, action) }
}
