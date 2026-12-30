import Foundation

/// SO-F's one seam onto Claude accounts, now reading SO-B's ordered list (MRGM1 integration).
enum ClaudeBatchAccounts {
    /// The account new work (a batch submission) is sent under: the account in use now.
    static func current(defaults: AccountSettings, keys: ProviderKeyStoring = KeyStore()) -> String {
        ClaudeAccounts(defaults: defaults, keys: keys).active
    }
    /// The accounts, in the owner's order: each one with a saved key, plus any that spent this month
    /// (a deleted account's spend stays in the ledger, so it is listed after the current list).
    static func ids(defaults: AccountSettings, keys: ProviderKeyStoring, spent: Set<String> = []) -> [String] {
        let listed = ClaudeAccounts(defaults: defaults, keys: keys).ids
        let kept = listed.filter { ((try? keys.containsClaude(account: $0)) ?? false) || spent.contains($0) }
        return kept + spent.subtracting(listed).sorted()
    }
    static func name(_ id: String, defaults: AccountSettings) -> String { ClaudeAccounts(defaults: defaults).name(id) }
}
