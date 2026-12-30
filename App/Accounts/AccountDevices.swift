import SwiftUI
import GRDB

/// Words for K4's rows and banners (mocks c08 and c13). Dates are passed in so tests can pin locale and zone.
struct AccountDeviceText {
    var locale: Locale = .current
    var timeZone: TimeZone = .current

    func day(_ ms: Int64) -> String {
        let formatter = DateFormatter()
        formatter.locale = locale; formatter.timeZone = timeZone
        formatter.setLocalizedDateFormatFromTemplate("MMMd")
        return formatter.string(from: Date(timeIntervalSince1970: Double(ms) / 1000))
    }
    private func how(_ method: String) -> String? {
        switch method { case "apple": return "with Apple"; case "passkey": return "with a passkey"; default: return nil }
    }
    func name(_ label: String) -> String { label.isEmpty ? "An iPhone" : label }
    func lines(for device: AccountSessionInfo) -> [String] {
        if device.current {
            return ["Active now" + (how(device.method).map { ", signed in " + $0 } ?? "")]
                + (device.writer ? ["Backs up your recaps"] : [])
        }
        return ["Last used " + day(device.lastUsedAt),
                "Signed in " + day(device.createdAt) + (how(device.method).map { " " + $0 } ?? "")]
            + (device.writer ? ["Backs up your recaps"] : [])
    }
    func lines(for connection: AccountConnection) -> [String] {
        ["Connected " + day(connection.createdAt), "Last used " + day(connection.lastUsedAt)]
    }

    struct Banner: Equatable { let title: String; let detail: String; let opensIPhones: Bool; let symbol: String }
    /// Every kind the server can record (001 and 003 migrations). A newer kind falls to a plain notice, still acknowledged.
    func banner(for event: AccountEvent) -> Banner {
        let when = day(event.at)
        let from = event.deviceLabel.isEmpty ? when + "." : when + " from " + event.deviceLabel + "."
        switch event.kind {
        case "passkey-added":
            return Banner(title: "A passkey was added", detail: from + " If it wasn’t you, review your passkeys.", opensIPhones: false, symbol: "key")
        case "passkey-removed":
            return Banner(title: "A passkey was removed", detail: from + " If it wasn’t you, review how you sign in.", opensIPhones: false, symbol: "key")
        case "apple-linked":
            return Banner(title: "Sign in with Apple was linked", detail: from + " If it wasn’t you, sign out your other iPhones.", opensIPhones: true, symbol: "apple.logo")
        case "session-started":
            let on = event.deviceLabel.isEmpty ? "another device" : event.deviceLabel
            return Banner(title: "Recap was signed in on " + on,
                          detail: when + (event.method.flatMap(how).map { ", " + $0 } ?? "") + ". If it wasn’t you, sign it out.",
                          opensIPhones: true, symbol: "iphone")
        case "session-ended":
            return Banner(title: name(event.deviceLabel) + " was signed out", detail: when + ". It no longer reads your backup.", opensIPhones: true, symbol: "iphone.slash")
        case "writer-claimed":
            return Banner(title: "Recap now backs up from " + (event.deviceLabel.isEmpty ? "another iPhone" : event.deviceLabel),
                          detail: when + ". If it wasn’t you, sign out the iPhones you don’t use.", opensIPhones: true, symbol: "iphone")
        case "deletion-cancelled":
            return Banner(title: "Account deletion was cancelled", detail: from + " Your account and backup stay as they are.", opensIPhones: false, symbol: "checkmark.circle")
        case "recovery-code-replaced":
            return Banner(title: "A new recovery code was made", detail: from + " The old code no longer works.", opensIPhones: false, symbol: "lock")
        default:
            return Banner(title: "Something changed on your account", detail: from, opensIPhones: true, symbol: "info.circle")
        }
    }
    /// The deletion banner (state, not event) already says it, so its event is acknowledged without a second banner.
    static func isSilent(_ kind: String) -> Bool { kind == "deletion-requested" }

    func deletionBanner(_ state: AccountDeletionState) -> Banner? {
        guard state.requestedAt != nil || state.reason == "no-method" else { return nil }
        let date = state.scheduledFor.map(day)
        if state.reason == "no-method" {
            return Banner(title: "No sign-in method is left", detail: "Recap’s server deletes this account" + (date.map { " on " + $0 } ?? " soon") + " unless one returns.",
                          opensIPhones: false, symbol: "exclamationmark.triangle")
        }
        return Banner(title: "Account deletion requested",
                      detail: "Recap’s server deletes your account and backup" + (date.map { " on " + $0 } ?? " soon") + ".",
                      opensIPhones: false, symbol: "exclamationmark.triangle")
    }
}

/// Signed-in iPhones, Claude connections, the offer after a writer claim and the account-event banners. All networking
/// goes through `AccountDevicesTransport`. Fresh proof is asked for only after the server says `proof-needed`.
@MainActor final class AccountDevicesModel: ObservableObject {
    enum Action: Equatable, Identifiable {
        case endSession(AccountSessionInfo), revokeConnection(AccountConnection), signOutOthers
        var id: String {
            switch self {
            case .endSession(let d): return "session-" + d.id
            case .revokeConnection(let c): return "connection-" + c.id
            case .signOutOthers: return "others"
            }
        }
    }
    @Published private(set) var devices: [AccountSessionInfo] = []
    @Published private(set) var connections: [AccountConnection] = []
    @Published private(set) var loading = false
    @Published private(set) var loadedOnce = false
    @Published private(set) var failure: String?
    @Published private(set) var notice: String?
    @Published private(set) var busy = false
    @Published private(set) var events: [AccountEvent] = []
    @Published private(set) var deletion: AccountDeletionState?
    @Published var proofFor: Action?
    @Published private(set) var proving = false
    @Published private(set) var proofMessage: String?
    @Published private(set) var claimOfferVisible = false
    let text: AccountDeviceText

    private let database: RecapDatabase
    private let token: () -> String?
    private let transport: any AccountDevicesTransport
    private let apple: any AppleAccountAuthorizing
    private let passkeyAuthorization: (any PasskeyAuthorizing)?
    var canProveWithPasskey: Bool { AccountConfiguration.usesBundledServer && transport is any PasskeyTransport && passkeyAuthorization != nil }
    private let signedOut: (String) -> Void
    private var memorySeen: Int64 = 0
    private var refreshing = false

    init(database: RecapDatabase, token: @escaping () -> String?, transport: any AccountDevicesTransport,
         apple: any AppleAccountAuthorizing, passkeyAuthorization: (any PasskeyAuthorizing)? = nil, text: AccountDeviceText = AccountDeviceText(), signedOut: @escaping (String) -> Void) {
        self.database = database; self.token = token; self.transport = transport; self.apple = apple
        self.text = text; self.signedOut = signedOut; self.passkeyAuthorization = passkeyAuthorization
    }

    /// Signing out on this iPhone: nothing of the account's lists stays in memory.
    func reset() {
        devices = []; connections = []; events = []; deletion = nil; notice = nil; failure = nil
        proofFor = nil; proofMessage = nil; claimOfferVisible = false; loadedOnce = false
    }
    var otherDevices: [AccountSessionInfo] { devices.filter { !$0.current } }

    /// Runs `body` with the session token. A 401 means the server ended this session, which the coordinator then clears.
    private func authed<T>(_ body: (String) async throws -> T) async throws -> T {
        guard let used = token() else { throw AccountCallError.signedOut }
        do { return try await body(used) }
        catch AccountCallError.signedOut { signedOut(used); throw AccountCallError.signedOut }
    }

    // MARK: Events. Each shows once, then is acknowledged; this iPhone remembers the acknowledgement in `profile.events_seen`.

    private func localSeen() async -> Int64 {
        let stored = (try? await database.queue.read { try Int64.fetchOne($0, sql: "SELECT events_seen FROM profile WHERE id=1") }) ?? nil
        return max(memorySeen, stored ?? 0)
    }
    private func markSeen(_ id: Int64) async {
        memorySeen = max(memorySeen, id)
        try? await database.queue.write { try $0.execute(sql: "UPDATE profile SET events_seen=max(coalesce(events_seen,0),?) WHERE id=1", arguments: [id]) }
    }

    func refreshEvents() async {
        guard !refreshing, token() != nil else { return }
        refreshing = true; defer { refreshing = false }
        do {
            let overview = try await authed { try await transport.overview(token: $0) }
            deletion = overview.deletion
            var seen = await localSeen()
            // An earlier acknowledgement that never reached the server: the event is not shown again, and the ack is retried.
            if overview.events.contains(where: { $0.id <= seen }) {
                _ = try? await authed { try await transport.acknowledgeEvents(upTo: seen, token: $0) }
            }
            let fresh = overview.events.filter { $0.id > seen }.sorted { $0.id < $1.id }
            let firstShown = fresh.first { !AccountDeviceText.isSilent($0.kind) }?.id ?? .max
            if let silent = fresh.filter({ AccountDeviceText.isSilent($0.kind) && $0.id < firstShown }).map(\.id).max() {
                await markSeen(silent); seen = silent
                _ = try? await authed { try await transport.acknowledgeEvents(upTo: silent, token: $0) }
            }
            let latest = await localSeen()
            events = fresh.filter { !AccountDeviceText.isSilent($0.kind) && $0.id > max(seen, latest) }
        } catch { /* Offline or busy: the banners already on screen stay; the next launch or foreground asks again. */ }
    }

    /// OK on the banner. The event leaves the screen first, so it cannot show twice even if the ack is slow or lost.
    func dismiss(_ event: AccountEvent) async {
        events.removeAll { $0.id <= event.id }
        await markSeen(event.id)
        _ = try? await authed { try await transport.acknowledgeEvents(upTo: event.id, token: $0) }
        if events.isEmpty { await refreshEvents() }
    }

    // MARK: Signed-in iPhones and Claude connections

    func load() async {
        guard !loading else { return }
        loading = true; failure = nil; defer { loading = false; loadedOnce = true }
        do {
            devices = try await authed { try await transport.sessions(token: $0) }
            connections = try await authed { try await transport.connections(token: $0) }
        } catch AccountCallError.signedOut {
        } catch { failure = "Couldn’t load. Check your connection and try again." }
    }

    func request(_ action: Action) async { notice = nil; await run(action) }

    private func execute(_ action: Action) async throws {
        switch action {
        case .endSession(let device):
            try await authed { try await transport.endOtherSession(id: device.id, token: $0) }
            devices.removeAll { $0.id == device.id }
            notice = text.name(device.deviceLabel) + " is signed out. It no longer reads your backup."
        case .revokeConnection(let connection):
            try await authed { try await transport.revokeConnection(id: connection.id, token: $0) }
            connections.removeAll { $0.id == connection.id }
            notice = connection.clientName + " is disconnected. It can no longer read or change your recaps."
        case .signOutOthers:
            for device in otherDevices {
                try await authed { try await transport.endOtherSession(id: device.id, token: $0) }
                devices.removeAll { $0.id == device.id }
            }
            claimOfferVisible = false
            notice = "Your other iPhones are signed out. They no longer read your backup."
        }
    }
    private func run(_ action: Action) async {
        guard !busy else { return }
        busy = true; defer { busy = false }
        do { try await execute(action); proofFor = nil; proofMessage = nil }
        catch AccountCallError.proofNeeded { proofFor = action; proofMessage = nil }
        catch AccountCallError.signedOut { proofFor = nil }
        catch AccountCallError.notFound { proofFor = nil; await reloadAfterGone() }
        catch { proofFor = nil; failure = "Couldn’t finish. Check your connection and try again." }
    }
    private func reloadAfterGone() async {
        busy = false; loading = false
        await load()
    }

    /// Continue with Apple on the fresh-proof sheet: a proof nonce, Apple's sheet, the proof, then the action once more.
    func confirmProof(anchor: UIWindow, usePasskey: Bool = false) async {
        guard let action = proofFor, !proving else { return }
        proving = true; proofMessage = nil
        do {
            if usePasskey {
                guard let transport = transport as? any PasskeyTransport, let passkeyAuthorization,
                      let used = token() else { throw AccountError.unavailable }
                let options = try await authed { try await transport.passkeyProofOptions(token: $0) }
                guard token() == used, proofFor == action else { proving = false; return }
                let credential = try await passkeyAuthorization.assert(options: options, anchor: anchor)
                guard token() == used, proofFor == action else { proving = false; return }
                do { try await transport.proveWithPasskey(credential, token: used) }
                catch AccountCallError.signedOut { signedOut(used); throw AccountCallError.signedOut }
                guard token() == used, proofFor == action else { proving = false; return }
            } else {
                let nonce = try await authed { try await transport.proofNonce(token: $0) }
                let credential = try await apple.authorize(nonce: nonce.nonce, anchor: anchor)
                try await authed {
                    try await transport.proveWithApple(AppleProofBody(identityToken: credential.identityToken, nonce: nonce.nonce,
                                                                      user: credential.user), token: $0)
                }
            }
            proving = false
            await run(action)
            return
        } catch AccountError.cancelled {
        } catch AccountCallError.proofRefused {
            proofMessage = "That Apple Account isn’t the one signed in to Recap. Nothing changed."
        } catch PasskeyError.wrongPasskey { proofMessage = "That passkey isn’t for this Recap account. Nothing changed."
        } catch AccountCallError.signedOut { proofFor = nil
        } catch { proofMessage = "Couldn’t confirm it’s you. Try again." }
        proving = false
    }

    // MARK: The offer after this iPhone claims the writer role (called by the restore slice after `POST /v1/me/writer`)

    func presentClaimOffer() async {
        await load()
        claimOfferVisible = !otherDevices.isEmpty
    }
    func declineClaimOffer() { claimOfferVisible = false }
}
