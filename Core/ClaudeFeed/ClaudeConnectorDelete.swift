import Foundation
import GRDB

enum ClaudeConnectorDelete {
    typealias Prepare = (Database, Row) throws -> (Database) throws -> Void
    typealias Perform = (Int64, @escaping Prepare) async throws -> Void

    private struct Evidence: Equatable {
        let range: ForgetRange
        let segmentUID: String
        let audioPath: String?
        let fileSize: Int?
        let modified: Date?
        let sourceSHA256: String?
        let transcriptRevision: Int64
        let chunks: [Int64]
    }

    private struct AlreadyHandled: Error {}
    private static let ambiguous = ClaudeFeedRejection(reason: "This iPhone can’t verify which recording belongs to this conversation.")

    static func perform(id: Int64, repository: TranscriptRepository, engine: ProcessingForget, prepare: Prepare) async throws {
        do {
            var planned: Evidence?
            _ = try await engine.forget(ranges: {
                let evidence = try repository.database.queue.read { try plan($0, id: id, repository: repository).1 }
                planned = evidence
                return [evidence.range]
            }, transaction: {
                try repository.database.queue.write { db in
                    let (row, evidence) = try plan(db, id: id, repository: repository)
                    guard evidence == planned else { throw ambiguous }
                    let finish = try prepare(db, row)
                    let hulls = try engine.steps.step1(db, ranges: [evidence.range], sourceSHA256: evidence.sourceSHA256) { hull in
                        guard hull.start == hull.chosenStart, hull.end == hull.chosenEnd else { throw ambiguous }
                    }
                    let outcome = try engine.steps.apply(db, hulls: hulls, journal: true,
                                                         reversibleConnector: evidence.sourceSHA256 != nil)
                    // Keep the range-only server Forget here: Undo can restore the original local
                    // recording before the rewrite lands, and cannot withdraw a whole server purge.
                    try finish(db)
                    return outcome
                }
            })
        } catch is AlreadyHandled {
            return
        }
    }

    private static func plan(_ db: Database, id: Int64, repository: TranscriptRepository) throws -> (Row, Evidence) {
        guard let row = try Row.fetchOne(db, sql: "SELECT * FROM conversation WHERE id=? AND state='closed' AND import_id IS NULL",
                                         arguments: [id]) else { throw ambiguous }
        let start: Int64 = row["start_time"], end: Int64 = row["end_time"]
        let ranges = try ProcessingForget.ranges(db, start: start, end: end)
        // The card's current transcript is a time-based view. Refuse every
        // additional candidate, including those that have not been transcribed.
        guard start < end, ranges.count == 1, let range = ranges.first,
              let segment = try Row.fetchOne(db, sql: """
                SELECT s.uid,s.audio_path,p.sealed,p.consumed_file_size,sp.sha256
                FROM segment s LEFT JOIN transcription_progress p ON p.segment_id=s.id
                LEFT JOIN server_processing sp ON sp.segment_id=s.id AND sp.state='applied'
                WHERE s.id=? AND s.uid IS NOT NULL AND s.uid!=''
                  AND (s.end_time IS NOT NULL OR s.audio_path IS NULL)
                  AND NOT EXISTS (SELECT 1 FROM transcript_change WHERE segment_id=s.id)
                  AND NOT EXISTS (SELECT 1 FROM audio_offload WHERE segment_id=s.id)
                  AND NOT EXISTS (SELECT 1 FROM segment other WHERE other.id!=s.id AND other.audio_path=s.audio_path)
                """, arguments: [range.segmentID]) else { throw ambiguous }

        // Reject partially owned lines, other cards and unfiled transcript whose segment metadata
        // misses the interval. The actual widening check runs before the transcript DELETE.
        guard try Bool.fetchOne(db, sql: """
            SELECT EXISTS(SELECT 1 FROM transcript_chunk t JOIN segment s ON s.id=t.segment_id
              WHERE s.import_id IS NULL AND t.start_time<? AND t.end_time>?
                AND (t.segment_id!=? OR t.start_time<? OR t.end_time>?))
              OR EXISTS(SELECT 1 FROM conversation WHERE id!=? AND import_id IS NULL AND state!='merged'
                AND start_time<? AND MAX(end_time,start_time+1)>?)
              OR EXISTS(SELECT 1 FROM voice_sample WHERE enrollment_id IS NOT NULL AND recorded_start<? AND recorded_end>?)
            """, arguments: [Double(end)/1000, Double(start)/1000, range.segmentID, Double(start)/1000, Double(end)/1000,
                             id, end, start, end, start]) == false,
              try TranscriptCut.ownerCuts(db, from: start + 1, to: end - 1).isEmpty else { throw ambiguous }
        let path: String? = segment["audio_path"]
        var modified: Date?
        var sourceSHA256: String?
        if let path {
            // A recording requires an independent segment-keyed source on the card.
            guard try Bool.fetchOne(db, sql: """
                SELECT EXISTS(
                  SELECT 1 FROM item_source src JOIN item i ON i.id=src.item_id
                  JOIN transcript_chunk t ON t.segment_id=src.segment_id
                  WHERE i.conversation_id=? AND src.segment_id=? AND src.start_time>=? AND src.end_time<=?
                    AND src.end_time>src.start_time
                    AND t.start_time*1000<src.end_time AND t.end_time*1000>src.start_time)
                """, arguments: [id, range.segmentID, start, end]) == true else { throw ambiguous }
            let url = repository.audioURL(path: path)
            guard CaptureFileRewriter.isConnectorRecordingPath(path, root: repository.root),
                  (segment["sealed"] as Bool?) == true, !repository.isOpen(url),
                  let consumed: Int = segment["consumed_file_size"],
                  let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .contentModificationDateKey, .linkCountKey]),
                  values.isRegularFile == true, values.fileSize == consumed,
                  values.linkCount == 1, let date = values.contentModificationDate else { throw ambiguous }
            // ServerResultIngest accepted this transcription only after
            // matching the complete upload digest. Never create the proof
            // from the file now occupying the path. Phone-only recordings
            // without this evidence can still be deleted in Recap.
            guard let sealed: String = segment["sha256"], sealed.count == 64,
                  (try? AudioKeeping.sha256(of: url)) == sealed else { throw ambiguous }
            sourceSHA256 = sealed
            modified = date
        } else {
            // Older transcript-only entries have neither a file nor a capture
            // receipt. The complete segment must coincide with this single card.
            guard try Bool.fetchOne(db, sql: """
                SELECT COUNT(*)>0 AND MIN(t.start_time)=? AND MAX(t.end_time)=?
                  AND NOT EXISTS(SELECT 1 FROM transcription_progress WHERE segment_id=?)
                  AND NOT EXISTS(SELECT 1 FROM server_processing WHERE segment_id=?)
                FROM transcript_chunk t WHERE t.segment_id=?
                """, arguments: [Double(start)/1000, Double(end)/1000, range.segmentID,
                                 range.segmentID, range.segmentID]) == true else { throw ambiguous }
        }
        // Restore quarantine cleanup selects by time across files, without segment ownership.
        guard case .missing = ProcessingForget.pathSafety(base: repository.root,
                       components: [ProcessingForget.quarantineFolder], checkLast: true) else { throw ambiguous }
        let chunks = try Int64.fetchAll(db, sql: """
            SELECT id FROM transcript_chunk WHERE segment_id=? AND start_time<? AND end_time>? ORDER BY id
            """, arguments: [range.segmentID, Double(end)/1000, Double(start)/1000])
        return (row, Evidence(range: range, segmentUID: segment["uid"], audioPath: path, fileSize: segment["consumed_file_size"],
                             modified: modified, sourceSHA256: sourceSHA256,
                             transcriptRevision: row["transcript_rev"], chunks: chunks))
    }

    static func receipt(_ db: Database, row: Row, item: ClaudeFeedItem, account: String,
                        repository: TranscriptRepository) throws -> (Database) throws -> Void {
        guard try Bool.fetchOne(db, sql: """
            SELECT EXISTS(SELECT 1 FROM claude_feed_application
              WHERE account_id=? AND change_id=? AND state!='applying')
            """, arguments: [account, item.id]) == false else { throw AlreadyHandled() }
        let snapshot = try ClaudeEditUndo.deletion(db, row: row, repository: repository)
        let key = ClaudeFeedApplier.key(account: account, id: item.id)
        return { db in
            try ClaudeFeedStore.record(db, account: account, item: item, importID: nil, title: "Deleted conversation")
            try db.execute(sql: """
                UPDATE claude_feed_application SET state='applied',undo_json=NULL,undo_reason=?
                WHERE account_id=? AND change_id=?
                """, arguments: [snapshot.deleteCanRestore ? nil : ClaudeEditUndo.missingAudio, account, item.id])
            if snapshot.deleteCanRestore { try ClaudeEdits.persistUndo(snapshot, db: db, key: key) }
            try ClaudeEdits.journal(db, key: key, item: item)
        }
    }
}

extension ClaudeFeedApplier {
    func applyPendantDelete(_ item: ClaudeFeedItem, account: String, id: Int64) async throws {
        let repository = repository
        let prepare: ClaudeConnectorDelete.Prepare = { db, row in
            try ClaudeConnectorDelete.receipt(db, row: row, item: item, account: account, repository: repository)
        }
        do {
            if let deletePendant {
                try await deletePendant(id, prepare)
            } else {
                let store = ProcessingStore(database: repository.database)
                let builder = ConversationBuilder(store: store, coverage: { try repository.coverage(in: $0) }, settings: { .current() })
                let engine = ProcessingForget(database: repository.database, repository: repository, builder: builder, store: store,
                                              settings: { .current() }, stopPlayback: { _ in await PlaybackGate.shared.stopAll() },
                                              cancelTransfers: {}, root: repository.root)
                try await ClaudeConnectorDelete.perform(id: id, repository: repository, engine: engine, prepare: prepare)
            }
        } catch let refusal as ForgetError {
            throw ClaudeFeedRejection(reason: Self.deleteRefusal(refusal))
        }
    }
}
