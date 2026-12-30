import Foundation
import CryptoKit
import GRDB

struct ClaudeAudioEvidence: Codable {
    let path: String
    let digest: String
    static func hash(_ path: String) -> String? {
        guard let file = FileHandle(forReadingAtPath:path) else { return nil }
        defer { try? file.close() }
        var hash = SHA256(), bytes = 0
        do {
            while let data = try file.read(upToCount:1024*1024), !data.isEmpty { hash.update(data:data); bytes += data.count }
            guard bytes > 0 else { return nil }
            return hash.finalize().map { String(format:"%02x",$0) }.joined()
        } catch { return nil }
    }
    var available: Bool { Self.hash(path) == digest }
}

extension ClaudeEditUndo {
    static let missingAudio = "Can’t undo: the recording’s audio is no longer on this iPhone."
    var deleteCanRestore: Bool { guard let audio, !audio.isEmpty else { return false }; return audio.allSatisfy(\.available) }
    static func deletion(_ db: Database, row: Row, repository: TranscriptRepository) throws -> ClaudeEditUndo {
        let id: Int64 = row["id"], importID: Int64? = row["import_id"]
        let transcript = try ConversationTranscript.read(db,conversationID:id,store:ProcessingStore(database:repository.database))
        let segments: [Int64]
        if let importID { segments = try Int64.fetchAll(db,sql:"SELECT id FROM segment WHERE import_id=?",arguments:[importID]) }
        else { segments = Array(Set(transcript?.lines.map(\.segmentID) ?? [])).sorted() }
        var result = ClaudeEditUndo(conversationID:id,day:row["day"],audio:[])
        guard !segments.isEmpty else { return result }
        for segment in segments {
            guard let path = try String.fetchOne(db,sql:"SELECT audio_path FROM segment WHERE id=?",arguments:[segment]) else { result.audio=[]; return result }
            let full = repository.root.appendingPathComponent(path).path
            guard let digest = ClaudeAudioEvidence.hash(full) else { result.audio=[]; return result }
            result.audio?.append(ClaudeAudioEvidence(path:full,digest:digest))
        }
        guard result.audio?.count == segments.count else { result.audio=[]; return result }
        if let importID { try result.save(db,table:"outside_import",filter:"id=?",values:[.number(Double(importID))]) }
        for segment in segments {
            let values: [ClaudeJSON] = [.number(Double(segment))]
            try result.save(db,table:"segment",filter:"id=?",values:values)
            try result.save(db,table:"transcript_run",filter:"segment_id=?",values:values)
            try result.save(db,table:"transcription_progress",filter:"segment_id=?",values:values)
            try result.save(db,table:"forgotten_range",filter:"segment_id=?",values:values,clear:true)
            try result.save(db,table:"transcript_chunk",filter:"segment_id=?",values:values,clear:true)
        }
        try result.save(db,table:"person",filter:"id IN (SELECT person_id FROM conversation_person WHERE conversation_id=? UNION SELECT person_id FROM item WHERE conversation_id=?)",values:[.number(Double(id)),.number(Double(id))])
        try result.save(db,table:"thread",filter:"id IN (SELECT thread_id FROM conversation_thread WHERE conversation_id=? UNION SELECT thread_id FROM item WHERE conversation_id=?)",values:[.number(Double(id)),.number(Double(id))])
        try result.save(db,table:"conversation",filter:"id=?",values:[.number(Double(id))])
        try result.save(db,table:"item",filter:"conversation_id=?",values:[.number(Double(id))])
        try result.save(db,table:"item_source",filter:"item_id IN (SELECT id FROM item WHERE conversation_id=?)",values:[.number(Double(id))])
        try result.save(db,table:"conversation_person",filter:"conversation_id=?",values:[.number(Double(id))],clear:true)
        try result.save(db,table:"conversation_thread",filter:"conversation_id=?",values:[.number(Double(id))],clear:true)
        try result.save(db,table:"summary",filter:"scope='conversation' AND scope_key=?",values:[.string(String(id))])
        return result
    }
}
