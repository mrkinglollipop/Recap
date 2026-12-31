import XCTest
import UIKit
import Security
import GRDB
@testable import Recap

@MainActor final class DeletionTrace { var calls: [String] = [] }
@MainActor final class FakeDeletionServer: AccountDeletionServer {
    let trace: DeletionTrace
    var offline = false
    var requestFails = false
    var proved = false
    var nonces = 0
    var requests: [AppleSignInBody?] = []
    /// `methods.apple` on `GET /v1/me`; with none linked the server requests deletion on fresh proof alone.
    var appleLinked = true
    var passkeyRefused = false
    var passkeys = 1
    var endedTokens: [String] = []
    var cancelled = false
    var requestReply = AccountDeletionState(requestedAt: 1_000, scheduledFor: 604_801_000, reason: "requested")
    var state = AccountDeletionState(requestedAt: nil, scheduledFor: nil, reason: nil)
    init(_ trace: DeletionTrace) { self.trace = trace }
    func status(token: String) async throws -> AccountDeletionStatus {
        trace.calls.append("status")
        if offline { throw URLError(.notConnectedToInternet) }
        return AccountDeletionStatus(deletion: state, events: [AccountDeletionEvent(kind: "deletion-requested", deviceLabel: "iPhone Duo")],
                                     methods: .init(apple: appleLinked, passkeys: passkeys))
    }
    func proofNonce(token: String) async throws -> AppleNonce {
        nonces += 1; trace.calls.append("nonce-\(nonces)")
        return AppleNonce(nonce: "nonce-\(nonces)", expiresAt: 9_999_999_999_999)
    }
    func prove(token: String, credential: AppleAccountCredential, nonce: String) async throws {
        trace.calls.append("proof"); proved = true
    }
    func passkeyProofOptions(token: String) async throws -> PasskeyAssertionOptions {
        trace.calls.append("passkey-options")
        return PasskeyAssertionOptions(challenge: "Y2hhbGxlbmdl", rpId: PasskeyAuthorization.relyingParty, allowCredentials: nil)
    }
    func proveWithPasskey(_ credential: PasskeyCredential, token: String) async throws {
        trace.calls.append("passkey-proof")
        if passkeyRefused { throw AccountError.response }
        proved = true
    }
    /// Mirrors SV4: fresh proof always; with an Apple identity linked, also a new Apple confirmation (its latest nonce).
    func request(token: String, body: AppleSignInBody?) async throws -> AccountDeletionState {
        trace.calls.append("request"); requests.append(body)
        guard proved else { throw AccountError.response }
        if appleLinked {
            guard let body, body.nonce == "nonce-\(nonces)", !body.authorizationCode.isEmpty else { throw AccountError.response }
        }
        if requestFails { throw AccountError.response }
        state = requestReply
        endedTokens.append(token); proved = false
        return state
    }
    func cancel(token: String) async throws {
        guard proved else { throw AccountError.response }
        trace.calls.append("cancel"); cancelled = true; proved = false
        state = AccountDeletionState(requestedAt: nil, scheduledFor: nil, reason: nil)
    }
}
@MainActor final class FakeDeletionZone: AccountAudioZoneDeleting {
    let trace: DeletionTrace
    var fail = false
    var beforeReturn: (() async -> Void)?
    init(_ trace: DeletionTrace) { self.trace = trace }
    func deleteZone() async throws {
        trace.calls.append("zone-start")
        await beforeReturn?()
        if fail { throw URLError(.cannotConnectToHost) }
        trace.calls.append("zone-deleted")
    }
}

@MainActor final class CancellingApple: AppleAccountAuthorizing {
    let cancelOn: Int
    var authorizations = 0
    init(cancelOn: Int) { self.cancelOn = cancelOn }
    func authorize(nonce: String, anchor: UIWindow) async throws -> AppleAccountCredential {
        authorizations += 1
        if authorizations == cancelOn { throw AccountError.cancelled }
        return AppleAccountCredential(user: "fixture-sub", identityToken: "fixture-identity", authorizationCode: "fixture-code")
    }
    func credentialState(user: String) async throws -> AppleAccountState { .authorized }
}

final class AccountDeletionTests: XCTestCase {
    @MainActor final class Fixture {
        let trace = DeletionTrace()
        let server: FakeDeletionServer
        let zone: FakeDeletionZone
        let apple = FakeAccountApple()
        let passkey = FakePasskeyAuthorization()
        var session: AccountSession? = AccountSession(token: "requesting-session", accountID: "account-a", appleUser: "fixture-sub", created: false)
        var eraseCount = 0
        var eraseFails = false
        var localPresent = true
        var completed = false
        var model: AccountDeletionModel!
        let store: String
        /// Stands in for the marker inside the data root. The fake erase leaves it, so the model's own clear is checked.
        let marker = FileManager.default.temporaryDirectory.appendingPathComponent("deletion-request-\(UUID().uuidString).json")
        init(store: String = "icloud") {
            self.store = store
            server = FakeDeletionServer(trace); zone = FakeDeletionZone(trace)
            model = makeModel()
        }
        deinit { try? FileManager.default.removeItem(at: marker) }
        /// A fresh model over the same server, iCloud, phone and marker: the app opened again after a kill.
        func makeModel() -> AccountDeletionModel {
            AccountDeletionModel(server: server, zone: zone, apple: apple, passkey: passkey, audioStore: { [store] in store }, session: { [weak self] in self?.session },
                erase: { [weak self] account in
                    guard let self else { return XCTFail("fixture released") }
                    XCTAssertEqual(account, "account-a"); self.trace.calls.append("erase"); self.eraseCount += 1
                    if self.eraseFails { throw AccountError.unavailable }; self.localPresent = false
                }, erased: { [weak self] in self?.completed = true; self?.session = nil }, now: { Date(timeIntervalSince1970: 10) },
                requestMarker: marker)
        }
        var savedRequest: AccountDeletionRequestMarker? { AccountDeletionRequestMarker.read(marker) }
    }
    @MainActor func testZoneDeletedOnlyAfterTwoFreshAppleAuthorizationsAndServerRequestThenErase() async {
        let f = Fixture()
        f.zone.beforeReturn = { XCTAssertEqual(f.server.requests.count, 1); XCTAssertEqual(f.apple.authorizations, 2); XCTAssertTrue(f.localPresent) }
        await f.model.delete(anchor: UIWindow())
        XCTAssertEqual(f.trace.calls, ["status", "nonce-1", "proof", "nonce-2", "request", "zone-start", "zone-deleted", "erase"])
        XCTAssertEqual(f.apple.nonces, ["nonce-1", "nonce-2"])
        XCTAssertEqual(f.server.endedTokens, ["requesting-session"])
        XCTAssertEqual(f.model.stage, .erased); XCTAssertFalse(f.localPresent); XCTAssertNil(f.session)
    }
    @MainActor func testKnownOfflineDoesAbsolutelyNothingAndUnknownOfflineProbesOnlyServer() async {
        let f = Fixture(); f.model.setOnline(false)
        await f.model.delete(anchor: UIWindow())
        XCTAssertTrue(f.trace.calls.isEmpty); XCTAssertTrue(f.localPresent)
        XCTAssertEqual(f.model.message, "Connect to the internet to delete your account.")
        f.model.setOnline(true); f.server.offline = true
        await f.model.delete(anchor: UIWindow())
        XCTAssertEqual(f.trace.calls, ["status"]); XCTAssertTrue(f.localPresent); XCTAssertEqual(f.apple.authorizations, 0)
    }
    @MainActor func testCloudFailureWaitsForExplicitContinueBeforeErasingPhone() async {
        let f = Fixture(); f.zone.fail = true
        await f.model.delete(anchor: UIWindow())
        XCTAssertEqual(f.model.stage, .cloudUnavailable); XCTAssertEqual(f.server.requests.count, 1); XCTAssertTrue(f.localPresent)
        XCTAssertEqual(f.eraseCount, 0); XCTAssertTrue(f.model.deletionRequested)
        // The request is already on the server (its session ended): continuing never asks Apple or the server again,
        // and needs no connection to erase this iPhone.
        f.model.setOnline(false)
        await f.model.delete(anchor: UIWindow(), continueWithoutCloud: true)
        XCTAssertEqual(f.model.stage, .erased); XCTAssertEqual(f.trace.calls.filter { $0 == "zone-start" }.count, 1)
        XCTAssertEqual(f.server.requests.count, 1); XCTAssertEqual(f.apple.authorizations, 2); XCTAssertFalse(f.localPresent)
    }
    @MainActor func testCloudFailureCanRetryZone() async {
        let f = Fixture(); f.zone.fail = true
        await f.model.delete(anchor: UIWindow()); f.zone.fail = false
        await f.model.delete(anchor: UIWindow())
        XCTAssertEqual(f.trace.calls, ["status", "nonce-1", "proof", "nonce-2", "request", "zone-start", "zone-start", "zone-deleted", "erase"])
        XCTAssertEqual(f.model.stage, .erased)
    }
    @MainActor func testR2AndPhoneOnlyNeverDeleteCloudZoneAndR2WordsMatchSlice() async {
        for store in ["r2", "none"] {
            let f = Fixture(store: store); await f.model.delete(anchor: UIWindow())
            XCTAssertFalse(f.trace.calls.contains("zone-start")); XCTAssertEqual(f.model.stage, .erased)
        }
        XCTAssertEqual(AccountDeletionView.r2Wording, "Your audio in Cloudflare stays until you delete the bucket in the Cloudflare dashboard.")
    }
    @MainActor func testAppleCancellationAndRequestFailureKeepLocalDataAndSession() async {
        let f = Fixture(); f.apple.error = AccountError.cancelled
        await f.model.delete(anchor: UIWindow())
        XCTAssertEqual(f.model.stage, .review); XCTAssertTrue(f.localPresent); XCTAssertNotNil(f.session); XCTAssertTrue(f.server.requests.isEmpty)
        f.apple.error = nil; f.server.requestFails = true; f.server.nonces = 0
        await f.model.delete(anchor: UIWindow())
        XCTAssertTrue(f.localPresent); XCTAssertNotNil(f.session); XCTAssertEqual(f.eraseCount, 0)
    }
    /// Cancelling either Apple confirmation must never cost the owner their iCloud audio.
    @MainActor func testCancellingEitherAppleConfirmationKeepsICloudAudio() async {
        for failing in [1, 2] {
            let f = Fixture()
            let apple = CancellingApple(cancelOn: failing)
            let model = AccountDeletionModel(server: f.server, zone: f.zone, apple: apple, audioStore: { "icloud" }, session: { f.session },
                erase: { _ in XCTFail("erase must not run") }, now: { Date(timeIntervalSince1970: 10) })
            await model.delete(anchor: UIWindow())
            XCTAssertFalse(f.trace.calls.contains("zone-start"), "authorization \(failing) cancelled")
            XCTAssertEqual(model.stage, .review); XCTAssertTrue(f.server.requests.isEmpty)
        }
    }
    /// A lost connection or server refusal after both Apple confirmations leaves the account and its iCloud
    /// audio intact. Nothing is erased until the server accepts.
    @MainActor func testRequestFailureKeepsICloudAudioAndPhoneData() async {
        let f = Fixture(); f.server.requestFails = true
        await f.model.delete(anchor: UIWindow())
        XCTAssertEqual(f.trace.calls, ["status", "nonce-1", "proof", "nonce-2", "request"])
        XCTAssertEqual(f.model.stage, .review); XCTAssertTrue(f.localPresent); XCTAssertEqual(f.eraseCount, 0)
        XCTAssertFalse(f.model.deletionRequested)
        XCTAssertTrue(f.model.message?.contains("Nothing on this iPhone or in iCloud was erased.") == true)
    }
    @MainActor func testEraseFailureRetriesOnlyEraseWithoutRepeatingRequestOrApple() async {
        let f = Fixture(); f.eraseFails = true
        await f.model.delete(anchor: UIWindow())
        XCTAssertEqual(f.model.stage, .localEraseFailed); XCTAssertEqual(f.server.requests.count, 1)
        f.eraseFails = false; await f.model.retryLocalErase()
        XCTAssertEqual(f.eraseCount, 2); XCTAssertEqual(f.apple.authorizations, 2); XCTAssertEqual(f.server.requests.count, 1)
        XCTAssertEqual(f.model.stage, .erased)
    }
    /// Must-pass (data deletion): if the app is killed after the server accepts but before this iPhone is erased,
    /// the next launch opens the deletion screen and finishes iCloud cleanup if needed, then the erase.
    /// It never asks Apple or the server again, and needs no session (the server ended it).
    @MainActor func testKillAfterTheServerAcceptedResumesTheDeletionAtNextLaunch() async throws {
        let expected = ["before iCloud": ["zone-start", "zone-deleted", "erase"], "after iCloud": ["erase"],
                        "after Continue without iCloud": ["erase"]]
        for (kill, resumed) in expected {
            let f = Fixture()
            // Each first run stops where a kill would leave the same durable state.
            switch kill {
            case "before iCloud":
                f.zone.fail = true
                f.zone.beforeReturn = { XCTAssertEqual(f.savedRequest?.cloudOwed, true, kill); XCTAssertEqual(f.savedRequest?.accountID, "account-a", kill) }
                await f.model.delete(anchor: UIWindow())
                XCTAssertEqual(f.model.stage, .cloudUnavailable, kill)
                f.zone.beforeReturn = nil
            case "after iCloud":
                f.eraseFails = true
                await f.model.delete(anchor: UIWindow())
                XCTAssertEqual(f.model.stage, .localEraseFailed, kill)
            default:
                f.zone.fail = true; await f.model.delete(anchor: UIWindow())
                f.eraseFails = true; await f.model.delete(anchor: UIWindow(), continueWithoutCloud: true)
                XCTAssertEqual(f.model.stage, .localEraseFailed, kill)
            }
            XCTAssertNotNil(f.savedRequest, kill); XCTAssertTrue(f.localPresent, kill)
            // A device backup must never bring the marker back over restored data (Bugbot on #489).
            let excluded = try f.marker.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
            XCTAssertEqual(excluded, true, kill)
            f.zone.fail = false; f.eraseFails = false; f.session = nil
            let before = f.trace.calls.count
            let relaunched = f.makeModel()
            XCTAssertTrue(relaunched.deletionRequested, kill); XCTAssertEqual(relaunched.stage, .working, kill)
            await relaunched.resumeInterruptedDeletion()
            XCTAssertEqual(Array(f.trace.calls[before...]), resumed, kill)
            XCTAssertEqual(relaunched.stage, .erased, kill); XCTAssertFalse(f.localPresent, kill); XCTAssertNil(f.savedRequest, kill)
            XCTAssertEqual(relaunched.pending, f.server.requestReply, kill)
            XCTAssertEqual(f.server.requests.count, 1, kill); XCTAssertEqual(f.apple.authorizations, 2, kill)
            // Once erased, a later launch is an ordinary one.
            let after = f.makeModel()
            XCTAssertFalse(after.deletionRequested, kill); XCTAssertEqual(after.stage, .review, kill)
        }
    }
    @MainActor func testResumedDeletionKeepsTheGateWhenICloudIsStillUnreachable() async {
        let f = Fixture(); f.zone.fail = true
        await f.model.delete(anchor: UIWindow())
        let relaunched = f.makeModel()
        await relaunched.resumeInterruptedDeletion()
        XCTAssertEqual(relaunched.stage, .cloudUnavailable); XCTAssertTrue(relaunched.deletionRequested)
        XCTAssertTrue(f.localPresent); XCTAssertEqual(f.server.requests.count, 1)
        await relaunched.delete(anchor: UIWindow(), continueWithoutCloud: true)
        XCTAssertEqual(relaunched.stage, .erased); XCTAssertFalse(f.localPresent); XCTAssertNil(f.savedRequest)
    }
    @MainActor func testNoAcceptedRequestMeansAnOrdinaryLaunch() async {
        let f = Fixture(); f.apple.error = AccountError.cancelled
        await f.model.delete(anchor: UIWindow())
        f.apple.error = nil; f.server.requestFails = true; f.server.nonces = 0
        await f.model.delete(anchor: UIWindow())
        XCTAssertNil(f.savedRequest)
        let relaunched = f.makeModel()
        XCTAssertFalse(relaunched.deletionRequested); XCTAssertEqual(relaunched.stage, .review)
        await relaunched.resumeInterruptedDeletion()
        XCTAssertEqual(f.eraseCount, 0); XCTAssertTrue(f.localPresent)
    }
    @MainActor func testUnreadableMarkerStillFinishesTheDeletionForTheSignedInAccount() async throws {
        let f = Fixture()
        try Data("not json".utf8).write(to: f.marker)
        let relaunched = f.makeModel()
        XCTAssertTrue(relaunched.deletionRequested)
        await relaunched.resumeInterruptedDeletion()
        XCTAssertEqual(f.trace.calls, ["zone-start", "zone-deleted", "erase"]); XCTAssertEqual(relaunched.stage, .erased)
    }
    @MainActor func testOtherPhoneGetsBannerAndCancelWithinSevenDaysKeepsSessionAndArchive() async {
        let f = Fixture(); let session = f.session
        f.server.state = AccountDeletionState(requestedAt: 1_000, scheduledFor: 604_801_000, reason: "requested")
        await f.model.refresh()
        XCTAssertNotNil(f.model.pending); XCTAssertEqual(f.model.requestingDevice, "iPhone Duo")
        await f.model.cancel(anchor: UIWindow())
        XCTAssertTrue(f.server.cancelled); XCTAssertNil(f.model.pending); XCTAssertEqual(f.session, session)
        XCTAssertTrue(f.localPresent); XCTAssertEqual(f.eraseCount, 0); XCTAssertEqual(f.apple.authorizations, 1)
        XCTAssertEqual(f.trace.calls, ["status", "nonce-1", "proof", "cancel"])
    }
    /// #800 (server-mcp-connector-2 / storage-migrations-db-8): a passkey session stores an empty Apple user.
    /// The passkey proves the session so deleting and cancelling can reach the server. An account with Apple
    /// linked still confirms with Apple.
    @MainActor func testPasskeySessionCanRequestDeletion() async {
        let f = Fixture(); f.session = AccountSession(token: "requesting-session", accountID: "account-a", appleUser: "", created: false)
        await f.model.delete(anchor: UIWindow())
        XCTAssertEqual(f.trace.calls, ["status", "passkey-options", "passkey-proof", "nonce-1", "request", "zone-start", "zone-deleted", "erase"])
        XCTAssertEqual(f.passkey.assertions, 1); XCTAssertEqual(f.apple.authorizations, 1)
        XCTAssertEqual(f.server.requests.count, 1); XCTAssertEqual(f.model.stage, .erased); XCTAssertFalse(f.localPresent)
    }
    @MainActor func testPasskeyOnlyAccountRequestsOnThePasskeyAlone() async {
        let f = Fixture(); f.session = AccountSession(token: "requesting-session", accountID: "account-a", appleUser: "", created: false)
        f.server.appleLinked = false
        await f.model.delete(anchor: UIWindow())
        XCTAssertEqual(f.trace.calls, ["status", "passkey-options", "passkey-proof", "request", "zone-start", "zone-deleted", "erase"])
        XCTAssertEqual(f.apple.authorizations, 0); XCTAssertEqual(f.server.requests.count, 1); XCTAssertNil(f.server.requests[0])
        XCTAssertEqual(f.model.stage, .erased)
    }
    /// Never on too little proof: a cancelled or refused passkey, or a cancelled Apple confirmation on an Apple-linked
    /// account, sends no request and leaves iCloud and this iPhone as they were.
    @MainActor func testPasskeySessionWithoutEveryConfirmationRequestsNothing() async {
        for failure in ["passkey-cancelled", "passkey-refused", "apple-cancelled"] {
            let f = Fixture(); f.session = AccountSession(token: "requesting-session", accountID: "account-a", appleUser: "", created: false)
            switch failure {
            case "passkey-cancelled": f.passkey.failure = AccountError.cancelled
            case "passkey-refused": f.server.passkeyRefused = true
            default: f.apple.error = AccountError.cancelled
            }
            await f.model.delete(anchor: UIWindow())
            XCTAssertFalse(f.trace.calls.contains("request"), failure); XCTAssertFalse(f.trace.calls.contains("zone-start"), failure)
            XCTAssertEqual(f.model.stage, .review, failure); XCTAssertTrue(f.localPresent, failure); XCTAssertEqual(f.eraseCount, 0, failure)
        }
    }
    /// Bugbot on #816: every passkey removed since this phone signed in with one, Apple still linked. Apple proves the
    /// session (the server checks it is the linked Apple account), so deleting and cancelling still work.
    @MainActor func testPasskeySessionWithNoPasskeyLeftProvesWithApple() async {
        let f = Fixture(); f.session = AccountSession(token: "requesting-session", accountID: "account-a", appleUser: "", created: false)
        f.server.passkeys = 0
        await f.model.delete(anchor: UIWindow())
        XCTAssertEqual(f.trace.calls, ["status", "nonce-1", "proof", "nonce-2", "request", "zone-start", "zone-deleted", "erase"])
        XCTAssertEqual(f.passkey.assertions, 0); XCTAssertEqual(f.model.stage, .erased)
        let g = Fixture(); g.session = AccountSession(token: "other-phone", accountID: "account-a", appleUser: "", created: false)
        g.server.passkeys = 0; g.server.state = AccountDeletionState(requestedAt: 1_000, scheduledFor: 604_801_000, reason: "requested")
        await g.model.refresh(); XCTAssertFalse(g.model.confirmsWithPasskey); await g.model.cancel(anchor: UIWindow())
        XCTAssertEqual(g.trace.calls, ["status", "nonce-1", "proof", "cancel"]); XCTAssertTrue(g.server.cancelled)
    }
    @MainActor func testPasskeySessionCanCancelAPendingDeletion() async {
        let f = Fixture(); f.session = AccountSession(token: "other-phone", accountID: "account-a", appleUser: "", created: false)
        f.server.state = AccountDeletionState(requestedAt: 1_000, scheduledFor: 604_801_000, reason: "requested")
        await f.model.refresh(); await f.model.cancel(anchor: UIWindow())
        XCTAssertEqual(f.trace.calls, ["status", "passkey-options", "passkey-proof", "cancel"])
        XCTAssertTrue(f.server.cancelled); XCTAssertNil(f.model.pending); XCTAssertEqual(f.apple.authorizations, 0)
    }
    @MainActor func testAppleSessionStillRefusesADifferentAppleAccount() async {
        let f = Fixture(); f.session = AccountSession(token: "requesting-session", accountID: "account-a", appleUser: "someone-else", created: false)
        await f.model.delete(anchor: UIWindow())
        XCTAssertFalse(f.trace.calls.contains("proof")); XCTAssertTrue(f.server.requests.isEmpty); XCTAssertTrue(f.localPresent)
    }
    @MainActor func testCancelOfflineCancelledProofAndExpiredWindowNeverClearBanner() async {
        let f = Fixture()
        f.server.state = AccountDeletionState(requestedAt: 1_000, scheduledFor: 604_801_000, reason: "requested")
        await f.model.refresh(); f.model.setOnline(false); await f.model.cancel(anchor: UIWindow())
        XCTAssertNotNil(f.model.pending); XCTAssertEqual(f.apple.authorizations, 0)
        f.model.setOnline(true); f.apple.error = AccountError.cancelled; await f.model.cancel(anchor: UIWindow())
        XCTAssertNotNil(f.model.pending); XCTAssertFalse(f.server.cancelled)
        f.server.state = AccountDeletionState(requestedAt: 1_000, scheduledFor: 9_000, reason: "requested")
        await f.model.refresh(); let count = f.apple.authorizations; await f.model.cancel(anchor: UIWindow())
        XCTAssertEqual(f.apple.authorizations, count); XCTAssertNotNil(f.model.pending)
    }
    private func saveHostedCredentials(items: FakeArchiveSecItems, accountID: String) throws
        -> (HostedCloudMembershipStore, HostedDeletionReceiptStore) {
        let origin = URL(string: "https://cloud.example.org")!
        let session = AccountSession(token: "fixture-hosted-session", accountID: accountID, appleUser: "fixture-sub",
                                     created: false, issuingOrigin: origin)
        let membership = HostedCloudMembershipStore(items: items)
        let receipt = HostedDeletionReceiptStore(items: items)
        try AccountSessionStore(items: items).retainIssuingOrigin(origin)
        try membership.save(HostedCloudMembership(origin: origin, session: session, joinedAt: 1, active: false))
        try receipt.save(HostedDeletionReceipt(secret: "fixture-receipt", origin: origin, accountID: accountID, firstSubmittedAt: 2))
        return (membership, receipt)
    }

    @MainActor func testLocalEraseRemovesDatabaseAudioKeysSessionProviderNotionAndMirrorOptIn() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("a10-" + UUID().uuidString)
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("a10-extra-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: temp) }
        let storage = try RecapStorage(root: root), items = FakeArchiveSecItems()
        let (membership, receipt) = try saveHostedCredentials(items: items, accountID: "account-a")
        let store = AccountKeyStore(items: items)
        let key = StoredAccountKey(accountID: "account-a", keyID: String(repeating: "a", count: 32), ordinal: 1, bytes: Data(repeating: 42, count: 32))
        try store.addDevice(key); try store.addSynced(key); try store.addCandidate(key)
        let otherKey = StoredAccountKey(accountID: "account-b", keyID: String(repeating: "c", count: 32), ordinal: 1, bytes: Data(repeating: 33, count: 32))
        try store.addSynced(otherKey)
        try store.addProfileID(String(repeating: "b", count: 32))
        try store.replaceR2KeyPair(R2KeyPair(accessKeyID: "fixture-r2", secretAccessKey: "fixture-secret"))
        try KeychainStore(secItems: items).addMasterKey(Data(repeating: 5, count: 32))
        try AccountSessionStore(items: items).save(AccountSession(token: "fixture-session", accountID: "account-a", appleUser: "fixture-sub", created: false))
        for service in ["recap.provider-key", "recap.notion-token"] {
            for synced in [false, true] {
                XCTAssertEqual(items.add([kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                    kSecAttrAccount as String: "fixture", kSecAttrSynchronizable as String: synced, kSecValueData as String: Data("fixture".utf8)]), errSecSuccess)
            }
        }
        try Data("audio".utf8).write(to: storage.liveDirectory.appendingPathComponent("fixture.opuslog"))
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        try Data("upload".utf8).write(to: temp.appendingPathComponent("upload"))
        let suite = "a10-" + UUID().uuidString, defaults = UserDefaults(suiteName: suite)!
        defaults.set(true, forKey: "mirror.optIn"); defaults.set("fixture", forKey: "account.preference")
        try AccountLocalEraser(storage: storage, items: items, extraDirectories: [temp], markerURL: root.deletingLastPathComponent().appendingPathComponent("a10-marker-" + UUID().uuidString), resetPreferences: { defaults.removePersistentDomain(forName: suite) }).erase(accountID: "account-a")
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path)); XCTAssertFalse(FileManager.default.fileExists(atPath: temp.path))
        XCTAssertNil(try membership.read())
        XCTAssertNil(try receipt.read())
        XCTAssertNil(try AccountSessionStore(items: items).retainedIssuingOrigin())
        XCTAssertNil(try AccountSessionStore(items: items).read()); XCTAssertNil(try store.readProfileID())
        XCTAssertTrue(try store.keys(accountID: "account-a").isEmpty); XCTAssertTrue(try store.candidates(accountID: "account-a").isEmpty)
        XCTAssertEqual(try store.readKey(accountID: otherKey.accountID, keyID: otherKey.keyID)?.bytes, otherKey.bytes)
        XCTAssertNil(try store.readR2KeyPair()); XCTAssertNil(try KeychainStore(secItems: items).readMasterKey())
        XCTAssertNil(defaults.object(forKey: "mirror.optIn")); XCTAssertNil(defaults.object(forKey: "account.preference"))
        for service in ["recap.provider-key", "recap.notion-token"] {
            var found: CFTypeRef?
            XCTAssertEqual(items.copyMatching([kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service], result: &found), errSecItemNotFound)
        }
        XCTAssertThrowsError(try storage.database.queue.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM profile") })
    }
    @MainActor func testEraseWritesMarkerBeforeKeysAndLaunchResumeFinishesAfterAKill() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("a10-" + UUID().uuidString)
        let marker = FileManager.default.temporaryDirectory.appendingPathComponent("a10-marker-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: marker) }
        let storage = try RecapStorage(root: root), items = FakeArchiveSecItems()
        try AccountSessionStore(items: items).save(AccountSession(token: "fixture-session", accountID: "account-a", appleUser: "fixture-sub", created: false))
        try Data("audio".utf8).write(to: storage.liveDirectory.appendingPathComponent("fixture.opuslog"))
        struct Killed: Error {}
        var markerExistedWhenClosing = false
        let eraser = AccountLocalEraser(storage: storage, items: items, markerURL: marker,
            closeDatabase: { markerExistedWhenClosing = FileManager.default.fileExists(atPath: marker.path); throw Killed() }, resetPreferences: {})
        XCTAssertThrowsError(try eraser.erase(accountID: "account-a"))
        // The stop happened after the keys were deleted: no session, but data and the durable marker remain.
        XCTAssertTrue(markerExistedWhenClosing)
        XCTAssertNil(try AccountSessionStore(items: items).read())
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.path)); XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
        let saved = try JSONDecoder().decode(AccountLocalEraser.PendingMarker.self, from: Data(contentsOf: marker))
        XCTAssertEqual(saved.accountID, "account-a"); XCTAssertTrue(saved.directories.contains(root.path))
        var preferencesReset = false
        try AccountLocalEraser.resumePendingErase(markerURL: marker, directories: [root], items: items, resetPreferences: { preferencesReset = true })
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path)); XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
        XCTAssertTrue(preferencesReset)
        // With no marker the launch-time resume is a no-op.
        try AccountLocalEraser.resumePendingErase(markerURL: marker, directories: [root], items: items, resetPreferences: { XCTFail("no marker") })
    }
    /// iOS moves the app container on update, so a marker's saved paths can be stale: the launch's own paths still go.
    @MainActor func testResumeUsesTodaysDirectoriesWhenSavedPathsAreStaleOrMarkerIsUnreadable() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("a10-" + UUID().uuidString)
        let marker = FileManager.default.temporaryDirectory.appendingPathComponent("a10-marker-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: marker) }
        for contents in [try JSONEncoder().encode(AccountLocalEraser.PendingMarker(accountID: "account-a", directories: ["/stale/container/Recap"])), Data("garbage".utf8)] {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try Data("audio".utf8).write(to: root.appendingPathComponent("fixture.opuslog"))
            try contents.write(to: marker)
            let items = FakeArchiveSecItems()
            let (membership, receipt) = try saveHostedCredentials(items: items, accountID: "account-a")
            try AccountSessionStore(items: items).save(AccountSession(token: "fixture-session", accountID: "account-a", appleUser: "fixture-sub", created: false))
            try AccountLocalEraser.resumePendingErase(markerURL: marker, directories: [root], items: items, resetPreferences: {})
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.path)); XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
            // Even when the marker can't name the account, the session and other service-wide credentials go.
            XCTAssertNil(try AccountSessionStore(items: items).read())
            XCTAssertNil(try membership.read())
            XCTAssertNil(try receipt.read())
            XCTAssertNil(try AccountSessionStore(items: items).retainedIssuingOrigin())
        }
    }
    /// The marker tracks data only. A failed credential delete still reports, but once the data is gone the marker
    /// goes too, so a later launch can never erase a new sign-in's session or recordings.
    @MainActor func testCredentialFailureStillErasesDataAndDropsMarkerSoALaterSignInIsSafe() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("a10-" + UUID().uuidString)
        let marker = FileManager.default.temporaryDirectory.appendingPathComponent("a10-marker-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: marker) }
        let storage = try RecapStorage(root: root), items = FakeArchiveSecItems()
        try Data("audio".utf8).write(to: storage.liveDirectory.appendingPathComponent("fixture.opuslog"))
        items.statuses["delete"] = [errSecInteractionNotAllowed]
        XCTAssertThrowsError(try AccountLocalEraser(storage: storage, items: items, markerURL: marker, resetPreferences: {}).erase(accountID: "account-a"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path)); XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))

        // Same rule at launch: a credential failure during resume does not keep the marker.
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("audio".utf8).write(to: root.appendingPathComponent("fixture.opuslog"))
        try JSONEncoder().encode(AccountLocalEraser.PendingMarker(accountID: "account-a", directories: [root.path])).write(to: marker)
        items.statuses["delete"] = [errSecInteractionNotAllowed]
        try AccountLocalEraser.resumePendingErase(markerURL: marker, directories: [root], items: items, resetPreferences: {})
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path)); XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))

        // A new sign-in and recording afterwards survive the next launch.
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("new".utf8).write(to: root.appendingPathComponent("new.opuslog"))
        try AccountSessionStore(items: items).save(AccountSession(token: "new-session", accountID: "account-b", appleUser: "fixture-sub", created: false))
        try AccountLocalEraser.resumePendingErase(markerURL: marker, directories: [root], items: items, resetPreferences: { XCTFail("no marker") })
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("new.opuslog").path))
        XCTAssertEqual(try AccountSessionStore(items: items).read()?.token, "new-session")
    }
    /// Something inside today's data root that can't be removed at launch narrows the marker to that item only.
    /// Storage reopens the same root right after the resume, so a new sign-in's recordings and session land in it,
    /// and a later retry must never take them along (audit P41-1: the retry used to remove the whole root).
    @MainActor func testResumeRetriesOnlyWhatFailedInsideTheRootAndSparesANewSignIn() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("a10-" + UUID().uuidString)
        let root = base.appendingPathComponent("root"), other = base.appendingPathComponent("other")
        let locked = root.appendingPathComponent("locked"), stuck = locked.appendingPathComponent("file")
        let marker = base.appendingPathComponent("marker.json")
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path)
            try? FileManager.default.removeItem(at: base)
        }
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try Data("old".utf8).write(to: root.appendingPathComponent("old.opuslog"))
        try Data("old".utf8).write(to: other.appendingPathComponent("old.tmp"))
        try Data("x".utf8).write(to: stuck)
        // A read-only folder: its file can't be unlinked, so the root can't be removed in one go.
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: locked.path)
        try JSONEncoder().encode(AccountLocalEraser.PendingMarker(accountID: "account-a", directories: [root.path, other.path])).write(to: marker)
        let items = FakeArchiveSecItems()

        try AccountLocalEraser.resumePendingErase(markerURL: marker, directories: [root, other], items: items, resetPreferences: {})
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("old.opuslog").path), "the old recordings still go")
        XCTAssertFalse(FileManager.default.fileExists(atPath: other.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: stuck.path))
        let narrowed = try JSONDecoder().decode(AccountLocalEraser.PendingMarker.self, from: Data(contentsOf: marker))
        XCTAssertEqual(narrowed.directories, [stuck.path], "the marker names the item that failed, never the root that holds new data")
        XCTAssertEqual(narrowed.remainingOnly, true)

        // Storage reopens the same root: a new sign-in records there before the next launch, which still can't remove the item.
        try Data("new".utf8).write(to: root.appendingPathComponent("new.opuslog"))
        let (membership, receipt) = try saveHostedCredentials(items: items, accountID: "account-b")
        try AccountSessionStore(items: items).save(AccountSession(token: "new-session", accountID: "account-b", appleUser: "fixture-sub", created: false))
        try AccountLocalEraser.resumePendingErase(markerURL: marker, directories: [root, other], items: items, resetPreferences: { XCTFail("already reset") })
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("new.opuslog").path))
        XCTAssertEqual(try AccountSessionStore(items: items).read()?.token, "new-session")
        XCTAssertEqual(try membership.read()?.session.accountID, "account-b")
        XCTAssertEqual(try receipt.read()?.accountID, "account-b")
        XCTAssertEqual(try AccountSessionStore(items: items).retainedIssuingOrigin()?.host, "cloud.example.org")
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))

        // Once the obstruction clears, the retry finishes and the new data is still there.
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path)
        try AccountLocalEraser.resumePendingErase(markerURL: marker, directories: [root, other], items: items, resetPreferences: { XCTFail("already reset") })
        XCTAssertFalse(FileManager.default.fileExists(atPath: stuck.path)); XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("new.opuslog")), Data("new".utf8), "the retry spared the new recording")
        XCTAssertEqual(try AccountSessionStore(items: items).read()?.token, "new-session")
    }
    /// A narrowed marker written before an update moved the container still finds today's folder by name.
    @MainActor func testNarrowedMarkerFollowsTheFolderAfterAContainerMove() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("a10-" + UUID().uuidString)
        let root = base.appendingPathComponent("Recap"), tmp = base.appendingPathComponent("tmp")
        let marker = base.appendingPathComponent("marker.json")
        defer { try? FileManager.default.removeItem(at: base) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        try Data("old".utf8).write(to: root.appendingPathComponent("old.opuslog"))
        try Data("keep".utf8).write(to: tmp.appendingPathComponent("upload"))
        try JSONEncoder().encode(AccountLocalEraser.PendingMarker(accountID: "account-a", directories: ["/old/container/Recap"], remainingOnly: true)).write(to: marker)
        try AccountLocalEraser.resumePendingErase(markerURL: marker, directories: [root, tmp], items: FakeArchiveSecItems(), resetPreferences: { XCTFail("already reset") })
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path)); XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: tmp.appendingPathComponent("upload").path), "only the folder that was left is retried")
    }
    /// A narrowed marker's nested item must never map onto a whole data root that only shares its last name (audit P41-1).
    @MainActor func testNarrowedMarkerForANestedItemNeverRemapsOntoAWholeRoot() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("a10-" + UUID().uuidString)
        let root = base.appendingPathComponent("Recap"), tmp = base.appendingPathComponent("tmp")
        let marker = base.appendingPathComponent("marker.json")
        defer { try? FileManager.default.removeItem(at: base) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        try Data("new".utf8).write(to: root.appendingPathComponent("new.opuslog"))
        try Data("keep".utf8).write(to: tmp.appendingPathComponent("upload"))
        // The item was inside the old container's Recap folder and is named like today's tmp folder.
        try JSONEncoder().encode(AccountLocalEraser.PendingMarker(accountID: "account-a", directories: ["/old/container/Recap/sub/tmp"], remainingOnly: true)).write(to: marker)
        try AccountLocalEraser.resumePendingErase(markerURL: marker, directories: [root, tmp], items: FakeArchiveSecItems(), resetPreferences: { XCTFail("already reset") })
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("new.opuslog").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: tmp.appendingPathComponent("upload").path), "today's tmp is not the item that was left")
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
    }
    /// An item that cannot be removed is never followed through a link, and a stuck item inside a root is found again
    /// after a container move.
    @MainActor func testNestedLeftoverFollowsTheRootAfterAContainerMove() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("a10-" + UUID().uuidString)
        let root = base.appendingPathComponent("Recap"), outside = base.appendingPathComponent("outside")
        let marker = base.appendingPathComponent("marker.json")
        defer { try? FileManager.default.removeItem(at: base) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("audio"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try Data("old".utf8).write(to: root.appendingPathComponent("audio/old.opuslog"))
        try Data("new".utf8).write(to: root.appendingPathComponent("new.opuslog"))
        try Data("not recap's".utf8).write(to: outside.appendingPathComponent("file"))
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("audio/link"), withDestinationURL: outside)
        try JSONEncoder().encode(AccountLocalEraser.PendingMarker(accountID: "account-a", directories: ["/old/container/Recap/audio/old.opuslog"], remainingOnly: true)).write(to: marker)
        try AccountLocalEraser.resumePendingErase(markerURL: marker, directories: [root], items: FakeArchiveSecItems(), resetPreferences: { XCTFail("already reset") })
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("audio/old.opuslog").path), "the leftover is found under today's root")
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("new.opuslog").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: outside.appendingPathComponent("file").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
    }
    @MainActor func testHTTPShapesMatchSV4Exactly() async throws {
        let http = FakeAccountHTTP()
        http.responses = [(200, "{\"deletion\":{\"requestedAt\":1000,\"scheduledFor\":604801000,\"reason\":\"requested\"},\"events\":[{\"kind\":\"deletion-requested\",\"deviceLabel\":\"iPhone Duo\"}]}"),
            (200, "{\"nonce\":\"n1\",\"expiresAt\":9999999999999}"), (204, ""),
            (200, "{\"requestedAt\":1000,\"scheduledFor\":604801000,\"reason\":\"requested\"}"), (204, "")]
        let server = RecapAccountDeletionServer(baseURL: URL(string: "https://fixture.invalid")!, http: http)
        let status = try await server.status(token: "session"); XCTAssertTrue(status.deletion.pending)
        _ = try await server.proofNonce(token: "session")
        try await server.prove(token: "session", credential: AppleAccountCredential(user: "u", identityToken: "i", authorizationCode: "c"), nonce: "n1")
        _ = try await server.request(token: "session", body: AppleSignInBody(identityToken: "i2", nonce: "n2", user: "u", authorizationCode: "c2", deviceLabel: "iPhone Duo"))
        try await server.cancel(token: "session")
        XCTAssertEqual(http.requests.map { $0.url!.path }, ["/v1/me", "/v1/me/proof/apple/nonce", "/v1/me/proof/apple", "/v1/me/deletion", "/v1/me/deletion"])
        XCTAssertEqual(http.requests.map(\.httpMethod), ["GET", "POST", "POST", "POST", "DELETE"])
        XCTAssertTrue(http.requests.allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == "Bearer session" })
        let proof = try XCTUnwrap(JSONSerialization.jsonObject(with: http.requests[2].httpBody!) as? [String: String])
        XCTAssertEqual(Set(proof.keys), ["identityToken", "nonce", "user"])
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: http.requests[3].httpBody!) as? [String: String])
        XCTAssertEqual(body, ["identityToken": "i2", "nonce": "n2", "user": "u", "authorizationCode": "c2", "deviceLabel": "iPhone Duo"])
    }
    @MainActor func testPasskeyProofAndAppleFreeRequestHTTPShapes() async throws {
        let http = FakeAccountHTTP()
        http.responses = [(200, "{\"challenge\":\"Y2g\",\"rpId\":\"\(PasskeyAuthorization.relyingParty)\",\"allowCredentials\":[]}"), (204, ""),
            (200, "{\"requestedAt\":1000,\"scheduledFor\":604801000,\"reason\":\"requested\"}")]
        let server = RecapAccountDeletionServer(baseURL: URL(string: "https://fixture.invalid")!, http: http)
        _ = try await server.passkeyProofOptions(token: "session")
        try await server.proveWithPasskey(FakePasskeyAuthorization.credential, token: "session")
        _ = try await server.request(token: "session", body: nil)
        XCTAssertEqual(http.requests.map { $0.url!.path }, ["/v1/me/proof/options", "/v1/me/proof", "/v1/me/deletion"])
        XCTAssertEqual(http.requests.map(\.httpMethod), ["POST", "POST", "POST"])
        let proof = try XCTUnwrap(JSONSerialization.jsonObject(with: http.requests[1].httpBody!) as? [String: Any])
        XCTAssertEqual(Set(proof.keys), ["credential"])
        XCTAssertEqual(http.requests[2].httpBody, Data("{}".utf8))
    }
    func testDeletionStopsQueuedBatchWorkBeforeAnyFileOrRequestIsCreated() async throws {
        let f = try BatchFixture()
        _ = try f.batchConversation()
        let worker = await f.worker()
        await worker.stopForAccountDeletion()
        let changed = try await worker.pass()
        XCTAssertFalse(changed); XCTAssertTrue(f.fake.log.isEmpty); XCTAssertTrue(f.batchFiles().isEmpty)
    }

}
