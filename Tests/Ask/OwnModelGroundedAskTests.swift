import GRDB
import XCTest
@testable import Recap

final class OwnModelGroundedAskTests: XCTestCase {
    private struct NoCloud: AskHTTP {
        func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            XCTFail("Personal Ask must not fall back to cloud")
            throw OwnModelError.unreachable
        }
    }

    private func makeService(_ fixture: AskToolFixture, client: OwnModelClient,
                         supportsTools: Bool? = nil, nativeMetadata: Bool = false) throws -> AskService {
        let defaults = try AccountSettings(database: fixture.database)
        let selection = OwnModelSelection(defaults: defaults, items: FakeArchiveSecItems())
        let address = nativeMetadata ? "https://computer.example.org" : "https://computer.example.org/custom"
        try selection.activate(endpoint: OwnModelEndpoint(address),
                               model: .init(id: "fixture", context: 16_384, toolCalls: supportsTools), key: nil)
        return AskService(database: fixture.database, asks: fixture.asks, http: NoCloud(), keys: AskToolFixture.Keys(),
                          defaults: defaults, ownModel: selection, ownModelClient: client)
    }

    func testPersonalAskRetrievesWithoutToolsAndSavesTheActualCitedLine() async throws {
        let fixture = try AskToolFixture()
        let client = OwnModelClient { request, _, _ in
            let body = try XCTUnwrap(request.httpBody)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
            XCTAssertNil(json["tools"])
            XCTAssertTrue(String(decoding: body, as: UTF8.self).contains("Dan: deck banana plans"))
            return try Self.completion(#"{"answer":"Dan mentioned banana plans.","sources":[1]}"#)
        }
        let service = try makeService(fixture, client: client, supportsTools: false)
        let question = "What did Dan say about the deck banana plans?"
        let exchange = try service.start(question: question, scope: .everything, label: "")
        guard case .answered = await service.run(exchange, question: question, scope: .everything) else {
            return XCTFail("A plain chat model with available evidence should answer without tools")
        }
        let answer = try XCTUnwrap(fixture.asks.exchanges(threadID: exchange.threadID).last)
        XCTAssertTrue(answer.answer.contains("Dan mentioned banana plans."))
        XCTAssertTrue(answer.answer.contains("[a1]"))
        XCTAssertEqual(answer.sources.map(\.quote), ["Dan: deck banana plans"])
        XCTAssertEqual(try fixture.read { db in
            try Int.fetchOne(db, sql: "SELECT count(*) FROM ask_exchange_input WHERE exchange_id=? AND kind='context'",
                             arguments: [exchange.id])
        }, 1)
    }

    func testNoLibraryMatchAbstainsWithoutSendingAnything() async throws {
        let fixture = try AskToolFixture()
        let client = OwnModelClient { _, _, _ in
            XCTFail("A question with no candidates must not contact the model")
            throw OwnModelError.unreachable
        }
        let service = try makeService(fixture, client: client)
        let question = "Where is the chronometer from the Antarctic expedition?"
        let exchange = try service.start(question: question, scope: .everything, label: "")
        guard case .answered = await service.run(exchange, question: question, scope: .everything) else {
            return XCTFail("An explicit no-evidence answer should not look like a connection failure")
        }
        let answer = try XCTUnwrap(fixture.asks.exchanges(threadID: exchange.threadID).last)
        XCTAssertTrue(answer.answer.localizedCaseInsensitiveContains("couldn’t find"))
        XCTAssertTrue(answer.sources.isEmpty)
    }

    func testDeletingEvidenceWhileTheModelWarmsUpStopsTheFinalRequest() async throws {
        let fixture = try AskToolFixture()
        let client = OwnModelClient { request, _, _ in
            if request.url?.path == "/api/v1/models" {
                try fixture.write { db in
                    try db.execute(sql: "DELETE FROM transcript_chunk WHERE segment_id=1; UPDATE forget_clock SET value=value+1 WHERE id=1")
                }
                return (404, Data())
            }
            if request.url?.path == "/api/ps" { return (404, Data()) }
            XCTFail("The prepared evidence was forgotten before the chat request")
            return try Self.completion(#"{"answer":"The answer uses removed evidence.","sources":[1]}"#)
        }
        let service = try makeService(fixture, client: client, nativeMetadata: true)
        let question = "What did Dan say about banana plans?"
        let exchange = try service.start(question: question, scope: .everything, label: "")
        guard case .ownModelFailed(.privacyChanged) = await service.run(exchange, question: question, scope: .everything) else {
            return XCTFail("Changing the Forget generation should stop the personal request")
        }
        let answer = try XCTUnwrap(fixture.asks.exchanges(threadID: exchange.threadID).last)
        XCTAssertEqual(answer.answer, "")
        XCTAssertTrue(answer.sources.isEmpty)
    }

    func testFollowUpUsesPriorQuestionAnswerAndCitedPassage() async throws {
        let fixture = try AskToolFixture()
        let followUp = "And who said that?"
        let client = OwnModelClient { request, _, _ in
            let requestText = String(decoding: try XCTUnwrap(request.httpBody), as: UTF8.self)
            XCTAssertTrue(requestText.contains("Dan: deck banana plans"))
            if requestText.contains(followUp) {
                XCTAssertTrue(requestText.contains("What did Dan say about banana plans?"))
                XCTAssertTrue(requestText.contains("He mentioned the deck."))
                return try Self.completion(#"{"answer":"Dan said it.","sources":[1]}"#)
            }
            return try Self.completion(#"{"answer":"He mentioned the deck.","sources":[1]}"#)
        }
        let service = try makeService(fixture, client: client)
        let question = "What did Dan say about banana plans?"
        let first = try service.start(question: question, scope: .everything, label: "")
        guard case .answered = await service.run(first, question: question, scope: .everything) else {
            return XCTFail("Initial turn should answer")
        }
        let second = try service.start(question: followUp, scope: .everything, label: "", threadID: first.threadID)
        guard case .answered = await service.run(second, question: followUp, scope: .everything) else {
            return XCTFail("Follow-up should answer")
        }
        let last = try XCTUnwrap(fixture.asks.exchanges(threadID: first.threadID).last)
        XCTAssertTrue(last.answer.contains("Dan said it."))
        XCTAssertEqual(last.sources.map(\.quote), ["Dan: deck banana plans"])
    }

    func testChangingTranscriptDuringInferenceDiscardsTheAnswer() async throws {
        let fixture = try AskToolFixture()
        let client = OwnModelClient { _, _, _ in
            try fixture.write { db in
                try db.execute(sql: "UPDATE transcript_chunk SET text='Dan: edited fixture text' WHERE segment_id=1")
            }
            return try Self.completion(#"{"answer":"This depended on the earlier transcript.","sources":[1]}"#)
        }
        let service = try makeService(fixture, client: client)
        let question = "What did Dan say about banana plans?"
        let exchange = try service.start(question: question, scope: .everything, label: "")
        guard case .ownModelFailed(.privacyChanged) = await service.run(exchange, question: question, scope: .everything) else {
            return XCTFail("The saved source must still match the sent text")
        }
        let last = try XCTUnwrap(fixture.asks.exchanges(threadID: exchange.threadID).last)
        XCTAssertEqual(last.answer, "")
        XCTAssertTrue(last.sources.isEmpty)
    }

    func testMissingPriorInputPreventsReplayingHistory() async throws {
        let fixture = try AskToolFixture()
        let followUp = "What did Dan say about the deck?"
        let client = OwnModelClient { request, _, _ in
            let requestText = String(decoding: try XCTUnwrap(request.httpBody), as: UTF8.self)
            if requestText.contains(followUp) {
                XCTAssertFalse(requestText.contains("Earlier answer marker."))
                return try Self.completion(#"{"answer":"He mentioned banana plans.","sources":[1]}"#)
            }
            return try Self.completion(#"{"answer":"Earlier answer marker.","sources":[1]}"#)
        }
        let service = try makeService(fixture, client: client)
        let question = "What did Dan say about banana plans?"
        let first = try service.start(question: question, scope: .everything, label: "")
        guard case .answered = await service.run(first, question: question, scope: .everything) else {
            return XCTFail("Initial turn should answer")
        }
        try fixture.write { db in
            try db.execute(sql: "DELETE FROM ask_exchange_input WHERE exchange_id=?", arguments: [first.id])
            XCTAssertEqual(db.changesCount, 1)
        }
        let second = try service.start(question: followUp, scope: .everything, label: "", threadID: first.threadID)
        guard case .answered = await service.run(second, question: followUp, scope: .everything) else {
            return XCTFail("A standalone question with safe current evidence can still answer")
        }
    }
    func testKeepPrivateDuringInferenceDiscardsTheAnswer() async throws {
        let fixture = try AskToolFixture()
        let client = OwnModelClient { _, _, _ in
            try fixture.write { db in
                try db.execute(sql: """
                    INSERT INTO rule_processing_interval(rule_id,start_time,end_time,private_level,priority)
                    VALUES(?,?,?,?,?)
                    """, arguments: [UUID().uuidString, Int64(1793718900_000), Int64(1793718905_000),
                                      RulePrivateLevel.noCloudAI.rawValue, 0])
            }
            return try Self.completion(#"{"answer":"Dan mentioned banana plans.","sources":[1]}"#)
        }
        let service = try makeService(fixture, client: client)
        let question = "What did Dan say about banana plans?"
        let exchange = try service.start(question: question, scope: .everything, label: "")
        guard case .ownModelFailed(.privacyChanged) = await service.run(exchange, question: question, scope: .everything) else {
            return XCTFail("Evidence can become private after sending; discard the answer in that case")
        }
        let last = try XCTUnwrap(fixture.asks.exchanges(threadID: exchange.threadID).last)
        XCTAssertEqual(last.question, question)
        XCTAssertEqual(last.answer, "")
        XCTAssertTrue(last.sources.isEmpty)
    }
    func testUnrelatedForgetDoesNotDiscardSafeAnswer() async throws {
        let fixture = try AskToolFixture()
        let client = OwnModelClient { _, _, _ in
            try fixture.write { db in
                try db.execute(sql: """
                    INSERT INTO forgotten_range(segment_id,start_time,end_time) VALUES(1,1793718910000,1793718911000);
                    UPDATE forget_clock SET value=value+1 WHERE id=1;
                    """)
            }
            return try Self.completion(#"{"answer":"Dan mentioned banana plans.","sources":[1]}"#)
        }
        let service = try makeService(fixture, client: client)
        let question = "What did Dan say about banana plans?"
        let exchange = try service.start(question: question, scope: .everything, label: "")
        guard case .answered = await service.run(exchange, question: question, scope: .everything) else {
            return XCTFail("An unrelated Forget should not invalidate current evidence")
        }
        XCTAssertEqual(try fixture.asks.exchanges(threadID: exchange.threadID).last?.sources.map(\.quote),
                       ["Dan: deck banana plans"])
    }

    func testTranscriptChangeDuringTransportProbePreventsInference() async throws {
        let fixture = try AskToolFixture()
        let client = OwnModelClient.withTransport { _, _, _, recheck in
            try fixture.write { db in
                try db.execute(sql: "INSERT INTO forgotten_range(segment_id,start_time,end_time) VALUES(1,1793718901000,1793718902000)")
            }
            try XCTUnwrap(recheck)()
            XCTFail("A newly forgotten part of the passage must prevent inference")
            return try Self.completion(#"{"answer":"This must not be saved.","sources":[1]}"#)
        }
        let service = try makeService(fixture, client: client)
        let question = "What did Dan say about banana plans?"
        let exchange = try service.start(question: question, scope: .everything, label: "")
        guard case .ownModelFailed(.privacyChanged) = await service.run(exchange, question: question, scope: .everything) else {
            return XCTFail("The gate must be checked immediately before the inference request")
        }
        let last = try XCTUnwrap(fixture.asks.exchanges(threadID: exchange.threadID).last)
        XCTAssertEqual(last.answer, "")
        XCTAssertTrue(last.sources.isEmpty)
    }
    func testFoldedConversationUsesOnlyItsPublicParts() async throws {
        let fixture = try AskToolFixture()
        try fixture.write { db in
            try db.execute(sql: """
                INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine)
                VALUES(2,1793783100,1793783105,'The private banana plan is closed.','fixture'),
                      (3,1793904000,1793904005,'An unrelated banana plan was imported.','fixture');
                INSERT INTO rule_processing_interval(rule_id,start_time,end_time,private_level,priority)
                VALUES('private-folded-part',1793783100000,1793783105000,'noCloudAI',0);
                """)
        }
        let client = OwnModelClient { request, _, _ in
            let text = String(decoding: try XCTUnwrap(request.httpBody), as: UTF8.self)
            XCTAssertTrue(text.contains("Dan: deck banana plans"))
            XCTAssertFalse(text.contains("private banana"))
            XCTAssertFalse(text.contains("unrelated banana"))
            return try Self.completion(#"{"answer":"Dan mentioned the deck.","sources":[1]}"#)
        }
        let service = try makeService(fixture, client: client)
        // The outer interval covers both parts and also an import; only the two builder rows belong to this card.
        let scope = AskStore.Scope.conversation(start: MadeFixture.t1 - 60_000, end: MadeFixture.t3 + 60_000)
        let question = "What banana plans were mentioned?"
        let exchange = try service.start(question: question, scope: scope, label: "", conversationIDs: [1, 2])
        guard case .answered = await service.run(exchange, question: question, scope: scope) else {
            return XCTFail("The public part can answer despite another part being private")
        }
        let answer = try XCTUnwrap(fixture.asks.exchanges(threadID: exchange.threadID).last)
        XCTAssertEqual(answer.sources.map(\.quote), ["Dan: deck banana plans"])
    }
    func testTenPriorCitationsDoNotBlockSearchingTheNewQuestion() async throws {
        let fixture = try AskToolFixture()
        try fixture.write { db in
            for index in 0..<10 {
                let start = 1_793_718_920 + index * 2
                try db.execute(sql: "INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine) VALUES(1,?,?,?,'fixture')",
                               arguments: [start, start + 1, "Fixture watermelon packing detail \(index)"])
            }
        }
        let followUp = "What were the banana plans?"
        let client = OwnModelClient { request, _, _ in
            let requestText = String(decoding: try XCTUnwrap(request.httpBody), as: UTF8.self)
            if requestText.contains(followUp) {
                XCTAssertTrue(requestText.contains("Dan: deck banana plans"))
                XCTAssertFalse(requestText.contains("Earlier watermelon answer"))
                return try Self.completion(#"{"answer":"Dan mentioned the deck.","sources":[1]}"#)
            }
            return try Self.completion(#"{"answer":"Earlier watermelon answer.","sources":[1,2,3,4,5,6,7,8,9,10]}"#)
        }
        let service = try makeService(fixture, client: client)
        let question = "What watermelon packing details were recorded?"
        let first = try service.start(question: question, scope: .everything, label: "")
        guard case .answered = await service.run(first, question: question, scope: .everything) else {
            return XCTFail("The initial answer should cite ten passages")
        }
        XCTAssertEqual(try fixture.asks.exchanges(threadID: first.threadID).last?.sources.count, 10)

        let second = try service.start(question: followUp, scope: .everything, label: "", threadID: first.threadID)
        guard case .answered = await service.run(second, question: followUp, scope: .everything) else {
            return XCTFail("The new subject needs its own evidence")
        }
        let answer = try XCTUnwrap(fixture.asks.exchanges(threadID: first.threadID).last)
        XCTAssertEqual(answer.sources.map(\.quote), ["Dan: deck banana plans"])
    }
    private func overlappingImportFixture(_ importText: String) throws -> (AskToolFixture, AskStore.Scope, Int64, Int64) {
        let fixture = try AskToolFixture()
        let start = MadeFixture.t1 - 30_000, end = MadeFixture.t1 + 60_000
        try fixture.write { db in
            try db.execute(sql: "UPDATE conversation SET start_time=?,end_time=? WHERE id=3", arguments: [start, end])
            try db.execute(sql: "UPDATE segment SET start_time=?,end_time=? WHERE id=3",
                           arguments: [Double(start) / 1000, Double(end) / 1000])
            try db.execute(sql: "INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine) VALUES(3,?,?,?,'fixture')",
                           arguments: [Double(MadeFixture.t1) / 1000, Double(MadeFixture.t1 + 5_000) / 1000, importText])
        }
        return (fixture, .conversation(start: start, end: end), start, end)
    }

    func testForgettingAnUncitedSentPassageScrubsTheAnswerAndBlocksReplayAndLateWrite() async throws {
        for deleteDuringInference in [false, true] {
            let fixture = try AskToolFixture()
            let safe = "Dan: deck banana plans", omittedCitation = "The second banana plan needed a backup."
            let start = MadeFixture.t2, end = start + 5_000
            try fixture.write { db in
                try db.execute(sql: "INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine) VALUES(2,?,?,?,'fixture')",
                               arguments: [Double(start) / 1_000, Double(end) / 1_000, omittedCitation])
            }
            let repository = try TranscriptRepository(database: fixture.database, root: fixture.made.root, rewriteAfterCommit: false)
            let store = ProcessingStore(database: fixture.database)
            let builder = ConversationBuilder(store: store, coverage: { try repository.coverage(in: $0) }, settings: { .current() })
            let forget = ProcessingForget(database: fixture.database, repository: repository, builder: builder, store: store, settings: { .current() },
                                          stopPlayback: { _ in }, cancelTransfers: {}, root: fixture.made.root, temporaryDirectory: fixture.made.temporary)
            let ranges = [ForgetRange(segmentID: 2, start: start - 60_000, end: start + 600_000)]
            let question = "What were the banana plans?", followUp = "What deck banana plans still remain?"
            let replayed = Box(false)
            let client = OwnModelClient { request, _, _ in
                let payload = try AskToolFixture.object(try XCTUnwrap(request.httpBody))
                let messages = try XCTUnwrap(payload["messages"] as? [[String: String]])
                let prompt = try XCTUnwrap(messages.last?["content"])
                if prompt.contains(followUp) {
                    XCTAssertFalse(prompt.contains("Earlier answer:"))
                    XCTAssertFalse(prompt.contains(omittedCitation))
                    replayed.value = true
                    return try Self.completion(#"{"answer":"The deck plan remains.","sources":[1]}"#)
                }
                XCTAssertTrue(prompt.contains(omittedCitation), "The second passage was sent, even though it is not cited.")
                let lines = prompt.components(separatedBy: "\n")
                let index = try XCTUnwrap(lines.firstIndex(of: safe))
                guard index > 0 else { throw OwnModelError.invalidReply }
                let label = lines[index - 1]
                let citation = try XCTUnwrap(Int(label.prefix(while: \.isNumber)))
                if deleteDuringInference {
                    XCTAssertTrue(try forget.commit(ranges: ranges).deletedConversations.contains(2))
                }
                return try Self.completion(#"{"answer":"Both banana plans were discussed.","sources":[\#(citation)]}"#)
            }
            let service = try makeService(fixture, client: client)
            let first = try service.start(question: question, scope: .everything, label: "")
            let result = await service.run(first, question: question, scope: .everything)
            if deleteDuringInference {
                guard case .exchangeGone = result else { return XCTFail("The late reply must not write back") }
            } else {
                guard case .answered = result else { return XCTFail("Expected the original reply to be saved") }
                let completed = try XCTUnwrap(fixture.asks.exchanges(threadID: first.threadID).first)
                XCTAssertEqual(completed.sources.map(\.quote), [safe])
                let inputs = try fixture.read { db in
                    try Int64.fetchAll(db, sql: "SELECT DISTINCT segment_id FROM ask_exchange_input WHERE exchange_id=? ORDER BY segment_id",
                                      arguments: [first.id])
                }
                XCTAssertEqual(inputs, [1, 2])
                XCTAssertTrue(try forget.commit(ranges: ranges).deletedConversations.contains(2))
            }
            let scrubbed = try XCTUnwrap(fixture.asks.exchanges(threadID: first.threadID).first)
            XCTAssertEqual(scrubbed.answer, deleteDuringInference ? AskStore.interruptedByForget : AskStore.removedAnswer)
            XCTAssertEqual(scrubbed.question, question)
            XCTAssertTrue(scrubbed.sources.isEmpty)
            let second = try service.start(question: followUp, scope: .everything, label: "", threadID: first.threadID)
            guard case .answered = await service.run(second, question: followUp, scope: .everything) else {
                return XCTFail("Unaffected evidence should still answer")
            }
            XCTAssertTrue(replayed.value, "Check the follow-up actually reached the model.")
        }
    }

    func testPendingForgetHidesPriorOwnModelHistoryAndStopsPendingCurrent() async throws {
        let fixture = try AskToolFixture()
        let hidden = "Earlier hidden answer."
        let question = "What did Dan say about the deck banana plans?"
        let followUp = "And the banana plans again?"
        let requests = Box<[String]>([])
        let client = OwnModelClient { request, _, _ in
            let text = String(decoding: try XCTUnwrap(request.httpBody), as: UTF8.self)
            requests.value = requests.value + [text]
            return try Self.completion(text.contains(followUp)
                ? #"{"answer":"Dan mentioned banana plans.","sources":[1]}"#
                : #"{"answer":"Earlier hidden answer.","sources":[1]}"#)
        }
        let service = try makeService(fixture, client: client)
        let first = try service.start(question: question, scope: .everything, label: "")
        guard case .answered = await service.run(first, question: question, scope: .everything) else {
            return XCTFail("Initial personal answer should complete")
        }
        try fixture.write { db in
            try db.execute(sql: "UPDATE ask_exchange SET forget_pending='[999]' WHERE id=?", arguments: [first.id])
        }
        let second = try service.start(question: followUp, scope: .everything, label: "", threadID: first.threadID)
        guard case .answered = await service.run(second, question: followUp, scope: .everything) else {
            return XCTFail("Follow-up should still answer without pending history")
        }
        let followUpRequest = try XCTUnwrap(requests.value.last)
        XCTAssertTrue(followUpRequest.contains(followUp))
        XCTAssertFalse(followUpRequest.contains(hidden), "A pending-forget answer must not be replayed")
        let sent = requests.value.count
        let third = try service.start(question: "Third question?", scope: .everything, label: "", threadID: first.threadID)
        try fixture.write { db in
            try db.execute(sql: "UPDATE ask_exchange SET forget_pending='[998]' WHERE id=?", arguments: [third.id])
        }
        guard case .exchangeGone = await service.run(third, question: "Third question?", scope: .everything) else {
            return XCTFail("A pending exchange must not call the model or overwrite its answer")
        }
        XCTAssertEqual(requests.value.count, sent)
    }

    func testOwnModelImportScopeSurvivesOverlappingLocalForget() async throws {
        for explicit in [true, false] {
            let importText = "Me: import mango plans"
            let (fixture, scope, _, end) = try overlappingImportFixture(importText)
            let question = "What did the import say about mango?"
            let client = OwnModelClient { request, _, _ in
                let text = String(decoding: try XCTUnwrap(request.httpBody), as: UTF8.self)
                XCTAssertTrue(text.contains(importText))
                return try Self.completion(#"{"answer":"The import mentioned mango plans.","sources":[1]}"#)
            }
            let service = try makeService(fixture, client: client)
            let exchange = try service.start(question: question, scope: scope, label: "",
                                             conversationIDs: explicit ? [3] : [])
            guard case .answered = await service.run(exchange, question: question, scope: scope) else {
                return XCTFail("Import-scoped personal answer should complete (explicit: \(explicit))")
            }
            try fixture.write { db in
                try db.execute(sql: "INSERT INTO forgotten_range(segment_id,start_time,end_time) VALUES(1,?,?)",
                               arguments: [MadeFixture.t1, MadeFixture.t1 + 5_000])
                let range = try ForgetSteps.newestHull(db, segmentID: 1)
                try AskStore.markForForget(db, scope: ForgetScope(ranges: [range], people: [], threads: []))
                try AskStore.finishForget(db, rangeIDs: [range.id], at: end)
            }
            let saved = try XCTUnwrap(fixture.asks.exchanges(threadID: exchange.threadID).last)
            XCTAssertTrue(saved.answer.contains("mango plans"), "unrelated local forget must preserve import answer (explicit: \(explicit))")
            XCTAssertEqual(saved.sources.count, 1)
            let recordedInputs = try fixture.read { db in
                try Int.fetchOne(db, sql: "SELECT count(*) FROM ask_exchange_input WHERE exchange_id=? AND kind='context' AND segment_id=3",
                                 arguments: [exchange.id])
            }
            XCTAssertEqual(recordedInputs, 1, "The real passage keeps its import identity; the screen scope is not an input.")
        }
    }

    func testOwnModelImportScopeIsClearedWhenItsImportRangeIsForgotten() async throws {
        let importText = "Me: import mango plans"
        let (fixture, scope, _, end) = try overlappingImportFixture(importText)
        let question = "What did the import say about mango?"
        let client = OwnModelClient { _, _, _ in
            try Self.completion(#"{"answer":"The import mentioned mango plans.","sources":[1]}"#)
        }
        let service = try makeService(fixture, client: client)
        let exchange = try service.start(question: question, scope: scope, label: "", conversationIDs: [3])
        guard case .answered = await service.run(exchange, question: question, scope: scope) else {
            return XCTFail("Import-scoped personal answer should complete")
        }
        try fixture.write { db in
            try db.execute(sql: "INSERT INTO forgotten_range(segment_id,start_time,end_time) VALUES(3,?,?)",
                           arguments: [MadeFixture.t1 - 25_000, MadeFixture.t1 - 20_000])
            let unread = try ForgetSteps.newestHull(db, segmentID: 3)
            try AskStore.markForForget(db, scope: ForgetScope(ranges: [unread], people: [], threads: []))
            try AskStore.finishForget(db, rangeIDs: [unread.id], at: end)
        }
        let preserved = try XCTUnwrap(fixture.asks.exchanges(threadID: exchange.threadID).last)
        XCTAssertTrue(preserved.answer.contains("mango plans"), "A range inside the screen scope was not shown to the model.")
        try fixture.write { db in
            try db.execute(sql: "INSERT INTO forgotten_range(segment_id,start_time,end_time) VALUES(3,?,?)",
                           arguments: [MadeFixture.t1, MadeFixture.t1 + 5_000])
            let range = try ForgetSteps.newestHull(db, segmentID: 3)
            try AskStore.markForForget(db, scope: ForgetScope(ranges: [range], people: [], threads: []))
            try AskStore.finishForget(db, rangeIDs: [range.id], at: end)
        }
        let saved = try XCTUnwrap(fixture.asks.exchanges(threadID: exchange.threadID).last)
        XCTAssertEqual(saved.answer, AskStore.removedAnswer)
        XCTAssertTrue(saved.sources.isEmpty)
        let inputs = try fixture.read { db in
            try Int.fetchOne(db, sql: "SELECT count(*) FROM ask_exchange_input WHERE exchange_id=?", arguments: [exchange.id])
        }
        XCTAssertEqual(inputs, 0)
    }

    private static func completion(_ text: String) throws -> (Int, Data) {
        (200, try JSONSerialization.data(withJSONObject: [
            "choices": [["finish_reason": "stop", "message": ["content": text]]]
        ]))
    }
}