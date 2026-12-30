import GRDB
import XCTest
@testable import Recap

/// NAME1: tapping a name or "someone" lets the owner fix the word without a model call. Naming a voice fills
/// the word and every other place linked to the same voice.
final class RecapNameFixTests: XCTestCase {
    private var token: String { "{voice:1:\(t0):\(t0 + 60_000)}" }
    private var line: VoiceFill.Line { VoiceFill.Line(segmentID: 1, start: t0, end: t0 + 60_000) }
    private let maya = ProcessingStore.NamedPerson(id: 7, name: "Maya Lee")

    private func person(_ db: Database, _ name: String) throws -> Int64 {
        try db.execute(sql: "INSERT INTO person(name,owner_named) VALUES(?,1)", arguments: [name])
        return db.lastInsertedRowID
    }
    private func turn(_ db: Database, person: Int64?) throws {
        try db.execute(sql: """
            INSERT INTO speaker_turn(segment_id,start_time,end_time,batch_start,batch_label,person_id,assignment,confidence) VALUES(1,?,?,?,?,?,?,?)
            """, arguments: [t0, t0 + 60_000, t0, "S1", person, person == nil ? "none" : "owner", person == nil ? nil : 1.0])
    }
    private func gist(_ f: QueueFixture, _ id: Int64) throws -> String? {
        try f.database.queue.read { try RecapLineEdit.currentSummary($0, conversationID: id) }
    }
    private func layout(_ f: QueueFixture, _ id: Int64) throws -> RecapLayout.Group? {
        try RecapLayout.decode(try f.database.queue.read {
            try String.fetchOne($0, sql: "SELECT layout FROM summary WHERE scope='conversation' AND scope_key=?", arguments: [String(id)])
        })?.groups.first
    }
    private func find(_ f: QueueFixture, _ id: Int64, _ target: RecapNameFix.Target, people: [ProcessingStore.NamedPerson] = []) throws -> RecapNameFix.Found? {
        try f.database.queue.read { db in try RecapNameFix.find(db, database: f.database, conversationID: id, target: target, people: people) }
    }
    private func name(_ f: QueueFixture, _ id: Int64, _ target: RecapNameFix.Target, _ found: RecapNameFix.Found, as name: String,
                      owner: Bool = false, people: [ProcessingStore.NamedPerson] = []) throws -> RecapNameFix.TextReceipt? {
        try f.database.queue.write { db in
            try RecapNameFix.name(db, database: f.database, conversationID: id, target: target, found: found,
                                  as: RecapNameFix.Pick(name: name, owner: owner), people: people, at: f.now)
        }
    }

    // MARK: Words

    func testReferencesAreNamesAndEverySomeoneInReadingOrder() {
        let text = "Someone told Maya that someone’s dog barks; Mayan food is not Maya Lee."
        let found = RecapNameFix.references(in: text, matcher: SummaryNames.Matcher(people: [maya]))
        XCTAssertEqual(found.map { String(text[$0.range]) }, ["Someone", "Maya", "someone", "Maya Lee"])
        XCTAssertEqual(found.map(\.personID), [nil, 7, nil, 7])
        XCTAssertEqual(RecapNameFix.replacing(text, reference: found[0], with: .init(name: "Dana")).prefix(10), "Dana told ")
        XCTAssertEqual(RecapNameFix.replacing(text, reference: found[0], with: .init(name: "Me", owner: true)).prefix(9), "You told ")
        XCTAssertTrue(RecapNameFix.replacing(text, reference: found[2], with: .init(name: "Me", owner: true)).contains("Maya that your dog"),
                      "the owner's own: someone's reads your")
        XCTAssertTrue(RecapNameFix.replacing(text, reference: found[1], with: .init(name: "Dana Ray")).hasPrefix("Someone told Dana Ray that"))
    }

    func testProseLeavesOutRunInHeadingsAndCitations() {
        let body = "*Someone new.* Someone called[[someone-1]].\n\n> Someone said no[[line:1:2:3]]."
        let found = RecapNameFix.references(inProse: body, matcher: SummaryNames.Matcher(people: []))
        XCTAssertEqual(found.count, 2)
        XCTAssertEqual(found.map { $0.range.lowerBound.utf16Offset(in: body) }, [15, 47])
    }

    func testALinkNamesItsPlaceIndexAndWord() throws {
        for place in [RecapNameFix.Place.point("a b/c?d"), .gist, .prose("auto-2")] {
            let target = RecapNameFix.Target(place: place, index: 3, word: "someone")
            XCTAssertEqual(RecapNameFix.target(try XCTUnwrap(RecapNameFix.url(target))), target)
        }
        XCTAssertNil(RecapNameFix.target(try XCTUnwrap(URL(string: "recap-person://7"))))
        XCTAssertNil(RecapNameFix.target(try XCTUnwrap(URL(string: "recap-name://gist?n=1"))), "no word: never edited blind")
        XCTAssertEqual(RecapNameFix.groupIndex("template-4"), 4)
        XCTAssertNil(RecapNameFix.groupIndex("follow-ups"))
    }

    func testDrawingATemplateKeepsWhereEachTokenAndWordLands() {
        let drawn = RecapNameFix.draw("\(token) met someone. {voice:1:5:6} left.") { $0 == self.line ? .person(id: 7, name: "Maya") : .someone }
        XCTAssertEqual(drawn.text, "Maya met someone. Someone left.")
        XCTAssertEqual(drawn.tokens.map(\.drawn), [NSRange(location: 0, length: 4), NSRange(location: 18, length: 7)])
        XCTAssertEqual(drawn.tokens.first?.line, line)
        XCTAssertEqual(drawn.literals.first?.drawn, 4)
        XCTAssertEqual(drawn.text, VoiceFill.render("\(token) met someone. {voice:1:5:6} left.") { $0 == self.line ? .person(id: 7, name: "Maya") : .someone })
    }

    // MARK: Whose voice

    func testOnlyTheVoiceTheWordStandsForIsNamed() {
        func voice(_ number: Int, person: Int64? = nil, clean: Bool = true, owner: Bool = false) -> ConversationSpeaker {
            ConversationSpeaker(number: number, turnIDs: [Int64(number)], personID: person, personName: person.map { "P\($0)" }, isOwner: owner,
                                assignment: person == nil ? .none : .owner, confidence: nil, seconds: 5, firstStart: Int64(number),
                                hasCleanClip: clean)
        }
        let someone = RecapNameFix.Reference(range: "x".startIndex..<"x".endIndex, personID: nil, display: "someone")
        let me = voice(1, person: 1, owner: true), unknown = voice(2), mixed = voice(3, clean: false), other = voice(4)
        XCTAssertEqual(RecapNameFix.voiceChange(for: someone, lines: [(10, me), (11, unknown)], to: 9), .voice(number: 2),
                       "the owner telling someone something: only the unknown voice is named")
        XCTAssertEqual(RecapNameFix.voiceChange(for: someone, lines: [(10, mixed), (11, me), (12, mixed)], to: 9),
                       .lines(number: 3, lineIDs: [10, 12]), "a mixed voice: its lines only, nothing learned")
        XCTAssertEqual(RecapNameFix.voiceChange(for: someone, lines: [(10, unknown), (11, other)], to: 9), .none, "two unknown voices: no guess")
        XCTAssertEqual(RecapNameFix.voiceChange(for: someone, lines: [(10, me)], to: 9), .none)
        let dan = RecapNameFix.Reference(range: someone.range, personID: 5, display: "Dan")
        XCTAssertEqual(RecapNameFix.voiceChange(for: dan, lines: [(10, voice(2, person: 5)), (11, me)], to: 9), .voice(number: 2),
                       "a wrong name: that voice is changed to the right person")
        XCTAssertEqual(RecapNameFix.voiceChange(for: dan, lines: [(10, voice(2, person: 5))], to: 5), .none, "already them")
    }

    // MARK: In the recap

    /// The word is a voice token: naming the voice fills it in, in the gist and the item alike, and the word itself is
    /// then left alone (no owner edit, so it keeps following the voice).
    func testAWordThatIsAVoiceFillsInFromTheVoice() throws {
        let f = try QueueFixture()
        let id = try f.conversation([("I can cover the banner if you do the permit.", t0, t0 + 60_000)])
        try f.extract(id, extraction(gist: "{c1} offered to cover the banner.", items: [XItem(kind: "promise", text: "{c1} will order the banner")]))
        let uid = try XCTUnwrap(try f.items(id).first).uid
        let point = RecapNameFix.Target(place: .point(uid), index: 0, word: "Someone")
        let found = try XCTUnwrap(try find(f, id, point))
        XCTAssertTrue(found.token)
        XCTAssertEqual(found.lines, [line])
        XCTAssertEqual(try find(f, id, RecapNameFix.Target(place: .gist, index: 0, word: "Someone"))?.lines, [line])
        XCTAssertNil(try find(f, id, RecapNameFix.Target(place: .point(uid), index: 0, word: "Maya")), "a word that is not there")

        try f.write { db in
            try turn(db, person: try person(db, "Maya"))
            try VoiceFill.refresh(db, speakers: SpeakerStore(database: f.database), conversationID: id)
        }
        XCTAssertNil(try name(f, id, point, found, as: "Maya"), "the voice already filled it in")
        XCTAssertEqual(try f.items(id).map(\.text), ["Maya will order the banner"])
        XCTAssertEqual(try f.items(id).map(\.ownerState), ["none"])
        XCTAssertEqual(try gist(f, id), "Maya offered to cover the banner.")
    }

    /// No voice behind the word: it changes as the owner's own edit would, kept across a rewrite, and Undo puts it back.
    func testAWordWithNoVoiceChangesAsTheOwnersEditWithUndo() throws {
        let f = try QueueFixture()
        let id = try f.conversation([("Bring the cake on Sunday.", t0, t0 + 60_000)])
        try f.extract(id, extraction(gist: "Someone asked for cake.", items: [XItem(kind: "fact", text: "Someone will bring the cake")]))
        let uid = try XCTUnwrap(try f.items(id).first).uid
        let point = RecapNameFix.Target(place: .point(uid), index: 0, word: "Someone")
        let found = try XCTUnwrap(try find(f, id, point))
        XCTAssertFalse(found.token)
        XCTAssertEqual(found.lines.map(\.segmentID), [1], "the line the recap line cites")
        let receipt = try XCTUnwrap(try name(f, id, point, found, as: "Me", owner: true))
        XCTAssertEqual(try f.items(id).map(\.text), ["You will bring the cake"])
        XCTAssertEqual(try f.items(id).map(\.ownerState), ["edited"])

        let summary = RecapNameFix.Target(place: .gist, index: 0, word: "Someone")
        let gistFound = try XCTUnwrap(try find(f, id, summary))
        XCTAssertNotNil(try name(f, id, summary, gistFound, as: "Dana"))
        XCTAssertEqual(try gist(f, id), "Dana asked for cake.")

        try f.write { db in try RecapNameFix.undo(db, database: f.database, receipt) }
        XCTAssertEqual(try f.items(id).map(\.text), ["Someone will bring the cake"])
        XCTAssertEqual(try f.items(id).map(\.ownerState), ["none"])
        XCTAssertNil(try name(f, id, point, RecapNameFix.Found(text: "Something else", reference: found.reference), as: "Dana"),
                     "a recap that changed under the screen is never edited")
    }

    /// NAME2: "Add New" for someone talked about without a voice now creates a People entry as well as fixing the word.
    /// It reuses an existing person with that name, and Undo removes only a person it created.
    func testAddNewKeepsThePersonWhenNoVoiceIsNamed() throws {
        let f = try QueueFixture()
        let id = try f.conversation([("Krysta sent the budget over.", t0, t0 + 60_000)])
        try f.extract(id, extraction(gist: "Someone sent the budget.", items: []))
        let summary = RecapNameFix.Target(place: .gist, index: 0, word: "Someone")
        let found = try XCTUnwrap(try find(f, id, summary))
        let made = try f.database.queue.write { db -> RecapNameFix.Kept? in
            let kept = try RecapNameFix.keepPerson(db, database: f.database, named: "Krista")
            _ = try RecapNameFix.name(db, database: f.database, conversationID: id, target: summary, found: found,
                                      as: RecapNameFix.Pick(name: "Krista"), people: [], at: f.now)
            return kept
        }
        let kept = try XCTUnwrap(made)
        let krista = kept.id
        XCTAssertNil(kept.unblocked)
        XCTAssertEqual(try gist(f, id), "Krista sent the budget.")
        XCTAssertTrue(try PeopleTopicsStore(database: f.database).people().contains { $0.id == krista && $0.name == "Krista" },
                      "the new person is in People")

        let again = try f.database.queue.write { try RecapNameFix.keepPerson($0, database: f.database, named: "krista") }
        XCTAssertNil(again, "the same name again is the same person, not a duplicate")

        let ai = try f.database.queue.write { db -> Int64 in
            try db.execute(sql: "INSERT INTO person(name,owner_named) VALUES('Scott',0)")
            return db.lastInsertedRowID
        }
        XCTAssertNil(try f.database.queue.write { try RecapNameFix.keepPerson($0, database: f.database, named: "Scott") })
        XCTAssertTrue(try PeopleTopicsStore(database: f.database).people().contains { $0.id == ai }, "a person Recap made is shown, not doubled")

        try f.database.queue.write { try RecapNameFix.forgetKept($0, kept) }
        XCTAssertFalse(try PeopleTopicsStore(database: f.database).people().contains { $0.id == krista }, "Undo takes the new person away")
    }

    /// Release review R5 (#1054): Add New on a name the owner had removed lifts the block; Undo puts it back.
    func testUndoOfAddNewPutsBackABlockItLifted() throws {
        let f = try QueueFixture()
        try f.database.queue.write { db in
            try db.execute(sql: "INSERT INTO entity_block(kind,key) VALUES('person',?)", arguments: [PeopleTopicsStore.key("Krista")])
        }
        let kept = try XCTUnwrap(try f.database.queue.write { try RecapNameFix.keepPerson($0, database: f.database, named: "Krista") })
        XCTAssertEqual(kept.unblocked, PeopleTopicsStore.key("Krista"))
        let blocks = { try f.database.queue.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM entity_block WHERE kind='person'") ?? 0 } }
        XCTAssertEqual(try blocks(), 0, "adding the person lifts the block")
        try f.database.queue.write { try RecapNameFix.forgetKept($0, kept) }
        XCTAssertEqual(try blocks(), 1, "Undo puts the block back")
    }

    /// Prose is changed in place, kept in Versions, and still follows the voices it names elsewhere.
    func testProseChangesTheWordAndStillFollowsItsOtherVoices() throws {
        let f = try QueueFixture()
        let id = try f.conversation([("I can cover the banner if you do the permit.", t0, t0 + 60_000)])
        try f.extract(id, extraction(gist: "The banner is covered.", items: [XItem(kind: "promise", text: "The banner gets ordered")]))
        let uid = try XCTUnwrap(try f.items(id).first).uid
        let original = RecapLayout(groups: [.init(heading: "Plans", items: [uid], body: "Someone told someone to order it[[\(uid)]].",
                                                  bodyTemplate: "\(token) told someone to order it[[\(uid)]].")])
        try f.write { db in
            try db.execute(sql: "UPDATE summary SET layout=? WHERE scope='conversation' AND scope_key=?", arguments: [original.encoded(), String(id)])
        }
        let versions = try f.count("SELECT count(*) FROM recap_version WHERE conversation_id=?", [id])
        let second = RecapNameFix.Target(place: .prose("template-0"), index: 1, word: "someone")
        let found = try XCTUnwrap(try find(f, id, second))
        XCTAssertFalse(found.token, "plain text in the template")
        let receipt = try XCTUnwrap(try name(f, id, second, found, as: "Dana"))
        XCTAssertEqual(try layout(f, id)?.body, "Someone told Dana to order it[[\(uid)]].")
        XCTAssertEqual(try layout(f, id)?.bodyTemplate, "\(token) told Dana to order it[[\(uid)]].")
        XCTAssertEqual(try f.count("SELECT count(*) FROM recap_version WHERE conversation_id=? AND source=?", [id, RecapNameFix.versionSource]), 1)
        XCTAssertEqual(try f.count("SELECT count(*) FROM recap_version WHERE conversation_id=?", [id]), versions + 1)

        try f.write { db in
            try turn(db, person: try person(db, "Maya"))
            try VoiceFill.refresh(db, speakers: SpeakerStore(database: f.database), conversationID: id)
        }
        XCTAssertEqual(try layout(f, id)?.body, "Maya told Dana to order it[[\(uid)]].", "the other voice still fills in")

        try f.write { db in try RecapNameFix.undo(db, database: f.database, receipt) }
        XCTAssertEqual(try layout(f, id), original.groups.first)
    }

    /// The token itself, named by hand (the voice could not be): the owner's pick replaces the token there.
    func testATokenInProseNamedByHandStopsFollowingThatVoiceThereOnly() throws {
        let f = try QueueFixture()
        let id = try f.conversation([("I can cover the banner if you do the permit.", t0, t0 + 60_000)])
        try f.extract(id, extraction(gist: "The banner is covered.", items: [XItem(kind: "promise", text: "The banner gets ordered")]))
        let uid = try XCTUnwrap(try f.items(id).first).uid
        let start = RecapLayout(groups: [.init(heading: "Plans", items: [uid], body: "Someone ordered it[[\(uid)]].",
                                               bodyTemplate: "\(token) ordered it[[\(uid)]].")])
        try f.write { db in
            try db.execute(sql: "UPDATE summary SET layout=? WHERE scope='conversation' AND scope_key=?", arguments: [start.encoded(), String(id)])
        }
        let target = RecapNameFix.Target(place: .prose("template-0"), index: 0, word: "Someone")
        let found = try XCTUnwrap(try find(f, id, target))
        XCTAssertTrue(found.token)
        XCTAssertNotNil(try name(f, id, target, found, as: "Me", owner: true))
        XCTAssertEqual(try layout(f, id)?.body, "You ordered it[[\(uid)]].")
        XCTAssertEqual(try layout(f, id)?.bodyTemplate, "You ordered it[[\(uid)]].")
    }
}
