import XCTest
import GRDB
import CryptoKit
@testable import Recap

final class TopicSummaryTests: XCTestCase {
    final class Clock { var value: Int64 = 1_800_000_000_000 }
    final class Fake: TopicSummaryClient {
        var requests: [StructuredRequest] = []
        var fail = false
        var during: (() throws -> Void)?
        func summarize(_ request: StructuredRequest) async throws -> StructuredResult {
            requests.append(request); try during?()
            if fail { throw ProviderError.transport }
            return StructuredResult(json: .object(["summary": .string("Cedar, about $4,800.\nDan starts Nov 17.")]),
                usage: ProviderUsage(inputTokens: 40, outputTokens: 20), cost: ProviderCost(microUSD: 123, source: .provider), responseID: "gen-topic", outcome: .completed)
        }
    }
    private func read<T>(_ database: RecapDatabase, _ body: (Database) throws -> T) throws -> T { try database.queue.read(body) }
    private func write<T>(_ database: RecapDatabase, _ body: (Database) throws -> T) throws -> T { try database.queue.write(body) }
    private func world() throws -> (QueueFixture, PeopleTopicsStore, Int64, Int64, AccountSettings) {
        let f = try QueueFixture()
        let c = try f.conversation([("Cedar for the deck", t0, t0 + 10_000)])
        try f.extract(c, extraction(title: "Deck boards", gist: "Cedar costs $4,800", items: []))
        let store = PeopleTopicsStore(database: f.database, now: { f.now })
        let topic = try store.createTopic(title: "Deck")
        let defaults = try AccountSettings(database: f.database)
        defaults.set(ClaudeAPI.models[1], forKey: "processing.model.anthropic") // R175: topic summaries use the Claude recaps model
        return (f, store, topic, c, defaults)
    }
    func testSuccessUsesOnlyExistingSummariesAndSavedModelAndRecordsSpend() async throws {
        let (f, store, topic, _, defaults) = try world(), fake = Fake()
        let clock = Clock()
        let service = TopicSummaryService(database: f.database, defaults: defaults, client: fake, now: { clock.value })
        let refreshed = try await service.regenerate(topic: topic)
        XCTAssertTrue(refreshed)
        XCTAssertEqual(try store.topic(topic)?.summary, "Cedar, about $4,800. Dan starts Nov 17.")
        XCTAssertEqual(fake.requests.first?.model, ClaudeAPI.models[1]); XCTAssertEqual(fake.requests.first?.provider, .anthropic)
        XCTAssertTrue(fake.requests[0].input.contains("Cedar costs $4,800"))
        XCTAssertFalse(fake.requests[0].input.contains("transcript"))
        try read(f.database) { db in
            XCTAssertEqual(try SpendLedger.total(db, now: clock.value, timeZone: .current), 123)
            let month = try SpendLedger.month(db, now: clock.value, timeZone: .current, batchUsable: false)
            XCTAssertEqual(month.totalMicroUSD, 123)
            XCTAssertEqual(month.unknownCost, 0)
        }
    }
    func testFailureKeepsOldSummaryAndRecordsUnknownAttempt() async throws {
        let (f, store, topic, _, defaults) = try world(), fake = Fake()
        let service = TopicSummaryService(database: f.database, defaults: defaults, client: fake, now: { f.now })
        try await service.regenerate(topic: topic)
        let old = try store.topic(topic)?.summary
        fake.fail = true
        try write(f.database) { try $0.execute(sql: "UPDATE thread SET title='Changed input' WHERE id=?", arguments: [topic]) }
        do { try await service.regenerate(topic: topic); XCTFail("must fail") } catch { }
        XCTAssertEqual(try store.topic(topic)?.summary, old)
        XCTAssertEqual(try f.count("SELECT count(*) FROM topic_summary_attempt WHERE cost_microusd IS NULL AND ended_at IS NOT NULL"), 1)
    }
    func testOffPreventsManualAndAutomaticRequestsAndKeepsOldText() async throws {
        let (f, store, topic, _, defaults) = try world(), fake = Fake()
        try write(f.database) { try $0.execute(sql: "UPDATE thread SET topic_summary='Keep me' WHERE id=?", arguments: [topic]) }
        defaults.set(true, forKey: "processing.onDeviceOnly")
        let service = TopicSummaryService(database: f.database, defaults: defaults, client: fake, now: { f.now })
        do { try await service.regenerate(topic: topic); XCTFail("must be disabled") }
        catch { XCTAssertTrue(error is TopicSummaryService.Failure) }
        await service.refreshPending()
        XCTAssertTrue(fake.requests.isEmpty)
        XCTAssertEqual(try store.topic(topic)?.summary, "Keep me")
        XCTAssertEqual(try f.count("SELECT count(*) FROM topic_summary_attempt"), 0)
    }
    func testSwitchOffDuringReplyKeepsOldTextButAccountsForPaidReply() async throws {
        let (f, store, topic, _, defaults) = try world(), fake = Fake()
        try write(f.database) { try $0.execute(sql: "UPDATE thread SET topic_summary='Old' WHERE id=?", arguments: [topic]) }
        fake.during = { defaults.set(true, forKey: "processing.onDeviceOnly") }
        let service = TopicSummaryService(database: f.database, defaults: defaults, client: fake, now: { f.now })
        do { try await service.regenerate(topic: topic); XCTFail("must not apply") } catch { }
        XCTAssertEqual(try store.topic(topic)?.summary, "Old")
        XCTAssertEqual(try f.count("SELECT cost_microusd FROM topic_summary_attempt"), 123)
    }
    func testMovesAndUndoRefreshAutomaticallyAtMostOncePerTenMinutes() async throws {
        let (f, store, topic, c, defaults) = try world(), fake = Fake(), clock = Clock()
        let service = TopicSummaryService(database: f.database, defaults: defaults, client: fake, now: { clock.value })
        await service.refreshPending(); XCTAssertEqual(fake.requests.count, 1)
        let undo = try store.remove(conversation: c, fromTopic: topic)
        await service.refreshPending(); XCTAssertEqual(fake.requests.count, 1)
        clock.value += TopicSummaryService.throttle - 1
        await service.refreshPending(); XCTAssertEqual(fake.requests.count, 1)
        clock.value += 1
        await service.refreshPending(); XCTAssertEqual(fake.requests.count, 2)
        XCTAssertFalse(fake.requests[1].input.contains("Cedar costs"))
        try store.undo(undo)
        clock.value += TopicSummaryService.throttle
        await service.refreshPending(); XCTAssertEqual(fake.requests.count, 3)
        XCTAssertTrue(fake.requests[2].input.contains("Cedar costs"))
    }
    func testFailureIsThrottledAndMoveDuringRequestStaysDirty() async throws {
        let (f, store, topic, c, defaults) = try world(), fake = Fake(), clock = Clock()
        let service = TopicSummaryService(database: f.database, defaults: defaults, client: fake, now: { clock.value })
        fake.fail = true
        await service.refreshPending(); await service.refreshPending()
        XCTAssertEqual(fake.requests.count, 1)
        clock.value += TopicSummaryService.throttle
        fake.fail = false; fake.during = { try store.remove(conversation: c, fromTopic: topic) }
        await service.refreshPending()
        XCTAssertEqual(try f.count("SELECT summary_dirty FROM thread WHERE id=?", [topic]), 1)
        fake.during = nil; clock.value += TopicSummaryService.throttle
        await service.refreshPending()
        XCTAssertEqual(try f.count("SELECT summary_dirty FROM thread WHERE id=?", [topic]), 0)
        let kinds = try read(f.database) { try SpendLedger.byKind($0, now: clock.value, timeZone: .current) }
        XCTAssertEqual(kinds.first { $0.id == "Summaries" }?.retryCalls, 1, "The automatic retry of the unchanged failed topic input is labeled once")
    }
    func testAllowanceBlocksRequest() async throws {
        let (f, _, topic, _, defaults) = try world(), fake = Fake(), clock = Clock()
        SpendThreshold(defaults: defaults).set(100)
        try write(f.database) { try $0.execute(sql: "INSERT INTO topic_summary_attempt(started_at,model,revision,cost_microusd,cost_source) VALUES(?,'fake',0,101,'provider')", arguments: [clock.value]) }
        let service = TopicSummaryService(database: f.database, defaults: defaults, client: fake, now: { clock.value })
        do { try await service.regenerate(topic: topic); XCTFail("must stop at allowance") } catch { }
        XCTAssertTrue(fake.requests.isEmpty)
    }
    func testMigrationAppendsAndPreservesTopicOnReopen() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".sqlite")
        defer { try? FileManager.default.removeItem(at: url) }
        let old = try RecapDatabase(path: url.path, stopAfter: "passkey-prompt-k5")
        try old.queue.write { try $0.execute(sql: "INSERT INTO thread(id,title,owner_named) VALUES(81,'Deck',1)") }
        try old.queue.close()
        let current = try RecapDatabase(path: url.path), store = PeopleTopicsStore(database: current)
        XCTAssertEqual(try store.topic(81)?.summary, "")
        try current.queue.write { db in
            try MigrationTestOrder.assertTail(String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations ORDER BY rowid"), from: "spk1-voice-clusters")
            try db.execute(sql: "UPDATE thread SET topic_summary='Stored sentence' WHERE id=81")
        }
        try current.queue.close()
        let reopened = try RecapDatabase(path: url.path)
        XCTAssertEqual(try PeopleTopicsStore(database: reopened).topic(81)?.summary, "Stored sentence")
    }
}

extension TopicSummaryTests {
    func testIdenticalInputSkipsPaidRegenerationEvenAfterMembershipDirtinessAndRelaunch() async throws {
        let (f, _, topic, _, defaults) = try world(), fake = Fake(), clock = Clock()
        let service = TopicSummaryService(database: f.database, defaults: defaults, client: fake, now: { clock.value })
        let initial = try await service.regenerate(topic: topic)
        XCTAssertTrue(initial)
        try write(f.database) { try $0.execute(sql: "UPDATE thread SET summary_dirty=1,summary_revision=summary_revision+1 WHERE id=?", arguments: [topic]) }
        clock.value += TopicSummaryService.throttle
        let relaunched = TopicSummaryService(database: f.database, defaults: defaults, client: fake, now: { clock.value })
        await relaunched.refreshPending()
        let refreshed = try await relaunched.regenerate(topic: topic)
        XCTAssertFalse(refreshed); XCTAssertEqual(fake.requests.count, 1)
        XCTAssertEqual(fake.requests[0].effectiveOutputCap, 256)
        let wire = try OpenRouterProviderAdapter().body(for: fake.requests[0])
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: wire) as? [String: Any])
        XCTAssertEqual(body["max_tokens"] as? Int, 512)
        XCTAssertEqual(try f.rows("SELECT response_id FROM topic_summary_attempt").first?["response_id"] as String?, "gen-topic")
        XCTAssertEqual(try f.count("SELECT summary_dirty FROM thread WHERE id=?", [topic]), 0)
    }
    func testFailedTopicStopsAtQueueAttemptLimitAcrossServiceRecreationAndNewInputResetsIt() async throws {
        let (f, _, topic, _, defaults) = try world(), fake = Fake(), clock = Clock()
        fake.fail = true
        for _ in 0..<(ProcessingQueue.maxAttempts + 2) {
            let service = TopicSummaryService(database: f.database, defaults: defaults, client: fake, now: { clock.value })
            await service.refreshPending(); clock.value += TopicSummaryService.throttle
        }
        XCTAssertEqual(fake.requests.count, ProcessingQueue.maxAttempts)
        try write(f.database) { try $0.execute(sql: "UPDATE thread SET title='New topic input' WHERE id=?", arguments: [topic]) }
        let service = TopicSummaryService(database: f.database, defaults: defaults, client: fake, now: { clock.value })
        await service.refreshPending()
        XCTAssertEqual(fake.requests.count, ProcessingQueue.maxAttempts + 1)
        // A manual retry has the queue's owner-retry semantics.
        do { try await service.regenerate(topic: topic); XCTFail("fake must fail") } catch { }
        XCTAssertEqual(fake.requests.count, ProcessingQueue.maxAttempts + 2)
    }
}

extension TopicSummaryTests {
    func testTopicHTTPReceiptRecordsResponseIDCostAndShortWireCap() async throws {
        let (f, _, topic, _, defaults) = try world()
        let token = UUID().uuidString, configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ProviderStub.self]
        configuration.httpAdditionalHeaders = ["X-Recap-Test": token]
        let reply = ClaudeProviderTests.response(content: [["type": "text", "text": #"{"summary":"Cedar for the deck."}"#]], model: ClaudeAPI.models[1])
        ProviderStub.install(token: token, data: reply, status: 200, headers: [:])
        defer { ProviderStub.remove(token: token) }
        let client = CloudTopicSummaryClient(keys: FakeKeys(), http: URLSessionAskHTTP(configuration: configuration), defaults: defaults)
        let service = TopicSummaryService(database: f.database, defaults: defaults, client: client)
        _ = try await service.regenerate(topic: topic)
        let row = try XCTUnwrap(f.rows("SELECT response_id,cost_microusd FROM topic_summary_attempt").first)
        XCTAssertEqual(row["response_id"] as String?, "msg_fixture")
        // Sonnet: 100 uncached + 20 output + 200 cache reads + 50 cache writes at the Claude price table.
        XCTAssertEqual(row["cost_microusd"] as Int64?, ClaudeAPI.cost(model: ClaudeAPI.models[1], usage: .init(inputTokens: 350, cachedTokens: 200, outputTokens: 20, cacheWriteTokens: 50)).microUSD)
        XCTAssertEqual(ProviderStub.requests(token: token).count, 1)
    }
}

extension TopicSummaryTests {
    func testRFR1IdenticalExtractionLinksStayCleanAndBuyNoTopicCall() async throws {
        let (f, store, topic, c, defaults) = try world(), fake = Fake(), clock = Clock()
        let service = TopicSummaryService(database: f.database, defaults: defaults, client: fake, now: { clock.value })
        await service.refreshPending()
        let revision = try f.count("SELECT summary_revision FROM thread WHERE id=?", [topic])
        try f.reextract(c, model: "grok-4.7-b")
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(extraction(title: "Deck boards", gist: "Cedar costs $4,800", items: []).utf8)) as? [String: Any])
        json["threads"] = [["ref": "t\(topic)", "title": "Deck"]]
        try f.extract(c, String(decoding: JSONSerialization.data(withJSONObject: json), as: UTF8.self))
        XCTAssertEqual(try f.count("SELECT summary_revision FROM thread WHERE id=?", [topic]), revision)
        XCTAssertEqual(try f.count("SELECT summary_dirty FROM thread WHERE id=?", [topic]), 0)
        clock.value += TopicSummaryService.throttle
        await service.refreshPending()
        XCTAssertEqual(fake.requests.count, 1)
        XCTAssertNotNil(try store.topic(topic))
    }

    func testRFR1MemberGistEditRefreshesWithoutMembershipChange() async throws {
        let (f, _, _, c, defaults) = try world(), fake = Fake(), clock = Clock()
        let service = TopicSummaryService(database: f.database, defaults: defaults, client: fake, now: { clock.value })
        await service.refreshPending()
        try f.write { try $0.execute(sql: "UPDATE summary SET body=json_set(body,'$.gist','Real changed gist') WHERE scope='conversation' AND scope_key=?", arguments: [String(c)]) }
        clock.value += TopicSummaryService.throttle
        await service.refreshPending(); await service.refreshPending()
        XCTAssertEqual(fake.requests.count, 2)
        XCTAssertTrue(fake.requests.last?.input.contains("Real changed gist") == true)
    }

    func testRFR1ForcedTopicLoopStopsWhileOtherTopicsContinue() async throws {
        let (f, store, topic, _, defaults) = try world(), fake = Fake(), clock = Clock()
        let service = TopicSummaryService(database: f.database, defaults: defaults, client: fake, now: { clock.value })
        for _ in 0..<RefreshInputs.hourlyLimit {
            _ = try await service.regenerate(topic: topic)
            try f.write { try $0.execute(sql: "UPDATE thread SET summary_fingerprint=NULL,summary_attempts=0 WHERE id=?", arguments: [topic]) }
        }
        let again = try await service.regenerate(topic: topic)
        XCTAssertFalse(again)
        XCTAssertEqual(fake.requests.count, RefreshInputs.hourlyLimit)
        XCTAssertEqual(try read(f.database) { try RefreshInputs.causes($0).count }, 1)
        let other = try store.createTopic(title: "A different topic")
        let refreshed = try await service.regenerate(topic: other)
        XCTAssertTrue(refreshed)
    }
}

// RFR1 audit: a summary written before RFR1 stored the older fingerprint form.
extension TopicSummaryTests {
    func testRFR1AuditSummaryFromBeforeRFR1BuysNoCallAfterUpgrade() async throws {
        let (f, _, topic, _, defaults) = try world(), fake = Fake(), clock = Clock()
        let service = TopicSummaryService(database: f.database, defaults: defaults, client: fake, now: { clock.value })
        await service.refreshPending()
        XCTAssertEqual(fake.requests.count, 1)
        let current = try read(f.database) { try String.fetchOne($0, sql: "SELECT summary_fingerprint FROM thread WHERE id=?", arguments: [topic]) }
        try write(f.database) { db in
            // Exactly what the pre-RFR1 build stored for this same content.
            let title = try XCTUnwrap(try String.fetchOne(db, sql: "SELECT title FROM thread WHERE id=?", arguments: [topic]))
            let members = try Row.fetchAll(db, sql: """
                SELECT json_extract(s.body,'$.title') AS title,json_extract(s.body,'$.gist') AS gist
                FROM conversation_thread ct JOIN conversation c ON c.id=ct.conversation_id
                JOIN summary s ON s.scope='conversation' AND s.scope_key=CAST(c.id AS TEXT)
                WHERE ct.thread_id=? AND c.state!='merged' AND c.ambient=0 ORDER BY c.start_time,c.id
                """, arguments: [topic]).map { ["title": ($0["title"] as String?) ?? "", "summary": ($0["gist"] as String?) ?? ""] }
            XCTAssertFalse(members.isEmpty)
            let data = try JSONSerialization.data(withJSONObject: ["topic": title, "conversations": members], options: [.sortedKeys])
            let legacy = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            XCTAssertNotEqual(legacy, current)
            try db.execute(sql: "UPDATE thread SET summary_fingerprint=?,summary_dirty=0 WHERE id=?", arguments: [legacy, topic])
        }
        clock.value += TopicSummaryService.throttle
        await service.refreshPending()
        XCTAssertEqual(fake.requests.count, 1, "unchanged content buys no topic call after the upgrade")
        XCTAssertEqual(try read(f.database) { try String.fetchOne($0, sql: "SELECT summary_fingerprint FROM thread WHERE id=?", arguments: [topic]) }, current)
    }
}

extension TopicSummaryTests {
    func testCancellationAfterSendCountsAndRepeatedExpiryStopsAtAutomaticLimit() async throws {
        let (f, _, topic, _, defaults) = try world(), fake = Fake(), clock = Clock()
        fake.during = { withUnsafeCurrentTask { $0?.cancel() }; throw CancellationError() }
        let service = TopicSummaryService(database: f.database, defaults: defaults, client: fake, now: { clock.value })
        for _ in 0..<(ProcessingQueue.maxAttempts + 2) {
            await Task { await service.refreshPending() }.value
            clock.value += TopicSummaryService.throttle
        }
        XCTAssertEqual(fake.requests.count, ProcessingQueue.maxAttempts)
        XCTAssertEqual(try f.count("SELECT summary_attempts FROM thread WHERE id=?", [topic]), ProcessingQueue.maxAttempts)
        XCTAssertEqual(try f.count("SELECT count(*) FROM topic_summary_attempt WHERE ended_at IS NOT NULL AND cost_microusd IS NULL"), ProcessingQueue.maxAttempts)
    }

    func testCancellationBeforeSendDoesNotCountAutomaticAttempt() async throws {
        let (f, _, topic, _, defaults) = try world(), fake = Fake(), clock = Clock()
        let service = TopicSummaryService(database: f.database, defaults: defaults, client: fake, now: { clock.value }, beforeSend: {
            withUnsafeCurrentTask { $0?.cancel() }
        })
        await Task { await service.refreshPending() }.value
        XCTAssertTrue(fake.requests.isEmpty)
        XCTAssertEqual(try f.count("SELECT summary_attempts FROM thread WHERE id=?", [topic]), 0)
        // Nothing was sent: no counted call, and no cost left unreported in Spending.
        XCTAssertEqual(try f.count("SELECT count(*) FROM topic_summary_attempt"), 0)
    }

    /// BLZ7. Catches: a reply that came back (paid) being thrown away because the task was
    /// cancelled while it was parsed.
    func testAReplyThatArrivedIsSavedEvenWhenTheTaskIsCancelledMeanwhile() async throws {
        let (f, store, topic, _, defaults) = try world(), fake = Fake()
        fake.during = { withUnsafeCurrentTask { $0?.cancel() } }
        let service = TopicSummaryService(database: f.database, defaults: defaults, client: fake, now: { f.now })
        let saved = try await Task { try await service.regenerate(topic: topic) }.value
        XCTAssertTrue(saved)
        XCTAssertEqual(try store.topic(topic)?.summary, "Cedar, about $4,800. Dan starts Nov 17.")
        XCTAssertEqual(try f.count("SELECT cost_microusd FROM topic_summary_attempt"), 123)
    }
}
