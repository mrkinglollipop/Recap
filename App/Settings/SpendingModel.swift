import SwiftUI
import GRDB

@MainActor final class SpendingModel: ObservableObject {
    @Published var kinds: [KindSpend] = []
    @Published var refreshCauses: [RefreshInputs.Cause] = []
    @Published var overview: SpendOverview?
    @Published var held: [SpendHolds.Held] = []
    @Published var holdStatus: SpendOverview.HoldStatus?
    @Published var usedProviders: Set<String> = []
    @Published var plan: ImprovePlan?
    @Published var reasons = Improve.Reasons()
    @Published var progress: ImproveProgress?
    @Published var error: String?
    @Published var busy = false
    @Published var confirming = false
    @Published var changedPlan = false
    let defaults: AccountSettings
    let settings: ProviderSettings
    private let database: () throws -> RecapDatabase
    private let kick: @MainActor () -> Void
    private let cancelBatch: @MainActor (Int64) async throws -> Void
    private let improveScope: ImproveScope
    private let forceImprove: Bool
    /// The model the owner picked for this Improve; nil uses Improve With.
    private let pickedModel: String?
    private let confirmedAmbiguousRetry: Bool
    var route: BatchRouteState { BatchRouteState(defaults: defaults, appVersion: BatchRouteState.currentAppVersion) }
    var threshold: SpendThreshold { SpendThreshold(defaults: defaults) }
    var context: ImproveContext {
        let current = ConversationBuilder.JobSettings.current(defaults: defaults)
        return ImproveContext(settings: pickedModel.map { current.picking($0) } ?? current, threshold: threshold.microUSD,
                       timeZone: .current, batchUsable: [.xai, .anthropic].contains(settings.provider) && route.usable,
                       price: { [defaults] in ProviderModel.storedSnapshot(model: $0, defaults: defaults)?.price })
    }
    init(settings: ProviderSettings? = nil, defaults: AccountSettings = .standard,
         database: @escaping () throws -> RecapDatabase = { try RecapStorage.shared.get().database },
         kick: @escaping @MainActor () -> Void = { ProcessingRuntime.shared()?.kick() },
         cancelBatch: @escaping @MainActor (Int64) async throws -> Void = { id in try await ProcessingRuntime.shared()?.batch.cancel(id) },
         improveScope: ImproveScope = .everything, forceImprove: Bool = false, pickedModel: String? = nil,
         confirmedAmbiguousRetry: Bool = false) {
        self.settings = settings ?? .shared; self.defaults = defaults; self.database = database; self.kick = kick; self.cancelBatch = cancelBatch
        self.improveScope = improveScope; self.forceImprove = forceImprove; self.pickedModel = pickedModel
        self.confirmedAmbiguousRetry = confirmedAmbiguousRetry
    }
    var resetDate: String {
        let bounds = SpendLedger.monthBounds(now: Self.now, timeZone: .current)
        return Date(timeIntervalSince1970: Double(bounds.end) / 1000).formatted(.dateTime.month(.abbreviated).day())
    }
    static var now: Int64 { Int64(Date().timeIntervalSince1970 * 1000) }
    func refresh() {
        do {
            let context = context, stamp = Self.now, route = route
            let result = try database().queue.read { db in
                let plan = try Improve.plan(db, scope: improveScope, context: context, now: stamp, force: forceImprove)
                return (try SpendOverview.load(db, now: stamp, timeZone: .current, threshold: context.threshold, settings: context.settings, route: route, price: context.price),
                        try SpendHolds.heldList(db), try SpendOverview.holdStatus(db, now: stamp, timeZone: .current, threshold: context.threshold),
                        try SpendOverview.usedProviders(db, now: stamp, timeZone: .current), plan, try Improve.reasons(db, plan: plan), try Improve.progress(db), try SpendLedger.byKind(db, now: stamp, timeZone: .current), try RefreshInputs.causes(db))
            }
            overview = result.0; held = result.1; holdStatus = result.2; usedProviders = result.3
            // Keep the shown plan bound to its confirmation, even while background progress refreshes.
            if !confirming { plan = result.4; reasons = result.5 }
            progress = result.6; kinds = result.7; error = nil
            refreshCauses = result.8
        } catch { self.error = "Couldn’t load spending. Try again." }
    }
    func saveLimit(_ amount: Int64) {
        threshold.set(amount); refresh(); kick()
    }
    func release(_ target: String? = nil) {
        guard !busy else { return }; busy = true
        defer { busy = false }
        do {
            let stamp = Self.now
            try database().queue.write { db in
                if let target { try SpendHolds.release(db, target: target, now: stamp) }
                else { for item in try SpendHolds.heldList(db) { try SpendHolds.release(db, target: item.id, now: stamp) } }
            }
            refresh(); kick()
        } catch { self.error = "Couldn’t update. Try again." }
    }
    /// Another run holds this one: any running run holds a run over many conversations; one conversation's write waits
    /// only for a run over many (`ImproveProgress.blocksOtherWrites`).
    private var improveBlocked: Bool {
        guard let progress else { return false }
        if case .conversation = improveScope { return progress.blocksOtherWrites }
        return progress.running
    }
    func canImprove(_ plan: ImprovePlan) -> Bool {
        plan.settings.provider == ProcessingProvider.ownModel.rawValue || settings.improveKeySaved
    }
    func beginImprove() {
        refresh()
        guard let plan, !busy, !improveBlocked else { return }
        changedPlan = false
        if plan.needsConfirmation || plan.needsExtraConfirmation { confirming = true }
        else { queueImprove(confirmed: false) }
    }
    func queueImprove(confirmed: Bool) {
        guard let plan, !busy, !improveBlocked, (!confirmed || confirming),
              plan.extractCount > 0 || plan.rollupCount > 0 else { return }
        busy = true
        defer { busy = false }
        do {
            let context = context, stamp = Self.now
            var approvals: Improve.Confirmations = confirmed ? [.count] : []
            if confirmed && plan.needsExtraConfirmation { approvals.insert(.overThreshold) }
            try database().queue.write { db in
                try Improve.queue(db, plan: plan, confirmations: approvals, context: context, now: stamp, force: forceImprove,
                                  confirmedAmbiguousRetry: confirmedAmbiguousRetry)
            }
            confirming = false; refresh(); kick()
        } catch Improve.Refusal.changed(let fresh) {
            self.plan = fresh; changedPlan = true; confirming = true
        } catch Improve.Refusal.needsExtraConfirmation {
            confirming = false; refresh(); confirming = true
        } catch Improve.Refusal.needsConfirmation {
            confirming = false; refresh(); confirming = true
        } catch { self.error = "Couldn’t start. Try again." }
    }
    func cancelImprove() async {
        guard let progress, !busy else { return }; busy = true
        defer { busy = false }
        do {
            let stamp = Self.now
            let submissions = try await database().queue.write { try Improve.cancel($0, run: progress.id, now: stamp) }
            for id in submissions { try await cancelBatch(id) }
            refresh(); kick()
        } catch { refresh(); self.error = "Cancel is saved. Waiting to reach the provider." }
    }
    var improveValue: String {
        if let progress, progress.running { return progress.cancelled ? "Stopping" : "Running" }
        return plan.map { $0.extractCount > 0 ? String($0.extractCount) : "" } ?? ""
    }
    var routeReason: String {
        if settings.provider == .openrouter { return "OpenRouter has no cheaper route" }
        if route.ownerOff { return "Cheaper Route is off" }
        if route.state == .off { return "Cheaper Route failed its test" }
        if route.state == .verified && route.paused { return "Cheaper Route paused" }
        return "Cheaper Route not tested"
    }
    /// Spending › Claude Accounts: one row per account, in order (`ClaudeBatchAccounts`, the seam
    /// SO-B's ordered list replaces), plus any account that spent this month.
    var claudeAccounts: [(id: String, name: String)] {
        let spent = Set((overview?.month.claudeAccounts ?? [:]).filter { $0.value > 0 }.keys)
        return ClaudeBatchAccounts.ids(defaults: defaults, keys: settings.keys, spent: spent).map { ($0, ClaudeBatchAccounts.name($0, defaults: defaults)) }
    }
    /// The providers recaps were paid to this month (R152), in a fixed order.
    var recapProviders: [ProcessingProvider] {
        [ProcessingProvider.anthropic, .openai, .google, .xai, .openrouter].filter { usedProviders.contains($0.rawValue) }
    }
    static func recapSpend(_ month: MonthSpend, _ provider: ProcessingProvider) -> Int64 {
        switch provider {
        case .anthropic: return month.claudeMicroUSD
        case .openai: return month.openAIMicroUSD
        case .google: return month.googleMicroUSD
        case .xai: return month.xaiMicroUSD
        case .openrouter: return month.openRouterMicroUSD
        case .ownModel: return 0
        }
    }
}
