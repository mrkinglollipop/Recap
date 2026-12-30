import SwiftUI
import GRDB

@MainActor final class PasskeysModel: ObservableObject {
    @Published private(set) var passkeys: [AccountPasskey] = []
    @Published private(set) var loaded = false
    @Published private(set) var busy = false
    @Published private(set) var message: String?
    @Published private(set) var notice: String?
    @Published var showingPrompt = false
    @Published var needsProof = false
    private let database: RecapDatabase
    private let session: () -> AccountSession?
    private let transport: any PasskeyTransport
    private let proofTransport: (any AccountDevicesTransport)?
    private let authorization: any PasskeyAuthorizing
    private let apple: any AppleAccountAuthorizing
    private let signedOut: (String) -> Void
    private let now: () -> Date

    init(database: RecapDatabase, session: @escaping () -> AccountSession?, transport: any PasskeyTransport,
         proofTransport: (any AccountDevicesTransport)?, authorization: any PasskeyAuthorizing,
         apple: any AppleAccountAuthorizing, signedOut: @escaping (String) -> Void, now: @escaping () -> Date = Date.init) {
        self.database = database; self.session = session; self.transport = transport; self.proofTransport = proofTransport
        self.authorization = authorization; self.apple = apple; self.signedOut = signedOut; self.now = now
    }
    func reset() { passkeys = []; loaded = false; message = nil; notice = nil; showingPrompt = false; needsProof = false }
    /// Durable before presentation: dismiss, cancellation, relaunch and an offline retry never re-offer it.
    /// K5 does not declare setup complete. The audio/connect slice owns setup_completed_at.
    /// An account that already has a passkey (a reinstall or a restore) is never asked to make another;
    /// the server's list decides, and an offline check just waits for the next try.
    func offerAfterSetup() async {
        guard let current = session(), !showingPrompt else { return }
        do {
            let eligible = try await database.queue.read { db in
                try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM profile WHERE id=1 AND account_id=? AND setup_completed_at IS NOT NULL AND passkey_prompted_at IS NULL)",
                                  arguments: [current.accountID])!
            }
            guard eligible else { return }
            let existing: [AccountPasskey]
            do { existing = try await transport.passkeys(token: current.token) } catch { return }
            guard session() == current, !showingPrompt else { return }
            let offered = try await database.queue.write { db in
                try db.execute(sql: "UPDATE profile SET passkey_prompted_at=? WHERE id=1 AND account_id=? AND setup_completed_at IS NOT NULL AND passkey_prompted_at IS NULL",
                               arguments: [Int64(self.now().timeIntervalSince1970 * 1000), current.accountID])
                return db.changesCount > 0
            }
            guard session() == current else { return }
            if offered && existing.isEmpty { showingPrompt = true }
        } catch { message = "Couldn’t save setup progress. Try again." }
    }
    func dismissPrompt() { showingPrompt = false; needsProof = false }
    private func failure(_ error: Error, used: String) {
        guard session()?.token == used else { return }
        switch error {
        case AccountError.cancelled: break
        case AccountCallError.signedOut: signedOut(used)
        case AccountCallError.proofNeeded: needsProof = true
        case PasskeyError.lastMethod: message = "This is your last sign-in method. Add another passkey or link Sign in with Apple before removing it."
        case PasskeyError.tooMany: message = "You have 10 passkeys, the most an account can have. Remove one to add another."
        case PasskeyError.slowed: message = "Too many tries. Try again later."
        case PasskeyError.wrongPasskey: message = "That passkey isn’t for this Recap account. Nothing changed."
        case AccountCallError.proofRefused: message = "That Apple Account isn’t the one signed in to Recap. Nothing changed."
        default: message = "Couldn’t finish. Check your connection and try again."
        }
    }
    func load() async {
        guard !busy, let current = session() else { return }
        busy = true; message = nil; defer { busy = false }
        do {
            let keys = try await transport.passkeys(token: current.token)
            guard session() == current else { return }
            passkeys = keys; loaded = true
        } catch { failure(error, used: current.token) }
    }
    func add(anchor: UIWindow) async {
        guard !busy, let current = session() else { return }
        busy = true; message = nil; notice = nil; defer { busy = false }
        do {
            let options = try await transport.passkeyRegistrationOptions(token: current.token)
            guard session() == current else { return }
            let credential = try await authorization.register(options: options, anchor: anchor)
            guard session() == current else { return }
            let key = try await transport.addPasskey(credential, name: "iPhone", token: current.token)
            guard session() == current else { return }
            passkeys.removeAll { $0.id == key.id }; passkeys.append(key)
            loaded = true; needsProof = false; showingPrompt = false
            notice = "Passkey added. Your iPhones will offer it the next time you sign in to Recap."
        } catch { failure(error, used: current.token) }
    }
    /// The server decides when proof is needed; either method proves this same session, then retries the add.
    func confirmProof(anchor: UIWindow, usePasskey: Bool) async {
        guard needsProof, !busy, let current = session() else { return }
        busy = true; message = nil
        do {
            if usePasskey {
                let options = try await transport.passkeyProofOptions(token: current.token)
                guard session() == current else { busy = false; return }
                let credential = try await authorization.assert(options: options, anchor: anchor)
                guard session() == current else { busy = false; return }
                try await transport.proveWithPasskey(credential, token: current.token)
            } else {
                guard let proofTransport else { throw AccountError.unavailable }
                let nonce = try await proofTransport.proofNonce(token: current.token)
                guard session() == current else { busy = false; return }
                guard nonce.expiresAt > Int64(now().timeIntervalSince1970 * 1000) else { throw AccountError.expiredNonce }
                let credential = try await apple.authorize(nonce: nonce.nonce, anchor: anchor)
                guard session() == current else { busy = false; return }
                try await proofTransport.proveWithApple(.init(identityToken: credential.identityToken, nonce: nonce.nonce, user: credential.user), token: current.token)
            }
            guard session() == current else { busy = false; return }
            busy = false
            await add(anchor: anchor)
        } catch { failure(error, used: current.token); busy = false }
    }
    func rename(_ key: AccountPasskey, name: String) async {
        guard !busy, let current = session() else { return }
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 100, !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            message = "Use a name with 1 to 100 characters."; return
        }
        busy = true; message = nil; notice = nil; defer { busy = false }
        do {
            let updated = try await transport.renamePasskey(id: key.id, name: name, token: current.token)
            guard session() == current else { return }
            if let index = passkeys.firstIndex(where: { $0.id == key.id }) { passkeys[index] = updated }
            notice = "Passkey name saved."
        } catch { failure(error, used: current.token) }
    }
    func remove(_ key: AccountPasskey) async {
        guard !busy, let current = session() else { return }
        busy = true; message = nil; notice = nil; defer { busy = false }
        do {
            try await transport.removePasskey(id: key.id, token: current.token)
            guard session() == current else { return }
            passkeys.removeAll { $0.id == key.id }; notice = "Passkey removed."
        } catch { failure(error, used: current.token) }
    }
}
