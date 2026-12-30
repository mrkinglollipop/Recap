import XCTest
import GRDB
@testable import Recap

/// PRF1 slice 2: the profile store, the owner's corrections and their Undo, pets and voices, and how profiles
/// follow person delete, merge and conversation delete.
final class ProfileStoreTests: XCTestCase {
    private struct World {
        let database: RecapDatabase
        let profiles: ProfileStore
        let people: PeopleTopicsStore
    }

    private func world() throws -> World {
        let database = try RecapDatabase(path: ":memory:")
        return World(database: database, profiles: ProfileStore(database: database, now: { 5_000 }),
                     people: PeopleTopicsStore(database: database, now: { 5_000 }))
    }

    private func conversation(_ w: World, start: Int64) throws -> Int64 {
        try w.database.queue.write { db -> Int64 in
            try db.execute(sql: "INSERT INTO conversation(start_time,end_time,day,state) VALUES(?,?,'2026-11-16','closed')", arguments: [start, start + 60_000])
            return db.lastInsertedRowID
        }
    }

    private func candidate(_ person: Int64, _ field: String, _ value: String, in conversation: Int64,
                           line: String = "line-1", rev: Int64 = 0) -> ProfileStore.Candidate {
        ProfileStore.Candidate(personID: person, field: field, displayValue: value, normalizedValue: nil, unit: nil,
                               observedOn: nil, observedPrecision: nil,
                               source: ProfileStore.Source(conversationID: conversation, transcriptRev: rev, segmentID: nil, start: nil, end: nil,
                                                           lineKey: line, sentence: "I said \(value).", speakerLabel: nil))
    }

    @discardableResult
    private func learn(_ w: World, _ conversation: Int64, rev: Int64 = 0, _ candidates: [ProfileStore.Candidate]) throws -> ProfileStore.LearnOutcome {
        try w.profiles.applyLearned(conversationID: conversation, transcriptRev: rev, candidates: candidates)
    }

    private func values(_ w: World, _ person: Int64, field: String? = nil) throws -> [String] {
        try w.profiles.facts(person: person).filter { field == nil || $0.field == field }.map(\.displayValue).sorted()
    }

    private func profileRows(_ w: World) throws -> [[Row]] {
        try w.database.queue.read { db in
            try ["profile_fact", "profile_fact_evidence", "profile_owner_rule"].map { try Row.fetchAll(db, sql: "SELECT * FROM \($0) ORDER BY id") }
        }
    }

    // MARK: - Migration

    func testMigrationFromThePreviousSchemaKeepsEveryoneAPersonAndSnapshotsTheNewTables() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("fixture.sqlite").path
        let old = try RecapDatabase(path: path, stopAfter: "ctx2-link-anchors")
        try old.queue.write { db in
            XCTAssertFalse(try db.columns(in: "person").contains { $0.name == "kind" })
            try db.execute(sql: "INSERT INTO person(name,owner_named) VALUES('Biscuit',1)")
        }
        try old.queue.close()

        let migrated = try RecapDatabase(path: path)
        try migrated.queue.write { db in
            XCTAssertEqual(try String.fetchAll(db, sql: "SELECT DISTINCT kind FROM person"), ["person"], "existing names migrate as people")
            for table in ProfileStore.tables {
                XCTAssertTrue(try db.tableExists(table), table)
                let triggers = Set(try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type='trigger' AND tbl_name=? AND name LIKE '%_seq_%'", arguments: [table]))
                XCTAssertEqual(triggers, Set(["i", "u", "d"].map { table + "_seq_" + $0 }), "a profile change marks the encrypted snapshot due")
            }
            let before = try Int.fetchOne(db, sql: "SELECT value FROM change_seq WHERE id=1")!
            let person = try Int64.fetchOne(db, sql: "SELECT id FROM person WHERE name='Biscuit'")!
            try db.execute(sql: "INSERT INTO profile_fact(person_id,field,display_value,normalized_value,author,created_at,updated_at) VALUES(?,'breed','Beagle','beagle','owner',1,1)", arguments: [person])
            XCTAssertGreaterThan(try Int.fetchOne(db, sql: "SELECT value FROM change_seq WHERE id=1")!, before)
            XCTAssertThrowsError(try db.execute(sql: "UPDATE person SET kind='robot' WHERE id=?", arguments: [person]))
        }
    }

    // MARK: - Owner corrections

    /// A plain Add detail line saves as a Note, "Label: value" keeps its label, and an empty line adds nothing.
    func testAOneLineDetailAlwaysSaves() throws {
        let w = try world()
        let nurse = try w.people.addPerson(name: "Nurse")
        for line in ["Brightside Health nurse", "Work: Brightside Health", "  "] {
            guard let (field, value) = ProfileStore.ownerEntry(line) else { continue }
            try w.profiles.addOwnerFact(person: nurse, field: field, value: value)
        }
        XCTAssertEqual(try values(w, nurse, field: "note"), ["Brightside Health nurse"])
        XCTAssertEqual(try values(w, nurse, field: "work"), ["Brightside Health"])
        XCTAssertEqual(try values(w, nurse).count, 2, "an empty line adds nothing")
        XCTAssertNil(ProfileStore.ownerEntry(" : "))
        XCTAssertEqual(ProfileStore.ownerEntry("Met at 3:30 at the clinic on Main Street today")?.field, "note",
                       "a colon after a long phrase is part of the note, not a label")
    }

    func testOwnerValuePinsTheFieldAndLearningOnlyAddsSourcesToIt() throws {
        let w = try world()
        let nora = try w.people.addPerson(name: "Nora")
        try w.profiles.addOwnerFact(person: nora, field: "Coffee", value: "Black")
        let one = try conversation(w, start: 1_000_000), two = try conversation(w, start: 2_000_000)

        let first = try learn(w, one, [candidate(nora, "coffee", "Oat milk", in: one)])
        XCTAssertEqual(first.pinned, 1)
        XCTAssertTrue(first.added.isEmpty)
        XCTAssertEqual(try values(w, nora), ["Black"], "a later quote never overrides the owner's value")

        let second = try learn(w, two, [candidate(nora, "coffee", "black.", in: two)])
        XCTAssertEqual(second.supported.count, 1)
        let facts = try w.profiles.facts(person: nora)
        XCTAssertEqual(facts.count, 1)
        XCTAssertEqual(facts.first?.author, .owner, "a source supporting the owner's value keeps it the owner's")
        XCTAssertEqual(facts.first?.sources.map(\.conversationID), [two])
    }

    func testEditingALearnedValueKeepsTheOldOneAsHistoryWithItsSourcesAndUndoRestoresIt() throws {
        let w = try world()
        let nora = try w.people.addPerson(name: "Nora")
        let one = try conversation(w, start: 1_000_000)
        let learned = try XCTUnwrap(try learn(w, one, [candidate(nora, "coffee", "Oat milk", in: one)]).added.first)
        let before = try profileRows(w)

        let receipt = try w.profiles.editFact(id: learned, value: "Black")
        let current = try w.profiles.facts(person: nora)
        XCTAssertEqual(current.map(\.displayValue), ["Black"])
        XCTAssertEqual(current.first?.author, .owner)
        XCTAssertTrue(current.first?.sources.isEmpty ?? false, "the oat-milk quote is never shown as proof of black coffee")
        let history = try w.profiles.facts(person: nora, includeHistory: true).first { $0.id == learned }
        XCTAssertEqual(history?.supersededBy, receipt.factID)
        XCTAssertEqual(history?.sources.count, 1)

        try w.profiles.undo(receipt)
        XCTAssertEqual(try profileRows(w), before)
    }

    func testRemoveBlocksRelearningInAnyPhrasingButNotOtherValues() throws {
        let w = try world()
        let nora = try w.people.addPerson(name: "Nora")
        let one = try conversation(w, start: 1_000_000), two = try conversation(w, start: 2_000_000)
        let fact = try XCTUnwrap(try learn(w, one, [candidate(nora, "coffee", "Oat milk", in: one)]).added.first)
        let before = try profileRows(w)

        let receipt = try w.profiles.removeFact(id: fact)
        XCTAssertEqual(try values(w, nora), [])
        let again = try learn(w, two, [candidate(nora, "coffee", "oat-milk", in: two, line: "a"),
                                       candidate(nora, "Coffee", "The Oatmilk.", in: two, line: "b"),
                                       candidate(nora, "coffee", "Almond milk", in: two, line: "c")])
        XCTAssertEqual(again.blocked, 2)
        XCTAssertEqual(try values(w, nora), ["Almond milk"], "a genuinely different value is still learned")

        // Undo brings back the detail with its source and lifts the block.
        try w.database.queue.write { db in try db.execute(sql: "DELETE FROM conversation WHERE id=?", arguments: [two]) }
        try w.profiles.undo(receipt)
        XCTAssertEqual(try profileRows(w), before)
    }

    func testMoveKeepsSourcesJoinsTheSameDetailAndBlocksTheOldPerson() throws {
        let w = try world()
        let nora = try w.people.addPerson(name: "Nora"), dan = try w.people.addPerson(name: "Dan")
        let one = try conversation(w, start: 1_000_000), two = try conversation(w, start: 2_000_000), three = try conversation(w, start: 3_000_000)
        let wrong = try XCTUnwrap(try learn(w, one, [candidate(nora, "project", "Deck rebuild", in: one)]).added.first)
        try learn(w, two, [candidate(dan, "project", "deck rebuild", in: two)])
        let before = try profileRows(w)

        let receipt = try w.profiles.moveFact(id: wrong, to: dan)
        XCTAssertEqual(try values(w, nora), [])
        let moved = try w.profiles.facts(person: dan)
        XCTAssertEqual(moved.count, 1, "the same detail at the destination joins the citations")
        XCTAssertEqual(Set(moved.first?.sources.map(\.conversationID) ?? []), Set([one, two]))

        let later = try learn(w, three, [candidate(nora, "project", "Deck Rebuild", in: three, line: "a"),
                                         candidate(dan, "project", "deck rebuild", in: three, line: "b")])
        XCTAssertEqual(later.blocked, 1, "the old person never learns the moved claim again")
        XCTAssertEqual(later.supported.count, 1)

        try w.database.queue.write { db in try db.execute(sql: "DELETE FROM conversation WHERE id=?", arguments: [three]) }
        try w.profiles.undo(receipt)
        XCTAssertEqual(try profileRows(w), before)
    }

    func testStopLearningRemovesLearnedValuesOfTheFieldAndKeepsTheOwnersHand() throws {
        let w = try world()
        let biscuit = try w.people.addPerson(name: "Biscuit")
        let one = try conversation(w, start: 1_000_000), two = try conversation(w, start: 2_000_000)
        try learn(w, one, [candidate(biscuit, "food", "Kibble", in: one, line: "a"), candidate(biscuit, "food", "Chicken", in: one, line: "b"),
                           candidate(biscuit, "breed", "Beagle", in: one, line: "c")])
        let before = try profileRows(w)

        let receipt = try w.profiles.stopLearning(person: biscuit, field: "food")
        XCTAssertEqual(try values(w, biscuit), ["Beagle"])
        let later = try learn(w, two, [candidate(biscuit, "food", "Salmon", in: two)])
        XCTAssertEqual(later.blocked, 1, "no later conversation writes a stopped field, whatever the value")
        let typed = try w.profiles.addOwnerFact(person: biscuit, field: "food", value: "Salmon")
        XCTAssertEqual(try values(w, biscuit, field: "food"), ["Salmon"], "the owner can still type a value")

        try w.profiles.undo(typed)
        try w.profiles.undo(receipt)
        XCTAssertEqual(try profileRows(w), before)
    }

    func testUndoRefusesWhenTheDetailChangedSince() throws {
        let w = try world()
        let nora = try w.people.addPerson(name: "Nora")
        let receipt = try w.profiles.addOwnerFact(person: nora, field: "coffee", value: "Black")
        let id = try XCTUnwrap(receipt.factID)
        try w.profiles.editFact(id: id, value: "Black, no sugar")
        XCTAssertThrowsError(try w.profiles.undo(receipt)) { XCTAssertEqual($0 as? ProfileStore.ProfileError, .changed) }
        XCTAssertEqual(try values(w, nora), ["Black, no sugar"], "newer changes are kept")
    }

    func testUndoRefusesToBringBackASourceThatForgetRemoved() throws {
        let w = try world()
        let nora = try w.people.addPerson(name: "Nora"), biscuit = try w.people.addPerson(name: "Biscuit")
        let one = try conversation(w, start: 1_000_000)
        let fact = try XCTUnwrap(try learn(w, one, [candidate(nora, "coffee", "Oat milk", in: one, line: "a"),
                                                    candidate(biscuit, "food", "Kibble", in: one, line: "b")]).added.first)
        let removed = try w.profiles.removeFact(id: fact)
        let stopped = try w.profiles.stopLearning(person: biscuit, field: "food")

        try w.database.queue.write { db in try ProfileStore.forget(db, conversationID: one) }
        XCTAssertThrowsError(try w.profiles.undo(removed)) { XCTAssertEqual($0 as? ProfileStore.ProfileError, .changed) }
        XCTAssertThrowsError(try w.profiles.undo(stopped)) { XCTAssertEqual($0 as? ProfileStore.ProfileError, .changed) }
        XCTAssertEqual(try values(w, nora), [], "a forgotten sentence never comes back as a source")
        XCTAssertEqual(try values(w, biscuit), [])
        let evidence = try w.database.queue.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM profile_fact_evidence") }
        XCTAssertEqual(evidence, 0)
    }

    func testAnOwnerPinKeepsALearnedAlternativeFromCollectingSources() throws {
        let w = try world()
        let nora = try w.people.addPerson(name: "Nora")
        let one = try conversation(w, start: 1_000_000), two = try conversation(w, start: 2_000_000)
        let oat = try XCTUnwrap(try learn(w, one, [candidate(nora, "coffee", "Oat milk", in: one)]).added.first)
        let black = try XCTUnwrap(try w.profiles.addOwnerFact(person: nora, field: "coffee", value: "Black").factID)

        let later = try learn(w, two, [candidate(nora, "coffee", "oat milk", in: two, line: "a"),
                                       candidate(nora, "coffee", "black", in: two, line: "b")])
        XCTAssertEqual(later.pinned, 1, "the learned alternative already in the table is pinned out")
        XCTAssertEqual(later.supported, [black], "only the owner's own value gains the source")
        let facts = try w.profiles.facts(person: nora)
        XCTAssertEqual(facts.first { $0.id == oat }?.sources.map(\.conversationID), [one])
        XCTAssertEqual(facts.first { $0.id == black }?.sources.map(\.conversationID), [two])
    }

    func testPersonDeletionAndMergeUndoRefuseToBringBackASourceThatForgetRemoved() throws {
        let w = try world()
        let one = try conversation(w, start: 1_000_000)

        // Dan and Daniel exist first: person ids are reused, so a person added after Nora's delete would take
        // her id and Undo would refuse for that instead of for the forgotten source.
        let dan = try w.people.addPerson(name: "Dan"), daniel = try w.people.addPerson(name: "Daniel")
        let nora = try w.people.addPerson(name: "Nora")
        try learn(w, one, [candidate(nora, "coffee", "Oat milk", in: one, line: "a")])
        let deletion = try w.people.deletePeople(ids: [nora])

        let two = try conversation(w, start: 2_000_000)
        try learn(w, two, [candidate(dan, "diet", "Vegan", in: two, line: "b")])
        try w.profiles.stopLearning(person: daniel, field: "diet")
        let merge = try w.people.mergePeople(keep: dan, remove: daniel)
        XCTAssertEqual(try values(w, dan), [], "Daniel's stopped field removes Dan's learned value")

        try w.database.queue.write { db in
            try ProfileStore.forget(db, conversationID: one)
            try ProfileStore.forget(db, conversationID: two)
        }
        XCTAssertThrowsError(try w.people.undo(deletion)) { XCTAssertTrue($0.localizedDescription.contains("forgotten"), "\($0)") }
        XCTAssertThrowsError(try w.people.undo(merge)) { XCTAssertTrue($0.localizedDescription.contains("forgotten"), "\($0)") }
        try w.database.queue.read { db in
            XCTAssertFalse(try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM person WHERE id IN (?,?))", arguments: [nora, daniel])!,
                           "a refused Undo changes nothing")
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM profile_fact_evidence"), 0, "a forgotten sentence never comes back")
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM profile_fact"), 0)
        }
    }

    func testNumbersKeepTheirDecimalPointAndSign() throws {
        XCTAssertNotEqual(ProfileStore.normalize("1.5"), ProfileStore.normalize("15"))
        XCTAssertNotEqual(ProfileStore.normalize("-5"), ProfileStore.normalize("5"))
        XCTAssertEqual(ProfileStore.normalize("1.5."), ProfileStore.normalize("1.5"), "a full stop after a number is not part of it")
        XCTAssertEqual(ProfileStore.normalize("Oat-milk."), "oatmilk")

        let w = try world()
        let biscuit = try w.people.addPerson(name: "Biscuit")
        let one = try conversation(w, start: 1_000_000)
        let learned = try XCTUnwrap(try learn(w, one, [candidate(biscuit, "weight", "1.5", in: one)]).added.first)
        let receipt = try w.profiles.editFact(id: learned, value: "15")
        XCTAssertNotEqual(receipt.factID, learned, "15 is a new value, not another spelling of 1.5")
        XCTAssertEqual(try values(w, biscuit), ["15"])
        let history = try w.profiles.facts(person: biscuit, includeHistory: true).first { $0.id == learned }
        XCTAssertEqual(history?.supersededBy, receipt.factID)
        XCTAssertEqual(history?.sources.count, 1, "the 1.5 quote stays with 1.5")
    }

    func testValueOnlyEditKeepsTheUnitAndObservationDate() throws {
        let w = try world()
        let biscuit = try w.people.addPerson(name: "Biscuit")
        let one = try conversation(w, start: 1_000_000)
        var weight = candidate(biscuit, "weight", "12", in: one)
        weight.unit = "kg"
        weight.observedOn = "2026-11-01"
        weight.observedPrecision = "day"
        let learned = try XCTUnwrap(try learn(w, one, [weight]).added.first)

        let receipt = try w.profiles.editFact(id: learned, value: "13")
        XCTAssertNotEqual(receipt.factID, learned)
        let current = try XCTUnwrap(try w.profiles.facts(person: biscuit).first { $0.id == receipt.factID })
        XCTAssertEqual(current.displayValue, "13")
        XCTAssertEqual(current.unit, "kg", "a value-only correction keeps the unit")
        XCTAssertEqual(current.observedOn, "2026-11-01")
        XCTAssertEqual(current.observedPrecision, "day")

        let same = try w.profiles.editFact(id: receipt.factID!, value: "13.")
        XCTAssertEqual(same.factID, receipt.factID, "the same value with the kept unit stays one row")
    }

    // MARK: - Learning

    func testApplyLearnedIsIdempotentPerConversationRevisionAndRejectsAStaleRevision() throws {
        let w = try world()
        let dan = try w.people.addPerson(name: "Dan")
        let one = try conversation(w, start: 1_000_000)
        let batch = [candidate(dan, "employer", "Acme Decks", in: one, line: "a"), candidate(dan, "employer", "acme decks", in: one, line: "b")]

        let first = try learn(w, one, batch)
        XCTAssertEqual(first.added.count, 1, "two phrasings of one claim are one detail")
        XCTAssertEqual(first.supported.count, 1)
        let afterFirst = try profileRows(w)
        let repeated = try learn(w, one, batch)
        XCTAssertTrue(repeated.alreadyApplied)
        XCTAssertEqual(try profileRows(w), afterFirst, "a repeated completion adds nothing")

        XCTAssertTrue(try learn(w, one, rev: 7, batch).stale, "a result for another transcript revision never applies")
        XCTAssertEqual(try profileRows(w), afterFirst)

        try w.database.queue.write { db in try db.execute(sql: "UPDATE conversation SET transcript_rev=1 WHERE id=?", arguments: [one]) }
        let revised = batch.map { (original: ProfileStore.Candidate) -> ProfileStore.Candidate in
            var copy = original
            copy.source.transcriptRev = 1
            return copy
        }
        let newRevision = try learn(w, one, rev: 1, revised)
        XCTAssertFalse(newRevision.alreadyApplied)
        XCTAssertEqual(try w.profiles.facts(person: dan).first?.sources.count, 2, "the same lines are not cited twice")
    }

    func testLearningSkipsCandidatesWithoutAUsableSource() throws {
        let w = try world()
        let dan = try w.people.addPerson(name: "Dan")
        let one = try conversation(w, start: 1_000_000), two = try conversation(w, start: 2_000_000)
        var noLine = candidate(dan, "employer", "Acme", in: one)
        noLine.source.lineKey = ""
        let outcome = try learn(w, one, [noLine, candidate(dan, "employer", "Acme", in: two), candidate(dan, "employer", "  ", in: one),
                                         candidate(9_999, "employer", "Acme", in: one)])
        XCTAssertEqual(outcome.skipped, 4)
        XCTAssertEqual(try values(w, dan), [])
    }

    // MARK: - Pets and voice

    private func vector(_ parts: [Int: Float]) -> [Float] {
        var v = [Float](repeating: 0, count: 256)
        for (axis, value) in parts { v[axis] = value }
        return v
    }

    func testPetIsNeverEnrolledMatchedCarriedOverOrSuggested() throws {
        let w = try world()
        let store = SpeakerStore(database: w.database)
        let ann = try w.people.addPerson(name: "Ann"), biscuit = try w.people.addPerson(name: "Biscuit")
        try w.profiles.setKind(person: biscuit, .pet)
        var turns: [Int64] = []
        try w.database.queue.write { db in
            // A voice profile left on a pet (an old build) must still never match at the store boundary.
            for (person, axis) in [(ann, 0), (biscuit, 1)] {
                try db.execute(sql: "INSERT INTO voice_profile(person_id,created_at,updated_at) VALUES(?,1,1)", arguments: [person])
                try db.execute(sql: "INSERT INTO voice_sample(profile_id,kind,embedding,weight,created_at) VALUES(?,'tagged',?,1,1)",
                               arguments: [db.lastInsertedRowID, VoiceMath.encode(self.vector([axis: 1]))])
            }
            try db.execute(sql: "INSERT INTO segment(start_time,audio_path) VALUES(0,'pet-voice')")
            let segment = db.lastInsertedRowID
            for (index, axis) in [0, 1].enumerated() {
                let start = Int64(index) * 10_000
                try db.execute(sql: """
                    INSERT INTO speaker_turn(segment_id,start_time,end_time,batch_start,batch_label,embedding,loudness)
                    VALUES(?,?,?,0,?,?,-20)
                    """, arguments: [segment, start, start + 8_000, "S\(index)", VoiceMath.encode(self.vector([axis: 1]))])
                turns.append(db.lastInsertedRowID)
            }
            try store.rematch(db)
            XCTAssertFalse(try store.profiles(db).contains { $0.personID == biscuit })
        }
        let named = try w.database.queue.read { db in
            try turns.map { try Int64.fetchOne(db, sql: "SELECT person_id FROM speaker_turn WHERE id=?", arguments: [$0]) }
        }
        XCTAssertEqual(named[0], ann, "people still match")
        XCTAssertNil(named[1], "a voice closest to the pet stays unnamed")

        XCTAssertThrowsError(try w.database.queue.write { db in try store.tag(db, turnIDs: [turns[1]], as: biscuit) }) {
            XCTAssertEqual($0 as? ProfileStore.ProfileError, .petHasNoVoice)
        }
        XCTAssertThrowsError(try w.database.queue.write { db in _ = try store.ensureProfile(db, personID: biscuit) }) {
            XCTAssertEqual($0 as? ProfileStore.ProfileError, .petHasNoVoice)
        }
        XCTAssertTrue(try store.suggestions(personID: biscuit).isEmpty)
        XCTAssertNil(try w.database.queue.read { try Int64.fetchOne($0, sql: "SELECT person_id FROM speaker_turn WHERE id=?", arguments: [turns[1]]) })
    }

    func testMarkingAVoiceTaggedPersonAsPetDetachesTheVoiceAndUndoRestoresIt() throws {
        let w = try world()
        let biscuit = try w.people.addPerson(name: "Biscuit")
        try w.database.queue.write { db in
            try db.execute(sql: "INSERT INTO segment(start_time,audio_path) VALUES(0,'tagged')")
            let segment = db.lastInsertedRowID
            try db.execute(sql: """
                INSERT INTO speaker_turn(segment_id,start_time,end_time,batch_start,batch_label,embedding,loudness,person_id,assignment,owner_confirmed,confidence)
                VALUES(?,0,8000,0,'S1',?,-20,?,'owner',1,1)
                """, arguments: [segment, VoiceMath.encode(self.vector([3: 1])), biscuit])
            let turn = db.lastInsertedRowID
            try db.execute(sql: "INSERT INTO voice_profile(person_id,created_at,updated_at) VALUES(?,1,1)", arguments: [biscuit])
            try db.execute(sql: "INSERT INTO voice_sample(profile_id,turn_id,kind,embedding,weight,created_at) VALUES(?,?,'tagged',?,1,1)",
                           arguments: [db.lastInsertedRowID, turn, VoiceMath.encode(self.vector([3: 1]))])
        }
        func voice() throws -> [[Row]] {
            try w.database.queue.read { db in [
                try Row.fetchAll(db, sql: "SELECT id,person_id,assignment,owner_confirmed,confidence FROM speaker_turn ORDER BY id"),
                try Row.fetchAll(db, sql: "SELECT * FROM voice_profile ORDER BY id"),
                try Row.fetchAll(db, sql: "SELECT * FROM voice_sample ORDER BY id"),
                try Row.fetchAll(db, sql: "SELECT id,kind FROM person ORDER BY id")
            ] }
        }
        let before = try voice()

        let receipt = try w.profiles.setKind(person: biscuit, .pet)
        XCTAssertTrue(receipt.voice)
        try w.database.queue.read { db in
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM speaker_turn WHERE person_id=?", arguments: [biscuit]), 0)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM speaker_turn"), 1, "the lines stay, as unassigned speech")
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM voice_profile WHERE person_id=?", arguments: [biscuit]), 0)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM voice_sample"), 0)
        }
        try w.profiles.undo(receipt)
        XCTAssertEqual(try voice(), before)

        let me = try XCTUnwrap(try w.database.queue.read { try Int64.fetchOne($0, sql: "SELECT id FROM person WHERE is_self=1") })
        XCTAssertThrowsError(try w.profiles.setKind(person: me, .pet)) { XCTAssertEqual($0 as? ProfileStore.ProfileError, .isSelf) }
    }

    func testUndoingMarkAsPersonRefusesOnceThePersonHasAVoice() throws {
        let w = try world()
        let biscuit = try w.people.addPerson(name: "Biscuit")
        try w.profiles.setKind(person: biscuit, .pet)
        let receipt = try w.profiles.setKind(person: biscuit, .person)
        try w.database.queue.write { db in
            try db.execute(sql: "INSERT INTO voice_profile(person_id,created_at,updated_at) VALUES(?,1,1)", arguments: [biscuit])
            try db.execute(sql: "INSERT INTO voice_sample(profile_id,kind,embedding,weight,created_at) VALUES(?,'tagged',?,1,1)",
                           arguments: [db.lastInsertedRowID, VoiceMath.encode(self.vector([2: 1]))])
        }
        XCTAssertThrowsError(try w.profiles.undo(receipt)) { XCTAssertEqual($0 as? ProfileStore.ProfileError, .changed) }
        let kind = try w.database.queue.read { try ProfileStore.kind($0, person: biscuit) }
        XCTAssertEqual(kind, .person, "a voice-tagged person is never turned back into a pet")

        let mittens = try w.people.addPerson(name: "Mittens")
        try w.profiles.setKind(person: mittens, .pet)
        let clean = try w.profiles.setKind(person: mittens, .person)
        try w.profiles.undo(clean)
        let restored = try w.database.queue.read { try ProfileStore.kind($0, person: mittens) }
        XCTAssertEqual(restored, .pet, "with no voice since, Undo still works")
    }

    func testAnAssistantKeepsItsVoiceStaysAPersonAndUndoClearsTheFlag() throws {
        let w = try world()
        let helper = try w.people.addPerson(name: "Helper")
        func flag() throws -> Bool? {
            try w.database.queue.read { try Bool.fetchOne($0, sql: "SELECT assistant FROM person WHERE id=?", arguments: [helper]) }
        }
        let receipt = try w.profiles.setKind(person: helper, .person, assistant: true)
        XCTAssertEqual(try flag(), true)
        XCTAssertFalse(receipt.voice, "an assistant keeps its voice")
        XCTAssertEqual(try w.database.queue.read { try ProfileStore.kind($0, person: helper) }, .person)
        try w.profiles.undo(receipt)
        XCTAssertEqual(try flag(), false)

        try w.profiles.setKind(person: helper, .person, assistant: true)
        let confirm = try w.profiles.setKind(person: helper, .person)
        XCTAssertEqual(try flag(), true, "a kind of person with no assistant answer (Claude's set_kind) keeps the mark")
        XCTAssertTrue(confirm.changes.isEmpty)
        try w.profiles.setKind(person: helper, .pet)
        XCTAssertEqual(try flag(), false, "a pet is never an assistant")
        let me = try XCTUnwrap(try w.database.queue.read { try Int64.fetchOne($0, sql: "SELECT id FROM person WHERE is_self=1") })
        XCTAssertThrowsError(try w.profiles.setKind(person: me, .person, assistant: true)) {
            XCTAssertEqual($0 as? ProfileStore.ProfileError, .isSelf)
        }
    }

    func testMarkingAsPetClearsSavedVoiceStatesAndVoiceUndoNeverRetagsAPet() throws {
        let w = try world()
        let store = SpeakerStore(database: w.database)
        let biscuit = try w.people.addPerson(name: "Biscuit")
        let saved = { (turn: Int64) in Data(#"{"id":\#(turn),"personID":\#(biscuit),"assignment":"owner","confidence":1}"#.utf8) }
        var dismissed: Int64 = 0, profile: Int64 = 0, mixed: Int64 = 0
        try w.database.queue.write { db in
            try db.execute(sql: "INSERT INTO segment(start_time,audio_path) VALUES(0,'saved')")
            let segment = db.lastInsertedRowID
            for (index, label) in ["S1", "S2"].enumerated() {
                let start = Int64(index) * 10_000
                try db.execute(sql: """
                    INSERT INTO speaker_turn(segment_id,start_time,end_time,batch_start,batch_label,embedding,loudness)
                    VALUES(?,?,?,0,?,?,-20)
                    """, arguments: [segment, start, start + 8_000, label, VoiceMath.encode(self.vector([index + 4: 1]))])
                if index == 0 { dismissed = db.lastInsertedRowID } else { mixed = db.lastInsertedRowID }
            }
            // Biscuit's line dismissed as TV, and another marked "Mixed voices": both remember Biscuit for Undo.
            let originals = Data("[".utf8) + saved(dismissed) + Data("]".utf8)
            try db.execute(sql: "INSERT INTO voice_profile(kind,reason,original_turns,created_at,updated_at) VALUES('non_person','media',?,1,1)", arguments: [originals])
            profile = db.lastInsertedRowID
            try db.execute(sql: "UPDATE speaker_turn SET suppressed_profile_id=?,suppression_owned=1 WHERE id=?", arguments: [profile, dismissed])
            try db.execute(sql: "UPDATE speaker_turn SET mixed_clip=1,training_blocked=1,mixed_original=? WHERE id=?", arguments: [saved(mixed), mixed])
        }
        func savedStates() throws -> [Data?] {
            try w.database.queue.read { db in [
                try Data.fetchOne(db, sql: "SELECT original_turns FROM voice_profile WHERE id=?", arguments: [profile]),
                try Data.fetchOne(db, sql: "SELECT mixed_original FROM speaker_turn WHERE id=?", arguments: [mixed])
            ] }
        }
        let before = try savedStates()
        let mark = Data("\"personID\":\(biscuit)".utf8)

        let receipt = try w.profiles.setKind(person: biscuit, .pet)
        for state in try savedStates() {
            let data = try XCTUnwrap(state)
            XCTAssertNil(data.range(of: mark), "a saved voice state no longer names the pet")
        }
        try w.profiles.undo(receipt)
        XCTAssertEqual(try savedStates(), before, "Undo of the kind change restores the saved assignments")

        try w.profiles.setKind(person: biscuit, .pet)
        // A state saved by an older build still naming the pet: restoring the voice must not tag it.
        try w.database.queue.write { db in
            try db.execute(sql: "UPDATE voice_profile SET original_turns=? WHERE id=?", arguments: [before[0], profile])
            try db.execute(sql: "UPDATE speaker_turn SET mixed_original=? WHERE id=?", arguments: [before[1], mixed])
        }
        try store.undoVoiceEdits([.profile(profile), .mixed([mixed])])
        try w.database.queue.read { db in
            for turn in [dismissed, mixed] {
                let row = try XCTUnwrap(try Row.fetchOne(db, sql: "SELECT person_id,assignment FROM speaker_turn WHERE id=?", arguments: [turn]))
                XCTAssertNil(row["person_id"] as Int64?, "the line comes back as unassigned speech")
                XCTAssertEqual(row["assignment"] as String, "none")
            }
            XCTAssertFalse(try ProfileStore.petHoldsVoice(db))
        }
    }

    // MARK: - Lifecycle

    func testMergeDropsAMoveBetweenTheTwoPeopleInEitherDirection() throws {
        for keepSource in [true, false] {
            let w = try world()
            let dan = try w.people.addPerson(name: "Dan"), daniel = try w.people.addPerson(name: "Daniel")
            let one = try conversation(w, start: 1_000_000), two = try conversation(w, start: 2_000_000)
            let fact = try XCTUnwrap(try learn(w, one, [candidate(dan, "project", "Deck rebuild", in: one)]).added.first)
            try w.profiles.moveFact(id: fact, to: daniel)

            let keep = keepSource ? dan : daniel
            try w.people.mergePeople(keep: keep, remove: keepSource ? daniel : dan)
            let rules = try w.database.queue.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM profile_owner_rule WHERE kind='moved'") }
            XCTAssertEqual(rules, 0, "a move to oneself blocks nothing")
            let later = try learn(w, two, [candidate(keep, "project", "deck rebuild", in: two)])
            XCTAssertEqual(later.blocked, 0)
            XCTAssertEqual(later.supported.count, 1, "later learning adds a source to the merged person's detail")
            let merged = try w.profiles.facts(person: keep)
            XCTAssertEqual(Set(merged.first?.sources.map(\.conversationID) ?? []), Set([one, two]))
        }
    }

    func testDeletingAPersonRemovesTheProfileAndUndoRestoresItExactly() throws {
        let w = try world()
        let nora = try w.people.addPerson(name: "Nora"), dan = try w.people.addPerson(name: "Dan")
        let one = try conversation(w, start: 1_000_000)
        try learn(w, one, [candidate(nora, "coffee", "Oat milk", in: one), candidate(dan, "employer", "Acme", in: one)])
        try w.profiles.addOwnerFact(person: nora, field: "relationship", value: "Partner")
        try w.profiles.stopLearning(person: nora, field: "health")
        let before = try profileRows(w)

        let undo = try w.people.deletePeople(ids: [nora])
        XCTAssertEqual(try w.profiles.facts(person: nora), [])
        XCTAssertEqual(try values(w, dan), ["Acme"], "other people's profiles stay")
        try w.database.queue.read { db in
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM profile_owner_rule WHERE person_id=?", arguments: [nora]), 0)
        }
        try w.people.undo(undo)
        XCTAssertEqual(try profileRows(w), before)
    }

    func testMergeUnionsDetailsSourcesAndRulesAndUndoSeparatesThem() throws {
        let w = try world()
        let dan = try w.people.addPerson(name: "Dan"), daniel = try w.people.addPerson(name: "Daniel")
        let one = try conversation(w, start: 1_000_000), two = try conversation(w, start: 2_000_000), three = try conversation(w, start: 3_000_000)
        try learn(w, one, [candidate(dan, "coffee", "Black", in: one), candidate(dan, "drink", "Tea", in: one, line: "t")])
        try learn(w, two, [candidate(daniel, "coffee", "black", in: two)])
        try w.profiles.addOwnerFact(person: daniel, field: "employer", value: "Acme Decks")
        try w.profiles.stopLearning(person: daniel, field: "diet")
        let tea = try XCTUnwrap(try w.profiles.facts(person: dan).first { $0.field == "drink" })
        try w.profiles.removeFact(id: tea.id)
        let before = try profileRows(w)

        let undo = try w.people.mergePeople(keep: dan, remove: daniel)
        let merged = try w.profiles.facts(person: dan)
        XCTAssertEqual(merged.map(\.displayValue).sorted(), ["Acme Decks", "Black"])
        XCTAssertEqual(Set(merged.first { $0.field == "coffee" }?.sources.map(\.conversationID) ?? []), Set([one, two]), "one detail, every source")
        XCTAssertEqual(merged.first { $0.field == "employer" }?.author, .owner)
        let later = try learn(w, three, [candidate(dan, "diet", "Vegan", in: three, line: "a"), candidate(dan, "drink", "tea", in: three, line: "b")])
        XCTAssertEqual(later.blocked, 2, "both people's rules apply to the merged person")

        try w.database.queue.write { db in try db.execute(sql: "DELETE FROM conversation WHERE id=?", arguments: [three]) }
        try w.people.undo(undo)
        XCTAssertEqual(try profileRows(w), before)

        let biscuit = try w.people.addPerson(name: "Biscuit")
        try w.profiles.setKind(person: biscuit, .pet)
        XCTAssertThrowsError(try w.people.mergePeople(keep: dan, remove: biscuit)) { XCTAssertEqual($0 as? ProfileStore.ProfileError, .kindsDiffer) }
    }

    /// H1 (release review): a merge or Mark as Pet that relabels a voice-tagged conversation with a learning job only
    /// marks the job stale. Its receipt holds the action's own rows, so Undo puts back every voice and profile row;
    /// the sources read under the old labels go in the next reconcile, in its own transaction.
    func testVoiceEditsOnAConversationWithALearningJobKeepTheirUndo() throws {
        let w = try world()
        let dan = try w.people.addPerson(name: "Dan"), daniel = try w.people.addPerson(name: "Daniel")
        let nora = try w.people.addPerson(name: "Nora")
        let one = try conversation(w, start: 1_000_000)
        try w.database.queue.write { db in
            try db.execute(sql: "INSERT INTO segment(start_time,audio_path) VALUES(1000000,'learned')")
            try db.execute(sql: """
                INSERT INTO speaker_turn(segment_id,start_time,end_time,batch_start,batch_label,embedding,loudness,person_id,assignment,owner_confirmed,confidence)
                VALUES(?,1005000,1013000,1000000,'S1',?,-20,?,'owner',1,1)
                """, arguments: [db.lastInsertedRowID, VoiceMath.encode(self.vector([3: 1])), daniel])
            try db.execute(sql: "INSERT INTO profile_learning_job(conversation_id,transcript_rev,state,created_at,updated_at) VALUES(?,0,'done',1,1)",
                           arguments: [one])
        }
        try learn(w, one, [candidate(daniel, "coffee", "Black", in: one, line: "a"), candidate(nora, "city", "Portland", in: one, line: "b")])
        func state() throws -> [[Row]] {
            let voices = try w.database.queue.read { db in [
                try Row.fetchAll(db, sql: "SELECT id,person_id,assignment,owner_confirmed,confidence FROM speaker_turn ORDER BY id"),
                try Row.fetchAll(db, sql: "SELECT id,name,aliases,kind FROM person ORDER BY id"),
                try Row.fetchAll(db, sql: "SELECT * FROM profile_learning_run ORDER BY rowid")
            ] }
            return try profileRows(w) + voices
        }
        let before = try state()

        let merge = try w.people.mergePeople(keep: dan, remove: daniel)
        XCTAssertEqual(try values(w, dan), ["Black"], "Daniel's detail joins Dan")
        XCTAssertEqual(try values(w, nora), ["Portland"], "the merge deletes no other person's sources")
        try w.people.undo(merge)
        XCTAssertEqual(try state(), before, "Undo of the merge puts back the voice and every profile row")

        let pet = try w.profiles.setKind(person: daniel, .pet)
        XCTAssertTrue(pet.voice)
        try w.profiles.undo(pet)
        XCTAssertEqual(try state(), before, "Undo of Mark as Pet puts back the voice and every profile row")

        let stale = try w.database.queue.read { try Int64.fetchOne($0, sql: "SELECT transcript_rev FROM profile_learning_job WHERE conversation_id=?", arguments: [one]) }
        XCTAssertEqual(stale, -1, "the relabeled conversation's learning is marked stale")
        try w.database.queue.write { db in try ProfileLearning.reconcile(db, now: 6_000) }
        let evidence = try w.database.queue.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM profile_fact_evidence") }
        XCTAssertEqual(evidence, 0, "the next reconcile clears the sources read under the old labels")
        let found = try w.database.queue.read { try Row.fetchOne($0, sql: "SELECT state,transcript_rev FROM profile_learning_job WHERE conversation_id=?", arguments: [one]) }
        let queued = try XCTUnwrap(found)
        XCTAssertEqual(queued["state"] as String, "queued")
        XCTAssertEqual(queued["transcript_rev"] as Int64, 0)
    }

    func testDeletingOrForgettingAConversationRemovesItsSourcesAndOnlyTheLearnedDetailsTheyAloneSupported() throws {
        let w = try world()
        let nora = try w.people.addPerson(name: "Nora")
        let one = try conversation(w, start: 1_000_000), two = try conversation(w, start: 2_000_000)
        try w.profiles.addOwnerFact(person: nora, field: "relationship", value: "Partner")
        try learn(w, one, [candidate(nora, "coffee", "Oat milk", in: one, line: "a"), candidate(nora, "city", "Portland", in: one, line: "b"),
                           candidate(nora, "relationship", "partner", in: one, line: "c")])
        try learn(w, two, [candidate(nora, "city", "Portland", in: two)])

        try w.database.queue.write { db in try db.execute(sql: "DELETE FROM conversation WHERE id=?", arguments: [one]) }
        let left = try w.profiles.facts(person: nora)
        XCTAssertEqual(left.map(\.displayValue).sorted(), ["Partner", "Portland"], "a learned detail with no source left goes; the owner's stays")
        XCTAssertEqual(left.first { $0.field == "city" }?.sources.map(\.conversationID), [two], "another source still supports it")
        XCTAssertEqual(left.first { $0.field == "relationship" }?.sources, [])

        try w.database.queue.write { db in try ProfileStore.forget(db, conversationID: two) }
        XCTAssertEqual(try values(w, nora), ["Partner"])
        let relearned = try learn(w, two, [candidate(nora, "city", "Portland", in: two)])
        XCTAssertEqual(relearned.added.count, 1, "Forget clears the run record, so the remaining words can be read again")
    }
}
