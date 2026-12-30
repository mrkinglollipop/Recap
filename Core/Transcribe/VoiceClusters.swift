import Foundation
import GRDB

/// Conservative signals available from the on-device diarizer today. A label whose embeddings
/// do not describe one stable voice catches sung/media audio; rapid short turns spread over many
/// labels catches congregations and music that the diarizer fragments into singleton clusters.
/// Ordinary two-person conversation does not meet either rule.
enum VoiceQuality {
    struct Sample {
        let milliseconds: Int64
        let label: String
        let embedding: [Float]?
        /// Another diarizer label talks over a quarter or more of this turn, so its embedding is a blend.
        var overlapped = false
    }

    static func isNonPerson(_ turns: [SpeakerStore.NewTurn]) -> Bool { !nonPersonLabels(turns).isEmpty }
    static func isNonPerson(_ turns: [SpeakerStore.Turn]) -> Bool { !nonPersonLabels(turns).isEmpty }
    static func isNonPerson(_ samples: [Sample]) -> Bool { !nonPersonLabels(samples).isEmpty }

    static func nonPersonLabels(_ turns: [SpeakerStore.NewTurn], people: KnownVoices = .none) -> Set<String> {
        let spans = turns.map { (label: $0.label, start: $0.start, end: $0.end) }
        return nonPersonLabels(turns.indices.map { index in
            Sample(milliseconds: turns[index].end - turns[index].start, label: turns[index].label, embedding: turns[index].embedding,
                   overlapped: isOverlapped(index, in: spans))
        }, people: people)
    }
    static func nonPersonLabels(_ turns: [SpeakerStore.Turn], people: KnownVoices = .none) -> Set<String> {
        let spans = turns.map { (label: $0.label, start: $0.start, end: $0.end) }
        return nonPersonLabels(turns.indices.map { index in
            Sample(milliseconds: turns[index].end - turns[index].start, label: turns[index].label, embedding: turns[index].embedding,
                   overlapped: isOverlapped(index, in: spans))
        }, people: people)
    }

    /// The voice profiles a label is compared with before it is called unstable (VM1).
    struct KnownVoices {
        /// Every profile with a centroid: `isPerson` is false for a "not a person" profile (TV, voice assistant).
        var voices: [(centroid: [Float], isPerson: Bool)]
        var threshold: Float
        var margin: Float
        static let none = KnownVoices(voices: [], threshold: 1, margin: 1)
        init(voices: [(centroid: [Float], isPerson: Bool)], threshold: Float, margin: Float) {
            self.voices = voices; self.threshold = threshold; self.margin = margin
        }
        init(profiles: [SpeakerStore.Profile], tuning: SpeakerStore.Tuning) {
            self.init(voices: profiles.compactMap { profile in profile.centroid.map { ($0, profile.personID != nil) } },
                      threshold: tuning.matchThreshold, margin: tuning.matchMargin)
        }
        /// The label's clean centroid is a clear match for one named person: the same bar `match` uses to name a batch voice.
        func recognizes(_ samples: [Sample]) -> Bool {
            let clean: [(vector: [Float], weight: Float)] = samples.filter { !$0.overlapped }.compactMap { sample in sample.embedding.map { ($0, Float(min(Double(sample.milliseconds) / 1000, 10))) } }
            guard !voices.isEmpty, let center = VoiceMath.centroid(clean) else { return false }
            let scores = voices.map { (VoiceMath.cosine(center, $0.centroid), $0.isPerson) }.sorted { $0.0 > $1.0 }
            guard let best = scores.first, best.1, best.0 >= threshold else { return false }
            return best.0 - (scores.dropFirst().first?.0 ?? -1) >= margin
        }
    }

    /// The commit's mixed-clip rule: other labels of the batch overlap a quarter or more of the turn.
    static func isOverlapped(_ index: Int, in spans: [(label: String, start: Int64, end: Int64)]) -> Bool {
        let turn = spans[index]
        let covered = spans.reduce(Int64(0)) { sum, other in
            guard other.label != turn.label, other.start < turn.end, other.end > turn.start else { return sum }
            return sum + min(turn.end, other.end) - max(turn.start, other.start)
        }
        return 4 * covered >= turn.end - turn.start
    }

    /// Embeddings that do not describe one stable voice: at least three, and half or more of them
    /// far (cosine under 0.65) from their own center. Used for one diarizer label and for a whole
    /// library cluster (several voices merged into one "Voice N").
    static func isUnstable(_ vectors: [[Float]]) -> Bool {
        guard vectors.count >= 3, let center = VoiceMath.centroid(vectors.map { ($0, Float(1)) }) else { return false }
        return vectors.filter { VoiceMath.cosine($0, center) < 0.65 }.count * 2 >= vectors.count
    }

    /// The batch labels that are not one person's voice. Rapid short turns spread over many labels
    /// (a crowd or music) make every label of the batch non-person. Otherwise only a label whose
    /// own clean embeddings are unstable is (singing, media): the other voices of that batch are still
    /// people (RS1). Turns another voice talks over are left out of the stability test, because their
    /// embeddings blend two voices by construction.
    ///
    /// VM1: a clean centroid that clearly matches a named person's profile (`people`) is that person,
    /// even if the label would otherwise fail the stability test.
    static func nonPersonLabels(_ samples: [Sample], people: KnownVoices = .none) -> Set<String> {
        guard samples.count >= 4 else { return [] }
        let byLabel = Dictionary(grouping: samples, by: \.label)
        let short = samples.filter { $0.milliseconds <= 2_500 }.count
        let flips = zip(samples, samples.dropFirst()).filter { pair in pair.0.label != pair.1.label }.count
        if samples.count >= 8 && byLabel.count >= 4 && short * 4 >= samples.count * 3 && flips * 4 >= (samples.count - 1) * 3 {
            return Set(byLabel.keys)
        }
        return Set(byLabel.filter { isUnstable($0.value.filter { !$0.overlapped }.compactMap(\.embedding)) && !people.recognizes($0.value) }.keys)
    }
}

/// SPK1: one unknown voice keeps one name across 10-minute batches and conversations.
///
/// The diarizer's "S1" only means the same voice inside one batch, so every batch voice nobody named is put
/// in a library-wide voice cluster (`speaker_turn.voice_cluster`; the cluster id is the N of "Voice N").
/// Online centroid clustering, in time order, one batch at a time:
/// - A batch voice joins the most similar cluster whose centroid (its newest 32 embedded turns) is at least
///   `libraryClusterThreshold` (0.7) from it, or `contextClusterThreshold` (0.7) when that
///   cluster spoke on the same lane in the last `clusterContextMilliseconds` (the same conversation, in practice).
/// - Never two voices of one batch in one cluster (the diarizer said they differ), never a cluster holding a
///   person who is also named in the batch, and never one holding a person the owner rejected for these turns.
/// - Otherwise it starts a new cluster.
///
/// Why 0.7: DZ1 measured the same voice at 0.95 and different voices at 0.35 or less (TTS fixtures), and names a
/// voice from a profile at 0.6 with a 0.05 lead. Joining voices without shared context should be stricter than
/// naming one. Clusters organize unknown audio; confirmations never propagate through them.
/// 0.7 sits 0.1 above naming and 0.25 under DZ1's same-voice floor; real rooms narrow the
/// gap, which is the reason to err high. Inside one conversation DZ1's 0.5 still applies, as it did before.
extension SpeakerStore {
    struct ClusterState: Equatable { var sum: [Float]?; var people: Set<Int64> }

    /// Clusters every unnamed batch voice that has none yet: new batches, the backlog from before SPK1, and voices
    /// a correction or Undo left unnamed. Runs in the caller's write transaction; cheap when nothing is pending.
    ///
    /// `onlyMixedClusters` runs the same choice but only writes voices that join a cluster the owner marked
    /// "Mixed voices" as a whole (marking them mixed); every other voice stays pending for the normal pass.
    /// `commit` runs it before matching, so such audio is never named after a person or trained into one.
    func assignPendingClusters(_ db: Database, onlyMixedClusters: Bool = false) throws {
        let rows = try Row.fetchAll(db, sql: """
            SELECT t.*, s.import_id AS lane_import FROM speaker_turn t JOIN segment s ON s.id=t.segment_id
            WHERE t.voice_cluster IS NULL AND t.person_id IS NULL AND t.mixed_clip=0 ORDER BY t.batch_start,t.segment_id,t.start_time,t.id
            """)
        guard !rows.isEmpty else { return }
        var batches: [(segment: Int64, start: Int64, importID: Int64?, turns: [Turn])] = []
        for row in rows {
            let turn = Turn(row: row)
            if let last = batches.indices.last, batches[last].segment == turn.segmentID, batches[last].start == turn.batchStart {
                batches[last].turns.append(turn)
            } else {
                batches.append((turn.segmentID, turn.batchStart, row["lane_import"], [turn]))
            }
        }
        // WR1: inside the diarization pass's commits the clusters come from the pass's cache, brought up to date from only
        // the turns that changed since (`VoiceClusterCache`), instead of reading every cluster's newest turns each batch.
        let cache = VoiceClusterCache.active
        try cache?.sync(db)
        let mixedClusters = try cache?.wholeMixed ?? wholeMixedClusters(db)
        if onlyMixedClusters && mixedClusters.isEmpty { return }
        var clusters = try cache?.clusters ?? loadClusters(db)
        var next = (try Int64.fetchOne(db, sql: "SELECT MAX(voice_cluster) FROM speaker_turn") ?? 0) + 1
        for batch in batches {
            // What else this batch holds: clusters of its other voices, and people named in it.
            let present = try Row.fetchAll(db, sql: "SELECT batch_label,voice_cluster,person_id FROM speaker_turn WHERE segment_id=? AND batch_start=?",
                                           arguments: [batch.segment, batch.start])
            var reuse: [String: Int64] = [:]
            var taken = Set<Int64>(), named = Set<Int64>()
            for row in present {
                if let cluster: Int64 = row["voice_cluster"] { taken.insert(cluster); reuse[row["batch_label"]] = cluster }
                if let person: Int64 = row["person_id"] { named.insert(person) }
            }
            let end = batch.turns.map(\.end).max() ?? batch.start
            let context = Set(try Int64.fetchAll(db, sql: batch.importID == nil
                ? "SELECT DISTINCT t.voice_cluster FROM speaker_turn t JOIN segment s ON s.id=t.segment_id WHERE t.voice_cluster IS NOT NULL AND s.import_id IS NULL AND t.start_time<? AND t.end_time>?"
                : "SELECT DISTINCT t.voice_cluster FROM speaker_turn t JOIN segment s ON s.id=t.segment_id WHERE t.voice_cluster IS NOT NULL AND s.import_id=?",
                arguments: batch.importID.map { [$0] } ?? [end, batch.start - tuning.clusterContextMilliseconds]))
            let units = Dictionary(grouping: batch.turns, by: \.label).sorted { $0.key < $1.key }
            var chosen: [String: Int64] = [:]
            var pairs: [(label: String, cluster: Int64, similarity: Float)] = []
            for (label, turns) in units {
                // Part of this batch voice already has a cluster (a conversation boundary cut the batch): same voice.
                if let cluster = reuse[label] { chosen[label] = cluster; continue }
                guard let centroid = Self.centroid(turns) else { continue }
                let ids = turns.map(\.id)
                let rejected = Set(try Int64.fetchAll(db, sql: "SELECT DISTINCT person_id FROM voice_rejection WHERE turn_id IN (\(ids.map { _ in "?" }.joined(separator: ",")))",
                                                      arguments: StatementArguments(ids)))
                for (id, cluster) in clusters where !taken.contains(id) && cluster.people.isDisjoint(with: named.union(rejected)) {
                    guard let sum = cluster.sum, let target = VoiceMath.normalized(sum) else { continue }
                    let similarity = VoiceMath.cosine(centroid, target)
                    if similarity >= (context.contains(id) ? tuning.contextClusterThreshold : tuning.libraryClusterThreshold) {
                        pairs.append((label, id, similarity))
                    }
                }
            }
            // Best pairs first; each voice and each cluster at most once per batch.
            var used = Set(chosen.values)
            for pair in pairs.sorted(by: { ($0.similarity, $1.cluster) > ($1.similarity, $0.cluster) })
            where chosen[pair.label] == nil && !used.contains(pair.cluster) {
                chosen[pair.label] = pair.cluster; used.insert(pair.cluster)
            }
            for (label, turns) in units {
                let cluster: Int64
                if let found = chosen[label] { cluster = found } else if onlyMixedClusters { continue } else { cluster = next; next += 1 }
                if onlyMixedClusters && !mixedClusters.contains(cluster) { continue }
                let ids = turns.map(\.id)
                try db.execute(sql: "UPDATE speaker_turn SET voice_cluster=? WHERE id IN (\(ids.map { _ in "?" }.joined(separator: ",")))",
                               arguments: [cluster] + StatementArguments(ids))
                // The owner said this voice is mixed voices: new audio of it is never queued or trained either.
                if mixedClusters.contains(cluster) { try markMixed(db, try self.turns(db, ids: ids), wholeCluster: true) }
                var state = clusters[cluster] ?? ClusterState(sum: nil, people: [])
                for turn in turns { if let vector = turn.embedding { state.sum = Self.add(state.sum, vector, weight: Float(min(turn.seconds, 10))) } }
                clusters[cluster] = state
            }
        }
    }

    /// Each cluster's centroid from its newest 32 embedded turns, and the people any of its turns are named as.
    /// A cluster marked "Mixed voices" as a whole keeps its centroid, so the same audio keeps joining it
    /// (and stays out of review) instead of starting a fresh "Voice N".
    func loadClusters(_ db: Database) throws -> [Int64: ClusterState] {
        try Self.clusterParts(db).states
    }
    private typealias ClusterTurn = (id: Int64, vector: [Float], seconds: Double)
    /// What `loadClusters` reads, with the turns each cluster's state comes from (`VoiceClusterCache` keeps those).
    /// Each centroid adds its turns newest first, the order the window query returns them in, so a cluster read again
    /// on its own (`clusterPart`) sums to exactly the same bits.
    static func clusterParts(_ db: Database) throws -> (states: [Int64: ClusterState], members: [Int64: Set<Int64>]) {
        var newest: [Int64: [ClusterTurn]] = [:]
        for row in try Row.fetchAll(db, sql: """
            SELECT id,voice_cluster,embedding,start_time,end_time FROM (
              SELECT id,voice_cluster,embedding,start_time,end_time,ROW_NUMBER() OVER (PARTITION BY voice_cluster ORDER BY id DESC) AS recent
              FROM speaker_turn WHERE voice_cluster IS NOT NULL AND embedding IS NOT NULL
              AND (mixed_clip=0 OR voice_cluster IN (\(Self.wholeMixedClustersSQL)))) WHERE recent<=32
            """) {
            let seconds = Double((row["end_time"] as Int64) - (row["start_time"] as Int64)) / 1000
            let cluster: Int64 = row["voice_cluster"]
            newest[cluster, default: []].append((id: row["id"] as Int64, vector: VoiceMath.decode(row["embedding"]), seconds: seconds))
        }
        var states: [Int64: ClusterState] = [:], members: [Int64: Set<Int64>] = [:]
        for (cluster, turns) in newest {
            states[cluster] = ClusterState(sum: sum(turns), people: [])
            members[cluster] = Set(turns.map(\.id))
        }
        for row in try Row.fetchAll(db, sql: "SELECT id,voice_cluster,person_id FROM speaker_turn WHERE voice_cluster IS NOT NULL AND person_id IS NOT NULL") {
            let cluster: Int64 = row["voice_cluster"]
            states[cluster, default: ClusterState(sum: nil, people: [])].people.insert(row["person_id"])
            members[cluster, default: []].insert(row["id"])
        }
        return (states, members)
    }
    /// One cluster's state and the turns it comes from, read on its own; nil when no turn holds the cluster any more.
    /// `wholeMixed`: the owner marked the cluster "Mixed voices" as a whole, so its mixed turns count too.
    static func clusterPart(_ db: Database, cluster: Int64, wholeMixed: Bool) throws -> (state: ClusterState, members: Set<Int64>)? {
        let turns: [ClusterTurn] = try Row.fetchAll(db, sql: """
            SELECT id,embedding,start_time,end_time FROM speaker_turn
            WHERE voice_cluster=? AND embedding IS NOT NULL AND (mixed_clip=0 OR ?) ORDER BY id DESC LIMIT 32
            """, arguments: [cluster, wholeMixed]).map { row in
            (id: row["id"] as Int64, vector: VoiceMath.decode(row["embedding"]), seconds: Double((row["end_time"] as Int64) - (row["start_time"] as Int64)) / 1000)
        }
        let named = try Row.fetchAll(db, sql: "SELECT id,person_id FROM speaker_turn WHERE voice_cluster=? AND person_id IS NOT NULL", arguments: [cluster])
        guard !turns.isEmpty || !named.isEmpty else { return nil }
        let state = ClusterState(sum: turns.isEmpty ? nil : sum(turns), people: Set(named.map { $0["person_id"] as Int64 }))
        return (state, Set(turns.map(\.id)).union(named.map { $0["id"] as Int64 }))
    }
    private static func sum(_ turns: [ClusterTurn]) -> [Float]? {
        var total: [Float]?
        for turn in turns.sorted(by: { $0.id > $1.id }) { total = add(total, turn.vector, weight: Float(min(turn.seconds, 10))) }
        return total
    }
    /// Read the same bounded centroids used by the existing clusterer, without clustering anything.
    func clusterCentroids(_ db: Database) throws -> [Int64: [Float]] {
        try loadClusters(db).compactMapValues { $0.sum.flatMap(VoiceMath.normalized) }
    }
    private static func add(_ sum: [Float]?, _ vector: [Float], weight: Float) -> [Float]? {
        guard weight > 0 else { return sum }
        var result = sum ?? [Float](repeating: 0, count: vector.count)
        guard result.count == vector.count else { return sum }
        for index in result.indices { result[index] += vector[index] * weight }
        return result
    }

    /// Only the turns the owner actually chose are confirmations. Cluster membership is
    /// discovery evidence, never a name or a training sample. Rematch handles earlier audio.
    func clusterTag(_ db: Database, _ speaker: ConversationSpeaker, for personID: Int64?) throws -> (speaker: ConversationSpeaker, samples: [Int64]?) {
        // Release review M1: only the turns the owner chose (and their same-span duplicates). A voice-page answer's
        // `alsoNames` are never owner tags: `assign` names them as automatic matches (`carryVoiceAnswer`).
        let selected = try turns(db, ids: speaker.turnIDs)
        var ids = Set(speaker.turnIDs)
        for turn in selected {
            ids.formUnion(try Int64.fetchAll(db, sql: "SELECT id FROM speaker_turn WHERE segment_id=? AND start_time=? AND end_time=?", arguments: [turn.segmentID, turn.start, turn.end]))
        }
        let whole = ConversationSpeaker(number: speaker.number, turnIDs: ids.sorted(), personID: speaker.personID, personName: speaker.personName,
            isOwner: speaker.isOwner, assignment: speaker.assignment, confidence: speaker.confidence, seconds: speaker.seconds,
            firstStart: speaker.firstStart, clusters: speaker.clusters)
        return (whole, speaker.turnIDs)
    }

}

/// One auto match the voice page asks the owner to confirm or fix: a batch voice, as the matcher saw it.
struct VoiceCheck: Identifiable, Equatable {
    var id: Int64 { speaker.turnIDs.first ?? 0 }
    let speaker: ConversationSpeaker
    let clip: SpeakerClip
    let text: String
    /// Wall ms the voice was heard.
    let at: Int64
    var conversationID: Int64? = nil
    var conversationTitle: String = ""
    var confidence: Double { speaker.confidence ?? 0 }
}

enum VoiceChecks {
    /// Matches that pass DZ1's 0.6 but sit under the unsure line (0.75) are the ones worth a look.
    static let unsure = 0.60..<VoiceLabels.sureAt
    /// The unsure matches, least sure first; when there are none, the `limit` least sure auto matches.
    static func select<Key>(_ matches: [(key: Key, confidence: Double, at: Int64)], limit: Int = 5) -> [Key] {
        let ordered = matches.sorted { ($0.confidence, -$0.at) < ($1.confidence, -$1.at) }
        let inRange = ordered.filter { unsure.contains($0.confidence) }
        return (inRange.isEmpty ? ordered : inRange).prefix(limit).map(\.key)
    }
}

extension SpeakerStore {
    /// "Check these" on the voice page (see `VoiceChecks.select`).
    func voiceChecks(personID: Int64, limit: Int = 5) throws -> [VoiceCheck] {
        try database.queue.read { db in
            guard let person = try Row.fetchOne(db, sql: "SELECT name,is_self FROM person WHERE id=?", arguments: [personID]) else { return [] }
            let isSelf: Bool = person["is_self"]
            var paths: [Int64: String] = [:]
            let turns = try Row.fetchAll(db, sql: """
                SELECT t.*,s.audio_path AS audio_path FROM speaker_turn t JOIN segment s ON s.id=t.segment_id
                WHERE t.person_id=? AND t.assignment='auto' AND t.mixed_clip=0 AND t.suppressed_profile_id IS NULL AND s.audio_path IS NOT NULL ORDER BY t.start_time,t.id
                """, arguments: [personID]).map { row -> Turn in let turn = Turn(row: row); paths[turn.segmentID] = row["audio_path"]; return turn }
            let groups = Dictionary(grouping: turns, by: \.key)
            let picked = VoiceChecks.select(groups.map { key, turns in
                (key, turns.compactMap(\.confidence).min() ?? 0, turns.map(\.start).min() ?? 0)
            }, limit: limit)
            return try picked.compactMap { key -> VoiceCheck? in
                guard let turns = groups[key], let longest = turns.max(by: { ($0.end - $0.start, $1.start) < ($1.end - $1.start, $0.start) }),
                      let path = paths[longest.segmentID] else { return nil }
                let clip = SpeakerClip(segmentID: longest.segmentID, audioPath: path, start: longest.start, end: min(longest.end, longest.start + 8_000))
                let text = try String.fetchOne(db, sql: """
                    SELECT text FROM transcript_chunk WHERE segment_id=? AND CAST(round(start_time*1000) AS INTEGER)<? AND CAST(round(end_time*1000) AS INTEGER)>?
                    ORDER BY start_time,id LIMIT 1
                    """, arguments: [clip.segmentID, clip.end, clip.start]) ?? ""
                let speaker = ConversationSpeaker(number: 0, turnIDs: turns.map(\.id), personID: personID, personName: isSelf ? "Me" : person["name"],
                                                  isOwner: isSelf, assignment: .auto, confidence: turns.compactMap(\.confidence).min(),
                                                  seconds: turns.reduce(0) { $0 + $1.seconds }, firstStart: turns[0].start,
                                                  clusters: Array(Set(turns.compactMap(\.cluster))).sorted())
                return VoiceCheck(speaker: speaker, clip: clip, text: text, at: turns[0].start)
            }
        }
    }

    /// The person page's header count: exactly the conversations its list shows (PPL2 audit),
    /// voice-tagged or linked by extraction, not merged away.
    /// Voice only: a conversation that merely mentions the name was not recognized. The person page's own
    /// header counts its list (mentions included) separately.
    func recognizedConversations(personID: Int64) throws -> Int {
        try database.queue.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM conversation c WHERE c.state!='merged' AND \(PersonConversationLinks.voice(person: String(personID)))") ?? 0
        }
    }
}
