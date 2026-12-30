import XCTest
@testable import Recap

final class LED1Tests: XCTestCase {
    private var transport: ScriptedTransport!
    private var clock: ManualScheduler!
    private var defaults: UserDefaults!
    private var session: CaptureSession!
    private var directory: URL!
    private let device = UUID()
    override func setUpWithError() throws {
        transport = ScriptedTransport(); clock = ManualScheduler()
        defaults = UserDefaults(suiteName: "LED1.\(UUID().uuidString)")!
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let db = try RecapDatabase(path: directory.appendingPathComponent("test.sqlite").path)
        let pauses = try CapturePauseStore(database: db)
        session = CaptureSession(transport: transport, persistence: MemoryPersistence(), scheduler: clock,
                                 preferences: defaults, pauses: pauses)
        session.start(); transport.emit(.power(true)); session.select(device); transport.emit(.connected(device))
        transport.emit(.characteristics([OmiGATT.audioData], primary: true))
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: directory) }
    private var ratios: [UInt8] { transport.writes.filter { $0.0 == OmiGATT.ledDimRatio }.compactMap { $0.1.first } }
    private func discover() { transport.emit(.characteristics([OmiGATT.ledDimRatio, OmiGATT.micGain], primary: false)) }
    private func ack(_ value: UInt8) {
        transport.emit(.written(OmiGATT.ledDimRatio)); transport.emit(.value(OmiGATT.ledDimRatio, Data([value])))
    }
    private func recordDim() {
        session.selectPendantLight(.dimWhileRecording); discover(); ack(50)
        transport.emit(.subscribed(OmiGATT.audioData)); ack(10)
        XCTAssertEqual(ratios, [50, 10])
    }
    func testIdleConnectThenDimOnRecordingStartAndReadBack() {
        XCTAssertNil(session.pendantLightCharacteristicAvailable)
        session.selectPendantLight(.dimWhileRecording); discover()
        XCTAssertEqual(ratios, [50], "idle connect must undo the pendant's persisted dimmer")
        ack(50); transport.emit(.subscribed(OmiGATT.audioData))
        XCTAssertEqual(ratios, [50, 10]); ack(10)
        XCTAssertEqual(session.pendantLightStatus, "Dim brightness saved · applies on next light change")
        XCTAssertTrue(transport.commands.contains("read:\(OmiGATT.ledDimRatio)"))
        transport.emit(.written(OmiGATT.micGain)); transport.emit(.value(OmiGATT.micGain, Data([7])))
        XCTAssertEqual(session.mic.gainStatus, "Confirmed +15 dB", "gain shares the same writer")
    }
    func testOwnerPauseRestoresAndResumeDimsAgain() {
        recordDim()
        XCTAssertTrue(session.pause(source: .app, length: .untilResume))
        XCTAssertEqual(ratios.last, 50); ack(50)
        XCTAssertTrue(session.resume(source: .app))
        XCTAssertEqual(ratios.last, 10)
    }
    func testTimedPauseEndDimsWithoutPacketsAndDoesNotRepeatedlyWrite() {
        recordDim(); XCTAssertTrue(session.pause(source: .app, length: .fifteenMinutes)); ack(50)
        clock.advance(899_999); XCTAssertEqual(ratios, [50, 10, 50])
        clock.advance(1); XCTAssertEqual(ratios, [50, 10, 50, 10]); ack(10)
        clock.advance(10_000); XCTAssertEqual(ratios.count, 4)
    }
    func testSettingNormalRestoresAndPersists() {
        recordDim(); session.selectPendantLight(.normal)
        XCTAssertEqual(ratios, [50, 10, 50]); ack(50)
        XCTAssertEqual(PendantLight.preferred(defaults), .normal)
        clock.advance(2_000); XCTAssertEqual(ratios.count, 3)
    }
    func testPauseWhileDimWritePendingQueuesNormalAfterOldReadBack() {
        session.selectPendantLight(.dimWhileRecording); discover(); ack(50)
        transport.emit(.subscribed(OmiGATT.audioData))
        XCTAssertTrue(session.pause(source: .app))
        XCTAssertEqual(ratios, [50, 10]); ack(10)
        XCTAssertEqual(ratios, [50, 10, 50]); ack(50)
        XCTAssertEqual(session.pendantLightStatus, "Normal brightness saved · applies on next light change")
    }
    func testReconnectIdleRestoresNormalIncludingRestoredCharacteristics() {
        recordDim(); transport.emit(.disconnected("Lost link"))
        XCTAssertNil(session.pendantLightCharacteristicAvailable)
        transport.emit(.connected(device)); transport.emit(.restoredCharacteristics([OmiGATT.ledDimRatio]))
        XCTAssertEqual(ratios, [50, 10, 50]); ack(50)
        transport.emit(.subscribed(OmiGATT.audioData)); XCTAssertEqual(ratios.last, 10)
    }
    func testFirmwareCannotStartUntilFreshNormalIsReadBackAndStaysNormal() {
        recordDim(); var result: Bool?
        session.prepareForFirmwareUpdate { result = $0 }
        XCTAssertEqual(ratios.last, 50); XCTAssertNil(result)
        transport.emit(.written(OmiGATT.ledDimRatio)); XCTAssertNil(result)
        transport.emit(.value(OmiGATT.ledDimRatio, Data([50])))
        XCTAssertEqual(result, true)
        clock.advance(2_000); XCTAssertEqual(ratios.last, 50)
        transport.emit(.value(OmiGATT.firmware, Data("3.0.24".utf8))); ack(50)
        session.firmwareUpdateFinished(); XCTAssertEqual(ratios.last, 10)
    }
    func testFirmwarePendingDimFailureTimeoutAndDisconnectNeverGiveSuccess() {
        recordDim(); var result: Bool?
        session.prepareForFirmwareUpdate { result = $0 }
        transport.emit(.operationError(OmiGATT.ledDimRatio, "Rejected")); XCTAssertEqual(result, false)
        session.prepareForFirmwareUpdate { result = $0 }; result = nil
        clock.advance(10_000); XCTAssertEqual(result, false)
        ack(50); session.prepareForFirmwareUpdate { result = $0 }; result = nil
        transport.emit(.disconnected("Lost link")); XCTAssertEqual(result, false)
    }
    func testFirmwareMismatchedOrMalformedReadBackRejectsUpdate() {
        discover(); ack(50)
        for bytes in [Data([10]), Data(), Data([50, 50])] {
            var result: Bool?
            session.prepareForFirmwareUpdate { result = $0 }
            transport.emit(.written(OmiGATT.ledDimRatio)); transport.emit(.value(OmiGATT.ledDimRatio, bytes))
            XCTAssertEqual(result, false)
        }
    }
    func testFirmwareStartWithPendingDimWaitsForLatestNormal() {
        session.selectPendantLight(.dimWhileRecording); discover(); ack(50)
        transport.emit(.subscribed(OmiGATT.audioData))
        var result: Bool?; session.prepareForFirmwareUpdate { result = $0 }
        ack(10); XCTAssertNil(result); XCTAssertEqual(ratios.last, 50)
        ack(50); XCTAssertEqual(result, true)
    }
    func testStopWithPendingDimWaitsForNormalAndTimedOutStopStillForgets() {
        session.selectPendantLight(.dimWhileRecording); discover(); ack(50)
        transport.emit(.subscribed(OmiGATT.audioData)); session.forget()
        ack(10); XCTAssertTrue(session.connected); XCTAssertEqual(ratios.last, 50)
        ack(50); XCTAssertFalse(session.connected)
        // A dead read-back must not trap the owner in Forget.
        session.select(device); transport.emit(.connected(device)); discover(); ack(50)
        session.forget(); clock.advance(10_000); XCTAssertFalse(session.connected)
    }
    func testMissingCharacteristicIsDisabledAndNeverWrites() {
        transport.emit(.characteristics([OmiGATT.micGain], primary: false))
        XCTAssertEqual(session.pendantLightCharacteristicAvailable, false)
        XCTAssertEqual(PendantLightSettingsRows.reason(available: false), "This firmware has no light control.")
        session.selectPendantLight(.dimWhileRecording); transport.emit(.subscribed(OmiGATT.audioData))
        var result: Bool?; session.prepareForFirmwareUpdate { result = $0 }
        XCTAssertEqual(result, false); XCTAssertTrue(ratios.isEmpty)
    }
    func testNormalDefaultFirmwareReapplyAndThreeChoices() {
        XCTAssertEqual(PendantLight.preferred(defaults), .normal)
        XCTAssertEqual(PendantLight.allCases.map(\.label), ["Normal", "Dim while recording", "Off"])
        discover(); ack(50); transport.emit(.subscribed(OmiGATT.audioData))
        XCTAssertEqual(ratios, [50])
        transport.emit(.value(OmiGATT.firmware, Data("3.0.21".utf8))); ack(50)
        XCTAssertEqual(ratios, [50, 50])
        for setting in PendantLight.allCases {
            session.selectPendantLight(setting); ack(setting == .off ? 0 : setting == .normal ? 50 : 10)
            session.selectPendantLight(.normal); ack(50)
        }
        XCTAssertTrue(ratios.allSatisfy { [0, 10, 50].contains($0) })
        XCTAssertTrue(ratios.contains(0))
    }
    func testOffWritesZeroWhileIdleRecordingPausedAndAfterFirmwareRead() {
        session.selectPendantLight(.off); discover()
        XCTAssertEqual(ratios, [0]); ack(0)
        XCTAssertEqual(session.pendantLightStatus, "Off saved · applies on next light change")
        transport.emit(.subscribed(OmiGATT.audioData))
        XCTAssertTrue(session.pause(source: .app, length: .fifteenMinutes))
        clock.advance(900_000)
        XCTAssertEqual(ratios, [0], "Off stays dark across recording and timed pauses")
        transport.emit(.value(OmiGATT.firmware, Data("3.0.24".utf8)))
        XCTAssertEqual(ratios, [0, 0]); ack(0)
        session.selectPendantLight(.normal); XCTAssertEqual(ratios.last, 50)
    }
    /// Catches the Pendant settings screen losing LED2's Off: the shipped screen had only a Dim switch, so Off could not be
    /// chosen, a stored Off read as "not dimmed", and turning the switch off wrote Normal. Its picker offers all three
    /// choices and passes Off through to the pendant.
    @MainActor func testPendantSettingsOffersOffAndKeepsIt() {
        XCTAssertEqual(PendantLight.allCases.map(PendantSettingsContent.lightTitle), ["Normal", "Dim While Recording", "Off"])
        let light = PendantSettingsContent.lightSelection(session)
        discover(); ack(50)
        light.wrappedValue = .off
        XCTAssertEqual(session.pendantLight, .off)
        XCTAssertEqual(light.wrappedValue, .off, "the screen shows Off, not Normal")
        XCTAssertEqual(ratios.last, 0)
        XCTAssertEqual(PendantLight.preferred(defaults), .off)
        light.wrappedValue = .dimWhileRecording
        XCTAssertEqual(session.pendantLight, .dimWhileRecording)
    }
    func testOffPersistsAcrossRelaunchAndReappliesOnReconnect() throws {
        session.selectPendantLight(.off); discover(); ack(0)
        XCTAssertEqual(PendantLight.preferred(defaults), .off)
        transport.emit(.disconnected("Lost link"))
        transport.emit(.connected(device)); transport.emit(.restoredCharacteristics([OmiGATT.ledDimRatio]))
        XCTAssertEqual(ratios, [0, 0]); ack(0)
        transport.emit(.disconnected("Lost link"))
        let relaunchedTransport = ScriptedTransport()
        let relaunched = CaptureSession(transport: relaunchedTransport, persistence: MemoryPersistence(),
                                       scheduler: ManualScheduler(), preferences: defaults)
        XCTAssertEqual(relaunched.pendantLight, .off)
        relaunched.start(); relaunchedTransport.emit(.power(true))
        relaunched.select(device); relaunchedTransport.emit(.connected(device))
        relaunchedTransport.emit(.characteristics([OmiGATT.ledDimRatio], primary: false))
        XCTAssertEqual(relaunchedTransport.writes.filter { $0.0 == OmiGATT.ledDimRatio }.map { $0.1 }, [Data([0])])
    }
    func testOffStaysZeroForFirmwarePreparation() {
        session.selectPendantLight(.off); discover(); ack(0)
        var prepared: Bool?
        session.prepareForFirmwareUpdate { prepared = $0 }
        XCTAssertNil(prepared); XCTAssertEqual(ratios, [0, 0])
        ack(0); XCTAssertEqual(prepared, true)
        session.firmwareUpdateFinished(); ack(0)
        XCTAssertEqual(ratios, [0, 0, 0])
    }
    /// The pendant keeps this value in flash. Forget releases the pendant, so it must not stay dark
    /// (no charging light) after Recap lets go; re-pairing reapplies the saved Off choice.
    func testForgetWithOffHandsPendantBackAtNormalAndRepairReappliesOff() {
        session.selectPendantLight(.off); discover(); ack(0)
        session.forget()
        XCTAssertEqual(ratios, [0, 50]); XCTAssertTrue(session.connected, "keep the link until Normal is acknowledged")
        ack(50); XCTAssertFalse(session.connected)
        XCTAssertLessThan(transport.commands.lastIndex(of: "write:\(OmiGATT.ledDimRatio)")!, transport.commands.lastIndex(of: "disconnect")!)
        XCTAssertEqual(PendantLight.preferred(defaults), .off)
        session.select(device); transport.emit(.connected(device)); discover()
        XCTAssertEqual(ratios, [0, 50, 0]); ack(0)
        XCTAssertEqual(session.pendantLightStatus, "Off saved · applies on next light change")
    }
    /// LED3: a light write from restored characteristics can be dropped without reply before Bluetooth powers on.
    /// That would block later writes for the connection. Only the fresh optional pass writes after power-on.
    func testRestoredLaunchWaitsForPowerAndFreshDiscoveryBeforeWritingLight() {
        session.selectPendantLight(.off)
        let relaunchedTransport = ScriptedTransport()
        let relaunched = CaptureSession(transport: relaunchedTransport, persistence: MemoryPersistence(),
                                        scheduler: ManualScheduler(), preferences: defaults)
        func lightWrites() -> [UInt8] { relaunchedTransport.writes.filter { $0.0 == OmiGATT.ledDimRatio }.compactMap { $0.1.first } }
        relaunched.start(); relaunchedTransport.emit(.restored(device, connected: true))
        relaunchedTransport.emit(.restoredCharacteristics([OmiGATT.audioData, OmiGATT.ledDimRatio]))
        XCTAssertEqual(relaunched.pendantLightCharacteristicAvailable, true)
        XCTAssertTrue(lightWrites().isEmpty, "no GATT write before the central is powered on")
        relaunchedTransport.emit(.power(true))
        XCTAssertTrue(relaunchedTransport.commands.contains("primary"))
        relaunchedTransport.emit(.characteristics([OmiGATT.audioData, OmiGATT.ledDimRatio], primary: true))
        XCTAssertTrue(lightWrites().isEmpty, "primary results can hold objects from before a power cycle")
        relaunchedTransport.emit(.characteristics([OmiGATT.audioData, OmiGATT.ledDimRatio], primary: false))
        XCTAssertEqual(lightWrites(), [0])
        relaunchedTransport.emit(.written(OmiGATT.ledDimRatio)); relaunchedTransport.emit(.value(OmiGATT.ledDimRatio, Data([0])))
        XCTAssertEqual(relaunched.pendantLightStatus, "Off saved · applies on next light change")
        relaunched.selectPendantLight(.normal)
        XCTAssertEqual(lightWrites(), [0, 50], "a later choice reaches the pendant")
    }
    /// A light request the pendant never answers times out instead of swallowing every later choice.
    func testUnansweredLightRequestTimesOutAndLaterChoicesStillWrite() {
        discover(); XCTAssertEqual(ratios, [50])
        clock.advance(4_000); XCTAssertEqual(session.pendantLightStatus, "Applying pendant light")
        clock.advance(1_000); XCTAssertEqual(session.pendantLightStatus, "Light setting could not be confirmed")
        session.selectPendantLight(.off); XCTAssertEqual(ratios, [50, 0]); ack(0)
        XCTAssertEqual(session.pendantLightStatus, "Off saved · applies on next light change")
        // A choice made while a request hangs goes out as soon as that request times out.
        session.selectPendantLight(.normal); XCTAssertEqual(ratios, [50, 0, 50])
        session.selectPendantLight(.off); XCTAssertEqual(ratios, [50, 0, 50], "waits behind the pending request")
        clock.advance(5_000); XCTAssertEqual(ratios, [50, 0, 50, 0]); ack(0)
        XCTAssertEqual(session.pendantLightStatus, "Off saved · applies on next light change")
    }
    /// A fresh discovery on the same link restarts the writer, so a request lost on old objects cannot hold it.
    func testFreshDiscoveryRestartsAStuckLightWriter() {
        discover(); XCTAssertEqual(ratios, [50])
        session.selectPendantLight(.off); XCTAssertEqual(ratios, [50])
        discover(); XCTAssertEqual(ratios, [50, 0]); ack(0)
        XCTAssertEqual(session.pendantLightStatus, "Off saved · applies on next light change")
    }
    func testDimModeRefreshesOnAudioPacketBetweenTicks() {
        recordDim()
        XCTAssertTrue(session.pause(source: .app, until: clock.now + 5_500))
        ack(50)
        // At 5,500 ms, the 5,000 ms tick already ran while paused and the 6,000 ms tick has not fired yet.
        clock.advance(5_500)
        XCTAssertEqual(ratios, [50, 10, 50])
        var packet = Data(); packet.appendInteger(UInt16(0)); packet.append(contentsOf: [0, 0x98, 1])
        transport.emit(.value(OmiGATT.audioData, packet))
        XCTAssertEqual(ratios, [50, 10, 50, 10])
    }
    func testNormalAndOffModesStayUnchangedAcrossAudioPacketsAndPauses() throws {
        for mode in [PendantLight.normal, .off] {
            let localTransport = ScriptedTransport(), localClock = ManualScheduler()
            let localDefaults = UserDefaults(suiteName: "LED1.mode.\(UUID().uuidString)")!
            let db = try RecapDatabase(path: directory.appendingPathComponent("mode-\(mode.rawValue).sqlite").path)
            let localPauses = try CapturePauseStore(database: db)
            let localSession = CaptureSession(transport: localTransport, persistence: MemoryPersistence(),
                                              scheduler: localClock, preferences: localDefaults, pauses: localPauses)
            localSession.start(); localTransport.emit(.power(true)); localSession.select(device); localTransport.emit(.connected(device))
            localTransport.emit(.characteristics([OmiGATT.audioData], primary: true))
            localSession.selectPendantLight(mode)
            localTransport.emit(.characteristics([OmiGATT.ledDimRatio], primary: false))
            let expected: UInt8 = mode == .off ? 0 : 50
            localTransport.emit(.written(OmiGATT.ledDimRatio))
            localTransport.emit(.value(OmiGATT.ledDimRatio, Data([expected])))
            localTransport.emit(.subscribed(OmiGATT.audioData))
            func emitPackets(_ range: Range<UInt16>) {
                for id in range {
                    var packet = Data(); packet.appendInteger(id); packet.append(contentsOf: [0, 0x98, 1])
                    localTransport.emit(.value(OmiGATT.audioData, packet))
                }
            }
            emitPackets(0..<3)
            XCTAssertTrue(localSession.pause(source: .app, until: localClock.now + 5_500))
            emitPackets(3..<6)
            localClock.advance(5_500)
            emitPackets(6..<9)
            let written = localTransport.writes.filter { $0.0 == OmiGATT.ledDimRatio }.compactMap { $0.1.first }
            XCTAssertEqual(written, [expected])
        }
    }
    func testStopForgetsPendantAfterRestoringNormal() {
        recordDim(); session.forget()
        XCTAssertEqual(ratios.last, 50)
        XCTAssertTrue(session.connected, "keep the link until restore is acknowledged")
        ack(50)
        XCTAssertFalse(session.connected)
        XCTAssertLessThan(transport.commands.lastIndex(of: "write:\(OmiGATT.ledDimRatio)")!, transport.commands.lastIndex(of: "disconnect")!)
    }
}
