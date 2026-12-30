import XCTest
import GRDB
@testable import Recap

/// LCL2: audio transcribed on the phone because Cloud is unavailable keeps that transcript until Cloud runs once
/// and replaces it. Real capture files, repository, draft router and upgrade queue; fake engines and clock.
final class LCL2Tests: XCTestCase {
    static let cloud = OpenRouterTranscriber.provenance(model: "x-ai/grok-stt-2.0")
    /// The fixture's audio starts at 100 s (wall clock), so "now" is just after it.
    var clock = Date(timeIntervalSince1970: 200)

    override func setUp() { super.setUp(); TranscriptionRetry.resetWake() }
    override func tearDown() { TranscriptionRetry.resetWake(); super.tearDown() }

    final class Calls: @unchecked Sendable { var draftCloud = 0, upgradeCloud = 0, apple = 0, parakeet = 0 }

    struct Fixture { let repository: TranscriptRepository; let root: URL; let path: String }

    func fixture(frames: Int = 10, rotationSeconds: UInt64 = 600) throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("lcl2-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("recap.sqlite").path
        let repository = try TranscriptRepository(database: RecapDatabase(path: path), root: root, rewriteAfterCommit: false)
        let bytes = try Data(contentsOf: XCTUnwrap(Bundle(for: Self.self).url(forResource: "known-speech", withExtension: "frames")))
        let count: UInt16 = try bytes.integer(at: 0)
        let packet = bytes.subdata(in: 2..<(2 + Int(count)))
        let store = try CaptureStore(directory: root, rotationSeconds: rotationSeconds)
        for index in 0..<frames {
            try store.append(.init(arrivalUnixMilliseconds: 100_000 + UInt64(index * 20), packetID: UInt16(index % 65_536), source: .live, opus: packet))
        }
        try store.close()
        for url in try store.segmentURLs() { try repository.register(url: url) }
        return Fixture(repository: repository, root: root, path: path)
    }
    /// A relaunch: the same files, a new database connection and repository.
    func relaunch(_ f: Fixture) throws -> Fixture {
        try f.repository.database.queue.close()
        let repository = try TranscriptRepository(database: RecapDatabase(path: f.path), root: f.root, rewriteAfterCommit: false)
        return Fixture(repository: repository, root: f.root, path: f.path)
    }
    static func route(_ choice: TranscriberSettings.Choice, hasNetwork: Bool = true, failed: Bool = false) -> TranscriberRoute {
        .resolve(choice: choice, onDeviceOnly: false, hasNetwork: hasNetwork, hasKey: true, parakeetCached: choice == .parakeet,
                 appleFallback: false, cloudFailure: failed ? .providerDown : nil, model: "x-ai/grok-stt-2.0", modelName: "Grok Speech to Text")
    }
    /// `parakeet`: whether a Parakeet model can run; without one the phone stand-in is Apple.
    func draft(_ r: TranscriptRepository, calls: Calls, parakeet: Bool = false, route: @escaping () -> TranscriberRoute,
               cloud: @escaping () throws -> String = { "Cloud words" }) async throws {
        let router = DraftTranscriber(database: r.database, engines: .init(
            route: { _ in route() },
            cloud: { _ in calls.draftCloud += 1; return ParakeetEngine(provenance: Self.cloud) { _ in try cloud() } },
            parakeet: {
                calls.parakeet += 1
                guard parakeet else { return nil }
                return ParakeetEngine(provenance: .parakeet, transcribe: { _ in "Parakeet words" })
            },
            apple: { calls.apple += 1; return ParakeetEngine(provenance: .apple) { _ in "Apple words" } },
            cloudFailed: { _ in true }))
        let coordinator = TranscriptionCoordinator(repository: r, maxChunkSeconds: 30, draft: router) {
            XCTFail("The draft router decides every batch's engine"); return ParakeetEngine(provenance: .apple) { _ in "" }
        }
        try await coordinator.catchUp()
        try await r.database.queue.write { try $0.execute(sql: "UPDATE transcription_progress SET sealed=1") }
    }
    func queue(_ r: TranscriptRepository, calls: Calls, reachable: @escaping () -> Bool = { true },
               body: @escaping () async throws -> String = { "Cloud upgrade" }) -> TranscriptionUpgradeQueue {
        TranscriptionUpgradeQueue(repository: r, now: { [weak self] in self?.clock ?? Date(timeIntervalSince1970: 200) }, settle: nil, brief: nil) {
            .init(provenance: Self.cloud, maxChunkSeconds: 30, makeEngines: { _ in
                { ParakeetEngine(provenance: Self.cloud) { _ in calls.upgradeCloud += 1; return try await body() } }
            }, reachable: { reachable() })
        }
    }
    func texts(_ r: TranscriptRepository) throws -> [String] {
        try r.database.queue.read { try String.fetchAll($0, sql: "SELECT text FROM transcript_chunk ORDER BY start_time,id") }
    }
    func scalar(_ r: TranscriptRepository, _ sql: String) throws -> Int? {
        try r.database.queue.read { try Int.fetchOne($0, sql: sql) }
    }
    func retry(_ r: TranscriptRepository) throws -> String? {
        try r.database.queue.read { try String.fetchOne($0, sql: "SELECT state FROM cloud_offline_retry WHERE segment_id=1") }
    }
    func wants(_ r: TranscriptRepository) throws -> Int? { try scalar(r, "SELECT wants_rank FROM transcript_run WHERE state='current'") }
    func rank(_ r: TranscriptRepository) throws -> Int? {
        try scalar(r, "SELECT e.rank FROM transcript_run r JOIN stt_engine e ON e.id=r.engine_id WHERE r.state='current'")
    }
    func attempts(_ r: TranscriptRepository) throws -> Int? { try scalar(r, "SELECT attempts FROM cloud_offline_retry WHERE segment_id=1") }
    func logs(_ r: TranscriptRepository) throws -> [String] {
        try r.database.queue.read { try String.fetchAll($0, sql: "SELECT detail FROM connection_event WHERE kind=? ORDER BY id", arguments: [OfflineCloudRetry.logKind]) }
    }
}

// MARK: (a) Only offline and unreachable fallbacks are retried

extension LCL2Tests {
    func testOfflineAudioKeepsThePhoneTranscriptThenCloudReplacesItOnce() async throws {
        let f = try fixture(), r = f.repository, calls = Calls()
        try await draft(r, calls: calls, route: { Self.route(.cloud, hasNetwork: false) })
        XCTAssertEqual(calls.draftCloud, 0, "offline routing does not call Cloud")
        XCTAssertEqual(try texts(r), ["Apple words"], "nothing waits: the phone transcript is there at once")
        XCTAssertEqual(try retry(r), "waiting")
        XCTAssertEqual(try wants(r), TranscriberRoute.cloudRank, "the recording still wants Cloud")

        let upgrades = queue(r, calls: calls)
        try await upgrades.catchUp()
        XCTAssertEqual(calls.upgradeCloud, 1)
        XCTAssertEqual(try texts(r), ["Cloud upgrade"], "Cloud's transcript replaces the phone's")
        XCTAssertEqual(try retry(r), "replaced")
        XCTAssertEqual(try rank(r), TranscriberRoute.cloudRank)
        try await upgrades.catchUp()
        XCTAssertEqual(calls.upgradeCloud, 1, "one send, no loop")
        let work = try await upgrades.pendingWork()
        XCTAssertTrue(work.isEmpty)
    }

    func testCloudNotReachableWithNetworkIsRetriedLikeOffline() async throws {
        let f = try fixture(), r = f.repository, calls = Calls()
        try await draft(r, calls: calls, route: { Self.route(.cloud) }, cloud: { throw URLError(.notConnectedToInternet) })
        XCTAssertEqual(calls.draftCloud, 1)
        XCTAssertEqual(try texts(r), ["Apple words"])
        XCTAssertEqual(try retry(r), "waiting")
        XCTAssertEqual(try wants(r), TranscriberRoute.cloudRank)
        try await queue(r, calls: calls).catchUp()
        XCTAssertEqual(try texts(r), ["Cloud upgrade"])
    }

    func testCloudRefusalIsNeverSentAgain() async throws {
        let refusals: [(TranscriberRoute, () throws -> String)] = [
            (Self.route(.cloud), { throw CloudTranscriptionError.http(status: 402, message: nil) }),
            (Self.route(.cloud), { throw ProviderError.transport }),
            (Self.route(.cloud, failed: true), { XCTFail("Cloud is in its retry delay"); return "" })
        ]
        for (route, cloud) in refusals {
            let f = try fixture(), r = f.repository, calls = Calls()
            try await draft(r, calls: calls, route: { route }, cloud: cloud)
            XCTAssertEqual(try texts(r), ["Apple words"])
            XCTAssertEqual(try retry(r), "refused")
            XCTAssertEqual(try wants(r), STTProvenance.apple.rank, "LCL1: a refusal keeps the on-device rank")
            try await queue(r, calls: calls).catchUp()
            XCTAssertEqual(calls.upgradeCloud, 0)
            XCTAssertEqual(try texts(r), ["Apple words"])
        }
    }

    func testOwnersOnPhoneChoiceIsNotSentToCloud() async throws {
        let f = try fixture(), r = f.repository, calls = Calls()
        try await draft(r, calls: calls, parakeet: true, route: { Self.route(.parakeet) })
        XCTAssertEqual(try texts(r), ["Parakeet words"])
        XCTAssertNil(try retry(r))
        // Choosing Cloud later does not buy Cloud for audio the chosen phone engine finished.
        try await queue(r, calls: calls).catchUp()
        XCTAssertEqual(calls.upgradeCloud, 0)
    }

    func testARefusalAnywhereInARecordingWinsOverItsOfflineAudio() async throws {
        for refusedFirst in [false, true] {
            let f = try fixture(frames: 3000, rotationSeconds: 3600), r = f.repository, calls = Calls()   // two 30 s batches
            var batch = 0
            try await draft(r, calls: calls, route: {
                batch += 1
                return (batch == 1) == refusedFirst ? Self.route(.cloud) : Self.route(.cloud, hasNetwork: false)
            }, cloud: { throw CloudTranscriptionError.http(status: 500, message: nil) })
            XCTAssertEqual(try texts(r), ["Apple words", "Apple words"], "refusedFirst=\(refusedFirst)")
            XCTAssertEqual(try retry(r), "refused", "refusedFirst=\(refusedFirst)")
            XCTAssertEqual(try wants(r), STTProvenance.apple.rank, "refusedFirst=\(refusedFirst)")
            try await queue(r, calls: calls).catchUp()
            XCTAssertEqual(calls.upgradeCloud, 0, "refusedFirst=\(refusedFirst)")
        }
    }

    func testFallbackEngineNamesWhyCloudDidNotWrite() async throws {
        let cases: [(primary: (() async throws -> any STTEngine)?, offline: Bool, cause: CloudFallbackCause)] = [
            ({ throw URLError(.notConnectedToInternet) }, false, .offline),
            ({ throw URLError(.networkConnectionLost) }, false, .offline),
            ({ throw ProviderError.transport }, false, .refused),
            (nil, true, .offline),
            (nil, false, .refused)
        ]
        for (index, item) in cases.enumerated() {
            let engine = FallbackSTTEngine(wantedRank: 30, primary: item.primary,
                                           fallback: { ParakeetEngine(provenance: .parakeet) { _ in "Local words" } },
                                           fallbackUsesOwnRank: true, primaryOffline: item.offline)
            engine.pace = { }
            try await engine.ingest(PCMChunk(samples: Array(repeating: 0, count: 16_000), sampleRate: 16_000, startUnixMilliseconds: 0))
            try await engine.finish()
            XCTAssertEqual(engine.cloudFallback, item.cause, "case \(index)")
            // Offline audio keeps wanting Cloud; a refusal keeps the rank of the engine that wrote it (LCL1).
            XCTAssertEqual(engine.wantedRank, item.cause == .offline ? 30 : STTProvenance.parakeet.rank, "case \(index)")
        }
        let chosen = FallbackSTTEngine(wantedRank: 20, primary: { throw TranscriptionError.unavailable },
                                       fallback: { ParakeetEngine(provenance: .apple) { _ in "Apple words" } })
        chosen.pace = { }
        try await chosen.ingest(PCMChunk(samples: [0], sampleRate: 16_000, startUnixMilliseconds: 0))
        try await chosen.finish()
        XCTAssertNil(chosen.cloudFallback, "an on-phone route's own stand-in is not a Cloud fallback")
    }
}

// MARK: (b) Nothing the owner made is lost

extension LCL2Tests {
    func testConfirmedSpeakerNamesStayWithTheAudio() async throws {
        let f = try fixture(), r = f.repository, calls = Calls()
        try await draft(r, calls: calls, route: { Self.route(.cloud, hasNetwork: false) })
        try await r.database.queue.write { db in
            try db.execute(sql: "INSERT INTO person(id,name,aliases) VALUES(7,'Sam','[]')")
            try db.execute(sql: """
                INSERT INTO speaker_turn(segment_id,start_time,end_time,batch_start,batch_label,person_id,assignment,confidence)
                VALUES(1,100000,100200,100000,'S1',7,'owner',1)
                """)
        }
        try await queue(r, calls: calls).catchUp()
        XCTAssertEqual(try texts(r), ["Cloud upgrade"])
        let row = try await r.database.queue.read { try Row.fetchOne($0, sql: "SELECT person_id,assignment,start_time FROM speaker_turn") }
        let turn = try XCTUnwrap(row)
        XCTAssertEqual(turn["person_id"] as Int64, 7, "a speaker the owner named keeps its name: turns belong to the audio, not the text")
        XCTAssertEqual(turn["assignment"] as String, "owner")
        XCTAssertEqual(turn["start_time"] as Int64, 100_000)
    }

    func testATranscriptTheOwnerEditedIsNotReplaced() async throws {
        let f = try fixture(), r = f.repository, calls = Calls()
        try await draft(r, calls: calls, route: { Self.route(.cloud, hasNetwork: false) })
        try await r.database.queue.write { try $0.execute(sql: "UPDATE transcript_chunk SET text='Owner words',owner_edited=1") }
        try await queue(r, calls: calls).catchUp()
        XCTAssertEqual(calls.upgradeCloud, 0, "nothing is sent for an edited transcript")
        XCTAssertEqual(try texts(r), ["Owner words"])
        XCTAssertEqual(try retry(r), "edited")
        XCTAssertEqual(try wants(r), STTProvenance.apple.rank)
    }

    func testAnEditDuringTheSendKeepsTheOwnersTranscript() async throws {
        let f = try fixture(), r = f.repository, calls = Calls()
        try await draft(r, calls: calls, route: { Self.route(.cloud, hasNetwork: false) })
        let database = r.database
        try await queue(r, calls: calls, body: {
            try await database.queue.write { try $0.execute(sql: "UPDATE transcript_chunk SET text='Edited meanwhile',owner_edited=1") }
            return "Cloud upgrade"
        }).catchUp()
        XCTAssertEqual(calls.upgradeCloud, 1)
        XCTAssertEqual(try texts(r), ["Edited meanwhile"], "the swap refuses rather than mixing Cloud text into an edited transcript")
        XCTAssertEqual(try retry(r), "edited")
        XCTAssertEqual(try scalar(r, "SELECT count(*) FROM transcript_run WHERE state='building'"), 0)
        XCTAssertEqual(try scalar(r, "SELECT count(*) FROM transcription_checkpoint"), 1, "the paid result is kept for an explicit Improve")
    }
}

// MARK: (c) Bounded: backoff, age, attempts

extension LCL2Tests {
    func testPassingFailuresBackOffAndStopAfterThreeAttempts() async throws {
        let f = try fixture(), r = f.repository, calls = Calls()
        try await draft(r, calls: calls, route: { Self.route(.cloud, hasNetwork: false) })
        let upgrades = queue(r, calls: calls, body: { throw URLError(.timedOut) })
        try await upgrades.catchUp()
        XCTAssertEqual(calls.upgradeCloud, 1)
        XCTAssertEqual(try attempts(r), 1)
        try await upgrades.catchUp()
        XCTAssertEqual(calls.upgradeCloud, 1, "the retry backoff spaces attempts")
        clock += 16 * 60
        try await upgrades.catchUp()
        XCTAssertEqual(calls.upgradeCloud, 2)
        clock += 61 * 60
        try await upgrades.catchUp()
        XCTAssertEqual(calls.upgradeCloud, 3)
        XCTAssertEqual(try retry(r), "gave_up")
        XCTAssertEqual(try wants(r), STTProvenance.apple.rank, "nothing waits for a pass that will not run")
        clock += 7 * 3600
        try await upgrades.catchUp()
        XCTAssertEqual(calls.upgradeCloud, 3, "no loop")
        XCTAssertEqual(try texts(r), ["Apple words"])
    }

    final class DuringSend: @unchecked Sendable {
        var run: (() async throws -> Void)?
        var state: String?, attempts: Int?
    }

    /// `begin()` counts the last attempt before its send. A progress read during that send (its
    /// sweep) must not end the retry, or the swap that succeeds could not mark it replaced.
    func testAProgressReadDuringTheLastSendLeavesItToEndAsReplaced() async throws {
        let f = try fixture(), r = f.repository, calls = Calls()
        try await draft(r, calls: calls, route: { Self.route(.cloud, hasNetwork: false) })
        let during = DuringSend()
        let upgrades = queue(r, calls: calls, body: {
            if calls.upgradeCloud < OfflineCloudRetry.maxAttempts { throw URLError(.timedOut) }
            try await during.run?()
            return "Cloud upgrade"
        })
        during.run = { [weak upgrades, weak during] in
            _ = try await upgrades?.pendingWork()
            let state = try self.retry(r), count = try self.attempts(r)
            during?.state = state
            during?.attempts = count
        }
        try await upgrades.catchUp()
        clock += 16 * 60
        try await upgrades.catchUp()
        clock += 61 * 60
        try await upgrades.catchUp()
        XCTAssertEqual(calls.upgradeCloud, 3)
        XCTAssertEqual(during.state, "waiting", "a progress read does not end a send still out")
        XCTAssertEqual(during.attempts, 3)
        XCTAssertEqual(try texts(r), ["Cloud upgrade"])
        XCTAssertEqual(try retry(r), "replaced")
    }

    /// The same window, ended by a stop: the attempt is refunded, and only `failed()` gives up.
    func testAStopDuringTheLastSendIsRefundedAfterAProgressRead() async throws {
        let f = try fixture(), r = f.repository, calls = Calls()
        try await draft(r, calls: calls, route: { Self.route(.cloud, hasNetwork: false) })
        let db = r.database.queue, now = Int64(clock.timeIntervalSince1970 * 1000)
        for _ in 0..<OfflineCloudRetry.maxAttempts {
            let attempt = try await db.write { try OfflineCloudRetry.begin($0, segment: 1, now: now) }
            XCTAssertNotNil(attempt)
        }
        try await db.write { try OfflineCloudRetry.sweep($0, now: now) { _ in true } }
        XCTAssertEqual(try retry(r), "waiting", "the sweep leaves a counted send alone")
        try await db.write { try OfflineCloudRetry.cancelled($0, segment: 1, now: now) }
        XCTAssertEqual(try attempts(r), OfflineCloudRetry.maxAttempts - 1)
        XCTAssertEqual(try retry(r), "waiting")
        let again = try await db.write { try OfflineCloudRetry.begin($0, segment: 1, now: now) }
        XCTAssertEqual(again, OfflineCloudRetry.maxAttempts)
        try await db.write { try OfflineCloudRetry.failed($0, segment: 1, error: URLError(.timedOut), now: now) }
        XCTAssertEqual(try retry(r), "gave_up")
        XCTAssertEqual(try wants(r), STTProvenance.apple.rank)
    }

    func testCloudRefusingTheRetryEndsItAtOnce() async throws {
        let f = try fixture(), r = f.repository, calls = Calls()
        try await draft(r, calls: calls, route: { Self.route(.cloud, hasNetwork: false) })
        let upgrades = queue(r, calls: calls, body: { throw CloudTranscriptionError.http(status: 402, message: nil) })
        try await upgrades.catchUp()
        clock += 7 * 3600
        try await upgrades.catchUp()
        XCTAssertEqual(calls.upgradeCloud, 1)
        XCTAssertEqual(try retry(r), "refused")
        XCTAssertEqual(try wants(r), STTProvenance.apple.rank)
    }

    func testStillNoConnectionDoesNotUseAnAttempt() async throws {
        let f = try fixture(), r = f.repository, calls = Calls()
        try await draft(r, calls: calls, route: { Self.route(.cloud, hasNetwork: false) })
        try await queue(r, calls: calls, body: { throw URLError(.notConnectedToInternet) }).catchUp()
        XCTAssertEqual(calls.upgradeCloud, 1)
        XCTAssertEqual(try attempts(r), 0)
        XCTAssertEqual(try retry(r), "waiting")
    }

    func testNoNetworkSendsNothingAndWaits() async throws {
        let f = try fixture(), r = f.repository, calls = Calls()
        try await draft(r, calls: calls, route: { Self.route(.cloud, hasNetwork: false) })
        var online = false
        let upgrades = queue(r, calls: calls, reachable: { online })
        try await upgrades.catchUp()
        XCTAssertEqual(calls.upgradeCloud, 0)
        XCTAssertEqual(try attempts(r), 0)
        let work = try await upgrades.pendingWork()
        XCTAssertEqual(work[1]?.blocked, TranscriberRoute.offlineReason)
        let pending = try await upgrades.hasPendingWork()
        XCTAssertTrue(pending, "still work, so the network-gated background catch-up is asked for")
        online = true
        try await upgrades.catchUp()
        XCTAssertEqual(calls.upgradeCloud, 1)
        XCTAssertEqual(try texts(r), ["Cloud upgrade"])
    }

    func testOldAudioIsNotSent() async throws {
        let f = try fixture(), r = f.repository, calls = Calls()
        try await draft(r, calls: calls, route: { Self.route(.cloud, hasNetwork: false) })
        clock = Date(timeIntervalSince1970: 100 + 3 * 24 * 3600 + 60)
        try await queue(r, calls: calls).catchUp()
        XCTAssertEqual(calls.upgradeCloud, 0)
        XCTAssertEqual(try retry(r), "expired")
        XCTAssertEqual(try wants(r), STTProvenance.apple.rank)
        XCTAssertEqual(try texts(r), ["Apple words"])
    }

    func testAudioNoLongerOnThePhoneIsNotSent() async throws {
        let f = try fixture(), r = f.repository, calls = Calls()
        try await draft(r, calls: calls, route: { Self.route(.cloud, hasNetwork: false) })
        let path = try await r.database.queue.read { try String.fetchOne($0, sql: "SELECT audio_path FROM segment WHERE id=1") }
        try FileManager.default.removeItem(at: r.audioURL(path: XCTUnwrap(path)))
        try await queue(r, calls: calls).catchUp()
        XCTAssertEqual(calls.upgradeCloud, 0)
        XCTAssertEqual(try retry(r), "expired")
        XCTAssertTrue(try logs(r).contains { $0.hasSuffix("reason=audio_gone") })
    }
}

// MARK: (d) Across a relaunch, and the migration

extension LCL2Tests {
    func testTheMarkAndItsAttemptsSurviveARelaunch() async throws {
        var f = try fixture()
        let calls = Calls()
        try await draft(f.repository, calls: calls, route: { Self.route(.cloud, hasNetwork: false) })
        f = try relaunch(f)
        XCTAssertEqual(try retry(f.repository), "waiting")
        for round in 1...3 {
            try await queue(f.repository, calls: calls, body: { throw URLError(.timedOut) }).catchUp()
            XCTAssertEqual(try attempts(f.repository), round)
            f = try relaunch(f)
            clock += 7 * 3600
        }
        XCTAssertEqual(try retry(f.repository), "gave_up", "the cap counts attempts across launches")
        try await queue(f.repository, calls: calls).catchUp()
        XCTAssertEqual(calls.upgradeCloud, 3)

        var g = try fixture()
        try await draft(g.repository, calls: Calls(), route: { Self.route(.cloud, hasNetwork: false) })
        g = try relaunch(g)
        try await queue(g.repository, calls: Calls()).catchUp()
        XCTAssertEqual(try texts(g.repository), ["Cloud upgrade"], "a relaunch still sends the offline audio")
    }

    func testMigrationAddsAnEmptyTableAndKeepsEveryRow() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("lcl2-migration-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("recap.sqlite").path
        let old = try RecapDatabase(path: path, stopAfter: "cor1-transcript-corrections")
        try old.queue.write { db in
            try db.execute(sql: "INSERT INTO segment(id,start_time,uid,audio_path) VALUES(1,100,'00000000-0000-0000-0000-000000000001','audio/one')")
            try db.execute(sql: "INSERT INTO stt_engine(id,engine,model,quantization,version,rank) VALUES(900,'apple-speech','m','lcl2-test','1',10)")
            try db.execute(sql: "INSERT INTO transcript_run(id,segment_id,engine_id,state,started_at,wants_rank) VALUES(1,1,900,'current',1,30)")
            try db.execute(sql: "INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine,run_id,engine_id) VALUES(1,100,101,'Kept words','apple-speech',1,900)")
            try db.execute(sql: "INSERT OR REPLACE INTO transcription_progress(segment_id,frame_count,sealed) VALUES(1,10,1)")
        }
        // FTS shadow tables are the search index of `transcript_chunk`, whose rows are counted.
        // `grdb_migrations` gains this migration's row; its order is checked below.
        let tables = try old.queue.read {
            try String.fetchAll($0, sql: "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' AND name NOT LIKE 'transcript_fts%' AND name<>'grdb_migrations' ORDER BY name")
        }
        func counts(_ database: RecapDatabase) throws -> [String: Int] {
            try database.queue.read { db in
                var result: [String: Int] = [:]
                for table in tables { result[table] = try Int.fetchOne(db, sql: "SELECT count(*) FROM \"\(table)\"") ?? -1 }
                return result
            }
        }
        let before = try counts(old)
        try old.queue.close()
        let migrated = try RecapDatabase(path: path)
        XCTAssertEqual(try counts(migrated), before, "every existing row is kept")
        try migrated.queue.read { db in
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM cloud_offline_retry"), 0, "nothing earlier is marked: old refusals and offline audio can't be told apart")
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT wants_rank FROM transcript_run WHERE id=1"), 30)
            try MigrationTestOrder.assertTail(String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations ORDER BY rowid"), from: "cor1-transcript-corrections")
        }
    }
}

// MARK: (e) Logged: counts and status only

extension LCL2Tests {
    func testRetryLogHasCountsAndStatusButNoWords() async throws {
        let f = try fixture(), r = f.repository, calls = Calls()
        try await draft(r, calls: calls, route: { Self.route(.cloud, hasNetwork: false) })
        try await queue(r, calls: calls).catchUp()
        let lines = try logs(r)
        XCTAssertEqual(lines, ["segment=1 state=waiting attempts=0", "segment=1 state=waiting attempts=1 reason=sending",
                               "segment=1 state=replaced attempts=1"])
        let pattern = try NSRegularExpression(pattern: "^segment=\\d+ state=[a-z_]+ attempts=\\d+( reason=[a-z_]+)?$")
        for line in lines {
            XCTAssertNotNil(pattern.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)), line)
            for words in ["Apple", "Cloud", ".rcap", "100000"] { XCTAssertFalse(line.contains(words), line) }
        }
    }
}
