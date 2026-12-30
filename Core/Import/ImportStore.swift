import Foundation
import GRDB

/// Text has no filesystem placement: every row, including the journal and outbox, lands together.
final class ImportStore {
    let repository: TranscriptRepository
    private let now: () -> Date
    init(repository: TranscriptRepository, now: @escaping () -> Date = Date.init) {
        self.repository = repository; self.now = now
    }
    func displayName() throws -> String? {
        try repository.database.queue.read { try String.fetchOne($0, sql: "SELECT display_name FROM profile WHERE id=1") }
    }
    /// For estimated text, confirmedTime is the end, as required by ParsedTranscript.place(at:).
    @discardableResult
    func commitText(_ parsed: ParsedTranscript, ownerSpeaker: String? = nil, confirmedTime: Date, door: String, contentHash: String,
                    bytes: Int, timeSource: String = "owner", timeKnown: Bool = true,
                    allowDuplicate: Bool = false, control: ImportControl = ImportControl(), placementUID: String? = nil, localOnly: Bool = false) throws -> OutsideImport {
        let at = Int64((now().timeIntervalSince1970 * 1000).rounded())
        let confirmed = Int64((confirmedTime.timeIntervalSince1970 * 1000).rounded())
        guard confirmedTime >= ImportTimeEvidence.earliest,
              confirmed + (parsed.timing == .given ? parsed.spanMs : 0) <= at else { throw OutsideImportError.future }
        let placed = parsed.attributingOwner(ownerSpeaker).place(at: confirmed)
        let uid = placementUID ?? UUID().uuidString.lowercased(), segmentUID = UUID().uuidString.lowercased()
        return try repository.database.queue.write { db in
            var result: OutsideImport!
            // Stay cancellable while waiting for the writer; the atomic boundary begins inside it.
            try control.rename {
                // Read the owner's forgotten windows in the same transaction as placement. Untimed
                // text has no real positions for a time-range Forget to select.
                let chunks = try parsed.timing == .given ? Self.outsideForgottenTime(placed, in: db) : placed
                guard let first = chunks.map(\.startMs).min(), let end = chunks.map(\.endMs).max() else { throw ImportTextError.nothingToImport }
                if !allowDuplicate, try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM outside_import WHERE content_hash=? AND state IN ('converting','ready'))", arguments: [contentHash]) == true {
                    throw OutsideImportError.busy
                }
                try db.execute(sql: """
                    INSERT INTO outside_import(uid,kind,door,format,content_hash,bytes,recorded_at,time_source,time_known,timing,duration_ms,parser_version,state,created_at,local_only)
                    VALUES(?,'text',?,?,?,?,?,?,?,?,?,?,'ready',?,?)
                    """, arguments: [uid,door,parsed.format.rawValue,contentHash,bytes,confirmed,timeSource,timeKnown,parsed.timing.rawValue,parsed.durationMs,parsed.parserVersion,at,localOnly])
                let id = db.lastInsertedRowID
                try db.execute(sql: "INSERT INTO segment(start_time,end_time,uid,kind,import_id) VALUES(?,?,?,'text',?)", arguments: [Double(first)/1000,Double(end)/1000,segmentUID,id])
                let segment = db.lastInsertedRowID
                let engine = try Int64.fetchOne(db, sql: "SELECT id FROM stt_engine WHERE engine='text-import'")!
                try db.execute(sql: "INSERT INTO transcript_run(segment_id,engine_id,state,started_at,finished_at,pieces) VALUES(?,?,'current',?,?,?)", arguments: [segment,engine,at,at,chunks.count])
                let run = db.lastInsertedRowID
                for chunk in chunks {
                    try db.execute(sql: "INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine,run_id,engine_id,created_at) VALUES(?,?,?,?,'text-import',?,?,?)", arguments: [segment,Double(chunk.startMs)/1000,Double(chunk.endMs)/1000,chunk.storedText,run,engine,Double(at)/1000])
                }
                try db.execute(sql: "INSERT INTO transcription_progress(segment_id,sealed,consumed_through_ms) VALUES(?,1,?)", arguments: [segment,end])
                try db.execute(sql: "INSERT INTO transcript_change(segment_id,kind,start_time,end_time,created_at) VALUES(?,'added',?,?,?)", arguments: [segment,first,end,at])
                try OutsideAudioPlacement(repository: repository, now: now).journalImport(db, id: id)
                result = OutsideImport(id: id, uid: uid, start: confirmed, duration: parsed.durationMs ?? 0, timeKnown: timeKnown,
                                     state: "ready", createdAt: at, hasForgotten: false, kind: "text", timing: parsed.timing.rawValue)
            }
            return result!
        }
    }

    private static func outsideForgottenTime(_ chunks: [PlacedChunk], in db: Database) throws -> [PlacedChunk] {
        guard let start = chunks.map(\.startMs).min(), let end = chunks.map({ max($0.endMs, $0.startMs + 1) }).max() else { return [] }
        let windows = try Row.fetchAll(db, sql: "SELECT chosen_start,chosen_end FROM forgotten_range WHERE chosen_start<? AND chosen_end>?",
                                       arguments: [end, start]).map { (start: $0["chosen_start"] as Int64, end: $0["chosen_end"] as Int64) }
        return chunks.filter { chunk in
            let end = max(chunk.endMs, chunk.startMs + 1)
            return !windows.contains { $0.start < end && $0.end > chunk.startMs }
        }
    }
}
