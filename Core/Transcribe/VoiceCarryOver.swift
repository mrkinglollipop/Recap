import Foundation
import GRDB

/// Issue 150: one person whose voice the library split into several "Voice N" clusters (library clustering needs 0.7)
/// is still one person inside a conversation, where DZ1's in-conversation bar is `clusterThreshold` (0.5).
///
/// When the owner tags a voice as a person, every other unnamed speaker of that same conversation is scored against
/// the person's updated profile with its unit centroid. A unit is named `auto` when it reaches `clusterThreshold`
/// and beats every other profile by `matchMargin`. It is never named when:
/// - the owner rejected that person for any of its turns, or a counter-example of the person sits at least as close;
/// - its audio is mixed, training-blocked, or under a "not a person" / dismissed profile;
/// - it shares a diarizer batch with that person under another label (the diarizer said they are different people),
///   wherever that batch's other turns fall (a conversation boundary can cut a batch).
///
/// The rule is derived from current rows only (no extra column). The library-wide `rematch` keeps its own 0.6 per-turn
/// gate and clears auto names that fail it, so it re-derives this, for every person the owner tagged there, in any
/// conversation whose auto names it just cleared (see `rematch`). Carried turns are `auto` assignments, so they never
/// become `tagged` samples. Each carried turn's confidence is its own cosine against the person's profile (the unit
/// centroid only decides the name), so only a turn that is strong evidence by itself (0.75 or above) can feed
/// `owner_auto` evidence.
extension SpeakerStore {
    /// Why a conversation speaker unit is (or is not) named. Read-only: computed from the current rows.
    struct SpeakerUnitDiagnostic: Equatable {
        enum Outcome: String, Equatable {
            /// Named by the owner's tag.
            case tagged
            /// Named by an automatic match (library rematch or conversation carry-over).
            case matched
            /// Below `clusterThreshold`, so not named even after a tag of that person in this conversation.
            case belowThreshold
            /// Between `clusterThreshold` and `matchThreshold`: named only after the owner tags that person in this conversation.
            case belowMatchThreshold
            /// The best profile does not lead the next by `matchMargin`.
            case margin
            /// The unit centroid passed the library match, but every turn failed the per-turn 0.6 gate.
            case perTurnGate
            /// The owner said this voice is not the best-scoring person.
            case rejected
            /// A counter-example of the best-scoring person sits at least as close.
            case counterExample
            /// The diarizer separated this voice from the best-scoring person in a shared batch.
            case sharedBatch
            /// Mixed or training-blocked audio, or a dismissed voice.
            case mixed
            /// Marked as not a person (TV, voice assistant, ...).
            case notAPerson
            /// No voice profile to compare with, or no usable embedding.
            case noProfile
        }
        struct Score: Equatable { let personID: Int64?; let name: String; let score: Double }
        let number: Int
        let label: String
        let clusters: [Int64]
        let turnIDs: [Int64]
        /// The best two profiles by unit-centroid cosine (rejected profiles included, so the readout shows them).
        let top: [Score]
        let outcome: Outcome
        var text: String {
            let scores = top.map { "\($0.name) \(String(format: "%.2f", $0.score))" }.joined(separator: ", ")
            return "\(label) [clusters \(clusters.map(String.init).joined(separator: ","))] \(scores.isEmpty ? "no scores" : scores): \(outcome.rawValue)"
        }
    }

    private struct UnitScore {
        let profile: Profile
        let score: Float
        let rejected: Bool
        let counterExample: Bool
    }

    /// Unit centroid against every profile, best first. `rejected` marks the people the owner said no to for these turns.
    private func unitScores(_ centroid: [Float], profiles: [Profile], rejected: Set<Int64>) -> [UnitScore] {
        profiles.compactMap { profile -> UnitScore? in
            guard let target = profile.centroid else { return nil }
            let score = VoiceMath.cosine(centroid, target)
            let counter = profile.negatives.contains { VoiceMath.cosine(centroid, $0) >= score }
            return UnitScore(profile: profile, score: score, rejected: profile.personID.map(rejected.contains) ?? false, counterExample: counter)
        }.sorted { $0.score > $1.score }
    }

    /// One diarizer pass over one segment: its labels are different people.
    private struct Batch: Hashable { let segmentID: Int64; let start: Int64 }
    private static func batch(_ turn: Turn) -> Batch { Batch(segmentID: turn.segmentID, start: turn.batchStart) }

    /// The labels under which `personID` is named in these batches, from every turn of each batch, including turns
    /// outside the conversation's span.
    private func namedKeys(_ db: Database, personID: Int64, batches: Set<Batch>) throws -> Set<Turn.Key> {
        var keys = Set<Turn.Key>()
        for batch in batches {
            for row in try Row.fetchAll(db, sql: "SELECT DISTINCT batch_label FROM speaker_turn WHERE segment_id=? AND batch_start=? AND person_id=?",
                                        arguments: [batch.segmentID, batch.start, personID]) {
                keys.insert(Turn.Key(segmentID: batch.segmentID, batchStart: batch.start, label: row["batch_label"]))
            }
        }
        return keys
    }

    /// Turns of a unit that may carry a person's name: clean, trainable, not under a voice disposition.
    private static func nameable(_ turn: Turn) -> Bool {
        !turn.mixedClip && !turn.trainingBlocked && turn.suppressedProfileID == nil && !turn.suppressionOwned && turn.personID == nil
    }

    private func rejectedPeople(_ db: Database, turnIDs: [Int64]) throws -> Set<Int64> {
        guard !turnIDs.isEmpty else { return [] }
        return Set(try Int64.fetchAll(db, sql: "SELECT DISTINCT person_id FROM voice_rejection WHERE turn_id IN (\(turnIDs.map { _ in "?" }.joined(separator: ",")))",
                                      arguments: StatementArguments(turnIDs)))
    }

    /// The open conversations whose span (pendant lane) or import holds any of these turns.
    func conversationIDs(_ db: Database, turnIDs: [Int64]) throws -> Set<Int64> {
        var result = Set<Int64>()
        let ids = Array(Set(turnIDs))
        for start in stride(from: 0, to: ids.count, by: 500) {
            for turn in try turns(db, ids: Array(ids[start..<min(start + 500, ids.count)])) {
                result.formUnion(try Int64.fetchAll(db, sql: """
                    SELECT c.id FROM conversation c JOIN segment s ON s.id=?
                    WHERE c.state!='merged' AND ((c.import_id IS NULL AND s.import_id IS NULL AND c.start_time<? AND c.end_time>=?)
                      OR (c.import_id IS NOT NULL AND c.import_id=s.import_id))
                    """, arguments: [turn.segmentID, turn.end, turn.start]))
            }
        }
        return result
    }

    /// After the owner tags `turnIDs` as a person: name that person's other unnamed voices in the same conversations.
    func carryTag(_ db: Database, turnIDs: [Int64], personID: Int64) throws {
        for conversation in try conversationIDs(db, turnIDs: turnIDs).sorted() {
            try carryTag(db, conversationID: conversation, personID: personID)
        }
    }

    /// Names, in one conversation, the unnamed speaker units that pass the in-conversation bar for a person the owner
    /// tagged in it. Nothing happens unless the conversation holds an owner tag of that person.
    func carryTag(_ db: Database, conversationID: Int64, personID: Int64) throws {
        guard try !ProfileStore.isPet(db, personID) else { return }  // PRF1: a pet has no voice to carry
        let turns = try turns(db, conversationID: conversationID)
        // Codex review of #761: a line tag (`training_blocked`, "This line only") is not evidence to name other voices.
        guard turns.contains(where: { $0.personID == personID && $0.assignment == .owner && !$0.trainingBlocked }) else { return }
        var units: [[Turn]] = []
        for speaker in try speakers(db, turns: turns) where speaker.personID == nil && speaker.nonPersonReason == nil && !speaker.namingDismissed {
            let ids = Set(speaker.turnIDs)
            units.append(turns.filter { ids.contains($0.id) && Self.nameable($0) })
        }
        try carry(db, units: units, personID: personID, threshold: tuning.clusterThreshold, profiles: try profiles(db))
    }

    /// VOICE2: one library voice ("Voice N") is one person. After the owner tags any of its batch voices as a person, its
    /// other unnamed batch voices take that name when their batch centroid is a clear library match for the person:
    /// `matchThreshold` (0.6) with the `matchMargin` lead, the same bar `match` applies to a batch, plus every
    /// carry-over guard (rejections, counter-examples, shared batches). Only `match`'s per-turn 0.6 gate is not applied:
    /// cluster membership (0.7) and the batch centroid together are the evidence, and a short turn's own embedding is
    /// too noisy to veto it. This reaches every conversation, earlier ones included.
    ///
    /// Never carried: a cluster the owner tagged as two different people, one whose members do not describe one voice
    /// (`VoiceQuality.isUnstable`), or one holding a "not a person" / dismissed voice. Carried turns are `auto`, keep
    /// their own per-turn confidence (so only strong turns can train), and `rematch` re-derives them.
    /// `clusters` limits the pass (new audio); nil runs every cluster the owner tagged.
    func carryClusterTags(_ db: Database, clusters scope: Set<Int64>? = nil) throws {
        if let scope, scope.isEmpty { return }
        let rows = try Row.fetchAll(db, sql: """
            SELECT DISTINCT voice_cluster,person_id FROM speaker_turn
            WHERE assignment='owner' AND person_id IS NOT NULL AND voice_cluster IS NOT NULL AND suppressed_profile_id IS NULL
            """)
        var owners: [Int64: Set<Int64>] = [:]
        for row in rows { owners[row["voice_cluster"], default: []].insert(row["person_id"]) }
        var profiles: [Profile]?
        let pets = Set(try Int64.fetchAll(db, sql: "SELECT id FROM person WHERE kind='pet'"))
        for (cluster, people) in owners.sorted(by: { $0.key < $1.key }) where people.count == 1 && (scope?.contains(cluster) ?? true) && pets.isDisjoint(with: people) {
            let members = try Row.fetchAll(db, sql: "SELECT * FROM speaker_turn WHERE voice_cluster=? ORDER BY start_time,id", arguments: [cluster]).map(Turn.init(row:))
            guard !members.contains(where: { $0.suppressedProfileID != nil || $0.suppressionOwned }),
                  !VoiceQuality.isUnstable(members.filter { !$0.mixedClip }.compactMap(\.embedding)) else { continue }
            let open = members.filter(Self.nameable)
            guard !open.isEmpty else { continue }
            if profiles == nil { profiles = try self.profiles(db) }
            try carry(db, units: Array(Dictionary(grouping: open, by: \.key).values), personID: people.first!,
                      threshold: tuning.matchThreshold, profiles: profiles ?? [])
        }
    }

    /// Names each unit (unnamed, nameable turns of one voice) as the person when its centroid reaches `threshold`, beats
    /// every other profile by `matchMargin`, and no rejection, counter-example or shared diarizer batch says otherwise.
    private func carry(_ db: Database, units: [[Turn]], personID: Int64, threshold: Float, profiles: [Profile]) throws {
        guard let target = profiles.first(where: { $0.personID == personID })?.centroid,
              try !namingOff(db).contains(personID) else { return }  // NA1: named only by the owner's tags
        var candidates: [(turns: [Turn], score: Float)] = []
        for unit in units {
            guard !unit.isEmpty, let centroid = Self.centroid(unit) else { continue }
            let rejected = try rejectedPeople(db, turnIDs: unit.map(\.id))
            guard !rejected.contains(personID) else { continue }
            // Rejected people do not compete (as in `match`); a profile whose counter-example is closer does not either.
            let scores = unitScores(centroid, profiles: profiles, rejected: rejected).filter { !$0.rejected && !$0.counterExample }
            guard let best = scores.first, best.profile.personID == personID, best.score >= threshold,
                  best.score - (scores.dropFirst().first?.score ?? -1) >= tuning.matchMargin else { continue }
            candidates.append((unit, best.score))
        }
        guard !candidates.isEmpty else { return }
        // The diarizer's batch labels: a batch that already holds the person under one label holds someone else under
        // any other. Read from the whole batch, since a conversation boundary can leave the tagged label outside.
        var personKeys = try namedKeys(db, personID: personID, batches: Set(candidates.flatMap { $0.turns.map(Self.batch) }))
        var personBatches = Set(personKeys.map { Batch(segmentID: $0.segmentID, start: $0.batchStart) })
        // The closest voice first, so two voices of one batch never both become the same person.
        for candidate in candidates.sorted(by: { $0.score > $1.score }) {
            guard !candidate.turns.contains(where: { personBatches.contains(Self.batch($0)) && !personKeys.contains($0.key) }) else { continue }
            // The unit centroid chose the name; each turn keeps its own score, so a turn that is weak on its own never
            // reaches the 0.75 bar for automatic training or voice clips.
            for turn in candidate.turns {
                let confidence = turn.embedding.map { Double(VoiceMath.cosine($0, target)) }
                try db.execute(sql: """
                    UPDATE speaker_turn SET person_id=?,assignment='auto',owner_confirmed=0,confidence=?,suppressed_profile_id=NULL
                    WHERE id=? AND person_id IS NULL AND suppression_owned=0 AND mixed_clip=0 AND training_blocked=0
                    """, arguments: [personID, confidence, turn.id])
            }
            personKeys.formUnion(candidate.turns.map(\.key))
            personBatches.formUnion(candidate.turns.map(Self.batch))
        }
    }

    /// Release review M1: a voice-page "Yes" owner-tags only the clip the owner heard. The voice's other batches the
    /// question listed (`ConversationSpeaker.alsoNames`, and their same-span duplicates) are named like any automatic
    /// match: each batch voice on its own must reach `matchThreshold` with the `matchMargin` lead against the updated
    /// profile, with every carry-over guard, and each turn keeps its own score as confidence. They are never owner tags
    /// and run no same-conversation carry-over (`carryTag`), since the owner did not review those recaps. `rematch`
    /// re-derives them like VOICE2's cluster carry-over. Returns the turns named.
    func carryVoiceAnswer(_ db: Database, turnIDs: [Int64], personID: Int64) throws -> [Int64] {
        guard !turnIDs.isEmpty, try !ProfileStore.isPet(db, personID) else { return [] }
        var ids = Set(turnIDs)
        for turn in try turns(db, ids: turnIDs) {
            ids.formUnion(try Int64.fetchAll(db, sql: "SELECT id FROM speaker_turn WHERE segment_id=? AND start_time=? AND end_time=?",
                                             arguments: [turn.segmentID, turn.start, turn.end]))
        }
        let open = try turns(db, ids: ids.sorted()).filter(Self.nameable)
        guard !open.isEmpty else { return [] }
        try carry(db, units: Array(Dictionary(grouping: open, by: \.key).values), personID: personID,
                  threshold: tuning.matchThreshold, profiles: try profiles(db))
        let candidates = open.map(\.id)
        return try Int64.fetchAll(db, sql: "SELECT id FROM speaker_turn WHERE person_id=? AND assignment='auto' AND id IN (\(candidates.map { _ in "?" }.joined(separator: ",")))",
                                  arguments: [personID] + StatementArguments(candidates))
    }

    /// `rematch` cleared the auto names of these turns. Re-derive the carry-over in their conversations for every person
    /// the owner tagged there, not only the person each turn had: a later tag may have made someone else the best match.
    func carryTagsAgain(_ db: Database, clearedTurnIDs: [Int64]) throws {
        guard !clearedTurnIDs.isEmpty else { return }
        for conversation in try conversationIDs(db, turnIDs: clearedTurnIDs).sorted() {
            let tagged = Set(try turns(db, conversationID: conversation).filter { $0.assignment == .owner }.compactMap(\.personID))
            for personID in tagged.sorted() { try carryTag(db, conversationID: conversation, personID: personID) }
        }
    }

    // MARK: Diagnostics (read-only)

    /// One line per speaker unit of the conversation: its clusters, the best two profiles, and why it is or isn't named.
    func diagnostics(conversationID: Int64) throws -> [SpeakerUnitDiagnostic] {
        try database.queue.read { db in
            let turns = try turns(db, conversationID: conversationID)
            let profiles = try profiles(db)
            let names = Dictionary(uniqueKeysWithValues: try Row.fetchAll(db, sql: "SELECT id,name FROM person").map { ($0["id"] as Int64, $0["name"] as String) })
            let dispositions = try dispositionProfiles(db)
            return try speakers(db, turns: turns).map { speaker -> SpeakerUnitDiagnostic in
                let ids = Set(speaker.turnIDs)
                let unit = turns.filter { ids.contains($0.id) }
                let clean = unit.filter { !$0.mixedClip && !$0.trainingBlocked }
                let rejected = try rejectedPeople(db, turnIDs: speaker.turnIDs)
                let scores = Self.centroid(clean).map { unitScores($0, profiles: profiles, rejected: rejected) } ?? []
                let top = scores.prefix(2).map { score in
                    SpeakerUnitDiagnostic.Score(personID: score.profile.personID,
                        name: score.profile.personID.flatMap { names[$0] } ?? (dispositions[score.profile.id]?.reason?.tag ?? "Not a person"),
                        score: Double(score.score))
                }
                return try SpeakerUnitDiagnostic(number: speaker.number, label: speaker.displayLabel, clusters: speaker.clusters,
                                             turnIDs: speaker.turnIDs, top: top, outcome: outcome(db, speaker, unit: unit, clean: clean, scores: scores))
            }
        }
    }

    private func outcome(_ db: Database, _ speaker: ConversationSpeaker, unit: [Turn], clean: [Turn], scores: [UnitScore]) throws -> SpeakerUnitDiagnostic.Outcome {
        if speaker.nonPersonReason != nil { return .notAPerson }
        if speaker.personID != nil { return speaker.assignment == .owner ? .tagged : .matched }
        if clean.isEmpty || speaker.namingDismissed { return .mixed }
        guard let best = scores.first else { return .noProfile }
        if best.rejected { return .rejected }
        if best.counterExample { return .counterExample }
        let runnerUp = scores.dropFirst().first { !$0.rejected && !$0.counterExample }?.score ?? -1
        if best.score < tuning.clusterThreshold { return .belowThreshold }
        if best.score - runnerUp < tuning.matchMargin { return .margin }
        if let person = best.profile.personID {
            // The same whole-batch check as `carryTag`, including turns outside this conversation.
            let keys = try namedKeys(db, personID: person, batches: Set(unit.map(Self.batch)))
            let batches = Set(keys.map { Batch(segmentID: $0.segmentID, start: $0.batchStart) })
            if unit.contains(where: { batches.contains(Self.batch($0)) && !keys.contains($0.key) }) { return .sharedBatch }
        }
        if best.score < tuning.matchThreshold { return .belowMatchThreshold }
        return .perTurnGate
    }
}
