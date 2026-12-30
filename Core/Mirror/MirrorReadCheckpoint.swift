import Foundation
import CryptoKit
import GRDB

/// BAT4: the mirror's last applied read (`MirrorDocument.Cache`), kept on disk so a relaunch need not rebuild
/// every recap. A whole-library rebuild can take seconds of CPU in a large library.
///
/// A relaunch reuses the saved read only when all of these hold; otherwise it reads the whole library:
/// - the change journal (`MirrorChangeTables`) follows this very read, so every commit since it began is known;
/// - same account, same database file (a restore or an erase makes a new one), same migrations applied;
/// - same document format (`format`): bump it whenever a recap's mirror document changes for existing data, so the
///   change reaches every recap with one whole-library read after the update.
///
/// Its own SQLite file sits beside the database, protected like it (it holds the documents the mirror sends) and
/// kept out of device backup. Only entries that changed since the last save are written.
final class MirrorReadCheckpoint: @unchecked Sendable {
    /// Bump when `MirrorDocument.build` sends different bytes for unchanged data (a new field, a new rule), or when
    /// an earlier build could persist an unsafe checkpoint/journal pair, so the next launch rebuilds every recap once.
    /// Format 4 recomputes audio fingerprints scoped to each conversation.
    static let format = 4
    static let suffix = "-mirror-read.sqlite"

    struct Identity: Equatable {
        var account: String
        /// Applied migrations, hashed.
        var migrations: String
        /// The database file's inode and creation time: a restored or recreated database is a different file.
        var databaseFile: String
    }
    struct Loaded {
        var checkpoint: String
        var cache: MirrorDocument.Cache
        var wholeLibraryRead: Date?
        /// A change that named no recap was still waiting for a whole-library read (`MirrorDirty.full`).
        var leftoverFull: Bool
    }

    private let url: URL
    /// Saves run in order, off the main actor.
    private let queue = DispatchQueue(label: "recap.mirror-checkpoint", qos: .utility)
    private var database: DatabaseQueue?
    /// What is on disk now, to write only what changed; only touched on `queue`.
    private var saved: (identity: Identity, cache: MirrorDocument.Cache)?

    init(url: URL) { self.url = url }
    convenience init?(database: RecapDatabase) {
        guard let path = database.filePath else { return nil }
        self.init(url: URL(fileURLWithPath: path + Self.suffix))
    }

    static func identity(_ database: RecapDatabase, account: String) throws -> Identity? {
        guard let path = database.filePath else { return nil }
        let migrations = try database.queue.read { db in
            try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations ORDER BY identifier")
        }
        let digest = SHA256.hash(data: Data(migrations.joined(separator: "\n").utf8)).map { String(format: "%02x", $0) }.joined()
        let attributes = try FileManager.default.attributesOfItem(atPath: path)
        let inode = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
        let created = (attributes[.creationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return Identity(account: account, migrations: digest, databaseFile: "\(inode)@\(created)")
    }

    /// The saved read, when it is `checkpoint` (the journal's base) and matches `identity`; nil otherwise.
    func load(checkpoint: String?, identity: Identity) async -> Loaded? {
        await withCheckedContinuation { continuation in
            queue.async { [self] in continuation.resume(returning: loadOnQueue(checkpoint: checkpoint, identity: identity)) }
        }
    }
    private func loadOnQueue(checkpoint: String?, identity: Identity) -> Loaded? {
        guard let checkpoint, let db = try? open() else { return nil }
        do {
            let loaded = try db.read { db -> Loaded? in
                guard let meta = try Row.fetchOne(db, sql: "SELECT * FROM meta WHERE id=1"),
                      (meta["checkpoint"] as String) == checkpoint, (meta["format"] as Int) == Self.format,
                      Identity(account: meta["account"], migrations: meta["migrations"], databaseFile: meta["database_file"]) == identity
                else { return nil }
                var cache = MirrorDocument.Cache()
                cache.accountProjection = meta["account_projection"]
                let decoder = PropertyListDecoder()
                for row in try Row.fetchAll(db, sql: "SELECT id,body FROM entry") {
                    let id: Int64 = row["id"], body: Data = row["body"]
                    cache.entries[id] = try decoder.decode(StoredEntry.self, from: body).entry
                }
                let wholeRead: Double? = meta["whole_read"]
                return Loaded(checkpoint: checkpoint, cache: cache, wholeLibraryRead: wholeRead.map(Date.init(timeIntervalSince1970:)),
                              leftoverFull: meta["leftover_full"])
            }
            if let loaded { saved = (identity, loaded.cache) }
            return loaded
        } catch {
            // Unreadable: drop it; the next save writes a fresh one.
            BackgroundRetryDiagnostics.record("mirror_checkpoint_load", error, dataErrorsOnly: false)
            discardOnQueue()
            return nil
        }
    }

    /// Saves `cache` (an applied read) in the background, then calls `done` with the new checkpoint id. Nothing is
    /// called when saving fails: the journal then keeps following the earlier checkpoint.
    func save(_ cache: MirrorDocument.Cache, identity: Identity, wholeLibraryRead: Date?, leftoverFull: Bool,
              done: @escaping @Sendable (String) -> Void) {
        queue.async { [self] in
            let cost = HeatActivity.begin(); defer { HeatActivity.end("mirror_checkpoint", cost, scheduleFlush: false) }
            let checkpoint = UUID().uuidString.lowercased()
            do {
                let db = try open()
                let previous = saved?.identity == identity ? saved?.cache : nil
                let encoder = PropertyListEncoder()
                encoder.outputFormat = .binary
                try db.write { db in
                    if previous == nil { try db.execute(sql: "DELETE FROM entry") }
                    for (id, entry) in cache.entries where previous?.entries[id] != entry {
                        let body = try encoder.encode(StoredEntry(entry))
                        try db.execute(sql: "INSERT OR REPLACE INTO entry(id,body) VALUES(?,?)", arguments: [id, body])
                    }
                    if let previous {
                        for id in previous.entries.keys where cache.entries[id] == nil {
                            try db.execute(sql: "DELETE FROM entry WHERE id=?", arguments: [id])
                        }
                    }
                    try db.execute(sql: """
                        INSERT OR REPLACE INTO meta(id,checkpoint,format,account,migrations,database_file,whole_read,leftover_full,account_projection)
                        VALUES(1,?,?,?,?,?,?,?,?)
                        """, arguments: [checkpoint, Self.format, identity.account, identity.migrations, identity.databaseFile,
                                         wholeLibraryRead?.timeIntervalSince1970, leftoverFull, cache.accountProjection])
                }
                saved = (identity, cache)
            } catch {
                BackgroundRetryDiagnostics.record("mirror_checkpoint_save", error, dataErrorsOnly: false)
                saved = nil
                return
            }
            done(checkpoint)
        }
    }

    /// The mirror is off or signed out: no copy of its documents stays behind.
    func discard() { queue.async { [self] in discardOnQueue() } }
    /// Waits for saves queued so far (tests).
    func drain() { queue.sync { } }

    private func discardOnQueue() {
        try? database?.close()
        database = nil; saved = nil
        for tail in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + tail) }
    }
    private func open() throws -> DatabaseQueue {
        if let database { return database }
        var configuration = Configuration()
        configuration.prepareDatabase { try $0.execute(sql: "PRAGMA secure_delete = ON") }
        let db = try DatabaseQueue(path: url.path, configuration: configuration)
        try db.write { db in
            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS meta(id INTEGER PRIMARY KEY CHECK(id=1), checkpoint TEXT NOT NULL, format INTEGER NOT NULL,
                  account TEXT NOT NULL, migrations TEXT NOT NULL, database_file TEXT NOT NULL, whole_read REAL,
                  leftover_full INTEGER NOT NULL, account_projection BLOB);
                CREATE TABLE IF NOT EXISTS entry(id INTEGER PRIMARY KEY, body BLOB NOT NULL);
                """)
        }
        #if os(iOS)
        for tail in ["", "-wal", "-shm"] where FileManager.default.fileExists(atPath: url.path + tail) {
            try? FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                                                  ofItemAtPath: url.path + tail)
        }
        #endif
        // A copy of what the database holds: kept out of device backup (the database itself is backed up, and a restored
        // database is a new file, which this copy would not match anyway).
        var file = url, values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? file.setResourceValues(values)
        database = db
        return db
    }
}

/// One `MirrorDocument.Cache.Entry` on disk.
private struct StoredEntry: Codable {
    enum Value: Codable, Equatable {
        case null, int(Int64), double(Double), text(String), blob(Data)
        init(_ value: DatabaseValue) {
            switch value.storage {
            case .null: self = .null
            case .int64(let int): self = .int(int)
            case .double(let double): self = .double(double)
            case .string(let text): self = .text(text)
            case .blob(let data): self = .blob(data)
            }
        }
        var databaseValue: DatabaseValue {
            switch self {
            case .null: return .null
            case .int(let int): return int.databaseValue
            case .double(let double): return double.databaseValue
            case .text(let text): return text.databaseValue
            case .blob(let data): return data.databaseValue
            }
        }
    }
    struct Built: Codable {
        var document: Data
        var audio: MirrorAudio.Recording?
        var audioFingerprint: String?
        var serverAudio: Bool
        var rangeLower: Int64?
        var rangeUpper: Int64?
        var mirroredStart: Int64
        var mirroredLines: [String: Int]
        var named: [Int64]
        var carriesAccountSets: Bool
    }
    var row: [Value]
    var processed: Bool
    var built: Built?

    init(_ entry: MirrorDocument.Cache.Entry) {
        row = entry.row.map(Value.init)
        processed = entry.processed
        built = entry.built.map {
            Built(document: $0.document, audio: $0.audio, audioFingerprint: $0.audioFingerprint, serverAudio: $0.serverAudio,
                  rangeLower: $0.extendedSemanticRange?.lowerBound, rangeUpper: $0.extendedSemanticRange?.upperBound,
                  mirroredStart: $0.mirrored.start, mirroredLines: $0.mirrored.lines, named: $0.named.sorted(),
                  carriesAccountSets: $0.carriesAccountSets)
        }
    }
    var entry: MirrorDocument.Cache.Entry {
        MirrorDocument.Cache.Entry(row: row.map(\.databaseValue), processed: processed, built: built.map {
            var range: ClosedRange<Int64>?
            if let lower = $0.rangeLower, let upper = $0.rangeUpper { range = lower...upper }
            return MirrorDocument.Cache.Built(
                document: $0.document, audio: $0.audio, audioFingerprint: $0.audioFingerprint, serverAudio: $0.serverAudio,
                extendedSemanticRange: range, mirrored: MirrorProfiles.Conversation(start: $0.mirroredStart, lines: $0.mirroredLines),
                named: Set($0.named), carriesAccountSets: $0.carriesAccountSets)
        })
    }
}
