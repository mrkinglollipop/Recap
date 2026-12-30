import XCTest
import GRDB
@testable import Recap

/// PRF1 slice 5: which profile details reach the mirror. A detail goes only while a sentence it came from is in a
/// mirrored conversation, and leaves when that stops being true; recaps never change because of a profile.
final class MirrorProfilesTests: XCTestCase {
    private struct World {
        let database: RecapDatabase
        let profiles: ProfileStore
        let jane: Int64
        let biscuit: Int64
        let one: Int64
        let two: Int64
    }

    private func world() throws -> World {
        let database = try RecapDatabase(path: ":memory:")
        let ids = try database.queue.write { db -> [Int64] in
            var ids: [Int64] = []
            for start: Int64 in [1_000_000, 9_000_000] {
                try db.execute(sql: "INSERT INTO conversation(start_time,end_time,day,state) VALUES(?,?,'2026-11-16','closed')", arguments: [start, start + 60_000])
                ids.append(db.lastInsertedRowID)
            }
            try db.execute(sql: "INSERT INTO person(name,aliases,owner_named) VALUES('Jane','[\"J\"]',1)")
            ids.append(db.lastInsertedRowID)
            try db.execute(sql: "INSERT INTO person(name,owner_named,kind) VALUES('Biscuit',1,'pet')")
            ids.append(db.lastInsertedRowID)
            return ids
        }
        return World(database: database, profiles: ProfileStore(database: database, now: { 5_000 }), jane: ids[2], biscuit: ids[3], one: ids[0], two: ids[1])
    }

    private func learn(_ w: World, _ person: Int64, _ field: String, _ value: String, in conversation: Int64, at start: Int64?) throws {
        let source = ProfileStore.Source(conversationID: conversation, transcriptRev: 0, segmentID: nil, start: start, end: start.map { $0 + 1_000 },
                                         lineKey: "seg@\(start ?? 0)", sentence: "I take \(value).", speakerLabel: "Jane")
        let candidate = ProfileStore.Candidate(personID: person, field: field, displayValue: value, normalizedValue: nil, unit: nil,
                                               observedOn: nil, observedPrecision: nil, source: source)
        try w.database.queue.write { db in
            try db.execute(sql: "DELETE FROM profile_learning_run WHERE conversation_id=?", arguments: [conversation])
            _ = try w.profiles.applyLearned(db, conversationID: conversation, transcriptRev: 0, candidates: [candidate])
        }
    }

    private func project(_ w: World, _ mirrored: [Int64: MirrorProfiles.Conversation], people: Set<Int64> = []) throws -> [String: [String: Any]] {
        try w.database.queue.read { db in
            try MirrorProfiles.read(db, conversations: mirrored, people: people).mapValues { data in
                try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            }
        }
    }

    private func facts(_ document: [String: Any]?) -> [[String: Any]] { document?["facts"] as? [[String: Any]] ?? [] }
    private func conversations(_ fact: [String: Any], _ key: String = "sources") -> [String] {
        (fact[key] as? [[String: Any]] ?? []).compactMap { $0["conversation_id"] as? String }
    }

    func testOnlyMirroredSourcesCountAndDatesComeFromThem() throws {
        let w = try world()
        try learn(w, w.jane, "coffee", "Oat milk", in: w.one, at: 1_005_000)
        try learn(w, w.jane, "coffee", "oat-milk", in: w.two, at: 9_002_000)
        let both = [w.one: MirrorProfiles.Conversation(start: 1_000_000, lines: ["seg@1005000": 4]),
                    w.two: MirrorProfiles.Conversation(start: 9_000_000, lines: [:])]

        let document = try XCTUnwrap(try project(w, both)[String(w.jane)])
        XCTAssertEqual(document["version"] as? Int, MirrorProfiles.version)
        XCTAssertEqual(document["kind"] as? String, "person")
        XCTAssertEqual(document["aliases"] as? [String], ["J"])
        let fact = try XCTUnwrap(facts(document).first)
        XCTAssertEqual(facts(document).count, 1, "two phrasings of one claim stay one detail")
        XCTAssertEqual(fact["field"] as? String, "coffee"); XCTAssertEqual(fact["author"] as? String, "learned")
        XCTAssertEqual(Set(conversations(fact)), [String(w.one), String(w.two)])
        XCTAssertEqual(fact["first_seen"] as? Int64, 1_005_000); XCTAssertEqual(fact["last_seen"] as? Int64, 9_002_000)
        let first = try XCTUnwrap((fact["sources"] as? [[String: Any]])?.first { $0["conversation_id"] as? String == String(w.one) })
        XCTAssertEqual(first["idx"] as? Int, 4, "the source names the mirrored transcript line")
        XCTAssertEqual(first["start_ms"] as? Int64, 5_000)
        XCTAssertEqual(first["quote"] as? String, "I take Oat milk.")

        // A conversation that is not mirrored (deleted, forgotten or kept private) contributes nothing.
        let projectedTwo = try project(w, [w.two: both[w.two]!])
        let onlyTwo = try XCTUnwrap(facts(projectedTwo[String(w.jane)]).first)
        XCTAssertEqual(conversations(onlyTwo), [String(w.two)])
        XCTAssertEqual(onlyTwo["first_seen"] as? Int64, 9_002_000)
        let none = try project(w, [:])
        XCTAssertTrue(none.isEmpty)
        let unrelated = try project(w, [w.two + 1_000: MirrorProfiles.Conversation(start: 0, lines: [:])])
        XCTAssertNil(unrelated[String(w.jane)])
    }

    func testSourcesAreCappedToTheNewestWhileDatesCoverThemAll() throws {
        let w = try world()
        try learn(w, w.jane, "coffee", "Oat milk", in: w.one, at: 1_000_500)
        try w.database.queue.write { db in
            let fact = try XCTUnwrap(try Int64.fetchOne(db, sql: "SELECT id FROM profile_fact WHERE person_id=?", arguments: [w.jane]))
            for i in 1...(MirrorProfiles.maxSources + 10) {
                let start = Int64(1_000_500 + i * 10)
                try db.execute(sql: """
                    INSERT INTO profile_fact_evidence(fact_id,conversation_id,transcript_rev,start_time,end_time,line_key,sentence,created_at)
                    VALUES(?,?,0,?,?,?,'I take oat milk.',5000)
                    """, arguments: [fact, w.one, start, start + 5, "seg@\(start)"])
            }
        }
        let projected = try project(w, [w.one: MirrorProfiles.Conversation(start: 1_000_000, lines: [:])])
        let fact = try XCTUnwrap(facts(projected[String(w.jane)]).first)
        let sources = try XCTUnwrap(fact["sources"] as? [[String: Any]])
        XCTAssertEqual(sources.count, MirrorProfiles.maxSources, "the server's limit, so the profile is never refused")
        XCTAssertEqual(sources.first?["said_at"] as? Int64, Int64(1_000_500 + (MirrorProfiles.maxSources + 10) * 10), "newest first")
        XCTAssertEqual(fact["first_seen"] as? Int64, 1_000_500, "dates still come from every eligible source")
    }

    func testDeletingTheLastSourceWithdrawsTheDetail() throws {
        let w = try world()
        try learn(w, w.jane, "coffee", "Oat milk", in: w.one, at: nil)
        try learn(w, w.jane, "work", "Bakery", in: w.two, at: nil)
        let mirrored = [w.one: MirrorProfiles.Conversation(start: 1_000_000, lines: [:]), w.two: MirrorProfiles.Conversation(start: 9_000_000, lines: [:])]
        let full = try project(w, mirrored)
        XCTAssertEqual(facts(full[String(w.jane)]).count, 2)
        let source = try XCTUnwrap((facts(full[String(w.jane)]).first?["sources"] as? [[String: Any]])?.first)
        XCTAssertEqual(source["said_at"] as? Int64, 1_000_000, "a line without its own time uses its conversation's start")
        try w.database.queue.write { try $0.execute(sql: "DELETE FROM conversation WHERE id=?", arguments: [w.one]) }
        let afterOne = try project(w, [w.two: mirrored[w.two]!])
        let left = facts(afterOne[String(w.jane)])
        XCTAssertEqual(left.map { $0["field"] as? String }, ["work"])
        try w.database.queue.write { try $0.execute(sql: "DELETE FROM conversation WHERE id=?", arguments: [w.two]) }
        let afterBoth = try project(w, [:])
        XCTAssertNil(afterBoth[String(w.jane)])
    }

    func testOwnerDetailsAlwaysGoAndEarlierSourcesAreNeverProof() throws {
        let w = try world()
        try learn(w, w.jane, "coffee", "Oat milk", in: w.one, at: 1_005_000)
        let learned = try XCTUnwrap(try w.profiles.facts(person: w.jane).first)
        try w.profiles.editFact(id: learned.id, value: "Black")
        let mirrored = [w.one: MirrorProfiles.Conversation(start: 1_000_000, lines: [:])]
        let corrected = try project(w, mirrored)
        let fact = try XCTUnwrap(facts(corrected[String(w.jane)]).first)
        XCTAssertEqual(fact["value"] as? String, "Black"); XCTAssertEqual(fact["author"] as? String, "owner")
        XCTAssertEqual(conversations(fact), [], "the oat-milk quote is never shown as proof of black coffee")
        XCTAssertEqual(conversations(fact, "earlier_sources"), [String(w.one)])
        XCTAssertTrue(fact["first_seen"] is NSNull)
        XCTAssertEqual(facts(corrected[String(w.jane)]).count, 1, "the replaced value is not current")
        // The owner's value is the owner's data: it stays when its earlier sentence's conversation is not mirrored.
        let elsewhere = try project(w, [w.two: MirrorProfiles.Conversation(start: 9_000_000, lines: [:])])
        let kept = try XCTUnwrap(facts(elsewhere[String(w.jane)]).first)
        XCTAssertEqual(kept["value"] as? String, "Black")
        XCTAssertEqual(conversations(kept), []); XCTAssertEqual(conversations(kept, "earlier_sources"), [])

        // So does a detail the owner typed with no source at all, even with nothing mirrored.
        try w.profiles.addOwnerFact(person: w.biscuit, field: "breed", value: "Beagle")
        let typed = try project(w, [:])
        XCTAssertEqual(Set(typed.keys), [String(w.jane), String(w.biscuit)])
        let breed = try XCTUnwrap(facts(typed[String(w.biscuit)]).first)
        XCTAssertEqual(breed["value"] as? String, "Beagle"); XCTAssertEqual(breed["author"] as? String, "owner")
        XCTAssertEqual(typed[String(w.biscuit)]?["kind"] as? String, "pet")
    }

    func testPetInAMirroredConversationCarriesItsKindAndPeopleWithoutDetailsDoNot() throws {
        let w = try world()
        let mirrored = [w.one: MirrorProfiles.Conversation(start: 1_000_000, lines: [:])]
        let documents = try project(w, mirrored, people: [w.jane, w.biscuit])
        XCTAssertEqual(Set(documents.keys), [String(w.biscuit)])
        XCTAssertEqual(documents[String(w.biscuit)]?["kind"] as? String, "pet")
        XCTAssertEqual(facts(documents[String(w.biscuit)]).count, 0)
        try learn(w, w.biscuit, "pet_food", "Salmon kibble", in: w.one, at: nil)
        let learned = try project(w, mirrored)
        XCTAssertEqual(facts(learned[String(w.biscuit)]).first?["value"] as? String, "Salmon kibble")
    }

    func testReadAllProjectsWithLineIndexWithdrawsForPrivateTimeAndLeavesRecapsAlone() throws {
        let local = try QueueFixture()
        let id = try local.conversation([("Jane: Buy seeds", t0, t0 + 1_000)])
        try local.extract(id, extraction(title: "Garden", gist: "Spring planting", people: [("np1", "Jane")], items: [XItem(text: "Plant lavender", person: "np1")]))
        let before = try local.database.queue.read { try MirrorDocument.readAll($0, store: local.store) }
        XCTAssertTrue(before.profiles.isEmpty)
        try local.database.queue.write { db in
            let jane = try XCTUnwrap(try Int64.fetchOne(db, sql: "SELECT id FROM person WHERE name='Jane'"))
            let rev = try XCTUnwrap(try Int64.fetchOne(db, sql: "SELECT transcript_rev FROM conversation WHERE id=?", arguments: [id]))
            let line = try XCTUnwrap(try ConversationTranscript.read(db, conversationID: id, store: local.store)?.lines.first)
            let source = ProfileStore.Source(conversationID: id, transcriptRev: rev, segmentID: line.segmentID, start: line.startTime, end: line.endTime,
                                             lineKey: MirrorProfiles.Conversation.lineKey(line), sentence: "Buy seeds", speakerLabel: "Jane")
            _ = try ProfileStore(database: local.database).applyLearned(db, conversationID: id, transcriptRev: rev, candidates: [
                ProfileStore.Candidate(personID: jane, field: "garden", displayValue: "Seeds", normalizedValue: nil, unit: nil,
                                       observedOn: nil, observedPrecision: nil, source: source)])
        }
        let after = try local.database.queue.read { try MirrorDocument.readAll($0, store: local.store) }
        XCTAssertEqual(after.documents, before.documents, "a learned detail never changes a recap's mirror document")
        let document = try XCTUnwrap(after.profiles.values.first.flatMap { try JSONSerialization.jsonObject(with: $0) as? [String: Any] })
        let source = try XCTUnwrap((facts(document).first?["sources"] as? [[String: Any]])?.first)
        XCTAssertEqual(source["conversation_id"] as? String, String(id)); XCTAssertEqual(source["idx"] as? Int, 0)

        try local.database.queue.write { db in
            try db.execute(sql: "INSERT INTO rule_processing_interval(rule_id,start_time,end_time,private_level,transcriber,priority) VALUES(?,?,?,?,NULL,0)",
                           arguments: [UUID().uuidString, t0 - 1_000, t0 + 10_000, RulePrivateLevel.noCloudAIOrClaude.rawValue])
        }
        let kept = try local.database.queue.read { try MirrorDocument.readAll($0, store: local.store) }
        XCTAssertTrue(kept.documents.isEmpty); XCTAssertTrue(kept.profiles.isEmpty, "a kept-private source withdraws its details")
    }
}
