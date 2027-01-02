import SwiftUI
import Combine

extension Notification.Name {
    /// Membership changed (joined, left, turned back on, or erased): Home re-reads its hosted guidance.
    static let hostedMembershipChanged = Notification.Name("recap.hosted.membershipChanged")
}

/// Live hosted state for this installation. Nil configuration keeps every hosted surface and request off.
@MainActor final class HostedCloudModel: ObservableObject {
    private static var cached: HostedCloudModel?
    static var shared: HostedCloudModel? {
        if let cached { return cached }
        guard let configuration = HostedCloudConfiguration(), let account = AccountCoordinator.shared else { return nil }
        let model = HostedCloudModel(configuration: configuration, account: account)
        cached = model
        return model
    }

    let configuration: HostedCloudConfiguration
    let usage: HostedCloudUsageModel
    let deletion: HostedDeletionModel
    @Published private(set) var membership: HostedCloudMembership?
    @Published private(set) var linkRequest: HostedInvitationRequest?
    private let store: HostedCloudMembershipStore
    private let account: AccountCoordinator

    init(configuration: HostedCloudConfiguration, store: HostedCloudMembershipStore = HostedCloudMembershipStore(),
         account: AccountCoordinator, deletion: HostedDeletionModel? = nil) {
        self.configuration = configuration; self.store = store; self.account = account
        let initial = try? store.read()
        membership = initial
        let loader: () async throws -> HostedCloudUsage = {
            guard let member = try? store.read(), member.active, member.origin == configuration.origin else {
                throw HostedCloudUsageClient.Failure.unavailable
            }
            let reply = try await HostedCloudUsageClient().read(configuration: configuration, membership: member,
                                                                onDeviceOnly: account.onDeviceOnlyEnabled())
            store.record(reply, origin: configuration.origin, accountID: member.session.accountID,
                         now: HostedCloudMembership.nowMilliseconds())
            return reply
        }
        usage = HostedCloudUsageModel(load: loader)
        self.deletion = deletion ?? HostedDeletionModel(membershipStore: store)
        self.deletion.membershipChanged = { [weak self] in self?.reload() }
    }

    var isConfigured: Bool { true }
    var isEnrolled: Bool { membership != nil }
    var hasDeletedEnrollment: Bool { (try? store.deletedEnrollment())?.origin == configuration.origin }
    var hasSettingsPage: Bool { isEnrolled || hasDeletedEnrollment }
    var isActive: Bool { membership?.active == true }
    /// The free month is over: the server said so, or the advertised end instant has passed.
    var isEnded: Bool {
        let now = HostedCloudMembership.nowMilliseconds()
        if case .ready(let usage) = usage.state {
            if usage.membershipEnded { return true }
            if let ends = usage.membershipEndsAt, now >= ends { return true }
        }
        return membership?.ended(at: now) == true
    }
    var membershipEndsAt: Int64? {
        if case .ready(let usage) = usage.state { return usage.membershipEndsAt ?? membership?.endsAt }
        return membership?.endsAt
    }
    /// Home hides the ended notice after its seven-day window; the usage screen keeps it.
    var showsEndedOnHome: Bool {
        isEnded && HostedCloudUsageNotice.showsEndedOnHome(endsAt: membershipEndsAt)
    }
    var context: HostedCloudSettingsContext { HostedCloudSettingsContext(model: self) }
    /// The same condition AccountLaunchGate uses to show its full-screen setup.
    var setupPresented: Bool { !account.recordingWithoutSetup && account.step != .ready }

    /// An invitation link fills in the review screen. Someone already enrolled just stays as they are.
    func receiveInvitation(code: String) {
        guard membership == nil else { return }
        linkRequest = HostedInvitationRequest(code: code)
    }

    func clearLinkRequest(_ id: UUID) {
        if linkRequest?.id == id { linkRequest = nil }
    }

    func reload() {
        let previous = membership
        membership = try? store.read()
        if isActive { Task { await usage.refresh() } }
        if membership != previous { NotificationCenter.default.post(name: .hostedMembershipChanged, object: self) }
        #if os(iOS)
        ProcessingRuntime.shared()?.kick()
        ServerProcessingEngine.current?.kick()
        #endif
    }

    /// A saved deletion receipt is checked at launch and whenever the app becomes active again,
    /// so a finished deletion never waits for the usage screen to open. Active usage also refreshes
    /// so a lost sign-in shows "Sign in again" on Home without opening the usage screen.
    func applicationBecameActive() async {
        if isActive { await usage.refresh() }
        await deletion.refresh()
    }

    /// Leaving stops hosted routing immediately. Nothing in the library, account or personal keys is changed.
    func leave() {
        do { try store.leave(); reload() } catch { /* The stored record stays untouched if the keychain is locked. */ }
    }

    func changeSetup() {
        if let externalSetupAction { externalSetupAction() }
        else { NotificationCenter.default.post(name: .hostedChangeSetupRequested, object: self) }
    }
    var externalSetupAction: (() -> Void)?

    /// Built only while the build has a hosted address and this setup can enroll.
    func invitation(initialCode: String? = nil) -> HostedInvitationView? {
        guard membership == nil else { return nil }
        return HostedInvitationView(configuration: configuration, initialCode: initialCode, eligible: account.canJoinHosted(configuration: configuration),
            redeem: { [weak self, weak account] code, window in
                guard let self, let account else { throw HostedInvitationView.Failure.invalidInvitation }
                do {
                    _ = try await account.joinHosted(code: code, anchor: window, configuration: self.configuration)
                    self.deletion.enrollmentSaved()
                    self.reload()
                } catch HostedCloudJoinFailure.existingSetup {
                    throw HostedInvitationView.Failure.serverConnected
                } catch HostedCloudJoinFailure.invalidInvitation {
                    throw HostedInvitationView.Failure.invalidInvitation
                } catch HostedCloudJoinFailure.differentAccount {
                    throw HostedInvitationView.Failure.differentAccount
                } catch HostedCloudJoinFailure.cancelled {
                    throw HostedInvitationView.Failure.cancelled
                } catch {
                    throw error
                }
            }, finished: { [weak self] in self?.reload() },
               onDeviceOnlyAfterJoin: { [weak account] in account?.onDeviceOnlyEnabled() ?? false },
               offers: { await HostedCloudOffersClient().read(origin: configuration.origin) })
    }

    /// Rejoining an enrolled account keeps the server enrollment and spends no invitation.
    func turnOnInvitation() -> HostedInvitationView? {
        guard membership != nil, !isActive, deletion.phase == .idle else { return nil }
        let eligible = account.canRejoinHosted(configuration: configuration)
        return HostedInvitationView(configuration: configuration, purpose: .turnOn, eligible: eligible,
            redeem: { [weak self, weak account] _, window in
                guard let self, let account else { throw HostedInvitationView.Failure.unavailable }
                do {
                    _ = try await account.turnOnHosted(anchor: window, configuration: self.configuration)
                    self.reload()
                } catch HostedCloudRejoinFailure.notEnrolled {
                    throw HostedInvitationView.Failure.notEnrolled
                } catch HostedCloudRejoinFailure.serverConnected {
                    throw HostedInvitationView.Failure.serverConnected
                } catch HostedCloudRejoinFailure.cancelled {
                    throw HostedInvitationView.Failure.cancelled
                } catch HostedCloudRejoinFailure.differentAccount {
                    throw HostedInvitationView.Failure.differentAccount
                } catch {
                    throw HostedInvitationView.Failure.unavailable
                }
            }, finished: { [weak self] in self?.reload() },
               onDeviceOnlyAfterJoin: { [weak account] in account?.onDeviceOnlyEnabled() ?? false },
               offers: { await HostedCloudOffersClient().read(origin: configuration.origin) })
    }
}

struct HostedInvitationRequest: Identifiable, Equatable {
    let id = UUID()
    let code: String
}

/// Presents an invitation link when the main app is visible. While account setup fills the
/// screen, AccountSetupView shows it instead so both use the same approved review screen.
struct HostedInvitationLinkRootPresenter: ViewModifier {
    @ObservedObject var model: HostedCloudModel
    @State private var presentation: Presentation?

    private struct Presentation: Identifiable {
        let id = UUID()
        let view: HostedInvitationView
    }

    func body(content: Content) -> some View {
        content
            .onReceive(model.$linkRequest.compactMap { $0 }.receive(on: DispatchQueue.main)) { request in receive(request) }
            .onAppear { if let request = model.linkRequest { receive(request) } }
            .sheet(item: $presentation, onDismiss: {
                presentation = nil
                if let request = model.linkRequest { DispatchQueue.main.async { receive(request) } }
            }) { $0.view }
    }

    private func receive(_ request: HostedInvitationRequest) {
        guard !model.setupPresented, presentation == nil else { return }
        model.clearLinkRequest(request.id)
        if let view = model.invitation(initialCode: request.code) { presentation = Presentation(view: view) }
    }
}

/// Receives an invitation link on the account setup screen. A link arriving on the main app
/// stays pending for the root presenter instead.
struct HostedInvitationLinkReceiver: ViewModifier {
    let model: HostedCloudModel?
    let inSetup: Bool
    let present: (HostedInvitationView) -> Void
    @State private var handled = Set<UUID>()

    @ViewBuilder func body(content: Content) -> some View {
        if let model {
            content
                .onReceive(model.$linkRequest.compactMap { $0 }.receive(on: DispatchQueue.main)) { request in receive(request, model: model) }
                .onAppear { if let request = model.linkRequest { receive(request, model: model) } }
        } else { content }
    }

    private func receive(_ request: HostedInvitationRequest, model: HostedCloudModel) {
        guard model.setupPresented == inSetup, !handled.contains(request.id) else { return }
        handled.insert(request.id)
        model.clearLinkRequest(request.id)
        if let view = model.invitation(initialCode: request.code) { present(view) }
    }
}
