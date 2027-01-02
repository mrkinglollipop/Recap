import SwiftUI
import GRDB

/// K1 stops at keyAdoption / restoreRequired. K2a and A8a consume those states; K1 never makes a key.
enum AccountSetupStep: Equatable { case signIn, profileDetails, keyAdoption, recoveryCode, restoreRequired, ready }
enum AccountSignInFailure: Equatable { case serverUnavailable, signupsClosed }
@MainActor final class AccountCoordinator: ObservableObject {
    static let shared: AccountCoordinator? = {
        guard AccountConfiguration.enabled, case .success(let storage) = RecapStorage.shared else { return nil }
        let account = AccountCoordinator(database: storage.database, sessions: AccountSessionStore(), profileKeys: KeychainStore(),
                                  transport: RecapAccountTransport(), apple: AppleAccountAuthorization(),
                                  keyAdoption: AccountKeyAdoption(store: AccountKeyStore(), transport: RecapAccountTransport()), archiveRoot: storage.root)
        account.hostedSetupSaved = { ProviderSettings.cloudSetupSaved(.standard) }
        account.deletion = AccountDeletionModel.live(storage: storage, account: account)
        return account
    }()
    @Published var deletion: AccountDeletionModel?
    @Published private(set) var session: AccountSession?
    var ordinarySession: AccountSession? { session?.ordinaryAccountSession }
    var isHostedAccount: Bool { session?.issuingOrigin != nil || (session == nil && (try? hostedSignInOrigin()) != nil) }
    @Published private(set) var step: AccountSetupStep = .signIn
    @Published private(set) var busy = false
    @Published private(set) var signInFailure: AccountSignInFailure?
    @Published private(set) var message: String?
    @Published private(set) var credentialWarning: String?
    @Published var recordingWithoutSetup: Bool
    let keyAdoption: AccountKeyAdoption?
    /// K4: Signed-in iPhones, Claude connections and account-event banners. Nil when the transport has no such routes.
    var devices: AccountDevicesModel? { isHostedAccount ? nil : deviceModel }
    private var deviceModel: AccountDevicesModel?
    /// Nil on a server chosen on the sign-in page: passkeys work only on the build's own domain.
    var passkeys: PasskeysModel? { canUseBundledPasskeys ? passkeyModel : nil }
    private var canUseBundledPasskeys: Bool {
        guard serverHost == nil, RecapServerChoice.state == .build else { return false }
        return !isHostedAccount
    }
    private var passkeyModel: PasskeysModel?
    /// The server chosen on the sign-in page, or nil for the build's own (RecapServerChoice).
    @Published private(set) var serverHost: String? = RecapServerChoice.host
    private let passkeyAuthorization: any PasskeyAuthorizing
    private let database: RecapDatabase
    lazy var backupCellular = BackupCellularSetting(database: database)
    private let sessions: any AccountSessionStoring
    private let profileKeys: any ArchiveKeyStoring
    private let transport: any AccountTransport
    private let hostedTransport: ((URL) -> any AccountTransport)?
    private let hostedMembership: HostedCloudMembershipStore
    private let hostedUsage: HostedCloudUsageClient
    private let apple: any AppleAccountAuthorizing
    private let serverChoice: () -> RecapServerChoice.State
    private let now: () -> Date
    private let defaults: UserDefaults
    private var lastCredentialCheck: Date?
    private var checkingCredential = false
    private var generation = 0
    private let archiveRoot: URL?
    private let restoreKeys: any AccountKeyStoring
    private let restoreKeyTransport: any AccountKeyTransport
    private let recoveryServer: any RecoveryServer
    private let restoreBackend: LinodeArchiveBackend?
    private var resumeNeeded = false
    private var quietPasskeyTried = false
    private let keyReads = AccountKeyReadCache()
    var hostedSetupSaved: (() -> Void)?
    @Published private(set) var transferRequired = false
    var restore: ArchiveRestore? { isHostedAccount ? nil : ordinaryRestore }
    private lazy var ordinaryRestore: ArchiveRestore? = {
        guard AccountConfiguration.enabled, let archiveRoot, let backend = restoreBackend ?? archive?.linode else { return nil }
        return ArchiveRestore(database: database, root: archiveRoot, backend: backend, keys: restoreKeys,
            keyTransport: restoreKeyTransport, session: { [weak self] in self?.ordinarySession })
    }()
    var archive: ArchiveRuntime? { isHostedAccount ? nil : ordinaryArchive }
    private lazy var ordinaryArchive: ArchiveRuntime? = {
        guard AccountConfiguration.enabled, let archiveRoot else { return nil }
        return try? ArchiveRuntime(database: database, root: archiveRoot, sessions: { [weak self] in self?.ordinarySession }, identity: { [weak self] in try self?.archiveIdentity() }, sessionEnded: { [weak self] ended in
            guard self?.session == ended else { return }; try? self?.clearSession()
        })
    }()
    private func archiveIdentity() throws -> ArchiveUploadIdentity? {
        guard let session = ordinarySession else { return nil }
        guard let row = try database.queue.read({ try Row.fetchOne($0, sql: "SELECT uid,account_key_id,key_id,account_key_check FROM profile WHERE id=1 AND account_id=?", arguments: [session.accountID]) }),
              let id: String = row["account_key_id"], let proof: Data = row["account_key_check"] else { return nil }
        // The upload queue calls this after every row it touches; the cache keeps it off Keychain.
        guard let read = try keyReads.read(accountID: session.accountID, keyID: id, store: AccountKeyStore()) else { return nil }
        let key = read.key
        guard key.ordinal == (row["key_id"] as UInt8) else { return nil }
        let master = try ArchiveMasterKey(keyData: key.bytes, profileID: row["uid"], keyID: key.ordinal)
        guard ArchiveIdentity.constantTimeEqual(master.keyCheck, proof) else { return nil }
        return ArchiveUploadIdentity(session: session, master: master, registryID: id, heldKeys: read.held)
    }
    func claimArchiveWriter() async {
        guard !busy, let captured = ordinarySession, let anchor = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).flatMap(\.windows).first(where: \.isKeyWindow) else { return }
        busy = true; defer { busy = false }
        do {
            try await claim(captured, anchor: anchor, requireProof: true)
        } catch { message = "Couldn’t use this iPhone for Recap. Try again when connected." }
    }

    /// Mirror handoff shares the account writer and always requires fresh Apple proof.
    func claimMirrorWriter(anchor: UIWindow?) async -> Bool {
        guard !busy, let captured = ordinarySession else { return false }
        busy = true; defer { busy = false }
        do {
            try await claim(captured, anchor: anchor, requireProof: true)
            return session == captured
        } catch { return false }
    }

    init(database: RecapDatabase, sessions: any AccountSessionStoring, profileKeys: any ArchiveKeyStoring,
         transport: any AccountTransport, apple: any AppleAccountAuthorizing, keyAdoption: AccountKeyAdoption? = nil,
         passkeyAuthorization: (any PasskeyAuthorizing)? = nil, defaults: UserDefaults = .standard, archiveRoot: URL? = nil,
         restoreKeys: any AccountKeyStoring = AccountKeyStore(), restoreKeyTransport: any AccountKeyTransport = RecapAccountTransport(),
         recoveryServer: any RecoveryServer = RecapRecoveryServer(), restoreBackend: LinodeArchiveBackend? = nil,
         hostedMembership: HostedCloudMembershipStore? = nil,
         hostedTransport: ((URL) -> any AccountTransport)? = nil,
         hostedUsage: HostedCloudUsageClient = HostedCloudUsageClient(),
         serverChoice: @escaping () -> RecapServerChoice.State = { RecapServerChoice.state },
         now: @escaping () -> Date = Date.init) {
        self.hostedMembership = hostedMembership
            ?? (sessions as? AccountSessionStore).map { HostedCloudMembershipStore(items: $0.items) }
            ?? HostedCloudMembershipStore()
        self.hostedTransport = hostedTransport
        self.hostedUsage = hostedUsage
        self.serverChoice = serverChoice
        self.archiveRoot = archiveRoot
        self.restoreKeys = restoreKeys; self.restoreKeyTransport = restoreKeyTransport
        self.recoveryServer = recoveryServer; self.restoreBackend = restoreBackend
        self.database = database; self.sessions = sessions; self.profileKeys = profileKeys
        self.keyAdoption = keyAdoption
        self.passkeyAuthorization = passkeyAuthorization ?? PasskeyAuthorization()
        self.transport = transport; self.apple = apple; self.now = now; self.defaults = defaults
        recordingWithoutSetup = defaults.bool(forKey: "account.recordNow")
        if let devicesTransport = transport as? any AccountDevicesTransport {
            deviceModel = AccountDevicesModel(database: database, token: { [weak self] in self?.ordinarySession?.token }, transport: devicesTransport,
                                          apple: apple, passkeyAuthorization: self.passkeyAuthorization, signedOut: { [weak self] used in self?.serverEndedSession(token: used) })
        }
        if let passkeyTransport = transport as? any PasskeyTransport {
            passkeyModel = PasskeysModel(database: database, session: { [weak self] in self?.ordinarySession }, transport: passkeyTransport,
                                    proofTransport: transport as? any AccountDevicesTransport, authorization: self.passkeyAuthorization,
                                    apple: apple, signedOut: { [weak self] used in self?.serverEndedSession(token: used) }, now: now)
        }
        do {
            session = try AccountConfiguration.savedSession(sessions: sessions, membership: self.hostedMembership)
            let profile = try database.queue.read { try Row.fetchOne($0, sql: "SELECT account_id FROM profile WHERE id=1") }
            resumeNeeded = session != nil && profile == nil
            let transfer = archiveRoot?.appendingPathComponent("archive/transfer-a8a")
            let missingProfileID = try profileKeys.readProfileID() == nil
            if profile != nil, !isHostedAccount, session == nil || missingProfileID || transfer.map({ FileManager.default.fileExists(atPath: $0.path) }) == true {
                transferRequired = true
                if let transfer, let account: String = profile?["account_id"] { try ArchiveFiles.write(Data(account.utf8), to: transfer) }
            }
            try refreshStep()
        }
        catch { message = "Unlock this iPhone and try again. Your saved account is unchanged." }
    }
    /// Settings reads the local profile; sign-in names never come from Apple.
    var settingsName: String {
        (try? database.queue.read { try String.fetchOne($0, sql: "SELECT display_name FROM profile WHERE id=1") }) ?? "Recap"
    }
    var settingsAudioStore: String {
        (try? database.queue.read { try String.fetchOne($0, sql: "SELECT audio_store FROM profile WHERE id=1") }) ?? "none"
    }
    var keyRecoveryStatus: ArchiveKeyRecoveryStatus {
        do {
            guard let row = try database.queue.read({ try Row.fetchOne($0,
                sql: "SELECT account_id,account_key_id FROM profile WHERE id=1") }),
                  let accountID: String = row["account_id"], let id: String = row["account_key_id"] else { return .missing }
            guard session.map({ $0.accountID == accountID }) ?? true else { return .unavailable }
            // The live restore store shares these account-scoped items. Never use
            // the unscoped legacy key as proof that this account is recoverable.
            guard let store = restoreKeys as? AccountKeyStore else { return .unavailable }
            return store.recoveryStatus(accountID: accountID, keyID: id)
        } catch { return .unavailable }
    }
    /// Re-read readiness after the recovery code is saved or tested elsewhere in the app.
    func reloadStep() { try? refreshStep() }
    private func refreshStep() throws {
        guard let session else { step = .signIn; return }
        let profile = try database.queue.read { try Row.fetchOne($0, sql: "SELECT account_id,recovery_verified_at FROM profile WHERE id=1") }
        if let profile {
            guard let account: String = profile["account_id"], account == session.accountID else { throw AccountError.differentAccount }
            if isHostedAccount { step = .ready; return }
            // Key adoption decides readiness; profile creation alone is never backup completion.
            if transferRequired { step = .restoreRequired }
            else if (profile["recovery_verified_at"] as Int64?) != nil { step = .ready }
            else { step = .keyAdoption }
        } else { step = isHostedAccount || (session.created && !resumeNeeded) ? .profileDetails : .restoreRequired }
    }
    /// FGT2: while rewrites a delete's sweep queued are held, bring those recaps back from the backup made
    /// before the delete (no AI cost). A connection failure leaves them held for the next launch.
    /// FGT3: a backup that can't be used leaves them held too and tells the owner, who may choose a paid rewrite.
    @Published private(set) var sweptRecapsProblem: RecapRecovery.Problem?
    /// FGT4: "Not Now" on the older-recaps question holds until the app is next launched.
    private var unmatchedDismissed = false
    func recoverSweptRecaps() async {
        guard ordinarySession != nil, step == .ready else { return }
        guard (try? await database.queue.read({ try RecapRecovery.pending($0) })) == true else { await askAboutWaiting(); return }
        do {
            guard let restore else { throw RecapRecovery.Problem.noArchive }
            _ = try await restore.recoverSweptRecaps()
            sweptRecapsProblem = nil
            await askAboutWaiting()
        } catch let problem as RecapRecovery.Problem {
            sweptRecapsProblem = problem
        } catch {}
    }
    /// Older recaps no backup holds: their count goes to the owner, who chooses whether AI rewrites them.
    private func askAboutWaiting() async {
        let count = (try? await database.queue.read({ try RecapRecovery.waiting($0) })) ?? 0
        let summaries = (try? await database.queue.read({ try RecapRecovery.waitingSummaries($0) })) ?? 0
        sweptRecapsProblem = count + summaries > 0 && !unmatchedDismissed ? .unmatched(count, summaries: summaries) : nil
    }
    /// The owner's choice after a `sweptRecapsProblem`: the held recaps are rewritten by AI, once.
    func rewriteHeldRecaps() async {
        _ = try? await database.queue.write { try RecapRecovery.releaseHeld($0, now: Int64((Date().timeIntervalSince1970 * 1000).rounded())) }
        sweptRecapsProblem = nil
    }
    /// FGT5: the owner keeps the unrestored recaps as they are; nothing held is sent and the gate opens.
    func keepHeldRecaps() async {
        _ = try? await database.queue.write { try RecapRecovery.keepAsTheyAre($0, now: Int64((Date().timeIntervalSince1970 * 1000).rounded())) }
        sweptRecapsProblem = nil
    }
    func dismissSweptRecapsProblem() {
        if case .unmatched = sweptRecapsProblem { unmatchedDismissed = true }
        sweptRecapsProblem = nil
    }
    /// A saved `created: true` describes the original sign-in, not an empty installation today.
    /// Ask the server before treating an empty database as an interrupted brand-new setup.
    func resumeSavedAccount() async {
        guard resumeNeeded, !busy, let captured = ordinarySession,
              let backend = restoreBackend ?? archive?.linode else { return }
        busy = true; defer { busy = false }
        do {
            _ = try await backend.state()
            let registry = try await restoreKeyTransport.registry(token: captured.token)
            guard session == captured else { return }
            resumeNeeded = false
            if captured.created, registry.hasNoSetup {
                step = .profileDetails
            } else { step = .restoreRequired }
        } catch ArchiveBackendError.refused(401, _) { try? clearSession() }
        catch { message = "Connect to bring back your Recap account. Your saved session and keys are unchanged." }
    }
    private func hostedSignInOrigin() throws -> URL? {
        guard RecapServerChoice.state == .build else { return nil }
        if let origin = try? hostedMembership.read()?.origin { return origin }
        return try sessions.retainedIssuingOrigin()
    }
    func signIn(anchor: UIWindow) async {
        guard !busy else { return }
        busy = true; message = nil; signInFailure = nil
        // A background passkey options request must not take over after an explicit Apple attempt.
        generation += 1
        let attempt = generation
        defer { busy = false }
        do {
            // Leaving pauses hosted processing; it does not change the account's issuing server.
            let origin = try hostedSignInOrigin()
            let signInTransport: any AccountTransport = origin.map { hostedTransport?($0) ?? RecapAccountTransport(baseURL: $0) } ?? transport
            let nonce: AppleNonce
            do { nonce = try await signInTransport.nonce() }
            catch { if attempt == generation { signInFailure = .serverUnavailable }; return }
            guard nonce.expiresAt > Int64(now().timeIntervalSince1970 * 1000) else { throw AccountError.expiredNonce }
            let credential = try await apple.authorize(nonce: nonce.nonce, anchor: anchor)
            guard attempt == generation else { return }
            guard nonce.expiresAt > Int64(now().timeIntervalSince1970 * 1000) else { throw AccountError.expiredNonce }
            let reply: AppleSignInReply
            do {
                reply = try await signInTransport.signIn(AppleSignInBody(identityToken: credential.identityToken, nonce: nonce.nonce,
                    user: credential.user, authorizationCode: credential.authorizationCode, deviceLabel: UIDevice.current.model))
            } catch AccountError.signupsClosed {
                if attempt == generation { signInFailure = .signupsClosed }
                return
            } catch {
                if attempt == generation { signInFailure = .serverUnavailable }
                return
            }
            guard attempt == generation else { try? await signInTransport.endSession(token: reply.token); return }
            try await accept(reply, appleUser: credential.user, transport: signInTransport, issuingOrigin: origin)
            await deletion?.refresh()
        } catch AccountError.cancelled { }
        catch AccountError.differentAccount { message = "This iPhone holds another Recap account. Sign in with the Apple Account you used before." }
        catch { message = "Sign in with Apple didn’t finish. Try again." }
    }
    /// Passkey assertions enter the same session/profile binding as Apple, without an Apple credential-state check.
    /// `quietly`: the automatic offer when the sign-in screen opens. iOS shows its passkey sheet only when
    /// a Recap passkey is already on this iPhone or in iCloud Keychain, so a returning owner signs in with
    /// the passkey they have; with none, nothing appears and no message is shown.
    func signInWithPasskey(anchor: UIWindow, quietly: Bool = false) async {
        guard !busy, canUseBundledPasskeys, let passkeyTransport = transport as? any PasskeyTransport else { return }
        var prefetched: PasskeyAssertionOptions?
        if quietly {
            guard step == .signIn, session == nil, !quietPasskeyTried else { return }
            quietPasskeyTried = true
            // Fetched before showing any progress: offline or slow, the sign-in buttons stay as they are.
            let asked = generation
            guard let options = try? await passkeyTransport.passkeySignInOptions(), !busy, step == .signIn, session == nil,
                  asked == generation, canUseBundledPasskeys else { return }
            prefetched = options
        }
        busy = true; message = nil; signInFailure = nil
        let attempt = generation
        defer { busy = false }
        do {
            let options: PasskeyAssertionOptions
            if let prefetched { options = prefetched } else { options = try await passkeyTransport.passkeySignInOptions() }
            guard attempt == generation else { return }
            let credential = try await passkeyAuthorization.assert(options: options, anchor: anchor)
            guard attempt == generation else { return }
            let reply = try await passkeyTransport.signInWithPasskey(credential, deviceLabel: UIDevice.current.model)
            guard attempt == generation else { try? await transport.endSession(token: reply.token); return }
            try await accept(reply, appleUser: "")
        } catch AccountError.cancelled { }
        catch let error where quietly && (error as? AccountError) != .differentAccount { }
        catch PasskeyError.noPasskey { message = "No Recap account uses a passkey here. Continue with Apple to create one." }
        catch AccountError.missingCredential { message = "No passkey is available here. Continue with Apple, or try your passkey again." }
        catch AccountError.differentAccount { message = "This iPhone holds another Recap account. Use a passkey for the account you used before." }
        catch { message = "Sign in with a passkey didn’t finish. Check your connection and try again." }
    }
    /// Current privacy switch, read for discovering hosted usage without sending content.
    func onDeviceOnlyEnabled() -> Bool {
        (try? database.queue.read { try ServerProcessingMode.onDeviceOnly($0) }) ?? true
    }

    private enum HostedInvitationSetup: Equatable {
        case fresh
        case deleted(HostedCloudDeletedEnrollment, hasProfile: Bool)

        var expectedAccountID: String? {
            if case .deleted(let enrollment, _) = self { return enrollment.accountID }
            return nil
        }
    }

    func canJoinHosted(configuration: HostedCloudConfiguration) -> Bool {
        hostedInvitationSetup(configuration: configuration) != nil
    }

    /// A new invitation may enroll a fresh phone or the exact hosted binding that completed deletion.
    private func hostedInvitationSetup(configuration: HostedCloudConfiguration) -> HostedInvitationSetup? {
        do {
            guard serverChoice() == .build, try RecapServerChoiceStore(items: hostedMembership.items).read() == nil,
                  try hostedMembership.read() == nil,
                  try HostedDeletionReceiptStore(items: hostedMembership.items).read() == nil else { return nil }
            let profile = try database.queue.read { try Row.fetchOne($0, sql: "SELECT account_id FROM profile WHERE id=1") }
            let stored = try sessions.read()
            let issuer = try sessions.retainedIssuingOrigin()
            if let deleted = try hostedMembership.deletedEnrollment() {
                guard deleted.origin == configuration.origin, issuer == nil || issuer == deleted.origin,
                      profile == nil || (profile?["account_id"] as String?) == deleted.accountID else { return nil }
                for existing in [stored, session].compactMap({ $0 }) {
                    guard existing.issuingOrigin == deleted.origin, existing.accountID == deleted.accountID else { return nil }
                }
                return .deleted(deleted, hasProfile: profile != nil)
            }
            return HostedCloudEligibility.mayJoin(server: serverChoice(), hasSession: stored != nil || session != nil || issuer != nil,
                                                   hasProfile: profile != nil) ? .fresh : nil
        } catch { return nil }
    }

    /// Turning hosted processing back on keeps this iPhone's current setup. A session on another server or for
    /// another account, or a server chosen on the sign-in page, leaves it in the existing "Keep using your server" state.
    func canRejoinHosted(configuration: HostedCloudConfiguration) -> Bool {
        guard let membership = try? hostedMembership.read() else { return false }
        return canRejoinHosted(membership, configuration: configuration)
    }

    private func canRejoinHosted(_ membership: HostedCloudMembership, configuration: HostedCloudConfiguration) -> Bool {
        guard membership.origin == configuration.origin else { return false }
        guard serverChoice() == .build else { return false }
        let stored: AccountSession?
        do {
            // Re-read the Keychain in case another screen changed the binding while Apple was open.
            guard try RecapServerChoiceStore(items: hostedMembership.items).read() == nil,
                  try HostedDeletionReceiptStore(items: hostedMembership.items).read() == nil,
                  let current = try hostedMembership.read(), current.origin == membership.origin,
                  current.session.accountID == membership.session.accountID, current.joinedAt == membership.joinedAt,
                  !current.active else { return false }
            stored = try sessions.read()
        } catch { return false }
        if let stored, !hostedSession(stored, matches: membership) { return false }
        if let session, !hostedSession(session, matches: membership) { return false }
        return true
    }

    private func hostedSession(_ current: AccountSession, matches membership: HostedCloudMembership) -> Bool {
        guard current.accountID == membership.session.accountID else { return false }
        return current.issuingOrigin == membership.origin
            || (current.issuingOrigin == nil && current.token == membership.session.token)
    }

    /// Redeem the invitation only after Apple verification and nonce acceptance have signed this iPhone in.
    /// The separate hosted record is saved before this returns; a failure there signs out so a retry stays clean.
    func joinHosted(code: String, anchor: UIWindow, configuration: HostedCloudConfiguration) async throws -> HostedCloudMembership {
        guard !busy, let setup = hostedInvitationSetup(configuration: configuration) else {
            throw HostedCloudJoinFailure.existingSetup
        }
        let validateSetup = {
            guard self.hostedInvitationSetup(configuration: configuration) == setup else {
                throw HostedCloudJoinFailure.existingSetup
            }
        }
        guard let entered = HostedCloudConfiguration.invitationCode(code) else { throw HostedCloudJoinFailure.invalidInvitation }
        busy = true; message = nil; signInFailure = nil
        generation += 1
        let attempt = generation
        defer { busy = false }
        let joinTransport = hostedTransport?(configuration.origin) ?? RecapAccountTransport(baseURL: configuration.origin)
        do {
            let nonce = try await joinTransport.nonce()
            guard attempt == generation else { throw HostedCloudJoinFailure.cancelled }
            guard nonce.expiresAt > Int64(now().timeIntervalSince1970 * 1000) else { throw AccountError.expiredNonce }
            let credential = try await apple.authorize(nonce: nonce.nonce, anchor: anchor)
            guard attempt == generation else { throw HostedCloudJoinFailure.cancelled }
            guard nonce.expiresAt > Int64(now().timeIntervalSince1970 * 1000) else { throw AccountError.expiredNonce }
            try validateSetup()
            let body = AppleSignInBody(identityToken: credential.identityToken, nonce: nonce.nonce, user: credential.user,
                                       authorizationCode: credential.authorizationCode, deviceLabel: UIDevice.current.model,
                                       inviteCode: entered, expectedAccountId: setup.expectedAccountID)
            let reply: AppleSignInReply
            do { reply = try await joinTransport.signIn(body) }
            catch AccountError.inviteInvalid { throw HostedCloudJoinFailure.invalidInvitation }
            catch AccountError.cancelled { throw HostedCloudJoinFailure.cancelled }
            catch AccountError.deletionInProgress { throw HostedCloudJoinFailure.deletionInProgress }
            catch AccountError.differentAccount { throw HostedCloudJoinFailure.differentAccount }
            catch { throw HostedCloudJoinFailure.unavailable }
            guard attempt == generation else { try? await joinTransport.endSession(token: reply.token); throw HostedCloudJoinFailure.cancelled }
            if let expected = setup.expectedAccountID, reply.accountId != expected || reply.created {
                try? await joinTransport.endSession(token: reply.token)
                throw HostedCloudJoinFailure.differentAccount
            }
            do {
                try validateSetup()
                try await ensureHostedWriter(transport: joinTransport, token: reply.token, anchor: anchor)
            } catch let failure as HostedCloudJoinFailure {
                try? await joinTransport.endSession(token: reply.token)
                throw failure
            } catch AccountError.cancelled {
                try? await joinTransport.endSession(token: reply.token)
                throw HostedCloudJoinFailure.cancelled
            } catch {
                try? await joinTransport.endSession(token: reply.token)
                throw HostedCloudJoinFailure.unavailable
            }
            guard attempt == generation else { try? await joinTransport.endSession(token: reply.token); throw HostedCloudJoinFailure.cancelled }
            let previous: AccountSession?
            do { previous = try sessions.read() }
            catch {
                try? await joinTransport.endSession(token: reply.token)
                throw error
            }
            try await accept(reply, appleUser: credential.user, transport: joinTransport,
                             issuingOrigin: configuration.origin, beforeSave: validateSetup)
            guard attempt == generation else { throw HostedCloudJoinFailure.cancelled }
            guard let signedIn = session, signedIn.accountID == reply.accountId, signedIn.token == reply.token else {
                throw HostedCloudJoinFailure.unavailable
            }
            let membership = HostedCloudMembership(origin: configuration.origin, session: signedIn,
                                                   joinedAt: Int64(now().timeIntervalSince1970 * 1000), active: true)
            do { try hostedMembership.save(membership) }
            catch {
                if let previous {
                    try? sessions.save(previous)
                    session = previous
                    reloadStep()
                } else {
                    try? clearSession(retainIssuer: false)
                }
                try? await joinTransport.endSession(token: reply.token)
                throw HostedCloudJoinFailure.unavailable
            }
            if let hostedSetupSaved { hostedSetupSaved() }
            else if self === Self.shared { ProviderSettings.cloudSetupSaved(.standard) }
            return membership
        } catch let failure as HostedCloudJoinFailure {
            throw failure
        } catch AccountError.cancelled {
            throw HostedCloudJoinFailure.cancelled
        } catch {
            throw HostedCloudJoinFailure.unavailable
        }
    }

    /// Turns hosted processing back on for an account that is already enrolled after leaving. The server
    /// keeps the enrollment, so no invitation is spent. Signs in with Apple again on the hosted server
    /// only when this iPhone has no session, checks enrollment and writer, then starts hosted processing
    /// from now so recordings made while it was off stay off it.
    func turnOnHosted(anchor: UIWindow, configuration: HostedCloudConfiguration) async throws -> HostedCloudMembership {
        guard !busy else { throw HostedCloudRejoinFailure.unavailable }
        let saved: HostedCloudMembership
        do {
            guard let found = try hostedMembership.read(), found.origin == configuration.origin else {
                throw HostedCloudRejoinFailure.notEnrolled
            }
            saved = found
        } catch let failure as HostedCloudRejoinFailure { throw failure }
        catch { throw HostedCloudRejoinFailure.unavailable }
        guard !saved.active else { return saved }
        busy = true; message = nil; signInFailure = nil
        generation += 1
        let attempt = generation
        defer { busy = false }
        guard canRejoinHosted(saved, configuration: configuration) else { throw HostedCloudRejoinFailure.serverConnected }
        let origin = configuration.origin
        let hosted = hostedTransport?(origin) ?? RecapAccountTransport(baseURL: origin)
        do {
            var current: AccountSession
            if let session, session.accountID == saved.session.accountID, !session.token.isEmpty {
                current = session
            } else {
                current = try await signInHostedAgain(expectedAccountID: saved.session.accountID, origin: origin,
                                                      configuration: configuration, transport: hosted, anchor: anchor, attempt: attempt)
            }
            try ensureRejoinStillAllowed(saved, configuration: configuration)
            let firstCheck = try await enrollmentCheck(origin: origin, token: current.token, attempt: attempt)
            if firstCheck == .signedOut {
                // The saved sign-in ended on the server; use Apple again on the hosted server.
                current = try await signInHostedAgain(expectedAccountID: saved.session.accountID, origin: origin,
                                                      configuration: configuration, transport: hosted, anchor: anchor, attempt: attempt)
                let secondCheck = try await enrollmentCheck(origin: origin, token: current.token, attempt: attempt)
                guard secondCheck == .enrolled else { throw HostedCloudRejoinFailure.unavailable }
            }
            guard attempt == generation else { throw HostedCloudRejoinFailure.cancelled }
            try ensureRejoinStillAllowed(saved, configuration: configuration)
            do { try await ensureHostedWriter(transport: hosted, token: current.token, anchor: anchor) }
            catch AccountError.cancelled { throw HostedCloudRejoinFailure.cancelled }
            catch AccountError.differentAccount { throw HostedCloudRejoinFailure.differentAccount }
            catch { throw HostedCloudRejoinFailure.unavailable }
            guard attempt == generation else { throw HostedCloudRejoinFailure.cancelled }
            try ensureRejoinStillAllowed(saved, configuration: configuration)
            let joinedAt = Int64(now().timeIntervalSince1970 * 1000)
            guard let membership = hostedMembership.update(origin: origin, accountID: saved.session.accountID, { member in
                member = HostedCloudMembership(origin: member.origin, session: current, joinedAt: joinedAt, active: true,
                                               endsAt: member.endsAt, offeredFeatures: member.offeredFeatures)
            }) else { throw HostedCloudRejoinFailure.unavailable }
            if let hostedSetupSaved { hostedSetupSaved() }
            else if self === Self.shared { ProviderSettings.cloudSetupSaved(.standard) }
            return membership
        } catch let failure as HostedCloudRejoinFailure {
            throw failure
        } catch AccountError.cancelled {
            throw HostedCloudRejoinFailure.cancelled
        } catch {
            throw HostedCloudRejoinFailure.unavailable
        }
    }

    private func ensureRejoinStillAllowed(_ membership: HostedCloudMembership,
                                          configuration: HostedCloudConfiguration) throws {
        guard canRejoinHosted(membership, configuration: configuration) else {
            throw HostedCloudRejoinFailure.serverConnected
        }
    }

    private enum HostedEnrollmentCheck { case enrolled, signedOut }

    private func enrollmentCheck(origin: URL, token: String, attempt: Int) async throws -> HostedEnrollmentCheck {
        guard attempt == generation else { throw HostedCloudRejoinFailure.cancelled }
        do { try await hostedUsage.checkEnrollment(origin: origin, token: token); return .enrolled }
        catch HostedCloudUsageClient.Failure.signedOut { return .signedOut }
        catch HostedCloudUsageClient.Failure.notEnrolled { throw HostedCloudRejoinFailure.notEnrolled }
        catch { throw HostedCloudRejoinFailure.unavailable }
    }

    private func signInHostedAgain(expectedAccountID: String, origin: URL, configuration: HostedCloudConfiguration,
                                    transport: any AccountTransport, anchor: UIWindow,
                                    attempt: Int) async throws -> AccountSession {
        let membership: HostedCloudMembership
        do {
            guard let saved = try hostedMembership.read(), saved.origin == configuration.origin else {
                throw HostedCloudRejoinFailure.serverConnected
            }
            membership = saved
        } catch let failure as HostedCloudRejoinFailure { throw failure }
        catch { throw HostedCloudRejoinFailure.serverConnected }
        try ensureRejoinStillAllowed(membership, configuration: configuration)
        let nonce: AppleNonce
        do { nonce = try await transport.nonce() }
        catch { throw HostedCloudRejoinFailure.unavailable }
        guard attempt == generation else { throw HostedCloudRejoinFailure.cancelled }
        guard nonce.expiresAt > Int64(now().timeIntervalSince1970 * 1000) else { throw AccountError.expiredNonce }
        let credential: AppleAccountCredential
        do { credential = try await apple.authorize(nonce: nonce.nonce, anchor: anchor) }
        catch AccountError.cancelled { throw HostedCloudRejoinFailure.cancelled }
        catch { throw HostedCloudRejoinFailure.unavailable }
        guard attempt == generation else { throw HostedCloudRejoinFailure.cancelled }
        guard nonce.expiresAt > Int64(now().timeIntervalSince1970 * 1000) else { throw AccountError.expiredNonce }
        try ensureRejoinStillAllowed(membership, configuration: configuration)
        let reply: AppleSignInReply
        do {
            reply = try await transport.signIn(AppleSignInBody(identityToken: credential.identityToken, nonce: nonce.nonce,
                user: credential.user, authorizationCode: credential.authorizationCode, deviceLabel: UIDevice.current.model))
        } catch AccountError.cancelled { throw HostedCloudRejoinFailure.cancelled }
        catch AccountError.differentAccount { throw HostedCloudRejoinFailure.differentAccount }
        catch { throw HostedCloudRejoinFailure.unavailable }
        guard attempt == generation else {
            try? await transport.endSession(token: reply.token)
            throw HostedCloudRejoinFailure.cancelled
        }
        guard reply.accountId == expectedAccountID else {
            try? await transport.endSession(token: reply.token)
            throw HostedCloudRejoinFailure.differentAccount
        }
        do { try ensureRejoinStillAllowed(membership, configuration: configuration) }
        catch {
            try? await transport.endSession(token: reply.token)
            throw error
        }
        do {
            try await accept(reply, appleUser: credential.user, transport: transport, issuingOrigin: origin) {
                try self.ensureRejoinStillAllowed(membership, configuration: configuration)
            }
        } catch let failure as HostedCloudRejoinFailure { throw failure }
        catch AccountError.cancelled { throw HostedCloudRejoinFailure.cancelled }
        catch AccountError.differentAccount { throw HostedCloudRejoinFailure.differentAccount }
        catch { throw HostedCloudRejoinFailure.unavailable }
        guard let signedIn = session, signedIn.accountID == expectedAccountID else {
            throw HostedCloudRejoinFailure.unavailable
        }
        return signedIn
    }

    /// Hosted jobs require this session to be the account writer. A newly created account already is;
    /// an existing Recap account on another phone is moved only after fresh Apple proof shown to the person.
    private func ensureHostedWriter(transport: any AccountTransport, token: String, anchor: UIWindow) async throws {
        guard let writer = transport as? any AccountWriterTransport else { return }
        let overview = try await writer.overview(token: token)
        guard !overview.writer else { return }
        let nonce = try await writer.proofNonce(token: token)
        guard nonce.expiresAt > Int64(now().timeIntervalSince1970 * 1000) else { throw AccountError.expiredNonce }
        let credential = try await apple.authorize(nonce: nonce.nonce, anchor: anchor)
        guard nonce.expiresAt > Int64(now().timeIntervalSince1970 * 1000) else { throw AccountError.expiredNonce }
        try await writer.proveWithApple(AppleProofBody(identityToken: credential.identityToken, nonce: nonce.nonce, user: credential.user), token: token)
        try await writer.claimWriter(token: token)
    }

    private func accept(_ reply: AppleSignInReply, appleUser: String, transport: (any AccountTransport)? = nil,
                        issuingOrigin: URL? = nil, beforeSave: (() throws -> Void)? = nil) async throws {
        guard !reply.token.isEmpty, !reply.accountId.isEmpty else { throw AccountError.response }
        let active = transport ?? self.transport
        let attempt = generation
        let next = AccountSession(token: reply.token, accountID: reply.accountId, appleUser: appleUser, created: reply.created,
                                  issuingOrigin: issuingOrigin)
        let profile = try await database.queue.read { try Row.fetchOne($0, sql: "SELECT account_id FROM profile WHERE id=1") }
        guard attempt == generation else { try? await active.endSession(token: reply.token); return }
        if let profile, (profile["account_id"] as String?) != reply.accountId {
            try? await active.endSession(token: reply.token)
            throw AccountError.differentAccount
        }
        do {
            try beforeSave?()
            try sessions.save(next)
        } catch { try? await active.endSession(token: reply.token); throw error }
        session = next; credentialWarning = nil; lastCredentialCheck = nil
        resumeNeeded = false
        // Keep a hosted member's bearer current after signing back in to the same account; inactive stays inactive.
        if let membership = try? hostedMembership.read(), membership.session.accountID == next.accountID,
           issuingOrigin == membership.origin {
            // Atomic with Leave and cached-fact updates: keep whatever active and cached facts are stored now.
            hostedMembership.update(origin: membership.origin, accountID: next.accountID) { current in
                current = HostedCloudMembership(origin: current.origin, session: next, joinedAt: current.joinedAt,
                                                active: current.active, endsAt: current.endsAt,
                                                offeredFeatures: current.offeredFeatures)
            }
        }
        try refreshStep()
        finishRestore()
    }
    private func claim(_ captured: AccountSession, anchor: UIWindow?, requireProof: Bool = false) async throws {
        guard session == captured else { throw ArchiveRestoreError.changed }
        if !requireProof {
            do { try await recoveryServer.claimWriter(token: captured.token); return }
            catch RecoveryServerError.proofNeeded { /* Server clock is authoritative. */ }
        }
        guard let anchor else { throw AccountError.unavailable }
        let nonce = try await recoveryServer.proofNonce(token: captured.token)
        let credential = try await apple.authorize(nonce: nonce.nonce, anchor: anchor)
        guard session == captured else { throw ArchiveRestoreError.changed }
        try await recoveryServer.proveWithApple(token: captured.token, identityToken: credential.identityToken, nonce: nonce.nonce, user: credential.user)
        guard session == captured else { throw ArchiveRestoreError.changed }
        try await recoveryServer.claimWriter(token: captured.token)
    }
    func restoreAccount(anchor: UIWindow?) async {
        guard !busy, let captured = session, let restore else { return }
        busy = true; message = nil; defer { busy = false }
        if transferRequired {
            do {
                let profileID = try await database.queue.read { try String.fetchOne($0, sql: "SELECT uid FROM profile WHERE id=1 AND account_id=?", arguments: [captured.accountID]) }
                guard let profileID else { throw ArchiveRestoreError.differentAccount }
                let (key, master) = try await restore.checkedKey(captured, localProfile: profileID)
                try await claim(captured, anchor: anchor)
                guard session == captured else { throw ArchiveRestoreError.changed }
                let state = try await (restoreBackend ?? archive!.linode).state()
                guard state.writer else { throw ArchiveRestoreError.changed }
                // Persisted receipt is written before adding the device profile id, so a kill
                // anywhere before claim completion returns to this transfer path.
                try ArchiveRestore.resetDeviceState(database, session: captured, key: key, master: master, epoch: state.epoch,
                    now: Int64(now().timeIntervalSince1970 * 1000), clearAudioPaths: false)
                if try restoreKeys.readProfileID() == nil { try restoreKeys.addProfileID(master.profileID) }
                if let archiveRoot {
                    let transfer = archiveRoot.appendingPathComponent("archive/transfer-a8a")
                    if FileManager.default.fileExists(atPath: transfer.path) { try FileManager.default.removeItem(at: transfer) }
                }
                transferRequired = false; step = .ready
            } catch { message = "Couldn’t use this iPhone for Recap. Your copied data is unchanged. Try again when connected." }
        } else {
            // Durable before any download: a kill or force-close mid-restore picks up again by itself.
            defaults.set(true, forKey: Self.restoreRequestedKey)
            await restore.restore { [self] in try await claim(captured, anchor: anchor) }
            defaults.set(false, forKey: Self.restoreRequestedKey)
            finishRestore()
        }
    }
    static let restoreRequestedKey = "account.restoreRequested"
    /// A restore interrupted before its completion marker is saved remains pending.
    /// The restore screen starts it again automatically.
    var restoreInterrupted: Bool {
        defaults.bool(forKey: Self.restoreRequestedKey) && step == .restoreRequired && !transferRequired
            && restore.map { $0.phase == .idle } ?? false
    }
    /// Installs a staged restore in place when this install has nothing of its own, then moves on
    /// to the app. Otherwise the restore stays staged and the next launch installs it.
    func finishRestore() {
        guard let restore, restore.phase == .readyToReopen, session != nil, restore.finishInPlace() else { return }
        defaults.set(false, forKey: Self.restoreRequestedKey)
        // The restored account's conversation-ending choices apply now, read here rather than on the next drain.
        let ending = ConversationEndingSettings.shared
        ending.reload(); _ = ending.mode; _ = ending.clips
        resumeNeeded = false; transferRequired = false
        do { try refreshStep() } catch { message = "Unlock this iPhone and try again. Your saved account is unchanged." }
    }
    func saveProfile(name: String, color: String) throws {
        guard !busy, step == .profileDetails, let session else { throw AccountError.unavailable }
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 64,
              !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              ["Cyan", "Blue", "Purple", "Pink", "Orange", "Green"].contains(color) else { throw AccountError.invalidName }
        // Add-only id survives a kill before INSERT. The account key belongs to K2a, not this step.
        if try profileKeys.readProfileID() == nil { try profileKeys.addProfileID(try ArchiveIdentity.newProfileID()) }
        guard let id = try profileKeys.readProfileID() else { throw AccountError.unavailable }
        try database.queue.write { db in
            try db.execute(sql: "INSERT INTO profile(id,uid,display_name,color,created_at,account_id,upload_on_cellular) VALUES(1,?,?,?,?,?,1)",
                           arguments: [id, name, color, Int64(now().timeIntervalSince1970 * 1000), session.accountID])
        }
        try refreshStep()
    }
    func adoptKey() async {
        guard deletion?.busy != true, !busy, let session = ordinarySession, let keyAdoption, step == .keyAdoption || step == .recoveryCode else { return }
        busy = true; defer { busy = false }
        do {
            let row = try await database.queue.read { try Row.fetchOne($0, sql: "SELECT uid,account_key_id,account_key_check FROM profile WHERE id=1 AND account_id=?", arguments: [session.accountID]) }
            guard let row else { return }
            let profileID: String = row["uid"]
            await keyAdoption.arrive(session: session, profileID: profileID, boundKeyID: row["account_key_id"], boundKeyCheck: row["account_key_check"])
            guard self.session == session, keyAdoption.state == .usable, let adopted = keyAdoption.adopted else { return }
            let keyCheck = try keyAdoption.masterKey().keyCheck
            try await database.queue.write { db in
                try db.execute(sql: "UPDATE profile SET account_key_id=?,key_id=?,account_key_check=? WHERE id=1 AND account_id=?", arguments: [adopted.keyID, adopted.ordinal, keyCheck, session.accountID])
            }
            step = .recoveryCode
        } catch { message = "Couldn’t save setup progress. Unlock this iPhone and try again." }
    }
    /// Only an installation preference; no profile id, key or profile row is created here.
    func recordNow() {
        recordingWithoutSetup = true; defaults.set(true, forKey: "account.recordNow")
        clearSignupsRefusal()
    }
    func clearSignupsRefusal() { if signInFailure == .signupsClosed { signInFailure = nil } }
    enum ServerChoiceResult: Equatable { case saved, notAnAddress, noAnswer, signedIn, notSaved, superseded }
    /// Bumped when the server sheet closes or a choice is saved, so a health check still in flight never saves.
    private var serverCheck = 0
    func abandonServerCheck() { serverCheck += 1 }
    /// The sign-in page's "Use Your Own Server": only while signed out, and only an https server whose
    /// `/v1/health` answers as Recap's. The build's own host is the same as no choice.
    func chooseServer(_ typed: String, check: RecapServerCheck = RecapServerCheck()) async -> ServerChoiceResult {
        guard session == nil, !isHostedAccount, !busy else { return .signedIn }
        guard let host = RecapServerChoice.normalized(typed) else { return .notAnAddress }
        if host == AccountConfiguration.bundledServerURL.host() { return useBuildServer() }
        let asked = serverCheck
        let answered = await check.answers(host: host)
        guard asked == serverCheck else { return .superseded }
        guard answered else { return .noAnswer }
        guard session == nil, !isHostedAccount, !busy else { return .signedIn }
        return save(host)
    }
    /// Back to the build's own server, while signed out.
    @discardableResult func useBuildServer() -> ServerChoiceResult {
        guard session == nil, !isHostedAccount, !busy else { return .signedIn }
        return save(nil)
    }
    private func save(_ host: String?) -> ServerChoiceResult {
        // The session in memory can be missing only because the Keychain was locked at launch: never put a new
        // server beside a saved session.
        do { guard try sessions.read() == nil else { return .signedIn } } catch { return .notSaved }
        do { try RecapServerChoice.set(host) } catch { return .notSaved }
        if host != nil, self === Self.shared { ProviderSettings.cloudSetupSaved(.standard) }
        serverCheck += 1
        // A sign-in that began against the old server never finishes against the new one.
        generation += 1
        serverHost = host; signInFailure = nil; message = nil; quietPasskeyTried = true
        return .saved
    }
    /// The choice is read from the Keychain, which may have been locked when this model was made.
    func reloadServerHost() {
        let host = RecapServerChoice.host
        let bundled = AccountConfiguration.usesBundledServer
        // A Keychain that unlocks into "no choice" leaves serverHost nil but turns passkeys back on.
        if bundled != onBundledServer { objectWillChange.send(); onBundledServer = bundled }
        if host != serverHost { serverHost = host }
    }
    private var onBundledServer = AccountConfiguration.usesBundledServer
    func resumeSetup() { recordingWithoutSetup = false; defaults.set(false, forKey: "account.recordNow") }
    private func transport(for ending: AccountSession) throws -> any AccountTransport {
        if let origin = ending.issuingOrigin {
            return hostedTransport?(origin) ?? RecapAccountTransport(baseURL: origin)
        }
        guard let membership = try? hostedMembership.read(), membership.session.token == ending.token else { return transport }
        return hostedTransport?(membership.origin) ?? RecapAccountTransport(baseURL: membership.origin)
    }
    func signOut() async {
        guard !busy, let ending = session else { return }
        busy = true; defer { busy = false }
        do {
            try await transport(for: ending).endSession(token: ending.token)
            try clearSession()
        } catch { message = "Couldn’t sign out. Connect to the internet and try again." }
    }
    /// The server answered 401 `signed-out` to this session's token: another iPhone ended it, or it idled out.
    /// Nothing local is deleted. A newer session saved meanwhile is left alone.
    func serverEndedSession(token used: String) {
        guard session?.token == used else { return }
        try? clearSession()
        message = "Recap is signed out on this iPhone. Sign in to keep backing up."
    }
    func didDeleteAccount() {
        keyAdoption?.reset(); generation += 1; session = nil; step = .signIn
        credentialWarning = nil; message = nil; recordingWithoutSetup = false
    }
    private func clearSession(retainIssuer: Bool = true) throws {
        // Persist the origin before dropping the bearer; deleting hosted data does not delete the ordinary account.
        if retainIssuer, let origin = session?.issuingOrigin { try sessions.retainIssuingOrigin(origin) }
        try sessions.remove() // Only the bearer item; archive, provider and account keys are untouched.
        keyReads.invalidate()
        keyAdoption?.reset()
        generation += 1; session = nil; step = .signIn; credentialWarning = nil; lastCredentialCheck = nil
        deviceModel?.reset(); passkeyModel?.reset()
        resumeNeeded = false
    }
    func checkCredential(force: Bool = false) async {
        guard deletion?.busy != true, !checkingCredential, let checking = session, !checking.appleUser.isEmpty,
              force || lastCredentialCheck.map({ now().timeIntervalSince($0) >= 3600 }) ?? true else { return }
        checkingCredential = true; defer { checkingCredential = false }
        lastCredentialCheck = now()
        do {
            let state = try await apple.credentialState(user: checking.appleUser)
            guard session == checking else { return }
            switch state {
            case .revoked:
                // Clear locally even offline. The server independently handles Apple's revocation notifications.
                try clearSession()
                try? await transport(for: checking).endSession(token: checking.token)
            case .notFound, .transferred: credentialWarning = "Check your Apple Account in Settings"
            case .authorized: credentialWarning = nil
            }
        } catch { /* Offline / transient errors keep the session and all local data. */ }
    }
}

/// A database-backed setting so the switch and upload queue share the synced profile value.
@MainActor final class BackupCellularSetting: ObservableObject {
    @Published private(set) var isOn: Bool
    private let database: RecapDatabase

    init(database: RecapDatabase) {
        self.database = database
        isOn = (try? Self.read(database)) ?? true
    }

    private static func read(_ database: RecapDatabase) throws -> Bool {
        try database.queue.read {
            try Bool.fetchOne($0, sql: "SELECT upload_on_cellular FROM profile WHERE id=1") ?? false
        }
    }

    /// Profile settings sync between the owner's iPhones; refresh whenever Settings becomes visible.
    func reload() {
        if let value = try? Self.read(database) { isOn = value }
    }

    func set(_ value: Bool) {
        do {
            try database.queue.write {
                try $0.execute(sql: "UPDATE profile SET upload_on_cellular=? WHERE id=1", arguments: [value])
            }
            isOn = value
        } catch {
            // Keep the displayed value aligned with the durable value if the write is refused.
        }
    }
}
