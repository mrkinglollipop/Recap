import CryptoKit
import Foundation
import GRDB

/// A ring file doubles as the durable receipt for its half-open range of sequences. Keep that
/// filename (and the firmware's overlap check) separate from the UUID used by processing.
struct CustodyRecordingIdentity {
    static let migration = "ring-custody-recording-uid"
    let uid: String
    let legacyUID: String
    let startMilliseconds: UInt64
    private let device: String
    private let ring: UInt64
    private let sequences: Range<UInt64>

    struct LegacyKey: Hashable {
        let uid: String
        let start: UInt64
    }
    var legacyKey: LegacyKey { LegacyKey(uid: legacyUID, start: startMilliseconds) }

    init?(path: String) {
        let prefix = "audio/ring/"
        guard path.hasPrefix(prefix), path.hasSuffix(".opuslog") else { return nil }
        let stem = path.dropFirst(prefix.count).dropLast(".opuslog".count)
        guard !stem.contains("/"), let separator = stem.range(of: "-custody-"),
              let start = UInt64(stem[..<separator.lowerBound]) else { return nil }
        let receipt = stem[separator.upperBound...]
        guard let device = UUID(uuidString: String(receipt.prefix(36))),
              receipt.dropFirst(36).first == "-" else { return nil }
        let fields = receipt.dropFirst(37).split(separator: "-", omittingEmptySubsequences: false)
        guard fields.count == 3, let ring = UInt64(fields[0]), let first = UInt64(fields[1]),
              let next = UInt64(fields[2]), first < next else { return nil }
        startMilliseconds = start
        legacyUID = String(stem.suffix(36)).lowercased()
        self.device = device.uuidString.lowercased()
        self.ring = ring
        sequences = first..<next
        // The timestamp and directory aren't part of the receipt's identity. RFC 9562 UUIDv8
        // leaves 122 bits for an app-defined name hash (the version and variant are set below).
        let name = "recap/ring-custody/v1/\(self.device)/\(ring)/\(first)/\(next)"
        var hash = Array(SHA256.hash(data: Data(name.utf8)).prefix(16))
        hash[6] = (hash[6] & 0x0f) | 0x80
        hash[8] = (hash[8] & 0x3f) | 0x80
        uid = UUID(uuid: (hash[0], hash[1], hash[2], hash[3], hash[4], hash[5], hash[6], hash[7],
                          hash[8], hash[9], hash[10], hash[11], hash[12], hash[13], hash[14], hash[15])).uuidString.lowercased()
    }

    static func migrate(_ db: Database) throws {
        try db.execute(sql: """
            ALTER TABLE segment ADD COLUMN custody_legacy_uid TEXT;
            CREATE INDEX segment_custody_legacy_uid ON segment(custody_legacy_uid)
              WHERE custody_legacy_uid IS NOT NULL;
            CREATE INDEX custody_pending_journal_forget ON owner_action(id)
              WHERE kind='forget' AND replayed_at IS NULL;
            CREATE INDEX server_forget_outbox_by_segment ON server_forget_outbox(segment_uid);
            CREATE INDEX hosted_audio_copy_by_segment ON hosted_audio_copy(segment_uid);
            CREATE INDEX hosted_audio_forget_by_segment ON hosted_audio_forget(segment_uid);
            """)
        let rows = try Row.fetchAll(db, sql: """
            SELECT s.id,CASE WHEN typeof(s.uid)='text' THEN s.uid END AS uid,COALESCE(s.audio_path,o.audio_path) AS receipt
            FROM segment s LEFT JOIN audio_offload o ON o.segment_id=s.id
            WHERE s.kind='audio' AND s.import_id IS NULL
              AND (s.audio_path GLOB 'audio/ring/*-custody-*.opuslog'
                   OR (s.audio_path IS NULL AND o.audio_path GLOB 'audio/ring/*-custody-*.opuslog'))
            """)
        let receipts = rows.compactMap { row -> (identity: Self, old: String?, id: Int64)? in
            guard let identity = Self(path: row["receipt"]) else { return nil }
            return (identity, row["uid"], row["id"])
        }
        let counts = Dictionary(grouping: receipts, by: { $0.identity.uid }).mapValues(\.count)
        // Compare case-insensitively without rescanning the whole segment table for each candidate.
        let occupied = Set(try String.fetchAll(db, sql: "SELECT lower(uid) FROM segment WHERE typeof(uid)='text' AND length(uid)=36"))
        for (identity, old, id) in receipts where counts[identity.uid] == 1 && !occupied.contains(identity.uid) {
            guard let old, old == identity.legacyUID, UUID(uuidString: old) == nil else { continue }
            do {
                try db.inSavepoint {
                    _ = try Self.repair(db, id: id, uid: identity.uid, legacyUID: old)
                    return .commit
                }
            } catch let error as DatabaseError where error.resultCode == .SQLITE_CONSTRAINT {
                // A bad legacy row or related ledger must not abort the upgrade or leave a partial repair.
                continue
            }
        }
    }

    /// Original snapshot rows with neither path cannot be repaired from their truncated UID alone.
    /// When their receipt is found, require the exact old suffix and the original capture start.
    func matchesLegacyRow(uid old: String, start: Double) -> Bool {
        old == legacyUID && UUID(uuidString: old) == nil &&
            (start * 1_000).rounded() == Double(startMilliseconds)
    }

    /// A missing receipt can come back with different batch boundaries or a different estimated
    /// time. The truncated UID is not proof of identity, but an overlapping range is reason
    /// enough to leave a possibly forgotten file out of playback, transcription and upload.
    func couldOverlapLegacy(_ old: String) -> Bool {
        if old == legacyUID { return true }
        guard old.utf8.count == 36, old.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) || $0 == 45 }),
              UUID(uuidString: old) == nil else { return false }
        let fields = old.split(separator: "-", omittingEmptySubsequences: false)
        guard fields.count >= 2, let end = UInt64(fields[fields.count - 1]),
              let first = UInt64(fields[fields.count - 2]), first < end,
              first < sequences.upperBound, end > sequences.lowerBound else { return false }
        // If the suffix cut into the first sequence, even the ring is unknown. Don't assume it
        // came from another ring. Otherwise the original range is fully present in the suffix.
        if fields.count == 2 { return true }
        return "\(device)-\(ring)-\(first)-\(end)".hasSuffix(old)
    }

    static func pathlessForgottenUIDs(_ db: Database) throws -> [String] {
        guard try db.tableExists("forgotten_range") else { return [] }
        let hasAlias = try db.columns(in: "segment").contains { $0.name == "custody_legacy_uid" }
        let uid = hasAlias ? "COALESCE(s.custody_legacy_uid,s.uid)" : "s.uid"
        return try String.fetchAll(db, sql: """
            SELECT DISTINCT \(uid) FROM forgotten_range f JOIN segment s ON s.id=f.segment_id
            WHERE s.kind='audio' AND s.import_id IS NULL AND s.audio_path IS NULL AND length(\(uid))=36
            """)
    }

    static func receipts(in directory: URL) throws -> [(name: String, identity: Self)] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: directory.path) else { return [] }
        let files = try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        return try files.compactMap { url in
            let name = url.lastPathComponent
            guard let identity = Self(path: "audio/ring/" + name) else { return nil }
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            return values.isRegularFile == true && values.isSymbolicLink != true ? (name, identity) : nil
        }
    }

    /// Updates no paths, archive keys, local Forget ranges or integer foreign keys. An old UID
    /// couldn't pass the upload or Forget endpoint, so no server recording/job had this UID.
    func repair(_ db: Database, id: Int64) throws -> Bool {
        try Self.repairIfUnoccupied(db, id: id, uid: uid, legacyUID: legacyUID)
    }

    private static func repairIfUnoccupied(_ db: Database, id: Int64, uid: String, legacyUID: String) throws -> Bool {
        guard try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM segment WHERE uid=? COLLATE NOCASE)",
                                arguments: [uid]) == false else { return false }
        return try repair(db, id: id, uid: uid, legacyUID: legacyUID)
    }

    private static func repair(_ db: Database, id: Int64, uid: String, legacyUID: String) throws -> Bool {
        try db.execute(sql: """
            UPDATE segment SET uid=?,custody_legacy_uid=? WHERE id=? AND uid=?
            """, arguments: [uid, legacyUID, id, legacyUID])
        guard db.changesCount == 1 else { return false }
        try db.execute(sql: """
            UPDATE server_processing SET state='waiting',upload_id=NULL,sha256=NULL,
                upload_failures=0,last_error=NULL,updated_at=0
              WHERE segment_id=? AND state='uploading' AND job_id IS NULL;
            UPDATE server_processing SET upload_id=NULL,sha256=NULL,upload_failures=0,last_error=NULL,updated_at=0
              WHERE segment_id=? AND state='keep_only' AND job_id IS NULL AND upload_failures>0;
            """, arguments: [id, id])
        try repairForgets(db, id: id, uid: uid, legacyUID: legacyUID)
        return true
    }

    private static func repairForgets(_ db: Database, id: Int64, uid: String, legacyUID: String) throws {
        // Old hulls and current ranges both matter: the former can outlive a row update,
        // and a current range can outlive a pruned (confirmed) outbox entry.
        try db.execute(sql: """
            INSERT OR IGNORE INTO server_forget_outbox(forget_id,segment_uid,start_ms,end_ms)
              SELECT 'fr-custody-'||?||'-'||start_ms||'-'||end_ms,?,start_ms,end_ms
              FROM server_forget_outbox WHERE segment_uid=?;
            INSERT OR IGNORE INTO server_forget_outbox(forget_id,segment_uid,start_ms,end_ms)
              SELECT 'fr-custody-'||?||'-'||start_time||'-'||end_time,?,start_time,end_time
              FROM forgotten_range WHERE segment_id=?;
            DELETE FROM server_forget_outbox WHERE segment_uid=?;
            """, arguments: [uid, uid, legacyUID, uid, uid, id, legacyUID])
        // Hosted receipts are saved before upload starts. Rebind those destinations so an
        // outstanding Forget (or the next one) fences the canonical UUID on the same account.
        try db.execute(sql: """
            INSERT OR IGNORE INTO hosted_audio_copy(origin,account,segment_uid)
              SELECT origin,account,? FROM hosted_audio_copy WHERE segment_uid=?;
            INSERT OR IGNORE INTO hosted_audio_forget(origin,account,forget_id,segment_uid,start_ms,end_ms)
              SELECT origin,account,'hosted-'||?||'-'||start_ms||'-'||end_ms,?,start_ms,end_ms
              FROM hosted_audio_forget WHERE segment_uid=?;
            INSERT OR IGNORE INTO hosted_audio_forget(origin,account,forget_id,segment_uid,start_ms,end_ms)
              SELECT h.origin,h.account,'hosted-'||?||'-'||f.start_time||'-'||f.end_time,?,f.start_time,f.end_time
              FROM hosted_audio_copy h CROSS JOIN forgotten_range f
              WHERE h.segment_uid=? AND f.segment_id=?;
            DELETE FROM hosted_audio_forget WHERE segment_uid=?;
            DELETE FROM hosted_audio_copy WHERE segment_uid=?;
            """, arguments: [uid, legacyUID, uid, uid, legacyUID, uid, uid, uid, id, legacyUID, legacyUID])
    }

    /// The old journal remains immutable on the archive. Resolve it locally, but never use a
    /// truncated suffix to choose between two different recordings that share that suffix.
    static func segmentID(_ db: Database, uid: String) throws -> Int64? {
        if let id = try Int64.fetchOne(db, sql: "SELECT id FROM segment WHERE uid=?", arguments: [uid]) { return id }
        guard UUID(uuidString: uid) == nil else { return nil }
        let matches = try Int64.fetchAll(db, sql: "SELECT id FROM segment WHERE custody_legacy_uid=? LIMIT 2", arguments: [uid])
        return matches.count == 1 ? matches.first : nil
    }

    static func repairPathless(_ db: Database, uid: String, legacyUID: String?, start: Int64?) throws -> Int64? {
        guard let legacyUID, legacyUID.utf8.count == 36, UUID(uuidString: legacyUID) == nil, let start,
              let uuid = UUID(uuidString: uid), uuid.uuid.6 >> 4 == 8, uuid.uuid.8 >> 6 == 2,
              uid == uuid.uuidString.lowercased(),
              let id = try Int64.fetchOne(db, sql: """
            SELECT id FROM segment WHERE uid=? AND CAST(round(start_time*1000) AS INTEGER)=?
              AND audio_path IS NULL AND import_id IS NULL AND kind='audio'
            """, arguments: [legacyUID, start]) else { return nil }
        // The newer authenticated backup journal carries both identities and the capture
        // start. Bind them before replay so its tombstone also goes to the server UUID.
        return try repairIfUnoccupied(db, id: id, uid: uid, legacyUID: legacyUID) ? id : nil
    }

    static func pendingForgets(_ db: Database, matching identity: Self? = nil) throws -> [String: [ForgottenRange]] {
        var sql = "SELECT payload FROM owner_action WHERE kind='forget' AND replayed_at IS NULL"
        var arguments = StatementArguments()
        if let identity {
            sql += " AND (instr(payload,?)>0 OR instr(payload,?)>0)"
            arguments = [identity.uid, identity.legacyUID]
        }
        let ranges = try String.fetchAll(db, sql: sql, arguments: arguments).flatMap(OwnerJournal.ranges)
        var grouped: [String: [ForgottenRange]] = [:]
        for range in ranges where range.end > range.start && range.chosenEnd > range.chosenStart {
            let forgotten = ForgottenRange(start: range.start, end: range.end,
                                           chosenStart: range.chosenStart, chosenEnd: range.chosenEnd)
            grouped[range.segmentUID, default: []].append(forgotten)
            if let legacy = range.custodyLegacyUID { grouped[legacy, default: []].append(forgotten) }
        }
        return grouped
    }

    /// For a legacy-only journal, require at least one actual frame in its chosen bounds;
    /// a different estimated timestamp after a resend cannot safely inherit that redaction.
    static func hasForgottenFrame(in url: URL, ranges: [ForgottenRange]) throws -> Bool {
        let reader = try CaptureFileReader(url: url, tolerateTruncatedFinalRecord: true)
        var clock = CaptureWallClock()
        while let frame = try reader.next() {
            let wall = clock.map(frame)
            if ranges.contains(where: { $0.selectsFrame(arrival: frame.arrivalUnixMilliseconds, wall: wall) }) { return true }
        }
        return false
    }

    func protectRegisteredSegment(_ db: Database, id: Int64, journal: [String: [ForgottenRange]]) throws -> Bool {
        var seen: [ForgottenRange] = []
        for range in (journal[uid] ?? []) + (journal[legacyUID] ?? []) where !seen.contains(range) {
            if try Bool.fetchOne(db, sql: """
                SELECT EXISTS(SELECT 1 FROM forgotten_range WHERE segment_id=? AND chosen_start=? AND chosen_end=?
                  AND start_time<=? AND end_time>=?)
                """, arguments: [id, range.chosenStart, range.chosenEnd, range.start, range.end]) == true { continue }
            try db.execute(sql: "DELETE FROM transcript_chunk WHERE segment_id=? AND start_time<? AND end_time>?",
                           arguments: [id, Double(range.end) / 1_000, Double(range.start) / 1_000])
            try db.execute(sql: """
                INSERT INTO forgotten_range(segment_id,start_time,end_time,chosen_start,chosen_end)
                VALUES(?,?,?,?,?)
                """, arguments: [id, range.start, range.end, range.chosenStart, range.chosenEnd])
            try TranscriptRepository.signalForget(in: db, segmentID: id, start: range.chosenStart, end: range.chosenEnd, insertedRange: true)
            seen.append(range)
        }
        return !seen.isEmpty
    }
}
