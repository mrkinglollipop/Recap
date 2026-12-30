import Foundation
import Combine
import UserNotifications

/// /key is available to an ordinary inference key. Its limit_remaining is the key's
/// remaining allowance, not the account's purchased credits (/credits needs management).
enum OpenRouterBalanceParser {
    static func remaining(_ data: Data) throws -> Int64? {
        let root = try JSONDecoder().decode(ProviderJSON.self, from: data)
        guard case .object? = root["data"], let field = root["data"]?["limit_remaining"] else { throw ProviderError.malformedResponse }
        if field == .null { return nil }
        guard let amount = field.decimal, let micro = ProviderCostParser.roundedMicroUSD(max(0, amount) * 1_000_000) else {
            throw ProviderError.malformedResponse
        }
        return micro
    }
    /// OpenRouter's own meter for this key in the current UTC month (`usage_monthly`): what it
    /// billed, from every device and the Recap server that use this key. Nil when it is absent.
    static func monthUsage(_ data: Data) -> Int64? {
        guard let root = try? JSONDecoder().decode(ProviderJSON.self, from: data),
              let amount = root["data"]?["usage_monthly"]?.decimal else { return nil }
        return ProviderCostParser.roundedMicroUSD(max(0, amount) * 1_000_000)
    }
}

struct BalanceCrossing: Codable, Equatable {
    var below = false
    /// Exactly the threshold does not re-arm: the balance must go back above it.
    mutating func observe(_ balance: Int64, threshold: Int64) -> Bool {
        if balance > threshold { below = false; return false }
        guard balance < threshold, !below else { return false }
        below = true
        return true
    }
}

@MainActor final class OpenRouterBalance: ObservableObject {
    static let shared = OpenRouterBalance()
    nonisolated private static let attemptKey = "spending.balance.attempt"
    nonisolated private static let refreshInterval: TimeInterval = 3_600
    @Published private(set) var remaining: Int64?
    /// What OpenRouter billed this key this month (`OpenRouterBalanceParser.monthUsage`).
    @Published private(set) var monthUsage: Int64?
    @Published private(set) var hasKey = false
    @Published private(set) var message: String?
    @Published private(set) var loading = false
    private var restoringPreference = false
    @Published var warningMicroUSD: Int64 { didSet { guard !restoringPreference else { return }; settings.set(warningMicroUSD, forKey: "spending.balance.warning") } }
    private let defaults: UserDefaults
    private let settings: AccountSettings
    private let keys: ProviderKeyStoring
    private let fetch: (String) async throws -> Data
    private let notify: (Int64) async throws -> Void
    private let now: () -> Date
    private var generation = 0
    private var lastAttempt: Date?
    private var crossing: BalanceCrossing
    private var observer: NSObjectProtocol?
    init(defaults: UserDefaults = .standard, settings: AccountSettings = .standard, keys: ProviderKeyStoring = KeyStore(),
         now: @escaping () -> Date = Date.init,
         fetch: @escaping (String) async throws -> Data = { key in
             var request = URLRequest(url: URL(string: "https://openrouter.ai/api/v1/key")!, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
             request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
             let (data, response) = try await URLSessionBatchHTTP().send(request)
             guard response.statusCode == 200 else { throw ProviderError.authentication }
             return data
         }, notify: @escaping (Int64) async throws -> Void = { threshold in
             let center = UNUserNotificationCenter.current()
             guard EveningRecap.allowed(await center.notificationSettings().authorizationStatus) else { return }
             let content = UNMutableNotificationContent()
             content.title = "OpenRouter allowance is low"
             content.body = "Below \(SpendOverview.dollars(threshold))."
             content.sound = .default
             content.categoryIdentifier = "openrouter-balance"
             let request = UNNotificationRequest(identifier: "openrouter-balance-low", content: content, trigger: nil)
             try await center.add(request)
             NotificationDiagnostics.recordPosted(request, source: "openrouter_balance")
         }) {
        self.defaults = defaults; self.settings = settings; self.keys = keys; self.fetch = fetch; self.notify = notify; self.now = now
        warningMicroUSD = (settings.object(forKey: "spending.balance.warning") as? NSNumber)?.int64Value ?? 5_000_000
        crossing = BalanceCrossing(below: defaults.bool(forKey: "spending.balance.below"))
        remaining = (defaults.object(forKey: "spending.balance.cached") as? NSNumber)?.int64Value
        lastAttempt = Self.lastAttempt(in: defaults)
        synchronizeKey()
        observer = NotificationCenter.default.addObserver(forName: ProviderSettings.didChange, object: nil, queue: .main) { [weak self] note in
            guard ["key", "keyRemoved"].contains(note.userInfo?["change"] as? String ?? "") else { return }
            Task { @MainActor in self?.resetKey() }
        }
    }
    deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }

    /// The scheduler runs off the main actor. Use the same phone-local attempt as the balance check.
    nonisolated static func nextBackgroundRefresh(now: Date, defaults: UserDefaults = .standard,
                                                   settings: AccountSettings = .standard, keys: ProviderKeyStoring = KeyStore()) -> Date? {
        guard !settings.bool(forKey: "processing.onDeviceOnly"), (try? keys.contains(.openrouter)) == true else { return nil }
        let due = lastAttempt(in: defaults)?.addingTimeInterval(refreshInterval) ?? now
        return max(now, due)
    }
    nonisolated private static func lastAttempt(in defaults: UserDefaults) -> Date? {
        defaults.object(forKey: Self.attemptKey) as? Date
    }

    func reloadLocalPreferences() {
        restoringPreference = true
        warningMicroUSD = (settings.object(forKey: "spending.balance.warning") as? NSNumber)?.int64Value ?? 5_000_000
        restoringPreference = false
    }
    func synchronizeKey() {
        hasKey = (try? keys.contains(.openrouter)) == true
        if !hasKey { remaining = nil; monthUsage = nil; message = nil }
    }
    private func resetKey() {
        generation += 1; loading = false; remaining = nil; monthUsage = nil; message = nil; lastAttempt = nil
        crossing = BalanceCrossing()
        for key in ["spending.balance.cached", "spending.balance.below", Self.attemptKey] { defaults.removeObject(forKey: key) }
        synchronizeKey()
    }
    func refresh(screenOpen: Bool = false) async {
        guard !settings.bool(forKey: "processing.onDeviceOnly") else { return }
        synchronizeKey()
        guard hasKey, !loading, screenOpen || lastAttempt.map({ now().timeIntervalSince($0) >= Self.refreshInterval }) ?? true else { return }
        let token = generation
        loading = true; lastAttempt = now(); defaults.set(lastAttempt, forKey: Self.attemptKey)
        defer { if generation == token { loading = false } }
        do {
            guard let key = try keys.read(for: .openrouter), !key.isEmpty else { synchronizeKey(); return }
            let data = try await fetch(key)
            guard generation == token else { return }
            remaining = try OpenRouterBalanceParser.remaining(data)
            monthUsage = OpenRouterBalanceParser.monthUsage(data)
            message = remaining == nil ? "No credit limit on this key" : nil
            defaults.set(remaining.map(NSNumber.init(value:)), forKey: "spending.balance.cached")
            if let remaining, crossing.observe(remaining, threshold: warningMicroUSD) {
                defaults.set(crossing.below, forKey: "spending.balance.below")
                try await notify(warningMicroUSD)
            }
            defaults.set(crossing.below, forKey: "spending.balance.below")
        } catch { if generation == token { message = "Couldn’t refresh" } }
    }
    func setWarning(_ value: Int64) async {
        warningMicroUSD = max(0, value)
        let center = UNUserNotificationCenter.current()
        if await center.notificationSettings().authorizationStatus == .notDetermined {
            _ = try? await center.requestAuthorization(options: [.alert, .sound])
        }
    }
}
