import CryptoKit
import Foundation
import GRDB

/// Cloud stage 1, track 1.5: one voice profile as the server's voiceprint document (contract 4.1).
///
/// The centroid and counter-examples are exactly what `SpeakerStore.profiles(db)` computes for the profile, so the
/// server matches against the phone's own numbers. `centroid` is the contract's half-float copy; `centroid_f32` (an
/// additive field, contract 9) carries the phone's 32-bit floats so a cosine at the 0.6 bar comes out the same on both
/// sides. `samples` are the profile's `eligibleSamplesSQL` rows; a turn sample names its segment and times, an
/// enrolled sample its enrollment (its audio goes separately). Pets are never sent (`profiles` skips them).
struct VoiceprintDocument: Equatable {
    struct Span: Equatable {
        let segmentUID: String
        let start: Int64
        let end: Int64
        var json: [String: Any] { ["segment_uid": segmentUID, "start_ms": start, "end_ms": end] }
    }
    struct Enrollment: Equatable {
        let id: String
        let seconds: Double
        let recordedStart: Int64
        let recordedEnd: Int64
        let pcmSHA256: String
        var json: [String: Any] {
            ["enrollment_id": id, "seconds": seconds, "recorded_start_ms": recordedStart, "recorded_end_ms": recordedEnd,
             "pcm_sha256": pcmSHA256]
        }
    }
    struct Sample: Equatable {
        let key: String
        let kind: String
        let weight: Double
        let embedding: Data
        let createdAt: Int64
        let turn: Span?
        let enrollment: Enrollment?
        var json: [String: Any] {
            ["sample_key": key, "kind": kind, "weight": weight, "embedding": embedding.base64EncodedString(), "created_at": createdAt,
             "turn": turn?.json ?? NSNull(), "enrollment": enrollment?.json ?? NSNull()]
        }
    }

    let profileKey: String
    let libraryID: String
    var revision: Int64
    /// `person`, `non_person` or `dismissed` (`voice_profile.kind`).
    let kind: String
    let personKey: String?
    let centroid: [Float]?
    let negatives: [Data]
    let samples: [Sample]
    let rejectedTurns: [Span]
    /// Footnote voices: the account's own person (`person.is_self`), so the server can tell Footnote "this is you".
    /// Sent only when true (an additive field, contract 9).
    var isSelf: Bool = false

    var enrollmentIDs: Set<String> { Set(samples.compactMap { $0.enrollment?.id }) }

    /// The body of `PUT /v1/processing/voices/profiles/{profile_key}`.
    func body() throws -> Data { try JSONSerialization.data(withJSONObject: json(revision: revision), options: [.sortedKeys]) }

    /// What the document says apart from its revision: the receipt sends a profile again only when this changes.
    func contentHash() throws -> String {
        let data = try JSONSerialization.data(withJSONObject: json(revision: 0), options: [.sortedKeys])
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func json(revision: Int64) -> [String: Any] {
        var object: [String: Any] = [
            "library_id": libraryID, "revision": revision, "kind": kind,
            "centroid": centroid.map { VoiceMath.encode($0).base64EncodedString() } ?? NSNull(),
            "centroid_f32": centroid.map { Self.float32($0).base64EncodedString() } ?? NSNull(),
            "negatives": negatives.map { $0.base64EncodedString() },
            "samples": samples.map(\.json),
            "rejected_turns": rejectedTurns.map(\.json),
        ]
        if kind == "person", let personKey { object["person_key"] = personKey }
        if kind == "person", personKey != nil, isSelf { object["is_self"] = true }
        return object
    }

    /// 32-bit little-endian floats, in order.
    static func float32(_ vector: [Float]) -> Data {
        var data = Data(capacity: vector.count * 4)
        for value in vector {
            var bits = value.bitPattern.littleEndian
            withUnsafeBytes(of: &bits) { data.append(contentsOf: $0) }
        }
        return data
    }

    /// The phone's `change_seq` value: every voice table's change bumps it (`SpeakerSchema.swift:53-57`).
    static func changeSequence(_ db: Database) throws -> Int64 {
        try Int64.fetchOne(db, sql: "SELECT value FROM change_seq WHERE id=1") ?? 0
    }

    /// The keys of every profile the server may hold (the profiles `read` sends: every one but a pet's), without
    /// building any document. A deletions-only pass compares them with what it sent.
    static func profileKeys(_ db: Database) throws -> Set<String> {
        let ids = try Int64.fetchAll(db, sql: "SELECT v.id FROM voice_profile v LEFT JOIN person p ON p.id=v.person_id WHERE p.kind IS NOT 'pet'")
        return Set(ids.map { String($0) })
    }

    /// Every profile the server should hold, in `voice_profile.id` order, read in the caller's transaction so the
    /// documents and `revision` describe one state of the library.
    static func read(_ db: Database, libraryID: String, store: SpeakerStore, revision: Int64? = nil) throws -> [VoiceprintDocument] {
        let revision = try revision ?? changeSequence(db)
        let profiles = Dictionary(uniqueKeysWithValues: try store.profiles(db).map { ($0.id, $0) })
        let kinds = try Row.fetchAll(db, sql: "SELECT v.id,v.person_id,v.kind,COALESCE(p.is_self,0) AS is_self FROM voice_profile v LEFT JOIN person p ON p.id=v.person_id WHERE p.kind IS NOT 'pet' ORDER BY v.id")
        let rows = try Row.fetchAll(db, sql: """
            SELECT e.id AS id,e.profile_id AS profile_id,e.kind AS kind,e.embedding AS embedding,e.weight AS weight,e.created_at AS created_at,
              e.enrollment_id AS enrollment_id,s.uid AS segment_uid,t.start_time AS turn_start,t.end_time AS turn_end,
              v.enrollment_hash AS enrollment_hash,v.sample_seconds AS sample_seconds,v.recorded_start AS recorded_start,v.recorded_end AS recorded_end
            FROM (\(SpeakerStore.eligibleSamplesSQL)) e JOIN voice_sample v ON v.id=e.id
            LEFT JOIN speaker_turn t ON t.id=e.turn_id LEFT JOIN segment s ON s.id=t.segment_id
            ORDER BY e.id
            """)
        let samples = Dictionary(grouping: rows.map { row -> (Int64, Sample) in
            (row["profile_id"], sample(row))
        }, by: \.0).mapValues { $0.map(\.1) }
        return try kinds.compactMap { row -> VoiceprintDocument? in
            let id: Int64 = row["id"]
            guard let profile = profiles[id] else { return nil }
            let kind: String = row["kind"] ?? "person"
            let person: Int64? = row["person_id"]
            var rejected: [Span] = []
            if kind == "person", let person {
                rejected = try Row.fetchAll(db, sql: """
                    SELECT s.uid AS uid,t.start_time AS start_time,t.end_time AS end_time FROM voice_rejection r
                    JOIN speaker_turn t ON t.id=r.turn_id JOIN segment s ON s.id=t.segment_id
                    WHERE r.person_id=? AND s.uid IS NOT NULL ORDER BY t.start_time,t.id
                    """, arguments: [person]).map { Span(segmentUID: $0["uid"], start: $0["start_time"], end: $0["end_time"]) }
            }
            return VoiceprintDocument(profileKey: String(id), libraryID: libraryID, revision: revision, kind: kind,
                                      personKey: kind == "person" ? person.map(String.init) : nil,
                                      centroid: profile.centroid, negatives: profile.negatives.map(VoiceMath.encode),
                                      samples: samples[id] ?? [], rejectedTurns: rejected,
                                      isSelf: kind == "person" && person != nil && (row["is_self"] as Bool))
        }
    }

    private static func sample(_ row: Row) -> Sample {
        let uid: String? = row["segment_uid"], start: Int64? = row["turn_start"], end: Int64? = row["turn_end"]
        let turn: Span? = { guard let uid, let start, let end, end > start else { return nil }; return Span(segmentUID: uid, start: start, end: end) }()
        var enrollment: Enrollment?
        if let id: String = row["enrollment_id"], let hash: String = row["enrollment_hash"], let seconds: Double = row["sample_seconds"],
           let recordedStart: Int64 = row["recorded_start"], let recordedEnd: Int64 = row["recorded_end"], recordedEnd > recordedStart {
            enrollment = Enrollment(id: id, seconds: seconds, recordedStart: recordedStart, recordedEnd: recordedEnd, pcmSHA256: hash)
        }
        let id: Int64 = row["id"]
        return Sample(key: String(id), kind: row["kind"], weight: row["weight"], embedding: row["embedding"], createdAt: row["created_at"],
                      turn: enrollment == nil ? turn : nil, enrollment: enrollment)
    }

    /// The raw `audio_pcm` of one enrollment (16 kHz mono Int16), for its own upload.
    static func enrollmentAudio(_ db: Database, id: String) throws -> Data? {
        try Data.fetchOne(db, sql: "SELECT audio_pcm FROM voice_sample WHERE enrollment_id=? AND audio_pcm IS NOT NULL", arguments: [id])
    }
}
