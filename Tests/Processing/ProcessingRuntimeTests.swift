import XCTest
@testable import Recap

final class ProcessingRuntimeTests: XCTestCase {
    private final class RefreshRecorder: ProcessingRefreshScheduling {
        var submissions = 0
        func submit(earliest: Date) { submissions += 1 }
        func cancel() {}
    }

    @MainActor func testAdmissionClosesTogetherBeforeAnyActorCanDrain() async throws {
        let f = try QueueFixture(onDisk: true)
        _ = try f.conversation([("Ready for the next deadline", t0, t0 + 5_000)])
        let http = FakeProcessingHTTP { _, _ in throw URLError(.networkConnectionLost) }
        let balanceRead = Flag()
        let runtime = ProcessingRuntime(database: f.database, defaults: try freshDefaults(),
                                        http: http, batchHTTP: FakeOpenRouterBatch(), keys: FakeKeys(), uploads: f.uploads,
                                        now: { f.now }, extractors: [], paths: P7FakePaths())
        runtime.backgroundBalance = { balanceRead.value = true }
        // Pause precisely between the synchronous fence and the first actor hop.
        let admission = runtime.transport.admission
        XCTAssertFalse(admission.isClosed)
        admission.close()
        XCTAssertTrue(runtime.batch.admission.isClosed)
        await runtime.refreshPass()
        XCTAssertFalse(balanceRead.value)
        try await runtime.transport.run()
        let changed = try await runtime.batch.pass()
        XCTAssertFalse(changed)
        XCTAssertTrue(http.uploads.isEmpty)
        XCTAssertTrue(http.probes.isEmpty)
        await runtime.stopForAccountDeletion()
        try f.database.queue.close()
    }

    @MainActor func testDeletionJoinsPushEligibilityBeforeClosingTheAccount() async throws {
        let f = try QueueFixture(onDisk: true)
        let stamp = f.now
        try f.write { db in
            try db.execute(sql: "INSERT INTO server_first_recap_cancellation VALUES('fixture',?,?)",
                           arguments: ["recap-account", stamp + 5_000])
        }
        let gate = P7Gate(), started = Flag(), cancelled = Flag(), left = Flag()
        defer { gate.open() }
        let runtime = ProcessingRuntime(database: f.database, defaults: try freshDefaults(),
                                        http: FakeProcessingHTTP { _, _ in throw CancellationError() },
                                        batchHTTP: FakeOpenRouterBatch(), keys: NoKeys(), uploads: f.uploads,
                                        now: { f.now }, extractors: [], isActive: {
            await withTaskCancellationHandler {
                started.value = true
                await gate.wait()
            } onCancel: { cancelled.value = true }
            left.value = true
            return true
        }, paths: P7FakePaths())
        let wake = Task { await runtime.handleServerRecapPush() }
        await p7WaitUntil("push checked the open handoff") { started.value }
        let closed = Flag()
        let deletion = Task {
            await runtime.stopForAccountDeletion()
            closed.value = true
            XCTAssertTrue(left.value)
        }
        await p7WaitUntil("push was cancelled") { cancelled.value || closed.value }
        XCTAssertTrue(cancelled.value)
        XCTAssertFalse(closed.value)
        gate.open()
        await deletion.value
        await wake.value
        try f.database.queue.close()
        started.value = false
        await runtime.handleServerRecapPush()
        XCTAssertFalse(started.value)
    }

    @MainActor func testMissingRuntimeResubmitsBackgroundRefresh() async {
        let refresh = RefreshRecorder()
        await ProcessingRuntime.backgroundRefresh(runtime: nil, fallback: refresh)
        XCTAssertEqual(refresh.submissions, 1)
    }

    @MainActor func testDeletionJoinsTheBackgroundRefreshAndDoesNotScheduleForADeletedAccount() async throws {
        let f = try QueueFixture(onDisk: true)
        let refresh = RefreshRecorder(), gate = P7Gate(), cancelled = Flag()
        let runtime = ProcessingRuntime(database: f.database, defaults: try freshDefaults(),
                                        http: FakeProcessingHTTP { _, _ in throw CancellationError() },
                                        batchHTTP: FakeOpenRouterBatch(), keys: NoKeys(), uploads: f.uploads,
                                        rollups: refresh, now: { f.now }, extractors: [], paths: P7FakePaths())
        defer { gate.open() }
        let started = expectation(description: "The refresh is waiting for its balance read")
        var left = false, returned = false
        runtime.backgroundBalance = {
            await withTaskCancellationHandler {
                started.fulfill()
                await gate.wait()
            } onCancel: { cancelled.value = true }
            left = true
        }
        let read = Task { await ProcessingRuntime.backgroundRefresh(runtime: runtime, fallback: refresh) }
        await fulfillment(of: [started], timeout: 5)
        let stop = Task {
            await runtime.stopForAccountDeletion()
            returned = true
            XCTAssertTrue(left, "The account is still in use")
        }
        await p7WaitUntil("held refresh cancelled or shutdown returned early") { cancelled.value || returned }
        XCTAssertTrue(cancelled.value)
        XCTAssertFalse(returned)
        gate.open()
        await stop.value
        await read.value
        XCTAssertTrue(left)
        XCTAssertEqual(refresh.submissions, 0)
    }

    @MainActor func testKickThatStartsAfterDeletionReleasesItsHoldWithoutReadingTheOldQueue() async throws {
        let f = try QueueFixture(onDisk: true)
        let background = BKG1Tests.FakeSystem()
        let queued = Box<[@Sendable () async -> Void]>([])
        let runtime = ProcessingRuntime(database: f.database, defaults: try freshDefaults(),
                                        http: FakeProcessingHTTP { _, _ in throw CancellationError() },
                                        batchHTTP: FakeOpenRouterBatch(), keys: NoKeys(), uploads: f.uploads,
                                        schedule: { queued.value.append($0) }, now: { f.now }, extractors: [], paths: P7FakePaths())
        runtime.backgroundTime = background.system
        runtime.kick()
        XCTAssertTrue(background.ended.isEmpty)
        let delayed = try XCTUnwrap(queued.value.last)
        await runtime.stopForAccountDeletion()
        XCTAssertEqual(background.ended, [1], "The scheduler may never start this callback")
        try f.database.queue.close()
        await delayed()
        XCTAssertEqual(background.ended, [1])
        let count = queued.value.count
        runtime.kick()
        XCTAssertEqual(queued.value.count, count)
    }

    @MainActor func testCancelledRefreshDoesNotStartLaterPaidSteps() async {
        var steps: [String] = []
        let task = Task { @MainActor in
            await ProcessingRuntime.runRefreshSteps(poll: {
                steps.append("poll")
                withUnsafeCurrentTask { $0?.cancel() }
            }, transport: { steps.append("transport") }, summaries: { steps.append("summaries") })
        }
        await task.value
        XCTAssertEqual(steps, ["poll"])
    }

    @MainActor func testTransportCancellationDoesNotStartSummaryRequests() async {
        var steps: [String] = []
        let task = Task { @MainActor in
            await ProcessingRuntime.runRefreshSteps(poll: { steps.append("poll") }, transport: {
                steps.append("transport")
                withUnsafeCurrentTask { $0?.cancel() }
            }, summaries: { steps.append("summaries") })
        }
        await task.value
        XCTAssertEqual(steps, ["poll", "transport"])
    }

    private func freshDefaults() throws -> AccountSettings {
        let suite = "pr1-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(AccountSettings(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return defaults
    }

    @MainActor
    func testFreshInstallBuildsRuntimeWithEmptyDefaults() throws {
        let fixture = try QueueFixture(onDisk: true)
        let defaults = try freshDefaults()
        let runtime = ProcessingRuntime.make(database: fixture.database, defaults: defaults)
        XCTAssertTrue(runtime.queue.store.database === fixture.database)
        XCTAssertEqual(try runtime.queue.store.queuedJobCount(), 0)
    }

    @MainActor
    func testFreshDefaultsWithoutKeyPausesQueuedJobWithoutSending() async throws {
        let fixture = try QueueFixture(onDisk: true)
        let defaults = try freshDefaults()
        fixture.settings = ConversationBuilder.JobSettings.current(defaults: defaults)
        let conversation = try fixture.conversation([("Keep the cedar boards", t0, t0 + 1_000)])
        let http = FakeProcessingHTTP { _, _ in
            XCTFail("A missing key must never send an upload")
            return (Data(), 500, [:])
        }
        let batchHTTP = FakeOpenRouterBatch()
        let runtime = ProcessingRuntime(database: fixture.database, defaults: defaults, http: http,
                                        batchHTTP: batchHTTP, keys: NoKeys(), uploads: fixture.uploads,
                                        now: { fixture.now }, extractors: [], paths: P7FakePaths())
        XCTAssertFalse(defaults.bool(forKey: "processing.onDeviceOnly"))
        XCTAssertEqual(try runtime.queue.store.queuedJobCount(), 1)
        try await runtime.transport.launch()
        try await runtime.transport.run()
        XCTAssertTrue(http.uploads.isEmpty)
        XCTAssertTrue(http.probes.isEmpty)
        XCTAssertTrue(batchHTTP.calls.isEmpty)
        XCTAssertEqual(fixture.settings.provider, "anthropic", "R175: a fresh install uses Claude")
        XCTAssertEqual(defaults.string(forKey: "processing.pause.provider.anthropic"), "missing_key", "a missing key is its own pause, not a refused key; it lifts when a key appears")
        XCTAssertNotNil(ProcessingPauseStore(defaults: defaults).pause(provider: .anthropic, model: fixture.settings.model))
        XCTAssertEqual(try fixture.desired(conversation).map(\.state), ["queued"])
        XCTAssertEqual(try fixture.count("SELECT COUNT(*) FROM job_attempt"), 0)
    }

    /// BLZ7. Catches: a background launch whose storage cannot open (the test host's storage
    /// never opens) returning without requesting the next processing refresh, which ends the
    /// background chain until the owner opens the app.
    @MainActor
    func testBackgroundRefreshWithoutStorageStillRequestsTheNextRefresh() async {
        XCTAssertNil(ProcessingRuntime.shared(), "the test host never opens the app's storage")
        let fake = RecordingRefresh(), saved = ProcessingRuntime.fallbackRefresher
        ProcessingRuntime.fallbackRefresher = fake
        defer { ProcessingRuntime.fallbackRefresher = saved }
        let before = Date()
        await ProcessingRuntime.backgroundRefresh()
        XCTAssertEqual(fake.submitted.count, 1)
        XCTAssertEqual(fake.cancels, 0)
        let earliest = before.addingTimeInterval(Double(ProcessingRefresh.resumeDelay) / 1000)
        XCTAssertEqual(try XCTUnwrap(fake.submitted.first).timeIntervalSince1970, earliest.timeIntervalSince1970, accuracy: 5)
    }

    /// BLZ7. Catches: an expired background refresh still reading the balance or starting
    /// topic summary requests (paid) after iOS cancelled its task, or a normal pass skipping them.
    @MainActor
    func testCancelledRefreshPassStartsNoBalanceReadOrTopicSummary() async throws {
        let fixture = try QueueFixture(onDisk: true)
        let defaults = try freshDefaults()
        let topic = try PeopleTopicsStore(database: fixture.database, now: { fixture.now }).createTopic(title: "Deck")
        try await fixture.database.queue.write { try $0.execute(sql: "UPDATE thread SET summary_dirty=1 WHERE id=?", arguments: [topic]) }
        let http = FakeProcessingHTTP { _, _ in
            XCTFail("no extraction is queued")
            return (Data(), 500, [:])
        }
        let runtime = ProcessingRuntime(database: fixture.database, defaults: defaults, http: http,
                                        batchHTTP: FakeOpenRouterBatch(), keys: FakeKeys(), uploads: fixture.uploads,
                                        now: { fixture.now }, extractors: [], isActive: { false }, paths: P7FakePaths(),
                                        jobSettings: { .openRouterFixture })
        var balanceReads = 0
        runtime.backgroundBalance = { balanceReads += 1 }
        let expired = Task { @MainActor in await runtime.refreshPass() }
        expired.cancel()  // the system's expiration, before the pass starts
        await expired.value
        XCTAssertEqual(balanceReads, 0, "no balance read after expiration")
        XCTAssertTrue(http.probes.isEmpty, "no topic summary request after expiration")
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM topic_summary_attempt"), 0)
        XCTAssertEqual(try fixture.count("SELECT summary_dirty FROM thread WHERE id=?", [topic]), 1, "the topic waits for the next pass")
        await runtime.refreshPass()
        XCTAssertEqual(balanceReads, 1)
        XCTAssertEqual(http.probes.count, 1, "the next pass sends the topic summary request")
    }
}
