import XCTest
import GRDB
@testable import Recap

final class FIX1Tests: XCTestCase {
    private func fixture(gap: Bool = false) throws -> (RecapStorage, TranscriptRepository, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("fix1-" + UUID().uuidString)
        let storage = try RecapStorage(root: root)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let repository = try TranscriptRepository(storage: storage)
        let data = try Data(contentsOf: XCTUnwrap(Bundle(for: Self.self).url(forResource: "known-speech", withExtension: "frames")))
        let length: UInt16 = try data.integer(at: 0)
        let packet = data.subdata(in: 2..<(2 + Int(length)))
        let store = try CaptureStore(directory: storage.audioDirectory)
        for index in 0..<50 {
            let time = 100_000 + index * 20 + (gap && index >= 10 ? 1_600 : 0)
            try store.append(.init(arrivalUnixMilliseconds: UInt64(time), packetID: UInt16(index), source: .ring, opus: packet))
        }
        try store.close()
        let url = try XCTUnwrap(store.segmentURLs().first)
        try repository.register(url: url)
        return (storage, repository, url)
    }
    private func draft(_ r: TranscriptRepository) async throws {
        try await TranscriptionCoordinator(repository: r) { ParakeetEngine(provenance: .apple) { _ in "Draft words" } }.catchUp()
    }
    func testUpgradeRetriesAfterTwoFailuresAndBackoffInsteadOfRemainingAtHalfForever() async throws {
        let (_, r, _) = try fixture(); try await draft(r)
        var time = Date(timeIntervalSince1970: 2_000), attempts = 0
        let queue = TranscriptionUpgradeQueue(repository: r, now: { time }) {
            .init(provenance: .parakeet, makeEngines: { _ in
                attempts += 1
                if attempts < 3 { throw TranscriptionError.invalidAudio }
                return { ParakeetEngine(provenance: .parakeet) { _ in "Recovered words" } }
            })
        }
        try await queue.catchUp()
        time.addTimeInterval(901); try await queue.catchUp()
        XCTAssertEqual(attempts, 2)
        let pending = try await queue.hasPendingWork()
        XCTAssertTrue(pending, "Two failures must not erase pending work while progress still counts it")
        time.addTimeInterval(3599); try await queue.catchUp()
        XCTAssertEqual(attempts, 2, "The second retry must not run before its one-hour backoff")
        time.addTimeInterval(1); try await queue.catchUp()
        XCTAssertEqual(attempts, 3, "The foreground retry must recover after the bounded backoff without a manual re-transcribe")
        let values = try await TranscriptionProgressReader().read(repository: r, targetRank: 20)
        XCTAssertEqual(values.first?.progress.fraction, 1)
    }
    func testEmptyPendingAndNoSpeechNeverBecomeHomeCardsButStillCountAsAudio() async throws {
        let (_, r, _) = try fixture()
        XCTAssertTrue(try r.recapConversations().isEmpty, "Pending audio is progress, not a New conversation card")
        let pending = try await TranscriptionProgressReader().read(repository: r)
        XCTAssertTrue(try XCTUnwrap(pending.first).pending)
        XCTAssertEqual(pending.first?.progress.total, 1)
        try await TranscriptionCoordinator(repository: r) { ParakeetEngine(provenance: .apple) { _ in "" } }.catchUp()
        XCTAssertTrue(try r.recapConversations().isEmpty, "No speech must never leave a phantom card")
    }
    func testEmptyStoredConversationDoesNotAppearOnHome() async throws {
        let (_, r, _) = try fixture()
        try await r.database.queue.write { db in
            try db.execute(sql: "INSERT INTO conversation(start_time,end_time,day,state) VALUES(100000,100000,'1970-01-01','closed')")
        }
        XCTAssertTrue(try r.recapConversations().isEmpty)
    }
    @MainActor func testResummarizedSourceSeeksRealFileByWallTimeAcrossAudioGap() async throws {
        let (_, r, url) = try fixture(gap: true)
        try await draft(r)
        let line = try XCTUnwrap(r.chunks(day: Date(timeIntervalSince1970: 100), query: "").first)
        // Stored result of an Improve: a new Opus/prompt-v7 run and its source replace the old summary.
        try await r.database.queue.write { db in
            try db.execute(sql: "INSERT INTO conversation(id,start_time,end_time,day,state) VALUES(41,100000,102600,'1970-01-01','closed')")
            try db.execute(sql: "INSERT INTO run(id,kind,target,input_rev,provider,model,prompt_version,schema_version,origin,finished_at) VALUES(1,'extract','41',1,'openrouter','anthropic/claude-opus-4.7',6,3,'cloud',1000),(2,'extract','41',1,'openrouter','anthropic/claude-opus-4.7',7,3,'cloud',2000)")
            try db.execute(sql: "INSERT INTO summary(scope,scope_key,run_id,input_rev,body) VALUES('conversation','41',1,1,'{\"gist\":\"Old summary\"}')")
            try db.execute(sql: "UPDATE summary SET run_id=2,body='{\"gist\":\"Improved summary\"}' WHERE scope_key='41'")
            try db.execute(sql: "INSERT INTO item(id,uid,conversation_id,run_id,kind,text,direction,confidence) VALUES(1,'improved-follow-up',41,2,'promise','Send the follow-up','i_owe','high')")
            try db.execute(sql: "INSERT INTO item_source(item_id,segment_id,start_time,end_time,quote) VALUES(1,?,101800,102000,'Draft words')", arguments: [line.segmentID])
        }
        let card = try XCTUnwrap(r.recapConversations().first)
        let store = ProcessingStore(database: r.database)
        let detail = try await r.database.queue.read { db in
            try store.recapDetail(db, conversationID: 41, importID: nil, startTime: 100_000, endTime: 102_600)
        }
        let source = try XCTUnwrap(detail.items.first?.sources.first)
        XCTAssertEqual(source.startTime, 101_800, "Saved source clocks remain absolute after Improve")
        let moment = try XCTUnwrap(RecapSummaryContent(detail: detail, conversation: card).sections.flatMap(\.points).first?.moment)
        XCTAssertEqual(moment.offset, 1.8, accuracy: 0.001)
        let audio = TranscriptPlayback(gate: PlaybackGate()); audio.repository = r; audio.isActive = { true }
        var leased: URL?
        audio.onLocalLease = { leased = $0.url }
        let player = RecapPlayer(conversation: card, playback: audio)
        defer { player.pause() }
        player.play(from: moment.offset)
        let deadline = Date().addingTimeInterval(5)
        while audio.soundStarts == 0 && player.error == nil && Date() < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertNil(player.error)
        XCTAssertEqual(leased, url)
        XCTAssertEqual(audio.soundStarts, 1, "A wall-clock gap must not be dropped as if it were PCM")
        XCTAssertTrue(audio.isPlaying)
        XCTAssertEqual(audio.lastStartedAtMilliseconds, source.startTime)
        XCTAssertEqual(player.elapsed, moment.offset, accuracy: 0.15)
    }
}

@MainActor private final class FIX1Scheduler: TranscriptCatchUpScheduling {
    var fire: (() -> Void)?
    func after(_ seconds: TimeInterval, _ action: @escaping @MainActor () -> Void) -> () -> Void {
        fire = action
        return { self.fire = nil }
    }
}
extension FIX1Tests {
    @MainActor func testContinuedExpiryWhileForegroundImmediatelyRestartsPendingAudio() async throws {
        let (storage, repository, _) = try fixture()
        let scheduler = FIX1Scheduler()
        var launch: ContinuedTranscription.Launch?, expiry: (@Sendable () -> Void)?
        var submissions = 0, completions: [Bool] = []
        let assertion = ContinuedTranscription(register: { _, body in launch = body; return true }, submit: { _ in
            submissions += 1
            launch?(.init(progress: Progress(totalUnitCount: 1), expiration: { expiry = $0 }, subtitle: { _ in }, complete: { completions.append($0) }))
        }, cancel: { _ in }, minimumBacklog: 0)
        var attempts = 0, active = true
        let coordinator = TranscriptionCoordinator(repository: repository) {
            ParakeetEngine(provenance: .apple) { _ in
                attempts += 1
                if attempts == 1 { try await Task.sleep(for: .seconds(60)) }
                return "Resumed foreground words"
            }
        }
        let model = TranscriptsModel(storage: storage, repository: repository, coordinator: coordinator,
                                     isActive: { active }, scheduler: scheduler, continued: assertion)
        defer { active = false; model.enteredBackground() }
        model.catchUp()
        let startDeadline = Date().addingTimeInterval(5)
        while attempts == 0 && Date() < startDeadline { await Task.yield() }
        XCTAssertEqual(attempts, 1)
        expiry?()
        let deadline = Date().addingTimeInterval(5)
        while (model.busy || attempts < 2) && Date() < deadline { await Task.yield() }
        XCTAssertEqual(attempts, 2, "Foreground expiry must hand work straight back without a timer tick "
            + "(busy=\(model.busy) status=\(model.status) timedOut=\(Date() >= deadline))")
        XCTAssertEqual(submissions, 1, "Expiry retry must not create another Live Activity")
        XCTAssertEqual(completions, [true])
        XCTAssertFalse(try repository.hasPendingAudio())
    }
}

extension FIX1Tests {
    @MainActor func testMissingAndArchivedAudioStopTheControlWithSpecificReason() async throws {
        for archived in [false, true] {
            let (_, r, url) = try fixture(); try await draft(r)
            let card = try XCTUnwrap(r.recapConversations().first)
            if archived {
                try await r.database.queue.write { try $0.execute(sql: "UPDATE segment SET audio_path=NULL,local_state='archived'") }
            } else { try FileManager.default.removeItem(at: url) }
            let audio = TranscriptPlayback(gate: PlaybackGate()); audio.repository = r; audio.isActive = { true }
            let player = RecapPlayer(conversation: card, playback: audio)
            defer { player.pause() }
            player.play(from: 0)
            let deadline = Date().addingTimeInterval(5)
            while player.error == nil && Date() < deadline { await Task.yield() }
            XCTAssertEqual(player.error, archived ? PlaybackAudioError.archived.localizedDescription : PlaybackAudioError.missing.localizedDescription)
            XCTAssertFalse(player.isPlaying)
            XCTAssertFalse(audio.isPlaying)
            XCTAssertEqual(audio.soundStarts, 0)
        }
    }
    @MainActor func testForegroundEngineUnavailableShowsReasonAndKeepsRetryScheduled() async throws {
        let (storage, r, _) = try fixture(), scheduler = FIX1Scheduler()
        var active = true, available = false
        var completions: [Bool] = []
        let assertion = ContinuedTranscription(register: { _, launch in
            launch(.init(progress: Progress(totalUnitCount: 0), expiration: { _ in }, subtitle: { _ in }, complete: { completions.append($0) }))
            return true
        }, submit: { _ in }, cancel: { _ in }, minimumBacklog: 0)
        let model = TranscriptsModel(storage: storage, repository: r,
            coordinator: TranscriptionCoordinator(repository: r) {
                guard available else { throw TranscriptionError.unavailable }
                return ParakeetEngine(provenance: .apple) { _ in "Recovered" }
            }, isActive: { active }, scheduler: scheduler, continued: assertion)
        defer { active = false; model.enteredBackground() }
        model.catchUp()
        let deadline = Date().addingTimeInterval(5)
        while model.busy && Date() < deadline { await Task.yield() }
        // Xcode Cloud diagnostics: whether the pass was still running when the wait ended.
        XCTAssertFalse(model.busy, "pass still running after 5 s: status=\(model.status)")
        XCTAssertTrue(try r.hasPendingAudio())
        // #376 reworded the unavailable-engine reason ("…is not ready on this iPhone…").
        XCTAssertTrue(model.transcriptionWaitReason?.contains("not ready") == true)
        XCTAssertTrue(model.transcriptionWaitReason?.contains("Retrying") == true)
        XCTAssertNotNil(scheduler.fire)
        XCTAssertEqual(completions, [true], "A pending retry must quietly hand off the Live Activity")
        available = true; scheduler.fire?()
        let retryDeadline = Date().addingTimeInterval(5)
        while model.busy && Date() < retryDeadline { await Task.yield() }
        XCTAssertFalse(try r.hasPendingAudio())
        XCTAssertNil(model.transcriptionWaitReason)
    }
    func testUpgradeBackoffAndMissingModelHaveExplicitReasonsWithoutDiscardingDraft() async throws {
        let (_, r, _) = try fixture(); try await draft(r)
        var calls = 0
        let queue = TranscriptionUpgradeQueue(repository: r, now: { Date(timeIntervalSince1970: 2_000) }) {
            .init(provenance: .parakeet, makeEngines: { _ in calls += 1; throw TranscriptionError.invalidAudio })
        }
        try await queue.catchUp(); try await queue.catchUp()
        XCTAssertEqual(calls, 1, "The retry must respect its backoff instead of spinning")
        let reason = await queue.waitingReason
        XCTAssertTrue(reason?.contains("15 min") == true)
        let unavailable = TranscriptionUpgradeQueue(repository: r) {
            .init(provenance: .parakeet, isReady: { false }, unavailableReason: "Connect to Wi-Fi to download Parakeet.", makeEngines: { _ in XCTFail("not ready"); throw TranscriptionError.unavailable })
        }
        try await unavailable.catchUp()
        let unavailableReason = await unavailable.waitingReason
        XCTAssertEqual(unavailableReason, "Connect to Wi-Fi to download Parakeet.")
        XCTAssertEqual(try r.recapConversations().first?.lines.first?.text, "Draft words")
    }
    func testHeavyLeaseWaitCancelsAndCanRetryWithoutLosingPendingWork() async throws {
        let (_, r, _) = try fixture(); try await draft(r)
        let held = try await HeavyModelLease.shared.acquire()
        let queue = TranscriptionUpgradeQueue(repository: r) {
            .init(provenance: .parakeet, needsHeavyLease: true, makeEngines: { _ in { ParakeetEngine(provenance: .parakeet) { _ in "After lease" } } })
        }
        let task = Task { try await queue.catchUp() }
        let deadline = Date().addingTimeInterval(5)
        while await HeavyModelLease.shared.waitingCount == 0 && Date() < deadline { await Task.yield() }
        let waiting = await HeavyModelLease.shared.waitingCount
        XCTAssertEqual(waiting, 1)
        task.cancel()
        let result = await task.result
        await HeavyModelLease.shared.release(held)
        if case .success = result { XCTFail("Expected cancellation while waiting") }
        let pending = try await queue.hasPendingWork(); XCTAssertTrue(pending)
        try await queue.catchUp()
        let after = try await queue.hasPendingWork(); XCTAssertFalse(after)
    }
}

extension FIX1Tests {
    @MainActor func testBackgroundPassHandsBackToForegroundWithoutStartingACompetingPass() async throws {
        let (storage, r, _) = try fixture(), scheduler = FIX1Scheduler()
        var active = false, release: CheckedContinuation<Void, Never>?
        let model = TranscriptsModel(storage: storage, repository: r,
            coordinator: TranscriptionCoordinator(repository: r) {
                ParakeetEngine(provenance: .apple) { _ in
                    await withCheckedContinuation { release = $0 }
                    return "Background checkpoint"
                }
            }, isActive: { active }, scheduler: scheduler,
            passWorkPriority: .userInitiated, idleTimer: { _ in })
        defer { active = false; model.enteredBackground() }
        let background = Task { await model.runBackgroundCatchUp() }
        let deadline = Date().addingTimeInterval(5)
        while release == nil && Date() < deadline { await Task.yield() }
        XCTAssertNotNil(release)
        active = true; model.catchUp()
        XCTAssertTrue(model.transcriptionIsRunning)
        XCTAssertFalse(model.busy, "Foreground joins the background owner instead of starting a second pass")
        release?.resume()
        let remaining = await background.value
        XCTAssertFalse(remaining)
        let handoffDeadline = Date().addingTimeInterval(5)
        while model.busy && Date() < handoffDeadline { await Task.yield() }
        XCTAssertNotNil(scheduler.fire, "Foreground polling must own the next pass after background completion "
            + "(busy=\(model.busy) running=\(model.transcriptionIsRunning) timedOut=\(Date() >= handoffDeadline))")
        XCTAssertFalse(try r.hasPendingAudio())
    }
}

extension FIX1Tests {
    @MainActor func testUnknownImportTimeStaysUnknownInOverallProgress() async throws {
        let (storage, r, _) = try fixture()
        try await r.database.queue.write { db in
            try db.execute(sql: "INSERT INTO outside_import(id,uid,kind,door,recorded_at,time_source,time_known,state,created_at) VALUES(1,'unknown-import','audio','picker',100000,'now',0,'ready',100000)")
            try db.execute(sql: "UPDATE segment SET import_id=1")
        }
        let values = try await TranscriptionProgressReader().read(repository: r)
        XCTAssertFalse(try XCTUnwrap(values.first).timeKnown)
        let model = TranscriptsModel(storage: storage, repository: r, coordinator: TranscriptionCoordinator(repository: r) {
            ParakeetEngine(provenance: .apple) { _ in "Not run" }
        }, isActive: { false }, scheduler: FIX1Scheduler())
        await model.refreshTranscriptionProgress()
        XCTAssertEqual(model.transcriptionAudioTime, "Recording time unknown")
        XCTAssertNotNil(model.overallTranscription)
        XCTAssertTrue(try r.recapConversations().isEmpty)
    }
}

extension FIX1Tests {
    @MainActor func testEmptyImportHomeReloadKeepsScreenAwakeUntilItsDraftSeals() async throws {
        let (storage, r, _) = try fixture()
        try await r.database.queue.write { db in
            try db.execute(sql: "INSERT INTO outside_import(id,uid,kind,door,recorded_at,time_source,time_known,state,created_at) VALUES(1,'pending-import','audio','picker',100000,'owner',1,'ready',100000)")
            try db.execute(sql: "UPDATE segment SET import_id=1")
        }
        var active = true
        var screenAwake = false // this model's own writes; the hosted app's model owns the real global
        let coordinator = TranscriptionCoordinator(repository: r) {
            ParakeetEngine(provenance: .apple) { _ in "Imported speech" }
        }
        let model = TranscriptsModel(storage: storage, repository: r, coordinator: coordinator,
                                     isActive: { active }, scheduler: FIX1Scheduler(),
                                     passWorkPriority: .userInitiated, idleTimer: { screenAwake = $0 })
        defer { active = false; model.enteredBackground() }
        await model.refreshTranscriptionProgress()
        XCTAssertTrue(screenAwake, "progress read=\(model.overallTranscription != nil), reads=\(model.progressReads)")
        model.reloadRecaps()
        let deadline = Date().addingTimeInterval(5)
        while model.updatedAt == nil && Date() < deadline { await Task.yield() }
        XCTAssertNotNil(model.updatedAt)
        XCTAssertTrue(model.conversations.isEmpty)
        XCTAssertTrue(screenAwake, "Home's empty-card filter must not clear the pending import's screen-awake state")
        try await coordinator.catchUp()
        let quality = try await TranscriptionProgressReader().read(repository: r, targetRank: 20)
        XCTAssertTrue(try XCTUnwrap(quality.first).sealed)
        XCTAssertTrue(try XCTUnwrap(quality.first).pending, "A quality pass may remain after the draft seals")
        await model.refreshTranscriptionProgress()
        XCTAssertFalse(screenAwake, "A sealed draft must release the screen even if a quality upgrade could follow")
    }
}
