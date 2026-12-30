import XCTest
import AppIntents
import GRDB
@testable import Recap

final class SiriEntityTests: XCTestCase {
    private func fixture() throws -> SearchFixture {
        let f = try SearchFixture()
        try f.chunk("cedar deck boards", f.t(0))
        try f.chunk("second deck conversation", f.t(300))
        try f.chunk("ambient deck radio", f.t(600))
        try f.drain()
        let ids = try f.conversationIDs()
        try f.summary(ids[0], body: #"{"title":"Deck plans","gist":"Cedar was chosen"}"#)
        try f.place(ids[0], name: "Home")
        try f.database.queue.write { db in
            try db.execute(sql: "UPDATE conversation SET ambient=1 WHERE id=?", arguments: [ids[2]])
            try db.execute(sql: "INSERT INTO person(id,name,owner_named,last_seen) VALUES(2,'Dana',1,?)", arguments: [f.t(0)])
            try db.execute(sql: "INSERT INTO thread(id,title,owner_named) VALUES(1,'The deck',1)")
            try db.execute(sql: "INSERT INTO conversation_person(conversation_id,person_id,run_id) VALUES(?,2,1)", arguments: [ids[0]])
            for (id, kind, state, dup) in [(1,"promise","none",nil as Int?), (2,"decision","none",nil), (3,"fact","none",nil), (4,"promise","dropped",nil), (5,"promise","none",1)] {
                try db.execute(sql: "INSERT INTO item(id,uid,conversation_id,run_id,kind,text,person_id,due_date,confidence,owner_state,dup_of) VALUES(?,?,?,?,?,'Send photos',2,'2026-11-13','high',?,?)", arguments: [id, "item-\(id)", ids[0], 1, kind, state, dup])
            }
        }
        return f
    }
    func testConversationFollowsMergeChainAndSkipsAmbient() async throws {
        let f = try fixture(), ids = try f.conversationIDs()
        try await f.database.queue.write { db in
            try db.execute(sql: "INSERT INTO conversation(id,start_time,end_time,day,state,merged_into) VALUES(91,0,1,'2026-01-01','merged',?)", arguments: [ids[0]])
            try db.execute(sql: "INSERT INTO conversation(id,start_time,end_time,day,state,merged_into) VALUES(90,0,1,'2026-01-01','merged',91)")
        }
        let query = ConversationEntityQuery(database: f.database)
        let result = try await query.entities(for: ["90", "91", String(ids[0]), String(ids[2]), "999"])
        XCTAssertEqual(result.map(\.id), [String(ids[0])])
        XCTAssertEqual(result.first?.title, "Deck plans")
        XCTAssertEqual(result.first?.gist, "Cedar was chosen")
        XCTAssertEqual(result.first?.place, "Home")
        XCTAssertEqual(result.first?.people, ["Dana"])
        let suggested = try await query.suggestedEntities()
        XCTAssertEqual(suggested.count, 2)
    }
    func testConversationStringQueryMatchesStoredGist() async throws {
        let f = try fixture()
        let values = try await ConversationEntityQuery(database: f.database).entities(matching: "chosen")
        XCTAssertEqual(values.map(\.title), ["Deck plans"])
    }
    func testFollowUpQueryOnlyPromisesWithoutDroppedOrDuplicates() async throws {
        let f = try fixture(), query = FollowUpEntityQuery(database: f.database)
        let values = try await query.suggestedEntities()
        XCTAssertEqual(values.map(\.id), ["item-1"])
        XCTAssertEqual(values.first?.words, "Send photos")
        XCTAssertEqual(values.first?.person, "Dana")
        XCTAssertEqual(values.first?.saidDate, "2026-11-13")
        let byID = try await query.entities(for: ["item-1", "item-2", "item-4", "item-5"])
        XCTAssertEqual(byID.map(\.id), ["item-1"])
        let matched = try await query.entities(matching: "photos")
        XCTAssertEqual(matched.map(\.id), ["item-1"])
    }
    func testPeopleAndTopicsResolveAndSuggestExistingRows() async throws {
        let f = try fixture()
        let people = try await PersonEntityQuery(database: f.database).entities(matching: "dana")
        XCTAssertEqual(people.map(\.id), ["2"])
        XCTAssertTrue(people[0].lastMentioned.hasPrefix("last mentioned "))
        XCTAssertEqual(people[0].kind, .person)
        let topics = try await TopicEntityQuery(database: f.database).entities(for: ["1", "999"])
        XCTAssertEqual(topics.map(\.title), ["The deck"])
        XCTAssertEqual(topics.first?.standing, "", "The database has no standing line; do not manufacture one")
    }
    func testPetKindComesFromThePersonRowAndShowsInTheSubtitle() async throws {
        let f = try fixture(), ids = try f.conversationIDs()
        try await f.database.queue.write { db in
            try db.execute(sql: "INSERT INTO person(id,name,owner_named,kind) VALUES(7,'Biscuit',1,'pet')")
            try db.execute(sql: "INSERT INTO conversation_person(conversation_id,person_id,run_id) VALUES(?,7,1)", arguments: [ids[0]])
        }
        let query = PersonEntityQuery(database: f.database)
        let pet = try await query.entities(for: ["7"])
        XCTAssertEqual(pet.first?.kind, .pet)
        XCTAssertTrue(pet.first?.subtitle.hasPrefix("Pet · last mentioned ") ?? false)
        let person = try await query.entities(for: ["2"])
        XCTAssertEqual(person.first?.kind, .person)
        XCTAssertTrue(person.first?.subtitle.hasPrefix("last mentioned ") ?? false)
        XCTAssertEqual(PersonEntity(id: "8", name: "Mittens", lastMentioned: "", kind: .pet).subtitle, "Pet")
        let matched = try await query.entities(matching: "pet")
        XCTAssertEqual(matched.map(\.id), ["7"])
    }
    /// Audit 2 #15: Open Person and Open Topic hand their result to the router that opens the People and Topics tabs.
    @MainActor
    func testOpenPersonAndTopicRouteToTheirPages() async throws {
        let f = try fixture()
        let router = SiriOpening()
        try await OpenPersonIntent.open(PersonEntity(id: "2", name: "Dana", lastMentioned: ""),
                                        query: PersonEntityQuery(database: f.database), router: router)
        guard case .person(2)? = router.destination else { return XCTFail("Open Person did not route to the person") }
        XCTAssertEqual(router.tab, 1)
        router.consumed()
        try await OpenTopicIntent.open(TopicEntity(id: "1", title: "The deck", standing: ""),
                                       query: TopicEntityQuery(database: f.database), router: router)
        guard case .topic(1)? = router.destination else { return XCTFail("Open Topic did not route to the topic") }
        XCTAssertEqual(router.tab, 2)
        router.consumed()
        let requests = router.request
        try await OpenPersonIntent.open(PersonEntity(id: "999", name: "Gone", lastMentioned: ""),
                                        query: PersonEntityQuery(database: f.database), router: router)
        XCTAssertNil(router.destination)
        XCTAssertEqual(router.request, requests)
    }
    func testDayHasSQLCountsAndStoredParagraph() async throws {
        let f = try fixture()
        let day = DayLine.dayKey(for: Date(timeIntervalSince1970: Double(f.t(0))/1000), timeZone: .current)
        try await f.database.queue.write { db in
            try db.execute(sql: "INSERT INTO summary(scope,scope_key,body,input_rev,run_id) VALUES('day',?, ?,0,1)", arguments: [day, #"{"paragraph":"A day on the deck","sections":[]}"#])
        }
        let values = try await DayEntityQuery(database: f.database).entities(for: [day])
        XCTAssertEqual(values.count, 1)
        XCTAssertTrue(values[0].line.contains("2 conversations"))
        XCTAssertEqual(values[0].paragraph, "A day on the deck")
    }
    func testMomentResolvesWallClockIDAndConversationTitle() async throws {
        let f = try fixture()
        let id = "\(f.t(0))-\(f.t(5))"
        let values = try await MomentEntityQuery(database: f.database).entities(for: [id, "not-a-moment"])
        XCTAssertEqual(values.map(\.id), [id])
        XCTAssertEqual(values[0].text, "cedar deck boards")
        XCTAssertEqual(values[0].conversationTitle, "Deck plans")
    }
    func testFindConversationsIntentUsesKeywordSearchAndOmitsAmbient() async throws {
        let f = try fixture()
        let result = try await FindConversationsIntent(query: "deck", database: f.database).perform()
        XCTAssertEqual(Set(result.value?.map(\.id) ?? []), Set(try SiriEntityStore(database: f.database).conversations().map(\.id)))
        XCTAssertEqual(result.value?.count, 2)
        let empty = try await FindConversationsIntent(query: "notpresent", database: f.database).perform()
        XCTAssertEqual(empty.value?.count, 0)
        let hostile = try await FindConversationsIntent(query: "\"", database: f.database).perform()
        XCTAssertEqual(hostile.value?.count, 0)
    }
    @MainActor
    func testOpeningUsesSpanRatherThanDatabaseID() {
        let entity = ConversationEntity(id: "999", title: "Deck", gist: "", day: "2026-11-12", place: "", people: [], startMs: 100, endMs: 200, subtitle: "")
        let adjacent = RecapConversation(id: "text-999", startMilliseconds: 200, endMilliseconds: 300, lines: [])
        let matching = RecapConversation(id: "audio-4", startMilliseconds: 90, endMilliseconds: 200, lines: [])
        XCTAssertEqual(SiriOpening.conversation(entity, in: [adjacent, matching])?.id, matching.id)
        XCTAssertNil(SiriOpening.conversation(entity, in: [adjacent]))
        let imported = ConversationEntity(id: "999", title: "Import", gist: "", day: "2026-11-12", place: "", people: [], startMs: 100, endMs: 200, importUID: "source", subtitle: "")
        XCTAssertNil(SiriOpening.conversation(imported, in: [matching]))
    }
    func testFollowUpsExcludePromisesWhenConversationBecomesAmbient() async throws {
        let f = try fixture()
        try await f.database.queue.write { db in
            try db.execute(sql: "UPDATE conversation SET ambient=1")
        }
        let values = try await FollowUpEntityQuery(database: f.database).suggestedEntities()
        XCTAssertTrue(values.isEmpty)
    }
    func testMomentStringQueryReachesBeyondRecentSuggestions() async throws {
        let f = try SearchFixture()
        try f.chunk("older unique cedar", f.t(0))
        for n in 1...55 { try f.chunk("newer line", f.t(Double(n) * 10)) }
        let query = MomentEntityQuery(database: f.database)
        let suggestions = try await query.suggestedEntities()
        XCTAssertEqual(suggestions.count, 50)
        XCTAssertFalse(suggestions.contains { $0.text.contains("cedar") })
        let matches = try await query.entities(matching: "cedar")
        XCTAssertEqual(matches.map(\.id), ["\(f.t(0))-\(f.t(5))"])
    }
    func testScreenIdentityUsesOpeningSpanAndDeclinesAmbiguity() {
        let card = RecapConversation(id: "audio-4", startMilliseconds: 90, endMilliseconds: 200, lines: [])
        let entity = ConversationEntity(id: "999", title: "Deck", gist: "", day: "2026-11-12", place: "", people: [], startMs: 100, endMs: 200, subtitle: "")
        XCTAssertEqual(SiriOpening.screenEntity(for: card, in: [card], entities: [entity])?.id, entity.id)
        let second = ConversationEntity(id: "1000", title: "More", gist: "", day: "2026-11-12", place: "", people: [], startMs: 90, endMs: 100, subtitle: "")
        XCTAssertNil(SiriOpening.screenEntity(for: card, in: [card], entities: [entity, second]))
    }

}
