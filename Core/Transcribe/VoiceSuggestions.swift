import Foundation
import GRDB

extension SpeakerStore {
    /// The person's unsure auto matches plus unnamed library clusters at DZ1's same-voice floor.
    /// Reading suggestions never forms or alters a cluster and never learns a profile.
    func suggestions(personID: Int64, limit: Int = 12) throws -> [VoiceCheck] {
        try database.queue.read { db in
            // PRF1: a pet has no voice, so no clip is ever suggested as one.
            guard let person = try Row.fetchOne(db, sql: "SELECT name,is_self FROM person WHERE id=? AND kind<>'pet'", arguments: [personID]) else { return [] }
            let profiles = try profiles(db)
            let all = try Row.fetchAll(db, sql: "SELECT * FROM speaker_turn ORDER BY start_time,id").map(Turn.init(row:))
            let clusters = Dictionary(grouping: all.filter { $0.cluster != nil && !$0.mixedClip }, by: { $0.cluster! })
            let rejected = Set(try Int64.fetchAll(db, sql: "SELECT turn_id FROM voice_rejection WHERE person_id=?", arguments: [personID]))
            let candidates = try suggestionCandidates(db, personID: personID, profiles: profiles, all: all, clusters: clusters, rejected: rejected)
            var result: [VoiceCheck] = []
            for candidate in candidates {
                let group = candidate.turns
                let ids = group.map(\.id), marks = ids.map { _ in "?" }.joined(separator: ",")
                guard let conversation = try Row.fetchOne(db, sql: """
                    SELECT c.id,c.start_time,COALESCE(CASE WHEN json_valid(summary.body) THEN json_extract(summary.body,'$.title') END,'Conversation') AS title
                    FROM conversation c LEFT JOIN summary ON summary.scope='conversation' AND summary.scope_key=CAST(c.id AS TEXT)
                    WHERE c.state<>'merged' AND c.ambient=0 AND EXISTS(
                      SELECT 1 FROM speaker_turn t JOIN segment s ON s.id=t.segment_id WHERE t.id IN (\(marks))
                      AND ((c.import_id IS NULL AND s.import_id IS NULL AND t.start_time<=c.end_time AND t.end_time>c.start_time)
                        OR (c.import_id IS NOT NULL AND s.import_id=c.import_id)))
                    ORDER BY c.start_time DESC,c.id DESC LIMIT 1
                    """, arguments: StatementArguments(ids)) else { continue }
                let conversationID: Int64 = conversation["id"]
                let inConversation = Set(try turns(db, conversationID: conversationID).map(\.id))
                let sampleTurns = group.filter { inConversation.contains($0.id) }
                guard let longest = sampleTurns.max(by: { ($0.seconds, -$0.start, -$0.id) < ($1.seconds, -$1.start, -$1.id) }),
                      let path = try String.fetchOne(db, sql: "SELECT audio_path FROM segment WHERE id=?", arguments: [longest.segmentID]) else { continue }
                let clip = SpeakerClip(segmentID: longest.segmentID, audioPath: path, start: longest.start, end: min(longest.end, longest.start + 8_000))
                let text = try String.fetchAll(db, sql: """
                    SELECT text FROM transcript_chunk WHERE segment_id=? AND CAST(round(start_time*1000) AS INTEGER)<? AND CAST(round(end_time*1000) AS INTEGER)>?
                    ORDER BY start_time,id
                    """, arguments: [clip.segmentID, clip.end, clip.start]).joined(separator: " ")
                let isSelf: Bool = person["is_self"]
                // Only the sampled batch voice is explicit evidence. Other cluster members
                // remain eligible for automatic matching, exactly as from a transcript label.
                let sampled = group.filter { $0.key == longest.key }
                // VM2: the voice's other batches that clearly sound like this person are answered by the same "Yes".
                // For an unsure automatic match, that is the voice's unnamed batches, so one answer settles it all.
                // Release review M1: only the heard clip becomes the owner's tag; these are named only as automatic
                // matches at the automatic bar (`carryVoiceAnswer`).
                // Codex review: the same cluster guard as the unnamed path, so a voice the owner named as someone
                // else, put under a disposition, or answered "Not this person" for is never widened into.
                let others = candidate.unknown ? group.filter { $0.key != longest.key }
                    : Array(Set(group.compactMap(\.cluster))).compactMap { clusters[$0] }.filter { members in
                        !members.contains { $0.suppressedProfileID != nil || $0.suppressionOwned || rejected.contains($0.id)
                            || ($0.assignment == .owner && $0.personID != nil && $0.personID != personID) }
                    }.flatMap { $0 }
                let alsoNames = try clearBatches(db, of: others, sampled: sampled, personID: personID, profiles: profiles)
                var speaker = ConversationSpeaker(number: 0, turnIDs: sampled.map(\.id), personID: candidate.unknown ? nil : personID,
                                                  personName: candidate.unknown ? nil : (isSelf ? "Me" : person["name"]),
                                                  isOwner: !candidate.unknown && isSelf, assignment: candidate.unknown ? .none : .auto,
                                                  confidence: candidate.score, seconds: sampled.reduce(0) { $0 + $1.seconds }, firstStart: sampled[0].start,
                                                  clusters: Array(Set(group.compactMap(\.cluster))).sorted())
                speaker.alsoNames = alsoNames
                result.append(VoiceCheck(speaker: speaker, clip: clip, text: text, at: longest.start,
                                         conversationID: conversationID, conversationTitle: conversation["title"]))
            }
            return Array(result.sorted { ($0.confidence, $0.at, -$0.id) > ($1.confidence, $1.at, -$1.id) }.prefix(max(0, limit)))
        }
    }

    typealias SuggestionCandidate = (turns: [Turn], score: Double, unknown: Bool)
    /// The person's questions before any clip or conversation is looked up: unsure automatic matches and unnamed voices
    /// that sound like them. VT1: a question a confirmation itself raised (`settled`) is not asked.
    func suggestionCandidates(_ db: Database, personID: Int64, profiles: [Profile]? = nil, all: [Turn]? = nil,
                              clusters: [Int64: [Turn]]? = nil, rejected: Set<Int64>? = nil) throws -> [SuggestionCandidate] {
        var profiles = profiles ?? [], all = all ?? [], rejected = rejected ?? []
        if profiles.isEmpty { profiles = try self.profiles(db) }
        if all.isEmpty { all = try Row.fetchAll(db, sql: "SELECT * FROM speaker_turn ORDER BY start_time,id").map(Turn.init(row:)) }
        let clusters = clusters ?? Dictionary(grouping: all.filter { $0.cluster != nil && !$0.mixedClip }, by: { $0.cluster! })
        if rejected.isEmpty { rejected = Set(try Int64.fetchAll(db, sql: "SELECT turn_id FROM voice_rejection WHERE person_id=?", arguments: [personID])) }
        let target = profiles.first { $0.personID == personID }?.centroid
        var candidates: [SuggestionCandidate] = []
        let auto = all.filter { $0.personID == personID && $0.assignment == .auto && !$0.mixedClip && $0.suppressedProfileID == nil }
        // VM2: a voice the owner already confirmed is answered. Its other automatic batches keep the name
        // without asking the same question again for each batch.
        let answered = Set(all.filter { $0.assignment == .owner && $0.personID == personID }.compactMap(\.cluster))
        // An answer reaches the whole cluster, so ask about it only once.
        var seen = Set<Int64>()
        var unsureBatches: [Int64: [[Turn]]] = [:]
        // VM3: an established voice is sure from its own learned line (`sureLine`), not only from 0.75.
        // VM4: and a clear lead over every other voice it could be (`Sureness`).
        let sureness = try sureness(db, personID: personID, target: target, profiles: profiles)
        for batch in Dictionary(grouping: auto, by: \.key).values.sorted(by: { $0[0].id < $1[0].id }) {
            // VM2: a match is as sure as the evidence that made it: the batch voice as a whole, which is what the
            // matcher scored. The weakest short turn ("yeah") used to make almost every batch look unsure.
            let confidence = Self.batchScore(batch, target: target)
            guard confidence >= VoiceChecks.unsure.lowerBound, !sureness.isSure(batch, score: confidence),
                  batch.allSatisfy({ !$0.mixedClip && $0.suppressedProfileID == nil && !rejected.contains($0.id) }) else { continue }
            if let id = batch.first?.cluster {
                guard !answered.contains(id) else { continue }
                unsureBatches[id, default: []].append(batch)
            } else {
                candidates.append((batch, confidence, false))
            }
        }
        for (id, batches) in unsureBatches.sorted(by: { $0.key < $1.key }) {
            seen.insert(id)
            candidates.append((batches.flatMap { $0 }, batches.map { Self.batchScore($0, target: target) }.min() ?? 0, false))
        }
        if let target {
            for (cluster, members) in clusters where !seen.contains(cluster) {
                // VOICE2: a cluster's unnamed batch voices, also when other batches of it carry this person's name.
                // Naming one batch used to hide every leftover that did not auto-match, so it was never asked again.
                // A cluster the owner named as someone else is that person's voice, and one they answered
                // "Not this person" for (a rejection reaches one batch) stays answered: neither is asked here.
                guard !members.contains(where: { $0.suppressedProfileID != nil || $0.suppressionOwned || rejected.contains($0.id)
                        || ($0.assignment == .owner && $0.personID != nil && $0.personID != personID) }) else { continue }
                var group = members.filter { $0.personID == nil && !$0.trainingBlocked }
                if answered.contains(cluster) {
                    // Release review M1: a "Yes" for this voice owner-tags only the heard clip, and names its other
                    // batches only at the automatic bar. The batches that answer reached (the same bar `alsoNames`
                    // uses) stay answered, unnamed, so the voice is not asked again and again; one it did not
                    // clearly reach is still asked (VOICE2).
                    let covered = Set(try clearBatches(db, of: group, sampled: members.filter { $0.assignment == .owner && $0.personID == personID },
                                                       personID: personID, profiles: profiles))
                    group.removeAll { covered.contains($0.id) }
                }
                guard !group.isEmpty, !VoiceQuality.isUnstable(group.compactMap(\.embedding)),
                      let centroid = Self.centroid(group) else { continue }
                let score = VoiceMath.cosine(centroid, target)
                guard score >= tuning.clusterThreshold else { continue }
                // VM4: an established voice is not asked about batches under the naming bar. They stay in unknown voices
                // rather than refilling "Is this you?" after every Confirm All.
                // Bugbot: leftovers of a voice the owner already tagged as this person leave the unknown voices list,
                // so they are still asked here (VOICE2), or they would have no way onto the person. Leftovers of an
                // automatically named voice stay in unknown voices.
                guard !sureness.established || answered.contains(cluster) || score >= tuning.matchThreshold else { continue }
                // Use the matcher's existing threshold, margin, rejections, negatives and competing NP1 profiles.
                let clusterIDs = group.map(\.id)
                let rejectedPeople = Set(try Int64.fetchAll(db, sql: "SELECT person_id FROM voice_rejection WHERE turn_id IN (\(clusterIDs.map { _ in "?" }.joined(separator: ",")))", arguments: StatementArguments(clusterIDs)))
                let scores = profiles.compactMap { profile -> (Int64?, Float)? in
                    guard profile.personID.map({ !rejectedPeople.contains($0) }) ?? true,
                          let center = profile.centroid else { return nil }
                    let value = VoiceMath.cosine(centroid, center)
                    guard !profile.negatives.contains(where: { VoiceMath.cosine(centroid, $0) >= value }) else { return nil }
                    return (profile.personID, value)
                }.sorted { $0.1 > $1.1 }
                if let best = scores.first, best.0 == personID, best.1 >= tuning.matchThreshold,
                   best.1 - (scores.dropFirst().first?.1 ?? -1) >= tuning.matchMargin { continue }
                candidates.append((group, Double(score), true))
            }
        }
        let settled = try settledTurns(db, personID: personID)
        guard !settled.isEmpty else { return candidates }
        return candidates.filter { candidate in !candidate.turns.allSatisfy { settled.contains($0.id) } }
    }

    /// VT1: a confirmation teaches the person's voice. Borderline questions about old audio raised by its
    /// rematch are settled with it: automatic matches count as sure, and unnamed voices stay in unknown voices.
    /// Questions about new recordings are asked as before.
    static func settledKey(_ personID: Int64) -> String { "voice.settled.\(personID)" }
    /// Bounds the stored list; the oldest settled turns go first.
    static let maxSettledTurns = 20_000
    func settledTurns(_ db: Database, personID: Int64) throws -> Set<Int64> {
        guard let value = try String.fetchOne(db, sql: "SELECT value FROM setting WHERE key=?", arguments: [Self.settledKey(personID)]),
              let ids = try? JSONDecoder().decode([Int64].self, from: Data(value.utf8)) else { return [] }
        return Set(ids)
    }
    /// Runs a confirmation of `personID`'s voice and settles the questions it raised. Inside the caller's Undo capture,
    /// so Undo puts the settled list back with the rest of the edit (`VoiceReviewUndo` captures `voice.settled.*`).
    func settlingNewQuestions<T>(_ db: Database, personID: Int64, _ edit: () throws -> T) throws -> T {
        let asked = Set(try suggestionCandidates(db, personID: personID).flatMap { $0.turns.map(\.id) })
        let result = try edit()
        let raised = try suggestionCandidates(db, personID: personID)
            .filter { candidate in candidate.turns.allSatisfy { !asked.contains($0.id) } }
            .flatMap { $0.turns.map(\.id) }
        guard !raised.isEmpty else { return result }
        let settled = try settledTurns(db, personID: personID).union(raised)
        let kept = Array(settled.sorted().suffix(Self.maxSettledTurns))
        let json = String(decoding: try JSONEncoder().encode(kept), as: UTF8.self)
        try db.execute(sql: "INSERT INTO setting(key,value) VALUES(?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value",
                       arguments: [Self.settledKey(personID), json])
        return result
    }

    /// How sure an automatic match is: the batch voice's own centroid against the person's profile (the score the
    /// matcher decided on), or the weakest turn's stored confidence when that is higher. So a batch is never less
    /// sure than before VM2, only surer when the voice as a whole clearly is the person.
    static func batchScore(_ batch: [Turn], target: [Float]?) -> Double {
        let weakest = batch.compactMap(\.confidence).min() ?? 0
        guard let target, let centroid = Self.centroid(batch) else { return weakest }
        return max(weakest, Double(VoiceMath.cosine(centroid, target)))
    }

    /// VM2: of a library voice's other unnamed batch voices, the ones one "Yes, this is them" answers: each
    /// batch voice on its own reaches the in-conversation bar (`clusterThreshold`, Issue 150) for the person and beats
    /// every other profile by `matchMargin`, with the carry-over guards (rejections, counter-examples, mixed or
    /// training-blocked audio, a diarizer batch that already holds the person under another label). They are cluster
    /// members (0.7 to the voice), so this is the same voice the owner answered for. Release review M1: answering is not
    /// naming. A Confirm names each of them only as an automatic match at the automatic bar (`carryVoiceAnswer`).
    private func clearBatches(_ db: Database, of turns: [Turn], sampled: [Turn], personID: Int64, profiles: [Profile]) throws -> [Int64] {
        let open = turns.filter { !$0.mixedClip && !$0.trainingBlocked && $0.suppressedProfileID == nil && !$0.suppressionOwned && $0.personID == nil }
        var scored: [(turns: [Turn], score: Float)] = []
        for batch in Dictionary(grouping: open, by: \.key).values {
            guard let centroid = Self.centroid(batch) else { continue }
            let ids = batch.map(\.id)
            let rejected = Set(try Int64.fetchAll(db, sql: "SELECT DISTINCT person_id FROM voice_rejection WHERE turn_id IN (\(ids.map { _ in "?" }.joined(separator: ",")))",
                                                  arguments: StatementArguments(ids)))
            guard !rejected.contains(personID) else { continue }
            let scores = profiles.compactMap { profile -> (Int64?, Float)? in
                guard profile.personID.map({ !rejected.contains($0) }) ?? true, let center = profile.centroid else { return nil }
                let value = VoiceMath.cosine(centroid, center)
                guard !profile.negatives.contains(where: { VoiceMath.cosine(centroid, $0) >= value }) else { return nil }
                return (profile.personID, value)
            }.sorted { $0.1 > $1.1 }
            guard let best = scores.first, best.0 == personID, best.1 >= tuning.clusterThreshold,
                  best.1 - (scores.dropFirst().first?.1 ?? -1) >= tuning.matchMargin else { continue }
            scored.append((batch, best.1))
        }
        // One diarizer pass names different people under different labels: never two labels of one pass, and never
        // a label beside the one the person already has there.
        struct Pass: Hashable { let segmentID: Int64; let start: Int64 }
        var claimed: [Pass: String] = [:]
        for turn in sampled { claimed[Pass(segmentID: turn.segmentID, start: turn.batchStart)] = turn.label }
        var result: [Int64] = []
        for candidate in scored.sorted(by: { ($0.score, -$0.turns[0].id) > ($1.score, -$1.turns[0].id) }) {
            let first = candidate.turns[0], pass = Pass(segmentID: first.segmentID, start: first.batchStart)
            if let label = claimed[pass], label != first.label { continue }
            let named = try String.fetchAll(db, sql: "SELECT DISTINCT batch_label FROM speaker_turn WHERE segment_id=? AND batch_start=? AND person_id=?",
                                            arguments: [pass.segmentID, pass.start, personID])
            guard named.allSatisfy({ $0 == first.label }) else { continue }
            claimed[pass] = first.label
            result.append(contentsOf: candidate.turns.map(\.id))
        }
        return result.sorted()
    }

    /// VM3: the score at which an automatic match of this person is sure, so it is neither asked nor shown as "Name?".
    /// `VoiceLabels.sureAt` (0.75) until the person is established: the owner confirmed their voice in
    /// `establishedVoices` batch voices, and voices known not to be them come from at least `minImpostorSources`
    /// sources (each other person with a voice, and the person's own "Not them" answers count as one). Then the line
    /// sits `impostorGap` above the closest of those voices to the person's profile, between `sureFloor` and 0.75.
    /// This avoids asking about clear matches below a fixed 0.75 while letting a close "Not them" raise the line.
    /// Only profile samples are read (bounded by `maxSamples` per person, no scan of the turn history): other people's
    /// learned voices by batch voice, and this person's counter-examples (one per "Not them" answer).
    func sureLine(_ db: Database, personID: Int64, target: [Float]?) throws -> Double {
        guard let target, try isEstablished(db, personID: personID) else { return VoiceLabels.sureAt }
        var scores: [Float] = [], sources = 0
        let negatives = try Row.fetchAll(db, sql: Self.eligibleSamplesSQL + " AND p.person_id=? AND v.kind='negative'", arguments: [personID])
        if !negatives.isEmpty { sources += 1 }
        scores += negatives.map { VoiceMath.cosine(VoiceMath.decode($0["embedding"]), target) }
        // Other people's learned voices, one centroid per batch voice (a sample without a turn stands alone).
        // Codex review: only samples that still count as the other person's evidence (the same eligibility `profiles` uses).
        let others = try Row.fetchAll(db, sql: """
            SELECT p.person_id AS person, COALESCE(t.segment_id || ':' || t.batch_start || ':' || t.batch_label, 'v' || e.id) AS voice,
                   e.embedding AS embedding, e.weight AS weight
            FROM (\(Self.eligibleSamplesSQL)) e JOIN voice_profile p ON p.id=e.profile_id JOIN person o ON o.id=p.person_id
            LEFT JOIN speaker_turn t ON t.id=e.turn_id
            WHERE p.person_id<>? AND o.kind IS NOT 'pet' AND e.kind<>'negative'
            """, arguments: [personID])
        sources += Set(others.map { $0["person"] as Int64 }).count
        for voice in Dictionary(grouping: others, by: { $0["voice"] as String }).values {
            if let centroid = VoiceMath.centroid(voice.map { (VoiceMath.decode($0["embedding"]), Float(max($0["weight"] as Double, 0.01))) }) {
                scores.append(VoiceMath.cosine(centroid, target))
            }
        }
        guard sources >= tuning.minImpostorSources, let closest = scores.max() else { return VoiceLabels.sureAt }
        return min(VoiceLabels.sureAt, max(tuning.sureFloor, Double(closest + tuning.impostorGap)))
    }

    /// VM3: the owner confirmed this person's voice in at least `establishedVoices` batch voices.
    func isEstablished(_ db: Database, personID: Int64) throws -> Bool {
        let confirmed = try Int.fetchOne(db, sql: """
            SELECT COUNT(*) FROM (SELECT DISTINCT segment_id,batch_start,batch_label FROM speaker_turn
              WHERE person_id=? AND assignment='owner' AND owner_confirmed=1 AND mixed_clip=0)
            """, arguments: [personID]) ?? 0
        return confirmed >= tuning.establishedVoices
    }

    /// VM4: an automatic match of a person is sure in two cases.
    /// - At or over the person's learned line (`sureLine`).
    /// - For an established person, the matched batch reaches `matchThreshold` and leads every other candidate
    ///   by `sureMargin`, including background profiles and "Not them" counter-examples.
    /// `sureLine` can rise to 0.75 after one close counter-example. Judging the lead per batch voice avoids
    /// asking about clear recordings just because another batch is ambiguous.
    struct Sureness {
        var line: Double
        /// The owner confirmed the person's voice in `establishedVoices` batch voices.
        var established: Bool
        /// Established, with voices known not to be the person from at least `minImpostorSources` sources (release
        /// review #522: with no other voice to compare against, every match over 0.6 would have looked sure).
        var leads: Bool
        var floor: Double
        var margin: Double
        var target: [Float]?
        /// Every other voice the person's batch could be.
        var others: [[Float]]
        func isSure(_ batch: [Turn], score: Double) -> Bool {
            if score >= line { return true }
            guard leads, let target, let centroid = SpeakerStore.centroid(batch) else { return false }
            // Release review #522: the batch voice as it sounds now, not a stored confidence from an older profile.
            let current = Double(VoiceMath.cosine(centroid, target))
            guard current >= floor else { return false }
            let closest = others.map { Double(VoiceMath.cosine(centroid, $0)) }.max() ?? -1
            return current - closest >= margin
        }
    }
    func sureness(_ db: Database, personID: Int64, target: [Float]?, profiles: [Profile]) throws -> Sureness {
        let otherPeople = Set(profiles.filter { $0.personID != nil && $0.personID != personID && $0.centroid != nil }.compactMap(\.personID))
        let negatives = profiles.filter { $0.personID == personID }.flatMap(\.negatives)
        let sources = otherPeople.count + (negatives.isEmpty ? 0 : 1)
        var established = false
        if target != nil { established = try isEstablished(db, personID: personID) }
        let others = profiles.filter { $0.personID != personID }.compactMap(\.centroid) + negatives
        let line = try sureLine(db, personID: personID, target: target)
        return Sureness(line: line, established: established, leads: established && sources >= tuning.minImpostorSources, floor: Double(tuning.matchThreshold),
                        margin: Double(tuning.sureMargin), target: target, others: others)
    }

    /// VM2: how sure a conversation's automatic name is, by the voice page's rule, so a recap shows "Name?" exactly
    /// when the voice page would ask. A voice the owner confirmed as the person is sure; otherwise each batch voice is
    /// judged as a whole (`batchScore`). Profiles and confirmed voices load once per `speakers` call, and only when
    /// some name is unsure by its weakest turn.
    struct AutoSureness {
        private var profiles: [Profile]?
        private var answered: [Int64: Set<Int64>] = [:]
        private var lines: [Int64: Sureness] = [:]
        private var settled: [Int64: Set<Int64>] = [:]
        /// One batch voice's sureness, so a long conversation marks only its unsure stretches.
        struct Batch { let key: Turn.Key; let score: Double; let seconds: Double }
        mutating func batches(_ db: Database, store: SpeakerStore, turns: [Turn], personID: Int64, weakest: Double) throws -> [Batch] {
            if answered[personID] == nil {
                answered[personID] = Set(try Int64.fetchAll(db, sql: """
                    SELECT DISTINCT voice_cluster FROM speaker_turn WHERE assignment='owner' AND person_id=? AND voice_cluster IS NOT NULL
                    """, arguments: [personID]))
            }
            let confirmed = answered[personID] ?? []
            if settled[personID] == nil { settled[personID] = try store.settledTurns(db, personID: personID) }
            let settledTurns = settled[personID] ?? []
            // Each batch voice on its own (Codex review): one confirmed cluster never vouches for another one's batches.
            let batches = Dictionary(grouping: turns.filter { !$0.mixedClip }, by: \.key).values
            var scores: [Batch] = []
            for batch in batches {
                let seconds = batch.reduce(0) { $0 + $1.seconds }
                // VT1: a question a confirmation settled is sure, as on the voice page.
                if batch.contains(where: { turn in turn.cluster.map(confirmed.contains) ?? false })
                    || (!settledTurns.isEmpty && batch.allSatisfy { settledTurns.contains($0.id) }) {
                    scores.append(Batch(key: batch[0].key, score: max(batch.compactMap(\.confidence).min() ?? weakest, VoiceLabels.sureAt), seconds: seconds))
                    continue
                }
                if profiles == nil { profiles = try store.profiles(db) }
                let target = profiles?.first { $0.personID == personID }?.centroid
                let sureness = try lines[personID] ?? store.sureness(db, personID: personID, target: target, profiles: profiles ?? [])
                lines[personID] = sureness
                let score = SpeakerStore.batchScore(batch, target: target)
                // VM3, VM4: sure by the same rule the voice page asks with.
                scores.append(Batch(key: batch[0].key, score: sureness.isSure(batch, score: score) ? max(score, VoiceLabels.sureAt) : score, seconds: seconds))
            }
            return scores
        }
    }
}
