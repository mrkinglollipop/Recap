import XCTest
import GRDB
@testable import Recap

/// PRF1 slice 5: the connector's typed profile corrections apply on the phone through the person page's own
/// profile operations, with the same exact Undo, and refuse a fact that changed since Claude read the mirror.
final class ClaudeProfileEditsTests: XCTestCase {
    private typealias Fixture = ClaudeEditsTests.Fixture

    private struct People {
        let nora: Int64
        let dan: Int64
        let coffee: ProfileStore.Fact
    }

    /// Nora with a learned coffee detail from the fixture's conversation, and Dan.
    @MainActor private func people(_ f: Fixture) throws -> People {
        let database = f.local.storage.database, conversation = f.cid
        let ids = try database.queue.write { db -> [Int64] in
            try db.execute(sql: "INSERT INTO person(name,owner_named) VALUES('Nora',1)")
            let nora = db.lastInsertedRowID
            try db.execute(sql: "INSERT INTO person(name,owner_named) VALUES('Dan',1)")
            let dan = db.lastInsertedRowID
            let rev = try Int64.fetchOne(db, sql: "SELECT transcript_rev FROM conversation WHERE id=?", arguments: [conversation]) ?? 0
            let source = ProfileStore.Source(conversationID: conversation, transcriptRev: rev, segmentID: nil, start: nil, end: nil,
                                             lineKey: "line-1", sentence: "Oat milk, please.", speakerLabel: "Nora")
            _ = try ProfileStore(database: database).applyLearned(db, conversationID: conversation, transcriptRev: rev, candidates: [
                ProfileStore.Candidate(personID: nora, field: "coffee", displayValue: "Oat milk", normalizedValue: nil, unit: nil,
                                       observedOn: nil, observedPrecision: nil, source: source)])
            return [nora, dan]
        }
        let coffee = try XCTUnwrap(try ProfileStore(database: database).facts(person: ids[0]).first)
        return People(nora: ids[0], dan: ids[1], coffee: coffee)
    }

    @MainActor private func deliver(_ f: Fixture, person: Int64, _ edit: ClaudeFeedProfileEdit, base: Int64? = nil, id: Int64 = 10) async throws -> (state: String, reason: String?) {
        var p = ClaudeFeedPayload(by: "Claude")
        p.id = String(person); p.profile = edit; p.base_revision = base
        _ = await f.deliver("update_person", p, id: id)
        return try XCTUnwrap(try f.applier.store.outcome(account: f.session.accountID, id: id))
    }

    @MainActor private func values(_ f: Fixture, _ person: Int64) throws -> [String] {
        try ProfileStore(database: f.local.storage.database).facts(person: person).map(\.displayValue).sorted()
    }

    @MainActor private func profileRows(_ f: Fixture) throws -> [[Row]] {
        try ["profile_fact", "profile_fact_evidence", "profile_owner_rule"].map { try f.rows("SELECT * FROM \($0) ORDER BY id") }
    }

    @MainActor func testEditAppliesAsTheOwnersCorrectionAndUndoRestoresExactly() async throws {
        let f = try Fixture(); try await f.seed()
        let w = try people(f)
        let before = try profileRows(f)
        let outcome = try await deliver(f, person: w.nora, ClaudeFeedProfileEdit(op: "edit", fact_id: String(w.coffee.id), value: "Black"), base: w.coffee.updatedAt)
        XCTAssertEqual(outcome.state, "applied")
        let current = try XCTUnwrap(try ProfileStore(database: f.local.storage.database).facts(person: w.nora).first)
        XCTAssertEqual(current.displayValue, "Black"); XCTAssertEqual(current.author, .owner)
        let activity = try XCTUnwrap(f.client.activity.first { $0.id == 10 })
        XCTAssertEqual(activity.title, "Corrected profile")
        try await f.applier.undo(activity, account: f.session.accountID)
        let restored = try profileRows(f)
        XCTAssertEqual(restored, before, "Undo puts back exactly the rows the correction changed")
    }

    @MainActor func testAFactChangedSinceClaudeReadItIsRejectedAndLeftAlone() async throws {
        let f = try Fixture(); try await f.seed()
        let w = try people(f)
        let before = try profileRows(f)
        let outcome = try await deliver(f, person: w.nora, ClaudeFeedProfileEdit(op: "remove", fact_id: String(w.coffee.id)), base: w.coffee.updatedAt + 1)
        XCTAssertEqual(outcome.state, "rejected")
        XCTAssertTrue(outcome.reason?.contains("changed") == true, outcome.reason ?? "")
        let after = try profileRows(f)
        XCTAssertEqual(after, before)
        // A fact on someone else is not this person's to change.
        let other = try await deliver(f, person: w.dan, ClaudeFeedProfileEdit(op: "remove", fact_id: String(w.coffee.id)), id: 11)
        XCTAssertEqual(other.state, "rejected")
        XCTAssertEqual(try values(f, w.nora), ["Oat milk"])
    }

    @MainActor func testMoveStopLearningAndKindUseTheSameOperationsWithUndo() async throws {
        let f = try Fixture(); try await f.seed()
        let w = try people(f)
        let moved = try await deliver(f, person: w.nora, ClaudeFeedProfileEdit(op: "move", fact_id: String(w.coffee.id), to_person: String(w.dan)), base: w.coffee.updatedAt)
        XCTAssertEqual(moved.state, "applied")
        XCTAssertEqual(try values(f, w.dan), ["Oat milk"]); XCTAssertEqual(try values(f, w.nora), [])
        try await f.applier.undo(try XCTUnwrap(f.client.activity.first { $0.id == 10 }), account: f.session.accountID)
        XCTAssertEqual(try values(f, w.nora), ["Oat milk"]); XCTAssertEqual(try values(f, w.dan), [])

        let stopped = try await deliver(f, person: w.nora, ClaudeFeedProfileEdit(op: "stop_learning", field: "coffee"), id: 11)
        XCTAssertEqual(stopped.state, "applied")
        XCTAssertEqual(try values(f, w.nora), [])
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM profile_owner_rule WHERE kind='stop_learning'"), 1)

        let pet = try await deliver(f, person: w.dan, ClaudeFeedProfileEdit(op: "set_kind", kind: "pet"), id: 12)
        XCTAssertEqual(pet.state, "applied")
        XCTAssertEqual(try f.rows("SELECT kind FROM person WHERE id=\(w.dan)").first?["kind"] as String?, "pet")
        try await f.applier.undo(try XCTUnwrap(f.client.activity.first { $0.id == 12 }), account: f.session.accountID)
        XCTAssertEqual(try f.rows("SELECT kind FROM person WHERE id=\(w.dan)").first?["kind"] as String?, "person")
    }

    @MainActor func testUndoAfterTheOwnerChangedItKeepsTheOwnersValue() async throws {
        let f = try Fixture(); try await f.seed()
        let w = try people(f)
        _ = try await deliver(f, person: w.nora, ClaudeFeedProfileEdit(op: "edit", fact_id: String(w.coffee.id), value: "Black"), base: w.coffee.updatedAt)
        let black = try XCTUnwrap(try ProfileStore(database: f.local.storage.database).facts(person: w.nora).first)
        try ProfileStore(database: f.local.storage.database).editFact(id: black.id, value: "Tea")
        let activity = try XCTUnwrap(f.client.activity.first { $0.id == 10 })
        do {
            try await f.applier.undo(activity, account: f.session.accountID)
            XCTFail("Undo must refuse after a later owner edit")
        } catch let rejection as ClaudeFeedRejection {
            XCTAssertTrue(rejection.reason.contains("You changed this"))
        }
        XCTAssertEqual(try values(f, w.nora), ["Tea"])
    }
}
