import XCTest
import GRDB
@testable import Recap

final class DB1TransactionTests: XCTestCase {
    /// VT1: the edit runs once, live, with no private copy of the database, and gives exactly the in-place result.
    func test100kEditRunsOnceAndExactlyMatchesTheInPlaceResult() throws {
        let f = try AskPeopleActionsTests.Fixture(named: true)
        let seeded = try DB1Seed.seed(f)
        let store = SpeakerStore(database: f.db, now: { t0 }); store.processingEnabled = { false }
        let speaker = try XCTUnwrap(try store.speakers(conversationID: seeded.conversations[400]).first { $0.personID == nil })
        let target = seeded.people[3]
        let before = try f.state()
        var expected: PeopleVoiceActionState!, expectedConversations: [Row] = [], expectedUndo: VoiceReviewUndo!
        var baseline: TimeInterval = 0
        // int2: the oracle is the same operation run in place on the live connection (pre-DB1 path), rolled back.
        // PPL3 changed the matcher and COST1 the refresh rule after DB1 froze its inline copy of the old code.
        try f.db.queue.writeWithoutTransaction { db in
            let start = CFAbsoluteTimeGetCurrent()
            try db.inTransaction {
                expectedUndo = try store.changingLabels(db, paidTurnIDs: speaker.turnIDs) {
                    let oldReview = try VoiceReviewUndo.capture(db)
                    let (whole, samples) = try store.clusterTag(db, speaker, for: target)
                    try store.tag(db, turnIDs: whole.turnIDs, as: target, samples: samples.map(Set.init))
                    try store.rematch(db)
                    return VoiceReviewUndo.difference(oldReview, try VoiceReviewUndo.capture(db))
                }
                baseline = CFAbsoluteTimeGetCurrent() - start
                expected = try .capture(db)
                expectedConversations = try Row.fetchAll(db, sql: "SELECT * FROM conversation ORDER BY id")
                return .rollback
            }
        }
        var timings: [VoiceEditTransaction.Timing] = []
        let undo = try VoiceEditTransaction.run(database: f.db, timing: { timings.append($0) }) { db in
            try store.changingLabels(db, paidTurnIDs: speaker.turnIDs) {
                let oldReview = try VoiceReviewUndo.capture(db)
                let (whole, samples) = try store.clusterTag(db, speaker, for: target)
                try store.tag(db, turnIDs: whole.turnIDs, as: target, samples: samples.map(Set.init))
                try store.rematch(db)
                return VoiceReviewUndo.difference(oldReview, try VoiceReviewUndo.capture(db))
            }
        }
        print("VT1 100k voice edit: in place \(baseline) s; run \(timings.map(\.write).max() ?? .infinity) s")
        XCTAssertEqual(undo, expectedUndo, "Exact toast Undo, including confidences and pruned samples")
        XCTAssertEqual(try f.state(), expected, "All voice/person/sample/rejection/reference bytes match")
        XCTAssertEqual(try f.db.queue.read { try Row.fetchAll($0, sql: "SELECT * FROM conversation ORDER BY id") }, expectedConversations, "Same label refresh decisions and revisions")
        XCTAssertEqual(timings.count, 1)
        XCTAssertNotEqual(before, expected)
    }
    /// db1-audit, VT1: while the pendant records, diarization commits new turns every batch. The owner's edit
    /// runs exactly once (DB1's snapshot plans restarted on each commit, copying the database each time), and
    /// every recorded batch is kept.
    func testContinuousDiarizationCommitsCannotStarveTheEdit() throws {
        let f = try AskPeopleActionsTests.Fixture(named: false)
        let live = try f.db.queue.writeWithoutTransaction { $0.sqliteConnection }
        let segment = try f.db.queue.read { try XCTUnwrap(Int64.fetchOne($0, sql: "SELECT segment_id FROM speaker_turn WHERE id=?", arguments: [f.turn])) }
        var vector = [Float](repeating: 0, count: 256); vector[1] = 1
        var attempts = 0, recorded = 0
        try VoiceEditTransaction.run(database: f.db) { db in
            attempts += 1
            try f.voices.changingLabels(db) {
                try f.voices.tag(db, turnIDs: [f.turn], as: f.jen)
                try f.voices.rematch(db)
            }
            // A plan on a private copy would let a diarized batch commit meanwhile. The live edit has no such copy.
            if db.sqliteConnection != live, attempts < 20 {
                let start = t0 + 12_000 + Int64(attempts) * 6_000
                try f.voices.commit(segmentID: segment, batchStart: start, turns: [.init(start: start, end: start + 6_000, label: "S1", embedding: vector, loudness: -20)],
                                    through: start + 6_000, expectedForgetRevision: 0)
                recorded += 1
            }
        }
        XCTAssertEqual(attempts, 1, "The owner's edit ran \(attempts) times while recording continued")
        XCTAssertEqual(try f.voices.speakers(conversationID: f.conversation).first { $0.turnIDs.contains(f.turn) }?.personID, f.jen)
        XCTAssertEqual(try f.db.queue.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM speaker_turn WHERE segment_id=?", arguments: [segment]) }, 1 + recorded,
                       "Every recorded batch is kept")
        XCTAssertEqual(try f.db.queue.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM sqlite_temp_master WHERE name LIKE 'db1_%'") }, 0)
    }
    func testReplayPreservesUpsertsReplacesCascadesAndChangeCounter() throws {
        let f = try AskPeopleActionsTests.Fixture(named: true)
        var expected: PeopleVoiceActionState!, sequence: Int64 = 0
        try VoiceEditTransaction.run(database: f.db) { db in
            // UPSERT reaches the same identity repeatedly; an outer conflict policy must
            // never make the temporary tracker's key insert reject the owner's edit.
            for _ in 0..<2 {
                try db.execute(sql: "INSERT INTO setting(key,value) VALUES(?,'off') ON CONFLICT(key) DO UPDATE SET value=excluded.value", arguments: [SpeakerStore.ownerLearningKey])
            }
            try db.execute(sql: "INSERT OR REPLACE INTO setting(key,value) VALUES(?,'on')", arguments: [SpeakerStore.ownerLearningKey])
            try db.execute(sql: "UPDATE person SET name='Temporary' WHERE id=?", arguments: [f.jen])
            try db.execute(sql: "UPDATE person SET name='Jen' WHERE id=?", arguments: [f.jen])
            try db.execute(sql: "INSERT INTO person(name) VALUES('Transient')")
            try db.execute(sql: "DELETE FROM person WHERE name='Transient'")
            try db.execute(sql: "DELETE FROM person WHERE id=?", arguments: [f.dan])
            expected = try .capture(db)
            sequence = try Int64.fetchOne(db, sql: "SELECT value FROM change_seq WHERE id=1")!
        }
        XCTAssertEqual(try f.state(), expected)
        XCTAssertEqual(try f.db.queue.read { try Int64.fetchOne($0, sql: "SELECT value FROM change_seq WHERE id=1") }, sequence)
        XCTAssertTrue(try f.db.queue.read { try Row.fetchAll($0, sql: "PRAGMA foreign_key_check").isEmpty })
        XCTAssertEqual(try f.db.queue.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM sqlite_temp_master WHERE name LIKE 'db1_%'") }, 0)
    }
    func testThrownPreparationDoesNotWriteAnything() throws {
        let f = try AskPeopleActionsTests.Fixture(named: true), before = try f.state()
        XCTAssertThrowsError(try VoiceEditTransaction.run(database: f.db) { db in
            try db.execute(sql: "UPDATE person SET name='Discarded' WHERE id=?", arguments: [f.dan])
            throw AskActionError.badArguments
        })
        XCTAssertEqual(try f.state(), before)
    }
}
