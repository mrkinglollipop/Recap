import XCTest
import GRDB
@testable import Recap

@MainActor final class AskSemanticSearchTests: XCTestCase {
    private static let question = "What did we decide about the outdoor renovation?"
    private static let noKeyword = "patio restoration"
    private static let session = AccountSession(token: "mirror-test-session", accountID: "mirror-test-account", appleUser: "", created: false)
    private static let access = AskSemanticSearch.Access(session: session, consentGeneration: 1)

    func testOrdinaryAskReceivesMeaningOnlyHitAndSavesItsLocalAudioCitation() async throws {
        let fixture = try fixture()
        let reply = try mirrorReply(fixture, status: "partial")
        let mirror = MirrorHTTP(reply)
        let tool = AskToolFixture.function("search", searchArguments(), id: "search")
        let second = AskToolFixture.function("search", searchArguments(query: "garden remodel"), id: "second")
        let provider = AskFakeHTTP([AskToolFixture.response(calls: [tool, second]), AskToolFixture.response(text: "We made plans for the deck. [s1]")])
        var service = fixture.service(provider)
        service.semanticSearch = client(mirror)

        guard case .answered = await service.run(fixture.exchange, question: Self.question, scope: .everything) else { return XCTFail() }

        let sent = await mirror.requests
        let request = try XCTUnwrap(sent.first)
        XCTAssertEqual(sent.count, 1)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url?.path, "/v1/mirror/search/semantic")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer " + Self.session.token)
        let body = try AskToolFixture.object(XCTUnwrap(request.httpBody))
        XCTAssertEqual(body["query"] as? String, Self.question, "only the owner's words go to the mirror")
        XCTAssertEqual(Set(body.keys), Set(["query", "limit"]))
        let writes = await provider.all()
        let withEvidence = try XCTUnwrap(writes.last?.httpBody.flatMap { String(data: $0, encoding: .utf8) })
        XCTAssertTrue(withEvidence.contains("deck banana plans"))
        XCTAssertTrue(withEvidence.contains("partial"))
        XCTAssertFalse(withEvidence.contains("Imposter"), "speaker comes from the phone")

        let exchange = try XCTUnwrap(fixture.asks.exchanges(threadID: fixture.exchange.threadID).first)
        let source = try XCTUnwrap(exchange.sources.first)
        XCTAssertEqual(exchange.sources.count, 1)
        XCTAssertEqual(source.conversationID, 1)
        XCTAssertEqual(source.segmentID, 1)
        XCTAssertEqual(source.startTime, MadeFixture.t1)
        XCTAssertEqual(source.endTime, MadeFixture.t1 + 5_000)
        XCTAssertEqual(source.quote, "Dan: deck banana plans")
    }

    func testOpeningLineWithClampedOffsetKeepsLocalAudioAndChecksPrivacyOutsideRecap() async throws {
        let fixture = try fixture()
        let start = MadeFixture.t1 + 2_000
        let end = MadeFixture.t1 + 1_200_000
        try fixture.write { db in
            try db.execute(sql: "UPDATE conversation SET start_time=? WHERE id=1", arguments: [start])
            try db.execute(sql: """
                INSERT INTO conversation_adjustment(kind,origin,start_time,end_time,at_time,right_conversation_id,created_at)
                VALUES('split','manual',?,?,?,1,0)
                """, arguments: [MadeFixture.t1 - 60_000, end, start])
        }
        let document = try mirrorDocument(fixture)
        let line = try XCTUnwrap((document["lines"] as? [[String: Any]])?.first)
        XCTAssertEqual(line["start_ms"] as? Int64, 0)
        let reply = try mirrorReply(fixture)
        let mirror = MirrorHTTP(reply)
        let tool = AskToolFixture.function("search", searchArguments())
        let provider = AskFakeHTTP([AskToolFixture.response(calls: [tool]), AskToolFixture.response(text: "The deck. [s1]")])
        var service = fixture.service(provider)
        service.semanticSearch = client(mirror)

        guard case .answered = await service.run(fixture.exchange, question: Self.question, scope: .everything) else { return XCTFail() }
        let exchange = try XCTUnwrap(fixture.asks.exchanges(threadID: fixture.exchange.threadID).first)
        let source = try XCTUnwrap(AskCitationText(exchange.answer, sources: exchange.sources).sources.first)
        XCTAssertEqual(source.conversationID, 1)
        XCTAssertEqual(source.startTime, MadeFixture.t1)
        XCTAssertEqual(source.endTime, MadeFixture.t1 + 5_000)

        try fixture.write { db in
            try db.execute(sql: """
                INSERT INTO rule_processing_interval(rule_id,start_time,end_time,private_level,priority)
                VALUES('private-prefix',?,?,'noCloudAI',0)
                """, arguments: [MadeFixture.t1, MadeFixture.t1 + 1_000])
        }
        let staleHits = try await search(fixture, semantic: client(MirrorHTTP(reply)))
        XCTAssertTrue(staleHits.isEmpty)
        let privateDocument = try mirrorDocument(fixture)
        XCTAssertEqual(privateDocument[MirrorDocument.semanticOptInKey] as? Bool, false)
    }

    func testLocalSearchWorksWhenSemanticServiceCannotHelp() async throws {
        let fixture = try fixture()
        let reply = try mirrorReply(fixture)
        let unavailable = Data(#"{"status":"unavailable","passages":[]}"#.utf8)
        let empty = Data(#"{"status":"ok","passages":[]}"#.utf8)
        for mirror in [MirrorHTTP(reply, status: 404), MirrorHTTP(reply, status: 401), MirrorHTTP(unavailable),
                       MirrorHTTP(empty), MirrorHTTP(Data()), MirrorHTTP(reply, status: nil)] {
            let hits = try await search(fixture, semantic: client(mirror), query: "banana")
            XCTAssertTrue(hits.contains { $0["snippet"] as? String == "Dan: deck banana plans" })
        }
        let noConsent = MirrorHTTP(reply)
        let hits = try await search(fixture, semantic: client(noConsent, access: { nil }), query: "banana")
        XCTAssertTrue(hits.contains { $0["snippet"] as? String == "Dan: deck banana plans" })
        let requests = await noConsent.requests
        XCTAssertTrue(requests.isEmpty)
    }

    func testLocalSearchPreservesOtherHitsAndDoesNotDuplicateSemanticCitations() async throws {
        let fixture = try fixture()
        try fixture.write { db in
            try db.execute(sql: """
                INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine)
                VALUES(2,1793783100,1793783105,'A banana before we start','fixture')
                """)
        }
        let mirror = MirrorHTTP(try mirrorReply(fixture))
        let hits = try await search(fixture, semantic: client(mirror), query: "banana")
        XCTAssertEqual(hits.filter { $0["conversation_id"] as? Int64 == 1 }.count, 1)
        XCTAssertEqual(hits.first?["speaker"] as? String, "Dan")
        XCTAssertTrue(hits.contains { $0["snippet"] as? String == "A banana before we start" })
    }

    func testScopesAndLocalCalendarBoundRequestAndEvidence() async throws {
        let fixture = try fixture()
        let reply = try mirrorReply(fixture)
        for (scope, field, value) in [
            (AskStore.Scope.conversation(start: MadeFixture.t1 - 60_000, end: MadeFixture.t1 + 1_200_000), "conversation_id", "1"),
            (.person(id: 2), "person", "2"),
            (.topic(id: 2), "topic", "2")
        ] {
            let transport = MirrorHTTP(reply)
            let found = try await search(fixture, semantic: client(transport), scope: scope, from: "2026-11-03", to: "2026-11-03")
            XCTAssertEqual(found.first?["snippet"] as? String, "deck banana plans")
            let requests = await transport.requests
            let request = try XCTUnwrap(requests.first)
            let body = try AskToolFixture.object(XCTUnwrap(request.httpBody))
            XCTAssertEqual(body[field] as? String, value)
            XCTAssertEqual(body["from"] as? String, "2026-11-03T00:00:00Z")
            XCTAssertEqual(body["to"] as? String, "2026-11-04T00:00:00Z")
        }

        let wrongDay = try await search(fixture, semantic: client(MirrorHTTP(reply)), from: "2026-11-04", to: "2026-11-04")
        XCTAssertTrue(wrongDay.isEmpty)
        let wrongPerson = try await search(fixture, semantic: client(MirrorHTTP(reply)), scope: .person(id: 42))
        XCTAssertTrue(wrongPerson.isEmpty)
        let wrongConversation = try await search(fixture, semantic: client(MirrorHTTP(reply)),
                                                scope: .conversation(start: MadeFixture.t2 - 60_000, end: MadeFixture.t2 + 600_000))
        XCTAssertTrue(wrongConversation.isEmpty)
    }

    func testPrivateScopesAndMismatchedProfileSuppressMirrorRequest() async throws {
        let fixture = try fixture()
        let reply = try mirrorReply(fixture)
        let transport = MirrorHTTP(reply)
        for level in ["noCloudAI", "noCloudAIOrClaude"] {
            try fixture.write { db in
                try db.execute(sql: "DELETE FROM rule_processing_interval")
                try db.execute(sql: """
                    INSERT INTO rule_processing_interval(rule_id,start_time,end_time,private_level,priority) VALUES('private',?,?,?,0)
                    """, arguments: [MadeFixture.t1, MadeFixture.t1 + 1_000, level])
            }
            for scope in [AskStore.Scope.conversation(start: MadeFixture.t1 - 60_000, end: MadeFixture.t1 + 1_200_000),
                          .person(id: 2), .topic(id: 2)] {
                let hidden = try await search(fixture, semantic: client(transport), scope: scope)
                XCTAssertTrue(hidden.isEmpty)
            }
        }
        try fixture.write { db in
            try db.execute(sql: "DELETE FROM rule_processing_interval; UPDATE profile SET account_id='previous-account' WHERE id=1")
        }
        let otherAccount = try await search(fixture, semantic: client(transport))
        XCTAssertTrue(otherAccount.isEmpty)
        let requests = await transport.requests
        XCTAssertTrue(requests.isEmpty)
    }

    func testHiddenEditedForgottenAndPrivateSourcesCannotSupplyStaleEvidence() async throws {
        let changes = [
            "UPDATE conversation SET ambient=1,hidden_reason='media' WHERE id=1",
            "UPDATE transcript_chunk SET text='Dan: corrected plan' WHERE segment_id=1",
            "INSERT INTO forgotten_range(segment_id,start_time,end_time,local_audio) VALUES(1,1793718901000,1793718902000,'none')",
            "INSERT INTO rule_processing_interval(rule_id,start_time,end_time,private_level,priority) VALUES('private',1793718900000,1793718901000,'noCloudAI',0)",
            "UPDATE segment SET audio_path=NULL,local_state='lost' WHERE id=1",
            "UPDATE profile SET account_id='other-local-account' WHERE id=1"
        ]
        for sql in changes {
            let fixture = try fixture()
            let mirror = MirrorHTTP(try mirrorReply(fixture)) {
                try fixture.write { try $0.execute(sql: sql) }
            }
            let hits = try await search(fixture, semantic: client(mirror))
            XCTAssertTrue(hits.isEmpty, sql)
        }
    }

    func testChangingConsentDuringRequestDiscardsReply() async throws {
        let fixture = try fixture()
        let access = AccessStore(Self.access)
        let mirror = MirrorHTTP(try mirrorReply(fixture)) {
            await access.set(nil)
        }
        let hits = try await search(fixture, semantic: client(mirror, access: { access.value }))
        XCTAssertTrue(hits.isEmpty)
        let requests = await mirror.requests
        XCTAssertEqual(requests.count, 1)
    }

    func testDeviceAndOfflinePathsDoNotSendMirrorQuery() async throws {
        let mirror = MirrorHTTP(Data())
        let tool = AskToolFixture.function("search", searchArguments(query: "banana"))
        let provider = AskFakeHTTP([AskToolFixture.response(calls: [tool]), AskToolFixture.response(text: "The deck. [s1]")])
        let fixture = try fixture()
        let service = AskService(database: fixture.database, asks: fixture.asks, http: provider, keys: AskToolFixture.Keys(),
                                 provider: .openrouter, isOffline: { true }, semanticSearch: client(mirror))
        guard case .answered = await service.run(fixture.exchange, question: Self.question, scope: .everything) else { return XCTFail() }
        XCTAssertEqual(try fixture.asks.exchanges(threadID: fixture.exchange.threadID).first?.sources.count, 1)

        let local = try self.fixture()
        var device = local.service(AskFakeHTTP(), onDevice: true, device: SearchDevice())
        device.semanticSearch = client(mirror)
        guard case .answered = await device.run(local.exchange, question: Self.question, scope: .everything) else { return XCTFail() }
        XCTAssertEqual(try local.asks.exchanges(threadID: local.exchange.threadID).first?.sources.count, 1)
        let requests = await mirror.requests
        XCTAssertTrue(requests.isEmpty)
    }

    func testHistoricalPrivateRuleRevokesSemanticOptInAndKeepsOrdinaryMirrorText() throws {
        let fixture = try fixture()
        let shift: Int64 = 100 * 86_400_000
        try fixture.write { db in
            try db.execute(sql: "UPDATE conversation SET start_time=start_time-?,end_time=end_time-? WHERE id=1", arguments: [shift, shift])
            try db.execute(sql: "UPDATE segment SET start_time=start_time-? WHERE id=1", arguments: [shift / 1000])
            try db.execute(sql: "UPDATE transcript_chunk SET start_time=start_time-?,end_time=end_time-? WHERE segment_id=1", arguments: [shift / 1000, shift / 1000])
        }
        let allowed = try mirrorDocument(fixture)
        XCTAssertEqual(allowed[MirrorDocument.semanticOptInKey] as? Bool, true)
        try fixture.write { db in
            try db.execute(sql: """
                INSERT INTO rule_processing_interval(rule_id,start_time,end_time,private_level,priority) VALUES('old-private',?,?,?,0)
                """, arguments: [MadeFixture.t1 - shift, MadeFixture.t1 - shift + 1000, "noCloudAI"])
        }
        let privateDocument = try mirrorDocument(fixture)
        XCTAssertEqual(privateDocument[MirrorDocument.semanticOptInKey] as? Bool, false)
        XCTAssertEqual((privateDocument["lines"] as? [Any])?.count, 1)
        try fixture.write { db in
            try db.execute(sql: "DELETE FROM rule_processing_interval; UPDATE conversation SET ambient=1,hidden_reason='media' WHERE id=1")
        }
        let hidden = try mirrorDocument(fixture)
        XCTAssertEqual(hidden[MirrorDocument.semanticOptInKey] as? Bool, false)
    }

    private func fixture() throws -> AskToolFixture {
        let fixture = try AskToolFixture()
        try fixture.write { db in
            try db.execute(sql: """
                INSERT INTO profile(id,uid,account_id,display_name,color,created_at) VALUES(1,'profile',?,'Owner','Cyan',0);
                UPDATE segment SET audio_path='rec/segment.opuslog' WHERE id=1;
                """, arguments: [Self.session.accountID])
        }
        return fixture
    }

    private func mirrorDocument(_ fixture: AskToolFixture) throws -> [String: Any] {
        let data = try fixture.read { db in
            try MirrorDocument.readAll(db, store: ProcessingStore(database: fixture.database)).documents["1"]
        }
        return try AskToolFixture.object(XCTUnwrap(data))
    }

    private func mirrorReply(_ fixture: AskToolFixture, status: String = "ok") throws -> Data {
        let document = try mirrorDocument(fixture)
        let line = try XCTUnwrap((document["lines"] as? [[String: Any]])?.first)
        let passage: [String: Any] = ["conversation_id": "1", "started_at": try XCTUnwrap(document["started_at"]),
            "start_idx": 0, "end_idx": 0, "start_ms": try XCTUnwrap(line["start_ms"]), "end_ms": try XCTUnwrap(line["end_ms"]),
            "text": try XCTUnwrap(line["text"]), "speaker": "Imposter"]
        return try JSONSerialization.data(withJSONObject: ["status": status, "passages": [passage]])
    }

    private func searchArguments(query: String = AskSemanticSearchTests.noKeyword, from: String = "", to: String = "") -> [String: Any] {
        ["query": query, "kinds": ["transcript"], "from": from, "to": to, "page": ""]
    }

    private func search(_ fixture: AskToolFixture, semantic: AskSemanticSearch, scope: AskStore.Scope = .everything,
                        query: String = AskSemanticSearchTests.noKeyword, from: String = "", to: String = "") async throws -> [[String: Any]] {
        var tools = fixture.tools
        tools.semanticSearch = .init(client: semantic, question: Self.question, scope: scope, permitsNetwork: { true })
        var state = AskTools.State()
        let call = ProviderToolCall(callID: "search", name: "search", arguments: try AskTools.json(searchArguments(query: query, from: from, to: to)))
        let result = try await tools.runAsync(call: call, exchangeID: fixture.exchange.id, exchangeUID: fixture.exchange.uid, state: &state)
        return try XCTUnwrap(AskToolFixture.object(Data(result.utf8))["hits"] as? [[String: Any]])
    }

    private func client(_ mirror: MirrorHTTP, access: @escaping @MainActor @Sendable () -> AskSemanticSearch.Access? = { AskSemanticSearchTests.access }) -> AskSemanticSearch {
        AskSemanticSearch(baseURL: URL(string: "https://mirror.example")!, http: mirror, access: access)
    }

    @MainActor private final class AccessStore {
        var value: AskSemanticSearch.Access?
        init(_ value: AskSemanticSearch.Access) { self.value = value }
        func set(_ value: AskSemanticSearch.Access?) { self.value = value }
    }

    private actor MirrorHTTP: AccountHTTPTransport {
        let data: Data
        let status: Int?
        let duringRequest: @Sendable () async throws -> Void
        private(set) var requests: [URLRequest] = []
        init(_ data: Data, status: Int? = 200, duringRequest: @escaping @Sendable () async throws -> Void = {}) {
            self.data = data
            self.status = status
            self.duringRequest = duringRequest
        }
        func data(for request: URLRequest) async throws -> (Data, URLResponse) {
            requests.append(request)
            try await duringRequest()
            guard let status else { throw URLError(.timedOut) }
            return (data, HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
    }

    private struct SearchDevice: AskDeviceEngine {
        func respond(request: AskWireRequest, tools: [ProviderToolDefinition], call: @escaping @Sendable (ProviderToolCall) async throws -> String) async throws -> String {
            let arguments = try AskTools.json(["query": "banana", "kinds": ["transcript"], "from": "", "to": "", "page": ""])
            _ = try await call(.init(callID: "search", name: "search", arguments: arguments))
            return "The deck. [s1]"
        }
    }
}
