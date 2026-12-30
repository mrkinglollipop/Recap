import XCTest
import GRDB
@testable import Recap

final class COST1Tests: XCTestCase {
    func testTodayIncludesClaudeAndEveryProviderAtLocalMidnightWithCountsAndCauses() throws {
        let f = try QueueFixture(), id = try f.conversation([("Words", t0, t0 + 10_000)])
        let job = try XCTUnwrap(f.jobs(id).first)
        let stamp = Int64(ISO8601DateFormatter().date(from: "2026-11-14T05:30:00Z")!.timeIntervalSince1970 * 1000)
        try f.write { db in
            try db.execute(sql: "UPDATE job SET provider='anthropic',reason='transcript_replaced' WHERE id=?", arguments: [job.id])
            try db.execute(sql: "INSERT INTO setting(key,value) VALUES(?,'1')", arguments: ["cost1.voice_edit." + job.generation])
            for provider in ["anthropic", "xai", "openrouter", "future-provider"] {
                try db.execute(sql: "INSERT INTO job_attempt(job_id,started_at,cost_microusd,cost_source,paid_provider) VALUES(?,?,36000,'price_table',?)", arguments: [job.id, stamp, provider])
            }
            // Yesterday locally, still today UTC. The month includes it; Today must not.
            try db.execute(sql: "INSERT INTO job_attempt(job_id,started_at,cost_microusd,cost_source) VALUES(?,?,100,'provider')", arguments: [job.id, stamp - 3_600_000])
            try db.execute(sql: "INSERT INTO topic_summary_attempt(started_at,model,revision,provider,cost_microusd,cost_source) VALUES(?,'claude-opus-5-5',1,'anthropic',200,'provider')", arguments: [stamp])
            try db.execute(sql: "INSERT INTO ask_attempt(started_at,provider,model,cost_microusd,cost_source) VALUES(?,'anthropic','claude-opus-5-5',300,'provider')", arguments: [stamp])
            try db.execute(sql: "INSERT INTO transcription_attempt(started_at,model,cost_microusd,cost_source) VALUES(?,'cloud',400,'provider')", arguments: [stamp])
            try db.execute(sql: "INSERT INTO setting(key,value) VALUES(?,'1')", arguments: ["cost1.transcription.retry." + String(db.lastInsertedRowID)])
            let kinds = try SpendLedger.byKind(db, now: stamp, timeZone: TimeZone(identifier: "America/New_York")!)
            XCTAssertEqual(kinds.map(\.today), [144_000, 200, 300, 400])
            XCTAssertEqual(kinds.map(\.todayCalls), [4,1,1,1])
            XCTAssertEqual(kinds.first?.voiceEditCalls, 4)
            XCTAssertEqual(kinds.last?.retryCalls, 1)
            XCTAssertTrue(kinds.first!.todayDetail.contains("after voice edits"))
            XCTAssertTrue(kinds.last!.todayDetail.contains("retries"))
            let month = try SpendLedger.month(db, now: stamp, timeZone: TimeZone(identifier: "America/New_York")!, batchUsable: false)
            XCTAssertEqual(month.totalMicroUSD, kinds.reduce(0) { $0 + $1.month })
            XCTAssertEqual(month.totalMicroUSD, try SpendLedger.total(db, now: stamp, timeZone: TimeZone(identifier: "America/New_York")!))
        }
    }

    func testRenameThirtyConversationsQueuesNoPaidExtractionAndDoesNotChangeRevisions() throws {
        let k = try NonPersonVoiceTests.Kit()
        var ids: [Int64] = []
        for n in 0..<30 { ids.append(try k.add(t0 + Int64(n) * 3_600_000)) }
        let tag = try k.voices.assign(k.speaker(ids[0]), toNewPersonNamed: "Alex")
        try k.f.write { try $0.execute(sql: "DELETE FROM job_attempt; DELETE FROM job_input; DELETE FROM job") }
        let before = try k.f.rows("SELECT transcript_rev FROM conversation ORDER BY id")
        try PeopleTopicsStore(database: k.f.database).renamePerson(id: tag.personID, to: "Alexandra")
        XCTAssertEqual(try k.f.count("SELECT count(*) FROM job"), 0)
        XCTAssertEqual(try k.f.rows("SELECT transcript_rev FROM conversation ORDER BY id"), before)
        XCTAssertEqual(try k.voices.speakers(conversationID: ids[29]).first?.personName, "Alexandra")
    }

    func testDirectReassignmentCoalescesAndRematchSideEffectsNeverBuyJobs() throws {
        let k = try NonPersonVoiceTests.Kit()
        let one = try k.add(t0), two = try k.add(t0 + 3_600_000)
        let oneBefore = try k.f.desired(one).filter { $0.reason != "new" }.map(\.id)
        let named = try k.voices.assign(k.speaker(one), toNewPersonNamed: "Alex")
        XCTAssertEqual(try k.f.count("SELECT count(*) FROM job WHERE reason='transcript_replaced' AND desired=1 AND state='queued'"), 0, "v2 step 9: direct voice reassignment buys no recap job")
        XCTAssertEqual(try k.f.count("SELECT count(*) FROM job WHERE reason='transcript_replaced' AND target='\(two)'"), 0)
        k.f.now += 60_000
        _ = try k.voices.assign(k.speaker(one), toNewPersonNamed: "Sam")
        XCTAssertEqual(try k.f.desired(one).filter { $0.reason != "new" }.map(\.id), oneBefore, "v2 step 9: correction also buys no recap job")
        k.f.now += 300_000
        XCTAssertTrue(try k.f.queue.due().filter { $0.reason != "new" }.isEmpty)
        k.f.now += 1_000
        _ = try k.voices.assign(k.speaker(one), to: named.personID)
        XCTAssertEqual(try k.f.desired(one).filter { $0.reason != "new" }.map(\.id), oneBefore, "v2 step 9: reassignment remains local")
        k.f.now += 300_000
        XCTAssertEqual(try k.f.count("SELECT count(*) FROM job_attempt"), 0)
    }

    func testTenRelaunchesAndForegroundsWithCurrentLibraryQueueNoPaidWork() async throws {
        let f = try QueueFixture(onDisk: true), id = try f.conversation([("A completed conversation", t0, t0 + 10_000)])
        try f.extract(id, extraction(title: "Deck", gist: "The deck is ready", items: []))
        let fake = TopicSummaryTests.Fake()
        let topic = try PeopleTopicsStore(database: f.database).createTopic(title: "Deck")
        let initial = TopicSummaryService(database: f.database, defaults: try AccountSettings(database: f.database), client: fake, now: { f.now })
        try await initial.regenerate(topic: topic)
        fake.requests = []
        // Both day/week rollups have already consumed their current input revisions.
        try f.write { db in
            let run = try Int64.fetchOne(db, sql: "SELECT run_id FROM conversation WHERE id=?", arguments: [id])!
            for row in try Row.fetchAll(db, sql: "SELECT scope_key,rev FROM rollup_input") {
                let key: String = row["scope_key"]
                try db.execute(sql: "INSERT OR REPLACE INTO summary(scope,scope_key,input_rev,run_id,body) VALUES(?,?,?,?,?)", arguments: [RollupScopes.kind(of: key), key, row["rev"] as Int64, run, "{}"])
            }
        }
        // No summaries or rollup revision changed. Recreate each automatic service on every pass.
        let before = try f.count("SELECT count(*) FROM job_attempt")
        for _ in 0..<10 {
            try f.reopen()
            let service = TopicSummaryService(database: f.database, defaults: try AccountSettings(database: f.database), client: fake, now: { f.now })
            await service.refreshPending(); await service.refreshPending()
            XCTAssertEqual(try f.queue.replaceGenerations(settings: f.settings), 0)
            XCTAssertEqual(try RollupScheduler(queue: f.queue, settings: { f.settings }, now: { f.now }).pass(), 0)
            XCTAssertTrue(try f.queue.due().isEmpty)
        }
        XCTAssertTrue(fake.requests.isEmpty)
        XCTAssertEqual(try f.count("SELECT count(*) FROM job_attempt"), before)
    }
}

extension COST1Tests {
    func testUntouchedLegacyVoiceWaveRetiresButRealReplacementBatchStays() throws {
        let f = try QueueFixture(), one = try f.conversation([("One",t0,t0 + 10_000)]), two = try f.conversation([("Two",t0 + 3_600_000,t0 + 3_610_000)])
        XCTAssertNotEqual(one, two)
        try f.write { db in
            try db.execute(sql: "UPDATE job SET reason='transcript_replaced',route='live',next_attempt_at=updated_at+120000 WHERE target=?", arguments: [String(one)])
            try db.execute(sql: "UPDATE job SET reason='transcript_replaced',route='batch',next_attempt_at=0 WHERE target=?", arguments: [String(two)])
        }
        _ = try f.queue.replaceGenerations(settings: f.settings)
        XCTAssertTrue(try f.desired(one).isEmpty)
        XCTAssertEqual(try f.desired(two).count, 1)
        XCTAssertEqual(try f.count("SELECT count(*) FROM job_attempt"), 0)
    }
}

extension COST1Tests {
    func testIdentityUndoInvalidatesInFlightPaidReplyWithoutRematchFanout() throws {
        let k = try NonPersonVoiceTests.Kit(), one = try k.add(t0), two = try k.add(t0 + 3_600_000)
        let oneBefore = try k.f.desired(one).filter { $0.reason != "new" }.map(\.id)
        let change = try k.voices.assign(k.speaker(one), toNewPersonNamed: "Dan")
        XCTAssertEqual(try k.f.desired(one).filter { $0.reason != "new" }.map(\.id), oneBefore, "v2 step 9: identity assignment queues no automatic extraction")
        try k.voices.undo(change)
        XCTAssertEqual(try k.f.desired(one).filter { $0.reason != "new" }.map(\.id), oneBefore, "v2 step 9: identity undo queues no automatic extraction")
        XCTAssertTrue(try k.f.desired(two).filter { $0.reason == "transcript_replaced" }.isEmpty)
        XCTAssertEqual(try k.f.count("SELECT count(*) FROM summary WHERE scope='conversation' AND scope_key='\(one)'"), 0, "An undone identity's late paid reply cannot apply")
    }
}

extension COST1Tests {
    /// Ask's "that voice is Sam" widens the tag to unnamed turns of the same voice cluster in other
    /// conversations. Only the conversation the owner corrected may buy an extraction.
    func testAskVoiceCorrectionClusterWideningBuysOnlyTheEditedConversation() throws {
        let k = try NonPersonVoiceTests.Kit()
        let one = try k.add(t0), two = try k.add(t0 + 3_600_000, axis: 1)
        let first = try k.speaker(one).turnIDs
        try k.f.write { db in
            try db.execute(sql: "INSERT INTO person(name,owner_named) VALUES('Dan',1),('Sam',1)")
            try db.execute(sql: "UPDATE speaker_turn SET voice_cluster=77")
            try db.execute(sql: "UPDATE speaker_turn SET person_id=(SELECT id FROM person WHERE name='Dan'),assignment='auto',confidence=0.8 WHERE id IN (SELECT value FROM json_each(?))",
                           arguments: [String(decoding: try JSONEncoder().encode(first), as: UTF8.self)])
            try db.execute(sql: "DELETE FROM job_attempt; DELETE FROM job_input; DELETE FROM job")
        }
        let dan = try XCTUnwrap(try k.f.database.queue.read { try Int64.fetchOne($0, sql: "SELECT id FROM person WHERE name='Dan'") })
        let sam = try XCTUnwrap(try k.f.database.queue.read { try Int64.fetchOne($0, sql: "SELECT id FROM person WHERE name='Sam'") })
        let speaker = try k.speaker(one)
        XCTAssertEqual(speaker.personID, dan)
        XCTAssertEqual(try k.speaker(two).personID, nil, "the other conversation's turn is unnamed in the same cluster")
        try k.f.write { db in _ = try k.voices.assignForAsk(db, speaker, personID: sam, name: nil, reject: false) }
        XCTAssertNil(try k.speaker(two).personID, "PPL3: an owner correction reaches only the selected turns, never other cluster members")
        XCTAssertEqual(try k.f.count("SELECT count(*) FROM job WHERE reason='transcript_replaced' AND target='\(one)'"), 0, "v2 step 9: Ask voice correction buys no automatic recap extraction")
        XCTAssertEqual(try k.f.count("SELECT count(*) FROM job WHERE reason='transcript_replaced' AND target='\(two)'"), 0,
                       "a cluster side effect in another conversation never buys a paid extraction")
    }
}
