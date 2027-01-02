import XCTest
import GRDB
@testable import Recap

final class AskToolLoopTests: XCTestCase {
    func testSixToolRoundsThenAnswerWithCitationsAndFiles() async throws {
        let f = try AskToolFixture()
        var rounds: [Data] = []
        for i in 1...6 {
            let call = i == 2 ? AskToolFixture.function("save_file", AskToolFixture.save) : AskToolFixture.function("read", AskToolFixture.read)
            rounds.append(AskToolFixture.response(calls: [call], extra: i == 3 ? [AskToolWireTests.server] : []))
        }
        rounds.append(AskToolFixture.response(text: "# Answer\nIt is in the plan [s1]."))
        let http = AskFakeHTTP(rounds), service = f.service(http)
        let result = await service.run(f.exchange, question: "Tell me", scope: .everything)
        guard case .answered = result else { return XCTFail("Expected answer") }
        let count = await http.count(); XCTAssertEqual(count, 7)
        let exchange = try XCTUnwrap(f.asks.exchanges(threadID: f.exchange.threadID).first)
        XCTAssertEqual(exchange.state, "answered"); XCTAssertTrue(exchange.answer.contains("[a1]")); XCTAssertFalse(exchange.answer.contains("[s1]"))
        XCTAssertEqual(exchange.sources.count, 1)
        XCTAssertTrue(try f.asks.madeItems().isEmpty)
        try f.confirmFiles()
        let files = try f.asks.madeItems(); XCTAssertEqual(files.count, 1); XCTAssertEqual(files[0].exchangeID, exchange.id)
        XCTAssertTrue(files[0].spec.contains("[a1]")); XCTAssertEqual(files[0].sources.count, 1)
        try f.read { db in
            XCTAssertEqual(try String.fetchAll(db, sql: "SELECT outcome FROM ask_attempt ORDER BY id"), Array(repeating: "ok", count: 7))
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT SUM(cost_microusd) FROM ask_attempt"), 7000)
        }
        let requests = await http.all()
        XCTAssertNotNil(requests.last!.httpBody!.range(of: Data(AskToolWireTests.server.utf8)))
    }
    func testImageAndShellFilesSavedBeforeTheNextRound() async throws {
        let f = try AskToolFixture()
        let initial = AskToolFixture.response(calls: [AskToolFixture.function("read", AskToolFixture.read)], extra: [#"{"type":"image_generation_call","result":"AAECAw=="}"#, #"{"type":"shell_call","output":{"files":[{"container_id":"c1","path":"/workspace/home/data.csv"}]}}"#])
        let http = AskFakeHTTP([initial, Data("A,B\n1,2".utf8), AskToolFixture.response(text: "Files ready")])
        guard case .answered = await f.service(http).run(f.exchange, question: "Make files", scope: .everything) else { return XCTFail() }
        XCTAssertTrue(try f.asks.madeItems().isEmpty)
        try f.confirmFiles()
        let files = try f.asks.madeItems(); XCTAssertEqual(files.count, 2)
        XCTAssertEqual(Set(files.map(\.format)), ["png", "csv"])
        XCTAssertEqual(files.first(where: { $0.format == "png" })?.content, Data([0,1,2,3]))
        let requests = await http.all(); XCTAssertEqual(requests[1].url?.path, "/api/v1/containers/c1/files")
    }
    func testCancelMidRoundKeepsFinishedAttemptsTextAndSavedFile() async throws {
        let f = try AskToolFixture()
        let http = AskFakeHTTP([AskToolFixture.response(text: "Work kept", calls: [AskToolFixture.function("save_file", AskToolFixture.save)])], waitAtEnd: true)
        let task = Task { await f.service(http).run(f.exchange, question: "Make", scope: .everything) }
        while !(await http.isWaiting()) { try await Task.sleep(nanoseconds: 1_000_000) }
        task.cancel()
        guard case .cancelled = await task.value else { return XCTFail("Expected cancelled") }
        let count = await http.count(); XCTAssertEqual(count, 2)
        let exchange = try XCTUnwrap(f.asks.exchanges(threadID: f.exchange.threadID).first)
        XCTAssertEqual(exchange.state, "cancelled"); XCTAssertEqual(exchange.answer, "Work kept"); XCTAssertEqual(try f.asks.madeItems().count, 0)
        try f.read { db in
            XCTAssertEqual(try String.fetchAll(db, sql: "SELECT outcome FROM ask_attempt ORDER BY id"), ["ok", "cancelled"])
            XCTAssertEqual(try Int64.fetchOne(db, sql: "SELECT cost_microusd FROM ask_attempt ORDER BY id LIMIT 1"), 1000)
            XCTAssertNil(try Int64.fetchOne(db, sql: "SELECT cost_microusd FROM ask_attempt ORDER BY id DESC LIMIT 1"))
        }
    }
    func testIncompleteKeepsTextAndClosesAttempt() async throws {
        let f = try AskToolFixture(), http = AskFakeHTTP([AskToolFixture.response(text: "Partial", status: "incomplete")])
        guard case .incomplete = await f.service(http).run(f.exchange, question: "Tell", scope: .everything) else { return XCTFail() }
        let exchange = try XCTUnwrap(f.asks.exchanges(threadID: f.exchange.threadID).first)
        XCTAssertEqual(exchange.state, "incomplete"); XCTAssertEqual(exchange.answer, "Partial")
        XCTAssertEqual(try f.read { try String.fetchOne($0, sql: "SELECT outcome FROM ask_attempt") }, "incomplete")
    }
    func testRecoveryKeepsSourceOfUncitedTranscriptTextUntilForget() async throws {
        let f = try AskToolFixture()
        let copiedText = "Dan: deck banana plans"
        let http = AskFakeHTTP([
            AskToolFixture.response(calls: [AskToolFixture.function("read", AskToolFixture.read)]),
            AskToolFixture.response(text: copiedText, calls: [AskToolFixture.function("read", AskToolFixture.read)])
        ], waitAtEnd: true)
        let service = f.service(http)
        let task = Task { await service.run(f.exchange, question: "Tell me", scope: .everything) }
        defer { task.cancel() }

        let deadline = ContinuousClock.now + .seconds(5)
        while !(await http.isWaiting()), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let waiting = await http.isWaiting()
        guard waiting else {
            task.cancel()
            _ = await task.value
            return XCTFail("Expected the next model round to be outstanding")
        }
        // Recover while the next response is outstanding: apply has not run.
        try service.recoverAtLaunch()
        task.cancel()
        _ = await task.value
        let recovered = try XCTUnwrap(f.asks.exchanges(threadID: f.exchange.threadID).first)
        XCTAssertEqual(recovered.state, "failed")
        XCTAssertEqual(recovered.answer, copiedText)
        XCTAssertTrue(recovered.sources.isEmpty)

        let repository = try TranscriptRepository(database: f.database, root: f.made.root, rewriteAfterCommit: false)
        let store = ProcessingStore(database: f.database)
        let builder = ConversationBuilder(store: store, coverage: { try repository.coverage(in: $0) }, settings: { .current() })
        let forget = ProcessingForget(database: f.database, repository: repository, builder: builder, store: store, settings: { .current() },
                                      stopPlayback: { _ in }, cancelTransfers: {}, root: f.made.root, temporaryDirectory: f.made.temporary)
        let ranges = try forget.ranges(start: MadeFixture.t1 - 60_000, end: MadeFixture.t1 + 1_200_000)
        XCTAssertTrue(try forget.commit(ranges: ranges).deletedConversations.contains(1))
        let forgotten = try XCTUnwrap(f.asks.exchanges(threadID: f.exchange.threadID).first)
        XCTAssertEqual(forgotten.question, recovered.question)
        XCTAssertEqual(forgotten.answer, AskStore.removedAnswer)
    }

    func testConfirmedFileKeepsOnlyTheInputsFromItsProposal() async throws {
        let f = try AskToolFixture()
        try f.write { db in
            try db.execute(sql: "INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine) VALUES(2,?,?,?, 'fixture')",
                           arguments: [Double(MadeFixture.t2) / 1_000, Double(MadeFixture.t2 + 5_000) / 1_000, "An unrelated second passage"])
        }
        var file = AskToolFixture.save
        file["content"] = "# Deck\nThe banana plan."
        let later = ["what": "conversation", "id": "2", "parts": ["summary"], "page": ""] as [String: Any]
        let http = AskFakeHTTP([
            AskToolFixture.response(calls: [AskToolFixture.function("read", AskToolFixture.read)]),
            AskToolFixture.response(calls: [AskToolFixture.function("save_file", file)]),
            AskToolFixture.response(calls: [AskToolFixture.function("read", later)]),
            AskToolFixture.response(text: "The final answer also used the second conversation.")
        ])
        let service = f.service(http)
        guard case .answered = await service.run(f.exchange, question: "Tell me", scope: .everything) else {
            return XCTFail("Expected an answered exchange with two separate inputs")
        }
        try f.confirmFiles()
        let saved = try XCTUnwrap(f.asks.madeItems().first)
        let repository = try TranscriptRepository(database: f.database, root: f.made.root, rewriteAfterCommit: false)
        let store = ProcessingStore(database: f.database)
        let builder = ConversationBuilder(store: store, coverage: { try repository.coverage(in: $0) }, settings: { .current() })
        let forget = ProcessingForget(database: f.database, repository: repository, builder: builder, store: store, settings: { .current() },
                                      stopPlayback: { _ in }, cancelTransfers: {}, root: f.made.root, temporaryDirectory: f.made.temporary)
        let second = try forget.ranges(start: MadeFixture.t2 - 60_000, end: MadeFixture.t2 + 600_000)
        XCTAssertTrue(try forget.commit(ranges: second).deletedConversations.contains(2))
        XCTAssertEqual(try f.asks.exchanges(threadID: f.exchange.threadID).first?.answer, AskStore.removedAnswer)
        XCTAssertNotNil(try f.asks.madeItem(uid: saved.uid))

        let first = try forget.ranges(start: MadeFixture.t1 - 60_000, end: MadeFixture.t1 + 1_200_000)
        XCTAssertTrue(try forget.commit(ranges: first).deletedConversations.contains(1))
        XCTAssertNil(try f.asks.madeItem(uid: saved.uid))
    }

    func testRecoveryKeepsInputsOfUncitedFileWithoutAnAnswer() async throws {
        let f = try AskToolFixture()
        var file = AskToolFixture.save
        file["content"] = "# Deck\nDan: deck banana plans"
        let http = AskFakeHTTP([
            AskToolFixture.response(calls: [AskToolFixture.function("read", AskToolFixture.read)]),
            AskToolFixture.response(calls: [AskToolFixture.function("save_file", file)])
        ], waitAtEnd: true)
        let service = f.service(http)
        let task = Task { await service.run(f.exchange, question: "Make a file", scope: .everything) }
        defer { task.cancel() }

        let deadline = ContinuousClock.now + .seconds(5)
        while !(await http.isWaiting()), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let waiting = await http.isWaiting()
        guard waiting else {
            task.cancel()
            _ = await task.value
            return XCTFail("Expected the next model round to be outstanding")
        }
        try service.recoverAtLaunch()
        task.cancel()
        _ = await task.value
        try f.confirmFiles()
        let saved = try XCTUnwrap(f.asks.madeItems().first)
        XCTAssertTrue(saved.sources.isEmpty)

        let repository = try TranscriptRepository(database: f.database, root: f.made.root, rewriteAfterCommit: false)
        let store = ProcessingStore(database: f.database)
        let builder = ConversationBuilder(store: store, coverage: { try repository.coverage(in: $0) }, settings: { .current() })
        let forget = ProcessingForget(database: f.database, repository: repository, builder: builder, store: store, settings: { .current() },
                                      stopPlayback: { _ in }, cancelTransfers: {}, root: f.made.root, temporaryDirectory: f.made.temporary)
        let ranges = try forget.ranges(start: MadeFixture.t1 - 60_000, end: MadeFixture.t1 + 1_200_000)
        XCTAssertTrue(try forget.commit(ranges: ranges).deletedConversations.contains(1))
        XCTAssertNil(try f.asks.madeItem(uid: saved.uid))
    }

    func testKilledInFlightRecoveredAtLaunchAndFileKept() throws {
        let f = try AskToolFixture(); var state = AskTools.State()
        _ = try f.call("save_file", AskToolFixture.save, state: &state)
        try f.write { db in _ = try f.asks.beginAttempt(db, exchangeID: f.exchange.id, exchangeUID: f.exchange.uid, provider: "openrouter", model: "x-ai/grok-4.7") }
        try f.service(AskFakeHTTP()).recoverAtLaunch()
        XCTAssertEqual(try f.asks.exchanges(threadID: f.exchange.threadID).first?.state, "failed")
        XCTAssertEqual(try f.asks.madeItems().count, 0)
        XCTAssertEqual(try f.read { try String.fetchOne($0, sql: "SELECT outcome FROM ask_attempt") }, "unknown")
    }
    func testDeviceCallsSameToolsAndCreatesNoURLRequestOrAttempt() async throws {
        let f = try AskToolFixture(), http = AskFakeHTTP()
        guard case .answered = await f.service(http, onDevice: true, device: Device()).run(f.exchange, question: "Tell", scope: .everything) else { return XCTFail() }
        let count = await http.count(); XCTAssertEqual(count, 0)
        XCTAssertEqual(try f.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM ask_attempt") }, 0)
        let exchange = try XCTUnwrap(f.asks.exchanges(threadID: f.exchange.threadID).first)
        XCTAssertEqual(exchange.engine, "device"); XCTAssertEqual(exchange.answer, AskService.deviceDisclosure + "\n\nRead it [a1]")
    }
    func testPersonalAskRecordsUncitedToolRefsScopeAndInheritedHistoryInputs() async throws {
        let f = try AskToolFixture()
        let start = MadeFixture.t1 - 60_000, end = MadeFixture.t1 + 1_200_000
        let http = AskFakeHTTP([
            AskToolFixture.response(calls: [AskToolFixture.function("read", AskToolFixture.read)]),
            AskToolFixture.response(text: "First uncited answer"),
            AskToolFixture.response(text: "Second uncited answer")
        ])
        let service = f.service(http)
        guard case .answered = await service.run(f.exchange, question: "First", scope: .conversation(start: start, end: end)) else {
            return XCTFail("Expected first personal answer")
        }
        try f.read { db in
            let rows = try Row.fetchAll(db, sql: "SELECT segment_id,start_time,end_time,person_id,topic_id FROM ask_exchange_input WHERE exchange_id=? AND kind='context'", arguments: [f.exchange.id])
            XCTAssertTrue(rows.contains { ($0["segment_id"] as Int64?) == 1 && ($0["start_time"] as Int64?) == MadeFixture.t1 && ($0["end_time"] as Int64?) == MadeFixture.t1 + 5_000 },
                          "An uncited tool ref is still recorded as context")
            XCTAssertTrue(rows.contains { ($0["segment_id"] as Int64?) == nil && ($0["start_time"] as Int64?) == start && ($0["end_time"] as Int64?) == end },
                          "The conversation scope is recorded as context")
        }
        let first = try XCTUnwrap(f.asks.exchanges(threadID: f.exchange.threadID).first)
        XCTAssertTrue(first.sources.isEmpty)
        let second = try service.start(question: "Second", scope: .person(id: 2), label: "Dan", threadID: f.exchange.threadID)
        guard case .answered = await service.run(second, question: "Second", scope: .person(id: 2)) else {
            return XCTFail("Expected second personal answer")
        }
        try f.read { db in
            let rows = try Row.fetchAll(db, sql: "SELECT segment_id,start_time,end_time,person_id FROM ask_exchange_input WHERE exchange_id=? AND kind='context'", arguments: [second.id])
            XCTAssertTrue(rows.contains { ($0["segment_id"] as Int64?) == 1 && ($0["start_time"] as Int64?) == MadeFixture.t1 && ($0["end_time"] as Int64?) == MadeFixture.t1 + 5_000 },
                          "The follow-up inherits the earlier uncited tool ref")
            XCTAssertTrue(rows.contains { ($0["segment_id"] as Int64?) == nil && ($0["start_time"] as Int64?) == start && ($0["end_time"] as Int64?) == end },
                          "The follow-up inherits the earlier scope evidence")
            XCTAssertTrue(rows.contains { ($0["person_id"] as Int64?) == 2 }, "The current person scope is recorded")
        }
    }

    func testPersonalAskRecordsSummaryEvidenceAndOmitsAwaitingForgetHistory() async throws {
        let f = try AskToolFixture()
        let http = AskFakeHTTP([
            AskToolFixture.response(calls: [AskToolFixture.function("read", ["what": "conversation", "id": "1", "parts": ["summary"], "page": ""])]),
            AskToolFixture.response(text: "Read summary")
        ])
        let service = f.service(http)
        let question = try XCTUnwrap(f.asks.exchanges(threadID: f.exchange.threadID).first?.question)
        guard case .answered = await service.run(f.exchange, question: question, scope: .everything) else {
            return XCTFail("Expected summary answer")
        }
        try f.read { db in
            let recorded = try Int.fetchOne(db, sql: "SELECT count(*) FROM ask_exchange_input WHERE exchange_id=? AND kind='context' AND segment_id IS NULL AND start_time=? AND end_time=?",
                                          arguments: [f.exchange.id, MadeFixture.t1 - 60_000, MadeFixture.t1 + 1_200_000])
            XCTAssertEqual(recorded, 1, "Reading a summary records the conversation span as evidence")
        }
        try f.write { db in
            try db.execute(sql: "INSERT INTO forgotten_range(segment_id,start_time,end_time,chosen_start,chosen_end,local_audio,connector_source_sha256) VALUES(1,?,?,?,?,'pending','fixture-sha')",
                           arguments: [MadeFixture.t1, MadeFixture.t1 + 5_000, MadeFixture.t1, MadeFixture.t1 + 5_000])
            let range = try ForgetSteps.newestHull(db, segmentID: 1)
            try AskStore.markForForget(db, scope: ForgetScope(ranges: [range], people: [], threads: []))
            try db.execute(sql: "INSERT INTO ask_action(uid,exchange_id,kind,title,state,detail) VALUES('fixture-action',?,'reminder','Secret action title','proposed','')",
                           arguments: [f.exchange.id])
        }
        let prompt = try AskPrompt(database: f.database).request(question: "Next", scope: .everything, threadID: f.exchange.threadID)
        XCTAssertTrue(prompt.input.contains("Owner: \(question)"), "The owner's question stays")
        XCTAssertFalse(prompt.input.contains("Read summary"), "A waiting answer is not replayed")
        XCTAssertFalse(prompt.input.contains("Secret action title"), "Waiting action text is not replayed")
    }

    func testImportEvidenceAndFilesSurviveOverlappingLocalForget() async throws {
        let start = MadeFixture.t1, end = start + 5_000
        let read: [String: Any] = ["what": "conversation", "id": "3", "parts": ["summary"], "page": ""]
        let list: [String: Any] = ["what": "conversations", "query": "Pasted site notes", "from": "", "to": "",
                                   "person_id": "", "topic_id": "", "collection_id": "", "place_id": "", "page": ""]
        let search: [String: Any] = ["query": "Pasted site notes", "from": "", "to": "", "page": "", "kinds": ["summary"]]
        let cases: [(String, [String: Any], AskStore.Scope)] = [
            ("read", read, .everything), ("list", list, .everything), ("search", search, .everything),
            ("read", read, .conversation(start: start + 1, end: end - 1))
        ]
        for (tool, args, scope) in cases {
            let f = try AskToolFixture()
            try f.write { db in
                try db.execute(sql: "UPDATE conversation SET start_time=?,end_time=? WHERE id=3", arguments: [start + 1, end - 1])
                try db.execute(sql: "UPDATE segment SET start_time=?,end_time=? WHERE id=3", arguments: [Double(start) / 1000, Double(end) / 1000])
            }
            let http = AskFakeHTTP([
                AskToolFixture.response(calls: [AskToolFixture.function(tool, args)]),
                AskToolFixture.response(text: "Imported answer"),
                AskToolFixture.response(text: "Imported follow-up")
            ])
            let service = f.service(http)
            let exchange = try service.start(question: "What did the import say?", scope: scope, label: "")
            guard case .answered = await service.run(exchange, question: "What did the import say?", scope: scope) else {
                return XCTFail("Expected answer from \(tool)")
            }
            let followUp = try service.start(question: "Anything else?", scope: .everything, label: "", threadID: exchange.threadID)
            guard case .answered = await service.run(followUp, question: "Anything else?", scope: .everything) else {
                return XCTFail("Expected follow-up from \(tool)")
            }
            let file = try f.write { db in
                let file = try f.asks.addMadeItem(db, exchangeID: exchange.id, exchangeUID: exchange.uid, kind: .document,
                                                 title: "Imported file", spec: "{}", specVersion: 2, sources: [])
                let range = ForgottenHull(id: 1, segmentID: 1, segmentUID: "seg-one", start: start, end: end,
                                           chosenStart: start, chosenEnd: end)
                try AskStore.markForForget(db, scope: ForgetScope(ranges: [range], people: [], threads: []))
                try AskStore.finishForget(db, rangeIDs: [range.id], at: end)
                return file
            }
            XCTAssertEqual(try f.asks.exchanges(threadID: exchange.threadID).map(\.answer), ["Imported answer", "Imported follow-up"], tool)
            XCTAssertNotNil(try f.asks.madeItem(uid: file), tool)
        }
    }

    func testForgettingConversationRemovesAnotherThreadsAnswerFromItsUncitedFile() async throws {
        let f = try AskToolFixture()
        func ask(_ question: String, reading kind: String, id: String, parts: [String], answer: String) async throws -> AskService.ExchangeID {
            let http = AskFakeHTTP([
                AskToolFixture.response(calls: [AskToolFixture.function("read", ["what": kind, "id": id, "parts": parts, "page": ""])]),
                AskToolFixture.response(text: answer)
            ])
            let service = f.service(http)
            let exchange = try service.start(question: question, scope: .everything, label: "")
            guard case .answered = await service.run(exchange, question: question, scope: .everything) else {
                throw AskStore.StoreError.invalidInput
            }
            return exchange
        }
        func file(from id: String, title: String) async throws -> String {
            let owner = try await ask("Make notes", reading: "conversation", id: id, parts: ["summary"], answer: title)
            return try f.write { db in
                try f.asks.addMadeItem(db, exchangeID: owner.id, exchangeUID: owner.uid, kind: .document,
                                      title: title, spec: "{}", specVersion: 2, sources: [])
            }
        }

        let forgotten = try await file(from: "1", title: "Deck notes")
        let kept = try await file(from: "2", title: "Footings notes")
        let dependent = try await ask("Read the deck notes", reading: "file", id: forgotten, parts: [], answer: "Deck file answer")
        let unrelated = try await ask("Read the footings notes", reading: "file", id: kept, parts: [], answer: "Footings file answer")
        let root = f.made.root
        let repository = try TranscriptRepository(database: f.database, root: root, rewriteAfterCommit: false)
        let store = ProcessingStore(database: f.database)
        let builder = ConversationBuilder(store: store, coverage: { try repository.coverage(in: $0) }, settings: { .current() })
        let forget = ProcessingForget(database: f.database, repository: repository, builder: builder, store: store, settings: { .current() },
                                      stopPlayback: { _ in }, cancelTransfers: {}, root: root, temporaryDirectory: f.made.temporary)
        let ranges = try forget.ranges(start: MadeFixture.t1 - 60_000, end: MadeFixture.t1 + 1_200_000)
        let outcome = try forget.commit(ranges: ranges)
        XCTAssertTrue(outcome.deletedConversations.contains(1))
        XCTAssertEqual(try f.asks.exchanges(threadID: dependent.threadID).map(\.answer), [AskStore.removedAnswer])
        XCTAssertEqual(try f.asks.exchanges(threadID: unrelated.threadID).map(\.answer), ["Footings file answer"])
        XCTAssertNil(try f.asks.madeItem(uid: forgotten))
        XCTAssertNotNil(try f.asks.madeItem(uid: kept))
    }

    func testForgettingTheSecondListPageRemovesOnlyAnAnswerThatReceivedIt() throws {
        for readSecondPage in [false, true] {
            let f = try AskToolFixture()
            try f.write { db in
                try db.execute(sql: "UPDATE summary SET body=json_set(body,'$.gist',?) WHERE scope_key IN ('1','2')",
                               arguments: [String(repeating: "x", count: 35_000)])
            }
            var state = AskTools.State()
            var arguments: [String: Any] = ["what": "conversations", "query": "", "from": "", "to": "2026-11-04",
                                            "person_id": "", "topic_id": "", "collection_id": "", "place_id": "", "page": ""]
            let page = try f.call("list", arguments, state: &state)
            XCTAssertEqual((page["conversations"] as? [[String: Any]])?.compactMap { $0["id"] as? Int }, [2])
            let next = try XCTUnwrap(page["next_page"] as? String)
            if readSecondPage {
                arguments["page"] = next
                let second = try f.call("list", arguments, state: &state)
                XCTAssertEqual((second["conversations"] as? [[String: Any]])?.compactMap { $0["id"] as? Int }, [1])
                XCTAssertNil(second["next_page"])
            }
            let result = AskToolLoop.Outcome(state: .answered, text: "List answer", refs: state.refs, finalAttempt: nil,
                                             contextInputs: state.contextInputs)
            XCTAssertTrue(try f.service(AskFakeHTTP()).apply(result, exchange: f.exchange, engine: "cloud"))
            let file = try f.write { db in
                try f.asks.addMadeItem(db, exchangeID: f.exchange.id, exchangeUID: f.exchange.uid, kind: .document,
                                      title: "List file", spec: "{}", specVersion: 2, sources: [])
            }
            let repository = try TranscriptRepository(database: f.database, root: f.made.root, rewriteAfterCommit: false)
            let store = ProcessingStore(database: f.database)
            let builder = ConversationBuilder(store: store, coverage: { try repository.coverage(in: $0) }, settings: { .current() })
            let forget = ProcessingForget(database: f.database, repository: repository, builder: builder, store: store, settings: { .current() },
                                          stopPlayback: { _ in }, cancelTransfers: {}, root: f.made.root, temporaryDirectory: f.made.temporary)
            let ranges = try forget.ranges(start: MadeFixture.t1 - 60_000, end: MadeFixture.t1 + 1_200_000)
            XCTAssertTrue(try forget.commit(ranges: ranges).deletedConversations.contains(1))
            let answer = try XCTUnwrap(f.asks.exchanges(threadID: f.exchange.threadID).first)
            XCTAssertEqual(answer.answer, readSecondPage ? AskStore.removedAnswer : "List answer")
            XCTAssertEqual(try f.asks.madeItem(uid: file) == nil, readSecondPage)
        }
    }

    func testDeviceAskRecordsUncitedToolInputs() async throws {
        struct UncitedDevice: AskDeviceEngine {
            func respond(request: AskWireRequest, tools: [ProviderToolDefinition], call: @escaping @Sendable (ProviderToolCall) async throws -> String) async throws -> String {
                _ = try await call(.init(callID: "d", name: "read", arguments: AskTools.json(AskToolFixture.read)))
                return "Device read it without citing"
            }
        }
        let f = try AskToolFixture()
        guard case .answered = await f.service(AskFakeHTTP(), onDevice: true, device: UncitedDevice()).run(f.exchange, question: "Tell", scope: .everything) else {
            return XCTFail("Expected device answer")
        }
        try f.read { db in
            let recorded = try Int.fetchOne(db, sql: "SELECT count(*) FROM ask_exchange_input WHERE exchange_id=? AND kind='context' AND segment_id=1", arguments: [f.exchange.id])
            XCTAssertEqual(recorded, 1)
        }
    }

    struct Device: AskDeviceEngine {
        func respond(request: AskWireRequest, tools: [ProviderToolDefinition], call: @escaping @Sendable (ProviderToolCall) async throws -> String) async throws -> String {
            XCTAssertEqual(tools.count, AskTools.definitions.count)
            let output = try await call(.init(callID: "d", name: "read", arguments: AskTools.json(AskToolFixture.read)))
            XCTAssertTrue(output.contains("s1"))
            return "Read it [s1]"
        }
    }
    func testStaleUIDCannotApplyAnAnswerOrFiles() throws {
        let f = try AskToolFixture(), service = f.service(AskFakeHTTP())
        let stale = AskService.ExchangeID(threadID: f.exchange.threadID, id: f.exchange.id, uid: "other")
        let result = AskToolLoop.Outcome(state: .answered, text: "Wrong", refs: [:], finalAttempt: nil)
        try service.apply(result, exchange: stale, engine: "cloud")
        XCTAssertEqual(try f.asks.exchanges(threadID: f.exchange.threadID).first?.state, "asking")
        XCTAssertEqual(try f.asks.exchanges(threadID: f.exchange.threadID).first?.answer, "")
    }
    func testFullThreadHistoryAndRuntimeSchema() throws {
        let f = try AskToolFixture()
        var state = AskTools.State(); _ = try f.call("save_file", AskToolFixture.save, state: &state)
        try f.confirmFiles()
        let history = String(repeating: "Long history ", count: 10_000) + "Tail [a1]"
        try f.write { db in
            try f.asks.finishExchange(db, exchangeID: f.exchange.id, exchangeUID: f.exchange.uid, answer: history, sources: [], engine: "cloud")
            try db.execute(sql: "ALTER TABLE person ADD COLUMN fixture_extra TEXT")
        }
        let request = try AskPrompt(database: f.database).request(question: "Next", scope: .everything, threadID: f.exchange.threadID)
        XCTAssertTrue(request.input.contains("Tail")); XCTAssertFalse(request.input.contains("[a1]")); XCTAssertTrue(request.input.contains("File: "))
        XCTAssertTrue(request.instructions.contains("fixture_extra TEXT"))
        // Audit 2 #19: only what sql can read, and never coordinates.
        XCTAssertTrue(request.instructions.contains("place(id INTEGER, name TEXT, created_at INTEGER"))
        XCTAssertFalse(request.instructions.contains("lat REAL")); XCTAssertFalse(request.instructions.contains("place_fix("))
    }
}

extension AskToolLoopTests {
    /// Audit 2 #19: web search privacy is enforced in code. A query naming a person never leaves the
    /// iPhone, and an allowed query goes alone to the only request that has hosted web search.
    func testWebSearchChecksTheQueryAndSendsItAlone() async throws {
        let f = try AskToolFixture()
        let first = AskToolFixture.response(calls: [AskToolFixture.function("web_search", ["query": "Dan bakery hours"], id: "w1"),
                                                    AskToolFixture.function("web_search", ["query": "Cedar Point opening hours"], id: "w2")])
        let http = AskFakeHTTP([first, AskToolFixture.response(text: "Opens at 10."), AskToolFixture.response(text: "Done")])
        guard case .answered = await f.service(http).run(f.exchange, question: "When does Cedar Point open?", scope: .everything) else { return XCTFail("Ask should answer") }
        let requests = await http.all()
        XCTAssertEqual(requests.count, 3, "The refused query is never sent")
        let bodies = requests.map { String(decoding: $0.httpBody ?? Data(), as: UTF8.self) }
        XCTAssertTrue(bodies[1].contains("Cedar Point opening hours")); XCTAssertTrue(bodies[1].contains("openrouter:web_search"))
        XCTAssertFalse(bodies[1].contains("When does Cedar Point open")); XCTAssertFalse(bodies[1].contains("Dan"))
        XCTAssertFalse(bodies[1].contains("\"name\":\"read\""), "The search request has no Recap tools")
        for main in [bodies[0], bodies[2]] { XCTAssertFalse(main.contains("openrouter:web_search")); XCTAssertFalse(main.contains("openrouter:web_fetch")) }
        XCTAssertTrue(bodies[2].contains("Not searched")); XCTAssertTrue(bodies[2].contains("Opens at 10."))
        XCTAssertEqual(try f.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM ask_attempt") }, 3, "The search request is a paid attempt too")
    }
    func testCOST1RepeatedProviderToolRoundsStopAfterTwelvePaidRequests() async throws {
        let f = try AskToolFixture()
        let round = AskToolFixture.response(calls: [AskToolFixture.function("read", AskToolFixture.read)])
        let http = AskFakeHTTP(Array(repeating: round, count: 20))
        guard case .incomplete = await f.service(http).run(f.exchange, question: "Find this", scope: .everything) else { return XCTFail("Runaway tool rounds must stop") }
        let count = await http.count()
        XCTAssertEqual(count, 12)
        XCTAssertEqual(try f.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM ask_attempt WHERE ended_at IS NOT NULL") }, 12)
        // Opening/launch recovery has no route back into paid work.
        for _ in 0..<10 { try AskService.recoverAtLaunch(database: f.database) }
        let after = await http.count()
        XCTAssertEqual(after, 12)
    }
}
