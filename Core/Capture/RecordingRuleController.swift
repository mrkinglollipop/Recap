import Foundation
import Combine
import GRDB

/// The owner's rules live in the account database. The defaults copies remain for one release so a downgrade
/// can still find them; the database marker distinguishes an intentional empty list from a pre-Rules snapshot.
final class RecordingRuleStore: ObservableObject {
    static let pauseWhileChargingID = UUID(uuidString: "8E5BDF67-8634-4EDA-94EC-5B60F5F6A702")!
    static let key = "recording.rules.v2"
    static let legacyKey = "recording.rules"
    /// Only a store over the account database is kept (audit P25-1). One made while storage could not open (a
    /// background launch before the first unlock) would read and write the defaults copy for the rest of the run, so
    /// it serves only until storage opens; the capture runtime starts its rules after that, on the kept store.
    static var shared: RecordingRuleStore {
        sharedLock.lock(); defer { sharedLock.unlock() }
        if let kept = keptShared { return kept }
        if case .success(let storage) = RecapStorage.shared {
            let store = RecordingRuleStore(defaults: .standard, database: storage.database)
            keptShared = store
            return store
        }
        if let fallback = fallbackShared { return fallback }
        let fallback = RecordingRuleStore(defaults: .standard)
        fallbackShared = fallback
        return fallback
    }
    private static let sharedLock = NSLock()
    nonisolated(unsafe) private static var keptShared: RecordingRuleStore?
    nonisolated(unsafe) private static var fallbackShared: RecordingRuleStore?
    @Published private(set) var rules: [RecordingRule]
    private let defaults: UserDefaults
    private let database: RecapDatabase?
    private var observation: (any DatabaseCancellable)?
    private var lastCommittedSequence: Int64 = 0
    /// Without a database, rows of the defaults list this build cannot read keep their bytes and places through edits.
    private var undecodableDefaultsRows: [(position: Int, body: Data)] = []

    private struct Snapshot: Equatable {
        let sequence: Int64
        let rules: [RecordingRule]
        let defaultsCopied: Bool
    }

    private struct DefaultsSnapshot {
        let rules: [RecordingRule]
        let undecodableRows: [(position: Int, body: Data)]
        /// The saved list is there but could not be split into rows: it is left alone and never marked copied.
        var unreadable = false
    }

    init(defaults: UserDefaults, database: RecapDatabase? = nil) {
        self.defaults = defaults; self.database = database
        let defaultsSnapshot = Self.defaultsRules(defaults)
        let defaultsRules = defaultsSnapshot.rules
        undecodableDefaultsRows = defaultsSnapshot.undecodableRows
        if let database, let snapshot = try? Self.read(database) {
            lastCommittedSequence = snapshot.sequence
            if snapshot.defaultsCopied || !snapshot.rules.isEmpty || defaultsSnapshot.unreadable {
                rules = snapshot.rules
            } else {
                rules = defaultsRules
                if (try? Self.write(defaultsRules, undecodableRows: defaultsSnapshot.undecodableRows, to: database)) != nil {
                    try? Self.markDefaultsCopied(database)
                    lastCommittedSequence = (try? Self.sequence(database)) ?? lastCommittedSequence
                }
            }
        } else {
            rules = defaultsRules
        }
        if let database {
            observation = ValueObservation.tracking { db -> Snapshot in
                let rules = try Row.fetchAll(db, sql: "SELECT body FROM rule ORDER BY position").compactMap { row in
                    let body: Data = row["body"]
                    return try? JSONDecoder().decode(RecordingRule.self, from: body)
                }
                let sequence = try Int64.fetchOne(db, sql: "SELECT value FROM change_seq WHERE id=1") ?? 0
                let copied = try Bool.fetchOne(db, sql: "SELECT defaults_copied FROM rule_store_state WHERE id=1") ?? false
                return Snapshot(sequence: sequence, rules: rules, defaultsCopied: copied)
            }.start(in: database.queue, onError: { _ in }, onChange: { [weak self] snapshot in
                guard let self, snapshot.sequence >= self.lastCommittedSequence else { return }
                if !snapshot.defaultsCopied {
                    let fallback = Self.defaultsRules(self.defaults)
                    if fallback.unreadable {
                        self.lastCommittedSequence = snapshot.sequence
                        if self.rules != snapshot.rules { self.rules = snapshot.rules }
                        return
                    }
                    if snapshot.rules.isEmpty, (!fallback.rules.isEmpty || !fallback.undecodableRows.isEmpty),
                       (try? Self.write(fallback.rules, undecodableRows: fallback.undecodableRows, to: database)) != nil {
                        try? Self.markDefaultsCopied(database)
                        self.lastCommittedSequence = (try? Self.sequence(database)) ?? snapshot.sequence
                        self.rules = fallback.rules
                        return
                    }
                    try? Self.markDefaultsCopied(database)
                }
                self.lastCommittedSequence = snapshot.sequence
                if self.rules != snapshot.rules { self.rules = snapshot.rules }
            })
        }
    }
    static func migrate(_ legacy: Data) -> [RecordingRule] {
        ((try? JSONDecoder().decode([RecordingRuleV1].self, from: legacy)) ?? []).map(\.migrated)
    }
    private static func defaultsRules(_ defaults: UserDefaults) -> DefaultsSnapshot {
        if let data = defaults.data(forKey: key) {
            // Row by row: one row this build cannot read is kept and skipped, never the whole list.
            guard let rows = jsonArrayRows(data) ?? reserializedRows(data) else {
                return DefaultsSnapshot(rules: [], undecodableRows: [], unreadable: true)
            }
            var rules: [RecordingRule] = []
            var undecodableRows: [(position: Int, body: Data)] = []
            for (position, row) in rows.enumerated() {
                if let rule = try? JSONDecoder().decode(RecordingRule.self, from: row) { rules.append(rule) }
                else { undecodableRows.append((position, row)) }
            }
            return DefaultsSnapshot(rules: rules, undecodableRows: undecodableRows)
        }
        guard let data = defaults.data(forKey: Self.legacyKey) else { return DefaultsSnapshot(rules: [], undecodableRows: []) }
        let migrated = migrate(data)
        if let encoded = try? JSONEncoder().encode(migrated) { defaults.set(encoded, forKey: key) }
        return DefaultsSnapshot(rules: migrated, undecodableRows: [])
    }
    /// The list's rows re-serialized one by one, for a list the byte splitter below cannot follow.
    private static func reserializedRows(_ data: Data) -> [Data]? {
        guard let rows = (try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])) as? [Any] else { return nil }
        return rows.map { row in
            (try? JSONSerialization.data(withJSONObject: row, options: [.fragmentsAllowed])) ?? Data("null".utf8)
        }
    }
    /// The defaults list with each row this build cannot read put back, byte for byte, at its place.
    private static func defaultsList(_ rules: [RecordingRule], keeping undecodable: [(position: Int, body: Data)]) -> Data? {
        var rows: [Data] = []
        for rule in rules {
            guard let row = try? JSONEncoder().encode(rule) else { return nil }
            rows.append(row)
        }
        for row in undecodable.sorted(by: { $0.position < $1.position }) {
            rows.insert(row.body, at: min(row.position, rows.count))
        }
        var list = Data("[".utf8)
        for (index, row) in rows.enumerated() {
            if index > 0 { list.append(Data(",".utf8)) }
            list.append(row)
        }
        list.append(Data("]".utf8))
        return list
    }
    /// Splits a top-level JSON array without re-encoding its elements, so a row from a newer build keeps its bytes.
    private static func jsonArrayRows(_ data: Data) -> [Data]? {
        let bytes = Array(data)
        var index = 0
        func whitespace(_ byte: UInt8) -> Bool { byte == 0x20 || byte == 0x09 || byte == 0x0a || byte == 0x0d }
        while index < bytes.count, whitespace(bytes[index]) { index += 1 }
        guard index < bytes.count, bytes[index] == 0x5b else { return nil }
        index += 1
        var rows: [Data] = []
        while true {
            while index < bytes.count, whitespace(bytes[index]) { index += 1 }
            guard index < bytes.count else { return nil }
            if bytes[index] == 0x5d { return rows }
            let start = index
            var depth = 0
            var quoted = false
            var escaped = false
            while index < bytes.count {
                let byte = bytes[index]
                if quoted {
                    if escaped { escaped = false }
                    else if byte == 0x5c { escaped = true }
                    else if byte == 0x22 { quoted = false }
                } else if byte == 0x22 { quoted = true }
                else if byte == 0x7b || byte == 0x5b { depth += 1 }
                else if byte == 0x7d || byte == 0x5d {
                    if depth == 0 { break }
                    depth -= 1
                } else if byte == 0x2c, depth == 0 { break }
                index += 1
            }
            guard !quoted, index > start else { return nil }
            var end = index
            while end > start, whitespace(bytes[end - 1]) { end -= 1 }
            rows.append(Data(bytes[start..<end]))
            guard index < bytes.count else { return nil }
            if bytes[index] == 0x2c { index += 1 }
            else if bytes[index] == 0x5d { return rows }
            else { return nil }
        }
    }
    private static func read(_ database: RecapDatabase) throws -> Snapshot {
        try database.queue.read { db in
            let rules = try Row.fetchAll(db, sql: "SELECT body FROM rule ORDER BY position").compactMap { row in
                let body: Data = row["body"]
                return try? JSONDecoder().decode(RecordingRule.self, from: body)
            }
            return Snapshot(sequence: try Int64.fetchOne(db, sql: "SELECT value FROM change_seq WHERE id=1") ?? 0,
                            rules: rules,
                            defaultsCopied: try Bool.fetchOne(db, sql: "SELECT defaults_copied FROM rule_store_state WHERE id=1") ?? false)
        }
    }
    private static func markDefaultsCopied(_ database: RecapDatabase) throws {
        try database.queue.write { try $0.execute(sql: "UPDATE rule_store_state SET defaults_copied=1 WHERE id=1") }
    }
    private static func sequence(_ database: RecapDatabase) throws -> Int64 {
        try database.queue.read { try Int64.fetchOne($0, sql: "SELECT value FROM change_seq WHERE id=1") ?? 0 }
    }
    private static func write(_ rules: [RecordingRule], undecodableRows: [(position: Int, body: Data)] = [],
                              to database: RecapDatabase) throws {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        try database.queue.write { db in
            let rows = try Row.fetchAll(db, sql: "SELECT id,body,position,created_at FROM rule")
            let decoded = rows.compactMap { row -> (String, RecordingRule)? in
                let body: Data = row["body"]
                return (try? JSONDecoder().decode(RecordingRule.self, from: body)).map { (row["id"], $0) }
            }
            let wanted = Set(rules.map { $0.id.uuidString.lowercased() })
            for (id, _) in decoded where !wanted.contains(id) {
                try db.execute(sql: "DELETE FROM rule WHERE id=?", arguments: [id])
            }
            // Move known rows away from their final positions first. Undecodable rows keep their bytes and metadata.
            let unknownPositions = Set(rows.compactMap { row -> Int? in
                let body: Data = row["body"]
                return (try? JSONDecoder().decode(RecordingRule.self, from: body)) == nil ? row["position"] : nil
            }).union(undecodableRows.map(\.position))
            let temporaryStart = (try Int.fetchOne(db, sql: "SELECT MAX(position) FROM rule") ?? 0) + 1
            for (offset, pair) in decoded.enumerated() {
                try db.execute(sql: "UPDATE rule SET position=? WHERE id=?", arguments: [temporaryStart + offset, pair.0])
            }
            for (offset, row) in undecodableRows.enumerated() {
                let object = (try? JSONSerialization.jsonObject(with: row.body)) as? [String: Any]
                let id = (object?["id"] as? String) ?? "future-default-\(offset)"
                let enabled = (object?["enabled"] as? Bool) ?? true
                try db.execute(sql: "INSERT OR IGNORE INTO rule(id,position,enabled,body,created_at,updated_at) VALUES(?,?,?,?,?,?)",
                               arguments: [id.lowercased(), row.position, enabled, row.body, now, now])
            }
            // A rule turned back on counts as made now (`created_at`): a filing step never files the conversations
            // recorded while it was off. Apply to Earlier Recaps still files them on request.
            var position = 0
            for rule in rules {
                while unknownPositions.contains(position) { position += 1 }
                let body = try JSONEncoder().encode(rule)
                try db.execute(sql: """
                    INSERT INTO rule(id,position,enabled,body,created_at,updated_at) VALUES(?,?,?,?,?,?)
                    ON CONFLICT(id) DO UPDATE SET position=excluded.position,enabled=excluded.enabled,
                      body=excluded.body,updated_at=excluded.updated_at,
                      created_at=CASE WHEN rule.enabled=0 AND excluded.enabled=1 THEN excluded.created_at ELSE rule.created_at END
                    """, arguments: [rule.id.uuidString.lowercased(), position, rule.enabled, body, now, now])
                position += 1
            }
            try RoutineReminders.syncSince(db, rules: rules, now: now)
            try RoutineAgentSend.syncSince(db, rules: rules, now: now)
        }
    }
    func save(_ rule: RecordingRule) {
        var next = rules
        if let index = next.firstIndex(where: { $0.id == rule.id }) { next[index] = rule } else { next.append(rule) }
        commit(next)
    }
    func delete(_ id: UUID) { commit(rules.filter { $0.id != id }) }
    func move(fromOffsets source: IndexSet, toOffset destination: Int) {
        let moving = source.sorted().map { rules[$0] }
        var next = rules.enumerated().filter { !source.contains($0.offset) }.map(\.element)
        next.insert(contentsOf: moving, at: destination - source.filter { $0 < destination }.count)
        commit(next)
    }
    func setEnabled(_ id: UUID, _ enabled: Bool) {
        guard let rule = rules.first(where: { $0.id == id }), rule.enabled != enabled else { return }
        var changed = rule; changed.enabled = enabled; save(changed)
    }
    var pauseWhileChargingEnabled: Bool {
        guard let rule = rules.first(where: { $0.id == Self.pauseWhileChargingID }) else { return false }
        return rule.enabled && rule.trigger == RuleTrigger(thing: .pendantCharging, moment: .while)
            && rule.conditions.isEmpty && rule.actions == [.dontRecord]
    }
    func setPauseWhileCharging(_ enabled: Bool) {
        if var rule = rules.first(where: { $0.id == Self.pauseWhileChargingID }) {
            rule.enabled = enabled
            if enabled {
                rule.trigger = RuleTrigger(thing: .pendantCharging, moment: .while)
                rule.conditions = []
                rule.actions = [.dontRecord]
            }
            save(rule)
        } else if enabled {
            save(RecordingRule(id: Self.pauseWhileChargingID,
                trigger: RuleTrigger(thing: .pendantCharging, moment: .while), actions: [.dontRecord]))
        }
    }
    /// Restores a confirmed snapshot through the same persistence/publication path as the editors.
    func restore(_ snapshot: [RecordingRule]) { commit(snapshot) }
    func clearRecapTemplate(_ uid: String) {
        let next = rules.map { rule in
            var rule = rule
            rule.actions = rule.actions.map { $0 == .recapTemplate(uid) ? .recapTemplate("") : $0 }
            return rule
        }
        if next != rules { commit(next) }
    }
    /// Internal so the routine operations (Routines.swift) write through the same path.
    func commit(_ next: [RecordingRule]) {
        if let database {
            guard (try? Self.write(next, to: database)) != nil else { return }
            lastCommittedSequence = (try? Self.sequence(database)) ?? lastCommittedSequence
        } else if let data = Self.defaultsList(next, keeping: undecodableDefaultsRows) {
            defaults.set(data, forKey: Self.key)
        }
        rules = next
    }
}

/// RUL-D: the firing log, a capped JSON list next to the rules (newest first, last 200).
final class RuleFiringLog: ObservableObject {
    static let key = "recording.rules.history"
    static let limit = 200
    static let shared = RuleFiringLog(defaults: .standard)
    @Published private(set) var entries: [RuleFiring]
    private let defaults: UserDefaults

    init(defaults: UserDefaults) {
        self.defaults = defaults
        entries = defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode([RuleFiring].self, from: $0) } ?? []
    }
    func record(_ firing: RuleFiring) {
        var next = entries
        next.insert(firing, at: 0)
        commit(Array(next.prefix(Self.limit)))
    }
    /// A rule's latest run, for its row's "Ran today 9:02 AM" line. A skipped entry is the owner's own Pause or Resume
    /// beating the rule, so it is not a run.
    func lastRun(of rule: UUID) -> RuleFiring? { entries.first { $0.ruleID == rule && $0.kind != .skipped } }
    func deleteAll() { commit([]) }
    /// Undo keeps the original ids, timestamps, wording and order.
    func restore(_ snapshot: [RuleFiring]) { commit(snapshot) }
    private func commit(_ next: [RuleFiring]) {
        entries = next
        if next.isEmpty { defaults.removeObject(forKey: Self.key) }
        else if let data = try? JSONEncoder().encode(next) { defaults.set(data, forKey: Self.key) }
    }
}

/// The pause state rules act on: the same `capture_pause` rows Pause, Resume and Siri write.
protocol RulePauseTarget: AnyObject {
    func rulesOpenPause(at time: UInt64) -> CapturePauseInterval?
    /// Opens a pause starting at `time` (which may be a missed boundary in the past). Returns its id. `heldByCharging`:
    /// a pendant-charging rule takes part in it (#443 H1), so it drops pendant audio only where the charging state was seen.
    func rulesPause(at time: UInt64, length: CapturePauseLength, heldByCharging: Bool, feedback: Bool) -> Int64?
    func rulesPause(at time: UInt64, length: CapturePauseLength, heldByCharging: Bool, feedback: Bool,
                    placeRetention: CapturePlaceRetention?) -> Int64?
    func rulesUpdatePlaceRetention(_ id: Int64, _ retention: CapturePlaceRetention)
    /// #443 H1: a pendant-charging rule now takes part in an open pause the rules opened without one.
    func rulesPauseHeldByCharging(_ id: Int64)
    /// A pendant-battery rule takes part in the pause: like charging, its level is seen only while connected, so the
    /// pause drops pendant audio only where the app was hearing the pendant's battery (hunt 2, routines-rules-5).
    func rulesPauseHeldByBattery(_ id: Int64)
    /// Ends the open pause at `time` (or at its start when that is later).
    @discardableResult func rulesEnd(at time: UInt64, feedback: Bool) -> Bool
    /// RUL-C: a When rule's Bookmark, the same row a pendant tap writes, at `time` (which may be in the past).
    @discardableResult func rulesBookmark(at time: UInt64) -> Bool
}
extension RulePauseTarget {
    /// A While rule's pause: until the rules (or the owner) end it.
    func rulesPause(at time: UInt64, heldByCharging: Bool = false, feedback: Bool) -> Int64? {
        rulesPause(at: time, length: .untilResume, heldByCharging: heldByCharging, feedback: feedback)
    }
    func rulesPauseHeldByCharging(_ id: Int64) {}
    func rulesPauseHeldByBattery(_ id: Int64) {}
    func rulesPause(at time: UInt64, length: CapturePauseLength, heldByCharging: Bool, feedback: Bool,
                    placeRetention: CapturePlaceRetention?) -> Int64? {
        rulesPause(at: time, length: length, heldByCharging: heldByCharging, feedback: feedback)
    }
    func rulesUpdatePlaceRetention(_ id: Int64, _ retention: CapturePlaceRetention) {}
}

/// RUL-C: "Notify When It Runs". The app's notifier posts local notifications; tests record the calls.
protocol RuleNotifier: AnyObject {
    /// A When rule just fired (or, after a sleep, fired at `date`).
    func post(_ rule: RecordingRule, firedAt date: Date)
    /// Replaces every scheduled rule notification: time rules notify on time even with Recap suspended.
    func schedule(_ firings: [RuleMomentFiring])
}

/// Calendar events for calendar rules. The app's source reads EventKit; tests inject events.
protocol RuleCalendarSource: AnyObject {
    var authorized: Bool { get }
    var onChange: (() -> Void)? { get set }
    func events(from: Date, to: Date) -> [RuleCalendarEvent]
    func calendars() -> [RuleCalendarInfo]
    func requestAccess() async -> Bool
}

/// Place enter/exit for place rules. The app's monitor is Core Location's `CLMonitor`; tests inject a fake.
protocol RulePlaceMonitor: AnyObject {
    /// Rule id, inside, and when it happened.
    var onEvent: ((UUID, Bool, Date) -> Void)? { get set }
    /// The place can no longer be observed (location access revoked): its last report must not hold a pause.
    var onUnobservable: ((UUID) -> Void)? { get set }
    /// The full set of places to watch; an empty list stops watching (and holds no location session).
    func watch(_ places: [UUID: PlaceRule])
}

/// Only one status lookup at a time; rapid signal changes cancel the queued, obsolete requests.
private actor RuleDisplayReasonWorker {
    func reason(_ engine: RecordingRuleEngine, at date: Date) -> RulePauseReason? {
        guard !Task.isCancelled else { return nil }
        return engine.reason(at: date)
    }
}

struct RuleDisplayReason: Equatable {
    let pauseID: Int64
    let reason: RulePauseReason?

    func reason(for openPauseID: Int64?) -> RulePauseReason? {
        guard openPauseID == pauseID else { return nil }
        return reason
    }
}

/// Applies the rules to the capture pause state.
///
/// Precedence (tested in RecordingRuleTests):
/// 1. "Don't record" beats "Record only" when both match.
/// 2. A manual Pause or Resume (the sheet, Siri, a control) wins until the next rule boundary, meaning the next
///    moment the rules flip between paused and recording. At that boundary the rules take the state back.
/// 3. Rules own only pauses they opened; a pause the owner made before the latest boundary is ended or replaced
///    at that boundary, so the chip shows the rule's reason.
///
/// 4. RUL-C: a When rule's Start, Stop or Pause For counts as a manual action: it wins until the next While
///    boundary. Bookmark never touches the pause state.
///
/// Timing: a timer on the capture scheduler fires at the next schedule edge (at most an hour away), and every
/// capture wake (`check`) catches up first. When the app slept through boundaries, each missed flip is replayed
/// at its own time, so ring audio the pendant recorded inside a "Don't record" stretch is discarded on sync.
/// When rules' clock edges (time, calendar) are replayed the same way, in time order with the flips; signal edges
/// (arrive, leave) fire when the signal is reported, since iOS relaunches the app for them.
final class RecordingRuleController: ObservableObject {
    /// Changes when a rule-driven reason may have changed, including clock edges with no change to the pause.
    @Published private(set) var revision = 0
    private var cachedDisplayBoundary: Date?
    private let displayReasonWorker = RuleDisplayReasonWorker()
    let store: RecordingRuleStore
    /// RUL-D: every flip the rules make, and every one the owner's own action beat.
    let log: RuleFiringLog
    let calendarSource: RuleCalendarSource?
    private weak var target: RulePauseTarget?
    private let places: RulePlaceMonitor?
    private let notifier: RuleNotifier?
    /// The rules as last evaluated, so an edited When rule is re-armed (its old edges never replay).
    private var known: [UUID: RecordingRule] = [:]
    /// The rules in force at the last evaluation. Missed boundaries are replayed with these, never with rules saved
    /// since, so a new or edited rule never reaches back before it existed (hunt 2, routines-rules-1).
    private var evaluatedRules: [RecordingRule]?
    /// The time zone of the last evaluation: a change moves every clock edge, so the next wake evaluates at once.
    private var evaluatedZone: TimeZone?
    private var scheduledNotes: [RuleMomentFiring]?
    /// How far ahead time rules' notifications are scheduled, and at most how many (iOS keeps 64 per app).
    static let notifyAhead: TimeInterval = RecordingRuleEngine.horizon
    static let notifyLimit = 24
    private let scheduler: CaptureScheduler
    private let defaults: UserDefaults
    private let calendar: () -> Calendar
    private var state: State
    private var events: [RuleCalendarEvent] = []
    private var watchedPlaces: [UUID: PlaceRule] = [:]
    private struct TimelyPlaceReport {
        let place: PlaceRule
        let inside: Bool
        let reported: UInt64
        let delivered: UInt64
        let previousSignals: [SignalKey: Bool]
    }
    /// Only while applying the callback's signal. Clock edges replay before this evidence is in scope.
    private var timelyPlaceReport: TimelyPlaceReport?
    private var nextDue: UInt64 = 0
    private var timerGeneration = 0
    private var cancellable: AnyCancellable?
    private let processingIntervals: RuleProcessingIntervals?
    private var started = false
    static let stateKey = "recording.rules.state"
    static let maxTimer: UInt64 = 3_600_000

    typealias State = RecordingRuleState

    init(store: RecordingRuleStore, target: RulePauseTarget, calendarSource: RuleCalendarSource?, places: RulePlaceMonitor?,
         scheduler: CaptureScheduler, defaults: UserDefaults, log: RuleFiringLog? = nil, processingIntervals: RuleProcessingIntervals? = nil, notifier: RuleNotifier? = nil, calendar: @escaping () -> Calendar = { .current }) {
        self.log = log ?? RuleFiringLog(defaults: defaults)
        self.store = store; self.target = target; self.calendarSource = calendarSource; self.places = places
        self.processingIntervals = processingIntervals; self.notifier = notifier
        self.scheduler = scheduler; self.defaults = defaults; self.calendar = calendar
        state = defaults.data(forKey: Self.stateKey).flatMap { try? JSONDecoder().decode(State.self, from: $0) } ?? State()
    }

    func start() {
        guard !started else { return }; started = true
        let now = scheduler.now
        // Charging is connection-scoped. A termination has no disconnect callback, so discard a restored value
        // before the first evaluation and treat the next Bluetooth report as an initial observation.
        state.signals.removeValue(forKey: .pendantCharging)
        state.seen.remove(.pendantCharging)
        // The pendant link is also connection-scoped: after a launch that found it connected, the next connect is an
        // initial observation. A link the app saw drop stays known as dropped, so coming back after the relaunch is
        // still Connects, and a Start it owes ends the disconnect's Stop (hunt 2, routines-rules-4).
        if state.signals[.pendantConnected] == true {
            state.signals.removeValue(forKey: .pendantConnected)
            state.seen.remove(.pendantConnected)
        }
        // A pause the owner made before rules existed (or before this build) stays theirs until the next boundary.
        if state.lastManual == nil, let open = target?.rulesOpenPause(at: now), !state.owned.contains(open.id) {
            state.lastManual = open.start
        }
        places?.onEvent = { [weak self] id, inside, date in self?.place(id, inside: inside, at: date) }
        places?.onUnobservable = { [weak self] id in self?.forgetSignal(.place(id)) }
        calendarSource?.onChange = { [weak self] in self?.reloadAndEvaluate() }
        cancellable = store.$rules.dropFirst().sink { [weak self] _ in
            // The published value lands after willSet; evaluate on the next turn so `store.rules` is current.
            DispatchQueue.main.async { self?.rulesChanged() }
        }
        watchPlaces()
        evaluate(now: now)
    }

    /// Cheap: called on every capture wake. Evaluates only when an edge or the hourly timer is due.
    func check(_ now: UInt64) { if isDue(now) { evaluate(now: now) } }
    /// True when an edge (or the hourly timer) is due that `check` has not replayed yet: the app slept through it.
    /// Read-only, so a status read can ask without changing any pause.
    func isDue(_ now: UInt64) -> Bool { now >= nextDue || calendar().timeZone != evaluatedZone }

    /// The owner paused or resumed by hand (sheet, Siri, a control). Wins until the next boundary.
    func manualAction(at time: UInt64) {
        state.lastManual = time
        state.lastEvaluated = max(state.lastEvaluated ?? time, time)
        save(); revision += 1
    }

    /// Why recording is paused at `time`, when a rule-owned pause (or a When rule's Stop or Pause For) is open.
    func reason(at time: UInt64) -> RulePauseReason? {
        guard let open = target?.rulesOpenPause(at: time) else { return nil }
        if state.owned.contains(open.id) { return engine().reason(at: Self.date(time)) }
        return momentReason(open)
    }
    /// Snapshot the current pause and rules on the capture lane, then look ahead off the main thread.
    @MainActor func displayReason(at time: UInt64) async -> RuleDisplayReason? {
        guard let open = target?.rulesOpenPause(at: time) else { return nil }
        let reason: RulePauseReason?
        if state.owned.contains(open.id) { reason = await displayReasonWorker.reason(engine(), at: Self.date(time)) }
        else { reason = momentReason(open) }
        return RuleDisplayReason(pauseID: open.id, reason: reason)
    }
    private func momentReason(_ open: CapturePauseInterval) -> RulePauseReason? {
        guard let moment = state.momentPause, moment.id == open.id,
              let rule = store.rules.first(where: { $0.id == moment.rule }) else { return nil }
        return open.end.map { .until(Self.date($0)) } ?? .at(rule.name())
    }
    /// Read the timer's already-computed edge, without building a schedule from a SwiftUI timeline.
    func scheduledDisplayBoundary(after date: Date) -> Date? {
        guard let cachedDisplayBoundary, cachedDisplayBoundary > date else { return nil }
        return cachedDisplayBoundary
    }
    /// The next clock edge that can change the rule reason shown by status views. Cache it so unrelated
    /// CaptureSession publications cannot rebuild the two-day rule edge set on every view render.
    func nextBoundary(after date: Date) -> Date? {
        if let boundary = scheduledDisplayBoundary(after: date) { return boundary }
        return engine().nextEdge(after: date)
    }
    private var cachedResume: (revision: Int, from: Date, resume: Date?)?
    /// The next clock time at which the rules end an open pause, whoever started it: a While verdict flipping to
    /// recording (a manual pause is handed to the rules at their next boundary and so also ends there), or a When
    /// rule's Start firing. Stop and Pause For never shorten an open pause. Within the engine horizon; places and other
    /// signals are taken as they stand, since their change is itself a wake. Cached until the rules, their signals or
    /// events change (`revision`), the resume passes, or an hour on.
    func nextClockResume(after date: Date) -> Date? {
        if let cached = cachedResume, cached.revision == revision, date >= cached.from,
           date < (cached.resume ?? cached.from.addingTimeInterval(3_600)) {
            return cached.resume
        }
        let engine = engine(), through = date.addingTimeInterval(RecordingRuleEngine.horizon)
        let flip = engine.flips(after: date, through: through).first { !$0.1.paused }?.0
        let start = engine.firings(after: date, through: through).first { $0.rule.actions.contains(.start) }?.time
        let resume = [flip, start].compactMap { $0 }.min()
        cachedResume = (revision: revision, from: date, resume: resume)
        return resume
    }
    /// For Capture diagnostics: the rule verdict now, whoever holds the pause.
    func summary(at time: UInt64) -> String? {
        let engine = engine()
        guard !engine.isEmpty else { return nil }
        let date = Self.date(time)
        if overrideActive, let open = target?.rulesOpenPause(at: time), !state.owned.contains(open.id) { return "Your pause until the next change" }
        if overrideActive, engine.verdict(at: date).paused { return "Resumed by you until the next change" }
        return engine.reason(at: date)?.text(now: date, calendar: calendar()) ?? "Recording"
    }

    func rulesChanged() {
        watchPlaces()
        reloadAndEvaluate()
    }
    func reloadAndEvaluate() { evaluate(now: scheduler.now) }

    // MARK: evaluation

    var overrideActive: Bool {
        guard let manual = state.lastManual else { return false }
        return manual >= (state.lastFlip ?? 0)
    }
    var currentState: State { state }

    private func place(_ id: UUID, inside: Bool, at date: Date) {
        let now = scheduler.now, reported = Self.millis(date)
        let watched = reported > (state.placeReports[id]?.time ?? 0) && reported <= now ? watchedPlaces[id] : nil
        var prior: CapturePauseInterval?
        // The ring timestamps only have whole seconds. A report delivered within that precision
        // can settle the previous place evidence. Keep the live actions on their own callback times.
        signals([(.place(id), inside)]) {
            prior = target?.rulesOpenPause(at: now)
            if let watched, now - reported < 1_000 {
                timelyPlaceReport = TimelyPlaceReport(place: watched, inside: inside, reported: reported,
                                                     delivered: now, previousSignals: state.signals)
            }
        }
        let report = timelyPlaceReport
        timelyPlaceReport = nil
        guard let watched else { return }

        let current = target?.rulesOpenPause(at: now)
        if let report, let prior, current?.id != prior.id,
           var retention = prior.placeRetention, let pending = retention.pending,
           confirms(pending, with: report, ending: true) {
            retention.confirmEnd()
            target?.rulesUpdatePlaceRetention(prior.id, retention)
        }
        state.placeReports[id] = .init(time: reported, inside: inside, place: watched)
        defer { save() }
        if let current, let pending = current.placeRetention?.pending, pending.places.contains(id) {
            updatePlaceRetention(current, places: pending.places, at: now)
        }
    }

    private func confirms(_ pending: CapturePlaceRetention.Pending, with report: TimelyPlaceReport, ending: Bool) -> Bool {
        guard let first = pending.places.first else { return false }
        let previousInside = report.previousSignals[.place(first)] ?? false
        guard !ending || previousInside != report.inside else { return false }
        // Every dependency must describe the same fence and agree on the previous side.
        // One actual report can establish that side for rules monitoring the same fence.
        var hasEvidence = false
        for id in pending.places {
            guard let place = watchedPlaces[id], place.latitude == report.place.latitude,
                  place.longitude == report.place.longitude, place.radius == report.place.radius,
                  (report.previousSignals[.place(id)] ?? false) == previousInside else { return false }
            if let previous = state.placeReports[id] {
                guard previous.place == place, previous.inside == previousInside, previous.time <= report.reported else { return false }
                hasEvidence = true
            }
        }
        return hasEvidence
    }

    private func confirmedPlaceTime(_ ids: Set<UUID>) -> UInt64? {
        let reported = ids.compactMap { id -> UInt64? in
            guard let report = state.placeReports[id], report.place == watchedPlaces[id],
                  report.inside == (state.signals[.place(id)] ?? false) else { return nil }
            return report.time
        }
        return reported.count == ids.count ? reported.min() : nil
    }

    private func newPlaceRetention(_ ids: Set<UUID>, at time: UInt64) -> CapturePlaceRetention? {
        guard !ids.isEmpty else { return nil }
        var retention = CapturePlaceRetention()
        let margin = CapturePauseInterval.ringMargin
        retention.update(places: ids, from: time >= margin ? time - margin : 0, confirmedThrough: confirmedPlaceTime(ids))
        return retention
    }

    private func updatePlaceRetention(_ pause: CapturePauseInterval, places: Set<UUID>, at time: UInt64) {
        guard !places.isEmpty || pause.placeRetention?.pending != nil else { return }
        var retention = pause.placeRetention ?? CapturePlaceRetention()
        let from = pause.placeRetention == nil ? min(time, max(pause.start, state.lastEvaluated ?? pause.start)) : time
        if let report = timelyPlaceReport, time >= report.delivered, time - report.delivered < 1_000, let pending = retention.pending,
           pending.places != places, confirms(pending, with: report, ending: false) {
            // One monitor can change the set of rules holding the pause before its sibling reports.
            // Settle the old stretch before the dependency change turns it into a permanent gap.
            retention.confirmEnd()
        }
        retention.update(places: places, from: from, confirmedThrough: confirmedPlaceTime(places))
        if retention != pause.placeRetention { target?.rulesUpdatePlaceRetention(pause.id, retention) }
    }

    /// A signal changed (a place entered or left; later Focus, CarPlay, charging…). Unchanged values are ignored.
    /// RUL-C: a change of a When rule's trigger signal is its edge (on: arrive, off: leave), except the first report,
    /// which is where things stand, not a change.
    func signal(_ key: SignalKey, _ on: Bool) { signals([(key, on)]) }

    /// Several signals that changed in the same instant. The While rules see them all at once, so the verdict never
    /// passes through an in-between state (which would pause recording and discard pendant audio, routines-rules-2);
    /// then each change's When rules fire in the order given.
    private func signals(_ requested: [(key: SignalKey, on: Bool)], beforeChanging: () -> Void = {}) {
        var changes: [(key: SignalKey, on: Bool, first: Bool)] = [], seenOnly = false
        for change in requested {
            let first = state.seen.insert(change.key).inserted
            if (state.signals[change.key] ?? false) != change.on { changes.append((change.key, change.on, first)) } else if first { seenOnly = true }
        }
        guard !changes.isEmpty else { if seenOnly { save() }; return }
        let now = scheduler.now
        // Catch up the schedule first, so the signal change lands after any missed time boundary.
        evaluate(now: now)
        beforeChanging()
        let before = engine()
        for change in changes {
            if change.on { state.signals[change.key] = true } else { state.signals.removeValue(forKey: change.key) }
        }
        evaluate(now: now, before: before)
        // After the While rules have taken the edge: a When rule acting at the same instant wins, like a manual tap.
        let engine = engine()
        var fired = false
        for change in changes where !change.first {
            let moment: RuleMoment = change.on ? .starts : .ends
            for rule in engine.whenRules where rule.triggerSignal == change.key && rule.trigger.moment == moment
                && state.armed[rule.id] != nil && engine.conditionsHold(rule, at: Self.date(now)) {
                fire(rule, at: now); fired = true
            }
        }
        guard fired else { return }
        save(); revision += 1
    }

    /// Recap's Focus filter ran: `id` is the Focus now on (`RuleFocus.key`), or nil when the Focus turned off. iOS
    /// runs one Focus at a time and reports only changes, so every report is an edge, even the first one, and any
    /// other Focus that was on is now off. A switch is one change: the While rules never see neither Focus on, and the
    /// old Focus's Turns Off rules act before the new one's Turns On rules, so the new Focus has the last word.
    func focusChanged(to id: String?) {
        let current = id.map(RuleFocus.key).flatMap { $0.isEmpty ? nil : SignalKey.focus($0) }
        var changes = state.signals.keys.filter { $0.rawValue.hasPrefix("focus:") && $0 != current }.sorted { $0.rawValue < $1.rawValue }
            .map { (key: $0, on: false) }
        if let current {
            if state.seen.insert(current).inserted { save() }
            changes.append((key: current, on: true))
        }
        signals(changes)
    }

    /// Headroom before a Pendant Battery rule counts the level as back above its line, so a level hovering at the
    /// line does not flip the rule back and forth.
    static let batteryHeadroom = 3
    /// The pendant reported its battery level: each Pendant Battery rule's line is crossed or not.
    func pendantBattery(_ level: Int) {
        let lines = Set(store.rules.compactMap { rule -> Int? in
            if case .pendantBattery(let below) = rule.trigger.thing { return below }
            return nil
        })
        for line in lines.sorted() {
            let key = SignalKey.pendantBatteryBelow(line)
            let below = state.signals[key] == true ? level < line + Self.batteryHeadroom : level < line
            signal(key, below)
        }
    }

    /// Drops connection-scoped knowledge without turning a missing device into a physical signal edge.
    /// While rules still update immediately, and the next report is treated as an initial observation.
    func forgetSignal(_ key: SignalKey) {
        guard state.seen.contains(key) || state.signals[key] != nil else { return }
        let now = scheduler.now
        evaluate(now: now)
        let before = engine()
        state.signals.removeValue(forKey: key)
        state.seen.remove(key)
        if let id = key.placeID { state.placeReports[id] = nil }
        evaluate(now: now, before: before)
    }

    private func engine(rules: [RecordingRule]? = nil) -> RecordingRuleEngine {
        RecordingRuleEngine(rules: rules ?? store.rules, signals: state.signals, events: events, calendar: calendar())
    }

    private func loadEvents(around now: UInt64) {
        guard let source = calendarSource, store.rules.contains(where: { $0.enabled && $0.usesCalendar }),
              source.authorized else { events = []; return }
        let date = Self.date(now)
        events = source.events(from: date.addingTimeInterval(-RecordingRuleEngine.horizon), to: date.addingTimeInterval(RecordingRuleEngine.horizon))
    }

    /// `before` is the engine as it stood just ahead of a signal change, so a flip can name the rule that caused it.
    func evaluate(now: UInt64, before: RecordingRuleEngine? = nil, liveBoundary: UInt64? = nil) {
        let cost = HeatActivity.begin(); defer { HeatActivity.end("rules_evaluate", cost) }
        loadEvents(around: now)
        arm(now)
        let engine = engine()
        // The stretch since the last evaluation is replayed with the rules that were in force during it.
        let replayEngine = evaluatedRules.map { $0 == engine.rules ? engine : self.engine(rules: $0) } ?? engine
        evaluatedRules = engine.rules; evaluatedZone = calendar().timeZone
        // A capture wake can reach a scheduled edge before its timer callback. Treat that pending edge as live;
        // schedule() invalidates the old callback so exactly one path can provide feedback.
        let feedbackBoundary = liveBoundary ?? (nextDue <= now ? nextDue : nil)
        if let processingIntervals {
            // Write only changed decisions so an unchanged plan never waits for the writer.
            var plans: [RuleProcessingIntervals.Plan] = []
            if let last = state.processingLastEvaluated, last < now, Double(now - last) <= RecordingRuleEngine.horizon * 1000 {
                for edge in engine.edges(after: Self.date(last), through: Self.date(now)) where Self.millis(edge) < now {
                    plans.append(RuleProcessingIntervals.plan(engine: engine, at: Self.millis(edge), previous: &state.processingMatches))
                }
            }
            plans.append(RuleProcessingIntervals.plan(engine: engine, at: now, previous: &state.processingMatches))
            processingIntervals.write(plans)
            state.processingLastEvaluated = now
        }
        defer { save(); schedule(engine, now: now); revision += 1 }
        // Boundaries and When edges the app slept through are replayed, each at its own time.
        var replay: (after: Date, through: Date)?
        if let last = state.lastEvaluated, last < now, Double(now - last) <= RecordingRuleEngine.horizon * 1000 {
            replay = (Self.date(last), Self.date(now))
        }
        let firings = replay.map { range in
            engine.firings(after: range.after, through: range.through).filter { firing in
                state.armed[firing.rule.id].map { Self.millis(firing.time) > $0 } ?? false
            }
        } ?? []
        guard !engine.isEmpty else {
            fire(firings, liveBoundary: feedbackBoundary)
            // No While rules in force: end a pause the rules opened, and forget the verdict.
            if let open = target?.rulesOpenPause(at: now), state.owned.contains(open.id) { target?.rulesEnd(at: now, feedback: false) }
            state.owned = []; state.lastPaused = nil; state.lastEvaluated = now
            return
        }
        // Flips and firings in time order; at the same instant the flip goes first and the When rule, like a manual
        // tap, wins.
        let flips = replay.map { replayEngine.flips(after: $0.after, through: $0.through) } ?? []
        var pending = firings[...]
        func fireUntil(_ time: UInt64) {
            var due: [RuleMomentFiring] = []
            while let next = pending.first, Self.millis(next.time) < time { due.append(next); pending.removeFirst() }
            fire(due, liveBoundary: feedbackBoundary)
        }
        for (edge, verdict) in flips {
            let time = Self.millis(edge)
            guard time < now else { break }
            fireUntil(time)
            let prior = state.lastFlip
            state.lastFlip = time; state.lastPaused = verdict.paused
            let cause = responsible(for: verdict, at: edge, before: replayEngine, beforeTime: edge.addingTimeInterval(-0.001), after: replayEngine)
            enforceAndLog(verdict, at: time, priorFlip: prior, cause: cause, feedback: time == feedbackBoundary)
        }
        fireUntil(now)
        let verdict = engine.verdict(at: Self.date(now))
        // A flip is a change from a known verdict. The first verdict after rules appear is not one, so adding a
        // rule that agrees with a manual pause (or resume) leaves the owner's choice alone.
        let prior = state.lastFlip
        var flipped = false
        if let last = state.lastPaused, last != verdict.paused { state.lastFlip = now; flipped = true }
        if flipped {
            let reference = before ?? engine
            let referenceTime = before != nil ? Self.date(now) : Self.date(state.lastEvaluated ?? now)
            let cause = responsible(for: verdict, at: Self.date(now), before: reference, beforeTime: referenceTime, after: engine)
            if overrideActive { logSkipped(at: now, cause: cause) } else {
                enforceAndLog(verdict, at: now, priorFlip: prior, cause: cause, feedback: true)
            }
        }
        fire(Array(pending), liveBoundary: feedbackBoundary)
        if !flipped, !overrideActive { _ = enforce(verdict, at: now, feedback: true) }
        state.lastPaused = verdict.paused
        state.lastEvaluated = now
    }

    // MARK: When rules (RUL-C)

    /// Arms each enabled When rule from the moment it is first seen, saved or changed, so edges from before it existed
    /// (or before an edit) never replay. A place rule whose place changed forgets that the place was reported.
    private func arm(_ now: UInt64) {
        var armed: [UUID: UInt64] = [:]
        for rule in store.rules where rule.enabled && rule.isWhen {
            let previous = known[rule.id]
            if let since = state.armed[rule.id], previous.map({ Self.sameFiring($0, rule) }) ?? true {
                armed[rule.id] = since
            } else {
                armed[rule.id] = now
                if let key = rule.triggerSignal, previous != nil, previous?.triggerSignal != key || previous?.place != rule.place {
                    state.seen.remove(key)
                }
            }
        }
        state.armed = armed
        known = Dictionary(store.rules.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }
    private static func sameFiring(_ a: RecordingRule, _ b: RecordingRule) -> Bool {
        var a = a, b = b
        a.delivery = .quietly; b.delivery = .quietly
        return a == b
    }

    /// Runs firings in order. Replayed firings (before `now`) notify once per rule, for the latest; time rules'
    /// notifications were scheduled ahead and are not posted again.
    private func fire(_ firings: [RuleMomentFiring], liveBoundary: UInt64?) {
        guard !firings.isEmpty else { return }
        var latest: [UUID: RuleMomentFiring] = [:]
        for firing in firings {
            let time = Self.millis(firing.time)
            fire(firing.rule, at: time, post: false, feedback: time == liveBoundary)
            latest[firing.rule.id] = firing
        }
        for firing in firings where latest[firing.rule.id] == firing && firing.rule.notify && !Self.notifiesAhead(firing.rule) {
            notify(firing.rule, at: firing.time)
        }
    }

    /// A signal that flickers (GPS at a place edge, Bluetooth) must not ding on every flip: one alert per rule per
    /// `minimumRealert`. The recording action still runs on every real edge; only the notification is held back.
    static let minimumRealert: TimeInterval = 300
    private var lastNotified: [UUID: Date] = [:]
    private func notify(_ rule: RecordingRule, at date: Date) {
        if let last = lastNotified[rule.id], abs(date.timeIntervalSince(last)) < Self.minimumRealert { return }
        lastNotified[rule.id] = date
        notifier?.post(rule, firedAt: date)
    }

    /// The rule's moment actions, in its order, at `time`. Keep private and Transcribe with are RUL-E's.
    private func fire(_ rule: RecordingRule, at time: UInt64, post: Bool = true, feedback: Bool = true) {
        guard let target else { return }
        var recordingOutcome: RuleFiring.Kind?, bookmarked = false
        for action in rule.actions {
            switch action {
            case .start:
                if let open = target.rulesOpenPause(at: time), target.rulesEnd(at: time, feedback: feedback) {
                    state.owned.remove(open.id)
                    recordingOutcome = .recording
                }
            case .stop:
                if pause(for: rule, length: .untilResume, at: time, feedback: feedback) { recordingOutcome = .paused }
            case .pauseFor(let raw):
                if pause(for: rule, length: CapturePauseLength(rawValue: raw) ?? .oneHour, at: time, feedback: feedback) { recordingOutcome = .paused }
            case .bookmark:
                bookmarked = target.rulesBookmark(at: time) || bookmarked
            case .onlyRecord, .dontRecord, .keepPrivate, .transcribeWith, .recapTemplate, .recapModel,
                 .addToFolder, .colorTag, .addTopic, .markImportance, .notify, .sendCommitments, .sendToAgent:
                break
            }
        }
        // Precedence 4: like the owner's Pause or Resume, it holds until the next While boundary.
        if recordingOutcome != nil { state.lastManual = max(state.lastManual ?? time, time) }
        if recordingOutcome != nil || bookmarked {
            let recording = recordingOutcome == .recording ? "Recording" : "Paused"
            let what = recordingOutcome == nil ? "Bookmarked" : bookmarked ? "\(recording), bookmarked" : recording
            log.record(RuleFiring(time: time, kind: recordingOutcome ?? .bookmarked, what: what,
                                  why: RuleFiringWording.why(rule, started: rule.trigger.moment == .starts), ruleID: rule.id))
        }
        if post, rule.notify, !Self.notifiesAhead(rule) { notify(rule, at: Self.date(time)) }
    }

    /// Stop and Pause For never shorten a pause already in force: an open pause that lasts at least as long stays.
    private func pause(for rule: RecordingRule, length: CapturePauseLength, at time: UInt64, feedback: Bool) -> Bool {
        guard let target else { return false }
        if let open = target.rulesOpenPause(at: time) {
            let wanted = length.milliseconds.map { time + $0 }
            let lastsLonger: Bool
            switch (open.end, wanted) {
            case (nil, _): lastsLonger = true
            case (let end?, let wanted?): lastsLonger = end >= wanted
            case (_?, nil): lastsLonger = false
            }
            if lastsLonger { return false }
            guard target.rulesEnd(at: time, feedback: feedback) else { return false }
            state.owned.remove(open.id)
        }
        // A When rule's Pause For lasts its length whatever the charging state does, but one fired by the pendant's
        // charging still rests on that sight (#443 H1), as before; no other When rule's pause does.
        let charging = rule.trigger.thing == .pendantCharging
        // A moment pause (Stop or Pause For) lasts what the rule says whatever the location does later, so it keeps
        // no place evidence: only a pause held by a place can be wrong about where you were.
        guard let id = target.rulesPause(at: time, length: length, heldByCharging: charging, feedback: feedback,
                                         placeRetention: nil) else { return false }
        if case .pendantBattery = rule.trigger.thing { target.rulesPauseHeldByBattery(id) }
        state.momentPause = .init(id: id, rule: rule.id)
        return true
    }

    /// Time rules whose conditions are all clock parts: their firings are known ahead, so Notify is scheduled.
    static func notifiesAhead(_ rule: RecordingRule) -> Bool {
        guard case .time = rule.trigger.thing else { return false }
        return rule.conditions.allSatisfy(\.isClock)
    }

    private func scheduleNotes(_ engine: RecordingRuleEngine, now: UInt64) {
        guard let notifier else { return }
        let from = Self.date(now)
        let notes = engine.firings(after: from, through: from.addingTimeInterval(Self.notifyAhead))
            .filter { $0.rule.notify && Self.notifiesAhead($0.rule) }.prefix(Self.notifyLimit)
        guard scheduledNotes != Array(notes) else { return }
        scheduledNotes = Array(notes)
        notifier.schedule(Array(notes))
    }

    private enum Outcome { case paused, resumed, nothing }

    private func enforce(_ verdict: RuleVerdict, at time: UInt64, feedback: Bool) -> Outcome {
        guard let target else { return .nothing }
        let open = target.rulesOpenPause(at: time)
        if verdict.paused {
            // Only a pause a pendant-charging rule takes part in rests on the charging state. If that rule joins an
            // existing pause, mark it then and keep the mark so earlier unseen audio is preserved too.
            let current = engine(), date = Self.date(time)
            let charging = current.pendantChargingHoldsPause(at: date)
            let battery = current.pendantBatteryHoldsPause(at: date)
            let places = current.placesHoldingPause(at: date)
            if let open {
                if state.owned.contains(open.id) {
                    if charging { target.rulesPauseHeldByCharging(open.id) }
                    if battery { target.rulesPauseHeldByBattery(open.id) }
                    updatePlaceRetention(open, places: places, at: time)
                    return .nothing
                }
                // An earlier manual pause: hand it over to the rule so the reason shows.
                guard target.rulesEnd(at: time, feedback: false) else { return .nothing }
            }
            if let id = target.rulesPause(at: time, length: .untilResume, heldByCharging: charging, feedback: feedback,
                                          placeRetention: newPlaceRetention(places, at: time)) {
                if battery { target.rulesPauseHeldByBattery(id) }
                state.owned.insert(id); return .paused
            }
        } else if let open {
            if target.rulesEnd(at: time, feedback: feedback) { state.owned.remove(open.id); return .resumed }
        }
        return .nothing
    }

    // MARK: firing log (RUL-D)

    /// The rule whose change flipped the verdict between `beforeTime` (judged by `before`) and `time`, with whether
    /// it began to hold. Prefers a change in the direction the verdict moved: a Don't-record rule starting or a
    /// Record-only rule ending pauses; the reverse resumes. Nil when no rule changed (the owner edited the rules).
    private func responsible(for verdict: RuleVerdict, at time: Date, before: RecordingRuleEngine, beforeTime: Date,
                             after: RecordingRuleEngine) -> (rule: RecordingRule, started: Bool)? {
        let changed = after.rules.compactMap { rule -> (rule: RecordingRule, started: Bool)? in
            let was = before.matches(rule, at: beforeTime), now = after.matches(rule, at: time)
            return was == now ? nil : (rule, now)
        }
        return changed.first { ($0.rule.effect == .dontRecord) == ($0.started == verdict.paused) } ?? changed.first
    }

    private func why(_ cause: (rule: RecordingRule, started: Bool)?) -> String {
        cause.map { RuleFiringWording.why($0.rule, started: $0.started) } ?? "Rules changed"
    }

    /// Applies a flipped verdict and writes what happened. A resume with nothing to resume was beaten by the owner's
    /// own Resume since the last flip, and says so.
    private func enforceAndLog(_ verdict: RuleVerdict, at time: UInt64, priorFlip: UInt64?, cause: (rule: RecordingRule, started: Bool)?, feedback: Bool) {
        let outcome = enforce(verdict, at: time, feedback: feedback)
        let ruleID = cause?.rule.id
        switch outcome {
        case .paused: log.record(RuleFiring(time: time, kind: .paused, what: "Paused", why: why(cause), ruleID: ruleID))
        case .resumed: log.record(RuleFiring(time: time, kind: .resumed, what: "Resumed", why: why(cause), ruleID: ruleID))
        case .nothing:
            if !verdict.paused, let manual = state.lastManual, manual >= (priorFlip ?? 0) {
                log.record(.skipped(.youResumed, why: why(cause), at: time, rule: ruleID))
            }
        }
    }

    /// A flip landed in the same instant as the owner's own Pause or Resume, which wins.
    private func logSkipped(at time: UInt64, cause: (rule: RecordingRule, started: Bool)?) {
        let paused = target?.rulesOpenPause(at: time) != nil
        log.record(.skipped(paused ? .youPaused : .youResumed, why: why(cause), at: time, rule: cause?.rule.id))
    }

    private func schedule(_ engine: RecordingRuleEngine, now: UInt64) {
        scheduleNotes(engine, now: now)
        timerGeneration += 1
        // Home observes `revision` after this schedule is installed. The capture timer owns clock edges,
        // even when Home is the only screen open and the edge changes only the pause's description.
        cachedDisplayBoundary = engine.nextEdge(after: Self.date(now))
        guard !engine.processingRules.isEmpty || engine.whenRules.contains(where: { $0.trigger.thing.isClock }) else { nextDue = UInt64.max; return }
        let edge = cachedDisplayBoundary.map(Self.millis) ?? UInt64.max
        let firing = engine.nextFiring(after: Self.date(now)).map(Self.millis) ?? UInt64.max
        nextDue = min(edge, firing, now + Self.maxTimer)
        let generation = timerGeneration
        let liveBoundary = nextDue
        let seconds = Double(nextDue - now) / 1000
        scheduler.after(seconds) { [weak self] in
            guard let self, self.timerGeneration == generation else { return }
            self.evaluate(now: self.scheduler.now, liveBoundary: liveBoundary)
        }
    }

    private func watchPlaces() {
        var watched: [UUID: PlaceRule] = [:]
        for rule in store.rules where rule.enabled { watched.merge(rule.watchedPlaces) { first, _ in first } }
        let stale = Set(state.signals.keys).union(state.seen).filter { $0.placeID.map { watched[$0] == nil } ?? false }
        if !stale.isEmpty { stale.forEach { state.signals.removeValue(forKey: $0); state.seen.remove($0) }; save() }
        watchedPlaces = watched
        state.placeReports = state.placeReports.filter { watched[$0.key] == $0.value.place }
        places?.watch(watched)
    }

    private func save() {
        if let data = try? JSONEncoder().encode(state) { defaults.set(data, forKey: Self.stateKey) }
    }

    static func date(_ millis: UInt64) -> Date { RuleTime.date(millis) }
    static func millis(_ date: Date) -> UInt64 { RuleTime.millis(date) }
}
