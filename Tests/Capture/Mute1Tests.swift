import XCTest
@testable import Recap

/// MUTE1: firmware 3.0.24+ can come up muted on its own (a settings read error fails closed). Recap never mutes, so it
/// clears a mute it finds, reads it back, logs it, and stops after three tries with a warning.
final class Mute1Tests: XCTestCase {
    private var transport: ScriptedTransport!
    private var clock: ManualScheduler!
    private var persistence: MemoryPersistence!
    private var session: CaptureSession!
    private var directory: URL!
    private let device = UUID()
    override func setUpWithError() throws {
        transport = ScriptedTransport(); clock = ManualScheduler(); persistence = MemoryPersistence()
        let defaults = UserDefaults(suiteName: "MUTE1.\(UUID().uuidString)")!
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let db = try RecapDatabase(path: directory.appendingPathComponent("test.sqlite").path)
        session = CaptureSession(transport: transport, persistence: persistence, scheduler: clock,
                                 preferences: defaults, pauses: try CapturePauseStore(database: db))
        session.start(); transport.emit(.power(true)); session.select(device); transport.emit(.connected(device))
        transport.emit(.characteristics([OmiGATT.audioData], primary: true))
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: directory) }
    private var unmutes: Int { transport.writes.filter { $0.0 == OmiGATT.captureMute && $0.1 == Data([0]) }.count }
    private var muteReads: Int { transport.commands.filter { $0 == "read:\(OmiGATT.captureMute)" }.count }
    private var muteLogs: [String] { persistence.events.filter { $0.kind == "pendant_mute" }.map(\.detail) }
    private func discover() { transport.emit(.characteristics([OmiGATT.captureMute], primary: false)) }

    func testUnmutedPendantIsOnlyRead() {
        discover(); XCTAssertEqual(muteReads, 1)
        transport.emit(.value(OmiGATT.captureMute, Data([0])))
        XCTAssertEqual(unmutes, 0); XCTAssertTrue(muteLogs.isEmpty); XCTAssertNil(session.warning)
    }
    func testOlderFirmwareWithoutMuteIsUntouched() {
        transport.emit(.characteristics([OmiGATT.micGain], primary: false))
        XCTAssertEqual(muteReads, 0); XCTAssertEqual(unmutes, 0)
    }
    func testFoundMuteIsClearedReadBackAndLogged() {
        discover(); transport.emit(.value(OmiGATT.captureMute, Data([1])))
        XCTAssertEqual(unmutes, 1)
        transport.emit(.written(OmiGATT.captureMute)); XCTAssertEqual(muteReads, 2, "the unmute is confirmed by a read")
        transport.emit(.value(OmiGATT.captureMute, Data([0])))
        XCTAssertEqual(unmutes, 1); XCTAssertEqual(muteLogs.count, 2); XCTAssertNil(session.warning)
    }
    func testStuckMuteStopsAfterThreeTriesWithWarning() {
        discover()
        for _ in 0..<4 { transport.emit(.value(OmiGATT.captureMute, Data([1]))) }
        XCTAssertEqual(unmutes, 3)
        XCTAssertEqual(session.warning?.hasPrefix("The pendant is muted"), true)
    }
    func testRefusedUnmuteWarnsButKeepsTheConnection() {
        discover(); transport.emit(.value(OmiGATT.captureMute, Data([1])))
        transport.emit(.operationError(OmiGATT.captureMute, "Write not permitted"))
        XCTAssertEqual(session.warning?.hasPrefix("The pendant is muted"), true)
        XCTAssertFalse(transport.commands.contains("disconnect"))
    }
    func testTriesResetOnANewConnection() {
        discover()
        for _ in 0..<3 { transport.emit(.value(OmiGATT.captureMute, Data([1]))) }
        transport.linkEnded(); transport.emit(.connected(device))
        transport.emit(.characteristics([OmiGATT.audioData], primary: true)); discover()
        transport.emit(.value(OmiGATT.captureMute, Data([1])))
        XCTAssertEqual(unmutes, 4)
    }
}
