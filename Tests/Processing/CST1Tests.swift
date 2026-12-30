import XCTest
import GRDB
@testable import Recap

final class CST1Tests: XCTestCase {
    func testCOST1ContractBumpsAndOpeningOldRecapsDoNotBuyExtractionWithoutTranscriptChanges() throws {
        for column in ["prompt_version", "schema_version"] {
            let f = try QueueFixture()
            let old = try f.conversation([("Old deck discussion", t0, t0 + 10_000)])
            try f.extract(old, extraction(items: []))
            let recent = try f.conversation([("Recent garden discussion", t0 + 9 * 86_400_000, t0 + 9 * 86_400_000 + 10_000)])
            try f.extract(recent, extraction(items: []))
            f.now = t0 + 10 * 86_400_000
            try f.write { db in
                try db.execute(sql: "UPDATE job SET job_key='previous-contract-' || id,generation='previous-contract-' || id")
                try db.execute(sql: "UPDATE run SET \(column)=0")
            }
            let before = try f.jobs(old).count
            XCTAssertEqual(try f.queue.replaceGenerations(settings: f.settings), 0)
            XCTAssertEqual(try f.jobs(old).count, before, "a version bump alone must not re-extract archive history")
            XCTAssertTrue(try f.desired(recent).isEmpty)
            XCTAssertEqual(try f.queue.replaceGenerations(settings: f.settings), 0)
            XCTAssertFalse(try f.database.queue.write { try ProcessingQueue.refreshContract($0, conversation: old, settings: f.settings, now: f.now) })
            XCTAssertTrue(try f.desired(old).isEmpty)
            // The owner can still explicitly request an upgrade under the new contract.
            try f.write { db in
                let context = ImproveContext(settings: f.settings, threshold: 50_000_000, timeZone: .current, batchUsable: false)
                let plan = try Improve.plan(db, scope: .conversation(old), context: context, now: f.now, force: true)
                XCTAssertEqual(plan.extractCount, 1)
                try Improve.queue(db, plan: plan, confirmations: [], context: context, now: f.now, force: true)
            }
            XCTAssertEqual(try f.desired(old).count, 1)
            try f.extract(old, extraction(items: []))
            XCTAssertTrue(try f.desired(old).isEmpty)
        }
    }

    func testOldQueuedContractOnlyWorkRetiresButExplicitImproveStillRuns() throws {
        let f = try QueueFixture(), id = try f.conversation([("An old recording", t0, t0 + 10_000)])
        try f.extract(id, extraction(items: []))
        f.now = t0 + 30 * 86_400_000
        var outdated = f.settings; outdated.promptVersion -= 1
        let revision = try XCTUnwrap(f.jobs(id).first?.inputRev)
        try f.write { try ExtractionJobs.queue($0, target: String(id), rev: revision, reason: "stale", settings: outdated, now: f.now, contractRefresh: true) }
        XCTAssertEqual(try f.queue.replaceGenerations(settings: f.settings), 0)
        XCTAssertTrue(try f.desired(id).isEmpty)
        // An owner Improve is explicit, even for a thirty-day-old conversation.
        try f.write { db in
            try db.execute(sql: "UPDATE job SET state='superseded',desired=0 WHERE target=?", arguments: [String(id)])
            // A contract bump is not offered automatically; an explicit owner redo can force it.
            try db.execute(sql: "UPDATE run SET prompt_version=prompt_version-1 WHERE target=?", arguments: [String(id)])
            let context = ImproveContext(settings: f.settings, threshold: 50_000_000, timeZone: .current, batchUsable: false)
            let plan = try Improve.plan(db, scope: .conversation(id), context: context, now: f.now, force: true)
            try Improve.queue(db, plan: plan, confirmations: [], context: context, now: f.now, force: true)
        }
        XCTAssertEqual(try f.desired(id).count, 1)
    }

    func testSpendKindsUseLocalDayMonthAndIncludeAllBillableCallsOnce() throws {
        let f = try QueueFixture(), id = try f.conversation([("A discussion", t0, t0 + 10_000)])
        let zone = TimeZone(identifier: "America/New_York")!
        let stamp = Int64(ISO8601DateFormatter().date(from: "2026-11-13T05:30:00Z")!.timeIntervalSince1970 * 1000)
        let job = try XCTUnwrap(f.jobs(id).first)
        try f.write { db in
            try db.execute(sql: "UPDATE job SET provider='openrouter' WHERE id=?", arguments: [job.id])
            for (at, cost) in [(stamp, 111), (stamp - 3_600_000, 222), (stamp - 40 * 86_400_000, 999)] {
                try db.execute(sql: "INSERT INTO job_attempt(job_id,started_at,cost_microusd,cost_source) VALUES(?,?,?,'provider')", arguments: [job.id, at, cost])
            }
            try db.execute(sql: "INSERT INTO topic_summary_attempt(started_at,model,revision,cost_microusd,cost_source,response_id) VALUES(?,'fake',0,333,'provider','topic-id')", arguments: [stamp])
            try db.execute(sql: "INSERT INTO transcription_attempt(started_at,model,cost_microusd,cost_source,response_id) VALUES(?,'fake',444,'provider','audio-id')", arguments: [stamp])
            try db.execute(sql: "INSERT INTO transcription_attempt(started_at,model) VALUES(?,'fake')", arguments: [stamp])
            try db.execute(sql: "INSERT INTO ask_attempt(started_at,provider,model,cost_microusd,cost_source) VALUES(?,'openrouter','fake',555,'provider')", arguments: [stamp])
            let kinds = try SpendLedger.byKind(db, now: stamp, timeZone: zone)
            XCTAssertEqual(kinds.map(\.id), ["Extraction", "Summaries", "Ask", "Transcription"])
            XCTAssertEqual(kinds.map(\.today), [111,333,555,444])
            XCTAssertEqual(kinds.map(\.month), [333,333,555,444])
            XCTAssertEqual(kinds.map(\.unknown), [0,0,0,1])
            XCTAssertEqual(try SpendLedger.total(db, now: stamp, timeZone: zone), 1665)
            let month = try SpendLedger.month(db, now: stamp, timeZone: zone, batchUsable: false)
            XCTAssertEqual(month.totalMicroUSD, 1665)
            XCTAssertEqual(month.unknownCost, 1)
            // The unreported transcription is estimated at that kind's average known cost, never added to the total.
            XCTAssertEqual(kinds.map(\.unreported), [0,0,0,444])
            XCTAssertEqual(month.unreportedMicroUSD, 444)
            XCTAssertEqual(month.unreportedEstimated, 1)
        }
    }
}


extension CST1Tests {
    func testCOST1OldFallbackFailureDoesNotRestartOnContractBumpOrOpen() throws {
        let f = try QueueFixture(), id = try f.conversation([("Old fallback recording", t0, t0 + 10_000)])
        try f.extract(id, extraction(items: []))
        f.now = t0 + 30 * 86_400_000
        let old = try XCTUnwrap(f.jobs(id).first)
        try f.write { db in
            try db.execute(sql: "UPDATE run SET origin='device' WHERE target=?", arguments: [String(id)])
            try db.execute(sql: "UPDATE job SET job_key='old-cloud-contract',generation='old-cloud-contract',prompt_version=0,state='failed',error='offline' WHERE id=?", arguments: [old.id])
        }
        XCTAssertEqual(try f.queue.replaceGenerations(settings: f.settings), 0)
        XCTAssertEqual(try LocalExtractorRunner.redoSweep(database: f.database, settings: f.settings, now: f.now), 0)
        XCTAssertTrue(try f.desired(id).isEmpty)
        XCTAssertFalse(try f.database.queue.write { try ProcessingQueue.refreshContract($0, conversation: id, settings: f.settings, now: f.now) })
        XCTAssertTrue(try f.desired(id).isEmpty)
    }
}
