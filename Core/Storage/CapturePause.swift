import Foundation
import GRDB

/// Who started a pause. The in-app sheet writes `app`; L3's control will write `control`.
enum CapturePauseSource: String { case app, control }

/// The owner's pause length. L5's Settings row writes `preferenceKey`; L1 only reads it.
enum CapturePauseLength: String, CaseIterable, Sendable {
    case fifteenMinutes = "15m", oneHour = "1h", fourHours = "4h", untilResume = "untilResume"
    static let preferenceKey = "capture.pauseLength"
    /// A missing or unknown value means one hour (owner question L1).
    static func preferred(in defaults: AccountSettings) -> CapturePauseLength {
        defaults.string(forKey: preferenceKey).flatMap(CapturePauseLength.init(rawValue:)) ?? .oneHour
    }
    /// Nil for "until I resume".
    var milliseconds: UInt64? {
        switch self {
        case .fifteenMinutes: return 15 * 60_000
        case .oneHour: return 60 * 60_000
        case .fourHours: return 4 * 60 * 60_000
        case .untilResume: return nil
        }
    }
    var buttonTitle: String {
        switch self {
        case .fifteenMinutes: return "Pause for 15 minutes"
        case .oneHour: return "Pause for 1 hour"
        case .fourHours: return "Pause for 4 hours"
        case .untilResume: return "Pause until I resume"
        }
    }
}

/// Parts of a pause for which the phone lacked location evidence. This only filters stored pendant audio.
struct CapturePlaceRetention: Codable, Equatable {
    struct Pending: Codable, Equatable {
        let places: Set<UUID>
        let from: UInt64
        var confirmedThrough: UInt64?
        var keepFrom: UInt64 { max(from, confirmedThrough.map { $0 == .max ? $0 : $0 + 1 } ?? 0) }
    }
    private(set) var pending: Pending?
    private var finished: [Range<UInt64>] = []

    mutating func update(places: Set<UUID>, from: UInt64, confirmedThrough: UInt64?) {
        if let previous = pending, previous.places == places {
            if let confirmedThrough { pending?.confirmedThrough = max(previous.confirmedThrough ?? 0, confirmedThrough) }
            return
        }
        if let previous = pending, previous.keepFrom < from { finished.append(previous.keepFrom..<from) }
        pending = places.isEmpty ? nil : Pending(places: places, from: from, confirmedThrough: confirmedThrough)
    }

    mutating func confirmEnd() { pending = nil }
    mutating func keepWholePause() { finished = [0..<UInt64.max] }

    func keepsAudio(from first: UInt64, through second: UInt64) -> Bool {
        let low = min(first, second), high = max(first, second)
        return pending.map { $0.keepFrom <= high } == true
            || finished.contains { $0.lowerBound <= high && low < $0.upperBound }
    }
}

/// One `capture_pause` row. Times are wall-clock milliseconds (R10); the interval is half-open.
struct CapturePauseInterval: Equatable {
    /// R96: ring records are judged against the interval widened by this much on each side.
    static let ringMargin: UInt64 = 10_000
    let id: Int64
    let start: UInt64
    let deadline: UInt64?
    let resumedAt: UInt64?
    let source: CapturePauseSource
    /// R131 (amended): the highest wall-clock time at which the app observed this pause in force. It extends
    /// only the ring discard interval, so a backward clock step before Resume or Forget never exposes pendant
    /// audio recorded in the pause; live capture, the status and Resume never read it. Nil reads as `start`.
    var observedUntil: UInt64? = nil
    var placeRetention: CapturePlaceRetention? = nil
    /// The smaller of the non-NULL deadline and resume; nil while open-ended.
    var end: UInt64? {
        switch (deadline, resumedAt) {
        case let (deadline?, resumed?): return min(deadline, resumed)
        case let (deadline?, nil): return deadline
        case let (nil, resumed?): return resumed
        case (nil, nil): return nil
        }
    }
    /// A live frame is judged by the arrival stamp it would be stored with: [start, end).
    func dropsLive(at time: UInt64) -> Bool {
        time >= start && end.map { time < $0 } ?? true
    }
    /// The end of the ring discard interval before the margin: the later of `end` and the mark; nil while open-ended.
    var ringEnd: UInt64? { end.map { max($0, observedUntil ?? $0) } }
    /// A ring record is judged by its own stamp: [start - 10 s, ringEnd + 10 s).
    /// A pause that ended where it began was never in force (two rule writes in the same instant): it drops nothing,
    /// so its margins cannot discard pendant audio around an instant nobody paused (hunt 2, routines-rules-2).
    func dropsRingRecord(stampedAt time: UInt64, includeTrailingMargin: Bool = true) -> Bool {
        if placeRetention?.keepsAudio(from: time, through: time) == true { return false }
        if let end = ringEnd, end <= start { return false }
        let low = start >= Self.ringMargin ? start - Self.ringMargin : 0
        guard time >= low else { return false }
        guard let end = ringEnd else { return true }
        if !includeTrailingMargin { return time < end }
        return end > UInt64.max - Self.ringMargin || time < end + Self.ringMargin
    }
    /// Open for the one-at-a-time rule: not resumed, and the deadline (if any) has not passed.
    func isOpen(at now: UInt64) -> Bool {
        resumedAt == nil && deadline.map { $0 > now } ?? true
    }
}

/// A pause or resume message, tied to the state it describes so it never outlives that state.
struct CapturePauseOutcome: Equatable {
    let text: String
    /// True for a message about a pause that is still on (a failed resume); false otherwise.
    let whilePaused: Bool
}

enum CapturePauseStatus: Equatable {
    case recording
    case pausedUntil(UInt64)
    case pausedUntilResumed
    var isPaused: Bool { self != .recording }
}

/// Loads every pause once and decides from memory, so the 50-frames-a-second path never queries.
/// Main queue only. Each write commits before the snapshot changes, so the drop never starts or
/// stops on a row the database does not hold.
final class CapturePauseStore {
    private static let placeRetentionPrefix = "capture.placePauseRetention."
    private let database: RecapDatabase
    private(set) var intervals: [CapturePauseInterval]
    /// The high-water mark last written for each pause. The mark is persisted when it moves by a second or more,
    /// so after a kill it lags the in-memory mark by under a second (inside the 10 s ring margin).
    private var persistedMarks: [Int64: UInt64] = [:]
    /// Pauses whose mark is being written in the background by a screen's status read (`waitForWriter: false`).
    private var markWritesInFlight: Set<Int64> = []
    static let markPersistStep: UInt64 = 1_000

    init(database: RecapDatabase) throws {
        self.database = database
        intervals = try database.queue.read { db in
            try Row.fetchAll(db, sql: """
                SELECT p.*,s.value AS place_retention FROM capture_pause p LEFT JOIN setting s ON s.key=? || p.id
                ORDER BY p.start_time,p.id
                """, arguments: [Self.placeRetentionPrefix]).map { row in
                guard let source = CapturePauseSource(rawValue: row["source"]) else { throw WireError.invalidValue }
                let retention = try (row["place_retention"] as String?).map {
                    try JSONDecoder().decode(CapturePlaceRetention.self, from: Data($0.utf8))
                }
                return CapturePauseInterval(id: row["id"], start: try Self.unsigned(row["start_time"]),
                    deadline: try (row["end_time"] as Int64?).map(Self.unsigned), resumedAt: try (row["resumed_at"] as Int64?).map(Self.unsigned),
                    source: source, observedUntil: try (row["observed_until"] as Int64?).map(Self.unsigned), placeRetention: retention)
            }
        }
        for interval in intervals { persistedMarks[interval.id] = interval.observedUntil ?? interval.start }
    }
    private static func unsigned(_ value: Int64) throws -> UInt64 {
        guard value >= 0 else { throw WireError.invalidValue }; return UInt64(value)
    }
    private static func signed(_ value: UInt64) throws -> Int64 {
        guard value <= UInt64(Int64.max) else { throw WireError.invalidValue }; return Int64(value)
    }

    func openPause(at now: UInt64) -> CapturePauseInterval? { intervals.last { $0.isOpen(at: now) } }
    func dropsLive(at time: UInt64) -> Bool { intervals.contains { $0.dropsLive(at: time) } }
    /// The phone clock stepped back behind an open pause's start: the owner paused, so the pause
    /// covers now. Judged by the current time only, never by a frame's stamp, so a frame the
    /// assembler held from before the tap is still kept.
    func pausedNow(_ now: UInt64) -> Bool { openPause(at: now).map { $0.start > now } ?? false }
    func dropsRingRecord(stampedAt time: UInt64) -> Bool { intervals.contains { $0.dropsRingRecord(stampedAt: time) } }
    /// Recording, paused until a time, or paused until resumed, at the time the caller passes.
    func status(at time: UInt64) -> CapturePauseStatus {
        let covering = intervals.last(where: { $0.dropsLive(at: time) })
            ?? openPause(at: time).flatMap { $0.start > time ? $0 : nil }
        guard let interval = covering else { return .recording }
        return interval.end.map(CapturePauseStatus.pausedUntil) ?? .pausedUntilResumed
    }
    /// Milliseconds of [from, to) inside un-widened pauses; an open pause ends at `to` for this sum.
    func pausedMilliseconds(from: UInt64, to: UInt64) -> UInt64 {
        guard to > from else { return 0 }
        let pieces = intervals.compactMap { interval -> (UInt64, UInt64)? in
            let low = max(from, interval.start), high = min(to, interval.end ?? to)
            return high > low ? (low, high) : nil
        }.sorted { $0.0 < $1.0 }
        var total: UInt64 = 0, reached = from
        for (low, high) in pieces where high > reached {
            total += high - max(low, reached); reached = high
        }
        return total
    }
    /// R131: records that the open pause was seen in force at `now`, raising its high-water mark. The mark
    /// changes in memory at once (the safer direction) and is written whenever it is a second or more ahead
    /// of the last persisted mark. That test is against `persistedMarks`, not against the previous in-memory
    /// mark, so a write that failed is retried at the next observation even when `now` has stepped back.
    ///
    /// `waitForWriter: false` is for reads made while a screen draws (the Home pendant chip, the pendant sheet). The
    /// in-memory mark still rises at once, but the write goes on GRDB's writer queue instead of waiting for it on the
    /// main thread, where another long write held it for two seconds. One such write per pause
    /// is in flight at a time; the GRDB writer runs writes in order and the UPDATE never lowers a stored mark, so a
    /// later Resume or synchronous observation is never undone by it.
    func observe(now: UInt64, waitForWriter: Bool = true) {
        guard let open = openPause(at: now), let index = intervals.lastIndex(of: open) else { return }
        let mark = max(open.observedUntil ?? open.start, now)
        intervals[index].observedUntil = mark
        let persisted = persistedMarks[open.id] ?? open.start
        guard mark >= persisted + Self.markPersistStep, let value = try? Self.signed(mark) else { return }
        guard waitForWriter else { return queueMarkWrite(id: open.id, mark: mark, value: value) }
        do {
            try database.queue.write(Self.markUpdate(id: open.id, value: value))
            persistedMarks[open.id] = mark
        } catch {}
    }
    private static func markUpdate(id: Int64, value: Int64) -> @Sendable (Database) throws -> Void {
        { db in
            try db.execute(sql: "UPDATE capture_pause SET observed_until=? WHERE id=? AND (observed_until IS NULL OR observed_until < ?)",
                           arguments: [value, id, value])
        }
    }
    /// A mark raised while this write waited is written as soon as it lands, so a screen left open with nothing
    /// else observing still persists the latest mark. A failed write is retried at the next observation.
    private func queueMarkWrite(id: Int64, mark: UInt64, value: Int64) {
        guard markWritesInFlight.insert(id).inserted else { return }
        database.queue.asyncWrite(Self.markUpdate(id: id, value: value)) { [weak self] _, result in
            DispatchQueue.main.async {
                guard let self else { return }
                self.markWritesInFlight.remove(id)
                guard case .success = result else { return }
                let persisted = max(self.persistedMarks[id] ?? mark, mark)
                self.persistedMarks[id] = persisted
                if let latest = self.intervals.last(where: { $0.id == id })?.observedUntil,
                   latest >= persisted + Self.markPersistStep, let next = try? Self.signed(latest) {
                    self.queueMarkWrite(id: id, mark: latest, value: next)
                }
            }
        }
    }
    /// Inserts a pause starting at `now`. Returns nil, writing nothing, while one is open.
    @discardableResult
    func pause(length: CapturePauseLength, source: CapturePauseSource, now: UInt64,
               placeRetention: CapturePlaceRetention? = nil) throws -> CapturePauseInterval? {
        try pause(until: length.milliseconds.map { now + $0 }, source: source, now: now, placeRetention: placeRetention)
    }
    /// PAUSE1: inserts a pause from `now` until a wall-clock `deadline`, or until resumed when nil. Returns nil,
    /// writing nothing, while one is open or when the deadline is not after `now`.
    @discardableResult
    func pause(until deadline: UInt64?, source: CapturePauseSource, now: UInt64,
               placeRetention: CapturePlaceRetention? = nil) throws -> CapturePauseInterval? {
        guard openPause(at: now) == nil, deadline.map({ $0 > now }) ?? true else { return nil }
        let start = try Self.signed(now), end = try deadline.map(Self.signed)
        let id = try database.queue.write { db -> Int64 in
            try db.execute(sql: "INSERT INTO capture_pause(start_time,end_time,resumed_at,source,observed_until) VALUES(?,?,NULL,?,?)",
                           arguments: [start, end, source.rawValue, start])
            let id = db.lastInsertedRowID
            if let placeRetention { try Self.savePlaceRetention(db, id: id, retention: placeRetention) }
            return id
        }
        persistedMarks[id] = now
        let interval = CapturePauseInterval(id: id, start: now, deadline: deadline, resumedAt: nil, source: source,
                                            observedUntil: now, placeRetention: placeRetention)
        intervals.append(interval)
        return interval
    }

    private static func savePlaceRetention(_ db: Database, id: Int64, retention: CapturePlaceRetention) throws {
        let encoded = String(decoding: try JSONEncoder().encode(retention), as: UTF8.self)
        try db.execute(sql: "INSERT INTO setting(key,value) VALUES(?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value",
                       arguments: [placeRetentionPrefix + String(id), encoded])
    }

    func updatePlaceRetention(_ id: Int64, _ retention: CapturePlaceRetention) throws {
        guard let index = intervals.firstIndex(where: { $0.id == id }), intervals[index].placeRetention != retention else { return }
        do {
            try database.queue.write { try Self.savePlaceRetention($0, id: id, retention: retention) }
            intervals[index].placeRetention = retention
        } catch {
            var conservative = retention
            conservative.keepWholePause()
            intervals[index].placeRetention = conservative
            throw error
        }
    }
    /// PAUSE1: moves the open pause's end to `deadline`, or makes it open-ended when nil. The same row keeps its
    /// start, source and mark, so live drops, ring discards and relaunch all read the new end. Returns nil, writing
    /// nothing, when none is open or the deadline is not after both now and the pause's start.
    @discardableResult
    func changeDeadline(to deadline: UInt64?, now: UInt64) throws -> CapturePauseInterval? {
        guard let open = openPause(at: now), let index = intervals.lastIndex(of: open) else { return nil }
        if let deadline, deadline <= max(now, open.start) { return nil }
        let value = try deadline.map(Self.signed)
        try database.queue.write { db in
            try db.execute(sql: "UPDATE capture_pause SET end_time=? WHERE id=? AND resumed_at IS NULL", arguments: [value, open.id])
            guard db.changesCount == 1 else { throw WireError.invalidValue }
        }
        let changed = CapturePauseInterval(id: open.id, start: open.start, deadline: deadline, resumedAt: nil, source: open.source,
                                           observedUntil: open.observedUntil, placeRetention: open.placeRetention)
        intervals[index] = changed
        return changed
    }
    /// Ends the open pause at once: `resumed_at` is now, or the start when the clock is behind it (the CHECK),
    /// so live capture and the status return to recording immediately, whatever the mark says (R131 amendment).
    /// The same write persists the in-memory mark, so the ring interval survives a kill exactly.
    /// Returns nil, writing nothing, when none is open.
    @discardableResult
    func resume(now: UInt64) throws -> CapturePauseInterval? {
        guard let open = openPause(at: now), let index = intervals.lastIndex(of: open) else { return nil }
        let resumed = max(now, open.start), mark = max(open.observedUntil ?? open.start, resumed)
        let value = try Self.signed(resumed), markValue = try Self.signed(mark)
        try database.queue.write { db in
            try db.execute(sql: "UPDATE capture_pause SET resumed_at=?, observed_until=MAX(COALESCE(observed_until,start_time),?) WHERE id=? AND resumed_at IS NULL",
                           arguments: [value, markValue, open.id])
            guard db.changesCount == 1 else { throw WireError.invalidValue }
        }
        persistedMarks[open.id] = mark
        let ended = CapturePauseInterval(id: open.id, start: open.start, deadline: open.deadline, resumedAt: resumed, source: open.source,
                                         observedUntil: mark, placeRetention: open.placeRetention)
        intervals[index] = ended
        return ended
    }
}

extension CapturePauseStore {
    /// A stable compare token deliberately excludes the advancing observation mark.
    struct AskState: Codable, Equatable {
        var id: Int64
        var start: UInt64
        var deadline: UInt64?
        var resumed: UInt64?
        var source: String
        func isOpen(at now: UInt64) -> Bool { resumed == nil && deadline.map { $0 > now } ?? true }
        var text: String {
            if let deadline { return "Paused until " + Date(timeIntervalSince1970: Double(deadline) / 1000).formatted(date: .abbreviated, time: .shortened) }
            return "Paused until resumed"
        }
    }
    static func askStates(_ db: Database) throws -> [AskState] {
        try Row.fetchAll(db, sql: "SELECT * FROM capture_pause ORDER BY start_time,id").map {
            AskState(id: $0["id"], start: $0["start_time"], deadline: $0["end_time"], resumed: $0["resumed_at"], source: $0["source"])
        }
    }
    /// Retain completed pause intervals on undo: missed audio cannot be recovered, and ring audio must
    /// remain private. Restoring a pause starts a new interval now with its original deadline/source.
    static func askSet(_ db: Database, paused: Bool, deadline: UInt64?, source: String = "app", observedUntil: UInt64? = nil, now: UInt64) throws {
        guard now <= UInt64(Int64.max), deadline.map({ $0 <= UInt64(Int64.max) && $0 > now }) ?? true else {
            throw AskRecapError.reason("The pause deadline passed. Ask again.")
        }
        if let open = try askStates(db).last(where: { $0.isOpen(at: now) }) {
            guard !paused else { throw AskRecapError.reason("Recording is already paused.") }
            let end = Int64(max(now, open.start))
            try db.execute(sql: "UPDATE capture_pause SET resumed_at=?,observed_until=MAX(COALESCE(observed_until,start_time),?) WHERE id=?", arguments: [end, Int64(min(UInt64(Int64.max), max(UInt64(end), observedUntil ?? 0))), open.id])
        } else {
            guard paused else { throw AskRecapError.reason("Recording is already resumed.") }
            try db.execute(sql: "INSERT INTO capture_pause(start_time,end_time,source,observed_until) VALUES(?,?,?,?)", arguments: [Int64(now), deadline.map(Int64.init), source, Int64(now)])
        }
    }
    func reloadAfterAsk() throws {
        let loaded = try CapturePauseStore(database: database)
        intervals = loaded.intervals
        persistedMarks = loaded.persistedMarks
    }
}
