import Foundation
import GRDB
import CryptoKit

/// Screen-only entries in the Ask action registry. Opening never performs the requested operation.
enum AskScreenRoute: String, CaseIterable {
    case account = "open_account", passkeys = "open_passkeys", devices = "open_signed_in_phones"
    case backup = "open_backup", recovery = "open_recovery", deleteAccount = "open_delete_account"
    case keys = "open_ai_keys", pendant = "open_pendant", firmware = "open_firmware"
    case transcription = "open_transcription", spending = "open_spending", improve = "open_improve"
    case mirror = "open_recap_in_claude", share = "open_share", export = "open_export"
    case reminders = "open_reminders", calendar = "open_calendar", imports = "open_imports"
    case files = "open_files"
    case deleteRecap = "open_recap_deletion", diagnostics = "open_transcription_diagnostics"
    case notifications = "open_notification_permissions"

    var title: String {
        switch self {
        case .account: "Account"
        case .passkeys: "Passkeys"
        case .devices: "Signed-In iPhones"
        case .backup: "Backup"
        case .recovery: "Recovery Code"
        case .deleteAccount: "Delete Account"
        case .keys: "AI Keys"
        case .pendant: "Pendant"
        case .firmware: "Firmware"
        case .transcription: "Transcription"
        case .spending: "Spending"
        case .improve: "Improve"
        case .mirror: "Recap in Claude"
        case .share: "Share"
        case .export: "Export Data for Support"
        case .reminders: "Reminders"
        case .calendar: "Calendar"
        case .imports: "Imports"
        case .files: "Files"
        case .deleteRecap: "Recap Deletion"
        case .diagnostics: "Transcription Diagnostics"
        case .notifications: "Notifications"
        }
    }
    var definition: ProviderToolDefinition {
        let destination = self == .files ? "the Files tab library, where Ask's own files are under Made by Ask" : title
        return .init(name: rawValue, description: "Propose opening \(destination). Never executes, sends, requests permission or accesses credentials. target is a conversation id for recap deletion/share, file:UID for file sharing, otherwise empty. The owner must act on the destination screen.", parameters: .object([
            "type": .string("object"), "properties": .object(["target": .object(["type": .string("string")])]),
            "required": .array([.string("target")]), "additionalProperties": .bool(false)]))
    }
    static func resolve(_ action: AskAction) -> Self? {
        if action.kind == "reminder" { return .reminders }
        if action.kind == "event" { return .calendar }
        if action.kind == "redo_recap", ["proposed", "opened", "cancelled"].contains(action.state) { return .improve }
        return Self(rawValue: action.kind)
    }
}

struct AskScreenRouteStore {
    let database: RecapDatabase
    static func migrate(_ db: Database) throws {
        let original = try String.fetchOne(db, sql: "SELECT sql FROM sqlite_master WHERE type='table' AND name='ask_action'")!
        let objects = try String.fetchAll(db, sql: "SELECT sql FROM sqlite_master WHERE tbl_name='ask_action' AND type IN ('index','trigger') AND sql IS NOT NULL")
        let entries = AskScreenRoute.allCases.map { "'" + $0.rawValue + "'" }.joined(separator: ",")
        let body = String(original[original.firstIndex(of: "(")!...])
            .replacingOccurrences(of: "'combine_conversations'", with: "'combine_conversations'," + entries)
            .replacingOccurrences(of: "'undone'", with: "'undone','opened'")
        try db.execute(sql: "CREATE TABLE aska1_action " + body)
        try db.execute(sql: "INSERT INTO aska1_action SELECT * FROM ask_action; DROP TABLE ask_action; ALTER TABLE aska1_action RENAME TO ask_action")
        for object in objects { try db.execute(sql: object) }
    }
    private func fingerprint(_ row: Row) -> String {
        var bytes = Data()
        for value in row.databaseValues {
            let encoded: String
            switch value.storage {
            case .null: encoded = "null"
            case .int64(let number): encoded = "int:" + String(number)
            case .double(let number): encoded = "double:" + String(number)
            case .string(let string): encoded = "string:" + string
            case .blob(let data): encoded = "blob:" + data.base64EncodedString()
            }
            bytes.append(Data((String(encoded.utf8.count) + ":" + encoded).utf8))
        }
        return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }
    private func snapshot(_ db: Database, route: AskScreenRoute, target: String) throws -> String {
        guard route == .share || route == .deleteRecap else {
            guard target.isEmpty else { throw AskActionError.badArguments }; return ""
        }
        if route == .share, target.hasPrefix("file:") {
            guard let row = try Row.fetchOne(db, sql: "SELECT m.* FROM made_item m WHERE uid=? AND \(AskStore.madeAvailableDuringForget)", arguments: [String(target.dropFirst(5))]) else { throw AskStore.StoreError.notFound }
            // Includes bytes/spec so replacement under the same uid cannot silently change the handoff.
            return fingerprint(row)
        }
        guard let id = Int64(target), let row = try Row.fetchOne(db, sql: "SELECT c.*,s.body AS recap_body FROM conversation c LEFT JOIN summary s ON s.scope='conversation' AND s.scope_key=CAST(c.id AS TEXT) WHERE c.id=? AND c.state!='merged'", arguments: [id]) else { throw AskStore.StoreError.notFound }
        return fingerprint(row)
    }
    func propose(_ route: AskScreenRoute, target: String, exchangeID: Int64, exchangeUID: String) throws -> String {
        try database.queue.write { db in
            guard try Bool.fetchOne(db, sql: "SELECT 1 FROM ask_exchange WHERE id=? AND uid=? AND state='asking'", arguments: [exchangeID, exchangeUID]) == true else { throw AskStore.StoreError.notFound }
            let before = try snapshot(db, route: route, target: target), uid = UUID().uuidString
            let detail = "Target: \(route.title)\(target.isEmpty ? "" : " · " + target)\nBefore: Nothing changed.\nAfter: Opens \(route.title). You choose what happens there. Nothing is sent or changed by Ask.\nUndo: Not applicable to opening a screen."
            try db.execute(sql: "INSERT INTO ask_action(uid,exchange_id,kind,title,start,end,target,detail) VALUES(?,?,?,?,?,?,?,?)", arguments: [uid, exchangeID, route.rawValue, "Open " + route.title, "", before, target, detail])
            return uid
        }
    }
    func proposeRedo(target: String, exchangeID: Int64, exchangeUID: String) throws -> String {
        try database.queue.write { db in
            guard try Bool.fetchOne(db, sql: "SELECT 1 FROM ask_exchange WHERE id=? AND uid=? AND state='asking'", arguments: [exchangeID, exchangeUID]) == true,
                  let id = Int64(target),
                  try Bool.fetchOne(db, sql: "SELECT 1 FROM conversation WHERE id=? AND state!='merged'", arguments: [id]) == true else {
                throw AskStore.StoreError.notFound
            }
            let uid = UUID().uuidString
            let detail = "Target: Improve · \(target)\nBefore: Nothing changed.\nAfter: Opens Improve for this recap. You choose what happens there. Nothing is sent or changed by Ask.\nUndo: Not applicable to opening a screen."
            try db.execute(sql: "INSERT INTO ask_action(uid,exchange_id,kind,title,target,detail) VALUES(?,?,?,?,?,?)", arguments: [uid, exchangeID, "redo_recap", "Open Improve", target, detail])
            return uid
        }
    }
    /// Claim once and revalidate the stored target, rather than trusting a stale rendered card.
    func open(uid: String) throws -> AskAction? {
        try database.queue.write { db in
            guard let current = try AskAction.fetchOne(db, sql: "SELECT * FROM ask_action WHERE uid=? AND state='proposed'", arguments: [uid]), let route = AskScreenRoute.resolve(current) else { return nil }
            if AskScreenRoute(rawValue: current.kind) != nil {
                do {
                    guard try snapshot(db, route: route, target: current.target) == current.end else { throw AskStore.StoreError.notFound }
                } catch {
                    try db.execute(sql: "UPDATE ask_action SET state='failed',detail=? WHERE uid=?", arguments: ["The target changed or is no longer available. Ask again to open it.", uid])
                    return nil
                }
            }
            try db.execute(sql: "UPDATE ask_action SET state='opened' WHERE uid=? AND state='proposed'", arguments: [uid])
            return current
        }
    }
}
