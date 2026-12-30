import Foundation
import GRDB

extension PeopleTopicsStore {
    func renamePersonForAsk(_ db: Database, id: Int64, to name: String, speakers: SpeakerStore) throws {
        try renamePerson(db, id: id, to: name, speakers: speakers)
    }

    /// Shared by People, Person and Ask. Move every sample kind without trimming or decoding it.
    /// PeopleVoiceActionState restores both profiles, exact sample bytes, rejections and turn names.
    func mergePeoplePreservingVoices(_ db: Database, keep: Int64, remove: Int64, speakers: SpeakerStore) throws {
        // PRF1: a person and a pet are never joined; the owner aligns their types first.
        try ProfileStore.requireSameKind(db, keep, remove)
        try speakers.changingLabels(db) {
            let namedTurns = try Row.fetchAll(db, sql: "SELECT id,assignment,confidence FROM speaker_turn WHERE person_id IN (?,?)", arguments: [keep, remove])
            if let removedProfile = try Int64.fetchOne(db, sql: "SELECT id FROM voice_profile WHERE person_id=?", arguments: [remove]) {
                if let keptProfile = try Int64.fetchOne(db, sql: "SELECT id FROM voice_profile WHERE person_id=?", arguments: [keep]) {
                    try db.execute(sql: "UPDATE voice_sample SET profile_id=? WHERE profile_id=?", arguments: [keptProfile, removedProfile])
                } else {
                    try db.execute(sql: "UPDATE voice_profile SET person_id=? WHERE id=?", arguments: [keep, removedProfile])
                }
            }
            try db.execute(sql: "UPDATE speaker_turn SET person_id=? WHERE person_id=?", arguments: [keep, remove])
            try speakers.remapSavedVoices(db, from: remove, to: keep)
            try db.execute(sql: "INSERT OR IGNORE INTO voice_rejection(turn_id,person_id) SELECT turn_id,? FROM voice_rejection WHERE person_id=?", arguments: [keep, remove])
            // Corrections between the two are moot once they are one person: a "not them" row or a
            // counter-example on the kept person's own turn would stop the merged voice auto-matching.
            let ownTurns = "SELECT id FROM speaker_turn WHERE person_id=?"
            try db.execute(sql: "DELETE FROM voice_rejection WHERE person_id=? AND turn_id IN (\(ownTurns))", arguments: [keep, keep])
            try db.execute(sql: "DELETE FROM voice_sample WHERE kind='negative' AND profile_id IN (SELECT id FROM voice_profile WHERE person_id=?) AND turn_id IN (\(ownTurns))", arguments: [keep, keep])
            try mergePeopleRows(db, keep: keep, remove: remove)
            // One profile instead of two near-identical ones: lines the split left unnamed can match now.
            try speakers.rematch(db)
            // A merge changes which person owns a voice, not whether already named evidence is
            // recognized. Rematching may find additional lines, but cannot unname either person's
            // prior automatic turns while the combined profile is settling.
            for turn in namedTurns {
                try db.execute(sql: "UPDATE speaker_turn SET person_id=?,assignment=?,confidence=? WHERE id=?",
                               arguments: [keep, turn["assignment"] as String, turn["confidence"] as Double?, turn["id"] as Int64])
            }
        }
    }
}

extension SpeakerStore {
    /// Transactional sibling of assign/notThem, preserving the same SpeakerTagChange semantics.
    /// Ask keeps a byte-preserving snapshot too: old samples may predate the tag being undone.
    func assignForAsk(_ db: Database, _ speaker: ConversationSpeaker, personID: Int64?, name: String?, reject: Bool) throws -> SpeakerTagChange {
        if reject {
            guard let previous = speaker.personID else { throw StoreError.unknownPerson }
            try correct(db, speaker, to: nil)
            return SpeakerTagChange(turnIDs: speaker.turnIDs, previousPersonID: previous, createdPersonID: nil, personID: previous, since: nowMilliseconds(), sampleTurnIDs: [])
        }
        let target: Int64
        if let name { target = try PeopleTopicsStore(database: database).addPerson(db, name: name) }
        else if let id = personID ?? speaker.personID { target = id }
        else { throw StoreError.unknownPerson }
        let (whole, samples) = try clusterTag(db, speaker, for: target)
        // COST1: the cluster widening is a side effect; only the conversation the owner named pays.
        if speaker.personID != nil, speaker.personID != target { try correct(db, whole, to: target, sampleTurnIDs: samples, editedTurnIDs: speaker.turnIDs) }
        else {
            try changingLabels(db, paidTurnIDs: speaker.turnIDs) {
                try tag(db, turnIDs: whole.turnIDs, as: target, samples: samples.map(Set.init))
                try rematch(db)
            }
        }
        return SpeakerTagChange(turnIDs: whole.turnIDs, previousPersonID: speaker.personID.flatMap { $0 == target ? nil : $0 }, createdPersonID: name == nil ? nil : target, personID: target, since: nowMilliseconds(), sampleTurnIDs: samples)
    }
}
