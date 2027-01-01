import XCTest
import GRDB
@testable import Recap

final class HostedSummaryErasureTests: ForgetTestCase {
    func testPrivateRuleAndImportDeleteBothEvictWriterRequests() async throws {
        let fixture = try ForgetFixture()
        let scope = HostedJobScope(origin: try XCTUnwrap(URL(string: "https://cloud.example.com")), accountID: "fixture-account")
        let root = fixture.root.appendingPathComponent("hosted-summary-jobs", isDirectory: true)
        let jobs = HostedJobStore(root: root)
        let target = HostedJobTarget(key: "pending", version: "1")
        let body = Data("Queued synthetic material".utf8)
        let beforePrivate = try await jobs.prepare(scope: scope, target: target, kind: .summary, body: body)
        let rule = RecordingRule(trigger: .init(thing: .carPlay, moment: .while), actions: [.keepPrivate(.noCloudAI)])
        let intervals = RuleProcessingIntervals(database: fixture.database)
        var previous: [String: Bool] = [:]
        intervals.write([RuleProcessingIntervals.plan(
            engine: .init(rules: [rule], signals: [.carPlay: true]), at: UInt64(t0), previous: &previous)])
        XCTAssertTrue(try fixture.database.queue.read { try RuleProcessingIntervals.policy($0, start: t0, end: t0).isKeptPrivate })
        let afterPrivate = try await jobs.read(beforePrivate.id, scope: scope)
        XCTAssertNil(afterPrivate)

        try fixture.database.queue.write { db in
            try db.execute(sql: """
                INSERT INTO outside_import(id,uid,kind,door,recorded_at,time_source,duration_ms,state,created_at)
                VALUES(1,'fixture-import','audio','picker',?,'owner',5000,'ready',0)
                """, arguments: [t0])
        }
        let beforeDelete = try await jobs.prepare(scope: scope, target: target, kind: .summary, body: body)
        try OutsideAudioPlacement(repository: fixture.repository).delete(id: 1)
        let afterDelete = try await jobs.read(beforeDelete.id, scope: scope)
        XCTAssertNil(afterDelete)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
    }

    func testForgetErasesRequestsAndKeptResultsAndDoesNotKeepLateReply() async throws {
        let fixture = try ForgetFixture()
        _ = try fixture.conversation([("Synthetic material to forget.", t0, t0 + 10_000)])
        let root = fixture.root.appendingPathComponent("hosted-summary-jobs", isDirectory: true)
        let jobs = HostedJobStore(root: root)
        let configuration = try XCTUnwrap(HostedCloudConfiguration(info: [
            "RecapHostedURL": "https://cloud.example.com",
            "RecapHostedProcessingDisclosure": "Synthetic disclosure for this test.",
            "RecapSignInWithApple": true
        ]))
        let membership = HostedCloudMembership(origin: configuration.origin,
            session: AccountSession(token: "fixture-token", accountID: "fixture-account", appleUser: "fixture-user", created: true),
            joinedAt: t0 - 100_000, active: true)
        let members = HostedCloudMembershipStore(items: FakeArchiveSecItems())
        try members.save(membership)
        let scope = HostedJobScope(origin: membership.origin, accountID: membership.session.accountID)
        let pending = try await jobs.prepare(scope: scope, target: .init(key: "pending", version: "1"),
                                             kind: .summary, body: Data("Queued synthetic material".utf8))
        let kept = try await jobs.prepare(scope: scope, target: .init(key: "kept", version: "1"),
                                          kind: .summary, body: Data("Synthetic source material".utf8))
        try await jobs.recordSummaryResult(.object(["summary": .string("Kept synthetic material")]), id: kept.id, scope: scope)
        try await jobs.close(kept.id, scope: scope)
        let pendingBefore = try await jobs.read(pending.id, scope: scope)
        let keptBefore = try await jobs.read(kept.id, scope: scope)
        XCTAssertNotNil(pendingBefore?.body)
        XCTAssertNotNil(keptBefore?.summaryResult)

        let relay = FakeHostedServer()
        relay.dayResult = #"{"summary":"A late synthetic result."}"#
        let transport = BeforeSummaryResponse(relay: relay) { path in
            guard path.hasSuffix("/result/1") else { return }
            let result = try await fixture.forget(t0, t0 + 10_000)
            XCTAssertTrue(result.cleanedUp)
        }
        let writer = HostedSummaryExecutor(configuration: configuration, membershipStore: members, jobStore: jobs,
                                           http: transport, now: { t0 + 60_000 }, pollInterval: .milliseconds(1))
        var request = StructuredRequest(model: "fixture-model", system: "Fixture system", input: "Synthetic material to forget.",
                                        schemaName: "topic_summary", schema: .object(["type": .string("object")]))
        // Even if a source-checker's snapshot happens to miss the mutation, the outbox itself
        // must not save or return a result after the owner erased its job while the GET was away.
        request.hostedSourceCheck = { _ in }
        do {
            _ = try await writer.summarize(request, membership: membership)
            XCTFail("An erased job must not give a late result back to its writer")
        } catch is HostedSummaryError {}
        let pendingAfter = try await jobs.read(pending.id, scope: scope)
        let keptAfter = try await jobs.read(kept.id, scope: scope)
        XCTAssertNil(pendingAfter)
        XCTAssertNil(keptAfter)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
        XCTAssertEqual(relay.putIDs.count, 1)
        XCTAssertTrue(relay.ackOutcomes.isEmpty)
    }
}

private struct BeforeSummaryResponse: AccountHTTPTransport {
    let relay: FakeHostedServer
    let change: (String) async throws -> Void

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let response = try await relay.data(for: request)
        try await change(request.url?.path ?? "")
        return response
    }
}
