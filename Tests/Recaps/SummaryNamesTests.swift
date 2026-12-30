import XCTest
import SwiftUI
@testable import Recap

/// SUM1: names in summary text are tinted (and linked where tappable); voice labels read "someone".
final class SummaryNamesTests: XCTestCase {
    private let people: [ProcessingStore.NamedPerson] = [
        .init(id: 1, name: "Dana Whitfield"), .init(id: 2, name: "Priya"), .init(id: 3, name: "Dan Ortiz"), .init(id: 4, name: "Dana Kim")
    ]

    func testCleanReplacesVoiceLabelsWithSomeone() {
        XCTAssertEqual(SummaryNames.clean("Voice 3 will call the bank."), "Someone will call the bank.")
        XCTAssertEqual(SummaryNames.clean("You asked Speaker 2 about it. Voice 12's car is fixed."),
                       "You asked someone about it. Someone's car is fixed.")
        XCTAssertEqual(SummaryNames.clean("Priya: SPK 4 agreed"), "Priya: Someone agreed")
        XCTAssertEqual(SummaryNames.clean("The voice memo has 3 parts; Voiceover works."), "The voice memo has 3 parts; Voiceover works.")
        XCTAssertEqual(SummaryNames.clean(""), "")
    }

    func testMentionsMatchWholeNamesAndUniqueFirstNamesWithoutOverlap() {
        let text = "Priya and Dana Whitfield agreed; Dan said Danabot is fine. Dana will call."
        let found = SummaryNames.mentions(in: text, people: people)
        XCTAssertEqual(found.map { String(text[$0.range]) }, ["Priya", "Dana Whitfield", "Dan"])
        XCTAssertEqual(found.map(\.personID), [2, 1, 3])
        // "Dana" alone is shared by two people, so it is left plain; "Danabot" is not a name.
        XCTAssertFalse(found.contains { text[$0.range] == "Dana" })
        XCTAssertEqual(SummaryNames.mentions(in: "Priya's plan", people: people).map(\.personID), [2])
        XCTAssertTrue(SummaryNames.mentions(in: "priya lowercase", people: people).isEmpty)
        XCTAssertTrue(SummaryNames.mentions(in: "Voice 3 spoke", people: [.init(id: 9, name: "Voice 3")]).isEmpty)
    }

    func testRenamedAndMergedAliasesDisplayCurrentLinkedName() throws {
        let f = try QueueFixture(), store = PeopleTopicsStore(database: f.database)
        let c = try f.conversation([("Ky sends the quote", t0, t0 + 5_000)])
        try f.extract(c, extraction(people: [("np1", "Ky Demarko")], items: [XItem(text: "Ky sends the quote", person: "np1")]))
        let ky = try XCTUnwrap(store.people().first { $0.name == "Ky Demarko" }?.id)
        let kai = try store.addPerson(name: "Kai DeMarco")
        try store.mergePeople(keep: kai, remove: ky)
        let detail = try f.database.queue.read { try f.store.recapDetail($0, conversationID: c, importID: nil, startTime: t0, endTime: t0 + 5_000) }
        let linked = SummaryNames.attributed("Ky sends the quote", people: detail.people, linked: true)
        XCTAssertEqual(String(linked.characters), "Kai sends the quote")
        XCTAssertEqual(String(SummaryNames.attributed("Ky Demarko sends the quote", people: detail.people, linked: true).characters), "Kai DeMarco sends the quote")
        XCTAssertEqual(linked.runs.first?.link, SummaryNames.url(kai))
        try store.renamePerson(id: kai, to: "Kai Demarko")
        let renamed = try f.database.queue.read { try f.store.recapDetail($0, conversationID: c, importID: nil, startTime: t0, endTime: t0 + 5_000) }
        XCTAssertEqual(String(SummaryNames.attributed("Ky Demarko sends the quote", people: renamed.people, linked: true).characters), "Kai Demarko sends the quote")
    }

    func testSpellingOnlyRenameKeepsOldSummaryLinks() throws {
        let f = try QueueFixture(), store = PeopleTopicsStore(database: f.database)
        let id = try store.addPerson(name: "Kai DeMarco")
        try store.renamePerson(id: id, to: "KAI DEMARCO")
        let person = try XCTUnwrap(store.people().first { $0.id == id })
        let names: [ProcessingStore.NamedPerson] = [.init(id: id, name: person.name, aliases: person.aliases)]
        let linked = SummaryNames.attributed("Kai agreed", people: names, linked: true)
        XCTAssertEqual(String(linked.characters), "KAI agreed")
        XCTAssertEqual(linked.runs.first?.link, SummaryNames.url(id))
    }

    /// AUD-PPL2: a first-name mention reads as written; linking it never swaps in the full name.
    func testFirstNameMentionsStayFirstNames() {
        let text = "Dan said Dana Whitfield and Priya agreed"
        XCTAssertEqual(String(SummaryNames.attributed(text, people: people, linked: true).characters), text)
        XCTAssertEqual(SummaryNames.canonical("Dan will call", people: people), "Dan will call")
    }

    func testAttributedTintsNamesAndLinksOnlyWhenAsked() throws {
        let linked = SummaryNames.attributed("Priya will send it.", people: people, linked: true)
        XCTAssertEqual(String(linked.characters), "Priya will send it.")
        let runs = linked.runs.map { (String(linked[$0.range].characters), $0.link) }
        XCTAssertEqual(runs.first?.0, "Priya")
        XCTAssertEqual(runs.first?.1, SummaryNames.url(2))
        XCTAssertNil(runs.last?.1)
        let tinted = SummaryNames.attributed("Priya will send it.", people: people, linked: false)
        XCTAssertTrue(tinted.runs.allSatisfy { $0.link == nil })
        XCTAssertEqual(tinted.runs.first.map { tinted[$0.range].foregroundColor }, .accentColor)
        XCTAssertEqual(SummaryNames.personID(SummaryNames.url(42)), 42)
        XCTAssertNil(SummaryNames.personID(URL(string: "https://example.com/42")!))
    }
}
