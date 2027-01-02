import Foundation
import GRDB
import SQLite3

/// Audit 2 #19: what Ask's `sql` tool may read, enforced by SQLite rather than by the prompt.
///
/// The model's query runs on its own read-only connection. Each table Ask may read is a temporary
/// view with the table's own name that leaves out coordinates (R36). Those views read the database
/// through inner views with a random name, and an authorizer refuses every other read of the database,
/// so neither `main.<table>` nor a CTE named like a table can reach what the views leave out. Every
/// other table is unavailable. TRV1: hidden ("Not a conversation") recordings are readable; their
/// `conversation.ambient` and `hidden_reason` say they are hidden. ASK-6: kept-private material is not.
enum AskSQLSandbox {
    /// Location columns. A place keeps its name; where it is stays on the iPhone.
    static let coordinateColumns: Set<String> = ["lat", "lon", "accuracy"]
    /// The tables Ask's SQL can read. TRV1: hidden recordings are readable; kept-private material is not.
    static let tables: [String] = [
        "conversation", "transcript_chunk", "segment", "summary", "item", "item_source", "person", "thread",
        "conversation_person", "conversation_thread", "collection", "collection_item", "conversation_color",
        "collection_color", "color_tag_name", "place", "place_visit", "outside_import", "made_item", "calendar_event"
    ]
    /// ASK-6: the rows of `table` (aliased `t`) the sandbox keeps. What a Keep Private routine covers is left out
    /// (`AskKeptPrivate`): its conversations, their lines, items and quotes, recaps, links and colours, topics
    /// linked to them, the day and week lines built from them, and files citing them. `kept` prefixes the temporary
    /// tables `install` fills: `_span` (lo, hi: inclusive milliseconds; every: 1 for a Keep Private stretch, which
    /// covers every lane, else 0 for a kept-private conversation's span, which covers lines of its own lane, import_id,
    /// NULL for the pendant's), `_conversation`, `_topic` (id) and `_rollup` (key).
    static func keep(_ table: String, kept: String) -> String {
        let conversations = "temp.\"\(kept)_conversation\"", spans = "temp.\"\(kept)_span\""
        // `segment`: the line's segment id, whose import is its lane.
        func span(_ start: String, _ end: String, segment: String) -> String {
            "EXISTS(SELECT 1 FROM \(spans) k WHERE k.lo<=\(end) AND k.hi>=\(start)"
                + " AND (k.every=1 OR k.import_id IS (SELECT g.import_id FROM main.segment g WHERE g.id=\(segment))))"
        }
        let linked = "NOT EXISTS(SELECT 1 FROM \(conversations) k WHERE k.id=t.conversation_id)"
        switch table {
        case "conversation": return "NOT EXISTS(SELECT 1 FROM \(conversations) k WHERE k.id=t.id)"
        case "transcript_chunk": return "NOT " + span("CAST(round(t.start_time*1000) AS INTEGER)", "CAST(round(t.end_time*1000) AS INTEGER)", segment: "t.segment_id")
        case "summary":
            return "NOT (t.scope='conversation' AND t.scope_key IN (SELECT CAST(id AS TEXT) FROM \(conversations)))"
                + " AND NOT (t.scope IN ('day','week') AND t.scope_key IN (SELECT key FROM temp.\"\(kept)_rollup\"))"
        case "item": return linked + " AND NOT EXISTS(SELECT 1 FROM main.item_source s WHERE s.item_id=t.id AND " + span("s.start_time", "s.end_time", segment: "s.segment_id") + ")"
        case "item_source":
            return "NOT " + span("t.start_time", "t.end_time", segment: "t.segment_id")
                + " AND NOT EXISTS(SELECT 1 FROM main.item i JOIN \(conversations) k ON k.id=i.conversation_id WHERE i.id=t.item_id)"
        case "thread": return "NOT EXISTS(SELECT 1 FROM temp.\"\(kept)_topic\" k WHERE k.id=t.id)"
        case "conversation_person", "conversation_thread", "collection_item", "conversation_color": return linked
        case "made_item":
            return "NOT EXISTS(SELECT 1 FROM main.made_item_source s WHERE s.made_item_id=t.id AND " + span("s.start_time", "s.end_time", segment: "s.segment_id") + ")"
                + " AND EXISTS(SELECT 1 FROM main.made_item m WHERE m.id=t.id AND \(AskStore.madeAvailableDuringForget))"
        default: return "1"
        }
    }
    /// Tables Ask reads as something other than their stored rows, by the same columns. `collection_item` is a folder's
    /// contents as the app shows them, hand-filed or tagged the folder's colour, so a folder query counts colour members
    /// the way `list` and the Files tab do (`CollectionsStore.membershipSQL`). The colour tables stay readable on their
    /// own for which is which.
    static let derived: [String: String] = ["collection_item": CollectionsStore.datedMembershipSQL(schema: "main.")]
    enum Failure: Error { case unavailable }
    /// ASK-7: the largest string or blob one value may grow to (`randomblob`, `zeroblob`, `printf`, `replace`,
    /// `group_concat`...), instead of SQLite's 1 GB. Stored text longer than this can't be read here either; a
    /// result is capped at 2 MB anyway.
    static let lengthLimit: Int32 = 4 * 1024 * 1024
    /// ASK-7: the longest SQL text the model's query may be.
    static let sqlLengthLimit: Int32 = 64 * 1024
    /// ASK-1: how long one `sql` call's statements may run before SQLite stops them.
    static let timeLimit: TimeInterval = 5

    /// ASK-1: Ask's Cancel. Swift task cancellation doesn't stop a running `sqlite3_step`, so `cancel()` (from any
    /// thread) sets a flag that the sandbox's progress handler checks every thousand SQLite instructions.
    final class Interrupt: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false
        func cancel() { lock.withLock { cancelled = true } }
        var isCancelled: Bool { lock.withLock { cancelled } }
    }

    /// The readable tables and their columns, for the prompt's schema.
    static func schema(_ db: Database) throws -> [String] {
        try tables.compactMap { table in
            guard try db.tableExists(table) else { return nil }
            return table + "(" + (try db.columns(in: table)).filter { !coordinateColumns.contains($0.name.lowercased()) }
                .map { $0.name + " " + $0.type }.joined(separator: ", ") + ")"
        }
    }

    /// Opens the sandbox on `path` (the app's database file) and runs `body` on it. `body`'s statements stop with
    /// `SQLITE_INTERRUPT` once `seconds` pass or `interrupt` is cancelled (ASK-1).
    static func read<T>(path: String, prepare: ((Database) throws -> Void)? = nil, seconds: TimeInterval = AskSQLSandbox.timeLimit,
                        interrupt: Interrupt? = nil, _ body: (Database) throws -> T) throws -> T {
        guard path != ":memory:", !path.isEmpty, FileManager.default.fileExists(atPath: path) else { throw Failure.unavailable }
        var configuration = Configuration()
        configuration.readonly = true
        let queue = try DatabaseQueue(path: path, configuration: configuration)
        defer { try? queue.close() }
        let secret = Secret()
        let stop = Stop(seconds: seconds, interrupt: interrupt)
        return try withExtendedLifetime((secret, stop)) {
            try queue.inDatabase { db in
                try prepare?(db)
                try install(db, secret: secret)
                defer { sqlite3_set_authorizer(db.sqliteConnection, nil, nil) }
                // ASK-7: limits for the model's own statements, on this connection only; the app's own connections
                // keep SQLite's defaults. Set after `install`, whose views are the sandbox's own SQL.
                sqlite3_limit(db.sqliteConnection, SQLITE_LIMIT_LENGTH, lengthLimit)
                sqlite3_limit(db.sqliteConnection, SQLITE_LIMIT_SQL_LENGTH, sqlLengthLimit)
                // ASK-1: a non-zero return makes SQLite stop the running statement with SQLITE_INTERRUPT.
                // `read` keeps `stop` alive for as long as the handler is installed.
                sqlite3_progress_handler(db.sqliteConnection, 1_000, { context in
                    guard let context else { return 1 }
                    return Unmanaged<Stop>.fromOpaque(context).takeUnretainedValue().shouldStop ? 1 : 0
                }, Unmanaged.passUnretained(stop).toOpaque())
                defer { sqlite3_progress_handler(db.sqliteConnection, 0, nil, nil) }
                return try body(db)
            }
        }
    }

    /// What the progress handler checks: the time budget and Ask's Cancel.
    private final class Stop {
        let deadline: Date
        let interrupt: Interrupt?
        init(seconds: TimeInterval, interrupt: Interrupt?) { deadline = Date().addingTimeInterval(seconds); self.interrupt = interrupt }
        var shouldStop: Bool { Date() >= deadline || interrupt?.isCancelled == true }
    }

    /// Creates the views, then the authorizer. Nothing after this can read the database directly.
    private static func install(_ db: Database, secret box: Secret) throws {
        let secret = box.value
        // ASK-6: what Keep Private covers, read before the authorizer is set and kept in temporary tables the views read.
        let kept = try AskKeptPrivate(db), keptPrefix = secret + "_kept"
        try db.execute(sql: """
            CREATE TEMP TABLE "\(keptPrefix)_span"(lo INTEGER NOT NULL, hi INTEGER NOT NULL, every INTEGER NOT NULL, import_id INTEGER);
            CREATE TEMP TABLE "\(keptPrefix)_conversation"(id INTEGER PRIMARY KEY);
            CREATE TEMP TABLE "\(keptPrefix)_topic"(id INTEGER PRIMARY KEY);
            CREATE TEMP TABLE "\(keptPrefix)_rollup"(key TEXT PRIMARY KEY);
            """)
        for interval in kept.intervals {
            // A stretch's end is exclusive; `hi` is inclusive.
            let hi: Int64 = interval.end.map { $0 - 1 } ?? Int64.max
            try db.execute(sql: "INSERT INTO temp.\"\(keptPrefix)_span\"(lo,hi,every) VALUES(?,?,1)", arguments: [interval.start, hi])
        }
        for conversation in kept.conversations {
            try db.execute(sql: "INSERT INTO temp.\"\(keptPrefix)_span\"(lo,hi,every,import_id) VALUES(?,?,0,?)", arguments: [conversation.start, conversation.end, conversation.importID])
        }
        for id in kept.conversationIDs { try db.execute(sql: "INSERT INTO temp.\"\(keptPrefix)_conversation\"(id) VALUES(?)", arguments: [id]) }
        for id in kept.topicIDs { try db.execute(sql: "INSERT INTO temp.\"\(keptPrefix)_topic\"(id) VALUES(?)", arguments: [id]) }
        for key in kept.rollupKeys { try db.execute(sql: "INSERT INTO temp.\"\(keptPrefix)_rollup\"(key) VALUES(?)", arguments: [key]) }
        for table in tables {
            guard try db.tableExists(table) else { continue }
            let columns = try db.columns(in: table).map(\.name).filter { !coordinateColumns.contains($0.lowercased()) }
            let list = columns.map { "t.\"\($0)\"" }.joined(separator: ",")
            let source = derived[table].map { "(\($0))" } ?? "main.\"\(table)\""
            try db.execute(sql: "CREATE TEMP VIEW \"\(secret)_\(table)\" AS SELECT \(list) FROM \(source) t WHERE \(keep(table, kept: keptPrefix))")
            try db.execute(sql: "CREATE TEMP VIEW \"\(table)\" AS SELECT * FROM temp.\"\(secret)_\(table)\"")
        }
        // `read` keeps `box` alive for as long as the authorizer is installed.
        sqlite3_set_authorizer(db.sqliteConnection, { context, action, tableName, columnName, databaseName, viewName in
            guard let context else { return SQLITE_DENY }
            let prefix = Unmanaged<Secret>.fromOpaque(context).takeUnretainedValue().value
            switch action {
            case SQLITE_READ:
                // An empty column is SQLite counting rows (count(*)): no row content is read. SQLite reports
                // these with no database name, for a CTE and a stored table alike, so this comes first.
                if let columnName, columnName.pointee == 0 { return SQLITE_OK }
                let database = databaseName.map { String(cString: $0) } ?? ""
                let table = tableName.map { String(cString: $0).lowercased() } ?? ""
                if database == "temp" { return ["sqlite_temp_master", "sqlite_temp_schema"].contains(table) ? SQLITE_DENY : SQLITE_OK }
                guard database == "main" else { return SQLITE_DENY }
                // Inside one of the sandbox's own views, which already left coordinates out.
                if let viewName, String(cString: viewName).hasPrefix(prefix) { return SQLITE_OK }
                return ["sqlite_master", "sqlite_schema"].contains(table) ? SQLITE_OK : SQLITE_DENY
            case SQLITE_SELECT, SQLITE_FUNCTION, SQLITE_RECURSIVE, SQLITE_TRANSACTION, SQLITE_SAVEPOINT:
                return SQLITE_OK
            default:
                return SQLITE_DENY
            }
        }, Unmanaged.passUnretained(box).toOpaque())
    }
    /// A random prefix per connection: the model can't name the inner views it never sees.
    private final class Secret {
        let value = "ask_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    }
}
