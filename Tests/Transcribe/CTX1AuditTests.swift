import XCTest
import GRDB
@testable import Recap

final class CTX1AuditTests: XCTestCase {
    /// LCL1 (#376): if a live Cloud call fails and "If Cloud fails, use this iPhone" is on (the default), the phone
    /// finishes the batch with the selected engine or Apple if that engine cannot run. With the switch off, the audio
    /// stays queued for Cloud and no local engine starts.
    func testCloudFailureUsesThePhoneOnlyWhenFallbackIsOn() async throws {
        for fallback in [true, false] {
            let fixtures = CTX1Tests()
            let repository = try fixtures.fixture()
            defer { try? FileManager.default.removeItem(at: repository.root) }
            let calls = CTX1Calls()
            var route = CTX1Tests.route(.cloud, parakeet: true)
            route.allowsPhoneFallback = fallback
            let chosen = route
            let draft = DraftTranscriber(database: repository.database, engines: .init(
                route: { _ in chosen },
                cloud: { _ in ParakeetEngine(provenance: CTX1Tests.cloud) { _ in
                    calls.cloud += 1; throw ProviderError.transport
                } },
                parakeet: { ParakeetEngine(provenance: .parakeet) { _ in
                    calls.parakeet += 1; throw TranscriptionError.unavailable
                } },
                apple: { ParakeetEngine(provenance: .apple) { _ in
                    calls.apple += 1; return "Apple rescued the live transcript"
                } }))
            if fallback {
                try await fixtures.coordinator(repository, draft: draft).catchUp()
                XCTAssertEqual(calls.cloud, 1)
                XCTAssertEqual(calls.parakeet, 1, "the selected phone engine is tried first")
                XCTAssertEqual(calls.apple, 1, "then Apple, when it cannot run")
                XCTAssertEqual(try fixtures.texts(repository), ["Apple rescued the live transcript"])
                XCTAssertFalse(try repository.hasPendingAudio(), "the batch is finished on the phone, once")
            } else {
                do {
                    try await fixtures.coordinator(repository, draft: draft).catchUp()
                    XCTFail("with fallback off, failed Cloud live text stays queued")
                } catch TranscriptionError.unavailable {}
                XCTAssertEqual(calls.cloud, 1)
                XCTAssertEqual(calls.parakeet, 0)
                XCTAssertEqual(calls.apple, 0)
                XCTAssertEqual(try fixtures.texts(repository), [])
                XCTAssertTrue(try repository.hasPendingAudio())
            }
        }
    }

    func testCancellationBetweenSegmentsReleasesDraftResourcesBeforeReturning() async throws {
        let fixtures = CTX1Tests()
        let repository = try fixtures.fixture(files: 2)
        defer { try? FileManager.default.removeItem(at: repository.root) }
        let resources = AuditDraftResources()
        let draft = DraftTranscriber(database: repository.database, engines: .init(
            route: { _ in CTX1Tests.route(.parakeet, parakeet: true) },
            cloud: { _ in throw ProviderError.authentication },
            parakeet: {
                await resources.acquire()
                return ParakeetEngine(provenance: .parakeet) { _ in
                    return "First segment saved"
                }
            },
            apple: { ParakeetEngine(provenance: .apple) { _ in "Apple" } },
            release: { await resources.release() }))
        let coordinator = fixtures.coordinator(repository, draft: draft)
        // A background expiration arrives just after the first durable batch.
        let observer = NotificationCenter.default.addObserver(forName: TranscriptionCoordinator.didCommitSegment, object: nil, queue: nil) { _ in
            withUnsafeCurrentTask { $0?.cancel() }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        let pass = Task { try await coordinator.catchUp() }
        do { try await pass.value; XCTFail("The expired pass must stop") }
        catch is CancellationError { }
        let held = await resources.held
        XCTAssertFalse(held, "An expired draft must not block diarization or the upgrade queue")
        XCTAssertEqual(try fixtures.scalar(repository, "SELECT frame_count FROM transcription_progress WHERE segment_id=1"), 10)
    }

    func testFinishedFileWithTwoChosenEnginesIsNotRequeuedAfterSwitchingBack() async throws {
        let fixtures = CTX1Tests()
        let repository = try fixtures.fixture(frames: 3000, rotationSeconds: 3600)
        defer { try? FileManager.default.removeItem(at: repository.root) }
        let calls = CTX1Calls()
        var choice = TranscriberSettings.Choice.cloud
        let draft = DraftTranscriber(database: repository.database, engines: .init(
            route: { _ in CTX1Tests.route(choice) },
            cloud: { _ in ParakeetEngine(provenance: CTX1Tests.cloud) { _ in
                choice = .apple; return "Chosen Cloud first half"
            } },
            parakeet: { nil },
            apple: { ParakeetEngine(provenance: .apple) { _ in "Chosen Apple second half" } }))
        try await fixtures.coordinator(repository, draft: draft).catchUp()
        XCTAssertEqual(try fixtures.texts(repository), ["Chosen Cloud first half", "Chosen Apple second half"])
        // Both portions used the owner's selected engine; neither is a fallback.
        let queue = fixtures.cloudQueue(repository, calls: calls)
        let work = try await queue.pendingWork()
        XCTAssertTrue(work.isEmpty, "Switching back to Cloud must not redo the completed mixed-engine file")
        try await queue.catchUp()
        XCTAssertEqual(calls.cloud, 0)
        XCTAssertEqual(try fixtures.texts(repository), ["Chosen Cloud first half", "Chosen Apple second half"])
    }

    func testRuleBoundaryCancellationDoesNotDuplicatePacketLossAudioOnResume() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctx1-loss-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let repository = try TranscriptRepository(database: RecapDatabase(path: root.appendingPathComponent("db.sqlite").path), root: root, rewriteAfterCommit: false)
        defer { try? repository.database.queue.close(); try? FileManager.default.removeItem(at: root) }
        let bytes = try Data(contentsOf: XCTUnwrap(Bundle(for: Self.self).url(forResource: "known-speech", withExtension: "frames")))
        let count: UInt16 = try bytes.integer(at: 0)
        let packet = bytes.subdata(in: 2..<(2 + Int(count)))
        let store = try CaptureStore(directory: root)
        // Two missing packets become concealed frames at 100020 and 100040.
        try store.append(.init(arrivalUnixMilliseconds: 100000, packetID: 0, source: .live, opus: packet))
        try store.append(.init(arrivalUnixMilliseconds: 100060, packetID: 3, source: .live, opus: packet))
        try store.close()
        try repository.register(url: XCTUnwrap(store.segmentURLs().first))
        try await repository.database.queue.write { db in
            try db.execute(sql: "INSERT INTO rule_processing_interval(rule_id,start_time,end_time,transcriber,priority) VALUES('cloud-middle',100020,100040,'cloud',0)")
        }
        let fixtures = CTX1Tests(), calls = CTX1Calls()
        let draft = DraftTranscriber(database: repository.database, engines: .init(
            route: { choice in CTX1Tests.route(choice ?? .apple) },
            cloud: { _ in ParakeetEngine(provenance: CTX1Tests.cloud) { _ in "Cloud" } },
            parakeet: { nil },
            apple: { ParakeetEngine(provenance: .apple) { _ in
                calls.apple += 1
                if calls.apple == 2 { throw CancellationError() }
                return "Apple"
            } }))
        do { try await fixtures.coordinator(repository, draft: draft).catchUp(); XCTFail("Expected expiration") }
        catch is CancellationError { }
        try await fixtures.coordinator(repository, draft: draft).catchUp()
        XCTAssertEqual(try fixtures.texts(repository), ["Apple", "Cloud", "Apple"], "Replaying a packet-loss group must not duplicate its already staged words")
        XCTAssertEqual(try fixtures.scalar(repository, "SELECT frame_count FROM transcription_progress"), 2)
    }

    func testRuleCloudOverrideDoesNotUploadAudioOutsideItsInterval() async throws {
        let fixtures = CTX1Tests()
        let repository = try fixtures.fixture(frames: 150)
        defer { try? FileManager.default.removeItem(at: repository.root) }
        try await repository.database.queue.write { db in
            try db.execute(sql: "INSERT INTO rule_processing_interval(rule_id,start_time,end_time,transcriber,priority) VALUES('cloud-only-middle-second',101000,102000,'cloud',0)")
        }
        let calls = CTX1Calls()
        let draft = DraftTranscriber(database: repository.database, engines: .init(
            route: { choice in CTX1Tests.route(choice ?? .apple) },
            cloud: { _ in ParakeetEngine(provenance: CTX1Tests.cloud) { samples in
                calls.samples.append(samples.count); return "Cloud middle second"
            } },
            parakeet: { nil },
            apple: { ParakeetEngine(provenance: .apple) { samples in
                calls.apple += 1; return "Apple outside interval"
            } }))
        try await fixtures.coordinator(repository, draft: draft).catchUp()
        XCTAssertEqual(calls.samples, [16_000], "Only the one second selected for Cloud may leave this iPhone")
        XCTAssertEqual(calls.apple, 2)
        XCTAssertEqual(try fixtures.texts(repository), ["Apple outside interval", "Cloud middle second", "Apple outside interval"])
    }
}

private actor AuditDraftResources {
    private(set) var held = false
    func acquire() { held = true }
    func release() { held = false }
}

extension CTX1AuditTests {
    func testCOST1UpgradeRuleBoundaryWithinPacketLossGroupNeverResendsCloudPrefix() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cost1-loss-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let r = try TranscriptRepository(database: RecapDatabase(path: root.appendingPathComponent("db.sqlite").path), root: root, rewriteAfterCommit: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let bytes = try Data(contentsOf: XCTUnwrap(Bundle(for: Self.self).url(forResource: "known-speech", withExtension: "frames")))
        let size: UInt16 = try bytes.integer(at: 0)
        let packet = bytes.subdata(in: 2..<(2 + Int(size)))
        let store = try CaptureStore(directory: root)
        try store.append(.init(arrivalUnixMilliseconds: 100_000, packetID: 0, source: .live, opus: packet))
        try store.append(.init(arrivalUnixMilliseconds: 100_060, packetID: 3, source: .live, opus: packet))
        try store.close(); try r.register(url: XCTUnwrap(store.segmentURLs().first))
        try await TranscriptionCoordinator(repository: r) { ParakeetEngine(provenance: .apple) { _ in "Apple draft" } }.catchUp()
        try await r.database.queue.write { try $0.execute(sql: "INSERT INTO rule_processing_interval(rule_id,start_time,end_time,transcriber,priority) VALUES('cloud-prefix',100000,100040,'cloud',0)") }
        let cloudCalls = Box(0), localSamples = Box<[Int]>([]), fail = Box(true), time = Box(CTX1Tests.now)
        func local() -> TranscriptionUpgradeQueue.Plan {
            .init(provenance: .parakeet, makeEngines: { _ in { ParakeetEngine(provenance: .parakeet) { samples in
                localSamples.value.append(samples.count)
                if fail.value { throw ProviderError.transport }
                return "Local rest"
            } } })
        }
        func queue() -> TranscriptionUpgradeQueue {
            TranscriptionUpgradeQueue(repository: r, now: { time.value }, rulePlan: { choice in
                if choice == "cloud" {
                    return .init(provenance: CTX1Tests.cloud, makeEngines: { _ in { ParakeetEngine(provenance: CTX1Tests.cloud) { _ in
                        cloudCalls.value += 1; return "Paid cloud prefix"
                    } } })
                }
                return local()
            }, settle: nil, brief: nil, plan: { local() })
        }
        try await queue().catchUp()
        XCTAssertEqual(cloudCalls.value, 1)
        fail.value = false; time.value.addTimeInterval(901); localSamples.value = []
        try await queue().catchUp()
        XCTAssertEqual(cloudCalls.value, 1, "The concealed cloud frame shares cursor 1 but was already paid for")
        XCTAssertEqual(localSamples.value, [640], "Only the remaining concealed and physical frames run")
        let text = try await r.database.queue.read { try String.fetchAll($0, sql: "SELECT text FROM transcript_chunk ORDER BY start_time") }
        XCTAssertEqual(text, ["Paid cloud prefix", "Local rest"])
    }
}

extension CTX1AuditTests {
    /// SPEND1 (#800 item 1): with "If Cloud fails, use this iPhone" off, a rule split later in the same batch failing
    /// must not throw away the earlier split's paid Cloud answer. The retry sends only the audio not yet transcribed.
    func testLaterRuleSplitFailingNeverBuysTheEarlierCloudSplitAgain() async throws {
        let fixtures = CTX1Tests()
        let repository = try fixtures.fixture(frames: 150)
        defer { try? FileManager.default.removeItem(at: repository.root) }
        try await repository.database.queue.write { db in
            try db.execute(sql: "INSERT INTO rule_processing_interval(rule_id,start_time,end_time,transcriber,priority) VALUES('cloud-middle-second',101000,102000,'cloud',0)")
        }
        var route = CTX1Tests.route(.cloud, parakeet: true)
        route.allowsPhoneFallback = false
        let chosen = route, calls = CTX1Calls(), down = Box(true)
        let draft = DraftTranscriber(database: repository.database, engines: .init(
            route: { _ in chosen },
            cloud: { _ in ParakeetEngine(provenance: CTX1Tests.cloud) { samples in
                calls.cloud += 1; calls.samples.append(samples.count)
                if calls.cloud == 2, down.value { calls.cloudFailures += 1; throw ProviderError.transport }
                return "Cloud second \(calls.cloud)"
            } },
            parakeet: { ParakeetEngine(provenance: .parakeet) { _ in calls.parakeet += 1; return "Parakeet" } },
            apple: { ParakeetEngine(provenance: .apple) { _ in calls.apple += 1; return "Apple" } }))
        do {
            try await fixtures.coordinator(repository, draft: draft).catchUp()
            XCTFail("with fallback off, the failed split stays queued for Cloud")
        } catch TranscriptionError.unavailable {}
        XCTAssertEqual(calls.samples, [16_000, 16_000], "the first second was paid for, the second refused")
        XCTAssertEqual(try fixtures.texts(repository), ["Cloud second 1"], "the paid first second is kept")
        down.value = false; calls.samples = []
        try await fixtures.coordinator(repository, draft: draft).catchUp()
        XCTAssertEqual(calls.samples, [16_000, 16_000], "only the two seconds not yet transcribed are sent again")
        XCTAssertEqual(try fixtures.texts(repository), ["Cloud second 1", "Cloud second 3", "Cloud second 4"])
        XCTAssertEqual(calls.parakeet + calls.apple, 0)
        XCTAssertFalse(try repository.hasPendingAudio())
    }
}
