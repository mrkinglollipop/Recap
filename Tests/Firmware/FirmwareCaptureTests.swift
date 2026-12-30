import XCTest
@testable import Recap

@MainActor final class FirmwareCaptureTests: XCTestCase {
    private let id = UUID(uuidString: "BBBBBBBB-BBBB-BBBB-BBBB-BBBBBBBBBBBB")!
    private func connected(version: String = "3.0.20") -> (CaptureSession, ScriptedTransport, MemoryPersistence) {
        let t = ScriptedTransport(), p = MemoryPersistence(), clock = ManualScheduler()
        let s = CaptureSession(transport: t, persistence: p, scheduler: clock, preferences: UserDefaults(suiteName: "FW1Bridge.\(UUID())")!)
        s.start(); t.emit(.power(true)); s.select(id); t.emit(.connected(id))
        announce(t, version: version)
        return (s, t, p)
    }
    private func announce(_ t: ScriptedTransport, version: String) {
        t.emit(.characteristics([OmiGATT.audioData, OmiGATT.firmware, OmiGATT.model], primary: true))
        t.emit(.subscribed(OmiGATT.audioData)); t.emit(.value(OmiGATT.model, Data("Omi CV 1".utf8)))
        t.emit(.value(OmiGATT.firmware, Data(version.utf8)))
        t.emit(.characteristics([OmiGATT.storageControl, OmiGATT.battery, OmiGATT.chargingStatus], primary: false))
        t.emit(.subscribed(OmiGATT.storageControl)); t.emit(.value(OmiGATT.battery, Data([82])))
    }
    private func info(_ t: ScriptedTransport, read: UInt64, write: UInt64) {
        var data = Data([2]); data.appendInteger(read, bigEndian: true); data.appendInteger(write, bigEndian: true)
        data.appendInteger(UInt32(1000), bigEndian: true); data.appendInteger(UInt64(0), bigEndian: true); data.appendInteger(UInt16(444), bigEndian: true)
        t.emit(.value(OmiGATT.storageControl, data))
    }
    func testLightBridgeWaitsForFreshNormalReadbackBeforeReleasingLink() async {
        let (session, transport, _) = connected()
        transport.emit(.characteristics([OmiGATT.ledDimRatio], primary: false))
        transport.emit(.written(OmiGATT.ledDimRatio)); transport.emit(.value(OmiGATT.ledDimRatio, Data([50])))
        let bridge = SessionFirmwareCapture(session: session)
        var result: Bool?
        let task = Task { result = await bridge.prepareForFirmwareUpdate() }
        for _ in 0..<20 { await Task.yield() }
        XCTAssertNil(result); XCTAssertFalse(session.firmwareUpdateHeld)
        transport.emit(.written(OmiGATT.ledDimRatio)); transport.emit(.value(OmiGATT.ledDimRatio, Data([50])))
        await task.value
        XCTAssertEqual(result, true); XCTAssertFalse(session.firmwareUpdateHeld)
        bridge.firmwareUpdateFinished()
    }

    func testFreshEmptyReplyRequiredEvenWhenAlreadyUpToDate() async throws {
        let (s, t, _) = connected(); info(t, read: 10, write: 10)
        let before = s.firmwareEmptyRevision
        var waits = 0
        let bridge = SessionFirmwareCapture(session: s, sleep: { waits += 1; self.info(t, read: 10, write: 10) })
        try await bridge.saveStoredAudio()
        XCTAssertEqual(waits, 1); XCTAssertEqual(s.firmwareEmptyRevision, before + 1)
    }
    func testPreRingFirmwareRefusesUpdateWithoutWaitingOrReleasingAudio() async {
        let (s, _, _) = connected(version: "3.0.19"); var waits = 0
        let bridge = SessionFirmwareCapture(session: s, sleep: { waits += 1 })
        do { try await bridge.saveStoredAudio(); XCTFail("Unsupported legacy sync must block installation") }
        catch { XCTAssertEqual(error as? FirmwareProblem, .storage) }
        XCTAssertEqual(waits, 0); XCTAssertFalse(s.firmwareUpdateHeld)
    }
    func testNonemptyReplyDoesNotAuthorizeUpdateAndExistingIngestionPersistsBeforeEmpty() async throws {
        let (s, t, p) = connected(); var waits = 0
        let bridge = SessionFirmwareCapture(session: s, sleep: {
            waits += 1
            if waits == 1 { self.info(t, read: 0, write: 1); XCTAssertEqual(s.firmwareEmptyRevision, 0) }
            else if waits == 2 {
                var begin = Data([5]); begin.appendInteger(UInt64(0), bigEndian: true); begin.appendInteger(UInt32(1), bigEndian: true)
                t.emit(.value(OmiGATT.storageControl, begin))
                var record = Data(); record.appendInteger(UInt32(1800000000), bigEndian: true)
                record.append(contentsOf: [2, 0x98, 1, 2, 0x98, 2]); record.append(Data(repeating: 0, count: 444 - record.count))
                t.emit(.value(OmiGATT.storageControl, Data([3]) + record))
                var done = Data([4, 0]); done.appendInteger(UInt64(1), bigEndian: true); t.emit(.value(OmiGATT.storageControl, done))
                XCTAssertEqual(p.ring.count, 2); XCTAssertTrue(p.operations.contains("flush")); XCTAssertEqual(p.cursors[self.id], 1)
                XCTAssertEqual(s.firmwareEmptyRevision, 0)
            } else { self.info(t, read: 1, write: 1) }
        })
        try await bridge.saveStoredAudio(); XCTAssertEqual(waits, 3)
    }
    func testLinkReleaseSuppressesReconnectAndVerificationSuppressesRingUntilFinished() async throws {
        let (s, t, _) = connected()
        let bridge = SessionFirmwareCapture(session: s, sleep: { t.emit(.disconnected("update", requested: true)) })
        let before = t.commands.filter { $0 == "connect" }.count
        try await bridge.releaseConnection(); XCTAssertTrue(s.firmwareUpdateHeld)
        s.resume(); XCTAssertEqual(t.commands.filter { $0 == "connect" }.count, before)
        s.reconnectForFirmwareVerification(); XCTAssertEqual(t.commands.filter { $0 == "connect" }.count, before + 1)
        t.emit(.connected(id)); announce(t, version: "3.0.21")
        let count = t.writes.filter { $0.1 == RingProtocol.info() }.count
        s.syncNow(); XCTAssertEqual(t.writes.filter { $0.1 == RingProtocol.info() }.count, count)
        s.finishFirmwareUpdate(); XCTAssertEqual(t.writes.filter { $0.1 == RingProtocol.info() }.count, count + 1)
    }
    func testConfirmationRequiresFreshTargetVersionOnSameAccessory() async throws {
        let (s, t, _) = connected(version: "3.0.21")
        let initial = s.firmwareReadRevision; var waits = 0
        let bridge = SessionFirmwareCapture(session: s, sleep: {
            waits += 1; XCTAssertGreaterThan(s.firmwareReadRevision, initial - 1)
            t.emit(.value(OmiGATT.firmware, Data((waits == 1 ? "3.0.20" : "3.0.21").utf8)))
        })
        try await bridge.confirm(FirmwarePendant(id: id, version: FirmwareVersion("3.0.20")!), target: FirmwareVersion("3.0.21")!)
        XCTAssertEqual(waits, 2); XCTAssertGreaterThan(s.firmwareReadRevision, initial)
        XCTAssertEqual(t.commands.last(where: { $0.hasPrefix("read:") }), "read:\(OmiGATT.firmware)")
    }
    func testConfirmationTimeoutRetainsStorageGateAndCanResumeLive() async {
        let (s, t, p) = connected(); var date = Date()
        let bridge = SessionFirmwareCapture(session: s, now: { date }, sleep: { date.addTimeInterval(181) })
        do { try await bridge.confirm(FirmwarePendant(id: id, version: FirmwareVersion("3.0.20")!), target: FirmwareVersion("3.0.21")!); XCTFail("Fresh target never read") }
        catch { XCTAssertEqual(error as? FirmwareProblem, .confirmation) }
        bridge.resumeCapture(allowStorage: false)
        var packet = Data(); packet.appendInteger(UInt16(1)); packet.append(contentsOf: [0, 0x98, 1]); t.emit(.value(OmiGATT.audioData, packet))
        packet = Data(); packet.appendInteger(UInt16(2)); packet.append(contentsOf: [0, 0x98, 1]); t.emit(.value(OmiGATT.audioData, packet))
        XCTAssertEqual(p.live.count, 1)
    }
    func testFreshOriginalVersionAfterTimeoutAllowsRetryingInstall() async {
        let (s, t, _) = connected(); var date = Date()
        let bridge = SessionFirmwareCapture(session: s, now: { date }, sleep: {
            t.emit(.value(OmiGATT.firmware, Data("3.0.20".utf8))); date.addTimeInterval(181)
        })
        do { try await bridge.confirm(FirmwarePendant(id: id, version: FirmwareVersion("3.0.20")!), target: FirmwareVersion("3.0.21")!); XCTFail("Old firmware") }
        catch { XCTAssertEqual(error as? FirmwareProblem, .notInstalled) }
    }
    func testBatteryDroppingWhileAudioSavesPreventsLinkRelease() async {
        let (s, t, _) = connected(); t.emit(.value(OmiGATT.battery, Data([29])))
        do { try await SessionFirmwareCapture(session: s).releaseConnection(); XCTFail("Low battery after sync") }
        catch { XCTAssertEqual(error as? FirmwareProblem, .battery) }
        XCTAssertFalse(s.firmwareUpdateHeld)
    }
    func testLateConnectionCannotRestartCaptureDuringUpdateHold() {
        let (s, t, _) = connected(); s.holdForFirmwareUpdate(); t.emit(.disconnected("update", requested: true))
        let before = t.commands.filter { $0 == "primary" }.count
        t.emit(.connected(id))
        XCTAssertFalse(s.connected); XCTAssertEqual(t.commands.filter { $0 == "primary" }.count, before)
        XCTAssertEqual(t.commands.last, "disconnect")
    }
    func testRingFailureDuringDrainReturnsAnErrorImmediatelyAndKeepsProgress() async {
        let (s, t, p) = connected(); var waits = 0
        let bridge = SessionFirmwareCapture(session: s, sleep: {
            waits += 1; t.emit(.operationError(OmiGATT.storageControl, "storage reply failed"))
        })
        do { try await bridge.saveStoredAudio(); XCTFail("Failed sync must block installation") }
        catch { XCTAssertEqual(error as? FirmwareProblem, .storage) }
        XCTAssertEqual(waits, 1); XCTAssertEqual(s.firmwareSyncFailureRevision, 1)
        XCTAssertFalse(s.firmwareUpdateHeld); XCTAssertTrue(p.ring.isEmpty)
    }
    func testWrongAccessoryCannotConfirm() async {
        let (s, _, _) = connected(); let bridge = SessionFirmwareCapture(session: s)
        do { try await bridge.confirm(FirmwarePendant(id: UUID(), version: FirmwareVersion("3.0.20")!), target: FirmwareVersion("3.0.21")!); XCTFail("Wrong identity") }
        catch { XCTAssertEqual(error as? FirmwareProblem, .confirmation) }
    }
    func testStaleChargingValueCannotPassBatteryGate() async {
        let (s, t, _) = connected(); t.emit(.value(OmiGATT.chargingStatus, Data([1])))
        var date = Date(), waits = 0
        let bridge = SessionFirmwareCapture(session: s, now: { date }, sleep: {
            waits += 1; t.emit(.value(OmiGATT.battery, Data([29]))); t.emit(.value(OmiGATT.chargingStatus, Data([0]))); date.addTimeInterval(11)
        })
        do { try await bridge.checkBattery(); XCTFail("Stale charger status") } catch { XCTAssertEqual(error as? FirmwareProblem, .battery) }
        XCTAssertEqual(waits, 1)
    }
    func testBatteryAtThirtyOrFreshChargerIsAllowed() async throws {
        for charging in [false, true] {
            let (s, t, _) = connected()
            let bridge = SessionFirmwareCapture(session: s, sleep: {
                t.emit(.value(OmiGATT.battery, Data([charging ? 2 : 30]))); t.emit(.value(OmiGATT.chargingStatus, Data([charging ? 1 : 0])))
            })
            try await bridge.checkBattery()
        }
    }
}
