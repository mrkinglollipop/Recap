import Foundation
import GRDB

/// PT1b: what the transcript shows for one speaker, and the owner's tagging actions on top of DZ1's
/// `SpeakerStore`. Nothing here re-implements matching: tags, corrections and Forget go to
/// `tag`, `correct` and `forgetVoice`, which re-match every voice (the backfill into earlier
/// conversations happens there).
enum SpeakerLabelStyle: Equatable {
    /// "Me" or a name the owner gave or confirmed, or a confident match.
    case named
    /// An unknown voice: "Speaker 2".
    case unnamed
    /// A match below `VoiceLabels.sureAt`: "Marcus?".
    case unsure
}

enum VoiceLabels {
    /// Auto matches start at DZ1's 0.6; below this they show as "Name?" for the owner to confirm or fix.
    static let sureAt = 0.75

    static func style(_ speaker: ConversationSpeaker) -> SpeakerLabelStyle {
        guard speaker.personID != nil else { return .unnamed }
        if speaker.assignment == .auto, (speaker.confidence ?? 0) < sureAt { return .unsure }
        return .named
    }
    static func text(_ speaker: ConversationSpeaker) -> String {
        style(speaker) == .unsure ? speaker.displayLabel + "?" : speaker.displayLabel
    }

    /// Each line's speaker number: the turn of the line's own segment that overlaps it most (DZ1's rule).
    /// How far outside every turn a line may sit and still take the nearest voice.
    static let nearestGapMilliseconds: Int64 = 2_000
    static func assign(lines: [TranscriptChunk], turns: [SpeakerStore.Turn], speakers: [ConversationSpeaker]) -> [Int64: Int] {
        var number: [Int64: Int] = [:]
        for speaker in speakers { for id in speaker.turnIDs { number[id] = speaker.number } }
        return lineTurns(lines: lines, turns: turns, speakers: speakers).compactMapValues { number[$0] }
    }
    /// Each line's speaker turn, by `assign`'s rule. Per-stretch sureness reads it.
    static func lineTurns(lines: [TranscriptChunk], turns: [SpeakerStore.Turn], speakers: [ConversationSpeaker]) -> [Int64: Int64] {
        var number: [Int64: Int] = [:]
        for speaker in speakers { for id in speaker.turnIDs { number[id] = speaker.number } }
        let bySegment = Dictionary(grouping: turns, by: \.segmentID)
        var result: [Int64: Int64] = [:]
        for line in lines {
            let start = Int64((line.start * 1000).rounded()), end = Int64((line.end * 1000).rounded())
            let overlap = { (turn: SpeakerStore.Turn) in min(turn.end, end) - max(turn.start, start) }
            let candidates = (bySegment[line.segmentID] ?? []).filter { number[$0.id] != nil }
            if let best = candidates.filter({ overlap($0) > 0 }).max(by: { (overlap($0), -$0.id) < (overlap($1), -$1.id) }) {
                result[line.id] = best.id
            } else if let near = candidates.map({ ($0, -overlap($0)) }).filter({ $0.1 <= nearestGapMilliseconds })
                        .min(by: { ($0.1, $0.0.id) < ($1.1, $1.0.id) }) {
                // A line in the diarizer's gap between two turns (a few hundred milliseconds of silence or crosstalk)
                // takes the nearest voice, so it shows a speaker that can be named instead of an untappable "Unknown".
                result[line.id] = near.0.id
            }
        }
        return result
    }
    /// The speakers with their unsure lines filled in, and each line's speaker number.
    static func lineSpeakers(lines: [TranscriptChunk], turns: [SpeakerStore.Turn], speakers: [ConversationSpeaker]) -> (speakers: [ConversationSpeaker], numbers: [Int64: Int]) {
        var number: [Int64: Int] = [:]
        for speaker in speakers { for id in speaker.turnIDs { number[id] = speaker.number } }
        let turnOf = lineTurns(lines: lines, turns: turns, speakers: speakers)
        let filled = speakers.map { speaker -> ConversationSpeaker in
            var speaker = speaker
            if !speaker.unsureTurnIDs.isEmpty { speaker.unsureLineIDs = Set(turnOf.filter { speaker.unsureTurnIDs.contains($0.value) }.keys) }
            return speaker
        }
        return (filled, turnOf.compactMapValues { number[$0] })
    }
    /// A line's label style: an automatic match is "Name?" only on its unsure stretches.
    static func style(_ speaker: ConversationSpeaker, line: Int64) -> SpeakerLabelStyle {
        guard speaker.personID != nil else { return .unnamed }
        return speaker.assignment == .auto && speaker.unsureLineIDs.contains(line) ? .unsure : .named
    }
    /// Lines that open a run of one speaker: the label sits above these only.
    static func runStarts(lines: [TranscriptChunk], numbers: [Int64: Int]) -> Set<Int64> {
        var starts = Set<Int64>(), previous: Int?
        for line in lines {
            let current = numbers[line.id]
            if let current, current != previous { starts.insert(line.id) }
            previous = current
        }
        return starts
    }
}

/// One currently assigned, explicitly confirmed or confidently recognized clip.
struct VoiceClip: Identifiable, Equatable {
    var id: Int64 { turnID }
    let turnID: Int64
    let clip: SpeakerClip
    let text: String
    /// SPK1: the whole turn's length (the clip is cut to 8 s): longer clips rank first within a day.
    var seconds: Double = 0
    var cluster: Int64? = nil
    var recognized = false
}

/// What one tag changed, so Undo can put it back.
struct SpeakerTagChange: Equatable, Codable {
    let turnIDs: [Int64]
    /// The person the voice was matched or tagged as before, when that was someone else.
    let previousPersonID: Int64?
    /// Set when the tag created this person.
    let createdPersonID: Int64?
    let personID: Int64
    let since: Int64
    /// SPK1: the turns whose samples the tag added to the profile (the cluster's best); nil means all of `turnIDs`.
    var sampleTurnIDs: [Int64]? = nil
    /// Original conversation turns, before cluster expansion; Undo must invalidate only these.
    var editedTurnIDs: [Int64]? = nil
    var reviewUndo: VoiceReviewUndo? = nil
    /// MRGM1 (ASKA4 + VRA): ASKA4 keeps this in its card receipt as JSON. VRA's review snapshot is an
    /// in-memory toast undo and is not persisted; Ask undoes through `PeopleVoiceActionState`.
    /// VRB: a group named in Unknown voices keeps its exact row changes for the toast's Undo. In memory only.
    var exactUndo: VoiceTagUndo? = nil
    private enum CodingKeys: String, CodingKey { case turnIDs, previousPersonID, createdPersonID, personID, since, sampleTurnIDs, editedTurnIDs }
}

extension SpeakerStore {
    /// The conversation's speakers and each line's speaker number, in one transaction. Voices not yet in a
    /// library cluster (audio from before SPK1) are clustered first, so their "Voice N" is right on first open.
    func lineSpeakers(conversationID: Int64, lines: [TranscriptChunk]) throws -> (speakers: [ConversationSpeaker], numbers: [Int64: Int]) {
        // The normal read needs no history snapshot. Only legacy, unclustered turns require
        // the clusterer's write, whose scoring is prepared away from the live connection.
        let existing = try database.queue.read { db -> (speakers: [ConversationSpeaker], numbers: [Int64: Int])? in
            guard try !Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM speaker_turn WHERE voice_cluster IS NULL AND person_id IS NULL AND mixed_clip=0)")! else { return nil }
            let turns = try turns(db, conversationID: conversationID)
            return try VoiceLabels.lineSpeakers(lines: lines, turns: turns, speakers: speakers(db, turns: turns))
        }
        if let existing { return existing }
        return try editingVoice { db in
            try assignPendingClusters(db)
            let turns = try turns(db, conversationID: conversationID)
            return try VoiceLabels.lineSpeakers(lines: lines, turns: turns, speakers: speakers(db, turns: turns))
        }
    }

    /// The speaker's turns as clips of at most `maxMilliseconds`, longest first. The first is DZ1's `clip(for:)`;
    /// the rest let "Who is this?" step to the next clip. Like the library queue, only excerpts no other voice
    /// is heard in (`excerptIsClean`) are offered, so naming never rests on audio with two speakers.
    func clips(for speaker: ConversationSpeaker, maxMilliseconds: Int64 = 8_000) throws -> [SpeakerClip] {
        var result: [SpeakerClip] = []
        if let first = try clip(for: speaker, maxMilliseconds: maxMilliseconds) { result.append(first) }
        let rest = try database.queue.read { db -> [SpeakerClip] in
            try turns(db, ids: speaker.turnIDs).filter { try !$0.mixedClip && excerptIsClean(db, $0) }.sorted { ($0.end - $0.start, $1.start) > ($1.end - $1.start, $0.start) }.compactMap { turn in
                guard let path = try String.fetchOne(db, sql: "SELECT audio_path FROM segment WHERE id=?", arguments: [turn.segmentID]) else { return nil }
                return SpeakerClip(segmentID: turn.segmentID, audioPath: path, start: turn.start, end: min(turn.end, turn.start + maxMilliseconds))
            }
        }
        for clip in rest where !result.contains(clip) { result.append(clip) }
        return result
    }

    /// Tags (or confirms, or corrects) the speaker as this person. A voice matched as someone else goes
    /// through DZ1's `correct`, so the wrong person learns the counter-example; otherwise `tag`.
    /// Only the selected audio is owner-confirmed. Automatic rematching names earlier
    /// matching turns independently, without turning cluster guesses into confirmations.
    @discardableResult
    func assign(_ speaker: ConversationSpeaker, to personID: Int64, now: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) throws -> SpeakerTagChange {
        try editingVoice { db in
            try changingLabels(db, paidTurnIDs: speaker.turnIDs) {
                let before = try VoiceReviewUndo.capture(db)
                var change = try settlingNewQuestions(db, personID: personID) { () throws -> SpeakerTagChange in
                    let change = try assign(db, speaker, to: personID, now: now)
                    try rematch(db)
                    return change
                }
                change.reviewUndo = .difference(before, try VoiceReviewUndo.capture(db))
                return change
            }
        }
    }
    /// Confirm the rows currently shown, with one transaction and one label refresh/rematch.
    func assign(_ speakers: [ConversationSpeaker], to personID: Int64, now: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) throws -> [SpeakerTagChange] {
        guard !speakers.isEmpty else { return [] }
        return try editingVoice { db in
            try changingLabels(db, paidTurnIDs: speakers.flatMap(\.turnIDs)) {
                let before = try VoiceReviewUndo.capture(db)
                var changes = try settlingNewQuestions(db, personID: personID) { () throws -> [SpeakerTagChange] in
                    var reached = Set<Int64>()
                    var changes: [SpeakerTagChange] = []
                    for speaker in speakers where reached.isDisjoint(with: speaker.turnIDs) {
                        let change = try assign(db, speaker, to: personID, now: now)
                        reached.formUnion(change.turnIDs)
                        changes.append(change)
                    }
                    try rematch(db)
                    return changes
                }
                for index in changes.indices { changes[index].reviewUndo = nil }
                if !changes.isEmpty { changes[0].reviewUndo = .difference(before, try VoiceReviewUndo.capture(db)) }
                return changes
            }
        }
    }
    private func assign(_ db: Database, _ speaker: ConversationSpeaker, to personID: Int64, now: Int64) throws -> SpeakerTagChange {
        // Release review M1: the owner's answer confirms the clip they heard, and only that clip is an owner tag (with
        // Issue 150's carry-over in its own conversation). The voice's other batches (`alsoNames`) become automatic
        // matches on their own score at the normal automatic bar, with no carry-over in recaps the owner never opened.
        let (whole, samples) = try clusterTag(db, speaker, for: personID)
        try tag(db, turnIDs: whole.turnIDs, as: personID, samples: samples.map(Set.init))
        let matched = try carryVoiceAnswer(db, turnIDs: speaker.alsoNames, personID: personID)
        let reached = Array(Set(whole.turnIDs).union(matched)).sorted()
        return SpeakerTagChange(turnIDs: reached, previousPersonID: speaker.personID.flatMap { $0 == personID ? nil : $0 },
                                createdPersonID: nil, personID: personID, since: now, sampleTurnIDs: samples, editedTurnIDs: speaker.turnIDs)
    }
    /// LT1: name one line of a mixed voice. Only that line's turn becomes an owner tag, so the transcript and
    /// a later Redo know the person without rewriting the recap now. The turn does not teach a profile
    /// (`training_blocked`) or stay in the library voice, so the name cannot carry over. Undo restores the rows.
    @discardableResult
    /// `personID` nil: `newName` names the person (an existing name or alias is reused, as in `assign`).
    func tagLine(_ line: TranscriptChunk, conversationID: Int64, as personID: Int64?, newPersonNamed newName: String? = nil,
                 now: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) throws -> SpeakerTagChange {
        try editingVoice { db in
            let turns = try self.turns(db, conversationID: conversationID)
            let speakers = try self.speakers(db, turns: turns)
            // The line's own turn, by the transcript's rule, and only while it is an unnamed mixed voice's.
            guard let turnID = VoiceLabels.lineTurns(lines: [line], turns: turns, speakers: speakers)[line.id],
                  let turn = turns.first(where: { $0.id == turnID }), turn.mixedClip, turn.personID == nil else { throw StoreError.emptySpeaker }
            let ids = [turn.id]
            return try changingLabels(db, paidTurnIDs: ids) {
                let before = try VoiceReviewUndo.capture(db)
                let existing = try newName.flatMap { try PeopleTopicsStore.person(db, matching: $0) }
                guard let person = try personID ?? existing ?? newName.map({ try PeopleTopicsStore(database: database).addPerson(db, name: $0) })
                else { throw StoreError.unknownPerson }
                try db.execute(sql: "UPDATE speaker_turn SET training_blocked=1,voice_cluster=NULL WHERE id IN (\(ids.map { _ in "?" }.joined(separator: ",")))",
                               arguments: StatementArguments(ids))
                try tag(db, turnIDs: ids, as: person, samples: [])
                try rematch(db)
                return SpeakerTagChange(turnIDs: ids, previousPersonID: nil, createdPersonID: personID == nil && existing == nil ? person : nil,
                                        personID: person, since: now,
                                        sampleTurnIDs: [], editedTurnIDs: ids, reviewUndo: .difference(before, try VoiceReviewUndo.capture(db)))
            }
        }
    }
    @discardableResult
    func assign(_ speaker: ConversationSpeaker, toNewPersonNamed name: String, now: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) throws -> SpeakerTagChange {
        try editingVoice { db in
            try changingLabels(db, paidTurnIDs: speaker.turnIDs) {
                let before = try VoiceReviewUndo.capture(db)
                // A name already in People (or one of its aliases) names that person, not a duplicate.
                let existing = try PeopleTopicsStore.person(db, matching: name)
                let id = try existing ?? PeopleTopicsStore(database: database).addPerson(db, name: name)
                var change = try assign(db, speaker, to: id, now: now)
                change = SpeakerTagChange(turnIDs: change.turnIDs, previousPersonID: speaker.personID, createdPersonID: existing == nil ? id : nil,
                                          personID: id, since: now, sampleTurnIDs: change.sampleTurnIDs, editedTurnIDs: speaker.turnIDs,
                                          reviewUndo: .difference(before, try VoiceReviewUndo.capture(db)))
                try rematch(db)
                change.reviewUndo = .difference(before, try VoiceReviewUndo.capture(db))
                return change
            }
        }
    }
    @discardableResult
    func notThem(_ speaker: ConversationSpeaker, now: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) throws -> SpeakerTagChange {
        guard let personID = speaker.personID else { throw StoreError.unknownPerson }
        return try notThem(speaker, personID: personID, now: now)
    }
    /// Reject an unnamed suggestion for this person through DZ1's existing rejection path.
    @discardableResult
    func notThem(_ speaker: ConversationSpeaker, personID: Int64, now: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) throws -> SpeakerTagChange {
        try editingVoice { db in
            try changingLabels(db, paidTurnIDs: speaker.turnIDs) {
                let before = try VoiceReviewUndo.capture(db)
                // VM2: "Not this person" answers the clip the owner heard; a rejection already closes its voice's question.
                var heard = speaker
                heard.alsoNames = []
                let (whole, _) = try clusterTag(db, heard, for: personID)
                let turns = try self.turns(db, ids: whole.turnIDs)
                try reject(db, turns: turns, personID: personID)
                try setNone(db, turnIDs: turns.filter { $0.personID == personID }.map(\.id))
                var change = SpeakerTagChange(turnIDs: whole.turnIDs, previousPersonID: speaker.personID, createdPersonID: nil,
                                              personID: personID, since: now, sampleTurnIDs: [], editedTurnIDs: speaker.turnIDs,
                                              reviewUndo: .difference(before, try VoiceReviewUndo.capture(db)))
                try rematch(db)
                change.reviewUndo = .difference(before, try VoiceReviewUndo.capture(db))
                return change
            }
        }
    }
    func undo(_ change: SpeakerTagChange) throws { try undo([change]) }

    /// Reverse a batch inside one write, then rematch once. Each edit retains only its row delta.
    func undo(_ changes: [SpeakerTagChange]) throws {
        guard !changes.isEmpty else { return }
        try editingVoice { db in
            try changingLabels(db, paidTurnIDs: changes.flatMap { $0.editedTurnIDs ?? [] }) {
                for change in changes.reversed() {
                    // VRB's group naming keeps its exact row changes; VRA's edits keep a review snapshot.
                    if let exact = change.exactUndo { try exact.restore(db) }
                    else if let state = change.reviewUndo { try state.restore(db) }
                }
                try rematch(db)
                // Rematching still runs once for the rest of the library. Restore the exact
                // reviewed assignments, confidences and cluster numbers after that pass.
                for change in changes.reversed() { try change.reviewUndo?.restoreTurns(db) }
            }
        }
    }

    /// The clips a person's voice was learned from, newest first. A turn whose excerpt has another
    /// voice in it is left out (`excerptIsClean`): it would play two speakers as this person's evidence.
    func voiceClips(personID: Int64, limit: Int = 20) throws -> [VoiceClip] {
        try database.queue.read { db in
            var rows: [Row] = []
            let cursor = try Row.fetchCursor(db, sql: """
                SELECT t.* ,s.audio_path FROM speaker_turn t JOIN segment s ON s.id=t.segment_id
                WHERE t.person_id=? AND ((t.assignment='owner' AND t.owner_confirmed=1) OR (t.assignment='auto' AND t.confidence>=0.75))
                AND t.mixed_clip=0 AND t.suppressed_profile_id IS NULL AND s.audio_path IS NOT NULL
                AND NOT EXISTS(SELECT 1 FROM voice_rejection r WHERE r.turn_id=t.id AND r.person_id=t.person_id)
                AND t.id=(SELECT MIN(d.id) FROM speaker_turn d WHERE d.segment_id=t.segment_id AND d.start_time=t.start_time AND d.end_time=t.end_time AND d.person_id=t.person_id AND d.mixed_clip=0 AND d.suppressed_profile_id IS NULL AND ((d.assignment='owner' AND d.owner_confirmed=1) OR (d.assignment='auto' AND d.confidence>=0.75)))
                ORDER BY t.start_time DESC,t.id DESC
                """, arguments: [personID])
            while rows.count < limit, let row = try cursor.next() {
                if try excerptIsClean(db, Turn(row: row)) { rows.append(row.copy()) }
            }
            return try rows.map { row in
                let start: Int64 = row["start_time"], end: Int64 = row["end_time"], segment: Int64 = row["segment_id"]
                let text = try String.fetchOne(db, sql: """
                    SELECT text FROM transcript_chunk WHERE segment_id=? AND CAST(round(start_time*1000) AS INTEGER)<? AND CAST(round(end_time*1000) AS INTEGER)>?
                    ORDER BY start_time,id LIMIT 1
                    """, arguments: [segment, end, start]) ?? ""
                return VoiceClip(turnID: row["id"], clip: SpeakerClip(segmentID: segment, audioPath: row["audio_path"], start: start, end: min(end, start + 8_000)), text: text,
                                 seconds: Double(end - start) / 1000, cluster: row["voice_cluster"], recognized: (row["assignment"] as String) == "auto")
            }
        }
    }

    /// "This clip isn't them": DZ1's `correct` for that one turn, so the profile drops it and learns it is not them.
    func removeClip(turnID: Int64, personID: Int64) throws {
        let single = ConversationSpeaker(number: 0, turnIDs: [turnID], personID: personID, personName: nil, isOwner: false,
                                         assignment: .owner, confidence: 1, seconds: 0, firstStart: 0)
        try correct(single, to: nil)
    }
}
