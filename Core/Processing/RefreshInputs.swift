import CryptoKit
import Foundation
import GRDB

/// Content identity and per-item loop receipts. Stored transactionally in the existing
/// settings table; no schema migration, request text, or change to provider/model selection.
enum RefreshInputs {
    static func hash(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// All three adapters use user messages. Claude can encode content as text blocks.
    static func userInput(_ body: Data) -> String? {
        if let own = try? JSONDecoder().decode(OwnModelRecapWire.self, from: body) { return own.input }
        guard let root = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let messages = (root["messages"] ?? root["input"]) as? [[String: Any]] else { return nil }
        let users = messages.filter { $0["role"] as? String == "user" }.compactMap { message -> String? in
            if let text = message["content"] as? String { return text }
            if let blocks = message["content"] as? [[String: Any]] {
                return blocks.compactMap { $0["text"] as? String }.joined(separator: "\n")
            }
            return nil
        }
        return users.isEmpty ? nil : users.joined(separator: "\n")
    }

    /// `content` is a week's `RollupInputBuilder.contentFingerprint` (Audit 2 #16); nil for days
    /// and for rows saved before it existed.
    struct Built: Codable { let run: Int64; let fingerprint: String; var content: String? = nil }
    private static func builtKey(_ scope: String) -> String { "processing.refresh.built.\(scope)" }
    private static func load(_ db: Database, scope: String, run: Int64) throws -> Built? {
        guard let data = try AccountSettings.object(db, forKey: builtKey(scope)) as? Data,
              let built = try? JSONDecoder().decode(Built.self, from: data), built.run == run else { return nil }
        return built
    }
    static func built(_ db: Database, scope: String, run: Int64) throws -> String? {
        try load(db, scope: scope, run: run)?.fingerprint
    }
    static func builtContent(_ db: Database, scope: String, run: Int64) throws -> String? {
        try load(db, scope: scope, run: run)?.content
    }
    static func saveBuilt(_ db: Database, scope: String, run: Int64, fingerprint: String, content: String? = nil) throws {
        try AccountSettings.set(db, value: JSONEncoder().encode(Built(run: run, fingerprint: fingerprint, content: content)), forKey: builtKey(scope))
    }

    static let hourlyLimit = 8
    static let hour: Int64 = 3_600_000
    static let loopReason = "Repeated requests with unchanged inputs; this item's refresh loop was stopped. Other updates continue."
    private static let prefix = "processing.refresh.loop."
    struct Purchase: Codable { let fingerprint: String; let at: Int64 }
    struct Loop: Codable {
        var purchases: [Purchase] = []
        var blockedFingerprint: String?
        var blockedAt: Int64?
    }
    struct Cause: Identifiable, Equatable {
        let id: String
        let at: Int64
        let reason: String
        var name: String? = nil
        var title: String {
            let parts = id.split(separator: ":")
            guard parts.count >= 2 else { return "Summary update" }
            switch parts[0] {
            case "extract": return name.map { "Conversation · \($0)" } ?? "Conversation update"
            case "day": return "Day \(parts[1])"
            case "week": return "Week \(parts[1])"
            case "topic": return name.map { "Topic · \($0)" } ?? "Topic update"
            default: return "Summary update"
            }
        }
    }

    /// Called only at the actual send/claim boundary. Split extraction parts have separate
    /// identities, so a long conversation is never mistaken for repeated purchases.
    static func purchase(_ db: Database, item: String, fingerprint: String, now: Int64) throws -> Bool {
        let key = prefix + item
        var state = try (AccountSettings.object(db, forKey: key) as? Data)
            .flatMap { try? JSONDecoder().decode(Loop.self, from: $0) } ?? Loop()
        if state.blockedFingerprint == fingerprint { return false }
        // A real edit or Undo ends the unchanged-input run. Returning to an older value
        // after another real edit is normal work, not eight consecutive duplicate buys.
        if let last = state.purchases.last, last.fingerprint != fingerprint { state.purchases = [] }
        state.purchases.removeAll { $0.at <= now - hour }
        if state.purchases.filter({ $0.fingerprint == fingerprint }).count >= hourlyLimit {
            state.blockedFingerprint = fingerprint; state.blockedAt = now
            try AccountSettings.set(db, value: JSONEncoder().encode(state), forKey: key)
            return false
        }
        state.blockedFingerprint = nil
        state.purchases.append(Purchase(fingerprint: fingerprint, at: now))
        try AccountSettings.set(db, value: JSONEncoder().encode(state), forKey: key)
        return true
    }

    /// An attempt that never reached the provider (offline, upload not sent, rejected key, batch
    /// with no result) is not a purchase: its claim is taken back, so a phone that is offline for
    /// a while never trips the loop guard on work it could not send.
    static func unsent(_ db: Database, item: String, fingerprint: String) throws {
        let key = prefix + item
        guard var state = try (AccountSettings.object(db, forKey: key) as? Data)
            .flatMap({ try? JSONDecoder().decode(Loop.self, from: $0) }),
              let index = state.purchases.lastIndex(where: { $0.fingerprint == fingerprint }) else { return }
        state.purchases.remove(at: index)
        try AccountSettings.set(db, value: JSONEncoder().encode(state), forKey: key)
    }

    static func causes(_ db: Database) throws -> [Cause] {
        try String.fetchAll(db, sql: "SELECT key FROM setting WHERE key LIKE ?", arguments: [prefix + "%"]).compactMap { key in
            guard let data = try AccountSettings.object(db, forKey: key) as? Data,
                  let state = try? JSONDecoder().decode(Loop.self, from: data), let at = state.blockedAt else { return nil }
            let item = String(key.dropFirst(prefix.count)), parts = item.split(separator: ":")
            var name: String?
            if parts.count >= 2 {
                if parts[0] == "extract" {
                    name = try String.fetchOne(db, sql: "SELECT json_extract(body,'$.title') FROM summary WHERE scope='conversation' AND scope_key=?", arguments: [String(parts[1])])
                } else if parts[0] == "topic" {
                    name = try String.fetchOne(db, sql: "SELECT title FROM thread WHERE id=?", arguments: [String(parts[1])])
                }
            }
            if name?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true { name = nil }
            return Cause(id: item, at: at, reason: loopReason, name: name)
        }.sorted { $0.at > $1.at }
    }
}
