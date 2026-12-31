import Foundation
import GRDB
import Security
@testable import Recap
import XCTest

@MainActor final class FakeHostedWriterTransport: AccountTransport, AccountWriterTransport {
    var writer = true
    var created = true
    var overviews: [String] = []
    var claims: [String] = []
    var proofs: [AppleProofBody] = []
    var bodies: [AppleSignInBody] = []
    var ended: [String] = []
    var beforeSignInReply: (() async throws -> Void)?
    func nonce() async throws -> AppleNonce { AppleNonce(nonce: "fixture-raw-nonce", expiresAt: 9_999_999_999_999) }
    func signIn(_ body: AppleSignInBody) async throws -> AppleSignInReply {
        bodies.append(body)
        try await beforeSignInReply?()
        return AppleSignInReply(token: "fixture-session", accountId: "fixture-account", created: created)
    }
    func endSession(token: String) async throws { ended.append(token) }
    func overview(token: String) async throws -> AccountOverview {
        overviews.append(token)
        return AccountOverview(accountId: "fixture-account", writer: writer,
                               deletion: AccountDeletionState(requestedAt: nil, scheduledFor: nil, reason: nil), events: [])
    }
    func acknowledgeEvents(upTo: Int64, token: String) async throws {}
    func sessions(token: String) async throws -> [AccountSessionInfo] { [] }
    func endOtherSession(id: String, token: String) async throws {}
    func connections(token: String) async throws -> [AccountConnection] { [] }
    func revokeConnection(id: String, token: String) async throws {}
    func proofNonce(token: String) async throws -> AppleNonce {
        AppleNonce(nonce: "fixture-proof-nonce", expiresAt: 9_999_999_999_999)
    }
    func proveWithApple(_ body: AppleProofBody, token: String) async throws { proofs.append(body) }
    func claimWriter(token: String) async throws { claims.append(token); writer = true }
}

@MainActor final class HostedEnrollmentTests: XCTestCase {
    private let info: [String: Any] = [
        "RecapHostedURL": "https://cloud.example.com",
        "RecapHostedProcessingDisclosure": "Synthetic disclosure for this test.",
        "RecapSignInWithApple": true
    ]

    func testInvitedSignInStoresMembershipAndLeavesThePhoneLibraryAndKeysUntouched() async throws {
        let configuration = try XCTUnwrap(HostedCloudConfiguration(info: info))
        let f = try Fixture()
        try await f.db.queue.write { db in
            try db.execute(sql: "INSERT INTO conversation(id,start_time,end_time,day,state) VALUES(41,900,950,'1970-01-01','closed')")
        }
        try KeyStore(secItems: f.items).save("fixture-personal-key", for: .openrouter)
        let settings = try AccountSettings(database: f.db)
        settings.set(true, forKey: "processing.onDeviceOnly")
        let joined = try await f.model.joinHosted(code: "  Invite-AbC\n", anchor: UIWindow(), configuration: configuration)
        XCTAssertTrue(joined.active)
        XCTAssertEqual(joined.origin, configuration.origin)
        XCTAssertEqual(joined.session.accountID, "fixture-account")
        XCTAssertGreaterThan(joined.joinedAt, 950)
        XCTAssertEqual(f.remote.bodies.last?.inviteCode, "Invite-AbC")
        XCTAssertEqual(try HostedCloudMembershipStore(items: f.items).read(), joined)
        XCTAssertEqual(try AccountSessionStore(items: f.items).read()?.accountID, "fixture-account")
        XCTAssertEqual(try KeyStore(secItems: f.items).read(for: .openrouter), "fixture-personal-key")
        XCTAssertTrue(settings.bool(forKey: "processing.onDeviceOnly"))
        let untouched = try await f.db.queue.read { try Int.fetchAll($0, sql: "SELECT id FROM conversation") }
        XCTAssertEqual(untouched, [41])
    }

    func testInvalidInvitationLeavesNoSessionOrMembership() async throws {
        let configuration = try XCTUnwrap(HostedCloudConfiguration(info: info))
        let f = try Fixture()
        f.remote.beforeReply = { f.remote.error = AccountError.inviteInvalid }
        do {
            _ = try await f.model.joinHosted(code: "Fixture-Code", anchor: UIWindow(), configuration: configuration)
            XCTFail("An invalid code must refuse the join.")
        } catch let failure as HostedCloudJoinFailure {
            XCTAssertEqual(failure, .invalidInvitation)
        }
        XCTAssertNil(f.model.session)
        XCTAssertNil(try AccountSessionStore(items: f.items).read())
        XCTAssertNil(try HostedCloudMembershipStore(items: f.items).read())
    }

    func testExistingProfileOrSignedInAccountRefusesBeforeApple() async throws {
        let configuration = try XCTUnwrap(HostedCloudConfiguration(info: info))
        let f = try Fixture()
        try await f.db.queue.write { db in
            try db.execute(sql: "INSERT INTO profile(id,uid,display_name,color,created_at,account_id,upload_on_cellular) VALUES(1,'uid','Name','Cyan',1,'fixture-account',1)")
        }
        do {
            _ = try await f.model.joinHosted(code: "Fixture-Code", anchor: UIWindow(), configuration: configuration)
            XCTFail("An existing profile must refuse the join.")
        } catch let failure as HostedCloudJoinFailure {
            XCTAssertEqual(failure, .existingSetup)
        }
        XCTAssertEqual(f.apple.authorizations, 0)
        XCTAssertTrue(f.remote.bodies.isEmpty)
    }

    func testSigningBackIntoTheSameAccountRefreshesTheHostedBearerOnly() async throws {
        let configuration = try XCTUnwrap(HostedCloudConfiguration(info: info))
        let hosted = FakeAccountTransport()
        let f = try Fixture(hosted: hosted)
        let original = HostedCloudMembership(origin: configuration.origin, session: AccountSession(token: "old", accountID: "fixture-account", appleUser: "fixture-sub", created: false),
                                             joinedAt: 1000, active: false)
        try HostedCloudMembershipStore(items: f.items).save(original)
        await f.model.signIn(anchor: UIWindow())
        let refreshed = try XCTUnwrap(HostedCloudMembershipStore(items: f.items).read())
        XCTAssertEqual(refreshed.session.token, "fixture-session")
        XCTAssertEqual(refreshed.joinedAt, 1000)
        XCTAssertFalse(refreshed.active, "Signing in does not rejoin after leaving.")
        XCTAssertEqual(hosted.bodies.count, 1, "Leaving pauses processing, not the account binding.")
        XCTAssertTrue(f.remote.bodies.isEmpty)
    }

    func testAccountAPIsUseTheSavedIssuerAndOrdinaryServerChoiceStillWins() async throws {
        let hosted = try XCTUnwrap(HostedCloudConfiguration(info: info)).origin
        let bundled = URL(string: "https://recap.example.org")!
        let items = FakeArchiveSecItems()
        let sessions = AccountSessionStore(items: items)
        let membership = HostedCloudMembershipStore(items: items)
        let fixture = AccountSession(token: "fixture-session", accountID: "fixture-account", appleUser: "fixture-sub", created: false)
        func destination(_ choice: RecapServerChoice.State) -> URL {
            AccountConfiguration.resolveServerURL(choice: choice, bundled: bundled) {
                try AccountConfiguration.savedSession(sessions: sessions, membership: membership)?.issuingOrigin
            }
        }
        XCTAssertEqual(destination(.build), bundled)
        try sessions.save(fixture)
        XCTAssertEqual(destination(.build), bundled)
        let http = FakeAccountHTTP()
        http.responses = [(200, #"{"keys":[],"current":null,"objects":[]}"#),
                          (200, #"{"accountId":"fixture-account","writer":true,"deletion":{},"events":[]}"#)]
        var choice = RecapServerChoice.State.build
        let account = RecapAccountTransport(http: http, selectedServer: { destination(choice) })
        var enrolled = fixture
        enrolled.issuingOrigin = hosted
        try sessions.save(enrolled)
        _ = try await account.registry(token: enrolled.token)
        _ = try await account.overview(token: enrolled.token)
        XCTAssertEqual(http.requests.map { $0.url?.host }, [hosted.host, hosted.host])
        choice = .chosen("custom.example.org")
        XCTAssertEqual(account.baseURL, URL(string: "https://custom.example.org"))
        try sessions.save(fixture)
        try membership.save(HostedCloudMembership(origin: hosted, session: fixture, joinedAt: 1, active: false))
        XCTAssertEqual(destination(.build), hosted, "A legacy saved hosted bearer remains issuer-bound after leaving.")
        try sessions.remove()
        XCTAssertEqual(destination(.build), bundled, "A retained membership alone never diverts an ordinary account transport.")
    }

    func testOrdinarySignInAndSignOutStayOnTheOrdinaryServerWhileJoinUsesTheHostedOrigin() async throws {
        let configuration = try XCTUnwrap(HostedCloudConfiguration(info: info))
        let hosted = FakeAccountTransport()
        let f = try Fixture(hosted: hosted)
        await f.model.signIn(anchor: UIWindow())
        XCTAssertEqual(f.remote.bodies.count, 1)
        XCTAssertEqual(hosted.bodies.count, 0)
        await f.model.signOut()
        XCTAssertEqual(f.remote.ended, ["fixture-session"])
        XCTAssertTrue(hosted.ended.isEmpty)
        _ = try await f.model.joinHosted(code: "Fixture-Code", anchor: UIWindow(), configuration: configuration)
        XCTAssertEqual(hosted.bodies.count, 1)
        XCTAssertEqual(hosted.bodies.last?.inviteCode, "Fixture-Code")
        XCTAssertEqual(f.remote.bodies.count, 1, "Joining hosted must not use the ordinary account transport.")
    }

    func testActiveHostedMemberSignsBackInAtTheEnrollmentOrigin() async throws {
        let configuration = try XCTUnwrap(HostedCloudConfiguration(info: info))
        let hosted = FakeAccountTransport()
        let f = try Fixture(hosted: hosted)
        _ = try await f.model.joinHosted(code: "Fixture-Code", anchor: UIWindow(), configuration: configuration)
        await f.model.signOut()
        await f.model.signIn(anchor: UIWindow())
        XCTAssertEqual(hosted.bodies.count, 2)
        XCTAssertTrue(f.remote.bodies.isEmpty)
        XCTAssertEqual(f.model.session?.issuingOrigin, configuration.origin)
    }

    func testHostedSetupNeverNeedsAnArchiveKeyOrRestore() async throws {
        let f = try Fixture()
        let configuration = try XCTUnwrap(HostedCloudConfiguration(info: info))
        _ = try await f.model.joinHosted(code: "Fixture-Code", anchor: UIWindow(), configuration: configuration)
        XCTAssertEqual(f.model.step, .profileDetails)
        try f.model.saveProfile(name: "Fixture", color: "Cyan")
        XCTAssertEqual(f.model.step, .ready)
        XCTAssertNil(try f.db.queue.read { try String.fetchOne($0, sql: "SELECT account_key_id FROM profile WHERE id=1") })
    }

    func testJoiningLiftsAutomaticOnDeviceOnlyButKeepsAManualChoice() async throws {
        let configuration = try XCTUnwrap(HostedCloudConfiguration(info: info))
        for (stored, manual) in [(NSNumber(value: 2), false), (NSNumber(value: true), true)] {
            let f = try Fixture()
            let settings = try AccountSettings(database: f.db)
            XCTAssertTrue(settings.set(stored, forKey: ServerProcessingMode.onDeviceOnlyKey))
            let provider = ProviderSettings(defaults: settings, keys: KeyStore(secItems: f.items))
            XCTAssertTrue(provider.onDeviceOnly)
            XCTAssertEqual(provider.automaticOnDeviceOnly, !manual)
            f.model.hostedSetupSaved = { ProviderSettings.cloudSetupSaved(settings) }
            _ = try await f.model.joinHosted(code: "Fixture-Code", anchor: UIWindow(), configuration: configuration)
            XCTAssertEqual(provider.onDeviceOnly, manual)
            XCTAssertEqual(HostedInvitationView.successDetail(onDeviceOnly: provider.onDeviceOnly).contains("On-Device Only is on"), manual)
        }
    }

    func testInviteWireIsOnlyAddedWhenPresentAndInvitationErrorsAreDistinct() async throws {
        let http = FakeAccountHTTP()
        http.responses = [(200, #"{"token":"fixture","accountId":"fixture","created":true}"#),
                          (401, #"{"error":"invite-invalid"}"#),
                          (409, #"{"error":"deletion-in-progress"}"#)]
        let transport = RecapAccountTransport(baseURL: URL(string: "https://cloud.example.com")!, http: http)
        let ordinary = AppleSignInBody(identityToken: "i", nonce: "n", user: "u", authorizationCode: "c", deviceLabel: "iPhone")
        let invited = AppleSignInBody(identityToken: "i", nonce: "n", user: "u", authorizationCode: "c", deviceLabel: "iPhone", inviteCode: "Fixture")
        _ = try await transport.signIn(ordinary)
        let first = try XCTUnwrap(JSONSerialization.jsonObject(with: http.requests[0].httpBody!) as? [String: String])
        XCTAssertNil(first["inviteCode"])
        let refusals: [(AppleSignInBody, AccountError)] = [(invited, .inviteInvalid), (invited, .deletionInProgress)]
        for (body, expected) in refusals {
            do { _ = try await transport.signIn(body); XCTFail("Expected refusal") }
            catch let error as AccountError {
                switch (error, expected) {
                case (.inviteInvalid, .inviteInvalid), (.deletionInProgress, .deletionInProgress): break
                default: XCTFail("Wrong refusal: \(error)")
                }
            }
        }
    }

    func testJoiningAnExistingAccountClaimsWriterWithFreshProof() async throws {
        let configuration = try XCTUnwrap(HostedCloudConfiguration(info: info))
        let db = try RecapDatabase(path: ":memory:")
        let items = FakeArchiveSecItems(), remote = FakeAccountTransport(), apple = FakeAccountApple()
        let hosted = FakeHostedWriterTransport()
        hosted.writer = false
        let model = AccountCoordinator(database: db, sessions: AccountSessionStore(items: items),
                                       profileKeys: KeychainStore(secItems: items), transport: remote, apple: apple,
                                       defaults: UserDefaults(suiteName: "hosted-" + UUID().uuidString)!,
                                       hostedMembership: HostedCloudMembershipStore(items: items),
                                       hostedTransport: { _ in hosted })
        _ = try await model.joinHosted(code: "Fixture-Code", anchor: UIWindow(), configuration: configuration)
        XCTAssertEqual(hosted.overviews, ["fixture-session"])
        XCTAssertEqual(hosted.claims, ["fixture-session"])
        XCTAssertEqual(hosted.proofs, [AppleProofBody(identityToken: "fixture-identity", nonce: "fixture-proof-nonce", user: "fixture-sub")])
        XCTAssertEqual(apple.authorizations, 2, "Signing in plus fresh Apple proof before taking over as main phone.")
        XCTAssertTrue(try XCTUnwrap(HostedCloudMembershipStore(items: items).read()).active)
    }

    func testJoiningANewAccountThatIsAlreadyWriterSkipsTheSecondProof() async throws {
        let configuration = try XCTUnwrap(HostedCloudConfiguration(info: info))
        let db = try RecapDatabase(path: ":memory:")
        let items = FakeArchiveSecItems(), remote = FakeAccountTransport(), apple = FakeAccountApple()
        let hosted = FakeHostedWriterTransport()
        let model = AccountCoordinator(database: db, sessions: AccountSessionStore(items: items),
                                       profileKeys: KeychainStore(secItems: items), transport: remote, apple: apple,
                                       defaults: UserDefaults(suiteName: "hosted-" + UUID().uuidString)!,
                                       hostedMembership: HostedCloudMembershipStore(items: items),
                                       hostedTransport: { _ in hosted })
        _ = try await model.joinHosted(code: "Fixture-Code", anchor: UIWindow(), configuration: configuration)
        XCTAssertEqual(hosted.overviews, ["fixture-session"])
        XCTAssertTrue(hosted.claims.isEmpty)
        XCTAssertEqual(apple.authorizations, 1)
    }

    func testRetryAfterLostEnrollmentOverviewRecoversOnlyAnEmptyAccount() async throws {
        let configuration = try XCTUnwrap(HostedCloudConfiguration(info: info))
        let nonce = #"{"nonce":"fixture-raw-nonce","expiresAt":9999999999999}"#
        let overview = #"{"accountId":"fixture-account","writer":true,"deletion":{},"events":[]}"#
        for objectCount in [0, 1] {
            let items = FakeArchiveSecItems()
            let sessions = AccountSessionStore(items: items)
            let membership = HostedCloudMembershipStore(items: items)
            let http = FakeAccountHTTP()
            http.responses = [
                (200, nonce), (200, #"{"token":"fixture-first","accountId":"fixture-account","created":true}"#),
                (503, #"{"error":"busy"}"#), (204, ""),
                (200, nonce), (200, #"{"token":"fixture-retry","accountId":"fixture-account","created":false}"#),
                (200, overview), (200, #"{"keys":[],"objects":[{"keyId":"fixture","count":\#(objectCount)}]}"#)
            ]
            let hosted = RecapAccountTransport(baseURL: configuration.origin, http: http)
            let model = AccountCoordinator(database: try RecapDatabase(path: ":memory:"), sessions: sessions,
                                           profileKeys: KeychainStore(secItems: items), transport: FakeAccountTransport(),
                                           apple: FakeAccountApple(), defaults: UserDefaults(suiteName: UUID().uuidString)!,
                                           hostedMembership: membership, hostedTransport: { _ in hosted })
            do {
                _ = try await model.joinHosted(code: "Fixture-Code", anchor: UIWindow(), configuration: configuration)
                XCTFail("The failed overview must not complete enrollment.")
            } catch let failure as HostedCloudJoinFailure {
                XCTAssertEqual(failure, .unavailable)
            }
            XCTAssertNil(try sessions.read())
            XCTAssertNil(try membership.read())
            _ = try await model.joinHosted(code: "Fixture-Code", anchor: UIWindow(), configuration: configuration)
            XCTAssertEqual(model.step, objectCount == 0 ? .profileDetails : .restoreRequired)
            XCTAssertEqual(http.requests.last?.url?.path, "/v1/me/keys")
            XCTAssertEqual(http.requests.last?.value(forHTTPHeaderField: "Authorization"), "Bearer fixture-retry")
        }
    }

    func testSigningOutAHostedSessionRevokesItAtTheHostedOrigin() async throws {
        let configuration = try XCTUnwrap(HostedCloudConfiguration(info: info))
        let hosted = FakeAccountTransport()
        let f = try Fixture(hosted: hosted)
        _ = try await f.model.joinHosted(code: "Fixture-Code", anchor: UIWindow(), configuration: configuration)
        await f.model.signOut()
        XCTAssertEqual(hosted.ended, ["fixture-session"])
        XCTAssertTrue(f.remote.ended.isEmpty, "An ordinary server must never receive the hosted bearer.")
        XCTAssertNil(f.model.session)
        XCTAssertNil(try AccountSessionStore(items: f.items).read())

        // After relaunch the saved session still carries its issuing origin.
        let relaunchedHosted = FakeAccountTransport()
        let relaunched = AccountCoordinator(database: f.db, sessions: AccountSessionStore(items: f.items),
                                            profileKeys: KeychainStore(secItems: f.items), transport: f.remote, apple: f.apple,
                                            defaults: UserDefaults(suiteName: "hosted-" + UUID().uuidString)!,
                                            hostedMembership: HostedCloudMembershipStore(items: f.items),
                                            hostedTransport: { _ in relaunchedHosted })
        await relaunched.signIn(anchor: UIWindow())
        XCTAssertEqual(relaunched.session?.issuingOrigin, configuration.origin)
        let reopenedHosted = FakeAccountTransport()
        let reopened = AccountCoordinator(database: f.db, sessions: AccountSessionStore(items: f.items),
                                          profileKeys: KeychainStore(secItems: f.items), transport: f.remote, apple: f.apple,
                                          defaults: UserDefaults(suiteName: "hosted-" + UUID().uuidString)!,
                                          hostedMembership: HostedCloudMembershipStore(items: f.items),
                                          hostedTransport: { _ in reopenedHosted })
        await reopened.signOut()
        XCTAssertEqual(reopenedHosted.ended, ["fixture-session"])
        XCTAssertTrue(f.remote.ended.isEmpty)
    }

    func testHostedOnlyDeletionKeepsTheOrdinaryAccountsSignInOriginAfterRelaunch() async throws {
        let configuration = try XCTUnwrap(HostedCloudConfiguration(info: info))
        let hosted = FakeAccountTransport()
        let f = try Fixture(hosted: hosted)
        let membership = try await f.model.joinHosted(code: "Fixture-Code", anchor: UIWindow(), configuration: configuration)
        let memberships = HostedCloudMembershipStore(items: f.items)
        let receipts = HostedDeletionReceiptStore(items: f.items)
        try receipts.save(HostedDeletionReceipt(secret: String(repeating: "R", count: 43), origin: configuration.origin,
                                                accountID: membership.session.accountID, firstSubmittedAt: 1))
        let http = HostedDeletionHTTP()
        http.replies = [.response(200, "application/json", #"{"state":"deleted","finished_at_ms":3}"#)]
        let deletion = HostedDeletionModel(membershipStore: memberships, receipts: receipts, apple: f.apple, http: http)
        await deletion.refresh()
        XCTAssertNil(try memberships.read())
        XCTAssertNil(try receipts.read())
        XCTAssertEqual(f.model.session, membership.session, "Hosted-only deletion preserves the ordinary account.")

        await f.model.signOut()
        let reopened = AccountCoordinator(database: f.db, sessions: AccountSessionStore(items: f.items),
                                          profileKeys: KeychainStore(secItems: f.items), transport: f.remote, apple: f.apple,
                                          defaults: UserDefaults(suiteName: UUID().uuidString)!, hostedTransport: { _ in hosted })
        await reopened.signIn(anchor: UIWindow())
        XCTAssertEqual(hosted.bodies.count, 2, "A saved ordinary account still authenticates at its issuer after hosted-only deletion.")
        XCTAssertTrue(f.remote.bodies.isEmpty)
        XCTAssertEqual(reopened.session?.issuingOrigin, configuration.origin)
        XCTAssertNil(try memberships.read(), "Authentication does not re-enroll in hosted processing.")
    }

    func testNewInvitationLinkAfterHostedDeletionKeepsTheOriginalProfileAndLibrary() async throws {
        let configuration = try XCTUnwrap(HostedCloudConfiguration(info: info))
        let f = try Fixture()
        let original = try await deleteHostedEnrollment(f, configuration)
        let store = HostedCloudMembershipStore(items: f.items)
        let cloud = HostedCloudModel(configuration: configuration, store: store, account: f.model)
        let url = try XCTUnwrap(HostedInvitationLink.link(for: "Fresh-Code"))
        XCTAssertTrue(HostedInvitationLink.open(url, cloud: cloud))
        let request = try XCTUnwrap(cloud.linkRequest)
        let review = try XCTUnwrap(cloud.invitation(initialCode: request.code))
        XCTAssertTrue(review.eligible)
        f.clock.date = Date(timeIntervalSince1970: 3)
        f.hosted.created = false
        try await review.redeem(request.code, UIWindow())
        let renewed = try XCTUnwrap(store.read())
        XCTAssertTrue(renewed.active)
        XCTAssertEqual(renewed.origin, original.origin)
        XCTAssertEqual(renewed.session.accountID, original.session.accountID)
        XCTAssertEqual(renewed.joinedAt, 3000)
        XCTAssertNil(renewed.authorizedSession(configuration: configuration, startedAt: 2000, isPrivate: false, onDeviceOnly: false))
        XCTAssertEqual(f.hosted.bodies.last?.inviteCode, "Fresh-Code")
        XCTAssertEqual(f.hosted.bodies.last?.expectedAccountId, original.session.accountID)
        let library = try await f.db.queue.read { db in
            [try String.fetchOne(db, sql: "SELECT display_name FROM profile") ?? "",
             try String.fetchOne(db, sql: "SELECT CAST(id AS TEXT) FROM conversation") ?? ""]
        }
        XCTAssertEqual(library, ["Fixture Name", "41"])
    }

    func testReplacementInvitationResumesUnfinishedProfileOnlyWhenTheServerHasNoBackup() async throws {
        let configuration = try XCTUnwrap(HostedCloudConfiguration(info: info))
        let nonce = #"{"nonce":"fixture-raw-nonce","expiresAt":9999999999999}"#
        let overview = #"{"accountId":"fixture-account","writer":true,"deletion":{},"events":[]}"#
        for objectCount in [0, 1] {
            let f = try Fixture()
            let first = try await f.model.joinHosted(code: "Old-Code", anchor: UIWindow(), configuration: configuration)
            try await completeHostedDeletion(f, first)
            let http = FakeAccountHTTP()
            http.responses = [
                (200, nonce), (200, #"{"token":"fixture-retry","accountId":"fixture-account","created":false}"#),
                (200, overview), (200, #"{"keys":[],"objects":[{"keyId":"fixture","count":\#(objectCount)}]}"#)
            ]
            let hosted = RecapAccountTransport(baseURL: configuration.origin, http: http)
            let reopened = AccountCoordinator(database: f.db, sessions: AccountSessionStore(items: f.items),
                profileKeys: KeychainStore(secItems: f.items), transport: f.remote, apple: f.apple,
                defaults: UserDefaults(suiteName: UUID().uuidString)!, hostedMembership: HostedCloudMembershipStore(items: f.items),
                hostedTransport: { _ in hosted })
            _ = try await reopened.joinHosted(code: "Fresh-Code", anchor: UIWindow(), configuration: configuration)
            XCTAssertEqual(reopened.step, objectCount == 0 ? .profileDetails : .restoreRequired)
            XCTAssertEqual(http.requests.last?.url?.path, "/v1/me/keys")
        }
    }

    func testNewInvitationAfterDeletionRejectsAnAccountThatDoesNotMatchTheSavedSetup() async throws {
        let configuration = try XCTUnwrap(HostedCloudConfiguration(info: info))
        let f = try Fixture()
        let original = try await deleteHostedEnrollment(f, configuration)
        f.hosted.accountID = "other-account"
        do {
            _ = try await f.model.joinHosted(code: "Fresh-Code", anchor: UIWindow(), configuration: configuration)
            XCTFail("The other account must not be installed.")
        } catch let failure as HostedCloudJoinFailure {
            XCTAssertEqual(failure, .differentAccount)
        }
        XCTAssertEqual(f.hosted.bodies.count, 2)
        XCTAssertEqual(f.model.session, original.session)
        XCTAssertNil(try HostedCloudMembershipStore(items: f.items).read())
    }

    func testNewInvitationAfterDeletionRefusesADifferentServerBeforeApple() async throws {
        let configuration = try XCTUnwrap(HostedCloudConfiguration(info: info))
        let f = try Fixture()
        let original = try await deleteHostedEnrollment(f, configuration)
        var other = info
        other["RecapHostedURL"] = "https://other.example.com"
        try await assertInvitationRefused(f, XCTUnwrap(HostedCloudConfiguration(info: other)), original: original)
    }

    func testNewInvitationAfterDeletionRefusesAnOwnServerConnectedInBetween() async throws {
        let configuration = try XCTUnwrap(HostedCloudConfiguration(info: info))
        let f = try Fixture()
        let original = try await deleteHostedEnrollment(f, configuration)
        let ownChoice = RecapServerChoiceStore(items: f.items)
        try ownChoice.save("own.example.com")
        try await assertInvitationRefused(f, configuration, original: original)
        XCTAssertEqual(try ownChoice.read(), "own.example.com")
    }

    func testNewInvitationDoesNotReplaceAnOwnServerConnectedDuringTheRequest() async throws {
        let configuration = try XCTUnwrap(HostedCloudConfiguration(info: info))
        let f = try Fixture()
        let original = try await deleteHostedEnrollment(f, configuration)
        let choice = RecapServerChoiceStore(items: f.items)
        f.hosted.created = false
        f.hosted.beforeReply = { try? choice.save("own.example.com") }
        do {
            _ = try await f.model.joinHosted(code: "Fresh-Code", anchor: UIWindow(), configuration: configuration)
            XCTFail("The new own-server choice must not be replaced.")
        } catch let failure as HostedCloudJoinFailure {
            XCTAssertEqual(failure, .existingSetup)
        }
        XCTAssertEqual(try choice.read(), "own.example.com")
        XCTAssertEqual(try AccountSessionStore(items: f.items).read(), original.session)
        XCTAssertNil(try HostedCloudMembershipStore(items: f.items).read())
    }

    private func assertInvitationRefused(_ f: Fixture, _ config: HostedCloudConfiguration,
                                         original: HostedCloudMembership) async throws {
        do {
            _ = try await f.model.joinHosted(code: "Fresh-Code", anchor: UIWindow(), configuration: config)
            XCTFail("The existing setup must stay in place.")
        } catch let failure as HostedCloudJoinFailure {
            XCTAssertEqual(failure, .existingSetup)
        }
        XCTAssertEqual(f.apple.authorizations, 1)
        XCTAssertEqual(f.model.session, original.session)
        XCTAssertNil(try HostedCloudMembershipStore(items: f.items).read())
    }

    private func deleteHostedEnrollment(_ f: Fixture, _ configuration: HostedCloudConfiguration) async throws -> HostedCloudMembership {
        f.clock.date = Date(timeIntervalSince1970: 1)
        let original = try await f.model.joinHosted(code: "Old-Code", anchor: UIWindow(), configuration: configuration)
        try await f.db.queue.write { db in
            try db.execute(sql: "INSERT INTO profile(id,uid,display_name,color,created_at,account_id,upload_on_cellular) VALUES(1,'uid','Fixture Name','Cyan',1,'fixture-account',1)")
            try db.execute(sql: "INSERT INTO conversation(id,start_time,end_time,day,state) VALUES(41,1900,2000,'1970-01-01','closed')")
        }
        try await completeHostedDeletion(f, original)
        return original
    }

    private func completeHostedDeletion(_ f: Fixture, _ original: HostedCloudMembership) async throws {
        let store = HostedCloudMembershipStore(items: f.items)
        let receipts = HostedDeletionReceiptStore(items: f.items)
        try receipts.save(HostedDeletionReceipt(secret: String(repeating: "R", count: 43), origin: original.origin,
                                                accountID: original.session.accountID, firstSubmittedAt: 1))
        let http = HostedDeletionHTTP()
        http.replies = [.response(200, "application/json", #"{"state":"deleted","finished_at_ms":2}"#)]
        let deletion = HostedDeletionModel(membershipStore: store, receipts: receipts, apple: f.apple, http: http)
        await deletion.refresh()
        XCTAssertNil(try store.read())
        XCTAssertNil(try receipts.read())
    }

    func testLegacyHostedSessionSignsOutAtMembershipOrigin() async throws {
        let configuration = try XCTUnwrap(HostedCloudConfiguration(info: info))
        let items = FakeArchiveSecItems()
        let session = AccountSession(token: "legacy-hosted-token", accountID: "fixture-account", appleUser: "fixture-user", created: false)
        try AccountSessionStore(items: items).save(session)
        try HostedCloudMembershipStore(items: items).save(HostedCloudMembership(origin: configuration.origin, session: session,
                                                                                 joinedAt: 1, active: true))
        let personal = FakeAccountTransport()
        let hosted = FakeAccountTransport()
        let model = AccountCoordinator(database: try RecapDatabase(path: ":memory:"), sessions: AccountSessionStore(items: items),
                                       profileKeys: KeychainStore(secItems: items), transport: personal, apple: FakeAccountApple(),
                                       defaults: UserDefaults(suiteName: "hosted-" + UUID().uuidString)!,
                                       hostedMembership: HostedCloudMembershipStore(items: items), hostedTransport: { _ in hosted })
        await model.signOut()
        XCTAssertEqual(hosted.ended, ["legacy-hosted-token"])
        XCTAssertTrue(personal.ended.isEmpty)
    }

    @MainActor private struct Fixture {
        let db: RecapDatabase
        let items = FakeArchiveSecItems()
        let remote = FakeAccountTransport()
        let hosted: FakeAccountTransport
        let apple = FakeAccountApple()
        let clock = RejoinClock()
        let model: AccountCoordinator
        init(hosted: FakeAccountTransport? = nil) throws {
            db = try RecapDatabase(path: ":memory:")
            let defaults = UserDefaults(suiteName: "hosted-" + UUID().uuidString)!
            let hostedRemote = hosted ?? remote
            self.hosted = hostedRemote
            model = AccountCoordinator(database: db, sessions: AccountSessionStore(items: items), profileKeys: KeychainStore(secItems: items),
                                       transport: remote, apple: apple, defaults: defaults, hostedMembership: HostedCloudMembershipStore(items: items),
                                       hostedTransport: { _ in hostedRemote }, serverChoice: { [clock] in clock.serverChoice },
                                       now: { [clock] in clock.date })
        }
    }
}
