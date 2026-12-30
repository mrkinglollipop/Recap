import CryptoKit
import Foundation
import GRDB
import Security

// Send to Agent: when a recap is written for a conversation that an A Recap Is Written step matches, the phone
// sends the recap (or only its commitments or key details) and the owner's instructions to their saved agent.
// This can be a Claude scheduled task's API trigger, a Grok Bot routine's webhook, a signed Grok automation
// webhook, or any other HTTPS webhook that takes a bearer key.
//
// Why the phone and not the server: the phone writes the recap, so it sends the moment the recap exists, and the
// agent's key never leaves this iPhone's Keychain (this device only, never synced, never mirrored, never logged).
//
// The guards, because this sends conversation content outside Recap:
// - exactly one request per routine and conversation, ever. The row is marked "sending" before the request goes out,
//   so a crash or a lost reply never sends it again (it closes as "unsure"); only a request that provably never
//   reached the agent (offline, host not found, 429 or 503) waits for the next pass, at most `maxTries` times;
// - new recaps only: after the routine was made AND after this action was added (`since`), within 3 days; Apply to
//   Earlier Recaps never sends;
// - a kept-private conversation is never sent, and the recovery gate holds any conversation it holds;
// - HTTPS only, redirects refused (a key is never carried to another host), no cookies or cache.

/// What a Send to Agent step sends.
enum AgentContent: String, CaseIterable, Codable {
    case recap, commitments, keyDetails = "key_details"
    var title: String {
        switch self {
        case .recap: "Full Recap"
        case .commitments: "Commitments"
        case .keyDetails: "Key Details"
        }
    }
    /// The words the editor uses to say what goes out.
    var phrase: String {
        switch self {
        case .recap: "its title, date, summary, commitments, key details, people and topics"
        case .commitments: "its title, date and commitments"
        case .keyDetails: "its title, date and key details"
        }
    }
}

/// The action's value: which connection, what to send, and the owner's instructions (optional).
struct AgentSend: Codable, Equatable, Hashable {
    var connection: String = ""
    var content: AgentContent = .recap
    var instructions: String = ""

    private enum Key: String, CodingKey { case connection, content, instructions }
    init(connection: String = "", content: AgentContent = .recap, instructions: String = "") {
        self.connection = connection; self.content = content; self.instructions = instructions
    }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: Key.self)
        connection = try values.decodeIfPresent(String.self, forKey: .connection) ?? ""
        content = (try? values.decodeIfPresent(AgentContent.self, forKey: .content)) ?? .recap
        instructions = try values.decodeIfPresent(String.self, forKey: .instructions) ?? ""
    }
}

/// The kind of agent endpoint, which decides how the request is built.
enum AgentKind: String, CaseIterable, Codable {
    /// claude.ai scheduled task (formerly "routine") with an API trigger: POST `{"text": …}` with its bearer token.
    case claude
    /// Grok Bot routine with a webhook trigger: POST JSON with `Authorization: Bearer <key>`.
    case grokBot = "grok_bot"
    /// Grok automation with a webhook trigger: Standard Webhooks signature with its `whsec_` signing secret.
    case grokSigned = "grok_signed"
    /// Any other HTTPS webhook that takes a bearer key and JSON.
    case webhook

    var title: String {
        switch self {
        case .claude: "Claude Scheduled Task"
        case .grokBot: "Grok Bot"
        case .grokSigned: "Grok Automation"
        case .webhook: "Other Webhook"
        }
    }
    var keyTitle: String { self == .grokSigned ? "Signing Secret" : (self == .claude ? "Token" : "Key") }
    var urlPrompt: String {
        switch self {
        case .claude: "https://api.anthropic.com/v1/claude_code/routines/…/fire"
        case .grokBot: "The Webhook’s “POST to” address"
        case .grokSigned: "The trigger’s endpoint"
        case .webhook: "https://…"
        }
    }
    /// Where to find the address and key, shown under the form.
    var setupHint: String {
        switch self {
        case .claude:
            "At claude.ai/code/routines, open the task, add an API trigger, copy the Fire URL, then Generate token and copy it (it’s shown once). "
                + "Write the task’s instructions to act on the recap in the routine-fire-payload block; Claude treats sent text as information, not orders."
        case .grokBot:
            "Ask the Bot to add a webhook trigger to the routine, then open the routine on a computer: copy “POST to” and “key”."
        case .grokSigned:
            "In Grok, add a Webhook trigger to the automation and save it, then copy the endpoint and the signing secret (starts with whsec_)."
        case .webhook:
            "Any HTTPS address that accepts a JSON POST with an “Authorization: Bearer” key."
        }
    }
}

/// A saved agent connection. Nothing here is the secret; the key is stored apart from it (`AgentConnectionStoring`).
struct AgentConnection: Codable, Equatable, Identifiable, Hashable {
    var id: String
    var name: String
    var kind: AgentKind
    var url: String
    var host: String { URL(string: url)?.host ?? url }

    /// HTTPS with a host and nothing hidden in it (no user or password part).
    static func validURL(_ text: String) -> URL? {
        guard let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              url.scheme?.lowercased() == "https", let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil else { return nil }
        return url
    }

    /// An empty replacement key is safe only for the same endpoint kind and normalized HTTPS host.
    func canReuseKey(kind: AgentKind, url: URL) -> Bool {
        guard self.kind == kind, let savedHost = Self.validURL(self.url)?.host, let newHost = url.host else { return false }
        return savedHost.lowercased() == newHost.lowercased()
    }
}

enum AgentConnectionError: Error, Equatable, LocalizedError {
    case name, url, key, keychain(OSStatus)
    var errorDescription: String? {
        switch self {
        case .name: "Give the agent a name."
        case .url: "The address must start with https://."
        case .key: "Paste the key. It can’t contain spaces."
        case .keychain: "Keychain is unavailable. Unlock your iPhone and try again."
        }
    }
}

/// Saved connections and their keys. Tests supply an in-memory one.
protocol AgentConnectionStoring {
    func all() throws -> [AgentConnection]
    func key(for id: String) throws -> String?
    func save(_ connection: AgentConnection, key: String) throws
    func delete(id: String) throws
}

/// Keychain, this device only (`AfterFirstUnlockThisDeviceOnly`, not synchronizable), so a send can run in the
/// background and nothing reaches iCloud Keychain, a backup restored elsewhere, the mirror or the server. The
/// connection (name, kind, address) and its key are separate items, so listing connections never reads a key.
struct AgentConnectionStore: AgentConnectionStoring {
    static let standard = AgentConnectionStore()
    var connectionService = "recap.agent-connection"
    var keyService = "recap.agent-key"

    private func query(_ service: String, _ id: String? = nil) -> [String: Any] {
        var query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                    kSecAttrSynchronizable as String: false]
        if let id { query[kSecAttrAccount as String] = id }
        return query
    }
    private func put(_ service: String, _ id: String, _ data: Data) throws {
        let attributes: [String: Any] = [kSecValueData as String: data,
                                         kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        var status = SecItemUpdate(query(service, id) as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query(service, id).merging(attributes) { _, new in new } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw AgentConnectionError.keychain(status) }
    }
    func all() throws -> [AgentConnection] {
        // Keychain won't return several items' data in one call, so list the accounts, then read each one.
        var query = query(connectionService)
        query[kSecReturnAttributes as String] = true; query[kSecMatchLimit as String] = kSecMatchLimitAll
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess, let items = result as? [[String: Any]] else { throw AgentConnectionError.keychain(status) }
        return try items.compactMap { $0[kSecAttrAccount as String] as? String }.compactMap { id in
            try read(connectionService, id).flatMap { try? JSONDecoder().decode(AgentConnection.self, from: $0) }
        }
        .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }
    private func read(_ service: String, _ id: String) throws -> Data? {
        var query = query(service, id)
        query[kSecReturnData as String] = true; query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw AgentConnectionError.keychain(status) }
        return data
    }
    func key(for id: String) throws -> String? {
        try read(keyService, id).flatMap { String(data: $0, encoding: .utf8) }
    }
    func save(_ connection: AgentConnection, key: String) throws {
        try put(keyService, connection.id, Data(key.utf8))
        try put(connectionService, connection.id, try JSONEncoder().encode(connection))
    }
    func delete(id: String) throws {
        for service in [keyService, connectionService] {
            let status = SecItemDelete(query(service, id) as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw AgentConnectionError.keychain(status) }
        }
    }
}

extension AgentConnectionStoring {
    /// Checks and saves a new or edited connection. Keep the saved key only for the same host and kind.
    @discardableResult
    func save(id: String? = nil, name: String, kind: AgentKind, url: String, key: String) throws -> AgentConnection {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw AgentConnectionError.name }
        guard let valid = AgentConnection.validURL(url) else { throw AgentConnectionError.url }
        var key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if key.lowercased().hasPrefix("bearer ") { key = String(key.dropFirst(7)).trimmingCharacters(in: .whitespaces) }
        if key.isEmpty, let id, let existing = try all().first(where: { $0.id == id }),
           existing.canReuseKey(kind: kind, url: valid), let saved = try self.key(for: id) {
            key = saved
        }
        guard !key.isEmpty, !key.unicodeScalars.contains(where: {
            CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.controlCharacters.contains($0)
        }) else { throw AgentConnectionError.key }
        let connection = AgentConnection(id: id ?? UUID().uuidString.lowercased(), name: name, kind: kind, url: valid.absoluteString)
        try save(connection, key: key)
        return connection
    }
}

/// The HTTP layer, injectable for tests.
protocol AgentTransport {
    func send(_ request: URLRequest) async throws -> HTTPURLResponse
}

/// An ephemeral session (no cookies, no cache) that refuses every redirect, so a key is never carried to another host.
final class URLSessionAgentTransport: NSObject, AgentTransport, URLSessionTaskDelegate {
    private lazy var session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 60
        configuration.waitsForConnectivity = false
        configuration.httpShouldSetCookies = false
        return URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }()
    func send(_ request: URLRequest) async throws -> HTTPURLResponse {
        let (_, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        return http
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

enum RoutineAgentSend {
    /// What the step's row in `routine_filed` says (`Changes.agent`).
    static let pending = "pending", sending = "sending", done = "done", skipped = "skipped", failed = "failed", unsure = "unsure"
    /// Why (`Changes.agentNote`).
    static let noConnection = "no_connection", offline = "offline", busy = "busy", refused = "refused",
               keptPrivate = "private", empty = "empty", tooOld = "too_old", onDeviceOnly = "on_device_only"
    static let maxTries = 3
    /// The account's On-device Only setting, read each time it is checked.
    /// On-device Only, read from the transaction it guards. Never through `AccountSettings.standard`: these calls run
    /// inside a database write, and a first open of the shared settings there reenters the queue (GRDB traps).
    /// A read that fails counts as on: a storage error must not turn the owner's local-only choice into a send.
    static func onDeviceOnlyIsOn(_ db: Database) -> Bool {
        do { return (try AccountSettings.object(db, forKey: "processing.onDeviceOnly") as? NSNumber)?.boolValue ?? false }
        catch { return true }
    }
    /// Claude's fire endpoint takes up to 65,536 characters of text; keep well inside it.
    static let maxText = 60_000
    /// A "sending" row older than this belongs to a request that never finished (the app was closed mid-send).
    static let stale: Int64 = 5 * 60_000

    static func sinceKey(_ rule: UUID) -> String { "routine.agent.since." + rule.uuidString.lowercased() }

    static func send(of rule: RecordingRule) -> AgentSend? {
        for case .sendToAgent(let send) in rule.actions { return send }
        return nil
    }

    /// Keeps `since` in step with the saved rules (called in the rules' save transaction), as for Reminders.
    static func syncSince(_ db: Database, rules: [RecordingRule], now: Int64) throws {
        let wanted = Set(rules.filter { send(of: $0) != nil }.map { sinceKey($0.id) })
        for key in try String.fetchAll(db, sql: "SELECT key FROM setting WHERE key LIKE 'routine.agent.since.%'") where !wanted.contains(key) {
            try db.execute(sql: "DELETE FROM setting WHERE key=?", arguments: [key])
        }
        for key in wanted { try db.execute(sql: "INSERT OR IGNORE INTO setting(key,value) VALUES(?,?)", arguments: [key, String(now)]) }
    }

    /// Whether this conversation may be sent for this routine: a new recap, not private, not held by recovery.
    /// Not while On-device Only is on: a recap written then is never sent, even after the setting is turned off.
    static func allowed(_ db: Database, rule: RecordingRule, conversation id: Int64, start: Int64,
                        onDeviceOnly: Bool? = nil) throws -> Bool {
        guard !(onDeviceOnly ?? onDeviceOnlyIsOn(db)), send(of: rule) != nil,
              let since = try String.fetchOne(db, sql: "SELECT value FROM setting WHERE key=?", arguments: [sinceKey(rule.id)]).flatMap({ Int64($0) }),
              start >= since else { return false }
        if try RuleProcessingIntervals.conversation(db, id: id).isKeptPrivate { return false }
        return try !RecapRecovery.gatesConversation(db, id: id)
    }

    struct Job: Equatable {
        let key: String
        let conversationID: Int64
        let send: AgentSend
        let routine: String
        let tries: Int
    }

    /// Sends waiting to run. Closes, without sending: a routine that lost the action or was turned off, a conversation
    /// now private or held by recovery, one waiting longer than 3 days, every automatic agent send while
    /// On-device Only is on (Hunt 3 SET-3), and a send left mid-way ("unsure", never resent).
    static func pendingJobs(_ db: Database, now: Int64, onDeviceOnly: Bool? = nil) throws -> [Job] {
        let onDeviceOnly = onDeviceOnly ?? onDeviceOnlyIsOn(db)
        var jobs: [Job] = []
        for row in try Row.fetchAll(db, sql: """
            SELECT rf.rule_id,rf.conversation_id,rf.changes,rf.filed_at,r.body,r.enabled
            FROM routine_filed rf LEFT JOIN rule r ON r.id=rf.rule_id JOIN conversation c ON c.id=rf.conversation_id
            WHERE json_extract(rf.changes,'$.agent') IN ('\(pending)','\(sending)') AND \(RoutineFiling.undoneSQL) IS NULL
            ORDER BY c.start_time,c.id
            """) {
            let key: String = row["rule_id"], id: Int64 = row["conversation_id"], filedAt: Int64 = row["filed_at"]
            let changes = (try? JSONDecoder().decode(RoutineFiling.Changes.self, from: Data((row["changes"] as String).utf8))) ?? RoutineFiling.Changes()
            if changes.agent == sending {
                if now - (changes.agentAt ?? 0) > stale { try record(db, key: key, conversation: id, state: unsure, note: changes.agentNote, at: now) }
                continue
            }
            let body: Data? = row["body"]
            guard let body, (row["enabled"] as Bool?) == true, let rule = try? JSONDecoder().decode(RecordingRule.self, from: body),
                  let send = send(of: rule) else {
                try record(db, key: key, conversation: id, state: skipped, at: now); continue
            }
            if try skipIfIneligible(db, key: key, conversation: id, filedAt: filedAt, now: now, onDeviceOnly: onDeviceOnly) { continue }
            jobs.append(Job(key: key, conversationID: id, send: send, routine: rule.routine?.name ?? rule.routineName(),
                            tries: changes.agentTries ?? 0))
        }
        return jobs
    }

    private static func skipIfIneligible(_ db: Database, key: String, conversation id: Int64, filedAt: Int64, now: Int64,
                                         onDeviceOnly: Bool) throws -> Bool {
        let note: String?
        if onDeviceOnly { note = Self.onDeviceOnly }
        else if try RuleProcessingIntervals.conversation(db, id: id).isKeptPrivate { note = keptPrivate }
        else if try RecapRecovery.gatesConversation(db, id: id) { note = nil }
        else if now - filedAt > RoutineFiling.window { note = tooOld }
        else { return false }
        try record(db, key: key, conversation: id, state: skipped, note: note, at: now)
        return true
    }

    // MARK: What is sent

    /// The conversation as the agent sees it. Never the transcript or audio: the agent can read those through the
    /// Recap connector with `conversation_id` (the connector's mirror ID is the same number).
    struct Payload: Equatable {
        var conversationID: Int64
        var title: String
        var start: Int64
        var end: Int64
        var routine: String
        var content: AgentContent
        var instructions: String
        var body: String
        var isEmpty: Bool { body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

        /// One text block, for agents that take text (Claude) and as `text` for the others.
        func text(timeZone: TimeZone = .current, locale: Locale = .current) -> String {
            var out = ["Recap routine “\(routine)” sent this \(content == .recap ? "recap" : content.title.lowercased()) from a newly recorded conversation."]
            out.append("Conversation: \(title) (\(Self.when(start, end, timeZone: timeZone, locale: locale)))")
            out.append("Recap connector ID: \(conversationID) (get_conversation with this ID reads the whole recap and, if needed, the transcript).")
            let instructions = instructions.trimmingCharacters(in: .whitespacesAndNewlines)
            if !instructions.isEmpty { out.append("Instructions:\n\(instructions)") }
            out.append(body.trimmingCharacters(in: .whitespacesAndNewlines))
            let text = out.joined(separator: "\n\n") + "\n"
            guard text.count > RoutineAgentSend.maxText else { return text }
            return String(text.prefix(RoutineAgentSend.maxText - 120)) + "\n\n[Cut to fit. Read the rest with get_conversation.]\n"
        }

        static func when(_ start: Int64, _ end: Int64, timeZone: TimeZone, locale: Locale) -> String {
            let formatter = DateFormatter()
            formatter.locale = locale; formatter.timeZone = timeZone
            formatter.dateStyle = .full; formatter.timeStyle = .short
            let minutes = max(1, Int((end - start) / 60_000))
            return "\(formatter.string(from: Date(timeIntervalSince1970: Double(start) / 1000))), \(minutes) min"
        }
    }

    /// Builds what this step would send for this conversation.
    static func payload(_ db: Database, store: ProcessingStore, conversation id: Int64, send: AgentSend, routine: String) throws -> Payload? {
        guard let row = try Row.fetchOne(db, sql: "SELECT start_time,end_time,import_id FROM conversation WHERE id=?", arguments: [id]) else { return nil }
        let start: Int64 = row["start_time"], end: Int64 = row["end_time"]
        let detail = try store.recapDetail(db, conversationID: id, importID: row["import_id"], startTime: start, endTime: end)
        let summary = try String.fetchOne(db, sql: "SELECT body FROM summary WHERE scope='conversation' AND scope_key=?", arguments: [String(id)])
        let json = summary.flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
        let card = RecapConversation(id: "conversation-\(id)", startMilliseconds: start, endMilliseconds: end, lines: [],
                                     importID: row["import_id"], conversationID: id, aiTitle: json?["title"] as? String,
                                     aiGist: (json?["gist"] as? String).map(RecapEmphasis.plain) ?? detail.gist)
        let title = card.hasFinalRecap ? card.title : ((json?["title"] as? String) ?? "Conversation")
        let live = detail.items.filter { $0.ownerState != "dropped" && $0.dupOf == nil }
        let body: String
        switch send.content {
        case .recap:
            // The share sheet's Markdown, without the transcript (the card holds no lines), and without its own title.
            body = RecapMarkdown.recap(card, detail: detail).components(separatedBy: "\n\n").dropFirst(2).joined(separator: "\n\n")
        case .commitments:
            let lines = live.filter { $0.kind == "promise" }.map { item -> String in
                let who: String
                switch item.direction {
                case "i_owe": who = "mine"
                case "owed_to_me": who = "owed to me" + (item.personName.map { " by \($0)" } ?? "")
                default: who = item.personName ?? "someone else"
                }
                let due = item.dueDate.isEmpty ? "" : ", due \(item.dueDate)"
                return "- \(oneLine(item.text)) (\(who)\(due))"
            }
            body = lines.isEmpty ? "" : "## Commitments\n\n" + lines.joined(separator: "\n")
        case .keyDetails:
            let lines = live.filter { $0.kind != "promise" && detail.layout?.notes?[$0.uid]?.key == true }.map { "- \(oneLine($0.text))" }
            body = lines.isEmpty ? "" : "## Key Details\n\n" + lines.joined(separator: "\n")
        }
        return Payload(conversationID: id, title: title, start: start, end: end, routine: routine,
                       content: send.content, instructions: send.instructions, body: body)
    }
    private static func oneLine(_ s: String) -> String {
        s.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The one request for this payload. `deliveryID` is the same for a routine and conversation every time, so a
    /// Standard Webhooks receiver also drops a duplicate on its side.
    static func request(_ payload: Payload, connection: AgentConnection, key: String, deliveryID: String,
                        now: Date = Date(), timeZone: TimeZone = .current) throws -> URLRequest {
        guard let url = AgentConnection.validURL(connection.url) else { throw AgentConnectionError.url }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let text = payload.text(timeZone: timeZone)
        let body: Data
        switch connection.kind {
        case .claude:
            body = try JSONSerialization.data(withJSONObject: ["text": text], options: [.sortedKeys])
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
            request.setValue("experimental-cc-routine-2026-04-01", forHTTPHeaderField: "anthropic-beta")
        case .grokBot, .grokSigned, .webhook:
            let iso = ISO8601DateFormatter()
            body = try JSONSerialization.data(withJSONObject: [
                "source": "recap", "routine": payload.routine, "conversation_id": String(payload.conversationID),
                "title": payload.title, "started_at": iso.string(from: Date(timeIntervalSince1970: Double(payload.start) / 1000)),
                "ended_at": iso.string(from: Date(timeIntervalSince1970: Double(payload.end) / 1000)),
                "content": payload.content.rawValue, "instructions": payload.instructions, "text": text
            ], options: [.sortedKeys])
        }
        request.httpBody = body
        if connection.kind == .grokSigned {
            let stamp = String(Int(now.timeIntervalSince1970))
            guard let secret = Data(base64Encoded: key.hasPrefix("whsec_") ? String(key.dropFirst(6)) : key) else { throw AgentConnectionError.key }
            var signed = Data("\(deliveryID).\(stamp).".utf8); signed.append(body)
            let mac = HMAC<SHA256>.authenticationCode(for: signed, using: SymmetricKey(data: secret))
            request.setValue(deliveryID, forHTTPHeaderField: "webhook-id")
            request.setValue(stamp, forHTTPHeaderField: "webhook-timestamp")
            request.setValue("v1," + Data(mac).base64EncodedString(), forHTTPHeaderField: "webhook-signature")
        } else {
            request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        }
        return request
    }
    static func deliveryID(key: String, conversation id: Int64) -> String {
        "msg_recap_" + key.replacingOccurrences(of: "-", with: "") + "_\(id)"
    }

    // MARK: Running

    private static func record(_ db: Database, key: String, conversation id: Int64, state: String, note: String? = nil,
                               tries: Int? = nil, status: Int? = nil, at: Int64) throws {
        guard let raw = try String.fetchOne(db, sql: "SELECT changes FROM routine_filed WHERE rule_id=? AND conversation_id=?", arguments: [key, id]),
              var changes = try? JSONDecoder().decode(RoutineFiling.Changes.self, from: Data(raw.utf8)) else { return }
        changes.agent = state
        changes.agentNote = note
        changes.agentAt = at
        if let tries { changes.agentTries = tries }
        if let status { changes.agentStatus = status }
        try db.execute(sql: "UPDATE routine_filed SET changes=? WHERE rule_id=? AND conversation_id=? AND \(RoutineFiling.undoneSQL) IS NULL",
                       arguments: [changes.encoded, key, id])
    }
    private enum Claim { case ready, waiting, skipped }
    /// Moves a pending row to "sending" only if it is still pending, so two passes can never both send it.
    /// Rechecks the routine, privacy, recovery and expiry after earlier sends in the batch may have taken time.
    private static func claim(_ db: Database, key: String, conversation id: Int64, send planned: AgentSend, at: Int64,
                              onDeviceOnly: Bool?) throws -> Claim {
        let onDeviceOnly = onDeviceOnly ?? onDeviceOnlyIsOn(db)
        guard let row = try Row.fetchOne(db, sql: "SELECT body,enabled FROM rule WHERE id=?", arguments: [key]),
              (row["enabled"] as Bool?) == true, let body: Data = row["body"],
              let rule = try? JSONDecoder().decode(RecordingRule.self, from: body), send(of: rule) == planned else { return .waiting }
        guard let filed = try Row.fetchOne(db, sql: "SELECT filed_at,changes FROM routine_filed WHERE rule_id=? AND conversation_id=? AND \(RoutineFiling.undoneSQL) IS NULL",
                                           arguments: [key, id]), let raw: String = filed["changes"],
              var changes = try? JSONDecoder().decode(RoutineFiling.Changes.self, from: Data(raw.utf8)), changes.agent == pending else { return .waiting }
        if try skipIfIneligible(db, key: key, conversation: id, filedAt: filed["filed_at"], now: at, onDeviceOnly: onDeviceOnly) { return .skipped }
        changes.agent = sending; changes.agentAt = at
        try db.execute(sql: "UPDATE routine_filed SET changes=? WHERE rule_id=? AND conversation_id=?", arguments: [changes.encoded, key, id])
        return .ready
    }

    /// Errors that mean the request never left the phone or never reached the agent, so a later pass may send it.
    static func neverSent(_ error: Error) -> Bool {
        guard let error = error as? URLError else { return false }
        return [.notConnectedToInternet, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed, .dataNotAllowed,
                .internationalRoamingOff, .callIsActive, .secureConnectionFailed, .serverCertificateUntrusted,
                .serverCertificateHasBadDate, .serverCertificateNotYetValid, .serverCertificateHasUnknownRoot,
                .clientCertificateRejected, .appTransportSecurityRequiresSecureConnection].contains(error.code)
    }

    /// Runs one waiting send: at most one request. Returns the state it left.
    @discardableResult
    static func run(_ job: Job, database: RecapDatabase, store: AgentConnectionStoring, transport: AgentTransport,
                    now: @escaping () -> Date = Date.init, onDeviceOnly: (() -> Bool)? = nil) async -> String {
        let key = job.key, id = job.conversationID
        func stamp() -> Int64 { Int64(now().timeIntervalSince1970 * 1000) }
        func note(_ state: String, _ note: String? = nil, tries: Int? = nil, status: Int? = nil) async -> String {
            let at = stamp()
            try? await database.queue.write { try record($0, key: key, conversation: id, state: state, note: note, tries: tries, status: status, at: at) }
            return state
        }
        // A missing connection or key: nothing was sent, so it waits (the editor says why).
        guard let connection = (try? store.all())?.first(where: { $0.id == job.send.connection }),
              let secret = try? store.key(for: connection.id), !secret.isEmpty else { return await note(pending, noConnection) }
        let store = ProcessingStore(database: database)
        let built = try? await database.queue.read { try payload($0, store: store, conversation: id, send: job.send, routine: job.routine) }
        guard let built else { return await note(skipped) }
        if built.isEmpty { return await note(skipped, empty) }
        guard let outgoing = try? Self.request(built, connection: connection, key: secret, deliveryID: deliveryID(key: key, conversation: id), now: now())
        else { return await note(failed, refused) }
        let at = stamp()
        // On-device Only is read again here, just before the request (inside the claim's transaction unless a test
        // supplies it): it may have been turned on since the job was read.
        let localOnly = onDeviceOnly?()
        let claim = try? await database.queue.write { try Self.claim($0, key: key, conversation: id, send: job.send, at: at, onDeviceOnly: localOnly) }
        switch claim {
        case .ready: break
        case .skipped: return skipped
        case .waiting, nil: return sending
        }
        do {
            let response = try await transport.send(outgoing)
            switch response.statusCode {
            case 200..<300: return await note(done, status: response.statusCode)
            case 429, 503:
                // The agent turned it away before starting a run. Try on a later pass.
                let tries = job.tries + 1
                return await note(tries >= maxTries ? failed : pending, busy, tries: tries, status: response.statusCode)
            case 408, 500..<600:
                return await note(unsure, status: response.statusCode)
            default: return await note(failed, refused, status: response.statusCode)
            }
        } catch {
            if neverSent(error) {
                let tries = job.tries + 1
                return await note(tries >= maxTries ? failed : pending, offline, tries: tries)
            }
            // Timed out or cut off after it went out: the agent may have started a run. Never send it again.
            return await note(unsure)
        }
    }

    /// What the editor says about a step's sends so far.
    struct Status: Equatable {
        var sent = 0
        var waiting = 0
        var note: String?
        var lastProblem: String?
        var lastStatus: Int?
        var uncertain = 0
        var line: String {
            if uncertain > 0 { return "A recap may have been sent. Check the agent before sending it again." }
            if waiting > 0, note == RoutineAgentSend.noConnection { return "Waiting: the agent’s connection or key is missing. Choose it again." }
            if waiting > 0, note == RoutineAgentSend.offline || note == RoutineAgentSend.busy { return "Waiting to send: the agent couldn’t be reached. Recap tries again with the next recap." }
            if let lastProblem {
                switch lastProblem {
                case RoutineAgentSend.refused:
                    let code = lastStatus.map { " (\($0))" } ?? ""
                    return "The last send was refused\(code). Check the address and key."
                case RoutineAgentSend.unsure: return "The last send got no clear answer. Check the agent; Recap won’t send it again."
                case RoutineAgentSend.offline: return "The last send couldn’t reach the agent after \(RoutineAgentSend.maxTries) tries."
                default: break
                }
            }
            if sent > 0 { return sent == 1 ? "1 recap sent so far." : "\(sent) recaps sent so far." }
            return "Nothing sent yet."
        }
    }
    static func status(_ db: Database, rule: UUID) throws -> Status {
        var status = Status()
        for row in try Row.fetchAll(db, sql: "SELECT changes FROM routine_filed WHERE rule_id=? AND \(RoutineFiling.undoneSQL) IS NULL ORDER BY filed_at",
                                    arguments: [rule.uuidString.lowercased()]) {
            guard let changes = try? JSONDecoder().decode(RoutineFiling.Changes.self, from: Data((row["changes"] as String).utf8)) else { continue }
            switch changes.agent {
            case done: status.sent += 1; status.lastProblem = nil
            case pending: status.waiting += 1; status.note = changes.agentNote ?? status.note
            case failed:
                status.lastProblem = changes.agentNote == busy || changes.agentNote == offline ? offline : refused
                status.lastStatus = changes.agentStatus
            case unsure: status.uncertain += 1
            default: break
            }
        }
        if status.uncertain > 0 { status.lastProblem = unsure }
        return status
    }
}
