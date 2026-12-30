import SwiftUI
import UIKit

/// The screens' state for K3. One per presented flow; it holds the pending code in memory only, so leaving the page
/// discards it. Fresh proof uses Apple's or a passkey sheet.
@MainActor final class RecoveryCodeModel: ObservableObject {
    enum Stage: Equatable {
        case loading
        case unavailable(String)
        case show
        case typeBack
        case saving
        case retrying
        case proof
        case works
        case refused
    }
    @Published private(set) var stage: Stage = .loading
    @Published private(set) var pending: PendingRecoveryCode?
    @Published var typed = ""
    @Published private(set) var fieldError: String?
    @Published private(set) var copied = false
    @Published private(set) var status: RecoveryCodeStatus?
    @Published private(set) var lock: RecoveryLockStatus?
    @Published private(set) var lockCheckedAt: Date?
    @Published private(set) var accepted: AcceptedRecoveryKey?
    @Published private(set) var lockedOlder: [LockedArchive] = []
    let purpose: Purpose
    enum Purpose: Equatable { case setUp, replace, test, enter, startFresh }

    let service: AccountRecoveryService
    let account: RecoveryAccount
    private let server: any RecoveryServer
    private let apple: (any AppleAccountAuthorizing)?
    private let passkeyTransport: (any PasskeyTransport)?
    private let passkeyAuthorization: (any PasskeyAuthorizing)?
    var canProveWithPasskey: Bool { AccountConfiguration.usesBundledServer && passkeyTransport != nil && passkeyAuthorization != nil }
    private var retry: Task<Void, Never>?

    init(purpose: Purpose, service: AccountRecoveryService, server: any RecoveryServer, account: RecoveryAccount,
         apple: (any AppleAccountAuthorizing)?, passkeyTransport: (any PasskeyTransport)? = nil,
         passkeyAuthorization: (any PasskeyAuthorizing)? = nil) {
        self.purpose = purpose; self.service = service; self.server = server; self.account = account; self.apple = apple
        self.passkeyTransport = passkeyTransport; self.passkeyAuthorization = passkeyAuthorization
        status = try? service.status()
    }

    /// The live app's model, or nil when the account flag is off or nobody is signed in.
    static func live(_ purpose: Purpose, account coordinator: AccountCoordinator) -> RecoveryCodeModel? {
        guard let session = coordinator.session, case .success(let storage) = RecapStorage.shared,
              let keys = RecoveryKeyItemsProvider.make() else { return nil }
        let server = RecapRecoveryServer()
        return RecoveryCodeModel(purpose: purpose, service: AccountRecoveryService(server: server, keys: keys, database: storage.database),
                                 server: server, account: RecoveryAccount(token: session.token, accountID: session.accountID),
                                 apple: AppleAccountAuthorization(), passkeyTransport: RecapAccountTransport(), passkeyAuthorization: PasskeyAuthorization())
    }


    // MARK: Show and type back

    func start() async {
        switch purpose {
        case .setUp, .replace:
            stage = .loading
            do {
                pending = try await service.makeCode(purpose == .setUp ? .setUp : .replace, account: account)
                stage = .show
            } catch AccountRecoveryService.MakeCodeError.alreadySetUp {
                status = try? service.status(); stage = .works
            } catch AccountRecoveryService.MakeCodeError.offline {
                stage = .unavailable("Connect to the internet to set up your recovery code. Recording works as usual.")
            } catch {
                stage = .unavailable("Recovery codes are available once your encryption key is set up.")
            }
        case .test, .enter: stage = .typeBack
        case .startFresh:
            stage = .loading
            do {
                let (preparation, made) = try await service.prepareStartFresh(account: account)
                switch preparation {
                case .ready: pending = made; stage = .show
                case .resumed: stage = .works
                case .holdsKey: stage = .unavailable("This iPhone already holds your key. Nothing needs to start fresh.")
                case .offline: stage = .unavailable("Connect to the internet to start fresh. Nothing is lost.")
                case .signedOut: stage = .unavailable("Sign in to Recap first.")
                }
            } catch { stage = .unavailable("Couldn’t start fresh. Unlock this iPhone and try again.") }
        }
    }

    func copy() {
        guard let pending else { return }
        UIPasteboard.general.string = pending.code.text
        copied = true
    }
    func savedIt() { fieldError = nil; typed = ""; stage = .typeBack }
    func backToCode() { fieldError = nil; stage = .show }

    var typedIsComplete: Bool { AccountRecoveryCode.clean(typed).count >= AccountRecoveryCode.characterCount }

    /// "Check code" / "Save new code" / "Test code" / the code page's Check code.
    func submit(anchor: UIWindow?) async {
        fieldError = nil
        switch purpose {
        case .setUp, .replace, .startFresh:
            guard let pending else { return }
            switch service.typeBack(typed, for: pending) {
            case .incomplete: fieldError = "Type or paste all 7 groups."; return
            case .wrongGroup(let group?): fieldError = "Group \(group) doesn’t match. Check it and try again."; return
            case .wrongGroup(nil): fieldError = "That’s not 7 groups. Check it and try again."; return
            case .match: await upload(anchor: anchor)
            }
        case .test:
            stage = .saving
            let outcome = (try? await service.test(typed, account: account)) ?? .noKey
            stage = .typeBack
            switch outcome {
            case .works: status = try? service.status(); stage = .works
            case .incomplete: fieldError = "Type or paste all 7 groups."
            case .typo(let group?): fieldError = "Group \(group) doesn’t look right. Check it and try again."
            case .typo(nil): fieldError = "This code doesn’t look right. Check it and try again."
            case .doesNotOpen: fieldError = "This code doesn’t open your key. If you made a new code since, test that one."
            case .noCode: fieldError = "No recovery code is set up yet."
            case .noKey: fieldError = "This iPhone doesn’t hold your key yet."
            case .offline: fieldError = "Connect to the internet to test your code."
            case .signedOut: fieldError = "Sign in to Recap first."
            }
        case .enter:
            stage = .saving
            let outcome = (try? await service.enterCode(typed, account: account)) ?? .cannotCheck
            stage = .typeBack
            switch outcome {
            case .accepted(let key): accepted = key; stage = .works
            case .incomplete: fieldError = "Type or paste all 7 groups."
            case .typo(let group?): fieldError = "Group \(group) doesn’t look right. Check it and try again."
            case .typo(nil): fieldError = "This code doesn’t look right. Check it and try again."
            case .doesNotOpen: fieldError = "This code doesn’t open your archive. Check it and try again."
            case .cannotCheck: fieldError = "Recap couldn’t check this key. Nothing was saved. Try again later."
            case .differentProfile: fieldError = "This code belongs to another Recap archive. Nothing was saved."
            case .offline: fieldError = "Connect to the internet and try again."
            case .signedOut: fieldError = "Sign in to Recap first."
            }
        }
    }

    private func upload(anchor: UIWindow?) async {
        guard let pending else { return }
        retry?.cancel()
        stage = stage == .retrying ? .retrying : .saving
        let outcome: RecoveryStoreOutcome
        do {
            if purpose == .startFresh {
                switch try await service.finishStartFresh(pending, account: account) {
                case .done: outcome = .stored(revision: 0)
                case .store(let failed): outcome = failed
                }
            } else {
                outcome = try await service.store(pending, account: account)
            }
        } catch { outcome = .failed }
        switch outcome {
        case .stored:
            status = try? service.status(); self.pending = nil; stage = .works
        case .retryLater:
            // The code stays on the page; the same operation id is resent until it lands or the page is left.
            stage = .retrying
            retry = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                guard !Task.isCancelled else { return }
                await self?.upload(anchor: anchor)
            }
        case .proofNeeded: stage = .proof
        case .changedElsewhere: self.pending = nil; stage = .refused
        case .keyNotUsable: stage = .unavailable("This iPhone’s key isn’t ready yet. Your old code still works.")
        case .signedOut: stage = .unavailable("Sign in to Recap first. Your old code still works.")
        case .failed: stage = .typeBack; fieldError = "Couldn’t save it. Your old code still works. Try again."
        }
    }

    /// Fresh proof by Apple, then the same request again with the same operation id.
    func prove(anchor: UIWindow?) async {
        guard let apple, let anchor else { return }
        do {
            let nonce = try await server.proofNonce(token: account.token)
            let credential = try await apple.authorize(nonce: nonce.nonce, anchor: anchor)
            try await server.proveWithApple(token: account.token, identityToken: credential.identityToken,
                                            nonce: nonce.nonce, user: credential.user)
            await upload(anchor: anchor)
        } catch AccountError.cancelled {
        } catch { fieldError = "Sign in with Apple didn’t finish. Try again." }
    }

    func proveWithPasskey(anchor: UIWindow?) async {
        guard stage == .proof, let anchor, let passkeyTransport, let passkeyAuthorization else { return }
        do {
            let options = try await passkeyTransport.passkeyProofOptions(token: account.token)
            let credential = try await passkeyAuthorization.assert(options: options, anchor: anchor)
            try await passkeyTransport.proveWithPasskey(credential, token: account.token)
            await upload(anchor: anchor)
        } catch AccountError.cancelled {
        } catch { fieldError = "Sign in with a passkey didn’t finish. Try again." }
    }

    func leave() { retry?.cancel(); pending = nil }

    // MARK: The locked page

    func checkLock() async {
        lock = await service.lockStatus(account: account)
        lockCheckedAt = Date()
    }
    func loadSettings() async {
        status = await service.reconcile(account: account) ?? status
        lockedOlder = await service.lockedOlderKeys(account: account) ?? []
    }
    func confirmOwnAccount() -> Bool {
        guard let accepted else { return false }
        return (try? service.confirmOwnAccount(keyID: accepted.keyID, ordinal: accepted.ordinal, account: account)) != nil
    }
}

/// The same account-key namespace used by live K2a adoption.
enum RecoveryKeyItemsProvider {
    static var make: () -> (any RecoveryKeyItems)? = { AccountKeyStore() }
}
