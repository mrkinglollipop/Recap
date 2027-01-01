import CryptoKit
import Foundation
import GRDB

/// AUDKEEP1: how long a recording's audio stays on this iPhone.
///
/// The rules, in one place:
/// - A recording stays on this iPhone for `profile.local_audio_days` (30) after it ends, and for as long as any
///   bookmarked conversation (pendant mark or the owner's bookmark) overlaps it.
/// - After that it leaves this iPhone only once the Recap server holds the identical file: asked at that moment, the
///   server has just read its copy back from the bucket and checked it (AUDKEEP2; a copy on the server's own disk
///   alone does not count), that copy has the same sha256 as the file here, no Forget of it is unfinished on either
///   side, and any audio backup of it is verified. Anything else (no server copy, an import, a recording from before
///   server processing) stays here.
/// - Tapping play on a recording that left this iPhone downloads it again (`restore`), and it then stays another 30 days.
///   A conversation bookmarked after its audio left gets it back at the next pass, a few recordings at a time, on Wi-Fi.
/// - Nothing is ever uploaded for this: the server already holds the file. Nothing is downloaded in bulk.
/// - Forget and delete are unchanged. A freed recording is forgotten on the server through the outbox as before; the
///   server refuses to hand back a recording while a Forget of it is unfinished, and a downloaded file has every
///   forgotten range of its recording silenced here again before it plays.
///
/// A freed recording keeps its segment row with `audio_path` NULL and `local_state` 'archived' (the state a Restore
/// leaves recordings in), and its former path in `audio_offload`, which `TranscriptRepository.register` and
/// `MirrorAudio.read` read: the first never mistakes a file put back there for a new recording, and the second keeps
/// describing the conversation's audio to the server, so Claude's copy is unchanged.
enum AudioKeeping {
    static let migration = "audkeep1-audio-offload"
    static let defaultDays = 30
    /// Server states in which it holds the complete file and is done with it (`MirrorAudio.serverHeld`, less the open ones).
    static let settledStates = "'applied','voices_waiting','kept'"
    /// Per pass: how many recordings are checked against the server, and how many bookmarked ones come back.
    static let freeLimit = 60
    static let bookmarkedLimit = 3
    /// At most one pass this often.
    static let passEvery: Int64 = 6 * 3_600_000
    static let lastPassKey = "audioKeeping.lastPass"

    static func migrate(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE audio_offload (
              segment_id INTEGER PRIMARY KEY REFERENCES segment(id) ON DELETE CASCADE,
              audio_path TEXT NOT NULL UNIQUE,
              sha256 TEXT NOT NULL,
              freed_at INTEGER NOT NULL,
              restored_at INTEGER)
            """)
    }

    /// Whether `segment` (a `segment` row alias) has audio to play: on this iPhone, or freed and on the server.
    static func playableSQL(_ segment: String) -> String {
        "((\(segment).audio_path IS NOT NULL AND \(segment).local_state='local') OR (\(segment).audio_path IS NULL AND EXISTS(SELECT 1 FROM audio_offload ao WHERE ao.segment_id=\(segment).id)))"
    }

    /// A conversation overlapping segment `s` is bookmarked.
    static let bookmarkedSQL = """
        EXISTS(SELECT 1 FROM conversation c WHERE c.state!='merged' AND c.import_id IS NULL
          AND c.start_time < COALESCE(s.end_time, s.start_time)*1000 AND c.end_time > s.start_time*1000
          AND \(ConversationBookmarks.effectiveSQL)=1)
        """

    static func keepDays(_ db: Database) throws -> Int {
        let days = try Int.fetchOne(db, sql: "SELECT local_audio_days FROM profile WHERE id=1")
        return max(1, days ?? defaultDays)
    }

    /// Recordings that may leave this iPhone now (the server is asked about each before it does).
    static func candidates(_ db: Database, now: Int64, limit: Int) throws -> [(id: Int64, uid: String, path: String)] {
        let cutoff = now - Int64(try keepDays(db)) * 86_400_000
        return try Row.fetchAll(db, sql: """
            SELECT s.id,s.uid,s.audio_path FROM segment s JOIN server_processing sp ON sp.segment_id=s.id
            WHERE \(eligibleSQL) AND s.end_time*1000 < ?
              AND NOT EXISTS(SELECT 1 FROM audio_offload o WHERE o.segment_id=s.id AND o.restored_at > ?)
            ORDER BY s.start_time,s.id LIMIT ?
            """, arguments: [cutoff, cutoff, limit]).map { ($0["id"], $0["uid"], $0["audio_path"]) }
    }
    /// Everything about the row itself that must hold when it is freed; checked again in the freeing transaction.
    /// A custody file is also the ring's durable sequence receipt, including during a retry in this process.
    static let eligibleSQL = """
        sp.hosted_origin IS NULL AND
        s.local_state='local' AND s.audio_path IS NOT NULL AND s.uid IS NOT NULL AND s.import_id IS NULL AND s.end_time IS NOT NULL
          AND s.audio_path NOT GLOB 'audio/ring/*-custody-*.opuslog'
          AND sp.state IN (\(settledStates)) AND sp.upload_id IS NOT NULL
          AND NOT EXISTS(SELECT 1 FROM transcription_progress p WHERE p.segment_id=s.id AND p.sealed=0)
          AND NOT EXISTS(SELECT 1 FROM forgotten_range f WHERE f.segment_id=s.id AND f.local_audio IN ('pending','swapping'))
          AND NOT EXISTS(SELECT 1 FROM server_forget_outbox x WHERE x.segment_uid=s.uid AND x.sent_state<>'done')
          AND NOT EXISTS(SELECT 1 FROM archive_object a WHERE a.segment_id=s.id AND a.state<>'verified')
          AND NOT \(bookmarkedSQL)
        """

    // MARK: Freeing

    struct PassResult: Equatable { var freed = 0; var kept = 0; var restored = 0 }

    /// One pass: frees what may leave and brings back what a bookmark now keeps. `force` skips the 6-hour spacing.
    @discardableResult
    static func pass(repository: TranscriptRepository, api: ServerProcessingAPI, defaults: UserDefaults, now: Int64,
                     force: Bool = false) async -> PassResult {
        var result = PassResult()
        if !force, let last = (defaults.object(forKey: lastPassKey) as? NSNumber)?.int64Value, now - last < passEvery { return result }
        defaults.set(NSNumber(value: now), forKey: lastPassKey)
        let database = repository.database
        guard let rows = try? await database.queue.read({ try candidates($0, now: now, limit: freeLimit) }) else { return result }
        for row in rows {
            if Task.isCancelled { return result }
            if (try? await free(row, repository: repository, api: api, now: now)) == true { result.freed += 1 } else { result.kept += 1 }
        }
        let wanted = (try? await database.queue.read { db in
            try Int64.fetchAll(db, sql: """
                SELECT s.id FROM segment s JOIN audio_offload o ON o.segment_id=s.id
                WHERE s.audio_path IS NULL AND \(bookmarkedSQL) ORDER BY s.start_time DESC LIMIT ?
                """, arguments: [bookmarkedLimit])
        }) ?? []
        for id in wanted {
            if Task.isCancelled { return result }
            if (try? await restore(segment: id, repository: repository, api: api, now: now, cellular: false)) == true { result.restored += 1 }
        }
        return result
    }

    /// Frees one recording when the server holds the same file. True when it left this iPhone.
    static func free(_ row: (id: Int64, uid: String, path: String), repository: TranscriptRepository,
                     api: ServerProcessingAPI, now: Int64) async throws -> Bool {
        let url = repository.audioURL(path: row.path)
        guard !CaptureStore.isOpen(url) else { return false }
        let local = try sha256(of: url)
        // AUDKEEP2 (issue #800): only the server's answer from just now counts, and only a copy it read back from the
        // bucket and checked. A copy on the server's own disk is not one: the nightly backup leaves processing audio
        // out, so after a restore its rows can say "present" with no file behind them.
        guard let held = try await api.segment(uid: row.uid), held.present == true, held.audioHeld == true,
              held.audio == "bucket", held.sha256 == local,
              (held.forgotten ?? []).allSatisfy({ $0.state == "done" }) else { return false }
        let freed = try await repository.database.queue.write { db -> Bool in
            // The same conditions again, under the writer: nothing changed the row since the check.
            guard try Bool.fetchOne(db, sql: """
                SELECT EXISTS(SELECT 1 FROM segment s JOIN server_processing sp ON sp.segment_id=s.id
                  WHERE s.id=? AND s.audio_path=? AND \(eligibleSQL))
                """, arguments: [row.id, row.path]) == true else { return false }
            try db.execute(sql: "INSERT OR REPLACE INTO audio_offload(segment_id,audio_path,sha256,freed_at,restored_at) VALUES(?,?,?,?,NULL)",
                           arguments: [row.id, row.path, local, now])
            try db.execute(sql: "UPDATE segment SET audio_path=NULL,local_state='archived' WHERE id=?", arguments: [row.id])
            return true
        }
        guard freed else { return false }
        // After the commit: the row no longer names the file, so nothing opens it from here on. A reader that already
        // holds it keeps its open handle until it closes.
        try? FileManager.default.removeItem(at: url)
        return true
    }

    static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256Stream()
        while let data = try handle.read(upToCount: 1 << 20), !data.isEmpty { hasher.update(data) }
        return hasher.hex()
    }

    // MARK: Bringing a recording back

    enum RestoreError: Error, Equatable { case notOnServer, forgetPending, unreachable }

    /// Downloads a freed (or restored-from-backup) recording back from the Recap server and puts it in place. True when
    /// the recording is on this iPhone afterwards. Throws when the server cannot give it now.
    @discardableResult
    static func restore(segment id: Int64, repository: TranscriptRepository, api: ServerProcessingAPI, now: Int64,
                        cellular: Bool = true) async throws -> Bool {
        let database = repository.database
        guard let row = try await database.queue.read({ db in
            try Row.fetchOne(db, sql: """
                SELECT s.uid,s.audio_path,s.start_time,o.audio_path AS freed_path FROM segment s
                LEFT JOIN audio_offload o ON o.segment_id=s.id WHERE s.id=? AND s.import_id IS NULL
                """, arguments: [id])
        }) else { return false }
        if (row["audio_path"] as String?) != nil { return true }
        guard let uid: String = row["uid"] else { throw RestoreError.notOnServer }
        // Where the file goes: its former place, else a new name under audio/restored/. The row naming it is written
        // first, so a file found there after a crash is never registered as a new recording.
        let start = Int64(((row["start_time"] as Double) * 1000).rounded())
        let path = (row["freed_path"] as String?) ?? "audio/restored/\(start)-\(uid.lowercased()).opuslog"
        if (row["freed_path"] as String?) == nil {
            try await database.queue.write { db in
                try db.execute(sql: "INSERT OR IGNORE INTO audio_offload(segment_id,audio_path,sha256,freed_at) VALUES(?,?,'',?)",
                               arguments: [id, path, now])
            }
        }
        let audio: ServerProcessingWire.SegmentAudio
        do { audio = try await api.segmentAudio(uid: uid, cellular: cellular) }
        catch ServerProcessingError.answer(let status, let code) {
            throw status == 409 && code == "forget-pending" ? RestoreError.forgetPending : RestoreError.notOnServer
        } catch is CancellationError { throw CancellationError() }
        catch { throw RestoreError.unreachable }
        let target = repository.audioURL(path: path)
        let part = target.appendingPathExtension("part")  // not `.opuslog`: registration never looks at it
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        try audio.data.write(to: part, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        defer { try? FileManager.default.removeItem(at: part) }
        let placed = try await database.queue.write { db -> Bool in
            guard try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM segment WHERE id=? AND audio_path IS NULL)", arguments: [id]) == true,
                  try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM segment WHERE audio_path=?)", arguments: [path]) == false else { return false }
            if FileManager.default.fileExists(atPath: target.path) { try FileManager.default.removeItem(at: target) }
            try FileManager.default.moveItem(at: part, to: target)
            try db.execute(sql: "UPDATE segment SET audio_path=?,local_state='local' WHERE id=?", arguments: [path, id])
            try db.execute(sql: "UPDATE audio_offload SET restored_at=?,sha256=? WHERE segment_id=?", arguments: [now, audio.sha256, id])
            // Every range forgotten on this iPhone is silenced in the downloaded file before anything reads it (the
            // server's copy may predate a Forget the server has not received yet). Silencing twice is harmless.
            try db.execute(sql: "UPDATE forgotten_range SET local_audio='pending' WHERE segment_id=? AND local_audio IN ('none','removed')", arguments: [id])
            return true
        }
        if placed { repository.rewriter.schedule(segmentID: id) }
        return try await database.queue.read { try String.fetchOne($0, sql: "SELECT audio_path FROM segment WHERE id=?", arguments: [id]) } != nil
    }
}

/// Incremental SHA-256 for a capture file read in pieces.
struct SHA256Stream {
    private var hasher = SHA256()
    mutating func update(_ data: Data) { hasher.update(data: data) }
    func hex() -> String { hasher.finalize().map { String(format: "%02x", $0) }.joined() }
}
