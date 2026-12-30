import Foundation
import GRDB

/// BAT3: which recaps committed changes may have touched since the mirror's last read, so a change-triggered
/// read rebuilds only those (`MirrorDocument.read`). While the pendant records, most commits are capture files,
/// transcript chunks or speaker turns: rows with a wall-clock time, which name the recaps around that time.
/// Anything this can't map to recaps (an unmapped table, a delete, a change GRDB could not describe row by row, a row gone
/// before it was looked up) is `full`: only a whole-library read covers it.
struct MirrorDirty: Equatable, Sendable, Codable {
    var full = false
    var conversations: Set<Int64> = []
    var imports: Set<Int64> = []
    /// Wall-clock milliseconds touched by pendant rows (segments, transcript chunks, speaker turns).
    var spans: [ClosedRange<Int64>] = []

    var isEmpty: Bool { !full && conversations.isEmpty && imports.isEmpty && spans.isEmpty }

    /// Tables whose inserted or updated rows name the recaps they belong to. `conversation` is not here: every read
    /// compares each recap's own row. Deletes in any table are `full`.
    static let mapped = Set(["segment", "transcript_chunk", "speaker_turn", "diarization_progress", "forgotten_range",
                             "summary", "item", "item_source", "conversation_person", "conversation_thread"])
        .union(recapJobTables)
    /// MIR-JOB: the recap-writing bookkeeping. A recap's document reads only its own extract jobs (who is writing
    /// it, whether it is being rewritten or waits on the Recap server, why it failed) and the run that wrote it.
    /// A row here names the recaps of the extract jobs it leads to, and a day or week job names none. This avoids
    /// a whole-library read for each pipeline state change.
    static let recapJobTables: Set<String> = ["job", "run", "batch_member", "batch_submission", "server_first_recap_batch",
                                              "server_first_recap_handoff"]
    /// Deleted rows can't be looked up, so a delete is `full` unless rows the same transaction wrote place it. Two do:
    /// a Forget writes its `forgotten_range` row (mapped by its span), and its triggers delete the transcript chunks and
    /// speaker turns inside that range; a re-transcription deletes a segment's old chunks beside the new ones it writes.
    /// A segment spans at most 10 minutes, inside the `TranscriptCut.lookback` every span is widened by in `touches`.
    static func deleteCovered(_ table: String, rows: [String: Set<Int64>]) -> Bool {
        switch table {
        case "transcript_chunk": return rows["transcript_chunk"] != nil || rows["forgotten_range"] != nil
        case "speaker_turn": return rows["forgotten_range"] != nil
        // Only an unapplied run is deleted, always beside an update to its own job (`ProcessingQueue`): no document
        // names an unapplied run, and the job row places the recap.
        case "run": return rows["job"] != nil
        default: return false
        }
    }
    /// Columns that place a mapped row in a recap. An update to one may move the row out of the recap it was in, which
    /// only its old value names, so it is `full`. Times are left out on purpose: a recording segment's end grows on every
    /// commit, and a span that grows still reaches the recaps it reached before.
    static func movesRows(table: String, columns: Set<String>) -> Bool {
        let owners: Set<String>
        switch table {
        case "item", "conversation_person", "conversation_thread": owners = ["conversation_id"]
        case "summary": owners = ["scope", "scope_key"]
        case "item_source": owners = ["item_id"]
        case "transcript_chunk", "speaker_turn", "forgotten_range": owners = ["segment_id"]
        case "segment": owners = ["import_id"]
        case "job", "run": owners = ["kind", "target", "generation"]
        case "batch_member": owners = ["job_id", "submission_id"]
        case "server_first_recap_handoff": owners = ["generation"]
        default: return false
        }
        return !owners.isDisjoint(with: columns)
    }
    /// The transcript search index and its shadow tables, written only by `transcript_chunk`'s triggers (and its
    /// `secure-delete` setting). It follows the chunk rows of the same transaction, which are mapped.
    static func isSearchIndex(_ table: String) -> Bool { table == "transcript_fts" || table.hasPrefix("transcript_fts_") }

    /// An open segment (no end yet) reaches every later recap.
    private static let openEnd = Int64.max / 4
    /// Past this many spans they are merged into one: a bulk write (a back-fill) then rebuilds what lies between.
    private static let spanLimit = 64

    mutating func formUnion(_ other: MirrorDirty) {
        full = full || other.full
        conversations.formUnion(other.conversations)
        imports.formUnion(other.imports)
        spans += other.spans
        if spans.count > Self.spanLimit, let lo = spans.map(\.lowerBound).min(), let hi = spans.map(\.upperBound).max() {
            spans = [lo...hi]
        }
    }

    /// Whether a recap with these values may have changed. Spans reach `TranscriptCut.lookback` past a recap's edges: a
    /// chunk that starts that far before a recap still belongs to it, and speaker turns label the lines they overlap.
    func touches(id: Int64, start: Int64, end: Int64, importID: Int64?) -> Bool {
        if full || conversations.contains(id) { return true }
        if let importID { return imports.contains(importID) }
        let lo = start - TranscriptCut.lookback, hi = end + TranscriptCut.lookback
        return spans.contains { $0.lowerBound <= hi && $0.upperBound >= lo }
    }

    /// Names the recaps behind rows inserted or updated in `mapped` tables (rowids by table), read right after their
    /// commit. A row not found is `full`, and the rows found are still placed: `full` alone waits off screen.
    mutating func map(_ db: Database, rows: [String: Set<Int64>]) throws {
        // A bulk write (a restore, a back-fill) is cheaper to cover with a whole-library read than to look up row by row.
        guard rows.values.reduce(0, { $0 + $1.count }) <= 5000 else { full = true; return }
        for (table, rowIDs) in rows {
            let ids = Array(rowIDs)
            for start in stride(from: 0, to: ids.count, by: 500) {
                let part = Array(ids[start..<min(ids.count, start + 500)])
                try map(db, table: table, ids: part)
            }
        }
    }

    private mutating func map(_ db: Database, table: String, ids: [Int64]) throws {
        let marks = ids.map { _ in "?" }.joined(separator: ",")
        if Self.recapJobTables.contains(table) { return try mapRecapJobs(db, table: table, ids: ids, marks: marks) }
        let arguments = StatementArguments(ids)
        let sql: String
        var timed = true
        switch table {
        case "segment", "diarization_progress":
            // diarization_progress is keyed by its segment's id.
            sql = """
                SELECT CAST(round(start_time*1000) AS INTEGER) AS lo,CAST(round(end_time*1000) AS INTEGER) AS hi,import_id
                FROM segment WHERE id IN (\(marks))
                """
        case "transcript_chunk":
            sql = """
                SELECT CAST(round(t.start_time*1000) AS INTEGER) AS lo,CAST(round(t.end_time*1000) AS INTEGER) AS hi,s.import_id
                FROM transcript_chunk t JOIN segment s ON s.id=t.segment_id WHERE t.id IN (\(marks))
                """
        case "forgotten_range":
            sql = "SELECT f.start_time AS lo,f.end_time AS hi,s.import_id FROM forgotten_range f JOIN segment s ON s.id=f.segment_id WHERE f.id IN (\(marks))"
        case "speaker_turn":
            sql = "SELECT t.start_time AS lo,t.end_time AS hi,s.import_id FROM speaker_turn t JOIN segment s ON s.id=t.segment_id WHERE t.id IN (\(marks))"
        case "summary":
            timed = false
            sql = "SELECT CASE WHEN scope='conversation' THEN CAST(scope_key AS INTEGER) END AS conversation_id FROM summary WHERE id IN (\(marks))"
        case "item":
            timed = false
            sql = "SELECT conversation_id FROM item WHERE id IN (\(marks))"
        case "item_source":
            timed = false
            sql = "SELECT i.conversation_id FROM item_source s JOIN item i ON i.id=s.item_id WHERE s.rowid IN (\(marks))"
        case "conversation_person", "conversation_thread":
            timed = false
            sql = "SELECT conversation_id FROM \(table) WHERE rowid IN (\(marks))"
        default:
            full = true; return
        }
        let found = try Row.fetchAll(db, sql: sql, arguments: arguments)
        // A row gone by now can't be placed; the rows found still name their recaps (`full` waits off screen).
        if found.count != ids.count { full = true }
        var spans: [ClosedRange<Int64>] = []
        for row in found {
            if timed {
                if let importID: Int64 = row["import_id"] { imports.insert(importID); continue }
                guard let lo: Int64 = row["lo"] else { full = true; continue }
                let hi: Int64 = row["hi"] ?? Self.openEnd
                spans.append(min(lo, hi)...max(lo, hi))
            } else {
                // A day or week summary is not part of any recap's document as read here; it can't be named, so `full`.
                guard let id: Int64 = row["conversation_id"] else { full = true; continue }
                conversations.insert(id)
            }
        }
        formUnion(MirrorDirty(spans: spans))
    }

    /// MIR-JOB: the recaps behind recap-writing rows (`recapJobTables`). A row gone by now is `full`, as elsewhere; a row
    /// that leads to no extract job (a day or week job, a submission with no lines yet) names no recap.
    private mutating func mapRecapJobs(_ db: Database, table: String, ids: [Int64], marks: String) throws {
        let found = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM \(table) WHERE rowid IN (\(marks))", arguments: StatementArguments(ids)) ?? 0
        if found != ids.count { full = true }
        let sql: String
        var arguments = StatementArguments(ids)
        switch table {
        case "job":
            sql = "SELECT kind,target FROM job WHERE id IN (\(marks))"
        case "run":
            // The run's own target, and any recap it is the stored writer of (`ProcessingStore.writer`).
            sql = """
                SELECT kind,target FROM run WHERE id IN (\(marks))
                UNION ALL SELECT 'extract',CAST(id AS TEXT) FROM conversation WHERE run_id IN (\(marks))
                """
            arguments += StatementArguments(ids)
        case "batch_member":
            sql = "SELECT j.kind,j.target FROM batch_member m JOIN job j ON j.id=m.job_id WHERE m.rowid IN (\(marks))"
        case "batch_submission", "server_first_recap_batch":
            // `server_first_recap_batch` is keyed by its submission's id.
            sql = "SELECT j.kind,j.target FROM batch_member m JOIN job j ON j.id=m.job_id WHERE m.submission_id IN (\(marks))"
        case "server_first_recap_handoff":
            sql = "SELECT j.kind,j.target FROM server_first_recap_handoff h JOIN job j ON j.generation=h.generation WHERE h.rowid IN (\(marks))"
        default:
            full = true; return
        }
        for row in try Row.fetchAll(db, sql: sql, arguments: arguments) where (row["kind"] as String?) == "extract" {
            guard let target: String = row["target"], let id = Int64(target) else { full = true; continue }
            conversations.insert(id)
        }
    }
}
