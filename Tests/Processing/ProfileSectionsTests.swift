import XCTest
import GRDB
@testable import Recap

/// PRF2: the profile in sections, the linked contact card's details, and the section paragraphs.
final class ProfileSectionsTests: XCTestCase {
    final class Fake: TopicSummaryClient {
        var requests: [StructuredRequest] = []
        var reply: ProviderJSON = .object(["sections": .array([]), "placements": .array([])])
        var error: Error?
        /// Runs while the request is "in flight".
        var during: () throws -> Void = {}
        func summarize(_ request: StructuredRequest) async throws -> StructuredResult {
            requests.append(request)
            try during()
            if let error { throw error }
            return StructuredResult(json: reply, usage: ProviderUsage(inputTokens: 600, outputTokens: 120),
                                    cost: ProviderCost(microUSD: 4_000, source: .priceTable), responseID: "msg-prf2",
                                    outcome: .completed, stopReason: nil)
        }
    }

    private struct World {
        let database: RecapDatabase
        let defaults: AccountSettings
        let profiles: ProfileStore
        let person: Int64
        let fake: Fake
        let service: ProfileSummaryService
    }

    private func world() throws -> World {
        let database = try RecapDatabase(path: ":memory:")
        let defaults = try AccountSettings(database: database)
        defaults.set(ClaudeAPI.models[0], forKey: "processing.model.anthropic")
        defaults.set(ClaudeAPI.models[0], forKey: AIPreferences.Use.people.key)
        let person = try PeopleTopicsStore(database: database, now: { 5_000 }).addPerson(name: "Jordan")
        let fake = Fake()
        return World(database: database, defaults: defaults, profiles: ProfileStore(database: database, now: { 5_000 }), person: person,
                     fake: fake, service: ProfileSummaryService(database: database, defaults: defaults, client: fake, now: { 9_000 }))
    }

    private func add(_ w: World, _ field: String, _ value: String) throws {
        try w.profiles.addOwnerFact(person: w.person, field: field, value: value)
    }

    private func paragraphs(_ sections: [(String, String)], placements: [(String, String)] = []) -> ProviderJSON {
        .object(["sections": .array(sections.map { .object(["section": .string($0.0), "paragraph": .string($0.1)]) }),
                 "placements": .array(placements.map { .object(["detail": .string($0.0), "section": .string($0.1)]) })])
    }

    private func refresh(_ w: World, contact: [ProfileEntry] = []) async throws -> Bool {
        let facts = try w.profiles.facts(person: w.person)
        return await w.service.refresh(person: w.person, name: "Jordan", isPet: false, isSelf: false, facts: facts, contact: contact)
    }

    private func attempts(_ w: World) throws -> Int? {
        try w.database.queue.read { db in try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM ask_attempt WHERE purpose='profile' AND outcome='ok'") }
    }

    private func stored(_ w: World) throws -> ProfileSummary? {
        try w.database.queue.read { db in try ProfileSummaries.stored(db, person: w.person) }
    }

    private func addConversation(_ w: World) throws -> Int64 {
        try w.database.queue.write { db -> Int64 in
            try db.execute(sql: "INSERT INTO conversation(start_time,end_time,day,state) VALUES(1000000,1060000,'2026-11-16','closed')")
            return db.lastInsertedRowID
        }
    }

    private func forget(_ w: World, _ conversation: Int64) throws {
        try w.database.queue.write { db in try ProfileStore.forget(db, conversationID: conversation) }
    }

    // MARK: - Sections

    func testDetailsLandInTheirSectionsInPageOrder() throws {
        let w = try world()
        try add(w, "work", "Nurse at Brightside Health")
        try add(w, "favorite food", "Tacos")
        try add(w, "relationship", "Neighbor")
        try add(w, "note", "Met at the block party")
        let groups = ProfileSections.group(try w.profiles.facts(person: w.person), contact: [], isPet: false)
        XCTAssertEqual(groups.map(\.kind), [.about, .work, .likes, .other])
        XCTAssertEqual(groups.first { $0.kind == .likes }?.entries.map(\.value), ["Tacos"])
    }

    func testAPlacementMovesOnlyADetailThatWasInMore() throws {
        let w = try world()
        try add(w, "note", "Nurse on the night shift")
        try add(w, "work", "Brightside Health")
        let facts = try w.profiles.facts(person: w.person)
        let note = try XCTUnwrap(facts.first { $0.field == "note" }), work = try XCTUnwrap(facts.first { $0.field == "work" })
        let groups = ProfileSections.group(facts, contact: [], isPet: false, placements: ["f\(note.id)": .work, "f\(work.id)": .likes])
        XCTAssertEqual(groups.map(\.kind), [.work])
        XCTAssertEqual(Set(groups[0].entries.map(\.id)), ["f\(note.id)", "f\(work.id)"])
    }

    func testTheContactCardAddsItsDetailsAndSkipsOnesAlreadyThere() throws {
        let w = try world()
        try add(w, "work", "Nurse at Brightside Health")
        var card = ContactCard(id: "c1", givenName: "Jordan", familyName: "Lee", nickname: "Jo")
        card.jobTitle = "Nurse"; card.organization = "Brightside Health"
        card.place = "Raleigh, NC"
        card.birthday = DateComponents(month: 3, day: 4)
        card.related = [ContactRelation(label: "spouse", name: "Ana")]
        let contact = ProfileSections.contactEntries(card)
        XCTAssertEqual(Set(contact.map(\.field)), ["nickname", "work", "contact_city", "birthday", "family"])
        let groups = ProfileSections.group(try w.profiles.facts(person: w.person), contact: contact, isPet: false)
        let work = try XCTUnwrap(groups.first { $0.kind == .work })
        XCTAssertEqual(work.entries.count, 1, "the card's job says what the stored detail says")
        XCTAssertNotNil(work.entries[0].fact)
        let family = try XCTUnwrap(groups.first { $0.kind == .family })
        XCTAssertEqual(family.entries.map(\.label), ["Spouse"])
        XCTAssertTrue(family.entries[0].fromContact)
    }

    func testTheWorkLineUsesWhateverTheCardHas() {
        var card = ContactCard(id: "c1", givenName: "A", familyName: "", nickname: "")
        XCTAssertNil(ProfileSections.workLine(card))
        card.organization = "Brightside Health"
        XCTAssertEqual(ProfileSections.workLine(card), "Brightside Health")
        card.jobTitle = "Nurse"; card.department = "Pediatrics"
        XCTAssertEqual(ProfileSections.workLine(card), "Nurse, Pediatrics at Brightside Health")
    }

    // MARK: - Paragraphs

    func testAParagraphIsAskedForOnceAndKeptUntilTheDetailsChange() async throws {
        let w = try world()
        try add(w, "work", "Nurse at Brightside Health")
        try add(w, "job", "Works nights")
        w.fake.reply = paragraphs([("work", "Jordan is a nurse at Brightside Health and works nights.")])
        let saved = try await refresh(w)
        XCTAssertTrue(saved)
        let request = try XCTUnwrap(w.fake.requests.first)
        XCTAssertEqual(request.model, ClaudeAPI.models[0])
        XCTAssertTrue(request.input.contains("Works nights"))
        XCTAssertEqual(try stored(w)?.paragraph(.work), "Jordan is a nurse at Brightside Health and works nights.")
        XCTAssertEqual(try attempts(w), 1)

        let again = try await refresh(w)
        XCTAssertFalse(again)
        XCTAssertEqual(w.fake.requests.count, 1, "the same details are never paid for twice")

        try add(w, "employer", "Since 2021")
        let changed = try await refresh(w)
        XCTAssertTrue(changed)
        XCTAssertEqual(w.fake.requests.count, 2)
    }

    func testNoRequestForASingleDetailOrWithOnDeviceOnly() async throws {
        let w = try world()
        try add(w, "work", "Nurse at Brightside Health")
        let single = try await refresh(w)
        XCTAssertFalse(single)
        try add(w, "job", "Works nights")
        w.defaults.set(true, forKey: "processing.onDeviceOnly")
        let offDevice = try await refresh(w)
        XCTAssertFalse(offDevice)
        XCTAssertTrue(w.fake.requests.isEmpty)
    }

    func testAParagraphForASectionWithOneDetailIsDropped() async throws {
        let w = try world()
        try add(w, "work", "Nurse at Brightside Health")
        try add(w, "job", "Works nights")
        try add(w, "relationship", "Neighbor")
        w.fake.reply = paragraphs([("work", "Jordan is a nurse who works nights."), ("about", "Jordan is a neighbor and an astronaut.")])
        _ = try await refresh(w)
        let summary = try XCTUnwrap(try stored(w))
        XCTAssertNotNil(summary.paragraph(.work))
        XCTAssertNil(summary.paragraph(.about))
    }

    func testAPlacedDetailCountsTowardItsNewSection() async throws {
        let w = try world()
        try add(w, "work", "Nurse at Brightside Health")
        try add(w, "note", "Night shifts")
        let note = try XCTUnwrap(try w.profiles.facts(person: w.person).first { $0.field == "note" })
        w.fake.reply = paragraphs([("work", "Jordan is a nurse at Brightside Health on night shifts.")], placements: [("f\(note.id)", "work")])
        _ = try await refresh(w)
        let summary = try XCTUnwrap(try stored(w))
        XCTAssertEqual(summary.placementKinds["f\(note.id)"], .work)
        XCTAssertNotNil(summary.paragraph(.work))
    }

    /// PRF3: a learned detail another one repeats or replaces goes under Earlier; an owner's detail never does, a detail
    /// kept for one that is itself earlier leaves both as they are, and the paragraphs count only what stays.
    func testARepeatedOrReplacedLearnedDetailGoesToEarlier() async throws {
        let w = try world()
        let conversation = try addConversation(w)
        func learned(_ field: String, _ value: String, _ line: String) -> ProfileStore.Candidate {
            ProfileStore.Candidate(personID: w.person, field: field, displayValue: value, normalizedValue: nil, unit: nil, observedOn: nil,
                                   observedPrecision: nil, source: ProfileStore.Source(conversationID: conversation, transcriptRev: 0, segmentID: nil,
                                                                                       start: nil, end: nil, lineKey: line, sentence: value, speakerLabel: nil))
        }
        try w.profiles.applyLearned(conversationID: conversation, transcriptRev: 0, candidates: [
            learned("development", "Crawling", "a"), learned("development", "Stands on her own", "b"), learned("development", "Keeps trying to stand", "c")])
        try add(w, "development", "Eight teeth")
        let facts = try w.profiles.facts(person: w.person)
        func id(_ value: String) throws -> String { "f\(try XCTUnwrap(facts.first { $0.displayValue == value }).id)" }
        let crawling = try id("Crawling"), stands = try id("Stands on her own"), trying = try id("Keeps trying to stand"), teeth = try id("Eight teeth")
        let input = ProfileSummaries.input(name: "Jordan", isPet: false, isSelf: false, groups: ProfileSections.group(facts, contact: [], isPet: false),
                                           timeZone: TimeZone(identifier: "UTC")!)
        XCTAssertTrue(input.contains("| Eight teeth | owner"), input)
        XCTAssertTrue(input.contains("| Crawling | 1970-01-01"), input)
        let earlier: [(String, String)] = [(crawling, stands), (teeth, stands), (trying, crawling), (stands, stands)]
        w.fake.reply = .object(["sections": .array([.object(["section": .string("health"), "paragraph": .string("Jordan stands and has eight teeth.")])]),
                                "placements": .array([]),
                                "earlier": .array(earlier.map { .object(["detail": .string($0.0), "kept": .string($0.1)]) })])
        _ = try await refresh(w)
        let summary = try XCTUnwrap(try stored(w))
        XCTAssertEqual(summary.earlier, [crawling], "an owner detail, a chain and a detail kept for itself are left as they are")
        XCTAssertNotNil(summary.paragraph(.health))
        let groups = ProfileSections.group(facts, contact: [], isPet: false, earlier: Set(summary.earlier ?? []))
        XCTAssertFalse(groups.flatMap(\.entries).contains { $0.id == crawling })
        XCTAssertEqual(groups.flatMap(\.entries).count, 3)
    }

    func testASummaryWrittenBeforeEarlierStillReads() throws {
        let old = #"{"hash":"h","sections":{"about":"Jordan is a neighbor."},"placements":{}}"#
        let summary = try JSONDecoder().decode(ProfileSummary.self, from: Data(old.utf8))
        XCTAssertNil(summary.earlier)
        XCTAssertEqual(summary.paragraph(.about), "Jordan is a neighbor.")
    }

    func testForgetRemovesAParagraphThatMayRepeatItsWords() async throws {
        let w = try world()
        let conversation = try addConversation(w)
        let source = ProfileStore.Source(conversationID: conversation, transcriptRev: 0, segmentID: nil, start: nil, end: nil,
                                         lineKey: "a", sentence: "Jordan works nights.", speakerLabel: nil)
        try w.profiles.applyLearned(conversationID: conversation, transcriptRev: 0, candidates: [
            ProfileStore.Candidate(personID: w.person, field: "work", displayValue: "Works nights", normalizedValue: nil, unit: nil,
                                   observedOn: nil, observedPrecision: nil, source: source)])
        try add(w, "job", "Nurse")
        w.fake.reply = paragraphs([("work", "Jordan is a nurse who works nights.")])
        _ = try await refresh(w)
        XCTAssertNotNil(try stored(w))
        try forget(w, conversation)
        XCTAssertNil(try stored(w), "the paragraph repeated a forgotten sentence's detail")
    }

    func testAReplyForDetailsThatChangedMeanwhileIsNotSaved() async throws {
        let w = try world()
        try add(w, "work", "Nurse at Brightside Health")
        try add(w, "job", "Works nights")
        let removed = try XCTUnwrap(try w.profiles.facts(person: w.person).first { $0.field == "job" })
        w.fake.reply = paragraphs([("work", "Jordan is a nurse at Brightside Health and works nights.")])
        w.fake.during = { _ = try w.profiles.removeFact(id: removed.id) }
        let saved = try await refresh(w)
        XCTAssertFalse(saved)
        XCTAssertNil(try stored(w))
    }

    func testAFailedRequestSavesNothing() async throws {
        let w = try world()
        try add(w, "work", "Nurse at Brightside Health")
        try add(w, "job", "Works nights")
        w.fake.error = ProviderError.malformedResponse
        let saved = try await refresh(w)
        XCTAssertFalse(saved)
        XCTAssertNil(try stored(w))
    }
}
