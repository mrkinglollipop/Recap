import Foundation
import Security
@testable import Recap
import XCTest

final class HostedDeletionTransportTests: XCTestCase {
    func testReceiptIsFortyThreeURLSafeCharacters() throws {
        let first = try HostedDeletionClient.newReceipt(), second = try HostedDeletionClient.newReceipt()
        XCTAssertEqual(first.count, 43)
        XCTAssertNotEqual(first, second)
        XCTAssertTrue(first.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") })
    }

    func testScopedDeletionRoutesUseAccountBearerForPutAndReceiptBearerForStatus() async throws {
        let http = HostedDeletionHTTP()
        http.replies = [.response(202, "application/json", #"{"state":"deleting","finished_at_ms":null}"#),
                        .response(200, "application/json", #"{"state":"deleted","finished_at_ms":1800000000000}"#)]
        let origin = URL(string: "https://cloud.example.com")!
        let client = HostedDeletionClient(origin: origin, http: http)
        let receipt = String(repeating: "A", count: 43)
        let deleting = try await client.submit(token: "account-token", receipt: receipt)
        XCTAssertEqual(deleting, HostedDeletionStatus(state: .deleting, finishedAtMs: nil))
        let deletedStatus = try await client.status(receipt: receipt)
        let deleted = try XCTUnwrap(deletedStatus)
        XCTAssertEqual(deleted, HostedDeletionStatus(state: .deleted, finishedAtMs: 1_800_000_000_000))
        XCTAssertEqual(http.requests.map(\.url?.absoluteString), ["https://cloud.example.com/v1/hosted/deletion", "https://cloud.example.com/v1/hosted/deletion"])
        XCTAssertEqual(http.requests.map(\.httpMethod), ["PUT", "GET"])
        XCTAssertEqual(http.requests[0].value(forHTTPHeaderField: "Authorization"), "Bearer account-token")
        XCTAssertEqual(http.requests[1].value(forHTTPHeaderField: "Authorization"), "Bearer " + receipt)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: http.requests[0].httpBody!) as? [String: String])
        XCTAssertEqual(body, ["receipt": receipt])
        XCTAssertNil(http.requests[1].httpBody)
        XCTAssertFalse(http.requests.contains { $0.url!.path.contains("v1/me/deletion") })
    }

    func testOnlyTheAPIsOwnNotFoundIsAnUnknownReceipt() async throws {
        for (type, body, expectedNil) in [
            ("application/json", #"{"error":"not-found"}"#, true),
            ("application/json", #"{"error":"other"}"#, false),
            (nil, #"{"error":"not-found"}"#, false),
            ("text/html", #"{"error":"not-found"}"#, false),
        ] {
            let http = HostedDeletionHTTP()
            http.replies = [.response(404, type, body)]
            let client = HostedDeletionClient(origin: URL(string: "https://cloud.example.com")!, http: http)
            do {
                let status = try await client.status(receipt: String(repeating: "A", count: 43))
                if expectedNil { XCTAssertNil(status) } else { XCTFail("A generic 404 cannot prove the receipt unknown.") }
            } catch HostedDeletionFailure.invalidResponse {
                XCTAssertFalse(expectedNil)
            }
        }
    }

    func testErrorBodiesMapToDistinctActions() async throws {
        let http = HostedDeletionHTTP()
        http.replies = [.response(403, "application/json", #"{"error":"proof-needed"}"#),
                        .response(409, "application/json", #"{"error":"deletion-in-progress"}"#),
                        .response(401, "application/json", #"{"error":"signed-out"}"#)]
        let client = HostedDeletionClient(origin: URL(string: "https://cloud.example.com")!, http: http)
        let refusals: [HostedDeletionFailure] = [.proofNeeded, .deletionInProgress, .signedOut]
        for expected in refusals {
            do { _ = try await client.submit(token: "token", receipt: String(repeating: "B", count: 43)); XCTFail("Expected refusal") }
            catch let failure as HostedDeletionFailure { XCTAssertEqual(failure, expected) }
        }
    }
}

@MainActor final class HostedDeletionModelTests: XCTestCase {
    func testDeletionStoresReceiptAfterProofStopsHostedRoutingAndLeavesTheOrdinaryAccountAlone() async throws {
        let f = try Fixture()
        await f.model.delete(anchor: UIWindow())
        XCTAssertEqual(f.model.phase, .deleting)
        let storedReceipt = try XCTUnwrap(try f.receipts.read())
        XCTAssertEqual(storedReceipt.secret.count, 43)
        XCTAssertFalse(try XCTUnwrap(try f.memberships.read()).active, "Hosted routing stops as soon as deletion is attempted.")
        XCTAssertEqual(f.apple.authorizations, 1)
        XCTAssertEqual(f.http.requests.map { $0.url!.path }, ["/v1/me/proof/apple/nonce", "/v1/me/proof/apple",
                                                             "/v1/hosted/deletion"])
        XCTAssertEqual(f.http.requests.last?.httpMethod, "PUT")
        XCTAssertEqual(f.http.requests.last?.value(forHTTPHeaderField: "Authorization"), "Bearer hosted-token")
        XCTAssertEqual(try f.ordinarySessionStore.read()?.token, "ordinary-token", "Ordinary account session stays.")
        XCTAssertEqual(f.http.requests.first { $0.url!.path.contains("v1/me/deletion") }, nil)

        await f.model.refresh()
        XCTAssertEqual(f.model.phase, .deleted(finishedAt: 1_800_000_000_000))
        XCTAssertNil(try f.receipts.read())
        XCTAssertNil(try f.memberships.read(), "Only the hosted membership record is removed.")
        XCTAssertEqual(try f.ordinarySessionStore.read()?.token, "ordinary-token")
        XCTAssertEqual(f.http.requests.last?.value(forHTTPHeaderField: "Authorization")?.hasPrefix("Bearer "), true)
        XCTAssertNotEqual(f.http.requests.last?.value(forHTTPHeaderField: "Authorization"), "Bearer hosted-token")
    }

    func testALostPutReplyReusesTheStoredReceiptAndNeverStartsANewOne() async throws {
        let f = try Fixture()
        f.http.replies = [.response(200, "application/json", #"{"nonce":"n1","expiresAt":1800000000000}"#),
                          .response(204, nil, ""),
                          .failure(URLError(.timedOut)),
                          .response(404, "application/json", #"{"error":"not-found"}"#),
                          .response(403, "application/json", #"{"error":"proof-needed"}"#),
                          .response(404, "application/json", #"{"error":"not-found"}"#),
                          .response(200, "application/json", #"{"nonce":"n2","expiresAt":1800000000000}"#),
                          .response(204, nil, ""),
                          .response(200, "application/json", #"{"state":"deleting","finished_at_ms":null}"#)]
        await f.model.delete(anchor: UIWindow())
        let firstReceipt = try XCTUnwrap(try f.receipts.read())
        XCTAssertTrue(f.model.hasStoredReceipt)
        if case .failed = f.model.phase {} else { XCTFail("Lost PUT reply is unresolved until checked.") }

        await f.model.refresh()
        XCTAssertEqual(f.model.phase, .needsProof, "A retry PUT that needs fresh proof does not invent a receipt.")
        XCTAssertEqual(try f.receipts.read(), firstReceipt)

        await f.model.confirmStoredDeletion(anchor: UIWindow())
        XCTAssertEqual(f.model.phase, .deleting)
        XCTAssertEqual(try f.receipts.read(), firstReceipt)
        let puts = f.http.requests.filter { $0.httpMethod == "PUT" && $0.url!.path == "/v1/hosted/deletion" }
        XCTAssertEqual(puts.count, 3)
        let bodies = puts.map { try! JSONSerialization.jsonObject(with: $0.httpBody!) as? [String: String] }
        XCTAssertEqual(bodies, Array(repeating: ["receipt": firstReceipt.secret], count: 3))
        XCTAssertEqual(try f.receipts.read(), firstReceipt, "No second receipt was generated.")
        let gets = f.http.requests.filter { $0.httpMethod == "GET" && $0.url!.path == "/v1/hosted/deletion" }
        XCTAssertEqual(gets.count, 2)
    }

    func testPollingWhileDeletingChecksStatusUntilDeleted() async throws {
        let f = try Fixture()
        f.http.replies = [.response(200, "application/json", #"{"nonce":"n1","expiresAt":1800000000000}"#),
                          .response(204, nil, ""),
                          .response(202, "application/json", #"{"state":"deleting","finished_at_ms":null}"#),
                          .failure(URLError(.notConnectedToInternet)),
                          .response(200, "application/json", #"{"state":"deleting","finished_at_ms":null}"#),
                          .response(200, "application/json", #"{"state":"deleted","finished_at_ms":1800000000000}"#)]
        await f.model.delete(anchor: UIWindow())
        XCTAssertEqual(f.model.phase, .deleting)
        await f.model.pollWhileDeleting(interval: .milliseconds(1))
        XCTAssertEqual(f.model.phase, .deleted(finishedAt: 1_800_000_000_000))
        XCTAssertNil(try f.receipts.read())
        XCTAssertEqual(f.http.requests.filter { $0.httpMethod == "GET" }.count, 3)
    }

    func testPollingWhileDeletingStopsWhenTheScreenClosesAndNeverRunsOutsideDeleting() async throws {
        let idle = try Fixture()
        await idle.model.pollWhileDeleting(interval: .milliseconds(1))
        XCTAssertTrue(idle.http.requests.isEmpty, "Closed or idle screens do not poll.")

        let f = try Fixture()
        var replies: [HostedDeletionHTTP.Reply] = [
            .response(200, "application/json", #"{"nonce":"n1","expiresAt":1800000000000}"#),
            .response(204, nil, ""),
            .response(202, "application/json", #"{"state":"deleting","finished_at_ms":null}"#)
        ]
        replies += Array(repeating: .response(200, "application/json", #"{"state":"deleting","finished_at_ms":null}"#), count: 400)
        f.http.replies = replies
        await f.model.delete(anchor: UIWindow())
        let task = Task { @MainActor in await f.model.pollWhileDeleting(interval: .milliseconds(2)) }
        for _ in 0..<400 {
            if f.http.requests.filter({ $0.httpMethod == "GET" }).count >= 2 { break }
            try? await Task.sleep(for: .milliseconds(1))
        }
        task.cancel()
        await task.value
        let stopped = f.http.requests.filter { $0.httpMethod == "GET" }.count
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(f.http.requests.filter { $0.httpMethod == "GET" }.count, stopped, "Leaving the screen cancels polling.")
        XCTAssertEqual(f.model.phase, .deleting)
        XCTAssertNotNil(try f.receipts.read())
    }

    func testAnUnknownReceiptOlderThanSevenDaysIsNotSubmittedAgain() async throws {
        let old = Int64(Date().timeIntervalSince1970 * 1000) - HostedDeletionReceipt.retryWindow - 60_000
        let f = try Fixture()
        try f.receipts.save(HostedDeletionReceipt(secret: String(repeating: "C", count: 43),
            origin: URL(string: "https://cloud.example.com")!, accountID: "fixture-account", firstSubmittedAt: old))
        f.http.replies = [.response(404, "application/json", #"{"error":"not-found"}"#)]
        await f.model.refresh()
        XCTAssertEqual(f.model.phase, .expired)
        XCTAssertEqual(f.http.requests.map(\.httpMethod), ["GET"])
        XCTAssertEqual(try f.receipts.read()?.secret, String(repeating: "C", count: 43))
    }

    func testAnUnsentConfirmationLeavesTheHostedAccountActive() async throws {
        let f = try Fixture()
        f.apple.error = AccountError.cancelled
        await f.model.delete(anchor: UIWindow())
        XCTAssertEqual(f.model.phase, .idle)
        XCTAssertTrue(try XCTUnwrap(try f.memberships.read()).active)
        XCTAssertNil(try f.receipts.read())
        XCTAssertFalse(f.http.requests.contains { $0.url!.path.contains("hosted/deletion") })
    }

    func testAppActivationChecksAStoredDeletionReceiptWithoutOpeningUsage() async throws {
        let f = try Fixture()
        try f.receipts.save(HostedDeletionReceipt(secret: String(repeating: "R", count: 43),
            origin: URL(string: "https://cloud.example.com")!, accountID: "fixture-account", firstSubmittedAt: 1_799_999_000_000))
        f.http.replies = [.response(401, "application/json", #"{"error":"signed-out"}"#)]
        let db = try RecapDatabase(path: ":memory:")
        let items = FakeArchiveSecItems()
        let account = AccountCoordinator(database: db, sessions: AccountSessionStore(items: items),
                                         profileKeys: KeychainStore(secItems: items), transport: FakeAccountTransport(),
                                         apple: FakeAccountApple(), defaults: UserDefaults(suiteName: "hosted-" + UUID().uuidString)!)
        let configuration = try XCTUnwrap(HostedCloudConfiguration(info: [
            "RecapHostedURL": "https://cloud.example.com", "RecapHostedProcessingDisclosure": "Synthetic.", "RecapSignInWithApple": true]))
        let member = try XCTUnwrap(try f.memberships.read())
        try f.memberships.save(HostedCloudMembership(origin: member.origin, session: member.session,
                                                     joinedAt: member.joinedAt, active: false))
        let cloud = HostedCloudModel(configuration: configuration, store: f.memberships, account: account, deletion: f.model)
        await cloud.applicationBecameActive()
        XCTAssertEqual(f.model.phase, .failed("Sign in to your Recap account again, then try deleting hosted data."))
        XCTAssertEqual(f.http.requests.map(\.url?.path), ["/v1/hosted/deletion"])
    }

    @MainActor private final class Fixture {
        let items: FakeArchiveSecItems
        let apple: FakeAccountApple
        let http: HostedDeletionHTTP
        let memberships: HostedCloudMembershipStore
        let receipts: HostedDeletionReceiptStore
        let ordinarySessionStore: AccountSessionStore
        let model: HostedDeletionModel
        init() throws {
            let items = FakeArchiveSecItems(), apple = FakeAccountApple(), http = HostedDeletionHTTP()
            let memberships = HostedCloudMembershipStore(items: items)
            let receipts = HostedDeletionReceiptStore(items: items)
            let ordinary = AccountSessionStore(items: items)
            try ordinary.save(AccountSession(token: "ordinary-token", accountID: "fixture-account", appleUser: "fixture-sub", created: false))
            try memberships.save(HostedCloudMembership(origin: URL(string: "https://cloud.example.com")!,
                session: AccountSession(token: "hosted-token", accountID: "fixture-account", appleUser: "fixture-sub", created: true),
                joinedAt: 1000, active: true))
            http.replies = [.response(200, "application/json", #"{"nonce":"n1","expiresAt":1800000000000}"#),
                            .response(204, nil, ""),
                            .response(202, "application/json", #"{"state":"deleting","finished_at_ms":null}"#),
                            .response(200, "application/json", #"{"state":"deleted","finished_at_ms":1800000000000}"#)]
            self.items = items; self.apple = apple; self.http = http
            self.memberships = memberships; self.receipts = receipts; self.ordinarySessionStore = ordinary
            model = HostedDeletionModel(membershipStore: memberships, receipts: receipts, apple: apple, http: http,
                                        now: { Date(timeIntervalSince1970: 1_799_999_000) },
                                        newReceipt: { String(repeating: "R", count: 43) })
        }
    }
}

final class HostedDeletionHTTP: AccountHTTPTransport {
    enum Reply {
        case response(Int, String?, String)
        case failure(Error)
    }
    var replies: [Reply] = []
    var requests: [URLRequest] = []
    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        requests.append(request)
        let reply = replies.removeFirst()
        switch reply {
        case .failure(let error): throw error
        case .response(let status, let type, let body):
            var headers: [String: String] = [:]
            if let type { headers["Content-Type"] = type }
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
            return (Data(body.utf8), response)
        }
    }
}
