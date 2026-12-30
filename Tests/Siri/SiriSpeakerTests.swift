import XCTest
import GRDB
@testable import Recap

/// "Speaker 2 is Dana" runs Ask's own speaker card, so "Undo that" (and Ask's Undo) take the name off again,
/// and a speaker Siri can't pin down is refused before anything is written.
final class SiriSpeakerTests: XCTestCase {
    private struct Fixture {
        let f: SearchFixture
        let conversation: ConversationEntity
        let speakers: [ConversationSpeaker]
    }

    /// One conversation with two unnamed voices, and Dana already in Recap.
    private func fixture() throws -> Fixture {
        let f = try SearchFixture()
        try f.chunk("Let's finish the deck before Friday, and then send it over to the whole team", f.t(0), f.t(20))
        try f.drain()
        let id = try f.conversationIDs()[0]
        try f.summary(id, body: #"{"title":"Deck call","gist":"About the deck."}"#)
        try f.database.queue.write { db in
            try db.execute(sql: "INSERT INTO person(id,name,owner_named) VALUES(2,'Dana',1)")
        }
        let voices = SpeakerStore(database: f.database)
        voices.processingEnabled = { false }
        var first = [Float](repeating: 0, count: 256); first[0] = 1
        var second = [Float](repeating: 0, count: 256); second[1] = 1
        _ = try voices.commit(segmentID: 1, batchStart: f.t(0), turns: [
            .init(start: f.t(0), end: f.t(10), label: "S1", embedding: first, loudness: -20),
            .init(start: f.t(10), end: f.t(20), label: "S2", embedding: second, loudness: -20)
        ], through: f.t(20), expectedForgetRevision: 0)
        let speakers = try voices.speakers(conversationID: id)
        XCTAssertEqual(speakers.count, 2)
        XCTAssertTrue(speakers.allSatisfy { $0.personID == nil })
        let entity = ConversationEntity(id: String(id), title: "Deck call", gist: "About the deck.", day: "", place: "", people: [], startMs: 0, endMs: 0, subtitle: "")
        return Fixture(f: f, conversation: entity, speakers: speakers)
    }

    private func person(of turn: Int64, in f: SearchFixture) throws -> Int64? {
        try f.database.queue.read { db in try Int64.fetchOne(db, sql: "SELECT person_id FROM speaker_turn WHERE id=?", arguments: [turn]) }
    }

    func testSpeakerTwoIsDanaAndUndoThatTakesItOff() async throws {
        let x = try fixture()
        let dana = PersonEntity(id: "2", name: "Dana", lastMentioned: "")
        let second = try XCTUnwrap(x.speakers.last), first = try XCTUnwrap(x.speakers.first)
        let outcome = await NameSpeakerIntent(conversation: x.conversation, speaker: "Speaker 2", person: dana, database: x.f.database).edit()
        XCTAssertEqual(outcome, .done("\(second.displayLabel) in “Deck call” is now Dana."))
        XCTAssertTrue(outcome.spoken.contains("undo that"))
        XCTAssertEqual(try person(of: second.turnIDs[0], in: x.f), 2)
        XCTAssertNil(try person(of: first.turnIDs[0], in: x.f))
        let cards = try await x.f.database.queue.read { db in try String.fetchAll(db, sql: "SELECT kind||':'||state FROM ask_action") }
        XCTAssertEqual(cards, ["correct_speaker:added"])

        let undone = await UndoLastChangeIntent(database: x.f.database).edit()
        XCTAssertEqual(undone, .done("Undid naming that speaker."))
        XCTAssertNil(try person(of: second.turnIDs[0], in: x.f))
        let after = try await x.f.database.queue.read { db in try String.fetchAll(db, sql: "SELECT kind||':'||state FROM ask_action") }
        XCTAssertEqual(after, ["correct_speaker:undone"])
    }

    func testANewNameAddsThePersonAndUndoThatRemovesThem() async throws {
        let x = try fixture()
        let first = try XCTUnwrap(x.speakers.first)
        let outcome = await NameSpeakerIntent(conversation: x.conversation, speaker: "the first speaker", newName: "Marcus", database: x.f.database).edit()
        XCTAssertEqual(outcome, .done("\(first.displayLabel) in “Deck call” is now Marcus."))
        let marcus = try await x.f.database.queue.read { db in try Int64.fetchOne(db, sql: "SELECT id FROM person WHERE name='Marcus'") }
        let added = try XCTUnwrap(marcus)
        XCTAssertEqual(try person(of: first.turnIDs[0], in: x.f), added)
        let cards = try await x.f.database.queue.read { db in try String.fetchAll(db, sql: "SELECT kind FROM ask_action") }
        XCTAssertEqual(cards, ["name_speaker"])

        let undone = await UndoLastChangeIntent(database: x.f.database).edit()
        XCTAssertEqual(undone, .done("Undid naming that speaker."))
        let gone = try await x.f.database.queue.read { db in try Int.fetchOne(db, sql: "SELECT count(*) FROM person WHERE name='Marcus'") }
        XCTAssertEqual(gone, 0)
        XCTAssertNil(try person(of: first.turnIDs[0], in: x.f))
    }

    func testAmbiguousOrUnknownSpeakerIsRefusedAndNothingChanges() async throws {
        let x = try fixture()
        let dana = PersonEntity(id: "2", name: "Dana", lastMentioned: "")
        let ambiguous = await NameSpeakerIntent(conversation: x.conversation, speaker: "the speaker", person: dana, database: x.f.database).edit()
        XCTAssertFalse(ambiguous.isDone)
        XCTAssertTrue(ambiguous.text.hasPrefix("More than one speaker fits"), ambiguous.text)
        let missing = await NameSpeakerIntent(conversation: x.conversation, speaker: "Speaker 5", person: dana, database: x.f.database).edit()
        XCTAssertFalse(missing.isDone)
        XCTAssertTrue(missing.text.contains("isn't one of the speakers"), missing.text)
        let nobody = await NameSpeakerIntent(conversation: x.conversation, speaker: "Speaker 2", database: x.f.database).edit()
        XCTAssertFalse(nobody.isDone)

        let cards = try await x.f.database.queue.read { db in try Int.fetchOne(db, sql: "SELECT count(*) FROM ask_action") }
        XCTAssertEqual(cards, 0)
        for speaker in x.speakers { XCTAssertNil(try person(of: speaker.turnIDs[0], in: x.f)) }
    }

    func testSpeakerWordsResolveAgainstTheLabelsTheAppShows() {
        func voice(_ number: Int, person: Int64? = nil, name: String? = nil, cluster: Int64? = nil) -> ConversationSpeaker {
            ConversationSpeaker(number: number, turnIDs: [Int64(number) * 10], personID: person, personName: name, isOwner: false,
                                assignment: person == nil ? .none : .auto, confidence: person == nil ? nil : 0.65, seconds: 5,
                                firstStart: Int64(number), clusters: cluster.map { [$0] } ?? [])
        }
        let speakers = [voice(1, cluster: 3), voice(2, person: 2, name: "Dana Smith"), voice(3)]
        XCTAssertEqual(SiriSpeakers.match("Voice 3", among: speakers), .found(speakers[0]))
        XCTAssertEqual(SiriSpeakers.match("Dana Smith?", among: speakers), .found(speakers[1]))
        XCTAssertEqual(SiriSpeakers.match("dana", among: speakers), .found(speakers[1]))
        XCTAssertEqual(SiriSpeakers.match("Speaker 3", among: speakers), .found(speakers[2]))
        XCTAssertEqual(SiriSpeakers.match("speaker number three", among: speakers), .found(speakers[2]))
        // Two voices have no name yet, so "the unknown speaker" could be either.
        guard case .refused(let reason) = SiriSpeakers.match("the unknown speaker", among: speakers) else { return XCTFail("Expected a refusal") }
        XCTAssertTrue(reason.hasPrefix("More than one speaker fits"), reason)
        guard case .refused = SiriSpeakers.match("Speaker 7", among: speakers) else { return XCTFail("Expected a refusal") }
    }

    /// A position ("Speaker 2", "the first speaker") only ever means a voice with no name: it never re-assigns a named
    /// voice or the owner's own, and asks for the name the app shows instead.
    func testPositionNeverPicksANamedVoiceOrTheOwner() {
        func voice(_ number: Int, person: Int64? = nil, name: String? = nil, owner: Bool = false, cluster: Int64? = nil) -> ConversationSpeaker {
            ConversationSpeaker(number: number, turnIDs: [Int64(number) * 10], personID: person, personName: name, isOwner: owner,
                                assignment: owner ? .owner : (person == nil ? .none : .auto), confidence: person == nil ? nil : 0.65, seconds: 5,
                                firstStart: Int64(number), clusters: cluster.map { [$0] } ?? [])
        }
        let speakers = [voice(1, person: 1, name: "Me", owner: true), voice(2, person: 2, name: "Bob"), voice(3, cluster: 7)]
        for said in ["Speaker 1", "the first speaker", "Speaker 2", "the second speaker", "2"] {
            guard case .refused(let reason) = SiriSpeakers.match(said, among: speakers) else { return XCTFail("\(said) must be refused") }
            XCTAssertTrue(reason.contains("name Recap shows"), reason)
            XCTAssertTrue(reason.contains("Voice 7"), reason)
            XCTAssertTrue(reason.hasSuffix("Nothing changed."), reason)
        }
        XCTAssertEqual(SiriSpeakers.match("Speaker 3", among: speakers), .found(speakers[2]))
        XCTAssertEqual(SiriSpeakers.match("the third speaker", among: speakers), .found(speakers[2]))
        XCTAssertEqual(SiriSpeakers.match("Voice 7", among: speakers), .found(speakers[2]))
        XCTAssertEqual(SiriSpeakers.match("Bob", among: speakers), .found(speakers[1]))
        XCTAssertEqual(SiriSpeakers.match("Me", among: speakers), .found(speakers[0]))
    }

    func testSpeakerTwoIsNotAnAlreadyNamedVoiceAndNothingIsWritten() async throws {
        let x = try fixture()
        let first = try XCTUnwrap(x.speakers.first), second = try XCTUnwrap(x.speakers.last)
        let dana = PersonEntity(id: "2", name: "Dana", lastMentioned: "")
        // Name the first voice Dana, then try to re-assign it by position to someone else.
        let named = await NameSpeakerIntent(conversation: x.conversation, speaker: first.displayLabel, person: dana, database: x.f.database).edit()
        XCTAssertTrue(named.isDone, named.text)
        try await x.f.database.queue.write { db in try db.execute(sql: "INSERT INTO person(id,name,owner_named) VALUES(3,'Eve',1)") }
        let eve = PersonEntity(id: "3", name: "Eve", lastMentioned: "")
        let outcome = await NameSpeakerIntent(conversation: x.conversation, speaker: "the first speaker", person: eve, database: x.f.database).edit()
        XCTAssertFalse(outcome.isDone)
        XCTAssertTrue(outcome.text.contains("name Recap shows"), outcome.text)
        XCTAssertEqual(try person(of: first.turnIDs[0], in: x.f), 2)
        XCTAssertNil(try person(of: second.turnIDs[0], in: x.f))
    }
}
