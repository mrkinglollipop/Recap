import Foundation
import GRDB

/// Staged replacement output is never visible until swapReplacement's existing atomic commit.
struct TranscriptionCheckpoint: Codable {
    var frames: Int = 0
    var through: Int64
    var pieces: [TimedTranscript] = []
    var rejected: [Range<UInt64>] = []
    static func identity(snapshot: TranscriptRepository.ReplacementSnapshot, provenance: STTProvenance, url: URL, chunkSeconds _: Int) throws -> String {
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        let components = [provenance.engine, provenance.model, provenance.quantization, provenance.version,
            String(snapshot.currentRunID ?? -1), String(snapshot.forgotten.revision), String(snapshot.frameCount),
            String((attrs[.size] as? NSNumber)?.uint64Value ?? 0),
            String((attrs[.modificationDate] as? Date ?? .distantPast).timeIntervalSince1970)]
        return String(decoding: try JSONEncoder().encode(components), as: UTF8.self)
    }
    /// A checkpoint written before CC1 ends its identity with chunkSeconds. Accept it, so the
    /// update that dropped that component does not throw away paid partial cloud work.
    static func matches(stored: String, current: String) -> Bool {
        if stored == current { return true }
        guard let old = try? JSONDecoder().decode([String].self, from: Data(stored.utf8)),
              let new = try? JSONDecoder().decode([String].self, from: Data(current.utf8)),
              old.count == new.count + 1, Int(old[new.count]) != nil else { return false }
        return Array(old.prefix(new.count)) == new
    }
}
extension STTProvenance {
    /// CTX1: one resumable checkpoint per engine, so a switch away and back resumes where it stopped.
    var checkpointKey: String { engine + "|" + model + "|" + version }
}
extension TranscriptRepository {
    /// The checkpoint of this engine only. A stale one for the same engine (the audio, draft or
    /// forget state changed) is dropped; other engines' checkpoints are left alone (CTX1).
    func replacementCheckpoint(segment: Int64, identity: String, engine: String = "") throws -> TranscriptionCheckpoint? {
        try database.queue.write { db in
            guard let row = try Row.fetchOne(db, sql: "SELECT identity,body FROM transcription_checkpoint WHERE segment_id=? AND engine=?", arguments: [segment, engine]) else { return nil }
            guard TranscriptionCheckpoint.matches(stored: row["identity"], current: identity) else {
                try db.execute(sql: "DELETE FROM transcription_checkpoint WHERE segment_id=? AND engine=?", arguments: [segment, engine]); return nil
            }
            return try JSONDecoder().decode(TranscriptionCheckpoint.self, from: row["body"])
        }
    }
    func checkpointReplacement(_ value: TranscriptionCheckpoint, snapshot: ReplacementSnapshot, identity: String, engine: String = "", progressAt: Int64? = nil) throws {
        let data = try JSONEncoder().encode(value)
        try database.queue.write { db in
            guard try Self.forgetRevisionForCheckpoint(db, snapshot: snapshot) else { throw WriteError.forgottenAudioChanged }
            try db.execute(sql: "INSERT INTO transcription_checkpoint(segment_id,engine,identity,frames,body) VALUES(?,?,?,?,?) ON CONFLICT(segment_id,engine) DO UPDATE SET identity=excluded.identity,frames=excluded.frames,body=excluded.body", arguments: [snapshot.segmentID,engine,identity,value.frames,data])
            if let progressAt {
                // While building, started_at is the durable activity stamp used by the bounded
                // recap hold. Finished runs use finished_at/compute_seconds for their timing.
                try db.execute(sql: "UPDATE transcript_run SET started_at=? WHERE id=? AND state='building'", arguments: [progressAt,snapshot.buildingRunID])
            }
        }
        NotificationCenter.default.post(name: TranscriptionCoordinator.didCommitSegment, object: nil)
    }
    private static func forgetRevisionForCheckpoint(_ db: Database, snapshot: ReplacementSnapshot) throws -> Bool {
        let revision = try Int64.fetchOne(db, sql: "SELECT COALESCE((SELECT MAX(id) FROM forgotten_range WHERE segment_id=s.id),0)+forget_mutations FROM segment s WHERE id=?", arguments: [snapshot.segmentID])
        let current = try Int64.fetchOne(db, sql: "SELECT id FROM transcript_run WHERE segment_id=? AND state='current'", arguments: [snapshot.segmentID])
        return revision == snapshot.forgotten.revision && current == snapshot.currentRunID
    }
    /// nil clears every engine's checkpoint (a swap changed the transcript they were built against).
    func clearReplacementCheckpoint(segment: Int64, engine: String? = nil) throws {
        try database.queue.write { db in
            if let engine { try db.execute(sql: "DELETE FROM transcription_checkpoint WHERE segment_id=? AND engine=?", arguments: [segment, engine]) }
            else { try db.execute(sql: "DELETE FROM transcription_checkpoint WHERE segment_id=?", arguments: [segment]) }
        }
    }
}
