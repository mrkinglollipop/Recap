import XCTest
import SwiftUI
import GRDB
@testable import Recap

/// UPG1: the all-or-nothing swap retried whenever OpenRouter returned HTTP 200 with `"text":""` for a silent or
/// 60 ms clip that the Apple draft had transcribed. App-encoded M4A speech returns text.
final class UPG1Tests: XCTestCase {
    private static let fixtureNow = Date(timeIntervalSince1970: 1_800_000_000)
    private let cloud = OpenRouterTranscriber.provenance(model: "fixture-cloud")

    /// One sealed pendant segment per entry. Each batch is 10 frames (200 ms) and batches are 5 s
    /// apart, so the upgrade sends one request per batch. `draft` is the Apple line per batch.
    private func fixture(segments: [[String]]) throws -> TranscriptRepository {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let repository = try TranscriptRepository(database: RecapDatabase(path: root.appendingPathComponent("recap.sqlite").path), root: root, rewriteAfterCommit: false)
        let bytes = try Data(contentsOf: XCTUnwrap(Bundle(for: Self.self).url(forResource: "known-speech", withExtension: "frames")))
        let count: UInt16 = try bytes.integer(at: 0)
        let packet = bytes.subdata(in: 2..<(2 + Int(count)))
        let store = try CaptureStore(directory: root)
        var packetID: UInt16 = 0
        for (segment, drafts) in segments.enumerated() {
            for batch in drafts.indices {
                let start = UInt64(100_000 + segment * 200_000 + batch * 5_000)
                for index in 0..<10 {
                    try store.append(.init(arrivalUnixMilliseconds: start + UInt64(index * 20), packetID: packetID, source: .live, opus: packet))
                    packetID &+= 1
                }
            }
        }
        try store.close()
        let urls = try store.segmentURLs().sorted { $0.lastPathComponent < $1.lastPathComponent }
        XCTAssertEqual(urls.count, segments.count)
        for (segment, url) in urls.enumerated() {
            try repository.register(url: url)
            let id = try XCTUnwrap(try repository.database.queue.read { try Int64.fetchOne($0, sql: "SELECT id FROM segment WHERE audio_path LIKE ?", arguments: ["%" + url.lastPathComponent]) })
            let drafts = segments[segment]
            let results = drafts.enumerated().compactMap { batch, text -> TimedTranscript? in
                guard !text.isEmpty else { return nil }
                let start = UInt64(100_000 + segment * 200_000 + batch * 5_000)
                return .init(startUnixMilliseconds: start, endUnixMilliseconds: start + 200, text: text, engine: "apple-speech", isFinal: true)
            }
            let end = Int64(100_000 + segment * 200_000 + (drafts.count - 1) * 5_000 + 200)
            try repository.commit(segment: id, frameCount: drafts.count * 10, results: results, consumedThrough: end,
                                  finishingFileSize: UInt64(Data(contentsOf: url).count))
        }
        return repository
    }
    private func texts(_ r: TranscriptRepository) throws -> [String] {
        try r.database.queue.read { try String.fetchAll($0, sql: "SELECT text FROM transcript_chunk ORDER BY start_time") }
    }
    private func scalar(_ r: TranscriptRepository, _ sql: String) throws -> Int {
        try r.database.queue.read { try Int.fetchOne($0, sql: sql)! }
    }
    private func strings(_ r: TranscriptRepository, _ sql: String) throws -> [String] {
        try r.database.queue.read { try String.fetchAll($0, sql: sql) }
    }
    /// A cloud engine whose replies come from a list, one per request (batch).
    private func scripted(_ replies: [Result<String, Error>], calls: Box<Int> = Box(0)) -> (AudioGate) async throws -> (() -> any STTEngine) {
        let cloud = cloud
        return { _ in
            { ParakeetEngine(provenance: cloud) { _ in
                let reply = replies[min(calls.value, replies.count - 1)]; calls.value += 1
                return try reply.get()
            } }
        }
    }
    private func stubbedTranscriber(_ responses: [(Int, String)]) -> (OpenRouterTranscriber, String) {
        let token = UUID().uuidString
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ProviderStub.self]
        configuration.httpAdditionalHeaders = ["X-Recap-Test": token]
        ProviderStub.installResponses(token: token, responses: responses.map { ($0.0, Data($0.1.utf8)) })
        addTeardownBlock { ProviderStub.remove(token: token) }
        return (OpenRouterTranscriber(configuration: configuration), token)
    }

    // MARK: Cause: an empty cloud answer for audio the draft had words in refused the whole segment.

    func testProviderEmptyTextForNoiseTheDraftHeardNoLongerFailsTheSegment() async throws {
        let r = try fixture(segments: [["Hello", "you"]])
        // The real transcriber and parser, with the reply shapes the live probe returned.
        let (transcriber, token) = stubbedTranscriber([(200, #"{"text":"Hello there","usage":{"seconds":0.2}}"#), (200, #"{"text":"","usage":{"seconds":0.2}}"#)])
        let cloud = cloud
        let queue = TranscriptionUpgradeQueue(repository: r, now: { Self.fixtureNow }) {
            .init(provenance: cloud, maxChunkSeconds: 30, makeEngines: { _ in
                { ParakeetEngine(transcribeDetailed: { audio in
                    try await transcriber.transcribeDetailed(audio, model: "fixture-cloud", key: TestProviderSecrets.value, allowed: { true })
                }, provenance: cloud) }
            })
        }
        try await queue.catchUp()
        XCTAssertEqual(ProviderStub.requests(token: token).count, 2, "one request per batch")
        XCTAssertEqual(try texts(r), ["Hello there"], "the cloud's empty answer for noise replaces the draft's stray word")
        XCTAssertEqual(try scalar(r, "SELECT e.rank FROM transcript_run r JOIN stt_engine e ON e.id=r.engine_id WHERE r.state='current'"), 30)
        XCTAssertEqual(try scalar(r, "SELECT count(*) FROM transcript_run WHERE state='failed'"), 0)
        let pending = try await queue.hasPendingWork()
        XCTAssertFalse(pending)
        let waiting = await queue.waitingReason
        XCTAssertNil(waiting)
    }

    func testSwapStillRefusesDraftLinesTheEngineNeverHeard() throws {
        let r = try fixture(segments: [["Hello", "you"]])
        let snapshot = try r.beginReplacement(segment: 1, provenance: cloud)
        let size = try r.database.queue.read { try UInt64.fetchOne($0, sql: "SELECT consumed_file_size FROM transcription_progress WHERE segment_id=1")! }
        let piece = TimedTranscript(startUnixMilliseconds: 100_000, endUnixMilliseconds: 100_200, text: "Hello there", engine: "fixture-cloud", isFinal: true)
        // Coverage ends before the second batch: its draft line is missing, not judged empty.
        XCTAssertThrowsError(try r.swapReplacement(snapshot, accepted: [piece], rejected: [], frameCount: 20, consumedFileSize: size,
                                                   consumedThrough: 105_200, covered: 100_000..<100_200)) {
            XCTAssertEqual($0 as? TranscriptRepository.ReplacementError, .missingPiece)
        }
        XCTAssertEqual(try texts(r), ["Hello", "you"])
        XCTAssertEqual(try strings(r, "SELECT error FROM transcript_run WHERE state='failed'"), ["missing_piece"])
    }

    func testWholeSegmentEmptyWhileDraftHadManyWordsIsRefusedAndExplained() async throws {
        let words = (1...24).map { "word\($0)" }.joined(separator: " ")
        let r = try fixture(segments: [[words, ""]])
        let queue = TranscriptionUpgradeQueue(repository: r, now: { Self.fixtureNow }) { [self] in
            .init(provenance: cloud, maxChunkSeconds: 30, makeEngines: scripted([.success("")]))
        }
        try await queue.catchUp()
        XCTAssertEqual(try texts(r), [words], "a provider answering empty for everything must not wipe a real transcript")
        XCTAssertEqual(try strings(r, "SELECT error FROM transcript_run WHERE state='failed'"), ["empty_replacement"])
        let progress = try await TranscriptionProgressReader().read(repository: r, targetRank: 30)
        XCTAssertEqual(progress.first?.failures, ["Cloud (fixture-cloud): The new transcript came back empty although the draft had words"])
    }

    // MARK: Persisted key-free reason.

    func testHTTPFailurePersistsStatusAndProviderMessageWithoutKeyAndShowsPerSegment() async throws {
        let r = try fixture(segments: [["Hello"], ["Second"]])
        let (transcriber, _) = stubbedTranscriber([(400, #"{"error":{"code":400,"message":"Audio too short for sk-or-v1-0123456789abcdef0123"}}"#),
                                                   (400, #"{"error":{"code":400,"message":"Audio too short for sk-or-v1-0123456789abcdef0123"}}"#),
                                                   (200, #"{"text":"Second upgraded"}"#)])
        let cloud = cloud
        let queue = TranscriptionUpgradeQueue(repository: r, now: { Self.fixtureNow }) {
            .init(provenance: cloud, maxChunkSeconds: 30, makeEngines: { _ in
                { ParakeetEngine(transcribeDetailed: { audio in
                    try await transcriber.transcribeDetailed(audio, model: "fixture-cloud", key: TestProviderSecrets.value, allowed: { true })
                }, provenance: cloud) }
            })
        }
        try await queue.catchUp()
        XCTAssertEqual(try texts(r), ["Hello", "Second upgraded"], "one failed segment never blocks its siblings")
        let stored = try strings(r, "SELECT error FROM transcript_run WHERE state='failed'")
        XCTAssertEqual(stored, ["engine_error: HTTP 400: Audio too short for [redacted]"])
        XCTAssertFalse(stored.joined().contains(TestProviderSecrets.value))
        XCTAssertFalse(stored.joined().contains("sk-or"))
        let progress = try await TranscriptionProgressReader().read(repository: r, targetRank: 30)
        XCTAssertEqual(progress.first { $0.segmentID == 1 }?.failures, ["Cloud (fixture-cloud): HTTP 400: Audio too short for [redacted]"])
        XCTAssertEqual(progress.first { $0.segmentID == 2 }?.failures, [], "an upgraded segment has nothing to explain")
        XCTAssertEqual(progress.failureReasons(), ["Cloud (fixture-cloud): HTTP 400: Audio too short for [redacted]"])
        let waiting = await queue.waitingReason
        XCTAssertEqual(waiting, "Transcription could not finish. Your draft is saved; retrying in about 15 min.")
    }

    func testFailureDetailNamesErrorTypesWithoutSecrets() {
        XCTAssertEqual(TranscriptionUpgradeFailure.detail(CloudTranscriptionError.http(status: 502, message: "Upstream error")), "HTTP 502: Upstream error")
        XCTAssertEqual(TranscriptionUpgradeFailure.detail(ProviderError.authentication), "HTTP 401: the OpenRouter key was rejected")
        XCTAssertEqual(TranscriptionUpgradeFailure.detail(URLError(.timedOut)), "Network error -1001 (timed out)")
        XCTAssertEqual(TranscriptionUpgradeFailure.detail(TranscriptionError.unavailable), "The transcription model was unavailable")
        XCTAssertEqual(CloudTranscriptionError.message(in: Data(#"{"error":{"message":"Bad","metadata":{"raw":"Bearer abc.def"}}}"#.utf8)), "Bad — [redacted]")
        XCTAssertEqual(TranscriptionUpgradeFailure.describe(code: "missing_piece"), "The new transcript left out lines the draft had")
    }

    // MARK: Fallback.

    func testParakeetFallbackRunsAndCompletesWhenCloudFails() async throws {
        let r = try fixture(segments: [["Hello", "you"]])
        let fallbackCalls = Box(0)
        let queue = TranscriptionUpgradeQueue(repository: r, now: { Self.fixtureNow }) { [self] in
            .init(provenance: cloud, maxChunkSeconds: 30, makeEngines: scripted([.failure(CloudTranscriptionError.http(status: 500, message: "Internal error"))]), fallback: {
                fallbackCalls.value += 1
                let calls = Box(0)
                // Parakeet also hears nothing in the noisy second batch: it used to fail the same check.
                return .init(provenance: .parakeet, maxChunkSeconds: 30, makeEngines: { _ in
                    { ParakeetEngine { _ in calls.value += 1; return calls.value == 1 ? "Hello local" : "" } }
                })
            })
        }
        try await queue.catchUp()
        XCTAssertEqual(fallbackCalls.value, 1)
        XCTAssertEqual(try texts(r), ["Hello local"])
        XCTAssertEqual(try scalar(r, "SELECT e.rank FROM transcript_run r JOIN stt_engine e ON e.id=r.engine_id WHERE r.state='current'"), 20)
        XCTAssertEqual(try strings(r, "SELECT error FROM transcript_run WHERE state='failed'"), ["engine_error: HTTP 500: Internal error"])
        let progress = try await TranscriptionProgressReader().read(repository: r, targetRank: 30)
        XCTAssertEqual(progress.first?.failures, ["Cloud (fixture-cloud): HTTP 500: Internal error"], "the local result still waits for the cloud upgrade")
    }

    func testFallbackModelThatDeclinesToStartDoesNotStopOtherSegments() async throws {
        let r = try fixture(segments: [["Hello"], ["Second"]])
        let cloudCalls = Box(0)
        let queue = TranscriptionUpgradeQueue(repository: r, now: { Self.fixtureNow }) { [self] in
            .init(provenance: cloud, maxChunkSeconds: 30,
                  makeEngines: scripted([.failure(CloudTranscriptionError.http(status: 500, message: nil)), .success("Second upgraded")], calls: cloudCalls),
                  fallback: {
                // A paused Parakeet download throws CancellationError from its model preparation.
                .init(provenance: .parakeet, maxChunkSeconds: 30, makeEngines: { _ in throw CancellationError() })
            })
        }
        try await queue.catchUp()
        XCTAssertEqual(try texts(r), ["Hello", "Second upgraded"])
        XCTAssertEqual(try scalar(r, "SELECT count(*) FROM transcript_run WHERE state='building'"), 0)
    }

    func testFallbackThatCannotRunSaysWhy() async throws {
        let r = try fixture(segments: [["Hello"]])
        let queue = TranscriptionUpgradeQueue(repository: r, now: { Self.fixtureNow }) { [self] in
            .init(provenance: cloud, maxChunkSeconds: 30, makeEngines: scripted([.failure(CloudTranscriptionError.http(status: 503, message: "Busy"))]), fallback: {
                .init(provenance: .parakeet, isReady: { false }, unavailableReason: "Parakeet needs Wi-Fi to download. Connect to Wi-Fi to continue.",
                      makeEngines: { _ in XCTFail("not ready"); throw TranscriptionError.unavailable })
            })
        }
        try await queue.catchUp()
        XCTAssertEqual(try texts(r), ["Hello"])
        let waiting = await queue.waitingReason
        XCTAssertEqual(waiting, "Transcription could not finish. Parakeet needs Wi-Fi to download. Connect to Wi-Fi to continue. Your draft is saved; retrying in about 15 min.")
    }

    // MARK: Boundary overlaps.

    func testBoundaryOverlapsAreTrimmedOrFoldedInsteadOfRefused() {
        func piece(_ start: UInt64, _ end: UInt64, _ text: String) -> TimedTranscript {
            .init(startUnixMilliseconds: start, endUnixMilliseconds: end, text: text, engine: "e", isFinal: true)
        }
        let result = TranscriptionUpgradeQueue.nonOverlapping([piece(1_000, 1_520, "b"), piece(0, 1_020, "a"), piece(1_100, 1_200, "c")])
        XCTAssertEqual(result.map(\.text), ["a", "b c"], "b is trimmed to start where a ends; c ends inside b and folds into it")
        XCTAssertEqual(result.map(\.startUnixMilliseconds), [0, 1_020])
        XCTAssertEqual(result.map(\.endUnixMilliseconds), [1_020, 1_520])
        XCTAssertFalse(zip(result, result.dropFirst()).contains { $0.endUnixMilliseconds > $1.startUnixMilliseconds })
    }
}

/// The waiting line explains itself: activating it (tap / VoiceOver double-tap) shows the stored reasons.
@MainActor final class UPG1RenderTests: XCTestCase {
    func testWaitingLineShowsStoredReasonsWhenActivated() async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("UPG1-shots")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let reason = "Cloud (x-ai/grok-stt-2.0): The new transcript left out lines the draft had"
        let view = TranscriptionProgressView(progress: .init(completed: 49, total: 100), isPaused: true,
                                             audioTime: "Audio from Today, 9:21 AM",
                                             waitingReason: "Transcription will retry in about 8 min. Your draft is saved.",
                                             failureDetails: [reason]).padding(24).preferredColorScheme(.dark)
        try await LiveAccessibility.host(view, size: CGSize(width: 466, height: 678)) { host in
            try await Task.sleep(for: .milliseconds(400))
            let before = try XCTUnwrap(LiveAccessibility.elements(in: host).first { $0.label == "Transcription waiting" })
            XCTAssertFalse(before.object.accessibilityValue?.contains(reason) == true, "reasons stay folded until asked for")
            XCTAssertEqual(before.object.accessibilityHint, "Double-tap to show why it is waiting.")
            try snapshot(host, root.appendingPathComponent("waiting-folded.png"))
            XCTAssertTrue(before.object.accessibilityActivate())
            try await Task.sleep(for: .milliseconds(400))
            let after = try XCTUnwrap(LiveAccessibility.elements(in: host).first { $0.label == "Transcription waiting" })
            XCTAssertTrue(after.object.accessibilityValue?.contains(reason) == true, "activating the waiting line shows the stored reason")
            try snapshot(host, root.appendingPathComponent("waiting-expanded.png"))
        }
    }
    private func snapshot(_ view: UIView, _ url: URL) throws {
        let image = UIGraphicsImageRenderer(size: view.bounds.size).image { _ in _ = view.drawHierarchy(in: view.bounds, afterScreenUpdates: true) }
        try XCTUnwrap(image.pngData()).write(to: url)
    }
}

extension UPG1Tests {
    /// Automatic work is never paused: retry after 15 min, 1 h, then every 6 h.
    func testCOST1RetryScheduleKeepsRetryingEverySixHoursAndOwnerTapRetriesNow() async throws {
        let r = try fixture(segments: [["Draft words"]]), calls = Box(0), time = Box(Self.fixtureNow)
        func queue() -> TranscriptionUpgradeQueue {
            TranscriptionUpgradeQueue(repository: r, now: { time.value }, settle: nil, brief: nil) {
                .init(provenance: self.cloud, makeEngines: self.scripted([.failure(ProviderError.transport)], calls: calls))
            }
        }
        try await queue().catchUp(); XCTAssertEqual(calls.value, 1)
        for (delay, expected) in [(900.0,2), (3600.0,3), (21600.0,4), (21600.0,5), (21600.0,6), (21600.0,7)] {
            time.value.addTimeInterval(delay - 1)
            try await queue().catchUp(); XCTAssertEqual(calls.value, expected - 1, "no retry before the backoff")
            time.value.addTimeInterval(1)
            try await queue().catchUp(); XCTAssertEqual(calls.value, expected, "never paused")
        }
        let waiting = try await queue().pendingWork()
        XCTAssertNotEqual(waiting[1]?.blocked, TranscriptionRetry.stoppedMessage)
        XCTAssertEqual(waiting[1]?.routeBlocked, false)
        try await queue().enqueueOldConversations(segmentIDs: [1])
        try await queue().catchUp(); XCTAssertEqual(calls.value, 8, "an owner tap retries at once")
    }

    func testCOST1AppOpenOrNetworkReturnRetriesAtOnceThenBackoffResumes() async throws {
        TranscriptionRetry.resetWake(); addTeardownBlock { TranscriptionRetry.resetWake() }
        let r = try fixture(segments: [["Draft words"]]), calls = Box(0), time = Box(Self.fixtureNow)
        func queue() -> TranscriptionUpgradeQueue {
            TranscriptionUpgradeQueue(repository: r, now: { time.value }, settle: nil, brief: nil) {
                .init(provenance: self.cloud, makeEngines: self.scripted([.failure(ProviderError.transport)], calls: calls))
            }
        }
        try await queue().catchUp(); XCTAssertEqual(calls.value, 1)
        time.value.addTimeInterval(60)
        try await queue().catchUp(); XCTAssertEqual(calls.value, 1)
        TranscriptionRetry.wake(at: Int64(time.value.timeIntervalSince1970 * 1000))
        try await queue().catchUp(); XCTAssertEqual(calls.value, 2, "app open / network return retries right away")
        time.value.addTimeInterval(60)
        for _ in 0..<5 { try await queue().catchUp() }
        XCTAssertEqual(calls.value, 2, "one immediate retry per wake; the backoff then resumes")
    }

    /// LGC1 M2/T1: a refused result drops its checkpoint and re-buys the whole segment. The same
    /// audio refused three times stops buying it until the owner taps Retry.
    func testCOST1RefusedResultStopsAfterThreeWholeSegmentPurchases() async throws {
        let draft = (1...24).map { "word\($0)" }.joined(separator: " ")
        let r = try fixture(segments: [[draft]]), calls = Box(0), time = Box(Self.fixtureNow)
        func queue() -> TranscriptionUpgradeQueue {
            TranscriptionUpgradeQueue(repository: r, now: { time.value }, settle: nil, brief: nil) {
                .init(provenance: self.cloud, makeEngines: self.scripted([.success("")], calls: calls))
            }
        }
        try await queue().catchUp(); XCTAssertEqual(calls.value, 1)
        XCTAssertEqual(try strings(r, "SELECT error FROM transcript_run WHERE state='failed'"), ["empty_replacement"])
        for _ in 0..<20 { time.value.addTimeInterval(21_600); try await queue().catchUp() }
        XCTAssertEqual(calls.value, 3, "identical refused audio is bought at most three times")
        let work = try await queue().pendingWork()
        XCTAssertEqual(work[1]?.blocked, TranscriptionRetry.stoppedMessage)
        XCTAssertEqual(try texts(r), [draft], "the draft stays")
        try await queue().enqueueOldConversations(segmentIDs: [1])
        try await queue().catchUp(); XCTAssertEqual(calls.value, 4, "owner Retry buys it again")
    }

    /// A failing segment must not block the rest of the recap. The hold releases after two failures while the
    /// segment keeps retrying.
    func testCOST1FailingSegmentReleasesRecapHoldAfterTwoFailuresAndKeepsRetrying() async throws {
        let r = try fixture(segments: [["Draft words"]]), calls = Box(0), time = Box(Self.fixtureNow)
        func queue() -> TranscriptionUpgradeQueue {
            TranscriptionUpgradeQueue(repository: r, now: { time.value }, settle: nil, brief: nil) {
                .init(provenance: self.cloud, makeEngines: self.scripted([.failure(ProviderError.transport)], calls: calls))
            }
        }
        let aim = UpgradeAim.engine(cloud)
        func held() throws -> Bool { try r.database.queue.read { try TranscriptionUpgradeQueue.pending($0, start: 100_000, end: 100_200, aim: aim) } }
        XCTAssertTrue(try held())
        try await queue().catchUp(); XCTAssertEqual(calls.value, 1)
        XCTAssertTrue(try held(), "one failure still waits for the upgrade")
        time.value.addTimeInterval(900)
        try await queue().catchUp(); XCTAssertEqual(calls.value, 2)
        XCTAssertFalse(try held(), "two failures release the recap")
        time.value.addTimeInterval(3600)
        try await queue().catchUp(); XCTAssertEqual(calls.value, 3, "the segment still retries")
    }

    func testCOST1NetworkRetryNeverResendsSuccessfulCloudBatchesEvenAfterRelaunch() async throws {
        let r = try fixture(segments: [["Draft first", "Draft second"]]), calls = Box(0)
        let first = TranscriptionUpgradeQueue(repository: r, now: { Self.fixtureNow }, settle: nil, brief: nil) {
            .init(provenance: self.cloud, makeEngines: self.scripted([.success("Cloud first"), .failure(ProviderError.transport)], calls: calls))
        }
        try await first.catchUp(); XCTAssertEqual(calls.value, 2)
        XCTAssertEqual(try scalar(r, "SELECT frames FROM transcription_checkpoint"), 10)
        let reopened = try TranscriptRepository(database: RecapDatabase(path: r.root.appendingPathComponent("recap.sqlite").path), root: r.root, rewriteAfterCommit: false)
        let remaining = Box(0)
        let retry = TranscriptionUpgradeQueue(repository: reopened, now: { Self.fixtureNow.addingTimeInterval(901) }, settle: nil, brief: nil) {
            .init(provenance: self.cloud, makeEngines: self.scripted([.success("Cloud second")], calls: remaining))
        }
        try await retry.catchUp()
        XCTAssertEqual(remaining.value, 1, "Only the failed second audio batch may be sent")
        XCTAssertEqual(try texts(reopened), ["Cloud first", "Cloud second"])
    }

    func testCOST1SwapDatabaseFailureKeepsCloudCheckpointAndRetrySendsNoAudio() async throws {
        let r = try fixture(segments: [["Draft words"]]), calls = Box(0), time = Box(Self.fixtureNow)
        try await r.database.queue.write { try $0.execute(sql: "CREATE TRIGGER cost1_swap_failure BEFORE UPDATE OF state ON transcript_run WHEN NEW.state='current' AND OLD.state='building' BEGIN SELECT RAISE(ABORT,'cost1 swap fault'); END") }
        func queue() -> TranscriptionUpgradeQueue {
            TranscriptionUpgradeQueue(repository: r, now: { time.value }, settle: nil, brief: nil) {
                .init(provenance: self.cloud, makeEngines: self.scripted([.success("Paid cloud words")], calls: calls))
            }
        }
        try await queue().catchUp()
        XCTAssertEqual(calls.value, 1)
        XCTAssertEqual(try scalar(r, "SELECT frames FROM transcription_checkpoint"), 10)
        try await r.database.queue.write { try $0.execute(sql: "DROP TRIGGER cost1_swap_failure") }
        time.value.addTimeInterval(901)
        try await queue().catchUp()
        XCTAssertEqual(calls.value, 1, "A database swap fault must not buy the audio again")
        XCTAssertEqual(try texts(r), ["Paid cloud words"])
    }

    func testCOST1CheckpointDatabaseFailureRetriesOnBackoffWithoutStopping() async throws {
        let r = try fixture(segments: [["Draft words"]]), calls = Box(0), time = Box(Self.fixtureNow)
        try await r.database.queue.write { try $0.execute(sql: "CREATE TRIGGER cost1_checkpoint_failure BEFORE INSERT ON transcription_checkpoint BEGIN SELECT RAISE(ABORT,'cost1 checkpoint fault'); END") }
        func queue() -> TranscriptionUpgradeQueue {
            TranscriptionUpgradeQueue(repository: r, now: { time.value }, settle: nil, brief: nil) {
                .init(provenance: self.cloud, makeEngines: self.scripted([.success("Paid cloud words")], calls: calls))
            }
        }
        try await queue().catchUp(); XCTAssertEqual(calls.value, 1)
        try await queue().catchUp(); XCTAssertEqual(calls.value, 1, "no immediate re-purchase")
        try await r.database.queue.write { try $0.execute(sql: "DROP TRIGGER cost1_checkpoint_failure") }
        time.value.addTimeInterval(900)
        try await queue().catchUp(); XCTAssertEqual(calls.value, 2, "the uncheckpointed span is retried on the backoff, never paused")
        XCTAssertEqual(try texts(r), ["Paid cloud words"])
        try await queue().catchUp(); XCTAssertEqual(calls.value, 2)
    }

    func testCOST1OwnerRetryKeepsPaidCheckpointInsteadOfStartingOver() async throws {
        let r = try fixture(segments: [["First", "Second"]]), calls = Box(0)
        let first = TranscriptionUpgradeQueue(repository: r, now: { Self.fixtureNow }, settle: nil, brief: nil) {
            .init(provenance: self.cloud, makeEngines: self.scripted([.success("Paid first"), .failure(ProviderError.transport)], calls: calls))
        }
        try await first.catchUp()
        try await first.enqueueOldConversations(segmentIDs: [1])
        XCTAssertEqual(try scalar(r, "SELECT frames FROM transcription_checkpoint"), 10)
        let left = Box(0)
        let retry = TranscriptionUpgradeQueue(repository: r, now: { Self.fixtureNow }, settle: nil, brief: nil) {
            .init(provenance: self.cloud, makeEngines: self.scripted([.success("Paid second")], calls: left))
        }
        try await retry.catchUp()
        XCTAssertEqual(left.value, 1)
        XCTAssertEqual(try texts(r), ["Paid first", "Paid second"])
    }
}

extension UPG1Tests {
    /// Imported recordings never carry draft spans. Retry must find the stopped part in
    /// transcription progress and reset only that part, leaving a finished part alone.
    func testImportedRetryTargetsOnlyStoppedSegmentAndLeavesFinishedPartAlone() async throws {
        let r = try fixture(segments: [["Stopped draft"], ["Finished part"]])
        let cloud = cloud
        let importID: Int64 = 1
        try await r.database.queue.write { db in
            try db.execute(sql: "INSERT INTO outside_import(id,uid,kind,door,recorded_at,time_source,time_known,state,created_at) VALUES(?,'rty-import','audio','picker',100000,'owner',1,'ready',0)", arguments: [importID])
            try db.execute(sql: "UPDATE segment SET import_id=?", arguments: [importID])
            try TranscriptionRetry.write(db, segment: 1, engine: cloud.checkpointKey,
                state: .init(attempts: 3, lastAt: Int64(Self.fixtureNow.timeIntervalSince1970 * 1000), failures: 3, refusals: 3))
        }
        let setupCalls = Box(0)
        let setup = TranscriptionUpgradeQueue(repository: r, now: { Self.fixtureNow }, settle: nil, brief: nil) {
            .init(provenance: cloud, maxChunkSeconds: 30, makeEngines: self.scripted([.success("Cloud finished part")], calls: setupCalls))
        }
        try await setup.catchUp()
        XCTAssertEqual(setupCalls.value, 1, "Only the finished part upgrades while the other is stopped")
        let work = try await setup.pendingWork()
        XCTAssertEqual(work[1]?.blocked, TranscriptionRetry.stoppedMessage)
        XCTAssertNil(work[2])
        let values = try await TranscriptionProgressReader().read(repository: r, work: work)
        let card = RecapConversation(id: "import-1", startMilliseconds: 100_000, endMilliseconds: 500_000, lines: [], importID: importID)
        XCTAssertTrue(card.draftSpans.isEmpty, "Imports never carry draft spans")
        XCTAssertEqual(values.blockedReason(for: card), TranscriptionRetry.stoppedMessage)
        let ids = TranscriptionRetry.stoppedSegmentIDs(for: card, progress: values)
        XCTAssertEqual(ids, [1], "Only the stopped part of the import is retried")
        let retryCalls = Box(0)
        let retry = TranscriptionUpgradeQueue(repository: r, now: { Self.fixtureNow }, settle: nil, brief: nil) {
            .init(provenance: cloud, maxChunkSeconds: 30, makeEngines: self.scripted([.success("Cloud stopped draft")], calls: retryCalls))
        }
        try await retry.enqueueOldConversations(segmentIDs: ids)
        XCTAssertEqual(try scalar(r, "SELECT count(*) FROM transcription_upgrade_request"), 1)
        XCTAssertEqual(try scalar(r, "SELECT count(*) FROM transcription_upgrade_request WHERE segment_id=1"), 1)
        try await retry.catchUp()
        XCTAssertEqual(retryCalls.value, 1, "The finished part is not bought again")
        XCTAssertEqual(try texts(r), ["Cloud stopped draft", "Cloud finished part"])
    }
}
