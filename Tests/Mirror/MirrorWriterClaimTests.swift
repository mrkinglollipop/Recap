import XCTest
import UIKit
@testable import Recap

final class MirrorWriterClaimTests: XCTestCase {
    @MainActor private func account(_ f: MirrorUploaderTests.Fixture, apple: FakeAccountApple) throws -> AccountCoordinator {
        let items = FakeArchiveSecItems()
        let sessions = AccountSessionStore(items: items)
        try sessions.save(f.session)
        return AccountCoordinator(database: f.local.database, sessions: sessions,
            profileKeys: KeychainStore(secItems: items), transport: FakeAccountTransport(), apple: apple,
            defaults: f.defaults, recoveryServer: RecapRecoveryServer(baseURL: URL(string: "https://fixture.invalid")!, http: f.http))
    }
    @MainActor private func settle(_ f: MirrorUploaderTests.Fixture, count: Int) async throws {
        for _ in 0..<500 {
            if f.http.wire.requests.recaps.count >= count && !f.uploader.busy { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Mirror worker did not settle")
    }
    @MainActor func testNonWriterWithNoRecapsOffersClaimWithoutEnablingOrClaiming() async throws {
        let f = try MirrorUploaderTests.Fixture(); defer { f.uploader.stop() }
        f.http.wire.responses = [(200, "{\"accountId\":\"fixture-account\",\"writer\":false}")]
        await f.uploader.bind(f.session)
        await f.uploader.requestEnable()
        XCTAssertTrue(f.uploader.writerClaimRequired)
        XCTAssertFalse(f.uploader.enabled)
        XCTAssertEqual(f.http.wire.requests.map { $0.url!.path }, ["/v1/me"])
        XCTAssertEqual(f.http.wire.requests[0].value(forHTTPHeaderField: "Authorization"), "Bearer fixture-session")
    }
    @MainActor func testConfirmedClaimGetsFreshAppleProofThenClaimsBeforeUploading() async throws {
        let f = try MirrorUploaderTests.Fixture(); defer { f.uploader.stop() }; _ = try f.seed()
        let apple = FakeAccountApple(), model = try account(f, apple: apple)
        // Proof, claim, then every upload (#374: the account sets and health, then the recap) answers 204.
        f.http.wire.responses = [(200, "{\"accountId\":\"fixture-account\",\"writer\":false}"),
            (200, "{\"nonce\":\"claim-nonce\",\"expiresAt\":9999999999999}")] + Array(repeating: (204, ""), count: 20)
        await f.uploader.bind(f.session); await f.uploader.requestEnable()
        XCTAssertFalse(f.uploader.enabled)
        await f.uploader.claimWriter { await model.claimMirrorWriter(anchor: UIWindow()) }
        try await settle(f, count: 5)
        XCTAssertEqual(f.http.wire.requests.recaps.map { $0.url!.path }.prefix(4),
            ["/v1/me", "/v1/me/proof/apple/nonce", "/v1/me/proof/apple", "/v1/me/writer"])
        XCTAssertEqual(f.http.wire.requests.recaps.map(\.httpMethod), ["GET", "POST", "POST", "POST", "PUT"])
        // Nothing is uploaded until the claim: the account sets and health follow it, ahead of the recap.
        XCTAssertEqual(f.http.wire.requests.map { $0.url!.path }.prefix(6),
            ["/v1/me", "/v1/me/proof/apple/nonce", "/v1/me/proof/apple", "/v1/me/writer", "/v1/mirror/account", "/v1/mirror/health"])
        XCTAssertEqual(f.http.wire.requests.map(\.httpMethod), ["GET", "POST", "POST", "POST", "PUT", "PUT", "PUT"])
        XCTAssertEqual(apple.nonces, ["claim-nonce"])
        let proof = try XCTUnwrap(JSONSerialization.jsonObject(with: f.http.wire.requests[2].httpBody!) as? [String: String])
        XCTAssertEqual(proof, ["identityToken": "fixture-identity", "nonce": "claim-nonce", "user": "fixture-sub"])
        XCTAssertTrue(f.http.wire.requests.allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == "Bearer fixture-session" })
        XCTAssertTrue(f.uploader.enabled); XCTAssertFalse(f.uploader.writerClaimRequired)
        XCTAssertEqual(f.uploader.completed, 1)
    }
    @MainActor func testProofAndClaimFailuresKeepSwitchOffAndOfferRetry() async throws {
        for failsAtClaim in [false, true] {
            let f = try MirrorUploaderTests.Fixture(); defer { f.uploader.stop() }; _ = try f.seed()
            let apple = FakeAccountApple(), model = try account(f, apple: apple)
            f.http.wire.responses = [(200, "{\"accountId\":\"fixture-account\",\"writer\":false}"),
                (200, "{\"nonce\":\"claim-nonce\",\"expiresAt\":9999999999999}"),
                failsAtClaim ? (204, "") : (403, "{\"error\":\"apple-refused\"}")]
            if failsAtClaim { f.http.wire.responses.append((503, "{}")) }
            await f.uploader.bind(f.session); await f.uploader.requestEnable()
            await f.uploader.claimWriter { await model.claimMirrorWriter(anchor: UIWindow()) }
            XCTAssertFalse(f.uploader.enabled); XCTAssertTrue(f.uploader.writerClaimRequired)
            XCTAssertNotNil(f.uploader.message)
            XCTAssertEqual(f.http.wire.requests.count, failsAtClaim ? 4 : 3)
            XCTAssertFalse(f.http.wire.requests.contains { $0.httpMethod == "PUT" })
        }
    }
    @MainActor func testWriterEnablesDirectlyAndOfflineCheckDoesNotOfferClaim() async throws {
        let f = try MirrorUploaderTests.Fixture(); defer { f.uploader.stop() }; _ = try f.seed()
        f.http.wire.responses = [(200, "{\"accountId\":\"fixture-account\",\"writer\":true}")] + Array(repeating: (204, ""), count: 20)
        await f.uploader.bind(f.session); await f.uploader.requestEnable()
        try await settle(f, count: 2)
        XCTAssertTrue(f.uploader.enabled); XCTAssertFalse(f.uploader.writerClaimRequired)
        XCTAssertEqual(f.http.wire.requests.recaps.map(\.httpMethod), ["GET", "PUT"])
        // #374: the account sets and health go first, on their own routes.
        XCTAssertEqual(f.http.wire.requests.map { $0.url!.path }.prefix(3), ["/v1/me", "/v1/mirror/account", "/v1/mirror/health"])
        XCTAssertEqual(f.http.wire.requests.map(\.httpMethod), ["GET", "PUT", "PUT", "PUT"])
        let offline = try MirrorUploaderTests.Fixture(); defer { offline.uploader.stop() }
        offline.http.error = URLError(.notConnectedToInternet)
        await offline.uploader.bind(offline.session); await offline.uploader.requestEnable()
        XCTAssertFalse(offline.uploader.enabled); XCTAssertFalse(offline.uploader.writerClaimRequired)
        XCTAssertNotNil(offline.uploader.message)
    }
    @MainActor func testSessionChangeDuringCheckOrClaimCannotEnableNewSession() async throws {
        let f = try MirrorUploaderTests.Fixture(); defer { f.uploader.stop() }
        f.http.wire.responses = [(200, "{\"accountId\":\"fixture-account\",\"writer\":true}")]
        await f.uploader.bind(f.session)
        f.http.before = { _ in await f.uploader.bind(nil) }
        await f.uploader.requestEnable()
        XCTAssertFalse(f.uploader.enabled); XCTAssertFalse(f.uploader.writerClaimRequired)
        f.http.before = nil
        f.http.wire.responses = [(200, "{\"accountId\":\"fixture-account\",\"writer\":false}")]
        await f.uploader.bind(f.session); await f.uploader.requestEnable()
        await f.uploader.claimWriter { await f.uploader.bind(nil); return true }
        XCTAssertFalse(f.uploader.enabled); XCTAssertFalse(f.uploader.changingWriter)
    }
}
