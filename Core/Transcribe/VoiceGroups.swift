import Foundation
import GRDB

/// A library cluster, with its full conversation history even when the entry point is one recap.
struct VoiceGroup: Identifiable, Equatable {
    let id: Int64
    let speaker: ConversationSpeaker
    let conversations: [VoiceGroupConversation]
    let seconds: Double
    let isShort: Bool
    var name: String { "Voice \(id)" }
    var heardSeveralTimes: Bool { conversations.count >= 2 }
    var detail: String {
        let length = seconds >= 60 ? "\(Int(seconds / 60)) min" : "\(Int(seconds.rounded())) sec"
        return heardSeveralTimes ? "\(conversations.count) conversations · \(length)" : length
    }
}

struct VoiceGroupConversation: Identifiable, Equatable {
    let id: Int64
    let title: String
    let at: Int64
    let turnIDs: [Int64]
    let clip: SpeakerClip?
    let text: String
}

struct VoiceClusterChange: Equatable {
    /// The exact old number for each turn moved by the split.
    let clusters: [Int64: Int64]
}

/// SB5's meaningful-share rule, shared by the header and the library review. The three-chip cap is
/// presentation only: a fourth meaningful voice is not a short voice.
enum VoiceShare {
    static func meaningful(seconds: Double, total: Double) -> Bool {
        seconds >= 20 || (total > 0 && seconds / total >= 0.05)
    }
}

extension SpeakerStore {
    /// A group is a cluster's unnamed turns: a voice corrected back to unknown ("Not Nora") or left unmatched
    /// while other turns of its cluster are named still shows as "Voice N" in its recap, so it is reviewable here.
    /// NP1-marked clusters stay hidden as a whole.
    ///
    /// The library queue (no `conversationID`) asks about each voice once. A cluster the owner has named
    /// (an owner tag on any of its turns) has been answered: its leftover turns that did not match
    /// automatically, and later audio that joins it, are not asked again. Only turns the owner explicitly
    /// corrected away from a person ("Not Nora") stay reviewable. A cluster whose members do not
    /// describe one voice (`VoiceQuality.isUnstable`) is not asked as one person.
    ///
    /// Each conversation's clip is its longest turn whose excerpt no other diarized voice overlaps
    /// (`excerptIsClean`). A conversation with no clean excerpt has no clip; a cluster with no clip
    /// anywhere stays out of the library queue.
    func voiceGroups(conversationID: Int64? = nil) throws -> [VoiceGroup] {
        try database.queue.write { db in
            try reclassifyNoisyVoiceBacklogOnce(db)
            try assignPendingClusters(db)
            let library = conversationID == nil
            let rows = try Row.fetchAll(db, sql: """
                SELECT t.* FROM speaker_turn t WHERE t.voice_cluster IS NOT NULL AND t.mixed_clip=0
                AND t.person_id IS NULL AND t.suppressed_profile_id IS NULL
                AND NOT EXISTS(SELECT 1 FROM speaker_turn n WHERE n.voice_cluster=t.voice_cluster AND n.suppressed_profile_id IS NOT NULL)
                ORDER BY t.start_time,t.id
                """)
            let answered: Set<Int64> = try library ? Set(Int64.fetchAll(db, sql: """
                SELECT DISTINCT voice_cluster FROM speaker_turn WHERE voice_cluster IS NOT NULL AND person_id IS NOT NULL AND assignment='owner'
                """)) : []
            let corrected: Set<Int64> = try answered.isEmpty ? [] : Set(Int64.fetchAll(db, sql: "SELECT DISTINCT turn_id FROM voice_rejection"))
            let open = rows.map(Turn.init(row:)).filter { !answered.contains($0.cluster!) || corrected.contains($0.id) }
            let clusters = Dictionary(grouping: open, by: { $0.cluster! })
            let conversations = try Row.fetchAll(db, sql: "SELECT c.id,c.start_time,c.end_time,c.import_id,CASE WHEN json_valid(s.body) THEN json_extract(s.body,'$.title') END AS title FROM conversation c LEFT JOIN summary s ON s.scope='conversation' AND s.scope_key=CAST(c.id AS TEXT) WHERE c.state<>'merged' AND c.ambient=0 ORDER BY c.start_time DESC,c.id DESC")
            let conversationTurns = try Dictionary(uniqueKeysWithValues: conversations.map { row -> (Int64, [Turn]) in
                let id: Int64 = row["id"]
                return (id, try self.turns(db, conversationID: id))
            })
            var result: [VoiceGroup] = []
            for (cluster, turns) in clusters {
                if library && VoiceQuality.isUnstable(turns.compactMap(\.embedding)) { continue }
                let reviewable = Set(turns.map(\.id))
                var history: [VoiceGroupConversation] = []
                var sampled: [SpeakerClip: Turn.Key] = [:]
                var meaningful = false
                var visibleIDs = Set<Int64>()
                for conversation in conversations {
                    let id: Int64 = conversation["id"]
                    // Use recognizedConversations' inclusive end boundary and separate import lane.
                    let inConversation = conversationTurns[id] ?? []
                    let members = inConversation.filter { reviewable.contains($0.id) }
                    guard !members.isEmpty else { continue }
                    visibleIDs.formUnion(members.map(\.id))
                    let total = inConversation.filter { !$0.mixedClip && $0.suppressedProfileID == nil }.reduce(0) { $0 + max(0, $1.seconds) }
                    if VoiceShare.meaningful(seconds: members.reduce(0) { $0 + $1.seconds }, total: total) { meaningful = true }
                    let ranked = members.sorted { ($0.seconds, -$0.start, -$0.id) > ($1.seconds, -$1.start, -$1.id) }
                    let clean = try ranked.first { try excerptIsClean(db, $0) }
                    let path = try clean.flatMap { try String.fetchOne(db, sql: "SELECT audio_path FROM segment WHERE id=?", arguments: [$0.segmentID]) }
                    var clip: SpeakerClip?
                    if let clean, let path {
                        clip = SpeakerClip(segmentID: clean.segmentID, audioPath: path, start: clean.start, end: min(clean.end, clean.start + Self.excerptMilliseconds))
                    }
                    if let clip, let clean { sampled[clip] = clean.key }
                    let words = try clip.flatMap { clip in
                        try String.fetchOne(db, sql: """
                            SELECT text FROM transcript_chunk WHERE segment_id=? AND CAST(round(start_time*1000) AS INTEGER)<? AND CAST(round(end_time*1000) AS INTEGER)>?
                            ORDER BY start_time,id LIMIT 1
                            """, arguments: [clip.segmentID, clip.end, clip.start])
                    } ?? ""
                    let title = (conversation["title"] as String?)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    history.append(VoiceGroupConversation(id: id, title: title.isEmpty ? "Conversation" : title, at: conversation["start_time"],
                                                          turnIDs: members.map(\.id), clip: clip, text: words))
                }
                guard !history.isEmpty, conversationID.map({ scope in history.contains { $0.id == scope } }) ?? true else { continue }
                let seconds = turns.filter { visibleIDs.contains($0.id) }.reduce(0) { $0 + $1.seconds }
                // Only the representative batch is confirmed; other turns must match independently. It is the
                // batch of the clip the row plays (the longest clean one), so the owner confirms what they heard.
                let shown = history.compactMap(\.clip).max { ($0.end - $0.start) < ($1.end - $1.start) }
                let key = shown.flatMap { sampled[$0] } ?? turns[0].key
                let representative = turns.filter { $0.key == key }
                let speaker = ConversationSpeaker(number: Int(cluster), turnIDs: representative.map(\.id), personID: nil, personName: nil,
                    isOwner: false, assignment: .none, confidence: nil, seconds: seconds, firstStart: turns[0].start, clusters: [cluster])
                result.append(VoiceGroup(id: cluster, speaker: speaker, conversations: history, seconds: seconds, isShort: !meaningful))
            }
            let mostHeard = result.sorted { (-$0.conversations.count, -$0.seconds, $0.id) < (-$1.conversations.count, -$1.seconds, $1.id) }
            // VOICE3: the library shows the whole backlog, sorted into groups on the page (TV, similar voices,
            // heard once) with a progress bar, instead of five at a time. Short and clipless voices stay out.
            let reviewable = mostHeard.filter { !$0.isShort && $0.conversations.contains { $0.clip != nil } }
            return conversationID == nil ? reviewable : mostHeard
        }
    }

    static let excerptMilliseconds: Int64 = 8_000
    /// Diarizer boundaries are this loose; a neighbor touching the excerpt's edge is not a second voice.
    static let excerptBoundaryMilliseconds: Int64 = 250

    /// The clip a review plays is the turn's first 8 s. The 25% overlap rule (`commit`) keeps a long turn
    /// with a shorter interjection, so check the excerpt itself: no other diarized voice may be heard in it.
    func excerptIsClean(_ db: Database, _ turn: Turn) throws -> Bool {
        let end = min(turn.end, turn.start + Self.excerptMilliseconds)
        return try !Bool.fetchOne(db, sql: """
            SELECT EXISTS(SELECT 1 FROM speaker_turn o WHERE o.segment_id=? AND o.id<>? AND NOT (o.batch_start=? AND o.batch_label=?)
            AND o.start_time<? AND o.end_time>?)
            """, arguments: [turn.segmentID, turn.id, turn.batchStart, turn.label,
                             end - Self.excerptBoundaryMilliseconds, turn.start + Self.excerptBoundaryMilliseconds])!
    }

    /// VQ1 cleanup for recordings diarized before `VoiceQuality` shipped. Owner-confirmed or
    /// otherwise tagged turns make the entire batch ineligible, so cleanup can never rewrite a
    /// person's history. The marker is written in the same transaction as the classification.
    func reclassifyNoisyVoiceBacklogOnce(_ db: Database) throws {
        guard try String.fetchOne(db, sql: "SELECT value FROM setting WHERE key=?", arguments: [Self.noisyVoiceBacklogKey]) == nil else { return }
        let rows = try Row.fetchAll(db, sql: """
            SELECT * FROM speaker_turn WHERE person_id IS NULL AND owner_confirmed=0
            AND suppressed_profile_id IS NULL AND mixed_clip=0 ORDER BY segment_id,batch_start,start_time,id
            """).map(Turn.init(row:))
        for batch in Dictionary(grouping: rows, by: { "\($0.segmentID):\($0.batchStart)" }).values {
            // RS1: only the labels that are not one voice, never the clear voices of the same batch.
            let nonPerson = VoiceQuality.nonPersonLabels(batch)
            let turns = batch.filter { nonPerson.contains($0.label) }
            guard let first = turns.first else { continue }
            let protected = try Bool.fetchOne(db, sql: """
                SELECT EXISTS(SELECT 1 FROM speaker_turn WHERE segment_id=? AND batch_start=?
                AND (person_id IS NOT NULL OR owner_confirmed=1 OR suppressed_profile_id IS NOT NULL))
                """, arguments: [first.segmentID, first.batchStart]) ?? true
            guard !protected else { continue }
            let ids = turns.map(\.id)
            try db.execute(sql: "UPDATE speaker_turn SET mixed_clip=1,training_blocked=1,voice_cluster=NULL WHERE id IN (\(ids.map { _ in "?" }.joined(separator: ",")))",
                           arguments: StatementArguments(ids))
        }
        try db.execute(sql: "INSERT INTO setting(key,value) VALUES(?,'on')", arguments: [Self.noisyVoiceBacklogKey])
    }

    static let wholeBatchMixedRepairKey = "rs1.wholeBatchMixedRepaired"

    /// RS1 repair, once, for batches VQ1 marked mixed when one label was unstable, including its backlog pass.
    /// Those batches showed every line as its own "Speaker N" and never matched the owner. Each turn is judged
    /// again with the current rules (`nonPersonLabels`, the quarter-overlap rule). The ones that pass become
    /// clean and are matched, clustered and carried like new audio. Batches the owner marked mixed stay as
    /// they are. Transcripts and voices update without rewriting recaps; that takes Redo.
    /// Synchronous on purpose: from an async caller GRDB would pick its async `write`.
    func repairWholeBatchMixedOnce() throws {
        try database.queue.write { try repairWholeBatchMixedOnce($0) }
    }
    func repairWholeBatchMixedOnce(_ db: Database) throws {
        try repairAutoMixedOnce(db, key: Self.wholeBatchMixedRepairKey)
        try repairAutoMixedOnce(db, key: Self.knownVoiceMixedRepairKey)
        try repairClearTurnsInMixedVoicesOnce(db)
    }

    /// VM1 repair, once: audio of a named person that the stability test alone marked mixed is judged
    /// again with the profiles in hand (`VoiceQuality.KnownVoices`), then matched like RS1.
    static let knownVoiceMixedRepairKey = "vm1.knownVoiceMixedRepaired"

    private func repairAutoMixedOnce(_ db: Database, key repairKey: String) throws {
        guard try String.fetchOne(db, sql: "SELECT value FROM setting WHERE key=?", arguments: [repairKey]) == nil else { return }
        let people = VoiceQuality.KnownVoices(profiles: try profiles(db), tuning: tuning)
        let keys = try Row.fetchAll(db, sql: """
            SELECT DISTINCT segment_id,batch_start FROM speaker_turn WHERE mixed_clip=1 AND mixed_original IS NULL
            AND person_id IS NULL AND suppressed_profile_id IS NULL
            """).map { (segment: $0["segment_id"] as Int64, batch: $0["batch_start"] as Int64) }
        var cleared: [Int64] = []
        for key in keys {
            let batch = try Row.fetchAll(db, sql: "SELECT * FROM speaker_turn WHERE segment_id=? AND batch_start=? ORDER BY start_time,id",
                                         arguments: [key.segment, key.batch]).map(Turn.init(row:))
            guard !batch.contains(where: \.ownerMarkedMixed) else { continue }
            let nonPerson = VoiceQuality.nonPersonLabels(batch, people: people)
            let spans = batch.map { (label: $0.label, start: $0.start, end: $0.end) }
            for (index, turn) in batch.enumerated() where turn.mixedClip && turn.personID == nil && turn.suppressedProfileID == nil
                && !nonPerson.contains(turn.label) && !VoiceQuality.isOverlapped(index, in: spans) {
                cleared.append(turn.id)
            }
        }
        for start in stride(from: 0, to: cleared.count, by: 500) {
            let ids = Array(cleared[start..<min(start + 500, cleared.count)])
            try db.execute(sql: "UPDATE speaker_turn SET mixed_clip=0,training_blocked=0 WHERE id IN (\(ids.map { _ in "?" }.joined(separator: ",")))",
                           arguments: StatementArguments(ids))
        }
        if !cleared.isEmpty {
            // As `commit` does: audio of a voice the owner marked "Mixed voices" as a whole stays mixed before any match.
            try assignPendingClusters(db, onlyMixedClusters: true)
            // Read in chunks, match once, so every batch-label group is judged whole (its centroid and its rejections).
            let repaired = try stride(from: 0, to: cleared.count, by: 500).flatMap { start in
                try turns(db, ids: Array(cleared[start..<min(start + 500, cleared.count)]))
            }
            try match(db, repaired)
            try rebuildAutomaticSamples(db)
            try assignPendingClusters(db)
            try carryClusterTags(db)
        }
        try db.execute(sql: "INSERT INTO setting(key,value) VALUES(?,'on')", arguments: [repairKey])
    }

    /// Each selected conversation gets its own fresh number. Existing clusters are never re-clustered.
    @discardableResult
    func split(cluster: Int64, conversations: Set<Int64>) throws -> VoiceClusterChange {
        try editingVoice { db in
            try changingLabels(db) {
                var originals: [Int64: Int64] = [:]
                var next = (try Int64.fetchOne(db, sql: "SELECT MAX(voice_cluster) FROM speaker_turn") ?? 0) + 1
                for id in conversations.sorted() {
                    let members = try turns(db, conversationID: id).filter { $0.cluster == cluster && $0.personID == nil && $0.suppressedProfileID == nil && !$0.mixedClip }
                    guard !members.isEmpty else { continue }
                    for turn in members {
                        originals[turn.id] = cluster
                        try db.execute(sql: "UPDATE speaker_turn SET voice_cluster=? WHERE id=?", arguments: [next, turn.id])
                    }
                    next += 1
                }
                guard !originals.isEmpty else { throw StoreError.emptySpeaker }
                return VoiceClusterChange(clusters: originals)
            }
        }
    }
    func undo(_ change: VoiceClusterChange) throws {
        try editingVoice { db in
            try changingLabels(db) {
                for (turn, cluster) in change.clusters {
                    try db.execute(sql: "UPDATE speaker_turn SET voice_cluster=? WHERE id=?", arguments: [cluster, turn])
                }
                try rematch(db)
            }
        }
    }
}
