import Foundation
@testable import Recap
import XCTest

final class HostedJobCollectionTests: XCTestCase {
    func testOnlyTheHostedAPIAbsenceAllowsAReplay() async throws {
        let configuration = try XCTUnwrap(HostedCloudConfiguration(info: [
            "RecapHostedURL": "https://cloud.example.com", "RecapHostedProcessingDisclosure": "Fixture",
            "RecapSignInWithApple": true
        ]))
        let session = AccountSession(token: "fixture-session", accountID: "fixture", appleUser: "", created: true)
        let job = HostedStoredJob(id: UUID(), scope: .init(origin: configuration.origin, accountID: session.accountID),
                                  target: .init(key: "day", version: "1"), kind: .summary,
                                  replacesExpiredID: nil, body: Data("{}".utf8))
        for (status, type, body, expected): (Int, String, String, HostedJobClient.Failure) in [
            (404, "text/html", #"{"error":"hosted-job-not-found"}"#, .refused(status: 404, code: nil)),
            (404, "application/json", #"{"error":"not-found"}"#, .refused(status: 404, code: "not-found")),
            (503, "application/json", #"{"error":"hosted-job-not-found"}"#, .refused(status: 503, code: "hosted-job-not-found")),
            (404, "application/json; charset=utf-8", #"{"error":"hosted-job-not-found"}"#, .unknownHostedJob)
        ] {
            let transport = HostedLookupHTTP(status: status, type: type, body: body)
            let client = HostedJobClient(configuration: configuration, http: transport) { candidate in
                XCTAssertEqual(candidate.id, job.id)
                return HostedCloudMembership(origin: configuration.origin, session: session, joinedAt: 0, active: true)
            }
            do {
                _ = try await client.lookup(job)
                XCTFail("An unsuccessful lookup cannot return a job.")
            } catch let error as HostedJobClient.Failure {
                XCTAssertEqual(error, expected)
            }
            let request = try XCTUnwrap(transport.request)
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture-session")
        }
        let refused = HostedLookupHTTP(status: 200, type: "application/json", body: "{}")
        let privateJobClient = HostedJobClient(configuration: configuration, http: refused) { _ in nil }
        do {
            _ = try await privateJobClient.lookup(job)
            XCTFail("A job without local permission cannot use the network.")
        } catch let error as HostedJobClient.Failure {
            XCTAssertEqual(error, .noAccess)
        }
        XCTAssertNil(refused.request)
    }

    func testLostAdmissionAndAcknowledgementRecoverWithoutASecondApply() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("HostedJobCollection-\(UUID())")
        defer { try? FileManager.default.removeItem(at: file) }
        let scope = HostedJobScope(origin: URL(string: "https://cloud.example.com")!, accountID: "fixture")
        let store = HostedJobStore(root: file)
        let job = try await store.prepare(scope: scope, target: .init(key: "recap-1", version: "transcript-1"),
                                          kind: .recap, body: Data("body".utf8))
        let remote = HostedCollectionRemote()
        let initial = HostedJobCollector(store: store, remote: remote)
        do {
            _ = try await initial.advance(id: job.id, scope: scope, now: 1000, need: { _ in .needed },
                                          applyIfCurrentOnce: { _, _ in XCTFail("Not ready yet"); return .discarded })
            XCTFail("The fake lost the admission reply.")
        } catch {
            assertLostConnection(error)
        }

        let reopened = HostedJobStore(root: file)
        let collector = HostedJobCollector(store: reopened, remote: remote)
        do {
            _ = try await collector.advance(id: job.id, scope: scope, now: 20_000, need: { _ in .needed },
                                             applyIfCurrentOnce: { id, parts in
                XCTAssertEqual(id.id, job.id)
                XCTAssertEqual(parts, ["Fixture result"])
                return .applied
            })
            XCTFail("The fake lost the acknowledgement reply.")
        } catch {
            assertLostConnection(error)
        }

        let last = HostedJobCollector(store: HostedJobStore(root: file), remote: remote)
        let result = try await last.advance(id: job.id, scope: scope, now: 40_000, need: { _ in .alreadyApplied },
                                            applyIfCurrentOnce: { _, _ in XCTFail("A saved result must not be applied again"); return .discarded })
        XCTAssertEqual(result, .closed)
        XCTAssertEqual(remote.submissions, [job.id])
        XCTAssertEqual(remote.lookups, [job.id])
        XCTAssertEqual(remote.acknowledgements, [.applied, .applied])
    }

    func testExhaustedSubmissionFailsTheJobAndClosesIt() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("HostedJobCollection-\(UUID())")
        defer { try? FileManager.default.removeItem(at: file) }
        let scope = HostedJobScope(origin: URL(string: "https://cloud.example.com")!, accountID: "fixture")
        let store = HostedJobStore(root: file)
        let job = try await store.prepare(scope: scope, target: .init(key: "recap-exhausted", version: "transcript-1"),
                                          kind: .recap, body: Data("body".utf8))
        guard case .started = try await store.beginSubmission(job.id, scope: scope, now: 1_000) else {
            return XCTFail("The first submission must start.")
        }
        for (index, time) in [16_000, 50_000, 120_000].enumerated() {
            guard case .started = try await store.beginSubmission(job.id, scope: scope, now: Int64(time), after: .unknownHostedJob) else {
                return XCTFail("Attempt \(index + 2) must start.")
            }
        }
        let remote = ExhaustedHostedRemote()
        let result = try await HostedJobCollector(store: store, remote: remote).advance(
            id: job.id, scope: scope, now: 500_000, need: { _ in .needed },
            applyIfCurrentOnce: { _, _ in XCTFail("An exhausted job has no result to apply."); return .discarded })
        XCTAssertEqual(result, .failed("submission-exhausted"))
        let pending = try await store.pendingIDs(scope: scope)
        XCTAssertFalse(pending.contains(job.id))
        XCTAssertTrue(remote.submissions.isEmpty)
    }

    private func assertLostConnection(_ error: any Error) {
        let failure = error as NSError
        XCTAssertEqual(failure.domain, NSURLErrorDomain)
        XCTAssertEqual(failure.code, URLError.Code.networkConnectionLost.rawValue)
    }
}

private final class HostedLookupHTTP: AccountHTTPTransport {
    let status: Int
    let type: String
    let body: String
    var request: URLRequest?

    init(status: Int, type: String, body: String) {
        self.status = status
        self.type = type
        self.body = body
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        self.request = request
        let url = try XCTUnwrap(request.url)
        let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                                   headerFields: ["Content-Type": type]))
        return (Data(body.utf8), response)
    }
}

private final class ExhaustedHostedRemote: HostedJobRemote {
    var submissions: [UUID] = []

    func submit(_ job: HostedStoredJob) async throws -> HostedJobReceipt {
        submissions.append(job.id)
        throw HostedJobClient.Failure.invalidResponse
    }

    func lookup(_ job: HostedStoredJob) async throws -> HostedJobReceipt {
        throw HostedJobClient.Failure.unknownHostedJob
    }

    func result(_ job: HostedStoredJob, part: Int) async throws -> String {
        XCTFail("An exhausted job has no result.")
        return ""
    }

    func acknowledge(_ job: HostedStoredJob, outcome: HostedJobOutcome) async throws {
        XCTFail("An exhausted job is not acknowledged.")
    }

    func cancel(_ job: HostedStoredJob) async throws {
        XCTFail("An exhausted job is closed, not cancelled.")
    }
}

private final class HostedCollectionRemote: HostedJobRemote {
    var submissions: [UUID] = []
    var lookups: [UUID] = []
    var acknowledgements: [HostedJobOutcome] = []

    func submit(_ job: HostedStoredJob) async throws -> HostedJobReceipt {
        submissions.append(job.id)
        throw URLError(.networkConnectionLost)
    }

    func lookup(_ job: HostedStoredJob) async throws -> HostedJobReceipt {
        lookups.append(job.id)
        let body = """
        {"job":{"job_id":"\(job.id.uuidString.lowercased())","kind":"recap","state":"ready","part_count":1,
                "error":null,"expires_at_ms":1800000000000}}
        """
        return try HostedJobReceipt.decode(Data(body.utf8), for: job)
    }

    func result(_ job: HostedStoredJob, part: Int) async throws -> String {
        XCTAssertEqual(part, 1)
        return "Fixture result"
    }

    func acknowledge(_ job: HostedStoredJob, outcome: HostedJobOutcome) async throws {
        acknowledgements.append(outcome)
        if acknowledgements.count == 1 { throw URLError(.networkConnectionLost) }
    }

    func cancel(_ job: HostedStoredJob) async throws { XCTFail("This job is still needed.") }
}
