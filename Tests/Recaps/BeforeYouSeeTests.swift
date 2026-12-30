import XCTest
import GRDB
@testable import Recap

/// "Before you see them": a Coming up event with someone Recap clearly knows carries a useful line from the last
/// talk with them. With no clear match or useful detail it adds nothing. Real storage; no calendar, no provider.
@MainActor
final class BeforeYouSeeTests: ForgetTestCase {
    private let utc = TimeZone(secondsFromGMT: 0)!
    private let en = Locale(identifier: "en_US")
    private let day: Int64 = 86_400_000

    /// A conversation with Nora `offset` seconds after `t0` whose recap lists `items` (each marked key with its
    /// type), rated `signal`; every item names her.
    @discardableResult
    private func talk(_ f: ForgetFixture, at offset: Int64, items: [(String, String)], signal: String = "high") throws -> Int64 {
        let id = try f.conversation([("We went over the plan for the week and settled a few things.", at(offset), at(offset + 3))])
        try f.extract(id, extraction(people: [("np1", "Nora")], items: items.map { XItem(kind: "fact", text: $0.0, person: "np1") }))
        try f.write { try $0.execute(sql: "UPDATE segment SET audio_path='fixture.opuslog' WHERE audio_path IS NULL") }
        let uids = try f.database.queue.read { try String.fetchAll($0, sql: "SELECT uid FROM item WHERE conversation_id=? ORDER BY id", arguments: [id]) }
        var notes: [String: RecapLayout.Note] = [:]
        for (index, item) in items.enumerated() { notes[uids[index]] = .init(key: true, type: item.1) }
        let layout = RecapLayout(groups: [], auto: true, notes: notes, signal: RecapSignal(level: signal, confidence: "high"))
        try f.write { try $0.execute(sql: "UPDATE summary SET layout=? WHERE scope='conversation' AND scope_key=?", arguments: [layout.encoded(), String(id)]) }
        return id
    }

    private func line(_ f: ForgetFixture, _ invitees: [BeforeYouSee.Invitee], daysLater: Int64 = 5,
                      directory: ContactDirectory = ContactDirectory()) throws -> DayPageContent.LastTalk? {
        let now = Date(timeIntervalSince1970: Double(t0 + daysLater * day) / 1000)
        return try f.database.queue.read {
            try BeforeYouSee.lastTalk($0, invitees: invitees, now: now, timeZone: utc, locale: en, directory: directory)
        }
    }

    func testAnExactNameShowsTheLastTalksBestDetail() throws {
        let f = try ForgetFixture()
        let id = try talk(f, at: 0, items: [("Bring the blue folder", "instruction"), ("Closing moved to Friday the 20th", "change")])
        let found = try XCTUnwrap(try line(f, [.init(name: "Nora", address: nil)]))
        XCTAssertEqual(found.text, "Closing moved to Friday the 20th")
        XCTAssertEqual(found.conversationID, id)
        XCTAssertEqual(found.name, "Nora")
        XCTAssertEqual(found.when, "Nov 11")
    }

    func testNothingShowsWithoutAGoodDetail() throws {
        let f = try ForgetFixture()
        try talk(f, at: 0, items: [("Bring the blue folder", "instruction")], signal: "normal")
        XCTAssertNil(try line(f, [.init(name: "Nora", address: nil)]), "an instruction in an ordinary talk is below Today's bar")
        let g = try ForgetFixture()
        try talk(g, at: 0, items: [("The barista is named Sam", "person")], signal: "low")
        XCTAssertNil(try line(g, [.init(name: "Nora", address: nil)]), "an everyday low-signal talk gives no line")
    }

    func testOnlyClearMatchesCount() throws {
        let f = try ForgetFixture()
        try talk(f, at: 0, items: [("Closing moved to Friday the 20th", "change")])
        XCTAssertNil(try line(f, [.init(name: "Nori", address: nil)]), "a first name or nickname is not an exact name")
        XCTAssertNil(try line(f, [.init(name: nil, address: "mailto:someone@example.com")]), "an unknown address is nobody")
        XCTAssertNil(try line(f, []), "no invitees")
        XCTAssertNotNil(try line(f, [.init(name: " nora ", address: nil)]), "case and spacing don't matter")
    }

    func testALinkedContactMatchesByAddressWhateverTheCalendarCallsThem() throws {
        let f = try ForgetFixture()
        try talk(f, at: 0, items: [("Closing moved to Friday the 20th", "change")])
        let card = ContactCard(id: "c1", givenName: "Nora", familyName: "Ruiz", nickname: "", emails: ["nora@example.com"])
        let directory = ContactDirectory(cards: [card])
        try f.write { try $0.execute(sql: "UPDATE person SET contact_id='c1', contact_linked_by='auto' WHERE name='Nora'") }
        XCTAssertNotNil(try line(f, [.init(name: "N. R.", address: "mailto:nora@example.com")], directory: directory))
        try f.write { try $0.execute(sql: "UPDATE person SET contact_id=NULL, contact_linked_by='owner' WHERE name='Nora'") }
        XCTAssertNil(try line(f, [.init(name: "Nora", address: "mailto:nora@example.com")], directory: directory),
                     "the owner unlinked that contact: neither the address nor the name brings it back")
    }

    func testAnOldTalkIsNotLastTime() throws {
        let f = try ForgetFixture()
        try talk(f, at: 0, items: [("Closing moved to Friday the 20th", "change")])
        XCTAssertNil(try line(f, [.init(name: "Nora", address: nil)], daysLater: 120))
    }
}
