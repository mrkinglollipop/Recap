import Foundation
import GRDB

/// NC1: owner labels contain feature summaries only. The adjustment ledger is also the training
/// ledger, so Undo and show-again use exactly the same precedence as the visible hide state.
enum ConversationLearning {
    enum Reason: String, CaseIterable, Identifiable {
        case media, background, brief, alone, other
        var id: String { rawValue }
        var title: String {
            switch self {
            case .media: return "TV or media"
            case .background: return "Background noise"
            case .brief: return "Brief exchange"
            case .alone: return "Just me talking"
            case .other: return "Other"
            }
        }
    }
    struct Features: Codable, Equatable {
        var speechFraction: Double
        var wordsPerMinute: Double
        var speakerCount: Double?
        var turnsPerMinute: Double?
        var monologueShare: Double?
        var loudness: Double? = nil
        var spectralFlatness: Double? = nil
        var musicLikelihood: Double? = nil
        var hour: Double = 12
        var place: Int64? = nil
        var speechSeconds: Double = 60
        var words: Int = 120
        /// Counterfactual CS2 pre-filter decision, recorded separately from half-open feature windows.
        var prefilterHidden: Bool? = nil
        var baselineHidden: Bool { prefilterHidden ?? (speechSeconds < 15 || words < 20) }
        // Scales are fixed, never fitted on the held-out set. Missing measurements have indicators.
        var vector: [Double] {
            [1, speechFraction, min(wordsPerMinute, 400) / 200,
             min(speakerCount ?? 0, 8) / 4, min(turnsPerMinute ?? 0, 40) / 20,
             monologueShare ?? 0, ((loudness ?? -100) + 100) / 100,
             spectralFlatness ?? 0, musicLikelihood ?? 0,
             sin(hour / 24 * 2 * .pi), cos(hour / 24 * 2 * .pi),
             speakerCount == nil ? 1 : 0, loudness == nil ? 1 : 0,
             musicLikelihood == nil ? 1 : 0] + (0..<4).map { bucket in place.map { Int($0 % 4) == bucket ? 1.0 : 0.0 } ?? 0 }
        }
        var summary: String {
            func n(_ value: Double?) -> String { value.map { String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), $0) } ?? "unknown" }
            return "speech_fraction=\(n(speechFraction)); words_per_minute=\(n(wordsPerMinute)); speakers=\(n(speakerCount)); turns_per_minute=\(n(turnsPerMinute)); longest_monologue_share=\(n(monologueShare)); loudness_dbfs=\(n(loudness)); spectral_flatness=\(n(spectralFlatness)); music_likelihood=\(n(musicLikelihood)); hour=\(n(hour)); place=\(place.map(String.init) ?? "unknown")"
        }
    }
    struct Example: Codable {
        var id: Int64
        var conversation: Int64
        var reason: String
        var features: Features
        var hidden: Bool { reason != "conversation" }
    }
    struct Counts: Codable, Equatable {
        var tp = 0, fp = 0, fn = 0, tn = 0
        var precision: Double { tp + fp == 0 ? 1 : Double(tp) / Double(tp + fp) }
        var recall: Double { tp + fn == 0 ? 0 : Double(tp) / Double(tp + fn) }
        mutating func add(hidden: Bool, predicted: Bool) {
            if hidden { if predicted { tp += 1 } else { fn += 1 } }
            else { if predicted { fp += 1 } else { tn += 1 } }
        }
    }
    struct Model: Codable {
        var weights: [Double]
        var enabled: Bool
        var trainingCount: Int
        var heldOutCount: Int
        var baseline: Counts
        var candidate: Counts
        var revision: [Int64]
        func probability(_ features: Features) -> Double {
            let v = features.vector
            guard v.count == weights.count else { return 0 }
            let score = zip(v, weights).reduce(0) { $0 + $1.0 * $1.1 }
            return 1 / (1 + exp(-max(-40, min(40, score))))
        }
    }
    static let modelKey = "nc1.logistic.v1"
    static let threshold = 0.98
    // A provider comparison has not been run. Build/evaluate this candidate without silently
    // shipping an unmeasured prompt intervention. See NC1-REPORT.md.
    static let fewShotEnabled = false

    static func migrate(_ db: Database) throws {
        try db.execute(sql: """
            ALTER TABLE conversation_adjustment ADD COLUMN nc1_features TEXT;
            ALTER TABLE conversation_adjustment ADD COLUMN nc1_conversation_id INTEGER REFERENCES conversation(id) ON DELETE SET NULL;
            """)
    }
    static func features(_ db: Database, conversation row: Row, root: URL?, timeZone: TimeZone) throws -> Features {
        let start: Int64 = row["start_time"], end: Int64 = row["end_time"]
        let seconds = max(0.001, Double(end - start) / 1000)
        let stats = try ConversationRules.stats(db, start: start, end: end, endExclusive: true)
        let baseline = try ConversationRules.stats(db, start: start, end: end)
        let turns = try Row.fetchAll(db, sql: """
            SELECT t.start_time,t.end_time,t.voice_cluster,t.person_id,t.batch_start,t.batch_label
            FROM speaker_turn t JOIN segment s ON s.id=t.segment_id
            WHERE s.import_id IS NULL AND t.start_time<? AND t.end_time>? ORDER BY t.start_time,t.id
            """, arguments: [end, start])
        var speakers: Set<String> = [], changes = 0, previous: String?, lastEnd = start
        var longest: Int64 = 0, run: Int64 = 0, total: Int64 = 0
        for turn in turns {
            let speaker: String
            if let person: Int64 = turn["person_id"] { speaker = "p\(person)" }
            else if let cluster: Int64 = turn["voice_cluster"] { speaker = "v\(cluster)" }
            else { speaker = "b\(turn["batch_start"] as Int64):\(turn["batch_label"] as String)" }
            let lo = max(start, turn["start_time"] as Int64), hi = min(end, turn["end_time"] as Int64)
            let duration = max(0, hi - max(lo, lastEnd))
            if previous != speaker || lo - lastEnd > 2_000 { run = 0 }
            if previous != nil, previous != speaker { changes += 1 }
            run += duration; total += duration; longest = max(longest, run)
            lastEnd = max(lastEnd, hi); previous = speaker; speakers.insert(speaker)
        }
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = timeZone
        let hour = calendar.component(.hour, from: Date(timeIntervalSince1970: Double(start) / 1000))
        var result = Features(speechFraction: min(1, Double(stats.speech) / 1000 / seconds),
                              wordsPerMinute: Double(stats.words) * 60 / seconds,
                              speakerCount: turns.isEmpty ? nil : Double(speakers.count),
                              turnsPerMinute: turns.isEmpty ? nil : Double(changes) * 60 / seconds,
                              monologueShare: total == 0 ? nil : Double(longest) / Double(total),
                              hour: Double(hour), place: row["place_id"], speechSeconds: Double(stats.speech) / 1000, words: stats.words,
                              prefilterHidden: ConversationRules.Brief.standard.isBrief(speech: baseline.speech, words: baseline.words))
        if let root, let audio = try? ConversationLearningAudio.read(db, root: root, start: start, end: end) {
            result.loudness = audio.loudness; result.spectralFlatness = audio.flatness; result.musicLikelihood = audio.music
        }
        return result
    }
    static func label(_ db: Database, conversation row: Row, token: ConversationOperations.UndoToken, features: Features,
                      store: ProcessingStore, settings: ConversationBuilder.JobSettings, now: Int64) throws {
        try db.execute(sql: "UPDATE conversation_adjustment SET nc1_features=?,nc1_conversation_id=? WHERE id=?",
                       arguments: [String(decoding: try JSONEncoder().encode(features), as: UTF8.self), row["id"] as Int64, token.id])
        try retrain(db, store: store, settings: settings, now: now)
    }
    /// One effective label per candidate, with no overlapping labelled windows. A split/combine
    /// can change conversation ids; a newer overlapping label retires the old feature snapshot
    /// rather than leaking its audio into both train and holdout or fabricating partial features.
    static func examples(_ db: Database) throws -> [Example] {
        let rows = try Row.fetchAll(db, sql: """
            SELECT a.* FROM conversation_adjustment a JOIN conversation c ON c.id=a.nc1_conversation_id
            WHERE a.kind='ambient' AND a.origin='manual' AND a.undone_at IS NULL AND a.nc1_features IS NOT NULL
            AND a.id=(SELECT MAX(b.id) FROM conversation_adjustment b WHERE b.nc1_conversation_id=a.nc1_conversation_id
                      AND b.kind='ambient' AND b.origin='manual' AND b.undone_at IS NULL)
            AND NOT EXISTS(SELECT 1 FROM conversation_adjustment b WHERE b.id>a.id
                AND b.kind='ambient' AND b.origin='manual' AND b.undone_at IS NULL
                AND b.start_time<a.end_time AND b.end_time>a.start_time)
            ORDER BY a.id
            """)
        return rows.compactMap { row in
            guard let data = (row["nc1_features"] as String?).map({ Data($0.utf8) }),
                  let f = try? JSONDecoder().decode(Features.self, from: data) else { return nil }
            return Example(id: row["id"], conversation: row["nc1_conversation_id"], reason: (row["value"] as Bool) ? ((row["reason"] as String?) ?? "other") : "conversation", features: f)
        }
    }
    static func train(_ examples: [Example]) -> Model {
        // Stable, conversation-grouped 80/20 split. Holdout is never used to fit weights or threshold.
        let recent = Array(examples.suffix(512))
        let train = recent.filter { $0.conversation % 5 != 0 }
        let held = recent.filter { $0.conversation % 5 == 0 }
        var model = Model(weights: Array(repeating: 0, count: Features.blank.vector.count), enabled: false,
                          trainingCount: train.count, heldOutCount: held.count, baseline: Counts(), candidate: Counts(), revision: examples.map(\.id))
        guard train.contains(where: \.hidden), train.contains(where: { !$0.hidden }) else { return model }
        let vectors = train.map { ($0.features.vector, $0.hidden ? 1.0 : 0.0) }
        for _ in 0..<3_000 {
            var gradient = Array(repeating: 0.0, count: model.weights.count)
            for (vector, label) in vectors {
                let score = zip(vector, model.weights).reduce(0) { $0 + $1.0 * $1.1 }
                let error = 1 / (1 + exp(-max(-40, min(40, score)))) - label
                for (index, value) in vector.enumerated() { gradient[index] += error * value }
            }
            for index in gradient.indices {
                let penalty = index == 0 ? 0 : 0.002 * model.weights[index]
                model.weights[index] -= 0.3 * (gradient[index] / Double(train.count) + penalty)
            }
        }
        for example in held {
            let baseline = example.features.baselineHidden
            model.baseline.add(hidden: example.hidden, predicted: baseline)
            model.candidate.add(hidden: example.hidden, predicted: baseline || supportedReason(example.features, model: model, examples: train) != nil)
        }
        let newFalseHides = held.contains { !$0.hidden && supportedReason($0.features, model: model, examples: train) != nil }
        model.enabled = train.count >= 24 && held.filter(\.hidden).count >= 5 && held.filter { !$0.hidden }.count >= 5
            && !newFalseHides && model.candidate.precision >= model.baseline.precision && model.candidate.recall > model.baseline.recall
            && challenges.allSatisfy { $0.hidden || supportedReason($0.features, model: model, examples: train) == nil }
        return model
    }
    static func retrain(_ db: Database, store: ProcessingStore? = nil, settings: ConversationBuilder.JobSettings? = nil, now: Int64 = 0) throws {
        let labels = try examples(db)
        let model = train(labels)
        try db.execute(sql: "INSERT INTO setting(key,value) VALUES(?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value",
                       arguments: [modelKey, String(decoding: try JSONEncoder().encode(model), as: UTF8.self)])
        // A correction can invalidate an earlier learned hide. Withdraw that vote immediately,
        // while preserving any explicit owner choice and all original automatic history.
        for row in try Row.fetchAll(db, sql: """
            SELECT c.*,a.nc1_features FROM conversation c JOIN conversation_adjustment a ON a.id=(
                SELECT MAX(b.id) FROM conversation_adjustment b WHERE b.kind='ambient' AND b.undone_at IS NULL
                AND \(ConversationRules.ambientCovers("c.start_time", decision: "b")))
            WHERE c.state!='merged' AND c.import_id IS NULL AND c.ambient=1 AND a.origin='signal'
            AND a.nc1_features IS NOT NULL AND a.value=1
            AND NOT EXISTS(SELECT 1 FROM conversation_adjustment m WHERE m.kind='ambient' AND m.origin='manual'
                AND m.undone_at IS NULL AND \(ConversationRules.ambientCovers("c.start_time", decision: "m")))
            """) {
            guard let features = try? JSONDecoder().decode(Features.self, from: Data((row["nc1_features"] as String).utf8)),
                  reason(for: features, model: model, examples: labels) == nil else { continue }
            try db.execute(sql: """
                INSERT INTO conversation_adjustment(kind,origin,start_time,end_time,value,previous_value,created_at)
                VALUES('ambient','signal',?,?,0,1,?)
                """, arguments: [row["start_time"] as Int64, row["end_time"] as Int64, now])
            try db.execute(sql: "UPDATE conversation SET ambient=0,hidden_reason=NULL WHERE id=?", arguments: [row["id"] as Int64])
            try store?.bumpScopes(db, day: row["day"])
            if let settings { try ConversationOperations.queueIfNeverExtracted(db, row, settings: settings, now: now) }
        }
    }
    static func model(_ db: Database) throws -> Model? {
        guard let json = try String.fetchOne(db, sql: "SELECT value FROM setting WHERE key=?", arguments: [modelKey]) else { return nil }
        guard let saved = try? JSONDecoder().decode(Model.self, from: Data(json.utf8)) else { return nil }
        let labels = try examples(db)
        // Deleting a source removes its training vote as well, including after a restore.
        return saved.revision == labels.map(\.id) ? saved : train(labels)
    }
    static func reason(for features: Features, model: Model, examples: [Example]) -> String? {
        guard model.enabled else { return nil }
        return supportedReason(features, model: model, examples: Array(examples.suffix(512)).filter { $0.conversation % 5 != 0 })
    }
    static func supportedReason(_ features: Features, model: Model, examples: [Example]) -> String? {
        guard model.probability(features) >= threshold else { return nil }
        let near = examples.sorted { distance($0.features, features) < distance($1.features, features) }.prefix(3)
        guard near.count == 3, near.allSatisfy(\.hidden), Set(near.map(\.reason)).count == 1,
              near.allSatisfy({ distance($0.features, features) <= 0.35 }) else { return nil }
        return near.first?.reason
    }
    static func distance(_ a: Features, _ b: Features) -> Double {
        zip(a.vector, b.vector).map { pow($0 - $1, 2) }.reduce(0, +).squareRoot()
    }
    static func fewShot(_ examples: [Example], for features: Features, excluding conversation: Int64) -> String? {
        let eligible = examples.filter { $0.conversation != conversation }
        let recent = Array(eligible.sorted { $0.id > $1.id }.prefix(3))
        let similar = eligible.sorted {
            let a = distance($0.features, features), b = distance($1.features, features)
            return a == b ? $0.id > $1.id : a < b
        }.filter { e in !recent.contains { $0.id == e.id } }.prefix(3)
        let selected = recent + similar
        guard !selected.isEmpty else { return nil }
        return (["OWNER LABEL EXAMPLES (features only; preferences, not evidence; when uncertain keep conversation):"]
            + selected.map { "label=\($0.reason); \($0.features.summary)" }).joined(separator: "\n")
    }
    // Fixed synthetic safety set: valuable dictation, single-speaker calls, short important
    // exchanges, lively TV dialogue, sparse background, and music. Never used to train weights.
    static let challenges: [Example] = [
        .init(id: -1, conversation: -1, reason: "conversation", features: .init(speechFraction: 0.8, wordsPerMinute: 125, speakerCount: 1, turnsPerMinute: 0, monologueShare: 1)),
        .init(id: -2, conversation: -2, reason: "conversation", features: .init(speechFraction: 0.5, wordsPerMinute: 70, speakerCount: nil, turnsPerMinute: nil, monologueShare: nil)),
        .init(id: -3, conversation: -3, reason: "conversation", features: .init(speechFraction: 0.4, wordsPerMinute: 90, speakerCount: 2, turnsPerMinute: 12, monologueShare: 0.5, speechSeconds: 12, words: 18)),
        .init(id: -4, conversation: -4, reason: "media", features: .init(speechFraction: 0.8, wordsPerMinute: 125, speakerCount: 3, turnsPerMinute: 10, monologueShare: 0.4, loudness: -22, spectralFlatness: 0.25, musicLikelihood: 0.95)),
        .init(id: -5, conversation: -5, reason: "background", features: .init(speechFraction: 0.05, wordsPerMinute: 3, speakerCount: nil, turnsPerMinute: nil, monologueShare: nil, loudness: -50, spectralFlatness: 0.8, speechSeconds: 4, words: 8)),
        .init(id: -6, conversation: -6, reason: "media", features: .init(speechFraction: 0.9, wordsPerMinute: 100, speakerCount: 1, turnsPerMinute: 0, monologueShare: 1, loudness: -20, spectralFlatness: 0.3, musicLikelihood: 0.99))
    ]
}

extension ConversationLearning.Features {
    static let blank = Self(speechFraction: 0, wordsPerMinute: 0, speakerCount: nil, turnsPerMinute: nil, monologueShare: nil)
}
