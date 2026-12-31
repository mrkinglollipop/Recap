import XCTest
import GRDB
@testable import Recap

/// Cloud stage 1, track 1.6: the phone's "Recap server" engine against an in-memory server. Each test runs the real
/// transcription coordinator on one closed capture file, so "exactly one side processes a segment" is checked on the
/// rows both sides write.
final class ServerProcessingEngineTests: XCTestCase {
    private let start = Int64(ServerProcessingFixture.start)

    private typealias Gate = ServerTestGate

    // MARK: This iPhone only

    func testThisIPhoneOnlyTranscribesExactlyAsTodayAndMakesNoServerCall() async throws {
        let today = try ServerProcessingFixture(test: self, mode: .iphone, withEngine: false)
        let wired = try ServerProcessingFixture(test: self, mode: .iphone)
        try await today.coordinator.catchUp()
        try await wired.coordinator.catchUp()
        let busy = await wired.engine.tick()

        XCTAssertFalse(busy)
        XCTAssertEqual(wired.server.calls, [], "This iPhone only makes no server call")
        XCTAssertEqual(try wired.chunkTexts(), try today.chunkTexts())
        XCTAssertEqual(try wired.chunkEngines(), try today.chunkEngines())
        XCTAssertEqual(try wired.chunkEngines(), ["fake"])
        XCTAssertEqual(try wired.sealed(), 1)
        XCTAssertEqual(wired.phoneEngines, today.phoneEngines)
        XCTAssertEqual(try wired.int("SELECT COUNT(*) FROM server_processing"), 0, "nothing is claimed for the server")

        // A forget with nothing on the server is recorded in the outbox but never sent (contract 7.2).
        try wired.forget(start + 100, start + 300)
        _ = await wired.engine.tick()
        XCTAssertEqual(wired.server.calls, [])
    }

    func testNoStoredSettingMeansThisIPhoneOnly() throws {
        XCTAssertEqual(ServerProcessingMode.stored(nil), .iphone)
        XCTAssertEqual(ServerProcessingMode.stored("something-new"), .iphone)
        XCTAssertFalse(ServerProcessingMode.iphone.usesServer)
        let f = try ServerProcessingFixture(test: self, mode: .iphone)
        try f.execute("DELETE FROM setting WHERE key=?", [ServerProcessingMode.settingKey])
        XCTAssertEqual(try f.engine.configuredMode(), .iphone)
    }

    func testThisIPhoneOnlySendsForgetWhenOnlyVoiceprintsAreOnServer() async throws {
        let f = try ServerProcessingFixture(test: self, mode: .iphone)
        f.defaults.set(true, forKey: "voiceprints.onServer.\(ServerProcessingFixture.session.accountID)")
        try f.forget(start + 100, start + 300)

        _ = await f.engine.tick()

        XCTAssertEqual(f.server.forgetBatches.count, 1)
    }

    // MARK: Server with this iPhone as fallback

    func testCancellingSettleRemovesAWaiterWithoutWaitingForTheRound() async throws {
        let f = try ServerProcessingFixture(test: self, mode: .serverFallback, autoRun: true)
        let gate = Gate()
        f.server.jobsGate = { await gate.wait() }
        f.engine.observeApp()
        await gate.waitUntilEntered()

        let cancelled = expectation(description: "cancelled waiter returned")
        let waiter = Task { await f.engine.settle(); cancelled.fulfill() }
        waiter.cancel()
        await fulfillment(of: [cancelled], timeout: 1)
        await gate.open()
        f.engine.stop()
    }

    /// The silent-push wake on an idle engine: the `settle()` that starts the round is the one the time limit cancels.
    func testCancellingTheSettleThatStartedTheRoundReturnsAtOnceAndTheRoundStillFinishes() async throws {
        let f = try ServerProcessingFixture(test: self, mode: .serverFallback)
        let gate = Gate()
        f.server.jobsGate = { await gate.wait() }

        let returned = expectation(description: "the cancelled settle returned while its round was blocked")
        let first = Task { await f.engine.settle(); returned.fulfill() }
        await gate.waitUntilEntered()
        first.cancel()
        await fulfillment(of: [returned], timeout: 1)

        f.server.jobsGate = nil  // the blocked round already passed it; a later round must not block
        let finished = Task { await f.engine.settle() }
        await gate.open()
        await finished.value
        XCTAssertEqual(try f.processingState(), "queued", "the round the cancelled caller started still finished")
        f.engine.stop()
    }

    func testFallbackUploadsTheFileAndAppliesTheServerTextWhileThePhoneLeavesItAlone() async throws {
        let f = try ServerProcessingFixture(test: self, mode: .serverFallback)
        _ = await f.engine.tick()

        XCTAssertEqual(try f.processingState(), "queued")
        let bytes = try Data(contentsOf: f.url)
        let manifest = try XCTUnwrap(f.server.manifests.values.first)
        XCTAssertTrue(manifest.process)
        XCTAssertEqual(manifest.recordedBy, "pendant")
        XCTAssertEqual(manifest.sha256, ServerSegmentUploader.hex(bytes))
        XCTAssertEqual(manifest.bytes, bytes.count)
        XCTAssertEqual(manifest.startMs, start)
        XCTAssertEqual(f.server.stored[try f.uid()], bytes, "the server holds the file byte for byte")

        // The phone's pass skips a segment the server owns.
        try await f.coordinator.catchUp()
        XCTAssertEqual(try f.chunkEngines(), [])
        XCTAssertEqual(try f.sealed(), 0)

        let job = try f.job()
        f.server.event(job, "running")
        f.server.event(job, "done")
        f.server.results[job] = try f.resultBody(job: job, pieces: [(start + 100, start + 2_000, "server words")])
        _ = await f.engine.tick()

        XCTAssertEqual(try f.chunkTexts(), ["server words"])
        XCTAssertEqual(try f.chunkEngines(), ["recap-server"])
        XCTAssertEqual(try f.sealed(), 1)
        XCTAssertEqual(try f.int("SELECT e.rank FROM transcript_run r JOIN stt_engine e ON e.id=r.engine_id WHERE r.state='current'"), 20)
        XCTAssertEqual(try f.processingState(), "voices_waiting", "the fixture's fingerprint model is not on the compatible list")
        XCTAssertEqual(f.server.acks.map { $0.ack.outcome }, ["applied"])

        // A later phone pass finds nothing to do.
        try await f.coordinator.catchUp()
        XCTAssertEqual(try f.chunkEngines(), ["recap-server"])
        XCTAssertEqual(f.phoneEngines, 0)
    }

    /// One result whose local file can no longer be read used to throw out of the oldest-first apply loop, so every
    /// later result waited behind it on every round. It now waits alone and the later ones land.
    func testAnUnreadableFileDoesNotHoldUpLaterResults() async throws {
        let f = try ServerProcessingFixture(test: self, mode: .serverFallback)
        let second = try f.addSegment(after: 3_600_000)
        _ = await f.engine.tick()
        let first = try f.segmentID()
        let firstJob = try XCTUnwrap(try f.string("SELECT job_id FROM server_processing WHERE segment_id=?", [first]))
        let secondJob = try XCTUnwrap(try f.string("SELECT job_id FROM server_processing WHERE segment_id=?", [second.segment]))
        let laterStart = start + 3_600_000
        f.server.results[firstJob] = try f.resultBody(job: firstJob, pieces: [(start + 100, start + 2_000, "first words")])
        f.server.results[secondJob] = try f.resultBody(job: secondJob, pieces: [(laterStart + 100, laterStart + 2_000, "second words")],
                                                       file: second.url, segment: second.segment, startMs: laterStart)
        for job in [firstJob, secondJob] { f.server.event(job, "running"); f.server.event(job, "done") }
        // The oldest file's header is damaged after it went up: the phone's own count of it now throws.
        let handle = try FileHandle(forWritingTo: f.url)
        try handle.write(contentsOf: Data(repeating: 0, count: 8)); try handle.close()
        _ = await f.engine.tick()

        XCTAssertEqual(try f.chunkTexts(), ["second words"], "the later result lands")
        XCTAssertEqual(try f.string("SELECT state FROM server_processing WHERE segment_id=?", [first]), "done", "the unreadable one waits for a later round")
    }

    func testCompatibleVoicesLandWithTheTextInOneResult() async throws {
        let f = try ServerProcessingFixture(test: self, mode: .serverFallback)
        f.engine.ingest.compatibleEmbeddingModels = ["wespeaker-resnet34-fixture"]
        _ = await f.engine.tick()
        let job = try f.job()
        let size = UInt64(try Data(contentsOf: f.url).count)
        let local = try XCTUnwrap(try ServerResultIngest.count(url: f.url, byteLimit: size))
        let batch: [String: Any] = [
            "batch_start_ms": start, "through_ms": local.through,
            "turns": [["start_ms": start + 100, "end_ms": start + 2_000, "label": "S1",
                       "embedding": ServerProcessingFixture.embedding(1), "loudness_db": -20.0] as [String: Any]]]
        f.server.event(job, "done")
        f.server.results[job] = try f.resultBody(job: job, pieces: [(start + 100, start + 2_000, "server words")], batches: [batch])
        _ = await f.engine.tick()

        XCTAssertEqual(try f.processingState(), "applied")
        XCTAssertEqual(try f.chunkTexts(), ["server words"])
        XCTAssertEqual(try f.int("SELECT COUNT(*) FROM speaker_turn"), 1)
        XCTAssertEqual(try f.int("SELECT through_ms FROM diarization_progress"), local.through)
        try f.closeConversation()
        for mode in [ServerProcessingMode.serverFallback, .serverOnly, .iphone] {
            try f.setMode(mode)
            XCTAssertEqual(try SpeakerDiarizationPass(repository: f.repository).pending().count, 0, "\(mode): voices are done")
        }
    }

    func testVoicesWaitInServerOnlyAndThePhoneLabelsThemInTheOtherModes() async throws {
        let f = try ServerProcessingFixture(test: self, mode: .serverOnly)
        _ = await f.engine.tick()
        let job = try f.job()
        f.server.event(job, "done")
        f.server.results[job] = try f.resultBody(job: job, pieces: [(start + 100, start + 2_000, "server words")])
        _ = await f.engine.tick()
        XCTAssertEqual(try f.processingState(), "voices_waiting")
        try f.closeConversation()

        let pass = SpeakerDiarizationPass(repository: f.repository)
        XCTAssertEqual(try pass.pending().count, 0, "Server only: the voices wait for the server")
        try f.setMode(.serverFallback)
        XCTAssertEqual(try pass.pending().map { $0.segment }, [try f.segmentID()], "fallback: the phone's pass labels them as today")
        try f.setMode(.iphone)
        XCTAssertEqual(try pass.pending().map { $0.segment }, [try f.segmentID()], "This iPhone only: the phone's pass labels them")
        try f.setMode(.serverOnly)
        XCTAssertEqual(try pass.pending().count, 0, "the setting is read again by every pass")
    }

    /// In Server only mode the phone names a server voice turn with its own profiles as it stores the text,
    /// and nothing is left waiting.
    func testServerOnlyNamesAVoiceTheLiveWorkerFingerprinted() async throws {
        XCTAssertTrue(ServerProcessingSchema.compatibleEmbeddingModels.contains(ServerProcessingSchema.workerEmbeddingModel))
        let f = try ServerProcessingFixture(test: self, mode: .serverOnly)
        let person = try PeopleTopicsStore(database: f.database).addPerson(name: "Ann")
        let voice = VoiceMath.decode(try XCTUnwrap(Data(base64Encoded: ServerProcessingFixture.embedding(1))))
        try f.write { db in
            try db.execute(sql: "INSERT INTO voice_profile(person_id,created_at,updated_at) VALUES(?,1,1)", arguments: [person])
            try db.execute(sql: """
                INSERT INTO voice_sample(profile_id,kind,embedding,weight,created_at,enrollment_id,enrollment_hash,audio_pcm,sample_seconds,recorded_start,recorded_end)
                VALUES(?,'tagged',?,40,7,'enroll-1','hash',?,10,1000,11000)
                """, arguments: [db.lastInsertedRowID, VoiceMath.encode(voice), Data(repeating: 7, count: 320_000)])
        }
        _ = await f.engine.tick()
        let job = try f.job()
        let size = UInt64(try Data(contentsOf: f.url).count)
        let local = try XCTUnwrap(try ServerResultIngest.count(url: f.url, byteLimit: size))
        let batch: [String: Any] = [
            "batch_start_ms": start, "through_ms": local.through,
            "turns": [["start_ms": start + 100, "end_ms": start + 2_000, "label": "S1",
                       "embedding": ServerProcessingFixture.embedding(1), "loudness_db": -20.0] as [String: Any]]]
        f.server.event(job, "done")
        f.server.results[job] = try f.resultBody(job: job, pieces: [(start + 100, start + 2_000, "server words")], batches: [batch],
                                                 model: ServerProcessingSchema.workerEmbeddingModel)
        _ = await f.engine.tick()

        XCTAssertEqual(try f.processingState(), "applied")
        XCTAssertEqual(try f.chunkTexts(), ["server words"])
        XCTAssertEqual(try f.int("SELECT person_id FROM speaker_turn"), person, "named from the phone's own profile")
        XCTAssertEqual(try f.strings("SELECT assignment FROM speaker_turn"), ["auto"])
        XCTAssertEqual(try f.int("SELECT through_ms FROM diarization_progress"), local.through)
        try f.closeConversation()
        XCTAssertEqual(try SpeakerDiarizationPass(repository: f.repository).pending().count, 0, "nothing waits for voices")
    }

    /// Server only: voices that waited for a fingerprint model this build did not accept land from the server's stored
    /// result once a build accepts that model; until then the result is not fetched again.
    func testServerOnlyAppliesWaitingVoicesOnceABuildAcceptsTheirModel() async throws {
        let f = try ServerProcessingFixture(test: self, mode: .serverOnly)
        _ = await f.engine.tick()
        let job = try f.job()
        let size = UInt64(try Data(contentsOf: f.url).count)
        let local = try XCTUnwrap(try ServerResultIngest.count(url: f.url, byteLimit: size))
        let batch: [String: Any] = [
            "batch_start_ms": start, "through_ms": local.through,
            "turns": [["start_ms": start + 100, "end_ms": start + 2_000, "label": "S1",
                       "embedding": ServerProcessingFixture.embedding(1), "loudness_db": -20.0] as [String: Any]]]
        f.server.event(job, "done")
        f.server.results[job] = try f.resultBody(job: job, pieces: [(start + 100, start + 2_000, "server words")], batches: [batch])
        _ = await f.engine.tick()
        XCTAssertEqual(try f.processingState(), "voices_waiting")
        XCTAssertEqual(try f.string("SELECT last_error FROM server_processing"), "voices:wespeaker-resnet34-fixture")
        XCTAssertEqual(try f.int("SELECT COUNT(*) FROM speaker_turn"), 0)

        // Still not accepted: the next round does not ask for the result again.
        let fetched = f.server.calls.filter { $0 == "result" }.count
        let idle = await f.engine.tick()
        XCTAssertFalse(idle, "nothing to fetch keeps no timer")
        XCTAssertEqual(f.server.calls.filter { $0 == "result" }.count, fetched)
        XCTAssertEqual(try f.processingState(), "voices_waiting")

        // A build that accepts the model, with the result out of reach for one round: the engine keeps its timer.
        f.engine.ingest.compatibleEmbeddingModels = ["wespeaker-resnet34-fixture"]
        f.server.resultUnreachable = true
        let busy = await f.engine.tick()
        XCTAssertTrue(busy, "a fetch that could not reach the server is tried again on the next round")
        XCTAssertEqual(try f.processingState(), "voices_waiting")

        // Reachable: the stored result's voices land, once, and the server hears the outcome.
        f.server.resultUnreachable = false
        _ = await f.engine.tick()
        XCTAssertEqual(try f.processingState(), "applied")
        XCTAssertNil(try f.string("SELECT last_error FROM server_processing"))
        XCTAssertEqual(try f.int("SELECT COUNT(*) FROM speaker_turn"), 1)
        XCTAssertEqual(try f.int("SELECT through_ms FROM diarization_progress"), local.through)
        XCTAssertEqual(try f.chunkTexts(), ["server words"], "the text is not applied a second time")
        XCTAssertEqual(f.server.acks.map { $0.ack.outcome }, ["applied", "applied"])
        _ = await f.engine.tick()
        XCTAssertEqual(try f.int("SELECT COUNT(*) FROM speaker_turn"), 1)
        XCTAssertEqual(f.server.acks.count, 2)
        try f.closeConversation()
        XCTAssertEqual(try SpeakerDiarizationPass(repository: f.repository).pending().count, 0, "nothing waits for voices")
    }

    /// Server only: a waiting row whose result the server no longer has is marked once and not asked for again.
    func testServerOnlyStopsAskingForAWaitingResultTheServerNoLongerHas() async throws {
        let f = try ServerProcessingFixture(test: self, mode: .serverOnly)
        _ = await f.engine.tick()
        let job = try f.job()
        f.server.event(job, "done")
        f.server.results[job] = try f.resultBody(job: job, pieces: [(start + 100, start + 2_000, "server words")])
        _ = await f.engine.tick()
        XCTAssertEqual(try f.processingState(), "voices_waiting")

        f.server.results[job] = nil
        f.engine.ingest.compatibleEmbeddingModels = ["wespeaker-resnet34-fixture"]
        _ = await f.engine.tick()
        XCTAssertEqual(try f.string("SELECT last_error FROM server_processing"), ServerResultIngest.unusableMarker)
        let fetched = f.server.calls.filter { $0 == "result" }.count
        _ = await f.engine.tick()
        XCTAssertEqual(f.server.calls.filter { $0 == "result" }.count, fetched)
        XCTAssertEqual(try f.processingState(), "voices_waiting", "in Server only it waits; another mode hands it to the phone")
    }

    /// Leaving Server only hands every row whose voices waited to the phone's own pass and asks the app to run it, so a
    /// recording made under Server only is not left unnamed, and a switch back does not stop the pass halfway.
    func testLeavingServerOnlyHandsWaitingVoicesToThePhone() async throws {
        for mode in [ServerProcessingMode.serverFallback, .iphone] {
            let f = try ServerProcessingFixture(test: self, mode: .serverOnly)
            _ = await f.engine.tick()
            let job = try f.job()
            f.server.event(job, "done")
            f.server.results[job] = try f.resultBody(job: job, pieces: [(start + 100, start + 2_000, "server words")])
            _ = await f.engine.tick()
            XCTAssertEqual(try f.processingState(), "voices_waiting")
            try f.closeConversation()
            let pass = SpeakerDiarizationPass(repository: f.repository)
            XCTAssertEqual(try pass.pending().count, 0)

            try f.setMode(mode)
            var posted = 0
            let observer = NotificationCenter.default.addObserver(forName: ServerProcessingEngine.voicesForPhone, object: nil, queue: nil) { _ in posted += 1 }
            _ = await f.engine.tick()
            NotificationCenter.default.removeObserver(observer)
            XCTAssertEqual(try f.processingState(), "applied", "\(mode)")
            XCTAssertEqual(posted, 1, "\(mode): the app is asked to run the phone's pass")
            XCTAssertEqual(try pass.pending().map { $0.segment }, [try f.segmentID()], "\(mode)")
            try f.setMode(.serverOnly)
            XCTAssertEqual(try pass.pending().map { $0.segment }, [try f.segmentID()], "\(mode): the phone finishes what it was handed")
        }
    }

    func testFallbackTakesTheSegmentBackAfterFifteenMinutesUnreachableAndDropsTheLateResult() async throws {
        let f = try ServerProcessingFixture(test: self, mode: .serverFallback)
        _ = await f.engine.tick()
        let job = try f.job()

        f.server.down = true
        f.advance(minutes: 1)
        _ = await f.engine.tick()
        XCTAssertEqual(try f.processingState(), "queued", "a short outage changes nothing")
        try await f.coordinator.catchUp()
        XCTAssertEqual(try f.chunkEngines(), [])

        f.advance(minutes: 15)
        _ = await f.engine.tick()
        XCTAssertEqual(try f.processingState(), "phone")
        XCTAssertEqual(try f.job(), job, "the release is owed")
        XCTAssertEqual(try f.chunkEngines(), ["fake"], "the phone processed the segment as soon as it took it back")
        XCTAssertEqual(try f.sealed(), 1)

        // The server comes back with its own result: the owed release goes out and the result is never applied.
        f.server.down = false
        f.server.event(job, "done")
        f.server.results[job] = try f.resultBody(job: job, pieces: [(start + 100, start + 2_000, "server words")])
        f.advance(minutes: 1)
        _ = await f.engine.tick()
        XCTAssertEqual(f.server.releases.map { $0.job }, [job])
        XCTAssertEqual(f.server.releases.map { $0.reason }, ["unreachable"])
        XCTAssertEqual(try f.processingState(), "released")
        XCTAssertFalse(f.server.calls.contains("result"))
        XCTAssertEqual(try f.chunkEngines(), ["fake"])

        // Even if the row were still the server's, a result after the phone's commit is dropped (contract 3.5 step 1).
        try f.execute("UPDATE server_processing SET state='done'")
        let outcome = try f.engine.ingest.apply(segmentID: try f.segmentID(), body: try XCTUnwrap(f.server.results[job]))
        XCTAssertEqual(outcome, .droppedPhoneFirst)
        XCTAssertEqual(try f.processingState(), "released")
        XCTAssertEqual(try f.chunkTexts(), ["phone words"])
    }

    func testFallbackSendsTheFileBackToThePhoneWhenUploadsFailForFifteenMinutesWhilePollsSucceed() async throws {
        let f = try ServerProcessingFixture(test: self, mode: .serverFallback)
        f.server.uploadsDown = true  // 507 disk-low: the client reports it as unreachable
        let first = f.clock
        _ = await f.engine.tick()
        XCTAssertEqual(try f.processingState(), "uploading")
        XCTAssertEqual(f.reachability.uploadUnavailableSince, first)
        XCTAssertNil(f.reachability.unreachableSince, "the poll that followed answered")

        f.advance(minutes: 5)
        _ = await f.engine.tick()
        f.advance(minutes: 9)
        _ = await f.engine.tick()
        XCTAssertEqual(try f.processingState(), "uploading", "under 15 minutes the server keeps it")
        try await f.coordinator.catchUp()
        XCTAssertEqual(try f.chunkEngines(), [])
        XCTAssertEqual(f.reachability.uploadUnavailableSince, first, "polls and status never clear it")
        XCTAssertNil(f.reachability.unreachableSince)

        f.advance(minutes: 1)
        _ = await f.engine.tick()
        XCTAssertEqual(try f.processingState(), "phone")
        XCTAssertEqual(try f.chunkEngines(), ["fake"])
        XCTAssertTrue(f.server.calls.filter { $0 == "jobs" }.count >= 4, "polls went on answering throughout")
    }

    func testServerOnlyKeepsWaitingWhenUploadsFailAndUploadsOnceTheyWork() async throws {
        let f = try ServerProcessingFixture(test: self, mode: .serverOnly)
        f.server.uploadsDown = true
        _ = await f.engine.tick()
        f.advance(minutes: 16)
        _ = await f.engine.tick()
        f.advance(minutes: 30)
        _ = await f.engine.tick()
        XCTAssertEqual(try f.processingState(), "uploading")
        try await f.coordinator.catchUp()
        XCTAssertEqual(try f.chunkEngines(), [], "Server only never processes on the phone for an outage")

        f.server.uploadsDown = false
        f.advance(minutes: 10)
        _ = await f.engine.tick()
        XCTAssertEqual(try f.processingState(), "queued")
        XCTAssertNil(f.reachability.uploadUnavailableSince, "a stored chunk clears it")
    }

    func testAnAudioFailureComesBackToThePhoneInFallback() async throws {
        let f = try ServerProcessingFixture(test: self, mode: .serverFallback)
        _ = await f.engine.tick()
        f.server.event(try f.job(), "failed", error: "audio-undecodable")
        _ = await f.engine.tick()
        XCTAssertEqual(try f.processingState(), "released")
        XCTAssertEqual(try f.chunkEngines(), ["fake"], "the phone processed it")
        XCTAssertEqual(try f.sealed(), 1)
    }

    /// Server only never processes on this iPhone, even when the server cannot read the audio. The phone leaves the
    /// recording untouched until the owner picks another mode; then it can process the recording locally.
    func testServerOnlyHoldsAFailedJobUntilTheOwnerPicksAnotherMode() async throws {
        for error in ["audio-unreadable", "clock-mismatch", "stuck"] {
            let f = try ServerProcessingFixture(test: self, mode: .serverOnly)
            _ = await f.engine.tick()
            let job = try f.job()
            f.server.event(job, "failed", error: error)
            _ = await f.engine.tick()
            XCTAssertEqual(try f.processingState(), "queued", error)
            XCTAssertEqual(try f.string("SELECT last_error FROM server_processing"), "held:" + error)
            try await f.coordinator.catchUp()
            XCTAssertEqual(try f.chunkEngines(), [], "\(error): never processed on the phone in Server only")
            XCTAssertEqual(f.phoneEngines, 0, "\(error): the phone's speech model never loaded")
            let busy = await f.engine.tick()
            XCTAssertFalse(busy, "\(error): a held recording needs no round a minute")
            let presence = ServerProcessingEngine.presence(database: f.database, account: ServerProcessingFixture.session.accountID,
                                                           defaults: f.defaults, now: f.clock)
            XCTAssertEqual(presence.held, 1, error)

            try f.setMode(.serverFallback)
            _ = await f.engine.tick()
            XCTAssertEqual(f.server.releases.map { $0.job }, [job], error)
            XCTAssertEqual(try f.chunkEngines(), ["fake"], "\(error): the owner's switch lets this iPhone do it")
        }
    }

    func testAnExpiredLeaseIsReleasedAndALeasedAnswerWaitsForTheNewLease() async throws {
        let f = try ServerProcessingFixture(test: self, mode: .serverFallback)
        let start = f.clock
        _ = await f.engine.tick()
        f.server.releaseAnswer = .leased(start + 60 * 60_000)
        f.clock = start + 31 * 60_000 + 1_000  // past the lease's end plus a minute
        _ = await f.engine.tick()
        XCTAssertEqual(f.server.releases.map { $0.reason }, ["lease-expired"])
        XCTAssertEqual(try f.processingState(), "queued", "a worker renewed the lease")
        XCTAssertEqual(try f.int("SELECT lease_expires_at FROM server_processing"), start + 60 * 60_000)
        _ = await f.engine.tick()
        XCTAssertEqual(f.server.releases.count, 1)
        XCTAssertEqual(try f.chunkEngines(), [])

        f.server.releaseAnswer = .released
        f.clock = start + 62 * 60_000
        _ = await f.engine.tick()
        XCTAssertEqual(f.server.releases.map { $0.reason }, ["lease-expired", "lease-expired"])
        XCTAssertEqual(try f.processingState(), "released")
        XCTAssertEqual(try f.chunkEngines(), ["fake"])
    }

    // MARK: Server only: a job waiting for a retry

    func testServerOnlyRequeuesARetryWaitJobAtAppOpenAtMostHourlyAndALaterModeTakesItBack() async throws {
        let f = try ServerProcessingFixture(test: self, mode: .serverOnly)
        _ = await f.engine.tick()
        let job = try f.job()
        f.server.event(job, "retry_wait", error: "worker-crashed")
        _ = await f.engine.tick()
        XCTAssertEqual(try f.processingState(), "queued", "shown as waiting")
        XCTAssertEqual(try f.string("SELECT last_error FROM server_processing"), "retry_wait")
        XCTAssertEqual(f.server.requeued, [], "only at app open")

        f.engine.appBecameActive()
        _ = await f.engine.tick()
        XCTAssertEqual(f.server.requeued, [job])
        f.advance(minutes: 10)
        f.engine.appBecameActive()
        _ = await f.engine.tick()
        XCTAssertEqual(f.server.requeued, [job], "at most once an hour per segment")

        let stale = "serverProcessing.lastRequeue.another-account.another-library.7"
        f.defaults.set(NSNumber(value: f.clock), forKey: stale)
        let relaunched = ServerProcessingEngine(repository: f.repository, defaults: f.defaults,
                                                 session: { ServerProcessingFixture.session }, makeAPI: { _ in f.server },
                                                 clock: { f.clock }, sleep: { _ in }, autoRun: false)
        relaunched.appBecameActive()
        _ = await relaunched.tick()
        XCTAssertEqual(f.server.requeued, [job], "the hourly throttle survives a relaunch")
        XCTAssertNil(f.defaults.object(forKey: stale), "an app open drops a time no waiting segment here owns")
        f.advance(minutes: 120)
        _ = await f.engine.tick()
        XCTAssertEqual(f.server.requeued, [job], "no app open, no requeue")
        f.engine.appBecameActive()
        _ = await f.engine.tick()
        XCTAssertEqual(f.server.requeued, [job, job])
        try await f.coordinator.catchUp()
        XCTAssertEqual(try f.chunkEngines(), [], "Server only: still the server's")

        try f.setMode(.serverFallback)
        _ = await f.engine.tick()
        XCTAssertEqual(f.server.releases.map { $0.reason }, ["failed"])
        XCTAssertEqual(try f.processingState(), "released")
        XCTAssertEqual(try f.chunkEngines(), ["fake"])

        let requeueTimes = { f.defaults.dictionaryRepresentation().keys.filter { $0.hasPrefix("serverProcessing.lastRequeue.") } }
        XCTAssertEqual(requeueTimes().count, 1, "kept until the next app open")
        f.engine.appBecameActive()
        _ = await f.engine.tick()
        XCTAssertEqual(requeueTimes(), [], "the segment no longer waits for a retry, so its requeue time goes")
    }

    func testAFallbackRetryWaitJobIsTakenBackAtOnce() async throws {
        let f = try ServerProcessingFixture(test: self, mode: .serverFallback)
        _ = await f.engine.tick()
        f.server.event(try f.job(), "retry_wait")
        _ = await f.engine.tick()
        XCTAssertEqual(f.server.releases.map { $0.reason }, ["failed"])
        XCTAssertEqual(try f.chunkEngines(), ["fake"])
        XCTAssertEqual(f.server.requeued, [])
    }

    // MARK: Changing the setting, rejections, imports

    func testSwitchingToThisIPhoneOnlyReleasesTheJobAndThePhoneProcessesIt() async throws {
        let f = try ServerProcessingFixture(test: self, mode: .serverOnly)
        _ = await f.engine.tick()
        let job = try f.job()
        try f.setMode(.iphone)
        _ = await f.engine.tick()
        XCTAssertEqual(f.server.releases.map { $0.job }, [job])
        XCTAssertEqual(f.server.releases.map { $0.reason }, ["mode-change"])
        XCTAssertEqual(try f.processingState(), "released")
        XCTAssertEqual(try f.chunkEngines(), ["fake"])

        let calls = f.server.calls.count
        let busy = await f.engine.tick()
        XCTAssertFalse(busy)
        XCTAssertEqual(f.server.calls.count, calls, "nothing owed: no call")

        // Something of this library is on the server, so a later forget still reaches it (contract 7.2).
        try f.forget(start + 100, start + 300)
        _ = await f.engine.tick()
        XCTAssertEqual(f.server.forgetBatches.count, 1)
    }

    func testServerOnlyUploadsARejectedResultOnceMoreThenHoldsIt() async throws {
        let f = try ServerProcessingFixture(test: self, mode: .serverOnly)
        _ = await f.engine.tick()
        let first = try f.job()
        f.server.event(first, "done")
        f.server.results[first] = try f.resultBody(job: first, pieces: [(start + 100, start + 2_000, "server words")], sha: String(repeating: "0", count: 64))
        _ = await f.engine.tick()
        XCTAssertEqual(f.server.acks.map { $0.ack.outcome }, ["rejected"])
        XCTAssertEqual(f.server.acks.map { $0.ack.code }, ["sha-mismatch"])
        XCTAssertEqual(try f.processingState(), "waiting")
        XCTAssertEqual(try f.chunkEngines(), [])

        _ = await f.engine.tick()
        let second = try f.job()
        XCTAssertNotEqual(second, first)
        XCTAssertEqual(f.server.manifests.count, 2, "a fresh upload id")
        f.server.event(second, "done")
        f.server.results[second] = try f.resultBody(job: second, pieces: [(start + 100, start + 2_000, "server words")], forgetRevision: 99)
        _ = await f.engine.tick()
        XCTAssertEqual(f.server.acks.map { $0.ack.code }, ["sha-mismatch", "forget-changed"])
        XCTAssertEqual(try f.processingState(), "queued")
        XCTAssertEqual(try f.string("SELECT last_error FROM server_processing"), "held:rejected")
        try await f.coordinator.catchUp()
        XCTAssertEqual(try f.chunkEngines(), [], "Server only: held, never processed on the phone")

        try f.setMode(.iphone)
        _ = await f.engine.tick()
        XCTAssertEqual(try f.chunkEngines(), ["fake"], "This iPhone only: the phone does it")
    }

    func testServerOnlyAcknowledgesARejectedResultBeforeUploadingItAgain() async throws {
        let f = try ServerProcessingFixture(test: self, mode: .serverOnly)
        _ = await f.engine.tick()
        let first = try f.job()
        f.server.event(first, "done")
        f.server.results[first] = try f.resultBody(job: first, pieces: [(start + 100, start + 2_000, "server words")], sha: String(repeating: "0", count: 64))
        f.server.ackDown = true
        _ = await f.engine.tick()
        XCTAssertEqual(f.server.acks.count, 0)
        XCTAssertEqual(try f.processingState(), "done", "the server refuses a replacement job until this result is acknowledged")
        XCTAssertEqual(try f.int("SELECT rejections FROM server_processing"), 0)
        XCTAssertEqual(f.server.manifests.count, 1, "no upload again yet")

        f.server.ackDown = false
        _ = await f.engine.tick()
        XCTAssertEqual(f.server.acks.map { $0.ack.code }, ["sha-mismatch"], "the next round rejects and acknowledges it again")
        XCTAssertEqual(try f.processingState(), "waiting")
        _ = await f.engine.tick()
        XCTAssertEqual(f.server.manifests.count, 2, "and only then uploads it once more")
        XCTAssertNotEqual(try f.job(), first)
    }

    func testAnAppliedResultWithVoicesLeftToThePhoneAsksTheAppToLabelThem() async throws {
        for (mode, posts) in [(ServerProcessingMode.serverFallback, 1), (.serverOnly, 0)] {
            let f = try ServerProcessingFixture(test: self, mode: mode)
            _ = await f.engine.tick()
            let job = try f.job()
            f.server.event(job, "done")
            f.server.results[job] = try f.resultBody(job: job, pieces: [(start + 100, start + 2_000, "server words")])
            var posted = 0
            let observer = NotificationCenter.default.addObserver(forName: ServerProcessingEngine.voicesForPhone, object: nil, queue: nil) { _ in posted += 1 }
            _ = await f.engine.tick()  // the notification is posted within the round
            NotificationCenter.default.removeObserver(observer)
            XCTAssertEqual(try f.processingState(), "voices_waiting")
            XCTAssertEqual(posted, posts, "\(mode): in Server only the voices wait for the server, not the phone")
        }
    }

    func testAfterARestoreThePollReadsAgainTheEventsOfJobsTheRestoredRowsWaitOn() async throws {
        let f = try ServerProcessingFixture(test: self, mode: .serverFallback)
        _ = await f.engine.tick()
        let job = try f.job()
        f.server.event(job, "done")
        _ = await f.engine.tick()  // the result is not there yet
        XCTAssertEqual(try f.processingState(), "done")

        // A Restore brings back a snapshot taken while the job was queued; ArchiveRestore.resetDeviceState forgets the cursor.
        try f.execute("UPDATE server_processing SET state='queued'")
        ServerJobPoller.forgetCursor(defaults: f.defaults, account: ServerProcessingFixture.session.accountID)
        f.server.results[job] = try f.resultBody(job: job, pieces: [(start + 100, start + 2_000, "server words")])
        _ = await f.engine.tick()
        XCTAssertEqual(try f.processingState(), "voices_waiting", "the job's done event was read again and its result applied")
    }

    @MainActor func testARestoreResetForgetsTheJobCursor() throws {
        let f = try ServerProcessingFixture(test: self, mode: .serverFallback)
        let account = ServerProcessingFixture.session.accountID
        let firstRecapLibrary = try f.database.queue.read { try XCTUnwrap(ServerFirstRecapReference.libraryID($0)) }
        f.defaults.set(NSNumber(value: 42), forKey: ServerJobPoller.cursorKey(account))
        let other = ServerJobPoller.cursorKey("other-account")
        f.defaults.set(NSNumber(value: 3), forKey: other)
        try ArchiveRestore.resetDeviceState(f.database, session: ServerProcessingFixture.session,
                                            key: StoredAccountKey(accountID: account, keyID: "key-1", ordinal: 1, bytes: Data(repeating: 1, count: 32)),
                                            master: try ArchiveMasterKey(keyData: Data(repeating: 8, count: 32), profileID: String(repeating: "a", count: 32)),
                                            epoch: "epoch-1", now: 1, clearAudioPaths: false, defaults: f.defaults)
        XCTAssertNil(f.defaults.object(forKey: ServerJobPoller.cursorKey(account)), "the next poll reads from the start")
        XCTAssertEqual(f.defaults.integer(forKey: other), 3, "unrelated ordinary accounts are unchanged")
        let restoredLibrary = try f.database.queue.read { try XCTUnwrap(ServerFirstRecapReference.libraryID($0)) }
        XCTAssertNotEqual(restoredLibrary, firstRecapLibrary, "old recap results cannot name the restored library")
    }

    // MARK: Uploads down in fallback

    func testFallbackProbesUploadsOncePerBackoffStepWhileTheyAreDown() async throws {
        let f = try ServerProcessingFixture(test: self, mode: .serverFallback)
        let account = ServerProcessingFixture.session.accountID
        f.defaults.set(true, forKey: "serverProcessing.available." + account)
        // Uploads failed for over 15 minutes while polls still answered: everything already went back to the phone.
        f.defaults.set(NSNumber(value: f.clock - 16 * 60_000), forKey: "serverProcessing.uploadUnavailableSince." + account)
        try f.engine.claimNow()
        XCTAssertEqual(try f.processingState(), "waiting", "a probe")
        try f.execute("DELETE FROM server_processing")
        try f.engine.claimNow()
        XCTAssertNil(try f.processingState(), "the next probe waits for the backoff (30 s)")
        f.advance(minutes: 0.5)
        try f.engine.claimNow()
        XCTAssertEqual(try f.processingState(), "waiting")

        f.server.uploadsDown = true
        _ = await f.engine.tick()
        XCTAssertEqual(f.server.calls.filter { $0 == "begin" }.count, 1, "one small request; its failure ends the round's uploads")
        XCTAssertEqual(try f.processingState(), "phone", "and the probe goes straight back to the phone")
    }

    func testAProbeThatUploadsEndsTheUploadOutage() async throws {
        let f = try ServerProcessingFixture(test: self, mode: .serverFallback)
        let account = ServerProcessingFixture.session.accountID
        f.defaults.set(true, forKey: "serverProcessing.available." + account)
        f.defaults.set(NSNumber(value: f.clock - 16 * 60_000), forKey: "serverProcessing.uploadUnavailableSince." + account)
        try f.engine.claimNow()
        _ = await f.engine.tick()
        XCTAssertEqual(try f.processingState(), "queued", "the server took the probe")
        XCTAssertNil(f.reachability.uploadUnavailableSince, "a stored chunk ended the outage")
    }

    // MARK: Enrollment recordings

    func testADeletedEnrollmentRecordingIsForgottenOnTheServerInEveryMode() async throws {
        for mode in [ServerProcessingMode.iphone, .serverFallback, .serverOnly] {
            let f = try ServerProcessingFixture(test: self, mode: mode)
            // This iPhone only: voiceprints this phone sent earlier are on the server (VoiceprintSync's per-account flag).
            f.defaults.set(true, forKey: VoiceprintSync.onServerKey(ServerProcessingFixture.session.accountID))
            let person = try PeopleTopicsStore(database: f.database).addPerson(name: "Ann")
            var vector = [Float](repeating: 0, count: 256); vector[0] = 1
            try f.write { db in
                try db.execute(sql: "INSERT INTO voice_profile(person_id,created_at,updated_at) VALUES(?,1,1)", arguments: [person])
                try db.execute(sql: """
                    INSERT INTO voice_sample(profile_id,kind,embedding,weight,created_at,enrollment_id,enrollment_hash,audio_pcm,sample_seconds,recorded_start,recorded_end)
                    VALUES(?,'tagged',?,40,7,'enroll-1','hash',?,10,1000,11000)
                    """, arguments: [db.lastInsertedRowID, VoiceMath.encode(vector), Data(repeating: 7, count: 320_000)])
            }
            try SpeakerStore(database: f.database).deleteEnrollment(id: "enroll-1", personID: person)
            XCTAssertEqual(try f.strings("SELECT segment_uid FROM server_forget_outbox"), ["enrollment:enroll-1"], "\(mode)")

            _ = await f.engine.tick()
            let sent = f.server.forgetBatches.flatMap { $0 }.filter { $0.segmentUid == "enrollment:enroll-1" }
            XCTAssertEqual(sent.map { [$0.startMs, $0.endMs] }, [[1000, 11000]], "\(mode): the recording leaves the server")
        }
    }

    func testImportsStayOnThePhone() async throws {
        let f = try ServerProcessingFixture(test: self, mode: .serverFallback)
        try f.makeImport()
        _ = await f.engine.tick()
        XCTAssertEqual(try f.int("SELECT COUNT(*) FROM server_processing"), 0)
        XCTAssertEqual(f.server.uploadCalls, 0)
    }

    func testNoAccountGivesEverythingBackToThePhone() async throws {
        let f = try ServerProcessingFixture(test: self, mode: .serverFallback)
        _ = await f.engine.tick()
        let job = try f.job()
        f.state.signedIn = false
        _ = await f.engine.tick()
        XCTAssertEqual(try f.processingState(), "phone")
        XCTAssertEqual(try f.chunkEngines(), ["fake"])
        f.state.signedIn = true
        _ = await f.engine.tick()
        XCTAssertEqual(f.server.releases.map { $0.job }, [job], "the owed release goes once an account is back")
        XCTAssertEqual(try f.processingState(), "released")
    }

    func testAPhoneSealedSegmentGetsItsKeepOnlyCopyWithoutAnotherWake() async throws {
        let f = try ServerProcessingFixture(test: self, mode: .serverFallback, autoRun: true)
        // The phone had started this segment before a server mode was on, so it stays the phone's (no job).
        try f.execute("INSERT INTO server_processing(segment_id,state,updated_at) VALUES(?,'phone',0)", [try f.segmentID()])
        let gate = Gate()
        f.state.phoneGate = { await gate.wait() }
        let kept = expectation(description: "the keep-only copy went up")
        f.server.onCompleted = { if !$0.process { kept.fulfill() } }

        let pass = Task { try await f.coordinator.catchUp() }
        await gate.waitUntilEntered()
        await f.engine.settle()  // every round started so far ran while the segment was not sealed yet
        XCTAssertEqual(f.server.stored.count, 0, "nothing to keep before the phone seals it")
        await gate.open()
        try await pass.value
        // No timer is left (nothing was outstanding) and no file closes: only the end of the pass can start the round.
        await fulfillment(of: [kept], timeout: 5)
        XCTAssertEqual(f.server.stored[try f.uid()], try Data(contentsOf: f.url))
        f.engine.stop()
    }

    /// A file close is posted on the capture store's queue (idle close) or on the main thread inside
    /// `CaptureStore.append` (a 10-minute rotation). The engine's keychain read, database reads and registration write
    /// run on its own queue, so the close returns while they are still blocked, and the file is registered after.
    func testAFileCloseReturnsWhileTheEnginesWorkIsBlocked() throws {
        // The default (never chose, a server ready here): the mode needs the session, which the test holds.
        let f = try ServerProcessingFixture(test: self, mode: .serverOnly)
        try f.execute("DELETE FROM setting WHERE key=?", [ServerProcessingMode.settingKey])
        f.defaults.set(true, forKey: ServerProcessingEngine.readyKey(ServerProcessingFixture.session.accountID))
        let entered = DispatchSemaphore(value: 0), gate = DispatchGroup()
        gate.enter()
        let server = f.server
        let engine = ServerProcessingEngine(repository: f.repository, defaults: f.defaults,
                                            session: { entered.signal(); gate.wait(); return ServerProcessingFixture.session },
                                            makeAPI: { _ in server }, autoRun: false)
        var released = false
        defer { if !released { gate.leave() }; engine.stop() }
        let store = try CaptureStore(directory: f.root.appendingPathComponent("audio/second"), rotationSeconds: 3600)
        try store.append(CapturedFrame(arrivalUnixMilliseconds: ServerProcessingFixture.start + 60_000, packetID: 1,
                                       source: .live, opus: Data(repeating: 0xF8, count: 40)))
        engine.observeApp()

        let closed = DispatchSemaphore(value: 0)
        DispatchQueue(label: "test.capture-close").async {
            try? store.close() // posts didCloseFile on this thread
            closed.signal()
        }
        XCTAssertEqual(closed.wait(timeout: .now() + 5), .success, "The close never waits for the engine's work")
        // The engine's own queue runs at utility priority, which a loaded Xcode Cloud machine can starve for more than 5 s
        // (the forget send hit the same); only the close above must return at once, so the later waits are generous.
        XCTAssertEqual(entered.wait(timeout: .now() + 30), .success, "The engine's work ran, off the posting thread")
        XCTAssertEqual(try f.int("SELECT COUNT(*) FROM segment WHERE audio_path IS NOT NULL"), 1, "Nothing registered yet")

        gate.leave(); released = true // the blocked session read finishes, then the file is registered
        let registered = expectation(for: NSPredicate { _, _ in
            ((try? f.int("SELECT COUNT(*) FROM segment WHERE audio_path IS NOT NULL")) ?? 0) == 2
        }, evaluatedWith: nil)
        wait(for: [registered], timeout: 30)
    }

    // MARK: Forgets

    func testForgetCommitWakesAnIdleEngineAndSendsTheOutbox() async throws {
        let f = try ServerProcessingFixture(test: self, mode: .serverFallback, autoRun: true)
        f.engine.observeApp()
        await f.engine.settle()
        try f.forget(start + 100, start + 300)

        NotificationCenter.default.post(name: ProcessingForget.didCommit, object: nil)
        await f.engine.settle()

        XCTAssertEqual(f.server.forgetBatches.count, 1)
        f.engine.stop()
    }

    /// Server with fallback: a failed job comes back to this iPhone (Server only holds it instead, see
    /// `testServerOnlyHoldsAFailedJobUntilTheOwnerPicksAnotherMode`).
    func testReturnedWorkIsSignalledBeforeALaterPollPageFails() async throws {
        let f = try ServerProcessingFixture(test: self, mode: .serverFallback)
        _ = await f.engine.tick()
        let job = try f.job()
        f.server.event(job, "failed", error: "audio-undecodable")
        for _ in 0..<99 { f.server.event(job, "running") }
        f.server.failJobsAfter = 100
        let returned = expectation(description: "returned work")
        f.engine.connect(.init(claim: { false }, returned: { returned.fulfill() }))

        _ = await f.engine.tick()

        await fulfillment(of: [returned], timeout: 1)
        XCTAssertEqual(try f.processingState(), "released")
    }

    func testForgetsGoThroughTheOutboxUntilTheServerConfirmsThem() async throws {
        let f = try ServerProcessingFixture(test: self, mode: .serverFallback)
        _ = await f.engine.tick()
        f.server.down = true
        try f.forget(start + 100, start + 300)
        _ = await f.engine.tick()
        XCTAssertEqual(f.server.forgetBatches.count, 0)
        XCTAssertEqual(try f.strings("SELECT sent_state FROM server_forget_outbox"), ["new"], "kept until the server can be reached")

        f.server.down = false
        f.server.forgetState = { _ in "pending" }
        _ = await f.engine.tick()
        XCTAssertEqual(f.server.forgetBatches.count, 1)
        XCTAssertEqual(f.server.forgetBatches.first?.map { $0.segmentUid }, [try f.uid()])
        XCTAssertEqual(f.server.forgetBatches.first?.map { $0.startMs }, [start + 100])
        XCTAssertEqual(try f.strings("SELECT sent_state FROM server_forget_outbox"), ["pending"])

        f.server.forgetState = { _ in "done" }
        _ = await f.engine.tick()
        XCTAssertEqual(f.server.forgetBatches.count, 2, "a pending purge is asked about again")
        XCTAssertEqual(try f.strings("SELECT sent_state FROM server_forget_outbox"), ["done"])
        _ = await f.engine.tick()
        XCTAssertEqual(f.server.forgetBatches.count, 2, "a confirmed forget is not sent again")

        // At the next app open a confirmed range forget leaves the outbox; an unconfirmed one stays.
        f.server.down = true
        try f.forget(start + 400, start + 500)
        f.engine.appBecameActive()
        _ = await f.engine.tick()
        XCTAssertEqual(try f.strings("SELECT start_ms||' '||sent_state FROM server_forget_outbox"), ["\(start + 400) new"])
        f.server.down = false
        _ = await f.engine.tick()
        XCTAssertEqual(f.server.forgetBatches.count, 3)
        XCTAssertEqual(f.server.forgetBatches.last?.map { $0.startMs }, [start + 400], "the pruned forget is not sent again")
    }

    /// A forget queued while a round runs goes out on its own at once (`forgetQueued`), not after that round: here the
    /// round is held in its upload, and the forget reaches the server while it still is.
    func testAForgetQueuedDuringARoundDoesNotWaitForIt() async throws {
        let f = try ServerProcessingFixture(test: self, mode: .serverFallback, autoRun: true)
        f.makeCurrent(self)
        let gate = Gate()
        f.server.uploadGate = { await gate.wait() }
        f.engine.kick()
        await gate.waitUntilEntered()

        let received = expectation(description: "the server received the forget")
        received.assertForOverFulfill = false
        f.server.onForgets = { _ in received.fulfill() }
        try f.forget(start + 100, start + 300)
        // The server's answer is written after `onForgets` runs, so wait for the confirmed row itself.
        let confirmed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (try? f.strings("SELECT sent_state FROM server_forget_outbox")) == ["done"]
        }, object: nil)
        f.engine.forgetQueued()
        await fulfillment(of: [received, confirmed], timeout: 5)
        XCTAssertEqual(f.server.uploadCalls, 1, "the round is still held in its upload's first request")

        f.server.uploadGate = nil
        await gate.open()
        await f.engine.settle()
        XCTAssertEqual(try f.processingState(), "queued", "the held round finished its upload")
    }

    /// Only the forget send runs at the owner's priority: the round `forgetQueued` also starts stays at utility, so the
    /// phone pass it hands work back to (`Hooks.returned`) is not run at user-initiated priority.
    func testTheRoundAForgetStartsHandsWorkBackAtUtilityPriority() async throws {
        let f = try ServerProcessingFixture(test: self, mode: .serverFallback, autoRun: true)
        f.makeCurrent(self)
        await f.engine.settle()
        XCTAssertEqual(try f.processingState(), "queued")

        let seen = PrioritiesSeen()
        let returned = expectation(description: "the round handed the work back")
        returned.assertForOverFulfill = false
        f.engine.connect(.init(claim: { false }, returned: { await seen.add(Task.currentPriority); returned.fulfill() }))
        f.state.signedIn = false  // the round takes the server's work back (no account) and hands it to the phone
        try f.forget(start + 100, start + 300)
        f.engine.forgetQueued()
        await fulfillment(of: [returned], timeout: 5)
        let priorities = await seen.priorities
        XCTAssertEqual(priorities.first, .utility, "\(priorities)")
    }

    /// A forget is the round's first call: it never waits behind the mode mirror, the capabilities check or an upload.
    /// The upload of the same file still goes in that round, carrying the forgotten range.
    func testAForgetGoesOutBeforeTheRoundsOtherCalls() async throws {
        let f = try ServerProcessingFixture(test: self, mode: .serverFallback)
        try f.forget(start + 100, start + 300)
        _ = await f.engine.tick()
        XCTAssertEqual(f.server.calls.first, "forgets", "\(f.server.calls)")
        let forgets = try XCTUnwrap(f.server.calls.firstIndex(of: "forgets")), begin = try XCTUnwrap(f.server.calls.firstIndex(of: "begin"))
        XCTAssertLessThan(forgets, begin)
        XCTAssertEqual(try f.processingState(), "queued")
        XCTAssertEqual(f.server.manifests.values.map(\.forgotten), [[.init(startMs: start + 100, endMs: start + 300)]])

        // A later round: the forget is again first, ahead of the job poll.
        try f.forget(start + 400, start + 500)
        let before = f.server.calls.count
        _ = await f.engine.tick()
        XCTAssertEqual(f.server.calls.dropFirst(before).first, "forgets", "\(f.server.calls.dropFirst(before))")
        XCTAssertEqual(f.server.forgetBatches.count, 2)
    }
}

/// The priorities a hook ran at, in order.
private actor PrioritiesSeen {
    private(set) var priorities: [TaskPriority] = []
    func add(_ priority: TaskPriority) { priorities.append(priority) }
}
