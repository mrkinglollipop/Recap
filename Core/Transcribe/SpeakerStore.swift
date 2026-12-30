import Foundation
import GRDB

/// One voice in one conversation: "Speaker 2", or the person it was tagged or matched as.
struct ConversationSpeaker: Equatable {
    enum Assignment: String { case none, auto, owner }
    /// 1-based, in order of first appearance in the conversation.
    let number: Int
    let turnIDs: [Int64]
    let personID: Int64?
    let personName: String?
    /// The person is the owner (`person.is_self`).
    let isOwner: Bool
    let assignment: Assignment
    /// An auto match is sure when most of its matched speech is sure per stretch; 1 for an owner tag, nil for none.
    let confidence: Double?
    let seconds: Double
    let firstStart: Int64
    /// SPK1: the voice clusters of the speaker's turns (`speaker_turn.voice_cluster`); an unnamed speaker has one.
    var clusters: [Int64] = []
    var nonPersonReason: NonPersonReason? = nil
    var namingDismissed = false
    var suppressedProfileID: Int64? = nil
    /// At least one turn can safely be played and used for an identity decision.
    var hasCleanClip = true
    /// Mixed audio of several diarizer labels shown as one greyed speaker (music, a group): naming it would give
    /// every voice in it one name, so it is never offered for naming (Codex review on #256).
    var spansSeveralVoices = false
    /// The turns of an automatic match's unsure batch voices: only those stretches show "Name?".
    var unsureTurnIDs: Set<Int64> = []
    /// The transcript lines that fall on `unsureTurnIDs` (filled by `lineSpeakers`).
    var unsureLineIDs: Set<Int64> = []
    /// VM2: one "Yes" answers the whole library voice, including unnamed batches at the in-conversation bar.
    /// Release review M1: a Confirm owner-tags only `turnIDs` (the clip the owner heard). Each other batch is
    /// named automatically only if it reaches the automatic bar (`carryVoiceAnswer`). The rest stay unnamed but
    /// answered (`suggestions` does not ask them again). "Not this person" never reaches them.
    var alsoNames: [Int64] = []
    var offersNaming: Bool { nonPersonReason == nil && !namingDismissed }
    /// What extraction and Ask read for a line: the person's name ("Me" for the owner) or the stable "Voice N".
    var label: String { displayLabel }
    /// SPK1: what the app shows: the name, or "Voice N" for an unnamed voice, the same in every conversation.
    var displayLabel: String { if let nonPersonReason { return nonPersonReason.tag }; return isOwner ? "Me" : personName ?? clusters.min().map { "Voice \($0)" } ?? "Speaker \(number)" }
}

/// A short stretch of one speaker's audio to play back while tagging.
struct SpeakerClip: Hashable {
    let segmentID: Int64
    let audioPath: String
    let start: Int64
    let end: Int64
}

struct VoiceProfileSummary: Equatable {
    let personID: Int64
    let samples: Int
    let seconds: Double
    var confirmations: Int = 0
    var recognizesAutomatically: Bool = false
}

/// Speaker turns and voice profiles (DZ1). Every write is one transaction; every method that
/// takes a `Database` runs on the caller's connection.
final class SpeakerStore {
    struct Tuning {
        /// An unknown voice is auto-matched to a profile at or above this cosine similarity...
        var matchThreshold: Float = 0.6
        /// ...and only when it beats the next-best profile by this much.
        var matchMargin: Float = 0.05
        /// Turns of different batches in one conversation are one speaker at or above this similarity.
        var clusterThreshold: Float = 0.5
        /// SPK1: a new unknown voice joins a library voice cluster at or above this centroid similarity...
        var libraryClusterThreshold: Float = 0.7
        /// ...or at this similarity when that voice spoke on the same lane recently.
        var contextClusterThreshold: Float = 0.7
        /// How recently counts as "recently" for `contextClusterThreshold`.
        var clusterContextMilliseconds: Int64 = 15 * 60_000
        /// The pendant wearer: the loudest voice of a batch, by at least this many dB over the next...
        var ownerLoudnessGap: Double = 6
        /// ...with at least this much speech in the batch.
        var ownerMinSeconds: Double = 8
        /// VM3: a profile keeps up to this many samples, so every confirmed voice of weeks of audio stays in it. At 64 one
        /// Confirm All of 20 batch voices (about 15 turns each) replaced the whole profile with its last few batches,
        /// every confirmation moved the voice, and rematch put a new set of the person's audio up for asking.
        var maxSamples = 192
        /// VM3: and at most this many (the longest) confirmed turns of one batch voice, so a long batch never crowds out
        /// the rest of the person's history.
        var maxSamplesPerVoice = 4
        var maxOwnerSamples = 32
        var maxNegatives = 32
        /// VM3: a person whose voice the owner confirmed in at least this many batch voices is established...
        var establishedVoices = 5
        /// ...and with voices known not to be them from at least this many sources (each other person with a voice, and
        /// their own "Not them" answers), their own sure line is learned from those (`SpeakerStore.sureLine`).
        var minImpostorSources = 2
        /// The learned line sits this far above the closest voice known not to be the person...
        var impostorGap: Float = 0.1
        /// ...never under this (a match just over the 0.6 bar is still asked) and never over `VoiceLabels.sureAt`.
        var sureFloor: Double = 0.68
        /// VM4: an established person's automatic match is also sure when its batch voice leads every other voice it
        /// could be by this much (twice the matcher's own `matchMargin`), see `SpeakerStore.Sureness`.
        var sureMargin: Float = 0.1
        /// MX1 (`nameClearTurnsInMixedVoices`): inside a voice set aside as not one person, a clean turn at least this
        /// long is judged on its own fingerprint...
        var mixedTurnMinMilliseconds: Int64 = 2_000
        /// ...and named when it matches one person at or above this (`VoiceLabels.sureAt`, so a named turn also reaches
        /// the recap writer as that person)...
        var mixedTurnThreshold: Float = 0.75
        /// ...and only if the match leads every other voice by this much, excluding close alternatives.
        var mixedTurnMargin: Float = 0.1
    }
    struct Turn: Equatable {
        let id: Int64
        let segmentID: Int64
        let start: Int64
        let end: Int64
        let batchStart: Int64
        let label: String
        let embedding: [Float]?
        let loudness: Double
        let personID: Int64?
        let assignment: ConversationSpeaker.Assignment
        let confidence: Double?
        /// SPK1: the voice this batch voice belongs to across the library; nil until clustered or when named at commit.
        let cluster: Int64?
        let suppressedProfileID: Int64?
        let suppressionOwned: Bool
        let trainingBlocked: Bool
        let ownerConfirmed: Bool
        let mixedClip: Bool
        /// The owner marked this clip "Mixed voices" (`mixed_original` keeps its state for Undo).
        let ownerMarkedMixed: Bool
        var seconds: Double { Double(end - start) / 1000 }
        struct Key: Hashable { let segmentID: Int64; let batchStart: Int64; let label: String }
        var key: Key { Key(segmentID: segmentID, batchStart: batchStart, label: label) }
        init(row: Row) {
            id = row["id"]; segmentID = row["segment_id"]; start = row["start_time"]; end = row["end_time"]
            batchStart = row["batch_start"]; label = row["batch_label"]
            embedding = (row["embedding"] as Data?).map(VoiceMath.decode); loudness = row["loudness"]
            personID = row["person_id"]
            assignment = personID == nil ? .none : ConversationSpeaker.Assignment(rawValue: row["assignment"]) ?? .none
            confidence = row["confidence"]
            cluster = row["voice_cluster"]
            suppressedProfileID = row["suppressed_profile_id"]
            suppressionOwned = row["suppression_owned"] ?? false
            trainingBlocked = row["training_blocked"] ?? false
            ownerConfirmed = row["owner_confirmed"] ?? false
            mixedClip = row["mixed_clip"] ?? false
            ownerMarkedMixed = mixedClip && (row["mixed_original"] as Data?) != nil
        }
    }
    /// A turn the pass found, already in wall-clock milliseconds.
    struct NewTurn: Equatable {
        var start: Int64
        var end: Int64
        var label: String
        var embedding: [Float]?
        var loudness: Double
    }
    enum StoreError: Error { case unknownPerson, emptySpeaker }
    static let ownerLearningKey = "dz1.owner_voice_learning"
    static let noisyVoiceBacklogKey = "vq1.noisyVoiceBacklogReclassified"

    let database: RecapDatabase
    var tuning: Tuning
    private let now: () -> Int64
    private var clusterCacheStorage: VoiceClusterCache?
    private let clusterCacheLock = NSLock()
    var processingEnabled: () -> Bool = { !AccountSettings.standard.bool(forKey: "processing.onDeviceOnly") }
    var extractionSettings: () -> ConversationBuilder.JobSettings = { .current() }
    func nowMilliseconds() -> Int64 { now() }
    init(database: RecapDatabase, tuning: Tuning = Tuning(), now: @escaping () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }) {
        self.database = database; self.tuning = tuning; self.now = now
    }

    // MARK: Writing a diarized batch

    /// Saves one diarized batch and its progress, then matches its voices to known profiles and,
    /// on the pendant lane, learns the owner's voice when the wearer is clear. Refused (nothing
    /// written) when a Forget changed the segment since the pass read its audio.
    @discardableResult
    func commit(segmentID: Int64, batchStart: Int64, turns: [NewTurn], through: Int64, expectedForgetRevision: Int64) throws -> [Int64] {
        let clusters = clusterCache()
        return try database.queue.write { db in
            try clusters.activate {
                try commit(db, segmentID: segmentID, batchStart: batchStart, turns: turns, through: through, expectedForgetRevision: expectedForgetRevision)
            }
        }
    }
    /// WR1: the voice clusters this store's batch commits read, kept between batches (`VoiceClusterCache`). Made and
    /// registered with the database on the first commit, outside any transaction.
    func clusterCache() -> VoiceClusterCache {
        clusterCacheLock.lock()
        defer { clusterCacheLock.unlock() }
        if let cache = clusterCacheStorage { return cache }
        let cache = VoiceClusterCache()
        database.queue.add(transactionObserver: cache, extent: .observerLifetime)
        clusterCacheStorage = cache
        return cache
    }
    /// The cache, when a commit has made it.
    var clusterCacheIfMade: VoiceClusterCache? {
        clusterCacheLock.lock()
        defer { clusterCacheLock.unlock() }
        return clusterCacheStorage
    }
    /// `commit` in the caller's transaction (cloud stage 1, contract 3.5: a Recap server result's text and voice turns
    /// land together). Mixed-overlap marking, non-person labels, matching, owner learning, clustering and cluster tags
    /// all run exactly as for the phone's own pass.
    @discardableResult
    func commit(_ db: Database, segmentID: Int64, batchStart: Int64, turns: [NewTurn], through: Int64, expectedForgetRevision: Int64) throws -> [Int64] {
        guard try TranscriptRepository.forgetRevision(in: db, segmentID: segmentID) == expectedForgetRevision else {
            throw TranscriptRepository.WriteError.forgottenAudioChanged
        }
        let forgotten = try Row.fetchAll(db, sql: "SELECT start_time,end_time FROM forgotten_range WHERE segment_id=?", arguments: [segmentID])
            .map { (start: $0["start_time"] as Int64, end: $0["end_time"] as Int64) }
        var ids: [Int64] = []
        for turn in turns where turn.end > turn.start && !forgotten.contains(where: { $0.start < turn.end && $0.end > turn.start }) {
            try db.execute(sql: "INSERT INTO speaker_turn(segment_id,start_time,end_time,batch_start,batch_label,embedding,loudness) VALUES(?,?,?,?,?,?,?)",
                           arguments: [segmentID, turn.start, turn.end, batchStart, turn.label,
                                       turn.embedding.flatMap(VoiceMath.normalized).map(VoiceMath.encode), turn.loudness])
            ids.append(db.lastInsertedRowID)
        }
        try db.execute(sql: "INSERT INTO diarization_progress(segment_id,through_ms) VALUES(?,?) ON CONFLICT(segment_id) DO UPDATE SET through_ms=MAX(through_ms,excluded.through_ms),failures=0,pass_failures=0",
                       arguments: [segmentID, through])
        // VF1: a recap that went out before these lines were labelled gets its names now, and a line this batch finished
        // diarizing is settled even when the batch added no turns (`VoiceFill.names` waits for a line's whole span).
        guard !ids.isEmpty else {
            try VoiceFill.refresh(db, speakers: self, segmentID: segmentID)
            return ids
        }
        // Different diarizer labels overlapping for a quarter or more of a turn make it unsafe
        // single-person evidence. A short "yeah" inside a long turn leaves the long turn clean
        // (FluidAudio keeps every overlap, so any-overlap would unname most conversational turns).
        try db.execute(sql: """
            UPDATE speaker_turn AS t SET mixed_clip=1,training_blocked=1 WHERE t.segment_id=? AND t.batch_start=? AND 4*(
              SELECT COALESCE(SUM(MIN(t.end_time,other.end_time)-MAX(t.start_time,other.start_time)),0) FROM speaker_turn other
              WHERE other.segment_id=t.segment_id AND other.batch_start=t.batch_start
                AND other.batch_label<>t.batch_label AND other.start_time<t.end_time AND other.end_time>t.start_time) >= t.end_time-t.start_time
            """, arguments: [segmentID, batchStart])
        // A diarizer can turn singing, music, or a group response into a stream of
        // apparent speakers. It is not person evidence: keep those labels out of naming,
        // matching and training (`speakers` shows them as one mixed voice per batch).
        // RS1: only the labels that fail, never the clear voices beside them.
        let nonPerson = VoiceQuality.nonPersonLabels(turns, people: .init(profiles: try profiles(db), tuning: tuning))
        if !nonPerson.isEmpty {
            let marked = try self.turns(db, ids: ids).filter { nonPerson.contains($0.label) }.map(\.id)
            if !marked.isEmpty {
                try db.execute(sql: "UPDATE speaker_turn SET mixed_clip=1,training_blocked=1 WHERE id IN (\(marked.map { _ in "?" }.joined(separator: ",")))",
                               arguments: StatementArguments(marked))
            }
            // MX1: a set-aside voice can still hold the wearer's own lines between the TV's; name those turns one by one.
            try nameClearTurnsInMixedVoices(db, batch: try self.turns(db, ids: ids), nonPerson: nonPerson, profiles: try profiles(db))
        }
        // New audio of a voice the owner marked "Mixed voices" as a whole is marked mixed before matching,
        // so it is never named after a person, learned as the owner, or trained into anyone's profile.
        try assignPendingClusters(db, onlyMixedClusters: true)
        let batch = try self.turns(db, ids: ids)
        try match(db, batch)
        let pendant = try Bool.fetchOne(db, sql: "SELECT import_id IS NULL FROM segment WHERE id=?", arguments: [segmentID]) ?? false
        if pendant, try learnOwner(db, try self.turns(db, ids: ids)) { try match(db, try self.turns(db, ids: ids)) }
        try rebuildAutomaticSamples(db)
        try assignPendingClusters(db)
        // VOICE2: new audio that joined a voice the owner already named takes that name when it clearly matches.
        let joined = Set(try self.turns(db, ids: ids).filter { $0.personID == nil }.compactMap(\.cluster))
        try carryClusterTags(db, clusters: joined)
        try VoiceFill.refresh(db, speakers: self, segmentID: segmentID)
        return ids
    }
    /// A failure of the segment's own audio counts against it; after three the segment is left alone.
    /// SPK4: only `SpeakerDiarizationPass.isSegmentFailure` errors come here; a committed batch resets it to 0.
    func recordFailure(segmentID: Int64) throws {
        try database.queue.write { db in
            try db.execute(sql: "INSERT INTO diarization_progress(segment_id,failures) VALUES(?,1) ON CONFLICT(segment_id) DO UPDATE SET failures=failures+1", arguments: [segmentID])
        }
    }

    /// A failure after the models loaded may still be tied to one row or batch. It is not charged to
    /// the audio failure budget, but after several passes it must stop that segment blocking the lane.
    func recordPassFailure(segmentID: Int64) throws {
        try database.queue.write { db in
            try db.execute(sql: "INSERT INTO diarization_progress(segment_id,pass_failures) VALUES(?,1) ON CONFLICT(segment_id) DO UPDATE SET pass_failures=pass_failures+1", arguments: [segmentID])
        }
    }

    // MARK: Reading

    func turns(_ db: Database, ids: [Int64]) throws -> [Turn] {
        guard !ids.isEmpty else { return [] }
        return try Row.fetchAll(db, sql: "SELECT * FROM speaker_turn WHERE id IN (\(ids.map { _ in "?" }.joined(separator: ","))) ORDER BY start_time,id",
                                arguments: StatementArguments(ids)).map(Turn.init(row:))
    }
    /// Turns of a span of the pendant lane, or of one import.
    func turns(_ db: Database, start: Int64, end: Int64, importID: Int64?) throws -> [Turn] {
        if let importID {
            return try Row.fetchAll(db, sql: "SELECT t.* FROM speaker_turn t JOIN segment s ON s.id=t.segment_id WHERE s.import_id=? ORDER BY t.start_time,t.id",
                                    arguments: [importID]).map(Turn.init(row:))
        }
        return try Row.fetchAll(db, sql: "SELECT t.* FROM speaker_turn t INDEXED BY speaker_turn_span JOIN segment s ON s.id=t.segment_id WHERE s.import_id IS NULL AND t.start_time<? AND t.end_time>? ORDER BY t.start_time,t.id",
                                arguments: [end, start]).map(Turn.init(row:))
    }
    func turns(_ db: Database, conversationID: Int64) throws -> [Turn] {
        guard let row = try Row.fetchOne(db, sql: "SELECT start_time,end_time,import_id FROM conversation WHERE id=?", arguments: [conversationID]) else { return [] }
        return try turns(db, start: row["start_time"], end: (row["end_time"] as Int64) + 1, importID: row["import_id"])
    }
    func speakers(conversationID: Int64) throws -> [ConversationSpeaker] {
        try database.queue.read { db in try speakers(db, turns: try turns(db, conversationID: conversationID)) }
    }
    func profile(personID: Int64) throws -> VoiceProfileSummary? {
        try database.queue.read { db in
            guard let profile = try profiles(db).first(where: { $0.personID == personID }) else { return nil }
            let rows = try Row.fetchAll(db, sql: Self.eligibleSamplesSQL + " AND v.profile_id=? AND v.kind<>'negative'", arguments: [profile.id])
            let confirmations = rows.filter { ($0["kind"] as String) == "tagged" }.count
            return VoiceProfileSummary(personID: personID, samples: rows.count,
                seconds: rows.reduce(0) { $0 + (($1["evidence_seconds"] as Double?) ?? 0) }, confirmations: confirmations,
                recognizesAutomatically: confirmations >= 3 || rows.contains { ($0["turn_id"] as Int64?) == nil })
        }
    }

    /// A person named only where the owner tags them. Their saved voice still competes in
    /// every match, so a voice closest to them stays unnamed instead of going to someone else, but no automatic step
    /// (`match`, carry-over, mixed turns) names them. For a voice the fingerprint cannot yet keep apart from the room,
    /// the saved voice and tags stay, but automated naming stays off.
    static let namingOffPrefix = "voice.namingOff."
    static func namingOffKey(_ personID: Int64) -> String { namingOffPrefix + String(personID) }
    func namingOff(_ db: Database) throws -> Set<Int64> {
        Set(try String.fetchAll(db, sql: "SELECT key FROM setting WHERE substr(key,1,?)=?",
                                arguments: [Self.namingOffPrefix.count, Self.namingOffPrefix])
            .compactMap { Int64($0.dropFirst(Self.namingOffPrefix.count)) })
    }
    func namesAutomatically(personID: Int64) throws -> Bool {
        try database.queue.read { db in try !namingOff(db).contains(personID) }
    }
    /// Labels only: the recaps and the profile details already learned are untouched (no PRF3 re-read, which is paid),
    /// and turning it back on names the person's clear matches again.
    func setNamesAutomatically(_ on: Bool, personID: Int64) throws {
        try editingVoice { db in
            if on {
                try db.execute(sql: "DELETE FROM setting WHERE key=?", arguments: [Self.namingOffKey(personID)])
            } else {
                try db.execute(sql: "INSERT INTO setting(key,value) VALUES(?,'1') ON CONFLICT(key) DO NOTHING", arguments: [Self.namingOffKey(personID)])
                // As Forget clears its matches: every automatic name of theirs, mixed-turn ones too (`match` skips those).
                try db.execute(sql: "UPDATE speaker_turn SET person_id=NULL,assignment='none',confidence=NULL WHERE person_id=? AND assignment='auto'",
                               arguments: [personID])
            }
            try rematch(db)
        }
    }

    /// Speaker 1, 2, ... of a set of turns. Turns given the same label in one batch are one voice;
    /// turns tagged or matched as one person are one voice; the remaining groups merge across
    /// batches by average similarity (never two groups of one batch, never two different people).
    func speakers(_ db: Database, turns allTurns: [Turn], labelPeople: [Int64: (name: String, isSelf: Bool)]? = nil,
                  labelDispositions: [Int64: DispositionProfile]? = nil, evaluateSureness: Bool = true) throws -> [ConversationSpeaker] {
        let dispositions = try labelDispositions ?? dispositionProfiles(db)
        let nonPeople = allTurns.filter { $0.suppressedProfileID.flatMap { dispositions[$0]?.reason } != nil }
        let turns = allTurns.filter { $0.suppressedProfileID.flatMap { dispositions[$0]?.reason } == nil }
        let ignored = Dictionary(grouping: nonPeople, by: { $0.suppressedProfileID! }).sorted { $0.key < $1.key }.map { id, group in
            ConversationSpeaker(number: -Int(id), turnIDs: group.map(\.id), personID: nil, personName: nil, isOwner: false,
                                assignment: .none, confidence: nil, seconds: group.reduce(0) { $0 + $1.seconds }, firstStart: group[0].start,
                                clusters: Array(Set(group.compactMap(\.cluster))).sorted(), nonPersonReason: dispositions[id]?.reason,
                                suppressedProfileID: id)
        }
        guard !turns.isEmpty else { return ignored }
        struct Unit { var turns: [Turn]; var personID: Int64?; var cluster: Int64?; var batches: Set<String>; var centroid: [Float]? }
        var units: [Unit] = []
        var index: [String: Int] = [:]
        // SPK1: an unnamed batch voice joins its library voice cluster, so it is one speaker here and "Voice N" everywhere.
        var clusterOf: [Turn.Key: Int64] = [:]
        for turn in turns where turn.personID == nil { if let cluster = turn.cluster { clusterOf[turn.key] = cluster } }
        // RS1: a turn no voice evidence decides (a mixed clip, or too short to embed and unclustered) is still the
        // voice the diarizer gave its batch label to, so it joins that voice's speaker. Before, each mixed turn was
        // its own "Speaker N", and a conversation showed hundreds of speakers, one per line.
        var decided: [Turn.Key: (key: String, cluster: Int64?)] = [:]
        // Codex review of #760/#761: a turn named on its own inside a set-aside voice (MX1, or the owner's line tag, LT1;
        // both `training_blocked`) speaks for itself only. It must not decide its label, or the TV and music turns left
        // in that voice would join the person's speaker and read as theirs.
        for turn in turns where !turn.mixedClip && !turn.trainingBlocked {
            if let person = turn.personID { decided[turn.key] = ("p\(person)", nil) }
            else if decided[turn.key] == nil, let cluster = turn.cluster ?? clusterOf[turn.key] { decided[turn.key] = ("c\(cluster)", cluster) }
        }
        for turn in turns {
            var cluster = turn.personID == nil ? (turn.cluster ?? clusterOf[turn.key]) : nil
            var key = turn.personID.map { "p\($0)" } ?? cluster.map { "c\($0)" } ?? "\(turn.segmentID)/\(turn.batchStart)/\(turn.label)"
            if turn.ownerMarkedMixed { key = "mixed/\(turn.id)"; cluster = nil }  // the owner's call, clip by clip
            else if turn.mixedClip || (turn.personID == nil && cluster == nil) {
                if let voice = decided[turn.key] { key = voice.key; cluster = voice.cluster }
                // A batch label with no clean turn at all (music, singing): one mixed voice per batch, not a row per label.
                else if turn.mixedClip { key = "mixed/\(turn.segmentID)/\(turn.batchStart)"; cluster = nil }
            }
            if let at = index[key] { units[at].turns.append(turn) }
            else { index[key] = units.count; units.append(Unit(turns: [turn], personID: turn.personID, cluster: cluster, batches: [], centroid: nil)) }
        }
        for at in units.indices {
            units[at].personID = units[at].turns.lazy.compactMap(\.personID).first
            units[at].batches = Set(units[at].turns.map { "\($0.segmentID)/\($0.batchStart)" })
            units[at].centroid = Self.centroid(units[at].turns)
        }
        while units.count > 1 {
            var best: (Int, Int, Float)?
            for a in units.indices { for b in units.indices where b > a {
                // A unit of only mixed clips has no centroid (`centroid` skips them), so it never merges.
                guard units[a].personID == nil && units[b].personID == nil,
                      // Two library voice clusters stay apart: the cluster pass already decided with more evidence.
                      units[a].cluster == nil || units[b].cluster == nil,
                      units[a].batches.isDisjoint(with: units[b].batches),
                      let ca = units[a].centroid, let cb = units[b].centroid else { continue }
                let similarity = VoiceMath.cosine(ca, cb)
                if similarity >= tuning.clusterThreshold, similarity > (best?.2 ?? -2) { best = (a, b, similarity) }
            } }
            guard let (a, b, _) = best else { break }
            units[a].turns += units[b].turns
            units[a].personID = units[a].personID ?? units[b].personID
            units[a].cluster = units[a].cluster ?? units[b].cluster
            units[a].batches.formUnion(units[b].batches)
            units[a].centroid = Self.centroid(units[a].turns)
            units.remove(at: b)
        }
        let people = try labelPeople ?? Self.people(db, ids: Set(units.compactMap(\.personID)))
        let ordered = units.map { unit in unit.turns.sorted { ($0.start, $0.id) < ($1.start, $1.id) } }
            .sorted { ($0[0].start, $0[0].id) < ($1[0].start, $1[0].id) }
        var sureness = AutoSureness()
        return try ordered.enumerated().map { offset, turns in
            let assigned = turns.filter { $0.personID != nil }
            let owner = assigned.contains { $0.assignment == .owner }
            let personID = assigned.first?.personID
            var confidence: Double? = personID == nil ? nil : (owner ? 1 : assigned.compactMap(\.confidence).min())
            var unsureTurnIDs: Set<Int64> = []
            // VM2: "Name?" only when the match is unsure by the same rule the voice page asks with.
            // Only the unsure batch voices' turns carry the "?" in the transcript. The person's label is sure when
            // most of their matched speech is sure.
            if evaluateSureness, !owner, let person = personID, let weakest = confidence, weakest < VoiceLabels.sureAt {
                let batches = try sureness.batches(db, store: self, turns: assigned, personID: person, weakest: weakest)
                let sure = batches.filter { $0.score >= VoiceLabels.sureAt }, doubtful = batches.filter { $0.score < VoiceLabels.sureAt }
                let doubtfulKeys = Set(doubtful.map(\.key))
                if batches.isEmpty {
                    unsureTurnIDs = Set(turns.map(\.id))
                } else {
                    unsureTurnIDs = Set(turns.filter { doubtfulKeys.contains($0.key) }.map(\.id))
                    let sureSeconds = sure.reduce(0) { $0 + $1.seconds }, doubtfulSeconds = doubtful.reduce(0) { $0 + $1.seconds }
                    confidence = sureSeconds > doubtfulSeconds ? (sure.map(\.score).min() ?? VoiceLabels.sureAt) : (doubtful.map(\.score).min() ?? weakest)
                }
            }
            return ConversationSpeaker(number: offset + 1, turnIDs: turns.map(\.id), personID: personID,
                                       personName: personID.flatMap { people[$0]?.name }, isOwner: personID.flatMap { people[$0]?.isSelf } ?? false,
                                       assignment: personID == nil ? .none : (owner ? .owner : .auto), confidence: confidence,
                                       seconds: turns.reduce(0) { $0 + $1.seconds }, firstStart: turns[0].start,
                                       clusters: Array(Set(turns.compactMap(\.cluster))).sorted(),
                                       namingDismissed: turns.allSatisfy(\.mixedClip) || turns.contains { $0.suppressedProfileID.flatMap { dispositions[$0]?.kind } == "dismissed" },
                                       suppressedProfileID: turns.compactMap(\.suppressedProfileID).first,
                                       hasCleanClip: turns.contains { !$0.mixedClip },
                                       spansSeveralVoices: personID == nil && turns.allSatisfy(\.mixedClip) && Set(turns.map(\.key)).count > 1,
                                       unsureTurnIDs: unsureTurnIDs)
        } + ignored
    }
    /// Timed words are assigned by midpoint and coalesced into one line per speaker turn; a word between turns takes
    /// the voice within `VoiceLabels.nearestGapMilliseconds`, or none (VL1). A word covered by both a non-person
    /// and a known person stays unattributed. Untimed chunks, and timed chunks with no word near any turn,
    /// retain the legacy whole-chunk, greatest-overlap label.
    func label(_ db: Database, lines: [ProcessingStore.TranscriptLine], start: Int64, end: Int64, importID: Int64?) throws -> [ProcessingStore.TranscriptLine] {
        guard !lines.isEmpty else { return lines }
        let turns = try turns(db, start: start, end: end, importID: importID)
        guard !turns.isEmpty else { return lines }
        var labels: [Int64: String] = [:]
        let speakers = try speakers(db, turns: turns, evaluateSureness: false)
        var reasons: [Int64: NonPersonReason] = [:]
        var personTurnIDs: Set<Int64> = []
        for speaker in speakers {
            if speaker.personID != nil { personTurnIDs.formUnion(speaker.turnIDs) }
            for id in speaker.turnIDs {
                if let reason = speaker.nonPersonReason { reasons[id] = reason } else { labels[id] = speaker.label }
            }
        }
        let bySegment = Dictionary(grouping: turns, by: \.segmentID)
        return lines.flatMap { line -> [ProcessingStore.TranscriptLine] in
            if let words = line.words, !words.isEmpty,
               let textRanges = Self.textRanges(for: words, in: line.text) {
                // VL1: a word in a gap takes the voice within `VoiceLabels.nearestGapMilliseconds` of it, the same rule
                // as a whole line in a gap. A word farther from every turn stays unnamed instead of assigning the whole
                // chunk to its largest voice. Words in one pause move together so a reply cannot straddle two voices (#806).
                enum Slot { case pending, voice(Turn), gap, voiceless, ambiguous }
                let segmentTurns = bySegment[line.segmentID] ?? []
                var slots: [Slot] = words.map { word in
                    if word.lowercasedAlphanumerics.isEmpty { return .pending }
                    let midpoint = Int64(clamping: word.startUnixMilliseconds + (word.endUnixMilliseconds - word.startUnixMilliseconds) / 2)
                    let covering = segmentTurns.filter { $0.start <= midpoint && midpoint < $0.end }
                    if !reasons.isEmpty, covering.contains(where: { reasons[$0.id] != nil }),
                       covering.contains(where: { personTurnIDs.contains($0.id) }) {
                        return .ambiguous
                    }
                    if let turn = covering.min(by: { ($0.start, $0.id) < ($1.start, $1.id) }) {
                        return .voice(turn)
                    }
                    return .gap
                }
                // The words of one pause (punctuation inside it included) are one stretch and take one voice: the turn
                // nearest the stretch, the later one on a tie (a reply's first words are the ones the diarizer misses).
                let inPause = { (slot: Slot) -> Bool in switch slot { case .gap, .pending: return true; default: return false } }
                var index = 0
                while index < slots.count {
                    guard case .gap = slots[index] else { index += 1; continue }
                    var last = index
                    while last + 1 < slots.count, inPause(slots[last + 1]) { last += 1 }
                    while case .pending = slots[last] { last -= 1 }
                    let from = Int64(clamping: words[index].startUnixMilliseconds), to = Int64(clamping: words[last].endUnixMilliseconds)
                    let distance = { (turn: Turn) -> Int64 in turn.start >= to ? turn.start - to : turn.end <= from ? from - turn.end : 0 }
                    let near = segmentTurns.filter { distance($0) <= VoiceLabels.nearestGapMilliseconds }
                        .min { (distance($0), -$0.start, $0.id) < (distance($1), -$1.start, $1.id) }
                    for gapIndex in index...last { if case .gap = slots[gapIndex] { slots[gapIndex] = near.map(Slot.voice) ?? .voiceless } }
                    index = last + 1
                }
                // Punctuation-only words go with the word before them, or the one after at the start.
                for index in slots.indices {
                    guard case .pending = slots[index] else { continue }
                    let decided = { (slot: Slot) -> Bool in if case .pending = slot { return false }; return true }
                    if let previous = slots[..<index].last(where: decided) { slots[index] = previous }
                    else if let next = slots[slots.index(after: index)...].first(where: decided) { slots[index] = next }
                }
                // A mixed overlap must stay unlabelled even when it is the only word in the chunk.
                var pieces: [(Turn?, Range<Int>)] = []
                if slots.contains(where: { slot in
                    switch slot {
                    case .voice, .ambiguous: return true
                    default: return false
                    }
                }) {
                    for (index, slot) in slots.enumerated() {
                        let turn: Turn?
                        if case .voice(let owner) = slot { turn = owner } else { turn = nil }
                        if let last = pieces.last, last.0?.id == turn?.id { pieces[pieces.count - 1].1 = last.1.lowerBound..<(index + 1) }
                        else { pieces.append((turn, index..<(index + 1))) }
                    }
                }
                if !pieces.isEmpty, pieces.reduce(0, { $0 + $1.1.count }) == words.count {
                    // A line already cut at a conversation edge keeps its pieces' places in the whole chunk.
                    let base = line.wordRange?.lowerBound ?? 0
                    return pieces.map { turn, range in
                        let pieceWords = Array(words[range])
                        let bounds = textRanges[range.lowerBound].lowerBound..<textRanges[range.upperBound - 1].upperBound
                        var piece = ProcessingStore.TranscriptLine(chunkID: line.chunkID, segmentID: line.segmentID, segmentUID: line.segmentUID,
                            startTime: Int64(clamping: pieceWords.first!.startUnixMilliseconds), endTime: Int64(clamping: pieceWords.last!.endUnixMilliseconds),
                            text: String(line.text[bounds]).trimmingCharacters(in: .whitespacesAndNewlines), words: pieceWords,
                            wordRange: (range.lowerBound + base)..<(range.upperBound + base))
                        if let turn { piece.speaker = labels[turn.id]; piece.nonPersonReason = reasons[turn.id] }
                        return piece
                    }.filter { !$0.text.isEmpty }
                }
            }
            var line = line
            let overlap = { (turn: Turn) in min(turn.end, line.endTime) - max(turn.start, line.startTime) }
            if let best = bySegment[line.segmentID]?.filter({ overlap($0) > 0 }).max(by: { (overlap($0), -$0.id) < (overlap($1), -$1.id) }) {
                line.speaker = labels[best.id]
                line.nonPersonReason = reasons[best.id]
            }
            return [line]
        }
    }

    static func textRanges(for words: [TimedTranscript.Word], in text: String) -> [Range<String.Index>]? {
        let tokens = text.indices.filter { text[$0].isLetter || text[$0].isNumber }
        var cursor = 0, ranges: [Range<String.Index>] = []
        for word in words {
            let wanted = word.lowercasedAlphanumerics
            if wanted.isEmpty {
                let position = cursor < tokens.count ? tokens[cursor] : text.endIndex
                ranges.append(position..<position)
                continue
            }
            guard cursor + wanted.count <= tokens.count else { return nil }
            let actual = String(tokens[cursor..<(cursor + wanted.count)].map { text[$0] }).lowercased()
            guard actual == wanted else { return nil }
            let lower = tokens[cursor]
            let upper = text.index(after: tokens[cursor + wanted.count - 1])
            ranges.append(lower..<upper); cursor += wanted.count
        }
        guard cursor == tokens.count else { return nil }
        return ranges.indices.map { index in
            // A leading punctuation-only word keeps the text before the first letter (an opening quote).
            if ranges[index].isEmpty { return index == 0 ? text.startIndex..<ranges[index].upperBound : ranges[index] }
            return (index == 0 ? text.startIndex : ranges[index].lowerBound)..<(index + 1 < ranges.count ? ranges[index + 1].lowerBound : text.endIndex)
        }
    }

    // MARK: Owner actions (the UI slice calls these)

    /// "This voice is that person." Enrolls (or adds to) the person's voice profile from the
    /// speaker's turns, and re-matches every voice not tagged by the owner. Tagging a voice that
    /// was matched or tagged as someone else also corrects that: see `correct`.
    /// `sampleTurnIDs` (SPK1) limits which turns become profile samples; nil means all of them.
    func tag(_ speaker: ConversationSpeaker, as personID: Int64, sampleTurnIDs: [Int64]? = nil) throws {
        try editingVoice { db in
            try changingLabels(db, paidTurnIDs: speaker.turnIDs) {
                try tag(db, turnIDs: speaker.turnIDs, as: personID, samples: sampleTurnIDs.map(Set.init))
                try rematch(db)
            }
        }
    }
    /// Tags the speaker as a new person with this name; returns the person's id.
    @discardableResult
    func tag(_ speaker: ConversationSpeaker, asNewPersonNamed name: String, sampleTurnIDs: [Int64]? = nil) throws -> Int64 {
        try editingVoice { db in
            try changingLabels(db, paidTurnIDs: speaker.turnIDs) {
                let personID = try PeopleTopicsStore(database: database).addPerson(db, name: name)  // an existing name is reused
                try tag(db, turnIDs: speaker.turnIDs, as: personID, samples: sampleTurnIDs.map(Set.init))
                try rematch(db)
                return personID
            }
        }
    }
    /// Removes the owner's tag: the turns leave the profile and become unknown again (an auto
    /// match may then find them, as for any other unknown voice).
    func untag(_ speaker: ConversationSpeaker) throws {
        try editingVoice { db in
            try changingLabels(db, paidTurnIDs: speaker.turnIDs) {
                let turns = try self.turns(db, ids: speaker.turnIDs).filter { $0.assignment == .owner }
                for (personID, group) in Dictionary(grouping: turns, by: { $0.personID! }) {
                    try unlearn(db, turnIDs: group.map(\.id), personID: personID)
                }
                try setNone(db, turnIDs: turns.map(\.id))
                try rematch(db)
            }
        }
    }
    /// "That match is wrong." The person it was matched (or tagged) as loses these turns from
    /// their profile, gets them as counter-examples, and is never matched to them again. With a
    /// person, the turns are then tagged as that person (which enrolls them).
    func correct(_ speaker: ConversationSpeaker, to personID: Int64?, sampleTurnIDs: [Int64]? = nil) throws {
        try editingVoice { db in try correct(db, speaker, to: personID, sampleTurnIDs: sampleTurnIDs) }
    }

    /// `editedTurnIDs`: the conversation turns the owner actually edited when `speaker` was widened
    /// to its voice cluster. Only those conversations may buy another extraction (COST1).
    func correct(_ db: Database, _ speaker: ConversationSpeaker, to personID: Int64?, sampleTurnIDs: [Int64]? = nil, editedTurnIDs: [Int64]? = nil) throws {

        try changingLabels(db, paidTurnIDs: editedTurnIDs ?? speaker.turnIDs) {
            let turns = try self.turns(db, ids: speaker.turnIDs)
            for wrong in Set(turns.compactMap(\.personID)) where wrong != personID {
                try reject(db, turns: turns, personID: wrong)
            }
            try setNone(db, turnIDs: turns.map(\.id))
            if let personID { try tag(db, turnIDs: turns.map(\.id), as: personID, samples: sampleTurnIDs.map(Set.init)) }
            try rematch(db)
        }

    }
    /// R155: deletes the person's voice profile and every embedding in it, and the matches it made.
    /// The owner's own tags on past conversations stay (they are labels, not voice data). Forgetting
    /// the owner's voice also stops learning it from the pendant until the owner tags it again.
    func forgetVoice(personID: Int64) throws {
        try editingVoice { db in try forgetVoice(db, personID: personID) }
        // Cloud stage 1: each enrollment recording that went queued a forget (ServerProcessingSchema); send them now.
        // After the edit returns, so on the snapshot path the round sees the live write.
        ServerProcessingEngine.current?.forgetQueued()
    }

    func forgetVoice(_ db: Database, personID: Int64) throws {

        try changingLabels(db) {
            try db.execute(sql: "DELETE FROM voice_profile WHERE person_id=?", arguments: [personID])
            try db.execute(sql: "DELETE FROM voice_rejection WHERE person_id=?", arguments: [personID])
            // VT1 (Bugbot): Forget resets the voice's review too, so a re-learned voice asks about old audio again.
            try db.execute(sql: "DELETE FROM setting WHERE key=?", arguments: [Self.settledKey(personID)])
            try db.execute(sql: "UPDATE speaker_turn SET person_id=NULL,assignment='none',confidence=NULL WHERE person_id=? AND assignment='auto'", arguments: [personID])
            try assignPendingClusters(db)
            if try Bool.fetchOne(db, sql: "SELECT is_self FROM person WHERE id=?", arguments: [personID]) == true {
                try db.execute(sql: "INSERT INTO setting(key,value) VALUES(?,'off') ON CONFLICT(key) DO UPDATE SET value='off'", arguments: [Self.ownerLearningKey])
            }
        }

    }
    /// The speaker's longest turn whose excerpt no other voice is heard in, cut to at most `maxMilliseconds` from its start.
    func clip(for speaker: ConversationSpeaker, maxMilliseconds: Int64 = 8_000) throws -> SpeakerClip? {
        try database.queue.read { db in
            guard let turn = try self.turns(db, ids: speaker.turnIDs).filter({ try !$0.mixedClip && self.excerptIsClean(db, $0) }).max(by: { ($0.end - $0.start, $1.start) < ($1.end - $1.start, $0.start) }),
                  let path = try String.fetchOne(db, sql: "SELECT audio_path FROM segment WHERE id=?", arguments: [turn.segmentID]) else { return nil }
            return SpeakerClip(segmentID: turn.segmentID, audioPath: path, start: turn.start, end: min(turn.end, turn.start + maxMilliseconds))
        }
    }

    // MARK: Matching and learning

    struct Profile: Equatable { let id: Int64; let personID: Int64?; let centroid: [Float]?; let negatives: [[Float]] }
    static let eligibleSamplesSQL = """
        SELECT v.id,v.profile_id,v.turn_id,v.kind,v.embedding,v.weight,v.created_at,v.enrollment_id, COALESCE(v.sample_seconds,(t.end_time-t.start_time)/1000.0,v.weight) AS evidence_seconds FROM voice_sample v JOIN voice_profile p ON p.id=v.profile_id LEFT JOIN speaker_turn t ON t.id=v.turn_id
        WHERE ((v.kind='negative' AND COALESCE(t.mixed_clip,0)=0 AND COALESCE(t.training_blocked,0)=0) OR (v.turn_id IS NULL OR (t.mixed_clip=0 AND t.training_blocked=0 AND
          ((p.person_id IS NULL AND t.suppressed_profile_id=p.id) OR
           (p.person_id=t.person_id AND t.suppressed_profile_id IS NULL AND
            ((t.assignment='owner' AND t.owner_confirmed=1) OR (t.assignment='auto' AND t.confidence>=0.75))
            AND NOT EXISTS(SELECT 1 FROM voice_rejection r WHERE r.turn_id=t.id AND r.person_id=p.person_id))))))
        """
    func profiles(_ db: Database) throws -> [Profile] {
        let samples = Dictionary(grouping: try Row.fetchAll(db, sql: Self.eligibleSamplesSQL), by: { $0["profile_id"] as Int64 })
        // PRF1: a pet has no voice. Its profile (were one ever left) is never matched, carried over or suggested.
        return try Row.fetchAll(db, sql: "SELECT v.id AS id,v.person_id AS person_id FROM voice_profile v LEFT JOIN person p ON p.id=v.person_id WHERE p.kind IS NOT 'pet' ORDER BY v.id").map { row in
            let rows = samples[row["id"]] ?? []
            let positives = rows.filter { ($0["kind"] as String) != "negative" }.map { (VoiceMath.decode($0["embedding"]), Float($0["weight"] as Double)) }
            return Profile(id: row["id"], personID: row["person_id"], centroid: VoiceMath.centroid(positives),
                           negatives: rows.filter { ($0["kind"] as String) == "negative" }.map { VoiceMath.decode($0["embedding"]) })
        }
    }
    static func centroid(_ turns: [Turn]) -> [Float]? {
        VoiceMath.centroid(turns.filter { !$0.mixedClip }.compactMap { turn in turn.embedding.map { ($0, Float(min(turn.seconds, 10))) } })
    }
    /// Matches each batch group of `turns` that the owner has not tagged.
    func match(_ db: Database, _ turns: [Turn]) throws {
        let profiles = try profiles(db)
        var decided: [(group: [Turn], result: SpeakerMatchCache.Entry)] = []
        for group in Dictionary(grouping: turns.filter { !$0.mixedClip && !$0.trainingBlocked }, by: \.key).values where !group.contains(where: { $0.suppressionOwned || ($0.assignment == .owner && $0.suppressedProfileID == nil) }) {
            let ids = group.map(\.id)
            let rejected = Set(try Int64.fetchAll(db, sql: "SELECT person_id FROM voice_rejection WHERE turn_id IN (\(ids.map { _ in "?" }.joined(separator: ",")))", arguments: StatementArguments(ids)))
            let key = group[0].key
            let cached = SpeakerMatchCache.current?.groups[key]
            let result: SpeakerMatchCache.Entry
            if let cached, cached.turns == group, cached.profiles == profiles, cached.rejected == rejected,
               cached.threshold == tuning.matchThreshold, cached.margin == tuning.matchMargin {
                result = cached
            } else {
                var scores: [(profile: Profile, score: Float)] = []
                let eligible = profiles.filter { profile in profile.personID.map { !rejected.contains($0) } ?? true }
                if let centroid = Self.centroid(group) {
                    for profile in eligible {
                        guard let target = profile.centroid else { continue }
                        let score = VoiceMath.cosine(centroid, target)
                        if let negative = profile.negatives.map({ VoiceMath.cosine(centroid, $0) }).max(), negative >= score { continue }
                        scores.append((profile, score))
                    }
                }
                scores.sort { $0.score > $1.score }
                // PPL3 and VR2: the batch voice picks the candidate for all its clean turns. Short fingerprints are noisy:
                // per-turn vetoes lose valid labels without reducing wrong matches (tools/voice-eval). The batch still
                // respects profile counter-examples and the owner's "Not them" rejections. Mixed or training-blocked turns
                // are never named here. Each turn keeps its own score as confidence; nothing under 0.75 is learned
                // (`rebuildAutomaticSamples`). DB1 caches the result.
                var assignments: [Int64: SpeakerMatchCache.Assignment] = [:]
                if let best = scores.first, best.score >= tuning.matchThreshold,
                   best.score - (scores.dropFirst().first?.score ?? -1) >= tuning.matchMargin, let target = best.profile.centroid {
                    for turn in group {
                        guard let vector = turn.embedding else { continue }
                        let score = VoiceMath.cosine(vector, target)
                        assignments[turn.id] = .init(person: best.profile.personID, suppressed: best.profile.personID == nil ? best.profile.id : nil, confidence: Double(score))
                    }
                }
                result = .init(turns: group, profiles: profiles, rejected: rejected, threshold: tuning.matchThreshold, margin: tuning.matchMargin,
                               assignments: assignments)
                SpeakerMatchCache.current?.groups[key] = result
            }
            decided.append((group, result))
        }
        // NA1: a person named only by the owner's tags keeps competing above (the voice stays unnamed) but is never named.
        let manual = try namingOff(db)
        if !manual.isEmpty {
            decided = decided.map { item in
                let result = item.result
                return (group: item.group, result: SpeakerMatchCache.Entry(
                    turns: result.turns, profiles: result.profiles, rejected: result.rejected, threshold: result.threshold,
                    margin: result.margin, assignments: result.assignments.filter { $0.value.person.map { !manual.contains($0) } ?? true }))
            }
        }
        let refused = try Self.secondLabelsOfOnePass(db, decided)
        for (group, result) in decided {
            var unmatched: [Int64] = []
            for turn in group {
                // Refusal prevents a new double name; it does not rewrite a name already stored. Besides preserving
                // old transcripts, this avoids re-running profile learning and re-uploading their mirror documents.
                if refused.contains(turn.key) { continue }
                guard let match = result.assignments[turn.id] else { unmatched.append(turn.id); continue }
                guard turn.personID != match.person || turn.suppressedProfileID != match.suppressed || turn.assignment != .auto
                        || turn.confidence != match.confidence || turn.ownerConfirmed else { continue }
                try db.execute(sql: "UPDATE speaker_turn SET person_id=?,suppressed_profile_id=?,assignment='auto',owner_confirmed=0,confidence=? WHERE id=?",
                               arguments: [match.person, match.suppressed, match.confidence, turn.id])
            }
            if !unmatched.isEmpty { try setNone(db, turnIDs: unmatched) }
        }
    }
    /// One diarizer pass names different people under different labels (the rule `carry` and `VoiceSuggestions` keep):
    /// an automatic match never gives a person a second label of one pass. A label that holds the person there outside
    /// this match (an owner tag, or a turn this match does not decide) keeps them; otherwise the closest label does.
    /// Only automatic guesses are refused, never a row the owner made: and once the owner's own tags or a merge put the
    /// person under several labels of the pass, the rule does not apply to them there.
    /// Returns the batch voices whose new match is refused; their stored rows are left untouched.
    /// A refused group whose stored name is a different person keeps that name and skips every write.
    private static func secondLabelsOfOnePass(_ db: Database, _ decided: [(group: [Turn], result: SpeakerMatchCache.Entry)]) throws -> Set<Turn.Key> {
        struct Pass: Hashable { let segmentID: Int64; let start: Int64 }
        struct Claim { let person: Int64; let key: Turn.Key; let score: Double }
        var claims: [Pass: [Claim]] = [:], claimOfTurn: [Int64: Claim] = [:]
        for (group, result) in decided {
            let matches = group.compactMap { result.assignments[$0.id] }
            guard let person = matches.lazy.compactMap(\.person).first else { continue }
            let key = group[0].key
            let claim = Claim(person: person, key: key, score: matches.map(\.confidence).max() ?? 0)
            claims[Pass(segmentID: key.segmentID, start: key.batchStart), default: []].append(claim)
            for turn in group { claimOfTurn[turn.id] = claim }
        }
        let clearedTurnIDs = Set(decided.filter { group, result in
            group.compactMap { result.assignments[$0.id]?.person }.isEmpty
        }.flatMap { $0.group.map(\.id) })
        var refused = Set<Turn.Key>()
        for (pass, candidates) in claims {
            // Every stored name reserves its label before new claims compete. Deciding rows are included because a
            // refused claim keeps its stored name; excluding it could let a closer unnamed label take the person first
            // and then preserve the refused stored name as a duplicate. A group with no person claim is excluded: its
            // old automatic name is about to be cleared, so it must not block a new claim in the same match.
            // A single turn named inside a set-aside voice (MX1) or by a line tag (LT1) names that turn only and reserves no
            // label: the clear voice of the same person is still named, as on the server.
            let rows = try Row.fetchAll(db, sql: "SELECT id,batch_label,person_id,assignment FROM speaker_turn WHERE segment_id=? AND batch_start=? AND person_id IS NOT NULL AND NOT (training_blocked=1 AND mixed_clip=0)",
                                        arguments: [pass.segmentID, pass.start])
            // Release review L2 (#443): a group this match moves to another person is rewritten unless its move is refused,
            // so its stored name of the old person does not reserve that person here (it once blocked the right label
            // until the next rematch). A move that is refused keeps its stored name, which then reserves it as before: the
            // groups whose move was refused are put back and the claims run again. Each round puts at least one back.
            var kept = Set<Turn.Key>(), round = Set<Turn.Key>()
            while true {
                var holders: [Int64: Set<String>] = [:], ownerLabels: [Int64: Set<String>] = [:], moving = Set<Turn.Key>()
                for row in rows {
                    let id: Int64 = row["id"]
                    guard !clearedTurnIDs.contains(id) else { continue }
                    let person: Int64 = row["person_id"], label: String = row["batch_label"], assignment: String = row["assignment"]
                    if assignment == "owner" { ownerLabels[person, default: []].insert(label) }
                    if let claim = claimOfTurn[id], claim.person != person, !kept.contains(claim.key) { moving.insert(claim.key); continue }
                    holders[person, default: []].insert(label)
                }
                // Where the owner's own tags (or a merge of the people they tagged) put the person under two or more labels
                // of this pass, the owner has said its labels are not different people for them: nothing is refused.
                let ownerJoined = Set(ownerLabels.filter { $0.value.count > 1 }.keys)
                round = []
                for claim in candidates.sorted(by: { ($0.score, $1.key.label) > ($1.score, $0.key.label) }) where !ownerJoined.contains(claim.person) {
                    if let labels = holders[claim.person], !labels.contains(claim.key.label) { round.insert(claim.key); continue }
                    holders[claim.person, default: []].insert(claim.key.label)
                }
                let refusedMoves = round.intersection(moving)
                if refusedMoves.isEmpty { break }
                kept.formUnion(refusedMoves)
            }
            refused.formUnion(round)
        }
        return refused
    }
    /// Every voice the owner has not tagged, matched again against the current profiles.
    /// Issue 150: a conversation's carried-over names (`carryTag`) fail this library-wide gate by design, so the
    /// conversations whose auto names it clears get their carry-over derived again from the settled profiles, for every
    /// person the owner tagged in them.
    func rematch(_ db: Database) throws {
        let named = Set(try Int64.fetchAll(db, sql: "SELECT id FROM speaker_turn WHERE assignment='auto' AND person_id IS NOT NULL"))
        try match(db, try Row.fetchAll(db, sql: "SELECT * FROM speaker_turn WHERE suppression_owned=0 AND (assignment<>'owner' OR person_id IS NULL)").map(Turn.init(row:)))
        try rebuildAutomaticSamples(db)
        if !named.isEmpty {
            let stillNamed = Set(try Int64.fetchAll(db, sql: "SELECT id FROM speaker_turn WHERE person_id IS NOT NULL"))
            try carryTagsAgain(db, clearedTurnIDs: named.subtracting(stillNamed).sorted())
        }
        try assignPendingClusters(db)
        // VOICE2: a tagged voice's other clear batches in its library cluster, every conversation.
        try carryClusterTags(db)
    }
    /// Centroids are computed from samples, so retracting a sample immediately rebuilds
    /// both people's voices. Automatic evidence stays weaker than explicit evidence.
    ///
    /// WR1: this runs on every committed batch. Rewriting every `owner_auto` sample would bump `change_seq`
    /// and wake voiceprint sync for unchanged rows. Write only the rows that differ after `prune`; a rebuild
    /// with nothing new writes nothing.
    /// The kept set is the rewrite's: this rebuild's matches (the newest `maxOwnerSamples` automatic turns at 0.75 or
    /// more), ranked oldest turn first because the rewrite inserted the newest first, and then the profile's other
    /// `owner_auto` samples, newest first, up to `maxOwnerSamples` and to what the profile's confirmed samples leave of
    /// `maxSamples`.
    func rebuildAutomaticSamples(_ db: Database, personID: Int64? = nil) throws {
        let profiles = try profiles(db)
        for profile in profiles where personID == nil || profile.personID == personID {
            guard let person = profile.personID, profile.centroid != nil else { continue }
            let explicit = try Row.fetchAll(db, sql: Self.eligibleSamplesSQL + " AND v.profile_id=? AND v.kind='tagged'", arguments: [profile.id]).count
            let recorded = try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM voice_sample WHERE profile_id=? AND turn_id IS NULL AND kind<>'negative')", arguments: [profile.id]) ?? false
            let weight = explicit >= 3 || recorded ? 0.25 : 0.1
            let candidates = try Row.fetchAll(db, sql: """
                SELECT * FROM speaker_turn t WHERE person_id=? AND assignment='auto' AND confidence>=0.75 AND mixed_clip=0 AND training_blocked=0 AND suppressed_profile_id IS NULL
                  AND NOT EXISTS(SELECT 1 FROM voice_rejection r WHERE r.turn_id=t.id AND r.person_id=t.person_id)
                ORDER BY id DESC LIMIT ?
                """, arguments: [person, tuning.maxOwnerSamples]).map(Turn.init(row:))
            try writeAutomaticSamples(db, profileID: profile.id, candidates: candidates, weight: weight)
            try prune(db, profileID: profile.id)
        }
    }
    /// One profile's `owner_auto` rows made equal to `wanted`, writing only what differs. A kept row keeps its id and
    /// `created_at`; a row whose weight changed (a third confirmation, a recorded sample) is updated in place.
    private func writeAutomaticSamples(_ db: Database, profileID: Int64, candidates: [Turn], weight: Double) throws {
        // `prune` drops a confirmed voice's extra samples first, so the room below is what its later limits leave.
        try pruneConfirmedVoices(db, profileID: profileID)
        let confirmed = try Int.fetchOne(db, sql: "SELECT count(*) FROM voice_sample WHERE profile_id=? AND kind='tagged' AND enrollment_id IS NULL",
                                         arguments: [profileID]) ?? 0
        let room = min(tuning.maxOwnerSamples, max(0, tuning.maxSamples - confirmed))
        struct Wanted { let turnID: Int64; let embedding: Data; let weight: Double }
        let wanted = candidates.compactMap { turn in
            turn.embedding.map { Wanted(turnID: turn.id, embedding: VoiceMath.encode($0), weight: min(turn.seconds, 10) * weight) }
        }.sorted { $0.turnID < $1.turnID }
        let matched = Set(wanted.map(\.turnID))
        let existing = try Row.fetchAll(db, sql: "SELECT id,turn_id,embedding,weight FROM voice_sample WHERE profile_id=? AND kind='owner_auto' ORDER BY id DESC",
                                        arguments: [profileID])
        let byTurn = Dictionary(grouping: existing.filter { ($0["turn_id"] as Int64?).map(matched.contains) == true }, by: { $0["turn_id"] as Int64 })
        let others = existing.filter { ($0["turn_id"] as Int64?).map(matched.contains) != true }
        var stale = others.dropFirst(max(0, room - wanted.count)).map { $0["id"] as Int64 }
        for (rank, sample) in wanted.enumerated() {
            var rows = byTurn[sample.turnID] ?? []
            guard rank < room else { stale += rows.map { $0["id"] as Int64 }; continue }
            if let same = rows.firstIndex(where: { ($0["embedding"] as Data?) == sample.embedding && ($0["weight"] as Double?) == sample.weight }) {
                rows.remove(at: same)
            } else if let first = rows.first {
                rows.removeFirst()
                try db.execute(sql: "UPDATE voice_sample SET embedding=?,weight=?,created_at=? WHERE id=?",
                               arguments: [sample.embedding, sample.weight, now(), first["id"] as Int64])
            } else {
                try db.execute(sql: "INSERT INTO voice_sample(profile_id,turn_id,kind,embedding,weight,created_at) VALUES(?,?,'owner_auto',?,?,?)",
                               arguments: [profileID, sample.turnID, sample.embedding, sample.weight, now()])
            }
            stale += rows.map { $0["id"] as Int64 }
        }
        if !stale.isEmpty {
            try db.execute(sql: "DELETE FROM voice_sample WHERE id IN (\(stale.map { _ in "?" }.joined(separator: ",")))", arguments: StatementArguments(stale))
        }
    }

    /// The pendant wearer is the closest voice, so the loudest: when one batch voice is at least
    /// `ownerLoudnessGap` dB louder than every other voice in the batch and has `ownerMinSeconds`
    /// of speech, its turns feed the owner's profile. Once the profile exists, only a voice that
    /// already matches it is added, so one loud stranger cannot drag it away. Returns true when
    /// it added samples.
    private func learnOwner(_ db: Database, _ turns: [Turn]) throws -> Bool {
        guard try String.fetchOne(db, sql: "SELECT value FROM setting WHERE key=?", arguments: [Self.ownerLearningKey]) != "off",
              let selfID = try Int64.fetchOne(db, sql: "SELECT id FROM person WHERE is_self=1 ORDER BY id LIMIT 1") else { return false }
        let groups = Dictionary(grouping: turns, by: \.key).values.map { group -> (turns: [Turn], seconds: Double, loudness: Double) in
            let seconds = group.reduce(0) { $0 + $1.seconds }
            return (group, seconds, group.reduce(0) { $0 + $1.loudness * $1.seconds } / max(seconds, 0.001))
        }.sorted { $0.loudness > $1.loudness }
        guard groups.count >= 2, let loudest = groups.first,
              loudest.loudness - groups[1].loudness >= tuning.ownerLoudnessGap, loudest.seconds >= tuning.ownerMinSeconds,
              !loudest.turns.contains(where: { $0.suppressedProfileID != nil || $0.mixedClip || $0.trainingBlocked || ($0.personID != nil && $0.personID != selfID) }),
              let centroid = Self.centroid(loudest.turns) else { return false }
        let ids = loudest.turns.map(\.id)
        guard try !Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM voice_rejection WHERE person_id=? AND turn_id IN (\(ids.map { _ in "?" }.joined(separator: ","))))",
                                 arguments: [selfID] + StatementArguments(ids))! else { return false }
        if let existing = try profiles(db).first(where: { $0.personID == selfID }), let target = existing.centroid,
           VoiceMath.cosine(centroid, target) < tuning.matchThreshold { return false }
        let profileID = try ensureProfile(db, personID: selfID)
        for turn in loudest.turns { if let embedding = turn.embedding {
            if turn.assignment != .owner {
                try db.execute(sql: "UPDATE speaker_turn SET person_id=?,assignment='auto',confidence=1 WHERE id=?", arguments: [selfID, turn.id])
            }
            try db.execute(sql: "INSERT INTO voice_sample(profile_id,turn_id,kind,embedding,weight,created_at) VALUES(?,?,'owner_auto',?,?,?)",
                           arguments: [profileID, turn.id, VoiceMath.encode(embedding), min(turn.seconds, 10) * 0.5, now()])
        } }
        try prune(db, profileID: profileID)
        return true
    }
    func tag(_ db: Database, turnIDs: [Int64], as personID: Int64, samples: Set<Int64>? = nil) throws {
        guard try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM person WHERE id=?)", arguments: [personID])! else { throw StoreError.unknownPerson }
        try ProfileStore.requireVoiceEligible(db, personID: personID)
        let turns = try self.turns(db, ids: turnIDs)
        guard !turns.isEmpty else { throw StoreError.emptySpeaker }
        for wrong in Set(turns.compactMap(\.personID)) where wrong != personID { try reject(db, turns: turns, personID: wrong) }
        let ids = turns.map(\.id), marks = ids.map { _ in "?" }.joined(separator: ",")
        try db.execute(sql: "DELETE FROM voice_rejection WHERE person_id=? AND turn_id IN (\(marks))", arguments: [personID] + StatementArguments(ids))
        try db.execute(sql: "UPDATE speaker_turn SET person_id=?,assignment='owner',owner_confirmed=1,confidence=1,suppressed_profile_id=NULL,suppression_owned=0,mixed_clip=0,mixed_original=NULL WHERE id IN (\(marks))", arguments: [personID] + StatementArguments(ids))
        // A person the owner gave a voice to is the owner's: processing never deletes it (R57 d).
        try db.execute(sql: "UPDATE person SET owner_named=1 WHERE id=?", arguments: [personID])
        let profileID = try ensureProfile(db, personID: personID)
        let learned = samples.map { only in turns.filter { only.contains($0.id) } } ?? turns
        let learnedIDs = learned.map(\.id)
        if !learnedIDs.isEmpty {
            try db.execute(sql: "DELETE FROM voice_sample WHERE profile_id=? AND turn_id IN (\(learnedIDs.map { _ in "?" }.joined(separator: ",")))",
                           arguments: [profileID] + StatementArguments(learnedIDs))
        }
        var learnedRanges = Set<SpeakerClip>()
        for turn in learned where !turn.mixedClip && !turn.trainingBlocked {
            guard learnedRanges.insert(SpeakerClip(segmentID: turn.segmentID, audioPath: "", start: turn.start, end: turn.end)).inserted else { continue }
            if let embedding = turn.embedding {
            try db.execute(sql: "INSERT INTO voice_sample(profile_id,turn_id,kind,embedding,weight,created_at) VALUES(?,?,'tagged',?,?,?)",
                           arguments: [profileID, turn.id, VoiceMath.encode(embedding), min(turn.seconds, 10), now()])
        } }
        if try Bool.fetchOne(db, sql: "SELECT is_self FROM person WHERE id=?", arguments: [personID]) == true {
            try db.execute(sql: "DELETE FROM setting WHERE key=?", arguments: [Self.ownerLearningKey])
        }
        try prune(db, profileID: profileID)
        // Issue 150: the person's other unnamed voices in the same conversation, against the updated profile.
        try carryTag(db, turnIDs: ids, personID: personID)
    }
    /// The person loses these turns from their profile, gains them as one counter-example, and
    /// is never auto-matched to them again.
    func reject(_ db: Database, turns: [Turn], personID: Int64) throws {
        let ids = turns.map(\.id)
        try unlearn(db, turnIDs: ids, personID: personID)
        for id in ids { try db.execute(sql: "INSERT OR IGNORE INTO voice_rejection(turn_id,person_id) VALUES(?,?)", arguments: [id, personID]) }
        if let profileID = try Int64.fetchOne(db, sql: "SELECT id FROM voice_profile WHERE person_id=?", arguments: [personID]), let centroid = Self.centroid(turns) {
            try db.execute(sql: "INSERT INTO voice_sample(profile_id,turn_id,kind,embedding,weight,created_at) VALUES(?,?,'negative',?,1,?)",
                           arguments: [profileID, ids.first, VoiceMath.encode(centroid), now()])
            try prune(db, profileID: profileID)
        }
    }
    private func unlearn(_ db: Database, turnIDs: [Int64], personID: Int64) throws {
        guard !turnIDs.isEmpty else { return }
        try db.execute(sql: "DELETE FROM voice_sample WHERE kind<>'negative' AND turn_id IN (\(turnIDs.map { _ in "?" }.joined(separator: ","))) AND profile_id IN (SELECT id FROM voice_profile WHERE person_id=?)",
                       arguments: StatementArguments(turnIDs) + [personID])
    }
    func setNone(_ db: Database, turnIDs: [Int64]) throws {
        guard !turnIDs.isEmpty else { return }
        try db.execute(sql: "UPDATE speaker_turn SET person_id=NULL,assignment='none',confidence=NULL,suppressed_profile_id=NULL WHERE suppression_owned=0 AND id IN (\(turnIDs.map { _ in "?" }.joined(separator: ",")))",
                       arguments: StatementArguments(turnIDs))
    }
    func ensureProfile(_ db: Database, personID: Int64) throws -> Int64 {
        try ProfileStore.requireVoiceEligible(db, personID: personID)
        try db.execute(sql: "INSERT INTO voice_profile(person_id,created_at,updated_at) VALUES(?,?,?) ON CONFLICT(person_id) DO UPDATE SET updated_at=excluded.updated_at",
                       arguments: [personID, now(), now()])
        return try Int64.fetchOne(db, sql: "SELECT id FROM voice_profile WHERE person_id=?", arguments: [personID])!
    }
    /// Keeps a profile bounded: the newest owner-learned samples, the newest samples overall, the newest counter-examples.
    private func prune(_ db: Database, profileID: Int64) throws {
        try pruneConfirmedVoices(db, profileID: profileID)
        try db.execute(sql: "DELETE FROM voice_sample WHERE profile_id=? AND kind='owner_auto' AND id NOT IN (SELECT id FROM voice_sample WHERE profile_id=? AND kind='owner_auto' ORDER BY id DESC LIMIT ?)",
                       arguments: [profileID, profileID, tuning.maxOwnerSamples])
        try db.execute(sql: "DELETE FROM voice_sample WHERE profile_id=? AND kind<>'negative' AND enrollment_id IS NULL AND id NOT IN (SELECT id FROM voice_sample WHERE profile_id=? AND kind<>'negative' AND enrollment_id IS NULL ORDER BY kind='tagged' DESC, id DESC LIMIT ?)",
                       arguments: [profileID, profileID, tuning.maxSamples])
        try db.execute(sql: "DELETE FROM voice_sample WHERE profile_id=? AND kind='negative' AND id NOT IN (SELECT id FROM voice_sample WHERE profile_id=? AND kind='negative' ORDER BY id DESC LIMIT ?)",
                       arguments: [profileID, profileID, tuning.maxNegatives])
    }
    /// VM3: the longest few confirmed turns of each batch voice, so the profile spans many voices, not the last few.
    private func pruneConfirmedVoices(_ db: Database, profileID: Int64) throws {
        try db.execute(sql: """
            DELETE FROM voice_sample WHERE id IN (SELECT id FROM (
              SELECT v.id, ROW_NUMBER() OVER (PARTITION BY t.segment_id,t.batch_start,t.batch_label ORDER BY (t.mixed_clip=0 AND t.training_blocked=0) DESC, t.end_time-t.start_time DESC, v.id DESC) AS rank
              FROM voice_sample v JOIN speaker_turn t ON t.id=v.turn_id WHERE v.profile_id=? AND v.kind='tagged' AND v.enrollment_id IS NULL) WHERE rank>?)
            """, arguments: [profileID, tuning.maxSamplesPerVoice])
    }
    private static func people(_ db: Database, ids: Set<Int64>) throws -> [Int64: (name: String, isSelf: Bool)] {
        guard !ids.isEmpty else { return [:] }
        let list = Array(ids)
        return Dictionary(uniqueKeysWithValues: try Row.fetchAll(db, sql: "SELECT id,name,is_self FROM person WHERE id IN (\(list.map { _ in "?" }.joined(separator: ",")))",
                                                               arguments: StatementArguments(list)).map { ($0["id"] as Int64, ($0["name"] as String, $0["is_self"] as Bool)) })
    }
}
