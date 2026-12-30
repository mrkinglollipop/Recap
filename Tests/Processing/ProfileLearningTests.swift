import XCTest
import GRDB
@testable import Recap

/// PRF1 slice 4: the profile job after a recap commits. What it sends, what the local check keeps, that a
/// repeated completion changes nothing, that it never touches the recap (also when it fails), and that a new
/// transcript revision invalidates its sources and queues it again.
final class ProfileLearningTests: XCTestCase {
    final class Fake: TopicSummaryClient {
        var requests: [StructuredRequest] = []
        var facts: [ProviderJSON] = []
        var outcome: StructuredResult.Outcome = .completed
        /// Runs while the request is "in flight"; may throw like a provider.
        var during: () throws -> Void = {}
        func summarize(_ request: StructuredRequest) async throws -> StructuredResult {
            requests.append(request)
            try during()
            return StructuredResult(json: outcome == .completed ? .object(["facts": .array(facts)]) : nil,
                                    usage: ProviderUsage(inputTokens: 4_000, outputTokens: 300),
                                    cost: ProviderCost(microUSD: 22_000, source: .priceTable), responseID: "msg-prf1",
                                    outcome: outcome, stopReason: outcome == .completed ? nil : "max_tokens")
        }
    }

    private struct World {
        let f: QueueFixture
        let conversation: Int64
        let zara: Int64, dan: Int64, biscuit: Int64
        let defaults: AccountSettings
        let fake: Fake
        let service: ProfileLearningService
        var profiles: ProfileStore { ProfileStore(database: f.database) }
    }

    private static let utc = TimeZone(identifier: "UTC")!

    /// A closed, recapped conversation: Zara is linked to it by the recap, Biscuit (a pet) is named in it,
    /// Dan is a person who is neither.
    private static let morning: [(String, Int64, Int64)] = [("Zara always takes oat milk in her coffee.", t0, t0 + 5_000),
                                                             ("Biscuit eats the chicken kibble every morning.", t0 + 6_000, t0 + 10_000)]

    private func world(linked: Bool = true, now: Int64 = t0 + 60_000, lines: [(String, Int64, Int64)]? = nil) throws -> World {
        let f = try QueueFixture()
        let c = try f.conversation(lines ?? Self.morning)
        try f.extract(c, extraction(title: "Morning", gist: "Coffee and the dog", items: [XItem(text: "Zara takes oat milk.")]))
        let people = PeopleTopicsStore(database: f.database, now: { t0 })
        let zara = try people.addPerson(name: "Zara"), dan = try people.addPerson(name: "Dan")
        let biscuit = try people.addPerson(name: linked ? "Biscuit" : "Rex")
        try ProfileStore(database: f.database).setKind(person: biscuit, .pet)
        if linked {
            try f.write { db in
                let found = try Int64.fetchOne(db, sql: "SELECT run_id FROM summary WHERE scope='conversation' AND scope_key=?", arguments: [String(c)])
                let run = try XCTUnwrap(found)
                try db.execute(sql: "INSERT INTO conversation_person(conversation_id,person_id,run_id) VALUES(?,?,?)", arguments: [c, zara, run])
            }
        }
        let defaults = try AccountSettings(database: f.database)
        defaults.set(ClaudeAPI.models[0], forKey: "processing.model.anthropic")
        defaults.set(ClaudeAPI.models[0], forKey: AIPreferences.Use.people.key)
        let fake = Fake()
        let service = ProfileLearningService(database: f.database, defaults: defaults, client: fake, now: { now }, timeZone: Self.utc)
        return World(f: f, conversation: c, zara: zara, dan: dan, biscuit: biscuit, defaults: defaults, fake: fake, service: service)
    }

    private func fact(_ subject: String, _ field: String, _ value: String, line: String, quote: String) -> ProviderJSON {
        .object(["subject": .string(subject), "field": .string(field), "value": .string(value), "line": .string(line), "quote": .string(quote)])
    }

    private func goodFacts(_ w: World) -> [ProviderJSON] {
        [fact("p\(w.zara)", "preference", "Oat milk in coffee", line: "c1", quote: "takes oat milk in her coffee"),
         fact("p\(w.biscuit)", "pet_food", "Chicken kibble", line: "c2", quote: "eats the chicken kibble")]
    }

    private func values(_ w: World, _ person: Int64) throws -> [String] {
        try w.profiles.facts(person: person).map(\.displayValue).sorted()
    }

    private func job(_ w: World) throws -> Row? {
        try w.f.rows("SELECT * FROM profile_learning_job WHERE conversation_id=?", [w.conversation]).first
    }

    private func state(_ w: World) throws -> String? {
        guard let row = try job(w) else { return nil }
        let state: String = row["state"]
        return state
    }

    private func profileRows(_ w: World) throws -> [[Row]] {
        try ["profile_fact", "profile_fact_evidence", "profile_owner_rule", "profile_learning_run"].map { try w.f.rows("SELECT * FROM \($0) ORDER BY rowid") }
    }

    /// Everything the recap is: its bytes and revision, its items, its run, its kept versions, and the
    /// extraction queue that would buy another one.
    private func recapRows(_ w: World) throws -> [[Row]] {
        try ["SELECT * FROM summary ORDER BY id", "SELECT * FROM item ORDER BY id", "SELECT * FROM run ORDER BY id",
             "SELECT * FROM recap_version ORDER BY id", "SELECT * FROM job ORDER BY id", "SELECT * FROM job_attempt ORDER BY id",
             "SELECT * FROM conversation ORDER BY id"].map { try w.f.rows($0) }
    }

    // MARK: - The request

    func testTheJobSendsTheContractRequestWithItsCandidatesAndLineIDs() async throws {
        let w = try world()
        await w.service.recapCommitted(conversationID: w.conversation)
        XCTAssertEqual(try state(w), "queued", "a recap with candidates queues its profile job")
        await w.service.refreshPending()

        XCTAssertEqual(w.fake.requests.count, 1)
        let request = try XCTUnwrap(w.fake.requests.first)
        XCTAssertEqual(request.system, ProfileExtractionContract.prompt)
        XCTAssertEqual(request.schemaText, ProfileExtractionContract.schema)
        XCTAssertEqual(request.effort, .medium)
        XCTAssertEqual(request.provider, .anthropic)
        XCTAssertEqual(request.outputCap, ProfileExtractionContract.outputCap)
        XCTAssertTrue(request.input.contains("CANDIDATES:\np\(w.zara) Zara (person)\np\(w.biscuit) Biscuit (pet)\nTRANSCRIPT:"), request.input)
        XCTAssertTrue(request.input.contains("[c1] Zara always takes oat milk in her coffee."), request.input)
        XCTAssertTrue(request.input.contains("[c2] Biscuit eats the chicken kibble every morning."), request.input)
        XCTAssertFalse(request.input.contains("p\(w.dan) "), "a person neither linked nor a named pet is not a candidate")
        XCTAssertEqual(try w.f.count("SELECT count(*) FROM ask_attempt WHERE purpose='profile' AND outcome='ok' AND cost_microusd=22000"), 1,
                       "the call is in the spend ledger")
        XCTAssertEqual(try state(w), "done")
    }

    /// Learning uses the model selected in AI › Other Uses › People, not only Claude.
    func testTheJobUsesTheChosenChatGPTModel() async throws {
        let w = try world()
        XCTAssertTrue(AIPreferences.setModel(OpenAIAPI.models[0], for: .people, defaults: w.defaults))
        w.fake.facts = goodFacts(w)
        await w.service.recapCommitted(conversationID: w.conversation)
        await w.service.refreshPending()
        let request = try XCTUnwrap(w.fake.requests.first)
        XCTAssertEqual(request.provider, .openai)
        XCTAssertEqual(request.model, OpenAIAPI.models[0])
        XCTAssertEqual(try w.f.count("SELECT count(*) FROM ask_attempt WHERE purpose='profile' AND provider='openai'"), 1)
        XCTAssertEqual(try state(w), "done")
        XCTAssertEqual(try values(w, w.zara), ["Oat milk in coffee"])
    }

    func testTheJobUsesFableOnlyWhenPickedForPeople() async throws {
        let w = try world()
        XCTAssertTrue(AIPreferences.setModel("claude-fable-5-2", for: .people, defaults: w.defaults))
        await w.service.recapCommitted(conversationID: w.conversation)
        await w.service.refreshPending()
        let request = try XCTUnwrap(w.fake.requests.first)
        XCTAssertEqual(request.provider, .anthropic)
        XCTAssertEqual(request.model, "claude-fable-5-2")
    }

    /// Fable picked for Improve With never reaches people learning on its own.
    func testImproveWithOnFableDoesNotMoveLearningToFable() async throws {
        let w = try world()
        w.defaults.removeObject(forKey: AIPreferences.Use.people.key)
        XCTAssertTrue(AIPreferences.setModel("claude-fable-5-2", defaults: w.defaults))
        await w.service.recapCommitted(conversationID: w.conversation)
        await w.service.refreshPending()
        let request = try XCTUnwrap(w.fake.requests.first)
        XCTAssertNotEqual(request.model, "claude-fable-5-2")
    }

    func testAConversationWithNoCandidatesIsSkippedWithoutARequest() async throws {
        let w = try world(linked: false)
        await w.service.recapCommitted(conversationID: w.conversation)
        await w.service.refreshPending()
        XCTAssertTrue(w.fake.requests.isEmpty)
        XCTAssertEqual(try state(w), "skipped")
    }

    /// The background pass queues and reads older recaps, with no post-commit hook.
    func testEarlierRecapsAreLearnedToo() async throws {
        let w = try world(now: t0 + 30 * 86_400_000)
        w.fake.facts = goodFacts(w)
        XCTAssertEqual(try progress(w), ProfileLearning.Progress(read: 0, total: 1))
        await w.service.refreshPending()
        XCTAssertEqual(w.fake.requests.count, 1)
        XCTAssertEqual(try state(w), "done")
        XCTAssertEqual(try values(w, w.zara), ["Oat milk in coffee"])
        XCTAssertEqual(try progress(w), ProfileLearning.Progress(read: 1, total: 1))
    }

    /// The newest recap is read first, so a new recap never waits behind the history.
    func testTheNewestRecapIsReadFirst() async throws {
        let w = try world()
        let later = try w.f.conversation([("Zara is training for the Maple City marathon.", t0 + 4 * 3_600_000, t0 + 4 * 3_600_000 + 5_000)])
        XCTAssertNotEqual(later, w.conversation)
        try w.f.extract(later, extraction(title: "Running", gist: "Marathon plans", items: [XItem(text: "Zara is training.")]))
        try w.f.write { db in
            let found = try Int64.fetchOne(db, sql: "SELECT run_id FROM summary WHERE scope='conversation' AND scope_key=?", arguments: [String(later)])
            try db.execute(sql: "INSERT INTO conversation_person(conversation_id,person_id,run_id) VALUES(?,?,?)", arguments: [later, w.zara, try XCTUnwrap(found)])
        }
        await w.service.refreshPending()
        XCTAssertEqual(w.fake.requests.count, 2)
        XCTAssertTrue(w.fake.requests[0].input.contains("Maple City marathon"), "the later conversation is read first")
        XCTAssertTrue(w.fake.requests[1].input.contains("oat milk"))
    }

    /// A conversation with no one to learn about counts as read, so the footer finishes.
    func testProgressCountsASkippedRecapAsRead() async throws {
        let w = try world(linked: false)
        XCTAssertEqual(try progress(w).remaining, 1)
        await w.service.refreshPending()
        XCTAssertTrue(w.fake.requests.isEmpty)
        XCTAssertEqual(try progress(w), ProfileLearning.Progress(read: 1, total: 1))
    }

    /// The People footer shows while recaps remain and goes once every recap is read; On-Device Only changes it.
    func testTheLearningFooterShowsOnlyWhileRecapsRemain() async throws {
        let w = try world()
        let before = try progress(w)
        XCTAssertNotNil(PeopleView.learningFooter(before, paused: false))
        XCTAssertNotEqual(PeopleView.learningFooter(before, paused: true), PeopleView.learningFooter(before, paused: false))
        await w.service.refreshPending()
        XCTAssertNil(PeopleView.learningFooter(try progress(w), paused: false), "every recap read: no footer")
        XCTAssertNil(PeopleView.learningFooter(nil, paused: false), "not counted yet: no footer")
    }

    private func progress(_ w: World) throws -> ProfileLearning.Progress {
        try w.f.database.queue.read { try ProfileLearning.progress($0) }
    }

    func testOnDeviceOnlySendsNothingAndKeepsTheJobQueued() async throws {
        let w = try world()
        w.defaults.set(true, forKey: "processing.onDeviceOnly")
        await w.service.recapCommitted(conversationID: w.conversation)
        await w.service.refreshPending()
        XCTAssertTrue(w.fake.requests.isEmpty)
        XCTAssertEqual(try state(w), "queued")
    }

    // MARK: - The local check

    func testValidationDropsAnUnknownSubjectLineQuoteOrField() throws {
        let w = try world()
        let reply: ProviderJSON = .object(["facts": .array(goodFacts(w) + [
            fact("p\(w.dan)", "work", "Acme", line: "c1", quote: "Zara"),                      // not a candidate
            fact("p99999", "preference", "Tea", line: "c1", quote: "coffee"),                        // no such subject
            fact("p\(w.zara)", "preference", "Tea", line: "c9", quote: "coffee"),                // no such line
            fact("p\(w.zara)", "preference", "Black coffee", line: "c1", quote: "takes black coffee"),  // not in the line
            fact("p\(w.biscuit)", "pet_food", "Kibble", line: "c1", quote: "chicken kibble"),         // in another line
            fact("p\(w.zara)", "pet_food", "Oat milk", line: "c1", quote: "oat milk"),           // a pet's field on a person
            fact("p\(w.zara)", "shoe_size", "9", line: "c1", quote: "oat milk"),                 // not a field
        ])])
        let decoded = try XCTUnwrap(ProfileLearning.facts(reply))
        XCTAssertEqual(decoded.undecodable, 1)
        let read = try w.f.database.queue.read { db in
            try ProfileLearning.input(db, database: w.f.database, conversationID: w.conversation, timeZone: Self.utc)
        }
        let input = try XCTUnwrap(read)
        let rev: Int64 = try w.f.rows("SELECT transcript_rev FROM conversation WHERE id=?", [w.conversation])[0]["transcript_rev"]
        let validated = ProfileLearning.validate(decoded.facts, input: input, conversationID: w.conversation, transcriptRev: rev)
        XCTAssertEqual(validated.dropped, ["subject": 2, "line": 1, "quote": 2, "field": 1])
        XCTAssertEqual(validated.candidates.map(\.personID), [w.zara, w.biscuit])
        let source = try XCTUnwrap(validated.candidates.first?.source)
        XCTAssertEqual(source.sentence, "takes oat milk in her coffee")
        XCTAssertEqual(source.transcriptRev, rev)
        XCTAssertEqual(source.start, t0)
        XCTAssertTrue(source.lineKey.hasSuffix("@\(t0)"))
    }

    /// PRF3: a pet the reply names is kept only when its line exists, the quote is in that line and says the name, and no
    /// candidate (a pet with a profile) already has that name; each name once.
    func testAPetNeedsALineThatNamesItAndNoProfile() throws {
        let w = try world(lines: [("Zara walked Pepper around the yard.", t0, t0 + 5_000),
                                  ("Biscuit eats the chicken kibble every morning.", t0 + 6_000, t0 + 10_000)])
        func pet(_ name: String, _ species: String, line: String, quote: String) -> ProviderJSON {
            .object(["name": .string(name), "species": .string(species), "line": .string(line), "quote": .string(quote)])
        }
        let reply: ProviderJSON = .object(["facts": .array([]), "pets": .array([
            pet("Pepper", "dog", line: "c1", quote: "walked Pepper around the yard"),
            pet("Pepper", "dog", line: "c1", quote: "walked Pepper"),                 // twice
            pet("Biscuit", "dog", line: "c2", quote: "Biscuit eats"),                 // has a profile
            pet("Rex", "dog", line: "c1", quote: "walked Pepper"),                    // the quote does not name it
            pet("Juniper", "cat", line: "c9", quote: "Juniper"),                      // no such line
            pet("Mo", "", line: "c2", quote: "Mo eats"),                              // not in the line
        ])])
        let read = try w.f.database.queue.read { db in
            try ProfileLearning.input(db, database: w.f.database, conversationID: w.conversation, timeZone: Self.utc)
        }
        let input = try XCTUnwrap(read)
        XCTAssertEqual(ProfileLearning.pets(reply, input: input), [PetSuggestions.Mention(name: "Pepper", species: "dog")])
        XCTAssertEqual(ProfileLearning.facts(reply)?.facts, [], "a reply with pets still decodes its facts")
    }

    /// Prompt v2 (recall): a fact said with a pronoun about a candidate named in an earlier line is kept (the quote never
    /// has to hold the name), and every detail of a line that states several is kept. A quote stitched across lines or
    /// shortened with an ellipsis is still dropped. `profile_replay.py selftest` checks the same cases in the port.
    func testAPronounFactAndSeveralFactsFromOneLineAreKept() throws {
        let w = try world(lines: [("Zara just finished sorting the brushes.", t0, t0 + 5_000),
                                  ("She started at the print shop in April and she practices lettering before work.", t0 + 6_000, t0 + 11_000),
                                  ("Biscuit eats the chicken kibble every morning.", t0 + 12_000, t0 + 16_000)])
        let reply: ProviderJSON = .object(["facts": .array([
            fact("p\(w.zara)", "work", "Print shop", line: "c2", quote: "She started at the print shop in April"),
            fact("p\(w.zara)", "preference", "Practices lettering", line: "c2", quote: "she practices lettering before work"),
            fact("p\(w.biscuit)", "pet_food", "Chicken kibble", line: "c3", quote: "Biscuit eats the chicken kibble"),
            fact("p\(w.zara)", "work", "Print shop", line: "c2",
                 quote: "Zara just finished sorting the brushes. She started"),  // two lines
            fact("p\(w.zara)", "preference", "Practices", line: "c2",
                 quote: "She started ... practices lettering"),  // not one stretch
        ])])
        let decoded = try XCTUnwrap(ProfileLearning.facts(reply))
        let read = try w.f.database.queue.read { db in
            try ProfileLearning.input(db, database: w.f.database, conversationID: w.conversation, timeZone: Self.utc)
        }
        let input = try XCTUnwrap(read)
        XCTAssertTrue(input.text.contains("[c2] She started at the print shop"), input.text)
        let validated = ProfileLearning.validate(decoded.facts, input: input, conversationID: w.conversation, transcriptRev: 1)
        XCTAssertEqual(validated.dropped, ["quote": 2])
        XCTAssertEqual(validated.candidates.map(\.personID), [w.zara, w.zara, w.biscuit])
        XCTAssertEqual(validated.candidates.map(\.field), ["work", "preference", "pet_food"])
        XCTAssertEqual(validated.candidates.map(\.source.sentence),
                       ["She started at the print shop in April", "she practices lettering before work", "Biscuit eats the chicken kibble"])
        XCTAssertEqual(validated.candidates[0].source.lineKey, validated.candidates[1].source.lineKey, "both facts cite the same line")
    }

    func testOnlyValidFactsAreStored() async throws {
        let w = try world()
        w.fake.facts = goodFacts(w) + [fact("p\(w.dan)", "work", "Acme", line: "c1", quote: "Zara"),
                                       fact("p\(w.zara)", "preference", "Black coffee", line: "c1", quote: "takes black coffee")]
        await w.service.recapCommitted(conversationID: w.conversation)
        await w.service.refreshPending()
        XCTAssertEqual(try values(w, w.zara), ["Oat milk in coffee"])
        XCTAssertEqual(try values(w, w.biscuit), ["Chicken kibble"])
        XCTAssertEqual(try values(w, w.dan), [])
        let source = try XCTUnwrap(try w.profiles.facts(person: w.biscuit).first?.sources.first)
        XCTAssertEqual(source.conversationID, w.conversation)
        XCTAssertEqual(source.sentence, "eats the chicken kibble")
    }

    // MARK: - Idempotence and the recap

    func testARepeatedCompletionChangesNothing() async throws {
        let w = try world()
        w.fake.facts = goodFacts(w)
        await w.service.recapCommitted(conversationID: w.conversation)
        await w.service.refreshPending()
        let first = try profileRows(w)
        XCTAssertEqual(first[3].count, 1, "one learning run for the conversation revision")

        await w.service.refreshPending()
        XCTAssertEqual(w.fake.requests.count, 1, "a done job is not sent again")
        // The same reply delivered a second time (a lost acknowledgement): the store records nothing new.
        try w.f.write { db in try db.execute(sql: "UPDATE profile_learning_job SET state='queued',attempts=0 WHERE conversation_id=?", arguments: [w.conversation]) }
        await w.service.refreshPending()
        XCTAssertEqual(w.fake.requests.count, 2)
        XCTAssertEqual(try profileRows(w), first)
        XCTAssertEqual(try state(w), "done")
    }

    /// Must pass: a profile job never rewrites a recap, changes its revision or queues a Redo.
    func testAProfileJobLeavesTheRecapBytesAndSummaryRevisionUnchanged() async throws {
        let w = try world()
        w.fake.facts = goodFacts(w)
        let before = try recapRows(w)
        let body = try w.f.rows("SELECT body,input_rev,run_id FROM summary WHERE scope='conversation' AND scope_key=?", [String(w.conversation)])
        await w.service.recapCommitted(conversationID: w.conversation)
        await w.service.refreshPending()
        XCTAssertEqual(try values(w, w.zara), ["Oat milk in coffee"], "the job did learn")
        XCTAssertEqual(try recapRows(w), before)
        XCTAssertEqual(try w.f.rows("SELECT body,input_rev,run_id FROM summary WHERE scope='conversation' AND scope_key=?", [String(w.conversation)]), body)
    }

    func testAFailedJobLeavesTheRecapAloneAndIsRetriedLater() async throws {
        let w = try world()
        w.fake.facts = goodFacts(w)
        w.fake.during = { throw ProviderFailure(error: .malformedResponse, usage: ProviderUsage(inputTokens: 4_000, outputTokens: 10),
                                                cost: ProviderCost(microUSD: 5_000, source: .priceTable), responseID: "msg-bad") }
        let before = try recapRows(w)
        await w.service.recapCommitted(conversationID: w.conversation)
        await w.service.refreshPending()
        XCTAssertEqual(try recapRows(w), before)
        XCTAssertEqual(try values(w, w.zara), [])
        let failed = try XCTUnwrap(try job(w))
        XCTAssertEqual(failed["state"] as String, "queued")
        XCTAssertEqual(failed["attempts"] as Int, 1)
        XCTAssertNil(failed["claim"] as String?)
        XCTAssertEqual(try w.f.count("SELECT count(*) FROM ask_attempt WHERE purpose='profile' AND outcome='error' AND cost_microusd=5000"), 1)

        // A cut-off reply is not applied either.
        w.fake.during = {}
        w.fake.outcome = .incomplete
        try w.f.write { db in try db.execute(sql: "UPDATE profile_learning_job SET attempted_at=0 WHERE conversation_id=?", arguments: [w.conversation]) }
        await w.service.refreshPending()
        XCTAssertEqual(w.fake.requests.count, 2)
        XCTAssertEqual(try values(w, w.zara), [])
        XCTAssertEqual(try recapRows(w), before)
    }

    // MARK: - Transport failures

    func testAnOfflineFailureBeforeSendingIsRolledBack() async throws {
        let w = try world()
        w.fake.during = { throw URLError(.notConnectedToInternet) }
        await w.service.recapCommitted(conversationID: w.conversation)
        await w.service.refreshPending()
        XCTAssertEqual(w.fake.requests.count, 1)
        let queued = try XCTUnwrap(try job(w))
        XCTAssertEqual(queued["state"] as String, "queued")
        XCTAssertEqual(queued["attempts"] as Int, 0, "nothing left the phone, so the attempt is not counted")
        XCTAssertNil(queued["claim"] as String?)
        XCTAssertEqual(try w.f.count("SELECT count(*) FROM ask_attempt WHERE purpose='profile'"), 0, "and nothing is in the spend ledger")

        // Back online: the same read goes out without waiting for the retry delay, and is applied.
        w.fake.during = {}
        w.fake.facts = goodFacts(w)
        await w.service.refreshPending()
        XCTAssertEqual(w.fake.requests.count, 2)
        XCTAssertEqual(try state(w), "done")
        XCTAssertEqual(try values(w, w.zara), ["Oat milk in coffee"])
    }

    func testATimeoutAfterSendingIsCountedAsUnknownSpendAndStopsAtMaxAttempts() async throws {
        let w = try world()
        w.fake.facts = goodFacts(w)
        await w.service.recapCommitted(conversationID: w.conversation)
        for code in [URLError.Code.timedOut, .networkConnectionLost] {
            w.fake.during = { throw URLError(code) }
            try w.f.write { db in try db.execute(sql: "UPDATE profile_learning_job SET attempted_at=0 WHERE conversation_id=?", arguments: [w.conversation]) }
            await w.service.refreshPending()
        }
        XCTAssertEqual(w.fake.requests.count, 2)
        let counted = try XCTUnwrap(try job(w))
        XCTAssertEqual(counted["state"] as String, "queued")
        XCTAssertEqual(counted["attempts"] as Int, 2, "the request may have been read and charged, so each attempt counts")
        XCTAssertNil(counted["claim"] as String?)
        XCTAssertEqual(try w.f.count("""
            SELECT count(*) FROM ask_attempt WHERE purpose='profile' AND outcome='error' AND cost_microusd IS NULL AND cost_source='unknown' AND ended_at IS NOT NULL
            """), 2, "each one is in the spend ledger with its cost unknown")

        // Timeouts never re-buy the read forever: the job fails at the attempt limit.
        w.fake.during = { throw URLError(.timedOut) }
        for _ in 0..<(ProcessingQueue.maxAttempts + 2) {
            try w.f.write { db in try db.execute(sql: "UPDATE profile_learning_job SET attempted_at=0 WHERE conversation_id=?", arguments: [w.conversation]) }
            await w.service.refreshPending()
        }
        XCTAssertEqual(w.fake.requests.count, ProcessingQueue.maxAttempts)
        XCTAssertEqual(try state(w), "failed")
        XCTAssertEqual(try w.f.count("SELECT count(*) FROM ask_attempt WHERE purpose='profile' AND cost_source='unknown'"), ProcessingQueue.maxAttempts)
        XCTAssertEqual(try values(w, w.zara), [])
    }

    // MARK: - Voice relabels

    /// Tagging a voice can relabel other conversations through `rematch`. PRF3: the first name for a voice takes
    /// nothing back, so it does not re-read those conversations. Moving a voice off a person still on file can
    /// invalidate learning without a new transcript revision. An edit that changes no assignments preserves it.
    func testAVoiceRelabelInAnotherConversationInvalidatesItsLearning() async throws {
        let w = try world()
        w.fake.facts = goodFacts(w)
        let ids = try await w.f.database.queue.write { db -> (here: Int64, elsewhere: Int64) in
            try db.execute(sql: "INSERT INTO speaker_turn(segment_id,start_time,end_time,batch_start,batch_label) VALUES(1,?,?,?,'S1')",
                           arguments: [t0, t0 + 5_000, t0])
            let here = db.lastInsertedRowID
            // A turn of the same lane in no conversation this job reads: the one the owner tags.
            try db.execute(sql: "INSERT INTO speaker_turn(segment_id,start_time,end_time,batch_start,batch_label) VALUES(1,?,?,?,'S1')",
                           arguments: [t0 + 86_400_000, t0 + 86_405_000, t0 + 86_400_000])
            return (here, db.lastInsertedRowID)
        }
        await w.service.recapCommitted(conversationID: w.conversation)
        await w.service.refreshPending()
        XCTAssertEqual(try state(w), "done")
        XCTAssertEqual(try values(w, w.zara), ["Oat milk in coffee"])
        let rev: Int64 = try w.f.rows("SELECT transcript_rev FROM conversation WHERE id=?", [w.conversation])[0]["transcript_rev"]
        let speakers = SpeakerStore(database: w.f.database)

        // Nothing about who is speaking changes: the learning stands.
        try w.f.write { db in
            try speakers.changingLabels(db, paidTurnIDs: [ids.elsewhere]) {
                try db.execute(sql: "UPDATE speaker_turn SET confidence=0.4 WHERE id IN (?,?)", arguments: [ids.here, ids.elsewhere])
            }
        }
        let unchanged = try XCTUnwrap(try job(w))
        XCTAssertEqual(unchanged["state"] as String, "done")
        XCTAssertEqual(unchanged["generation"] as Int64, 1)
        XCTAssertEqual(try values(w, w.zara), ["Oat milk in coffee"])

        // The owner tags the other turn; the rematch that follows names this conversation's voice too. A first name
        // takes nothing back: no new read.
        try w.f.write { db in
            try speakers.changingLabels(db, paidTurnIDs: [ids.elsewhere]) {
                try db.execute(sql: "UPDATE speaker_turn SET person_id=?,assignment='owner',confidence=1 WHERE id=?", arguments: [w.dan, ids.elsewhere])
                try db.execute(sql: "UPDATE speaker_turn SET person_id=?,assignment='auto',confidence=0.9 WHERE id=?", arguments: [w.dan, ids.here])
            }
        }
        let named = try XCTUnwrap(try job(w))
        XCTAssertEqual(named["state"] as String, "done", "a voice named for the first time does not resend the conversation")
        XCTAssertEqual(named["generation"] as Int64, 1)

        // The owner corrects it: that voice was Zara, not Dan. What Dan was taught from here may be wrong.
        try w.f.write { db in
            try speakers.changingLabels(db, paidTurnIDs: [ids.elsewhere]) {
                try db.execute(sql: "UPDATE speaker_turn SET person_id=?,assignment='owner',confidence=1 WHERE id=?", arguments: [w.zara, ids.elsewhere])
                try db.execute(sql: "UPDATE speaker_turn SET person_id=?,assignment='auto',confidence=0.9 WHERE id=?", arguments: [w.zara, ids.here])
            }
        }
        let revAfter: Int64 = try w.f.rows("SELECT transcript_rev FROM conversation WHERE id=?", [w.conversation])[0]["transcript_rev"]
        XCTAssertEqual(revAfter, rev, "a label change is not a new transcript revision, so reconcile alone would never see it")
        let stale = try XCTUnwrap(try job(w))
        XCTAssertEqual(stale["transcript_rev"] as Int64, -1, "the edit only marks the job stale")
        XCTAssertEqual(stale["generation"] as Int64, 2, "a reply in flight for the old labels is dropped")
        XCTAssertEqual(try values(w, w.zara), ["Oat milk in coffee"], "nothing is deleted inside the edit's own transaction")

        try w.f.write { db in try ProfileLearning.reconcile(db, now: t0 + 60_000) }
        let invalidated = try XCTUnwrap(try job(w))
        XCTAssertEqual(invalidated["state"] as String, "queued")
        XCTAssertEqual(invalidated["transcript_rev"] as Int64, rev)
        XCTAssertEqual(invalidated["generation"] as Int64, 3)
        XCTAssertEqual(try w.f.count("SELECT count(*) FROM profile_fact_evidence"), 0, "sentences read under the old labels go")
        XCTAssertEqual(try values(w, w.zara), [])
        XCTAssertEqual(try w.f.count("SELECT count(*) FROM sqlite_temp_master WHERE name LIKE 'prf1_%'"), 0, "the edit's watch is removed")
    }

    // MARK: - Transcript revisions

    // MARK: - Hidden recordings (TRV1)

    /// A recording hidden as not a conversation is never queued, by the post-commit enqueue or by catch-up, and a
    /// job it already had (and what it taught) goes at the next reconcile. Showing it again queues it as new.
    func testAHiddenRecordingIsNeverLearnedFromAndItsLearningGoesWhenItIsHidden() async throws {
        let hide = "UPDATE conversation SET ambient=1,hidden_reason='media' WHERE id=?"
        // Hidden before the recap commits: no job from enqueue or catch-up.
        let w = try world()
        try w.f.write { db in try db.execute(sql: hide, arguments: [w.conversation]) }
        w.fake.facts = goodFacts(w)
        await w.service.recapCommitted(conversationID: w.conversation)
        XCTAssertNil(try job(w), "enqueue skips a hidden recording")
        try w.f.write { db in try ProfileLearning.catchUp(db, database: w.f.database, now: t0 + 60_000, timeZone: Self.utc) }
        XCTAssertNil(try job(w), "catch-up skips it too")
        await w.service.refreshPending()
        XCTAssertTrue(w.fake.requests.isEmpty)

        // Shown again: it is queued as any new recap.
        try w.f.write { db in try db.execute(sql: "UPDATE conversation SET ambient=0,hidden_reason=NULL WHERE id=?", arguments: [w.conversation]) }
        try w.f.write { db in try ProfileLearning.catchUp(db, database: w.f.database, now: t0 + 60_000, timeZone: Self.utc) }
        await w.service.refreshPending()
        XCTAssertEqual(try state(w), "done")
        XCTAssertEqual(try values(w, w.zara), ["Oat milk in coffee"])

        // Hidden after it learned: reconcile drops the job, its sentences and the detail they alone supported.
        try w.f.write { db in try db.execute(sql: hide, arguments: [w.conversation]) }
        try w.f.write { db in try ProfileLearning.reconcile(db, now: t0 + 60_000) }
        XCTAssertNil(try job(w))
        XCTAssertEqual(try w.f.count("SELECT count(*) FROM profile_fact_evidence"), 0)
        XCTAssertEqual(try values(w, w.zara), [])
    }

    func testANewTranscriptRevisionInvalidatesTheSourcesAndQueuesTheJobAgain() async throws {
        let w = try world()
        w.fake.facts = goodFacts(w)
        await w.service.recapCommitted(conversationID: w.conversation)
        await w.service.refreshPending()
        XCTAssertEqual(try values(w, w.zara), ["Oat milk in coffee"])

        // Combine, Separate or a transcript fix moves the conversation to a new revision.
        try w.f.write { db in try db.execute(sql: "UPDATE conversation SET transcript_rev=transcript_rev+1 WHERE id=?", arguments: [w.conversation]) }
        let rev: Int64 = try w.f.rows("SELECT transcript_rev FROM conversation WHERE id=?", [w.conversation])[0]["transcript_rev"]
        try w.f.write { db in try ProfileLearning.reconcile(db, now: t0 + 60_000) }
        XCTAssertEqual(try w.f.count("SELECT count(*) FROM profile_fact_evidence"), 0, "sentences read from the old revision go")
        XCTAssertEqual(try w.f.count("SELECT count(*) FROM profile_learning_run"), 0)
        XCTAssertEqual(try values(w, w.zara), [], "a learned detail no sentence supports goes with them")
        let queued = try XCTUnwrap(try job(w))
        XCTAssertEqual(queued["state"] as String, "queued")
        XCTAssertEqual(queued["transcript_rev"] as Int64, rev)
        XCTAssertEqual(queued["generation"] as Int64, 2)

        await w.service.refreshPending()
        XCTAssertEqual(w.fake.requests.count, 2, "the new revision is read again")
        XCTAssertEqual(try values(w, w.zara), ["Oat milk in coffee"])
        XCTAssertEqual(try w.profiles.facts(person: w.zara).first?.sources.map(\.transcriptRev), [rev])
    }

    func testAReplyForARevisionThatChangedInFlightIsNeverApplied() async throws {
        let w = try world()
        w.fake.facts = goodFacts(w)
        let f = w.f, conversation = w.conversation
        w.fake.during = {
            try f.write { db in try db.execute(sql: "UPDATE conversation SET transcript_rev=transcript_rev+1 WHERE id=?", arguments: [conversation]) }
        }
        await w.service.recapCommitted(conversationID: w.conversation)
        await w.service.refreshPending()
        XCTAssertEqual(w.fake.requests.count, 1)
        XCTAssertEqual(try values(w, w.zara), [], "a reply about the old words is dropped")
        XCTAssertEqual(try w.f.count("SELECT count(*) FROM profile_learning_run"), 0)

        w.fake.during = {}
        try w.f.write { db in try db.execute(sql: "UPDATE profile_learning_job SET attempted_at=0 WHERE conversation_id=?", arguments: [w.conversation]) }
        await w.service.refreshPending()
        XCTAssertEqual(w.fake.requests.count, 2, "the next pass reads the new revision")
        XCTAssertEqual(try values(w, w.zara), ["Oat milk in coffee"])
    }
}
