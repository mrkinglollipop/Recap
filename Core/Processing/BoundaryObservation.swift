import Foundation
import AVFoundation
import SoundAnalysis
import GRDB

/// Conversation ending, stage 0 (`docs/handoff/briefs/conversation-ending.md` §2, §5): what the phone can
/// tell about each minute of a pendant conversation. Observation only. Nothing here opens, closes, splits,
/// hides or recaps a conversation, and neither the conversation builder nor the mirror reads this table.
enum BoundaryObservation {
    static let table = "boundary_observation"
    static let minute: Int64 = 60_000
    static let retention: Int64 = 14 * 24 * 60 * 60 * 1_000
    /// Bumped when the label rules change, so a review can tell rows made under older rules.
    static let version = 3

    /// The stage switch (off, shadow or on). The rules here only log, and `on` works as `shadow`;
    /// `off` does nothing at all, not even a read on a drain. The place cut (`PlaceBoundary`) and stage ii's
    /// soft maximum (`SoftMaximum`) apply in every mode.
    enum Mode: String, CaseIterable {
        case off, shadow, on
        /// An account key (`processing.`), so it survives Restore with the owner's other choices.
        static let key = "processing.conversationEnding"
        /// Brief §5: each stage ships defaulting to shadow, on debug and release builds alike.
        static let standard: Mode = .shadow
        var observes: Bool { self != .off }
    }

    /// The per-minute sound clip, its own switch because it decodes audio and runs SoundAnalysis.
    enum Clips: String, CaseIterable {
        /// No clip is ever decoded.
        case off
        /// Clips only during a shadow pass, which itself runs only while Recap is on screen.
        case foreground
        static let key = "processing.conversationEnding.clips"
        /// Development builds score clips in the foreground; TestFlight and App Store builds start with scoring off.
        /// Development installs are Release builds with an embedded provisioning profile (as `CrashReporting` tells
        /// them apart); Debug builds count too.
        static var standard: Clips {
            #if DEBUG
            return .foreground
            #else
            return Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision") != nil ? .foreground : .off
            #endif
        }
    }

    /// Brief §2: a minute's label. `unknown` counts as speech and confirms nothing; `basis` says why.
    enum Label: String, CaseIterable {
        case media, dictation, people, quiet, unknown
        /// Live speech for the 10-min and 3-min rules: everything but media and quiet (brief §2a).
        var isLive: Bool { self != .media && self != .quiet }
        var code: String {
            switch self {
            case .media: return "M"
            case .dictation: return "D"
            case .people: return "P"
            case .quiet: return "Q"
            case .unknown: return "U"
            }
        }
    }

    /// What is known about a minute beyond its label, so a review can still learn from `unknown`.
    enum Basis: String, CaseIterable {
        /// Words, diarization not run for the minute yet (the phone was locked; it runs on screen or overnight).
        case undiarized
        /// Media from the sound alone while diarization is pending.
        case soundOnly = "sound_only"
        /// Diarized words, but only unmatched voices and no clip that settles it.
        case unmatched
        /// The only voices are unmatched clusters coinciding with media sound (singing, TV): not a person.
        case vocalOverMedia = "vocal_over_media"
        /// The owner dictating while an unmatched vocal cluster coincided with media sound.
        case ownerOverMedia = "owner_over_media"
        /// The owner alone, under the dictation floor.
        case ownerBrief = "owner_brief"
        /// Diarized words with no voice turn at all.
        case noVoices = "no_voices"
    }

    /// Starting points to tune (brief §2a).
    struct Tuning: Equatable {
        var mediaAt = 0.5
        var speechUnder = 0.25
        /// A voice counts as present in a minute with at least this much speech.
        var voiceMs: Int64 = 1_000
        /// Dictation: the owner is the only identified voice and says at least this much (a short command counts).
        var dictationMs: Int64 = 3_000
        /// Speech of unidentified voices dictation tolerates (crosstalk, a cough).
        var strayMs: Int64 = 2_000
        /// Clip attempts per minute (the first and two retries on later passes).
        var clipTries = 3
        var clipRetryAfter: Int64 = 5 * 60_000
    }

    struct Minute: Equatable {
        var start: Int64
        /// Transcribed line time in the minute (two streams counted once).
        var lineMs: Int64 = 0
        /// Words of the lines that start in the minute (a count only).
        var words = 0
        /// The first start and the last end of the lines that start in the minute.
        var lineFirst: Int64?
        var lineLast: Int64?
        /// The owner's speech, by a sure voice match or the owner's tag.
        var ownerMs: Int64 = 0
        /// Other people matched to a person surely: their speech, and how many speak at least `voiceMs`.
        var personMs: Int64 = 0
        var personVoices = 0
        /// Unmatched voice clusters with at least `voiceMs` (a visitor, or a TV or singing voice).
        var clusterVoices = 0
        /// Speech with only a batch label or in a mixed clip.
        var unidentifiedMs: Int64 = 0
        /// Every pendant segment over the minute is diarized through it.
        var diarized = false
        var sleptMs: Int64 = 0
        /// SoundAnalysis scores of one six-second clip, `soundState` "scored" or "failed", and attempts.
        var soundSpeech: Double?
        var soundMedia: Double?
        var soundState: String?
        var soundTries = 0
        var soundAt: Int64?
        /// "still", "moving", "driving", or nil when motion is unknown or off.
        var motion: String?
        /// A place departure in the minute; nil when no place source is given (tests, the Mac lane). The phone's
        /// source reports no departures while the owner has not opted in to places, so it stores false then too.
        var departed: Bool?
        var inEvent = false

        init(start: Int64) { self.start = start }
        init(row: Row) {
            start = row["minute_start"]; lineMs = row["line_ms"]; words = row["words"]
            lineFirst = row["line_first"]; lineLast = row["line_last"]
            ownerMs = row["owner_ms"]; personMs = row["person_ms"]; personVoices = row["person_voices"]
            clusterVoices = row["cluster_voices"]; unidentifiedMs = row["unidentified_ms"]; diarized = row["diarized"]
            sleptMs = row["slept_ms"]; soundSpeech = row["sound_speech"]; soundMedia = row["sound_media"]
            soundState = row["sound_state"]; soundTries = row["sound_tries"]; soundAt = row["sound_at"]
            motion = row["motion"]; departed = row["departed"]; inEvent = row["in_event"]
        }
        func label(_ tuning: Tuning = .init()) -> Label { BoundaryObservation.classify(self, tuning: tuning).label }
        /// A minute a clip could help: words, not scored yet, attempts left, and either diarization pending or no
        /// matched person and no owner without an unmatched cluster beside them.
        func wantsSound(now: Int64, tuning: Tuning = .init()) -> Bool {
            guard soundPending(tuning) else { return false }
            return soundAt.map({ now - $0 >= tuning.clipRetryAfter }) ?? true
        }
        /// A clip could still change this minute's label: `wantsSound` without the wait between attempts. False once
        /// scored or once every attempt is spent (`saveSounds`, `failClips`), so nothing waits on it for ever.
        func soundPending(_ tuning: Tuning = .init()) -> Bool {
            guard lineMs > 0, soundState != "scored", soundTries < tuning.clipTries else { return false }
            return !diarized || (personVoices == 0 && (ownerMs == 0 || clusterVoices > 0))
        }
        /// The clip says media (singing or TV voices here are not people, as `classify` treats them).
        func mediaSound(_ tuning: Tuning = .init()) -> Bool { (soundMedia ?? 0) >= tuning.mediaAt }
    }

    /// Pure. The brief's label from one minute's evidence, and what it rests on.
    static func classify(_ m: Minute, tuning: Tuning = .init()) -> (label: Label, basis: Basis?) {
        if m.lineMs == 0 { return (.quiet, nil) }
        let mediaSound = (m.soundMedia ?? 0) >= tuning.mediaAt
        let speechSound = (m.soundSpeech ?? 1) >= tuning.speechUnder
        // Diarization pending (or partial): media from the sound alone, unless a committed turn of the owner or a matched
        // person already speaks in the minute; that veto holds before diarization finishes too.
        guard m.diarized else {
            let vetoed = m.ownerMs > 0 || m.personMs > 0
            return mediaSound && !speechSound && !vetoed ? (.media, .soundOnly) : (.unknown, .undiarized)
        }
        // (a) Media: the clip says media and not speech (mixed counts as speech), and no owner or matched person speaks.
        if m.ownerMs == 0, m.personMs == 0, mediaSound, !speechSound { return (.media, nil) }
        // An unmatched cluster that coincides with media sound is a singing or TV voice, not a second person.
        let clusters = mediaSound ? 0 : m.clusterVoices
        let owner = m.ownerMs >= tuning.voiceMs ? 1 : 0
        if owner + m.personVoices + clusters >= 2 { return (.people, nil) }
        if m.ownerMs >= tuning.dictationMs, m.personVoices == 0, clusters == 0, m.unidentifiedMs <= tuning.strayMs {
            return (.dictation, mediaSound && m.clusterVoices > 0 ? .ownerOverMedia : nil)
        }
        if m.ownerMs > 0, m.personVoices == 0, clusters == 0 { return (.unknown, .ownerBrief) }
        if mediaSound, m.clusterVoices > 0, m.ownerMs == 0, m.personVoices == 0 { return (.unknown, .vocalOverMedia) }
        if m.ownerMs == 0, m.personMs == 0, m.clusterVoices == 0, m.unidentifiedMs == 0 { return (.unknown, .noVoices) }
        return (.unknown, .unmatched)
    }

    static func minuteStart(_ time: Int64) -> Int64 {
        let r = time % minute
        return r >= 0 ? time - r : time - r - minute
    }

    // MARK: - Schema

    /// Additive: one new table, and triggers on `forgotten_range` (as DZ1's speaker-turn triggers do) that delete
    /// the minutes a forgotten range overlaps and the shadow log lines about them. No existing table or row changes.
    ///
    /// Rows hold labels, times and counts only: no audio, words, names or voice ids. The table and the
    /// `boundary_shadow` lines in `connection_event` are phone-local (not in the account snapshot or the mirror),
    /// but the full-database backup copies the whole file, so both are in the encrypted backup too.
    static func migrate(_ db: Database) throws {
        // The decision time follows '@' in a shadow line; a close summary also names its end after ' until=', and
        // every other line about a stretch of time names the time its evidence covers after ' ev_lo=' and ' ev_hi='
        // (`BoundaryShadow.detail`). A line whose evidence overlaps the forgotten time goes, however far its '@' is.
        // CAST never fails, so a malformed line reads as 0 and cannot fail the Forget.
        let at = "CAST(substr(detail,instr(detail,'@')+1,13) AS INTEGER)"
        let until = "CAST(substr(detail,instr(detail,' until=')+7,13) AS INTEGER)"
        let evidenceLo = "CAST(substr(detail,instr(detail,' ev_lo=')+7,13) AS INTEGER)"
        let evidenceHi = "CAST(substr(detail,instr(detail,' ev_hi=')+7,13) AS INTEGER)"
        let forgetLines = """
            DELETE FROM connection_event WHERE kind='boundary_shadow' AND (
              (\(at)>=new.start_time-900000 AND \(at)<new.end_time+900000)
              OR (instr(detail,' until=')>0 AND \(at)<new.end_time AND \(until)>new.start_time)
              OR (instr(detail,' ev_lo=')>0 AND instr(detail,' ev_hi=')>0 AND \(evidenceLo)<new.end_time AND \(evidenceHi)>new.start_time));
            """
        try db.execute(sql: """
            CREATE TABLE boundary_observation (
              minute_start INTEGER PRIMARY KEY NOT NULL,   -- recording wall ms, a multiple of 60000
              label TEXT NOT NULL CHECK(label IN ('media','dictation','people','quiet','unknown')),
              basis TEXT,
              line_ms INTEGER NOT NULL, words INTEGER NOT NULL, line_first INTEGER, line_last INTEGER,
              owner_ms INTEGER NOT NULL, person_ms INTEGER NOT NULL, person_voices INTEGER NOT NULL,
              cluster_voices INTEGER NOT NULL, unidentified_ms INTEGER NOT NULL,
              diarized INTEGER NOT NULL CHECK(diarized IN (0,1)), slept_ms INTEGER NOT NULL,
              sound_speech REAL, sound_media REAL, sound_state TEXT CHECK(sound_state IN ('scored','failed')),
              sound_tries INTEGER NOT NULL DEFAULT 0, sound_at INTEGER,
              motion TEXT, departed INTEGER, in_event INTEGER NOT NULL,
              version INTEGER NOT NULL, observed_at INTEGER NOT NULL);
            CREATE INDEX boundary_observation_pending ON boundary_observation(diarized, minute_start);
            CREATE TRIGGER boundary_observation_forget_ai AFTER INSERT ON forgotten_range BEGIN
              DELETE FROM boundary_observation WHERE minute_start<new.end_time AND minute_start+60000>new.start_time;
              \(forgetLines)
            END;
            CREATE TRIGGER boundary_observation_forget_au AFTER UPDATE OF start_time,end_time ON forgotten_range BEGIN
              DELETE FROM boundary_observation WHERE minute_start<new.end_time AND minute_start+60000>new.start_time;
              \(forgetLines)
            END;
            """)
    }

    // MARK: - Reading the evidence

    /// Device evidence beyond the database (BNDS6's own sources). Nil closures read as unknown.
    struct Evidence {
        var motion: ((_ lo: Int64, _ hi: Int64) -> [BoundaryMotionEvent])?
        var places: ((Database, _ lo: Int64, _ hi: Int64) throws -> [BoundaryPlaceDeparture])?
        init(motion: ((Int64, Int64) -> [BoundaryMotionEvent])? = nil,
             places: ((Database, Int64, Int64) throws -> [BoundaryPlaceDeparture])? = nil) {
            self.motion = motion; self.places = places
        }
        init(source: ContextBoundary.Source?) {
            self.init(motion: source?.motion, places: source?.places)
        }
    }

    struct Observed {
        var minutes: [Minute]
        /// Per minute, identified voices other than the owner and their speech (in memory only, never stored).
        var others: [Int64: [String: Int64]]
    }

    /// One turn's voice. Keys stay in memory for the participant rule and are never stored or logged.
    struct Voice {
        enum Kind { case owner, person, cluster, unidentified }
        let start: Int64
        let end: Int64
        let kind: Kind
        let key: String?
    }

    /// Fresh evidence for the minutes covering [lo, hi). Sound fields are carried over from stored rows;
    /// everything else is recomputed, so late diarization counts.
    static func read(_ db: Database, from lo: Int64, to hi: Int64, evidence: Evidence = .init(),
                     tuning: Tuning = .init()) throws -> Observed {
        let first = minuteStart(lo), last = minuteStart(max(lo, hi - 1)), end = last + minute
        var minutes = stride(from: first, through: last, by: Int(minute)).map(Minute.init(start:))
        func index(_ time: Int64) -> Int? { time >= first && time < end ? Int((time - first) / minute) : nil }
        func indices(_ a: Int64, _ b: Int64) -> ClosedRange<Int>? {
            let lo = max(a, first), hi = min(b, end)
            guard hi > lo, let i = index(lo), let j = index(hi - 1) else { return nil }
            return i...j
        }

        // Lines: text is read only to count words.
        var lineSpans = Array(repeating: [(Int64, Int64)](), count: minutes.count)
        for row in try lines(db, from: first, to: end) {
            let a: Int64 = row["lo"], raw: Int64 = row["hi"], b = max(a, raw)
            if let i = index(a) {
                minutes[i].words += (row["text"] as String).split(whereSeparator: { $0.isWhitespace }).count
                minutes[i].lineFirst = min(minutes[i].lineFirst ?? a, a)
                minutes[i].lineLast = max(minutes[i].lineLast ?? b, b)
            }
            if let range = indices(a, max(b, a + 1)) { for i in range { lineSpans[i].append((a, b)) } }
        }
        var voiceSpans = Array(repeating: [Voice](), count: minutes.count)
        for voice in try voices(db, from: first, to: end) {
            if let range = indices(voice.start, voice.end) { for i in range { voiceSpans[i].append(voice) } }
        }
        let segments = try Row.fetchAll(db, sql: """
            SELECT CAST(round(s.start_time*1000) AS INTEGER) AS start_ms, CAST(round(s.end_time*1000) AS INTEGER) AS end_ms,
              COALESCE(d.through_ms,0) AS through_ms
            FROM segment s LEFT JOIN diarization_progress d ON d.segment_id=s.id
            WHERE s.import_id IS NULL AND s.start_time<? AND (s.end_time IS NULL OR s.end_time>?)
            """, arguments: [Double(end) / 1000, Double(first) / 1000])
        let sleeps = try ConversationRules.sleeps(db, from: first, to: end)
        let events: [(Int64, Int64)] = try Row.fetchAll(db, sql: "SELECT start_time,end_time FROM calendar_event WHERE start_time<? AND end_time>?",
                                                        arguments: [end, first]).map { ($0["start_time"], $0["end_time"]) }
        // Motion is a stream of transitions: a minute takes the latest one before its end (up to 6 h back).
        let motion = (evidence.motion?(first - 6 * 3_600_000, end) ?? [])
            .map { (time: BoundaryMotionSnapshot.milliseconds($0.start), event: $0) }.sorted { $0.time < $1.time }
        let departures = try evidence.places?(db, first, end)
        var saved: [Int64: Minute] = [:]
        for row in try Row.fetchAll(db, sql: "SELECT * FROM boundary_observation WHERE minute_start>=? AND minute_start<?", arguments: [first, end]) {
            let m = Minute(row: row); saved[m.start] = m
        }

        var others: [Int64: [String: Int64]] = [:]
        for i in minutes.indices {
            let lo = minutes[i].start, hi = lo + minute
            let spans = voiceSpans[i]
            func ms(_ kind: Voice.Kind) -> Int64 { covered(spans.filter { $0.kind == kind }.map { ($0.start, $0.end) }, lo, hi) }
            minutes[i].lineMs = covered(lineSpans[i], lo, hi)
            minutes[i].ownerMs = ms(.owner)
            minutes[i].personMs = ms(.person)
            minutes[i].unidentifiedMs = ms(.unidentified)
            var perVoice: [String: (kind: Voice.Kind, ms: Int64)] = [:]
            for voice in spans {
                guard let key = voice.key else { continue }
                perVoice[key, default: (kind: voice.kind, ms: 0)].ms += max(0, min(hi, voice.end) - max(lo, voice.start))
            }
            minutes[i].personVoices = perVoice.values.filter { $0.kind == .person && $0.ms >= tuning.voiceMs }.count
            minutes[i].clusterVoices = perVoice.values.filter { $0.kind == .cluster && $0.ms >= tuning.voiceMs }.count
            let nonOwner = perVoice.filter { $0.value.kind != .owner && $0.value.ms > 0 }.mapValues { $0.ms }
            if !nonOwner.isEmpty { others[lo] = nonOwner }
            let over = segments.filter { ($0["start_ms"] as Int64) < hi && (($0["end_ms"] as Int64?) ?? hi) > lo }
            minutes[i].diarized = !over.isEmpty && over.allSatisfy { ($0["through_ms"] as Int64) >= min(hi, ($0["end_ms"] as Int64?) ?? hi) }
            minutes[i].sleptMs = ConversationRules.slept(sleeps, from: lo, to: hi)
            minutes[i].inEvent = events.contains { $0.0 < hi && $0.1 > lo }
            minutes[i].motion = motion.last(where: { $0.time < hi }).flatMap { motionWord($0.event) }
            if let departures { minutes[i].departed = departures.contains { $0.time >= lo && $0.time < hi } }
            if let old = saved[lo] {
                minutes[i].soundSpeech = old.soundSpeech; minutes[i].soundMedia = old.soundMedia
                minutes[i].soundState = old.soundState; minutes[i].soundTries = old.soundTries; minutes[i].soundAt = old.soundAt
            }
        }
        return Observed(minutes: minutes, others: others)
    }

    /// The minutes over [lo, hi) with no stored row and no forgotten time: never observed (a conversation that ran
    /// and closed while Recap was off screen). Forgotten minutes never get a row, so they are not missing.
    static func unobserved(_ db: Database, from lo: Int64, to hi: Int64) throws -> [Int64] {
        let first = minuteStart(lo), end = minuteStart(max(lo, hi - 1)) + minute
        let have = try Set(Int64.fetchAll(db, sql: "SELECT minute_start FROM boundary_observation WHERE minute_start>=? AND minute_start<?",
                                          arguments: [first, end]))
        let ranges: [(Int64, Int64)] = try Row.fetchAll(db, sql: "SELECT start_time,end_time FROM forgotten_range WHERE start_time<? AND end_time>?",
                                                        arguments: [end, first]).map { ($0["start_time"], $0["end_time"]) }
        return stride(from: first, to: end, by: Int(minute)).filter { time in
            !have.contains(time) && !ranges.contains { $0.0 < time + minute && $0.1 > time }
        }
    }

    static func motionWord(_ event: BoundaryMotionEvent) -> String? {
        if event.flags.contains(.automotive) && event.confidence != .low { return "driving" }
        if !event.flags.isDisjoint(with: [.walking, .running, .cycling, .automotive]) { return "moving" }
        return event.flags.contains(.stationary) ? "still" : nil
    }

    /// The key prefix of an unmatched voice cluster in `Observed.others` (a matched person's starts with "p").
    static let clusterPrefix = "v"

    /// The longest wall-clock time one transcript chunk or speaker turn can cover, in ms. Both are cut from one
    /// batch of decoded frames (`TranscriptionCoordinator.process`, `SegmentBatcher.nextBatch`,
    /// `SpeakerDiarizationPass.diarize`): at most 30,000 frames (600 s of audio), each at most 2 s after the one
    /// before it, or the batch ends. So a row covers at most 29,999 × 2 s + 20 ms of wall time; a Forget only
    /// shortens one, and imported text is never read here. Not 600 s: short gaps in the audio stretch a batch.
    /// The reads below start this far before the window so SQLite walks the start-time index from there, not
    /// from the first row ever recorded; they return exactly the rows the unbounded query would.
    static let longestSpanMs: Int64 = 60_000_000

    /// Pendant transcript lines overlapping [first, end): `lo`/`hi` in wall ms and `text`, by start.
    static func lines(_ db: Database, from first: Int64, to end: Int64) throws -> [Row] {
        try Row.fetchAll(db, sql: """
            SELECT CAST(round(t.start_time*1000) AS INTEGER) AS lo, CAST(round(t.end_time*1000) AS INTEGER) AS hi, t.text
            FROM transcript_chunk t JOIN segment s ON s.id=t.segment_id
            WHERE s.import_id IS NULL AND t.start_time>=? AND t.start_time<? AND t.end_time>? ORDER BY t.start_time,t.id
            """, arguments: [Double(first - longestSpanMs) / 1000, Double(end) / 1000, Double(first) / 1000])
    }

    /// Turns, mapped the way `BoundaryInteractionReader.read` maps them. Named columns only: no embeddings.
    static func voices(_ db: Database, from first: Int64, to end: Int64) throws -> [Voice] {
        let rows = try Row.fetchAll(db, sql: """
            SELECT t.start_time,t.end_time,t.person_id,t.assignment,t.confidence,t.voice_cluster,t.mixed_clip,
              COALESCE(p.is_self,0) AS is_owner,v.kind AS disposition_kind,v.reason AS disposition_reason
            FROM speaker_turn t JOIN segment s ON s.id=t.segment_id
            LEFT JOIN person p ON p.id=t.person_id LEFT JOIN voice_profile v ON v.id=t.suppressed_profile_id
            WHERE s.import_id IS NULL AND t.start_time>=? AND t.start_time<? AND t.end_time>?
            ORDER BY t.start_time,t.end_time,t.id
            """, arguments: [first - longestSpanMs, end, first])
        struct Turn { let start: Int64; let end: Int64; let person: Int64?; let cluster: Int64?; let mixed: Bool; let owner: Bool; let sure: Bool }
        var turns: [Turn] = []
        for row in rows {
            let person: Int64? = row["person_id"], mixed: Bool = row["mixed_clip"], confidence: Double? = row["confidence"]
            let stored: String = row["assignment"]
            let assignment = person == nil ? ConversationSpeaker.Assignment.none
                : (ConversationSpeaker.Assignment(rawValue: stored) ?? ConversationSpeaker.Assignment.none)
            let knownNonPerson = (row["disposition_kind"] as String?) == "non_person" && (row["disposition_reason"] as String?) != nil && !mixed
            guard !knownNonPerson else { continue }
            let sure = !mixed && (assignment == .owner || (assignment == .auto && (confidence ?? 0) >= VoiceLabels.sureAt))
            turns.append(Turn(start: row["start_time"], end: row["end_time"], person: person, cluster: row["voice_cluster"],
                              mixed: mixed, owner: (row["is_owner"] as Bool) && sure, sure: sure))
        }
        // A cluster the owner is surely matched in is the owner, not a second voice.
        let ownerClusters = Set(turns.filter(\.owner).compactMap(\.cluster))
        return turns.map { turn -> Voice in
            let ownerCluster = turn.cluster.map { ownerClusters.contains($0) } ?? false
            if turn.owner || (ownerCluster && !turn.mixed && !(turn.sure && turn.person != nil)) {
                return Voice(start: turn.start, end: turn.end, kind: .owner, key: "owner")
            }
            if let person = turn.person, turn.sure { return Voice(start: turn.start, end: turn.end, kind: .person, key: "p\(person)") }
            if let cluster = turn.cluster, !turn.mixed { return Voice(start: turn.start, end: turn.end, kind: .cluster, key: clusterPrefix + "\(cluster)") }
            return Voice(start: turn.start, end: turn.end, kind: .unidentified, key: nil)
        }
    }

    /// Milliseconds of [lo, hi) covered by the spans, overlaps counted once.
    static func covered(_ spans: [(Int64, Int64)], _ lo: Int64, _ hi: Int64) -> Int64 {
        var cursor = lo, total: Int64 = 0
        for (a, b) in spans.sorted(by: { $0.0 < $1.0 }) {
            let from = max(a, cursor), to = min(b, hi)
            if to > from { total += to - from; cursor = to }
        }
        return total
    }

    // MARK: - Storing

    static func stored(_ db: Database, from lo: Int64, to hi: Int64) throws -> [Minute] {
        try Row.fetchAll(db, sql: "SELECT * FROM boundary_observation WHERE minute_start>=? AND minute_start<? ORDER BY minute_start",
                         arguments: [minuteStart(lo), minuteStart(max(lo, hi - 1)) + minute]).map(Minute.init(row:))
    }

    /// Writes these minutes (the caller passes only the ones that changed).
    static func write(_ db: Database, _ minutes: [Minute], now: Int64, tuning: Tuning = .init()) throws {
        for m in minutes {
            let (label, basis) = classify(m, tuning: tuning)
            try db.execute(sql: """
                INSERT OR REPLACE INTO boundary_observation(minute_start,label,basis,line_ms,words,line_first,line_last,owner_ms,person_ms,
                  person_voices,cluster_voices,unidentified_ms,diarized,slept_ms,sound_speech,sound_media,sound_state,sound_tries,sound_at,
                  motion,departed,in_event,version,observed_at)
                VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
                """, arguments: [m.start, label.rawValue, basis?.rawValue, m.lineMs, m.words, m.lineFirst, m.lineLast, m.ownerMs, m.personMs,
                                 m.personVoices, m.clusterVoices, m.unidentifiedMs, m.diarized, m.sleptMs, m.soundSpeech, m.soundMedia,
                                 m.soundState, m.soundTries, m.soundAt, m.motion, m.departed, m.inEvent, version, now])
        }
    }

    static func prune(_ db: Database, now: Int64) throws {
        try db.execute(sql: "DELETE FROM boundary_observation WHERE minute_start<?", arguments: [now - retention])
    }

    /// The minutes that overlap no forgotten range (one query over their span). Forget widens a range by UPDATE as
    /// well as adding one, and an open chain is re-observed, so every write of minutes filters through this.
    static func unforgotten(_ db: Database, _ minutes: [Minute]) throws -> [Minute] {
        guard let lo = minutes.map(\.start).min(), let last = minutes.map(\.start).max() else { return minutes }
        let ranges: [(Int64, Int64)] = try Row.fetchAll(db, sql: "SELECT start_time,end_time FROM forgotten_range WHERE start_time<? AND end_time>?",
                                                        arguments: [last + minute, lo]).map { ($0["start_time"], $0["end_time"]) }
        guard !ranges.isEmpty else { return minutes }
        return minutes.filter { m in !ranges.contains { $0.0 < m.start + minute && $0.1 > m.start } }
    }

    /// What `forgotten_range` holds, as a fingerprint: a Forget that adds, widens or removes a range changes it.
    static func forgetMark(_ db: Database) throws -> [Int64] {
        guard let row = try Row.fetchOne(db, sql: """
            SELECT count(*) AS n,COALESCE(MAX(id),0) AS top,COALESCE(SUM(start_time),0) AS starts,COALESCE(SUM(end_time),0) AS ends
            FROM forgotten_range
            """) else { return [] }
        let n: Int64 = row["n"], top: Int64 = row["top"], starts: Int64 = row["starts"], ends: Int64 = row["ends"]
        return [n, top, starts, ends]
    }

    // MARK: - Sound (one bounded clip per minute, up to three attempts)

    struct ClipRequest: Equatable {
        struct Source: Equatable {
            let path: String; let start: Int64; let end: Int64; let forgotten: [ForgottenRange]
            /// The segment is still recording, so audio missing from the clip may still arrive.
            var open = false
        }
        let minute: Int64
        let start: Int64
        let sources: [Source]
        var end: Int64 { start + BoundarySoundWindows.duration }
    }

    /// The six seconds from the minute's first line (clamped inside the minute) over the pendant audio files.
    static func clipRequest(_ db: Database, minute m: Minute) throws -> ClipRequest? {
        let start = min(max(m.lineFirst ?? m.start, m.start), m.start + minute - BoundarySoundWindows.duration)
        let end = start + BoundarySoundWindows.duration
        let rows = try Row.fetchAll(db, sql: """
            SELECT id,audio_path,CAST(round(start_time*1000) AS INTEGER) AS start_ms,CAST(round(COALESCE(end_time,?)*1000) AS INTEGER) AS end_ms,
              end_time IS NULL AS is_open
            FROM segment WHERE import_id IS NULL AND audio_path IS NOT NULL AND start_time<? AND (end_time IS NULL OR end_time>?)
            ORDER BY start_time,id LIMIT 3
            """, arguments: [Double(end) / 1000, Double(end) / 1000, Double(start) / 1000])
        guard !rows.isEmpty else { return nil }
        let sources = try rows.map { row -> ClipRequest.Source in
            let forgotten = try Row.fetchAll(db, sql: "SELECT start_time,end_time FROM forgotten_range WHERE segment_id=?", arguments: [row["id"] as Int64])
                .map { ForgottenRange(start: $0["start_time"], end: $0["end_time"]) }
            return .init(path: row["audio_path"], start: row["start_ms"], end: row["end_ms"], forgotten: forgotten, open: row["is_open"])
        }
        // Forgotten audio is never scored.
        if sources.contains(where: { $0.forgotten.contains { $0.start < end && $0.end > start } }) { return nil }
        return ClipRequest(minute: m.start, start: start, sources: sources)
    }

    /// Exactly six fully observed seconds of 16 kHz PCM, or nil. The capture file has no index to seek by, so
    /// the reader walks record headers and skips payloads before the clip without decoding them
    /// (`decodeFromMilliseconds`, by arrival time). At most `maximumFrames` decoded frames (two minutes of
    /// audio) per file: synced pendant-storage audio arrives long after it was recorded, so most of its clips
    /// stop at the cap and are left unscored at once (`ClipFailure.final`).
    static let maximumFrames = 6_000
    static func clip(_ request: ClipRequest, root: URL) -> [Int16]? {
        if case .success(let samples) = clipResult(request, root: root) { return samples }
        return nil
    }

    /// Why no clip: `retry` may work on a later pass (a file that would not open, audio still arriving in a
    /// recording segment); `final` will not (damaged audio, the frame cap, audio missing from closed segments).
    enum ClipFailure: Error { case retry, final }

    static func clipResult(_ request: ClipRequest, root: URL) -> Result<[Int16], ClipFailure> {
        let lo = request.start, hi = request.end
        var samples = Array(repeating: Int16(0), count: Int(hi - lo) * 16)
        var seen = Array(repeating: false, count: Int(hi - lo))
        var unopened = false, capped = false
        for source in request.sources where source.start < hi && source.end > lo {
            let url = TranscriptRepository.audioURL(path: source.path, root: root)
            var corrupt = false
            guard let reader = try? SegmentAudioReader(url: url, onUndecodable: { corrupt = true }, maskedRanges: source.forgotten,
                                                       decodeFromMilliseconds: UInt64(max(0, lo - 100))) else { unopened = true; continue }
            var visited = 0, passed = false
            // Only the last frame of a group was recorded; the frames before it are loss concealment the decoder
            // invented for missing packets, never evidence (as `BoundarySoundWindows.read`).
            while visited < maximumFrames, let group = try? reader.nextGroup(), let frame = group.last {
                visited += group.count
                let wall = Int64(clamping: frame.wallMilliseconds)
                if wall >= hi { passed = true; break }
                let from = max(lo, wall), to = min(hi, wall + 20)
                guard from < to, frame.samples.count == 320 else { continue }
                for time in from..<to where !seen[Int(time - lo)] {
                    seen[Int(time - lo)] = true
                    for k in 0..<16 { samples[Int(time - lo) * 16 + k] = frame.samples[Int(time - wall) * 16 + k] }
                }
            }
            if corrupt { return .failure(.final) }
            if visited >= maximumFrames && !passed { capped = true }
        }
        if seen.allSatisfy({ $0 }) { return .success(samples) }
        if capped { return .failure(.final) }
        return .failure(unopened || request.sources.contains(where: { $0.open }) ? .retry : .final)
    }

    /// One SoundAnalysis request reused for every clip of a pass. Scores as `ConversationLearningAudio`:
    /// speech and media (music, television, radio, singing) independently.
    final class Scorer {
        private let request: SNClassifySoundRequest
        private let format: AVAudioFormat
        init?() {
            guard let request = try? SNClassifySoundRequest(classifierIdentifier: .version1),
                  let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1) else { return nil }
            self.request = request; self.format = format
        }
        private final class Observer: NSObject, SNResultsObserving {
            var values: [ConversationLearningAudio.SoundScores] = []
            var failed = false
            func request(_ request: SNRequest, didProduce result: SNResult) {
                guard let result = result as? SNClassificationResult else { return }
                func score(_ matches: (String) -> Bool) -> Double {
                    result.classifications.filter { matches($0.identifier) }.map(\.confidence).max() ?? 0
                }
                values.append(.init(speech: score { $0 == "speech" || $0.hasSuffix("_speech") || $0 == "conversation" },
                                    media: score { $0 == "music" || $0.contains("television") || $0 == "radio" || $0 == "singing" }))
            }
            func request(_ request: SNRequest, didFailWithError error: Error) { failed = true }
            func requestDidComplete(_ request: SNRequest) {}
        }
        func score(_ samples: [Int16]) -> ConversationLearningAudio.SoundScores? {
            guard !samples.isEmpty, samples.count <= 96_000,
                  let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
                  let channel = buffer.floatChannelData?[0] else { return nil }
            buffer.frameLength = AVAudioFrameCount(samples.count)
            for index in samples.indices { channel[index] = Float(samples[index]) / 32768 }
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("ce0-\(UUID().uuidString).caf")
            defer { try? FileManager.default.removeItem(at: url) }
            let observer = Observer()
            do {
                do {
                    let file = try AVAudioFile(forWriting: url, settings: format.settings)
                    try file.write(from: buffer)
                }
                let analyzer = try SNAudioFileAnalyzer(url: url)
                try analyzer.add(request, withObserver: observer)
                analyzer.analyze()
            } catch { return nil }
            guard !observer.failed, !observer.values.isEmpty else { return nil }
            return .init(speech: observer.values.map(\.speech).max() ?? 0, media: observer.values.map(\.media).max() ?? 0)
        }
    }

    /// Stores each clip's scores, or one more failed attempt (all attempts at once for a minute in `exhausted`,
    /// whose clip can never be made), and the minute's new label, unless audio in the clip was forgotten meanwhile.
    static func saveSounds(_ db: Database, _ results: [(request: ClipRequest, scores: ConversationLearningAudio.SoundScores?)],
                           exhausted: Set<Int64> = [], now: Int64, tuning: Tuning = .init()) throws {
        for (request, scores) in results {
            let forgotten = try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM forgotten_range WHERE start_time<? AND end_time>?)",
                                              arguments: [request.end, request.start]) ?? true
            guard !forgotten, var m = try Row.fetchOne(db, sql: "SELECT * FROM boundary_observation WHERE minute_start=?",
                                                       arguments: [request.minute]).map(Minute.init(row:)) else { continue }
            m.soundTries = scores == nil && exhausted.contains(request.minute) ? max(m.soundTries + 1, tuning.clipTries) : m.soundTries + 1
            m.soundAt = now
            if let scores { m.soundSpeech = scores.speech; m.soundMedia = scores.media; m.soundState = "scored" } else { m.soundState = "failed" }
            let (label, basis) = classify(m, tuning: tuning)
            try db.execute(sql: "UPDATE boundary_observation SET sound_speech=?,sound_media=?,sound_state=?,sound_tries=?,sound_at=?,label=?,basis=? WHERE minute_start=?",
                           arguments: [m.soundSpeech, m.soundMedia, m.soundState, m.soundTries, m.soundAt, label.rawValue, basis?.rawValue, m.start])
        }
    }

    /// One failed attempt for minutes no clip could even be planned for (no pendant audio over them), so the
    /// pending selection stops returning them after `clipTries` passes.
    static func failClips(_ db: Database, minutes: [Int64], now: Int64) throws {
        for start in minutes {
            try db.execute(sql: """
                UPDATE boundary_observation SET sound_state='failed',sound_tries=sound_tries+1,sound_at=?
                WHERE minute_start=? AND (sound_state IS NULL OR sound_state='failed')
                """, arguments: [now, start])
        }
    }
}

/// The two stage-0 choices, read from `AccountSettings` once and then kept in memory, so a drain never reads
/// the database to learn that the shadow pass is off. The Diagnostics screen writes through `set`.
final class ConversationEndingSettings: @unchecked Sendable {
    static let shared = ConversationEndingSettings()
    private let lock = NSLock()
    private var cachedMode: BoundaryObservation.Mode?
    private var cachedClips: BoundaryObservation.Clips?
    private let settings: () -> AccountSettings
    init(settings: @escaping () -> AccountSettings = { .standard }) { self.settings = settings }

    var mode: BoundaryObservation.Mode {
        lock.lock(); defer { lock.unlock() }
        if let cachedMode { return cachedMode }
        let value = settings().string(forKey: BoundaryObservation.Mode.key).flatMap(BoundaryObservation.Mode.init(rawValue:)) ?? .standard
        cachedMode = value
        return value
    }
    var clips: BoundaryObservation.Clips {
        lock.lock(); defer { lock.unlock() }
        if let cachedClips { return cachedClips }
        let value = settings().string(forKey: BoundaryObservation.Clips.key).flatMap(BoundaryObservation.Clips.init(rawValue:)) ?? .standard
        cachedClips = value
        return value
    }
    func set(mode: BoundaryObservation.Mode) {
        settings().set(mode.rawValue, forKey: BoundaryObservation.Mode.key)
        lock.lock(); cachedMode = mode; lock.unlock()
    }
    func set(clips: BoundaryObservation.Clips) {
        settings().set(clips.rawValue, forKey: BoundaryObservation.Clips.key)
        lock.lock(); cachedClips = clips; lock.unlock()
    }
    /// Forgets the cached values (tests; a Restore installed in place, `AccountCoordinator.finishRestore`).
    func reload() {
        lock.lock(); cachedMode = nil; cachedClips = nil; lock.unlock()
    }
}
