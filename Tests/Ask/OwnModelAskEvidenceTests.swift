import GRDB
import XCTest
@testable import Recap

final class OwnModelAskEvidenceTests: XCTestCase {
    private let utc = TimeZone(secondsFromGMT: 0)!
    private let fixtureLine = "Dan: deck banana plans"
    private let fixtureAnchor = AskStore.Anchor(
        segmentID: 1, startTime: 1_793_718_900_000, endTime: 1_793_718_905_000, quote: "Dan: deck banana plans")

    private func addLine(_ f: AskToolFixture, segment: Int64, startMilliseconds: Int64, endMilliseconds: Int64, text: String) throws {
        try f.write { db in
            try db.execute(sql: """
                INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine) VALUES(?,?,?,?,'fixture')
                """, arguments: [segment, Double(startMilliseconds) / 1000, Double(endMilliseconds) / 1000, text])
        }
    }

    private func retrieve(_ f: AskToolFixture, _ question: String, scope: AskStore.Scope = .everything,
                          previousQuestion: String? = nil, previousAnswer: String? = nil,
                          previousSources: [AskStore.Anchor] = [], timeZone: TimeZone? = nil,
                          conversationIDs: [Int64] = []) throws -> [OwnModelAskEvidence.Passage] {
        let evidence = OwnModelAskEvidence(database: f.database)
        return try f.read { db in
            try evidence.retrieve(db, question: question, scope: scope, previousQuestion: previousQuestion,
                                  previousAnswer: previousAnswer, previousSources: previousSources,
                                  timeZone: timeZone ?? utc, conversationIDs: conversationIDs)
        }
    }

    /// Question words are matched with OR, not as one exact long phrase, and a real whole line comes back.
    func testQuestionWordsRetrieveARealWholeLineWithoutAnExactPhrase() throws {
        let f = try AskToolFixture()
        let passages = try retrieve(f, "Can you tell me where the banana plans were discussed?")
        XCTAssertEqual(passages.map(\.anchor), [fixtureAnchor])
        XCTAssertEqual(passages.first?.anchor.quote, fixtureLine)
        XCTAssertEqual(passages.first?.anchor.segmentID, 1)
        XCTAssertEqual(passages.first?.anchor.startTime, 1_793_718_900_000)
        XCTAssertEqual(passages.first?.anchor.endTime, 1_793_718_905_000)
        XCTAssertFalse(passages.first?.label.contains("Deck planning") ?? true, "summary titles are not label text")
        XCTAssertTrue(passages.first?.label.contains("2026-11-03") ?? false)
    }

    func testConversationPersonAndTopicScopesStayNarrow() throws {
        let f = try AskToolFixture()
        let second = "Me: banana plans for footings"
        try addLine(f, segment: 2, startMilliseconds: MadeFixture.t2, endMilliseconds: MadeFixture.t2 + 5_000, text: second)

        let firstConversation = try retrieve(f, "banana plans", scope: .conversation(
            start: MadeFixture.t1 - 60_000, end: MadeFixture.t1 + 1_200_000))
        XCTAssertEqual(firstConversation.map(\.anchor.quote), [fixtureLine])

        let secondConversation = try retrieve(f, "banana plans", scope: .conversation(
            start: MadeFixture.t2 - 60_000, end: MadeFixture.t2 + 600_000))
        XCTAssertEqual(secondConversation.map(\.anchor.quote), [second])

        let person = try retrieve(f, "banana plans", scope: .person(id: 2))
        XCTAssertEqual(person.map(\.anchor.quote), [fixtureLine])
        let topic = try retrieve(f, "banana plans", scope: .topic(id: 2))
        XCTAssertEqual(topic.map(\.anchor.quote), [fixtureLine])
        XCTAssertTrue(try retrieve(f, "banana plans", scope: .person(id: 999)).isEmpty)
        XCTAssertTrue(try retrieve(f, "banana plans", scope: .topic(id: 999)).isEmpty)
        XCTAssertTrue(try retrieve(f, "banana plans", scope: .conversation(start: 1, end: 2)).isEmpty)
    }

    func testDatesAndPeopleHelpNarrowAndRankWhenTheyMatchTheLibrary() throws {
        let f = try AskToolFixture()
        let later = "Dan: banana notes for tomorrow"
        try addLine(f, segment: 2, startMilliseconds: MadeFixture.t2, endMilliseconds: MadeFixture.t2 + 5_000, text: later)

        let third = try retrieve(f, "What did Dan say about banana on November 3?")
        XCTAssertEqual(third.map(\.anchor.quote), [fixtureLine])
        let fourth = try retrieve(f, "What did Dan say about banana on November 4?")
        XCTAssertEqual(fourth.map(\.anchor.quote), [later])
        let iso = try retrieve(f, "What did Dan say about banana on 2026-11-04?")
        XCTAssertEqual(iso.map(\.anchor.quote), [later])

        // A known person mentioned in the question prefers that person's conversations.
        let grapeInOne = "Me: grape plan ready"
        try addLine(f, segment: 1, startMilliseconds: MadeFixture.t1 + 60_000, endMilliseconds: MadeFixture.t1 + 65_000, text: grapeInOne)
        try addLine(f, segment: 2, startMilliseconds: MadeFixture.t2 + 60_000, endMilliseconds: MadeFixture.t2 + 65_000, text: grapeInOne)
        try f.write { db in
            try db.execute(sql: "INSERT INTO person(id,name) VALUES(3,'Maya'); INSERT INTO conversation_person(conversation_id,person_id,run_id) VALUES(2,3,1)")
        }
        let ranked = try retrieve(f, "Where did Maya mention the grape plan?")
        XCTAssertEqual(ranked.first?.anchor.segmentID, 2)
        XCTAssertEqual(ranked.first?.anchor.quote, grapeInOne)
    }

    func testFollowUpUsesPreviousQuestionAnswerAndStillCurrentPriorSource() throws {
        let f = try AskToolFixture()
        let followUp = try retrieve(f, "And who said that?", previousQuestion: "What did Dan say about banana plans?",
                                    previousAnswer: "He mentioned the deck.")
        XCTAssertEqual(followUp.map(\.anchor), [fixtureAnchor])

        let withPrior = try retrieve(f, "What about the schedule?", previousSources: [fixtureAnchor])
        XCTAssertEqual(withPrior.map(\.anchor), [fixtureAnchor])
        XCTAssertEqual(withPrior.first?.label, OwnModelAskEvidence.earlierCitedLabel)

        let stale = AskStore.Anchor(segmentID: 1, startTime: fixtureAnchor.startTime, endTime: fixtureAnchor.endTime,
                                    quote: "Dan: stale banana plans")
        let stalePrior = try retrieve(f, "What about the schedule?", previousSources: [stale])
        XCTAssertTrue(stalePrior.isEmpty)
    }

    func testNoMatchingTermsReturnNoFillerEvidence() throws {
        let f = try AskToolFixture()
        XCTAssertTrue(try retrieve(f, "Where is the chronometer from the Antarctic expedition?").isEmpty)
        XCTAssertTrue(try retrieve(f, "   ?!! ").isEmpty)
        let matched = try retrieve(f, "What did Dan say about banana plans?", previousQuestion: "Nothing matched yet")
        XCTAssertEqual(matched.map(\.anchor.quote), [fixtureLine])
    }

    func testCheckPassagesAndEligibleAnchorsRecheckScopeLabelsAndBatch() throws {
        let f = try AskToolFixture()
        let second = "Me: banana plans for footings"
        try addLine(f, segment: 2, startMilliseconds: MadeFixture.t2, endMilliseconds: MadeFixture.t2 + 5_000, text: second)
        let evidence = OwnModelAskEvidence(database: f.database)
        let conversation1 = AskStore.Scope.conversation(start: MadeFixture.t1 - 60_000, end: MadeFixture.t1 + 1_200_000)
        let conversation2 = AskStore.Scope.conversation(start: MadeFixture.t2 - 60_000, end: MadeFixture.t2 + 600_000)
        let passages = try retrieve(f, "banana plans", scope: conversation1)
        XCTAssertEqual(passages.map(\.anchor.quote), [fixtureLine])

        try f.read { db in
            let kept = try AskKeptPrivate(db)
            XCTAssertTrue(try evidence.checkPassages(db, passages: passages, scope: conversation1, kept: kept, timeZone: utc))
            XCTAssertFalse(try evidence.checkPassages(db, passages: passages, scope: conversation2, kept: kept, timeZone: utc))
            var tampered = passages
            tampered[0] = .init(anchor: passages[0].anchor, label: "Tampered title")
            XCTAssertFalse(try evidence.checkPassages(db, passages: tampered, scope: conversation1, kept: kept, timeZone: utc))
            let prior = OwnModelAskEvidence.Passage(anchor: passages[0].anchor, label: OwnModelAskEvidence.earlierCitedLabel)
            XCTAssertTrue(try evidence.checkPassages(db, passages: [prior], scope: conversation1, kept: kept, timeZone: utc))

            let spans = [AnchorKey(passages[0].anchor)]
            let resolved = try evidence.eligibleAnchors(db, spans: spans, scope: conversation1, kept: kept)
            XCTAssertEqual(resolved?.count, 1)
            XCTAssertEqual(resolved?.first, passages[0].anchor)
            XCTAssertNil(try evidence.eligibleAnchors(db, spans: spans, scope: conversation2, kept: kept))
            let missing = AnchorKey(segmentID: 1, start: passages[0].anchor.startTime + 1, end: passages[0].anchor.endTime)
            XCTAssertNil(try evidence.eligibleAnchors(db, spans: spans + [missing], scope: conversation1, kept: kept))
        }

        let topicPassages = try retrieve(f, "banana plans", scope: .topic(id: 2))
        XCTAssertEqual(topicPassages.map(\.anchor.quote), [fixtureLine])
        try f.write { db in try db.execute(sql: "DELETE FROM conversation_thread WHERE thread_id=2") }
        try f.read { db in
            let kept = try AskKeptPrivate(db)
            XCTAssertTrue(try evidence.isEligible(db, anchor: fixtureAnchor, kept: kept))
            XCTAssertFalse(try evidence.checkPassages(db, passages: topicPassages, scope: .topic(id: 2), kept: kept, timeZone: utc))
            XCTAssertNil(try evidence.eligibleAnchors(db, spans: [AnchorKey(fixtureAnchor)], scope: .topic(id: 2), kept: kept))
        }
    }

    func testKeptPrivateAndForgottenLinesAreNotEvidenceOrEligible() throws {
        let f = try AskToolFixture()
        let secret = "Me: banana secret plans"
        try addLine(f, segment: 2, startMilliseconds: MadeFixture.t2, endMilliseconds: MadeFixture.t2 + 5_000, text: secret)
        let secretAnchor = AskStore.Anchor(segmentID: 2, startTime: MadeFixture.t2, endTime: MadeFixture.t2 + 5_000, quote: secret)
        XCTAssertEqual(Set(try retrieve(f, "banana plans").map(\.anchor.quote)), [fixtureLine, secret])

        try f.write { db in
            try db.execute(sql: """
                INSERT INTO rule_processing_interval(rule_id,start_time,end_time,private_level,priority)
                VALUES('private',?,?,'noCloudAI',0)
                """, arguments: [MadeFixture.t2 - 60_000, MadeFixture.t2 + 600_000])
        }
        XCTAssertEqual(try retrieve(f, "banana plans").map(\.anchor.quote), [fixtureLine])
        let evidence = OwnModelAskEvidence(database: f.database)
        try f.read { db in
            let kept = try AskKeptPrivate(db)
            XCTAssertFalse(try evidence.isEligible(db, anchor: secretAnchor, kept: kept))
            XCTAssertNil(try evidence.eligibleAnchor(db, segment: 2, start: secretAnchor.startTime, end: secretAnchor.endTime, kept: kept))
            XCTAssertTrue(try evidence.isEligible(db, anchor: fixtureAnchor, kept: kept))
        }

        try f.write { db in
            try db.execute(sql: "DELETE FROM rule_processing_interval")
            try db.execute(sql: "INSERT INTO forgotten_range(segment_id,start_time,end_time,local_audio) VALUES(2,?,?,'none')",
                           arguments: [secretAnchor.startTime, secretAnchor.endTime])
        }
        XCTAssertEqual(try retrieve(f, "banana plans").map(\.anchor.quote), [fixtureLine])
        try f.read { db in
            let kept = try AskKeptPrivate(db)
            XCTAssertFalse(try evidence.isEligible(db, anchor: secretAnchor, kept: kept))
        }

        try f.write { db in
            try db.execute(sql: "DELETE FROM forgotten_range")
            try db.execute(sql: "DELETE FROM transcript_chunk WHERE segment_id=2")
        }
        XCTAssertEqual(try retrieve(f, "banana plans").map(\.anchor.quote), [fixtureLine])
        try f.read { db in
            let kept = try AskKeptPrivate(db)
            XCTAssertFalse(try evidence.isEligible(db, anchor: secretAnchor, kept: kept))
        }
    }

    func testHiddenRecordingsAreLeftOutButImportsStayShownAndReady() throws {
        let f = try AskToolFixture()
        let hidden = "Me: banana hidden line"
        let imported = "Pasted: banana imported line"
        try addLine(f, segment: 2, startMilliseconds: MadeFixture.t2, endMilliseconds: MadeFixture.t2 + 5_000, text: hidden)
        try addLine(f, segment: 3, startMilliseconds: MadeFixture.t3, endMilliseconds: MadeFixture.t3 + 5_000, text: imported)
        try f.write { db in
            try db.execute(sql: "UPDATE conversation SET ambient=1,hidden_reason='media' WHERE id IN (2,3)")
        }
        let passages = try retrieve(f, "banana")
        XCTAssertTrue(passages.contains { $0.anchor.quote == fixtureLine })
        XCTAssertTrue(passages.contains { $0.anchor.quote == imported })
        XCTAssertFalse(passages.contains { $0.anchor.quote == hidden })

        let importAnchor = AskStore.Anchor(segmentID: 3, startTime: MadeFixture.t3, endTime: MadeFixture.t3 + 5_000, quote: imported)
        let evidence = OwnModelAskEvidence(database: f.database)
        try f.read { db in
            let kept = try AskKeptPrivate(db)
            XCTAssertTrue(try evidence.isEligible(db, anchor: importAnchor, kept: kept))
            XCTAssertEqual(try evidence.eligibleAnchor(db, segment: 3, start: importAnchor.startTime, end: importAnchor.endTime, kept: kept),
                           importAnchor)
        }
        try f.write { db in try db.execute(sql: "UPDATE outside_import SET state='failed' WHERE id=1") }
        try f.read { db in
            let kept = try AskKeptPrivate(db)
            XCTAssertFalse(try evidence.isEligible(db, anchor: importAnchor, kept: kept))
            XCTAssertNil(try evidence.eligibleAnchor(db, segment: 3, start: importAnchor.startTime, end: importAnchor.endTime, kept: kept))
        }
        XCTAssertFalse(try retrieve(f, "banana").contains { $0.anchor.quote == imported })
    }

    func testLocalOnlyImportsStayOutOfEvidenceAndAnchorGatesUntilStartProcessing() throws {
        let f = try AskToolFixture()
        let imported = "Pasted: banana imported line"
        try addLine(f, segment: 3, startMilliseconds: MadeFixture.t3, endMilliseconds: MadeFixture.t3 + 5_000, text: imported)
        let importAnchor = AskStore.Anchor(segmentID: 3, startTime: MadeFixture.t3, endTime: MadeFixture.t3 + 5_000, quote: imported)
        let importScope = AskStore.Scope.conversation(start: MadeFixture.t3 - 60_000, end: MadeFixture.t3 + 60_000)
        let evidence = OwnModelAskEvidence(database: f.database)
        let repository = try TranscriptRepository(database: f.database, root: f.made.root)
        let imports = ImportStore(repository: repository)

        let passages = try retrieve(f, "banana", scope: importScope)
        XCTAssertEqual(passages.map(\.anchor), [importAnchor])
        let passage = try XCTUnwrap(passages.first)
        try f.read { db in
            let kept = try AskKeptPrivate(db)
            XCTAssertTrue(try evidence.isEligible(db, anchor: importAnchor, kept: kept))
            XCTAssertTrue(try evidence.isEligibleSpan(db, segment: 3, start: importAnchor.startTime, end: importAnchor.endTime, kept: kept))
            XCTAssertTrue(try evidence.scopeAllowed(db, scope: importScope, kept: kept, conversationIDs: []))
            XCTAssertTrue(try evidence.checkPassages(db, passages: [passage], scope: .everything, kept: kept, timeZone: utc))
            let anchors = try evidence.eligibleAnchors(db, spans: [AnchorKey(importAnchor)], scope: .everything, kept: kept)
            XCTAssertEqual(anchors ?? [], [importAnchor])
        }

        // Becoming local-only hides the ready import from retrieval, page scope and every anchor gate.
        try f.write { db in try db.execute(sql: "UPDATE outside_import SET local_only=1 WHERE id=1") }
        XCTAssertEqual(Set(try retrieve(f, "banana").map(\.anchor.quote)), [fixtureLine])
        XCTAssertTrue(try retrieve(f, "banana", scope: importScope).isEmpty)
        try f.read { db in
            let kept = try AskKeptPrivate(db)
            XCTAssertFalse(try evidence.isEligible(db, anchor: importAnchor, kept: kept))
            XCTAssertFalse(try evidence.isEligibleSpan(db, segment: 3, start: importAnchor.startTime, end: importAnchor.endTime, kept: kept))
            XCTAssertNil(try evidence.eligibleAnchor(db, segment: 3, start: importAnchor.startTime, end: importAnchor.endTime, kept: kept))
            XCTAssertFalse(try evidence.scopeAllowed(db, scope: importScope, kept: kept, conversationIDs: []))
            XCTAssertFalse(try evidence.checkPassages(db, passages: [passage], scope: .everything, kept: kept, timeZone: utc))
            XCTAssertNil(try evidence.eligibleAnchors(db, spans: [AnchorKey(importAnchor)], scope: .everything, kept: kept))
        }

        // The real Imports start action clears local_only, so the same line becomes available again.
        try imports.startProcessing(id: 1)
        XCTAssertEqual(Set(try retrieve(f, "banana").map(\.anchor.quote)), [fixtureLine, imported])
        XCTAssertEqual(try retrieve(f, "banana", scope: importScope).map(\.anchor), [importAnchor])
        try f.read { db in
            let kept = try AskKeptPrivate(db)
            XCTAssertTrue(try evidence.isEligible(db, anchor: importAnchor, kept: kept))
            XCTAssertTrue(try evidence.scopeAllowed(db, scope: importScope, kept: kept, conversationIDs: []))
            XCTAssertTrue(try evidence.checkPassages(db, passages: [passage], scope: .everything, kept: kept, timeZone: utc))
            let anchors = try evidence.eligibleAnchors(db, spans: [AnchorKey(importAnchor)], scope: .everything, kept: kept)
            XCTAssertEqual(anchors ?? [], [importAnchor])
        }
    }

    func testAnchorsAreWholeCurrentLinesAndShiftedOrEditedLinesInvalidateOldOnes() throws {
        let f = try AskToolFixture()
        let longText = "Me: " + String(repeating: "banana ", count: 20) + "final plans"
        try addLine(f, segment: 2, startMilliseconds: MadeFixture.t2, endMilliseconds: MadeFixture.t2 + 5_000, text: longText)
        let passages = try retrieve(f, "banana")
        let long = try XCTUnwrap(passages.first { $0.anchor.segmentID == 2 })
        XCTAssertEqual(long.anchor.quote, longText)
        XCTAssertEqual(long.anchor.startTime, MadeFixture.t2)
        XCTAssertEqual(long.anchor.endTime, MadeFixture.t2 + 5_000)

        let evidence = OwnModelAskEvidence(database: f.database)
        try f.write { db in
            try db.execute(sql: "UPDATE transcript_chunk SET start_time=start_time+10,end_time=end_time+10 WHERE segment_id=2")
        }
        try f.read { db in
            let kept = try AskKeptPrivate(db)
            XCTAssertFalse(try evidence.isEligible(db, anchor: long.anchor, kept: kept))
        }
        let shifted = try retrieve(f, "banana")
        let shiftedLine = try XCTUnwrap(shifted.first { $0.anchor.segmentID == 2 })
        XCTAssertEqual(shiftedLine.anchor.startTime, MadeFixture.t2 + 10_000)
        XCTAssertEqual(shiftedLine.anchor.endTime, MadeFixture.t2 + 15_000)
        XCTAssertEqual(shiftedLine.anchor.quote, longText)

        let editedText = "Me: edited banana plans"
        try f.write { db in
            try db.execute(sql: "UPDATE transcript_chunk SET text=? WHERE segment_id=2", arguments: [editedText])
        }
        try f.read { db in
            let kept = try AskKeptPrivate(db)
            XCTAssertFalse(try evidence.isEligible(db, anchor: shiftedLine.anchor, kept: kept))
        }
        let edited = try retrieve(f, "banana")
        let editedLine = try XCTUnwrap(edited.first { $0.anchor.segmentID == 2 })
        XCTAssertEqual(editedLine.anchor.quote, editedText)
        XCTAssertEqual(editedLine.anchor.startTime, MadeFixture.t2 + 10_000)
    }

    // MARK: - Owner Separate inside a word-timed chunk

    private let separateChunkText = "Because they buy the credits. You don't lose them. Does that make sense?"
    private let separateChunkOffsets: [Int64] = [0, 500, 1_000, 1_500, 2_000, 5_000, 5_400, 5_800, 6_200, 10_000, 10_300, 10_600, 10_900]

    /// The same word-timed chunk and real Separate path as `SentenceSeparateTests`.
    @discardableResult
    private func timedChunk(_ f: QueueFixture, _ text: String, start: Int64, end: Int64, offsets: [Int64]) throws -> Int64 {
        let tokens = text.split(separator: " ").map(String.init)
        XCTAssertEqual(tokens.count, offsets.count)
        let words = zip(tokens, offsets).map { word, offset in
            TimedTranscript.Word(startUnixMilliseconds: UInt64(start + offset), endUnixMilliseconds: UInt64(start + offset + 300), text: word)
        }
        var id: Int64 = 0
        try f.write { db in
            try db.execute(sql: "INSERT OR IGNORE INTO segment(id,start_time,uid) VALUES(1,0.0,'00000000-0000-0000-0000-000000000001')")
            try db.execute(sql: "INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine,words) VALUES(1,?,?,?,'fixture',?)",
                           arguments: [Double(start) / 1000, Double(end) / 1000, text, try TranscriptWordCodec.encode(words, chunkStart: UInt64(start))])
            id = db.lastInsertedRowID
            try db.execute(sql: "INSERT INTO transcript_change(segment_id,kind,start_time,end_time,words_changed,created_at) VALUES(1,'added',?,?,1,0)", arguments: [start, end])
        }
        return id
    }

    private func separatedFixture(helloStart: Int64 = t0, longStart: Int64 = t0 + 10_000,
                                  cutOffset: Int64 = 5_000, offsets: [Int64]? = nil) throws -> (f: QueueFixture, left: ProcessingStore.Conversation, right: ProcessingStore.Conversation, long: Int64) {
        let f = try QueueFixture()
        try timedChunk(f, "Hello there.", start: helloStart, end: helloStart + 10_000, offsets: [0, 400])
        let long = try timedChunk(f, separateChunkText, start: longStart, end: longStart + 20_000, offsets: offsets ?? separateChunkOffsets)
        try f.builder.drain()
        let id = try XCTUnwrap(f.store.conversations().first).id
        let operations = ConversationOperations(store: f.store, settings: { f.settings }, now: { f.now })
        try operations.separate(id, atTime: longStart + cutOffset)
        let rows = try f.store.conversations()
        XCTAssertEqual(rows.count, 2)
        return (f, rows[0], rows[1], long)
    }

    private func retrieve(_ database: RecapDatabase, _ question: String, scope: AskStore.Scope,
                          timeZone: TimeZone? = nil, conversationIDs: [Int64] = []) throws -> [OwnModelAskEvidence.Passage] {
        let evidence = OwnModelAskEvidence(database: database)
        return try database.queue.read { db in
            try evidence.retrieve(db, question: question, scope: scope, previousQuestion: nil, previousAnswer: nil,
                                  previousSources: [], timeZone: timeZone ?? utc, conversationIDs: conversationIDs)
        }
    }

    func testSeparatedRightPieceIsFoundInConversationPersonAndTopicScopesWithoutLeftLeak() throws {
        let (f, left, right, _) = try separatedFixture()
        try f.write { db in
            try db.execute(sql: """
                INSERT INTO run(id,job_id,kind,target,input_rev,provider,model,prompt_version,schema_version,origin,finished_at)
                VALUES(1,NULL,'extract','fixture',1,'apple_fm','fm',1,1,'device',0)
                """)
            try db.execute(sql: "INSERT INTO person(id,name) VALUES(7,'Maya'); INSERT INTO conversation_person(conversation_id,person_id,run_id) VALUES(?,7,1)", arguments: [right.id])
            try db.execute(sql: "INSERT INTO thread(id,title) VALUES(7,'Payments'); INSERT INTO conversation_thread(conversation_id,thread_id,run_id) VALUES(?,7,1)", arguments: [right.id])
        }
        let rightQuote = "You don't lose them. Does that make sense?"
        let leftQuote = "Because they buy the credits."
        let rightScope = AskStore.Scope.conversation(start: right.startTime, end: right.endTime)
        let leftScope = AskStore.Scope.conversation(start: left.startTime, end: left.endTime)

        XCTAssertEqual(try retrieve(f.database, "lose", scope: rightScope).map(\.anchor.quote), [rightQuote])
        XCTAssertEqual(try retrieve(f.database, "lose", scope: .person(id: 7)).map(\.anchor.quote), [rightQuote])
        XCTAssertEqual(try retrieve(f.database, "lose", scope: .topic(id: 7)).map(\.anchor.quote), [rightQuote])
        XCTAssertEqual(try retrieve(f.database, "credits", scope: leftScope).map(\.anchor.quote), [leftQuote])

        XCTAssertTrue(try retrieve(f.database, "credits", scope: rightScope).isEmpty, "left words do not leak into the right scope")
        XCTAssertTrue(try retrieve(f.database, "lose", scope: leftScope).isEmpty, "right words stay out of the left scope")
        XCTAssertTrue(try retrieve(f.database, "credits", scope: .person(id: 7)).isEmpty)
        XCTAssertTrue(try retrieve(f.database, "credits", scope: .topic(id: 7)).isEmpty)
        XCTAssertTrue(try retrieve(f.database, "xyzzynotfound", scope: rightScope).isEmpty)
    }

    func testSeparatedPieceDateFollowsTheResolvedPieceWhenTheParentChunkCrossesMidnight() throws {
        let midnight: Int64 = 1_794_441_600_000 // 2026-11-12 00:00:00 UTC
        let (f, _, right, _) = try separatedFixture(helloStart: midnight - 15_000, longStart: midnight - 5_000)
        XCTAssertEqual(right.startTime, midnight)
        let rightScope = AskStore.Scope.conversation(start: right.startTime, end: right.endTime)
        let rightQuote = "You don't lose them. Does that make sense?"

        XCTAssertEqual(try retrieve(f.database, "lose on 2026-11-12", scope: rightScope).map(\.anchor.quote), [rightQuote])
        XCTAssertTrue(try retrieve(f.database, "lose on 2026-11-11", scope: rightScope).isEmpty,
                      "the date filter uses the resolved right piece, not the parent chunk's start")
    }

    func testSeparatedPieceDoesNotBroadenWhenTheParentChunkIsHiddenOrPrivate() throws {
        let (f, left, right, _) = try separatedFixture()
        let rightScope = AskStore.Scope.conversation(start: right.startTime, end: right.endTime)
        let rightQuote = "You don't lose them. Does that make sense?"
        XCTAssertEqual(try retrieve(f.database, "lose", scope: rightScope).map(\.anchor.quote), [rightQuote])

        try f.write { db in
            try db.execute(sql: "UPDATE conversation SET ambient=1,hidden_reason='media' WHERE id=?", arguments: [left.id])
        }
        XCTAssertTrue(try retrieve(f.database, "lose", scope: rightScope).isEmpty,
                      "a hidden parent chunk owner keeps the right piece out")

        try f.write { db in
            try db.execute(sql: "UPDATE conversation SET ambient=0,hidden_reason=NULL WHERE id=?", arguments: [left.id])
            try db.execute(sql: """
                INSERT INTO rule_processing_interval(rule_id,start_time,end_time,private_level,priority)
                VALUES('private',?,?,'noCloudAI',0)
                """, arguments: [left.startTime, right.startTime])
        }
        XCTAssertTrue(try retrieve(f.database, "lose", scope: rightScope).isEmpty,
                      "a private parent chunk stays out even though the right span itself is not covered")
    }

    // MARK: - Scoped untimed imports and dated candidate prefilters

    /// An untimed import lane and an unrelated pendant lane share the exact zero-width card span.
    private func untimedImportCollision() throws -> (f: QueueFixture, importConversationID: Int64, pendantConversationID: Int64,
                                                      confirmed: Int64, importText: String, pendantText: String) {
        let f = try QueueFixture()
        try FileManager.default.createDirectory(at: f.uploads, withIntermediateDirectories: true)
        let repository = try TranscriptRepository(database: f.database, root: f.uploads, rewriteAfterCommit: false)
        let imports = ImportStore(repository: repository, now: { Date(timeIntervalSince1970: Double(f.now) / 1000) })
        let confirmed = t0
        let importText = "banana untimed import note"
        let parsed = try TranscriptParser.parse(pastedText: importText)
        let imported = try imports.commitText(parsed, confirmedTime: Date(timeIntervalSince1970: Double(confirmed) / 1000),
                                              door: "paste", contentHash: "untimed-import-one", bytes: importText.utf8.count, timeKnown: false)
        let other = "banana other untimed import"
        let otherParsed = try TranscriptParser.parse(pastedText: other)
        _ = try imports.commitText(otherParsed, confirmedTime: Date(timeIntervalSince1970: Double(confirmed + 2_000) / 1000),
                                   door: "paste", contentHash: "untimed-import-two", bytes: other.utf8.count, timeKnown: false)
        try f.builder.drain()
        let pendantText = "Me: banana nearby pendant"
        // The imports already allocated segment 1; this chunk needs its own pendant segment.
        let pendantSegment: Int64 = 1001
        try f.chunk(pendantText, confirmed, confirmed + 1_000, segment: pendantSegment)
        // Seed the collision deliberately; the builder is not required to keep zero-duration pendant rows.
        try f.write { db in
            XCTAssertTrue(try Bool.fetchOne(db, sql: "SELECT import_id IS NULL FROM segment WHERE id=?",
                                            arguments: [pendantSegment]) == true)
            try db.execute(sql: """
                INSERT INTO conversation(start_time,end_time,day,state)
                VALUES(?,?,'2026-11-05','closed')
                """, arguments: [confirmed, confirmed])
        }

        let rows = try f.database.queue.read { db -> [(id: Int64, start: Int64, end: Int64, importID: Int64?)] in
            try Row.fetchAll(db, sql: "SELECT id,start_time,end_time,import_id FROM conversation WHERE state!='merged' ORDER BY id").map { row in
                let id: Int64 = row["id"]
                let start: Int64 = row["start_time"]
                let end: Int64 = row["end_time"]
                let importID: Int64? = row["import_id"]
                return (id, start, end, importID)
            }
        }
        let importedRow = try XCTUnwrap(rows.first { $0.importID == imported.id })
        let pendantRow = try XCTUnwrap(rows.first { $0.importID == nil && $0.start == confirmed && $0.end == confirmed })
        XCTAssertEqual(importedRow.start, confirmed)
        XCTAssertEqual(importedRow.end, confirmed)
        return (f, importedRow.id, pendantRow.id, confirmed, importText, pendantText)
    }

    func testScopedUntimedImportUsesItsLaneInsteadOfItsZeroWidthCardSpan() throws {
        let fixture = try untimedImportCollision()
        let scope = AskStore.Scope.conversation(start: fixture.confirmed, end: fixture.confirmed)
        let imported = try retrieve(fixture.f.database, "banana", scope: scope,
                                    conversationIDs: [fixture.importConversationID])
        XCTAssertEqual(imported.map(\.anchor.quote), [fixture.importText])
        let pendant = try retrieve(fixture.f.database, "banana", scope: scope,
                                   conversationIDs: [fixture.pendantConversationID])
        XCTAssertEqual(pendant.map(\.anchor.quote), [fixture.pendantText])
    }

    func testSpanOnlyAmbiguousConversationSpanRefusesBothLanes() throws {
        let fixture = try untimedImportCollision()
        let scope = AskStore.Scope.conversation(start: fixture.confirmed, end: fixture.confirmed)
        XCTAssertTrue(try retrieve(fixture.f.database, "banana", scope: scope).isEmpty)
        let evidence = OwnModelAskEvidence(database: fixture.f.database)
        try fixture.f.database.queue.read { db in
            let kept = try AskKeptPrivate(db)
            XCTAssertFalse(try evidence.scopeAllowed(db, scope: scope, kept: kept, conversationIDs: []))
        }
    }

    func testIneligibleMatchesDoNotConsumeTheCandidateLimit() throws {
        enum Ineligible: String, CaseIterable {
            case hidden, privateMaterial, localOnlyImport, forgotten
        }
        for reason in Ineligible.allCases {
            let f = try AskToolFixture()
            let segment: Int64
            let base: Int64
            switch reason {
            case .hidden, .privateMaterial, .forgotten:
                segment = 2
                base = MadeFixture.t2
            case .localOnlyImport:
                segment = 3
                base = MadeFixture.t3 - 30_000
            }
            for i in 0..<40 {
                let start = base + Int64(i) * 1_000
                try addLine(f, segment: segment, startMilliseconds: start, endMilliseconds: start + 500, text: "banana")
            }
            switch reason {
            case .hidden:
                try f.write { db in
                    try db.execute(sql: "UPDATE conversation SET ambient=1,hidden_reason='media' WHERE id=2")
                }
            case .privateMaterial:
                // The stretch overlaps conversation 2 but not the matching chunks themselves, so the
                // loaded kept-conversation ranges (not only the interval) have to exclude them.
                try f.write { db in
                    try db.execute(sql: """
                        INSERT INTO rule_processing_interval(rule_id,start_time,end_time,private_level,priority)
                        VALUES('private',?,?,'noCloudAI',0)
                        """, arguments: [MadeFixture.t2 - 60_000, MadeFixture.t2 - 30_000])
                }
            case .localOnlyImport:
                try f.write { db in
                    try db.execute(sql: "UPDATE outside_import SET local_only=1 WHERE id=1")
                }
            case .forgotten:
                try f.write { db in
                    try db.execute(sql: """
                        INSERT INTO forgotten_range(segment_id,start_time,end_time,local_audio)
                        VALUES(2,?,?,'none')
                        """, arguments: [MadeFixture.t2 - 10_000, MadeFixture.t2 + 100_000])
                }
            }
            let passages = try retrieve(f, "banana")
            XCTAssertEqual(passages.map(\.anchor.quote), [fixtureLine], "\(reason.rawValue)")
        }
    }

    func testNinePriorCitationsLeaveRoomForANewMatchingPassage() throws {
        let f = try AskToolFixture()
        let mutatingStart = MadeFixture.t1 - 20_000
        var prior: [AskStore.Anchor] = []
        for index in 0..<9 {
            let start = mutatingStart + Int64(index) * 1_000
            let quote = index == 0 ? "banana" : "earlier orchard note \(index)"
            try addLine(f, segment: 1, startMilliseconds: start, endMilliseconds: start + 500, text: quote)
            prior.append(.init(segmentID: 1, startTime: start, endTime: start + 500, quote: quote))
        }
        let passages = try retrieve(f, "banana", previousQuestion: "What orchard notes were recorded?",
                                    previousAnswer: "The orchard notes mention banana.", previousSources: prior)
        XCTAssertEqual(passages.count, 10)
        XCTAssertTrue(passages.contains { $0.anchor == fixtureAnchor })
        XCTAssertTrue(prior.allSatisfy { source in passages.contains { $0.anchor == source } })
    }

    func testUnrelatedImportDoesNotUseThePendantScopesCandidateLimit() throws {
        let f = try AskToolFixture()
        for index in 0..<40 {
            let start = MadeFixture.t1 + Int64(index) * 1_000
            try addLine(f, segment: 3, startMilliseconds: start, endMilliseconds: start + 500, text: "banana")
        }
        let scope = AskStore.Scope.conversation(start: MadeFixture.t1 - 60_000, end: MadeFixture.t1 + 1_200_000)
        XCTAssertEqual(try retrieve(f, "banana", scope: scope).map(\.anchor.quote), [fixtureLine])
        XCTAssertEqual(try retrieve(f, "banana", scope: .topic(id: 2)).map(\.anchor.quote), [fixtureLine])
        XCTAssertEqual(try retrieve(f, "banana", scope: .person(id: 2)).map(\.anchor.quote), [fixtureLine])
    }

    func testDatePrefilterBeforeCandidateLimitFindsOlderDayWithoutGuessingYear() throws {
        let f = try AskToolFixture()
        for i in 0..<40 {
            let start = MadeFixture.t2 + Int64(i) * 1_000
            try addLine(f, segment: 2, startMilliseconds: start, endMilliseconds: start + 500, text: "Me: banana")
        }
        let lastYear = MadeFixture.t1 - 365 * 86_400_000
        try addLine(f, segment: 1, startMilliseconds: lastYear, endMilliseconds: lastYear + 5_000, text: "Dan: banana last year")

        let passages = try retrieve(f, "banana on November 3?")
        let quotes = Set(passages.map(\.anchor.quote))
        XCTAssertTrue(quotes.contains(fixtureLine), "older requested day survives the candidate limit")
        XCTAssertTrue(quotes.contains("Dan: banana last year"), "a date without a year matches the same month and day in any year")
        XCTAssertFalse(quotes.contains("Me: banana"))
    }

    func testDatePrefilterUsesTheDeviceTimeZoneBeforeCandidateLimit() throws {
        let f = try AskToolFixture()
        for i in 0..<40 {
            let start = MadeFixture.t3 + Int64(i) * 1_000
            try addLine(f, segment: 2, startMilliseconds: start, endMilliseconds: start + 500, text: "Me: banana")
        }
        // 2026-11-03 23:30 UTC is 2026-11-04 01:30 in UTC+2.
        let nearMidnight = MadeFixture.t1 + 8 * 3_600_000 + 15 * 60_000
        try addLine(f, segment: 2, startMilliseconds: nearMidnight, endMilliseconds: nearMidnight + 5_000, text: "Dan: banana near midnight")
        let zone = TimeZone(secondsFromGMT: 2 * 3_600)!

        let passages = try retrieve(f, "banana on November 4?", timeZone: zone)
        let quotes = Set(passages.map(\.anchor.quote))
        XCTAssertTrue(quotes.contains("Dan: banana near midnight"))
        XCTAssertFalse(quotes.contains("Me: banana"))
    }
}
