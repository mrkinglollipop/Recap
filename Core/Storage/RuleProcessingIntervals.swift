import Foundation
import GRDB

/// RUL-E1. Milliseconds, half-open stretches; conversation end times are inclusive.
struct RuleProcessingPolicy: Equatable {
    var privateLevel: RulePrivateLevel?
    var transcriber: String?
    var isKeptPrivate: Bool { privateLevel != nil }
}

final class RuleProcessingIntervals {
    let database: RecapDatabase
    init(database: RecapDatabase) { self.database = database }

    static func policy(_ db: Database, start: Int64, end: Int64) throws -> RuleProcessingPolicy {
        let rows = try Row.fetchAll(db, sql: """
            SELECT private_level,transcriber FROM rule_processing_interval
            WHERE start_time<=? AND (end_time IS NULL OR end_time>?) ORDER BY priority,id
            """, arguments: [end, start])
        let levels = rows.compactMap { ($0["private_level"] as String?).flatMap(RulePrivateLevel.init(rawValue:)) }
        let level: RulePrivateLevel? = levels.contains(.noCloudAIOrClaude) ? .noCloudAIOrClaude : levels.first
        return RuleProcessingPolicy(privateLevel: level, transcriber: level == nil ? rows.compactMap { $0["transcriber"] as String? }.first : nil)
    }
    static func conversation(_ db: Database, id: Int64) throws -> RuleProcessingPolicy {
        guard let row = try Row.fetchOne(db, sql: "SELECT start_time,end_time FROM conversation WHERE id=?", arguments: [id]) else { return .init() }
        return try policy(db, start: row["start_time"], end: row["end_time"])
    }
    /// A segment can contain several conversations. Never upload audio from any part of a private one.
    static func segment(_ db: Database, id: Int64) throws -> RuleProcessingPolicy {
        guard let row = try Row.fetchOne(db, sql: "SELECT CAST(round(start_time*1000) AS INTEGER) AS lo,CAST(round(COALESCE(end_time,start_time)*1000) AS INTEGER) AS hi FROM segment WHERE id=?", arguments: [id]) else { return .init() }
        let start: Int64 = row["lo"], end: Int64 = row["hi"]
        var result = try policy(db, start: start, end: end)
        for c in try Row.fetchAll(db, sql: "SELECT id FROM conversation WHERE state!='merged' AND start_time<=? AND end_time>=?", arguments: [end,start]) {
            let p = try conversation(db, id: c["id"])
            if p.isKeptPrivate {
                if result.privateLevel != .noCloudAIOrClaude { result.privateLevel = p.privateLevel }
                result.transcriber = nil
            }
        }
        return result
    }
    static let privateConversationSQL = """
        EXISTS(SELECT 1 FROM rule_processing_interval rp WHERE rp.private_level IS NOT NULL
          AND rp.start_time<=c.end_time AND (rp.end_time IS NULL OR rp.end_time>c.start_time))
        """
    static func topicIsPrivate(_ db: Database, id: Int64) throws -> Bool {
        try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM conversation c JOIN conversation_thread ct ON ct.conversation_id=c.id WHERE ct.thread_id=? AND c.state!='merged' AND \(privateConversationSQL))", arguments: [id]) == true
    }
    static func jobIsPrivate(_ db: Database, kind: String, target: String, timeZone: TimeZone) throws -> Bool {
        if kind == "extract", let id = Int64(target) { return try conversation(db, id: id).isKeptPrivate }
        guard let days = RollupScopes.days(of: target, timeZone: timeZone) else { return false }
        return try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM conversation c WHERE c.state!='merged' AND c.day IN (\(days.map { _ in "?" }.joined(separator: ","))) AND \(privateConversationSQL))", arguments: StatementArguments(days)) == true
    }
    /// What one evaluation decided for each processing rule. Everything here comes from the rules and signals
    /// alone; only `apply` touches the database.
    struct Plan: Sendable {
        struct Rule: Sendable, Equatable {
            let key: String, priority: Int, level: String?, transcriber: String?, template: String?, model: String?
            let fires: Bool, ends: Bool, untilConversationEnd: Bool
        }
        let stamp: Int64
        let enabled: Set<String>
        let rules: [Rule]
        /// Everything `apply` acts on except the time.
        struct Decisions: Equatable { let enabled: Set<String>; let rules: [Rule] }
        var decisions: Decisions { Decisions(enabled: enabled, rules: rules) }
    }
    /// The decision for `time`. Updates `previous` exactly as the write it describes will.
    static func plan(engine: RecordingRuleEngine, at time: UInt64, previous: inout [String: Bool]) -> Plan {
        let date = RuleTime.date(time)
        var rules: [Plan.Rule] = []
        for (priority, rule) in engine.processingRules.enumerated() {
            let key = rule.id.uuidString
            let matches = rule.trigger.moment == .while ? engine.matches(rule, at: date) : engine.triggerMatches(rule, at: date)
            let old = previous[key]
            previous[key] = matches
            let privateLevel = rule.actions.compactMap { if case .keepPrivate(let level) = $0 { return level }; return nil }.max()
            let transcriber = rule.actions.compactMap { if case .transcribeWith(let choice) = $0 { return choice }; return nil }.first
            let template = rule.actions.compactMap { if case .recapTemplate(let uid) = $0, !uid.isEmpty { return uid }; return nil }.first
            let model = rule.actions.compactMap { if case .recapModel(let id) = $0, RoutineRecapModels.allowed(id) { return id }; return nil }.first
            let fires = rule.trigger.moment == .while ? matches : (old != nil && engine.conditionsHold(rule, at: date) && (rule.trigger.moment == .starts ? !old! && matches : old! && !matches))
            let timeMoment: Bool
            if case .time = rule.trigger.thing { timeMoment = rule.trigger.moment != .while } else { timeMoment = false }
            let ends = rule.trigger.moment == .while ? !matches : (!timeMoment && rule.trigger.moment == .starts && !engine.triggerMatches(rule, at: date))
            let untilConversationEnd: Bool
            if case .time = rule.trigger.thing { untilConversationEnd = rule.trigger.moment != .while }
            else { untilConversationEnd = rule.trigger.moment == .ends }
            rules.append(.init(key: key, priority: priority, level: privateLevel?.rawValue, transcriber: transcriber, template: template,
                               model: model, fires: fires, ends: ends, untilConversationEnd: untilConversationEnd))
        }
        return Plan(stamp: Int64(clamping: time), enabled: Set(engine.processingRules.map { $0.id.uuidString }), rules: rules)
    }
    /// Reconcile each rule independently. Keeping overlapping rows preserves precedence after one ends.
    @discardableResult
    static func apply(_ plan: Plan, _ db: Database) throws -> Bool {
        let stamp = plan.stamp
        var openedPrivateInterval = false
        for row in try Row.fetchAll(db, sql: "SELECT id,rule_id FROM rule_processing_interval WHERE end_time IS NULL") where !plan.enabled.contains(row["rule_id"] as String) {
            try db.execute(sql: "UPDATE rule_processing_interval SET end_time=MAX(start_time,?) WHERE id=?", arguments: [stamp,row["id"] as Int64])
        }
        for rule in plan.rules {
            let hasPrivate = rule.level != nil
            let active = try Row.fetchOne(db, sql: "SELECT * FROM rule_processing_interval WHERE rule_id=? AND end_time IS NULL", arguments: [rule.key])
            let changed = active.map { ($0["private_level"] as String?) != rule.level || ($0["transcriber"] as String?) != rule.transcriber || ($0["priority"] as Int) != rule.priority || ($0["template_uid"] as String?) != rule.template || ($0["recap_model"] as String?) != rule.model || ($0["until_conversation_end"] as Bool) != rule.untilConversationEnd } ?? false
            if let active, rule.ends || changed || (!hasPrivate && rule.transcriber == nil && rule.template == nil && rule.model == nil) {
                try db.execute(sql: "UPDATE rule_processing_interval SET end_time=MAX(start_time,?) WHERE id=?", arguments: [stamp,active["id"] as Int64])
            }
            if rule.fires || (active != nil && changed && !rule.ends), hasPrivate || rule.transcriber != nil || rule.template != nil || rule.model != nil, active == nil || rule.ends || changed {
                try db.execute(sql: "INSERT INTO rule_processing_interval(rule_id,start_time,private_level,transcriber,priority,until_conversation_end,template_uid,recap_model) VALUES(?,?,?,?,?,?,?,?)", arguments: [rule.key,stamp,rule.level,rule.transcriber,rule.priority,rule.untilConversationEnd,rule.template,rule.model])
                openedPrivateInterval = openedPrivateInterval || hasPrivate
            }
        }
        return openedPrivateInterval
    }
    /// Decides and writes at once. Tests and tools; the rule controller uses `write(_:)`.
    func evaluate(engine: RecordingRuleEngine, at time: UInt64, previous: inout [String: Bool]) throws {
        lastWritten = nil
        let plan = Self.plan(engine: engine, at: time, previous: &previous)
        try database.queue.write { db in
            if try Self.apply(plan, db), let root = database.storageRoot {
                try Self.eraseHostedInputs(db, in: root, stamp: plan.stamp)
            }
        }
    }
    /// The decisions this object last committed and when, or nil when unknown (none yet, or the last write failed).
    private var lastWritten: (decisions: Plan.Decisions, at: Date)?
    /// How long an unchanged plan may skip the write. A rare change from outside (an in-place restore) is then
    /// reconciled within this long, as the write on every evaluation used to do at the next one.
    static let skipFor: TimeInterval = 600
    /// The rule controller runs on the main thread, where a write can wait seconds for recaps, sync or transcription to
    /// release the database writer. Most evaluations leave the decisions unchanged (an unwatched signal, a timer, a wake).
    /// `apply` of the same decisions is a no-op: an open stretch stays open, a closed one stays closed, and a When rule
    /// fires only on the evaluation that saw its edge. Write only changed plans, synchronously: readers that gate
    /// cloud sends (Keep Private, Transcribe With) take their own snapshots and must see the new rules immediately.
    /// Other changes come from `endConversation`, which closes stretches marked `until_conversation_end`, migrations
    /// at launch before any write here, and an in-place restore bounded by `skipFor`. A closed When rule reopens only on
    /// a new edge, a changed decision; `apply` treats a changed flag as a changed stretch.
    func write(_ plans: [Plan], now: Date = Date()) {
        if let last = lastWritten, now.timeIntervalSince(last.at) < Self.skipFor,
           plans.allSatisfy({ $0.decisions == last.decisions }) { return }
        lastWritten = nil
        // A failed write is dropped, as the `try?` before it was; `lastWritten` stays nil so the next one retries.
        do {
            try database.queue.write { db in
                var openedPrivateInterval = false
                for plan in plans { openedPrivateInterval = try Self.apply(plan, db) || openedPrivateInterval }
                if openedPrivateInterval, let root = database.storageRoot {
                    try Self.eraseHostedInputs(db, in: root, stamp: plans.last?.stamp ?? 0)
                }
            }
            if let decisions = plans.last?.decisions { lastWritten = (decisions, now) }
        } catch {}
    }

    private static func eraseHostedInputs(_ db: Database, in root: URL, stamp: Int64) throws {
        let generations = try String.fetchAll(db, sql: """
            SELECT DISTINCT j.generation
              FROM setting s JOIN job j ON s.key='hosted.current.' || j.generation
             WHERE s.key >= 'hosted.current.' AND s.key < 'hosted.current/'
               AND (EXISTS(SELECT 1 FROM conversation c
                      WHERE j.kind='extract' AND c.id=CAST(j.target AS INTEGER) AND \(privateConversationSQL))
                    OR EXISTS(SELECT 1 FROM job_input i JOIN rule_processing_interval r
                         ON r.private_level IS NOT NULL AND r.start_time<=i.end_time
                         AND (r.end_time IS NULL OR r.end_time>i.start_time) WHERE i.job_id=j.id))
            """)
        for generation in generations { try ForgetSteps.cancelGeneration(db, generation: generation, at: stamp) }
        try HostedSummaryOutbox.eraseAfterTransaction(db, in: root)
    }

    /// Write Recap With: the model a routine chose for a conversation's first recap, taken at the conversation's
    /// start like a routine's template (`RecapTemplates.migrateRuleTemplates`). Nil when no routine chose one.
    static func recapModel(_ db: Database, conversation target: String) throws -> String? {
        guard let id = Int64(target) else { return nil }
        let model = try String.fetchOne(db, sql: """
            SELECT rp.recap_model FROM rule_processing_interval rp JOIN conversation c ON c.id=?
            WHERE rp.recap_model IS NOT NULL AND rp.start_time<=c.start_time AND (rp.end_time IS NULL OR rp.end_time>c.start_time)
            ORDER BY rp.priority,rp.id LIMIT 1
            """, arguments: [id])
        return model.flatMap { RoutineRecapModels.allowed($0) && AIModels.vendor(of: $0) != nil ? $0 : nil }
    }

    /// ROUT4: rebuilds the interval table with `recap_model` and a CHECK that lets a model-only stretch stand.
    /// Triggers on other tables that read this one are kept as they are (dropped and re-made from their own SQL).
    static func migrateRecapModel(_ db: Database) throws {
        let dependents = try Row.fetchAll(db, sql: """
            SELECT name,sql FROM sqlite_master WHERE type='trigger' AND tbl_name!='rule_processing_interval'
              AND sql LIKE '%rule_processing_interval%'
            """)
        for row in dependents { try db.execute(sql: "DROP TRIGGER \(row["name"] as String)") }
        try db.execute(sql: """
            CREATE TABLE rule_processing_interval_rout4(
              id INTEGER PRIMARY KEY AUTOINCREMENT, rule_id TEXT NOT NULL,
              start_time INTEGER NOT NULL CHECK(start_time>=0), end_time INTEGER CHECK(end_time>=start_time),
              private_level TEXT CHECK(private_level IN ('noCloudAI','noCloudAIOrClaude')),
              transcriber TEXT, priority INTEGER NOT NULL, until_conversation_end INTEGER NOT NULL DEFAULT 0,
              template_uid TEXT, recap_model TEXT,
              CHECK(private_level IS NOT NULL OR transcriber IS NOT NULL OR template_uid IS NOT NULL OR recap_model IS NOT NULL));
            INSERT INTO rule_processing_interval_rout4(id,rule_id,start_time,end_time,private_level,transcriber,priority,until_conversation_end,template_uid)
              SELECT id,rule_id,start_time,end_time,private_level,transcriber,priority,until_conversation_end,template_uid FROM rule_processing_interval;
            DROP TABLE rule_processing_interval;
            ALTER TABLE rule_processing_interval_rout4 RENAME TO rule_processing_interval;
            CREATE INDEX rule_processing_overlap ON rule_processing_interval(start_time,end_time);
            CREATE UNIQUE INDEX rule_processing_open ON rule_processing_interval(rule_id) WHERE end_time IS NULL;
            """)
        for (suffix, action) in [("ai", "INSERT"), ("au", "UPDATE"), ("ad", "DELETE")] {
            try db.execute(sql: "CREATE TRIGGER rule_processing_interval_seq_\(suffix) AFTER \(action) ON rule_processing_interval BEGIN UPDATE change_seq SET value=value+1 WHERE id=1; END")
        }
        for row in dependents { try db.execute(sql: row["sql"] as String) }
    }

    static func endConversation(_ db: Database, end: Int64) throws {
        try db.execute(sql: "UPDATE rule_processing_interval SET end_time=? WHERE until_conversation_end=1 AND end_time IS NULL AND start_time<=?", arguments: [end + 1,end])
    }
}
