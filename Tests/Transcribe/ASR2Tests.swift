import XCTest
import GRDB
@testable import Recap

final class ASR2Tests: XCTestCase {
    private static let fixtureNow = Date(timeIntervalSince1970: 1_800_000_000)
    private func fixture() throws -> (TranscriptRepository, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let repository = try TranscriptRepository(database: RecapDatabase(path: root.appendingPathComponent("recap.sqlite").path), root: root, rewriteAfterCommit: false)
        let bytes = try Data(contentsOf: XCTUnwrap(Bundle(for: Self.self).url(forResource: "known-speech", withExtension: "frames")))
        let count: UInt16 = try bytes.integer(at: 0)
        let packet = bytes.subdata(in: 2..<(2 + Int(count)))
        let store = try CaptureStore(directory: root)
        for index in 0..<10 { try store.append(.init(arrivalUnixMilliseconds: 100000 + UInt64(index * 20), packetID: UInt16(index), source: .live, opus: packet)) }
        try store.close()
        let url = try XCTUnwrap(store.segmentURLs().first)
        try repository.register(url: url)
        try repository.commit(segment: 1, frameCount: 10, results: [.init(startUnixMilliseconds: 100000, endUnixMilliseconds: 100200, text: "Apple draft", engine: "apple-speech", isFinal: true)], consumedThrough: 100200, finishingFileSize: UInt64(Data(contentsOf: url).count))
        return (repository, url)
    }
    private func queue(_ repository: TranscriptRepository, accept: @escaping (TimedTranscript) -> Bool = { _ in true },
                       body: @escaping ([Float]) async throws -> String = { _ in "Parakeet upgrade" }) -> TranscriptionUpgradeQueue {
        TranscriptionUpgradeQueue(repository: repository, now: { Self.fixtureNow }, accept: accept) {
            .init(provenance: .parakeet, makeEngines: { _ in { ParakeetEngine(transcribe: body) } })
        }
    }
    private func texts(_ r: TranscriptRepository) throws -> [String] {
        try r.database.queue.read { try String.fetchAll($0, sql: "SELECT text FROM transcript_chunk ORDER BY start_time") }
    }
    private func scalar(_ r: TranscriptRepository, _ sql: String) throws -> Int {
        try r.database.queue.read { try Int.fetchOne($0, sql: sql)! }
    }
    func testDraftReplacedAtomicallyWithProvenanceAndOutbox() async throws {
        let (r,_) = try fixture()
        try await queue(r).catchUp()
        XCTAssertEqual(try texts(r), ["Parakeet upgrade"])
        XCTAssertEqual(try scalar(r,"SELECT e.rank FROM transcript_run r JOIN stt_engine e ON e.id=r.engine_id WHERE r.state='current'"),20)
        XCTAssertEqual(try scalar(r,"SELECT count(*) FROM transcript_change WHERE kind='replaced'"),1)
        XCTAssertEqual(try scalar(r,"SELECT count(*) FROM transcript_run WHERE state='superseded'"),1)
    }
    func testOneRejectedPieceKeepsWholeDraft() async throws {
        let (r,_) = try fixture()
        try await queue(r, accept: { _ in false }).catchUp()
        XCTAssertEqual(try texts(r),["Apple draft"])
        XCTAssertEqual(try scalar(r,"SELECT count(*) FROM transcript_run WHERE state='failed' AND error='rejected_piece'"),1)
        XCTAssertEqual(try scalar(r,"SELECT count(*) FROM transcript_change WHERE kind='replaced'"),0)
    }
    func testLoadFailureKeepsAppleAndDoesNotHotLoop() async throws {
        let (r,_) = try fixture()
        let q = TranscriptionUpgradeQueue(repository: r, now: { Self.fixtureNow }) {
            .init(provenance: .parakeet, makeEngines: { _ in throw TranscriptionError.unavailable })
        }
        try await q.catchUp(); try await q.catchUp()
        XCTAssertEqual(try texts(r),["Apple draft"])
        XCTAssertEqual(try scalar(r,"SELECT count(*) FROM transcript_run WHERE state='failed'"),1)
    }
    func testEveryModelLoadFailureRetainsAppleDraft() async throws {
        for model in ParakeetModel.allCases {
            let (r,_) = try fixture()
            let q = TranscriptionUpgradeQueue(repository: r, now: { Self.fixtureNow }) {
                .init(provenance: model.provenance, makeEngines: { _ in throw TranscriptionError.unavailable })
            }
            try await q.catchUp()
            XCTAssertEqual(try texts(r), ["Apple draft"], model.rawValue)
            XCTAssertEqual(try scalar(r, "SELECT count(*) FROM transcript_run WHERE state='failed'"), 1)
        }
    }
    func testSwitchingCompletedUpgradeDoesNotReplayWithoutManualRequest() async throws {
        let (r,_) = try fixture()
        try await queue(r).catchUp()
        let q = TranscriptionUpgradeQueue(repository: r, now: { Self.fixtureNow }) {
            .init(provenance: ParakeetModel.ultra.provenance, makeEngines: { _ in
                { ParakeetEngine(provenance: ParakeetModel.ultra.provenance) { _ in "Ultra replay" } }
            })
        }
        try await q.catchUp()
        XCTAssertEqual(try texts(r), ["Parakeet upgrade"])
        try await q.enqueueOldConversations(segmentIDs: [1]); try await q.catchUp()
        XCTAssertEqual(try texts(r), ["Ultra replay"])
    }
    func testInferenceFailureKeepsDraftAndManualRetryUsesSameQueue() async throws {
        let (r,_) = try fixture()
        try await queue(r, body: { _ in throw TranscriptionError.invalidAudio }).catchUp()
        XCTAssertEqual(try texts(r),["Apple draft"])
        let q = queue(r)
        try await q.catchUp()
        XCTAssertEqual(try texts(r),["Apple draft"])
        try await q.enqueueOldConversations(segmentIDs: [1]); try await q.catchUp()
        XCTAssertEqual(try texts(r),["Parakeet upgrade"])
    }
    func testForgottenFramesNeverReachEngine() async throws {
        let (r,_) = try fixture()
        try await r.database.queue.write { try r.forget(segmentID: 1,start: 100060,end: 100100,in: $0) }
        let counts = ASR2Samples()
        try await queue(r, body: { samples in await counts.add(samples.count); return "retained" }).catchUp()
        let observed = await counts.values
        XCTAssertEqual(observed,[960,1600])
        let chunks = try await r.database.queue.read { try Row.fetchAll($0,sql: "SELECT start_time,end_time FROM transcript_chunk") }
        XCTAssertTrue(chunks.allSatisfy { ($0["end_time"] as Double) <= 100.06 || ($0["start_time"] as Double) >= 100.1 })
    }
    func testNoUpgradeWhileInBackgroundWithoutTask() async throws {
        let (r,_) = try fixture()
        let q = TranscriptionUpgradeQueue(repository: r, mayRun: { false }, now: { Self.fixtureNow }) {
            .init(provenance: .parakeet,makeEngines: { _ in XCTFail("must not load"); return { ParakeetEngine { _ in "bad" } } })
        }
        try await q.catchUp(); XCTAssertEqual(try texts(r),["Apple draft"])
    }
    func testHeavyLeaseReleasedAfterFailure() async throws {
        let (r,_) = try fixture()
        let q = TranscriptionUpgradeQueue(repository: r, now: { Self.fixtureNow }) {
            .init(provenance: .parakeet,needsHeavyLease: true,makeEngines: { _ in throw TranscriptionError.invalidAudio })
        }
        try await q.catchUp()
        let held = await HeavyModelLease.shared.isHeld
        XCTAssertFalse(held)
    }
    func testManualRequestSurvivesQueueRecreation() async throws {
        let (r,_) = try fixture()
        try await queue(r).catchUp()
        let first = queue(r)
        try await first.enqueueOldConversations(segmentIDs: [1])
        XCTAssertEqual(try scalar(r,"SELECT count(*) FROM transcription_upgrade_request"),1)
        try await queue(r,body: { _ in "manual replay" }).catchUp()
        XCTAssertEqual(try texts(r),["manual replay"])
        XCTAssertEqual(try scalar(r,"SELECT count(*) FROM transcription_upgrade_request"),0)
    }
    func testFailedManualRedoStaysQueuedUntilRetryStops() async throws {
        let (r,_) = try fixture()
        try await queue(r).catchUp()
        let clock = Box(Self.fixtureNow)
        func failingQueue() -> TranscriptionUpgradeQueue {
            TranscriptionUpgradeQueue(repository: r, now: { clock.value }) {
                var selected = TranscriptionUpgradeQueue.Plan(provenance: .parakeet, makeEngines: { _ in
                    throw TranscriptionError.invalidAudio
                })
                selected.fallback = {
                    .init(provenance: .parakeet, makeEngines: { _ in throw TranscriptionError.invalidAudio })
                }
                return selected
            }
        }
        let failed = failingQueue()
        try await failed.enqueueOldConversations(segmentIDs: [1])
        try await failed.catchUp()
        XCTAssertEqual(try scalar(r, "SELECT count(*) FROM transcription_upgrade_request"), 1)
        clock.value.addTimeInterval(3_600)
        let stillPending = try await failingQueue().hasPendingWork()
        XCTAssertTrue(stillPending, "the requested same-rank segment remains a candidate after backoff")

        try await r.database.queue.write { db in
            try TranscriptionRetry.write(db, segment: 1, engine: STTProvenance.parakeet.checkpointKey,
                                         state: .init(attempts: 3, lastAt: 0, failures: 3, refusals: 3))
        }
        try await failingQueue().catchUp()
        XCTAssertEqual(try scalar(r, "SELECT count(*) FROM transcription_upgrade_request"), 0)
    }
    /// An owner-paid Improve is one attempt per tap: its failed request is removed (`finishOneShot`), so the failure
    /// must not say it is retrying, as the Re-transcribe request above (kept and retried) does.
    func testFailedOneShotImproveDoesNotSayItIsRetrying() async throws {
        let (r,_) = try fixture()
        try await queue(r).catchUp()
        let failing = TranscriptionUpgradeQueue(repository: r, now: { Self.fixtureNow }) {
            .init(provenance: .parakeet, makeEngines: { _ in throw TranscriptionError.invalidAudio })
        }
        try await failing.enqueueOldConversations(segmentIDs: [1], oneShot: true)
        try await failing.catchUp()
        let oneShotReason = await failing.waitingReason
        XCTAssertEqual(oneShotReason, "Transcription could not finish. Your draft is saved.")
        let failed = try await failing.finishOneShot(segmentIDs: [1])
        XCTAssertTrue(failed)
        XCTAssertEqual(try scalar(r, "SELECT count(*) FROM transcription_upgrade_request"), 0, "nothing is left to retry")

        try await r.database.queue.write { try TranscriptionRetry.reset($0, segment: 1) }
        try await failing.enqueueOldConversations(segmentIDs: [1])
        try await failing.catchUp()
        let keptReason = await failing.waitingReason
        XCTAssertTrue(keptReason?.contains("retrying in about") == true, "a kept request still retries and says so")
    }
    func testFailedAttemptsKeepDraftAndRetryAfterEachBackoff() async throws {
        let (r,_) = try fixture()
        let clock = Box(Self.fixtureNow)
        let q = TranscriptionUpgradeQueue(repository: r, now: { clock.value }) {
            .init(provenance: .parakeet,makeEngines: { _ in throw TranscriptionError.invalidAudio })
        }
        try await q.catchUp()
        clock.value = clock.value.addingTimeInterval(900)
        try await q.catchUp()
        clock.value = clock.value.addingTimeInterval(3599)
        try await q.catchUp()
        XCTAssertEqual(try scalar(r,"SELECT count(*) FROM transcript_run WHERE state='failed'"),2, "The second retry waits a full hour")
        clock.value = clock.value.addingTimeInterval(1)
        try await q.catchUp()
        XCTAssertEqual(try scalar(r,"SELECT count(*) FROM transcript_run WHERE state='failed'"),3)
        XCTAssertEqual(try texts(r),["Apple draft"])
        let pending = try await q.hasPendingWork(); XCTAssertTrue(pending)
        try await q.catchUp()
        XCTAssertEqual(try scalar(r,"SELECT count(*) FROM transcript_run WHERE state='failed'"),3, "No hot loop inside the backoff")
        clock.value = clock.value.addingTimeInterval(21_600)
        let recovered = TranscriptionUpgradeQueue(repository: r, now: { clock.value }) {
            .init(provenance: .parakeet, makeEngines: { _ in { ParakeetEngine { _ in "Recovered after backoff" } } })
        }
        try await recovered.catchUp()
        XCTAssertEqual(try texts(r),["Recovered after backoff"])
        let remains = try await recovered.hasPendingWork(); XCTAssertFalse(remains)
    }
    func testConcurrentTriggersUseOneWorker() async throws {
        let (r,_) = try fixture(), calls = ASR2Samples()
        let q = TranscriptionUpgradeQueue(repository: r,mayRun: { await Task.yield(); return true }, now: { Self.fixtureNow }) {
            .init(provenance: .parakeet,makeEngines: { _ in
                { ParakeetEngine { samples in await calls.add(samples.count); return "one worker" } }
            })
        }
        async let first: Void = q.catchUp()
        async let second: Void = q.catchUp()
        _ = try await (first,second)
        let count = await calls.values.count
        XCTAssertEqual(count,1)
        XCTAssertEqual(try texts(r),["one worker"])
    }
    func testForgetAfterPreparationRefusesCloudSendGate() async throws {
        let (r,_) = try fixture(), checks = ASR2Samples()
        let q = TranscriptionUpgradeQueue(repository: r, now: { Self.fixtureNow }) {
            .init(provenance: .parakeet,makeEngines: { canUseAudio in
                try await r.database.queue.write { try r.forget(segmentID: 1,start: 100060,end: 100100,in: $0) }
                let allowed = await canUseAudio()
                await checks.add(allowed ? 1 : 0)
                throw CancellationError()
            })
        }
        do { try await q.catchUp(); XCTFail("forget cancels") } catch is CancellationError {}
        let gates = await checks.values
        XCTAssertEqual(gates,[0])
        XCTAssertEqual(try scalar(r,"SELECT count(*) FROM transcript_run WHERE state='building'"),0)
        XCTAssertEqual(try scalar(r,"SELECT count(*) FROM transcript_run WHERE state='failed'"),0)
    }
    /// COST1 audit: a paid reply is kept unless the owner forgot that audio while it was in flight.
    func testPaidReplyKeepGateDropsOnlyAfterAForget() async throws {
        let (r,_) = try fixture(), checks = ASR2Samples()
        let q = TranscriptionUpgradeQueue(repository: r, now: { Self.fixtureNow }) {
            .init(provenance: .parakeet,makeEngines: { gate in
                await checks.add(await gate.keep() ? 1 : 0)
                try await r.database.queue.write { try r.forget(segmentID: 1,start: 100060,end: 100100,in: $0) }
                await checks.add(await gate.keep() ? 1 : 0)
                throw CancellationError()
            })
        }
        do { try await q.catchUp(); XCTFail("forget cancels") } catch is CancellationError {}
        let gates = await checks.values
        XCTAssertEqual(gates,[1,0])
    }
    @MainActor func testKeylessSettingDefaultsToParakeetAndPersistsExplicitChoices() throws {
        let defaults = try AccountSettings(database: RecapDatabase(path: ":memory:"))
        let s = TranscriberSettings(defaults: defaults, keys: FakeProviderKeys())
        XCTAssertEqual(s.choice,.parakeet); XCTAssertEqual(s.model,"x-ai/grok-stt-2.0")
        s.choice = .apple
        XCTAssertEqual(TranscriberSettings(defaults: defaults).choice,.apple)
        XCTAssertFalse(s.cloudAllowed)
        s.choice = .cloud
        XCTAssertEqual(TranscriberSettings(defaults: defaults).choice,.cloud)
        s.choice = .parakeet; XCTAssertFalse(s.cloudAllowed)
    }
    func testEngineMapsPCMTimingAndRejectsUnsupportedSampleRate() async throws {
        let engine = ParakeetEngine { audio in XCTAssertEqual(audio.count,320); return "fixture" }
        try await engine.ingest(.init(samples: Array(repeating: 0,count: 320),sampleRate: 16000,startUnixMilliseconds: 123))
        try await engine.finish()
        var result: [TimedTranscript] = []
        for try await piece in engine.results { result.append(piece) }
        XCTAssertEqual(result.first?.startUnixMilliseconds,123); XCTAssertEqual(result.first?.endUnixMilliseconds,143)
        do { try await ParakeetEngine { _ in "" }.ingest(.init(samples: [0],sampleRate: 44100,startUnixMilliseconds: 0)); XCTFail("invalid rate") }
        catch TranscriptionError.invalidAudio {}
    }
    func testPrivateIntervalPreventsCloudEngineCreationAndRetainsAppleDraft() async throws {
        for level in RulePrivateLevel.allCases {
            let (r, _) = try fixture()
            try await r.database.queue.write { db in
                try db.execute(sql: "INSERT INTO rule_processing_interval(rule_id,start_time,end_time,private_level,priority) VALUES('private',100050,100100,?,0)", arguments:[level.rawValue])
            }
            let called = Flag()
            let worker = TranscriptionUpgradeQueue(repository:r, now:{ Self.fixtureNow }) {
                .init(provenance:OpenRouterTranscriber.provenance(model:"fixture-cloud"),makeEngines:{ _ in
                    called.value = true
                    return { ParakeetEngine(transcribe: { _ in "must never run" }) }
                })
            }
            try await worker.catchUp()
            XCTAssertFalse(called.value)
            XCTAssertEqual(try texts(r),["Apple draft"])
        }
    }
    func testRuleTranscriberOverridesGlobalCloudSelection() async throws {
        let (r, _) = try fixture()
        try await r.database.queue.write { db in
            try db.execute(sql: "INSERT INTO rule_processing_interval(rule_id,start_time,end_time,transcriber,priority) VALUES('phone',100000,100200,'parakeet',0)")
        }
        let cloudCalled = Flag(), selected = Box("")
        let worker = TranscriptionUpgradeQueue(repository:r,now:{ Self.fixtureNow },rulePlan:{ choice in
            selected.value = choice
            return .init(provenance:.parakeet,makeEngines:{ _ in { ParakeetEngine(transcribe:{ _ in "Rule on phone" }) } })
        },plan:{
            .init(provenance:OpenRouterTranscriber.provenance(model:"fixture-cloud"),makeEngines:{ _ in
                cloudCalled.value = true
                return { ParakeetEngine(transcribe:{ _ in "must never run" }) }
            })
        })
        try await worker.catchUp()
        XCTAssertEqual(selected.value,"parakeet"); XCTAssertFalse(cloudCalled.value)
        XCTAssertEqual(try texts(r),["Rule on phone"])
    }

    func testSuccessiveRulesSplitOneSegmentAtTheirTimeBoundary() async throws {
        let (r, _) = try fixture()
        try await r.database.queue.write { db in
            try db.execute(sql: "INSERT INTO rule_processing_interval(rule_id,start_time,end_time,transcriber,priority) VALUES('first',100000,100100,'first',0),('second',100100,100200,'second',0)")
        }
        let selections = Box([String]())
        let worker = TranscriptionUpgradeQueue(repository:r,now:{Self.fixtureNow},rulePlan:{ choice in
            .init(provenance:.parakeet,makeEngines:{ _ in
                selections.value += [choice]
                return { ParakeetEngine(transcribe:{ _ in choice }) }
            })
        },plan:{ .init(provenance:.parakeet,makeEngines:{ _ in { ParakeetEngine(transcribe:{ _ in "default" }) } }) })
        try await worker.catchUp()
        XCTAssertEqual(selections.value,["first","second"])
        XCTAssertEqual(try texts(r),["first","second"])
    }

    func testDefaultHeavyModelThenRuleHeavyModelDoesNotWaitOnItsOwnLease() async throws {
        let (r, _) = try fixture()
        let bytes = try Data(contentsOf:XCTUnwrap(Bundle(for:Self.self).url(forResource:"known-speech",withExtension:"frames")))
        let count: UInt16 = try bytes.integer(at:0), packet = bytes.subdata(in:2..<(2+Int(count)))
        let store = try CaptureStore(directory:r.root)
        for index in 0..<10 { try store.append(.init(arrivalUnixMilliseconds:200000+UInt64(index*20),packetID:UInt16(index),source:.live,opus:packet)) }
        try store.close()
        let url = try XCTUnwrap(store.segmentURLs().first { $0.lastPathComponent.hasPrefix("200000-") })
        try r.register(url:url)
        try r.commit(segment:2,frameCount:10,results:[.init(startUnixMilliseconds:200000,endUnixMilliseconds:200200,text:"Second draft",engine:"apple-speech",isFinal:true)],consumedThrough:200200,finishingFileSize:UInt64(Data(contentsOf:url).count))
        try await r.database.queue.write { db in
            try db.execute(sql:"INSERT INTO rule_processing_interval(rule_id,start_time,end_time,transcriber,priority) VALUES('second',200000,200200,'parakeet',0)")
        }
        let worker = TranscriptionUpgradeQueue(repository:r,now:{Self.fixtureNow},rulePlan:{ _ in
            .init(provenance:.parakeet,needsHeavyLease:true,makeEngines:{ _ in { ParakeetEngine(transcribe:{ _ in "Rule upgraded" }) } })
        },plan:{ .init(provenance:.parakeet,needsHeavyLease:true,makeEngines:{ _ in { ParakeetEngine(transcribe:{ _ in "Default upgraded" }) } }) })
        let pass = Task { try await worker.catchUp() }
        let timeout = Task { try await Task.sleep(for:.seconds(5)); pass.cancel() }
        defer { timeout.cancel() }
        try await pass.value
        XCTAssertEqual(try texts(r),["Default upgraded","Rule upgraded"])
        let held = await HeavyModelLease.shared.isHeld
        XCTAssertFalse(held)
    }

    /// Disk writes: one pass over consecutive segments on the same on-device engine keeps the model
    /// loaded and unloads it once, at the end, instead of reloading it for every segment; the lease is still freed.
    func testOnDevicePassKeepsOneLoadedModelAcrossSegments() async throws {
        let (r, _) = try fixture()
        let bytes = try Data(contentsOf:XCTUnwrap(Bundle(for:Self.self).url(forResource:"known-speech",withExtension:"frames")))
        let count: UInt16 = try bytes.integer(at:0), packet = bytes.subdata(in:2..<(2+Int(count)))
        let store = try CaptureStore(directory:r.root)
        for index in 0..<10 { try store.append(.init(arrivalUnixMilliseconds:200000+UInt64(index*20),packetID:UInt16(index),source:.live,opus:packet)) }
        try store.close()
        let url = try XCTUnwrap(store.segmentURLs().first { $0.lastPathComponent.hasPrefix("200000-") })
        try r.register(url:url)
        try r.commit(segment:2,frameCount:10,results:[.init(startUnixMilliseconds:200000,endUnixMilliseconds:200200,text:"Second draft",engine:"apple-speech",isFinal:true)],consumedThrough:200200,finishingFileSize:UInt64(Data(contentsOf:url).count))
        let unloads = Box(0)
        let worker = TranscriptionUpgradeQueue(repository:r,now:{Self.fixtureNow}) {
            .init(provenance:.parakeet,needsHeavyLease:true,makeEngines:{ _ in { ParakeetEngine(transcribe:{ _ in "Parakeet upgrade" }) } },
                  unload:{ unloads.value += 1 })
        }
        try await worker.catchUp()
        XCTAssertEqual(try texts(r),["Parakeet upgrade","Parakeet upgrade"])
        XCTAssertEqual(unloads.value,1,"unloaded once when the pass ends, not before each segment")
        let held = await HeavyModelLease.shared.isHeld
        XCTAssertFalse(held)
    }

    /// A draft that is refused the lease during a pass (drafts never wait) gets it at the pass's next segment
    /// boundary: the pass unloads, yields, and continues once the draft is done.
    func testDraftRefusedDuringPassGetsLeaseAtNextSegmentBoundary() async throws {
        let (r, _) = try fixture()
        let bytes = try Data(contentsOf:XCTUnwrap(Bundle(for:Self.self).url(forResource:"known-speech",withExtension:"frames")))
        let count: UInt16 = try bytes.integer(at:0), packet = bytes.subdata(in:2..<(2+Int(count)))
        let store = try CaptureStore(directory:r.root)
        for index in 0..<10 { try store.append(.init(arrivalUnixMilliseconds:200000+UInt64(index*20),packetID:UInt16(index),source:.live,opus:packet)) }
        try store.close()
        let url = try XCTUnwrap(store.segmentURLs().first { $0.lastPathComponent.hasPrefix("200000-") })
        try r.register(url:url)
        try r.commit(segment:2,frameCount:10,results:[.init(startUnixMilliseconds:200000,endUnixMilliseconds:200200,text:"Second draft",engine:"apple-speech",isFinal:true)],consumedThrough:200200,finishingFileSize:UInt64(Data(contentsOf:url).count))
        let unloads = Box(0), refused = Box(false), asked = Box(false)
        let worker = TranscriptionUpgradeQueue(repository:r,now:{Self.fixtureNow}) {
            .init(provenance:.parakeet,needsHeavyLease:true,makeEngines:{ _ in { ParakeetEngine(transcribe:{ _ in
                if !asked.value {
                    asked.value = true
                    let draft = await HeavyModelLease.shared.tryAcquire()
                    refused.value = draft == nil
                }
                return "Parakeet upgrade"
            }) } }, unload:{ unloads.value += 1 })
        }
        let pass = Task { try await worker.catchUp() }
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            let waiting = await HeavyModelLease.shared.waitingCount
            if waiting > 0 { break }
            await Task.yield()
        }
        let draft = await HeavyModelLease.shared.tryAcquire()
        XCTAssertTrue(refused.value, "the draft was refused while the pass held the lease")
        XCTAssertNotNil(draft, "the pass yielded the lease to the draft at the segment boundary")
        XCTAssertEqual(try texts(r),["Parakeet upgrade","Second draft"], "the second segment waits for the draft")
        if let draft { await HeavyModelLease.shared.release(draft) }
        try await pass.value
        XCTAssertEqual(try texts(r),["Parakeet upgrade","Parakeet upgrade"])
        XCTAssertEqual(unloads.value,2,"unloaded at the boundary for the draft and when the pass ends")
        let held = await HeavyModelLease.shared.isHeld
        XCTAssertFalse(held)
    }

}
private actor ASR2Samples { var values: [Int] = []; func add(_ n: Int) { values.append(n) } }

extension ASR2Tests {
    func testCloudFailureFallsBackToWholeLocalRunAndRemainsEligibleForCloudUpgrade() async throws {
        let (repository, _) = try fixture()
        let cloud = OpenRouterTranscriber.provenance(model: "fixture-cloud")
        let queue = TranscriptionUpgradeQueue(repository: repository, now: { Self.fixtureNow }) {
            .init(provenance: cloud, makeEngines: { _ in
                { ParakeetEngine(provenance: cloud) { _ in throw ProviderError.transport } }
            }, fallback: {
                .init(provenance: .parakeet, makeEngines: { _ in
                    { ParakeetEngine { _ in "Local fallback" } }
                })
            })
        }
        try await queue.catchUp()
        XCTAssertEqual(try texts(repository), ["Local fallback"])
        XCTAssertEqual(try scalar(repository, "SELECT e.rank FROM transcript_run r JOIN stt_engine e ON e.id=r.engine_id WHERE r.state='current'"), 20)
        XCTAssertEqual(try scalar(repository, "SELECT count(*) FROM transcript_run r JOIN stt_engine e ON e.id=r.engine_id WHERE r.state='failed' AND e.rank=30"), 1)
        XCTAssertEqual(try scalar(repository, "SELECT count(*) FROM transcript_run WHERE state='building'"), 0)
        let pending = try await queue.hasPendingWork()
        XCTAssertTrue(pending, "rank-20 local fallback still needs the selected rank-30 cloud upgrade")
    }
    func testFailedCloudAndLocalFallbackKeepDraftAndCancellationNeverStartsFallback() async throws {
        for cancel in [false, true] {
            let (repository, _) = try fixture()
            let cloud = OpenRouterTranscriber.provenance(model: "fixture-cloud")
            let fallbackCalls = Box(0)
            let queue = TranscriptionUpgradeQueue(repository: repository, now: { Self.fixtureNow }) {
                .init(provenance: cloud, makeEngines: { _ in
                    { ParakeetEngine(provenance: cloud) { _ in
                        if cancel { throw CancellationError() }
                        throw ProviderError.transport
                    } }
                }, fallback: {
                    fallbackCalls.value += 1
                    return .init(provenance: .parakeet, makeEngines: { _ in
                        { ParakeetEngine { _ in throw TranscriptionError.unavailable } }
                    })
                })
            }
            do { try await queue.catchUp(); XCTAssertFalse(cancel) }
            catch is CancellationError { XCTAssertTrue(cancel) }
            XCTAssertEqual(try texts(repository), ["Apple draft"])
            XCTAssertEqual(fallbackCalls.value, cancel ? 0 : 1)
            XCTAssertEqual(try scalar(repository, "SELECT count(*) FROM transcript_run WHERE state='building'"), 0)
        }
    }
}


extension ASR2Tests {
    @MainActor func testRuntimeNeverConstructsLocalQueueWhenCloudIsSelected() async throws {
        for (hasNetwork, hasKey, allowed) in [(false, true, true), (true, false, true), (true, true, false), (true, true, true)] {
            let (repository, _) = try fixture()
            let cloud = OpenRouterTranscriber.provenance(model: "fixture-cloud")
            let cloudCalls = Box(0)
            let queue = TranscriptionUpgradeQueue(repository: repository, now: { Self.fixtureNow }) {
                await MainActor.run {
                    TranscriberRuntime.cloudPlan(cloudAllowed: allowed, hasNetwork: hasNetwork, hasKey: hasKey, local: {
                        .init(provenance: .parakeet, makeEngines: { _ in { ParakeetEngine { _ in "Local" } } })
                    }, cloud: {
                        cloudCalls.value += 1
                        return .init(provenance: cloud, makeEngines: { _ in { ParakeetEngine(provenance: cloud) { _ in "Cloud" } } })
                    })
                }
            }
            try await queue.catchUp()
            let useCloud = allowed
            XCTAssertEqual(try texts(repository), [useCloud ? "Cloud" : "Local"])
            XCTAssertEqual(cloudCalls.value > 0, useCloud)
            XCTAssertEqual(try scalar(repository, "SELECT e.rank FROM transcript_run r JOIN stt_engine e ON e.id=r.engine_id WHERE r.state='current'"), useCloud ? 30 : 20)
        }
    }
}


extension ASR2Tests {
    func testNetworkLostDuringCloudRequestStillAppliesMatchingLocalFallback() async throws {
        let (repository, _) = try fixture()
        let cloud = OpenRouterTranscriber.provenance(model: "fixture-cloud")
        let connected = Box(true)
        let local = TranscriptionUpgradeQueue.Plan(provenance: .parakeet, makeEngines: { _ in
            { ParakeetEngine { _ in "Offline local fallback" } }
        })
        let queue = TranscriptionUpgradeQueue(repository: repository, now: { Self.fixtureNow }) {
            if !connected.value { return local }
            return .init(provenance: cloud, makeEngines: { _ in
                { ParakeetEngine(provenance: cloud) { _ in
                    connected.value = false
                    throw URLError(.networkConnectionLost)
                } }
            }, fallback: { local })
        }
        try await queue.catchUp()
        XCTAssertEqual(try texts(repository), ["Offline local fallback"])
        XCTAssertEqual(try scalar(repository, "SELECT e.rank FROM transcript_run r JOIN stt_engine e ON e.id=r.engine_id WHERE r.state='current'"), 20)
        XCTAssertEqual(try scalar(repository, "SELECT count(*) FROM transcript_run WHERE state='building'"), 0)
    }
}
