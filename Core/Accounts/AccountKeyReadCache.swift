import Foundation

/// Counts account-key Keychain writes and erases made by this process, so an in-memory copy of
/// key items is dropped as soon as any of them changes. Holds no key material.
final class AccountKeyWrites: @unchecked Sendable {
    private static let shared = AccountKeyWrites()
    private let lock = NSLock()
    private var value: UInt64 = 0
    static var current: UInt64 {
        shared.lock.lock(); defer { shared.lock.unlock() }
        return shared.value
    }
    static func bump() {
        shared.lock.lock(); defer { shared.lock.unlock() }
        shared.value &+= 1
    }
}

/// The archive upload queue checks its identity for every row it touches. Reading and listing keys on every
/// check would make repeated Keychain calls throughout background sync.
/// Keep the last successful read in memory for one minute. A write or erase through `AccountKeyStore`,
/// `AccountKeyEraser` or account deletion, another account or key ID, or `invalidate()` drops it at once.
/// A failed read (including a locked device's errSecInteractionNotAllowed) drops it and caches nothing,
/// so the first read after unlock goes to Keychain.
/// The one-minute life lets a key that arrives through iCloud Keychain show up soon.
/// Never log or describe an entry: `StoredAccountKey` redacts itself, and nothing here prints.
/// Not thread-safe: the main-actor `AccountCoordinator` serializes every call.
final class AccountKeyReadCache {
    static let lifetime: TimeInterval = 60
    private struct Entry {
        let accountID: String
        let keyID: String
        let key: StoredAccountKey
        let held: [StoredAccountKey]
        let at: Date
        let generation: UInt64
    }
    private var entry: Entry?
    private let now: () -> Date
    init(now: @escaping () -> Date = Date.init) { self.now = now }

    /// The key `keyID` of `accountID` and every key held for that account; nil when the key is missing.
    func read(accountID: String, keyID: String, store: any AccountKeyStoring) throws -> (key: StoredAccountKey, held: [StoredAccountKey])? {
        let generation = AccountKeyWrites.current, time = now()
        if let entry, entry.accountID == accountID, entry.keyID == keyID, entry.generation == generation,
           time >= entry.at, time.timeIntervalSince(entry.at) < Self.lifetime {
            return (entry.key, entry.held)
        }
        entry = nil
        guard let key = try store.readKey(accountID: accountID, keyID: keyID) else { return nil }
        let held = try store.keys(accountID: accountID)
        // A write during the reads leaves the generation changed, so the next call reads again.
        entry = Entry(accountID: accountID, keyID: keyID, key: key, held: held, at: time, generation: generation)
        return (key, held)
    }
    func invalidate() { entry = nil }
}
