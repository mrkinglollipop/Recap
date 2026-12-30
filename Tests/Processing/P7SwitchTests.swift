import XCTest
import GRDB
@testable import Recap

/// Slice P7: the "On-device only" switch (flow 11), precedence between device and cloud runs
/// (flow 4 step 2, flow 7), the redo sweep and the runtime wiring. Fakes stand in only for the
/// HTTP layer, the Keychain, the language model, the network path, the notification centre and
/// time. The model-list side of the switch is already covered by `ProviderModelTests`
/// (`testSettingsModelSelectionIsExplicitAndOnDeviceOnlyBlocksFetch` and the
/// `testOnDeviceSwitch...` tests) and is not repeated here.
final class P7SwitchTests: XCTestCase {
    private let openrouter = ConversationBuilder.JobSettings(provider: "openrouter", model: "x-ai/grok-4.7", effort: "low")
    private func reply(_ request: URLRequest, _ text: String) -> Data {
        request.url?.host == "openrouter.ai" ? router(text) : xai(text)
    }
    private let cloudReply = extraction(title: "Cloud title", items: [XItem(text: "Cloud fact")])

    private func transport(_ fixture: QueueFixture, http: ProcessingHTTP, keys: ProviderKeyStoring = FakeKeys(), pauses: ProcessingPausing? = nil,
                           onDevice: Flag, settings: ConversationBuilder.JobSettings?, maxLive: Int = 4) -> ProcessingTransport {
        var read: (@Sendable () -> ConversationBuilder.JobSettings)?
        if let settings { read = { settings } }
        return ProcessingTransport(queue: fixture.queue, http: http, keys: keys, pauses: pauses ?? fixture.pauses, isOnDeviceOnly: { onDevice.value },
                                   maxLive: maxLive, settings: read, now: { fixture.now })
    }
    /// A closed conversation with a device run applied, made before any other conversation exists.
    private func deviceRunConversation(_ fixture: QueueFixture, at start: Int64 = t0) async throws -> Int64 {
        let id = try fixture.p7Conversation([("device talk", start, start + 5_000)])
        let onDevice = Flag(); onDevice.value = true
        let applied = await fixture.p7Runner([P7FakeExtractor()], onDevice: onDevice, clock: Box(fixture.now)).pass()
        XCTAssertEqual(applied, 1)
        return id
    }
    /// Its revision moves on and its job at the old revision stops being desired: no pending job.
    private func leaveWithoutPendingJob(_ fixture: QueueFixture, _ id: Int64) throws {
        try fixture.write { db in
            try db.execute(sql: "UPDATE conversation SET transcript_rev=1 WHERE id=?", arguments: [id])
            try db.execute(sql: "UPDATE job SET state='superseded', desired=0 WHERE target=?", arguments: [String(id)])
        }
    }

    /// WRITE1 (#143): a written recap, a device recap included, is never redone automatically, so
    /// the sweep acts only on a device run whose recap is gone (Forget, or a rebuild that deleted
    /// it). The sweep tests start from that state; `testSweepLeavesARecappedDeviceRunAlone`
    /// covers the recapped one.
    private func dropRecap(_ db: Database, _ id: Int64) throws {
        try db.execute(sql: "DELETE FROM summary WHERE scope='conversation' AND scope_key=?", arguments: [String(id)])
    }
    private func dropRecap(_ fixture: QueueFixture, _ id: Int64) throws { try fixture.write { try self.dropRecap($0, id) } }

    // MARK: - Switch on: nothing is sent (flow 11)

    /// Catches: any request made with the switch on, over queued jobs, a job holding
    /// `routing_probe`, an OpenRouter batch-route job and the network-satisfied event with its sweep: no upload, no GET, no
    /// request reaching a `URLProtocol` behind the production session, no key read, no attempt,
    /// and no `fallback_redo` queued while the switch is on (decision 12).
    func testSwitchOnMakesNoRequestOfAnyKindAndReadsNoKey() async throws {
        let fixture = try QueueFixture()
        fixture.settings = openrouter
        let device = try await deviceRunConversation(fixture)
        try fixture.write { try $0.execute(sql: "UPDATE job SET state='failed', error='offline' WHERE target=?", arguments: [String(device)]) }
        _ = try fixture.p7Conversation([("queued talk", t0 + 300_000, t0 + 305_000)])
        let probe = try fixture.p7Conversation([("probe talk", t0 + 600_000, t0 + 605_000)])
        try fixture.write { try $0.execute(sql: "UPDATE job SET error='routing_probe' WHERE target=?", arguments: [String(probe)]) }
        let batch = try fixture.p7Conversation([("batch talk", t0 + 900_000, t0 + 905_000)])
        try fixture.write { db in
            try db.execute(sql: "UPDATE conversation SET transcript_rev=1 WHERE id=?", arguments: [batch])
            try ExtractionJobs.queue(db, target: String(batch), rev: 1, reason: "transcript_replaced", settings: openrouter, now: fixture.now)
        }
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM job WHERE route='batch' AND state='queued' AND desired=1"), 1)
        let before = try fixture.rows("SELECT id,state,error FROM job ORDER BY id").map(\.description)

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [P7RecordingProtocol.self]
        P7RecordingProtocol.reset()
        let fake = FakeProcessingHTTP { request, _ in (self.reply(request, self.cloudReply), 200, [:]) }
        for http in [fake as ProcessingHTTP, URLSessionProcessingHTTP(configuration: configuration)] {
            let keys = P7RecordingKeys(), onDevice = Flag(); onDevice.value = true
            let transport = self.transport(fixture, http: http, keys: keys, onDevice: onDevice, settings: openrouter)
            try await transport.launch()
            try await transport.run()
            await transport.networkSatisfied()
            await transport.onDeviceOnlyChanged()
            XCTAssertEqual(keys.reads.value, 0, "no key read")
        }
        XCTAssertTrue(fake.uploads.isEmpty, "no upload"); XCTAssertTrue(fake.probes.isEmpty, "no GET")
        XCTAssertEqual(P7RecordingProtocol.requests, [], "no request reached the session")
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM job_attempt"), 0)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM job WHERE reason='fallback_redo'"), 0)
        XCTAssertEqual(try fixture.rows("SELECT id,state,error FROM job ORDER BY id").map(\.description), before, "every job waits unchanged")
        XCTAssertEqual(try OnDeviceOnlyStatus.waitingJobs(fixture.database), 3, "Settings can say how many wait")
        XCTAssertEqual(try OnDeviceOnlyStatus.openAttempts(fixture.database), 0)
    }

    /// Catches: a switch turned on between `pick` and `process` still reading the key and
    /// building a `URLRequest` (the switch is read first in `process`). The job stays `queued`
    /// with no attempt and no body.
    func testSwitchTurnedOnBetweenPickAndProcessReadsNoKeyAndBuildsNothing() async throws {
        let fixture = try QueueFixture()
        let conversation = try fixture.p7Conversation([("hello", t0, t0 + 5_000)])
        let onDevice = Flag(), pauses = P7Pauses(), keys = P7RecordingKeys()
        pauses.onConsult = { onDevice.value = true }  // `pick` consults the pauses after it read the switch
        let http = FakeProcessingHTTP { request, _ in (self.reply(request, self.cloudReply), 200, [:]) }
        try await transport(fixture, http: http, keys: keys, pauses: pauses, onDevice: onDevice, settings: nil).run()
        XCTAssertTrue(onDevice.value, "the switch went on inside pick")
        XCTAssertEqual(keys.reads.value, 0)
        XCTAssertTrue(http.uploads.isEmpty)
        let job = try XCTUnwrap(fixture.jobs(conversation).first)
        XCTAssertEqual(job.state, "queued"); XCTAssertEqual(job.attempts, 0); XCTAssertNil(job.requestBody); XCTAssertNil(job.error)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM job_attempt"), 0)
    }

    /// Catches: an upload in flight surviving the switch, a cancelled attempt counted or left
    /// open, or an upload file left behind.
    func testSwitchOnCancelsEveryUploadInFlight() async throws {
        let fixture = try QueueFixture()
        let ids = try (0..<3).map { k in try fixture.p7Conversation([("talk \(k)", t0 + Int64(k) * 300_000, t0 + Int64(k) * 300_000 + 5_000)]) }
        let started = expectation(description: "three uploads in flight")
        started.expectedFulfillmentCount = 3
        let http = FakeProcessingHTTP { request, _ in
            started.fulfill()
            try await Task.sleep(nanoseconds: 30_000_000_000)
            return (self.reply(request, self.cloudReply), 200, [:])
        }
        let onDevice = Flag()
        let transport = self.transport(fixture, http: http, onDevice: onDevice, settings: nil)
        let pass = Task { try await transport.run() }
        await fulfillment(of: [started], timeout: 10)
        onDevice.value = true
        await transport.onDeviceOnlyChanged()
        try await pass.value
        XCTAssertEqual(http.uploads.count, 3)
        for id in ids {
            let job = try XCTUnwrap(fixture.jobs(id).first)
            XCTAssertEqual(job.state, "queued"); XCTAssertEqual(job.attempts, 0, "a cancel by the switch is not counted")
        }
        XCTAssertEqual(try fixture.rows("SELECT outcome FROM job_attempt").map { $0["outcome"] as String }, ["unknown", "unknown", "unknown"])
        XCTAssertEqual(try OnDeviceOnlyStatus.openAttempts(fixture.database), 0)
        XCTAssertEqual(fixture.uploadFiles(), [])
    }

    /// Catches (fix 1, Codex 1): a routing probe's GET suspended when the switch goes on running
    /// to its end. It is cancelled, settles nothing (the job waits exactly as it was, to probe
    /// again later), and nothing is sent after it, by this pass or a later one.
    func testSwitchOnCancelsASuspendedRoutingProbe() async throws {
        let fixture = try QueueFixture()
        fixture.settings = openrouter
        let conversation = try fixture.p7Conversation([("probe talk", t0, t0 + 5_000)])
        try fixture.write { try $0.execute(sql: "UPDATE job SET error='routing_probe' WHERE target=?", arguments: [String(conversation)]) }
        let before = try fixture.rows("SELECT id,state,error,attempts,next_attempt_at FROM job ORDER BY id").map(\.description)
        let cancelled = Flag()
        let http = FakeProcessingHTTP { request, _ in (self.reply(request, self.cloudReply), 200, [:]) }
        http.probe = { _ in
            do { try await Task.sleep(nanoseconds: 3_000_000_000) } catch { cancelled.value = true; throw error }
            return (Data(), 500)
        }
        let onDevice = Flag()
        let transport = self.transport(fixture, http: http, onDevice: onDevice, settings: openrouter)
        let pass = Task { try await transport.run() }
        await p7WaitUntil("the probe's GET in flight") { http.probes.count == 1 }
        onDevice.value = true
        await transport.onDeviceOnlyChanged()
        try await pass.value
        XCTAssertTrue(cancelled.value, "the suspended GET was cancelled")
        try await transport.run()
        await transport.networkSatisfied()
        XCTAssertEqual(http.probes.count, 1, "nothing sent after"); XCTAssertTrue(http.uploads.isEmpty)
        XCTAssertEqual(try fixture.rows("SELECT id,state,error,attempts,next_attempt_at FROM job ORDER BY id").map(\.description), before, "the job waits as it was")
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM job_attempt"), 0)
    }

    /// Catches: a switch flipped during a submission (after `prepare`, or after the file is
    /// written) still uploading. Each job is back to `queued` with one uncounted `unknown` attempt.
    func testSwitchFlippedDuringASendIsSerialized() async throws {
        for point in ["prepared", "fileWritten"] {
            let fixture = try QueueFixture()
            let conversation = try fixture.p7Conversation([("hello", t0, t0 + 5_000)])
            let http = FakeProcessingHTTP { request, _ in (self.reply(request, self.cloudReply), 200, [:]) }
            let onDevice = Flag()
            let transport = self.transport(fixture, http: http, onDevice: onDevice, settings: nil)
            await transport.setHook { step in
                switch step {
                case .prepared where point == "prepared", .fileWritten where point == "fileWritten": onDevice.value = true
                default: break
                }
            }
            try await transport.run()
            XCTAssertTrue(http.uploads.isEmpty, point)
            let job = try XCTUnwrap(fixture.jobs(conversation).first)
            XCTAssertEqual(job.state, "queued", point); XCTAssertEqual(job.attempts, 0, point)
            XCTAssertEqual(try fixture.rows("SELECT outcome FROM job_attempt").map { $0["outcome"] as String }, ["unknown"], point)
            XCTAssertEqual(fixture.uploadFiles(), [], point)
        }
    }

    // MARK: - Precedence (flow 4 step 2, flow 7)

    /// Catches: a cloud result not replacing device output: `run_id`, items and summary (with
    /// its flags) must be the cloud's; the device run row stays as history.
    func testCloudResultReplacesADeviceRun() async throws {
        let fixture = try QueueFixture()
        let conversation = try await deviceRunConversation(fixture)
        let deviceRun: Int64 = try XCTUnwrap(fixture.scalar("SELECT run_id FROM conversation WHERE id=?", [conversation]))
        try fixture.extract(conversation, cloudReply)
        let cloudRun: Int64 = try XCTUnwrap(fixture.scalar("SELECT id FROM run WHERE job_id IS NOT NULL"))
        XCTAssertEqual(try fixture.scalar("SELECT run_id FROM conversation WHERE id=?", [conversation]) as Int64?, cloudRun)
        XCTAssertEqual(try fixture.items(conversation).map(\.text), ["Cloud fact"])
        XCTAssertEqual(try fixture.items(conversation).map(\.runID), [cloudRun])
        let summary = try XCTUnwrap(fixture.store.summary(scope: "conversation", key: String(conversation)))
        XCTAssertEqual(summary.runID, cloudRun)
        XCTAssertEqual(summary.body, #"{"continues_previous":false,"gist":"Gist","looks_like_two":false,"title":"Cloud title"}"#)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM run WHERE id=? AND origin='device'", [deviceRun]), 1)
    }

    /// Catches: a device result applied over a cloud run, whether the device pass started
    /// before the cloud apply and finished after it, or started after it.
    func testDeviceResultAfterACloudRunIsNotApplied() async throws {
        let fixture = try QueueFixture()
        let conversation = try fixture.p7Conversation([("hello", t0, t0 + 5_000)])
        let gate = P7Gate()
        let extractor = P7FakeExtractor(run: { input in await gate.wait(); return P7FakeExtractor.standard(input) })
        let onDevice = Flag(); onDevice.value = true
        let runner = fixture.p7Runner([extractor], onDevice: onDevice, clock: Box(fixture.now))
        let pass = Task { await runner.pass() }
        await p7WaitUntil("extracting") { extractor.inputs.count == 1 }
        try fixture.extract(conversation, cloudReply)
        let cloudItems = try fixture.items(conversation)
        gate.open()
        var applied = await pass.value
        XCTAssertEqual(applied, 0, "started before, finished after")
        applied = await runner.pass()
        XCTAssertEqual(applied, 0, "started after")
        XCTAssertEqual(extractor.inputs.count, 1)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM run WHERE origin='device'"), 0)
        XCTAssertEqual(try fixture.items(conversation), cloudItems)
    }

    /// Catches: an owner-confirmed provisional item lost to the cloud result. The cloud request
    /// lists it under KEEP; a result with `same_as` keeps it and sets `last_seen_run_id`; one
    /// without keeps it and inserts the overlapping new item with `dup_of`.
    func testConfirmedProvisionalItemSurvivesTheCloudResult() async throws {
        for variant in ["same_as", "overlap"] {
            let fixture = try QueueFixture()
            let conversation = try await deviceRunConversation(fixture)
            let provisional = try XCTUnwrap(fixture.items(conversation).first)
            try fixture.store.confirm(uid: provisional.uid)
            let prepared = try fixture.prepare(try XCTUnwrap(fixture.desired(conversation).first))
            XCTAssertTrue(input(of: prepared.body).contains("KEEP (owner-confirmed; do not re-emit; set same_as if found again): i\(provisional.id) fact \"Device fact\""), variant)
            let reply = variant == "same_as" ? extraction(items: [XItem(text: "Device fact again", sameAs: "i\(provisional.id)")])
                                             : extraction(items: [XItem(text: "A paraphrase", chunks: ["c1"])])
            XCTAssertEqual(try fixture.respond(prepared, reply), .received)
            try fixture.queue.applyReady()
            let cloudRun: Int64 = try XCTUnwrap(fixture.scalar("SELECT id FROM run WHERE job_id IS NOT NULL"))
            let items = try fixture.items(conversation)
            let kept = try XCTUnwrap(items.first { $0.uid == provisional.uid }, variant)
            XCTAssertEqual(kept.ownerState, "confirmed"); XCTAssertEqual(kept.runID, provisional.runID); XCTAssertEqual(kept.text, "Device fact")
            if variant == "same_as" {
                XCTAssertEqual(items.count, 1); XCTAssertEqual(kept.lastSeenRunID, cloudRun)
            } else {
                XCTAssertEqual(items.count, 2)
                XCTAssertEqual(items.first { $0.text == "A paraphrase" }?.dupOf, provisional.id)
            }
            XCTAssertEqual(try fixture.scalar("SELECT run_id FROM conversation WHERE id=?", [conversation]) as Int64?, cloudRun)
        }
    }

    // MARK: - Redo sweep (flow 7, last bullet)

    /// Catches: a device-run conversation with no pending job left without a cloud redo. A new
    /// key is queued with reason `fallback_redo`; a failed job at the same key is revived with
    /// its attempts reset and its old reason kept (decision 8: it can spend again).
    func testSweepQueuesFallbackRedoOrRevivesTheFailedJob() async throws {
        let fixture = try QueueFixture()
        let fresh = try await deviceRunConversation(fixture)
        let failed = try await deviceRunConversation(fixture, at: t0 + 300_000)
        try leaveWithoutPendingJob(fixture, fresh)
        try fixture.write { try $0.execute(sql: "UPDATE job SET state='failed', attempts=5, error='offline' WHERE target=?", arguments: [String(failed)]) }
        try dropRecap(fixture, fresh); try dropRecap(fixture, failed)
        let queued = try LocalExtractorRunner.redoSweep(database: fixture.database, settings: fixture.settings, now: fixture.now)
        XCTAssertEqual(queued, 2)
        let redo = try XCTUnwrap(fixture.desired(fresh).first)
        XCTAssertEqual(redo.reason, "fallback_redo"); XCTAssertEqual(redo.inputRev, 1); XCTAssertEqual(redo.state, "queued")
        let revived = try XCTUnwrap(fixture.desired(failed).first)
        XCTAssertEqual(revived.state, "queued"); XCTAssertEqual(revived.attempts, 0); XCTAssertNil(revived.error)
        XCTAssertEqual(revived.reason, "new", "a revived job keeps its old reason")
        XCTAssertEqual(try fixture.queue.due().prefix(2).map(\.id).sorted(), [redo.id, revived.id].sorted())
    }

    /// Catches: the sweep queuing where a job is pending, the run is a cloud run, or the
    /// conversation is not closed.
    func testSweepQueuesNothingWhereAJobIsPendingTheRunIsCloudOrNotClosed() async throws {
        let fixture = try QueueFixture()
        _ = try await deviceRunConversation(fixture)  // its `new` job is still queued: pending
        let reopened = try await deviceRunConversation(fixture, at: t0 + 300_000)
        let cloud = try fixture.p7Conversation([("cloud talk", t0 + 600_000, t0 + 605_000)])
        try fixture.extract(cloud, cloudReply)
        // Last, so no later drain closes it again.
        try leaveWithoutPendingJob(fixture, reopened)
        try fixture.write { try $0.execute(sql: "UPDATE conversation SET state='open' WHERE id=?", arguments: [reopened]) }
        let before = try fixture.count("SELECT count(*) FROM job")
        let queued = try LocalExtractorRunner.redoSweep(database: fixture.database, settings: fixture.settings, now: fixture.now)
        XCTAssertEqual(queued, 0)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM job"), before)
    }

    /// Catches (WRITE1 #143): the sweep rewriting a written device recap. A recapped device run
    /// with no pending job, and one whose cloud job failed `offline` (revivable), get no
    /// `fallback_redo`, no revive and no spent budget, directly and through every transport
    /// trigger (switch off, network satisfied, kick); nothing is sent and the recap stays.
    func testSweepLeavesARecappedDeviceRunAlone() async throws {
        let fixture = try QueueFixture(), budget = RedoReviveBudget()
        let fresh = try await deviceRunConversation(fixture)
        let failed = try await deviceRunConversation(fixture, at: t0 + 300_000)
        try leaveWithoutPendingJob(fixture, fresh)
        try fixture.write { try $0.execute(sql: "UPDATE job SET state='failed', attempts=5, error='offline' WHERE target=?", arguments: [String(failed)]) }
        let jobs = try fixture.rows("SELECT * FROM job ORDER BY id").map(\.description)
        let recaps = try fixture.rows("SELECT * FROM summary WHERE scope='conversation' ORDER BY scope_key").map(\.description)
        XCTAssertEqual(recaps.count, 2)
        XCTAssertEqual(try LocalExtractorRunner.redoSweep(database: fixture.database, settings: fixture.settings, now: fixture.now, budget: budget), 0)
        let http = FakeProcessingHTTP { request, _ in (self.reply(request, self.cloudReply), 200, [:]) }
        let transport = self.transport(fixture, http: http, onDevice: Flag(), settings: fixture.settings)
        await transport.onDeviceOnlyChanged()
        await transport.networkSatisfied()
        await transport.sweepThenRun()
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM job WHERE reason='fallback_redo'"), 0)
        XCTAssertEqual(try fixture.rows("SELECT * FROM job ORDER BY id").map(\.description), jobs, "no job queued or revived")
        XCTAssertEqual(try fixture.rows("SELECT * FROM summary WHERE scope='conversation' ORDER BY scope_key").map(\.description), recaps)
        XCTAssertEqual(budget.remaining(failed), RedoReviveBudget.maxRevivesPerConversation)
        XCTAssertTrue(http.uploads.isEmpty)
    }

    /// A device-run conversation with no pending job whose generation at the sweep's key
    /// (revision 1, the fixture's settings) has the rows given as (part, parts, state, error).
    /// Parts after the first are copies of part 1 with their own key and the same generation.
    private func generation(_ fixture: QueueFixture, _ rows: [(Int, Int, String, String?)]) async throws -> (Int64, String) {
        let conversation = try await deviceRunConversation(fixture)
        try leaveWithoutPendingJob(fixture, conversation)
        let key = { (part: Int) in ConversationBuilder.jobKeys(target: String(conversation), part: part, inputRev: 1, settings: fixture.settings) }
        try fixture.write { db in
            try self.dropRecap(db, conversation)
            try ExtractionJobs.queue(db, target: String(conversation), rev: 1, reason: "stale", settings: fixture.settings, now: fixture.now)
            let first = try XCTUnwrap(Int64.fetchOne(db, sql: "SELECT id FROM job WHERE job_key=?", arguments: [key(1).key]))
            for (part, parts, state, error) in rows {
                if part > 1 {
                    try db.execute(sql: """
                        INSERT INTO job(job_key,generation,desired,kind,target,part,parts,input_rev,reason,route,state,provider,model,effort,prompt_version,schema_version,created_at,updated_at)
                        SELECT ?,generation,desired,kind,target,?,parts,input_rev,reason,route,state,provider,model,effort,prompt_version,schema_version,created_at,updated_at
                        FROM job WHERE id=?
                        """, arguments: [key(part).key, part, first])
                }
                try db.execute(sql: "UPDATE job SET parts=?, state=?, error=?, attempts=? WHERE job_key=?",
                               arguments: [parts, state, error, state == "failed" ? 5 : 0, key(part).key])
            }
        }
        return (conversation, key(1).generation)
    }

    /// Catches (fix 4, Muse P3): the R134 filter reading the generation's `sibling_failed`
    /// rows, or rows from an earlier, larger split, instead of its root codes. A 2-part
    /// generation failed as `lost` + `sibling_failed` is revived whole and spends one revive;
    /// `malformed` + `sibling_failed` is not, nor is one with no root at all (all
    /// `sibling_failed`); a stale failed part 3 (`part > parts`) neither blocks a revive nor
    /// spends one.
    func testSweepReadsTheRootCodesOfAMultipartGeneration() async throws {
        func states(_ fixture: QueueFixture, _ generation: String) throws -> [String] {
            try fixture.rows("SELECT state FROM job WHERE generation=? ORDER BY part", [generation]).map { $0["state"] as String }
        }
        func sweep(_ fixture: QueueFixture, _ budget: RedoReviveBudget) throws -> Int {
            try LocalExtractorRunner.redoSweep(database: fixture.database, settings: fixture.settings, now: fixture.now, budget: budget)
        }
        do {
            let fixture = try QueueFixture(), budget = RedoReviveBudget()
            let (conversation, generation) = try await self.generation(fixture, [(1, 2, "failed", "lost"), (2, 2, "failed", "sibling_failed")])
            XCTAssertEqual(try sweep(fixture, budget), 1, "lost + sibling_failed")
            XCTAssertEqual(try states(fixture, generation), ["queued", "queued"], "revived whole")
            XCTAssertEqual(budget.remaining(conversation), 2, "a multipart revive spends once")
        }
        for (name, rows) in [("malformed + sibling_failed", [(1, 2, "failed", "malformed;malformed=1"), (2, 2, "failed", "sibling_failed")]),
                             ("no root", [(1, 2, "failed", "sibling_failed"), (2, 2, "failed", "sibling_failed")])] as [(String, [(Int, Int, String, String?)])] {
            let fixture = try QueueFixture(), budget = RedoReviveBudget()
            let (conversation, generation) = try await self.generation(fixture, rows)
            let before = try fixture.rows("SELECT * FROM job ORDER BY id").map(\.description)
            XCTAssertEqual(try sweep(fixture, budget), 0, name)
            XCTAssertEqual(try states(fixture, generation), ["failed", "failed"], name)
            XCTAssertEqual(try fixture.rows("SELECT * FROM job ORDER BY id").map(\.description), before, name)
            XCTAssertEqual(budget.remaining(conversation), 3, name)
        }
        do {
            let fixture = try QueueFixture(), budget = RedoReviveBudget()
            let (conversation, _) = try await self.generation(fixture, [(1, 2, "failed", "lost"), (2, 2, "failed", "sibling_failed"), (3, 2, "failed", "malformed;malformed=1")])
            XCTAssertEqual(try sweep(fixture, budget), 1, "a stale malformed part 3 does not block")
            XCTAssertEqual(budget.remaining(conversation), 2)
        }
        do {
            let fixture = try QueueFixture(), budget = RedoReviveBudget()
            let (conversation, generation) = try await self.generation(fixture, [(1, 2, "superseded", nil), (2, 2, "superseded", nil), (3, 2, "failed", "lost")])
            XCTAssertEqual(try sweep(fixture, budget), 1, "the superseded split comes back")
            XCTAssertEqual(try states(fixture, generation).prefix(2), ["queued", "queued"])
            XCTAssertEqual(budget.remaining(conversation), 3, "a stale failed part 3 spends nothing")
        }
    }

    /// Catches: turning the switch off not sweeping before it sends (the device run would wait
    /// for an Improve), or the redo not reaching the cloud.
    func testSwitchOffRunsTheSweepThenASend() async throws {
        let fixture = try QueueFixture()
        let conversation = try await deviceRunConversation(fixture)
        try leaveWithoutPendingJob(fixture, conversation)
        try dropRecap(fixture, conversation)
        let http = FakeProcessingHTTP { request, _ in (self.reply(request, self.cloudReply), 200, [:]) }
        await transport(fixture, http: http, onDevice: Flag(), settings: fixture.settings).onDeviceOnlyChanged()
        XCTAssertEqual(http.uploads.count, 1)
        let job = try XCTUnwrap(fixture.jobs(conversation).last)
        XCTAssertEqual(job.reason, "fallback_redo"); XCTAssertEqual(job.state, "done")
        XCTAssertEqual(try fixture.scalar("SELECT r.origin FROM conversation c JOIN run r ON r.id=c.run_id WHERE c.id=?", [conversation]) as String?, "cloud")
        XCTAssertEqual(try fixture.items(conversation).map(\.text), ["Cloud fact"])
    }

    /// Catches: a sweep from a transport built without settings (P6's tests), which would
    /// queue jobs under no persisted choice.
    func testWithoutSettingsThereIsNoSweep() async throws {
        let fixture = try QueueFixture()
        let conversation = try await deviceRunConversation(fixture)
        try leaveWithoutPendingJob(fixture, conversation)
        let before = try fixture.count("SELECT count(*) FROM job")
        let http = FakeProcessingHTTP { request, _ in (self.reply(request, self.cloudReply), 200, [:]) }
        let transport = self.transport(fixture, http: http, onDevice: Flag(), settings: nil)
        await transport.onDeviceOnlyChanged()
        await transport.networkSatisfied()
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM job"), before)
        XCTAssertTrue(http.uploads.isEmpty)
    }

    // MARK: - Runtime

    private func defaults(onDevice: Bool) throws -> AccountSettings {
        let suite = "p7-runtime-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(AccountSettings(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        defaults.set("openrouter", forKey: "processing.provider")
        defaults.set("x-ai/grok-4.7", forKey: "processing.model.openrouter")
        defaults.set(onDevice, forKey: "processing.onDeviceOnly")
        return defaults
    }

    /// Catches: the path monitor counting every satisfied report (a flapping path sweeping again
    /// and again), not counting the first, or a sweep while the switch is on.
    @MainActor func testPathSatisfiedTwiceInARowSweepsOnceAndNeverWhileTheSwitchIsOn() async throws {
        let fixture = try QueueFixture()
        let conversation = try await deviceRunConversation(fixture)
        try leaveWithoutPendingJob(fixture, conversation)
        try dropRecap(fixture, conversation)
        let defaults = try defaults(onDevice: true)
        let scheduled = Box<[@Sendable () async -> Void]>([])
        let paths = P7FakePaths()
        let http = FakeProcessingHTTP { request, _ in throw URLError(.notConnectedToInternet) }
        let runtime = ProcessingRuntime(database: fixture.database, defaults: defaults, http: http, keys: FakeKeys(), uploads: fixture.uploads,
                                        schedule: { scheduled.value.append($0) }, now: { fixture.now }, extractors: [P7FakeExtractor()], isActive: { true },
                                        paths: paths, lifecycle: NotificationCenter(), jobSettings: { .openRouterFixture })
        XCTAssertFalse(paths.started, "nothing starts in init")
        runtime.launch()
        XCTAssertTrue(paths.started)
        XCTAssertEqual(scheduled.value.count, 1, "the transport's launch")
        paths.report(true)
        await p7WaitUntil("first satisfied report") { scheduled.value.count == 2 }
        paths.report(true)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(scheduled.value.count, 2, "satisfied twice in a row counts once")
        paths.report(false)
        try await Task.sleep(nanoseconds: 50_000_000)
        paths.report(true)
        await p7WaitUntil("satisfied after unsatisfied") { scheduled.value.count == 3 }

        await scheduled.value[1]()  // the switch is on: no sweep
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM job WHERE reason='fallback_redo'"), 0)
        defaults.set(false, forKey: "processing.onDeviceOnly")
        await scheduled.value[2]()
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM job WHERE reason='fallback_redo' AND desired=1"), 1)
        XCTAssertEqual(http.uploads.count, 1, "the sweep is followed by a pass")
        XCTAssertEqual(try fixture.jobs(conversation).last?.error, "offline")
        runtime.paths.cancel()
    }

    /// Catches: a fallback pass going on after the app left the foreground, or applying the
    /// conversation in flight.
    @MainActor func testDidEnterBackgroundCancelsARunningFallbackPass() async throws {
        let fixture = try QueueFixture()
        _ = try fixture.p7Conversation([("hello", t0, t0 + 5_000)])
        let entered = P7Gate(), cancelled = P7Gate()
        let extractor = P7FakeExtractor(run: { input in
            try await withTaskCancellationHandler {
                entered.open()
                await cancelled.wait()
                try Task.checkCancellation()
                return P7FakeExtractor.standard(input)
            } onCancel: { cancelled.open() }
        })
        let lifecycle = NotificationCenter()
        let tasks = Box<[Task<Void, Never>]>([])
        let http = FakeProcessingHTTP { request, _ in (self.reply(request, self.cloudReply), 200, [:]) }
        let runtime = ProcessingRuntime(database: fixture.database, defaults: try defaults(onDevice: true), http: http, keys: FakeKeys(), uploads: fixture.uploads,
                                        schedule: { work in tasks.value.append(Task { await work() }) }, now: { fixture.now }, extractors: [extractor], isActive: { true },
                                        paths: P7FakePaths(), lifecycle: lifecycle, jobSettings: { .openRouterFixture })
        runtime.kick()
        await entered.wait()
        XCTAssertEqual(extractor.inputs.count, 1)
        lifecycle.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        await cancelled.wait()
        for task in tasks.value { await task.value }
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM run"), 0)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM item"), 0)
        let running = await runtime.runner.isRunning; XCTAssertFalse(running)
        XCTAssertTrue(http.uploads.isEmpty)
    }

    /// A device-run conversation behind its revision whose cloud job at the new revision failed
    /// after 5 counted `lost` attempts (a state production reaches; uncounted `offline` never
    /// fails, fix 2), closed 11 minutes ago: the fallback may run it again, and only a redo sweep
    /// brings the failed job back. Returns the fixture, the conversation, the
    /// runtime's defaults, its device run and an extractor held until `release` is set (it
    /// honours cancellation).
    @MainActor private func failedRedo(onDevice: Bool, code: String = "lost") async throws -> (QueueFixture, Int64, AccountSettings, Int64, P7FakeExtractor, Flag) {
        let fixture = try QueueFixture()
        let conversation = try await deviceRunConversation(fixture)
        let deviceRun: Int64 = try XCTUnwrap(fixture.scalar("SELECT run_id FROM conversation WHERE id=?", [conversation]))
        let defaults = try defaults(onDevice: onDevice)
        let settings = ConversationBuilder.JobSettings.openRouterFixture
        try fixture.write { db in
            try db.execute(sql: "UPDATE conversation SET transcript_rev=1 WHERE id=?", arguments: [conversation])
            try db.execute(sql: "UPDATE job SET state='superseded', desired=0 WHERE target=?", arguments: [String(conversation)])
            try self.dropRecap(db, conversation)
            // `stale` goes live (`transcript_replaced` would take the batch route, which xAI never sends).
            try ExtractionJobs.queue(db, target: String(conversation), rev: 1, reason: "stale", settings: settings, now: fixture.now)
            try db.execute(sql: "UPDATE job SET state='failed', attempts=5, error=? WHERE target=? AND desired=1", arguments: [code, String(conversation)])
        }
        fixture.now += 11 * 60_000
        let release = Flag()
        let extractor = P7FakeExtractor(run: { input in
            while !release.value { try await Task.sleep(nanoseconds: 2_000_000) }
            return P7FakeExtractor.standard(input)
        })
        return (fixture, conversation, defaults, deviceRun, extractor, release)
    }

    /// After the event: no device result landed (the device run is still the old one), and the
    /// failed cloud job was brought back by a sweep (with the switch off, `kick()`'s own sweep
    /// may be the one, fix 2) and reached the transport.
    private func assertRedoWithoutALateDeviceResult(_ fixture: QueueFixture, _ conversation: Int64, deviceRun: Int64, http: FakeProcessingHTTP,
                                                   _ event: String, line: UInt = #line) throws {
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM run WHERE origin='device'"), 1, "\(event): no device result after the event", line: line)
        XCTAssertEqual(try fixture.scalar("SELECT run_id FROM conversation WHERE id=?", [conversation]) as Int64?, deviceRun, event, line: line)
        let job = try XCTUnwrap(fixture.desired(conversation).first, event, line: line)
        XCTAssertNotEqual(job.state, "failed", "\(event): the sweep revived the failed job", line: line)
        XCTAssertEqual(job.reason, "stale", "\(event): the revived job keeps its reason", line: line)
        XCTAssertFalse(http.uploads.isEmpty, "\(event): the redo reached the transport", line: line)
    }

    /// Catches (fix 1, Codex 3): turning the switch off while a fallback pass extracts. Without
    /// coordination the sweep looks first, then the device result lands, and the failed cloud
    /// job stays failed under provisional output. The pass is cancelled and awaited first.
    @MainActor func testSwitchOffStopsTheFallbackPassBeforeTheSweep() async throws {
        let (fixture, conversation, defaults, deviceRun, extractor, release) = try await failedRedo(onDevice: true)
        let tasks = Box<[Task<Void, Never>]>([])
        let http = FakeProcessingHTTP { request, _ in throw URLError(.notConnectedToInternet) }
        let runtime = ProcessingRuntime(database: fixture.database, defaults: defaults, http: http, keys: FakeKeys(), uploads: fixture.uploads,
                                        schedule: { work in tasks.value.append(Task { await work() }) }, now: { fixture.now },
                                        extractors: [extractor], isActive: { true }, paths: P7FakePaths(), lifecycle: NotificationCenter(), jobSettings: { .openRouterFixture })
        runtime.kick()
        await p7WaitUntil("extracting") { extractor.inputs.count == 1 }
        defaults.set(false, forKey: "processing.onDeviceOnly")
        NotificationCenter.default.post(name: ProviderSettings.didChange, object: nil, userInfo: ["change": "onDeviceOnly"])
        await p7WaitUntil("the switch-off work") { tasks.value.count == 2 }
        await tasks.value[1].value
        release.value = true
        for task in tasks.value { await task.value }
        try assertRedoWithoutALateDeviceResult(fixture, conversation, deviceRun: deviceRun, http: http, "switch off")
        withExtendedLifetime(runtime) {}
    }

    /// LCL1 removed automatic device fallback while Cloud is selected. A network edge therefore
    /// has no local pass to cancel; it still sweeps and sends the existing device run's cloud redo.
    @MainActor func testNetworkSatisfiedStopsTheFallbackPassBeforeTheSweep() async throws {
        let (fixture, conversation, defaults, deviceRun, extractor, _) = try await failedRedo(onDevice: false)
        let tasks = Box<[Task<Void, Never>]>([])
        let http = FakeProcessingHTTP { request, _ in throw URLError(.notConnectedToInternet) }
        let runtime = ProcessingRuntime(database: fixture.database, defaults: defaults, http: http, keys: FakeKeys(), uploads: fixture.uploads,
                                        schedule: { work in tasks.value.append(Task { await work() }) }, now: { fixture.now },
                                        extractors: [extractor], isActive: { true }, paths: P7FakePaths(), lifecycle: NotificationCenter(), jobSettings: { .openRouterFixture })
        let pass = Task { await runtime.runner.pass() }
        let applied = await pass.value
        XCTAssertEqual(applied, 0)
        XCTAssertTrue(extractor.inputs.isEmpty, "Cloud selection never starts a local extractor")
        XCTAssertTrue(http.uploads.isEmpty, "the failed job is not sent before the sweep")
        runtime.pathChanged(true)
        XCTAssertEqual(tasks.value.count, 1)
        await tasks.value[0].value
        try assertRedoWithoutALateDeviceResult(fixture, conversation, deviceRun: deviceRun, http: http, "network satisfied")
    }

    /// LCL1: a failed cloud job never runs a local model while Cloud is selected. A job given up after cut calls
    /// retries in the cloud once the app opens, within the sweep's three-per-process budget.
    @MainActor func testAGivenUpCloudRecapIsRetriedInTheCloudWhenTheAppIsOpen() async throws {
        let fixture = try QueueFixture()
        let conversation = try fixture.p7Conversation([("hello there", t0, t0 + 5_000)])
        let defaults = try defaults(onDevice: false)
        let tasks = Box<[Task<Void, Never>]>([])
        let onScreen = Flag()
        let http = FakeProcessingHTTP { _, _ in
            guard onScreen.value else { throw URLError(.networkConnectionLost) }
            return (router(extraction(items: [XItem(text: "Recovered recap")])), 200, [:])
        }
        let runtime = ProcessingRuntime(database: fixture.database, defaults: defaults, http: http, keys: FakeKeys(), uploads: fixture.uploads,
                                        schedule: { work in tasks.value.append(Task { await work() }) }, now: { fixture.now },
                                        extractors: [P7FakeExtractor()], isActive: { onScreen.value }, paths: P7FakePaths(), lifecycle: NotificationCenter(), jobSettings: { .openRouterFixture })
        let attemptsToGiveUp = ProcessingQueue.freeInterrupts + ProcessingQueue.maxAttempts
        for _ in 0..<attemptsToGiveUp {
            try await runtime.transport.run()
            fixture.now += 2 * 3_600_000 + 60_000
        }
        let job = try XCTUnwrap(fixture.desired(conversation).first)
        XCTAssertEqual(job.state, "failed"); XCTAssertEqual(job.attempts, ProcessingQueue.maxAttempts)
        XCTAssertEqual(ProcessingQueue.marks(job.error).interrupted, attemptsToGiveUp)
        XCTAssertEqual(http.uploads.count, attemptsToGiveUp)

        onScreen.value = true
        runtime.pathChanged(true)
        await drain(tasks)
        XCTAssertEqual(http.uploads.count, attemptsToGiveUp + 1)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM run WHERE job_id=? AND applied=1 AND origin='cloud'", [job.id]), 1)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM run WHERE origin='device'"), 0)
    }

    /// A call iOS cuts off screen (connection dropped or cancelled at the end of background time) may be
    /// billed but never answered: the first two cuts are free, later ones count, so retries are bounded.
    @MainActor func testCutsOffScreenAreFreeTwiceThenBounded() async throws {
        for cut in [URLError(.networkConnectionLost), URLError(.cancelled)] {  // each cut kind
            let fixture = try QueueFixture()
            let conversation = try fixture.p7Conversation([("hello there", t0, t0 + 5_000)])
            let http = FakeProcessingHTTP { _, _ in throw cut }
            let runtime = ProcessingRuntime(database: fixture.database, defaults: try defaults(onDevice: false), http: http, keys: FakeKeys(),
                                            uploads: fixture.uploads, schedule: { _ in }, now: { fixture.now },
                                            extractors: [P7FakeExtractor()], isActive: { false }, paths: P7FakePaths(), lifecycle: NotificationCenter(), jobSettings: { .openRouterFixture })
            for _ in 0..<(ProcessingQueue.freeInterrupts + ProcessingQueue.maxAttempts) {
                try await runtime.transport.run()
                fixture.now += 2 * 3_600_000
            }
            // Two cuts are free; every later one counts, so it cannot loop forever (a cut call may be billed).
            let job = try XCTUnwrap(fixture.desired(conversation).first)
            XCTAssertEqual(http.uploads.count, ProcessingQueue.freeInterrupts + ProcessingQueue.maxAttempts, "\(cut.code)")
            XCTAssertEqual(job.state, "failed", "\(cut.code)"); XCTAssertEqual(job.attempts, ProcessingQueue.maxAttempts)
            XCTAssertEqual(ProcessingQueue.marks(job.error).interrupted, ProcessingQueue.freeInterrupts + ProcessingQueue.maxAttempts)
        }
    }

    /// The first cuts do not use up an attempt: two off-screen cuts leave the job queued with none counted.
    @MainActor func testTwoCutsOffScreenLeaveTheRecapJobUncounted() async throws {
        let fixture = try QueueFixture()
        let conversation = try fixture.p7Conversation([("hello there", t0, t0 + 5_000)])
        let http = FakeProcessingHTTP { _, _ in throw URLError(.networkConnectionLost) }
        let runtime = ProcessingRuntime(database: fixture.database, defaults: try defaults(onDevice: false), http: http, keys: FakeKeys(),
                                        uploads: fixture.uploads, schedule: { _ in }, now: { fixture.now },
                                        extractors: [P7FakeExtractor()], isActive: { false }, paths: P7FakePaths(), lifecycle: NotificationCenter(), jobSettings: { .openRouterFixture })
        for _ in 0..<ProcessingQueue.freeInterrupts {
            try await runtime.transport.run()
            fixture.now += 2 * 3_600_000
        }
        let job = try XCTUnwrap(fixture.desired(conversation).first)
        XCTAssertEqual(job.state, "queued"); XCTAssertEqual(job.attempts, 0)
        XCTAssertEqual(ProcessingQueue.marks(job.error).interrupted, ProcessingQueue.freeInterrupts)
    }

    /// The same drop with Recap on screen is a real failure and still counts.
    @MainActor func testTheSameDropOnScreenStillCounts() async throws {
        let fixture = try QueueFixture()
        let conversation = try fixture.p7Conversation([("hello there", t0, t0 + 5_000)])
        let http = FakeProcessingHTTP { _, _ in throw URLError(.networkConnectionLost) }
        let runtime = ProcessingRuntime(database: fixture.database, defaults: try defaults(onDevice: false), http: http, keys: FakeKeys(),
                                        uploads: fixture.uploads, schedule: { _ in }, now: { fixture.now },
                                        extractors: [P7FakeExtractor()], isActive: { true }, paths: P7FakePaths(), lifecycle: NotificationCenter(), jobSettings: { .openRouterFixture })
        for _ in 0..<ProcessingQueue.maxAttempts {
            try await runtime.transport.run()
            fixture.now += 2 * 3_600_000 + 60_000
        }
        let job = try XCTUnwrap(fixture.desired(conversation).first)
        XCTAssertEqual(job.state, "failed"); XCTAssertEqual(job.error, "lost")
    }

    // MARK: - Fix 3, R134: what the redo sweep may revive, and how often

    @MainActor private func runtime(_ fixture: QueueFixture, _ defaults: AccountSettings, http: FakeProcessingHTTP, extractor: P7FakeExtractor,
                                    tasks: Box<[Task<Void, Never>]>) -> ProcessingRuntime {
        ProcessingRuntime(database: fixture.database, defaults: defaults, http: http, keys: FakeKeys(), uploads: fixture.uploads,
                          schedule: { work in tasks.value.append(Task { await work() }) }, now: { fixture.now },
                          extractors: [extractor], isActive: { true }, paths: P7FakePaths(), lifecycle: NotificationCenter(), jobSettings: { .openRouterFixture })
    }
    private func drain(_ tasks: Box<[Task<Void, Never>]>) async { while let next = tasks.value.first { tasks.value.removeFirst(); await next.value } }

    /// Catches (R134): the sweep reviving a cloud job that failed for a reason other than
    /// `lost`, `transport` or `offline`, on any trigger. A `malformed`, `credits` or
    /// `authentication` failure on a device-run conversation stays `failed` through a kick, the
    /// network-satisfied edge and the switch going off: no attempt, no upload, nothing queued.
    @MainActor func testSweepNeverRevivesAFailureThatIsNotTemporary() async throws {
        for code in ["malformed;malformed=1", "credits", "authentication"] {
            let (fixture, conversation, defaults, _, extractor, release) = try await failedRedo(onDevice: false, code: code)
            release.value = true
            let tasks = Box<[Task<Void, Never>]>([])
            let http = FakeProcessingHTTP { request, _ in (self.reply(request, self.cloudReply), 200, [:]) }
            let runtime = runtime(fixture, defaults, http: http, extractor: extractor, tasks: tasks)
            let before = try fixture.rows("SELECT * FROM job ORDER BY id").map(\.description)
            runtime.kick(); await drain(tasks)
            runtime.pathChanged(true); await drain(tasks)
            NotificationCenter.default.post(name: ProviderSettings.didChange, object: nil, userInfo: ["change": "onDeviceOnly"])
            await p7WaitUntil("\(code): the switch-off work") { !tasks.value.isEmpty }
            await drain(tasks)
            XCTAssertEqual(try fixture.rows("SELECT * FROM job ORDER BY id").map(\.description), before, "\(code): no job changed")
            XCTAssertEqual(try fixture.desired(conversation).first?.state, "failed", code)
            XCTAssertTrue(http.uploads.isEmpty, code)
            XCTAssertEqual(try fixture.count("SELECT count(*) FROM job_attempt"), 0, code)
            withExtendedLifetime(runtime) {}
        }
        XCTAssertEqual(LocalExtractorRunner.revivableCodes, ["lost", "transport", "offline", "cancelled", "interrupted"])
    }

    /// B2: a reply cut off or unreadable on every try gets an automatic retry after at least six hours,
    /// at most twice per conversation. Account settings keep the budget across relaunches.
    /// Credit and key failures still wait for the owner.
    @MainActor func testSweepRetriesACutOffOrUnreadableRecapLaterAtMostTwice() async throws {
        for code in ["incomplete", "malformed;malformed=1"] {
            let (fixture, conversation, _, _, _, _) = try await failedRedo(onDevice: false, code: code)
            func sweep() throws -> Int {
                // The settings the failed job was queued under (`failedRedo`), so the sweep finds its generation.
                try LocalExtractorRunner.redoSweep(database: fixture.database, settings: .openRouterFixture, now: fixture.now,
                                                   budget: RedoReviveBudget())
            }
            func failAgain() throws {
                try fixture.write { db in
                    try db.execute(sql: "UPDATE job SET state='failed', attempts=5, error=?, updated_at=? WHERE target=? AND desired=1",
                                   arguments: [code, fixture.now, String(conversation)])
                }
            }
            XCTAssertEqual(try sweep(), 0, "\(code): not within six hours of the failure")
            XCTAssertEqual(try fixture.desired(conversation).first?.state, "failed", code)
            for round in 1...LaterRecapRetry.limit {
                fixture.now += LaterRecapRetry.delay
                XCTAssertEqual(try sweep(), 1, "\(code): later retry \(round)")
                XCTAssertEqual(try fixture.desired(conversation).first?.state, "queued", code)
                XCTAssertEqual(try sweep(), 0, "\(code): a queued job is not revived again")
                try failAgain()
            }
            fixture.now += 10 * LaterRecapRetry.delay
            XCTAssertEqual(try sweep(), 0, "\(code): no third later retry, even after a relaunch")
            XCTAssertEqual(try fixture.desired(conversation).first?.state, "failed", code)
            try await fixture.database.queue.read { db in
                XCTAssertEqual(try LaterRecapRetry.used(db, conversation: conversation), LaterRecapRetry.limit, code)
            }
        }
        for code in ["credits", "authentication"] {
            let (fixture, conversation, _, _, _, _) = try await failedRedo(onDevice: false, code: code)
            fixture.now += 10 * LaterRecapRetry.delay
            XCTAssertEqual(try LocalExtractorRunner.redoSweep(database: fixture.database, settings: .openRouterFixture, now: fixture.now), 0, code)
            XCTAssertEqual(try fixture.desired(conversation).first?.state, "failed", code)
        }
    }

    /// Catches (B2): the failure line said why but not what happens next, under an outline that read as still loading.
    func testFailedRecapSaysWhatHappensNext() {
        XCTAssertEqual(RecapWriter.nextStep("lost", laterRetryLeft: false), "Recap will try again by itself.")
        XCTAssertEqual(RecapWriter.nextStep("incomplete;routing=1", laterRetryLeft: true),
                       "Recap will try again by itself in a few hours, or tap the wand to try now.")
        XCTAssertEqual(RecapWriter.nextStep("incomplete", laterRetryLeft: false), "Tap the wand to try again.")
        XCTAssertEqual(RecapWriter.nextStep("credits", laterRetryLeft: false), "Add credit to that account, or tap the wand to pick another model.")
        XCTAssertNil(RecapWriter.nextStep(ServerFirstRecapHandoff.Failure.unconfirmed.rawValue, laterRetryLeft: false))
        XCTAssertEqual(RecapWriter.nextStep("lost", laterRetryLeft: true, swept: false), "Tap the wand to try again.",
                       "A conversation the sweep does not look at (a cloud run) never promises a retry")
        XCTAssertEqual(RecapWriter.nextStep("incomplete", laterRetryLeft: true, swept: false), "Tap the wand to try again.")
        XCTAssertEqual(RecapWriter.reason("incomplete;routing=1"), "the reply was cut off")
    }

    /// Catches (R134): revives without a cap, or a cap that is not shared by the triggers or
    /// survives a relaunch. A `lost` failure is revived three times in one process (by the
    /// network-satisfied edge, the switch going off and a kick, all through one transport), each
    /// revive failing again after 5 counted `lost` attempts; the fourth trigger leaves it
    /// `failed`. A new runtime over the same database (a relaunch) may revive it again.
    @MainActor func testSweepRevivesALostFailureThreeTimesPerLaunch() async throws {
        let (fixture, conversation, defaults, _, extractor, release) = try await failedRedo(onDevice: false)
        release.value = true
        let tasks = Box<[Task<Void, Never>]>([])
        let http = FakeProcessingHTTP { request, _ in throw URLError(.networkConnectionLost) }
        let runtime = runtime(fixture, defaults, http: http, extractor: extractor, tasks: tasks)
        let transport = runtime.transport
        func state() throws -> String? { try fixture.desired(conversation).first?.state }
        func failAgain() async throws {
            for _ in 0..<ProcessingQueue.maxAttempts {
                fixture.now += 2 * 3_600_000 + 60_000
                try await transport.run()
            }
            XCTAssertEqual(try state(), "failed")
        }
        let triggers: [(String, () async -> Void)] = [
            ("network satisfied", { await transport.networkSatisfied() }),
            ("switch off", { await transport.onDeviceOnlyChanged() }),
            ("kick", { await transport.sweepThenRun() })]
        for (name, trigger) in triggers {
            let sent = http.uploads.count
            await trigger()
            XCTAssertEqual(try state(), "queued", "\(name): revived")
            XCTAssertEqual(http.uploads.count, sent + 1, "\(name): and sent")
            try await failAgain()
        }
        let sent = http.uploads.count
        await transport.networkSatisfied()
        await transport.sweepThenRun()
        XCTAssertEqual(try state(), "failed", "a fourth revive in one process")
        XCTAssertEqual(http.uploads.count, sent)
        XCTAssertEqual(RedoReviveBudget.maxRevivesPerConversation, 3)

        let relaunched = self.runtime(fixture, defaults, http: http, extractor: extractor, tasks: tasks)
        await relaunched.transport.networkSatisfied()
        XCTAssertEqual(try state(), "queued", "a relaunch may revive again")
        XCTAssertEqual(http.uploads.count, sent + 1)
        withExtendedLifetime(runtime) {}
    }

    /// Catches (fix 5): the sweep acting on a conversation whose received parts are not stranded.
    /// Every part `received` (waiting for its apply), or a received part in a generation other
    /// than the key's (settings changed, `replaceGenerations` not yet run): the sweep queues
    /// nothing, spends nothing and leaves every row as it was.
    func testSweepLeavesReceivedPartsThatAreNotStrandedAlone() async throws {
        for name in ["all received", "received elsewhere"] {
            let fixture = try QueueFixture(), budget = RedoReviveBudget()
            let (conversation, generation) = try await self.generation(fixture, [(1, 2, "received", nil), (2, 2, name == "all received" ? "received" : "failed", name == "all received" ? nil : "lost")])
            if name == "received elsewhere" {
                try fixture.write { try $0.execute(sql: "UPDATE job SET generation='other-settings' WHERE generation=? AND state='received'", arguments: [generation]) }
            }
            let before = try fixture.rows("SELECT * FROM job ORDER BY id").map(\.description)
            XCTAssertEqual(try LocalExtractorRunner.redoSweep(database: fixture.database, settings: fixture.settings, now: fixture.now, budget: budget), 0, name)
            XCTAssertEqual(try fixture.rows("SELECT * FROM job ORDER BY id").map(\.description), before, name)
            XCTAssertEqual(budget.remaining(conversation), 3, name)
        }
    }

    // MARK: - Fix 5: multipart generations with a received part

    private static let split: @Sendable (String) -> Int = { $0.contains("LONG") ? 50_000 : 1 }

    /// A device-run conversation long enough for the queue's own 2-part split (as P6's
    /// multipart tests make it), under the runtime's settings. Part 1 was sent and is `received`;
    /// part 2 failed after 5 counted `lost` attempts through `receive`. With `code`, part 2's last
    /// error is then replaced by it. Returns the fixture, the conversation, the defaults and the
    /// two job ids.
    @MainActor private func receivedAndFailed(code: String? = nil) async throws -> (QueueFixture, Int64, AccountSettings, [Int64]) {
        let defaults = try defaults(onDevice: false)
        let fixture = try QueueFixture()
        fixture.settings = ConversationBuilder.JobSettings.openRouterFixture
        fixture.estimate = Self.split; fixture.queue.estimateTokens = Self.split
        let conversation = try fixture.p7Conversation([("LONG alpha", t0, t0 + 5_000), ("LONG beta", t0 + 10_000, t0 + 15_000),
                                                      ("LONG gamma", t0 + 20_000, t0 + 25_000), ("LONG delta", t0 + 30_000, t0 + 35_000)])
        let onDevice = Flag(); onDevice.value = true
        let applied = await fixture.p7Runner([P7FakeExtractor()], onDevice: onDevice, clock: Box(fixture.now)).pass()
        XCTAssertEqual(applied, 1, "the device run")
        try dropRecap(fixture, conversation)
        let p1 = try fixture.prepare(try XCTUnwrap(fixture.jobs(conversation).first))
        XCTAssertEqual(try fixture.respond(p1, extraction(title: "Part one", items: [XItem(text: "First half")])), .received)
        for _ in 0..<ProcessingQueue.maxAttempts {
            fixture.now += 2 * 3_600_000 + 60_000
            let p2 = try fixture.prepare(try XCTUnwrap(fixture.jobs(conversation).last))
            _ = try fixture.queue.receive(p2, .lost, pauses: fixture.pauses)
        }
        let jobs = try fixture.jobs(conversation)
        XCTAssertEqual(jobs.map(\.part), [1, 2]); XCTAssertEqual(jobs.map(\.state), ["received", "failed"]); XCTAssertEqual(jobs[1].error, "lost")
        if let code { try fixture.write { try $0.execute(sql: "UPDATE job SET error=? WHERE id=?", arguments: [code, jobs[1].id]) } }
        return (fixture, conversation, defaults, jobs.map(\.id))
    }

    /// Fires one trigger through the runtime the way production does, then runs what it scheduled.
    @MainActor private func fire(_ trigger: String, _ runtime: ProcessingRuntime, _ tasks: Box<[Task<Void, Never>]>) async {
        switch trigger {
        case "kick": runtime.kick()
        case "switch off":
            NotificationCenter.default.post(name: ProviderSettings.didChange, object: nil, userInfo: ["change": "onDeviceOnly"])
            await p7WaitUntil("the switch-off work") { !tasks.value.isEmpty }
        default: runtime.pathChanged(true)
        }
        await drain(tasks)
    }

    /// Catches (fix 5, Codex P2): a received part of a multipart generation stranding its failed
    /// sibling. On each trigger (kick, switch off, network satisfied) a `received` part 1 with a
    /// `lost` part 2 is revived: only part 2 is sent (part 1 never again; it keeps its one
    /// attempt), and both apply as the cloud run. With a `malformed` part 2 nothing is sent and
    /// both rows stay as they were.
    @MainActor func testSweepRevivesAMultipartGenerationWithAReceivedPart() async throws {
        for trigger in ["kick", "switch off", "network satisfied"] {
            let (fixture, conversation, defaults, ids) = try await receivedAndFailed()
            let tasks = Box<[Task<Void, Never>]>([])
            let http = FakeProcessingHTTP { request, _ in (self.reply(request, extraction(title: "Part two", items: [XItem(text: "Second half")])), 200, [:]) }
            let runtime = runtime(fixture, defaults, http: http, extractor: P7FakeExtractor(), tasks: tasks)
            runtime.queue.estimateTokens = Self.split
            await fire(trigger, runtime, tasks)
            XCTAssertEqual(http.uploads.count, 1, "\(trigger): only the failed part is sent")
            let sent = input(of: try XCTUnwrap(http.uploads.first, trigger).body)
            XCTAssertTrue(sent.contains("LONG gamma"), trigger); XCTAssertFalse(sent.contains("LONG alpha"), "\(trigger): part 1 is never sent again")
            XCTAssertEqual(try fixture.count("SELECT count(*) FROM job_attempt WHERE job_id=?", [ids[0]]), 1, trigger)
            XCTAssertEqual(try fixture.jobs(conversation).map(\.state), ["done", "done"], trigger)
            XCTAssertEqual(try fixture.scalar("SELECT r.origin FROM conversation c JOIN run r ON r.id=c.run_id WHERE c.id=?", [conversation]) as String?, "cloud", trigger)
            withExtendedLifetime(runtime) {}
        }
        for trigger in ["kick", "switch off", "network satisfied"] {
            let (fixture, _, defaults, _) = try await receivedAndFailed(code: "malformed;malformed=1")
            let tasks = Box<[Task<Void, Never>]>([])
            let http = FakeProcessingHTTP { request, _ in (self.reply(request, extraction(items: [XItem(text: "Never")])), 200, [:]) }
            let runtime = runtime(fixture, defaults, http: http, extractor: P7FakeExtractor(), tasks: tasks)
            runtime.queue.estimateTokens = Self.split
            let before = try fixture.rows("SELECT * FROM job ORDER BY id").map(\.description)
            await fire(trigger, runtime, tasks)
            XCTAssertTrue(http.uploads.isEmpty, "\(trigger): malformed is not revived")
            XCTAssertEqual(try fixture.rows("SELECT * FROM job ORDER BY id").map(\.description), before, trigger)
            withExtendedLifetime(runtime) {}
        }
    }

    /// Catches (fix 5): a multipart revive with a received part spending more than once, or
    /// escaping the cap. Revived by the network edge, the switch going off and the kick's sweep
    /// (one transport), each time failing again after 5 counted `lost` attempts: three revives,
    /// a fourth blocked. Part 1 stays `received` with its one attempt throughout.
    @MainActor func testMultipartReviveWithAReceivedPartSpendsOnceAndHonoursTheCap() async throws {
        let (fixture, conversation, defaults, ids) = try await receivedAndFailed()
        let tasks = Box<[Task<Void, Never>]>([])
        let http = FakeProcessingHTTP { request, _ in throw URLError(.networkConnectionLost) }
        let runtime = runtime(fixture, defaults, http: http, extractor: P7FakeExtractor(), tasks: tasks)
        runtime.queue.estimateTokens = Self.split
        let transport = runtime.transport
        func states() throws -> [String] { try fixture.jobs(conversation).map(\.state) }
        let triggers: [(String, () async -> Void)] = [
            ("network satisfied", { await transport.networkSatisfied() }),
            ("switch off", { await transport.onDeviceOnlyChanged() }),
            ("kick", { await transport.sweepThenRun() })]
        for (name, trigger) in triggers {
            let sent = http.uploads.count
            await trigger()
            XCTAssertEqual(try states(), ["received", "queued"], "\(name): part 2 revived")
            XCTAssertEqual(http.uploads.count, sent + 1, name)
            XCTAssertTrue(input(of: try XCTUnwrap(http.uploads.last).body).contains("LONG gamma"), "\(name): part 2 sent")
            for _ in 0..<ProcessingQueue.maxAttempts {
                fixture.now += 2 * 3_600_000 + 60_000
                try await transport.run()
            }
            XCTAssertEqual(try states(), ["received", "failed"], "\(name): failed again")
        }
        let sent = http.uploads.count
        await transport.networkSatisfied()
        await transport.sweepThenRun()
        XCTAssertEqual(try states(), ["received", "failed"], "a fourth revive in one process")
        XCTAssertEqual(http.uploads.count, sent)
        XCTAssertFalse(http.uploads.contains { input(of: $0.body).contains("LONG alpha") }, "part 1 never sent again")
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM job_attempt WHERE job_id=?", [ids[0]]), 1)
        withExtendedLifetime(runtime) {}
    }

    /// Catches: a runtime built with its defaults (as P6's and P8's tests build it) starting
    /// `NWPathMonitor` in `init`.
    @MainActor func testDefaultRuntimeStartsNoPathMonitorUntilLaunch() async throws {
        let fixture = try QueueFixture()
        let runtime = ProcessingRuntime(database: fixture.database, defaults: try defaults(onDevice: true), http: FakeProcessingHTTP { request, _ in (Data(), 500, [:]) },
                                        keys: FakeKeys(), uploads: fixture.uploads, schedule: { _ in }, now: { fixture.now }, jobSettings: { .openRouterFixture })
        let watcher = try XCTUnwrap(runtime.paths as? NWPathNetworkWatcher)
        XCTAssertFalse(watcher.isStarted)
        runtime.launch()
        XCTAssertTrue(watcher.isStarted)
        watcher.cancel()
        XCTAssertFalse(watcher.isStarted)
    }
}
