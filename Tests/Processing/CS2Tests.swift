import XCTest
import GRDB
@testable import Recap

/// CS2 (R173): real conversations only, and the model decides on pauses of 2 to 10 minutes.
/// Timestamped fixtures; no provider or network.
final class CS2Tests: XCTestCase {
    private func operations(_ f: QueueFixture) -> ConversationOperations {
        ConversationOperations(store: f.store, settings: { f.settings }, now: { f.now })
    }
    /// A builder with the pre-filter on, as in the app (the test host's default leaves it off).
    private func filtering(_ f: QueueFixture) -> ConversationBuilder {
        ConversationBuilder(store: f.store, coverage: { _ in nil }, now: { f.now }, settings: { f.settings },
                            tuning: .init(brief: .standard))
    }
    private func reply(classification: String? = nil, ambient: Bool? = nil, continues: Bool = false, two: Bool = false, line: Int = 0,
                       items: [XItem] = []) throws -> String {
        var object = try JSONSerialization.jsonObject(with: Data(extraction(items: items).utf8)) as! [String: Any]
        object["ambient"] = ambient
        if let classification { object["classification"] = classification }
        object["continues_previous"] = continues; object["looks_like_two"] = two; object["split_at_line"] = line; object["topic_shift"] = false
        return String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
    }
    private func spans(_ f: QueueFixture) throws -> [[Int64]] { try f.store.conversations().map { [$0.startTime, $0.endTime] } }
    private func hidden(_ f: QueueFixture, _ id: Int64) throws -> (Bool, String?) {
        let row = try XCTUnwrap(f.rows("SELECT ambient,hidden_reason FROM conversation WHERE id=?", [id]).first)
        return (row["ambient"] as Bool, row["hidden_reason"] as String?)
    }
    private func sleep(_ f: QueueFixture, _ start: Int64, _ end: Int64?) throws {
        try f.write { try $0.execute(sql: "INSERT INTO mic1_sleep_span(id,start_ms,end_ms,observed_until_ms) VALUES(?,?,?,?)",
                                     arguments: [UUID().uuidString, start, end, end ?? start]) }
    }
    /// Twenty-five words over about 20 s: past the pre-filter.
    private let talk = "so I think we should move the deck delivery to Saturday morning because the cedar boards come Friday and the crew is free"

    // MARK: - The pause rule

    func testBoundaryRuleSoftWindowSleepAndPlace() {
        XCTAssertEqual(ConversationRules.boundary(gap: 119_999), .join)
        XCTAssertEqual(ConversationRules.boundary(gap: 120_000), .soft)
        XCTAssertEqual(ConversationRules.boundary(gap: 599_999), .soft)
        XCTAssertEqual(ConversationRules.boundary(gap: 600_000), .split)
        // A sleeping mic is not silence: 5 min with 4 min asleep is 1 min of awake silence.
        XCTAssertEqual(ConversationRules.boundary(gap: 300_000, slept: 240_000), .join)
        XCTAssertEqual(ConversationRules.boundary(gap: 300_000, slept: 60_000), .soft)
        XCTAssertEqual(ConversationRules.boundary(gap: 660_000, slept: 660_000), .split, "Over 10 min always splits")
        XCTAssertEqual(ConversationRules.boundary(gap: 45_000, placeChanged: true), .split)
        XCTAssertEqual(ConversationRules.boundary(gap: 20_000, placeChanged: true), .join, "R36: place splits only across a 30 s pause")
        XCTAssertEqual(ConversationRules.boundary(gap: 180_000, placeChanged: false), .soft)
        XCTAssertEqual(ConversationRules.slept([.init(start: 0, end: 50), .init(start: 40, end: 80), .init(start: 200, end: 300)], from: 10, to: 250), 120)
    }

    /// The place evidence is what the phone records (`boundary_place_observation`: visits and significant-change
    /// fixes, no speed), read as the day map's stops. Standing means a stop: a visit, or fixes the owner stayed at 10 min.
    func testPlaceChangeNeedsStandingFixesOnBothSides() {
        func at(_ kind: BoundaryPlaceObservation.Kind, _ time: Int64, _ lat: Double) -> BoundaryPlaceObservation {
            BoundaryPlaceObservation(kind: kind, time: t0 + time, latitude: lat, longitude: -75.0, accuracy: 20)
        }
        func changed(_ evidence: [BoundaryPlaceObservation]) -> Bool? {
            ConversationRules.placeChanged(PlaceStops.derive(evidence, now: 0), before: t0 + 10_000, after: t0 + 90_000)
        }
        let here = at(.visitArrival, 0, 40.0)
        XCTAssertEqual(changed([here, at(.visitArrival, 100_000, 40.01)]), true, "about 1.1 km: another place")
        XCTAssertEqual(changed([here, at(.fix, 100_000, 40.0005)]), false, "about 55 m: still here")
        XCTAssertNil(changed([here, at(.fix, 100_000, 40.01), at(.fix, 200_000, 40.03)]), "Moving speech never splits on place")
        XCTAssertNil(changed([]))
        XCTAssertNil(changed([at(.fix, 0, 40.0), at(.fix, 100_000, 40.01)]), "two fixes 100 s and 1.1 km apart are a drive, not two stops")
        XCTAssertNil(changed([here, at(.visitArrival, 100_000, 40.0015)]), "about 170 m with each position ±20 m: too close to tell")
    }

    func testRealSilenceSplitsButMicSleepJoinsTheSamePause() throws {
        let silent = try QueueFixture()
        try silent.conversation([("before the pause", t0, t0 + 10_000), ("after the pause", t0 + 250_000, t0 + 260_000)])
        XCTAssertEqual(try spans(silent).count, 2, "Four minutes of awake silence is a soft boundary: split until the model joins it")

        let asleep = try QueueFixture()
        try sleep(asleep, t0 + 20_000, t0 + 240_000)
        try asleep.conversation([("before the pause", t0, t0 + 10_000), ("after the pause", t0 + 250_000, t0 + 260_000)])
        XCTAssertEqual(try spans(asleep), [[t0, t0 + 260_000]], "Mic asleep for 220 of the 240 s: not the end of the conversation")

        let long = try QueueFixture()
        try sleep(long, t0 + 10_000, t0 + 700_000)
        try long.conversation([("before", t0, t0 + 10_000), ("after", t0 + 700_000, t0 + 710_000)])
        XCTAssertEqual(try spans(long).count, 2, "Over 10 min splits even while the mic slept")
    }

    func testPlaceChangeSplitsAShortPause() throws {
        let f = try QueueFixture()
        // Home for a quarter of an hour (fixes iOS reports only on moving), then iOS's visit at the store 1.1 km away.
        try f.place(.fix, t0 - 900_000, lat: 40.0)
        try f.place(.visitArrival, t0 + 65_000, lat: 40.01)
        try f.conversation([("at home", t0, t0 + 10_000), ("at the store", t0 + 70_000, t0 + 80_000)])
        XCTAssertEqual(try spans(f).count, 2)
        XCTAssertEqual(try f.rows("SELECT at_time,reason FROM conversation_adjustment WHERE kind='split'").map { [$0["at_time"] as Int64] }, [[t0 + 70_000]],
                       "one reversible place cut at the line after the move")
        let same = try QueueFixture()
        try same.conversation([("at home", t0, t0 + 10_000), ("still home", t0 + 70_000, t0 + 80_000)])
        XCTAssertEqual(try spans(same).count, 1, "No place evidence: a 60 s pause never splits")
    }

    func testModelJoinsAcrossASoftPauseButNotOverTenMinutes() throws {
        let f = try QueueFixture()
        let first = try f.conversation([("Me: let's take a break", t0, t0 + 10_000)])
        let second = try f.conversation([("Me: ok where were we", t0 + 250_000, t0 + 260_000)])
        try f.extract(second, reply(continues: true))
        XCTAssertEqual(try spans(f), [[t0, t0 + 260_000]], "the first recap's continuation decision still combines an unpublished neighbour")
        XCTAssertEqual(try f.store.conversations().first?.id, first)
        XCTAssertTrue(try operations(f).history().contains { ($0["kind"] as String) == "combine" })

        let g = try QueueFixture()
        _ = try g.conversation([("Me: talk to you later", t0, t0 + 10_000)])
        let late = try g.conversation([("Me: hi again", t0 + 700_000, t0 + 710_000)])
        try g.extract(late, reply(continues: true))
        XCTAssertEqual(try spans(g).count, 2, "Over 10 min the model's continues is ignored")
    }

    func testOwnerCombineAndSeparateAlwaysWin() throws {
        let f = try QueueFixture()
        let a = try f.conversation([("one", t0, t0 + 10_000)])
        let b = try f.conversation([("two", t0 + 900_000, t0 + 910_000)])
        let op = operations(f)
        let joined = try op.combine(a, b)
        XCTAssertEqual(try spans(f).count, 1, "The owner's Combine bridges a 15 min pause")
        try op.undo(joined)
        XCTAssertEqual(try spans(f).count, 2)

        let g = try QueueFixture()
        try sleep(g, t0 + 20_000, t0 + 240_000)
        let id = try g.conversation([("before", t0, t0 + 10_000), ("after", t0 + 250_000, t0 + 260_000)])
        XCTAssertEqual(try spans(g).count, 1)
        try operations(g).separate(id, at: 2)
        XCTAssertEqual(try spans(g).count, 2, "The owner's Separate wins over a sleep join")
        try g.builder.rebuildAll()
        XCTAssertEqual(try spans(g).count, 2)
    }

    // MARK: - What the model sees for a soft pause

    func testRequestShowsPauseSleepPlaceAndTheOtherSidesLines() throws {
        let f = try QueueFixture()
        _ = try f.conversation([("Dana said the boards come Friday", t0, t0 + 10_000)])
        try sleep(f, t0 + 100_000, t0 + 160_000)
        let second = try f.conversation([("ok so Saturday then", t0 + 250_000, t0 + 260_000)])
        let job = try XCTUnwrap(f.desired(second).first)
        let text = input(of: try f.prepare(job).body)
        XCTAssertTrue(text.contains("PAUSE BEFORE: 4m 0s; mic asleep 1m 0s of it; place unknown"), text)
        XCTAssertTrue(text.contains("BEFORE THE PAUSE:\n[before 2:02:00 PM] Dana said the boards come Friday"), text)
        XCTAssertTrue(text.contains("[c1 2:06:10 PM] ok so Saturday then"))
        XCTAssertFalse(text.contains("[c2"), "The other side is context, never a citable line")
        XCTAssertTrue(try f.inputs(job.id).spans.contains([t0, t0 + 10_000]), "Its words are recorded as an input (R57 a)")
    }

    func testPauseInsideAJoinedConversationIsMarkedWithSleep() throws {
        let f = try QueueFixture()
        try sleep(f, t0 + 20_000, t0 + 240_000)
        let id = try f.conversation([("before", t0, t0 + 10_000), ("after", t0 + 250_000, t0 + 260_000)])
        let text = input(of: try f.prepare(XCTUnwrap(f.desired(id).first)).body)
        XCTAssertTrue(text.contains("[c1 2:02:00 PM] before\n[pause 4m 0s; mic asleep 3m 40s]\n[c2 2:06:10 PM] after"), text)
        XCTAssertFalse(text.contains("PAUSE BEFORE"))
    }

    func testSpeakersOnBothSidesReachTheModel() throws {
        func line(_ start: Int64, _ text: String, _ speaker: String?) -> ProcessingStore.TranscriptLine {
            .init(segmentID: 1, segmentUID: "s", startTime: start, endTime: start + 5_000, text: text, speaker: speaker)
        }
        let context = ExtractionInputBuilder.Context(
            startTime: t0 + 300_000, endTime: t0 + 310_000, timeZone: TimeZone(secondsFromGMT: 0)!, placeName: nil, previous: nil,
            people: [], threads: [], keep: [], dropped: [], lines: [line(t0 + 300_000, "back again", "Speaker 2")],
            pauseBefore: .init(gap: 290_000, slept: 0, placeChanged: false, ending: [line(t0, "see you", "Me")]))
        let part = try XCTUnwrap(ExtractionInputBuilder().build(context, identity: .init(target: "1", inputRevision: 0, provider: "xai", model: "m", effort: "low")).first)
        XCTAssertTrue(part.input.contains("PAUSE BEFORE: 4m 50s; mic asleep 0s of it; place unchanged\nBEFORE THE PAUSE:\n[before 2:02:00 PM] Me: see you"), part.input)
        XCTAssertTrue(part.input.contains("[c1 2:07:00 PM] Speaker 2: back again"))
        XCTAssertEqual(part.sourceMap.count, 1)
    }

    // MARK: - Not a conversation

    func testEachModelClassificationHidesWithItsReason() throws {
        let f = try QueueFixture()
        var id: [String: Int64] = [:]
        for (index, value) in ["conversation", "background", "media", "brief", "alone"].enumerated() {
            let start = t0 + Int64(index) * 1_000_000
            id[value] = try f.conversation([("words \(value)", start, start + 10_000)])
            try f.extract(id[value]!, reply(classification: value))
        }
        XCTAssertEqual(try hidden(f, id["conversation"]!).0, false)
        for value in ["background", "media", "brief", "alone"] {
            XCTAssertEqual(try hidden(f, id[value]!).0, true, value)
            XCTAssertEqual(try hidden(f, id[value]!).1, value)
        }
        XCTAssertEqual(try RollupStore(store: f.store).conversations(scope: "2026-11-11").map(\.id), [id["conversation"]!], "Hidden ones leave recaps")
        XCTAssertEqual(try f.count("SELECT count(*) FROM transcript_chunk"), 5, "Audio and words are kept")
    }

    /// A hide recorded for one card used to cover the next card too when that card started the very millisecond the
    /// first one ended: decisions now cover their stretch up to, not including, its end.
    func testAHideNeverReachesTheCardThatStartsTheMillisecondItEnds() throws {
        let f = try QueueFixture()
        let (first, next) = try f.database.queue.write { db -> (Int64, Int64) in
            try db.execute(sql: "INSERT INTO conversation(start_time,end_time,day,state) VALUES(?,?,'2026-11-11','closed')", arguments: [t0, t0 + 10_000])
            let first = db.lastInsertedRowID
            try db.execute(sql: "INSERT INTO conversation(start_time,end_time,day,state) VALUES(?,?,'2026-11-11','closed')", arguments: [t0 + 10_000, t0 + 20_000])
            let next = db.lastInsertedRowID
            try db.execute(sql: "INSERT INTO conversation_adjustment(kind,origin,start_time,end_time,value,previous_value,reason,created_at) VALUES('ambient','manual',?,?,1,0,'media',?)",
                           arguments: [t0, t0 + 10_000, f.now])
            try ConversationOperations.applyAmbient(db)
            return (first, next)
        }
        XCTAssertEqual(try hidden(f, first).0, true)
        XCTAssertEqual(try hidden(f, next).0, false, "the next card is not under the first card's hide")
        let covering = "SELECT count(*) FROM conversation_adjustment WHERE kind='ambient' AND \(ConversationRules.ambientCovers("?"))"
        XCTAssertEqual(try f.count(covering, [t0 + 10_000, t0 + 10_000, t0 + 10_000]), 0)
        XCTAssertEqual(try f.count(covering, [t0, t0, t0]), 1)
        XCTAssertTrue(ConversationRules.ambientCovers(decision: (start: t0, end: t0), t0), "a decision over one instant covers it")
    }

    func testValidatorReadsClassificationAndOlderAmbientReplies() throws {
        let map = ["c1": ExtractionSource(segmentID: 1, startTime: 0, endTime: 1, quote: "q")]
        func result(_ text: String) throws -> ExtractionResult {
            try ExtractionValidator().validate(Data(text.utf8), sourceMap: map, people: [], threads: [], existingPeople: [])
        }
        XCTAssertEqual(try result(reply(classification: "media")).hiddenReason, "media")
        XCTAssertNil(try result(reply(classification: "conversation")).hiddenReason)
        XCTAssertNil(try result(reply(classification: "sports")).hiddenReason, "An unknown word is not a reason to hide")
        XCTAssertEqual(try result(reply(ambient: true)).hiddenReason, "background", "A schema 2 reply still in the queue")
        XCTAssertNil(try result(reply(ambient: false)).hiddenReason)
        XCTAssertTrue(ExtractionContract.schema.contains(#""classification":{"type":"string","enum":["conversation","background","media","brief","alone"]}"#))
        XCTAssertFalse(ExtractionContract.schema.contains(#""ambient""#))
    }

    func testOwnerChoiceOutranksTheModelAcrossReextraction() throws {
        let f = try QueueFixture()
        let id = try f.conversation([("the news at six", t0, t0 + 10_000)])
        try f.extract(id, reply(classification: "media"))
        XCTAssertEqual(try hidden(f, id).0, true)
        _ = try operations(f).markNotConversation(id, false)
        try f.reextract(id, model: "fixture-2")
        try f.extract(id, reply(classification: "media"))
        XCTAssertEqual(try hidden(f, id).0, false, "Shown by the owner stays shown")

        let g = try QueueFixture()
        let other = try g.conversation([("we decided on cedar", t0, t0 + 10_000)])
        _ = try operations(g).markNotConversation(other)
        try g.extract(other, reply(classification: "conversation"))
        XCTAssertEqual(try hidden(g, other).0, true)
        XCTAssertEqual(try hidden(g, other).1, "other", "NC1 keeps the owner’s selected Other reason; the model cannot replace it")
    }

    func testPrefilterHidesBriefWithoutAModelCallAndIsReversible() throws {
        let f = try QueueFixture()
        let b = filtering(f)
        try f.chunk("Excuse me.", t0, t0 + 1_500)
        try f.chunk(talk, t0 + 1_200_000, t0 + 1_220_000)
        try b.drain()
        let conversations = try f.store.conversations()
        XCTAssertEqual(conversations.count, 2)
        let brief = conversations[0].id, real = conversations[1].id
        XCTAssertEqual(try hidden(f, brief).0, true)
        XCTAssertEqual(try hidden(f, brief).1, "brief")
        XCTAssertEqual(try f.desired(brief).count, 0, "No model call for a brief exchange")
        XCTAssertEqual(try hidden(f, real).0, false)
        XCTAssertEqual(try f.desired(real).count, 1)
        XCTAssertEqual(try f.count("SELECT count(*) FROM conversation_adjustment WHERE origin='signal' AND reason='brief'"), 1)

        // Show in Recaps: shown, and it gets its first recap.
        let token = try operations(f).markNotConversation(brief, false)
        XCTAssertEqual(try hidden(f, brief).0, false)
        XCTAssertEqual(try f.desired(brief).count, 1)
        try b.rebuildAll(); try b.drain()
        XCTAssertEqual(try hidden(f, brief).0, false, "The pre-filter never overrides the owner")
        try operations(f).undo(token)
        XCTAssertEqual(try hidden(f, brief).0, true)
        XCTAssertEqual(try hidden(f, brief).1, "brief", "Undo returns to the pre-filter's reason")
    }

    func testPrefilterThresholdsAndGrowth() throws {
        let rule = ConversationRules.Brief.standard
        XCTAssertTrue(rule.isBrief(speech: 14_999, words: 40))
        XCTAssertTrue(rule.isBrief(speech: 30_000, words: 19))
        XCTAssertFalse(rule.isBrief(speech: 15_000, words: 20))

        let f = try QueueFixture()
        let b = filtering(f)
        try f.chunk("Hello there, how are you?", t0, t0 + 3_000)
        try b.drain()
        let id = try XCTUnwrap(f.store.conversations().first).id
        XCTAssertEqual(try hidden(f, id).1, "brief")
        // The talk carries on 90 s later: the conversation grows past the pre-filter and is shown.
        try f.chunk(talk, t0 + 93_000, t0 + 113_000)
        try b.drain()
        XCTAssertEqual(try f.store.conversations().map(\.id), [id])
        XCTAssertEqual(try hidden(f, id).0, false)
        XCTAssertEqual(try f.desired(id).count, 1)
    }

    func testPrefilterLeavesOwnerKeptItemsAndImportsAlone() throws {
        let f = try QueueFixture()
        let id = try f.conversation([(talk, t0, t0 + 20_000)])
        try f.extract(id, extraction(items: [XItem(text: "Deck moves to Saturday")]))
        try f.write { try $0.execute(sql: "UPDATE item SET owner_state='confirmed'") }
        // Forget shrinks it to a few words: an item the owner kept still means it is worth keeping.
        try f.write { db in
            try db.execute(sql: "UPDATE transcript_chunk SET text='Saturday.', end_time=start_time+2")
            XCTAssertFalse(try ConversationOperations.prefilter(db, conversation: id, brief: .standard, now: f.now))
        }
        XCTAssertEqual(try hidden(f, id).0, false)
    }

    func testDeviceClassificationNeedsEveryWindowAndYieldsToTheOwner() async throws {
        let lines = (0..<8).map { ProcessingStore.TranscriptLine(segmentID: 1, segmentUID: "s", startTime: t0 + Int64($0) * 5_000, endTime: t0 + Int64($0) * 5_000 + 4_000, text: "line \($0)") }
        let input = try LocalExtractionInput.build(startTime: t0, endTime: t0 + 40_000, timeZone: TimeZone(secondsFromGMT: 0)!, lines: lines)
        func run(_ second: String) async throws -> LocalExtractionOutput? {
            let calls = Box(0)
            let session = P7FakeSession(windowReply: { _ in
                calls.value += 1
                return LocalWindowReply(title: "T", gist: "G", items: [], classification: calls.value == 1 ? "media" : second)
            })
            return try await LocalWindowing().run(input, session: session)
        }
        let mixed = try await run("conversation")
        XCTAssertEqual(mixed?.classification, "conversation", "One window of real talk keeps it")
        let media = try await run("media")
        XCTAssertEqual(media?.classification, "media")
        XCTAssertTrue(LocalExtractionContract.windowInstructions.contains("classification:"))

        let f = try QueueFixture()
        let id = try f.conversation([("the game is on", t0, t0 + 10_000)])
        try f.write { try ConversationOperations.applyDeviceClassification($0, conversation: id, reason: "media", now: f.now) }
        XCTAssertEqual(try hidden(f, id).1, "media")
        _ = try operations(f).markNotConversation(id, false)
        try f.write { try ConversationOperations.applyDeviceClassification($0, conversation: id, reason: "media", now: f.now) }
        XCTAssertEqual(try hidden(f, id).0, false)
    }

    func testHiddenRowWordsAndAccessibility() {
        var row = RecapConversation(id: "x", startMilliseconds: t0, endMilliseconds: t0 + 90_000, lines: [], isAmbient: true, hiddenReason: "media")
        XCTAssertEqual(row.hiddenLabel, "TV or radio")
        XCTAssertTrue(row.accessibilityLabel.hasPrefix("Not a conversation, TV or radio, "))
        row.hiddenReason = nil
        XCTAssertEqual(row.hiddenLabel, "Not a conversation")
        XCTAssertFalse(row.accessibilityLabel.hasPrefix("Not a conversation, Not a conversation"), "the owner's own hide is said once")
        XCTAssertEqual(ConversationRules.Reason.allCases.map(\.label), ["Background noise", "TV or radio", "Brief exchange", "Talking alone or to an assistant"])
    }

    // MARK: - One-time reprocess

    func testMigrationMarksReprocessOnlyWhereThereAreConversations() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("cs2-\(UUID().uuidString).sqlite").path
        defer { for suffix in ["", "-wal", "-shm", "-journal"] { try? FileManager.default.removeItem(atPath: path + suffix) } }
        let old = try RecapDatabase(path: path, stopAfter: "claude-feed-edits")
        try old.queue.write { try $0.execute(sql: "INSERT INTO conversation(start_time,end_time,day,state) VALUES(1,2,'2026-11-12','closed')") }
        let upgraded = try RecapDatabase(path: path)
        XCTAssertEqual(try upgraded.queue.read { try Int.fetchOne($0, sql: "PRAGMA user_version") }, ConversationRules.reprocessPending)
        let fresh = try RecapDatabase(path: ":memory:")
        XCTAssertEqual(try fresh.queue.read { try Int.fetchOne($0, sql: "PRAGMA user_version") }, 0)
    }

    func testReprocessRunsOnceOverTheLastWeekAndKeepsOwnerEdits() throws {
        let f = try QueueFixture()
        f.now = t0 + 86_400_000
        let old = try f.conversation([(talk, t0 - 10 * 86_400_000, t0 - 10 * 86_400_000 + 20_000)])
        let split = try f.conversation([("first part", t0, t0 + 10_000), ("second part", t0 + 60_000, t0 + 70_000)])
        let kept = try f.conversation([(talk, t0 + 1_000_000, t0 + 1_020_000)])
        let ownerHidden = try f.conversation([(talk, t0 + 2_000_000, t0 + 2_020_000)])
        for id in [old, split, kept, ownerHidden] { try f.extract(id, extraction(items: [XItem(text: "Fact \(id)")])) }
        try operations(f).separate(split, at: 2)
        let right = try XCTUnwrap(f.store.conversations().first { $0.startTime == t0 + 60_000 }).id
        for id in [split, right] { try f.extract(id, extraction(items: [])) }
        try f.write { try $0.execute(sql: "UPDATE item SET owner_state='confirmed' WHERE conversation_id=?", arguments: [kept]) }
        _ = try operations(f).markNotConversation(ownerHidden)
        let before = try f.count("SELECT count(*) FROM job")
        f.settings.model = "fixture-2" // stands in for the new prompt: a new job key for the same revision

        try f.write { try $0.execute(sql: "PRAGMA user_version = \(ConversationRules.reprocessPending)") }
        try f.builder.drain()
        let stale = try f.rows("SELECT target FROM job WHERE reason='stale' AND desired=1 AND state='queued'").map { Int64($0["target"] as String)! }
        XCTAssertTrue(stale.isEmpty, "v2 step 10: reprocessOnce skips every conversation that already has a recap")
        XCTAssertEqual(try f.count("PRAGMA user_version"), 0)
        try f.builder.drain()
        XCTAssertEqual(try f.count("SELECT count(*) FROM job"), before, "v2 step 10: the one-time pass queues no published recap")

        XCTAssertEqual(try spans(f).count, 5, "The owner's Separate survives regrouping")
        XCTAssertEqual(try hidden(f, ownerHidden).0, true)
        XCTAssertEqual(try f.items(kept).map(\.ownerState), ["confirmed"])
    }
}
