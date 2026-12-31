import Foundation
import GRDB
import UIKit
import BackgroundTasks

@MainActor enum ClaudeFeedRuntime {
    static let identifier = RecapIdentity.id("claude.refresh")
    static var pushEnabled: Bool { AccountConfiguration.enabled && Bundle.main.object(forInfoDictionaryKey:"RecapClaudePush") as? Bool == true }
    static var pushEnvironment: String { Bundle.main.object(forInfoDictionaryKey:"RecapAPNsEnvironment") as? String ?? "production" }
    static let shared: ClaudeFeedClient? = {
        guard AccountConfiguration.enabled, case .success(let storage) = RecapStorage.shared,
              let repository = try? TranscriptRepository(storage:storage) else { return nil }
        return ClaudeFeedClient(transport:ClaudeFeedHTTP(),applier:ClaudeFeedApplier(repository:repository,background:ImportBackgroundAssertion(),deleteImport:{ id, prepare in
            try await TranscriptsModel.shared.deleteClaudeImport(id:id,prepareRows:prepare)
        },deletePendant:{ id, prepare in
            try await TranscriptsModel.shared.deleteClaudePendant(id: id, prepare: prepare)
        }),
            enabled:{ MirrorUploader.shared?.enabled == true },pushEnvironment:{ pushEnvironment },changed:{
                TranscriptsModel.shared.catchUp(); TranscriptsModel.shared.reloadRecaps()
                await MirrorUploader.shared?.refresh(.feed)
            })
    }()
    /// Silent pushes get a short system fetch window. Expiry cancels download/decode and leaves the feed pending.
    static func silentWake() async -> Bool {
        await withTaskGroup(of:Bool.self) { group in
            group.addTask { await wake() }
            group.addTask { try? await Task.sleep(for:.seconds(25)); return false }
            let result = await group.next() ?? false
            group.cancelAll()
            return result
        }
    }
    static func registerForPush() {
        if pushEnabled, AccountCoordinator.shared?.isHostedAccount != true { UIApplication.shared.registerForRemoteNotifications() }
    }
    enum RefreshPlan: Equatable { case submit, cancel }
    nonisolated static func plan(accountsEnabled: Bool, mirrorEnabled: Bool?) -> RefreshPlan {
        guard accountsEnabled, mirrorEnabled != false else { return .cancel }
        return .submit
    }
    static func schedule(
        account: AccountCoordinator? = AccountCoordinator.shared,
        submit: (BGTaskRequest) async throws -> Void = { try await BGTaskScheduler.shared.submitTaskRequest($0) }
    ) async {
        // A cold background launch may not be able to open storage and create either singleton.
        // Keep that chain alive regardless. With an account, only a known owner opt-out stops it.
        if account?.isHostedAccount == true {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier); return
        }
        let refreshPlan = account == nil ? .submit : plan(accountsEnabled: AccountConfiguration.enabled,
                                                          mirrorEnabled: MirrorUploader.shared?.enabled)
        guard refreshPlan == .submit else {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier:identifier); return
        }
        let request = BGAppRefreshTaskRequest(identifier:identifier)
        request.earliestBeginDate = Date().addingTimeInterval(15*60)
        try? await submit(request)
    }
    @discardableResult static func wake(account: AccountCoordinator? = AccountCoordinator.shared) async -> Bool {
        HeatActivity.mark("claude_feed_wake", started: true)
        defer { HeatActivity.mark("claude_feed_wake", started: false) }
        guard let account else { await schedule(account:nil); return true }
        await MirrorUploader.shared?.bind(account.ordinarySession)
        await shared?.bind(account.ordinarySession)
        if account.isHostedAccount { await schedule(account: account); return true }
        if MirrorUploader.shared?.enabled == true {
            do { try await TranscriptsModel.shared.prepareImports() }
            catch {
                BackgroundRetryDiagnostics.record("claude_feed_prepare_imports", error)
                await schedule(account:account)
                return false
            }
        }
        let success = await shared?.refresh() ?? true
        // SHR1: the server also wakes this iPhone when family shares, updates or stops sharing a recap.
        await RecapSharingModel.shared?.refreshIncoming()
        // DIAG1: the same wake sends a diagnostics copy Claude asked for, when this iPhone's switch allows it.
        await ClaudeDiagnostics.shared.wake()
        await schedule(account:account)
        return success
    }
}
