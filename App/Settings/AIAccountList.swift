import Foundation

/// AI › Accounts (Settings redo, part 2): Claude and OpenAI accounts as one list. Each vendor keeps its own stored
/// order, failover and keys (`ClaudeAccounts`); this only decides what the one list shows. Nothing here reads or
/// writes a key.
enum AIAccountList {
    /// One vendor's accounts as its `ClaudeSettings` holds them.
    struct Vendor: Equatable {
        let vendor: ProcessingProvider
        let accounts: [ClaudeAccount]
        /// The account that vendor would use now (its first that works).
        let inUse: String?
        /// Recaps or questions use a model from this vendor.
        let usedByRecaps: Bool
        var checking: Set<String> = []
        var switchAutomatically = true
    }

    struct Item: Identifiable, Equatable {
        enum Kind: Equatable {
            case account(ClaudeAccount)
            /// The vendor has no account yet; tapping adds one.
            case noKey
        }
        let vendor: ProcessingProvider
        let kind: Kind
        /// "In Use": the account recaps or questions run on right now.
        let inUse: Bool
        let checking: Bool
        var id: String {
            switch kind {
            case .account(let account): return vendor.rawValue + ":" + account.id
            case .noKey: return vendor.rawValue + ":none"
            }
        }
    }

    /// Claude first, then OpenAI, each in its own failover order. A vendor without accounts is one No Key row,
    /// unless no vendor has any: then the list is empty and the screen shows its empty state.
    static func items(_ vendors: [Vendor]) -> [Item] {
        let ordered = vendors.sorted { rank($0.vendor) < rank($1.vendor) }
        guard ordered.contains(where: { !$0.accounts.isEmpty }) else { return [] }
        return ordered.flatMap { vendor -> [Item] in
            guard !vendor.accounts.isEmpty else { return [Item(vendor: vendor.vendor, kind: .noKey, inUse: false, checking: false)] }
            return vendor.accounts.map { account in
                Item(vendor: vendor.vendor, kind: .account(account),
                     inUse: vendor.usedByRecaps && vendor.inUse == account.id, checking: vendor.checking.contains(account.id))
            }
        }
    }

    /// What the one Switch Automatically switch on the AI screen shows and sets.
    struct AutoSwitch: Equatable {
        /// The vendors the switch sets: only those that have accounts. Empty when none has any; the switch is then
        /// hidden, so a vendor's stored value is never changed for accounts the owner does not have.
        let sets: [ProcessingProvider]
        /// On only when every vendor it sets switches automatically.
        let isOn: Bool
        /// When the vendors it sets disagree, the ones that do not switch, named under the switch (Manage Accounts sets
        /// each on its own). Empty when they agree.
        let offFor: [ProcessingProvider]
    }

    static func autoSwitch(_ vendors: [Vendor]) -> AutoSwitch {
        let withAccounts = vendors.filter { !$0.accounts.isEmpty }.sorted { rank($0.vendor) < rank($1.vendor) }
        let off = withAccounts.filter { !$0.switchAutomatically }.map(\.vendor)
        let isOn = !withAccounts.isEmpty && off.isEmpty
        let mixed = !off.isEmpty && off.count < withAccounts.count
        return AutoSwitch(sets: withAccounts.map(\.vendor), isOn: isOn, offFor: mixed ? off : [])
    }

    private static func rank(_ vendor: ProcessingProvider) -> Int { vendor == .anthropic ? 0 : vendor == .openai ? 1 : 2 }
}
