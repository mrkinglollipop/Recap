import XCTest
import UIKit
import GRDB
import AuthenticationServices
@testable import Recap

@MainActor final class FakePasskeyAuthorization: PasskeyAuthorizing {
    var registrations = 0
    var assertions = 0
    var failure: Error?
    var beforeReturn: (() -> Void)?
    static let credential = PasskeyCredential(id: "Y3JlZA", rawId: "Y3JlZA", type: "public-key", response: .init(clientDataJSON: "Y2xpZW50", attestationObject: "YXR0ZXN0"))
    func register(options: PasskeyRegistrationOptions, anchor: UIWindow) async throws -> PasskeyCredential {
        registrations += 1; beforeReturn?(); if let failure { throw failure }; return Self.credential
    }
    func assert(options: PasskeyAssertionOptions, anchor: UIWindow) async throws -> PasskeyCredential {
        assertions += 1; beforeReturn?(); if let failure { throw failure }; return Self.credential
    }
}
/// Stateful fake of SV4. Proof and last-method refusals mirror test_passkeys.py.
final class FakePasskeyServer: AccountTransport, PasskeyTransport, AccountDevicesTransport {
    static let id = "11111111-1111-4111-8111-111111111111"
    var keys: [AccountPasskey] = []
    var fresh = true
    var appleLinked = true
    var signInFailure: Error?
    var appleSignInFailure: AccountError?
    var failure: Error?
    var reply = AppleSignInReply(token: "passkey-session", accountId: "fixture-account", created: false)
    var calls: [String] = []
    var beforeList: (() async -> Void)?
    var beforeSignIn: (() async -> Void)?
    var beforeSignInOptions: (() async -> Void)?
    var onProof: (() -> Void)?
    var ended: [String] = []
    static var registration: PasskeyRegistrationOptions {
        try! JSONDecoder().decode(PasskeyRegistrationOptions.self, from: Data(#"{"challenge":"Y2hhbGxlbmdl","rp":{"id":"\#(PasskeyAuthorization.relyingParty)","name":"Recap"},"user":{"id":"aGFuZGxl","name":"Recap","displayName":"Recap"},"excludeCredentials":[]}"#.utf8))
    }
    static var assertion: PasskeyAssertionOptions {
        try! JSONDecoder().decode(PasskeyAssertionOptions.self, from: Data(#"{"challenge":"Y2hhbGxlbmdl","rpId":"\#(PasskeyAuthorization.relyingParty)","allowCredentials":[]}"#.utf8))
    }
    func nonce() async throws -> AppleNonce {
        guard appleSignInFailure != nil else { throw AccountError.unavailable }
        return AppleNonce(nonce: "nonce", expiresAt: 9_999_999_999_999)
    }
    func signIn(_ body: AppleSignInBody) async throws -> AppleSignInReply { throw appleSignInFailure ?? .unavailable }
    func endSession(token: String) async throws { ended.append(token) }
    func passkeySignInOptions() async throws -> PasskeyAssertionOptions {
        calls.append("sign-in/options"); await beforeSignInOptions?()
        if let failure { throw failure }; return Self.assertion
    }
    func signInWithPasskey(_ credential: PasskeyCredential, deviceLabel: String) async throws -> AppleSignInReply {
        calls.append("sign-in"); await beforeSignIn?(); if let signInFailure { throw signInFailure }; return reply
    }
    func passkeys(token: String) async throws -> [AccountPasskey] { calls.append("list"); await beforeList?(); if let failure { throw failure }; return keys }
    func passkeyRegistrationOptions(token: String) async throws -> PasskeyRegistrationOptions {
        calls.append("add/options"); if let failure { throw failure }; if !fresh { throw AccountCallError.proofNeeded }; return Self.registration
    }
    func addPasskey(_ credential: PasskeyCredential, name: String, token: String) async throws -> AccountPasskey {
        calls.append("add"); if !fresh { throw AccountCallError.proofNeeded }
        let key = AccountPasskey(id: Self.id, name: name, addedAt: 1000, lastUsedAt: nil); keys.append(key); return key
    }
    func renamePasskey(id: String, name: String, token: String) async throws -> AccountPasskey {
        calls.append("rename"); let old = keys.first { $0.id == id }!
        let key = AccountPasskey(id: id, name: name, addedAt: old.addedAt, lastUsedAt: old.lastUsedAt); keys = [key]; return key
    }
    func removePasskey(id: String, token: String) async throws {
        calls.append("remove"); if let failure { throw failure }
        if keys.count == 1 && !appleLinked { throw PasskeyError.lastMethod }; keys.removeAll { $0.id == id }
    }
    func passkeyProofOptions(token: String) async throws -> PasskeyAssertionOptions { calls.append("proof/options"); return Self.assertion }
    func proveWithPasskey(_ credential: PasskeyCredential, token: String) async throws { calls.append("proof"); if let failure { throw failure }; fresh = true; onProof?() }
    func proofNonce(token: String) async throws -> AppleNonce { calls.append("apple/options"); return AppleNonce(nonce: "nonce", expiresAt: 9_999_999_999_999) }
    func proveWithApple(_ body: AppleProofBody, token: String) async throws { calls.append("apple/proof"); fresh = true }
    func overview(token: String) async throws -> AccountOverview { throw AccountError.unavailable }
    func acknowledgeEvents(upTo: Int64, token: String) async throws { }
    func sessions(token: String) async throws -> [AccountSessionInfo] { [] }
    func endOtherSession(id: String, token: String) async throws { calls.append("end-other"); if !fresh { throw AccountCallError.proofNeeded } }
    func connections(token: String) async throws -> [AccountConnection] { [] }
    func revokeConnection(id: String, token: String) async throws { }
}

final class PasskeyTests: XCTestCase {
    @MainActor struct Fixture {
        let database: RecapDatabase
        let server = FakePasskeyServer()
        let authorization = FakePasskeyAuthorization()
        let apple = FakeAccountApple()
        let items = FakeArchiveSecItems()
        let account: AccountCoordinator
        var model: PasskeysModel { account.passkeys! }
        init(signedIn: Bool = true) throws {
            database = try RecapDatabase(path: ":memory:")
            let sessions = AccountSessionStore(items: items)
            if signedIn { try sessions.save(AccountSession(token: "fixture-session", accountID: "fixture-account", appleUser: "apple-sub", created: true)) }
            account = AccountCoordinator(database: database, sessions: sessions, profileKeys: KeychainStore(secItems: items),
                                         transport: server, apple: apple, passkeyAuthorization: authorization,
                                         defaults: UserDefaults(suiteName: "k5-" + UUID().uuidString)!)
        }
        func profile(complete: Bool = true) throws {
            try database.queue.write {
                try $0.execute(sql: "INSERT INTO profile(id,uid,display_name,color,created_at,account_id,setup_completed_at) VALUES(1,?,'Sam','Cyan',1,'fixture-account',?)", arguments: [String(repeating: "a", count: 32), complete ? 1 : nil])
            }
        }
    }
    @MainActor func testCreateListRenameAndRemoveThroughFakeServer() async throws {
        let f = try Fixture()
        await f.model.load(); XCTAssertTrue(f.model.loaded); XCTAssertTrue(f.model.passkeys.isEmpty)
        await f.model.add(anchor: UIWindow()); XCTAssertEqual(f.authorization.registrations, 1)
        XCTAssertEqual(f.model.passkeys, f.server.keys); XCTAssertNotNil(f.model.notice)
        let key = try XCTUnwrap(f.model.passkeys.first)
        await f.model.rename(key, name: "  Work phone  "); XCTAssertEqual(f.model.passkeys.first?.name, "Work phone")
        await f.model.load(); XCTAssertEqual(f.model.passkeys.first?.name, "Work phone")
        await f.model.remove(key); XCTAssertTrue(f.model.passkeys.isEmpty); XCTAssertTrue(f.server.keys.isEmpty)
        XCTAssertEqual(f.server.calls, ["list", "add/options", "add", "rename", "list", "remove"])
    }
    @MainActor func testLastMethodRefusalKeepsPasskeyAndOffersActionableMessage() async throws {
        let f = try Fixture(); await f.model.add(anchor: UIWindow()); f.server.appleLinked = false
        await f.model.remove(f.model.passkeys[0]); XCTAssertEqual(f.model.passkeys.count, 1)
        XCTAssertTrue(f.model.message!.contains("last sign-in method"))
    }
    @MainActor func testCreationNeedsProofOnlyOnServerRefusalAndSupportsEitherMethod() async throws {
        for usePasskey in [false, true] {
            let f = try Fixture(); f.server.fresh = false
            await f.model.add(anchor: UIWindow()); XCTAssertTrue(f.model.needsProof); XCTAssertEqual(f.authorization.registrations, 0)
            await f.model.confirmProof(anchor: UIWindow(), usePasskey: usePasskey)
            XCTAssertFalse(f.model.needsProof); XCTAssertEqual(f.model.passkeys.count, 1)
            XCTAssertEqual(f.server.calls, ["add/options"] + (usePasskey ? ["proof/options", "proof"] : ["apple/options", "apple/proof"]) + ["add/options", "add"])
            XCTAssertEqual(f.authorization.assertions, usePasskey ? 1 : 0)
        }
    }
    @MainActor func testCancelCreateAndProofDoNotAddOrLoseList() async throws {
        let f = try Fixture(); f.authorization.failure = AccountError.cancelled
        await f.model.add(anchor: UIWindow()); XCTAssertTrue(f.model.passkeys.isEmpty); XCTAssertNil(f.model.message)
        f.server.fresh = false
        await f.model.add(anchor: UIWindow()); await f.model.confirmProof(anchor: UIWindow(), usePasskey: true)
        XCTAssertTrue(f.model.needsProof); XCTAssertFalse(f.server.calls.contains("proof")); XCTAssertFalse(f.server.calls.contains("add"))
    }
    @MainActor func testPromptWaitsForCompletedSetupAndSurvivesRelaunchDismissalAndOffline() async throws {
        let f = try Fixture(); await f.model.offerAfterSetup(); XCTAssertFalse(f.model.showingPrompt)
        try f.profile(complete: false)
        await f.model.offerAfterSetup(); XCTAssertFalse(f.model.showingPrompt)
        try await f.database.queue.write { try $0.execute(sql: "UPDATE profile SET setup_completed_at=1 WHERE id=1") }
        await f.model.offerAfterSetup(); XCTAssertTrue(f.model.showingPrompt)
        f.model.dismissPrompt(); await f.model.offerAfterSetup(); XCTAssertFalse(f.model.showingPrompt)
        let reopened = PasskeysModel(database: f.database, session: { f.account.session }, transport: f.server, proofTransport: f.server,
                                    authorization: f.authorization, apple: f.apple, signedOut: { _ in })
        f.server.failure = URLError(.notConnectedToInternet)
        let before = f.server.calls
        await reopened.offerAfterSetup(); XCTAssertFalse(reopened.showingPrompt); XCTAssertEqual(f.server.calls, before)
    }
    /// After reinstall or restore, an account that already has a passkey is not asked to create one.
    @MainActor func testPromptSkipsAccountThatAlreadyHasPasskeyAndWaitsWhenOffline() async throws {
        let f = try Fixture(); try f.profile()
        f.server.failure = URLError(.notConnectedToInternet)
        await f.model.offerAfterSetup(); XCTAssertFalse(f.model.showingPrompt)
        let unmarked = try await f.database.queue.read { try Int64.fetchOne($0, sql: "SELECT passkey_prompted_at FROM profile") }
        XCTAssertNil(unmarked, "an offline check must not use up the one offer")
        f.server.failure = nil
        f.server.keys = [AccountPasskey(id: FakePasskeyServer.id, name: "iPhone", addedAt: 1, lastUsedAt: nil)]
        await f.model.offerAfterSetup(); XCTAssertFalse(f.model.showingPrompt)
        let marked = try await f.database.queue.read { try Int64.fetchOne($0, sql: "SELECT passkey_prompted_at FROM profile") }
        XCTAssertNotNil(marked)
        f.server.keys = []
        await f.model.offerAfterSetup(); XCTAssertFalse(f.model.showingPrompt)
    }
    @MainActor func testPromptSuccessfulAddClosesAndDoesNotRepeat() async throws {
        let f = try Fixture(); try f.profile(); await f.model.offerAfterSetup()
        await f.model.add(anchor: UIWindow()); XCTAssertFalse(f.model.showingPrompt)
        await f.model.offerAfterSetup(); XCTAssertFalse(f.model.showingPrompt)
    }
    @MainActor func testPasskeySignInPersistsDeviceSessionRoutesToRestoreAndIgnoresAppleRevocation() async throws {
        let f = try Fixture(signedIn: false)
        await f.account.signInWithPasskey(anchor: UIWindow())
        XCTAssertEqual(f.account.session?.token, "passkey-session"); XCTAssertEqual(f.account.step, .restoreRequired)
        XCTAssertEqual(try AccountSessionStore(items: f.items).read(), f.account.session)
        XCTAssertEqual(f.account.session?.appleUser, "")
        f.apple.state = .revoked; await f.account.checkCredential(force: true)
        XCTAssertEqual(f.apple.checks, 0); XCTAssertNotNil(f.account.session)
        XCTAssertEqual(f.server.calls, ["sign-in/options", "sign-in"])
        XCTAssertNil(try KeychainStore(secItems: f.items).readMasterKey())
    }
    /// A returning owner is offered their saved passkey as the sign-in screen opens. With none on the
    /// iPhone (or offline), nothing appears and no message is shown; it is tried once.
    @MainActor func testQuietPasskeyOfferSignsInReturningOwnerAndStaysSilentOtherwise() async throws {
        let f = try Fixture(signedIn: false)
        await f.account.signInWithPasskey(anchor: UIWindow(), quietly: true)
        XCTAssertEqual(f.account.session?.token, "passkey-session"); XCTAssertEqual(f.account.step, .restoreRequired)
        for failure: Error in [AccountError.missingCredential, PasskeyError.noPasskey, URLError(.notConnectedToInternet)] {
            let none = try Fixture(signedIn: false); none.authorization.failure = failure
            await none.account.signInWithPasskey(anchor: UIWindow(), quietly: true)
            XCTAssertNil(none.account.session); XCTAssertNil(none.account.message); XCTAssertEqual(none.account.step, .signIn)
            await none.account.signInWithPasskey(anchor: UIWindow(), quietly: true)
            XCTAssertEqual(none.authorization.assertions, 1, "the automatic offer runs once")
        }
    }
    @MainActor func testLateQuietPasskeyOfferDoesNotReplaceExplicitAppleRefusal() async throws {
        let f = try Fixture(signedIn: false)
        f.server.appleSignInFailure = .signupsClosed
        f.authorization.failure = PasskeyError.noPasskey
        f.server.beforeSignInOptions = {
            await f.account.signIn(anchor: UIWindow())
            XCTAssertEqual(f.account.signInFailure, .signupsClosed)
        }
        await f.account.signInWithPasskey(anchor: UIWindow(), quietly: true)
        XCTAssertEqual(f.account.signInFailure, .signupsClosed)
        XCTAssertEqual(f.authorization.assertions, 0)
    }
    @MainActor func testUnknownPasskeyCancellationOfflineAndDifferentLocalAccount() async throws {
        let noKey = try Fixture(signedIn: false); noKey.server.signInFailure = PasskeyError.noPasskey
        await noKey.account.signInWithPasskey(anchor: UIWindow()); XCTAssertNil(noKey.account.session)
        XCTAssertEqual(noKey.account.message, "No Recap account uses a passkey here. Continue with Apple to create one.")
        let cancelled = try Fixture(signedIn: false); cancelled.authorization.failure = AccountError.cancelled
        await cancelled.account.signInWithPasskey(anchor: UIWindow()); XCTAssertNil(cancelled.account.message); XCTAssertNil(cancelled.account.session)
        let offline = try Fixture(signedIn: false); offline.server.failure = URLError(.notConnectedToInternet)
        await offline.account.signInWithPasskey(anchor: UIWindow()); XCTAssertNotNil(offline.account.message)
        let other = try Fixture(signedIn: false); try other.profile(); other.server.reply = AppleSignInReply(token: "other", accountId: "other-account", created: false)
        await other.account.signInWithPasskey(anchor: UIWindow()); XCTAssertNil(other.account.session)
        XCTAssertEqual(other.server.ended, ["other"])
    }
    @MainActor func testSignOutAndLateResponsesDoNotRestorePasskeyState() async throws {
        let f = try Fixture()
        f.authorization.beforeReturn = { f.account.serverEndedSession(token: "fixture-session") }
        await f.model.add(anchor: UIWindow()); XCTAssertNil(f.account.session); XCTAssertTrue(f.model.passkeys.isEmpty)
        XCTAssertFalse(f.server.calls.contains("add"))
        let late = try Fixture()
        late.server.beforeList = { await late.account.signOut() }
        await late.model.load(); XCTAssertTrue(late.model.passkeys.isEmpty); XCTAssertFalse(late.model.loaded)
    }
    @MainActor func testLateSignInCannotResurrectEndedSessionAndEndsMintedToken() async throws {
        let f = try Fixture()
        f.server.beforeSignIn = { f.account.serverEndedSession(token: "fixture-session") }
        await f.account.signInWithPasskey(anchor: UIWindow())
        XCTAssertNil(f.account.session); XCTAssertEqual(f.server.ended, ["passkey-session"])
    }
    @MainActor func testRecoveryCodeReplacementCanUsePasskeyFreshProof() async throws {
        let world = try RecoveryWorld()
        let phone = try world.phone(holdingKey: true)
        let server = FakePasskeyServer(), authorization = FakePasskeyAuthorization()
        server.onProof = { world.server.freshProof = true }
        let model = RecoveryCodeModel(purpose: .replace, service: phone.service, server: world.server, account: world.account,
                                      apple: nil, passkeyTransport: server, passkeyAuthorization: authorization)
        await model.start(); model.savedIt()
        model.typed = try XCTUnwrap(model.pending).code.text
        await model.submit(anchor: UIWindow()); XCTAssertEqual(model.stage, .proof)
        let operation = model.pending?.opID
        await model.proveWithPasskey(anchor: UIWindow())
        XCTAssertEqual(model.stage, .works); XCTAssertEqual(authorization.assertions, 1)
        XCTAssertEqual(server.calls, ["proof/options", "proof"])
        XCTAssertTrue(world.server.puts.allSatisfy { $0.opId == operation })
    }
    @MainActor func testNativeRequestUsesServerChallengeHandleFixedNameAndRequiredVerification() throws {
        let create = try PasskeyAuthorization.registrationRequest(FakePasskeyServer.registration)
        XCTAssertEqual(create.relyingPartyIdentifier, PasskeyAuthorization.relyingParty)
        XCTAssertEqual(create.name, "Recap"); XCTAssertEqual(create.displayName, "Recap")
        XCTAssertEqual(create.challenge, Data("challenge".utf8)); XCTAssertEqual(create.userID, Data("handle".utf8))
        XCTAssertEqual(create.userVerificationPreference, .required); XCTAssertEqual(create.attestationPreference, .none)
        let assertion = try PasskeyAuthorization.assertionRequest(FakePasskeyServer.assertion)
        XCTAssertTrue(assertion.allowedCredentials.isEmpty); XCTAssertEqual(assertion.userVerificationPreference, .required)
        for data in [Data([0xfb, 0xff, 0x01]), Data("challenge".utf8)] { XCTAssertEqual(try PasskeyEncoding.decode(PasskeyEncoding.encode(data)), data) }
        for bad in ["", "YQ==", "YQ+", "!", "YR"] { XCTAssertThrowsError(try PasskeyEncoding.decode(bad)) }
    }
    @MainActor func testK4CanUsePasskeyProofBeforeEndingOtherSession() async throws {
        let f = try Fixture(); f.server.fresh = false
        let devices = try XCTUnwrap(f.account.devices)
        await devices.request(.endSession(AccountDevicesTests.pro)); XCTAssertNotNil(devices.proofFor)
        await devices.confirmProof(anchor: UIWindow(), usePasskey: true)
        XCTAssertNil(devices.proofFor); XCTAssertEqual(f.authorization.assertions, 1)
        XCTAssertEqual(f.server.calls, ["end-other", "proof/options", "proof", "end-other"])
    }
}
