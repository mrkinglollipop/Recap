import XCTest
import GRDB
@testable import Recap

/// TG1: direct tests for the deletion receipt, rather than relying on Ask action plumbing.
final class TG1PeopleDeletionTests: XCTestCase {
    private func people() throws -> (QueueFixture, PeopleTopicsStore, Int64, Int64) {
        let f = try QueueFixture()
        let first = try f.conversation([("Dan owns the receipt", t0, t0 + 2_000)])
        try f.extract(first, extraction(title: "Receipt with Dan", gist: "Dan owns the receipt",
                                        people: [("np1", "Dan")], items: [XItem(text: "Call Dan", person: "np1")]))
        let second = try f.conversation([("Daniel owns another receipt", t0 + 4_000_000, t0 + 4_002_000)])
        try f.extract(second, extraction(title: "Receipt with Daniel", gist: "Daniel owns another receipt",
                                         people: [("np1", "Daniel")], items: [XItem(text: "Call Daniel", person: "np1")]))
        let dan = try XCTUnwrap(try f.rows("SELECT id FROM person WHERE name='Dan'").first?["id"] as Int64?)
        let daniel = try XCTUnwrap(try f.rows("SELECT id FROM person WHERE name='Daniel'").first?["id"] as Int64?)
        return (f, PeopleTopicsStore(database: f.database), dan, daniel)
    }

    func testApplyThenUndoRestoresTheExactDeletionReceipt() throws {
        let (f, store, dan, _) = try people()
        var receipt = try f.database.queue.read { try PeopleTopicsStore.planPersonDeletion($0, id: dan) }
        let before = receipt
        try f.database.queue.write { try store.applyPersonDeletion($0, plan: &receipt) }
        XCTAssertEqual(try f.count("SELECT count(*) FROM person WHERE id=?", [dan]), 0)
        try f.database.queue.write { try store.undoPersonDeletion($0, plan: receipt) }
        XCTAssertEqual(try f.database.queue.read { try PeopleTopicsStore.planPersonDeletion($0, id: dan) }, before)
        XCTAssertTrue(try f.rows("PRAGMA foreign_key_check").isEmpty)
    }

    /// Cloud stage 1: deleting a person queues a forget of each enrollment recording for the Recap server; Undo withdraws
    /// one not sent yet. A forget already sent stays sent (the server then lacks that enrollment until it is re-recorded).
    func testUndoWithdrawsTheUnsentEnrollmentForgetsTheDeletionQueued() throws {
        for sent in [false, true] {
            let (f, store, dan, _) = try people()
            var vector = [Float](repeating: 0, count: 256); vector[0] = 1
            try f.write { db in
                try db.execute(sql: "INSERT INTO voice_profile(person_id,created_at,updated_at) VALUES(?,1,1)", arguments: [dan])
                try db.execute(sql: """
                    INSERT INTO voice_sample(profile_id,kind,embedding,weight,created_at,enrollment_id,enrollment_hash,audio_pcm,sample_seconds,recorded_start,recorded_end)
                    VALUES(?,'tagged',?,40,7,'enroll-dan','hash',?,10,1000,11000)
                    """, arguments: [db.lastInsertedRowID, VoiceMath.encode(vector), Data(repeating: 7, count: 320_000)])
            }
            var receipt = try f.database.queue.read { try PeopleTopicsStore.planPersonDeletion($0, id: dan) }
            try f.database.queue.write { try store.applyPersonDeletion($0, plan: &receipt) }
            XCTAssertEqual(try f.count("SELECT count(*) FROM server_forget_outbox WHERE segment_uid='enrollment:enroll-dan'"), 1,
                           "the deleted recording is owed to the server as a forget")
            if sent { try f.write { try $0.execute(sql: "UPDATE server_forget_outbox SET sent_state='pending'") } }

            try f.database.queue.write { try store.undoPersonDeletion($0, plan: receipt) }
            XCTAssertEqual(try f.count("SELECT count(*) FROM voice_sample WHERE enrollment_id='enroll-dan'"), 1, "the recording is back")
            XCTAssertEqual(try f.count("SELECT count(*) FROM server_forget_outbox WHERE segment_uid='enrollment:enroll-dan'"), sent ? 1 : 0,
                           sent ? "a forget already sent stays" : "the unsent forget is withdrawn")
        }
    }

    func testSharedNameCollisionNeverPlansAnotherPersonsRows() throws {
        let (f, store, dan, daniel) = try people()
        try f.write { try $0.execute(sql: "UPDATE person SET name='Dan' WHERE id=?", arguments: [daniel]) }
        let otherLinks = try f.rows("SELECT conversation_id FROM conversation_person WHERE person_id=?", [daniel]).map { $0["conversation_id"] as Int64 }
        var receipt = try f.database.queue.read { try PeopleTopicsStore.planPersonDeletion($0, id: dan) }
        XCTAssertEqual(receipt.nameConflicts["dan"], [daniel])
        try f.database.queue.write { try store.applyPersonDeletion($0, plan: &receipt) }
        XCTAssertEqual(try f.rows("SELECT conversation_id FROM conversation_person WHERE person_id=?", [daniel]).map { $0["conversation_id"] as Int64 }, otherLinks)
        XCTAssertEqual(try f.count("SELECT count(*) FROM person WHERE id=?", [daniel]), 1)
    }

    func testUndoRejectsANewNameConflictWithoutPartialRestoration() throws {
        let (f, store, dan, _) = try people()
        var receipt = try f.database.queue.read { try PeopleTopicsStore.planPersonDeletion($0, id: dan) }
        try f.database.queue.write { try store.applyPersonDeletion($0, plan: &receipt) }
        try f.write { try $0.execute(sql: "INSERT INTO person(name,owner_named) VALUES('Dan',1)") }
        XCTAssertThrowsError(try f.database.queue.write { try store.undoPersonDeletion($0, plan: receipt) })
        XCTAssertEqual(try f.count("SELECT count(*) FROM person WHERE id=?", [dan]), 0)
        XCTAssertEqual(try f.count("SELECT count(*) FROM person WHERE name='Dan'"), 1)
    }
}

/// TG1: money gates are intentionally strict and fail closed.
final class TG1SpendEdgeTests: XCTestCase {
    func testOverUsesStrictBoundaryFailsClosedAndHonorsNoLimit() throws {
        let db = try RecapDatabase(path: ":memory:")
        let zone = TimeZone(secondsFromGMT: 0)!
        try db.queue.write { database in
            try database.execute(sql: "INSERT INTO ask_attempt(provider,model,started_at,ended_at,outcome,cost_microusd,cost_source) VALUES('xai','m',1000,1001,'ok',700,'provider')")
        }
        try db.queue.read { database in
            XCTAssertFalse(try SpendLedger.over(database, now: 1_000, timeZone: zone, threshold: 1_000, reserved: 300))
            XCTAssertTrue(try SpendLedger.over(database, now: 1_000, timeZone: zone, threshold: 999, reserved: 300))
            XCTAssertTrue(try SpendLedger.over(database, now: 1_000, timeZone: zone, threshold: 1_000, reserved: nil))
            XCTAssertFalse(try SpendLedger.over(database, now: 1_000, timeZone: zone, threshold: SpendThreshold.noLimit, reserved: nil))
        }
    }

    func testMonthBoundsUseTheRequestedNonUTCCalendarMonth() throws {
        let zone = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = zone
        let now = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 11, day: 14, hour: 12)))
        let bounds = SpendLedger.monthBounds(now: Int64(now.timeIntervalSince1970 * 1_000), timeZone: zone)
        XCTAssertEqual(Date(timeIntervalSince1970: Double(bounds.start) / 1_000), calendar.date(from: DateComponents(year: 2026, month: 11, day: 1)))
        XCTAssertEqual(Date(timeIntervalSince1970: Double(bounds.end) / 1_000), calendar.date(from: DateComponents(year: 2026, month: 12, day: 1)))
    }

    func testSweepIsIdempotentAndOnlyTouchesUntouchedReplacements() async throws {
        let f = try BatchFixture()
        let held = try f.batchConversation("untouched", at: 1_000, reason: "transcript_replaced")
        let ordinary = try f.batchConversation("new", at: 4_000_000)
        let first = try f.write { try SpendHolds.sweep($0, over: true, now: f.q.now) }
        let second = try f.write { try SpendHolds.sweep($0, over: true, now: f.q.now + 1) }
        XCTAssertEqual(first.held, 1); XCTAssertEqual(second.held, 0)
        XCTAssertEqual(try f.jobState(held), "held"); XCTAssertEqual(try f.jobState(ordinary), "queued")
        let released = try f.write { try SpendHolds.sweep($0, over: false, now: f.q.now + 2) }
        let releasedAgain = try f.write { try SpendHolds.sweep($0, over: false, now: f.q.now + 3) }
        XCTAssertEqual(released.released, 1); XCTAssertEqual(releasedAgain.released, 0)
        XCTAssertEqual(try f.jobState(held), "queued")
    }
}
