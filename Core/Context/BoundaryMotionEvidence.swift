import Foundation

/// Device activity at recording wall time, never an assertion about the owner's whereabouts.
/// Slice 6 consumes these observations; absence, stationary and walking never imply a boundary.
struct BoundaryMotionEvent: Codable, Hashable {
    struct Flags: OptionSet, Codable, Hashable {
        let rawValue: UInt8
        static let stationary = Self(rawValue: 1 << 0)
        static let walking = Self(rawValue: 1 << 1)
        static let running = Self(rawValue: 1 << 2)
        static let automotive = Self(rawValue: 1 << 3)
        static let cycling = Self(rawValue: 1 << 4)
        static let unknown = Self(rawValue: 1 << 5)
    }
    enum Confidence: Int, Codable { case low, medium, high }
    let start: Date
    let flags: Flags
    let confidence: Confidence
}

/// A small, device-local seam. No schema/grouping/model contract changes. Main queue only.
/// History is bounded to six hours per resume; anything older/missing remains unknown.
final class BoundaryMotionEvidence {
    struct State: Codable {
        var enabledAt: Date?
        var asked = false
        var historyThrough: Date?
        var events: [BoundaryMotionEvent] = []
    }
    private(set) var state: State
    private let url: URL?
    private let snapshot: BoundaryMotionSnapshot?
    /// Serial queue that encodes and writes motion.json so encoding and renaming do not block the main thread
    /// on a large batch of motion events. Nil writes inline on the caller, as tests do.
    private let writer: DispatchQueue?
    /// Bumped by `forget()`. A background write queued before it is dropped, so account deletion never
    /// sees motion.json recreated. Locked because the writer queue reads it.
    private let epochLock = NSLock()
    private var epochValue = 0
    var epoch: Int { epochLock.lock(); defer { epochLock.unlock() }; return epochValue }
    /// `publish` mirrors opted-in events into a lock-protected snapshot the background
    /// conversation builder may read (BNDS6). Only the app's single source publishes.
    init(url: URL? = nil, publish snapshot: BoundaryMotionSnapshot? = nil, writer: DispatchQueue? = nil) {
        self.url = url; self.snapshot = snapshot; self.writer = writer
        var loaded = url.flatMap { try? Data(contentsOf: $0) }.flatMap { try? JSONDecoder().decode(State.self, from: $0) } ?? State()
        // Live readings rely on sorted, repeat-free events; repair an older or damaged file once, here.
        loaded.events = Self.ordered(loaded.events)
        state = loaded
        snapshot?.set(state)
    }
    /// True while live events sit in memory that motion.json does not have yet.
    private(set) var dirty = false
    func update(_ body: (inout State) -> Void) throws {
        var next = state; body(&next)
        try write(next)
        state = next
        dirty = false
        snapshot?.set(next)
    }
    /// Waits on the writer queue, so it lands after any background write already queued.
    private func write(_ value: State) throws {
        let url = self.url
        guard let writer else { return try Self.save(value, to: url) }
        try writer.sync { try Self.save(value, to: url) }
    }
    private static func save(_ value: State, to url: URL?) throws {
        guard let url else { return }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(value).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        var local = url
        var values = URLResourceValues(); values.isExcludedFromBackup = true
        try local.setResourceValues(values)
    }
    /// Writes live events that are still only in memory, and waits for any background write already
    /// queued, so going to the background or quitting never leaves a save half done on the writer queue.
    func flush() throws {
        guard dirty else { writer?.sync {}; return }
        try write(state)
        dirty = false
    }
    /// `flush()` without the wait: on main, takes a copy of the state, then encodes and writes it on the
    /// writer queue. `done` runs on main, with the error if the write failed (the events stay dirty for the
    /// next flush). Without a writer queue it is `flush()`.
    func flushInBackground(_ done: @escaping (Error?) -> Void) {
        guard dirty else { return }
        guard let writer else {
            do { try flush(); done(nil) } catch { done(error) }
            return
        }
        let value = state, url = self.url, mine = epoch
        dirty = false
        writer.async { [weak self] in
            guard let self, mine == self.epoch else { return }
            var failure: Error?
            do { try Self.save(value, to: url) } catch { failure = error }
            DispatchQueue.main.async {
                if failure != nil, mine == self.epoch { self.dirty = true }
                done(failure)
            }
        }
    }
    /// In memory only: the account eraser removes the file with the rest of the storage root.
    /// Waits out a background write in progress and drops any queued that has not started.
    func forget() {
        epochLock.lock(); epochValue += 1; epochLock.unlock()
        writer?.sync {}
        state = State(); dirty = false
    }
    func ingest(_ events:[BoundaryMotionEvent], from start: Date, through end: Date, historyThrough: Date? = nil) throws {
        try update { state in
            Self.merge(&state, events, from: start, through: end)
            if let historyThrough { state.historyThrough = historyThrough }
        }
    }
    /// `ingest` for the Core Motion history read at each foreground: the events reach memory and the
    /// snapshot at once, and the file is written off main. A failed write keeps them dirty for the next flush.
    func ingestInBackground(_ events: [BoundaryMotionEvent], from start: Date, through end: Date, historyThrough: Date,
                            done: @escaping (Error?) -> Void) {
        var next = state
        Self.merge(&next, events, from: start, through: end)
        next.historyThrough = historyThrough
        state = next
        dirty = true
        snapshot?.set(next)
        flushInBackground(done)
    }
    /// One live event, kept in memory and the snapshot only; `flush()` writes it later.
    /// Returns false when nothing changed, such as a repeat of an event already stored.
    /// Core Motion delivers on main and can repeat a start time with new flags or confidence.
    /// Insert out-of-order events by binary search instead of re-sorting the week on main.
    @discardableResult
    func ingestLive(_ event: BoundaryMotionEvent, from start: Date, through end: Date) -> Bool {
        guard event.start >= start, event.start <= end, event.start.timeIntervalSince1970.isFinite else { return false }
        let before = state.events.count
        var inserted: Int?
        if let last = state.events.last, event.start <= last.start {
            let index = Self.insertionIndex(of: event, in: state.events)
            var next = state
            if index == state.events.count || state.events[index] != event { next.events.insert(event, at: index); inserted = index }
            // A repeat still expires events that left the window, as the full merge did.
            Self.trim(&next, through: end)
            guard next.events != state.events else { return false }
            state = next
        } else {
            state.events.append(event); inserted = before
            Self.trim(&state, through: end)
        }
        dirty = true
        // Apply only this change to the snapshot instead of copying and filtering a week of events on every reading.
        let removed = before + (inserted == nil ? 0 : 1) - state.events.count
        snapshot?.apply(inserting: inserted.map { (event: event, index: $0) }, droppingFirst: removed, expecting: before, else: state)
        return true
    }
    /// The order events are kept in: start, then flags, then confidence. Equal under it means equal events.
    static func precedes(_ a: BoundaryMotionEvent, _ b: BoundaryMotionEvent) -> Bool {
        if a.start != b.start { return a.start < b.start }
        if a.flags.rawValue != b.flags.rawValue { return a.flags.rawValue < b.flags.rawValue }
        return a.confidence.rawValue < b.confidence.rawValue
    }
    /// The events in `precedes` order without repeats; already-ordered input (the normal case) is returned as is.
    private static func ordered(_ events: [BoundaryMotionEvent]) -> [BoundaryMotionEvent] {
        zip(events, events.dropFirst()).allSatisfy({ precedes($0.0, $0.1) }) ? events : Array(Set(events)).sorted(by: precedes)
    }
    /// First index whose event does not precede `event`, in events kept in `precedes` order.
    private static func insertionIndex(of event: BoundaryMotionEvent, in events: [BoundaryMotionEvent]) -> Int {
        var low = 0, high = events.count
        while low < high {
            let mid = (low + high) / 2
            if precedes(events[mid], event) { low = mid + 1 } else { high = mid }
        }
        return low
    }
    /// Merges a batch (a history read) into the stored events: only the batch is sorted, then the two sorted
    /// runs are merged in one pass, dropping repeats.
    private static func merge(_ state: inout State, _ events: [BoundaryMotionEvent], from start: Date, through end: Date) {
        let oldest = end.addingTimeInterval(-7 * 86400)
        let incoming = events.filter {
            $0.start >= start && $0.start <= end && $0.start.timeIntervalSince1970.isFinite && $0.start >= oldest
        }.sorted(by: precedes)
        let stored = ordered(state.events.filter { $0.start >= oldest })
        var merged: [BoundaryMotionEvent] = []
        merged.reserveCapacity(stored.count + incoming.count)
        var i = 0, j = 0
        while i < stored.count || j < incoming.count {
            let next: BoundaryMotionEvent
            if j == incoming.count || (i < stored.count && !precedes(incoming[j], stored[i])) {
                next = stored[i]; i += 1
            } else {
                next = incoming[j]; j += 1
            }
            if merged.last != next { merged.append(next) }
        }
        state.events = merged
        // Never turn a storage cap into an implied interval of known activity.
        if state.events.count > 10_000 { state.events.removeFirst(state.events.count - 10_000) }
    }
    /// Events are sorted, so only the oldest ones can fall outside the window.
    private static func trim(_ state: inout State, through end: Date) {
        let oldest = end.addingTimeInterval(-7 * 86400)
        let stale = state.events.prefix { $0.start < oldest }.count
        if stale > 0 { state.events.removeFirst(stale) }
        if state.events.count > 10_000 { state.events.removeFirst(state.events.count - 10_000) }
    }
    /// Event starts only. Does not extend the last activity across unobserved recording time.
    func events(from start: Date, through end: Date) -> [BoundaryMotionEvent] {
        state.events.filter { $0.start >= start && $0.start <= end }
    }
}

/// BNDS6: thread-safe, read-only view of opted-in motion events for the conversation builder,
/// which drains off the main queue. Disabled motion publishes nothing; events stay local.
final class BoundaryMotionSnapshot {
    static let shared = BoundaryMotionSnapshot()
    private let lock = NSLock()
    /// Every stored event, in the evidence's order; `since` (the opt-in) is applied when read. nil: motion is off.
    private var events: [BoundaryMotionEvent] = []
    private var since: Date?
    func set(_ state: BoundaryMotionEvidence.State) {
        lock.lock(); defer { lock.unlock() }
        events = state.events; since = state.enabledAt
    }
    /// One live change, repeated in place: `event` inserted at its index, then the oldest `count` dropped, as the
    /// evidence did. Falls back to `set(state)` if this copy no longer holds `expecting` events.
    func apply(inserting change: (event: BoundaryMotionEvent, index: Int)?, droppingFirst count: Int, expecting: Int,
               else state: BoundaryMotionEvidence.State) {
        lock.lock(); defer { lock.unlock() }
        guard events.count == expecting, since == state.enabledAt,
              change.map({ $0.index <= events.count }) ?? true, count >= 0 else {
            events = state.events; since = state.enabledAt; return
        }
        if let change { events.insert(change.event, at: change.index) }
        if count > 0 { events.removeFirst(min(count, events.count)) }
    }
    /// Event starts in [lo, hi] recording wall milliseconds, sorted. Never extends the last state, and nothing from
    /// before the opt-in.
    func events(from lo: Int64, through hi: Int64) -> [BoundaryMotionEvent] {
        lock.lock(); defer { lock.unlock() }
        guard let since else { return [] }
        return events.filter { let t = Self.milliseconds($0.start); return $0.start >= since && t >= lo && t <= hi }
    }
    static func milliseconds(_ date: Date) -> Int64 { Int64((date.timeIntervalSince1970 * 1000).rounded()) }
}
