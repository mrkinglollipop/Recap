import Foundation
import GRDB

struct SnapshotCopy { let sequence: Int64; let size: Int64; let source: URL }
struct SnapshotRetentionEntry {
    let key: String; let size: Int64; let upper: Int64?; let lower: Int64?; let interim: Bool
}

/// Builds through A4 and uses the unchanged objects API. Lock evidence uses server HTTP Date,
/// never a filename or the phone clock. An unknown object is conservatively treated as an anchor.
@MainActor final class SnapshotBackup {
    nonisolated static let day: Int64 = 86_400_000
    nonisolated static let interimLimit: Int64 = 250 * 1024 * 1024
    static let budget: Int64 = 20 * 1024 * 1024 * 1024
    let database: RecapDatabase
    private let now: () -> Int64
    var needsPrune = true
    private var pruneAfter: Int64 = 0
    private(set) var usage: Int64 = 0
    var beforeRecordCopy: (@MainActor () async -> Void)?
    var onRecordCopyQueued: (@MainActor () -> Void)?
    var beforeWillSend: (@MainActor () async -> Void)?
    var onWillSendQueued: (@MainActor () -> Void)?
    init(database: RecapDatabase, now: @escaping () -> Int64) { self.database = database; self.now = now }
    func read<T>(_ body: (Database) throws -> T) throws -> T { try database.queue.read(body) }
    /// Snapshot writes wait for the writer lock off the main thread, as `schedule` does (DB-3): a long write
    /// elsewhere (voice learning, the conversation drain) can hold it for seconds.
    private func writeOffMain<T: Sendable>(
        onEnqueued: (@MainActor () -> Void)? = nil,
        _ body: @escaping @Sendable (Database) throws -> T
    ) async throws -> T {
        let writer = database.queue
        return try await withCheckedThrowingContinuation { continuation in
            writer.asyncWrite(body) { _, result in
                continuation.resume(with: result)
            }
            onEnqueued?()
        }
    }
    nonisolated static func interval(size: Int64) -> Int64 { size > interimLimit ? day : day / 4 }
    static func charged(_ size: Int64) -> Int64 { ((max(size, 1) + 4095) / 4096) * 4096 + 1024 }
    var lastSize: Int64 { (try? read { try Int64.fetchOne($0, sql: "SELECT s.compressed_size FROM snapshot_a7 s JOIN archive_object a USING(object_key) WHERE a.state='verified' ORDER BY a.verified_at DESC,a.id DESC LIMIT 1") }) ?? 0 }
    var lastVerified: Int64? { try? read { try Int64.fetchOne($0, sql: "SELECT MAX(verified_at) FROM archive_object WHERE kind='db' AND state='verified'") } }
    /// Runs on every archive tick, so it waits for the writer lock off the main thread (DB-3).
    func schedule(ordinal: UInt8, force: Bool, epoch: String) async throws {
        let current = now()
        try await database.queue.write { db -> Void in
            guard try !Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM archive_object WHERE kind='db' AND state NOT IN ('verified','failed'))")! else { return }
            guard let profile = try Row.fetchOne(db, sql: "SELECT snapshot_seq,snapshot_due_at FROM profile WHERE id=1") else { return }
            let sequence = try Int64.fetchOne(db, sql: "SELECT value FROM change_seq WHERE id=1")!
            let copied: Int64 = profile["snapshot_seq"]
            let last = try Int64.fetchOne(db, sql: "SELECT MAX(verified_at) FROM archive_object WHERE kind='db' AND state='verified'")
            let size = try Int64.fetchOne(db, sql: "SELECT s.compressed_size FROM snapshot_a7 s JOIN archive_object a USING(object_key) WHERE a.state='verified' ORDER BY a.verified_at DESC,a.id DESC LIMIT 1") ?? 0
            let due = last.map { $0 + Self.interval(size: size) } ?? current
            try db.execute(sql: "UPDATE profile SET snapshot_due_at=? WHERE id=1", arguments: [due])
            guard force || (sequence > copied && current >= due) else { return }
            let migration = try String.fetchOne(db, sql: "SELECT identifier FROM grdb_migrations ORDER BY rowid DESC LIMIT 1") ?? "snapshot"
            // Add a nonce for repeated manual backups within one second; allowed by the server's suffix shape.
            let key = ArchiveFiles.prefix("db", current) + ArchiveFiles.stamp(current) + "-" + migration + "-" + UUID().uuidString.lowercased() + ".rcdb"
            try db.execute(sql: "INSERT INTO archive_object(kind,object_key,key_id,created_at,store) VALUES('db',?,?,?,'linode')", arguments: [key, ordinal, current])
            try db.execute(sql: "INSERT INTO snapshot_a7(object_key,epoch) VALUES(?,?)", arguments: [key, epoch])
        }
    }
    func recordCopy(
        rowID: Int64,
        key: String,
        copy: SnapshotCopy,
        accountID: String,
        epoch: String,
        reseedEpoch: String?
    ) async throws -> Bool {
        await beforeRecordCopy?()
        try Task.checkCancellation()
        let sequence = copy.sequence, size = copy.size
        let onQueued = onRecordCopyQueued
        let recorded: Bool = try await writeOffMain(onEnqueued: onQueued) { db -> Bool in
            let profile = try Row.fetchOne(db, sql: "SELECT account_id,server_epoch FROM profile WHERE id=1")
            guard (profile?["account_id"] as String?) == accountID,
                  (reseedEpoch ?? (profile?["server_epoch"] as String?)) == epoch else {
                return false
            }
            let live = try Bool.fetchOne(
                db,
                sql: "SELECT EXISTS(SELECT 1 FROM archive_object WHERE id=? AND kind='db' AND object_key=? AND state IN ('pending','staged'))",
                arguments: [rowID, key]
            )
            guard live == true else { return false }
            try db.execute(
                sql: "INSERT INTO snapshot_a7(object_key,copied_seq,compressed_size,epoch) VALUES(?,?,?,?) "
                    + "ON CONFLICT(object_key) DO UPDATE SET copied_seq=excluded.copied_seq,"
                    + "compressed_size=excluded.compressed_size,"
                    + "put_lower=CASE WHEN epoch!=excluded.epoch THEN NULL ELSE put_lower END,"
                    + "seen_upper=CASE WHEN epoch!=excluded.epoch THEN NULL ELSE seen_upper END,"
                    + "interim=CASE WHEN epoch!=excluded.epoch THEN 0 ELSE interim END,epoch=excluded.epoch",
                arguments: [key, sequence, size, epoch]
            )
            return true
        }
        try Task.checkCancellation()
        return recorded
    }
    func willSend(
        rowID: Int64,
        key: String,
        serverTime: Int64?,
        accountID: String,
        epoch: String,
        reseedEpoch: String?
    ) async throws -> Bool {
        await beforeWillSend?()
        try Task.checkCancellation()
        let onQueued = onWillSendQueued
        let recorded: Bool = try await writeOffMain(onEnqueued: onQueued) { db -> Bool in
            let profile = try Row.fetchOne(db, sql: "SELECT account_id,server_epoch FROM profile WHERE id=1")
            guard (profile?["account_id"] as String?) == accountID,
                  (reseedEpoch ?? (profile?["server_epoch"] as String?)) == epoch else {
                return false
            }
            let liveRow = try Bool.fetchOne(
                db,
                sql: "SELECT EXISTS(SELECT 1 FROM archive_object WHERE id=? AND kind='db' AND object_key=? AND state='staged')",
                arguments: [rowID, key]
            )
            let liveMeta = try Bool.fetchOne(
                db,
                sql: "SELECT EXISTS(SELECT 1 FROM snapshot_a7 WHERE object_key=? AND epoch=?)",
                arguments: [key, epoch]
            )
            guard liveRow == true, liveMeta == true else { return false }
            // A previous PUT-to-HEAD interval wholly inside today proves an object
            // was stored today. Observing an old object today proves no such thing.
            // A cross-midnight transfer, lost completion or absent Date remains an anchor.
            let sameDay = serverTime.map { time in
                (try? Int.fetchOne(
                    db,
                    sql: "SELECT count(*) FROM snapshot_a7 WHERE epoch=? AND object_key!=? "
                        + "AND seen_upper<? AND seen_upper/?=? AND put_lower/?=?",
                    arguments: [epoch, key, time, Self.day, time / Self.day, Self.day, time / Self.day]
                )) ?? 0
            } ?? 0
            try db.execute(
                sql: "UPDATE snapshot_a7 SET put_lower=?,interim=? WHERE object_key=? AND epoch=? AND put_lower IS NULL",
                arguments: [serverTime, sameDay > 0, key, epoch]
            )
            return true
        }
        try Task.checkCancellation()
        return recorded
    }
    func verified(_ key: String, serverTime: Int64?, db: Database) throws {
        guard let row = try Row.fetchOne(db, sql: "SELECT * FROM snapshot_a7 WHERE object_key=?", arguments: [key]), let seq: Int64 = row["copied_seq"] else { return }
        let lower: Int64? = row["put_lower"]
        let upper = serverTime.map { $0 + 999 }
        let sameDay = lower != nil && upper != nil && lower! / Self.day == upper! / Self.day
        try db.execute(sql: "UPDATE snapshot_a7 SET seen_upper=COALESCE(seen_upper,?),interim=CASE WHEN ? THEN interim ELSE 0 END WHERE object_key=?", arguments: [upper, sameDay, key])
        let size: Int64 = row["compressed_size"] ?? 0
        // A later content write stays dirty: use the sequence in the COPY, never the live value.
        try db.execute(sql: "UPDATE profile SET snapshot_seq=MAX(snapshot_seq,?),snapshot_due_at=? WHERE id=1", arguments: [seq, now() + Self.interval(size: size)])
        needsPrune = true
    }
    /// The newest snapshot always survives. Monthly candidates are thinned oldest first.
    static func deletions(_ entries: [SnapshotRetentionEntry], serverTime: Int64, otherUsage: Int64 = 0, reserve: Int64 = 0) -> Set<String> {
        let sorted = entries.sorted { ($0.upper ?? Int64.max, $0.key) > ($1.upper ?? Int64.max, $1.key) }
        // Match restore's descending LIST order for real snapshot keys. The observation
        // clock is only lock evidence: discovering a 2025 copy today doesn't make it new.
        let named = sorted.filter { $0.key.hasPrefix("db/") }.sorted { $0.key > $1.key }
        guard let newest = named.first ?? sorted.first else { return [] }
        var locked = Set<String>()
        for entry in sorted {
            guard let upper = entry.upper else { locked.insert(entry.key); continue }
            let newer = sorted.contains { ($0.lower ?? Int64.min) > upper }
            if serverTime < upper + (entry.interim ? 2 * day : 35 * day) || (entry.interim && !newer) { locked.insert(entry.key) }
        }
        var keep = locked; keep.insert(newest.key)
        let calendar = Calendar(identifier: .gregorian)
        var utc = calendar; utc.timeZone = TimeZone(secondsFromGMT: 0)!
        let current = utc.dateComponents([.year, .month], from: Date(timeIntervalSince1970: Double(serverTime) / 1000))
        let currentMonth = current.year! * 12 + current.month!
        var months = Set<Int>(), monthly: [SnapshotRetentionEntry] = []
        for entry in named + sorted.filter({ !$0.key.hasPrefix("db/") }) {
            guard let upper = entry.upper else { continue }
            // Names select monthly recovery points, never lock expiry. This preserves the
            // previous year's monthly copies when a new phone first discovers them today.
            let path = entry.key.split(separator: "/")
            let namedMonth = path.count == 4 && path[0] == "db" ? Int(path[1]).flatMap { year in
                Int(path[2]).flatMap { month in (1...12).contains(month) ? year * 12 + month : nil }
            } : nil
            let parts = utc.dateComponents([.year, .month], from: Date(timeIntervalSince1970: Double(upper) / 1000))
            let month = namedMonth ?? (parts.year! * 12 + parts.month!)
            if (0..<12).contains(currentMonth - month), months.insert(month).inserted { keep.insert(entry.key); monthly.append(entry) }
        }
        var used = otherUsage + reserve + sorted.filter { keep.contains($0.key) }.reduce(0) { $0 + charged($1.size) }
        for entry in monthly.reversed() where used > budget && !locked.contains(entry.key) && entry.key != newest.key {
            keep.remove(entry.key); used -= charged(entry.size)
        }
        // The newer-object witness must survive this very pruning pass. A newly
        // discovered old anchor may sort newest by observation time without being
        // newer on the server, so observation order alone is insufficient.
        for entry in sorted where entry.interim && !keep.contains(entry.key) {
            guard let upper = entry.upper else { keep.insert(entry.key); continue }
            if !sorted.contains(where: { keep.contains($0.key) && ($0.lower ?? Int64.min) > upper }) { keep.insert(entry.key) }
        }
        return Set(sorted.map(\.key)).subtracting(keep)
    }
    func prune(backend: LinodeArchiveBackend, epoch: String, reserve: Int64 = 0, force: Bool = false,
               requireCurrent: () throws -> Void) async throws {
        guard force || needsPrune || now() >= pruneAfter else { return }
        var items: [(key: String, size: Int64)] = [], after: String?
        repeat {
            let page = try await backend.list(prefix: "", after: after, order: .descending); try requireCurrent()
            items += page.items; after = page.next
        } while after != nil
        usage = items.reduce(0) { $0 + Self.charged($1.size) }
        // No Date means there is no evidence of lock expiry. Retry later without issuing DELETE.
        guard let serverTime = backend.serverTime else { return }
        let snapshots = items.filter { $0.key.hasPrefix("db/") }
        try await writeOffMain { db in
            for item in snapshots {
                try db.execute(sql: "INSERT INTO snapshot_a7(object_key,seen_upper,epoch) VALUES(?,?,?) ON CONFLICT(object_key) DO UPDATE SET seen_upper=CASE WHEN epoch!=excluded.epoch THEN excluded.seen_upper ELSE COALESCE(seen_upper,excluded.seen_upper) END,put_lower=CASE WHEN epoch!=excluded.epoch THEN NULL ELSE put_lower END,interim=CASE WHEN epoch!=excluded.epoch THEN 0 ELSE interim END,epoch=excluded.epoch", arguments: [item.key, serverTime + 999, epoch])
            }
        }
        try requireCurrent()
        let entries = try snapshots.map { item -> SnapshotRetentionEntry in
            let row = try read { try Row.fetchOne($0, sql: "SELECT * FROM snapshot_a7 WHERE object_key=?", arguments: [item.key])! }
            return .init(key: item.key, size: item.size, upper: row["seen_upper"], lower: row["put_lower"], interim: row["interim"])
        }
        let other = items.filter { !$0.key.hasPrefix("db/") }.reduce(0) { $0 + Self.charged($1.size) }
        let deletions = Self.deletions(entries, serverTime: serverTime, otherUsage: other, reserve: reserve)
        // Recompute queued work against today's full listing; a monthly choice may have changed.
        let requested = now()
        try await writeOffMain { db in
            try db.execute(sql: "DELETE FROM archive_delete WHERE store='linode'")
            for key in deletions { try db.execute(sql: "INSERT INTO archive_delete(object_key,requested_at,store) VALUES(?,?,'linode')", arguments: [key, requested]) }
        }
        try requireCurrent()
        for key in deletions.sorted() {
            try Task.checkCancellation(); try requireCurrent()
            if try await backend.delete(objectKey: key) {
                try requireCurrent()
                try await writeOffMain { db in
                    try db.execute(sql: "DELETE FROM archive_delete WHERE object_key=?", arguments: [key])
                    try db.execute(sql: "DELETE FROM snapshot_a7 WHERE object_key=?", arguments: [key])
                    try db.execute(sql: "DELETE FROM archive_object WHERE kind='db' AND state='verified' AND object_key=?", arguments: [key])
                }
                try requireCurrent()
                usage -= Self.charged(snapshots.first { $0.key == key }!.size)
            } else {
                try requireCurrent()
                try await writeOffMain { try $0.execute(sql: "UPDATE archive_delete SET attempts=attempts+1,last_error='locked' WHERE object_key=?", arguments: [key]) }
                try requireCurrent()
            }
        }
        needsPrune = false; pruneAfter = now() + Self.day
    }
}
