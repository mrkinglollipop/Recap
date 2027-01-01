import XCTest
@testable import Recap

final class HostedAudioEngineTests: XCTestCase {
    private let start = Int64(ServerProcessingFixture.start)

    func testHostedSessionTranscribesWithoutChangingTheExistingChoiceOrDeletingAudio() async throws {
        let f = try makeHosted()
        let bytes = try Data(contentsOf: f.url)

        _ = await f.engine.tick()

        XCTAssertEqual(try f.processingState(), "queued")
        XCTAssertEqual(f.server.stored[try f.uid()], bytes)
        guard try f.processingState() == "queued" else { return }
        try await f.coordinator.catchUp()
        XCTAssertEqual(try f.chunkTexts(), [], "The phone must leave hosted-owned audio alone.")
        let job = try f.job()
        f.server.event(job, "done")
        f.server.results[job] = try f.resultBody(job: job, pieces: [(start + 100, start + 2_000, "hosted fixture words")])
        _ = await f.engine.tick()

        XCTAssertEqual(try f.chunkTexts(), ["hosted fixture words"])
        XCTAssertEqual(try Data(contentsOf: f.url), bytes)
        XCTAssertEqual(try f.engine.ownerChoice(), .iphone)
    }
    func testPriorRecordingDoesNotGoToHostedServer() async throws {
        let f = try makeHosted(joinedAt: start)
        _ = await f.engine.tick()
        XCTAssertEqual(f.server.uploadCalls, 0)
        try await f.coordinator.catchUp()
        XCTAssertEqual(try f.chunkEngines(), ["fake"])
    }

    func testOlderServerNeverReceivesHostedAudio() async throws {
        let f = try makeHosted()
        f.server.capabilitiesAnswer.hostedAudioScope = nil
        _ = await f.engine.tick()
        XCTAssertEqual(f.server.uploadCalls, 0)
        try await f.coordinator.catchUp()
        XCTAssertEqual(try f.chunkEngines(), ["fake"])
    }

    func testKeptPrivateOverlapAfterTheFileStartNeverUploads() async throws {
        let f = try makeHosted()
        try f.execute("""
            INSERT INTO rule_processing_interval(rule_id,start_time,end_time,private_level,priority,until_conversation_end)
            VALUES('fixture-private',?,?,?,0,0)
            """, [start + 100, start + 2_000, RulePrivateLevel.noCloudAI.rawValue])
        _ = await f.engine.tick()
        XCTAssertEqual(f.server.uploadCalls, 0)
        try await f.coordinator.catchUp()
        XCTAssertEqual(try f.chunkEngines(), ["fake"])
    }

    func testHostedPrivacyIsCheckedAgainBetweenBeginAndChunk() async throws {
        let f = try makeHosted()
        f.server.uploadGate = {
            try? f.write { try AccountSettings.set($0, value: true, forKey: "processing.onDeviceOnly") }
        }

        _ = await f.engine.tick()

        XCTAssertTrue(f.server.calls.contains("begin"))
        XCTAssertFalse(f.server.calls.contains("chunk"))
        XCTAssertFalse(f.server.calls.contains("complete"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.url.path))
    }

    func testHostedPrivacyChangeAfterAChunkStopsCompletion() async throws {
        let f = try makeHosted()
        f.server.afterChunk = {
            try? f.write { try AccountSettings.set($0, value: true, forKey: "processing.onDeviceOnly") }
        }
        _ = await f.engine.tick()
        XCTAssertTrue(f.server.calls.contains("chunk"))
        XCTAssertFalse(f.server.calls.contains("complete"))
        XCTAssertTrue(f.server.jobIDs.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.url.path))
    }

    func testLeavingStopsNewUploadsAndDoesNotOverwriteEarlierChoice() async throws {
        let f = try makeHosted()
        _ = await f.engine.tick()
        let existingUploads = f.server.uploadCalls
        XCTAssertGreaterThan(existingUploads, 0)
        f.state.hostedMembership?.active = false
        let new = try f.addSegment(after: 3_600_000)
        _ = await f.engine.tick()
        XCTAssertEqual(f.server.uploadCalls, existingUploads)
        XCTAssertNil(try f.string("SELECT state FROM server_processing WHERE segment_id=?", [new.segment]))
        XCTAssertEqual(try f.engine.ownerChoice(), .iphone)
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.url.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: new.url.path))
    }

    func testHostedAllowancePauseKeepsJobEvenDuringLaterNetworkOutage() async throws {
        let f = try makeHosted()
        _ = await f.engine.tick()
        let job = try f.job()
        let reset = f.clock + 86_400_000
        f.server.event(job, "retry_wait", error: "quota-exceeded",
                       hostedPause: .init(error: "quota-exceeded", resetAtMs: reset))
        _ = await f.engine.tick()
        f.server.down = true
        _ = await f.engine.tick()
        f.advance(minutes: 20)
        _ = await f.engine.tick()
        try await f.coordinator.catchUp()
        XCTAssertEqual(try f.job(), job)
        XCTAssertEqual(try f.chunkTexts(), [])
        XCTAssertEqual(try f.engine.hostedAudioWait()?.resetAt, reset)
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.url.path))
    }

    func testAnExpiredLeaseDoesNotReleaseAKnownHostedLimit() async throws {
        let f = try makeHosted()
        _ = await f.engine.tick()
        let job = try f.job()
        f.server.event(job, "retry_wait", error: "quota-exceeded",
                       hostedPause: .init(error: "quota-exceeded", resetAtMs: f.clock + 86_400_000))
        f.advance(minutes: 45)
        _ = await f.engine.tick()
        XCTAssertNotNil(try f.engine.hostedAudioWait())
        XCTAssertTrue(f.server.releases.isEmpty)
        XCTAssertEqual(try f.chunkTexts(), [])
    }

    func testPausedJobKeepsCheckingWhenScopeIsTemporarilyUnavailable() async throws {
        let f = try makeHosted()
        _ = await f.engine.tick()
        let job = try f.job()
        f.server.event(job, "retry_wait", error: "quota-exceeded",
                       hostedPause: .init(error: "quota-exceeded", resetAtMs: f.clock + 60_000))
        _ = await f.engine.tick()
        f.server.capabilitiesAnswer.hostedAudioScope = nil
        let busy = await f.engine.tick()
        XCTAssertTrue(busy)
        XCTAssertEqual(try f.job(), job)
        f.server.capabilitiesAnswer.hostedAudioScope = true
        f.server.event(job, "queued")
        _ = await f.engine.tick()
        XCTAssertNil(try f.engine.hostedAudioWait())
        XCTAssertEqual(try f.job(), job)
        XCTAssertEqual(f.server.uploadCalls, 3)
    }

    @MainActor func testRestoreReplaysCompletionForAHostedJobPausedInTheSnapshot() async throws {
        let f = try makeHosted()
        _ = await f.engine.tick()
        let job = try f.job()
        f.server.event(job, "retry_wait", error: "quota-exceeded",
                       hostedPause: .init(error: "quota-exceeded", resetAtMs: f.clock + 60_000))
        _ = await f.engine.tick()
        f.server.event(job, "done")
        _ = await f.engine.tick()
        XCTAssertEqual(try f.processingState(), "done")

        // Restore a snapshot from before this device consumed the completion event.
        try f.execute("UPDATE server_processing SET state='queued',last_error='hosted-pause:quota-exceeded'")
        let session = ServerProcessingFixture.session
        try ArchiveRestore.resetDeviceState(f.database, session: session,
                                            key: StoredAccountKey(accountID: session.accountID, keyID: "key-1", ordinal: 1, bytes: Data(repeating: 1, count: 32)),
                                            master: try ArchiveMasterKey(keyData: Data(repeating: 8, count: 32), profileID: String(repeating: "a", count: 32)),
                                            epoch: "epoch-1", now: 1, clearAudioPaths: false, defaults: f.defaults)
        f.server.results[job] = try f.resultBody(job: job, pieces: [(start + 100, start + 2_000, "restored hosted words")])
        _ = await f.engine.tick()
        XCTAssertNil(try f.engine.hostedAudioWait())
        XCTAssertEqual(try f.chunkTexts(), ["restored hosted words"])
    }

    func testFinishedHostedJobClearsPreviousLimitAndCanFallBackIfResultIsDown() async throws {
        let f = try makeHosted()
        _ = await f.engine.tick()
        let job = try f.job()
        f.server.event(job, "retry_wait", error: "quota-exceeded",
                       hostedPause: .init(error: "quota-exceeded", resetAtMs: f.clock + 60_000))
        _ = await f.engine.tick()
        XCTAssertNotNil(try f.engine.hostedAudioWait())

        f.advance(minutes: 2)
        f.server.event(job, "done")
        f.server.resultUnreachable = true
        _ = await f.engine.tick()
        XCTAssertNil(try f.engine.hostedAudioWait())
        f.advance(minutes: 16)
        _ = await f.engine.tick()
        try await f.coordinator.catchUp()
        XCTAssertEqual(try f.chunkEngines(), ["fake"])
    }

    func testAudioTooLongIsHeldWithoutPollingTheFinishedJobAgain() async throws {
        let f = try makeHosted()
        _ = await f.engine.tick()
        let job = try f.job()
        f.server.event(job, "failed", error: "audio-too-long")
        let busy = await f.engine.tick()
        XCTAssertFalse(busy)
        XCTAssertEqual(try f.job(), job)
        XCTAssertEqual(try f.engine.hostedAudioWait()?.reason, "hosted-audio-too-long")
        XCTAssertNil(try f.engine.hostedAudioWait()?.resetAt)
        let polls = f.server.calls.filter { $0 == "jobs" }.count
        _ = await f.engine.tick()
        XCTAssertEqual(f.server.calls.filter { $0 == "jobs" }.count, polls)
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.url.path))
    }

    func testHostedUploadRecoveryReadsPauseFromCompletionEvenWithoutFeedEvent() async throws {
        let f = try makeHosted()
        let reset = f.clock + 60_000
        f.server.recoveredHostedPause = .init(error: "quota-exceeded", resetAtMs: reset)
        _ = await f.engine.tick()
        XCTAssertEqual(try f.engine.hostedAudioWait()?.resetAt, reset)
        XCTAssertEqual(f.server.uploadCalls, 3)
        let job = try f.job()
        _ = await f.engine.tick()
        XCTAssertEqual(try f.job(), job)
        XCTAssertEqual(f.server.uploadCalls, 3)
    }

    func testHostedLeaseExpiresWhenWorkerStopsButHTTPStillWorks() async throws {
        let f = try makeHosted()
        _ = await f.engine.tick()
        let job = try f.job()
        f.advance(minutes: 31)
        _ = await f.engine.tick()
        XCTAssertTrue(f.server.releases.isEmpty, "The lease grace period still applies.")
        f.advance(minutes: 1)
        _ = await f.engine.tick()
        try await f.coordinator.catchUp()
        XCTAssertEqual(f.server.releases.first?.job, job)
        XCTAssertEqual(f.server.releases.first?.reason, "lease-expired")
        XCTAssertEqual(try f.chunkEngines(), ["fake"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.url.path))
    }

    func testExpiredUploadRetriesWithFreshIDAndCreatesOnlyOneJob() async throws {
        let f = try makeHosted()
        f.server.expireUploadIDs = true
        _ = await f.engine.tick()
        let expired = try XCTUnwrap(f.server.attemptedUploadIDs.first)
        f.server.expireUploadIDs = false
        f.advance(minutes: 1)
        _ = await f.engine.tick()
        XCTAssertEqual(f.server.attemptedUploadIDs.count, 2)
        XCTAssertNotEqual(f.server.attemptedUploadIDs.last, expired)
        XCTAssertEqual(f.server.jobIDs.count, 1)
        XCTAssertEqual(f.server.stored[try f.uid()], try Data(contentsOf: f.url))
    }

    func testRepeatedUploadConflictsReturnAudioToPhoneWithoutMoreRequests() async throws {
        let f = try makeHosted(personalCloudDraft: true)
        f.server.expireUploadIDs = true
        for _ in 0..<5 {
            _ = await f.engine.tick()
            f.advance(minutes: 5)
        }
        try await f.coordinator.catchUp()
        XCTAssertEqual(f.server.attemptedUploadIDs.count, 3)
        XCTAssertEqual(Set(f.server.attemptedUploadIDs).count, 3)
        XCTAssertTrue(f.server.jobIDs.isEmpty)
        XCTAssertEqual(try f.chunkEngines(), ["fake"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.url.path))
    }

    func testIncompatibleHostedUploadReturnsAudioToThePhone() async throws {
        let f = try makeHosted()
        f.server.beginRefusal = .answer(status: 426, code: "upgrade-required")
        _ = await f.engine.tick()
        try await f.coordinator.catchUp()
        XCTAssertEqual(try f.chunkEngines(), ["fake"])
        _ = await f.engine.tick()
        XCTAssertEqual(f.server.uploadCalls, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.url.path))
    }

    func testHostedOutageLetsPhoneFinishAndLateResultDoesNotWriteTwice() async throws {
        let f = try makeHosted(personalCloudDraft: true)
        _ = await f.engine.tick()
        let job = try f.job()
        f.server.down = true
        _ = await f.engine.tick()
        f.advance(minutes: 16)
        _ = await f.engine.tick()
        try await f.coordinator.catchUp()
        let phoneWords = try f.chunkTexts()
        XCTAssertEqual(try f.chunkEngines(), ["fake"])
        let rank = try XCTUnwrap(f.int("SELECT e.rank FROM transcript_run r JOIN stt_engine e ON e.id=r.engine_id WHERE r.state='current'"))
        let wanted = try f.int("SELECT wants_rank FROM transcript_run WHERE state='current'")
        XCTAssertFalse(TranscriptionUpgradeQueue.needsPass(rank: Int(rank), wants: wanted.map(Int.init),
                                                            requested: false, target: TranscriberRoute.cloudRank),
                       "A local takeover must not schedule a later paid upgrade.")
        f.server.down = false
        f.server.event(job, "done")
        f.server.results[job] = try f.resultBody(job: job, pieces: [(start + 100, start + 2_000, "late hosted words")])
        f.server.releaseAnswer = .done
        f.server.ackDown = true
        _ = await f.engine.tick()
        XCTAssertTrue(f.server.acks.isEmpty)
        f.server.ackDown = false
        _ = await f.engine.tick()
        XCTAssertEqual(f.server.acks.map { $0.ack.outcome }, ["dropped-phone-first"])
        XCTAssertEqual(try f.chunkTexts(), phoneWords)
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.url.path))
    }

    func testFailedHostedForgetIsRetriedBeforeNewUploads() async throws {
        let f = try makeHosted()
        _ = await f.engine.tick()
        let segment = try f.segmentID()
        try f.write { try f.repository.forget(segmentID: segment, start: start, end: start + 5_000, in: $0) }
        _ = try f.addSegment(after: 3_600_000)
        f.server.forgetsUnreachable = true
        _ = await f.engine.tick()
        XCTAssertEqual(f.server.uploadCalls, 3)
        f.server.forgetsUnreachable = false
        _ = await f.engine.tick()
        XCTAssertEqual(f.server.forgetBatches.count, 1)
        XCTAssertEqual(f.server.uploadCalls, 6)
    }

    func testHostedForgetOutageLetsNewAudioTranscribeOnThePhoneWithoutUploading() async throws {
        let f = try makeHosted(personalCloudDraft: true)
        _ = await f.engine.tick()
        let segment = try f.segmentID()
        try f.write { try f.repository.forget(segmentID: segment, start: start, end: start + 5_000, in: $0) }
        let new = try f.addSegment(after: 3_600_000)
        f.server.forgetsUnreachable = true
        _ = await f.engine.tick()
        f.advance(minutes: 16)
        _ = await f.engine.tick()
        try await f.coordinator.catchUp()
        XCTAssertEqual(f.server.uploadCalls, 3)
        XCTAssertEqual(try f.chunkEngines(), ["fake"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: new.url.path))
    }

    func testForgetSurvivesOfflineLeaveAndEngineRestart() async throws {
        let f = try makeHosted()
        _ = await f.engine.tick()
        let uid = try f.uid()
        XCTAssertNotNil(f.server.stored[uid])
        f.server.down = true
        f.state.hostedMembership?.active = false
        let segment = try f.segmentID()
        try f.write { try f.repository.forget(segmentID: segment, start: start, end: start + 5_000, in: $0) }
        _ = await f.engine.tick()
        XCTAssertNotNil(f.server.stored[uid])
        f.server.down = false
        f.server.forgetState = { _ in "pending" }
        let repository = try TranscriptRepository(database: RecapDatabase(path: f.root.appendingPathComponent("recap.sqlite").path), root: f.root)
        let reopened = ServerProcessingEngine(repository: repository, defaults: f.defaults, session: { nil },
                                              clock: { f.clock }, autoRun: false,
                                              hostedMembership: { f.state.hostedMembership }, makeHostedAPI: { _ in f.server })
        _ = await reopened.tick()
        XCTAssertEqual(f.server.forgetBatches.last?.first?.segmentUid, uid)
        XCTAssertEqual(f.server.forgetBatches.last?.first?.startMs, start)
        XCTAssertEqual(f.server.forgetBatches.last?.first?.endMs, start + 5_000)
        let first = try XCTUnwrap(f.server.forgetBatches.last)
        f.server.forgetState = { _ in "done" }
        _ = await reopened.tick()
        XCTAssertEqual(f.server.forgetBatches.last, first, "Pending purges retry with the original identity.")
        let count = f.server.forgetBatches.count
        _ = await reopened.tick()
        XCTAssertEqual(f.server.forgetBatches.count, count, "A confirmed purge has no outstanding retry.")
    }

    private func makeHosted(joinedAt: Int64? = nil, personalCloudDraft: Bool = false) throws -> ServerProcessingFixture {
        let origin = try XCTUnwrap(URL(string: "https://cloud.example.com"))
        let account = AccountSession(token: "fixture-hosted-token", accountID: "fixture-hosted-account",
                                     appleUser: "fixture-user", created: false, issuingOrigin: origin)
        return try ServerProcessingFixture(test: self, mode: .iphone, account: account,
                                           hostedMembership: .init(origin: origin, session: account,
                                                                   joinedAt: joinedAt ?? start - 1, active: true),
                                           personalCloudDraft: personalCloudDraft)
    }
}
