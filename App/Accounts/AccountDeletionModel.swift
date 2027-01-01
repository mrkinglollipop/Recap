import SwiftUI
import Network
import GRDB

@MainActor final class AccountDeletionModel: ObservableObject {
    enum Stage: Equatable { case review, cloudUnavailable, working, localEraseFailed, erased }
    static let r2Warning = "Your audio in Cloudflare stays until you delete the bucket in the Cloudflare dashboard."
    static let cloudWarning = "Your audio in iCloud stays until you remove Recap's data in iCloud settings"
    @Published private(set) var stage: Stage = .review
    @Published private(set) var pending: AccountDeletionState?
    @Published private(set) var requestingDevice: String?
    @Published private(set) var message: String?
    @Published private(set) var busy = false
    @Published private(set) var online = true
    let audioStore: () -> String
    private let server: any AccountDeletionServer
    private let zone: any AccountAudioZoneDeleting
    private let apple: any AppleAccountAuthorizing
    private let passkey: any PasskeyAuthorizing
    private let session: () -> AccountSession?
    private let erase: (String) async throws -> Void
    private let erased: () -> Void
    private let now: () -> Date
    private var monitor: NWPathMonitor?
    /// The account the server accepted a deletion request for, while this iPhone is not erased yet. It comes from the
    /// request itself, or at launch from the durable marker: the server ends the session on request, so a relaunch
    /// may no longer have one.
    @Published private var requestedAccountID: String?
    private var requestState: AccountDeletionState?
    /// The iCloud audio still has to go before this iPhone is erased.
    private var cloudOwed = false
    /// `AccountDeletionRequestMarker`; nil keeps the request in memory only.
    private let requestMarker: URL?
    /// True once the server accepted the deletion request but iCloud or this iPhone is not erased yet.
    var deletionRequested: Bool { requestedAccountID != nil }
    /// This session signed in with a passkey (it holds no Apple user) and the account still has one, so the passkey is
    /// what proves it is the owner. With every passkey removed since, Apple proves it (Bugbot on #816).
    var confirmsWithPasskey: Bool { session()?.appleUser.isEmpty == true && passkeysLeft != 0 }
    /// From the last status read: the account has a live Apple identity, which deletion must confirm too.
    @Published private(set) var appleLinked = true
    /// From the last status read: the account's passkey count; nil until read (assumed some).
    @Published private(set) var passkeysLeft: Int?

    init(server: any AccountDeletionServer, zone: any AccountAudioZoneDeleting, apple: any AppleAccountAuthorizing,
         passkey: (any PasskeyAuthorizing)? = nil, audioStore: @escaping () -> String, session: @escaping () -> AccountSession?,
         erase: @escaping (String) async throws -> Void, erased: @escaping () -> Void = {}, now: @escaping () -> Date = Date.init,
         requestMarker: URL? = nil) {
        self.server = server; self.zone = zone; self.apple = apple; self.passkey = passkey ?? PasskeyAuthorization(); self.audioStore = audioStore
        self.session = session; self.erase = erase; self.erased = erased; self.now = now; self.requestMarker = requestMarker
        loadInterruptedRequest()
    }
    /// If the app stops after the server accepts deletion but before local data is erased, the marker
    /// brings the deletion screen back at once. `resumeInterruptedDeletion` finishes any pending iCloud
    /// deletion and erases local data.
    private func loadInterruptedRequest() {
        guard let requestMarker, FileManager.default.fileExists(atPath: requestMarker.path) else { return }
        if let marker = AccountDeletionRequestMarker.read(requestMarker) {
            requestedAccountID = marker.accountID; requestState = marker.state; cloudOwed = marker.cloudOwed
        } else if let session = session() {
            // Unreadable, but a request was accepted: finish it for the signed-in account, iCloud included.
            requestedAccountID = session.accountID; cloudOwed = audioStore() == "icloud"
        } else { return }
        stage = .working
    }
    private func saveRequest() {
        guard let requestMarker, let requestedAccountID else { return }
        // Best effort: a failed write only loses the resume after a kill, which is what happened before the marker.
        try? AccountDeletionRequestMarker(accountID: requestedAccountID, state: requestState, cloudOwed: cloudOwed).write(to: requestMarker)
    }
    /// Finishes a deletion the server accepted before this app was killed. Never asks Apple or the server again.
    func resumeInterruptedDeletion() async {
        guard !busy, stage == .working, requestedAccountID != nil else { return }
        busy = true; defer { busy = false }
        await finishRequestedDeletion(continueWithoutCloud: false)
    }
    deinit { monitor?.cancel() }
    static func live(storage: RecapStorage, account: AccountCoordinator) -> AccountDeletionModel {
        let model = AccountDeletionModel(server: RecapAccountDeletionServer(), zone: CloudKitAccountAudioZone(),
            apple: AppleAccountAuthorization(), audioStore: {
                (try? storage.database.queue.read { try String.fetchOne($0, sql: "SELECT audio_store FROM profile WHERE id=1") }) ?? "none"
            }, session: { [weak account] in account?.ordinarySession }, erase: { [weak account] accountID in
                account?.keyAdoption?.reset()
                CaptureRuntime.shared.session?.forget()
                BoundaryMotionSource.shared.stopForAccountDeletion()
                await TranscriptsModel.shared.stopForAccountDeletion()
                await PlaybackGate.shared.close()
                // The erase deletes the indexer's ID manifest, so Spotlight is emptied first, not left to a later pass.
                await SiriRuntime.clearForAccountDeletion()
                try AccountLocalEraser(storage: storage, extraDirectories: [FileManager.default.temporaryDirectory], resetPreferences: {
                    if let domain = Bundle.main.bundleIdentifier { UserDefaults.standard.removePersistentDomain(forName: domain) }
                }).erase(accountID: accountID)
            }, erased: { [weak account] in account?.didDeleteAccount() },
            requestMarker: storage.root.appendingPathComponent(AccountDeletionRequestMarker.fileName))
        let monitor = NWPathMonitor(); model.monitor = monitor
        model.online = false // No destructive work until the first actual path report.
        monitor.pathUpdateHandler = { [weak model] path in
            let satisfied = path.status == .satisfied
            Task { @MainActor in model?.setOnline(satisfied) }
        }
        monitor.start(queue: DispatchQueue(label: "recap.account-deletion.connection"))
        return model
    }
    func setOnline(_ value: Bool) { online = value }
    func refresh() async {
        guard stage != .erased, stage != .localEraseFailed else { return }
        guard !busy, let session = session() else { if session() == nil { pending = nil }; return }
        do {
            let result = try await server.status(token: session.token)
            guard self.session() == session else { return }
            pending = result.deletion.pending ? result.deletion : nil
            appleLinked = result.methods?.apple ?? true; passkeysLeft = result.methods?.passkeys
            requestingDevice = result.events.last(where: { $0.kind == "deletion-requested" })?.deviceLabel
        } catch { /* A failed read never dismisses a known pending deletion. */ }
    }
    /// A fresh Apple confirmation. An Apple session must get back its own Apple user. A passkey session has none to
    /// compare, so the server alone decides: it accepts only this account's linked, unrevoked Apple identity.
    private func authorization(_ session: AccountSession, anchor: UIWindow) async throws -> (AppleAccountCredential, String) {
        let nonce = try await server.proofNonce(token: session.token)
        guard nonce.expiresAt > Int64(now().timeIntervalSince1970 * 1000) else { throw AccountError.expiredNonce }
        let credential = try await apple.authorize(nonce: nonce.nonce, anchor: anchor)
        guard self.session() == session, session.appleUser.isEmpty || credential.user == session.appleUser,
              nonce.expiresAt > Int64(now().timeIntervalSince1970 * 1000) else { throw AccountError.differentAccount }
        return (credential, nonce.nonce)
    }
    /// Fresh proof must match the session: use its passkey if one remains (checking the empty Apple user
    /// always fails, #800). Use Apple for an Apple session or a passkey session with no passkey left.
    private func proveOwner(_ session: AccountSession, anchor: UIWindow) async throws {
        if session.appleUser.isEmpty, passkeysLeft != 0 {
            let options = try await server.passkeyProofOptions(token: session.token)
            guard self.session() == session else { throw AccountError.differentAccount }
            let credential = try await passkey.assert(options: options, anchor: anchor)
            guard self.session() == session else { throw AccountError.differentAccount }
            try await server.proveWithPasskey(credential, token: session.token)
        } else {
            let (credential, nonce) = try await authorization(session, anchor: anchor)
            try await server.prove(token: session.token, credential: credential, nonce: nonce)
        }
    }
    func delete(anchor: UIWindow, continueWithoutCloud: Bool = false) async {
        guard !busy, stage == .review || stage == .cloudUnavailable else { return }
        // The server already took the request and ended its session: only the iCloud audio and this iPhone are left,
        // so a retry or "continue" never asks Apple or the server again.
        if requestedAccountID != nil {
            busy = true; message = nil; stage = .working
            defer { busy = false }
            await finishRequestedDeletion(continueWithoutCloud: continueWithoutCloud)
            return
        }
        guard let session = session() else { return }
        guard online else { message = "Connect to the internet to delete your account."; return }
        busy = true; message = nil; stage = .working
        defer { busy = false }
        do {
            // The read proves the server can be reached before touching iCloud or local data.
            let status = try await server.status(token: session.token)
            appleLinked = status.methods?.apple ?? true; passkeysLeft = status.methods?.passkeys
            try await proveOwner(session, anchor: anchor)
            // An account with an Apple identity always confirms with Apple once more (SV4 consumes proof nonces, and
            // the server needs a new authorization code to revoke Apple's tokens), whichever way this session signed in.
            // Only an account with no Apple identity left is requested on the proof alone, as the server allows.
            var body: AppleSignInBody?
            if appleLinked || !session.appleUser.isEmpty {
                let (credential, nonce) = try await authorization(session, anchor: anchor)
                body = AppleSignInBody(identityToken: credential.identityToken, nonce: nonce, user: credential.user,
                                       authorizationCode: credential.authorizationCode, deviceLabel: UIDevice.current.model)
            }
            let result = try await server.request(token: session.token, body: body)
            requestedAccountID = session.accountID; requestState = result
            cloudOwed = audioStore() == "icloud" && !continueWithoutCloud
            saveRequest()
        } catch AccountError.cancelled { stage = .review; return }
        catch {
            stage = .review
            message = "Couldn’t delete your account. Connect to the internet and try again. Nothing on this iPhone or in iCloud was erased."
            return
        }
        await finishRequestedDeletion(continueWithoutCloud: continueWithoutCloud)
    }
    /// iCloud audio is deleted only after both Apple confirmations and the server's OK. A cancelled sign-in
    /// or a lost connection before then leaves the account and all its audio intact.
    private func finishRequestedDeletion(continueWithoutCloud: Bool) async {
        if continueWithoutCloud, cloudOwed { cloudOwed = false; saveRequest() }
        if cloudOwed {
            do { try await zone.deleteZone() } catch { stage = .cloudUnavailable; return }
            cloudOwed = false; saveRequest()
        }
        await eraseRequestedPhone()
    }
    private func eraseRequestedPhone() async {
        guard let requestedAccountID else { return }
        do {
            try await erase(requestedAccountID)
            // The live erase removes the data root and the marker in it; this covers an erase that leaves it.
            if let requestMarker { try? FileManager.default.removeItem(at: requestMarker) }
            pending = requestState; erased(); stage = .erased; message = nil
        } catch { stage = .localEraseFailed; message = "Deletion was requested. Couldn’t finish erasing this iPhone. Unlock it and try again." }
    }
    func retryLocalErase() async {
        guard !busy, stage == .localEraseFailed else { return }
        busy = true; defer { busy = false }; await eraseRequestedPhone()
    }
    func cancel(anchor: UIWindow) async {
        guard !busy, let session = session(), let pending,
              let scheduled = pending.scheduledFor, Int64(now().timeIntervalSince1970 * 1000) < scheduled else { return }
        guard online else { message = "Connect to the internet to cancel account deletion."; return }
        busy = true; message = nil; defer { busy = false }
        do {
            try await proveOwner(session, anchor: anchor)
            try await server.cancel(token: session.token)
            self.pending = nil; requestingDevice = nil
        } catch AccountError.cancelled { }
        catch { message = "Couldn’t cancel account deletion. Connect to the internet and try again." }
    }
    func date(_ milliseconds: Int64?) -> String {
        guard let milliseconds else { return "7 days after you ask" }
        return Date(timeIntervalSince1970: Double(milliseconds) / 1000).formatted(date: .abbreviated, time: .omitted)
    }
}
