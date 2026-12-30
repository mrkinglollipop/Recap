import XCTest
import GRDB
@testable import Recap

final class RuleProcessingTests: XCTestCase {
    private func read<T>(_ database: RecapDatabase, _ body: (Database) throws -> T) throws -> T { try database.queue.read(body) }
    private func interval(_ database: RecapDatabase, start: Int64 = t0, end: Int64? = t0 + 10_000,
                          level: RulePrivateLevel? = .noCloudAI, transcriber: String? = nil, priority: Int = 0) throws {
        try database.queue.write { db in
            try db.execute(sql: "INSERT INTO rule_processing_interval(rule_id,start_time,end_time,private_level,transcriber,priority) VALUES(?,?,?,?,?,?)",
                           arguments: [UUID().uuidString,start,end,level?.rawValue,transcriber,priority])
        }
    }
    func testPrecedenceAndHalfOpenOverlap() throws {
        let db = try RecapDatabase(path: ":memory:")
        try interval(db, level: nil, transcriber: "cloud", priority: 2)
        try interval(db, level: nil, transcriber: "parakeet", priority: 0)
        func policy(_ start: Int64 = t0) throws -> RuleProcessingPolicy { try db.queue.read { try RuleProcessingIntervals.policy($0, start: start, end: start) } }
        XCTAssertEqual(try policy().transcriber, "parakeet")
        try interval(db)
        XCTAssertEqual(try policy().privateLevel, .noCloudAI); XCTAssertNil(try policy().transcriber)
        try interval(db, level: .noCloudAIOrClaude, priority: 9)
        XCTAssertEqual(try policy().privateLevel, .noCloudAIOrClaude)
        XCTAssertFalse(try policy(t0 + 10_000).isKeptPrivate)
        XCTAssertFalse(try policy(t0 - 1).isKeptPrivate)
    }
    func testWhileAndWhenWriteDurableStretchesAndEndEdges() throws {
        let db = try RecapDatabase(path: ":memory:"), intervals = RuleProcessingIntervals(database: db)
        var rule = RecordingRule(trigger: .init(thing: .carPlay, moment: .while), actions: [.keepPrivate(.noCloudAIOrClaude)])
        var previous: [String: Bool] = [:]
        func evaluate(_ time: UInt64, _ on: Bool, _ rules: [RecordingRule]) throws {
            try intervals.evaluate(engine: .init(rules: rules, signals: [.carPlay: on]), at: time, previous: &previous)
        }
        try evaluate(100, false, [rule]); try evaluate(200, true, [rule]); try evaluate(300, true, [rule]); try evaluate(400, false, [rule])
        try db.queue.read { connection in
            let rows = try Row.fetchAll(connection, sql: "SELECT * FROM rule_processing_interval")
            XCTAssertEqual(rows.count, 1); XCTAssertEqual(rows[0]["start_time"] as Int64, 200); XCTAssertEqual(rows[0]["end_time"] as Int64, 400)
        }
        rule.trigger.moment = .starts
        try evaluate(500, true, [rule]); try evaluate(600, false, [rule])
        rule.trigger.moment = .ends
        try evaluate(700, true, [rule]); try evaluate(800, false, [rule])
        try db.queue.write { try RuleProcessingIntervals.endConversation($0, end: 900) }
        try db.queue.read { connection in
            XCTAssertEqual(try Int64.fetchAll(connection, sql: "SELECT end_time FROM rule_processing_interval ORDER BY id"), [400,600,901])
        }
    }
    /// The controller writes only when its decisions change. Plans give the same rows as writing at
    /// once, and an unchanged plan never touches the database.
    func testUnchangedPlansAreNotWrittenAndChangedOnesMatchDirectWrites() throws {
        let rule = RecordingRule(trigger: .init(thing: .carPlay, moment: .while), actions: [.keepPrivate(.noCloudAIOrClaude)])
        let direct = try RecapDatabase(path: ":memory:"), planned = try RecapDatabase(path: ":memory:")
        let intervals = RuleProcessingIntervals(database: planned)
        var directPrevious: [String: Bool] = [:], plannedPrevious: [String: Bool] = [:]
        let sql = "SELECT start_time||'-'||IFNULL(end_time,'open')||'-'||private_level FROM rule_processing_interval ORDER BY id"
        func rows(_ db: RecapDatabase) throws -> [String] { try db.queue.read { try String.fetchAll($0, sql: sql) } }
        for (time, on) in [(UInt64(100), false), (200, true), (300, true), (400, false), (500, true)] {
            let engine = RecordingRuleEngine(rules: [rule], signals: [.carPlay: on])
            try RuleProcessingIntervals(database: direct).evaluate(engine: engine, at: time, previous: &directPrevious)
            intervals.write([RuleProcessingIntervals.plan(engine: engine, at: time, previous: &plannedPrevious)])
            XCTAssertEqual(try rows(planned), try rows(direct))
        }
        XCTAssertEqual(plannedPrevious, directPrevious)
        XCTAssertEqual(try rows(planned).count, 2)
        // Only to observe that nothing is written: clear the table, then evaluate the same decisions again.
        try planned.queue.write { try $0.execute(sql: "DELETE FROM rule_processing_interval") }
        let same = RecordingRuleEngine(rules: [rule], signals: [.carPlay: true])
        intervals.write([RuleProcessingIntervals.plan(engine: same, at: 600, previous: &plannedPrevious)])
        XCTAssertEqual(try rows(planned), [])
        // A changed decision is written at once.
        let off = RecordingRuleEngine(rules: [rule], signals: [.carPlay: false])
        intervals.write([RuleProcessingIntervals.plan(engine: off, at: 700, previous: &plannedPrevious)])
        let back = RecordingRuleEngine(rules: [rule], signals: [.carPlay: true])
        intervals.write([RuleProcessingIntervals.plan(engine: back, at: 800, previous: &plannedPrevious)])
        XCTAssertEqual(try rows(planned), ["800-open-noCloudAIOrClaude"])
        // The skip expires, so a change from outside is reconciled.
        try planned.queue.write { try $0.execute(sql: "DELETE FROM rule_processing_interval") }
        intervals.write([RuleProcessingIntervals.plan(engine: back, at: 900, previous: &plannedPrevious)])
        XCTAssertEqual(try rows(planned), [])
        intervals.write([RuleProcessingIntervals.plan(engine: back, at: 1000, previous: &plannedPrevious)],
                        now: Date().addingTimeInterval(RuleProcessingIntervals.skipFor + 1))
        XCTAssertEqual(try rows(planned), ["1000-open-noCloudAIOrClaude"])
    }
    func testProcessingOnlyRulesSurviveWhileEffectFilterAndScheduleTheirEdges() throws {
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let privateRule = RecordingRule(trigger: .init(thing: .time(.init(weekdays: Set(1...7), start: 60, end: 120)), moment: .while), actions: [.keepPrivate(.noCloudAIOrClaude)])
        let transcriberRule = RecordingRule(trigger: .init(thing: .time(.init(weekdays: Set(1...7), start: 60, end: 120)), moment: .starts), actions: [.transcribeWith("parakeet")])
        let engine = RecordingRuleEngine(rules: [privateRule, transcriberRule], calendar: calendar)
        XCTAssertTrue(engine.rules.isEmpty)
        XCTAssertTrue(engine.whenRules.isEmpty)
        XCTAssertEqual(engine.processingRules.map(\.id), [privateRule.id, transcriberRule.id])
        let midnight = calendar.startOfDay(for: Date(timeIntervalSince1970: Double(t0) / 1000))
        XCTAssertEqual(engine.nextEdge(after: midnight), midnight.addingTimeInterval(3600))
        let database = try RecapDatabase(path: ":memory:")
        let intervals = RuleProcessingIntervals(database: database)
        var previous: [String: Bool] = [:]
        for offset in [0.0, 3600.0, 7200.0] {
            try intervals.evaluate(engine: engine, at: RecordingRuleController.millis(midnight.addingTimeInterval(offset)), previous: &previous)
        }
        try database.queue.read { db in
            let rows = try Row.fetchAll(db, sql: "SELECT * FROM rule_processing_interval ORDER BY priority")
            XCTAssertEqual(rows.count, 2)
            XCTAssertEqual(rows[0]["private_level"] as String, RulePrivateLevel.noCloudAIOrClaude.rawValue)
            XCTAssertEqual(rows[0]["end_time"] as Int64, Int64(RecordingRuleController.millis(midnight.addingTimeInterval(7200))))
            XCTAssertEqual(rows[1]["transcriber"] as String, "parakeet")
            XCTAssertNil(rows[1]["end_time"] as Int64?)
        }
    }

    func testMigrationRoundTripKeepsIntervalsAndBackupSequence() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("rule1-\(UUID().uuidString).sqlite").path
        defer { for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: path + suffix) } }
        do {
            let old = try RecapDatabase(path: path, stopAfter: "cla1-claude-provider")
            XCTAssertFalse(try old.queue.read { try $0.tableExists("rule_processing_interval") })
        }
        do {
            let upgraded = try RecapDatabase(path: path)
            let before = try upgraded.queue.read { try Int64.fetchOne($0, sql: "SELECT value FROM change_seq")! }
            try interval(upgraded, level: .noCloudAIOrClaude)
            XCTAssertGreaterThan(try upgraded.queue.read { try Int64.fetchOne($0, sql: "SELECT value FROM change_seq")! }, before)
        }
        let reopened = try RecapDatabase(path: path)
        XCTAssertEqual(try reopened.queue.read { try RuleProcessingIntervals.policy($0,start:t0,end:t0).privateLevel }, .noCloudAIOrClaude)
    }
    func testPrivateConversationMakesZeroCloudCallsForEveryProviderIncludingBuiltRetries() async throws {
        for provider in ["openrouter", "anthropic", "xai"] {
            for level in RulePrivateLevel.allCases {
                let f = try QueueFixture()
                f.settings = .init(provider: provider, model: provider == "anthropic" ? "claude-opus-5-5" : "fixture", effort: "medium")
                let id = try f.conversation([("Private words",t0,t0+5_000)])
                try interval(f.database, start: t0 + 2_000, end: t0 + 3_000, level: level)
                let http = FakeProcessingHTTP { _,_ in XCTFail("Private conversation reached a cloud adapter"); return (Data(),500,[:]) }
                try await f.transport(http).launch()
                XCTAssertEqual(http.uploads.count, 0); XCTAssertEqual(http.probes.count, 0)
                XCTAssertEqual(try f.jobs(id).first?.error, "Kept private")
                XCTAssertTrue(try XCTUnwrap(f.store.conversations().first).isKeptPrivate)
                XCTAssertEqual(try f.store.conversations().first?.privateLevel, level)
            }
        }
        let f = try QueueFixture(), id = try f.conversation([("Already built",t0,t0+5_000)])
        let prepared = try f.prepare(XCTUnwrap(f.jobs(id).first))
        _ = try f.queue.receive(prepared, .offline, pauses: f.pauses)
        f.now += 60_001
        try interval(f.database)
        let http = FakeProcessingHTTP { _,_ in XCTFail("A built retry leaked"); return (Data(),500,[:]) }
        try await f.transport(http).launch()
        XCTAssertEqual(http.uploads.count,0)
    }
    func testPrivateDayAndWeekJobsNeverPrepare() throws {
        let f = try QueueFixture(), id = try f.conversation([("Private conversation",t0,t0+5_000)])
        try f.extract(id, extraction(items: [XItem(text:"Private item")]))
        try interval(f.database)
        let day = try XCTUnwrap(f.store.conversations().first?.day)
        let week = try XCTUnwrap(RollupScopes.week(ofDay: day, timeZone: f.store.timeZone))
        for key in [day,week] {
            try f.database.queue.write { db in
                try ExtractionJobs.queue(db, kind: RollupScopes.kind(of:key), target:key, rev:1, reason:"stale", settings:f.settings, now:f.now)
            }
        }
        for job in try f.queue.due() where job.kind != "extract" {
            XCTAssertNil(try f.queue.prepare(jobID:job.id,gate:{true}))
            XCTAssertEqual(try f.queue.job(id:job.id)?.error,"Kept private")
        }
    }
    func testPrivateTopicMakesZeroCalls() async throws {
        let f = try QueueFixture(), id = try f.conversation([("Sensitive topic",t0,t0+5_000)])
        try f.extract(id, extraction(threads:[("nt1","Private topic")], items:[XItem(text:"Private fact",thread:"nt1")]))
        let topic = try XCTUnwrap(read(f.database) { try Int64.fetchOne($0,sql:"SELECT thread_id FROM conversation_thread WHERE conversation_id=?",arguments:[id]) })
        try interval(f.database)
        let fake = TopicSummaryTests.Fake()
        let service = TopicSummaryService(database:f.database, defaults:try AccountSettings(database:f.database),client:fake)
        let refreshed = try await service.regenerate(topic:topic)
        XCTAssertFalse(refreshed); XCTAssertTrue(fake.requests.isEmpty)
        XCTAssertEqual(try read(f.database) { try String.fetchOne($0,sql:"SELECT topic_summary FROM thread WHERE id=?",arguments:[topic]) },"Kept private")
    }
    @MainActor func testStrictPrivacyRemovesSnapshotAndAlreadyUploadedMirror() async throws {
        let f = try MirrorUploaderTests.Fixture(); defer { f.uploader.stop() }
        let id = try f.seed()
        await f.uploader.bind(f.session); f.uploader.setEnabled(true)
        let checks = MirrorUploaderTests()
        try await checks.eventually { f.http.wire.requests.recaps.count == 1 && !f.uploader.busy }
        try interval(f.local.database, level:.noCloudAI)
        await f.uploader.refresh()
        try await checks.eventually { !f.uploader.busy }
        // The carrier recap may be re-sent with the new interval in its account sets; it is never withdrawn.
        XCTAssertFalse(f.http.wire.requests.recaps.contains { $0.httpMethod == "DELETE" },"Default privacy permits the owner's Claude mirror")
        try interval(f.local.database, level:.noCloudAIOrClaude)
        let snapshot = try read(f.local.database) { try MirrorDocument.readAll($0,store:f.local.store) }
        XCTAssertNil(snapshot.documents[String(id)]); XCTAssertNil(snapshot.audio[String(id)]); XCTAssertFalse(snapshot.processed.contains(String(id)))
        await f.uploader.refresh()
        try await checks.eventually { f.http.wire.requests.recaps.last?.httpMethod == "DELETE" && !f.uploader.busy }
        XCTAssertEqual(f.http.wire.requests.recaps.filter { $0.httpMethod == "DELETE" }.count,1)
        XCTAssertEqual(f.http.wire.requests.recaps.last?.url?.path,"/v1/mirror/conversations/\(id)")
    }
    func testPrivateConversationUsesLocalAIWithoutWaitingForCloudFailure() async throws {
        let f = try QueueFixture(); f.now = t0 + 300_000
        _ = try f.conversation([("A conversation long enough for extraction",t0,t0+5_000)])
        try interval(f.database)
        let fake = P7FakeExtractor()
        let runner = LocalExtractorRunner(store:f.store,extractors:[fake],pauses:f.pauses,isActive:{true},isOnDeviceOnly:{false},now:{ f.now })
        let applied = await runner.pass()
        XCTAssertEqual(applied,1); XCTAssertEqual(fake.inputs.count,1)
        XCTAssertEqual(try f.count("SELECT count(*) FROM run WHERE origin='device'"),1)
    }
    func testPrivateBatchGenerationIsNeverPrepared() throws {
        let f = try QueueFixture(), id = try f.conversation([("Do not batch me",t0,t0+5_000)])
        try interval(f.database)
        try f.database.queue.write { db in
            try db.execute(sql:"UPDATE job SET route='batch' WHERE target=?",arguments:[String(id)])
            try db.execute(sql:"INSERT INTO batch_submission(name,state,created_at) VALUES('rule1','creating',0)")
            let jobs = try f.queue.prepareBatch(db,submission:db.lastInsertedRowID,settings:nil,now:f.now)
            XCTAssertTrue(jobs.isEmpty)
            XCTAssertEqual(try Int.fetchOne(db,sql:"SELECT count(*) FROM batch_member"),0)
            XCTAssertEqual(try Int.fetchOne(db,sql:"SELECT count(*) FROM job_attempt"),0)
        }
    }
    func testControllerReplaysMissedPrivateClockStretchEvenAfterManualPause() throws {
        final class Target: RulePauseTarget {
            func rulesOpenPause(at time: UInt64) -> CapturePauseInterval? { nil }
            func rulesPause(at time: UInt64, length: CapturePauseLength, heldByCharging: Bool, feedback: Bool) -> Int64? { nil }
            func rulesBookmark(at time: UInt64) -> Bool { false }
            func rulesEnd(at time: UInt64, feedback: Bool) -> Bool { true }
        }
        let db = try RecapDatabase(path:":memory:"), defaults = UserDefaults(suiteName:"rule1-"+UUID().uuidString)!
        let store = RecordingRuleStore(defaults:defaults), clock = ManualScheduler(), target = Target()
        var calendar = Calendar(identifier:.gregorian); calendar.timeZone = TimeZone(secondsFromGMT:0)!
        let midnight = Int64(calendar.startOfDay(for:Date(timeIntervalSince1970:Double(t0)/1000)).timeIntervalSince1970*1000)
        clock.now = UInt64(midnight)
        store.save(.init(trigger:.init(thing:.time(.init(weekdays:Set(1...7),start:60,end:120)),moment:.while),actions:[.keepPrivate(.noCloudAI)]))
        let controller = RecordingRuleController(store:store,target:target,calendarSource:nil,places:nil,scheduler:clock,defaults:defaults,processingIntervals:RuleProcessingIntervals(database:db),calendar:{calendar})
        controller.start()
        clock.tasks.removeAll(); clock.now = UInt64(midnight+3*3_600_000)
        controller.manualAction(at:clock.now)
        controller.check(clock.now)
        try db.queue.read { connection in
            let rows = try Row.fetchAll(connection,sql:"SELECT * FROM rule_processing_interval")
            XCTAssertEqual(rows.count,1)
            XCTAssertEqual(rows.first?["start_time"] as Int64?,midnight+3_600_000)
            XCTAssertEqual(rows.first?["end_time"] as Int64?,midnight+2*3_600_000)
        }
    }

}
