import Foundation
import GRDB

enum NonPersonReason: String, CaseIterable, Codable {
    case media, background, voiceAssistant = "voice_assistant", other
    var title: String {
        switch self { case .media: return "TV or media"; case .background: return "Background noise"; case .voiceAssistant: return "Voice assistant"; case .other: return "Other" }
    }
    var tag: String {
        switch self { case .media: return "TV"; case .background: return "background"; case .voiceAssistant: return "Voice assistant"; case .other: return "Other" }
    }
}

struct SuppressedVoice: Identifiable, Equatable {
    let id: Int64
    let kind: String
    let reason: NonPersonReason?
    var clip: SpeakerClip? = nil
    var text: String = ""
    var turnIDs: [Int64] = []
    var title: String { reason?.title ?? "Dismissed voice" }
}

enum VoiceEdit: Equatable {
    case profile(Int64)
    case mixed([Int64])
}

/// Shared by the naming sheet, suggested-name chips, and the voice page.
protocol VoiceDispositionEditing: AnyObject {
    func suppress(_ speaker: ConversationSpeaker, reason: NonPersonReason?) throws -> VoiceEdit
    func suppress(_ speakers: [ConversationSpeaker], reason: NonPersonReason?) throws -> [VoiceEdit]
    func undoVoiceEdits(_ edits: [VoiceEdit]) throws
    func mixedVoices(_ clip: SpeakerClip, speaker: ConversationSpeaker?) throws -> VoiceEdit
    /// The library review's "Mixed voices": the answer is about the whole "Voice N", not one clip.
    func mixedVoices(cluster: Int64) throws -> VoiceEdit
    /// "Mixed voices" from Who Is This on an unnamed voice: the answer covers the clip's voice wherever it recurs in that speaker.
    func mixedVoices(speaker: ConversationSpeaker, clip: SpeakerClip) throws -> VoiceEdit
    func undoVoiceEdit(_ edit: VoiceEdit) throws
    func suppressedVoices() throws -> [SuppressedVoice]
    func mixedClips() throws -> [VoiceClip]
}

extension VoiceDispositionEditing {
    func suppress(_ speakers: [ConversationSpeaker], reason: NonPersonReason?) throws -> [VoiceEdit] {
        try speakers.map { try suppress($0, reason: reason) }
    }
    func undoVoiceEdits(_ edits: [VoiceEdit]) throws {
        for edit in edits.reversed() { try undoVoiceEdit(edit) }
    }
    /// Render fixtures that never edit a cluster.
    func mixedVoices(cluster: Int64) throws -> VoiceEdit { .mixed([]) }
    func mixedVoices(speaker: ConversationSpeaker, clip: SpeakerClip) throws -> VoiceEdit { .mixed([]) }
}

extension SpeakerStore: VoiceDispositionEditing {
    struct DispositionProfile { let kind: String; let reason: NonPersonReason? }

    /// PPL3: undo only NX6's one-time automatic edit. A voice-assistant choice made by the owner
    /// has no legacy marker and is never considered here.
    func restoreAutomaticallyReclassifiedGrokOnce() {
        guard let settings = try? AccountSettings(database: database),
              settings.bool(forKey: "nx6.grokVoiceAssistantReclassified") else { return }
        do {
            let profile = try database.queue.read { db -> Int64? in
                let grokIDs = Set(try Int64.fetchAll(db, sql: "SELECT id FROM person WHERE name='Grok' COLLATE BINARY"))
                guard !grokIDs.isEmpty else { return nil }
                for row in try Row.fetchAll(db, sql: "SELECT id,original_turns FROM voice_profile WHERE kind='non_person' AND reason='voice_assistant' ORDER BY id") {
                    let originals = try JSONDecoder().decode([OriginalTurn].self, from: row["original_turns"] as Data)
                    if originals.contains(where: { $0.personID.map(grokIDs.contains) == true }) { return row["id"] }
                }
                return nil
            }
            if let profile { try undoVoiceEdit(.profile(profile)) }
            settings.set(nil, forKey: "nx6.grokVoiceAssistantReclassified")
        } catch {
            // Keep the marker so startup retries rather than losing the owner's tag.
        }
    }
    func dispositionProfiles(_ db: Database) throws -> [Int64: DispositionProfile] {
        Dictionary(uniqueKeysWithValues: try Row.fetchAll(db, sql: "SELECT id,kind,reason FROM voice_profile WHERE kind<>'person'").map {
            ($0["id"] as Int64, DispositionProfile(kind: $0["kind"], reason: ($0["reason"] as String?).flatMap(NonPersonReason.init(rawValue:))))
        })
    }
    private struct OriginalTurn: Codable {
        let id: Int64
        var personID: Int64?
        let assignment: String
        let confidence: Double?
        var suppressedProfileID: Int64? = nil
        var suppressionOwned: Bool? = nil
        var cluster: Int64? = nil
        var directlyEdited: Bool? = nil
        var trainingBlocked: Bool? = nil
        /// Marked by a whole-cluster "Mixed voices" (or by joining a cluster marked that way).
        var wholeCluster: Bool? = nil
    }

    /// Clusters the owner marked "Mixed voices" as a whole. `mixed_original` is this file's
    /// JSON (`"wholeCluster":true` only ever written as true), so a byte search finds them.
    static let wholeMixedClustersSQL = """
        SELECT DISTINCT voice_cluster FROM speaker_turn WHERE mixed_clip=1 AND voice_cluster IS NOT NULL
        AND mixed_original IS NOT NULL AND instr(mixed_original, CAST('"wholeCluster":true' AS BLOB))>0
        """
    func wholeMixedClusters(_ db: Database) throws -> Set<Int64> {
        Set(try Int64.fetchAll(db, sql: Self.wholeMixedClustersSQL))
    }

    /// A merge moves the removed person's saved voice states (Dismiss, TV/background, Mixed voices) to the
    /// kept person, so restoring such a voice later names the kept person instead of a deleted ID (Codex audit).
    /// A nil `kept` clears the name (PRF1: a person marked as a pet), so restoring the voice leaves it unassigned.
    func remapSavedVoices(_ db: Database, from removed: Int64, to kept: Int64?) throws {
        let mark = "\"personID\":\(removed)"
        for row in try Row.fetchAll(db, sql: "SELECT id,original_turns FROM voice_profile WHERE original_turns IS NOT NULL AND instr(original_turns, CAST(? AS BLOB))>0", arguments: [mark]) {
            guard var turns = try? JSONDecoder().decode([OriginalTurn].self, from: row["original_turns"] as Data),
                  turns.contains(where: { $0.personID == removed }) else { continue }
            for index in turns.indices where turns[index].personID == removed { turns[index].personID = kept }
            try db.execute(sql: "UPDATE voice_profile SET original_turns=? WHERE id=?", arguments: [try JSONEncoder().encode(turns), row["id"] as Int64])
        }
        for row in try Row.fetchAll(db, sql: "SELECT id,mixed_original FROM speaker_turn WHERE mixed_original IS NOT NULL AND instr(mixed_original, CAST(? AS BLOB))>0", arguments: [mark]) {
            guard var turn = try? JSONDecoder().decode(OriginalTurn.self, from: row["mixed_original"] as Data), turn.personID == removed else { continue }
            turn.personID = kept
            try db.execute(sql: "UPDATE speaker_turn SET mixed_original=? WHERE id=?", arguments: [try JSONEncoder().encode(turn), row["id"] as Int64])
        }
    }

    /// Keeps each turn's previous state in `mixed_original` for Undo. Keeps `voice_cluster`, so the number
    /// stays reserved and a whole-cluster mark keeps catching new audio of the same voice.
    func markMixed(_ db: Database, _ turns: [Turn], wholeCluster: Bool) throws {
        for turn in turns {
            let original = OriginalTurn(id: turn.id, personID: turn.personID, assignment: turn.assignment.rawValue, confidence: turn.confidence,
                                        suppressedProfileID: turn.suppressedProfileID, suppressionOwned: turn.suppressionOwned, cluster: turn.cluster,
                                        trainingBlocked: turn.trainingBlocked, wholeCluster: wholeCluster ? true : nil)
            try db.execute(sql: "UPDATE speaker_turn SET mixed_clip=1,training_blocked=1,mixed_original=?,person_id=NULL,assignment='none',confidence=NULL,suppressed_profile_id=NULL,suppression_owned=0 WHERE id=?",
                           arguments: [try JSONEncoder().encode(original), turn.id])
        }
    }

    /// A nil reason means Dismiss: still a person, but no more naming prompts for this voice.
    func suppress(_ speaker: ConversationSpeaker, reason: NonPersonReason?) throws -> VoiceEdit {
        try suppress([speaker], reason: reason)[0]
    }
    func suppress(_ speakers: [ConversationSpeaker], reason: NonPersonReason?) throws -> [VoiceEdit] {
        try editingVoice { db in
            try changingLabels(db, paidTurnIDs: speakers.flatMap(\.turnIDs)) {
                let edits = try speakers.map { try suppress(db, $0, reason: reason) }
                try rematch(db)
                return edits
            }
        }
    }
    private func suppress(_ db: Database, _ speaker: ConversationSpeaker, reason: NonPersonReason?) throws -> VoiceEdit {
        let ids = Set(speaker.turnIDs)
        let turns = try self.turns(db, ids: Array(ids)).filter { !$0.mixedClip && $0.suppressedProfileID == nil }
        guard !turns.isEmpty else { throw StoreError.emptySpeaker }
        let originals = turns.map { OriginalTurn(id: $0.id, personID: $0.personID, assignment: $0.assignment.rawValue, confidence: $0.confidence, directlyEdited: speaker.turnIDs.contains($0.id)) }
        try db.execute(sql: "INSERT INTO voice_profile(kind,reason,original_turns,created_at,updated_at) VALUES(?,?,?,?,?)",
                       arguments: [reason == nil ? "dismissed" : "non_person", reason?.rawValue, try JSONEncoder().encode(originals), nowMilliseconds(), nowMilliseconds()])
        let profile = db.lastInsertedRowID
        for turn in turns {
            try db.execute(sql: "UPDATE speaker_turn SET suppressed_profile_id=?,suppression_owned=1,person_id=NULL,assignment='none',confidence=NULL WHERE id=?", arguments: [profile, turn.id])
            if let embedding = turn.embedding {
                try db.execute(sql: "INSERT INTO voice_sample(profile_id,turn_id,kind,embedding,weight,created_at) VALUES(?,?,'tagged',?,?,?)",
                               arguments: [profile, turn.id, VoiceMath.encode(embedding), min(turn.seconds, 10), nowMilliseconds()])
            }
        }
        return .profile(profile)
    }

    /// Remove only the sampled time span from this voice. Keep the turns and samples for Undo,
    /// but exclude them from *every* centroid, enrollment, auto-match, and next-sample choice.
    func mixedVoices(_ clip: SpeakerClip, speaker: ConversationSpeaker?) throws -> VoiceEdit {
        try editingVoice { db in
            try changingLabels(db) {
                var turns = try Row.fetchAll(db, sql: "SELECT * FROM speaker_turn WHERE segment_id=? AND start_time<? AND end_time>? AND mixed_clip=0",
                                            arguments: [clip.segmentID, clip.end, clip.start]).map(Turn.init(row:))
                if let speaker { turns = turns.filter { speaker.turnIDs.contains($0.id) } }
                guard !turns.isEmpty else { throw StoreError.emptySpeaker }
                try markMixed(db, turns, wholeCluster: false)
                try rematch(db)
                return .mixed(turns.map(\.id))
            }
        }
    }

    /// MX1: marking only the clip in Who Is This? leaves the same batch voice unnamed elsewhere, so the sheet can ask
    /// again about another clip. One "Voice N" can also hold unlike voices, so the answer must not write off a person the
    /// owner never heard. It covers the batch voice the clip came from and every other unnamed batch voice of this speaker
    /// that sounds like it (the library clustering bar, 0.7). A batch voice unlike it stays and is asked about on its own.
    /// Undo restores all of it.
    func mixedVoices(speaker: ConversationSpeaker, clip: SpeakerClip) throws -> VoiceEdit {
        try editingVoice { db in
            try changingLabels(db) {
                let open = try self.turns(db, ids: speaker.turnIDs).filter { $0.personID == nil && $0.suppressedProfileID == nil && !$0.mixedClip }
                let inClip = { (turn: Turn) in turn.segmentID == clip.segmentID && turn.start < clip.end && turn.end > clip.start }
                let heard = Set(open.filter(inClip).map(\.key))
                guard !heard.isEmpty else {
                    // A dismissed or Not People voice (Bugbot): nothing open to spread to, so only the clip heard, as before MX1.
                    let clipTurns = try self.turns(db, ids: speaker.turnIDs).filter { !$0.mixedClip && inClip($0) }
                    guard !clipTurns.isEmpty else { throw StoreError.emptySpeaker }
                    try markMixed(db, clipTurns, wholeCluster: false)
                    try rematch(db)
                    return .mixed(clipTurns.map(\.id))
                }
                let voices = Dictionary(grouping: open, by: \.key)
                let judged = Self.centroid(open.filter { heard.contains($0.key) })
                let turns = voices.filter { key, group in
                    if heard.contains(key) { return true }
                    guard let judged, let center = Self.centroid(group) else { return false }
                    return VoiceMath.cosine(center, judged) >= tuning.libraryClusterThreshold
                }.values.flatMap { $0 }.sorted { ($0.start, $0.id) < ($1.start, $1.id) }
                try markMixed(db, turns, wholeCluster: false)
                try rematch(db)
                return .mixed(turns.map(\.id))
            }
        }
    }

    /// Every unnamed, undismissed turn of the cluster, in every conversation, leaves review and training.
    /// Later audio that joins the cluster is marked the same way (`assignPendingClusters`), so the voice
    /// is never asked again. Named or dismissed turns of the cluster are left alone. Undo restores all of it.
    func mixedVoices(cluster: Int64) throws -> VoiceEdit {
        try editingVoice { db in
            try changingLabels(db) {
                let turns = try Row.fetchAll(db, sql: """
                    SELECT * FROM speaker_turn WHERE voice_cluster=? AND person_id IS NULL AND suppressed_profile_id IS NULL AND mixed_clip=0
                    """, arguments: [cluster]).map(Turn.init(row:))
                guard !turns.isEmpty else { throw StoreError.emptySpeaker }
                try markMixed(db, turns, wholeCluster: true)
                try rematch(db)
                return .mixed(turns.map(\.id))
            }
        }
    }

    func undoVoiceEdit(_ edit: VoiceEdit) throws { try undoVoiceEdits([edit]) }
    func undoVoiceEdits(_ edits: [VoiceEdit]) throws {
        try editingVoice { db in
            let direct = try edits.flatMap { edit -> [Int64] in
                switch edit {
                case .profile(let id):
                    guard let data = try Data.fetchOne(db, sql: "SELECT original_turns FROM voice_profile WHERE id=?", arguments: [id]) else { return [] }
                    return try JSONDecoder().decode([OriginalTurn].self, from: data).filter { $0.directlyEdited == true }.map(\.id)
                case .mixed(let ids): return ids
                }
            }
            try changingLabels(db, paidTurnIDs: direct) {
                for edit in edits.reversed() { try undoVoiceEdit(db, edit) }
                try rematch(db)
            }
        }
    }
    private func undoVoiceEdit(_ db: Database, _ edit: VoiceEdit) throws {
        switch edit {
        case .profile(let id):
            guard let data = try Data.fetchOne(db, sql: "SELECT original_turns FROM voice_profile WHERE id=? AND kind<>'person'", arguments: [id]) else { return }
            let originals = try JSONDecoder().decode([OriginalTurn].self, from: data)
            try db.execute(sql: "UPDATE speaker_turn SET suppression_owned=0 WHERE suppressed_profile_id=?", arguments: [id])
            // Deleting the profile cascades only its own samples; prior people samples are intact.
            try db.execute(sql: "DELETE FROM voice_profile WHERE id=? AND kind<>'person'", arguments: [id])
            for turn in originals {
                // PRF1: a gone person or a pet (no voice) comes back as unassigned speech.
                let person = try ProfileStore.voiceEligiblePerson(db, turn.personID)
                try db.execute(sql: "UPDATE speaker_turn SET person_id=?,assignment=?,confidence=? WHERE id=? AND suppressed_profile_id IS NULL",
                               arguments: [person, person == nil ? "none" : turn.assignment, person == nil ? nil : turn.confidence, turn.id])
            }
        case .mixed(let ids):
            // A whole-cluster mark also caught audio that joined the cluster after it; restore that too.
            var joined: [Int64] = []
            var clusters = Set<Int64>()
            let edited = Set(ids)
            for id in ids {
                guard let row = try Row.fetchOne(db, sql: "SELECT voice_cluster,mixed_original FROM speaker_turn WHERE id=? AND mixed_clip=1", arguments: [id]),
                      let data = row["mixed_original"] as Data?, let cluster = row["voice_cluster"] as Int64?, !clusters.contains(cluster),
                      try JSONDecoder().decode(OriginalTurn.self, from: data).wholeCluster == true else { continue }
                clusters.insert(cluster)
                for other in try Row.fetchAll(db, sql: "SELECT id,mixed_original FROM speaker_turn WHERE voice_cluster=? AND mixed_clip=1 AND mixed_original IS NOT NULL", arguments: [cluster]) {
                    let otherID: Int64 = other["id"]
                    if !edited.contains(otherID),
                       try JSONDecoder().decode(OriginalTurn.self, from: other["mixed_original"] as Data).wholeCluster == true { joined.append(otherID) }
                }
            }
            for id in ids + joined {
                guard let data = try Data.fetchOne(db, sql: "SELECT mixed_original FROM speaker_turn WHERE id=? AND mixed_clip=1", arguments: [id]) else { continue }
                let original = try JSONDecoder().decode(OriginalTurn.self, from: data)
                let person = try ProfileStore.voiceEligiblePerson(db, original.personID)
                let profile = try original.suppressedProfileID.flatMap { try Int64.fetchOne(db, sql: "SELECT id FROM voice_profile WHERE id=?", arguments: [$0]) }
                try db.execute(sql: "UPDATE speaker_turn SET mixed_clip=0,mixed_original=NULL,person_id=?,assignment=?,confidence=?,suppressed_profile_id=?,suppression_owned=?,voice_cluster=?,training_blocked=? WHERE id=?",
                               arguments: [person, person == nil ? "none" : original.assignment, original.confidence, profile, profile == nil ? false : original.suppressionOwned ?? false, original.cluster, original.trainingBlocked ?? false, id])
            }
        }
    }
    func suppressedVoices() throws -> [SuppressedVoice] {
        try database.queue.read { db in
            try Row.fetchAll(db, sql: "SELECT id,kind,reason FROM voice_profile WHERE kind<>'person' AND EXISTS(SELECT 1 FROM speaker_turn t WHERE t.suppressed_profile_id=voice_profile.id) ORDER BY id DESC").map {
                row in
                let id: Int64 = row["id"]
                let sample = try Row.fetchOne(db, sql: "SELECT t.*,s.audio_path FROM speaker_turn t JOIN segment s ON s.id=t.segment_id WHERE t.suppressed_profile_id=? AND t.mixed_clip=0 AND s.audio_path IS NOT NULL ORDER BY t.end_time-t.start_time DESC LIMIT 1", arguments: [id])
                let clip = sample.map { sample in
                    SpeakerClip(segmentID: sample["segment_id"], audioPath: sample["audio_path"], start: sample["start_time"], end: min(sample["end_time"] as Int64, (sample["start_time"] as Int64) + 8_000))
                }
                let text = try clip.flatMap { clip in try String.fetchOne(db, sql: "SELECT text FROM transcript_chunk WHERE segment_id=? AND start_time*1000<? AND end_time*1000>? ORDER BY start_time LIMIT 1", arguments: [clip.segmentID, clip.end, clip.start]) } ?? ""
                return SuppressedVoice(id: id, kind: row["kind"], reason: (row["reason"] as String?).flatMap(NonPersonReason.init(rawValue:)), clip: clip, text: text, turnIDs: try Int64.fetchAll(db, sql: "SELECT id FROM speaker_turn WHERE suppressed_profile_id=?", arguments: [id]))
            }
        }
    }
    func mixedClips() throws -> [VoiceClip] {
        try database.queue.read { db in
            try Row.fetchAll(db, sql: "SELECT t.*,s.audio_path FROM speaker_turn t JOIN segment s ON s.id=t.segment_id WHERE t.mixed_clip=1 AND s.audio_path IS NOT NULL AND t.id=(SELECT MIN(d.id) FROM speaker_turn d WHERE d.segment_id=t.segment_id AND d.start_time=t.start_time AND d.end_time=t.end_time AND d.mixed_clip=1) ORDER BY t.start_time DESC LIMIT 64").map { row in
                let start: Int64 = row["start_time"], end: Int64 = row["end_time"], segment: Int64 = row["segment_id"]
                return VoiceClip(turnID: row["id"], clip: SpeakerClip(segmentID: segment, audioPath: row["audio_path"], start: start, end: min(end, start + 8_000)), text: try String.fetchOne(db, sql: "SELECT text FROM transcript_chunk WHERE segment_id=? AND start_time*1000<? AND end_time*1000>? ORDER BY start_time LIMIT 1", arguments: [segment, end, start]) ?? "Mixed voices", seconds: Double(end - start) / 1000)
            }
        }
    }

    /// Only complete speech coverage is a strong automatic signal. Undiarized or mixed speech
    /// keeps the ordinary classifier in charge. Owner decisions still win in ConversationOperations.
    func allNonPersonReason(_ db: Database, conversationID: Int64) throws -> String? {
        guard let transcript = try ConversationTranscript.read(db, conversationID: conversationID, store: ProcessingStore(database: database)),
              !transcript.lines.isEmpty, transcript.lines.allSatisfy({ $0.nonPersonReason != nil }) else { return nil }
        let turns = try turns(db, conversationID: conversationID)
        let dispositions = try dispositionProfiles(db)
        guard !turns.isEmpty, turns.allSatisfy({ !$0.mixedClip && $0.suppressedProfileID.flatMap { dispositions[$0]?.reason } != nil }) else { return nil }
        return transcript.lines.contains { $0.nonPersonReason == .media } ? "media" : "background"
    }
}
