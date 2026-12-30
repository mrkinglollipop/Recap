import XCTest
import GRDB
@testable import Recap

/// Slice L1. Real `CapturePauseStore` on a real `RecapDatabase` file, the real `CaptureSession`; fakes only
/// for the radio (`ScriptedTransport`), frame file I/O where a test is not about the file (`MemoryPersistence`)
/// and time (`ManualScheduler`). Every "kill" drops every object and reopens from the same database file.
private final class PauseRig {
    static let device = UUID(uuidString: "22222222-2222-2222-2222-222222222222")!
    /// Local noon on the scheduler's usual day: every test time stays inside one local day, whole seconds.
    static func localNoon() -> UInt64 {
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        let noon = Calendar.current.date(bySettingHour: 12, minute: 0, second: 0, of: base)!
        return UInt64(noon.timeIntervalSince1970) * 1000
    }
    let directory: URL
    let clock: ManualScheduler
    let defaults: UserDefaults
    let settings: AccountSettings
    let transport = ScriptedTransport()
    let database: RecapDatabase
    let pauses: CapturePauseStore
    let memory: MemoryPersistence?
    let disk: DiskCapturePersistence?
    let session: CaptureSession
    var nextID: UInt16 = 1
    var device: UUID { Self.device }

    /// A fresh rig, or a reopened one when `directory`, `clock` and `defaults` come from a killed rig.
    init(disk useDisk: Bool = false, directory: URL? = nil, clock: ManualScheduler? = nil, defaults: UserDefaults? = nil,
         beforeOpen: ((RecapDatabase) throws -> Void)? = nil) throws {
        let fresh = directory == nil
        self.directory = directory ?? FileManager.default.temporaryDirectory.appendingPathComponent("l1-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: true)
        self.clock = clock ?? { let c = ManualScheduler(); c.now = PauseRig.localNoon(); return c }()
        self.defaults = defaults ?? UserDefaults(suiteName: "L1Tests.\(UUID().uuidString)")!
        if useDisk {
            let disk = try DiskCapturePersistence(directory: self.directory)
            self.disk = disk; memory = nil; database = disk.database
        } else {
            database = try RecapDatabase(path: self.directory.appendingPathComponent("recap.sqlite").path)
            memory = MemoryPersistence(); disk = nil
        }
        try beforeOpen?(database)
        settings = try AccountSettings(database: database)
        pauses = try CapturePauseStore(database: database)
        session = CaptureSession(transport: transport, persistence: (disk as CapturePersistence?) ?? memory!, scheduler: self.clock,
                                 preferences: self.defaults, settings: settings, appState: { "background" }, pauses: pauses)
        session.start(); transport.emit(.power(true))
        if fresh || !self.defaults.bool(forKey: "capture.intent") { session.select(Self.device) }
        transport.emit(.connected(Self.device))
    }

    // MARK: time and live audio
    func to(_ time: UInt64) {
        precondition(time >= clock.now, "rig time only moves forward; set clock.now to move it back")
        if time > clock.now { clock.advance(time - clock.now) }
    }
    /// One single-notification frame arriving at `time`, stored with that stamp when the next one arrives or after 100 ms.
    func live(at time: UInt64, opus: Data = Data([0x98, 1]), skip: UInt16 = 0) {
        to(time); nextID &+= skip
        var data = Data(); data.appendInteger(nextID); data.append(0); data.append(opus); nextID &+= 1
        transport.emit(.value(OmiGATT.audioData, data))
    }
    func settle() { clock.advance(200) }
    var liveStamps: [UInt64] { memory!.live.map(\.arrivalUnixMilliseconds) }

    // MARK: ring
    func storage() {
        transport.emit(.characteristics([OmiGATT.timeWrite, OmiGATT.codec, OmiGATT.audioData, OmiGATT.firmware], primary: true))
        transport.emit(.characteristics([OmiGATT.storageControl], primary: false))
        transport.emit(.value(OmiGATT.firmware, Data("3.0.21".utf8)))
        transport.emit(.subscribed(OmiGATT.storageControl))
    }
    func info(read: UInt64, write: UInt64) {
        var data = Data([2]); data.appendInteger(read, bigEndian: true); data.appendInteger(write, bigEndian: true)
        data.appendInteger(UInt32(1000), bigEndian: true); data.appendInteger(UInt64(0), bigEndian: true); data.appendInteger(UInt16(444), bigEndian: true)
        transport.emit(.value(OmiGATT.storageControl, data))
    }
    func begin(_ start: UInt64, count: UInt32) {
        var data = Data([5]); data.appendInteger(start, bigEndian: true); data.appendInteger(count, bigEndian: true)
        transport.emit(.value(OmiGATT.storageControl, data))
    }
    /// One 444-byte ring record with two frames, stamped with its own whole second.
    func ring(stampedAt milliseconds: UInt64) {
        var data = Data(); data.appendInteger(UInt32(milliseconds / 1000), bigEndian: true)
        data.append(contentsOf: [2, 0x98, 1, 2, 0x98, 2]); data.append(Data(repeating: 0, count: 444 - data.count))
        transport.emit(.value(OmiGATT.storageControl, Data([3]) + data))
    }
    func done(_ next: UInt64) {
        var data = Data([4, 0]); data.appendInteger(next, bigEndian: true); transport.emit(.value(OmiGATT.storageControl, data))
    }
    var advanced: [UInt64] {
        transport.writes.compactMap { write in (0...200).map(UInt64.init).first { write.1 == RingProtocol.advance(to: $0) } }
    }

    // MARK: database
    func rows() throws -> [Row] { try database.queue.read { try Row.fetchAll($0, sql: "SELECT * FROM capture_pause ORDER BY id") } }
    func execute(_ sql: String) throws { try database.queue.write { try $0.execute(sql: sql) } }
    var gapEvents: [CaptureEvent] { memory!.events.filter { $0.kind == "capture_gap" } }
}

final class CapturePauseTests: XCTestCase {
    /// Directories only: holding a rig here would keep it alive through a "kill".
    private var directories: [URL] = []
    override func tearDown() { directories.forEach { try? FileManager.default.removeItem(at: $0) }; directories = [] }
    private func rig(disk: Bool = false, length: CapturePauseLength? = nil) throws -> PauseRig {
        let made = try PauseRig(disk: disk); directories.append(made.directory)
        if let length { made.settings.set(length.rawValue, forKey: CapturePauseLength.preferenceKey) }
        return made
    }
    /// Kill: every object of `old` is dropped; the same database file, clock and preferences reopen.
    private func reopen(_ old: inout PauseRig?, disk: Bool = false, beforeOpen: ((RecapDatabase) throws -> Void)? = nil) throws -> PauseRig {
        let directory = old!.directory, clock = old!.clock, defaults = old!.defaults
        old = nil
        return try PauseRig(disk: disk, directory: directory, clock: clock, defaults: defaults, beforeOpen: beforeOpen)
    }

    // MARK: LIVE1

    /// The production path (real pause table with an earlier, resumed pause; real disk store): a 50 fps CV1
    /// stream after Resume reads about 50 frames per second and a last packet under a second old.
    func testRealisticStreamAfterResumeReadsFiftyFramesPerSecondOnDisk() throws {
        let r = try rig(disk: true)
        r.transport.emit(.characteristics([OmiGATT.timeWrite, OmiGATT.codec, OmiGATT.audioData], primary: true))
        r.transport.emit(.subscribed(OmiGATT.audioData))
        let start = r.clock.now
        XCTAssertTrue(r.session.pause(source: .app)); r.to(start + 5_000); XCTAssertTrue(r.session.resume(source: .app))
        let opus = Data([0x78]) + Data(repeating: 0x5a, count: 79)
        var fps: [Int] = [], ages: [UInt64] = []
        for frame in 0..<500 {
            r.live(at: start + 5_000 + UInt64(frame) * 20, opus: opus)
            if frame % 50 == 49 { fps.append(r.session.fps); ages.append(r.clock.now - (r.session.lastPacket ?? 0)) }
        }
        XCTAssertEqual(fps.count, 10)
        for value in fps { XCTAssertTrue((45...55).contains(value), "fps \(value)") }
        for age in ages { XCTAssertLessThan(age, 1000) }
        XCTAssertEqual(r.session.gapCount, 0)
    }

    // MARK: half-open edges

    /// Catches an off-by-one at either edge or a wrong margin: [start, end) for live, [start-10 s, end+10 s) for ring.
    func testPredicatesAreHalfOpenAndOnlyRingIsWidened() {
        let closed = CapturePauseInterval(id: 1, start: 100_000, deadline: 200_000, resumedAt: nil, source: .app)
        XCTAssertEqual([99_999, 100_000, 199_999, 200_000].map(closed.dropsLive), [false, true, true, false])
        XCTAssertEqual([89_999, 90_000, 209_999, 210_000].map { closed.dropsRingRecord(stampedAt: $0) }, [false, true, true, false])
        let resumedEarly = CapturePauseInterval(id: 2, start: 100_000, deadline: 200_000, resumedAt: 150_000, source: .app)
        XCTAssertEqual(resumedEarly.end, 150_000)
        let resumedLate = CapturePauseInterval(id: 3, start: 100_000, deadline: 200_000, resumedAt: 250_000, source: .control)
        XCTAssertEqual(resumedLate.end, 200_000, "the deadline wins over a later resume")
        let open = CapturePauseInterval(id: 4, start: 100_000, deadline: nil, resumedAt: nil, source: .app)
        XCTAssertEqual([99_999, 100_000, UInt64.max].map(open.dropsLive), [false, true, true])
        XCTAssertEqual([89_999, 90_000, UInt64.max].map { open.dropsRingRecord(stampedAt: $0) }, [false, true, true])
        let nearZero = CapturePauseInterval(id: 5, start: 5_000, deadline: 6_000, resumedAt: nil, source: .app)
        XCTAssertTrue(nearZero.dropsRingRecord(stampedAt: 0), "the low margin clamps at zero instead of wrapping")
        XCTAssertFalse(closed.isOpen(at: 200_000)); XCTAssertTrue(closed.isOpen(at: 199_999))
        XCTAssertFalse(resumedEarly.isOpen(at: 120_000))
    }
    /// Catches a session that drops before the tap or keeps a frame at the deadline's last millisecond.
    func testLiveEdgesAtOneMillisecondForADeadlineEnd() throws {
        let r = try rig(length: .fifteenMinutes)
        let start = r.clock.now + 5_000, end = start + 900_000
        r.live(at: start - 1); r.to(start); XCTAssertTrue(r.session.pause(source: .app))
        r.live(at: start); r.live(at: end - 1); r.live(at: end); r.settle()
        XCTAssertEqual(r.liveStamps, [start - 1, end])
    }
    /// Catches a resume that does not end the drop at its own millisecond, and a frame held across Resume that is kept.
    func testLiveEdgesAtOneMillisecondForAResumeBeforeTheDeadline() throws {
        let r = try rig(length: .oneHour)
        let start = r.clock.now + 5_000, end = start + 30_000
        r.live(at: start - 1); r.to(start); r.session.pause(source: .app)
        r.live(at: start); r.live(at: end - 1); r.to(end); XCTAssertTrue(r.session.resume(source: .app))
        r.live(at: end); r.settle()
        XCTAssertEqual(r.liveStamps, [start - 1, end], "the frame held from end-1 is stored after Resume and still dropped")
        XCTAssertEqual(try r.rows().first?["resumed_at"] as Int64?, Int64(end))
    }
    /// Catches a store that trusts a resume later than the deadline: the app never writes one, so the row is hand-made.
    func testLiveEdgesForAHandInsertedResumeAfterTheDeadlineUseTheDeadline() throws {
        var old: PauseRig? = try rig()
        let start = old!.clock.now + 5_000, deadline = start + 60_000
        try old!.execute("INSERT INTO capture_pause(start_time,end_time,resumed_at,source) VALUES(\(start),\(deadline),\(deadline + 30_000),'control')")
        let s = try reopen(&old)
        s.live(at: start - 1); s.live(at: start); s.live(at: deadline - 1); s.live(at: deadline); s.settle()
        XCTAssertEqual(s.liveStamps, [start - 1, deadline])
    }
    /// Catches an "until I resume" pause that ends by itself.
    func testLiveEdgesForAnOpenUntilResumePause() throws {
        let r = try rig(length: .untilResume)
        let start = r.clock.now + 5_000
        r.live(at: start - 1); r.to(start); r.session.pause(source: .app)
        r.live(at: start); r.live(at: start + 3 * 86_400_000); r.settle()
        XCTAssertEqual(r.liveStamps, [start - 1])
        XCTAssertEqual(r.session.pauseStatus(at: r.clock.now), .pausedUntilResumed)
    }

    // MARK: dropped frames are not counted or treated as gaps

    /// Catches a drop that still bumps counters, freezes nothing, or keeps a timer; and a lastPacket that never thaws.
    func testDroppedFramesChangeNoCounterAndLastPacketMovesAgainAtTheDeadline() throws {
        let r = try rig(length: .fifteenMinutes)
        for step in 0..<5 { r.live(at: r.clock.now + 20 * UInt64(step == 0 ? 0 : 1)) }
        r.settle()
        let start = r.clock.now
        let frames = r.session.framesToday, gaps = r.session.gapCount, longest = r.session.longestGap, last = r.session.lastPacket
        let stored = r.memory!.live.count
        r.session.pause(source: .app)
        for step in 1...200 { r.live(at: start + UInt64(step) * 20) }
        r.settle(); r.clock.advance(2_000)
        XCTAssertEqual(r.session.framesToday, frames); XCTAssertEqual(r.session.gapCount, gaps)
        XCTAssertEqual(r.session.longestGap, longest); XCTAssertEqual(r.session.lastPacket, last)
        XCTAssertEqual(r.session.fps, 0); XCTAssertEqual(r.memory!.live.count, stored)
        XCTAssertTrue(r.gapEvents.isEmpty)
        let deadline = start + 900_000
        r.live(at: deadline - 1); XCTAssertEqual(r.session.lastPacket, last, "still frozen at the last millisecond")
        r.live(at: deadline); XCTAssertEqual(r.session.lastPacket, deadline, "moves again at the deadline with no timer")
        r.live(at: deadline + 20); r.settle()
        XCTAssertEqual(r.session.framesToday, frames + 2)
    }
    /// Catches loss accounting that runs on paused notifications.
    func testMissingNotificationsWhilePausedAreNotAGap() throws {
        let r = try rig()
        r.live(at: r.clock.now); r.settle(); r.session.pause(source: .app)
        r.live(at: r.clock.now + 20); r.live(at: r.clock.now + 20, skip: 7); r.live(at: r.clock.now + 20, skip: 3); r.settle()
        XCTAssertEqual(r.session.gapCount, 0); XCTAssertTrue(r.gapEvents.isEmpty)
        r.session.resume(source: .app)
        r.live(at: r.clock.now + 20, skip: 2); r.settle()
        XCTAssertEqual(r.session.gapCount, 1, "outside a pause the same loss is still a gap")
    }
    /// Catches a chosen pause counted as lost audio when the link also dropped.
    func testDisconnectInsideAPauseIsNoGapAndThirtySecondsPastTheEndCountsThirty() throws {
        let inside = try rig(length: .fifteenMinutes)
        let start = inside.clock.now
        inside.session.pause(source: .app); inside.to(start + 1_000); inside.transport.linkEnded()
        inside.to(start + 600_000); inside.transport.emit(.connected(inside.device))
        XCTAssertEqual(inside.session.gapCount, 0); XCTAssertTrue(inside.gapEvents.isEmpty)

        let past = try rig(length: .fifteenMinutes)
        let begin = past.clock.now, end = begin + 900_000
        past.session.pause(source: .app); past.to(begin + 1_000); past.transport.linkEnded()
        past.to(end + 30_000); past.transport.emit(.connected(past.device))
        XCTAssertEqual(past.session.gapCount, 1); XCTAssertEqual(past.session.longestGap, 30)
        XCTAssertEqual(past.gapEvents.map(\.detail), ["Disconnected for 30.0 seconds"])
    }
    /// Catches the disconnect start living only in the killed CaptureSession object.
    func testDisconnectStartSurvivesProcessDeathAndIsClearedAfterReconnect() throws {
        var old: PauseRig? = try rig()
        let disconnectedAt = old!.clock.now
        old!.transport.linkEnded()
        old!.to(disconnectedAt + 30_000)

        let restored = try reopen(&old)
        XCTAssertEqual(restored.session.gapCount, 1)
        XCTAssertEqual(restored.session.longestGap, 30)
        XCTAssertEqual(restored.gapEvents.map(\.detail), ["Disconnected for 30.0 seconds"])

        var connected: PauseRig? = restored
        let reopened = try reopen(&connected)
        XCTAssertEqual(reopened.session.gapCount, 1, "the consumed disconnect must not be counted a second time")
    }

    /// Catches an audio re-subscription retaining the old notification ID and rejecting a restarted stream.
    func testAudioResubscribeAcceptsRestartedNotificationIDsImmediately() throws {
        let r = try rig()
        r.nextID = 20_000
        r.live(at: r.clock.now)
        r.settle()
        XCTAssertEqual(r.liveStamps.count, 1)

        r.transport.emit(.subscribed(OmiGATT.audioData))
        r.nextID = 0
        r.live(at: r.clock.now + 20)
        r.settle()
        XCTAssertEqual(r.liveStamps.count, 2)
        XCTAssertEqual(r.session.gapCount, 0)
    }

    /// Catches the held frame thrown away when audio is re-subscribed mid-stream. A restored link streams
    /// before discovery, then legacy firmware re-subscribes audioData with the counter still running.
    func testAudioResubscribeDoesNotPersistAnUnprovenCompleteFrame() throws {
        let r = try rig()
        let start = r.clock.now
        r.live(at: start)
        r.transport.emit(.subscribed(OmiGATT.audioData))
        r.live(at: start + 20)
        r.settle()
        XCTAssertEqual(r.liveStamps, [start + 20], "a subscription callback is not a protocol frame boundary")
        XCTAssertEqual(r.session.gapCount, 0)
    }
    /// Catches a short pause read back as packet loss: CaptureFileReader would log a gap, and the decoder would
    /// conceal across it with frames that can reproduce earlier speech.
    func testShortPauseOnDiskHasNoCaptureGapAndNoConcealedFrameInsideIt() throws {
        let speech = try Self.speechFrames()
        var r: PauseRig? = try rig(disk: true)
        let base = r!.clock.now, pauseAt = base + 1_000, resumeAt = pauseAt + 1_500
        var index = 0
        func next() -> Data { defer { index += 1 }; return speech[index % speech.count] }
        for step in 0..<50 { r!.live(at: base + UInt64(step) * 20, opus: next()) }
        r!.to(pauseAt); XCTAssertTrue(r!.session.pause(source: .app))
        for step in 0..<75 { r!.live(at: pauseAt + UInt64(step) * 20, opus: next()) }
        r!.to(resumeAt); XCTAssertTrue(r!.session.resume(source: .app))
        for step in 0..<50 { r!.live(at: resumeAt + UInt64(step) * 20, opus: next()) }
        r!.settle()
        let live = r!.directory.appendingPathComponent("audio/live")
        r = nil
        let files = try FileManager.default.contentsOfDirectory(at: live, includingPropertiesForKeys: nil).filter { $0.pathExtension == "opuslog" }
        XCTAssertEqual(files.count, 1, "a 1.5 s pause stays inside one file")
        var stamps: [UInt64] = [], streams: Set<UInt64> = []
        for file in files {
            let reader = try CaptureFileReader(url: file)
            while let frame = try reader.next() { stamps.append(frame.arrivalUnixMilliseconds); streams.insert(frame.streamID) }
            XCTAssertEqual(reader.gaps, [], "a pause is not packet loss")
            var walls: [UInt64] = []
            let audio = try SegmentAudioReader(url: file)
            while let frame = try audio.next() { walls.append(frame.wallMilliseconds) }
            XCTAssertEqual(walls.count, 100, "no synthesized frames")
            XCTAssertFalse(walls.contains { $0 >= pauseAt && $0 < resumeAt })
        }
        XCTAssertEqual(stamps.count, 100); XCTAssertFalse(stamps.contains { $0 >= pauseAt && $0 < resumeAt })
        XCTAssertEqual(streams.count, 2)
    }

    // MARK: deadline with no timer

    /// Catches a pause that schedules its own end: the deadline must hold with the clock jumped and no task run.
    func testDeadlineNeedsNoTimer() throws {
        let r = try rig(length: .fifteenMinutes)
        r.live(at: r.clock.now); r.settle()
        let start = r.clock.now, tasks = r.clock.tasks.count
        XCTAssertTrue(r.session.pause(source: .app))
        XCTAssertEqual(r.clock.tasks.count, tasks, "pause adds no scheduler task")
        let deadline = start + 900_000
        r.clock.now = deadline // jump straight there: no task runs
        XCTAssertEqual(r.session.pauseStatus(at: r.clock.now), .recording)
        let stored = r.memory!.live.count
        r.live(at: deadline); r.clock.now = deadline + 20; r.live(at: deadline + 20)
        XCTAssertEqual(r.memory!.live.count, stored + 1); XCTAssertEqual(r.memory!.live.last?.arrivalUnixMilliseconds, deadline)
    }

    // MARK: ring records

    /// A "Don't record while the pendant is charging" rule, attached and started. The caller keeps it (the session's
    /// reference is weak).
    private func chargingRules(_ r: PauseRig) -> RecordingRuleController {
        let store = RecordingRuleStore(defaults: r.defaults)
        if store.rules.isEmpty {
            store.save(RecordingRule(trigger: RuleTrigger(thing: .pendantCharging, moment: .while), actions: [.dontRecord]))
        }
        let rules = RecordingRuleController(store: store, target: r.session, calendarSource: nil, places: nil,
                                            scheduler: r.clock, defaults: r.defaults)
        r.session.rules = rules; rules.start()
        return rules
    }
    /// Hunt 3 REC-1: the app slept past the end of a Don't Record window, and a status read on opening (Home, the
    /// pendant icon) came before the pendant reconnected. The read must not raise the pause's high-water mark to now
    /// ahead of the missed end edge, or audio the pendant recorded after the window is dropped at the next sync.
    func testStatusReadAfterSleepingPastARuleWindowKeepsAudioFromAfterTheWindow() throws {
        let r = try rig(length: .untilResume)
        let noon = r.clock.now
        let store = RecordingRuleStore(defaults: r.defaults)
        store.save(RecordingRule(trigger: RuleTrigger(thing: .time(TimeWindowRule(weekdays: Set(1...7), start: 11 * 60, end: 13 * 60)),
                                                      moment: .while), actions: [.dontRecord]))
        let rules = RecordingRuleController(store: store, target: r.session, calendarSource: nil, places: nil,
                                            scheduler: r.clock, defaults: r.defaults)
        r.session.rules = rules; rules.start()
        XCTAssertEqual(r.session.pauseStatus(at: noon), .pausedUntilResumed)
        let windowEnd = noon + 3_600_000
        r.transport.emit(.disconnected("range", requested: false))
        // Suspended (no timer runs) past 13:00; the owner opens Recap at 15:00 and Home reads the status first.
        r.clock.now = noon + 3 * 3_600_000
        _ = r.session.pauseStatus(at: r.clock.now)
        r.transport.emit(.connected(r.device)); r.storage()
        r.info(read: 4, write: 6); r.begin(4, count: 2)
        r.ring(stampedAt: windowEnd - 60_000) // Inside the window: dropped.
        r.ring(stampedAt: windowEnd + 60_000) // After it: kept.
        r.done(6)
        XCTAssertEqual(r.memory!.ring.map(\.arrivalUnixMilliseconds), [windowEnd + 60_000, windowEnd + 60_020])
        withExtendedLifetime(rules) {}
    }
    private func charging(_ r: PauseRig, _ on: Bool) { r.transport.emit(.value(OmiGATT.chargingStatus, Data([on ? 1 : 0]))) }

    /// #443 H1: the charging rule's pause stays open while the pendant is out of reach (a lost link is no evidence it
    /// left the charger), but the app cannot see an unplug then. Audio recorded while it saw the pendant docked is
    /// dropped when it syncs; audio from while it could not see is kept, though the pause still covers it.
    func testChargingPauseDropsDockedAudioItSawButKeepsAudioFromWhileOutOfReach() throws {
        let r = try rig(length: .untilResume)
        let rules = chargingRules(r)
        let dockedAt = r.clock.now
        charging(r, true)
        XCTAssertEqual(r.session.pauseStatus(at: dockedAt), .pausedUntilResumed)
        r.to(dockedAt + 30_000)
        r.transport.emit(.disconnected("range", requested: false)); let lost = r.clock.now
        r.to(lost + 120_000)
        XCTAssertEqual(r.session.pauseStatus(at: r.clock.now), .pausedUntilResumed, "the pause itself is unchanged")
        r.transport.emit(.connected(r.device)); r.storage()
        r.info(read: 4, write: 6); r.begin(4, count: 2)
        r.ring(stampedAt: dockedAt + 15_000) // Seen on the charger.
        r.ring(stampedAt: lost + 60_000) // Out of reach: an unplug then would not have been seen.
        r.done(6)
        XCTAssertEqual(r.memory!.ring.map(\.arrivalUnixMilliseconds), [lost + 60_000, lost + 60_020])
        let drops = r.memory!.events.filter { $0.kind == "ring_paused_audio_dropped" }
        XCTAssertEqual(drops.map(\.detail), ["Dropped 2 frames (0.04 seconds) recorded while paused"])
        // Seen again: a report on this connection that it is still docked.
        let seenAgain = r.clock.now
        charging(r, true)
        r.info(read: 6, write: 7); r.begin(6, count: 1); r.ring(stampedAt: seenAgain + 10_000); r.done(7)
        XCTAssertEqual(r.memory!.ring.count, 2, "docked audio the app saw is dropped again")
        withExtendedLifetime(rules) {}
    }
    /// #443 H1 after a relaunch: what the app saw before it was killed is still dropped; what came after the last time it
    /// wrote down that it saw the pendant docked is kept. A manual pause is not affected by any of this.
    /// Bugbot on #493: a range is seen only when one stretch covers both ends, in either order; a pendant stamp can be
    /// earlier than the phone time it is compared with, and the live stretch must not cover a time before it began.
    func testChargingSightCoversARangeOnlyInsideOneStretchInEitherOrder() {
        let defaults = UserDefaults(suiteName: "ChargingSight.\(UUID().uuidString)")!
        var sight = ChargingSight(preferences: defaults)
        sight.reported(at: 1_000); sight.lost(at: 2_000)
        sight.reported(at: 5_000)
        XCTAssertTrue(sight.saw(from: 1_500, through: 1_200))
        XCTAssertFalse(sight.saw(from: 1_500, through: 2_500), "the gap between stretches was not seen")
        XCTAssertTrue(sight.saw(from: 9_000, through: 6_000), "the live stretch runs on")
        XCTAssertFalse(sight.saw(from: 6_000, through: 4_000), "a stamp before the live stretch began was not seen")
        let reopened = ChargingSight(preferences: defaults)
        XCTAssertTrue(reopened.saw(from: 1_000, through: 2_000))
        XCTAssertFalse(reopened.saw(from: 5_000, through: 6_000), "after a relaunch only what was written down counts")
    }
    func testChargingPauseAfterARelaunchKeepsWhatTheAppCouldNotSee() throws {
        var r: PauseRig? = try rig(length: .untilResume)
        var rules: RecordingRuleController? = chargingRules(r!)
        let dockedAt = r!.clock.now
        charging(r!, true)
        r!.to(dockedAt + 75_000); r!.transport.emit(.value(OmiGATT.battery, Data([80]))) // A wake while seen.
        let killedAt = r!.clock.now
        rules = nil
        r!.clock.now = killedAt + 120_000 // Relaunched two minutes later; nothing ran meanwhile.
        r = try reopen(&r)
        rules = chargingRules(r!)
        r!.storage(); r!.info(read: 4, write: 6); r!.begin(4, count: 2)
        r!.ring(stampedAt: dockedAt + 60_000) // Seen before the kill.
        r!.ring(stampedAt: killedAt + 60_000) // Not running: not seen.
        r!.done(6)
        XCTAssertEqual(r!.memory!.ring.map(\.arrivalUnixMilliseconds), [killedAt + 60_000, killedAt + 60_020])
        XCTAssertTrue(r!.session.pause(source: .app))
        let paused = r!.clock.now
        r!.info(read: 6, write: 7); r!.begin(6, count: 1); r!.ring(stampedAt: paused + 30_000); r!.done(7)
        XCTAssertEqual(r!.memory!.ring.count, 2, "the owner's own pause drops everything in it, seen or not")
        withExtendedLifetime(rules) {}
    }
    /// Catches a ring read that keeps paused audio inside the margin, keeps the cursor back, or counts discarded frames.
    func testRingRecordsInsideTheMarginAreDiscardedAndTheCursorAdvances() throws {
        let r = try rig(length: .fifteenMinutes)
        let start = r.clock.now, end = start + 900_000
        r.session.pause(source: .app); r.to(end + 60_000)
        r.storage(); r.info(read: 4, write: 11); r.begin(4, count: 7)
        let frames = r.session.framesToday
        for stamp in [start - 11_000, start - 10_000, start + 5_000, end - 1_000, end + 9_000, end + 10_000, end + 20_000] { r.ring(stampedAt: stamp) }
        r.done(11)
        XCTAssertEqual(r.memory!.ring.map(\.arrivalUnixMilliseconds), [start - 11_000, start - 10_980, end + 10_000, end + 10_020, end + 20_000, end + 20_020])
        XCTAssertEqual(r.memory!.cursors[r.device], 11); XCTAssertEqual(r.advanced, [11])
        XCTAssertEqual(r.session.framesToday, frames + 6, "only kept frames are counted")
        let drops = r.memory!.events.filter { $0.kind == "ring_paused_audio_dropped" }
        XCTAssertEqual(drops.count, 1, "one sync emits one summary line for its paused audio")
        XCTAssertEqual(drops.first?.detail, "Dropped 8 frames (0.16 seconds) recorded while paused")
    }
    /// Catches a ring clock carried through discarded records, and the all-discarded read's counting and advance.
    func testOpenPauseDiscardsEveryRecordFromStartMinusTenSecondsAndCountsNothing() throws {
        let r = try rig(length: .untilResume)
        let start = r.clock.now
        r.session.pause(source: .app); r.to(start + 3_600_000)
        r.storage(); r.info(read: 4, write: 8); r.begin(4, count: 4)
        let frames = r.session.framesToday
        for stamp in [start - 10_000, start, start + 1_800_000, start + 3_000_000] { r.ring(stampedAt: stamp) }
        r.done(8)
        XCTAssertTrue(r.memory!.ring.isEmpty); XCTAssertEqual(r.memory!.cursors[r.device], 8); XCTAssertEqual(r.advanced, [8])
        XCTAssertEqual(r.session.framesToday, frames); XCTAssertEqual(r.session.gapCount, 0)
        r.info(read: 8, write: 9); r.begin(8, count: 1); r.ring(stampedAt: start - 11_000); r.done(9)
        XCTAssertEqual(r.memory!.ring.map(\.arrivalUnixMilliseconds), [start - 11_000, start - 10_980])
    }
    /// Catches discarded records that stop counting toward the 32-record durable flush.
    func testFortyRecordsAllInsideAPauseStillFlushTheCursorAt32() throws {
        let r = try rig(length: .untilResume)
        let start = r.clock.now
        r.session.pause(source: .app); r.to(start + 120_000)
        r.storage(); r.info(read: 4, write: 44); r.begin(4, count: 40); r.memory!.operations.removeAll()
        for second in 0..<31 { r.ring(stampedAt: start + UInt64(second) * 1000) }
        XCTAssertEqual(r.memory!.cursors[r.device], 4)
        r.ring(stampedAt: start + 31_000)
        XCTAssertEqual(r.memory!.cursors[r.device], 36); XCTAssertEqual(r.memory!.operations, ["flush", "cursor:36"])
        for second in 32..<40 { r.ring(stampedAt: start + UInt64(second) * 1000) }
        r.done(44)
        XCTAssertEqual(r.memory!.cursors[r.device], 44); XCTAssertEqual(r.advanced, [44]); XCTAssertTrue(r.memory!.ring.isEmpty)
    }

    // MARK: 119 s and 121 s, with no builder change

    /// Catches a pause that feeds the builder (R95): 119 s must join and 121 s must split by the 120 s rule alone,
    /// in either arrival order.
    func testPauseOf119sGivesOneConversationAnd121sTwo() throws {
        for (seconds, expected) in [(UInt64(119), [["a", "b"]]), (UInt64(121), [["a"], ["b"]])] {
            let (a, b) = try chunksAroundPause(of: seconds * 1000)
            XCTAssertLessThanOrEqual(abs((b.0 - a.1) - Int64(seconds * 1000)), 100, "timing slipped before the builder ran")
            XCTAssertEqual(try conversations(a, b, closeFirst: false), expected, "\(seconds) s")
            XCTAssertEqual(try conversations(a, b, closeFirst: true), expected, "\(seconds) s, first conversation closed first")
        }
    }
    private func chunksAroundPause(of pause: UInt64) throws -> ((Int64, Int64), (Int64, Int64)) {
        let speech = try Self.speechFrames()
        var r: PauseRig? = try rig(disk: true)
        let base = r!.clock.now, pauseAt = base + 2_000, resumeAt = pauseAt + pause
        var index = 0
        func next() -> Data { defer { index += 1 }; return speech[index % speech.count] }
        for step in 0..<100 { r!.live(at: base + UInt64(step) * 20, opus: next()) }
        r!.to(pauseAt); XCTAssertTrue(r!.session.pause(source: .app))
        var time = pauseAt
        while time < resumeAt { r!.live(at: time, opus: next()); time += 20 }
        r!.to(resumeAt); XCTAssertTrue(r!.session.resume(source: .app))
        for step in 0..<100 { r!.live(at: resumeAt + UInt64(step) * 20, opus: next()) }
        r!.settle()
        let live = r!.directory.appendingPathComponent("audio/live")
        r = nil
        var stamps: [UInt64] = []
        for file in try FileManager.default.contentsOfDirectory(at: live, includingPropertiesForKeys: nil) where file.pathExtension == "opuslog" {
            let reader = try CaptureFileReader(url: file)
            while let frame = try reader.next() { stamps.append(frame.arrivalUnixMilliseconds) }
        }
        stamps.sort()
        let before = stamps.filter { $0 < resumeAt }, after = stamps.filter { $0 >= resumeAt }
        XCTAssertEqual(before.count, 100); XCTAssertEqual(after.count, 100); XCTAssertEqual(after.first, resumeAt)
        return ((Int64(before.first!), Int64(before.last! + 20)), (Int64(after.first!), Int64(after.last! + 20)))
    }
    /// The insert pattern of `BuilderFixture.chunk`: a `segment` with a uid, the chunk in REAL seconds, the outbox in ms.
    private func conversations(_ a: (Int64, Int64), _ b: (Int64, Int64), closeFirst: Bool) throws -> [[String]] {
        let database = try RecapDatabase(path: ":memory:")
        var now: Int64 = 0
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let store = ProcessingStore(database: database, calendar: calendar, now: { now }, makeUID: { UUID().uuidString.lowercased() })
        let builder = ConversationBuilder(store: store, coverage: { _ in nil }, now: { now },
                                          settings: { ConversationBuilder.JobSettings(provider: "xai", model: "grok-4.7", effort: "low") })
        func chunk(_ label: String, _ span: (Int64, Int64)) throws {
            try database.queue.write { db in
                try db.execute(sql: "INSERT OR IGNORE INTO segment(id,start_time,uid) VALUES(1,0.0,'00000000-0000-0000-0000-000000000001')")
                try db.execute(sql: "INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine) VALUES(1,?,?,?,'fixture')",
                               arguments: [Double(span.0) / 1000, Double(span.1) / 1000, label])
                try db.execute(sql: "INSERT INTO transcript_change(segment_id,kind,start_time,end_time,words_changed,created_at) VALUES(1,'added',?,?,1,?)",
                               arguments: [span.0, span.1, span.0])
            }
        }
        try chunk("a", a)
        if closeFirst {
            now = a.1 + 120_001; _ = try builder.drain()
            XCTAssertEqual(try database.queue.read { try String.fetchAll($0, sql: "SELECT state FROM conversation") }, ["closed"])
        }
        try chunk("b", b)
        now = b.1 + 600_000; _ = try builder.drain()
        return try database.queue.read { db in
            try Row.fetchAll(db, sql: "SELECT start_time,end_time FROM conversation WHERE state!='merged' ORDER BY start_time,id").map { conv in
                try String.fetchAll(db, sql: "SELECT text FROM transcript_chunk WHERE CAST(round(start_time*1000) AS INTEGER) BETWEEN ? AND ? ORDER BY text",
                                    arguments: [conv["start_time"] as Int64, conv["end_time"] as Int64])
            }
        }
    }

    // MARK: surviving a kill

    /// Catches a pause kept only in memory.
    func testOpenPauseSurvivesAKillWithTheSameDeadline() throws {
        var old: PauseRig? = try rig(length: .fourHours)
        let start = old!.clock.now
        XCTAssertTrue(old!.session.pause(source: .app))
        let r = try reopen(&old)
        XCTAssertEqual(r.pauses.openPause(at: r.clock.now)?.deadline, start + 14_400_000)
        XCTAssertEqual(r.session.pauseStatus(at: r.clock.now), .pausedUntil(start + 14_400_000))
        r.live(at: start + 1_000); r.live(at: start + 1_020); r.settle()
        XCTAssertTrue(r.memory!.live.isEmpty)
    }
    /// Catches a drop that starts before the insert commits: a failed insert must leave nothing that pauses after a kill.
    func testKillAfterTheInsertCommitDropsAndKillBeforeItRecords() throws {
        var committed: PauseRig? = try rig()
        let start = committed!.clock.now
        committed!.session.pause(source: .app)
        let after = try reopen(&committed)
        after.live(at: start + 500); after.settle(); XCTAssertTrue(after.memory!.live.isEmpty)

        var failed: PauseRig? = try rig()
        try failed!.execute("CREATE TEMP TRIGGER l1_no_insert BEFORE INSERT ON capture_pause BEGIN SELECT RAISE(ABORT, 'disk full'); END")
        let begin = failed!.clock.now
        XCTAssertFalse(failed!.session.pause(source: .app))
        let again = try reopen(&failed)
        XCTAssertTrue(try again.rows().isEmpty)
        again.live(at: begin + 500); again.settle(); XCTAssertEqual(again.liveStamps, [begin + 500])
    }
    /// Catches a replay after a kill that re-imports paused ring audio: the pendant's read pointer is behind the saved
    /// cursor, so the same records come again and must not be stored (records the phone already handled are skipped,
    /// the rest of the pause is discarded again).
    func testKillDuringARingReadInsideAPauseReplaysWithoutAppending() throws {
        var old: PauseRig? = try rig(disk: true, length: .untilResume)
        let start = old!.clock.now
        old!.session.pause(source: .app); old!.to(start + 120_000)
        old!.storage(); old!.info(read: 4, write: 44); old!.begin(4, count: 40)
        for second in 0..<33 { old!.ring(stampedAt: start + UInt64(second) * 1000) }
        XCTAssertEqual(try old!.disk!.cursor(for: PauseRig.device), 36)
        let r = try reopen(&old, disk: true)
        r.storage(); r.info(read: 4, write: 44)
        XCTAssertEqual(r.transport.writes.last?.1, RingProtocol.read(start: 4, count: 40), "the replay starts at the pendant's read pointer")
        XCTAssertEqual(try r.disk!.cursor(for: PauseRig.device), 36, "what the phone already handled stays handled")
        r.begin(4, count: 40)
        for second in 0..<40 { r.ring(stampedAt: start + UInt64(second) * 1000) }
        r.done(44)
        XCTAssertEqual(r.advanced, [44]); XCTAssertEqual(try r.disk!.cursor(for: PauseRig.device), 44)
        let ring = r.directory.appendingPathComponent("audio/ring")
        var frames = 0
        for file in try FileManager.default.contentsOfDirectory(at: ring, includingPropertiesForKeys: nil) where file.pathExtension == "opuslog" {
            let reader = try CaptureFileReader(url: file); while try reader.next() != nil { frames += 1 }
        }
        XCTAssertEqual(frames, 0)
    }
    /// Catches a resume that a kill forgets.
    func testKillRightAfterTheResumeCommitRecordsAgain() throws {
        var old: PauseRig? = try rig(length: .untilResume)
        let start = old!.clock.now
        old!.session.pause(source: .app); old!.to(start + 10_000); old!.session.resume(source: .app)
        let r = try reopen(&old)
        XCTAssertEqual(r.session.pauseStatus(at: r.clock.now), .recording)
        r.live(at: start + 10_000); r.settle(); XCTAssertEqual(r.liveStamps, [start + 10_000])
    }

    // MARK: decision 3: a write commits before the drop starts or stops

    /// Catches a screen or a drop that runs ahead of a failed insert.
    func testPauseInsertFailureKeepsRecordingAndShowsTheError() throws {
        let r = try rig()
        try r.execute("CREATE TEMP TRIGGER l1_no_insert BEFORE INSERT ON capture_pause BEGIN SELECT RAISE(ABORT, 'disk full'); END")
        let revision = r.session.pauseRevision
        XCTAssertFalse(r.session.pause(source: .app))
        XCTAssertEqual(r.session.pauseStatus(at: r.clock.now), .recording); XCTAssertEqual(r.session.pauseRevision, revision)
        XCTAssertTrue(r.session.pauseOutcome?.text.contains("still recording") == true)
        r.live(at: r.clock.now); r.settle(); XCTAssertEqual(r.memory!.live.count, 1)
        XCTAssertTrue(try r.rows().isEmpty)
    }
    /// Catches a resume shown or applied before its update commits.
    func testResumeUpdateFailureStaysPausedAndKeepsDropping() throws {
        let r = try rig(length: .untilResume)
        r.session.pause(source: .app)
        try r.execute("CREATE TEMP TRIGGER l1_no_update BEFORE UPDATE ON capture_pause BEGIN SELECT RAISE(ABORT, 'disk full'); END")
        r.to(r.clock.now + 5_000)
        XCTAssertFalse(r.session.resume(source: .app))
        XCTAssertEqual(r.session.pauseStatus(at: r.clock.now), .pausedUntilResumed)
        XCTAssertTrue(r.session.pauseOutcome?.text.contains("still paused") == true)
        r.live(at: r.clock.now); r.settle(); XCTAssertTrue(r.memory!.live.isEmpty)
        XCTAssertNil(try r.rows().first?["resumed_at"] as Int64?)
        try r.execute("DROP TRIGGER l1_no_update")
        XCTAssertTrue(r.session.resume(source: .app)); XCTAssertNil(r.session.pauseOutcome)
    }
    /// Catches a backward phone clock that trips the CHECK and leaves the pause stuck (decision 9).
    func testResumeAfterTheClockMovedBackwardPastTheStartStillEndsThePause() throws {
        let r = try rig(length: .untilResume)
        let start = r.clock.now
        r.session.pause(source: .app)
        r.clock.now = start - 60_000
        XCTAssertTrue(r.session.resume(source: .app))
        XCTAssertEqual(try r.rows().first?["resumed_at"] as Int64?, Int64(start))
        XCTAssertNil(r.pauses.openPause(at: start + 1)); XCTAssertNil(r.pauses.openPause(at: start - 60_000))
        r.clock.now = start + 5_000; r.live(at: start + 5_000); r.settle()
        XCTAssertEqual(r.liveStamps, [start + 5_000])
    }

    // MARK: fix 1

    /// Catches a backward clock step that records through an open pause: start 15:00, clock stepped back to
    /// 14:52. The drop, the status and the sheet must all stay paused, and Resume must still end it at the start.
    func testABackwardClockStepBehindAnOpenPauseStillDropsAndShowsPaused() throws {
        let r = try rig(length: .oneHour)
        r.live(at: r.clock.now); r.settle()
        let start = r.clock.now, last = r.session.lastPacket, stored = r.memory!.live.count, gaps = r.session.gapCount
        XCTAssertTrue(r.session.pause(source: .app))
        r.clock.now = start - 5_000
        XCTAssertEqual(r.session.pauseStatus(at: r.clock.now), .pausedUntil(start + 3_600_000))
        let sheet = PendantStatusModel(session: r.session, at: Date(timeIntervalSince1970: Double(r.clock.now) / 1000))
        XCTAssertTrue(sheet.paused, "the sheet offers Resume, not a Pause that silently does nothing")
        r.live(at: start - 5_000); r.live(at: start - 4_980); r.live(at: start - 4_960, skip: 4); r.settle()
        XCTAssertEqual(r.memory!.live.count, stored, "frames stamped before the start are dropped while the clock is behind it")
        XCTAssertEqual(r.session.lastPacket, last); XCTAssertEqual(r.session.gapCount, gaps)
        XCTAssertFalse(r.session.pause(source: .app), "still one open pause")
        XCTAssertTrue(r.session.resume(source: .app))
        XCTAssertEqual(try r.rows().first?["resumed_at"] as Int64?, Int64(start))
        XCTAssertEqual(r.session.pauseStatus(at: r.clock.now), .recording)
        r.live(at: r.clock.now + 20); r.live(at: r.clock.now + 20); r.settle()
        XCTAssertEqual(r.memory!.live.count, stored + 2)
    }
    /// Catches the held-frame rule breaking under the fix: at the tap the clock is not behind the start.
    func testPausedNowCoversOnlyAClockBehindAnOpenPause() throws {
        let r = try rig(length: .fifteenMinutes)
        let start = r.clock.now
        r.session.pause(source: .app)
        XCTAssertFalse(r.pauses.pausedNow(start)); XCTAssertFalse(r.pauses.pausedNow(start + 1_000))
        XCTAssertTrue(r.pauses.pausedNow(start - 1))
        r.to(start + 1_000); r.session.resume(source: .app)
        XCTAssertFalse(r.pauses.pausedNow(start - 1), "a resumed pause is not open")
    }
    /// Catches a pause error that outlives the state it describes, or survives the sheet opening again.
    func testStalePauseErrorsHideWhenTheirStateEndsAndClearWhenTheSheetAppears() throws {
        let r = try rig(length: .fifteenMinutes)
        let start = r.clock.now
        r.session.pause(source: .app)
        try r.execute("CREATE TEMP TRIGGER l1_no_update BEFORE UPDATE ON capture_pause BEGIN SELECT RAISE(ABORT, 'disk full'); END")
        r.to(start + 1_000); XCTAssertFalse(r.session.resume(source: .app))
        func sheet() -> PendantStatusModel { PendantStatusModel(session: r.session, at: Date(timeIntervalSince1970: Double(r.clock.now) / 1000)) }
        XCTAssertEqual(sheet().visibleOutcome, "Recording is still paused because Resume could not be saved.")
        r.to(start + 900_500)
        XCTAssertFalse(sheet().paused); XCTAssertNil(sheet().visibleOutcome, "a resume error never sits under Recording")
        r.session.clearPauseOutcome(); XCTAssertNil(r.session.pauseOutcome)

        var model = sheet()
        model.pauseOutcome = CapturePauseOutcome(text: "Pause failed · still recording: x", whilePaused: false)
        XCTAssertEqual(model.visibleOutcome, "Recording continues because Pause could not be saved.")
        model.pause = .pausedUntilResumed
        XCTAssertNil(model.visibleOutcome, "a pause error never sits under Paused")
        model.pause = .recording; model.connected = true
        model.pauseOutcome = CapturePauseOutcome(text: "Pendant not connected", whilePaused: false)
        XCTAssertNil(model.visibleOutcome, "a stale refusal never shows while connected")
        model.connected = false
        XCTAssertNil(model.visibleOutcome); XCTAssertEqual(model.pauseNote, "Pendant not connected")
    }

    // MARK: fix 2 (R131)

    /// Catches Resume or Forget after a backward clock step shrinking the pause: paused at 12:00, seen in force
    /// at 12:07, clock back to 11:10, then Resume or Forget. A ring record stamped 12:05 must still be discarded,
    /// with or without a kill between the end and the sync.
    func testResumeOrForgetAfterABackwardClockStepNeverShrinksThePause() throws {
        for forget in [false, true] {
            for reopenFirst in [false, true] {
                let label = "\(forget ? "Forget" : "Resume")\(reopenFirst ? " then a kill" : "")"
                var r: PauseRig? = try rig(length: .oneHour)
                let start = r!.clock.now, seen = start + 420_000
                XCTAssertTrue(r!.session.pause(source: .app))
                r!.to(seen); XCTAssertEqual(r!.session.pauseStatus(at: r!.clock.now)?.isPaused, true, label)
                r!.clock.now = start - 50 * 60_000
                if forget { r!.session.forget() } else { XCTAssertTrue(r!.session.resume(source: .app), label) }
                // R131 amendment: the live pause ends at once (the start, the clock being behind it); the mark keeps 12:07 for the ring.
                XCTAssertEqual(try r!.rows().first?["resumed_at"] as Int64?, Int64(start), label)
                XCTAssertEqual(try r!.rows().first?["observed_until"] as Int64?, Int64(seen), label)
                if reopenFirst { r = try reopen(&r) }
                else if forget { r!.session.select(r!.device); r!.transport.emit(.connected(r!.device)) }
                r!.to(r!.clock.now + 60_000)
                r!.storage(); r!.info(read: 0, write: 4); r!.begin(0, count: 4)
                for stamp in [start + 300_000, seen + 9_000, seen + 10_000, start - 11_000] { r!.ring(stampedAt: stamp) }
                r!.done(4)
                XCTAssertEqual(r!.memory!.ring.map(\.arrivalUnixMilliseconds), [seen + 10_000, seen + 10_020, start - 11_000, start - 10_980], label)
                XCTAssertEqual(r!.advanced, [4], label)
            }
        }
    }
    /// Catches a high-water mark kept only in memory, and dropped frames that do not raise it.
    func testTheHighWaterMarkIsRaisedByDroppedFramesAndSurvivesAKillBeforeResume() throws {
        var old: PauseRig? = try rig(length: .untilResume)
        let start = old!.clock.now
        old!.session.pause(source: .app)
        old!.live(at: start + 300_000); old!.live(at: start + 300_020); old!.settle()
        // Written at the first observation, on the writer queue now that a pendant event no longer waits for it on the
        // main thread; the writer runs writes in order, so this read sees it. Later observations under a second ahead
        // stay in memory (lag < 1 s < the 10 s margin).
        try old!.execute("SELECT 1")
        XCTAssertEqual(try old!.rows().first?["observed_until"] as Int64?, Int64(start + 300_000))
        // The clock steps back before the relaunch, so the new process never sees the pause past the start
        // itself: only the mark persisted before the kill can hold the end at 12:05.
        let clock = old!.clock
        clock.now = start - 60_000
        let r = try reopen(&old)
        XCTAssertTrue(r.session.resume(source: .app))
        XCTAssertEqual(try r.rows().first?["resumed_at"] as Int64?, Int64(start))
        XCTAssertEqual(try r.rows().first?["observed_until"] as Int64?, Int64(start + 300_000))
        XCTAssertTrue(r.pauses.dropsRingRecord(stampedAt: start + 309_999)); XCTAssertFalse(r.pauses.dropsRingRecord(stampedAt: start + 310_000))
    }
    /// Catches a screen's status read that waits on the database writer, or one that stops
    /// persisting the mark: the mark rises in memory at once, and the queued write lands, never lowering a later one.
    func testAScreenStatusReadRaisesTheMarkAtOnceAndWritesItWithoutWaiting() throws {
        let r = try rig(length: .untilResume)
        let start = r.clock.now
        XCTAssertTrue(r.session.pause(source: .app))
        r.clock.now = start + 300_000
        XCTAssertEqual(r.session.pauseStatus(at: r.clock.now, fromView: true), .pausedUntilResumed)
        XCTAssertEqual(r.pauses.intervals.last?.observedUntil, start + 300_000, "the in-memory mark rises at once")
        try r.execute("SELECT 1") // the writer runs writes in order: the queued mark has committed
        XCTAssertEqual(try r.rows().first?["observed_until"] as Int64?, Int64(start + 300_000))
        r.clock.now = start + 420_000
        XCTAssertTrue(r.session.resume(source: .app))
        r.pauses.observe(now: start + 400_000, waitForWriter: false) // closed: nothing to raise
        try r.execute("SELECT 1")
        XCTAssertEqual(try r.rows().first?["observed_until"] as Int64?, Int64(start + 420_000))
    }
    /// Catches a failed mark write that is never retried (fix 4): paused at 12:00, the 12:07 observation's
    /// write fails, storage recovers, the clock rolls back to 11:10 and a status read comes. That read must
    /// write the dirty 12:07 mark, so after a kill, Resume or Forget still discards the 12:05 ring record.
    func testAFailedMarkWriteIsRetriedAtTheNextObservationEvenAfterARollback() throws {
        for forget in [false, true] {
            let label = forget ? "Forget" : "Resume"
            var r: PauseRig? = try rig(length: .oneHour)
            let start = r!.clock.now, seen = start + 420_000
            XCTAssertTrue(r!.session.pause(source: .app), label)
            try r!.execute("CREATE TEMP TRIGGER l1_no_update BEFORE UPDATE ON capture_pause BEGIN SELECT RAISE(ABORT, 'disk full'); END")
            r!.to(seen); XCTAssertEqual(r!.session.pauseStatus(at: r!.clock.now)?.isPaused, true, label)
            XCTAssertEqual(try r!.rows().first?["observed_until"] as Int64?, Int64(start), "the 12:07 write failed")
            try r!.execute("DROP TRIGGER l1_no_update")
            r!.clock.now = start - 50 * 60_000
            XCTAssertEqual(r!.session.pauseStatus(at: r!.clock.now)?.isPaused, true, label)
            XCTAssertEqual(try r!.rows().first?["observed_until"] as Int64?, Int64(seen), "\(label): the dirty mark is written at 11:10")
            r = try reopen(&r)
            if forget { r!.session.forget(); r!.session.select(r!.device); r!.transport.emit(.connected(r!.device)) }
            else { XCTAssertTrue(r!.session.resume(source: .app), label) }
            XCTAssertEqual(try r!.rows().first?["resumed_at"] as Int64?, Int64(start), label)
            XCTAssertEqual(try r!.rows().first?["observed_until"] as Int64?, Int64(seen), label)
            r!.to(r!.clock.now + 60_000)
            r!.storage(); r!.info(read: 0, write: 4); r!.begin(0, count: 4)
            for stamp in [start + 300_000, seen + 9_000, seen + 10_000, start - 11_000] { r!.ring(stampedAt: stamp) }
            r!.done(4)
            XCTAssertEqual(r!.memory!.ring.map(\.arrivalUnixMilliseconds), [seen + 10_000, seen + 10_020, start - 11_000, start - 10_980], label)
            XCTAssertEqual(r!.advanced, [4], label)
        }
    }
    /// Catches a held frame re-judged at storage time: paused at T, clock back to T - 5 s, one frame arrives
    /// and is held, Resume comes before the 100 ms quiet flush. The frame was paused when it arrived, so no
    /// path (quiet flush, disconnect flush, emission by the next frame) may store it.
    func testAHeldPausedFrameKeepsItsDecisionThroughResume() throws {
        for path in ["quiet flush", "disconnect flush", "emission"] {
            let r = try rig(length: .oneHour)
            r.live(at: r.clock.now); r.settle()
            let start = r.clock.now, stored = r.memory!.live.count
            XCTAssertTrue(r.session.pause(source: .app))
            r.clock.now = start - 5_000
            r.live(at: start - 5_000)
            r.to(start - 4_990); XCTAssertTrue(r.session.resume(source: .app), path)
            switch path {
            case "quiet flush": r.settle()
            case "disconnect flush": r.transport.linkEnded(); r.settle()
            default: r.live(at: start - 4_970); r.settle()
            }
            XCTAssertEqual(r.memory!.live.map(\.arrivalUnixMilliseconds).filter { $0 >= start - 5_000 && $0 < start - 4_980 }, [], path)
            XCTAssertEqual(r.memory!.live.count, stored + (path == "emission" ? 1 : 0), path)
        }
    }

    // MARK: fix 3 (R131 amendment)

    /// Catches the mark leaking into live capture, the status or Resume: an "until I resume" pause, the clock
    /// jumps a day ahead (raising the mark) and back, then Resume. The sheet must show Recording at once and the
    /// next live frame must be kept, while a ring record stamped inside the real pause is still discarded.
    func testAForwardClockJumpNeverHoldsAPauseAfterResume() throws {
        var r: PauseRig? = try rig(length: .untilResume)
        r!.live(at: r!.clock.now); r!.settle()
        let start = r!.clock.now, stored = r!.memory!.live.count, day: UInt64 = 86_400_000
        XCTAssertTrue(r!.session.pause(source: .app))
        r!.to(start + 120_000)
        r!.clock.now = start + 120_000 + day
        XCTAssertEqual(r!.session.pauseStatus(at: r!.clock.now), .pausedUntilResumed)
        r!.live(at: r!.clock.now); r!.settle()
        r!.clock.now = start + 180_000
        XCTAssertTrue(r!.session.resume(source: .app))
        let resumed = start + 180_000
        XCTAssertEqual(try r!.rows().first?["resumed_at"] as Int64?, Int64(resumed))
        XCTAssertEqual(r!.session.pauseStatus(at: r!.clock.now), .recording)
        let sheet = PendantStatusModel(session: r!.session, at: Date(timeIntervalSince1970: Double(r!.clock.now) / 1000))
        XCTAssertFalse(sheet.paused, "the sheet shows Recording, not a Resume that does nothing")
        XCTAssertNil(r!.pauses.openPause(at: r!.clock.now))
        r!.live(at: resumed + 20); r!.live(at: resumed + 40); r!.settle()
        XCTAssertEqual(r!.memory!.live.count, stored + 2, "live frames after Resume are kept")
        XCTAssertEqual(r!.liveStamps.suffix(2), [resumed + 20, resumed + 40])
        // The ring: inside the real pause is discarded, before it (past the margin) kept; the mark's
        // over-reach past the real resume is the accepted cost, and it survives a kill.
        r = try reopen(&r)
        r!.to(r!.clock.now + 60_000)
        r!.storage(); r!.info(read: 0, write: 3); r!.begin(0, count: 3)
        for stamp in [start + 60_000, start - 11_000, start + 120_000 + day + 9_000] { r!.ring(stampedAt: stamp) }
        r!.done(3)
        let kept = (start - 11_000) / 1000 * 1000  // ring stamps are whole seconds
        XCTAssertEqual(r!.memory!.ring.map(\.arrivalUnixMilliseconds), [kept, kept + 20])
        XCTAssertEqual(r!.advanced, [3])
    }

    // MARK: rules of the API

    /// Catches a pause offered with no pendant (R96, L3) and a resume that wrongly needs one.
    func testPauseIsRefusedWhileDisconnectedAndResumeWorksDisconnected() throws {
        let r = try rig()
        r.transport.linkEnded()
        XCTAssertFalse(r.session.pause(source: .app)); XCTAssertEqual(r.session.pauseOutcome?.text, "Pendant not connected")
        XCTAssertTrue(try r.rows().isEmpty)
        r.transport.emit(.connected(r.device)); XCTAssertTrue(r.session.pause(source: .app)); XCTAssertNil(r.session.pauseOutcome)
        r.transport.linkEnded()
        XCTAssertEqual(r.session.pauseStatus(at: r.clock.now)?.isPaused, true, "paused wins over not connected")
        r.to(r.clock.now + 1_000)
        XCTAssertTrue(r.session.resume(source: .app))
        XCTAssertNotNil(try r.rows().first?["resumed_at"] as Int64?)
    }
    /// Catches a second open row, a resume that writes with nothing open, and pause offered without a store.
    func testOneOpenPauseAtATimeAndNoStoreMeansUnavailable() throws {
        let r = try rig(length: .fifteenMinutes)
        XCTAssertFalse(r.session.resume(source: .app)); XCTAssertTrue(try r.rows().isEmpty)
        XCTAssertTrue(r.session.pause(source: .app)); r.to(r.clock.now + 1_000)
        XCTAssertFalse(r.session.pause(source: .control)); XCTAssertEqual(try r.rows().count, 1)
        r.to(r.clock.now + 900_000)
        XCTAssertNil(r.pauses.openPause(at: r.clock.now), "a passed deadline is not open")
        XCTAssertFalse(r.session.resume(source: .app)); XCTAssertTrue(r.session.pause(source: .control))
        XCTAssertEqual(try r.rows().map { $0["source"] as String }, ["app", "control"])
        XCTAssertEqual(try r.rows().map { $0["resumed_at"] as Int64? }, [nil, nil])

        let none = CaptureSession(transport: ScriptedTransport(), persistence: MemoryPersistence(), scheduler: ManualScheduler())
        XCTAssertNil(none.pauseStatus(at: 0)); XCTAssertFalse(none.pauseAvailable)
        XCTAssertFalse(none.pause(source: .app)); XCTAssertEqual(none.pauseOutcome?.text, "Pause unavailable")
    }
    /// Catches a pause table that loads as empty when unreadable, which would record through an owner's pause.
    func testUnreadablePauseTableFailsTheStoreClosed() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("l1-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = try RecapDatabase(path: directory.appendingPathComponent("recap.sqlite").path)
        try database.queue.write { try $0.execute(sql: "INSERT INTO capture_pause(start_time,end_time,source) VALUES(-5,NULL,'app')") }
        XCTAssertThrowsError(try CapturePauseStore(database: database))
        try database.queue.write { try $0.execute(sql: "DROP TABLE capture_pause") }
        XCTAssertThrowsError(try CapturePauseStore(database: database))
    }
    /// Catches Forget leaving an open pause, deleting the row, or letting a re-pair import that interval.
    func testForgetEndsAnOpenPauseKeepsTheRowAndARepairStillDiscardsItsRingRecords() throws {
        let r = try rig(length: .untilResume)
        let start = r.clock.now
        r.session.pause(source: .app); r.to(start + 60_000)
        r.session.forget()
        XCTAssertEqual(try r.rows().count, 1); XCTAssertEqual(try r.rows().first?["resumed_at"] as Int64?, Int64(start + 60_000))
        XCTAssertNil(r.pauses.openPause(at: r.clock.now))
        r.to(start + 120_000); r.session.select(r.device); r.transport.emit(.connected(r.device))
        r.storage(); r.info(read: 0, write: 3); r.begin(0, count: 3)
        for stamp in [start + 30_000, start + 69_000, start + 70_000] { r.ring(stampedAt: stamp) }
        r.done(3)
        XCTAssertEqual(r.memory!.ring.map(\.arrivalUnixMilliseconds), [start + 70_000, start + 70_020])
    }
    /// Catches a Forget that a failed pause write blocks, or that claims the pause ended.
    func testForgetWithAFailedPauseWriteCompletesAndLeavesThePauseOpen() throws {
        let r = try rig(length: .untilResume)
        r.session.pause(source: .app)
        try r.execute("CREATE TEMP TRIGGER l1_no_update BEFORE UPDATE ON capture_pause BEGIN SELECT RAISE(ABORT, 'disk full'); END")
        r.to(r.clock.now + 1_000); r.session.forget()
        XCTAssertEqual(r.session.state, "Ready to pair"); XCTAssertNil(r.session.device)
        XCTAssertFalse(r.defaults.bool(forKey: "capture.intent"))
        XCTAssertNotNil(r.pauses.openPause(at: r.clock.now)); XCTAssertNil(try r.rows().first?["resumed_at"] as Int64?)
        XCTAssertTrue(r.session.warning?.contains("still paused") == true)
    }
    /// Catches a wrong length, an unknown value that is not one hour, or a deadline on "until I resume".
    func testPauseLengthPreferenceSetsTheDeadline() throws {
        let r = try rig()
        let cases: [(String?, Int64?)] = [("15m", 900_000), ("1h", 3_600_000), ("4h", 14_400_000), ("untilResume", nil), ("2h", 3_600_000), (nil, 3_600_000)]
        for (value, length) in cases {
            if let value { r.settings.set(value, forKey: CapturePauseLength.preferenceKey) }
            else { r.settings.removeObject(forKey: CapturePauseLength.preferenceKey) }
            let start = Int64(r.clock.now)
            XCTAssertTrue(r.session.pause(source: .app), value ?? "missing")
            let row = try XCTUnwrap(try r.rows().last)
            XCTAssertEqual(row["start_time"] as Int64, start); XCTAssertEqual(row["end_time"] as Int64?, length.map { start + $0 }, value ?? "missing")
            r.to(r.clock.now + 1_000); r.session.resume(source: .app); r.to(r.clock.now + 1_000)
        }
    }
    /// Catches a migration with the wrong shape, missing CHECKs, or out of landing order (X7, R108).
    func testMigrationShapeChecksIndexAndOrder() throws {
        let database = try RecapDatabase(path: ":memory:")
        try database.queue.read { db in
            let columns = try Row.fetchAll(db, sql: "PRAGMA table_info(capture_pause)")
            XCTAssertEqual(columns.map { $0["name"] as String }, ["id", "start_time", "end_time", "resumed_at", "source", "observed_until"])
            XCTAssertEqual(columns.map { $0["type"] as String }, ["INTEGER", "INTEGER", "INTEGER", "INTEGER", "TEXT", "INTEGER"])
            XCTAssertEqual(columns.map { $0["notnull"] as Int }, [0, 1, 0, 0, 1, 0])
            XCTAssertEqual(try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type='index' AND tbl_name='capture_pause'"), ["capture_pause_start"])
            let ids = try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations ORDER BY rowid")
            let imports = try XCTUnwrap(ids.firstIndex(of: "imports")), pause = try XCTUnwrap(ids.firstIndex(of: "capture-pause"))
            XCTAssertLessThan(imports, pause)
            XCTAssertLessThan(pause, try XCTUnwrap(ids.firstIndex(of: "imports-lanes")), "IM3 lands after capture-pause")
        }
        XCTAssertThrowsError(try database.queue.write { try $0.execute(sql: "INSERT INTO capture_pause(start_time,source,observed_until) VALUES(10,'app',9)") },
                             "a high-water mark before the start")
        for bad in ["(10,10,NULL,'app')", "(10,9,NULL,'app')", "(10,NULL,9,'app')", "(10,NULL,NULL,'other')", "(NULL,NULL,NULL,'app')"] {
            XCTAssertThrowsError(try database.queue.write { try $0.execute(sql: "INSERT INTO capture_pause(start_time,end_time,resumed_at,source) VALUES" + bad) }, bad)
        }
        for good in ["(10,11,10,'app')", "(10,NULL,NULL,'control')"] {
            XCTAssertNoThrow(try database.queue.write { try $0.execute(sql: "INSERT INTO capture_pause(start_time,end_time,resumed_at,source) VALUES" + good) }, good)
        }
    }
    /// Catches the sheet writing someone else's source; L3's control will pass `.control`.
    func testTheSheetSourceIsApp() throws {
        let r = try rig()
        r.session.pause(source: .app)
        XCTAssertEqual(try r.rows().first?["source"] as String?, "app")
        XCTAssertTrue(r.memory!.events.contains { $0.kind == "capture_paused" && $0.detail.contains("length 1h") })
    }
    /// Catches a stream id that changes without a drop, resets the ring decoder mid-read, or adopts an id whose append failed.
    func testLiveStreamIDChangesOnlyAfterADropAndRingKeepsTheConnectionStream() throws {
        let r = try rig(length: .untilResume)
        r.live(at: r.clock.now); r.live(at: r.clock.now + 20); r.live(at: r.clock.now + 20); r.settle()
        let first = Set(r.memory!.live.map(\.streamID)); XCTAssertEqual(first.count, 1)
        let connection = try XCTUnwrap(first.first)
        r.session.pause(source: .app); r.live(at: r.clock.now + 20); r.live(at: r.clock.now + 20)
        r.to(r.clock.now + 20); r.session.resume(source: .app)
        r.memory!.failLive = true
        r.live(at: r.clock.now) // stores the frame held from before Resume: dropped, no append
        r.live(at: r.clock.now + 20) // the first kept frame after the drop: its append fails
        XCTAssertEqual(r.memory!.live.count, 3)
        XCTAssertEqual(r.session.liveStreamID, connection, "a failed append keeps the old id")
        r.memory!.failLive = false
        r.live(at: r.clock.now + 20); r.live(at: r.clock.now + 20); r.settle()
        let after = r.memory!.live.dropFirst(3).map(\.streamID)
        XCTAssertGreaterThanOrEqual(after.count, 2)
        XCTAssertEqual(Set(after).count, 1); XCTAssertNotEqual(after.first, connection)
        XCTAssertEqual(r.session.liveStreamID, after.first)
        r.to(r.clock.now + 60_000)
        r.storage(); r.info(read: 0, write: 1); r.begin(0, count: 1); r.ring(stampedAt: r.clock.now); r.done(1)
        XCTAssertEqual(r.memory!.ring.count, 2)
        XCTAssertEqual(Set(r.memory!.ring.map(\.streamID)), [connection])
    }

    // MARK: Home chip and sheet model

    /// Catches a chip that says Rec while paused, or loses Paused when the pendant is out of range (decision 7).
    func testChipShowsPausedConnectedOrNotAndNeverRec() {
        let connected = PendantPresentation.live(connected: true, secondsSinceLastAudio: 0.5, battery: 82, paused: true)
        XCTAssertEqual(connected, PendantPresentation(text: "Paused", accessibilityLabel: "Pendant, paused, battery 82 percent", battery: 82, recording: false))
        let offline = PendantPresentation.live(connected: false, secondsSinceLastAudio: nil, battery: 82, paused: true)
        XCTAssertEqual(offline, PendantPresentation(text: "Paused", accessibilityLabel: "Pendant, paused", battery: nil, recording: false))
        XCTAssertEqual(PendantPresentation.live(connected: true, secondsSinceLastAudio: 0.5, battery: 82).text, "Rec")
    }
    /// Catches the paused header losing its day for a deadline that is not today (PAUSE1: "tomorrow", then the
    /// weekday), or the open wording.
    func testSheetUntilWording() {
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let locale = Locale(identifier: "en_US")
        let deadline: UInt64 = 1_794_325_200_000 // Tue 10 Nov 2026 15:40 UTC
        var model = PendantStatusModel(state: "Capturing", connected: true, battery: 82, lastPacket: nil, storageStatus: "Up to date",
                                       warning: nil, pause: .pausedUntil(deadline), pauseLength: .oneHour, pauseOutcome: nil, now: deadline - 720_000)
        XCTAssertEqual(model.untilText(calendar: calendar, locale: locale)?.replacingOccurrences(of: "\u{202F}", with: " "), "Until 3:40 PM")
        model.now = deadline - 86_400_000
        XCTAssertEqual(model.untilText(calendar: calendar, locale: locale)?.replacingOccurrences(of: "\u{202F}", with: " "), "Until tomorrow, 3:40 PM")
        model.now = deadline - 2 * 86_400_000
        XCTAssertEqual(model.untilText(calendar: calendar, locale: locale)?.replacingOccurrences(of: "\u{202F}", with: " "), "Until Tue 3:40 PM")
        model.pause = .pausedUntilResumed
        XCTAssertEqual(model.untilText(calendar: calendar, locale: locale)?.replacingOccurrences(of: "\u{202F}", with: " "), "Until you resume")
        model.pause = .recording; XCTAssertNil(model.untilText(calendar: calendar, locale: locale)?.replacingOccurrences(of: "\u{202F}", with: " "))
        XCTAssertEqual(CapturePauseLength.allCases.map(\.buttonTitle), ["Pause for 15 minutes", "Pause for 1 hour", "Pause for 4 hours", "Pause until I resume"])
    }

    static func speechFrames() throws -> [Data] {
        let url = try XCTUnwrap(Bundle(for: CapturePauseTests.self).url(forResource: "known-speech", withExtension: "frames"))
        let data = try Data(contentsOf: url)
        var frames: [Data] = [], offset = 0
        while offset < data.count {
            let count: UInt16 = try data.integer(at: offset)
            frames.append(data.subdata(in: (offset + 2)..<(offset + 2 + Int(count)))); offset += 2 + Int(count)
        }
        return frames
    }
}

// MARK: PAUSE1

extension CapturePauseTests {
    /// Catches a pause until a time that is not persisted, an end-time change that writes a second pause or is lost
    /// on relaunch, or a past end that is accepted.
    func testPauseUntilATimeAndChangingItsEndSurviveRelaunch() throws {
        var r: PauseRig? = try rig()
        let start = r!.clock.now
        func status(_ rig: PauseRig) -> CapturePauseStatus? { rig.session.pauseStatus(at: rig.clock.now) }
        XCTAssertFalse(r!.session.pause(source: .app, until: start), "a time already here is refused")
        XCTAssertEqual(status(r!), .recording)
        XCTAssertTrue(r!.session.perform(.until(Date(timeIntervalSince1970: Double(start + 7_200_000) / 1000))))
        XCTAssertEqual(status(r!), .pausedUntil(start + 7_200_000))

        r!.to(start + 60_000)
        XCTAssertTrue(r!.session.perform(.changeEnd(Date(timeIntervalSince1970: Double(start + 3_600_000) / 1000))))
        XCTAssertEqual(status(r!), .pausedUntil(start + 3_600_000))
        XCTAssertFalse(r!.session.changePauseEnd(to: start + 30_000), "an end already past is refused")
        XCTAssertEqual(status(r!), .pausedUntil(start + 3_600_000))
        let rows = try r!.rows()
        XCTAssertEqual(rows.count, 1, "the same pause, not a new one")
        let row = try XCTUnwrap(rows.first)
        XCTAssertEqual(row["end_time"] as Int64?, Int64(start + 3_600_000))

        var reopened: PauseRig? = try reopen(&r)
        XCTAssertEqual(status(reopened!), .pausedUntil(start + 3_600_000), "the new end survives a relaunch")
        XCTAssertTrue(reopened!.session.perform(.changeEnd(nil)))
        var again: PauseRig? = try reopen(&reopened)
        XCTAssertEqual(status(again!), .pausedUntilResumed, "Until I resume survives a relaunch")
        again!.to(start + 3_700_000)
        XCTAssertEqual(status(again!), .pausedUntilResumed, "the old end no longer resumes it")

        // Back to a time, then it ends there by itself.
        XCTAssertTrue(again!.session.changePauseEnd(to: start + 4_000_000))
        XCTAssertEqual(status(again!), .pausedUntil(start + 4_000_000))
        again!.to(start + 4_000_000)
        XCTAssertEqual(status(again!), .recording)
        XCTAssertFalse(again!.session.changePauseEnd(to: start + 5_000_000), "nothing open to change")
        XCTAssertEqual(try again!.rows().count, 1)
    }

    /// Catches the one-tap lengths not reaching the same persisted path as the old single Pause button.
    func testOneTapLengthsUseTheStoredPausePath() throws {
        let r = try rig()
        let start = r.clock.now
        XCTAssertTrue(r.session.perform(.length(.fourHours)))
        XCTAssertEqual(r.session.pauseStatus(at: r.clock.now), .pausedUntil(start + 14_400_000))
        XCTAssertFalse(r.session.perform(.length(.fifteenMinutes)), "one pause at a time")
        XCTAssertTrue(r.session.resume(source: .app))
        XCTAssertTrue(r.session.perform(.length(.untilResume)))
        XCTAssertEqual(r.session.pauseStatus(at: r.clock.now), .pausedUntilResumed)
        XCTAssertNil(r.settings.string(forKey: CapturePauseLength.preferenceKey), "a tap does not change Siri's stored length")
    }
}
