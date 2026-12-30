import Foundation
import CoreFoundation
import GRDB
import Combine
import os

/// Non-secret account preferences. Values are binary property-list envelopes, base64 encoded
/// for K1's TEXT column; this preserves Data snapshots and NSNumber integer/Boolean types.
/// All reads reach SQLite (including reads within a processing transaction), without a second
/// preferences cache. Restore cutover must rebuild consumers over its newly opened database.
final class AccountSettings: ObservableObject, @unchecked Sendable {
    let objectWillChange = ObservableObjectPublisher()
    private enum SettingsError: Error { case unavailable }
    private let database: RecapDatabase?
    private static let log = Logger(subsystem: RecapIdentity.logSubsystem, category: "Settings")
    static let copyMarker = "a7s.userDefaultsCopied"
    /// SET2: A failed database open can make a toggle snap back off: settings read as off and refuse writes.
    /// `standard` caches only a working instance. If the database is busy or not yet readable, the next access
    /// retries instead of keeping the failure for the rest of the run.
    static var standard: AccountSettings {
        standardLock.lock(); defer { standardLock.unlock() }
        if let kept = keptStandard { return kept }
        // A retry opens the database, which must not happen inside a database access on this thread (GRDB traps on
        // reentry). The first open still happens wherever it is first asked for, as before; later tries are the main
        // thread's (the Settings screen), which is not expected to ask from inside a transaction.
        if triedStandard, !Thread.isMainThread { return AccountSettings(unavailable: ()) }
        triedStandard = true
        do {
            // Hosted tests must not open the owner's app container.
            let made = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
                ? try AccountSettings(database: RecapDatabase(path: ":memory:"), observeChanges: true)
                : try AccountSettings(database: RecapStorage.shared.get().database, legacy: .standard, observeChanges: true)
            keptStandard = made
            return made
        } catch {
            log.error("Account settings could not open; preferences are unavailable until the next try")
            return AccountSettings(unavailable: ())
        }
    }
    private static let standardLock = NSLock()
    nonisolated(unsafe) private static var keptStandard: AccountSettings?
    nonisolated(unsafe) private static var triedStandard = false
    /// Set once in init, never changed after.
    private var settingChanges: AnyDatabaseCancellable?
    private init(unavailable: Void) { database = nil }
    /// `observeChanges`: signal every committed change to the setting table, not only this object's own `set`. An
    /// in-place Restore (SQLite's backup API, then a whole-database notification) and an Undo that puts back a
    /// settings snapshot write behind this object; without it a view's `AccountFlag` keeps the old value. Only the
    /// long-lived `standard` instance observes: starting an observation takes the writer, which a short-lived
    /// instance made on the main thread must not wait for.
    init(database: RecapDatabase, legacy: UserDefaults? = nil, observeChanges: Bool = false) throws {
        self.database = database
        if let legacy { try copyLegacyOnce(legacy) }
        guard observeChanges else { return }
        settingChanges = DatabaseRegionObservation(tracking: Table("setting")).start(in: database.queue, onError: { _ in
            Self.log.error("Account settings observation failed")
        }, onChange: { [weak self] _ in
            DispatchQueue.main.async {
                let cost = HeatActivity.begin(); defer { HeatActivity.end("settings_observer", cost, scheduleFlush: false) }
                self?.objectWillChange.send()
            }
        })
    }

    /// These namespaces contain the processing/Ask choices and dynamic provider/model pauses.
    /// Device pairing, capture telemetry, OS permission prompts and Spotlight manifests are local.
    static func isAccountKey(_ key: String) -> Bool {
        key.hasPrefix("processing.") || key.hasPrefix("ask.") || key.hasPrefix("transcriber.") || key == "capture.pauseLength"
            || key == "pendant.button.tap" || key == "pendant.button.double"
            || key.hasPrefix("pendant.haptic.")
            || key == "spending.balance.warning" || key == "notifications.eveningRecap.enabled" || key.hasPrefix("handoff.reminders.")
    }
    private static func encode(_ value: Any) throws -> String {
        try PropertyListSerialization.data(fromPropertyList: [value], format: .binary, options: 0).base64EncodedString()
    }
    private static func decode(_ value: String) -> Any? {
        guard let data = Data(base64Encoded: value),
              let envelope = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [Any],
              envelope.count == 1 else { return nil }
        return envelope[0]
    }
    /// Marker and all values commit together. Existing/restored rows always win. No defaults
    /// are removed: an interrupted transaction can retry, and no post-copy read consults them.
    private func copyLegacyOnce(_ legacy: UserDefaults) throws {
        guard let database else { return }
        try database.queue.write { db in
            guard try !Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM setting WHERE key=?)", arguments: [Self.copyMarker])! else { return }
            for (key, value) in legacy.dictionaryRepresentation() where Self.isAccountKey(key) {
                let effective: Any = key == "processing.provider" && value as? String == "xai" ? "openrouter" : value
                try db.execute(sql: "INSERT OR IGNORE INTO setting(key,value) VALUES(?,?)", arguments: [key, Self.encode(effective)])
            }
            // Older notification code treated an answered permission prompt as the initial choice.
            if legacy.object(forKey: "notifications.eveningRecap.enabled") == nil,
               legacy.bool(forKey: "notifications.eveningRecap.asked") {
                try db.execute(sql: "INSERT OR IGNORE INTO setting(key,value) VALUES(?,?)", arguments: ["notifications.eveningRecap.enabled", Self.encode(true)])
            }
            try db.execute(sql: "INSERT INTO setting(key,value) VALUES(?,?)", arguments: [Self.copyMarker, Self.encode(true)])
        }
    }
    private func readObject(forKey key: String) throws -> Any? {
        guard let database else { throw SettingsError.unavailable }
        // ConversationBuilder requests settings on this connection inside its write transaction.
        return try database.queue.unsafeReentrantRead { db in
            try String.fetchOne(db, sql: "SELECT value FROM setting WHERE key=?", arguments: [key]).flatMap(Self.decode)
        }
    }
    func object(forKey key: String) -> Any? {
        do { return try readObject(forKey: key) }
        catch { Self.log.error("Account setting read failed"); return nil }
    }
    /// Before CLA1 the runtime always used OpenRouter, even with a leftover xAI preference.
    /// Preserve that effective choice on upgrade; new explicit xAI selections are honored.
    static func migrateLegacyProviderChoice(_ db: Database) throws {
        guard let value = try String.fetchOne(db,sql:"SELECT value FROM setting WHERE key='processing.provider'"),
              decode(value) as? String == "xai" else { return }
        try db.execute(sql:"UPDATE setting SET value=? WHERE key='processing.provider'",arguments:[try encode("openrouter")])
    }
    /// A key check's ledger row: Claude Haiku by default, or (GPT1) the OpenAI model that checks an OpenAI key.
    func beginClaudeKeyTest(account: String, provider: String = "anthropic", model: String = "claude-haiku-5-5") throws -> Int64 {
        guard let database else { throw SettingsError.unavailable }
        return try database.queue.write { db in
            try db.execute(sql: "INSERT INTO ask_attempt(provider,model,started_at,account_id,paid_provider,paid_model,purpose) VALUES(?,?,?,?,?,?,'key_test')", arguments: [provider,model,Int64(Date().timeIntervalSince1970 * 1000),account,provider,model])
            return db.lastInsertedRowID
        }
    }
    func finishClaudeKeyTest(_ id: Int64, ok: Bool, usage: ProviderUsage, cost: ProviderCost, responseID: String?) {
        guard let database else { return }
        try? database.queue.write { db in
            try db.execute(sql: "UPDATE ask_attempt SET ended_at=?,outcome=?,input_tokens=?,cached_tokens=?,output_tokens=?,cost_microusd=?,cost_source=?,response_id=? WHERE id=? AND ended_at IS NULL", arguments: [Int64(Date().timeIntervalSince1970 * 1000),ok ? "ok" : "error",usage.inputTokens,usage.cachedTokens,usage.outputTokens,cost.microUSD,cost.source.rawValue,responseID,id])
            if db.changesCount > 0 { try ClaudeLedger.record(db,table:"ask_attempt",id:id,usage:usage) }
        }
    }
    func summaryTokenAverage() -> ProviderUsage? {
        guard let database else { return nil }
        return try? database.queue.read { try ClaudeLedger.average($0) }
    }
    var storedKeys: [String] {
        guard let database else { return [] }
        return (try? database.queue.unsafeReentrantRead { try String.fetchAll($0, sql: "SELECT key FROM setting") }) ?? []
    }
    func string(forKey key: String) -> String? { object(forKey: key) as? String }
    func data(forKey key: String) -> Data? { object(forKey: key) as? Data }
    func bool(forKey key: String) -> Bool {
        do { return (try readObject(forKey: key) as? NSNumber)?.boolValue ?? false }
        catch {
            Self.log.error("Account setting read failed")
            // A storage failure must not turn the owner's local-only choice into a cloud send.
            return key == "processing.onDeviceOnly"
        }
    }
    @discardableResult func set(_ value: Any?, forKey key: String, onlyIfMissing: Bool = false) -> Bool {
        guard let database else { return false }
        do {
            let encoded = try value.map(Self.encode)
            // Like reads, a write may come from inside a transaction on this queue (Ask's redo plan
            // reads ClaudeAccounts, whose first read saves the migrated list). A nested write()
            // would trap on GRDB's reentrancy check, so join the caller's transaction instead.
            // One statement, so it stays atomic when there is no outer transaction.
            try database.queue.unsafeReentrantWrite { db in
                if onlyIfMissing, let encoded {
                    try db.execute(sql: "INSERT OR IGNORE INTO setting(key,value) VALUES(?,?)", arguments: [key, encoded])
                    guard db.changesCount == 1 else { throw SettingsError.unavailable }
                } else { try Self.writeEncoded(db, key: key, value: encoded) }
            }
            // An observing instance signals from its setting-table observation once this write commits.
            if settingChanges == nil { DispatchQueue.main.async { [weak self] in self?.objectWillChange.send() } }
            return true
        } catch { Self.log.error("Account setting write failed"); return false }
    }
    // Ask receipts and their preference writes share this domain store transaction primitive.
    struct Snapshot: Codable, Equatable {
        let key: String
        let value: String?
    }
    static func snapshot(_ db: Database, keys: [String]) throws -> [Snapshot] {
        try keys.sorted().map { Snapshot(key: $0, value: try String.fetchOne(db, sql: "SELECT value FROM setting WHERE key=?", arguments: [$0])) }
    }
    private static func writeEncoded(_ db: Database, key: String, value: String?) throws {
        if let value {
            try db.execute(sql: "INSERT INTO setting(key,value) VALUES(?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value WHERE setting.value IS NOT excluded.value", arguments: [key, value])
        } else { try db.execute(sql: "DELETE FROM setting WHERE key=?", arguments: [key]) }
    }
    static func set(_ db: Database, value: Any, forKey key: String) throws {
        try writeEncoded(db, key: key, value: encode(value))
    }
    static func object(_ db: Database, forKey key: String) throws -> Any? {
        try String.fetchOne(db, sql: "SELECT value FROM setting WHERE key=?", arguments: [key]).flatMap(decode)
    }
    static func restore(_ db: Database, snapshot: [Snapshot]) throws {
        for entry in snapshot { try writeEncoded(db, key: entry.key, value: entry.value) }
    }
    static func encodedSnapshot(key: String, value: Any) throws -> Snapshot {
        Snapshot(key: key, value: try encode(value))
    }
    static func display(_ snapshot: Snapshot) -> String {
        guard let value = snapshot.value.flatMap(decode) else { return "Default (not saved)" }
        if let values = value as? [String] { return values.isEmpty ? "None" : values.joined(separator: ", ") }
        if let number = value as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return number.boolValue ? "On" : "Off" }
            return number.stringValue
        }
        return String(describing: value)
    }
    @discardableResult func removeObject(forKey key: String) -> Bool { set(nil, forKey: key) }
}
