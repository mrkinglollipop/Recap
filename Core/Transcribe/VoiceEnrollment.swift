import Foundation
import GRDB
import CryptoKit

struct EnrolledVoiceSample: Identifiable, Equatable {
    let id: String
    let createdAt: Int64
    let seconds: Double
}

enum VoiceEnrollmentError: LocalizedError, Equatable {
    case tooShort(Int), multipleSpeakers, noisy, unavailable
    var errorDescription: String? {
        switch self {
        case .tooShort(let more): return "Keep talking for at least \(more) more seconds. We need 8 seconds of clear speech."
        case .multipleSpeakers: return "We heard more than one voice. Try again with only this person talking."
        case .noisy: return "The audio is too noisy or distorted. Try a quieter room and keep the mic an arm’s length away."
        case .unavailable: return "The voice model isn’t ready. Try again when the on-device model is available."
        }
    }
}

/// Same local FluidAudio diarization and WeSpeaker embedding path as ordinary conversations.
/// Analysis finishes outside the database transaction. No transcription or cloud request occurs.
enum VoiceEnrollment {
    struct UsableSample {
        let pcm: Data
        let embedding: [Float]
        let seconds: Double
    }
    static func analyze(_ samples: [Float], diarizer: any SpeakerDiarizing) async throws -> UsableSample {
        guard samples.count <= 120 * 16_000 else { throw VoiceEnrollmentError.noisy }
        let turns = try await diarizer.turns(in: samples).filter { $0.end > $0.start }
        try Task.checkCancellation()
        guard Set(turns.map(\.label)).count <= 1 else { throw VoiceEnrollmentError.multipleSpeakers }
        var spans: [Range<Double>] = []
        for turn in turns.sorted(by: { $0.start < $1.start }) {
            let lower = max(0, turn.start), upper = min(Double(samples.count) / 16_000, turn.end)
            guard upper > lower else { continue }
            if let last = spans.last, lower <= last.upperBound { spans[spans.count - 1] = last.lowerBound..<max(last.upperBound, upper) }
            else { spans.append(lower..<upper) }
        }
        // Never all or nothing: a quiet or clipped stretch is left out, and the clean rest is kept.
        var clean: [Float] = [], kept: [Range<Double>] = [], leftOut = false
        for span in spans {
            let piece = samples[Int(span.lowerBound * 16_000)..<Int(span.upperBound * 16_000)]
            let db = VoiceMath.loudness(piece)
            let clipped = piece.filter { abs($0) >= 0.99 }.count
            guard db > -45, db < -3, Double(clipped) / Double(max(1, piece.count)) < 0.01 else { leftOut = true; continue }
            kept.append(span); clean.append(contentsOf: piece)
        }
        let seconds = Double(clean.count) / 16_000
        guard seconds >= 8 else { throw leftOut ? VoiceEnrollmentError.noisy : VoiceEnrollmentError.tooShort(Int(ceil(8 - seconds))) }
        // As for conversation turns, only stretches of a second or more get a voice vector:
        // a short "yeah" embeds unreliably and must not fail the consistency check below.
        let embedded = kept.filter { $0.upperBound - $0.lowerBound >= SpeakerDiarizationPass.minimumEmbeddingSeconds }
        let vectors = try await embedded.isEmpty ? [] : diarizer.embeddings(in: samples, spans: embedded)
        try Task.checkCancellation()
        guard !embedded.isEmpty, vectors.count == embedded.count,
              let centroid = VoiceMath.centroid(zip(vectors, embedded).compactMap { vector, span in
                  VoiceMath.normalized(vector).map { ($0, Float(span.upperBound - span.lowerBound)) }
              }), vectors.allSatisfy({ VoiceMath.cosine($0, centroid) >= 0.65 }) else { throw VoiceEnrollmentError.noisy }
        let integers = clean.map { Int16(max(-32768, min(32767, Int($0 * 32767)))) }
        // Reuse the app's local broadband-noise measure, examining every six-second window.
        for offset in stride(from: 0, to: integers.count, by: 96000) {
            guard ConversationLearningAudio.measure(Array(integers[offset..<min(offset + 96000, integers.count)])).1 < 0.5 else { throw VoiceEnrollmentError.noisy }
        }
        var pcm = Data(capacity: clean.count * 2)
        for value in clean {
            var integer = Int16(max(-32768, min(32767, Int(value * 32767)))).littleEndian
            withUnsafeBytes(of: &integer) { pcm.append(contentsOf: $0) }
        }
        return UsableSample(pcm: pcm, embedding: centroid, seconds: seconds)
    }
    static func prepare(_ samples: [Float], lease: HeavyModelLease = .shared) async throws -> UsableSample {
        let token = try await lease.acquire()
        let diarizer = FluidSpeakerDiarizer()
        do {
            try await diarizer.prepare()
            let usable = try await analyze(samples, diarizer: diarizer)
            try Task.checkCancellation()
            diarizer.release(); await lease.release(token)
            return usable
        } catch {
            diarizer.release(); await lease.release(token)
            throw error
        }
    }
    static func wav(_ pcm: Data) -> Data {
        var data = Data("RIFF".utf8)
        func put<T: FixedWidthInteger>(_ value: T) { var v = value.littleEndian; withUnsafeBytes(of: &v) { data.append(contentsOf: $0) } }
        put(UInt32(pcm.count + 36)); data.append(Data("WAVEfmt ".utf8)); put(UInt32(16)); put(UInt16(1)); put(UInt16(1))
        put(UInt32(16_000)); put(UInt32(32_000)); put(UInt16(2)); put(UInt16(16)); data.append(Data("data".utf8)); put(UInt32(pcm.count)); data.append(pcm)
        return data
    }
}

extension SpeakerStore {
    /// Fixed weight 40: 4× a capped explicit turn, 16× a confident auto turn.
    /// One normalized vector per UUID; repeat saves are no-ops. Recordings are never pruned.
    @discardableResult func enroll(personID: Int64, id: String, sample: VoiceEnrollment.UsableSample, start: Int64, end: Int64, replacingID: String? = nil) throws -> String {
        guard sample.seconds >= 8, sample.seconds <= 120, sample.pcm.count <= 120 * 32000, abs(Double(sample.pcm.count) / 32000 - sample.seconds) < 0.0001, start < end,
              let vector = VoiceMath.normalized(sample.embedding), vector.count == 256 else { throw VoiceEnrollmentError.noisy }
        let fingerprint = SHA256.hash(data: sample.pcm).map { String(format: "%02x", $0) }.joined()
        var replaced = false
        let saved = try database.queue.write { db -> String in
            if try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM voice_sample WHERE enrollment_id=? AND profile_id IN (SELECT id FROM voice_profile WHERE person_id=?))", arguments: [id, personID]) == true { return id }
            let profile = try ensureProfile(db, personID: personID)
            if let existing = try String.fetchOne(db, sql: "SELECT enrollment_id FROM voice_sample WHERE profile_id=? AND enrollment_hash=?", arguments: [profile, fingerprint]) { return existing }
            // A pathless audio segment is the ordinary wall-clock Forget anchor. It is
            // not transcribed or uploaded as a separate audio file; PCM remains in this row.
            try db.execute(sql: "INSERT INTO segment(uid,start_time,end_time,kind) VALUES(?,?,?,'audio')",
                           arguments: ["enrollment:" + id, Double(start) / 1000, Double(end) / 1000])
            try db.execute(sql: "INSERT INTO voice_sample(profile_id,kind,embedding,weight,created_at,enrollment_id,enrollment_hash,audio_pcm,sample_seconds,recorded_start,recorded_end) VALUES(?,'tagged',?,40,?,?,?,?,?,?,?)",
                           arguments: [profile, VoiceMath.encode(vector), nowMilliseconds(), id, fingerprint, sample.pcm, sample.seconds, start, end])
            try db.execute(sql: "UPDATE person SET owner_named=1 WHERE id=?", arguments: [personID])
            if let replacingID, replacingID != id {
                try db.execute(sql: "DELETE FROM voice_sample WHERE enrollment_id=? AND profile_id=?", arguments: [replacingID, profile])
                replaced = db.changesCount > 0
            }
            try rematchEnrollment(db, personID: personID)
            return id
        }
        // Cloud stage 1: the replaced recording queued an `enrollment:<id>` forget (ServerProcessingSchema); send it now.
        if replaced { ServerProcessingEngine.current?.forgetQueued() }
        return saved
    }
    func enrolledSamples(personID: Int64) throws -> [EnrolledVoiceSample] {
        try database.queue.read { db in
            try Row.fetchAll(db, sql: "SELECT v.enrollment_id,v.created_at,v.sample_seconds FROM voice_sample v JOIN voice_profile p ON p.id=v.profile_id WHERE p.person_id=? AND v.enrollment_id IS NOT NULL ORDER BY v.created_at DESC", arguments: [personID]).map {
                .init(id: $0["enrollment_id"], createdAt: $0["created_at"], seconds: $0["sample_seconds"])
            }
        }
    }
    func enrollmentAudio(id: String, personID: Int64) throws -> Data? {
        try database.queue.read { try Data.fetchOne($0, sql: "SELECT audio_pcm FROM voice_sample WHERE enrollment_id=? AND profile_id IN (SELECT id FROM voice_profile WHERE person_id=?)", arguments: [id, personID]) }
    }
    func deleteEnrollment(id: String, personID: Int64) throws {
        try database.queue.write { db in
            guard try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM voice_sample WHERE enrollment_id=? AND profile_id IN (SELECT id FROM voice_profile WHERE person_id=?))", arguments: [id, personID]) == true else { return }
            try db.execute(sql: "DELETE FROM voice_sample WHERE enrollment_id=? AND profile_id IN (SELECT id FROM voice_profile WHERE person_id=?)", arguments: [id, personID])
            try rematchEnrollment(db, personID: personID)
            let payload = String(decoding: try JSONSerialization.data(withJSONObject: ["enrollment_id": id], options: [.sortedKeys]), as: UTF8.self)
            let at = nowMilliseconds()
            try db.execute(sql: "INSERT INTO owner_action(uid,kind,at,item_uid,payload,replayed_at) VALUES(?,'voice-sample-delete',?,NULL,?,?)",
                           arguments: [UUID().uuidString.lowercased(), at, payload, at])
        }
        // Cloud stage 1: the deletion queued an `enrollment:<id>` forget (ServerProcessingSchema); send it now.
        ServerProcessingEngine.current?.forgetQueued()
    }
    func replayEnrollmentDeletion(_ db: Database, id: String) throws {
        let people = try Int64.fetchAll(db, sql: "SELECT DISTINCT p.person_id FROM voice_sample s JOIN voice_profile p ON p.id=s.profile_id WHERE s.enrollment_id=?", arguments: [id])
        try db.execute(sql: "DELETE FROM voice_sample WHERE enrollment_id=?", arguments: [id])
        for person in people { try rematchEnrollment(db, personID: person) }
    }
    /// Bounded recent backfill: 20 conversations / 256 unconfirmed turns, no whole-library
    /// snapshot, no model work in a writer. Reuses the ordinary matcher and re-extraction debounce.
    func rematchEnrollment(personID: Int64) throws {
        try database.queue.write { try rematchEnrollment($0, personID: personID) }
    }
    private func rematchEnrollment(_ db: Database, personID: Int64) throws {
            let conversations = try Int64.fetchAll(db, sql: "SELECT id FROM conversation WHERE state!='merged' ORDER BY start_time DESC LIMIT 20")
            try changingLabels(db) {
                let scope = conversations.isEmpty ? "" : " AND EXISTS(SELECT 1 FROM conversation c WHERE c.id IN (" + conversations.map(String.init).joined(separator: ",") + ") AND speaker_turn.start_time<c.end_time AND speaker_turn.end_time>c.start_time)"
                let turns = try Row.fetchAll(db, sql: "SELECT * FROM speaker_turn WHERE suppression_owned=0 AND assignment<>'owner'" + scope + " ORDER BY start_time DESC LIMIT 256").map(Turn.init(row:))
                let named = Set(turns.filter { $0.assignment == .auto && $0.personID != nil }.map(\.id))
                try match(db, turns)
                // Only this person's confident automatic evidence changes here.
                try rebuildAutomaticSamples(db, personID: personID)
                // Codex audit: like `rematch`, re-derive the carried names this pass cleared (conversation carry-over
                // and VOICE2's cluster carry). Carried names sit under the per-turn gate by design, so `match` drops them.
                if !named.isEmpty {
                    let stillNamed = Set(try Int64.fetchAll(db, sql: "SELECT id FROM speaker_turn WHERE person_id IS NOT NULL AND id IN (" + named.map(String.init).joined(separator: ",") + ")"))
                    try carryTagsAgain(db, clearedTurnIDs: named.subtracting(stillNamed).sorted())
                }
                try carryClusterTags(db, clusters: Set(turns.compactMap(\.cluster)))
            }
    }
}
