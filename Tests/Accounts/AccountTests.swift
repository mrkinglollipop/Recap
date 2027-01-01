import XCTest
import GRDB
import Security
import CryptoKit
import UIKit
@testable import Recap

@MainActor final class FakeAccountApple: AppleAccountAuthorizing {
    var state: AppleAccountState = .authorized
    var error: Error?
    var checks = 0
    var authorizations = 0
    var nonces: [String] = []
    var credentialUser = "fixture-sub"
    func authorize(nonce: String, anchor: UIWindow) async throws -> AppleAccountCredential {
        authorizations += 1; nonces.append(nonce)
        if let error { throw error }
        return AppleAccountCredential(user: credentialUser, identityToken: "fixture-identity", authorizationCode: "fixture-code")
    }
    func credentialState(user: String) async throws -> AppleAccountState {
        checks += 1
        if let error { throw error }; return state
    }
}
final class FakeAccountTransport: AccountTransport {
    var created = true
    var accountID = "fixture-account"
    var error: Error?
    var expiry: Int64 = 9_999_999_999_999
    var bodies: [AppleSignInBody] = []
    var ended: [String] = []
    var beforeReply: (() async -> Void)?
    func nonce() async throws -> AppleNonce {
        if let error { throw error }; return AppleNonce(nonce: "fixture-raw-nonce", expiresAt: expiry)
    }
    func signIn(_ body: AppleSignInBody) async throws -> AppleSignInReply {
        bodies.append(body); await beforeReply?()
        if let error { throw error }
        return AppleSignInReply(token: "fixture-session", accountId: accountID, created: created)
    }
    func endSession(token: String) async throws { if let error { throw error }; ended.append(token) }
}
final class FakeAccountHTTP: AccountHTTPTransport {
    var requests: [URLRequest] = []
    var responses: [(Int, String)] = []
    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        requests.append(request)
        let (status, body) = responses.removeFirst()
        return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }
}

final class AccountTests: XCTestCase {
    @MainActor struct Fixture {
        let db: RecapDatabase
        let items = FakeArchiveSecItems()
        let remote = FakeAccountTransport()
        let apple = FakeAccountApple()
        let defaults: UserDefaults
        let model: AccountCoordinator
        init(session: AccountSession? = nil) throws {
            db = try RecapDatabase(path: ":memory:")
            defaults = UserDefaults(suiteName: "k1-" + UUID().uuidString)!
            let store = AccountSessionStore(items: items)
            if let session { try store.save(session) }
            model = AccountCoordinator(database: db, sessions: store, profileKeys: KeychainStore(secItems: items),
                transport: remote, apple: apple, defaults: defaults, hostedMembership: HostedCloudMembershipStore(items: items))
        }
    }
    private let saved = AccountSession(token: "fixture-saved", accountID: "fixture-account", appleUser: "fixture-sub", created: false)

    @MainActor func testCreatedAccountPersistsSessionThenNameBeforeAnyKeyAndResumesAfterKill() async throws {
        let f = try Fixture()
        await f.model.signIn(anchor: UIWindow())
        XCTAssertEqual(f.model.step, .profileDetails)
        XCTAssertNotNil(try AccountSessionStore(items: f.items).read())
        XCTAssertEqual(f.remote.bodies.count, 1)
        XCTAssertEqual(f.remote.bodies[0].nonce, "fixture-raw-nonce")
        XCTAssertEqual(f.remote.bodies[0].user, "fixture-sub")
        XCTAssertEqual(f.remote.bodies[0].identityToken, "fixture-identity")
        XCTAssertEqual(f.remote.bodies[0].authorizationCode, "fixture-code")
        let keys = KeychainStore(secItems: f.items)
        XCTAssertNil(try keys.readProfileID()); XCTAssertNil(try keys.readMasterKey())
        // A kill after the id add but before the row must reuse the id.
        try keys.addProfileID(String(repeating: "a", count: 32))
        try f.model.saveProfile(name: "  Mark  ", color: "Cyan")
        XCTAssertEqual(f.model.step, .keyAdoption)
        try await f.db.queue.read { db in
            let row = try XCTUnwrap(Row.fetchOne(db, sql: "SELECT * FROM profile"))
            XCTAssertEqual(row["uid"] as String, String(repeating: "a", count: 32))
            XCTAssertEqual(row["account_id"] as String, "fixture-account")
            XCTAssertEqual(row["display_name"] as String, "Mark")
            XCTAssertNil(row["setup_completed_at"] as Int64?)
        }
        XCTAssertNil(try keys.readMasterKey(), "K2a alone creates/adopts the account key")
        let reopened = AccountCoordinator(database: f.db, sessions: AccountSessionStore(items: f.items), profileKeys: keys,
            transport: f.remote, apple: f.apple, defaults: f.defaults)
        XCTAssertEqual(reopened.step, .keyAdoption)
        XCTAssertThrowsError(try reopened.saveProfile(name: "Other", color: "Blue"))
    }
    @MainActor func testExistingAccountRoutesToRestoreWithoutNewIdentity() async throws {
        let f = try Fixture(); f.remote.created = false
        await f.model.signIn(anchor: UIWindow())
        XCTAssertEqual(f.model.step, .restoreRequired)
        let profileCount = try await f.db.queue.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM profile") }; XCTAssertEqual(profileCount, 0)
        XCTAssertNil(try KeychainStore(secItems: f.items).readProfileID())
        XCTAssertThrowsError(try f.model.saveProfile(name: "Mark", color: "Cyan"))
    }
    @MainActor func testRevokedSignsOutWhileNotFoundTransferredAndErrorsKeepSession() async throws {
        for state in [AppleAccountState.notFound, .transferred, .authorized] {
            let f = try Fixture(session: saved); f.apple.state = state
            await f.model.checkCredential()
            XCTAssertEqual(f.model.session, saved)
            if state != .authorized { XCTAssertEqual(f.model.credentialWarning, "Check your Apple Account in Settings") }
        }
        let error = try Fixture(session: saved); error.apple.error = URLError(.notConnectedToInternet)
        await error.model.checkCredential(); XCTAssertEqual(error.model.session, saved)
        let revoked = try Fixture(session: saved); revoked.apple.state = .revoked
        revoked.remote.error = URLError(.notConnectedToInternet)
        await revoked.model.checkCredential()
        XCTAssertNil(revoked.model.session); XCTAssertNil(try AccountSessionStore(items: revoked.items).read())
    }
    @MainActor func testCredentialCheckHourlyAndNotificationForcesImmediateCheck() async throws {
        let f = try Fixture(session: saved)
        await f.model.checkCredential(); await f.model.checkCredential()
        XCTAssertEqual(f.apple.checks, 1)
        await f.model.checkCredential(force: true); XCTAssertEqual(f.apple.checks, 2)
    }
    @MainActor func testSignOutEndsServerSessionAndKeepsEveryOtherKeyAndLocalRows() async throws {
        let f = try Fixture(session: saved), keys = KeychainStore(secItems: f.items)
        try keys.addMasterKey(Data(repeating: 7, count: 32)); try keys.addProfileID(String(repeating: "b", count: 32))
        try keys.replaceR2KeyPair(R2KeyPair(accessKeyID: "fixture-r2-id", secretAccessKey: "fixture-r2-secret"))
        try await f.db.queue.write { try $0.execute(sql: "INSERT INTO segment(start_time) VALUES(1)") }
        // Future K2a namespaces are also outside the exact session query.
        for service in ["recap.account-key.fixture", "recap.provider"] {
            XCTAssertEqual(f.items.add([kSecClass as String:kSecClassGenericPassword, kSecAttrService as String:service,
                kSecAttrAccount as String:"key", kSecAttrSynchronizable as String:false, kSecValueData as String:Data([1])]), errSecSuccess)
        }
        await f.model.signOut()
        XCTAssertEqual(f.remote.ended, [saved.token]); XCTAssertNil(f.model.session)
        XCTAssertEqual(try keys.readMasterKey(), Data(repeating: 7, count: 32))
        XCTAssertEqual(try keys.readProfileID(), String(repeating: "b", count: 32))
        XCTAssertNotNil(try keys.readR2KeyPair())
        for service in ["recap.account-key.fixture", "recap.provider"] {
            var result: CFTypeRef?
            XCTAssertEqual(f.items.copyMatching([kSecClass as String:kSecClassGenericPassword, kSecAttrService as String:service,
                kSecAttrAccount as String:"key", kSecAttrSynchronizable as String:false, kSecReturnData as String:true], result: &result), errSecSuccess)
        }
        let segmentCount = try await f.db.queue.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM segment") }; XCTAssertEqual(segmentCount, 1)
    }
    @MainActor func testServerFailureRecordNowCreatesNoProfileIDKeyOrProfileAndSurvivesLaunch() async throws {
        let f = try Fixture()
        // 8.5 specifically fails the POST after native Apple authorization succeeds.
        f.remote.beforeReply = { f.remote.error = URLError(.cannotConnectToHost) }
        await f.model.signIn(anchor: UIWindow()); XCTAssertEqual(f.model.signInFailure, .serverUnavailable)
        XCTAssertEqual(f.apple.authorizations, 1); XCTAssertEqual(f.remote.bodies.count, 1)
        f.model.recordNow()
        XCTAssertTrue(f.model.recordingWithoutSetup)
        let profileCount = try await f.db.queue.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM profile") }; XCTAssertEqual(profileCount, 0)
        let keys = KeychainStore(secItems: f.items)
        XCTAssertNil(try keys.readProfileID()); XCTAssertNil(try keys.readMasterKey())
        XCTAssertNil(try AccountSessionStore(items: f.items).read())
        let next = AccountCoordinator(database: f.db, sessions: AccountSessionStore(items: f.items), profileKeys: keys,
            transport: f.remote, apple: f.apple, defaults: f.defaults)
        XCTAssertTrue(next.recordingWithoutSetup)
        next.resumeSetup(); XCTAssertFalse(next.recordingWithoutSetup)
    }
    @MainActor func testDifferentAccountIsRefusedAndItsNewSessionEnded() async throws {
        let f = try Fixture(); await f.model.signIn(anchor: UIWindow())
        try f.model.saveProfile(name: "Mark", color: "Blue")
        await f.model.signOut(); f.remote.accountID = "other-account"
        await f.model.signIn(anchor: UIWindow())
        XCTAssertNil(f.model.session); XCTAssertNotNil(f.model.message)
        XCTAssertEqual(f.remote.ended.count, 2)
        let accountID = try await f.db.queue.read { try String.fetchOne($0, sql: "SELECT account_id FROM profile") }; XCTAssertEqual(accountID, "fixture-account")
    }

    @MainActor func testClosedSignupsAreDistinctFromConnectionFailureAndLocalSetupStillWorks() async throws {
        let f = try Fixture()
        f.remote.beforeReply = { f.remote.error = AccountError.signupsClosed }
        await f.model.signIn(anchor: UIWindow())
        XCTAssertEqual(f.model.signInFailure, .signupsClosed)
        XCTAssertNil(try AccountSessionStore(items: f.items).read())
        f.model.recordNow()
        XCTAssertTrue(f.model.recordingWithoutSetup)
        // The Settings sign-in sheet reuses this coordinator without resuming the launch gate.
        XCTAssertNil(f.model.signInFailure)
    }
    @MainActor func testCancellationExpiredNonceAndDuplicateTapDoNotWriteSession() async throws {
        let cancelled = try Fixture(); cancelled.apple.error = AccountError.cancelled
        await cancelled.model.signIn(anchor: UIWindow()); XCTAssertNil(cancelled.model.session); XCTAssertNil(cancelled.model.message)
        let expired = try Fixture(); expired.remote.expiry = 0
        await expired.model.signIn(anchor: UIWindow()); XCTAssertNil(expired.model.session); XCTAssertEqual(expired.apple.authorizations, 0)
        let f = try Fixture()
        f.remote.beforeReply = { await f.model.signIn(anchor: UIWindow()) }
        await f.model.signIn(anchor: UIWindow()); XCTAssertEqual(f.remote.bodies.count, 1)
    }
    @MainActor func testAppleRequestUsesHashedNonceAndNoEmailOrNameScopes() {
        let request = AppleAccountAuthorization.request(nonce: "abc")
        XCTAssertEqual(request.nonce, "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        XCTAssertEqual(request.requestedScopes, [])
    }
    func testExactServerWireShapesAndFailure() async throws {
        let http = FakeAccountHTTP()
        http.responses = [(200,"{\"nonce\":\"raw\",\"expiresAt\":1234}"),
                          (200,"{\"token\":\"fixture-token\",\"accountId\":\"fixture-account\",\"created\":false}"),(204,""),(503,"{}")]
        let transport = RecapAccountTransport(baseURL: URL(string: "https://fixture.invalid")!, http: http)
        let nonce = try await transport.nonce(); XCTAssertEqual(nonce.expiresAt, 1234)
        let reply = try await transport.signIn(AppleSignInBody(identityToken: "fixture-identity", nonce: "raw", user: "sub", authorizationCode: "code", deviceLabel: "iPhone"))
        XCTAssertFalse(reply.created)
        try await transport.endSession(token: reply.token)
        XCTAssertEqual(http.requests.map { $0.url!.path }, ["/v1/auth/apple/nonce","/v1/auth/apple","/v1/me/sessions/current"])
        XCTAssertEqual(http.requests.map(\.httpMethod), ["POST","POST","DELETE"])
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: http.requests[1].httpBody!) as? [String: String])
        XCTAssertEqual(Set(body.keys), ["identityToken","nonce","user","authorizationCode","deviceLabel"])
        XCTAssertEqual(http.requests[2].value(forHTTPHeaderField: "Authorization"), "Bearer fixture-token")
        do { _ = try await transport.nonce(); XCTFail("503 must fail") } catch {}
    }
    func testSessionUsesExactDeviceOnlyKeychainNamespaceAndReplacement() throws {
        let items = FakeArchiveSecItems(), store = AccountSessionStore(items: items)
        try store.save(saved); XCTAssertEqual(try store.read(), saved)
        var query: [String:Any] = [kSecClass as String:kSecClassGenericPassword, kSecAttrService as String:"recap.session", kSecAttrAccount as String:"session", kSecAttrSynchronizable as String:false, kSecReturnAttributes as String:true]
        var result: CFTypeRef?
        XCTAssertEqual(items.copyMatching(query, result: &result), errSecSuccess)
        let attrs = try XCTUnwrap(result as? [String:Any])
        XCTAssertEqual(attrs[kSecAttrAccessible as String] as? String, kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
        try store.save(AccountSession(token: "replacement", accountID: saved.accountID, appleUser: saved.appleUser, created: true))
        XCTAssertEqual(try store.read()?.token, "replacement")
        query.removeAll(); try store.remove(); XCTAssertNil(try store.read())
    }

    func testAppleSignupRefusalDecodesOnlyOnTheSignInResponse() async throws {
        let http = FakeAccountHTTP()
        let closed = #"{"error":"apple-signups-closed"}"#
        http.responses = [(401, closed), (401, #"{"error":"apple-refused"}"#), (503, closed), (401, closed)]
        let transport = RecapAccountTransport(baseURL: URL(string: "https://fixture.invalid")!, http: http)
        let body = AppleSignInBody(identityToken: "fixture", nonce: "raw", user: "sub", authorizationCode: "", deviceLabel: "iPhone")
        do { _ = try await transport.signIn(body); XCTFail("Closed sign-ups must refuse the request") }
        catch AccountError.signupsClosed {}
        for _ in 0..<2 {
            do { _ = try await transport.signIn(body); XCTFail("An unrelated failure must still refuse the request") }
            catch AccountError.response {}
        }
        do { _ = try await transport.nonce(); XCTFail("A nonce failure is not a sign-up refusal") }
        catch AccountError.response {}
    }
}
