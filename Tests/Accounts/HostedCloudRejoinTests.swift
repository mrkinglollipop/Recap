import Foundation
import UIKit
@testable import Recap
import XCTest

@MainActor final class HostedCloudRejoinTests: XCTestCase {
    private let info: [String: Any] = [
        "RecapHostedURL": "https://cloud.example.com",
        "RecapHostedProcessingDisclosure": "Synthetic disclosure for this test.",
        "RecapSignInWithApple": true
    ]

    func testTurningBackOnWithASessionUsesNoAppleAndStartsAfterNow() async throws {
        let configuration = try XCTUnwrap(HostedCloudConfiguration(info: info))
        let saved = session(configuration, token: "fixture-session")
        let original = membership(configuration, token: "fixture-session")
        let f = try Fixture(configuration: configuration, session: saved, membership: original)
        f.http.statuses = [200]
        f.clock.date = Date(timeIntervalSince1970: 50)

        let result = try await f.model.turnOnHosted(anchor: UIWindow(), configuration: configuration)

        XCTAssertTrue(result.active)
        XCTAssertEqual(result.joinedAt, 50_000, "Turning on starts hosted processing now, so older recordings stay off it.")
        XCTAssertEqual(result.session.token, "fixture-session")
        XCTAssertEqual(f.apple.authorizations, 0, "A saved session signs in without opening Apple again.")
        XCTAssertTrue(f.hosted.bodies.isEmpty, "No invitation is spent.")
        XCTAssertEqual(f.hosted.overviews, ["fixture-session"])
        XCTAssertTrue(f.hosted.claims.isEmpty)
        XCTAssertEqual(f.http.requests.map(\.url?.path), ["/v1/hosted/usage"])
        XCTAssertEqual(f.http.requests.first?.value(forHTTPHeaderField: "Authorization"), "Bearer fixture-session")
        XCTAssertEqual(try f.memberships.read(), result)
        XCTAssertTrue(f.ordinary.bodies.isEmpty)
        XCTAssertTrue(f.ordinary.ended.isEmpty)
        XCTAssertNil(result.authorizedSession(configuration: configuration, startedAt: 2_000, isPrivate: false, onDeviceOnly: false),
                     "A recording begun while Recap Cloud was off stays off it.")
        XCTAssertEqual(result.authorizedSession(configuration: configuration, startedAt: 50_001, isPrivate: false,
                                                onDeviceOnly: false)?.accountID, "fixture-account")
    }

    func testTurningBackOnSignsInOnTheHostedServerOnlyWhenTheSessionIsGone() async throws {
        let configuration = try XCTUnwrap(HostedCloudConfiguration(info: info))
        let original = membership(configuration, token: "old-token")
        let f = try Fixture(configuration: configuration, membership: original)
        f.http.statuses = [200]
        f.clock.date = Date(timeIntervalSince1970: 70)

        let result = try await f.model.turnOnHosted(anchor: UIWindow(), configuration: configuration)

        XCTAssertEqual(f.apple.authorizations, 1)
        XCTAssertEqual(f.hosted.bodies.count, 1)
        XCTAssertNil(f.hosted.bodies.first?.inviteCode, "Rejoining does not present another invitation code.")
        XCTAssertEqual(f.hosted.bodies.first?.nonce, "fixture-raw-nonce")
        XCTAssertEqual(f.hosted.overviews, ["fixture-session"])
        XCTAssertEqual(f.http.requests.first?.value(forHTTPHeaderField: "Authorization"), "Bearer fixture-session")
        XCTAssertTrue(result.active)
        XCTAssertEqual(result.joinedAt, 70_000)
        XCTAssertEqual(result.session.token, "fixture-session")
        XCTAssertEqual(try f.sessionStore.read()?.accountID, "fixture-account")
        XCTAssertEqual(try f.sessionStore.read()?.issuingOrigin, configuration.origin)
        XCTAssertTrue(f.ordinary.bodies.isEmpty)
        XCTAssertTrue(f.ordinary.ended.isEmpty)
    }

    func testTurningBackOnNeedsANewInvitationWhenTheAccountIsNoLongerEnrolled() async throws {
        let configuration = try XCTUnwrap(HostedCloudConfiguration(info: info))
        let original = membership(configuration, token: "fixture-session")
        let f = try Fixture(configuration: configuration, session: session(configuration, token: "fixture-session"),
                            membership: original)
        f.http.statuses = [404]

        do {
            _ = try await f.model.turnOnHosted(anchor: UIWindow(), configuration: configuration)
            XCTFail("An unenrolled account must not turn hosted processing back on.")
        } catch let failure as HostedCloudRejoinFailure {
            XCTAssertEqual(failure, .notEnrolled)
        }

        XCTAssertEqual(try f.memberships.read(), original)
        XCTAssertFalse(try XCTUnwrap(try f.memberships.read()).active)
        XCTAssertTrue(f.hosted.overviews.isEmpty, "Writer checks wait until enrollment is confirmed.")
        XCTAssertTrue(f.hosted.claims.isEmpty)
        XCTAssertEqual(f.apple.authorizations, 0)
    }

    func testTurningBackOnClaimsWriterWithFreshProofWhenThisPhoneIsNotMain() async throws {
        let configuration = try XCTUnwrap(HostedCloudConfiguration(info: info))
        let f = try Fixture(configuration: configuration, session: session(configuration, token: "fixture-session"),
                            membership: membership(configuration, token: "fixture-session"))
        f.hosted.writer = false
        f.http.statuses = [200]
        f.clock.date = Date(timeIntervalSince1970: 60)

        let result = try await f.model.turnOnHosted(anchor: UIWindow(), configuration: configuration)

        XCTAssertEqual(f.apple.authorizations, 1, "Only the fresh writer proof is needed when the session exists.")
        XCTAssertEqual(f.hosted.overviews, ["fixture-session"])
        XCTAssertEqual(f.hosted.proofs, [AppleProofBody(identityToken: "fixture-identity", nonce: "fixture-proof-nonce",
                                                        user: "fixture-sub")])
        XCTAssertEqual(f.hosted.claims, ["fixture-session"])
        XCTAssertTrue(result.active)
    }

    func testTurningBackOnKeepsHostedProcessingOffWhenAppleIsCancelled() async throws {
        let configuration = try XCTUnwrap(HostedCloudConfiguration(info: info))
        let signedOut = membership(configuration, token: "old-token")
        let first = try Fixture(configuration: configuration, membership: signedOut)
        first.apple.error = AccountError.cancelled
        do {
            _ = try await first.model.turnOnHosted(anchor: UIWindow(), configuration: configuration)
            XCTFail("Cancelling Apple sign-in must not turn on hosted processing.")
        } catch let failure as HostedCloudRejoinFailure {
            XCTAssertEqual(failure, .cancelled)
        }
        XCTAssertEqual(try first.memberships.read(), signedOut)
        XCTAssertTrue(first.http.requests.isEmpty)
        XCTAssertTrue(first.hosted.overviews.isEmpty)
        XCTAssertNil(try first.sessionStore.read())

        let notWriter = try Fixture(configuration: configuration, session: session(configuration, token: "fixture-session"),
                                    membership: membership(configuration, token: "fixture-session"))
        notWriter.hosted.writer = false
        notWriter.apple.error = AccountError.cancelled
        notWriter.http.statuses = [200]
        do {
            _ = try await notWriter.model.turnOnHosted(anchor: UIWindow(), configuration: configuration)
            XCTFail("Cancelling the writer proof must not turn on hosted processing.")
        } catch let failure as HostedCloudRejoinFailure {
            XCTAssertEqual(failure, .cancelled)
        }
        XCTAssertEqual(notWriter.hosted.overviews, ["fixture-session"])
        XCTAssertTrue(notWriter.hosted.proofs.isEmpty)
        XCTAssertTrue(notWriter.hosted.claims.isEmpty)
        XCTAssertFalse(try XCTUnwrap(try notWriter.memberships.read()).active)
    }

    func testAServerEndedSessionSignsInAgainOnTheHostedServer() async throws {
        let configuration = try XCTUnwrap(HostedCloudConfiguration(info: info))
        let f = try Fixture(configuration: configuration, session: session(configuration, token: "stale-token"),
                            membership: membership(configuration, token: "stale-token"))
        f.http.statuses = [401, 200]
        f.clock.date = Date(timeIntervalSince1970: 80)

        let result = try await f.model.turnOnHosted(anchor: UIWindow(), configuration: configuration)

        XCTAssertEqual(f.apple.authorizations, 1)
        XCTAssertEqual(f.hosted.bodies.count, 1)
        XCTAssertEqual(f.http.requests.map { $0.value(forHTTPHeaderField: "Authorization") },
                       ["Bearer stale-token", "Bearer fixture-session"])
        XCTAssertEqual(result.session.token, "fixture-session")
        XCTAssertTrue(result.active)
    }

    func testTurnOnInvitationAppearsOnlyForAnInactiveEnrollment() async throws {
        let configuration = try XCTUnwrap(HostedCloudConfiguration(info: info))
        let fixture = try AccountTests.Fixture()
        let store = HostedCloudMembershipStore(items: fixture.items)
        let cloud = HostedCloudModel(configuration: configuration, store: store, account: fixture.model)
        XCTAssertNil(cloud.turnOnInvitation(), "Nothing to turn on before enrollment.")
        try store.save(membership(configuration, token: "fixture-session", active: true))
        cloud.reload()
        XCTAssertNil(cloud.turnOnInvitation(), "An active member does not see the turn-on screen.")
        try store.leave()
        cloud.reload()
        XCTAssertNotNil(cloud.turnOnInvitation())
    }

    private func session(_ configuration: HostedCloudConfiguration, token: String) -> AccountSession {
        AccountSession(token: token, accountID: "fixture-account", appleUser: "fixture-sub", created: false,
                       issuingOrigin: configuration.origin)
    }

    private func membership(_ configuration: HostedCloudConfiguration, token: String, active: Bool = false,
                            joinedAt: Int64 = 1000) -> HostedCloudMembership {
        HostedCloudMembership(origin: configuration.origin, session: session(configuration, token: token),
                              joinedAt: joinedAt, active: active)
    }

    @MainActor private final class Fixture {
        let sessionStore: AccountSessionStore
        let memberships: HostedCloudMembershipStore
        let ordinary: FakeAccountTransport
        let hosted: FakeHostedWriterTransport
        let apple: FakeAccountApple
        let http: RejoinHTTP
        let clock: RejoinClock
        let model: AccountCoordinator

        init(configuration: HostedCloudConfiguration, session: AccountSession? = nil,
             membership: HostedCloudMembership? = nil) throws {
            let items = FakeArchiveSecItems()
            let sessionStore = AccountSessionStore(items: items)
            let memberships = HostedCloudMembershipStore(items: items)
            let ordinary = FakeAccountTransport(), hosted = FakeHostedWriterTransport(), apple = FakeAccountApple()
            let http = RejoinHTTP(), clock = RejoinClock()
            if let session { try sessionStore.save(session) }
            if let membership { try memberships.save(membership) }
            self.sessionStore = sessionStore
            self.memberships = memberships
            self.ordinary = ordinary
            self.hosted = hosted
            self.apple = apple
            self.http = http
            self.clock = clock
            self.model = AccountCoordinator(database: try RecapDatabase(path: ":memory:"), sessions: sessionStore,
                                           profileKeys: KeychainStore(secItems: items), transport: ordinary, apple: apple,
                                           defaults: UserDefaults(suiteName: "rejoin-" + UUID().uuidString)!,
                                           hostedMembership: memberships, hostedTransport: { _ in hosted },
                                           hostedUsage: HostedCloudUsageClient(http: http), now: { clock.date })
        }
    }
}

final class RejoinClock {
    var date = Date(timeIntervalSince1970: 10)
}

final class RejoinHTTP: AccountHTTPTransport {
    var statuses: [Int] = []
    var requests: [URLRequest] = []
    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        requests.append(request)
        let status = statuses.removeFirst()
        return (Data("{}".utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }
}
