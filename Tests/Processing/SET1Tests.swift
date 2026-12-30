import XCTest
import GRDB
@testable import Recap

/// SET1 (CAL slice S1): a conversation settles before it leaves the phone. Timestamped fixtures;
/// the upgrade tests use ASR2's real segment with a fake engine. No provider or network.
final class SET1Tests: XCTestCase {
    override func tearDown() { UpgradeAim.current = .unknown; super.tearDown() }

    private func settle(aim: UpgradeAim = .none) -> ConversationRules.Settle {
        var settle = ConversationRules.Settle.standard
        settle.aim = { aim }
        return settle
    }
    /// A builder with the settle rule on, as in the app (the test host's default leaves it off).
    private func settling(_ f: QueueFixture, _ settle: ConversationRules.Settle, brief: ConversationRules.Brief? = nil,
                          coverage: @escaping () -> Int64? = { nil }) -> ConversationBuilder {
        ConversationBuilder(store: f.store, coverage: { _ in coverage() }, now: { f.now }, settings: { f.settings },
                            tuning: .init(brief: brief, settle: settle))
    }
    private func live(_ f: QueueFixture) throws -> [Row] {
        try f.rows("SELECT id,start_time,end_time,state FROM conversation WHERE state!='merged' ORDER BY start_time")
    }
    private func extractJobs(_ f: QueueFixture) throws -> [Row] {
        try f.rows("SELECT target,reason,input_rev FROM job WHERE kind='extract' ORDER BY id")
    }

    // MARK: - The settle rule

    func testThreeMinuteLullGivesOneExtractionOfTheWholeTalk() throws {
        let f = try QueueFixture(), b = settling(f, settle())
        try f.chunk("Me: first we pick the tile for the kitchen", t0, t0 + 20_000)
        try f.chunk("Me: ok back, now the grout color", t0 + 200_000, t0 + 220_000)
        f.now = t0 + 220_000 + 300_000
        try b.drain()
        XCTAssertEqual(try live(f).map { [$0["start_time"] as Int64, $0["end_time"] as Int64] }, [[t0, t0 + 220_000]], "A 3 min lull never ends a held talk")
        XCTAssertEqual(try live(f).first?["state"] as String?, "open")
        XCTAssertEqual(try extractJobs(f).count, 0)

        f.now = t0 + 220_000 + 600_000
        try b.drain()
        let id: Int64 = try XCTUnwrap(live(f).first?["id"])
        XCTAssertEqual(try extractJobs(f).map { $0["reason"] as String }, ["new"])
        let text = input(of: try f.prepare(XCTUnwrap(f.desired(id).first)).body)
        XCTAssertTrue(text.contains("first we pick the tile") && text.contains("[c2") && text.contains("now the grout color"), text)
        XCTAssertFalse(text.contains("PAUSE BEFORE"))

        try b.rebuildAll()
        XCTAssertEqual(try live(f).count, 1, "Closed, it stays whole")
        XCTAssertEqual(try extractJobs(f).count, 1)
    }

    func testAlreadyClosedHistoryKeepsItsBoundaries() throws {
        let f = try QueueFixture()
        // Existing recaps made under the prior two-minute rule keep their identities/jobs.
        try f.chunk("before", t0, t0 + 20_000)
        try f.chunk("after", t0 + 200_000, t0 + 220_000)
        f.now = t0 + 3_600_000
        let old = ConversationBuilder(store: f.store, coverage: { _ in nil }, now: { f.now },
            settings: { f.settings }, tuning: .init(brief: nil, settle: nil))
        try old.drain()
        let ids = try live(f).map { $0["id"] as Int64 }
        let jobs = try extractJobs(f).count
        try settling(f, settle()).rebuildAll()
        XCTAssertEqual(try live(f).map { $0["id"] as Int64 }, ids)
        XCTAssertEqual(try extractJobs(f).count, jobs)
    }

    func testOfflineBacklogStillJoinsWhenMoreRecentRecapsExist() throws {
        let f = try QueueFixture(), b = settling(f, settle())
        f.now = t0 + 10_000_000
        try f.chunk("more recent talk", t0 + 5_000_000, t0 + 5_020_000)
        try b.drain()
        try f.chunk("offline first half", t0, t0 + 20_000)
        try f.chunk("offline second half", t0 + 200_000, t0 + 220_000)
        try b.drain()
        XCTAssertEqual(try live(f).count, 2, "One old offline talk plus the newer recap")
        XCTAssertEqual(try extractJobs(f).count, 2)
    }

    func testNothingIsQueuedBeforeTenMinutesOfQuiet() throws {
        let f = try QueueFixture()
        var coverage: Int64? = nil
        let b = settling(f, settle(), coverage: { coverage })
        let end = t0 + 20_000
        try f.chunk("Me: let's call the plumber tomorrow", t0, end)
        for now in [end + 120_000, end + 300_000, end + 599_999] {
            f.now = now
            try b.drain()
            XCTAssertEqual(try extractJobs(f).count, 0, "\(now - end) ms of quiet")
        }
        f.now = end + 3_600_000; coverage = end + 500_000
        try b.drain()
        XCTAssertEqual(try extractJobs(f).count, 0, "Audio up to the settle point must be drafted first (R3)")
        coverage = end + 600_000
        try b.drain()
        XCTAssertEqual(try extractJobs(f).count, 1)
        XCTAssertEqual(try live(f).first?["state"] as String?, "closed")
    }

    func testTalkWithinTenMinutesKeepsTheWholeChainOpen() throws {
        let f = try QueueFixture()
        let b = settling(f, settle())
        // A model split under 2 min makes two candidates; the second keeps the first held.
        try f.chunk("one", t0, t0 + 10_000)
        try f.write { db in
            try db.execute(sql: "INSERT INTO conversation_adjustment(kind,origin,start_time,end_time,at_time,created_at) VALUES('split','model',?,?,?,0)",
                           arguments: [t0, t0 + 90_000, t0 + 60_000])
        }
        try f.chunk("two", t0 + 60_000, t0 + 70_000)
        f.now = t0 + 10_000 + 600_000
        try b.drain()
        XCTAssertEqual(try live(f).count, 2)
        XCTAssertEqual(try extractJobs(f).count, 0, "Speech 50 s later: the first is not 10 min quiet")
        f.now = t0 + 70_000 + 600_000
        try b.drain()
        XCTAssertEqual(try extractJobs(f).count, 2, "The chain settles together")
    }

    func testPlaceChangeOrCalendarEndSettlesAfterThreeMinutes() throws {
        let f = try QueueFixture(), b = settling(f, settle())
        let end = t0 + 20_000
        // Here for a quarter of an hour (fixes iOS reports only on moving), then a position 1.1 km away.
        try f.place(.fix, t0 - 900_000, lat: 40.0)
        try f.place(.fix, end + 90_000, lat: 40.01)
        try f.chunk("Me: see you next week", t0, end)
        f.now = end + 179_999; try b.drain()
        XCTAssertEqual(try extractJobs(f).count, 0)
        f.now = end + 180_000; try b.drain()
        XCTAssertEqual(try extractJobs(f).count, 1, "Left the place: 3 min is enough")

        let g = try QueueFixture()
        var s = settle(); var asked: [Int64] = []
        s.eventEnded = { _, start, _, _ in asked.append(start); return true }
        let c = settling(g, s)
        try g.chunk("Me: thanks everyone", t0, end)
        g.now = end + 180_000; try c.drain()
        XCTAssertEqual(try extractJobs(g).count, 1, "S2's hook: a matched event that ended settles early")
        XCTAssertEqual(asked.first, t0)
    }

    /// END1: the pendant's New Conversation tap is a clear end. The talk before it settles after
    /// 3 min instead of 10, whether or not new talk follows, and later talk never holds it open.
    func testNewConversationTapSettlesAfterThreeMinutes() throws {
        let f = try QueueFixture(), b = settling(f, settle())
        let end = t0 + 20_000
        try f.chunk("Me: okay, that's everything", t0, end)
        try f.write { db in
            try db.execute(sql: "INSERT INTO conversation_separation(uid,at_time) VALUES('tap',?)", arguments: [end + 5_000])
        }
        f.now = end + 179_999; try b.drain()
        XCTAssertEqual(try extractJobs(f).count, 0, "Never before the 3 min early floor")
        f.now = end + 180_000; try b.drain()
        XCTAssertEqual(try extractJobs(f).count, 1, "Tapped: 3 min is enough")

        // New talk right after the tap is its own conversation and keeps only itself open.
        let g = try QueueFixture(), c = settling(g, settle())
        try g.chunk("Me: that's settled then", t0, end)
        try g.write { db in
            try db.execute(sql: "INSERT INTO conversation_separation(uid,at_time) VALUES('tap',?)", arguments: [end + 5_000])
        }
        try g.chunk("Me: hi, got a minute?", end + 10_000, end + 200_000)
        g.now = end + 200_000; try c.drain()
        XCTAssertEqual(try live(g).map { $0["state"] as String }, ["closed", "open"])
        XCTAssertEqual(try extractJobs(g).count, 1)

        // A tap before the talk began is not an end for it.
        let h = try QueueFixture(), d = settling(h, settle())
        try h.write { db in
            try db.execute(sql: "INSERT INTO conversation_separation(uid,at_time) VALUES('tap',?)", arguments: [t0 - 5_000])
        }
        try h.chunk("Me: so, the plan", t0, end)
        h.now = end + 300_000; try d.drain()
        XCTAssertEqual(try extractJobs(h).count, 0, "Only 10 min of quiet ends it")
    }

    func testOfflineBacklogOlderThanTenMinutesSettlesOnArrival() throws {
        let f = try QueueFixture()
        f.now = t0 + 3 * 3_600_000
        try f.chunk("Me: so the quote came in high", t0, t0 + 20_000)
        try f.chunk("Me: anyway, back to the quote", t0 + 260_000, t0 + 280_000)
        try settling(f, settle()).drain()
        XCTAssertEqual(try live(f).map { $0["state"] as String }, ["closed"], "One conversation across the 4 min lull, settled at once")
        XCTAssertEqual(try extractJobs(f).map { $0["reason"] as String }, ["new"])
    }

    func testOwnerSeparateAndCombineStillReextract() throws {
        let f = try QueueFixture(), s = settle(), b = settling(f, s)
        try f.chunk("Me: first topic", t0, t0 + 20_000)
        try f.chunk("Me: second topic", t0 + 200_000, t0 + 220_000)
        f.now = t0 + 3_600_000
        try b.drain()
        let id: Int64 = try XCTUnwrap(live(f).first?["id"])
        try f.extract(id, extraction(items: []))
        XCTAssertEqual(try f.desired(id).filter { $0.state == "queued" }.count, 0)

        let operations = ConversationOperations(store: f.store, settings: { f.settings }, now: { f.now }, tuning: .init(brief: nil, settle: s))
        let separated = try operations.separate(id, at: 2)
        let halves = try live(f).map { $0["id"] as Int64 }
        XCTAssertEqual(halves.count, 2)
        for half in halves { XCTAssertEqual(try f.desired(half).filter { $0.state == "queued" }.count, 1, "Separate re-extracts \(half)") }

        try operations.undo(separated)
        XCTAssertEqual(try live(f).count, 1)
        try f.chunk("Me: much later", t0 + 2_000_000, t0 + 2_020_000)
        try b.drain()
        let pair = try live(f).map { $0["id"] as Int64 }
        XCTAssertEqual(pair.count, 2)
        try f.extract(pair[1], extraction(items: []))
        try operations.combine(pair[0], pair[1])
        let joined = try live(f).map { $0["id"] as Int64 }
        XCTAssertEqual(joined.count, 1)
        XCTAssertEqual(try f.desired(joined[0]).filter { $0.state == "queued" }.count, 1, "Combine re-extracts")
    }

    // MARK: - The upgrade, then one extraction

    private static let fixtureNow = Date(timeIntervalSince1970: 1_800_000_000)
    /// ASR2's fixture: one sealed segment with an Apple draft at 100.0 to 100.2 s.
    private func segment() throws -> TranscriptRepository {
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
        return repository
    }
    private func builder(_ r: TranscriptRepository, aim: UpgradeAim, brief: ConversationRules.Brief? = nil, now: @escaping () -> Int64) -> ConversationBuilder {
        ConversationBuilder(store: ProcessingStore(database: r.database), coverage: { try r.coverage(in: $0) }, now: now,
                            settings: { .init(provider: "xai", model: "grok-4.7", effort: "low") },
                            tuning: .init(brief: brief, settle: settle(aim: aim)))
    }
    private func upgrades(_ r: TranscriptRepository, clock: Box<Date> = Box(SET1Tests.fixtureNow),
                          body: @escaping ([Float]) async throws -> String = { _ in "Parakeet upgrade" }) -> TranscriptionUpgradeQueue {
        TranscriptionUpgradeQueue(repository: r, now: { clock.value }, settle: settle()) {
            .init(provenance: .parakeet, makeEngines: { _ in { ParakeetEngine(transcribe: body) } })
        }
    }
    private func scalar(_ r: TranscriptRepository, _ sql: String) throws -> Int { try r.database.queue.read { try Int.fetchOne($0, sql: sql)! } }
    private func texts(_ r: TranscriptRepository) throws -> [String] {
        try r.database.queue.read { try String.fetchAll($0, sql: "SELECT text FROM transcript_chunk ORDER BY start_time") }
    }
    private var wallNow: Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

    func testDraftThenUpgradeGivesExactlyOneJob() async throws {
        let r = try segment()
        let b = builder(r, aim: .engine(.parakeet), now: { self.wallNow })
        try b.drain()
        XCTAssertEqual(try scalar(r, "SELECT count(*) FROM conversation WHERE state='open'"), 1, "Settled, held for the upgrade")
        XCTAssertEqual(try scalar(r, "SELECT count(*) FROM job"), 0)
        try await upgrades(r).catchUp()
        XCTAssertEqual(try texts(r), ["Parakeet upgrade"])
        XCTAssertEqual(UpgradeAim.current, .engine(.parakeet), "The queue publishes its aim for the hold")
        try b.drain()
        XCTAssertEqual(try scalar(r, "SELECT count(*) FROM conversation WHERE state='closed'"), 1)
        XCTAssertEqual(try scalar(r, "SELECT count(*) FROM job"), 1, "One job, built after the upgrade")
        XCTAssertEqual(try scalar(r, "SELECT count(*) FROM job WHERE reason='new' AND input_rev=0"), 1)
        try b.drain()
        XCTAssertEqual(try scalar(r, "SELECT count(*) FROM job"), 1)
    }


    func testOldDraftStillWaitsForUpgrade() throws {
        let r = try segment()
        try r.database.queue.write { db in
            try db.execute(sql: "UPDATE transcript_run SET finished_at=0 WHERE state='current'")
        }
        try builder(r, aim: .engine(.parakeet), now: { self.wallNow }).drain()
        XCTAssertEqual(try scalar(r, "SELECT count(*) FROM job"), 0, "Age does not bypass the upgrade")
    }

    func testUnavailableUpgradeKeepsExtractionHeld() async throws {
        let r = try segment()
        let q = TranscriptionUpgradeQueue(repository: r, settle: settle()) {
            .init(provenance: .parakeet, isReady: { false }, makeEngines: { _ in
                XCTFail("Unavailable model must not load")
                return { ParakeetEngine(transcribe: { _ in "x" }) }
            })
        }
        try await q.catchUp()
        XCTAssertEqual(UpgradeAim.current, .engine(.parakeet))
        try builder(r, aim: UpgradeAim.current, now: { self.wallNow }).drain()
        XCTAssertEqual(try scalar(r, "SELECT count(*) FROM job"), 0)
    }

    func testQueuePrefiltersBriefNoiseBeforeBuilderHasHiddenIt() async throws {
        let r = try segment()
        try builder(r, aim: .engine(.parakeet), now: { self.wallNow }).drain()
        let q = TranscriptionUpgradeQueue(repository: r, now: { Self.fixtureNow }, settle: settle(), brief: .standard) {
            .init(provenance: .parakeet, makeEngines: { _ in
                XCTFail("Brief noise must be filtered even before the builder pre-filter runs")
                return { ParakeetEngine(transcribe: { _ in "x" }) }
            })
        }
        try await q.catchUp()
        XCTAssertEqual(try texts(r), ["Apple draft"])
        XCTAssertEqual(try scalar(r, "SELECT count(*) FROM conversation WHERE ambient=1 AND hidden_reason='brief'"), 1)
    }

    /// A failing segment must not block the recap. Extraction waits for the upgrade to finish or fail twice
    /// (ConversationRules), and the worker keeps retrying.
    func testTwoFailedUpgradesReleaseTheHoldAndTheWorkerKeepsRetrying() async throws {
        let r = try segment()
        let b = builder(r, aim: .engine(.parakeet), now: { self.wallNow })
        try b.drain()
        let clock = Box(Self.fixtureNow)
        var attempts = 0
        let failing = upgrades(r, clock: clock, body: { _ in
            attempts += 1
            if attempts <= 2 { throw TranscriptionError.invalidAudio }
            return "Recovered quality transcript"
        })
        try await failing.catchUp(); try b.drain()
        XCTAssertEqual(try scalar(r, "SELECT count(*) FROM job"), 0, "One failure: still waiting for the retry")
        clock.value = clock.value.addingTimeInterval(900)
        try await failing.catchUp(); try b.drain()
        XCTAssertEqual(try scalar(r, "SELECT count(*) FROM transcript_run WHERE state='failed'"), 2)
        XCTAssertEqual(try scalar(r, "SELECT count(*) FROM job WHERE reason='new'"), 1, "Two failures release the recap from the saved draft")
        let pending = try await failing.hasPendingWork()
        XCTAssertTrue(pending, "The failing segment keeps the worker armed")
        try await failing.catchUp()
        XCTAssertEqual(attempts, 2, "Backoff still applies after the second failure")
        clock.value = clock.value.addingTimeInterval(3599)
        try await failing.catchUp(); try b.drain()
        XCTAssertEqual(attempts, 2, "The one-hour second retry is not due yet")
        clock.value = clock.value.addingTimeInterval(1)
        try await failing.catchUp(); try b.drain()
        XCTAssertEqual(attempts, 3)
        XCTAssertEqual(try texts(r), ["Recovered quality transcript"])
        XCTAssertEqual(try scalar(r, "SELECT count(*) FROM job WHERE reason='new'"), 1, "Still exactly one new extraction")
        let remaining = try await failing.hasPendingWork()
        XCTAssertFalse(remaining)
    }

    func testNoAimHoldsNothingAndUnknownHolds() throws {
        let r = try segment()
        try builder(r, aim: .unknown, now: { self.wallNow }).drain()
        XCTAssertEqual(try scalar(r, "SELECT count(*) FROM job"), 0)
        try builder(r, aim: .none, now: { self.wallNow }).drain()
        XCTAssertEqual(try scalar(r, "SELECT count(*) FROM job"), 1)
    }

    func testBriefNoiseGetsNoUpgrade() async throws {
        let r = try segment()
        try builder(r, aim: .engine(.parakeet), brief: .standard, now: { self.wallNow }).drain()
        XCTAssertEqual(try scalar(r, "SELECT count(*) FROM conversation WHERE state='closed' AND ambient=1 AND hidden_reason='brief'"), 1)
        try await upgrades(r, body: { _ in XCTFail("hidden noise must not be transcribed again"); return "x" }).catchUp()
        XCTAssertEqual(try texts(r), ["Apple draft"])
        XCTAssertEqual(try scalar(r, "SELECT count(*) FROM job"), 0)
    }

    func testNoUpgradeBeforeTheConversationSettles() async throws {
        let r = try segment()
        let soon = Date(timeIntervalSince1970: 100.2 + 300)
        try builder(r, aim: .engine(.parakeet), now: { 100_200 + 300_000 }).drain()
        XCTAssertEqual(try scalar(r, "SELECT count(*) FROM conversation WHERE state='open'"), 1)
        try await upgrades(r, clock: Box(soon), body: { _ in XCTFail("not settled yet"); return "x" }).catchUp()
        XCTAssertEqual(try texts(r), ["Apple draft"])
        let pending = try await upgrades(r, clock: Box(soon)).hasPendingWork()
        XCTAssertFalse(pending)
        try await upgrades(r, clock: Box(Date(timeIntervalSince1970: 100.2 + 600))).catchUp()
        XCTAssertEqual(try texts(r), ["Parakeet upgrade"], "Settled at 10 min of quiet")
    }

    func testSegmentsWithNoConversationAreNotUpgraded() async throws {
        let r = try segment()
        try await upgrades(r, body: { _ in XCTFail("silence or noise with no conversation"); return "x" }).catchUp()
        XCTAssertEqual(try texts(r), ["Apple draft"])
        try await upgrades(r).enqueueOldConversations(segmentIDs: [1])
        try await upgrades(r).catchUp()
        XCTAssertEqual(try texts(r), ["Parakeet upgrade"], "The owner's Re-transcribe still runs")
    }
}
