import Foundation
import GRDB

/// MX1: the diarizer sometimes puts the wearer and background audio in one batch voice. `VoiceQuality.nonPersonLabels`
/// sets that voice aside because it is not one person. Its turns stay unnamed unless they can be matched individually.
///
/// Each clean turn is judged on its own fingerprint: a turn long enough to carry one, not talked over, that clearly
/// matches one named person (`mixedTurnThreshold`, stricter than a whole voice's bar, with a clear lead and no closer
/// counter-example) is named after that person. Everything else stays mixed.
///
/// What it never does:
/// - train anyone: a named turn keeps `training_blocked`, so TV in the same voice can never reach a profile;
/// - name a turn after a not-a-person profile, or give one set-aside voice two people (then none of it is named);
/// - touch a batch the owner marked "Mixed voices" (#608), or any turn they tagged or set aside.
///
/// Keep the owner's explicit labels even if later diarization assigns a different speaker.
extension SpeakerStore {
    /// Names the clear single-person turns among the mixed turns of `batch` (one diarizer pass). `nonPerson` are the
    /// labels `VoiceQuality.nonPersonLabels` set aside. Answers the ids it named.
    @discardableResult
    func nameClearTurnsInMixedVoices(_ db: Database, batch: [Turn], nonPerson: Set<String>, profiles: [Profile]) throws -> [Int64] {
        guard !nonPerson.isEmpty, !batch.contains(where: \.ownerMarkedMixed),
              profiles.contains(where: { $0.personID != nil && $0.centroid != nil }) else { return [] }
        let spans = batch.map { (label: $0.label, start: $0.start, end: $0.end) }
        var hits: [String: [(turn: Turn, person: Int64, score: Float)]] = [:]
        let manual = try namingOff(db)
        for (index, turn) in batch.enumerated()
        where nonPerson.contains(turn.label) && turn.mixedClip && turn.personID == nil && turn.suppressedProfileID == nil
            && !turn.suppressionOwned && turn.end - turn.start >= tuning.mixedTurnMinMilliseconds
            && !VoiceQuality.isOverlapped(index, in: spans) {
            guard let vector = turn.embedding else { continue }
            let rejected = Set(try Int64.fetchAll(db, sql: "SELECT person_id FROM voice_rejection WHERE turn_id=?", arguments: [turn.id]))
            var scores: [(profile: Profile, score: Float)] = []
            for profile in profiles where profile.personID.map({ !rejected.contains($0) }) ?? true {
                guard let target = profile.centroid else { continue }
                let score = VoiceMath.cosine(vector, target)
                if let negative = profile.negatives.map({ VoiceMath.cosine(vector, $0) }).max(), negative >= score { continue }
                scores.append((profile, score))
            }
            scores.sort { $0.score > $1.score }
            guard let best = scores.first, let person = best.profile.personID, best.score >= tuning.mixedTurnThreshold,
                  best.score - (scores.dropFirst().first?.score ?? -1) >= tuning.mixedTurnMargin,
                  !manual.contains(person) else { continue }  // NA1: still competes, never named here
            hits[turn.label, default: []].append((turn, person, best.score))
        }
        var named: [Int64] = []
        for found in hits.values where Set(found.map(\.person)).count == 1 {
            for hit in found {
                try db.execute(sql: """
                    UPDATE speaker_turn SET mixed_clip=0,training_blocked=1,person_id=?,assignment='auto',owner_confirmed=0,confidence=?,voice_cluster=NULL
                    WHERE id=?
                    """, arguments: [hit.person, Double(hit.score), hit.turn.id])
                named.append(hit.turn.id)
            }
        }
        return named
    }

    static let clearTurnsInMixedVoicesRepairKey = "mx1.clearTurnsInMixedVoicesRepaired"

    /// MX1 repair, once, for audio diarized before it: the same judgment over every stored batch that still has
    /// automatic mixed turns (never one the owner marked mixed), with today's profiles. Lines update through
    /// `VoiceFill`; recaps change only by Redo, as with RS1.
    func repairClearTurnsInMixedVoicesOnce(_ db: Database) throws {
        guard try String.fetchOne(db, sql: "SELECT value FROM setting WHERE key=?", arguments: [Self.clearTurnsInMixedVoicesRepairKey]) == nil else { return }
        let profiles = try profiles(db)
        let people = VoiceQuality.KnownVoices(profiles: profiles, tuning: tuning)
        let keys = try Row.fetchAll(db, sql: """
            SELECT DISTINCT segment_id,batch_start FROM speaker_turn WHERE mixed_clip=1 AND mixed_original IS NULL
            AND person_id IS NULL AND suppressed_profile_id IS NULL AND end_time-start_time>=?
            """, arguments: [tuning.mixedTurnMinMilliseconds]).map { (segment: $0["segment_id"] as Int64, batch: $0["batch_start"] as Int64) }
        var segments = Set<Int64>()
        for key in keys {
            let batch = try Row.fetchAll(db, sql: "SELECT * FROM speaker_turn WHERE segment_id=? AND batch_start=? ORDER BY start_time,id",
                                         arguments: [key.segment, key.batch]).map(Turn.init(row:))
            let nonPerson = VoiceQuality.nonPersonLabels(batch, people: people)
            if try !nameClearTurnsInMixedVoices(db, batch: batch, nonPerson: nonPerson, profiles: profiles).isEmpty { segments.insert(key.segment) }
        }
        for segment in segments.sorted() { try VoiceFill.refresh(db, speakers: self, segmentID: segment) }
        try db.execute(sql: "INSERT INTO setting(key,value) VALUES(?,'on')", arguments: [Self.clearTurnsInMixedVoicesRepairKey])
    }
}
