import XCTest
import GRDB
@testable import Recap

/// CTX1: Cloud runs in the cloud, finished transcripts stay finished, and progress tells the truth.
final class CTX1Tests: XCTestCase {
    static let cloud = OpenRouterTranscriber.provenance(model: "x-ai/grok-stt-2.0")
    static let now = Date(timeIntervalSince1970: 1_800_000_000)

    /// One capture file per `minutes` entry, ten-minute files as the pendant writes them, `frames` frames each.
    func fixture(files: Int = 1, frames: Int = 10, rotationSeconds: UInt64 = 600) throws -> TranscriptRepository {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctx1-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let repository = try TranscriptRepository(database: RecapDatabase(path: root.appendingPathComponent("recap.sqlite").path), root: root, rewriteAfterCommit: false)
        let bytes = try Data(contentsOf: XCTUnwrap(Bundle(for: Self.self).url(forResource: "known-speech", withExtension: "frames")))
        let count: UInt16 = try bytes.integer(at: 0)
        let packet = bytes.subdata(in: 2..<(2 + Int(count)))
        let store = try CaptureStore(directory: root, rotationSeconds: rotationSeconds)
        var packetID: UInt16 = 0
        for file in 0..<files {
            let start = 100_000 + UInt64(file) * rotationSeconds * 1000
            for index in 0..<frames {
                try store.append(.init(arrivalUnixMilliseconds: start + UInt64(index * 20), packetID: packetID, source: .live, opus: packet))
                packetID &+= 1
            }
        }
        try store.close()
        for url in try store.segmentURLs() { try repository.register(url: url) }
        return repository
    }
    func scalar(_ r: TranscriptRepository, _ sql: String) throws -> Int? {
        try r.database.queue.read { try Int.fetchOne($0, sql: sql) }
    }
    func texts(_ r: TranscriptRepository) throws -> [String] {
        try r.database.queue.read { try String.fetchAll($0, sql: "SELECT text FROM transcript_chunk ORDER BY start_time,id") }
    }
    static func route(_ choice: TranscriberSettings.Choice, hasKey: Bool = true, hasNetwork: Bool = true, parakeet: Bool = false,
                      failed: Bool = false) -> TranscriberRoute {
        .resolve(choice: choice, onDeviceOnly: false, hasNetwork: hasNetwork, hasKey: hasKey, parakeetCached: parakeet,
                 appleFallback: false, cloudFailure: failed ? .providerDown : nil, model: "x-ai/grok-stt-2.0", modelName: "Grok Speech to Text")
    }
    /// A draft router with fake engines that count their calls.
    func draft(_ r: TranscriptRepository, route: @escaping () -> TranscriberRoute, calls: CTX1Calls,
               cloud: @escaping ([Float]) async throws -> String = { _ in "Cloud words" }) -> DraftTranscriber {
        DraftTranscriber(database: r.database, engines: .init(
            route: { _ in route() },
            cloud: { _ in calls.cloud += 1; return ParakeetEngine(provenance: Self.cloud) { try await cloud($0) } },
            parakeet: { calls.parakeet += 1; return nil },
            apple: { calls.apple += 1; return ParakeetEngine(provenance: .apple) { _ in "Apple words" } },
            cloudFailed: { _ in calls.cloudFailures += 1; return true }))
    }
    func coordinator(_ r: TranscriptRepository, draft: DraftTranscriber) -> TranscriptionCoordinator {
        TranscriptionCoordinator(repository: r, maxChunkSeconds: 30, draft: draft) {
            XCTFail("The draft router decides every batch's engine"); return ParakeetEngine(provenance: .apple) { _ in "" }
        }
    }
    func cloudQueue(_ r: TranscriptRepository, calls: CTX1Calls? = nil, plans: CTX1Calls? = nil,
                    body: @escaping ([Float]) async throws -> String = { _ in "Cloud upgrade" }) -> TranscriptionUpgradeQueue {
        TranscriptionUpgradeQueue(repository: r, now: { Self.now }, settle: nil, brief: nil) {
            plans?.plans += 1
            return .init(provenance: Self.cloud, maxChunkSeconds: 30, makeEngines: { _ in
                { ParakeetEngine(provenance: Self.cloud) { calls?.cloud += 1; return try await body($0) } }
            })
        }
    }
    /// The draft writes the first transcript, then the segment is closed and sealed.
    func seal(_ r: TranscriptRepository) throws {
        try r.database.queue.write { try $0.execute(sql: "UPDATE transcription_progress SET sealed=1") }
    }
}

final class CTX1Calls: @unchecked Sendable {
    var cloud = 0, apple = 0, parakeet = 0, cloudFailures = 0, plans = 0, samples: [Int] = []
}

// MARK: 1. Which engine writes the text

extension CTX1Tests {
    func testCloudCooldownLeavesAudioQueuedWithoutCallingProviderAgain() async throws {
        let r = try fixture()
        let calls = CTX1Calls()
        let failing = draft(r, route: { Self.route(.cloud) }, calls: calls, cloud: { _ in throw URLError(.timedOut) })
        try await coordinator(r, draft: failing).catchUp()
        XCTAssertEqual(calls.cloud, 1)
        XCTAssertEqual(calls.apple, 1)
        XCTAssertEqual(try scalar(r, "SELECT draft_failures FROM transcription_progress"), 0)
        XCTAssertEqual(Self.route(.cloud, failed: true).engine, .cloud(model: "x-ai/grok-stt-2.0"))
        XCTAssertEqual(Self.route(.cloud, failed: true).line, "OpenRouter is temporarily unavailable")
    }

    func testCloudOfflineAndMissingKeyDoNotPermanentlyFailDraft() async throws {
        for route in [Self.route(.cloud, hasNetwork: false), Self.route(.cloud, hasKey: false)] {
            let fallbackRepository = try fixture(), fallbackCalls = CTX1Calls()
            try await coordinator(fallbackRepository, draft: draft(fallbackRepository, route: { route }, calls: fallbackCalls,
                cloud: { _ in
                    if route.reason == "Waiting for network" { throw URLError(.notConnectedToInternet) }
                    throw ProviderError.authentication
                })).catchUp()
            XCTAssertEqual(try texts(fallbackRepository), ["Apple words"])
            XCTAssertEqual(try scalar(fallbackRepository, "SELECT draft_failures FROM transcription_progress"), 0)

            let waitingRepository = try fixture(), waitingCalls = CTX1Calls()
            var waitingRoute = route; waitingRoute.allowsPhoneFallback = false
            do { try await coordinator(waitingRepository, draft: draft(waitingRepository, route: { waitingRoute }, calls: waitingCalls,
                cloud: { _ in throw ProviderError.authentication })).catchUp(); XCTFail("blocked Cloud audio remains queued") }
            catch TranscriptionError.unavailable {}
            XCTAssertEqual(try texts(waitingRepository), [])
            XCTAssertEqual(waitingCalls.apple, 0)
            XCTAssertEqual(try scalar(waitingRepository, "SELECT draft_failures FROM transcription_progress"), 0)
            XCTAssertTrue(try waitingRepository.hasPendingAudio())
        }
    }

    func testCloudWithKeyAndNetworkSendsNewAudioOnlyToCloud() async throws {
        let r = try fixture()
        let calls = CTX1Calls()
        try await coordinator(r, draft: draft(r, route: { Self.route(.cloud) }, calls: calls)).catchUp()
        XCTAssertEqual(calls.apple, 0, "No Apple pass of audio the cloud transcribed")
        XCTAssertEqual(calls.parakeet, 0)
        XCTAssertEqual(calls.cloud, 1)
        XCTAssertEqual(try texts(r), ["Cloud words"], "The live transcript is the cloud's, as each batch returns")
        XCTAssertEqual(try scalar(r, "SELECT e.rank FROM transcript_run r JOIN stt_engine e ON e.id=r.engine_id WHERE r.state='current'"), 30)
        XCTAssertEqual(try scalar(r, "SELECT wants_rank FROM transcript_run WHERE state='current'"), 30)
        // Nothing is left for an upgrade: one pass, not a draft and an upgrade.
        let upgradeCalls = CTX1Calls()
        let queue = cloudQueue(r, calls: upgradeCalls)
        try await queue.catchUp()
        XCTAssertEqual(upgradeCalls.cloud, 0)
        let pending = try await queue.hasPendingWork(); XCTAssertFalse(pending)
    }

    func testRoutesSayWhatRunsAndWhy() {
        XCTAssertEqual(Self.route(.cloud).line, "Using Cloud · Grok Speech to Text")
        XCTAssertEqual(Self.route(.cloud).engine, .cloud(model: "x-ai/grok-stt-2.0"))
        let keyless = Self.route(.cloud, hasKey: false, parakeet: true)
        XCTAssertEqual(keyless.engine, .cloud(model: "x-ai/grok-stt-2.0"))
        XCTAssertEqual(keyless.wantedRank, 30)
        XCTAssertEqual(keyless.reason, "Add an OpenRouter key to use Cloud")
        XCTAssertEqual(keyless.line, "Cloud waiting for an OpenRouter key")
        XCTAssertEqual(Self.route(.cloud, hasNetwork: false).reason, "Waiting for network")
        XCTAssertEqual(Self.route(.cloud, hasNetwork: false).engine, .cloud(model: "x-ai/grok-stt-2.0"))
        XCTAssertEqual(Self.route(.cloud, failed: true).reason, "Cloud transcription failed (OpenRouter is temporarily unavailable)")
        XCTAssertEqual(Self.route(.parakeet, parakeet: true).line, "Using this iPhone · Parakeet")
        XCTAssertEqual(Self.route(.parakeet).engine, .apple, "Apple only while Parakeet cannot run")
        XCTAssertEqual(Self.route(.apple).line, "Using this iPhone · Apple")
        let onDeviceOnly = TranscriberRoute.resolve(choice: .cloud, onDeviceOnly: true, hasNetwork: true, hasKey: true, parakeetCached: false,
            appleFallback: false, cloudFailure: nil, model: "m", modelName: "M")
        XCTAssertEqual(onDeviceOnly.line, "On-device only is on")
    }

    /// Offline wording matches Where Recap Does Its Work. Server only holds recordings for the server; Server with
    /// fallback and This iPhone only keep "Using this iPhone for now" (the audio goes to Cloud when it can, LCL2).
    /// Home's notice follows the same rule.
    func testOfflineWordsFollowWhereRecapDoesItsWork() {
        func presence(_ mode: ServerProcessingMode, _ state: ServerProcessingPresence.State) -> ServerProcessingPresence {
            ServerProcessingPresence(choice: mode, mode: mode, available: state != .unavailable, state: state, waiting: 0)
        }
        XCTAssertTrue(TranscriberRoute.serverWaits(presence(.serverOnly, .server)))
        XCTAssertTrue(TranscriberRoute.serverWaits(presence(.serverOnly, .waiting)))
        XCTAssertFalse(TranscriberRoute.serverWaits(presence(.serverOnly, .unavailable)), "a server never ready here: this iPhone works")
        XCTAssertFalse(TranscriberRoute.serverWaits(presence(.serverFallback, .fallingBack)))
        XCTAssertFalse(TranscriberRoute.serverWaits(presence(.serverFallback, .server)))
        XCTAssertFalse(TranscriberRoute.serverWaits(presence(.iphone, .iphone)))

        func line(fallback: Bool, serverWaits: Bool) -> String {
            var route = Self.route(.cloud, hasNetwork: false)
            route.presentCloudBlocker(fallback: fallback, serverWaits: serverWaits)
            return route.line
        }
        XCTAssertEqual(line(fallback: true, serverWaits: true), "No network. Recordings wait safely on this iPhone.")
        XCTAssertEqual(line(fallback: false, serverWaits: true), "No network. Recordings wait safely on this iPhone.")
        XCTAssertEqual(line(fallback: true, serverWaits: false), "No network. Using this iPhone for now")
        XCTAssertEqual(line(fallback: false, serverWaits: false), "No network. Recordings are waiting for Cloud")

        var failed = Self.route(.cloud, failed: true)
        failed.presentCloudBlocker(fallback: true, serverWaits: true)
        XCTAssertEqual(failed.line, "OpenRouter is temporarily unavailable. Recordings wait safely on this iPhone.")
        XCTAssertTrue(failed.reason?.hasPrefix("Cloud transcription failed (") == true, "diagnostics keep the provider detail")
        XCTAssertFalse(failed.line.contains("Using this iPhone"))

        XCTAssertEqual(HomeTranscription.cloudFailureNotice(.noConnection, allowsPhoneFallback: true, serverWaits: true),
                       "No network connection. Recordings wait safely on this iPhone.")
        XCTAssertEqual(HomeTranscription.cloudFailureNotice(.noConnection, allowsPhoneFallback: true, serverWaits: false),
                       "No network connection. Using this iPhone.")
    }

    func testNoKeyFallsBackAndShowsTheReason() async throws {
        let r = try fixture()
        let calls = CTX1Calls()
        let keyless = Self.route(.cloud, hasKey: false)
        let keylessDraft = draft(r, route: { keyless }, calls: calls, cloud: { _ in throw ProviderError.authentication })
        try await coordinator(r, draft: keylessDraft).catchUp()
        XCTAssertEqual(calls.cloud, 1, "The fake Cloud factory reports that credentials are unavailable")
        XCTAssertEqual(calls.apple, 1, "a refused cloud batch is completed on this iPhone")
        XCTAssertEqual(try texts(r), ["Apple words"])
        XCTAssertFalse(try r.hasPendingAudio(), "Successful phone fallback completes the draft")
        XCTAssertEqual(try scalar(r, "SELECT draft_failures FROM transcription_progress"), 0)
    }

    func testCloudFailureCompletesTheDraftCheckpointExactlyOnce() async throws {
        let r = try fixture()
        let calls = CTX1Calls()
        try await coordinator(r, draft: draft(r, route: { Self.route(.cloud) }, calls: calls, cloud: { _ in throw URLError(.timedOut) })).catchUp()
        XCTAssertEqual(calls.cloud, 1)
        XCTAssertEqual(calls.cloudFailures, 1)
        XCTAssertEqual(calls.apple, 1)
        XCTAssertEqual(try texts(r), ["Apple words"])
        XCTAssertFalse(try r.hasPendingAudio(), "Fallback completes without an automatic paid Cloud pass")
        XCTAssertEqual(try scalar(r, "SELECT draft_failures FROM transcription_progress"), 0)
    }

    func testFallbackOffKeepsAudioQueuedAndStartsNoPhoneEngine() async throws {
        let r = try fixture(), calls = CTX1Calls()
        var route = Self.route(.cloud, failed: true)
        route.allowsPhoneFallback = false
        do { try await coordinator(r, draft: draft(r, route: { route }, calls: calls)).catchUp(); XCTFail("audio must wait") }
        catch TranscriptionError.unavailable {}
        XCTAssertEqual(calls.cloud, 0)
        XCTAssertEqual(calls.parakeet, 0)
        XCTAssertEqual(calls.apple, 0)
        XCTAssertTrue(try r.hasPendingAudio())
    }

    func testCloudThenOfflineInOneRecordingKeepsCloudEngineOnTheRun() async throws {
        let r = try fixture(files: 1, frames: 3000, rotationSeconds: 3600)   // 60 s: two 30 s batches
        let calls = CTX1Calls()
        var online = true
        let router = draft(r, route: { online ? Self.route(.cloud) : Self.route(.cloud, hasNetwork: false) }, calls: calls,
                           cloud: { _ in online = false; return "Cloud first half" })
        try await coordinator(r, draft: router).catchUp()
        XCTAssertEqual(try texts(r), ["Cloud first half", "Apple words"])
        XCTAssertEqual(try scalar(r, "SELECT e.rank FROM transcript_run r JOIN stt_engine e ON e.id=r.engine_id WHERE r.state='current'"), 10)
        // LCL2: the offline half was written locally for lack of a network. It still wants Cloud and is sent once
        // Cloud can be reached.
        XCTAssertEqual(try scalar(r, "SELECT wants_rank FROM transcript_run WHERE state='current'"), 30)
        let marker = try await r.database.queue.read { try String.fetchOne($0, sql: "SELECT state FROM cloud_offline_retry WHERE segment_id=1") }
        XCTAssertEqual(marker, "waiting")
        XCTAssertEqual(try scalar(r, "SELECT count(*) FROM transcript_run"), 1, "One draft run, not a refused commit")
    }

    func testPrivateRuleStretchNeverReachesTheCloud() async throws {
        let r = try fixture()
        try await r.database.queue.write { db in
            try db.execute(sql: "INSERT INTO rule_processing_interval(rule_id,start_time,private_level,priority) VALUES('private',0,'noCloudAIOrClaude',0)")
        }
        let calls = CTX1Calls()
        try await coordinator(r, draft: draft(r, route: { Self.route(.cloud) }, calls: calls)).catchUp()
        XCTAssertEqual(calls.cloud, 0)
        XCTAssertEqual(try texts(r), ["Apple words"])
    }

    func testParakeetModeDraftsWithParakeetOnly() async throws {
        let r = try fixture()
        let calls = CTX1Calls()
        let router = DraftTranscriber(database: r.database, engines: .init(
            route: { _ in Self.route(.parakeet, parakeet: true) },
            cloud: { _ in XCTFail("Parakeet mode never sends audio"); throw ProviderError.authentication },
            parakeet: { calls.parakeet += 1; return ParakeetEngine(provenance: .parakeet) { _ in "Parakeet words" } },
            apple: { calls.apple += 1; return ParakeetEngine(provenance: .apple) { _ in "Apple words" } }))
        try await coordinator(r, draft: router).catchUp()
        XCTAssertEqual(calls.apple, 0)
        XCTAssertEqual(try texts(r), ["Parakeet words"])
        try seal(r)
        let queue = TranscriptionUpgradeQueue(repository: r, now: { Self.now }, settle: nil, brief: nil) {
            .init(provenance: .parakeet, makeEngines: { _ in XCTFail("No second Parakeet pass"); throw TranscriptionError.unavailable })
        }
        try await queue.catchUp()
    }
}

// MARK: 2. Switching engines keeps finished work and progress

extension CTX1Tests {
    /// Parakeet finished the audio (upgrade pass of an older build's Apple draft), then Cloud is chosen.
    func parakeetFinished(_ r: TranscriptRepository, legacy: Bool) async throws {
        try r.commit(segment: 1, frameCount: 10, results: [.init(startUnixMilliseconds: 100_000, endUnixMilliseconds: 100_200, text: "Apple draft", engine: "apple-speech", isFinal: true)],
                     consumedThrough: 100_200)
        try seal(r)
        try await TranscriptionUpgradeQueue(repository: r, now: { Self.now }, settle: nil, brief: nil) {
            .init(provenance: .parakeet, makeEngines: { _ in { ParakeetEngine(provenance: .parakeet) { _ in "Parakeet words" } } })
        }.catchUp()
        XCTAssertEqual(try texts(r), ["Parakeet words"])
        if legacy { try await r.database.queue.write { try $0.execute(sql: "UPDATE transcript_run SET wants_rank=NULL") } }
    }

    func testSwitchingToCloudDoesNotRequeueFinishedSegmentsOrDropProgress() async throws {
        for legacy in [false, true] {
            let r = try fixture()
            try await parakeetFinished(r, legacy: legacy)
            let before = try await TranscriptionProgressReader().read(repository: r, work: [:])
            let calls = CTX1Calls()
            let queue = cloudQueue(r, calls: calls)
            let work = try await queue.pendingWork()
            XCTAssertTrue(work.isEmpty, "legacy=\(legacy): a finished pass is not work for the new engine")
            try await queue.catchUp()
            XCTAssertEqual(calls.cloud, 0)
            XCTAssertEqual(try texts(r), ["Parakeet words"])
            let after = try await TranscriptionProgressReader().read(repository: r, work: work)
            XCTAssertEqual(after.first?.progress.fraction, before.first?.progress.fraction)
            XCTAssertEqual(after.first?.progress.fraction, 1)
            XCTAssertEqual(after.first?.pending, false, "Never 50% after a switch")
            // SET1's hold no longer waits for a pass that will never run.
            let held = try await r.database.queue.read { try TranscriptionUpgradeQueue.pending($0, start: 0, end: 200_000, aim: .engine(Self.cloud)) }
            XCTAssertFalse(held)
            // The owner's explicit re-transcribe still works.
            try await queue.enqueueOldConversations(segmentIDs: [1]); try await queue.catchUp()
            XCTAssertEqual(try texts(r), ["Cloud upgrade"])
        }
    }

    func testOlderAppleOnlyDraftGetsExactlyOnePassOfTheChosenEngine() async throws {
        let r = try fixture()
        try r.commit(segment: 1, frameCount: 10, results: [.init(startUnixMilliseconds: 100_000, endUnixMilliseconds: 100_200, text: "Apple draft", engine: "apple-speech", isFinal: true)],
                     consumedThrough: 100_200)
        try seal(r)
        let calls = CTX1Calls()
        let queue = cloudQueue(r, calls: calls)
        try await queue.catchUp(); try await queue.catchUp()
        XCTAssertEqual(calls.cloud, 1)
        XCTAssertEqual(try texts(r), ["Cloud upgrade"])
        let parakeet = TranscriptionUpgradeQueue(repository: r, now: { Self.now }, settle: nil, brief: nil) {
            .init(provenance: .parakeet, makeEngines: { _ in XCTFail("Cloud's pass is finished"); throw TranscriptionError.unavailable })
        }
        try await parakeet.catchUp()
    }

    /// Owner update 2: a switch mid-upgrade and back must resume, not restart from zero.
    func testSwitchMidUpgradeToCloudAndBackResumesParakeetFromItsCheckpoint() async throws {
        let r = try fixture(files: 1, frames: 125, rotationSeconds: 3600)  // 2.5 s in 1 s batches
        try await TranscriptionCoordinator(repository: r, maxChunkSeconds: 1) { ParakeetEngine(provenance: .apple) { _ in "Apple draft" } }.catchUp()
        try seal(r)
        func local(_ calls: CTX1Calls, stopAt: Int?) -> TranscriptionUpgradeQueue {
            TranscriptionUpgradeQueue(repository: r, now: { Self.now }, settle: nil, brief: nil) {
                .init(provenance: .parakeet, maxChunkSeconds: 1, makeEngines: { _ in { ParakeetEngine(provenance: .parakeet) { samples in
                    calls.samples.append(samples.count)
                    if calls.samples.count == stopAt { throw CancellationError() }
                    return "Parakeet speech"
                } } })
            }
        }
        let first = CTX1Calls()
        do { try await local(first, stopAt: 2).catchUp(); XCTFail("expected the switch to stop it") } catch is CancellationError {}
        // Cloud chosen: it starts its own pass and is stopped too (switched back).
        let cloudCalls = CTX1Calls()
        let cloud = TranscriptionUpgradeQueue(repository: r, now: { Self.now }, settle: nil, brief: nil) {
            .init(provenance: Self.cloud, maxChunkSeconds: 1, makeEngines: { _ in { ParakeetEngine(provenance: Self.cloud) { _ in
                cloudCalls.cloud += 1
                if cloudCalls.cloud == 2 { throw CancellationError() }
                return "Cloud speech"
            } } })
        }
        do { try await cloud.catchUp(); XCTFail("expected the switch to stop it") } catch is CancellationError {}
        let saved = try await r.database.queue.read { try Row.fetchAll($0, sql: "SELECT engine,frames FROM transcription_checkpoint ORDER BY engine") }
        XCTAssertEqual(saved.count, 2, "Each engine keeps its own progress")
        // Back to On iPhone: Parakeet resumes after its first second.
        let resumed = CTX1Calls()
        try await local(resumed, stopAt: nil).catchUp()
        XCTAssertEqual(resumed.samples, [16_000, 8_000], "The second already done is not redone")
        XCTAssertEqual(try texts(r), ["Parakeet speech", "Parakeet speech", "Parakeet speech"])
        XCTAssertEqual(try scalar(r, "SELECT count(*) FROM transcription_checkpoint"), 0)
    }
}

// MARK: 3. Progress tells the truth

extension CTX1Tests {
    func testTwoFailureUpgradeIsNotPendingAtHalfAndSaysWhy() async throws {
        let r = try fixture()
        try r.commit(segment: 1, frameCount: 10, results: [.init(startUnixMilliseconds: 100_000, endUnixMilliseconds: 100_200, text: "Apple draft", engine: "apple-speech", isFinal: true)],
                     consumedThrough: 100_200)
        try seal(r)
        var time = Self.now
        let queue = TranscriptionUpgradeQueue(repository: r, now: { time }, settle: nil, brief: nil) {
            .init(provenance: Self.cloud, maxChunkSeconds: 30, makeEngines: { _ in { ParakeetEngine(provenance: Self.cloud) { _ in throw ProviderError.transport } } })
        }
        try await queue.catchUp(); time.addTimeInterval(901); try await queue.catchUp()
        XCTAssertEqual(try scalar(r, "SELECT count(*) FROM transcript_run WHERE state='failed'"), 2)
        let work = try await queue.pendingWork()
        XCTAssertEqual(work[1]?.blocked, "Cloud failed. Using this iPhone. Retrying in about 60 min.")
        let values = try await TranscriptionProgressReader().read(repository: r, work: work)
        let item = try XCTUnwrap(values.first)
        XCTAssertFalse(item.pending, "Not pending at 50% while nothing runs")
        XCTAssertEqual(item.progress.fraction, 1)
        XCTAssertEqual(item.blocked, "Cloud failed. Using this iPhone. Retrying in about 60 min.")
        let card = try XCTUnwrap(r.recapConversations().first)
        XCTAssertNil(values.progress(for: card))
        XCTAssertEqual(values.blockedReason(for: card), "Cloud failed. Using this iPhone. Retrying in about 60 min.")
        let retries = try await queue.hasPendingWork(); XCTAssertTrue(retries, "FIX1's retry still runs after the wait")
    }

    func testQueuedConversationShowsTimeLeftFromTheQueuePace() {
        let values: [SegmentTranscriptionProgress] = [
            .init(segmentID: 1, importID: nil, start: 0, end: 600_000, progress: .init(completed: 300, total: 600, remainingSeconds: 30), pending: true, queueRate: 10),
            .init(segmentID: 2, importID: nil, start: 600_000, end: 1_200_000, progress: .init(completed: 0, total: 600), pending: true, queueRate: 10)]
        let conversation = RecapConversation(id: "b", startMilliseconds: 600_000, endMilliseconds: 1_200_000, lines: [])
        let value = try? XCTUnwrap(values.progress(for: conversation))
        XCTAssertEqual(value?.remainingSeconds, 90, "300 s ahead in the queue plus its own 600 s, at 10 s per second")
        XCTAssertEqual(value?.timeLeft, "About 2 min left")
    }
}

// MARK: 4. The app stays responsive

extension CTX1Tests {
    /// After switching to Cloud, Home refreshes over many finished ten-minute files must resolve the plan
    /// (a main-actor hop and a keychain read) once, not once per segment, without running SET1's settle write for them.
    func testHomeRefreshOverTwoLongConversationsResolvesThePlanOnce() async throws {
        let r = try fixture(files: 37, frames: 10)
        for segment in 1...37 {
            try r.commit(segment: Int64(segment), frameCount: 10, results: [], consumedThrough: nil)
        }
        try seal(r)
        try await r.database.queue.write { db in
            // These segments finished on this iPhone before the switch.
            try db.execute(sql: "INSERT OR IGNORE INTO stt_engine(engine,model,quantization,version,rank) VALUES('parakeet','parakeet-tdt-0.6b-v3','int8','FluidAudio 0.18.3',20)")
            try db.execute(sql: "UPDATE transcript_run SET engine_id=(SELECT id FROM stt_engine WHERE engine='parakeet'),finished_at=1,wants_rank=NULL")
        }
        let plans = CTX1Calls()
        let queue = cloudQueue(r, plans: plans)
        let reader = TranscriptionProgressReader()
        let clock = ContinuousClock()
        var elapsed: [Duration] = []
        for _ in 0..<5 {
            let start = clock.now
            let work = try await queue.pendingWork()
            let values = try await reader.read(repository: r, work: work)
            elapsed.append(clock.now - start)
            XCTAssertTrue(work.isEmpty); XCTAssertEqual(values.count, 37); XCTAssertFalse(values.contains(where: \.pending))
        }
        XCTAssertEqual(plans.plans, 5, "One plan resolution per refresh, not one per segment (was 1 + 37)")
        print("CTX1_TIMING refresh over 37 finished segments: \(elapsed.map { $0.formatted(.units(allowed: [.milliseconds], fractionalPart: .show(length: 1))) })")
    }

    @MainActor func testCommitStormRefreshesHomeOncePerSecondNotPerCommit() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctx1-model-" + UUID().uuidString)
        let storage = try RecapStorage(root: root)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let repository = try TranscriptRepository(storage: storage)
        let model = TranscriptsModel(storage: storage, repository: repository,
                                     coordinator: TranscriptionCoordinator(repository: repository) { ParakeetEngine(provenance: .apple) { _ in "" } },
                                     isActive: { false }, scheduler: CTX1Scheduler())
        TranscriptsModel.commitRefreshDelay = .milliseconds(200)
        defer { TranscriptsModel.commitRefreshDelay = .milliseconds(1000) }
        for _ in 0..<60 { NotificationCenter.default.post(name: TranscriptionCoordinator.didCommitSegment, object: nil) }
        let deadline = Date().addingTimeInterval(5)
        while model.commitRefreshes == 0 && Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(model.commitRefreshes, 1, "60 commits in a burst cost one Home reload")
    }

    /// TX-1: the progress read (every segment's audio file plus the upgrade queue's write) is skipped for commits
    /// while Recap is off screen, and runs again for commits once it is on screen.
    @MainActor func testOffScreenCommitsSkipTheProgressReadAndOnScreenCommitsRunIt() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("tx1-model-" + UUID().uuidString)
        let storage = try RecapStorage(root: root)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let repository = try TranscriptRepository(storage: storage)
        var active = false
        let model = TranscriptsModel(storage: storage, repository: repository,
                                     coordinator: TranscriptionCoordinator(repository: repository) { ParakeetEngine(provenance: .apple) { _ in "" } },
                                     isActive: { active }, scheduler: CTX1Scheduler())
        TranscriptsModel.commitRefreshDelay = .milliseconds(50)
        defer { TranscriptsModel.commitRefreshDelay = .milliseconds(1000) }
        NotificationCenter.default.post(name: TranscriptionCoordinator.didCommitSegment, object: nil)
        var deadline = Date().addingTimeInterval(5)
        while model.commitRefreshes == 0 && Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(model.commitRefreshes, 1)
        XCTAssertEqual(model.progressReads, 0, "off screen a commit must not scan the library for progress")
        active = true
        NotificationCenter.default.post(name: TranscriptionCoordinator.didCommitSegment, object: nil)
        deadline = Date().addingTimeInterval(5)
        while model.progressReads == 0 && Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(model.commitRefreshes, 2)
        XCTAssertEqual(model.progressReads, 1)
    }
}

@MainActor private struct CTX1Scheduler: TranscriptCatchUpScheduling {
    func after(_ seconds: TimeInterval, _ action: @escaping @MainActor () -> Void) -> () -> Void { {} }
}

// MARK: 5. Migration of an earlier build's database

extension CTX1Tests {
    func testMigrationKeepsAnInFlightCheckpointUnderItsEngineAndMarksOldRunsLegacy() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctx1-migration-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("recap.sqlite").path
        let old = try RecapDatabase(path: path, stopAfter: "calb1-calendar-events")
        let identity = String(decoding: try JSONEncoder().encode(["parakeet", "parakeet-tdt-0.6b-v3", "int8", "FluidAudio 0.18.3", "1", "0", "10", "100", "0", "30"]), as: UTF8.self)
        try old.queue.write { db in
            try db.execute(sql: "INSERT INTO segment(id,start_time,audio_path) VALUES(1,100,'a.cap')")
            try db.execute(sql: "INSERT INTO stt_engine(engine,model,quantization,version,rank) VALUES('apple-speech','m','system','v',10)")
            try db.execute(sql: "INSERT INTO transcript_run(segment_id,engine_id,state,started_at) VALUES(1,1,'current',0)")
            try db.execute(sql: "INSERT INTO transcription_checkpoint(segment_id,identity,frames,body) VALUES(1,?,40,?)", arguments: [identity, Data("{}".utf8)])
        }
        let migrated = try RecapDatabase(path: path)
        try migrated.queue.read { db in
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT engine FROM transcription_checkpoint WHERE segment_id=1"), STTProvenance.parakeet.checkpointKey)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT frames FROM transcription_checkpoint"), 40, "In-flight progress survives the update")
            XCTAssertNil(try Int?.fetchOne(db, sql: "SELECT wants_rank FROM transcript_run") ?? nil)
        }
        // Forgetting audio still drops staged words (the triggers were rebuilt).
        try migrated.queue.write { db in
            try db.execute(sql: "INSERT INTO forgotten_range(segment_id,start_time,end_time,chosen_start,chosen_end,local_audio) VALUES(1,1,2,1,2,'none')")
        }
        XCTAssertEqual(try migrated.queue.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM transcription_checkpoint") }, 0)
    }
}
