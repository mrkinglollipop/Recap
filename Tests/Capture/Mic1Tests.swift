import XCTest
import Combine
import GRDB
@testable import Recap

final class Mic1Tests: XCTestCase {
    func testClippingDiagnosticsDecodeAtMostOncePerSecond() {
        XCTAssertTrue(MicMonitor.shouldSampleClipping(previous: nil, now: 10_000))
        XCTAssertFalse(MicMonitor.shouldSampleClipping(previous: 10_000, now: 10_999))
        XCTAssertTrue(MicMonitor.shouldSampleClipping(previous: 10_000, now: 11_000))
        XCTAssertTrue(MicMonitor.shouldSampleClipping(previous: 10_000, now: 9_000), "a clock reset starts a new sample window")
    }
    private var transport: ScriptedTransport!
    private var persistence: MemoryPersistence!
    private var clock: ManualScheduler!
    private var defaults: UserDefaults!
    private var session: CaptureSession!
    private let device = UUID()
    override func setUp() {
        transport = ScriptedTransport(); persistence = MemoryPersistence(); clock = ManualScheduler()
        defaults = UserDefaults(suiteName: "MIC1.\(UUID().uuidString)")!
        session = CaptureSession(transport: transport, persistence: persistence, scheduler: clock, preferences: defaults)
        session.start(); transport.emit(.power(true)); session.select(device); transport.emit(.connected(device))
        transport.emit(.characteristics([OmiGATT.audioData], primary: true)); transport.emit(.subscribed(OmiGATT.audioData))
    }
    private func packet(_ id: UInt16) {
        var data = Data(); data.appendInteger(id); data.append(0); data.append(CaptureSilence.packet)
        transport.emit(.value(OmiGATT.audioData, data))
    }
    func testHealthyLivePacketsDoNotPublishUnchangedMicDiagnostics() {
        var changes = 0
        let observer = session.mic.objectWillChange.sink { _ in changes += 1 }
        defer { observer.cancel() }

        for id in UInt16(0)..<50 {
            packet(id)
            if id < 49 { clock.advance(20) }
        }

        XCTAssertEqual(changes, 0)
        clock.advance(100)
        XCTAssertEqual(persistence.live.count, 50)
    }
    func testThreeSecondSilenceWithContinuousIDsIsOneDurableSpanNotPacketLoss() throws {
        let start = clock.now
        packet(10); clock.advance(1_000); XCTAssertNil(session.mic.asleepSince)
        clock.advance(1); XCTAssertEqual(session.mic.asleepSince, start + 1_000)
        XCTAssertEqual(persistence.micSpans.count, 1, "the open interval is saved before the next packet")
        clock.advance(1_999); packet(11); clock.advance(100)
        let span = try XCTUnwrap(persistence.micSpans.values.first)
        XCTAssertEqual(span.start, start + 1_000); XCTAssertEqual(span.end, start + 3_000)
        XCTAssertNil(session.mic.asleepSince); XCTAssertEqual(persistence.micSpans.count, 1)
        XCTAssertEqual(session.gapCount, 0, "the existing ID-gap logic must remain independent")
        XCTAssertEqual(session.mic.today(at: clock.now).count, 1)
        XCTAssertEqual(session.mic.today(at: clock.now).seconds, 2)
    }
    func testDisconnectDoesNotBecomeSleepAndTimersCannotLeakAcrossReconnect() {
        packet(1); clock.advance(500); transport.emit(.disconnected("Out of range"))
        clock.advance(3_000)
        XCTAssertTrue(persistence.micSpans.isEmpty); XCTAssertNil(session.mic.asleepSince)
        transport.emit(.connected(device)); transport.emit(.subscribed(OmiGATT.audioData))
        packet(2); clock.advance(500)
        XCTAssertTrue(persistence.micSpans.isEmpty)
        XCTAssertEqual(session.gapCount, 1, "disconnect accounting still runs")
    }
    func testDisconnectClosesAnExistingSleepWithoutCountingDisconnectedTime() throws {
        let start = clock.now
        packet(1); clock.advance(3_000); transport.emit(.disconnected("Drop")); clock.advance(20_000)
        let span = try XCTUnwrap(persistence.micSpans.values.first)
        XCTAssertEqual(span.end, start + 3_000)
        XCTAssertEqual(session.mic.today(at: clock.now).seconds, 2)
    }
    func testFirstPacketAfterDelayedTimerStillFindsSleep() throws {
        packet(1); let start = clock.now
        clock.now += 3_000 // Model suspension: the timer has not executed.
        packet(2)
        XCTAssertEqual(persistence.micSpans.values.first?.start, start + 1_000)
        XCTAssertEqual(persistence.micSpans.values.first?.end, start + 3_000)
    }
    func testSubscriptionWithoutAnyPacketsAlsoDetectsSleep() {
        clock.advance(3_000)
        XCTAssertNotNil(session.mic.asleepSince)
        XCTAssertEqual(persistence.micSpans.count, 1)
    }
    func testGainWritesOneByteOnConnectReconnectAndFirmwareRevision() {
        transport.emit(.characteristics([OmiGATT.micGain], primary: false))
        XCTAssertEqual(transport.writes.filter { $0.0 == OmiGATT.micGain }.map(\.1), [Data([7])])
        transport.emit(.written(OmiGATT.micGain))
        XCTAssertTrue(transport.commands.contains("read:\(OmiGATT.micGain)"))
        transport.emit(.value(OmiGATT.micGain, Data([7])))
        XCTAssertEqual(session.mic.gainStatus, "Confirmed +15 dB")
        transport.emit(.value(OmiGATT.firmware, Data("3.0.24".utf8)))
        XCTAssertEqual(transport.writes.filter { $0.0 == OmiGATT.micGain }.count, 2)
        transport.emit(.disconnected("Firmware restart")); transport.emit(.connected(device))
        transport.emit(.characteristics([OmiGATT.audioData, OmiGATT.micGain], primary: true))
        XCTAssertEqual(transport.writes.filter { $0.0 == OmiGATT.micGain }.map(\.1), [Data([7]), Data([7]), Data([7])])
    }
    func testFirmwareRefreshDuringGainIOReappliesAfterReadCompletes() {
        transport.emit(.characteristics([OmiGATT.micGain], primary: false))
        transport.emit(.value(OmiGATT.firmware, Data("3.0.24".utf8)))
        transport.emit(.written(OmiGATT.micGain)); transport.emit(.value(OmiGATT.micGain, Data([7])))
        XCTAssertEqual(transport.writes.filter { $0.0 == OmiGATT.micGain }.map(\.1), [Data([7]), Data([7])])
    }
    func testSleepSaveFailureRetriesWithoutSplittingOrLosingTheSpan() throws {
        persistence.failMicSave = true
        packet(1); clock.advance(3_000)
        XCTAssertNotNil(session.mic.error); XCTAssertTrue(persistence.micSpans.isEmpty)
        persistence.failMicSave = false
        packet(2)
        XCTAssertNil(session.mic.error); XCTAssertEqual(persistence.micSpans.count, 1)
        XCTAssertNotNil(try XCTUnwrap(persistence.micSpans.values.first).end)
    }
    func testMidnightClipsDailyTotalAndDoesNotCountPriorDayEndpoint() throws {
        let day = Calendar.current.startOfDay(for: Date(timeIntervalSince1970: Double(clock.now) / 1000))
        let midnight = UInt64(day.timeIntervalSince1970 * 1000)
        let db = try RecapDatabase(path: ":memory:")
        try MicSleepStore.save(MicSleepSpan(id: "ended", start: midnight - 3_000, end: midnight, observedUntil: midnight), database: db)
        try MicSleepStore.save(MicSleepSpan(id: "crossing", start: midnight - 1_000, end: midnight + 2_000, observedUntil: midnight + 2_000), database: db)
        XCTAssertEqual(try MicSleepStore.spans(database: db, from: midnight, to: midnight + 10_000).map(\.id), ["crossing"])
        persistence.micSpans["crossing"] = MicSleepSpan(id: "crossing", start: midnight - 1_000, end: midnight + 2_000, observedUntil: midnight + 2_000)
        XCTAssertEqual(session.mic.today(at: midnight + 10_000).seconds, 2)
    }
    func testGainSettingPersistsAndSelectionDuringReadIsAppliedAfterRead() {
        transport.emit(.characteristics([OmiGATT.micGain], primary: false))
        session.mic.selectGain(.plus20)
        transport.emit(.written(OmiGATT.micGain)); transport.emit(.value(OmiGATT.micGain, Data([7])))
        XCTAssertEqual(transport.writes.last?.1, Data([8]))
        XCTAssertEqual(MicGain.preferred(defaults), .plus20)
        transport.emit(.written(OmiGATT.micGain)); transport.emit(.operationError(OmiGATT.micGain, "Read not permitted"))
        XCTAssertEqual(session.mic.gainStatus, "Written +20 dB, read-back unavailable")
        XCTAssertEqual(session.state, "Capturing", "a gain error must not stop audio")
    }
    func testGainWriteFailureDoesNotClaimSuccess() {
        transport.emit(.characteristics([OmiGATT.micGain], primary: false))
        transport.emit(.operationError(OmiGATT.micGain, "Write rejected"))
        XCTAssertEqual(session.mic.gainStatus, "Gain write failed: Write rejected")
    }
    func testGainLabelsAreRealDecibelsAndOwnerDefaultIs15() {
        XCTAssertEqual(MicGain.allCases.map(\.label), ["+10 dB", "+15 dB", "+20 dB"])
        XCTAssertEqual(MicGain.preferred(defaults), .plus15)
        defaults.set(99, forKey: MicGain.preference)
        XCTAssertEqual(MicGain.preferred(defaults), .plus15)
    }
    func testClippingBoundaryNegativeFullScaleMinuteResetAndOneLogPerMinute() throws {
        let minute = clock.now / 60_000 * 60_000
        try session.mic.decoded([32_439, -32_439, 0, 32_440, -32_440, .min, .max], at: minute)
        XCTAssertEqual(session.mic.clipping.count, 4)
        try session.mic.decoded(Array(repeating: .max, count: 156), at: minute + 1)
        XCTAssertTrue(persistence.events.filter { $0.kind == "mic_clipping" }.isEmpty)
        try session.mic.decoded([.min], at: minute + 2)
        XCTAssertEqual(persistence.events.filter { $0.kind == "mic_clipping" }.count, 1)
        try session.mic.decoded(Array(repeating: .max, count: 1_000), at: minute + 3)
        XCTAssertEqual(persistence.events.filter { $0.kind == "mic_clipping" }.count, 1)
        XCTAssertEqual(session.mic.clipping.count(at: minute + 60_000), 0)
        try session.mic.decoded(Array(repeating: .max, count: 161), at: minute + 60_000)
        XCTAssertEqual(session.mic.clipping.count, 161)
        XCTAssertEqual(persistence.events.filter { $0.kind == "mic_clipping" }.count, 2)
    }
    func testRealDecodePathCountsSilenceWithoutTreatingItAsClipping() {
        packet(1); clock.advance(20); packet(2); clock.advance(100)
        XCTAssertNotNil(session.mic.clipping.minute, "the real Opus decode path feeds the counter")
        XCTAssertEqual(session.mic.clipping.count, 0)
    }
    func testSleepSurvivesDatabaseReopenAndStaysOffTheDayPage() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("sleep.sqlite").path
        let now = Date(timeIntervalSince1970: Double(clock.now) / 1000)
        let span = MicSleepSpan(id: "one", start: clock.now - 60_000, end: clock.now, observedUntil: clock.now)
        do {
            let db = try RecapDatabase(path: path)
            try MicSleepStore.save(MicSleepSpan(id: span.id, start: span.start, observedUntil: span.start + 1_000), database: db)
            try MicSleepStore.save(span, database: db)
        }
        let reopened = try RecapDatabase(path: path)
        XCTAssertEqual(try MicSleepStore.spans(database: reopened, from: span.start, to: clock.now + 1), [span])
        // GAP1: stored spans stay out of the day page.
        let eastern = TimeZone(identifier: "America/New_York")!
        let page = try DayModel.loadPage(store: ProcessingStore(database: reopened), day: DayLine.dayKey(for: now, timeZone: eastern),
                                         now: now, locale: Locale(identifier: "en_US"), timeZone: eastern)
        XCTAssertFalse(DayPageElement.elements(page).flatMap(\.accessibility).contains { $0.label.hasPrefix("Mic asleep") })
    }
}
