import XCTest
import BackgroundTasks
@testable import Recap

/// On the charger and off screen, waiting audio gets a pass about every five minutes, subject to thermal and
/// Low Power Mode gates. Unplugged, the half-hour batch returns. On screen a continued-processing row is only
/// for real backlog, not live audio. An unfinished pass keeps its background time, and a backlog gets one row
/// that outlives the screen.
@MainActor final class BackgroundTimingTests: XCTestCase {
    // MARK: fakes

    @MainActor private final class FakePower {
        var conditions = BackgroundPowerPolicy.Conditions(charging: true, lowPower: false, batteryLevel: 0.8)
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        var power: BackgroundPower { BackgroundPower(conditions: { self.conditions }, now: { self.now }) }
    }
    /// Records every deferred look; its cancel only marks it, and a fired look is no longer live.
    @MainActor private final class RecordingScheduler: TranscriptCatchUpScheduling {
        @MainActor final class Wait {
            let seconds: TimeInterval
            let action: @MainActor () -> Void
            var cancelled = false, fired = false
            init(seconds: TimeInterval, action: @escaping @MainActor () -> Void) { self.seconds = seconds; self.action = action }
            func fire() { fired = true; action() }
        }
        var waits: [Wait] = []
        var live: [Wait] { waits.filter { !$0.cancelled && !$0.fired } }
        func after(_ seconds: TimeInterval, _ action: @escaping @MainActor () -> Void) -> () -> Void {
            let wait = Wait(seconds: seconds, action: action)
            waits.append(wait)
            return { wait.cancelled = true }
        }
    }
    private final class OvernightRequests: TranscriptionCatchUpScheduling {
        var requests: [BGProcessingTaskRequest] = []
        func submit(_ request: BGProcessingTaskRequest) throws { requests.append(request) }
    }
    /// Continued-processing rows, with the production backlog rule (no `minimumBacklog` override).
    @MainActor private final class Rows {
        var requests = 0, open = 0
        var completions: [Bool] = []
        func assertion() -> ContinuedTranscription {
            var launch: ContinuedTranscription.Launch?
            return ContinuedTranscription(register: { _, body in launch = body; return true }, submit: { _ in
                self.requests += 1; self.open += 1
                launch?(.init(progress: Progress(totalUnitCount: 0), expiration: { _ in }, subtitle: { _ in },
                              complete: { self.completions.append($0); self.open -= 1 }))
            }, cancel: { _ in }, pulse: { _ in {} })
        }
    }
    @MainActor private final class Gate {
        var continuation: CheckedContinuation<Void, Never>?
        var entered: XCTestExpectation?
        var holds = true
        func wait() async {
            guard holds else { return }
            await withCheckedContinuation {
                continuation = $0
                entered?.fulfill()
            }
        }
        func release() { holds = false; continuation?.resume(); continuation = nil }
    }
    private final class OpenFile { var name: String? }

    // MARK: fixture

    /// One closed file of `closedSeconds` and, unless `recording` is false, a 1 s file the pendant is
    /// still writing (it stays pending, so `overallTranscription` stays set after a pass).
    private func fixture(closedSeconds: Int = 1, recording: Bool = true, gate: Gate? = nil)
        throws -> (RecapStorage, TranscriptRepository, TranscriptionCoordinator) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("bgtiming-" + UUID().uuidString)
        let storage = try RecapStorage(root: root)
        let database = storage.database
        addTeardownBlock {
            try database.queue.close()
            try FileManager.default.removeItem(at: root)
        }
        let open = OpenFile()
        let repository = try TranscriptRepository(storage: storage, isFileOpen: { $0.lastPathComponent == open.name })
        _ = try audio(storage, repository, at: 100_000, frames: closedSeconds * 50)
        if recording {
            let file = try audio(storage, repository, at: 100_000 + closedSeconds * 1000 + 10_000, frames: 50)
            open.name = file.lastPathComponent
        }
        let coordinator = TranscriptionCoordinator(repository: repository) {
            ParakeetEngine(provenance: .apple) { _ in
                await gate?.wait()
                return "Chunk words"
            }
        }
        return (storage, repository, coordinator)
    }
    /// XCTest runs these in reverse order. Finish all reads, including any
    /// started during backgrounding, before the fixture closes its database.
    private func stopBeforeClose(_ model: TranscriptsModel, gate: Gate? = nil) {
        addTeardownBlock { @MainActor in
            gate?.release()
            await model.stopForAccountDeletion()
        }
    }

    private func audio(_ storage: RecapStorage, _ repository: TranscriptRepository, at start: Int, frames: Int) throws -> URL {
        let data = try Data(contentsOf: XCTUnwrap(Bundle(for: Self.self).url(forResource: "known-speech", withExtension: "frames")))
        let length: UInt16 = try data.integer(at: 0)
        let packet = data.subdata(in: 2..<(2 + Int(length)))
        let store = try CaptureStore(directory: storage.audioDirectory)
        for index in 0..<frames {
            try store.append(.init(arrivalUnixMilliseconds: UInt64(start + index * 20), packetID: UInt16(truncatingIfNeeded: index),
                                   source: .ring, opus: packet))
        }
        try store.close()
        let url = try XCTUnwrap(store.segmentURLs().first)
        try repository.register(url: url)
        return url
    }
    private func settle(_ condition: () throws -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        let deadline = Date().addingTimeInterval(10)
        while (try? condition()) != true, Date() < deadline { await Task.yield() }
        XCTAssertTrue((try? condition()) == true, "Async work did not settle", file: file, line: line)
    }

    // MARK: 1. faster passes while charging

    func testOneBackgroundTransitionChecksTheBacklogOnceAndSchedulesAnOvernightPass() async throws {
        let (storage, repository, coordinator) = try fixture()
        let overnight = OvernightRequests()
        let upgrades = TranscriptionUpgradeQueue(repository: repository) {
            XCTFail("An upgrade lookup must not override confirmed pending audio")
            return nil
        }
        var reads = 0, idle = false
        let model = TranscriptsModel(storage: storage, repository: repository, coordinator: coordinator, isActive: { true },
                                     scheduler: RecordingScheduler(), catchUpScheduler: overnight, upgrades: upgrades,
                                     readPendingAudio: { source in
            reads += 1
            return try await Task.detached { try source.hasPendingAudio() }.value
        }, idleTimer: { idle = $0 })
        stopBeforeClose(model)
        model.enteredBackground()
        model.enteredBackground()
        model.busy = true
        await model.backlogCheck?.value
        XCTAssertEqual(reads, 1)
        XCTAssertTrue(idle, "A pending first pass keeps the active phone awake")
        XCTAssertEqual(overnight.requests.count, 1)
        XCTAssertEqual(overnight.requests.first?.identifier, TranscriptionCatchUp.identifier)
    }

    func testBackgroundChangeMidReadUsesOnlyTheFreshAnswer() async throws {
        let (storage, repository, coordinator) = try fixture()
        let overnight = OvernightRequests(), gate = Gate()
        let started = expectation(description: "First read held")
        gate.entered = started
        var reads = 0
        let model = TranscriptsModel(storage: storage, repository: repository, coordinator: coordinator, isActive: { false },
                                     scheduler: RecordingScheduler(), catchUpScheduler: overnight, readPendingAudio: { _ in
            reads += 1
            if reads == 1 { await gate.wait(); return true }
            return false
        })
        stopBeforeClose(model, gate: gate)
        model.enteredBackground()
        await fulfillment(of: [started], timeout: 10)
        model.enteredBackground()
        model.enteredBackground()
        gate.release()
        await model.backlogCheck?.value
        XCTAssertEqual(reads, 2)
        XCTAssertTrue(overnight.requests.isEmpty, "A superseded positive read cannot schedule a pass")
    }

    func testConfirmedAudioStillGetsAWakeWhenTheSupersedingReadFails() async throws {
        let (storage, repository, coordinator) = try fixture()
        let overnight = OvernightRequests(), gate = Gate()
        let started = expectation(description: "Previous pass has an answer")
        gate.entered = started
        var reads = 0
        let model = TranscriptsModel(storage: storage, repository: repository, coordinator: coordinator, isActive: { false },
                                     scheduler: RecordingScheduler(), catchUpScheduler: overnight, readPendingAudio: { _ in
            reads += 1
            if reads == 1 { await gate.wait(); return true }
            throw CocoaError(.fileReadUnknown)
        })
        stopBeforeClose(model, gate: gate)
        model.enteredBackground()
        await fulfillment(of: [started], timeout: 10)
        model.enteredBackground()
        gate.release()
        await model.backlogCheck?.value
        XCTAssertEqual(reads, 2)
        XCTAssertEqual(overnight.requests.count, 1)
        XCTAssertFalse(model.status.isEmpty)
    }

    func testFreshEmptyReadRetiresOldAudioEvenWhenTheNextReadFails() async throws {
        let (storage, repository, coordinator) = try fixture()
        let overnight = OvernightRequests(), first = Gate(), second = Gate()
        let positive = expectation(description: "Audio still pending"), negative = expectation(description: "Audio finished")
        first.entered = positive; second.entered = negative
        var reads = 0
        let model = TranscriptsModel(storage: storage, repository: repository, coordinator: coordinator, isActive: { false },
                                     scheduler: RecordingScheduler(), catchUpScheduler: overnight, readPendingAudio: { _ in
            reads += 1
            if reads == 1 { await first.wait(); return true }
            if reads == 2 { await second.wait(); return false }
            throw CocoaError(.fileReadUnknown)
        })
        stopBeforeClose(model, gate: first)
        addTeardownBlock { @MainActor in second.release() }
        model.enteredBackground()
        await fulfillment(of: [positive], timeout: 10)
        model.enteredBackground()
        first.release()
        await fulfillment(of: [negative], timeout: 10)
        model.enteredBackground()
        second.release()
        await model.backlogCheck?.value
        XCTAssertEqual(reads, 3)
        XCTAssertTrue(overnight.requests.isEmpty, "Completed audio must not cause an overnight wake")
        XCTAssertFalse(model.status.isEmpty)
    }

    func testASecondBusyPassDoesNotInheritTheFirstRead() async throws {
        let (storage, repository, coordinator) = try fixture()
        let gate = Gate()
        let started = expectation(description: "First busy pass")
        gate.entered = started
        var reads = 0
        var idle: [Bool] = []
        let model = TranscriptsModel(storage: storage, repository: repository, coordinator: coordinator, isActive: { true },
                                     scheduler: RecordingScheduler(), catchUpScheduler: OvernightRequests(),
                                     readPendingAudio: { _ in
            reads += 1
            if reads == 1 { await gate.wait(); return true }
            return false
        }, idleTimer: { idle.append($0) })
        stopBeforeClose(model, gate: gate)
        model.busy = true
        await fulfillment(of: [started], timeout: 10)
        model.busy = false
        model.busy = true
        gate.release()
        await model.backlogCheck?.value
        XCTAssertEqual(reads, 2)
        XCTAssertFalse(idle.isEmpty)
        XCTAssertFalse(idle.contains(true), "No stale transition should keep the display on")
    }

    func testAccountDeletionJoinsTheReadAndAnOldAccountCannotScheduleForItsReplacement() async throws {
        let (storage, repository, coordinator) = try fixture()
        let overnight = OvernightRequests(), gate = Gate()
        let started = expectation(description: "The old account has a pending read")
        let cancelled = expectation(description: "Shutdown stopped intake and cancelled its observer")
        let joining = expectation(description: "Other shutdown work finished")
        gate.entered = started
        var reads = 0, joins = 0
        var readFinished = false, idle = false
        let old = TranscriptsModel(storage: storage, repository: repository, coordinator: coordinator, isActive: { false },
                                   scheduler: RecordingScheduler(), catchUpScheduler: overnight, readPendingAudio: { _ in
            reads += 1
            await withTaskCancellationHandler {
                await gate.wait()
            } onCancel: {
                cancelled.fulfill()
            }
            readFinished = true
            return true
        }, idleTimer: { idle = $0 })
        old.drainTrace = { phase in
            if phase == "joining reads" { joins += 1; joining.fulfill() }
            if phase == "reads finished" { XCTAssertTrue(readFinished, "Storage cannot close before the held read exits") }
        }
        stopBeforeClose(old, gate: gate)
        old.busy = true
        old.enteredBackground()
        await fulfillment(of: [started], timeout: 10)
        var stopped = false
        let stop = Task { @MainActor in
            await old.stopForAccountDeletion()
            stopped = true
        }
        let otherStop = Task { @MainActor in
            await old.stopForAccountDeletion()
            XCTAssertTrue(readFinished)
        }
        await fulfillment(of: [cancelled, joining], timeout: 10)
        XCTAssertFalse(stopped, "Storage cannot close with a read in flight")
        old.enteredBackground()
        old.submitBackgroundCatchUp()
        gate.release()
        await stop.value
        await otherStop.value
        XCTAssertTrue(stopped)
        XCTAssertEqual(joins, 1)
        XCTAssertNil(old.backlogCheck)
        XCTAssertTrue(overnight.requests.isEmpty)

        let (newStorage, newRepository, newCoordinator) = try fixture()
        let replacement = TranscriptsModel(storage: newStorage, repository: newRepository, coordinator: newCoordinator,
                                            isActive: { true }, scheduler: RecordingScheduler(), catchUpScheduler: overnight,
                                            idleTimer: { idle = $0 })
        stopBeforeClose(replacement)
        replacement.enteredBackground()
        await replacement.backlogCheck?.value
        replacement.importConverting = true
        XCTAssertTrue(idle)
        old.enteredBackground()
        old.enteredForeground()
        old.submitBackgroundCatchUp()
        old.busy = false
        old.busy = true
        await old.stopForAccountDeletion()
        XCTAssertTrue(idle, "An old callback cannot reset the new model's idle timer")
        XCTAssertEqual(joins, 1)
        XCTAssertEqual(reads, 1)
        XCTAssertNil(old.backlogCheck)
        XCTAssertEqual(overnight.requests.count, 1, "Only the new account should submit a request")
    }

    func testDeletionCancelsAnOvernightPassWithoutStartingAnotherPhaseOrRescheduling() async throws {
        let gate = Gate(), run = TranscriptionBackgroundRun(), overnight = OvernightRequests()
        let started = expectation(description: "Overnight engine is processing a segment")
        let stopping = expectation(description: "Deletion has stopped new work")
        gate.entered = started
        let (storage, repository, coordinator) = try fixture(gate: gate)
        let suite = "bgtiming-processing-" + UUID().uuidString
        let defaults = try XCTUnwrap(AccountSettings(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let refresh = RecordingRefresh(), batchHTTP = FakeOpenRouterBatch()
        let http = FakeProcessingHTTP { _, _ in throw CancellationError() }
        let runtime = ProcessingRuntime(database: storage.database, defaults: defaults,
                                        http: http, batchHTTP: batchHTTP, keys: NoKeys(),
                                        uploads: storage.root.appendingPathComponent("processing-uploads", isDirectory: true),
                                        rollups: refresh, now: { t0 }, extractors: [], paths: P7FakePaths())
        let deadlineRead = Flag()
        let rollups = try XCTUnwrap(runtime.scheduler)
        rollups.additionalRefresh = {
            deadlineRead.value = true
            return t0 + 60_000
        }
        var balanceReads = 0
        runtime.backgroundBalance = { balanceReads += 1 }
        let admission = runtime.transport.admission
        XCTAssertTrue(admission === runtime.batch.admission)
        XCTAssertFalse(admission.isClosed)
        let upgrades = TranscriptionUpgradeQueue(repository: repository) {
            XCTFail("A stopping overnight pass must not start an upgrade or search for more work")
            return nil
        }
        var deleting = false
        let model = TranscriptsModel(storage: storage, repository: repository, coordinator: coordinator, isActive: { false },
                                     scheduler: RecordingScheduler(), catchUpScheduler: overnight, backgroundRun: run,
                                     upgrades: upgrades, idleTimer: { disabled in
            if deleting && !disabled {
                XCTAssertTrue(admission.isClosed, "Processing admission must close in the model's synchronous shutdown step")
                stopping.fulfill()
            }
        }, processing: runtime)
        stopBeforeClose(model, gate: gate)
        var completed: [Bool] = [], reschedules = 0
        let work = BackgroundTranscriptionTask.handle(.init(expiration: { _ in }, complete: { completed.append($0) }),
            run: { await model.runBackgroundCatchUp() }, reschedule: {
                reschedules += 1
                model.submitBackgroundCatchUp()
            })
        await fulfillment(of: [started], timeout: 10)
        XCTAssertTrue(run.isRunning)
        deleting = true
        let shutdown = Task { await model.stopForAccountDeletion() }
        await fulfillment(of: [stopping], timeout: 10)
        XCTAssertFalse(run.isRunning)
        XCTAssertFalse(model.canTranscribe)
        XCTAssertNotNil(gate.continuation, "The decoder must still be held while processing is tested")
        XCTAssertTrue(runtime.transport.admission.isClosed)
        XCTAssertTrue(runtime.batch.admission.isClosed)
        await ProcessingRuntime.backgroundRefresh(runtime: runtime, fallback: refresh)
        try await runtime.transport.run()
        let batchChanged = try await runtime.batch.pass()
        XCTAssertFalse(batchChanged)
        XCTAssertEqual(balanceReads, 0)
        XCTAssertFalse(deadlineRead.value, "A late refresh must not look up the next deadline")
        XCTAssertTrue(refresh.submitted.isEmpty)
        XCTAssertTrue(http.uploads.isEmpty)
        XCTAssertTrue(http.probes.isEmpty)
        XCTAssertTrue(batchHTTP.calls.isEmpty)
        XCTAssertTrue(completed.isEmpty, "Do not report completion before the engine releases the held read")
        gate.release()
        await shutdown.value
        await work.value
        XCTAssertEqual(completed, [true])
        XCTAssertEqual(reschedules, 0)
        XCTAssertTrue(overnight.requests.isEmpty)
        XCTAssertFalse(model.transcriptionIsRunning)
        XCTAssertEqual(model.progressReads, 0)
    }

    func testDeletionWaitsForAReplacedDisplayRead() async throws {
        let (storage, repository, coordinator) = try fixture()
        let oldRead = expectation(description: "The superseded read is inside the store")
        let fresh = expectation(description: "Replacement has started")
        let joining = expectation(description: "Shutdown is joining unfinished reads")
        let release = DispatchSemaphore(value: 0), finished = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let model = TranscriptsModel(storage: storage, repository: repository, coordinator: coordinator, isActive: { false },
                                     scheduler: RecordingScheduler(), readChunks: { _, query in
            if query == "previous" {
                oldRead.fulfill()
                XCTAssertEqual(release.wait(timeout: .now() + 10), .success)
                finished.signal()
            } else { fresh.fulfill() }
            return []
        }, catchUpScheduler: OvernightRequests(), idleTimer: { _ in })
        stopBeforeClose(model)
        model.drainTrace = { phase in
            if phase == "joining reads" { joining.fulfill() }
            if phase == "reads finished" { XCTAssertEqual(finished.wait(timeout: .now()), .success) }
        }
        model.query = "previous"; model.reload()
        await fulfillment(of: [oldRead], timeout: 10)
        model.query = "replacement"; model.reload()
        await fulfillment(of: [fresh], timeout: 10)
        let stop = Task { await model.stopForAccountDeletion() }
        await fulfillment(of: [joining], timeout: 10)
        release.signal()
        await stop.value
        XCTAssertTrue(model.chunks.isEmpty)
    }

    func testOnTheChargerAudioStillWaitingGetsAPassAboutEveryFiveMinutes() async throws {
        let (storage, repository, coordinator) = try fixture()
        let time = BKG1Tests.FakeSystem(), power = FakePower(), scheduler = RecordingScheduler()
        let model = TranscriptsModel(storage: storage, repository: repository, coordinator: coordinator, isActive: { false },
                                     scheduler: scheduler, catchUpScheduler: OvernightRequests(), backgroundTime: time.system,
                                     power: power.power)
        stopBeforeClose(model)
        model.catchUp() // what a closed file does
        XCTAssertTrue(model.busy, "the charger starts the pass at once, as before")
        await settle { !model.transcriptionIsRunning && !model.isDraining }
        XCTAssertFalse(try repository.hasPendingClosedAudio())
        XCTAssertNotNil(model.overallTranscription, "the file still recording is waiting")
        XCTAssertEqual(scheduler.live.map(\.seconds), [BackgroundPowerPolicy.chargingInterval])
        let claimed = time.next
        scheduler.live[0].fire()
        XCTAssertTrue(model.busy, "the look starts the next pass")
        XCTAssertGreaterThan(time.next, claimed, "with background time of its own")
        await settle { !model.transcriptionIsRunning && !model.isDraining }
        XCTAssertEqual(scheduler.live.map(\.seconds), [BackgroundPowerPolicy.chargingInterval], "and the look repeats while audio waits")
        // Every claim went back to the system.
        await settle { Set(time.ended) == Set(1..<time.next) }
    }

    func testUpgradeOnlyWorkOffScreenKeepsNoTimedLook() async throws {
        // The first pass is done (the Apple draft is written, no file is still recording); only a Parakeet
        // upgrade is left, and off screen the upgrade queue's own `mayRun` is false, so a look cannot move it.
        let (storage, repository, coordinator) = try fixture(recording: false)
        let time = BKG1Tests.FakeSystem(), power = FakePower(), scheduler = RecordingScheduler()
        let upgrades = TranscriptionUpgradeQueue(repository: repository, mayRun: { false }) {
            .init(provenance: .parakeet, makeEngines: { _ in { ParakeetEngine { _ in "Upgrade words" } } })
        }
        let model = TranscriptsModel(storage: storage, repository: repository, coordinator: coordinator, isActive: { false },
                                     scheduler: scheduler, catchUpScheduler: OvernightRequests(), backgroundTime: time.system,
                                     power: power.power, upgrades: upgrades)
        stopBeforeClose(model)
        model.catchUp()
        await settle { !model.transcriptionIsRunning && !model.isDraining }
        let pending = try await upgrades.hasPendingWork()
        XCTAssertTrue(pending, "the upgrade is still waiting")
        XCTAssertFalse(try repository.hasPendingAudio(), "and no first pass is")
        XCTAssertNotNil(model.overallTranscription, "so the row would still show work")
        XCTAssertTrue(scheduler.live.isEmpty, "a look that cannot make progress is not armed")
    }

    func testUnpluggedBeforeTheLookTheBatchReturnsToHalfAnHour() async throws {
        let (storage, repository, coordinator) = try fixture()
        let time = BKG1Tests.FakeSystem(), power = FakePower(), scheduler = RecordingScheduler()
        let model = TranscriptsModel(storage: storage, repository: repository, coordinator: coordinator, isActive: { false },
                                     scheduler: scheduler, catchUpScheduler: OvernightRequests(), backgroundTime: time.system,
                                     power: power.power)
        stopBeforeClose(model)
        model.catchUp()
        await settle { !model.transcriptionIsRunning && !model.isDraining }
        XCTAssertEqual(scheduler.live.map(\.seconds), [BackgroundPowerPolicy.chargingInterval])
        power.conditions = .init(charging: false, lowPower: false, batteryLevel: 0.8)
        power.now = power.now.addingTimeInterval(BackgroundPowerPolicy.chargingInterval)
        let claimed = time.next
        scheduler.live[0].fire()
        XCTAssertFalse(model.busy, "on battery the look starts nothing")
        XCTAssertEqual(time.next, claimed, "and claims no background time")
        XCTAssertEqual(scheduler.live.map(\.seconds), [BackgroundPowerPolicy.batchInterval], "the half-hour batch as before")
    }

    func testOnBatteryAPassLeavesNoFiveMinuteLook() async throws {
        let (storage, repository, coordinator) = try fixture()
        let time = BKG1Tests.FakeSystem(), power = FakePower(), scheduler = RecordingScheduler()
        power.conditions = .init(charging: false, lowPower: false, batteryLevel: 0.8)
        let model = TranscriptsModel(storage: storage, repository: repository, coordinator: coordinator, isActive: { false },
                                     scheduler: scheduler, catchUpScheduler: OvernightRequests(), backgroundTime: time.system,
                                     power: power.power)
        stopBeforeClose(model)
        model.catchUp()
        XCTAssertEqual(scheduler.live.map(\.seconds), [BackgroundPowerPolicy.batchInterval])
        power.now = power.now.addingTimeInterval(BackgroundPowerPolicy.batchInterval)
        scheduler.live[0].fire()
        XCTAssertTrue(model.busy, "the due batch runs")
        await settle { !model.transcriptionIsRunning && !model.isDraining }
        XCTAssertNotNil(model.overallTranscription)
        XCTAssertTrue(scheduler.live.isEmpty, "on battery the next file close starts the next batch, as before")
    }

    func testLowPowerModeOnTheChargerKeepsNoTimedLook() async throws {
        let (storage, repository, coordinator) = try fixture()
        let time = BKG1Tests.FakeSystem(), power = FakePower(), scheduler = RecordingScheduler()
        power.conditions.lowPower = true
        let model = TranscriptsModel(storage: storage, repository: repository, coordinator: coordinator, isActive: { false },
                                     scheduler: scheduler, catchUpScheduler: OvernightRequests(), backgroundTime: time.system,
                                     power: power.power)
        stopBeforeClose(model)
        model.catchUp()
        XCTAssertTrue(model.busy, "a closed file on the charger still starts its pass, as before")
        await settle { !model.transcriptionIsRunning && !model.isDraining }
        XCTAssertNotNil(model.overallTranscription)
        XCTAssertTrue(scheduler.live.isEmpty)
    }

    func testLowPowerModeTurnedOnAfterTheLookWasSetStartsNothing() async throws {
        let (storage, repository, coordinator) = try fixture()
        let time = BKG1Tests.FakeSystem(), power = FakePower(), scheduler = RecordingScheduler()
        let model = TranscriptsModel(storage: storage, repository: repository, coordinator: coordinator, isActive: { false },
                                     scheduler: scheduler, catchUpScheduler: OvernightRequests(), backgroundTime: time.system,
                                     power: power.power)
        stopBeforeClose(model)
        model.catchUp()
        await settle { !model.transcriptionIsRunning && !model.isDraining }
        XCTAssertEqual(scheduler.live.map(\.seconds), [BackgroundPowerPolicy.chargingInterval])
        power.conditions.lowPower = true
        model.powerChanged()
        let claimed = time.next
        scheduler.live[0].fire()
        XCTAssertFalse(model.busy, "the look starts no pass in Low Power Mode")
        XCTAssertEqual(time.next, claimed, "and claims no background time")
        XCTAssertTrue(scheduler.live.isEmpty)
    }

    func testAPhoneThatGotHotOnTheChargerKeepsNoTimedLook() async throws {
        let gate = Gate()
        let (storage, repository, coordinator) = try fixture(gate: gate)
        let time = BKG1Tests.FakeSystem(), power = FakePower(), scheduler = RecordingScheduler()
        // Keep the pass's database work runnable under load, as in FIX1.
        // The fake clock, thermal policy and ten-second deadlines are unchanged.
        let model = TranscriptsModel(storage: storage, repository: repository, coordinator: coordinator, isActive: { false },
                                     scheduler: scheduler, catchUpScheduler: OvernightRequests(), backgroundTime: time.system,
                                     power: power.power, passWorkPriority: .userInitiated)
        let started = expectation(description: "Transcription reached the suspended decoder")
        let finished = expectation(description: "The hot pass finished its final drain")
        gate.entered = started
        model.drainTrace = { [weak model] step in
            // Ignore the launch drain. Only the pass's final handoff counts.
            guard step == "didDrain", let model, !time.cool,
                  !model.transcriptionIsRunning, !model.isDraining else { return }
            model.drainTrace = nil
            finished.fulfill()
        }
        addTeardownBlock { @MainActor in
            gate.release()
            model.drainTrace = nil
            await model.stopForAccountDeletion()
        }
        model.catchUp()
        await fulfillment(of: [started], timeout: 10)
        XCTAssertNotNil(gate.continuation)
        time.cool = false // serious or critical heat during the pass
        gate.release()
        await fulfillment(of: [finished], timeout: 10)
        XCTAssertFalse(model.transcriptionIsRunning)
        XCTAssertFalse(model.isDraining)
        XCTAssertNil(model.lastDrainError)
        XCTAssertNotNil(model.overallTranscription)
        XCTAssertTrue(scheduler.waits.isEmpty, "a timer must not be scheduled and then cancelled")
        XCTAssertTrue(scheduler.live.isEmpty, "nothing more starts until the phone cools and a file closes")
        // And a hot phone starts nothing off screen at all (the BKG1 gate, unchanged).
        let claimed = time.next
        model.catchUp()
        XCTAssertFalse(model.busy); XCTAssertEqual(time.next, claimed)
    }

    // MARK: 2. one system row only for real backlog

    func testARowNeedsRealBacklog() async {
        let rows = Rows(), assertion = rows.assertion()
        XCTAssertEqual(ContinuedTranscription.rowBacklog, 120)
        var started = await assertion.start(value: .init(completed: 0, total: 30), expire: {})
        XCTAssertFalse(started); XCTAssertEqual(rows.requests, 0, "half a minute of live audio starts no row")
        // What is still to do counts, not what the file holds.
        started = await assertion.start(value: .init(completed: 540, total: 600), expire: {})
        XCTAssertFalse(started); XCTAssertEqual(rows.requests, 0)
        started = await assertion.start(value: .init(completed: 0, total: ContinuedTranscription.rowBacklog - 0.02), expire: {})
        XCTAssertFalse(started); XCTAssertEqual(rows.requests, 0)
        started = await assertion.start(value: .init(completed: 0, total: ContinuedTranscription.rowBacklog), expire: {})
        XCTAssertTrue(started); XCTAssertEqual(rows.requests, 1, "two minutes of waiting audio does")
        // The next pass of the same catch-up reuses the row however little is left.
        started = await assertion.start(value: .init(completed: 115, total: 120), expire: {})
        XCTAssertTrue(started); XCTAssertEqual(rows.requests, 1)
        assertion.end(.finished)
        XCTAssertEqual(rows.completions, [true])
        started = await assertion.start(value: .init(completed: 120, total: 150), expire: {})
        XCTAssertFalse(started); XCTAssertEqual(rows.requests, 1, "after it ends, a small pass starts no new row")
    }

    func testOnScreenPassesOverLiveAudioStartNoSystemRow() async throws {
        let (storage, repository, coordinator) = try fixture()
        let rows = Rows(), scheduler = RecordingScheduler()
        let model = TranscriptsModel(storage: storage, repository: repository, coordinator: coordinator, isActive: { true },
                                     scheduler: scheduler, catchUpScheduler: OvernightRequests(), continued: rows.assertion())
        stopBeforeClose(model)
        model.catchUp()
        await settle { !model.busy && !scheduler.live.isEmpty }
        XCTAssertFalse(try repository.hasPendingClosedAudio(), "the pass did its work")
        // The next bit of live audio closes a file, which starts the next pass.
        _ = try audio(storage, repository, at: 200_000, frames: 50)
        await settle { try !repository.hasPendingClosedAudio() && !model.busy && scheduler.waits.count >= 2 }
        XCTAssertEqual(rows.requests, 0, "no row started or ended for a few seconds of work")
        XCTAssertFalse(model.continuationAvailable)
    }

    func testLeavingMidPassWithoutARowKeepsThePassOnItsBackgroundTime() async throws {
        let gate = Gate()
        let (storage, repository, coordinator) = try fixture(gate: gate)
        let rows = Rows(), scheduler = RecordingScheduler(), time = BKG1Tests.FakeSystem()
        var active = true
        let model = TranscriptsModel(storage: storage, repository: repository, coordinator: coordinator, isActive: { active },
                                     scheduler: scheduler, catchUpScheduler: OvernightRequests(), continued: rows.assertion(),
                                     backgroundTime: time.system)
        stopBeforeClose(model, gate: gate)
        model.catchUp()
        await settle { gate.continuation != nil }
        XCTAssertEqual(rows.requests, 0)
        // The pass claims its time first (id 1), before its drain.
        XCTAssertGreaterThan(time.next, 1, "the on-screen pass holds background time")
        XCTAssertFalse(time.ended.contains(1))
        active = false; model.enteredBackground()
        XCTAssertTrue(model.busy, "leaving Recap does not stop the pass")
        XCTAssertFalse(time.ended.contains(1), "it keeps its background time")
        gate.release()
        await settle { !model.transcriptionIsRunning && !model.isDraining }
        XCTAssertFalse(try repository.hasPendingClosedAudio(), "the pass finished off screen")
        await settle { time.ended.contains(1) }
        XCTAssertEqual(rows.requests, 0)
    }

    func testARealBacklogStillGetsOneRowThatOutlivesTheScreen() async throws {
        let gate = Gate()
        let backlog = Int(ContinuedTranscription.rowBacklog) + 5
        let (storage, repository, coordinator) = try fixture(closedSeconds: backlog, gate: gate)
        let rows = Rows(), scheduler = RecordingScheduler(), run = TranscriptionBackgroundRun()
        var active = true
        let model = TranscriptsModel(storage: storage, repository: repository, coordinator: coordinator, isActive: { active },
                                     scheduler: scheduler, catchUpScheduler: OvernightRequests(), backgroundRun: run,
                                     continued: rows.assertion())
        stopBeforeClose(model, gate: gate)
        model.catchUp()
        await settle { gate.continuation != nil }
        XCTAssertEqual(rows.requests, 1, "two minutes or more of waiting audio gets its row")
        XCTAssertTrue(run.isRunning); XCTAssertTrue(model.continuationAvailable)
        active = false; model.enteredBackground()
        XCTAssertTrue(model.busy, "the pass keeps running under the row")
        XCTAssertTrue(run.isRunning)
        XCTAssertEqual(rows.completions, [])
        gate.release()
        await settle { !model.busy && !rows.completions.isEmpty }
        XCTAssertFalse(try repository.hasPendingClosedAudio())
        XCTAssertEqual(rows.requests, 1)
        XCTAssertEqual(rows.completions, [true])
    }
}
