import XCTest
import GRDB
@testable import Recap

/// PT1a: every People and Topics edit, and that a later run of the processing model does not undo it.
final class PeopleTopicsTests: XCTestCase {
    private func store(_ fixture: QueueFixture) -> PeopleTopicsStore { PeopleTopicsStore(database: fixture.database, now: { 9_000_000_000_000 }) }
    private func person(_ fixture: QueueFixture, _ name: String) throws -> Int64? {
        try fixture.rows("SELECT id FROM person WHERE name=?", [name]).first?["id"]
    }
    private func topic(_ fixture: QueueFixture, _ title: String) throws -> Int64? {
        try fixture.rows("SELECT id FROM thread WHERE title=?", [title]).first?["id"]
    }
    /// Two conversations, each extracted once: Dan in the first, Daniel in the second, "Carpool" in the first.
    private func world() throws -> (QueueFixture, Int64, Int64) {
        let fixture = try QueueFixture()
        let one = try fixture.conversation([("Dan and the carpool", t0, t0 + 5_000)])
        try fixture.extract(one, extraction(title: "Carpool with Dan", gist: "Dan drives on Mondays", people: [("np1", "Dan")], threads: [("nt1", "Carpool")],
                                            items: [XItem(text: "Dan drives Monday", person: "np1", thread: "nt1")]))
        let two = try fixture.conversation([("Daniel said hi", t0 + 4_000_000, t0 + 4_005_000)])
        try fixture.extract(two, extraction(title: "Daniel on the deck", gist: "Daniel priced the deck rebuild", people: [("np1", "Daniel")],
                                            items: [XItem(text: "Daniel quoted cedar", person: "np1")]))
        return (fixture, one, two)
    }

    /// VOICE-LIST: one unreadable recap body hid every conversation on a person's page while the People
    /// list still counted them. The list keeps every linked conversation; only the bad one loses its title.
    func testPersonListSurvivesUnreadableRecapBody() throws {
        let (f, one, two) = try world(), people = store(f)
        let dan = try XCTUnwrap(try person(f, "Dan"))
        try f.write { db in
            try db.execute(sql: "INSERT OR IGNORE INTO conversation_person(conversation_id,person_id,run_id) SELECT ?,?,run_id FROM conversation_person LIMIT 1", arguments: [two, dan])
            try db.execute(sql: "UPDATE summary SET body='not json' WHERE scope='conversation' AND scope_key=?", arguments: [String(two)])
        }
        let rows = try people.conversations(person: dan)
        XCTAssertEqual(Set(rows.map(\.id)), Set([one, two]))
        XCTAssertEqual(rows.first { $0.id == two }?.title, "")
        XCTAssertEqual(rows.first { $0.id == one }?.title, "Carpool with Dan")
    }

    /// PPL2: the second recap has only a voice tag, then a stale AI spelling.
    func testOwnerVoiceCountsAndReextractionUsesOwnerIdentity() throws {
        let f = try QueueFixture(), people = store(f)
        let a = try f.conversation([("Ky will send the quote", t0, t0 + 5_000)])
        try f.extract(a, extraction(people: [("np1", "Ky Demarko")], items: [XItem(text: "Ky will send the quote", person: "np1")]))
        let ky = try XCTUnwrap(try person(f, "Ky Demarko"))
        let b = try f.conversation([("I'll send the quote Friday", t0 + 4_000_000, t0 + 4_005_000)])
        let kai = try people.addPerson(name: "Kai DeMarco")
        try f.write { db in
            try db.execute(sql: "INSERT INTO speaker_turn(segment_id,start_time,end_time,batch_start,batch_label,person_id,assignment) VALUES(1,?,?,?,'S2',?,'owner')",
                           arguments: [t0 + 4_000_000, t0 + 4_005_000, t0 + 4_000_000, kai])
        }
        XCTAssertEqual(try people.people().first { $0.id == kai }?.conversations, 1)
        XCTAssertEqual(try people.conversations(person: kai).map(\.id), [b])
        let prepared = try f.prepare(XCTUnwrap(f.desired(b).first))
        XCTAssertTrue(input(of: prepared.body).contains("Kai DeMarco (owner-named)"))
        XCTAssertTrue(input(of: prepared.body).contains("p\(kai)"))
        XCTAssertEqual(try f.respond(prepared, extraction(title: "Ky sends the quote", gist: "Ky Demarko will send it Friday.",
            people: [("np1", "Ky Demarko")], items: [XItem(text: "Ky sends it Friday", person: "np1")])), .received)
        try f.queue.applyReady()
        // #133 (security: fuzzy name matching misattributed conversations): extraction resolves a stored person only by
        // an exact name or alias, and an exact match never loses to a soundalike owner-named voice. The model ignored the
        // owner-named SPEAKERS line and wrote Ky Demarko, an exact stored name, so the item stays Ky's, in its own words;
        // the owner joins the two people with Merge (below), never the model.
        XCTAssertEqual(try f.items(b).map(\.personID), [ky])
        XCTAssertEqual(try f.items(b).map(\.text), ["Ky sends it Friday"], "a soundalike is not rewritten into the owner's spelling")
        let body = try XCTUnwrap(f.rows("SELECT body FROM summary WHERE scope='conversation' AND scope_key=?", [String(b)]).first?["body"] as String?)
        XCTAssertTrue(body.contains("Ky Demarko will send it Friday."))
        XCTAssertEqual(try people.conversations(person: kai).map(\.id), [b], "the owner's voice tag still counts")
        XCTAssertEqual(try f.count("SELECT count(*) FROM person WHERE is_self=0"), 2, "existing duplicates stay separate until Merge")
        let undo = try people.mergePeople(keep: kai, remove: ky)
        XCTAssertEqual(Set(try people.conversations(person: kai).map(\.id)), Set([a, b]))
        XCTAssertEqual(try people.people().first { $0.id == kai }?.conversations, 2, "voice and extraction must not double count")
        try people.undo(undo)
        XCTAssertEqual(try people.conversations(person: kai).map(\.id), [b])
    }

    /// #133: an old existing ref the model names without declaring resolves to that stored person by its exact name,
    /// even when this conversation's only voice is owner-tagged as a soundalike. Nothing is rewritten.
    func testOldExistingRefWithoutDeclarationKeepsItsPersonBesideOwnerTaggedSoundalikeVoice() throws {
        let f = try QueueFixture(), people = store(f)
        let a = try f.conversation([("Ky will call", t0, t0 + 5_000)])
        try f.extract(a, extraction(people: [("np1", "Ky Demarko")], items: [XItem(text: "Ky calls", person: "np1")]))
        let ky = try XCTUnwrap(try person(f, "Ky Demarko")), kai = try people.addPerson(name: "Kai DeMarco")
        let b = try f.conversation([("I'll call Friday", t0 + 4_000_000, t0 + 4_005_000)])
        try f.write { db in
            try db.execute(sql: "INSERT INTO speaker_turn(segment_id,start_time,end_time,batch_start,batch_label,person_id,assignment) VALUES(1,?,?,?,'S1',?,'owner')", arguments: [t0 + 4_000_000, t0 + 4_005_000, t0 + 4_000_000, kai])
        }
        try f.extract(b, extraction(title: "Ky calls", gist: "Ky calls Friday", items: [XItem(text: "Ky calls Friday", person: "p\(ky)")]))
        XCTAssertEqual(try f.items(b).map(\.personID), [ky])
        XCTAssertEqual(try f.items(b).map(\.text), ["Ky calls Friday"])
        let body = try XCTUnwrap(f.rows("SELECT body FROM summary WHERE scope='conversation' AND scope_key=?", [String(b)]).first?["body"] as String?)
        XCTAssertTrue(body.contains("Ky calls Friday")); XCTAssertFalse(body.contains("Kai calls"))
        XCTAssertEqual(try people.conversations(person: kai).map(\.id), [b], "the owner's voice tag still counts")
    }

    /// Naming, confirming or renaming a voice changes speaker labels only. It never queues, offers or applies a new recap;
    /// only Redo, Combine and Separate rewrite one.
    func testNamingConfirmingAndRenamingAVoiceNeverRewritesTheRecap() throws {
        let f = try QueueFixture(), people = store(f)
        let c = try f.conversation([("I'll send the quote Friday", t0, t0 + 5_000)])
        try f.extract(c, extraction(items: [XItem(text: "Someone sends the quote Friday")]))
        let jobCount = try f.jobs(c).count
        try f.write { try $0.execute(sql: "UPDATE run SET prompt_version=10,schema_version=4 WHERE kind='extract'") }
        XCTAssertEqual(try f.queue.replaceGenerations(settings: f.settings), 0)
        XCTAssertEqual(try f.jobs(c).count, jobCount)
        try f.write { db in
            try db.execute(sql: "INSERT INTO speaker_turn(segment_id,start_time,end_time,batch_start,batch_label) VALUES(1,?,?,?,'S2')", arguments: [t0, t0 + 5_000, t0])
        }
        let speakers = SpeakerStore(database: f.database, now: { f.now })
        speakers.processingEnabled = { true }; speakers.extractionSettings = { f.settings }
        let voice = try XCTUnwrap(speakers.speakers(conversationID: c).first)
        let recap = { try f.rows("SELECT body FROM summary WHERE scope='conversation' AND scope_key=?", [String(c)]).first?["body"] as String? }
        let before = try recap()
        let kai = try speakers.tag(voice, asNewPersonNamed: "Kai DeMarco")
        XCTAssertTrue(try f.desired(c).isEmpty, "naming queues nothing")
        XCTAssertNil(try f.rows("SELECT update_hint FROM conversation WHERE id=?", [c]).first?["update_hint"] as String?,
                     "naming offers no \"Update recap\"")
        let detail = try f.database.queue.read { try ProcessingStore(database: f.database).recapDetail($0, conversationID: c, importID: nil, startTime: t0, endTime: t0 + 5_000) }
        XCTAssertNil(detail.updateNote)
        // Confirming the voice again (Are these Kai?) and correcting it are label edits too.
        let named = try XCTUnwrap(speakers.speakers(conversationID: c).first)
        _ = try speakers.assign(named, to: kai)
        let other = try PeopleTopicsStore(database: f.database).addPerson(name: "Sam")
        _ = try speakers.assign(try XCTUnwrap(speakers.speakers(conversationID: c).first), to: other)
        try f.write { try people.renamePerson($0, id: kai, to: "Kai Demarko", speakers: speakers) }
        // COST1: a rename buys no extraction; the recap shows the current name locally (SummaryNamesTests).
        XCTAssertTrue(try f.desired(c).isEmpty)
        XCTAssertNil(try f.rows("SELECT update_hint FROM conversation WHERE id=?", [c]).first?["update_hint"] as String?)
        XCTAssertEqual(try recap(), before, "the recap is written once; voice edits never touch it")
    }

    @MainActor func testDuplicateSuggestionOffersMergeAndDefaultsToOwnerNameFromEitherPage() throws {
        let f = try QueueFixture(), people = store(f)
        let c = try f.conversation([("Ky calls Friday", t0, t0 + 5_000)])
        try f.extract(c, extraction(people: [("np1", "Ky Demarko")], items: [XItem(text: "Ky calls", person: "np1")]))
        let ky = try XCTUnwrap(try person(f, "Ky Demarko")), kai = try people.addPerson(name: "Kai DeMarco")
        let model = PeopleTopicsModel(database: f.database)
        model.reload()
        for id in [ky, kai] {
            let suggestion = try XCTUnwrap(model.duplicateSuggestion(id))
            XCTAssertEqual(suggestion.other.id, id == ky ? kai : ky)
            let row = try XCTUnwrap(model.people.first { $0.id == id })
            XCTAssertEqual(model.mergeOptions(person: row, suggestion: suggestion).first?.id, kai)
        }
        XCTAssertEqual(try f.count("SELECT count(*) FROM person WHERE is_self=0"), 2, "suggesting never merges")
        let jay = try people.addPerson(name: "Jay DeMarco")
        XCTAssertNil(try people.duplicateSuggestion(person: jay))
        try people.mergePeople(keep: kai, remove: ky)
        XCTAssertNil(try people.duplicateSuggestion(person: kai))
    }

    func testPeopleMergeKeepsVoiceAssignmentsAndUndoRestoresThem() throws {
        let f = try QueueFixture(), people = store(f)
        let c = try f.conversation([("Ky calls Friday", t0, t0 + 5_000)])
        let ky = try people.addPerson(name: "Ky Demarko"), kai = try people.addPerson(name: "Kai DeMarco")
        try f.write { db in
            try db.execute(sql: "INSERT INTO speaker_turn(segment_id,start_time,end_time,batch_start,batch_label,person_id,assignment) VALUES(1,?,?,?,'S1',?,'owner')", arguments: [t0, t0 + 5_000, t0, ky])
            try db.execute(sql: "INSERT INTO voice_profile(person_id,created_at,updated_at) VALUES(?,0,0)", arguments: [ky])
        }
        let undo = try people.mergePeople(keep: kai, remove: ky)
        XCTAssertEqual(try f.count("SELECT person_id FROM speaker_turn"), Int(kai))
        XCTAssertEqual(try f.count("SELECT person_id FROM voice_profile"), Int(kai))
        XCTAssertEqual(try people.conversations(person: kai).map(\.id), [c])
        try people.undo(undo)
        XCTAssertEqual(try f.count("SELECT person_id FROM speaker_turn"), Int(ky))
        XCTAssertEqual(try f.count("SELECT person_id FROM voice_profile"), Int(ky))
    }

    /// MRG1: exercise the People model's edit boundary with both profile-transfer cases.
    /// Include every sample kind accepted by this schema, not just positive tagged clips.
    @MainActor func testPeopleMergePreservesAllVoiceEvidenceAndExactUndo() throws {
        for keptHasProfile in [false, true] {
            let f = try QueueFixture(), people = store(f)
            let c = try f.conversation([("Ky calls Friday", t0, t0 + 10_000)])
            let ky = try people.addPerson(name: "Ky Demarko"), kai = try people.addPerson(name: "Kai DeMarco")
            try f.write { db in
                // Real voices: the automatic turn sounds like the samples, so the merge's rematch keeps its name.
                // The counter-example and "not them" row belong to a third, unnamed voice (turn 3).
                func axis(_ i: Int) -> Data { var v = [Float](repeating: 0, count: 256); v[i] = 1; return VoiceMath.encode(v) }
                for (offset, assignment) in [(0, "owner"), (5_000, "auto")] {
                    try db.execute(sql: "INSERT INTO speaker_turn(segment_id,start_time,end_time,batch_start,batch_label,person_id,assignment,confidence,embedding) VALUES(1,?,?,?,?,?,?,?,?)",
                        arguments: [t0 + Int64(offset), t0 + Int64(offset) + 5_000, t0 + Int64(offset), assignment, ky, assignment, assignment == "owner" ? 1.0 : 0.9, axis(0)])
                }
                try db.execute(sql: "INSERT INTO speaker_turn(segment_id,start_time,end_time,batch_start,batch_label) VALUES(1,?,?,?,'S3')", arguments: [t0 + 20_000, t0 + 25_000, t0 + 20_000])
                for id in keptHasProfile ? [ky, kai] : [ky] {
                    try db.execute(sql: "INSERT INTO voice_profile(person_id,created_at,updated_at) VALUES(?,11,22)", arguments: [id])
                    let profile = db.lastInsertedRowID
                    for (index, kind) in ["tagged", "owner_auto", "negative"].enumerated() {
                        try db.execute(sql: "INSERT INTO voice_sample(profile_id,turn_id,kind,embedding,weight,created_at) VALUES(?,?,?,?,?,?)",
                            arguments: [profile, kind == "negative" ? 3 : 1, kind, axis(kind == "negative" ? 5 : 0), Double(index + 1) / 2, 100 + index])
                    }
                    try db.execute(sql: "INSERT INTO voice_rejection(turn_id,person_id) VALUES(3,?)", arguments: [id])
                }
            }
            let before = try f.database.queue.read { try PeopleVoiceActionState.capture($0) }
            let samples = try f.rows("SELECT id,turn_id,kind,embedding,weight,created_at FROM voice_sample ORDER BY id")
            let model = PeopleTopicsModel(database: f.database)
            let undo = try XCTUnwrap(model.perform { try $0.mergePeople(keep: kai, remove: ky) })
            XCTAssertNil(model.errorText)
            XCTAssertEqual(try f.count("SELECT COUNT(*) FROM speaker_turn WHERE person_id=?", [kai]), 2, "automatic as well as owner-tagged turns keep the surviving name")
            XCTAssertEqual(try f.rows("SELECT id,turn_id,kind,embedding,weight,created_at FROM voice_sample ORDER BY id"), samples)
            XCTAssertEqual(try f.count("SELECT COUNT(*) FROM voice_sample v JOIN voice_profile p ON p.id=v.profile_id WHERE p.person_id=?", [kai]), keptHasProfile ? 6 : 3)
            XCTAssertEqual(try f.count("SELECT COUNT(*) FROM voice_rejection WHERE person_id=?", [kai]), 1)
            XCTAssertEqual(try people.conversations(person: kai).map(\.id), [c])
            let speakers = SpeakerStore(database: f.database)
            XCTAssertTrue(try speakers.speakers(conversationID: c).allSatisfy { $0.displayLabel == "Kai DeMarco" })
            try people.undo(undo)
            XCTAssertEqual(try f.database.queue.read { try PeopleVoiceActionState.capture($0) }, before)
            XCTAssertTrue(try speakers.speakers(conversationID: c).allSatisfy { $0.displayLabel == "Ky Demarko" })
            XCTAssertTrue(try f.rows("PRAGMA foreign_key_check").isEmpty)
        }
    }

    /// MRG1 audit (PR #5 case): catches a merge keeping the "not them" rows and counter-examples of corrections
    /// between the two people, so the merged voice never auto-matches the kept person; and Undo not giving them back.
    func testMergePeopleDropsCorrectionsBetweenThemAndUndoRestoresThem() throws {
        let (fixture, _, _) = try world(), people = store(fixture)
        let dan = try XCTUnwrap(try person(fixture, "Dan")), daniel = try XCTUnwrap(try person(fixture, "Daniel"))
        let voices = SpeakerStore(database: fixture.database); voices.processingEnabled = { false }
        let segment: Int64 = try XCTUnwrap(try fixture.rows("SELECT segment_id FROM transcript_chunk LIMIT 1").first?["segment_id"])
        func axis(_ i: Int) -> [Float] { var v = [Float](repeating: 0, count: 256); v[i] = 1; return v }
        let turns = try voices.commit(segmentID: segment, batchStart: t0, turns: (0..<2).map {
            SpeakerStore.NewTurn(start: t0 + Int64($0) * 2_000, end: t0 + Int64($0 + 1) * 2_000, label: "S\($0 + 1)", embedding: axis($0 + 3), loudness: -20)
        }, through: t0 + 4_000, expectedForgetRevision: 0)
        try fixture.database.queue.write { db in
            try voices.tag(db, turnIDs: [turns[0]], as: dan); try voices.tag(db, turnIDs: [turns[0]], as: daniel)   // Dan, corrected to Daniel
            try voices.tag(db, turnIDs: [turns[1]], as: daniel); try voices.tag(db, turnIDs: [turns[1]], as: dan)   // Daniel, corrected to Dan
        }
        let rejected = "SELECT COUNT(*) FROM voice_rejection WHERE person_id=? AND turn_id=?"
        let negative = "SELECT COUNT(*) FROM voice_sample v JOIN voice_profile p ON p.id=v.profile_id WHERE v.kind='negative' AND p.person_id=? AND v.turn_id=?"
        XCTAssertEqual(try fixture.count(rejected, [dan, turns[0]]), 1)
        XCTAssertEqual(try fixture.count(negative, [dan, turns[0]]), 1)
        XCTAssertEqual(try fixture.count(negative, [daniel, turns[1]]), 1)
        let before = try fixture.database.queue.read { try PeopleVoiceActionState.capture($0) }
        let undo = try people.mergePeople(keep: dan, remove: daniel)
        XCTAssertEqual(try fixture.count("SELECT person_id FROM speaker_turn WHERE id=?", [turns[0]]), Int(dan))
        XCTAssertEqual(try fixture.count("SELECT COUNT(*) FROM voice_rejection WHERE person_id=?", [dan]), 0, "the merged turns are not rejected for Dan")
        XCTAssertEqual(try fixture.count("SELECT COUNT(*) FROM voice_sample v JOIN voice_profile p ON p.id=v.profile_id WHERE v.kind='negative' AND p.person_id=?", [dan]), 0,
                       "no counter-example of Dan's own voice")
        try people.undo(undo)
        XCTAssertEqual(try fixture.count("SELECT person_id FROM speaker_turn WHERE id=?", [turns[0]]), Int(daniel))
        XCTAssertEqual(try fixture.count(rejected, [dan, turns[0]]), 1)
        XCTAssertEqual(try fixture.count(rejected, [daniel, turns[1]]), 1)
        XCTAssertEqual(try fixture.count(negative, [dan, turns[0]]), 1)
        XCTAssertEqual(try fixture.count(negative, [daniel, turns[1]]), 1, "the moved counter-example goes back to Daniel's profile")
        XCTAssertEqual(try fixture.database.queue.read { try PeopleVoiceActionState.capture($0) }, before)
        XCTAssertTrue(try fixture.rows("PRAGMA foreign_key_check").isEmpty)
    }

    /// MRG1 audit: two profiles of one voice split the match (no margin), so its other lines stay unnamed.
    /// Catches a People-screen merge that does not re-run matching: those lines must take the kept name, and Undo un-names them.
    func testPeopleMergeNamesUnnamedLinesOfTheMergedVoiceAndUndoUnnamesThem() throws {
        let (fixture, _, _) = try world(), people = store(fixture)
        let dan = try XCTUnwrap(try person(fixture, "Dan")), daniel = try XCTUnwrap(try person(fixture, "Daniel"))
        let voices = SpeakerStore(database: fixture.database); voices.processingEnabled = { false }
        let segment: Int64 = try XCTUnwrap(try fixture.rows("SELECT segment_id FROM transcript_chunk LIMIT 1").first?["segment_id"])
        var voice = [Float](repeating: 0, count: 256); voice[3] = 1
        let turns = try voices.commit(segmentID: segment, batchStart: t0, turns: (0..<3).map {
            SpeakerStore.NewTurn(start: t0 + Int64($0) * 2_000, end: t0 + Int64($0 + 1) * 2_000, label: "S\($0 + 1)", embedding: voice, loudness: -20)
        }, through: t0 + 6_000, expectedForgetRevision: 0)
        try fixture.database.queue.write { db in
            try voices.tag(db, turnIDs: [turns[0]], as: dan); try voices.tag(db, turnIDs: [turns[1]], as: daniel)
            try voices.rematch(db)
        }
        let line = "SELECT COALESCE(person_id,0) FROM speaker_turn WHERE id=?"
        XCTAssertEqual(try fixture.count(line, [turns[2]]), 0, "precondition: two equal profiles leave the third line unnamed")
        let undo = try people.mergePeople(keep: dan, remove: daniel)
        XCTAssertEqual(try fixture.count(line, [turns[2]]), Int(dan), "the merged voice names its unnamed line")
        try people.undo(undo)
        XCTAssertEqual(try fixture.count(line, [turns[2]]), 0)
        XCTAssertEqual(try fixture.count(line, [turns[1]]), Int(daniel))
    }

    /// MRG1/PPL2: profile or owner tags beat an extraction duplicate, even when both rows
    /// were previously marked owner_named. The suggestion uses the ordinary merge and Undo.
    @MainActor func testDuplicateSuggestionKeepsVoiceIdentityAndUsesOrdinaryMerge() async throws {
        for evidence in ["profile", "owner tag"] {
            let f = try QueueFixture(), people = store(f)
            _ = try f.conversation([("Ky calls Friday", t0, t0 + 5_000)])
            let ky = try people.addPerson(name: "Ky Demarko"), kai = try people.addPerson(name: "Kai DeMarco")
            try f.write { db in
                if evidence == "profile" {
                    try db.execute(sql: "INSERT INTO voice_profile(person_id,created_at,updated_at) VALUES(?,1,1)", arguments: [kai])
                } else {
                    try db.execute(sql: "INSERT INTO speaker_turn(segment_id,start_time,end_time,batch_start,batch_label,person_id,assignment) VALUES(1,?,?,?,'S1',?,'owner')", arguments: [t0, t0 + 5_000, t0, kai])
                }
            }
            let model = PeopleTopicsModel(database: f.database)
            model.reload()
            let before = try await f.database.queue.read { try PeopleVoiceActionState.capture($0) }
            for id in [ky, kai] {
                let row = try XCTUnwrap(model.people.first { $0.id == id })
                let suggestion = try XCTUnwrap(model.duplicateSuggestion(id))
                let options = model.mergeOptions(person: row, suggestion: suggestion)
                XCTAssertEqual(suggestion.keepID, kai, evidence)
                XCTAssertEqual(options.first?.id, kai, evidence)
                let selected = model.people.filter { $0.id == ky || $0.id == kai }
                XCTAssertEqual(model.mergeOptions(people: selected).first?.id, kai, "People selection")
                XCTAssertEqual(model.mergeOptions(people: selected.reversed()).first?.id, kai, "person-page picker order")
            }
            let suggestion = try XCTUnwrap(model.duplicateSuggestion(ky))
            let row = try XCTUnwrap(model.people.first { $0.id == ky })
            let options = model.mergeOptions(person: row, suggestion: suggestion)
            let keep = try XCTUnwrap(options.first?.id), remove = try XCTUnwrap(options.last?.id)
            let undo = try XCTUnwrap(model.perform { try $0.mergePeople(keep: keep, remove: remove) })
            for _ in 0..<100 {
                if model.people.filter({ !$0.isSelf }).map(\.name) == ["Kai DeMarco"] { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(model.people.filter { !$0.isSelf }.map(\.name), ["Kai DeMarco"])
            try people.undo(undo)
            let after = try await f.database.queue.read { try PeopleVoiceActionState.capture($0) }
            XCTAssertEqual(after, before)
        }
    }

    func testExtractionDoesNotAutomaticallyReuseSoundalikes() throws {
        let f = try QueueFixture(), people = store(f)
        let john = try people.addPerson(name: "John")
        let kai = try people.addPerson(name: "Kai DeMarco")
        let c = try f.conversation([("Jon and Ky will call", t0, t0 + 5_000)])
        try f.extract(c, extraction(people: [("np1", "Jon"), ("np2", "Ky Demarko"), ("np3", "Jay DeMarco")],
            items: [XItem(text: "Jon calls", person: "np1"), XItem(text: "Ky calls", person: "np2"), XItem(text: "Jay calls", person: "np3")]))
        XCTAssertFalse(try f.items(c).map(\.personID).contains(john))
        XCTAssertFalse(try f.items(c).map(\.personID).contains(kai))
        XCTAssertEqual(try f.count("SELECT count(*) FROM person WHERE is_self=0"), 5)
    }

    /// AUD-PPL2: Paula is not Paul, and an owner-named Dana Smith who is not in this conversation never
    /// rewrites another Dana's name in the stored title, gist or items.
    func testOwnerSpellingNeverRewritesSomeoneElse() throws {
        let f = try QueueFixture(), people = store(f)
        let paul = try people.addPerson(name: "Paul")
        _ = try people.addPerson(name: "Dana Smith")
        let c = try f.conversation([("Paula and Dana Lopez sorted the lease", t0, t0 + 5_000)])
        try f.extract(c, extraction(title: "Dana sends the lease", gist: "Paula picks up the kids. Dana Lopez sends the lease.",
            people: [("np1", "Paula"), ("np2", "Dana Lopez")],
            items: [XItem(text: "Paula picks up the kids", person: "np1"), XItem(text: "Dana sends the lease", person: "np2")]))
        let paula = try XCTUnwrap(try person(f, "Paula"), "Paula is a new person, not Paul")
        XCTAssertNotEqual(paula, paul)
        XCTAssertEqual(try f.items(c).map(\.text), ["Paula picks up the kids", "Dana sends the lease"])
        let body = try XCTUnwrap(f.rows("SELECT body FROM summary WHERE scope='conversation' AND scope_key=?", [String(c)]).first?["body"] as String?)
        XCTAssertTrue(body.contains("Paula picks up the kids. Dana Lopez sends the lease."), body)
        XCTAssertFalse(body.contains("Smith"), body)
        XCTAssertTrue(try people.conversations(person: paul).isEmpty)
    }

    /// AUD-PPL2: the People list count equals the person page's list; "Recognized in N" counts voice only.
    func testPersonPageHeaderCountEqualsConversationList() throws {
        let f = try QueueFixture(), people = store(f)
        let a = try f.conversation([("Dana will bring the plans", t0, t0 + 5_000)])
        try f.extract(a, extraction(people: [("np1", "Dana")], items: [XItem(text: "Dana brings the plans", person: "np1")]))
        let dana = try XCTUnwrap(try person(f, "Dana"))
        let b = try f.conversation([("I'll bring them Friday", t0 + 4_000_000, t0 + 4_005_000)])
        try f.write { db in
            try db.execute(sql: "INSERT INTO speaker_turn(segment_id,start_time,end_time,batch_start,batch_label,person_id,assignment) VALUES(1,?,?,?,'S1',?,'owner')",
                           arguments: [t0 + 4_000_000, t0 + 4_005_000, t0 + 4_000_000, dana])
        }
        let list = try people.conversations(person: dana)
        XCTAssertEqual(Set(list.map(\.id)), [a, b])
        XCTAssertEqual(try people.people().first { $0.id == dana }?.conversations, list.count)
        // The voice page's "Recognized in N" counts voice only: `a` only mentions her.
        XCTAssertEqual(try SpeakerStore(database: f.database).recognizedConversations(personID: dana), 1)
    }

    /// AUD-PPL2: months of voice-tagged turns must not stall the People list. Counting each person's
    /// conversations once walked every turn of that person per conversation (tens of seconds).
    func testPeopleListCountsStayFastWithManyVoiceTurns() throws {
        let f = try QueueFixture(), people = store(f)
        var ids: [Int64] = []
        try f.write { db in
            try db.execute(sql: "INSERT INTO segment(id,start_time,audio_path) VALUES(1,?,'v/1000-perf.opuslog')", arguments: [t0])
            for n in 0..<20 {
                try db.execute(sql: "INSERT INTO person(name,owner_named) VALUES(?,1)", arguments: ["Person \(n)"]); ids.append(db.lastInsertedRowID)
            }
            for k in 0..<1000 {
                let start = t0 + Int64(k) * 3_600_000
                try db.execute(sql: "INSERT INTO conversation(start_time,end_time,day,state) VALUES(?,?,'2026-11-12','closed')", arguments: [start, start + 1_200_000])
                for turn in 0..<40 {
                    let at = start + Int64(turn) * 20_000
                    try db.execute(sql: "INSERT INTO speaker_turn(segment_id,start_time,end_time,batch_start,batch_label,person_id,assignment) VALUES(1,?,?,?,'S1',?,'owner')",
                                   arguments: [at, at + 15_000, start, turn % 2 == 0 ? ids[0] : ids[1 + (k + turn) % 19]])
                }
            }
        }
        let started = Date()
        let rows = try people.people()
        let seconds = Date().timeIntervalSince(started)
        XCTAssertLessThan(seconds, 2, "People list must load without stalling")
        XCTAssertEqual(rows.first { $0.id == ids[0] }?.conversations, 1000)
        XCTAssertEqual(rows.first { $0.id == ids[1] }?.conversations, try people.conversations(person: ids[1]).count)
    }

    // MARK: - People

    /// Catches: Add not making a listed, owner-named person, or making a second one by the same name.
    func testAddPersonIsListedOnceAndOwnerNamed() throws {
        let fixture = try QueueFixture(), people = store(fixture)
        let id = try people.addPerson(name: "  Sarah   Ortiz ")
        XCTAssertEqual(try people.addPerson(name: "sarah ortiz"), id)
        let row = try XCTUnwrap(try people.people().first { $0.id == id })
        XCTAssertEqual(row.name, "Sarah Ortiz"); XCTAssertEqual(row.conversations, 0)
        XCTAssertEqual(try fixture.count("SELECT owner_named FROM person WHERE id=?", [id]), 1)
        XCTAssertThrowsError(try people.addPerson(name: "   ")) { XCTAssertEqual($0 as? PeopleTopicsStore.EditError, .emptyName) }
    }

    /// Catches: a rename that loses the old name, renames "Me", or takes a name another person has.
    func testRenamePersonKeepsOldNameAsAliasAndRefusesSelfAndDuplicates() throws {
        let (fixture, _, _) = try world(), people = store(fixture)
        let dan = try XCTUnwrap(try person(fixture, "Dan")), daniel = try XCTUnwrap(try person(fixture, "Daniel"))
        try people.renamePerson(id: dan, to: "Dan Reyes")
        let row = try XCTUnwrap(try people.people().first { $0.id == dan })
        XCTAssertEqual(row.name, "Dan Reyes"); XCTAssertEqual(row.aliases, ["Dan"])
        XCTAssertThrowsError(try people.renamePerson(id: daniel, to: "dan")) { XCTAssertEqual($0 as? PeopleTopicsStore.EditError, .nameTaken(dan)) }
        let me = try fixture.count("SELECT id FROM person WHERE is_self=1")
        XCTAssertThrowsError(try people.renamePerson(id: Int64(me), to: "Sam")) { XCTAssertEqual($0 as? PeopleTopicsStore.EditError, .isSelf) }
    }

    /// Catches: the model undoing an owner's rename. A rerun that says the old name must land on the renamed person.
    func testRenamedPersonSurvivesReprocessing() throws {
        let (fixture, one, _) = try world(), people = store(fixture)
        let dan = try XCTUnwrap(try person(fixture, "Dan"))
        try people.renamePerson(id: dan, to: "Dan Reyes")
        try fixture.reextract(one, model: "grok-4.7-b")
        try fixture.extract(one, extraction(people: [("np1", "Dan")], items: [XItem(text: "Dan drives Monday", person: "np1")]))
        XCTAssertEqual(try fixture.rows("SELECT name FROM person WHERE is_self=0 ORDER BY id").map { $0["name"] as String }, ["Dan Reyes", "Daniel"])
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM conversation_person WHERE conversation_id=? AND person_id=?", [one, dan]), 1)
        XCTAssertEqual(try fixture.items(one).map(\.personID), [dan])
    }

    /// Catches: a merge leaving links, items or the old name behind; and Undo not putting them back.
    func testMergePeopleMovesEverythingAndUndoRestores() throws {
        let (fixture, one, two) = try world(), people = store(fixture)
        let dan = try XCTUnwrap(try person(fixture, "Dan")), daniel = try XCTUnwrap(try person(fixture, "Daniel"))
        let undo = try people.mergePeople(keep: dan, remove: daniel)
        XCTAssertNil(try person(fixture, "Daniel"))
        XCTAssertEqual(try fixture.rows("SELECT conversation_id FROM conversation_person WHERE person_id=? ORDER BY conversation_id", [dan]).map { $0["conversation_id"] as Int64 }, [one, two])
        XCTAssertEqual(try fixture.items(two).map(\.personID), [dan])
        XCTAssertEqual(try people.people().first { $0.id == dan }?.aliases, ["Daniel"])
        XCTAssertEqual(try people.people().first { $0.id == dan }?.conversations, 2)
        try people.undo(undo)
        XCTAssertEqual(try person(fixture, "Daniel"), daniel)
        XCTAssertEqual(try fixture.rows("SELECT conversation_id FROM conversation_person WHERE person_id=?", [dan]).map { $0["conversation_id"] as Int64 }, [one])
        XCTAssertEqual(try fixture.rows("SELECT conversation_id FROM conversation_person WHERE person_id=?", [daniel]).map { $0["conversation_id"] as Int64 }, [two])
        XCTAssertEqual(try fixture.items(two).map(\.personID), [daniel])
        XCTAssertEqual(try people.people().first { $0.id == dan }?.aliases, [])
        XCTAssertThrowsError(try people.mergePeople(keep: dan, remove: dan))
    }

    /// Catches: the model bringing a merged-away person back when it hears the old name again.
    func testMergedPeopleStayMergedAfterReprocessing() throws {
        let (fixture, _, two) = try world(), people = store(fixture)
        let dan = try XCTUnwrap(try person(fixture, "Dan")), daniel = try XCTUnwrap(try person(fixture, "Daniel"))
        try people.mergePeople(keep: dan, remove: daniel)
        try fixture.reextract(two, model: "grok-4.7-b")
        try fixture.extract(two, extraction(people: [("np1", "Daniel")], items: [XItem(text: "Daniel quoted cedar", person: "np1")]))
        XCTAssertNil(try person(fixture, "Daniel"))
        XCTAssertEqual(try fixture.rows("SELECT person_id FROM conversation_person WHERE conversation_id=?", [two]).map { $0["person_id"] as Int64 }, [dan])
        XCTAssertEqual(try fixture.items(two).map(\.personID), [dan])
    }

    /// Catches: Delete removing conversations, leaving the name on items, or the name coming back on the next run.
    func testDeletePersonTakesNameOffAndStaysDeleted() throws {
        let (fixture, one, _) = try world(), people = store(fixture)
        let dan = try XCTUnwrap(try person(fixture, "Dan"))
        XCTAssertEqual(try people.deletePerson(id: dan), 1)
        XCTAssertNil(try person(fixture, "Dan"))
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM conversation WHERE id=?", [one]), 1, "the conversation stays")
        XCTAssertEqual(try fixture.items(one).map(\.personID), [nil])
        XCTAssertEqual(try fixture.items(one).count, 1, "the follow-up stays")
        try fixture.reextract(one, model: "grok-4.7-b")
        try fixture.extract(one, extraction(people: [("np1", "Dan")], items: [XItem(text: "Dan drives Monday", person: "np1")]))
        XCTAssertNil(try person(fixture, "Dan"), "a run does not make the deleted person again")
        XCTAssertEqual(try fixture.items(one).count, 1)
        // Adding the name on purpose lifts the block.
        let again = try people.addPerson(name: "Dan")
        XCTAssertEqual(try person(fixture, "Dan"), again)
    }

    /// H5: Delete on the People screen wiped the voice profile and samples with no way back.
    func testDeletePeopleUndoRestoresVoice() throws {
        let (f, _, _) = try world(), people = store(f)
        let dan = try XCTUnwrap(try person(f, "Dan"))
        try f.write { db in
            try db.execute(sql: "INSERT INTO speaker_turn(id,segment_id,start_time,end_time,batch_start,batch_label,embedding,person_id,assignment,confidence) VALUES(900,1,?,?,?,'S1',X'0001FF',?,'owner',1)",
                           arguments: [t0, t0 + 5_000, t0, dan])
            try db.execute(sql: "INSERT INTO voice_profile(id,person_id,created_at,updated_at) VALUES(900,?,1,2)", arguments: [dan])
            try db.execute(sql: "INSERT INTO voice_sample(profile_id,turn_id,kind,embedding,weight,created_at) VALUES(900,900,'tagged',X'0001FF',1,2)")
            // VT1: the questions a confirmation settled go with the person and come back with Undo.
            try db.execute(sql: "INSERT INTO setting(key,value) VALUES(?,'[900]')", arguments: [SpeakerStore.settledKey(dan)])
        }
        let undo = try people.deletePeople(ids: [dan])
        XCTAssertNil(try person(f, "Dan"))
        XCTAssertEqual(try f.count("SELECT count(*) FROM voice_sample WHERE profile_id=900"), 0)
        XCTAssertEqual(try f.count("SELECT count(*) FROM setting WHERE key=?", [SpeakerStore.settledKey(dan)]), 0)
        try people.undo(undo)
        XCTAssertEqual(try f.count("SELECT count(*) FROM setting WHERE key=? AND value='[900]'", [SpeakerStore.settledKey(dan)]), 1)
        XCTAssertEqual(try person(f, "Dan"), dan)
        XCTAssertEqual(try f.count("SELECT count(*) FROM voice_profile WHERE id=900 AND person_id=?", [dan]), 1)
        XCTAssertEqual(try f.count("SELECT count(*) FROM voice_sample WHERE profile_id=900"), 1)
        XCTAssertEqual(try f.count("SELECT count(*) FROM speaker_turn WHERE id=900 AND person_id=?", [dan]), 1)
        XCTAssertEqual(try people.conversations(person: dan).count, 1)
    }

    /// Codex audit: a voice dismissed while it was A's, restored after A merged into B, must come back as B.
    func testMergeMovesSavedVoiceStatesToTheKeptPerson() throws {
        let (f, _, _) = try world(), people = store(f)
        let dan = try XCTUnwrap(try person(f, "Dan")), daniel = try XCTUnwrap(try person(f, "Daniel"))
        try f.write { db in
            try db.execute(sql: "INSERT INTO speaker_turn(id,segment_id,start_time,end_time,batch_start,batch_label,assignment,mixed_clip,mixed_original) VALUES(901,1,?,?,?,'S1','none',1,CAST(? AS BLOB))",
                           arguments: [t0, t0 + 5_000, t0, "{\"assignment\":\"owner\",\"confidence\":1,\"id\":901,\"personID\":\(daniel)}"])
            try db.execute(sql: "INSERT INTO voice_profile(id,kind,reason,original_turns,created_at,updated_at) VALUES(902,'non_person','media',CAST(? AS BLOB),1,1)",
                           arguments: ["[{\"assignment\":\"owner\",\"confidence\":1,\"id\":903,\"personID\":\(daniel)}]"])
        }
        let undo = try people.mergePeople(keep: dan, remove: daniel)
        let mixed = try XCTUnwrap(try f.rows("SELECT CAST(mixed_original AS TEXT) AS v FROM speaker_turn WHERE id=901").first?["v"] as String?)
        let saved = try XCTUnwrap(try f.rows("SELECT CAST(original_turns AS TEXT) AS v FROM voice_profile WHERE id=902").first?["v"] as String?)
        XCTAssertTrue(mixed.contains("\"personID\":\(dan)"))
        XCTAssertTrue(saved.contains("\"personID\":\(dan)"))
        try people.undo(undo)
        let restored = try XCTUnwrap(try f.rows("SELECT CAST(original_turns AS TEXT) AS v FROM voice_profile WHERE id=902").first?["v"] as String?)
        XCTAssertTrue(restored.contains("\"personID\":\(daniel)"), "Undo puts the removed person back")
    }

    /// Catches: Me being deletable or mergeable away.
    func testSelfIsNeverDeletedOrMergedAway() throws {
        let (fixture, _, _) = try world(), people = store(fixture)
        let me = Int64(try fixture.count("SELECT id FROM person WHERE is_self=1")), dan = try XCTUnwrap(try person(fixture, "Dan"))
        XCTAssertThrowsError(try people.deletePerson(id: me))
        XCTAssertThrowsError(try people.mergePeople(keep: dan, remove: me))
    }

    /// Catches: Claude's update_person (name and aliases) writing something the screen path would not.
    func testSetPersonNameAndAliases() throws {
        let (fixture, _, _) = try world(), people = store(fixture)
        let dan = try XCTUnwrap(try person(fixture, "Dan"))
        try people.setPerson(id: dan, name: "Dan Reyes", aliases: ["Danny", "dan reyes", "Danny"])
        let row = try XCTUnwrap(try people.people().first { $0.id == dan })
        XCTAssertEqual(row.name, "Dan Reyes"); XCTAssertEqual(row.aliases, ["Danny"])
    }

    // MARK: - Topics

    /// Catches: a new topic starting empty (owner answer: it fills itself), or filling with conversations that do not match.
    func testCreatedTopicFillsWithMatchingPastConversations() throws {
        let (fixture, one, two) = try world(), topics = store(fixture)
        let id = try topics.createTopic(title: "Deck rebuild")
        XCTAssertEqual(try topics.conversations(topic: id).map(\.id), [two])
        XCTAssertNotEqual(try topics.conversations(topic: id).map(\.id), [one])
        XCTAssertEqual(try topics.topic(id)?.conversations, 1)
        XCTAssertEqual(try topics.createTopic(title: "deck REBUILD"), id, "the same name is the same topic")
    }

    /// Catches: rename, pin, hide not sticking, or a pinned topic not sorting first.
    func testRenamePinHideAndShow() throws {
        let (fixture, _, _) = try world(), topics = store(fixture)
        let carpool = try XCTUnwrap(try topic(fixture, "Carpool")), deck = try topics.createTopic(title: "Deck rebuild")
        try topics.renameTopic(id: carpool, to: "School run")
        XCTAssertEqual(try topics.topic(carpool)?.title, "School run"); XCTAssertEqual(try topics.topic(carpool)?.aliases, ["Carpool"])
        XCTAssertThrowsError(try topics.renameTopic(id: carpool, to: "deck rebuild")) { XCTAssertEqual($0 as? PeopleTopicsStore.EditError, .nameTaken(deck)) }
        try topics.setPinned(id: deck, true)
        XCTAssertEqual(try topics.topics().map(\.title), ["Deck rebuild", "School run"])
        try topics.setHidden(id: deck, true)
        XCTAssertEqual(try topics.topics().map(\.title), ["School run"])
        XCTAssertEqual(try topics.topics(hidden: true).map(\.title), ["Deck rebuild"])
        XCTAssertEqual(try topics.topics(hidden: true).first?.pinned, false, "hiding unpins")
        try topics.setHidden(id: deck, false)
        XCTAssertEqual(try topics.topics().count, 2)
    }

    /// Catches: the model renaming back, or making a second topic with the old title.
    func testRenamedTopicSurvivesReprocessing() throws {
        let (fixture, one, _) = try world(), topics = store(fixture)
        let carpool = try XCTUnwrap(try topic(fixture, "Carpool"))
        try topics.renameTopic(id: carpool, to: "School run")
        try fixture.reextract(one, model: "grok-4.7-b")
        try fixture.extract(one, extraction(threads: [("nt1", "Carpool")], items: [XItem(text: "Dan drives Monday", thread: "nt1")]))
        XCTAssertEqual(try fixture.rows("SELECT title FROM thread ORDER BY id").map { $0["title"] as String }, ["School run"])
        XCTAssertEqual(try fixture.rows("SELECT thread_id FROM conversation_thread WHERE conversation_id=?", [one]).map { $0["thread_id"] as Int64 }, [carpool])
    }

    /// TOP1: a "new" topic whose title an existing model-made topic already has links to that topic instead of making a
    /// second one, even when the request did not offer it.
    func testNewTopicWithAnExistingTitleReusesIt() throws {
        let (fixture, _, _) = try world()
        let carpool = try XCTUnwrap(try topic(fixture, "Carpool"))
        let three = try fixture.conversation([("Carpool on Tuesday", t0 + 9_000_000, t0 + 9_005_000)])
        try fixture.extract(three, extraction(threads: [("nt1", "carpool")], items: [XItem(text: "Dan drives Tuesday", thread: "nt1")]))
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM thread"), 1, "no second Carpool")
        XCTAssertEqual(try fixture.rows("SELECT thread_id FROM conversation_thread WHERE conversation_id=?", [three]).map { $0["thread_id"] as Int64 }, [carpool])
    }

    /// Catches: a reused title filing under an older one-off copy instead of the topic most conversations share.
    func testNewTopicWithADuplicatedTitleJoinsTheBusiestCopy() throws {
        let (fixture, _, _) = try world()
        let carpool = try XCTUnwrap(try topic(fixture, "Carpool"))
        // An older-looking one-off copy: a higher id would lose a tie, so give it the lower one by inserting with id 0.
        try fixture.write { try $0.execute(sql: "INSERT INTO thread(id,title) VALUES(0,'Carpool')") }
        let three = try fixture.conversation([("Carpool on Tuesday", t0 + 9_000_000, t0 + 9_005_000)])
        try fixture.extract(three, extraction(threads: [("nt1", "carpool")], items: [XItem(text: "Dan drives Tuesday", thread: "nt1")]))
        XCTAssertEqual(try fixture.rows("SELECT thread_id FROM conversation_thread WHERE conversation_id=?", [three]).map { $0["thread_id"] as Int64 }, [carpool])
    }

    /// Catches: a hidden topic still being offered to the model, or the model's own proposal bringing it back.
    func testHiddenTopicIsNotSuggestedAndNotRecreated() throws {
        let (fixture, one, _) = try world(), topics = store(fixture)
        let carpool = try XCTUnwrap(try topic(fixture, "Carpool"))
        try topics.setHidden(id: carpool, true)
        try fixture.reextract(one, model: "grok-4.7-b")
        let job = try XCTUnwrap(fixture.desired(one).first)
        let prepared = try fixture.prepare(job)
        XCTAssertFalse(try fixture.inputs(job.id).threads.contains(carpool), "a hidden topic is not in the request")
        try fixture.respond(prepared, extraction(threads: [("nt1", "Carpool")], items: [XItem(text: "Dan drives Monday", thread: "nt1")]))
        try fixture.queue.applyReady()
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM thread"), 1, "no second Carpool")
        XCTAssertEqual(try fixture.items(one).map(\.threadID), [nil])
        XCTAssertEqual(try topics.topics(hidden: true).first?.conversations, 1, "the conversation it had stays in it")
    }

    /// Catches: Delete leaving links or item labels, or the title coming back on the next run.
    func testDeleteTopicStaysDeleted() throws {
        let (fixture, one, _) = try world(), topics = store(fixture)
        let carpool = try XCTUnwrap(try topic(fixture, "Carpool"))
        XCTAssertEqual(try topics.deleteTopic(id: carpool), 1)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM conversation WHERE id=?", [one]), 1)
        XCTAssertEqual(try fixture.items(one).map(\.threadID), [nil])
        try fixture.reextract(one, model: "grok-4.7-b")
        try fixture.extract(one, extraction(threads: [("nt1", "Carpool")], items: [XItem(text: "Dan drives Monday", thread: "nt1")]))
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM thread"), 0)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM conversation_thread"), 0)
    }

    /// Catches: merge dropping links, losing the old title, or Undo not restoring both topics.
    func testMergeTopicsMovesLinksKeepsTitleAliasAndUndoRestores() throws {
        let (fixture, one, two) = try world(), topics = store(fixture)
        let carpool = try XCTUnwrap(try topic(fixture, "Carpool")), deck = try topics.createTopic(title: "Deck rebuild")
        try topics.setPinned(id: deck, true)
        let undo = try topics.mergeTopics(keep: carpool, remove: deck)
        XCTAssertNil(try topic(fixture, "Deck rebuild"))
        XCTAssertEqual(try topics.conversations(topic: carpool).map(\.id).sorted(), [one, two])
        XCTAssertEqual(try topics.topic(carpool)?.aliases, ["Deck rebuild"]); XCTAssertEqual(try topics.topic(carpool)?.pinned, true)
        // A run that proposes the merged-away title lands on the kept topic.
        try fixture.reextract(two, model: "grok-4.7-b")
        try fixture.extract(two, extraction(threads: [("nt1", "Deck rebuild")], items: [XItem(text: "Daniel quoted cedar", thread: "nt1")]))
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM thread"), 1)
        XCTAssertEqual(try fixture.items(two).map(\.threadID), [carpool])
        try topics.undo(undo)
        XCTAssertEqual(try topic(fixture, "Deck rebuild"), deck)
        XCTAssertEqual(try topics.conversations(topic: deck).map(\.id), [two])
        XCTAssertEqual(try topics.conversations(topic: carpool).map(\.id), [one])
    }

    // MARK: - Moving a conversation

    /// Catches: a conversation the owner took out of a topic coming back on the next run.
    func testRemovedConversationStaysOutAfterReprocessing() throws {
        let (fixture, one, _) = try world(), topics = store(fixture)
        let carpool = try XCTUnwrap(try topic(fixture, "Carpool"))
        let undo = try topics.remove(conversation: one, fromTopic: carpool)
        XCTAssertEqual(try topics.conversations(topic: carpool).count, 0)
        XCTAssertEqual(try fixture.items(one).map(\.threadID), [nil])
        try topics.undo(undo)
        XCTAssertEqual(try topics.conversations(topic: carpool).map(\.id), [one])
        XCTAssertEqual(try fixture.items(one).map(\.threadID), [carpool])
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM topic_membership"), 0)
        try topics.remove(conversation: one, fromTopic: carpool)
        try fixture.reextract(one, model: "grok-4.7-b")
        try fixture.extract(one, extraction(threads: [("nt1", "Carpool")], items: [XItem(text: "Dan drives Monday", thread: "nt1")]))
        XCTAssertEqual(try topics.conversations(topic: carpool).count, 0, "owner said out; the run said in")
        XCTAssertEqual(try fixture.items(one).map(\.threadID), [nil])
    }

    /// Catches: a conversation the owner put into a topic dropping out when the run does not mention it.
    func testAddedConversationStaysInAfterReprocessing() throws {
        let (fixture, one, two) = try world(), topics = store(fixture)
        let carpool = try XCTUnwrap(try topic(fixture, "Carpool"))
        try topics.add(conversation: two, toTopic: carpool)
        XCTAssertEqual(try topics.conversations(topic: carpool).map(\.id).sorted(), [one, two])
        try fixture.reextract(two, model: "grok-4.7-b")
        try fixture.extract(two, extraction(items: [XItem(text: "Daniel quoted cedar")]))
        XCTAssertEqual(try topics.conversations(topic: carpool).map(\.id).sorted(), [one, two])
        XCTAssertEqual(try topics.topics(conversation: two), [carpool])
    }

    /// Catches: a created topic's conversations being undone by a run, and Claude's set_topics not matching the screen's moves.
    func testSetTopicsMakesExactlyThoseTopics() throws {
        let (fixture, one, _) = try world(), topics = store(fixture)
        let carpool = try XCTUnwrap(try topic(fixture, "Carpool")), garden = try topics.createTopic(title: "Garden beds")
        try topics.setTopics(conversation: one, to: [garden])
        XCTAssertEqual(try topics.topics(conversation: one), [garden])
        XCTAssertEqual(try topics.conversations(topic: carpool).count, 0)
        try fixture.reextract(one, model: "grok-4.7-b")
        try fixture.extract(one, extraction(threads: [("nt1", "Carpool")], items: [XItem(text: "Dan drives Monday", thread: "nt1")]))
        XCTAssertEqual(try topics.topics(conversation: one), [garden])
        XCTAssertThrowsError(try topics.setTopics(conversation: one, to: [9_999]))
    }
}
