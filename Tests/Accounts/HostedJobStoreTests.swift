import Foundation
@testable import Recap
import XCTest

final class HostedJobStoreTests: XCTestCase {
    func testAnInterruptedSubmissionKeepsTheIdentityAndExactBytes() async throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let scope = HostedJobScope(origin: URL(string: "https://cloud.example.com")!, accountID: "fixture")
        let target = HostedJobTarget(key: "thread-1", version: "transcript-1")
        let body = Data(#"{"kind":"recap", "requests":[{"messages":[{"role":"user","content":"Fixture"}]}]}"#.utf8)
        let store = HostedJobStore(root: root)
        let prepared = try await store.prepare(scope: scope, target: target, kind: .recap, body: body)
        guard case .started(let sent) = try await store.beginSubmission(prepared.id, scope: scope, now: 1000) else {
            return XCTFail("The first submission must start.")
        }
        XCTAssertEqual(sent.body, body)

        let reopened = HostedJobStore(root: root)
        let pending = try await reopened.pendingIDs(scope: scope)
        XCTAssertEqual(pending, [prepared.id])
        let recovered = try await reopened.prepare(scope: scope, target: target, kind: .recap, body: body)
        XCTAssertEqual(recovered.id, prepared.id)
        XCTAssertEqual(recovered.firstAttemptAt, 1000)
        let blind = try await reopened.beginSubmission(prepared.id, scope: scope, now: 100_000)
        XCTAssertEqual(blind, .backoff, "After a kill, lookup comes before another submission.")
        let unrelated = try await reopened.beginSubmission(prepared.id, scope: scope, now: 100_000, after: .otherFailure)
        XCTAssertEqual(unrelated, .backoff)
        guard case .started(let retry) = try await reopened.beginSubmission(prepared.id, scope: scope, now: 100_000, after: .unknownHostedJob) else {
            return XCTFail("A proper API absence allows the same-ID retry.")
        }
        XCTAssertEqual(retry.id, prepared.id)
        XCTAssertEqual(retry.body, body)
    }

    func testAReplayIsBoundedInTimeAndCountAndDoesNotCrossAccounts() async throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let origin = URL(string: "https://cloud.example.com")!
        let scope = HostedJobScope(origin: origin, accountID: "fixture")
        let other = HostedJobScope(origin: origin, accountID: "other-fixture")
        let store = HostedJobStore(root: root)
        let job = try await store.prepare(scope: scope, target: .init(key: "day-1", version: "revision-1"), kind: .summary, body: Data("{}".utf8))
        let t: Int64 = 1000
        guard case .started = try await store.beginSubmission(job.id, scope: scope, now: t) else {
            return XCTFail("The first submission must start.")
        }
        if case .started = try await store.beginSubmission(job.id, scope: other, now: t + 60_000, after: .unknownHostedJob) {
            XCTFail("Another account must not start or replay this job.")
        }
        let tooEarly = try await store.beginSubmission(job.id, scope: scope, now: t + 100, after: .unknownHostedJob)
        XCTAssertEqual(tooEarly, .backoff)
        for attempt in 1...3 {
            guard case .started = try await store.beginSubmission(job.id, scope: scope, now: t + Int64(attempt) * 300_000, after: .unknownHostedJob) else {
                return XCTFail("Attempt \(attempt) must start.")
            }
        }
        let capped = try await store.beginSubmission(job.id, scope: scope, now: t + 2_000_000, after: .unknownHostedJob)
        XCTAssertEqual(capped, .exhausted, "Four submissions without admission is terminal.")
        let expired = try await store.prepare(scope: scope, target: .init(key: "day-2", version: "revision-1"), kind: .summary, body: Data("{}".utf8))
        guard case .started = try await store.beginSubmission(expired.id, scope: scope, now: t) else {
            return XCTFail("The first submission must start.")
        }
        let afterDeadline = try await store.beginSubmission(expired.id, scope: scope, now: t + 7 * 86_400_000, after: .unknownHostedJob)
        XCTAssertEqual(afterDeadline, .exhausted, "Seven days without admission is terminal.")
    }

    func testReplacementIsOncePerUnreadCurrentResultForEitherKind() async throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let scope = HostedJobScope(origin: URL(string: "https://cloud.example.com")!, accountID: "fixture")
        let store = HostedJobStore(root: root)
        for kind in [HostedJobKind.recap, .summary] {
            let target = HostedJobTarget(key: kind.rawValue, version: "revision-1")
            let payload = Data(#"{"kind":"\#(kind.rawValue)","requests":[{}]}"#.utf8)
            let job = try await store.prepare(scope: scope, target: target, kind: kind, body: payload)
            let stale = try await store.replacement(for: job.id, scope: scope, current: .init(key: target.key, version: "revision-2"),
                                                   serverState: .expired, serverError: "result-expired")
            XCTAssertNil(stale)
            let unavailable = try await store.replacement(for: job.id, scope: scope, current: target,
                                                         serverState: .expired, serverError: "send-unconfirmed")
            XCTAssertNil(unavailable)
            let first = try await store.replacement(for: job.id, scope: scope, current: target,
                                                   serverState: .expired, serverError: "result-expired")
            let replacement = try XCTUnwrap(first)
            XCTAssertNotEqual(replacement.id, job.id)
            let data = try XCTUnwrap(replacement.body)
            let wire = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(wire["replaces_expired_job_id"] as? String, job.id.uuidString.lowercased())
            let again = try await HostedJobStore(root: root).replacement(for: job.id, scope: scope, current: target,
                                                                       serverState: .expired, serverError: "result-expired")
            XCTAssertEqual(again?.id, replacement.id)
            let pending = try await HostedJobStore(root: root).pendingIDs(scope: scope)
            XCTAssertEqual(pending.contains(job.id), false)
            XCTAssertEqual(pending.contains(replacement.id), true)
        }
    }

    func testOutputRunawayGetsOneFreshIDRetryWithoutReplacementMarker() async throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let origin = URL(string: "https://cloud.example.com")!
        let scope = HostedJobScope(origin: origin, accountID: "fixture")
        let target = HostedJobTarget(key: "recap-1", version: "transcript-1")
        let body = Data(#"{"kind":"recap","replaces_expired_job_id":"00000000-0000-4000-8000-000000000000","requests":[{"messages":[{"role":"user","content":"Fixture"}]}]}"#.utf8)
        let store = HostedJobStore(root: root)
        let original = try await store.prepare(scope: scope, target: target, kind: .recap, body: body)
        let retried = try await store.outputRunawayRetry(for: original.id, scope: scope, current: target)
        let retry = try XCTUnwrap(retried)
        XCTAssertNotEqual(retry.id, original.id)
        XCTAssertNil(retry.replacesExpiredID)
        XCTAssertEqual(retry.retriesOutputRunawayOf, original.id)
        let sent = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(retry.body)) as? [String: Any])
        XCTAssertNil(sent["replaces_expired_job_id"])
        XCTAssertEqual((sent["requests"] as? [[String: Any]])?.count, 1)
        let reopened = HostedJobStore(root: root)
        let sameResult = try await reopened.outputRunawayRetry(for: original.id, scope: scope, current: target)
        let same = try XCTUnwrap(sameResult)
        XCTAssertEqual(same.id, retry.id)
        let exhausted = try await reopened.outputRunawayRetry(for: retry.id, scope: scope, current: target)
        XCTAssertNil(exhausted, "The fresh-ID retry happens at most once.")
    }

    private func folder() throws -> URL {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("HostedJobStore-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false)
        return path
    }
}
