import XCTest
import GRDB
import UIKit
@testable import Recap

/// A fake of the server's K4 routes with the same refusals: other sessions and connections need fresh proof,
/// and `GET /v1/me` returns the events this session has not acknowledged.
final class FakeDevicesServer: AccountTransport, AccountDevicesTransport {
    var sessionList: [AccountSessionInfo] = []
    var connectionList: [AccountConnection] = []
    var eventList: [AccountEvent] = []
    var deletion = AccountDeletionState(requestedAt: nil, scheduledFor: nil, reason: nil)
    var proofFresh = false
    var proofError: Error?
    var failAcks = false
    var failure: Error?
    var seen: Int64 = 0
    var calls: [String] = []
    var ackedUpTo: [Int64] = []
    var proofBodies: [AppleProofBody] = []
    var ended: [String] = []

    func nonce() async throws -> AppleNonce { throw AccountError.unavailable }
    func signIn(_ body: AppleSignInBody) async throws -> AppleSignInReply { throw AccountError.unavailable }
    func endSession(token: String) async throws { ended.append(token) }

    func overview(token: String) async throws -> AccountOverview {
        calls.append("overview"); if let failure { throw failure }
        return AccountOverview(accountId: "fixture-account", writer: true, deletion: deletion, events: eventList.filter { $0.id > seen })
    }
    func acknowledgeEvents(upTo: Int64, token: String) async throws {
        calls.append("ack \(upTo)"); if failAcks { throw URLError(.notConnectedToInternet) }
        seen = max(seen, min(upTo, eventList.map(\.id).max() ?? 0)); ackedUpTo.append(upTo)
    }
    func sessions(token: String) async throws -> [AccountSessionInfo] {
        calls.append("sessions"); if let failure { throw failure }; return sessionList
    }
    func endOtherSession(id: String, token: String) async throws {
        calls.append("end " + id); if let failure { throw failure }
        guard proofFresh else { throw AccountCallError.proofNeeded }
        guard sessionList.contains(where: { $0.id == id }) else { throw AccountCallError.notFound }
        sessionList.removeAll { $0.id == id }
    }
    func connections(token: String) async throws -> [AccountConnection] {
        calls.append("connections"); if let failure { throw failure }; return connectionList
    }
    func revokeConnection(id: String, token: String) async throws {
        calls.append("revoke " + id)
        guard proofFresh else { throw AccountCallError.proofNeeded }
        guard connectionList.contains(where: { $0.id == id }) else { throw AccountCallError.notFound }
        connectionList.removeAll { $0.id == id }
    }
    func proofNonce(token: String) async throws -> AppleNonce { calls.append("nonce"); return AppleNonce(nonce: "proof-nonce", expiresAt: 9_999_999_999_999) }
    func proveWithApple(_ body: AppleProofBody, token: String) async throws {
        calls.append("prove"); if let proofError { throw proofError }
        proofBodies.append(body); proofFresh = true
    }
}

func k4ms(_ iso: String) -> Int64 { Int64(ISO8601DateFormatter().date(from: iso)!.timeIntervalSince1970 * 1000) }

final class AccountDevicesTests: XCTestCase {
    static let text = AccountDeviceText(locale: Locale(identifier: "en_US"), timeZone: TimeZone(identifier: "UTC")!)
    static let here = AccountSessionInfo(id: "11111111-1111-4111-8111-111111111111", deviceLabel: "iPhone Duo", method: "apple",
        createdAt: k4ms("2026-11-12T08:00:00Z"), lastUsedAt: k4ms("2026-11-12T09:00:00Z"), current: true, writer: true)
    static let pro = AccountSessionInfo(id: "22222222-2222-4222-8222-222222222222", deviceLabel: "iPhone 17 Pro Max", method: "passkey",
        createdAt: k4ms("2026-11-03T12:00:00Z"), lastUsedAt: k4ms("2026-11-09T12:00:00Z"), current: false, writer: false)
    static let sixteen = AccountSessionInfo(id: "33333333-3333-4333-8333-333333333333", deviceLabel: "iPhone 16", method: "apple",
        createdAt: k4ms("2026-08-20T12:00:00Z"), lastUsedAt: k4ms("2026-10-02T12:00:00Z"), current: false, writer: false)
    static let claude = AccountConnection(id: "44444444-4444-4444-8444-444444444444", clientName: "Claude", scope: "recap",
        createdAt: k4ms("2026-11-05T12:00:00Z"), lastUsedAt: k4ms("2026-11-11T12:00:00Z"))
    static func event(_ id: Int64, _ kind: String, label: String = "iPhone 17 Pro Max", method: String? = nil) -> AccountEvent {
        AccountEvent(id: id, kind: kind, at: k4ms("2026-11-12T10:00:00Z"), deviceLabel: label, method: method)
    }
    static let saved = AccountSession(token: "fixture-saved", accountID: "fixture-account", appleUser: "fixture-sub", created: false)

    final class Box { var signedOut: [String] = [] }
    @MainActor struct Fixture {
        let db: RecapDatabase
        let server = FakeDevicesServer()
        let apple = FakeAccountApple()
        let box = Box()
        let model: AccountDevicesModel
        init(db: RecapDatabase? = nil, withProfile: Bool = false) throws {
            let db = try db ?? RecapDatabase(path: ":memory:")
            self.db = db
            if withProfile {
                try db.queue.write { try $0.execute(sql: "INSERT INTO profile(id,uid,display_name,color,created_at,account_id) VALUES(1,?,?,?,?,?)",
                    arguments: [String(repeating: "a", count: 32), "Mark", "Cyan", 1, "fixture-account"]) }
            }
            server.sessionList = [AccountDevicesTests.here, AccountDevicesTests.pro, AccountDevicesTests.sixteen]
            server.connectionList = [AccountDevicesTests.claude]
            let box = box
            model = AccountDevicesModel(database: db, token: { "fixture-saved" }, transport: server, apple: apple,
                                        text: AccountDevicesTests.text, signedOut: { box.signedOut.append($0) })
        }
        /// A second launch on the same database and server.
        @MainActor func relaunch() -> AccountDevicesModel {
            let box = box
            return AccountDevicesModel(database: db, token: { "fixture-saved" }, transport: server, apple: apple,
                                       text: AccountDevicesTests.text, signedOut: { box.signedOut.append($0) })
        }
    }

    // MARK: Transport: exact routes and shapes, copied from the server code and its tests

    func testTransportUsesTheServerRoutesBodiesAndErrorCodes() async throws {
        let http = FakeAccountHTTP()
        let transport = RecapAccountTransport(baseURL: URL(string: "https://recap.example")!, http: http)
        let id = AccountDevicesTests.pro.id
        http.responses = [
            (200, #"{"sessions":[{"id":"\#(id)","deviceLabel":"iPhone 17","method":"passkey","createdAt":5,"lastUsedAt":6,"current":false,"writer":true}]}"#),
            (200, #"{"accountId":"a","epoch":"e1","writer":false,"methods":{"apple":true,"passkeys":2},"deletion":{"requestedAt":null,"scheduledFor":null,"reason":null},"events":[{"id":7,"kind":"session-started","at":9,"deviceLabel":"iPhone 16","method":"apple"},{"id":8,"kind":"writer-claimed","at":10,"deviceLabel":"","method":null}]}"#),
            (204, ""),
            (204, ""),
            (200, #"{"connections":[{"id":"\#(AccountDevicesTests.claude.id)","clientName":"Claude","scope":"recap","createdAt":1,"lastUsedAt":2}]}"#),
            (204, ""),
            (200, #"{"nonce":"n","expiresAt":42}"#),
            (204, "")
        ]
        let sessions = try await transport.sessions(token: "tok")
        XCTAssertEqual(sessions, [AccountSessionInfo(id: id, deviceLabel: "iPhone 17", method: "passkey", createdAt: 5, lastUsedAt: 6, current: false, writer: true)])
        let overview = try await transport.overview(token: "tok")
        XCTAssertEqual(overview.events.map(\.id), [7, 8]); XCTAssertEqual(overview.events[0].method, "apple"); XCTAssertNil(overview.events[1].method)
        XCTAssertNil(overview.deletion.requestedAt)
        try await transport.acknowledgeEvents(upTo: 8, token: "tok")
        try await transport.endOtherSession(id: id, token: "tok")
        let connections = try await transport.connections(token: "tok")
        XCTAssertEqual(connections.map(\.clientName), ["Claude"])
        try await transport.revokeConnection(id: AccountDevicesTests.claude.id, token: "tok")
        let nonce = try await transport.proofNonce(token: "tok")
        XCTAssertEqual(nonce.nonce, "n")
        try await transport.proveWithApple(AppleProofBody(identityToken: "jwt", nonce: "n", user: "sub"), token: "tok")

        let seen = http.requests.map { "\($0.httpMethod ?? "") \($0.url!.path)" }
        XCTAssertEqual(seen, ["GET /v1/me/sessions", "GET /v1/me", "POST /v1/me/events/ack", "DELETE /v1/me/sessions/\(id)",
                              "GET /v1/me/connections", "DELETE /v1/me/connections/\(AccountDevicesTests.claude.id)",
                              "POST /v1/me/proof/apple/nonce", "POST /v1/me/proof/apple"])
        XCTAssertTrue(http.requests.allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == "Bearer tok" })
        XCTAssertEqual(try JSONSerialization.jsonObject(with: http.requests[2].httpBody!) as? [String: Int], ["upTo": 8])
        XCTAssertEqual(try JSONSerialization.jsonObject(with: http.requests[7].httpBody!) as? [String: String],
                       ["identityToken": "jwt", "nonce": "n", "user": "sub"])

        func failure(_ status: Int, _ body: String, _ call: () async throws -> Void) async -> AccountCallError? {
            http.responses = [(status, body)]
            do { try await call() } catch { return error as? AccountCallError }
            return nil
        }
        let proofNeeded = await failure(403, #"{"error":"proof-needed"}"#) { try await transport.endOtherSession(id: id, token: "t") }
        XCTAssertEqual(proofNeeded, .proofNeeded)
        let refused = await failure(403, #"{"error":"apple-refused"}"#) { try await transport.proveWithApple(AppleProofBody(identityToken: "a", nonce: "b", user: "c"), token: "t") }
        XCTAssertEqual(refused, .proofRefused)
        let out = await failure(401, #"{"error":"signed-out"}"#) { _ = try await transport.overview(token: "t") }
        XCTAssertEqual(out, .signedOut)
        let missing = await failure(404, #"{"error":"not-found"}"#) { try await transport.revokeConnection(id: id, token: "t") }
        XCTAssertEqual(missing, .notFound)
        let down = await failure(503, "", { _ = try await transport.sessions(token: "t") })
        XCTAssertEqual(down, .unavailable)
        // A server-supplied id that is not a UUID never reaches a path.
        let before = http.requests.count
        let bad = await failure(204, "", { try await transport.endOtherSession(id: "../../me", token: "t") })
        XCTAssertEqual(bad, .notFound); XCTAssertEqual(http.requests.count, before)
    }

    // MARK: Sessions list

    @MainActor func testListMarksThisIPhoneAndWordsEachRow() async throws {
        let f = try Fixture()
        await f.model.load()
        XCTAssertEqual(f.model.devices.map(\.id), [AccountDevicesTests.here.id, AccountDevicesTests.pro.id, AccountDevicesTests.sixteen.id])
        XCTAssertEqual(f.model.devices.filter(\.current).map(\.deviceLabel), ["iPhone Duo"])
        XCTAssertEqual(AccountDevicesTests.text.lines(for: AccountDevicesTests.here), ["Active now, signed in with Apple", "Backs up your recaps"])
        XCTAssertEqual(AccountDevicesTests.text.lines(for: AccountDevicesTests.pro), ["Last used Nov 9", "Signed in Nov 3 with a passkey"])
        XCTAssertEqual(AccountDevicesTests.text.lines(for: AccountDevicesTests.sixteen), ["Last used Oct 2", "Signed in Aug 20 with Apple"])
        XCTAssertEqual(f.model.connections.map(\.clientName), ["Claude"])
        XCTAssertEqual(AccountDevicesTests.text.lines(for: AccountDevicesTests.claude), ["Connected Nov 5", "Last used Nov 11"])
    }

    // MARK: Ending another session needs fresh proof

    @MainActor func testEndingAnotherSessionAsksForProofOnlyAfterTheServerDemandsItThenRetriesOnce() async throws {
        let f = try Fixture(); await f.model.load()
        await f.model.request(.endSession(AccountDevicesTests.pro))
        XCTAssertEqual(f.model.proofFor, .endSession(AccountDevicesTests.pro))
        XCTAssertEqual(f.apple.authorizations, 0, "Apple is not asked until the person confirms")
        XCTAssertEqual(f.model.devices.count, 3)
        f.server.calls = []
        await f.model.confirmProof(anchor: UIWindow())
        XCTAssertEqual(f.server.calls, ["nonce", "prove", "end " + AccountDevicesTests.pro.id])
        XCTAssertEqual(f.apple.nonces, ["proof-nonce"])
        XCTAssertEqual(f.server.proofBodies, [AppleProofBody(identityToken: "fixture-identity", nonce: "proof-nonce", user: "fixture-sub")])
        XCTAssertEqual(f.model.devices.map(\.deviceLabel), ["iPhone Duo", "iPhone 16"])
        XCTAssertNil(f.model.proofFor)
        XCTAssertEqual(f.model.notice, "iPhone 17 Pro Max is signed out. It no longer reads your backup.")
        // Proof is fresh for five minutes: the next one asks for nothing.
        await f.model.request(.endSession(AccountDevicesTests.sixteen))
        XCTAssertNil(f.model.proofFor); XCTAssertEqual(f.apple.authorizations, 1)
        XCTAssertEqual(f.model.devices.map(\.deviceLabel), ["iPhone Duo"])
    }
    @MainActor func testCancelledOrRefusedProofEndsNothing() async throws {
        let f = try Fixture(); await f.model.load()
        await f.model.request(.endSession(AccountDevicesTests.pro))
        f.apple.error = AccountError.cancelled
        await f.model.confirmProof(anchor: UIWindow())
        XCTAssertEqual(f.model.devices.count, 3); XCTAssertNil(f.model.proofMessage); XCTAssertFalse(f.server.calls.contains("prove"))
        f.apple.error = nil; f.server.proofError = AccountCallError.proofRefused
        await f.model.confirmProof(anchor: UIWindow())
        XCTAssertEqual(f.model.devices.count, 3)
        XCTAssertEqual(f.model.proofMessage, "That Apple Account isn’t the one signed in to Recap. Nothing changed.")
        XCTAssertFalse(f.server.proofFresh)
    }

    // MARK: Claude connections

    @MainActor func testRevokingAClaudeConnectionNeedsFreshProofAndRemovesTheRow() async throws {
        let f = try Fixture(); await f.model.load()
        await f.model.request(.revokeConnection(AccountDevicesTests.claude))
        XCTAssertEqual(f.model.proofFor, .revokeConnection(AccountDevicesTests.claude))
        XCTAssertEqual(f.model.connections.count, 1)
        await f.model.confirmProof(anchor: UIWindow())
        XCTAssertEqual(f.model.connections, [])
        XCTAssertEqual(f.server.connectionList, [])
        XCTAssertEqual(f.model.notice, "Claude is disconnected. It can no longer read or change your recaps.")
    }
    @MainActor func testSomethingAlreadyGoneReloadsInsteadOfFailing() async throws {
        let f = try Fixture(); await f.model.load(); f.server.proofFresh = true
        f.server.connectionList = []   // revoked elsewhere meanwhile
        await f.model.request(.revokeConnection(AccountDevicesTests.claude))
        XCTAssertEqual(f.model.connections, []); XCTAssertNil(f.model.failure)
    }

    // MARK: Events: each shows once and is acknowledged

    @MainActor func testEachEventShowsOnceAndIsAcknowledgedInOrder() async throws {
        let f = try Fixture(withProfile: true)
        f.server.eventList = [AccountDevicesTests.event(5, "passkey-added"), AccountDevicesTests.event(6, "session-started", label: "iPhone 16", method: "passkey")]
        await f.model.refreshEvents()
        XCTAssertEqual(f.model.events.map(\.id), [5, 6])
        let first = AccountDevicesTests.text.banner(for: f.model.events[0])
        XCTAssertEqual(first.title, "A passkey was added")
        XCTAssertEqual(first.detail, "Nov 12 from iPhone 17 Pro Max. If it wasn’t you, review your passkeys.")
        let second = AccountDevicesTests.text.banner(for: f.model.events[1])
        XCTAssertEqual(second.title, "Recap was signed in on iPhone 16")
        XCTAssertEqual(second.detail, "Nov 12, with a passkey. If it wasn’t you, sign it out."); XCTAssertTrue(second.opensIPhones)
        await f.model.dismiss(f.model.events[0])
        XCTAssertEqual(f.server.ackedUpTo, [5], "OK acknowledges only the event shown")
        XCTAssertEqual(f.model.events.map(\.id), [6])
        await f.model.refreshEvents()
        XCTAssertEqual(f.model.events.map(\.id), [6], "the acknowledged event never comes back")
        await f.model.dismiss(f.model.events[0])
        XCTAssertEqual(f.server.ackedUpTo, [5, 6]); XCTAssertEqual(f.model.events, [])
        let again = f.relaunch(); await again.refreshEvents()
        XCTAssertEqual(again.events, [])
        let stored = try await f.db.queue.read { try Int64.fetchOne($0, sql: "SELECT events_seen FROM profile WHERE id=1") }
        XCTAssertEqual(stored, 6)
    }
    @MainActor func testAcknowledgementLostOnTheWireIsNotShownAgainAndIsRetried() async throws {
        let f = try Fixture(withProfile: true)
        f.server.eventList = [AccountDevicesTests.event(5, "passkey-added")]
        await f.model.refreshEvents()
        f.server.failAcks = true
        await f.model.dismiss(f.model.events[0])
        XCTAssertEqual(f.server.seen, 0); XCTAssertEqual(f.model.events, [])
        let relaunched = f.relaunch(); await relaunched.refreshEvents()   // the server still lists it; the iPhone remembers
        XCTAssertEqual(relaunched.events, [])
        f.server.failAcks = false
        await relaunched.refreshEvents()
        XCTAssertEqual(f.server.seen, 5, "the missed acknowledgement is sent on the next refresh")
    }
    @MainActor func testDeletionRequestIsTheStateBannerAndItsEventIsAcknowledgedWithoutASecondBanner() async throws {
        let f = try Fixture()
        f.server.deletion = AccountDeletionState(requestedAt: k4ms("2026-11-12T10:00:00Z"), scheduledFor: k4ms("2026-11-19T10:00:00Z"), reason: "requested")
        f.server.eventList = [AccountDevicesTests.event(3, "deletion-requested", label: "iPhone Duo"), AccountDevicesTests.event(4, "passkey-added"),
                              AccountDevicesTests.event(5, "deletion-requested", label: "iPhone Duo")]
        await f.model.refreshEvents()
        XCTAssertEqual(f.model.events.map(\.id), [4])
        XCTAssertEqual(f.server.ackedUpTo, [3], "a quiet event before the first banner is acknowledged; one after it waits")
        XCTAssertEqual(AccountDevicesTests.text.deletionBanner(f.model.deletion!)?.title, "Account deletion requested")
        XCTAssertEqual(AccountDevicesTests.text.deletionBanner(f.model.deletion!)?.detail, "Recap’s server deletes your account and backup on Nov 19.")
        await f.model.dismiss(f.model.events[0])
        XCTAssertEqual(f.server.ackedUpTo, [3, 4, 5]); XCTAssertEqual(f.model.events, [])
        XCTAssertNil(AccountDevicesTests.text.deletionBanner(AccountDeletionState(requestedAt: nil, scheduledFor: nil, reason: nil)))
    }
    @MainActor func testEveryServerEventKindHasItsOwnWordsAndAnUnknownOneStillShowsAndAcknowledges() async throws {
        let kinds = ["passkey-added", "passkey-removed", "apple-linked", "session-started", "session-ended", "writer-claimed",
                     "deletion-cancelled", "recovery-code-replaced"]   // server/recap_server/migrations/001_server_schema.sql
        var titles = Set<String>()
        for (i, kind) in kinds.enumerated() {
            let banner = AccountDevicesTests.text.banner(for: AccountDevicesTests.event(Int64(i + 1), kind))
            XCTAssertNotEqual(banner.title, "Something changed on your account", kind); titles.insert(banner.title)
        }
        XCTAssertEqual(titles.count, kinds.count)
        let f = try Fixture()
        f.server.eventList = [AccountDevicesTests.event(9, "from-a-newer-server", label: "")]
        await f.model.refreshEvents()
        XCTAssertEqual(AccountDevicesTests.text.banner(for: f.model.events[0]).title, "Something changed on your account")
        XCTAssertEqual(AccountDevicesTests.text.banner(for: f.model.events[0]).detail, "Nov 12.")
        await f.model.dismiss(f.model.events[0]); XCTAssertEqual(f.server.ackedUpTo, [9])
    }
    @MainActor func testOfflineRefreshKeepsWhatIsOnScreen() async throws {
        let f = try Fixture(); f.server.eventList = [AccountDevicesTests.event(5, "passkey-added")]
        await f.model.refreshEvents()
        f.server.failure = URLError(.notConnectedToInternet)
        await f.model.refreshEvents()
        XCTAssertEqual(f.model.events.map(\.id), [5]); XCTAssertEqual(f.box.signedOut, [])
    }

    // MARK: The session ended elsewhere

    @MainActor func testServerEndedSessionClearsTheLocalSessionAndKeepsLocalData() async throws {
        let db = try RecapDatabase(path: ":memory:"), items = FakeArchiveSecItems(), server = FakeDevicesServer()
        let store = AccountSessionStore(items: items); try store.save(AccountDevicesTests.saved)
        let account = AccountCoordinator(database: db, sessions: store, profileKeys: KeychainStore(secItems: items), transport: server,
                                         apple: FakeAccountApple(), defaults: UserDefaults(suiteName: "k4-" + UUID().uuidString)!)
        try await db.queue.write { try $0.execute(sql: "INSERT INTO segment(start_time) VALUES(1)") }
        let devices = try XCTUnwrap(account.devices)
        server.eventList = [AccountDevicesTests.event(5, "passkey-added")]
        await devices.refreshEvents(); XCTAssertEqual(devices.events.count, 1)
        server.failure = AccountCallError.signedOut
        await devices.refreshEvents()
        XCTAssertNil(account.session); XCTAssertNil(try store.read())
        XCTAssertEqual(account.message, "Recap is signed out on this iPhone. Sign in to keep backing up.")
        XCTAssertEqual(devices.events, [], "a signed-out iPhone shows no account banners")
        let rows = try await db.queue.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM segment") }; XCTAssertEqual(rows, 1)
    }
    @MainActor func testALateSignedOutForAnOlderTokenDoesNotClearANewerSession() async throws {
        let db = try RecapDatabase(path: ":memory:"), items = FakeArchiveSecItems()
        let store = AccountSessionStore(items: items); try store.save(AccountDevicesTests.saved)
        let account = AccountCoordinator(database: db, sessions: store, profileKeys: KeychainStore(secItems: items), transport: FakeDevicesServer(),
                                         apple: FakeAccountApple(), defaults: UserDefaults(suiteName: "k4-" + UUID().uuidString)!)
        account.serverEndedSession(token: "an-older-token")
        XCTAssertEqual(account.session, AccountDevicesTests.saved)
    }

    // MARK: The offer after a writer claim

    @MainActor func testOfferAfterClaimSignsOutEveryOtherIPhoneAfterOneProofAndKeepsThisOne() async throws {
        let f = try Fixture()
        await f.model.presentClaimOffer()
        XCTAssertTrue(f.model.claimOfferVisible)
        XCTAssertEqual(f.model.otherDevices.map(\.deviceLabel), ["iPhone 17 Pro Max", "iPhone 16"])
        await f.model.request(.signOutOthers)   // proof older than five minutes
        XCTAssertEqual(f.model.proofFor, .signOutOthers); XCTAssertEqual(f.model.devices.count, 3)
        await f.model.confirmProof(anchor: UIWindow())
        XCTAssertEqual(f.model.devices.map(\.id), [AccountDevicesTests.here.id])
        XCTAssertEqual(f.server.sessionList.map(\.id), [AccountDevicesTests.here.id])
        XCTAssertFalse(f.model.claimOfferVisible)
        XCTAssertEqual(f.apple.authorizations, 1)
        XCTAssertTrue(f.server.ended.isEmpty, "this iPhone's own session is never ended by the offer")
    }
    @MainActor func testOfferWithinFiveMinutesOfTheClaimNeedsNoSecondProof() async throws {
        let f = try Fixture(); f.server.proofFresh = true
        await f.model.presentClaimOffer(); await f.model.request(.signOutOthers)
        XCTAssertEqual(f.apple.authorizations, 0); XCTAssertEqual(f.model.devices.count, 1)
    }
    @MainActor func testNoOfferWhenThisIsTheOnlyIPhoneAndNotNowKeepsEveryone() async throws {
        let alone = try Fixture(); alone.server.sessionList = [AccountDevicesTests.here]
        await alone.model.presentClaimOffer(); XCTAssertFalse(alone.model.claimOfferVisible)
        let f = try Fixture(); await f.model.presentClaimOffer(); f.model.declineClaimOffer()
        XCTAssertFalse(f.model.claimOfferVisible); XCTAssertEqual(f.server.sessionList.count, 3)
        XCTAssertFalse(f.server.calls.contains { $0.hasPrefix("end ") })
    }

    // MARK: Sign out empties the lists

    @MainActor func testSigningOutHereDropsEveryListAndBanner() async throws {
        let db = try RecapDatabase(path: ":memory:"), items = FakeArchiveSecItems(), server = FakeDevicesServer()
        let store = AccountSessionStore(items: items); try store.save(AccountDevicesTests.saved)
        let account = AccountCoordinator(database: db, sessions: store, profileKeys: KeychainStore(secItems: items), transport: server,
                                         apple: FakeAccountApple(), defaults: UserDefaults(suiteName: "k4-" + UUID().uuidString)!)
        server.sessionList = [AccountDevicesTests.here, AccountDevicesTests.pro]; server.eventList = [AccountDevicesTests.event(5, "passkey-added")]
        let devices = try XCTUnwrap(account.devices)
        await devices.load(); await devices.refreshEvents()
        await account.signOut()
        XCTAssertEqual(devices.devices, []); XCTAssertEqual(devices.events, []); XCTAssertEqual(devices.connections, [])
        XCTAssertEqual(server.ended, ["fixture-saved"])
    }
}
