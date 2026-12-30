import Foundation
import GRDB

/// CALB1 (CAL slice S2, cal-scope.md §2 (a), (b), (d), (e)): calendar events and phone calls as
/// conversation boundaries. The builder reads both from the database only, so it stays a function
/// of the database and runs in the background without EventKit or CallKit: the app copies kept
/// calendar events into `calendar_event` (`CalendarSync`) and records each phone call's start and
/// end as a `connection_event` (`PhoneCallObserver`; never the number or the contact).
enum ConversationHints {
    /// An event edge looks for a pause this far either side of it; a call start this close to a
    /// meeting's end replaces that end.
    static let edgeReach: Int64 = 600_000
    /// CALE1: the scheduled end is a hint. The search reaches this far past the end so an event that
    /// runs over ends at its own break, not at a short pause near the clock time.
    static let overrunReach: Int64 = 1_800_000
    /// CALE1: how fast a pause loses weight with its distance from the edge. Inside the event a
    /// lull is most likely part of it, so weight falls fast; outside it (before the start, after
    /// the end) the talk may simply have started late or run over, so weight falls slowly.
    static let insideFade: Int64 = 300_000
    static let outsideFade: Int64 = 900_000
    /// Events are read for [first line − 15 min, last line + 15 min].
    static let readMargin: Int64 = 900_000
    /// CS1's minimum gap and R36's place pause: the shortest pause a calendar edge may split at.
    static let edgePause: Int64 = ConversationRules.placePause
    static let callStart = "phone_call_start"
    static let callEnd = "phone_call_end"
    /// CALL2 diagnostics, never boundaries: a call already connected when observing started, and a
    /// connected call first reported already over (its edges happened while the app was not running).
    static let callAdopted = "phone_call_adopted"
    static let callUnseen = "phone_call_unseen"
    /// Custody records with no UTC take the sync time (CaptureSession); their lines get no calendar match.
    static let unknownTime = "ring_time_unknown"

    // MARK: - The calendar copy (§2 (a))

    /// One EventKit occurrence as the app reads it. `others` counts attendees other than the owner
    /// (names may be missing); `declined` is the owner's own participant status.
    struct CalendarRecord: Equatable {
        var id: String
        var occurrence: Int64
        var title: String
        var start: Int64
        var end: Int64
        var allDay = false
        var cancelled = false
        var declined = false
        var others = 0
        var attendees: [String] = []
        var notes: String? = nil
        /// CALU2: the event's place as the calendar has it (an address or a room); nil when none.
        var location: String? = nil
    }

    /// Timed, not cancelled, not declined by the owner, and with another attendee or a title.
    static func keep(_ record: CalendarRecord) -> Bool {
        !record.allDay && !record.cancelled && !record.declined && record.end > record.start
            && (record.others > 0 || !record.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    /// CALU2: a place cut to one line of at most 150 characters, with link-only lines (a meeting join) dropped.
    static func cleanLocation(_ location: String?) -> String? {
        guard let lines = cleanNotes(location)?.components(separatedBy: "\n") else { return nil }
        let text = String(lines.joined(separator: ", ").prefix(150)).trimmingCharacters(in: .whitespaces)
        return text.isEmpty ? nil : text
    }

    /// CALU2: an all-day entry kept as recap context: not cancelled or declined, with a title.
    static func keepAllDay(_ record: CalendarRecord) -> Bool {
        record.allDay && !record.cancelled && !record.declined && record.end > record.start
            && !record.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// CALU2: replaces the copy of the all-day entries overlapping [lo, hi]. Never touches boundaries or links.
    static func storeAllDay(_ db: Database, _ records: [CalendarRecord], from lo: Int64, to hi: Int64) throws {
        guard try db.tableExists("calendar_all_day") else { return }
        struct Entry: Hashable { var id: String; var occurrence: Int64; var title: String; var start: Int64; var end: Int64 }
        let wanted = Set(records.filter(keepAllDay).map {
            Entry(id: $0.id, occurrence: $0.occurrence, title: $0.title.trimmingCharacters(in: .whitespacesAndNewlines), start: $0.start, end: $0.end)
        })
        let stored = Set(try Row.fetchAll(db, sql: "SELECT event_id,occurrence,title,start_time,end_time FROM calendar_all_day WHERE start_time<? AND end_time>?",
                                          arguments: [hi, lo]).map {
            Entry(id: $0["event_id"], occurrence: $0["occurrence"], title: $0["title"], start: $0["start_time"], end: $0["end_time"])
        })
        // Release review M1: an unchanged copy is not rewritten, so the 5-minute refresh does not wake whole-library reads.
        guard wanted != stored else { return }
        try db.execute(sql: "DELETE FROM calendar_all_day WHERE start_time<? AND end_time>?", arguments: [hi, lo])
        for entry in wanted {
            try db.execute(sql: "INSERT OR REPLACE INTO calendar_all_day(event_id,occurrence,title,start_time,end_time) VALUES(?,?,?,?,?)",
                           arguments: [entry.id, entry.occurrence, entry.title, entry.start, entry.end])
        }
    }

    /// CALU2: titles of the all-day entries overlapping [start, end], at most 4, in calendar order without repeats.
    static func allDay(_ db: Database, start: Int64, end: Int64) throws -> [String] {
        guard try db.tableExists("calendar_all_day") else { return [] }
        var seen = Set<String>()
        return Array(try String.fetchAll(db, sql: "SELECT title FROM calendar_all_day WHERE start_time<? AND end_time>? ORDER BY start_time,title,id",
                                         arguments: [end, start]).filter { seen.insert($0.lowercased()).inserted }.prefix(4))
    }

    /// Notes cut to 500 characters, with link-only lines (meeting joins, dial-ins) dropped.
    static func cleanNotes(_ notes: String?) -> String? {
        guard let notes else { return nil }
        let lines = notes.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }.filter { line in
            guard !line.isEmpty else { return false }
            let bare = line.trimmingCharacters(in: CharacterSet(charactersIn: "<>()[]"))
            return !(bare.split(whereSeparator: \.isWhitespace).count == 1 && bare.range(of: #"^[a-zA-Z][a-zA-Z0-9+.-]*://\S+$"#, options: .regularExpression) != nil)
        }
        let text = String(lines.joined(separator: "\n").prefix(500))
        return text.isEmpty ? nil : text
    }

    /// How far a re-timed occurrence of the same event may move and still carry its row's `unlinked`
    /// flag: under half a day, so a daily series' neighbouring occurrence never takes it.
    static let churnReach: Int64 = 12 * 3_600_000

    /// Replaces the copy of the events overlapping [lo, hi] with the kept `records`, keeping each
    /// occurrence's row (and its `unlinked` flag). Rows are written only when they differ, so a
    /// no-op refresh changes nothing. Returns true when anything changed.
    @discardableResult
    static func storeCalendar(_ db: Database, _ records: [CalendarRecord], from lo: Int64, to hi: Int64) throws -> Bool {
        var changed = false
        var kept = Set<String>()
        var reused = Set<Int64>()
        // AUD-CC3: only a row whose own key is gone from this refresh may carry its flag to a new key.
        let incoming = Set(records.filter(keep).map { $0.id + "\u{0}" + String($0.occurrence) })
        for record in records where keep(record) {
            let key = record.id + "\u{0}" + String(record.occurrence)
            guard kept.insert(key).inserted else { continue }
            let attendees = String(decoding: try JSONEncoder().encode(record.attendees), as: UTF8.self)
            let notes = cleanNotes(record.notes)
            let title = record.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let location = cleanLocation(record.location)
            if let row = try Row.fetchOne(db, sql: "SELECT id,title,start_time,end_time,attendees,notes FROM calendar_event WHERE event_id=? AND occurrence=?", arguments: [record.id, record.occurrence]) {
                if (row["title"] as String) != title || (row["start_time"] as Int64) != record.start || (row["end_time"] as Int64) != record.end
                    || (row["attendees"] as String) != attendees || (row["notes"] as String?) != notes {
                    try db.execute(sql: "UPDATE calendar_event SET title=?,start_time=?,end_time=?,attendees=?,notes=? WHERE id=?",
                                   arguments: [title, record.start, record.end, attendees, notes, row["id"] as Int64])
                    changed = true
                }
                // CALU2: the place is recap context only, so a new place never rebuilds conversations.
                try db.execute(sql: "UPDATE calendar_event SET location=? WHERE id=? AND location IS NOT ?",
                               arguments: [location, row["id"] as Int64, location])
            } else if let row = try Row.fetchAll(db, sql: """
                SELECT id,event_id,occurrence FROM calendar_event
                WHERE unlinked=1 AND start_time<? AND end_time>?
                  AND ((event_id=? AND ABS(start_time-?)<?) OR (title=? AND start_time<? AND end_time>?))
                ORDER BY event_id=? DESC,ABS(start_time-?),id
                """, arguments: [hi, lo, record.id, record.start, churnReach, title, record.end, record.start,
                                 record.id, record.start]).first(where: {
                    !reused.contains($0["id"] as Int64)
                        && !incoming.contains(($0["event_id"] as String) + "\u{0}" + String($0["occurrence"] as Int64))
                }), let id = row["id"] as Int64? {
                // Provider re-syncs can replace identifiers, and series edits can replace the
                // occurrence timestamp. Reuse a row in this window whose own occurrence is gone:
                // the same event moved by under `churnReach` (a series re-time), or a same-title
                // row overlapping this occurrence (a re-sync). The owner's "not this meeting" choice
                // survives that churn without spreading to other occurrences or same-named meetings.
                try db.execute(sql: "UPDATE calendar_event SET event_id=?,occurrence=?,title=?,start_time=?,end_time=?,attendees=?,notes=?,location=? WHERE id=?",
                               arguments: [record.id, record.occurrence, title, record.start, record.end, attendees, notes, location, id])
                reused.insert(id)
                changed = true
            } else {
                try db.execute(sql: "INSERT INTO calendar_event(event_id,occurrence,title,start_time,end_time,attendees,notes,location) VALUES(?,?,?,?,?,?,?,?)",
                               arguments: [record.id, record.occurrence, title, record.start, record.end, attendees, notes, location])
                changed = true
            }
        }
        for row in try Row.fetchAll(db, sql: "SELECT id,event_id,occurrence FROM calendar_event WHERE start_time<? AND end_time>?", arguments: [hi, lo]) {
            let key = (row["event_id"] as String) + "\u{0}" + String(row["occurrence"] as Int64)
            guard !kept.contains(key) else { continue }
            try db.execute(sql: "DELETE FROM calendar_event WHERE id=?", arguments: [row["id"] as Int64])
            changed = true
        }
        if changed {
            try db.execute(sql: "UPDATE conversation SET calendar_event_id=NULL WHERE calendar_event_id IS NOT NULL AND calendar_event_id NOT IN (SELECT id FROM calendar_event WHERE unlinked=0)")
        }
        return changed
    }

    /// CALS3: local invite context. Reading it never creates a person or a voice assignment.
    struct Invite: Equatable {
        let id: Int64
        let title: String
        let start: Int64
        let end: Int64
        let attendees: [String]
        /// CALU2: the event's place, already cleaned; nil when none.
        var location: String? = nil
    }
    static func invite(_ db: Database, conversation: Int64) throws -> Invite? {
        guard let row = try Row.fetchOne(db, sql: """
            SELECT e.* FROM calendar_event e JOIN conversation c ON c.calendar_event_id=e.id
            WHERE c.id=? AND c.import_id IS NULL AND c.state!='merged' AND e.unlinked=0
            """, arguments: [conversation]) else { return nil }
        let names = (try? JSONDecoder().decode([String].self, from: Data((row["attendees"] as String).utf8))) ?? []
        var seen = Set<String>()
        let attendees = names.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
        return Invite(id: row["id"], title: row["title"], start: row["start_time"], end: row["end_time"], attendees: attendees,
                      location: row.hasColumn("location") ? row["location"] : nil)
    }

    // MARK: - Reading hints

    struct Event: Equatable { let id: Int64; let start: Int64; let end: Int64 }
    /// A phone call's edges; either may be missing (an ongoing call, or one already in progress at launch).
    struct Call: Equatable { var start: Int64?; var end: Int64? }

    /// Linked (not unlinked) events overlapping [lo, hi]. With `encounters`, only events that can mark where
    /// a conversation starts or ends (`solo`).
    static func events(_ db: Database, from lo: Int64, to hi: Int64, encounters: Bool = false) throws -> [Event] {
        guard try db.tableExists("calendar_event") else { return [] }
        return try Row.fetchAll(db, sql: "SELECT id,start_time,end_time FROM calendar_event WHERE unlinked=0 AND start_time<? AND end_time>?"
                                    + (encounters ? " AND NOT \(solo)" : "") + " ORDER BY start_time,id",
                                arguments: [hi, lo]).map { Event(id: $0["id"], start: $0["start_time"], end: $0["end_time"]) }
    }

    /// SOLO1: an entry with no other attendee and no place is a personal reminder, not an encounter.
    /// It still links to the conversation it overlaps so its title can provide context, but neither edge
    /// can split a conversation.
    static let solo = "(attendees IN ('[]','') AND TRIM(COALESCE(location,''))='')"

    /// Calls with an edge in [lo, hi], paired by the call's random id.
    static func calls(_ db: Database, from lo: Int64, to hi: Int64) throws -> [Call] {
        let rows = try Row.fetchAll(db, sql: """
            SELECT kind,detail,CAST(round(time*1000) AS INTEGER) AS ms FROM connection_event
            WHERE kind IN (?,?) AND time>=? AND time<=? ORDER BY time,id
            """, arguments: [callStart, callEnd, Double(lo) / 1000, Double(hi) / 1000])
        var calls: [String: Call] = [:], order: [String] = []
        for row in rows {
            let id: String = row["detail"], ms: Int64 = row["ms"]
            if calls[id] == nil { order.append(id); calls[id] = Call() }
            if (row["kind"] as String) == callStart { calls[id]!.start = calls[id]!.start.map { min($0, ms) } ?? ms }
            else { calls[id]!.end = calls[id]!.end.map { max($0, ms) } ?? ms }
        }
        return order.map { calls[$0]! }
    }

    /// The boundary hints for one stretch of ordered chunks: the indices a new conversation starts
    /// at, for a call and for a calendar edge; `meetings` are the matched events, inside which a
    /// soft pause joins.
    struct Plan: Equatable {
        var calls: Set<Int> = []
        var calendar: Set<Int> = []
        var meetings: [Event] = []
        var splits: Set<Int> { calls.union(calendar) }
        /// True when the pause [end, start] lies inside a matched event.
        func inMeeting(after end: Int64, before start: Int64) -> Bool {
            meetings.contains { $0.start <= end && start <= $0.end }
        }
    }

    static func plan(_ db: Database, chunks: [ConversationBuilder.Chunk]) throws -> Plan {
        guard chunks.count > 1 else { return Plan() }
        let lo = chunks.map(\.start).min()!, hi = chunks.map(\.end).max()!
        let events = try events(db, from: lo - readMargin, to: hi + readMargin, encounters: true)
        let calls = try calls(db, from: lo - ConversationRules.hardGap, to: hi + ConversationRules.hardGap)
        guard !events.isEmpty || !calls.isEmpty else { return Plan() }
        let stamps = events.isEmpty ? [] : try unknownStamps(db, from: lo, to: hi)
        let voices = try Voices.read(db, from: lo - Voices.window, to: hi + listeningReach + Voices.window)
        return plan(chunks: chunks, events: events, calls: calls, unknown: Set(chunks.indices.filter { unknown(chunks[$0].start, stamps) }), voices: voices)
    }

    /// Who spoke when, as the voice labels have it: the evidence for SPLT1's two voice rules below. A turn's key is
    /// its person, else its voice cluster; turns with neither (unlabeled, mixed) count as speech of no known voice.
    /// Voice labels land with the transcript (a Recap server result commits text and turns together), so they are
    /// there when the lines are grouped; where they are missing the rules find no evidence and change nothing.
    struct Voices: Equatable {
        struct Turn: Equatable { let start: Int64; let end: Int64; let key: String?; let owner: Bool }
        /// Sorted by start.
        var turns: [Turn] = []
        /// How far before and after a call the voices are compared.
        static let window: Int64 = 600_000
        /// Each side of a call needs at least this much labeled speech before the voices count as evidence.
        static let enough: Int64 = 20_000

        static func read(_ db: Database, from lo: Int64, to hi: Int64) throws -> Voices {
            guard try db.tableExists("speaker_turn"), try db.tableExists("person") else { return Voices() }
            let rows = try Row.fetchAll(db, sql: """
                SELECT t.start_time,t.end_time,t.person_id,t.voice_cluster,COALESCE(p.is_self,0) AS owner
                FROM speaker_turn t LEFT JOIN person p ON p.id=t.person_id
                WHERE t.start_time<? AND t.end_time>? ORDER BY t.start_time,t.id
                """, arguments: [hi, lo])
            return Voices(turns: rows.map { row in
                let person: Int64? = row["person_id"], cluster: Int64? = row["voice_cluster"]
                return Turn(start: row["start_time"], end: row["end_time"], key: person.map { "p\($0)" } ?? cluster.map { "c\($0)" },
                            owner: (row["owner"] as Int64? ?? 0) != 0)
            })
        }

        private func overlapping(_ lo: Int64, _ hi: Int64) -> [(turn: Turn, ms: Int64)] {
            turns.compactMap { turn in
                let ms = min(turn.end, hi) - max(turn.start, lo)
                return ms > 0 ? (turn, ms) : nil
            }
        }
        /// Labeled speech (any turn) in [lo, hi].
        func labeled(_ lo: Int64, _ hi: Int64) -> Int64 { overlapping(lo, hi).reduce(Int64(0)) { $0 + $1.ms } }
        /// The owner's own speech in [lo, hi].
        func owner(_ lo: Int64, _ hi: Int64) -> Int64 { overlapping(lo, hi).filter { $0.turn.owner }.reduce(Int64(0)) { $0 + $1.ms } }
        /// The owner's first turn starting at or after `time`.
        func ownerStart(after time: Int64) -> Int64? { turns.first { $0.owner && $0.start >= time }?.start }
        /// How alike the voices of [a, b] and [c, d] are: the shared part of each voice's share of the speech, 0
        /// (no voice in common) to 1 (the same voices in the same proportions). Nil when either side has too little.
        func sameness(_ a: Int64, _ b: Int64, _ c: Int64, _ d: Int64) -> Double? {
            func shares(_ lo: Int64, _ hi: Int64) -> [String: Int64] {
                var result: [String: Int64] = [:]
                for (turn, ms) in overlapping(lo, hi) { if let key = turn.key { result[key, default: 0] += ms } }
                return result
            }
            let left = shares(a, b), right = shares(c, d)
            let l = left.values.reduce(Int64(0), +), r = right.values.reduce(Int64(0), +)
            guard l >= Self.enough, r >= Self.enough else { return nil }
            return Set(left.keys).union(right.keys).reduce(0.0) { total, key in
                total + min(Double(left[key] ?? 0) / Double(l), Double(right[key] ?? 0) / Double(r))
            }
        }
    }

    /// When custody records with no UTC were stamped with the sync time, around [lo, hi].
    static func unknownStamps(_ db: Database, from lo: Int64, to hi: Int64) throws -> [Int64] {
        try Row.fetchAll(db, sql: "SELECT CAST(round(time*1000) AS INTEGER) AS ms FROM connection_event WHERE kind=? AND time>=? AND time<=?",
                         arguments: [unknownTime, Double(lo - 60_000) / 1000, Double(hi + 60_000) / 1000]).map { $0["ms"] as Int64 }
    }
    /// A line starting just after such a stamp carries the sync time, not its own.
    static func unknown(_ start: Int64, _ stamps: [Int64]) -> Bool {
        stamps.contains { start >= $0 - 2_000 && start <= $0 + 30_000 }
    }

    /// The rules themselves, on chunks in builder order:
    /// - A call's start and end each split at the line boundary nearest them, even with no pause,
    ///   never mid-line. Over a long stretch the call is its own conversation.
    /// - At each edge of a matched event, the strongest pause of 30 s or more near it splits; with
    ///   none there is no calendar split. A start looks ±10 min; an end looks from 10 min before to
    ///   30 min after (CALE1), so an overrun ends at its real break. Strength is the pause's length,
    ///   fading with distance from the edge: fast inside the event, slowly outside it (`edgeWeight`).
    ///   At an end, a pause at or past the booked end beats any lull before it.
    ///   A call start within 10 min of a meeting's end replaces that end.
    /// - Events overlapping each other: the one with the most speech inside wins. Back-to-back events
    ///   share one edge, so one split. An event with no speech inside matches nothing.
    /// Lines in `unknown` (custody records with no UTC, §2 (e)) count for no calendar match.
    static func plan(chunks: [ConversationBuilder.Chunk], events: [Event], calls: [Call], unknown: Set<Int> = [], voices: Voices = Voices()) -> Plan {
        var plan = Plan()
        let count = chunks.count
        guard count > 1 else { return plan }
        // Every place a split may fall: before the first line, between lines no line crosses, after
        // the last. The stretch's own ends are boundaries already (no chunk within 10 min outside).
        struct Gap { let index: Int; let lo: Int64; let hi: Int64 }
        let far = Int64.max / 4
        var gaps = [Gap(index: 0, lo: -far, hi: chunks[0].start)]
        var latest = chunks[0].end
        for index in 1..<count {
            if chunks[index].start >= latest { gaps.append(Gap(index: index, lo: latest, hi: chunks[index].start)) }
            latest = max(latest, chunks[index].end)
        }
        gaps.append(Gap(index: count, lo: latest, hi: far))
        func inner(_ gap: Gap) -> Bool { gap.index > 0 && gap.index < count }
        func distance(_ time: Int64, _ gap: Gap) -> Int64 { time < gap.lo ? gap.lo - time : time > gap.hi ? time - gap.hi : 0 }
        func nearest(_ time: Int64, where allowed: (Gap) -> Bool) -> Gap? {
            gaps.filter(allowed).min { (distance(time, $0), $0.index) < (distance(time, $1), $1.index) }
        }

        for call in calls where !passing(call, voices: voices) {
            for edge in [call.start, call.end].compactMap({ $0 }) {
                if let gap = nearest(edge, where: { _ in true }), inner(gap) { plan.calls.insert(gap.index) }
            }
        }

        func speech(_ event: Event) -> Int64 {
            chunks.indices.reduce(0) { total, index in
                guard !unknown.contains(index) else { return total }
                return total + max(0, min(chunks[index].end, event.end) - max(chunks[index].start, event.start))
            }
        }
        let ranked = events.map { ($0, speech($0)) }.filter { $0.1 > 0 }
            .sorted { $0.1 != $1.1 ? $0.1 > $1.1 : ($0.0.start, $0.0.id) < ($1.0.start, $1.0.id) }
        var accepted: [Event] = []
        for (event, _) in ranked where !accepted.contains(where: { $0.start < event.end && event.start < $0.end }) { accepted.append(event) }
        plan.meetings = accepted.sorted { ($0.start, $0.id) < ($1.start, $1.id) }

        let callStarts = calls.compactMap(\.start)
        // Back-to-back events share one edge: one cut there, not one for the end and another for the
        // start. Searching each edge separately could pick different pauses and leave a sliver between
        // them. Search the shared edge once, ±10 min, both sides inside an event (`sharedEdge`).
        let meetings = plan.meetings
        func shared(_ index: Int) -> Bool {
            index + 1 < meetings.count && abs(meetings[index + 1].start - meetings[index].end) <= sharedEdgeSlack
        }
        for (index, event) in meetings.enumerated() {
            if index > 0, shared(index - 1) { continue }
            for (edge, isEnd) in [(event.start, false), (event.end, true)] {
                if isEnd, shared(index) {
                    if callStarts.contains(where: { abs($0 - edge) <= edgeReach }) { continue }
                    if let best = sharedEdge(edge, gaps: gaps.map { ($0.index, $0.lo, $0.hi) }, count: count, unknown: unknown) {
                        plan.calendar.insert(best)
                    }
                    continue
                }
                if isEnd, callStarts.contains(where: { $0 >= edge && $0 - edge <= edgeReach }) { continue }
                // Candidates: pauses of 30 s or more in reach, and the stretch's own start and end. When
                // the nearest candidate is the stretch's start or end (the talk had not begun by the edge,
                // or stops nearer to it than any pause), nothing is cut, as before CALE1. Otherwise the
                // strongest pause wins, not the nearest one.
                let after = isEnd ? overrunReach : edgeReach
                let candidates = gaps.filter { gap in
                    (!inner(gap) || (gap.hi - gap.lo >= edgePause && !unknown.contains(gap.index) && !unknown.contains(gap.index - 1)))
                        && gap.hi >= edge - edgeReach && gap.lo <= edge + after
                }
                let closest = candidates.min { (distance(edge, $0), $0.index) < (distance(edge, $1), $1.index) }
                guard let closest, inner(closest) else { continue }
                // At an end, a pause at or past the booked end beats any lull before it: talk that
                // resumed and ran on past the clock did not end at that lull (an early end is the recap
                // writer's split). A lull before the end counts only when nothing qualifies after it.
                let pauses = candidates.filter(inner)
                let past = isEnd ? pauses.filter { $0.hi >= edge } : []
                let best = (past.isEmpty ? pauses : past).max { a, b in
                    let wa = edgeWeight(pause: a.hi - a.lo, lo: a.lo, hi: a.hi, edge: edge, isEnd: isEnd)
                    let wb = edgeWeight(pause: b.hi - b.lo, lo: b.lo, hi: b.hi, edge: edge, isEnd: isEnd)
                    return wa != wb ? wa < wb : (distance(edge, a), a.index) > (distance(edge, b), b.index)
                }
                // SPLT1: when the owner mostly listens during an event, it ends when they start talking again.
                // The strongest pause near the booked end can fall inside the next conversation instead.
                if isEnd, let owner = listeningEnd(event, chunks: chunks, voices: voices),
                   let gap = gaps.last(where: { inner($0) && $0.hi <= owner + 1_000 && $0.hi >= event.end - listeningLead }) {
                    plan.calendar.insert(gap.index)
                    continue
                }
                if let best, inner(best) { plan.calendar.insert(best.index) }
            }
        }
        return plan
    }

    /// SPLT1: a call this short never splits; nothing was said (a pocket dial, a call hung up at once).
    static let passingCall: Int64 = 10_000
    /// A call this short splits only when other people's voices change around it.
    static let briefCall: Int64 = 60_000
    /// Voices at least this alike before and after a brief call mean the same people are still talking.
    static let sameVoices = 0.5

    /// SPLT1: a call under 10 s never splits a conversation. A call under a minute does not split it
    /// when the voices of the 10 min before it and the 10 min after it are mostly the same.
    static func passing(_ call: Call, voices: Voices) -> Bool {
        guard let start = call.start, let end = call.end, end >= start else { return false }
        if end - start < passingCall { return true }
        guard end - start < briefCall, let same = voices.sameness(start - Voices.window, start, end, end + Voices.window) else { return false }
        return same >= sameVoices
    }

    /// If the owner's share of the event's speech is at most this much, they are listening.
    static let listeningShare = 0.05
    /// ...and speech filled at least this share of the event (someone was talking, not a quiet hour).
    static let listeningFilled = 0.5
    /// The owner starts talking again: this much of their own speech within two minutes.
    static let listeningTalk: Int64 = 10_000
    /// Where the search for the owner's first words starts, before the booked end, and how far past it it goes.
    static let listeningLead: Int64 = 600_000
    static let listeningReach: Int64 = 2_700_000

    /// SPLT1: when the owner listened through an event (owner speech ≤ 5% of a mostly filled event), find when they first
    /// speak again, from 10 min before the booked end to 45 min after it. Nil when they were not listening, never speak
    /// in that window, or the voices there are not labeled yet (no evidence, no change).
    static func listeningEnd(_ event: Event, chunks: [ConversationBuilder.Chunk], voices: Voices) -> Int64? {
        func speech(_ lo: Int64, _ hi: Int64) -> Int64 {
            chunks.reduce(Int64(0)) { $0 + max(0, min($1.end, hi) - max($1.start, lo)) }
        }
        let filled = speech(event.start, event.end)
        guard event.end > event.start, Double(filled) >= listeningFilled * Double(event.end - event.start),
              Double(voices.owner(event.start, event.end)) <= listeningShare * Double(filled) else { return nil }
        var time = event.end - listeningLead
        while time < event.end + listeningReach {
            let next = time + 120_000
            if 2 * voices.labeled(time, next) < speech(time, next) { return nil }
            if voices.owner(time, next) >= listeningTalk { return voices.ownerStart(after: time) }
            time += 60_000
        }
        return nil
    }

    /// Two events whose end and start are this close share one edge.
    static let sharedEdgeSlack: Int64 = 120_000

    /// The one cut at an edge two back-to-back events share: the strongest pause of 30 s or more
    /// within ±10 min, fading fast on both sides, since both sides lie inside an event. Nil when the
    /// nearest candidate is the stretch's own start or end (the talk had not begun, or had stopped).
    static func sharedEdge(_ edge: Int64, gaps: [(index: Int, lo: Int64, hi: Int64)], count: Int, unknown: Set<Int>) -> Int? {
        func inner(_ index: Int) -> Bool { index > 0 && index < count }
        func distance(_ gap: (index: Int, lo: Int64, hi: Int64)) -> Int64 { edge < gap.lo ? gap.lo - edge : edge > gap.hi ? edge - gap.hi : 0 }
        let candidates = gaps.filter { gap in
            (!inner(gap.index) || (gap.hi - gap.lo >= edgePause && !unknown.contains(gap.index) && !unknown.contains(gap.index - 1)))
                && gap.hi >= edge - edgeReach && gap.lo <= edge + edgeReach
        }
        guard let closest = candidates.min(by: { (distance($0), $0.index) < (distance($1), $1.index) }), inner(closest.index) else { return nil }
        func weight(_ gap: (index: Int, lo: Int64, hi: Int64)) -> Double { Double(gap.hi - gap.lo) / (1 + Double(distance(gap)) / Double(insideFade)) }
        let best = candidates.filter { inner($0.index) }.max { a, b in
            weight(a) != weight(b) ? weight(a) < weight(b) : (distance(a), a.index) > (distance(b), b.index)
        }
        return best?.index
    }

    /// CALE1: a pause's strength as an edge's split: its length, fading with its distance from the
    /// edge (`insideFade` inside the event, `outsideFade` outside it). A pause across the edge is at it.
    static func edgeWeight(pause: Int64, lo: Int64, hi: Int64, edge: Int64, isEnd: Bool) -> Double {
        let distance = edge < lo ? lo - edge : edge > hi ? edge - hi : 0
        let inside = isEnd ? hi <= edge : lo >= edge
        let fade = Double(inside ? insideFade : outsideFade)
        return Double(pause) / (1 + Double(distance) / fade)
    }

    // MARK: - Settle, link, and the model's joins

    /// SET1's hook: a linked event overlapping the conversation [start, end] has ended by `limit`.
    /// A personal reminder (`solo`) never settles one.
    static func eventEnded(_ db: Database, start: Int64, end: Int64, limit: Int64) throws -> Bool {
        guard try db.tableExists("calendar_event"),
              !unknown(start, try unknownStamps(db, from: start, to: start)) else { return false }
        return try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM calendar_event WHERE unlinked=0 AND NOT \(solo) AND start_time<? AND end_time>? AND end_time<=?)",
                                 arguments: [end, start, limit]) ?? false
    }

    /// §2 (d): each conversation of a rebuilt stretch points at the linked event it overlaps most,
    /// when the overlap is at least half of the shorter of the two, or recording starts inside
    /// the event up to 15 minutes late. The latter keeps an overrun from erasing a late-arrival
    /// match. Positive overlap is always required; unknown UTC (§2 (e)) gets no match.
    static func link(_ db: Database, spans: [(id: Int64, start: Int64, end: Int64)]) throws {
        guard let lo = spans.map(\.start).min(), let hi = spans.map(\.end).max() else { return }
        let events = try events(db, from: lo, to: hi + 1)
        let stamps = events.isEmpty ? [] : try unknownStamps(db, from: lo, to: hi)
        for span in spans {
            var best: (id: Int64, overlap: Int64)?
            for event in events where !unknown(span.start, stamps) {
                let overlap = min(event.end, span.end) - max(event.start, span.start)
                let lateArrival = span.start >= event.start && span.start - event.start <= readMargin
                guard overlap > 0, lateArrival || overlap * 2 >= min(span.end - span.start, event.end - event.start) else { continue }
                if best == nil || overlap > best!.overlap { best = (event.id, overlap) }
            }
            try db.execute(sql: "UPDATE conversation SET calendar_event_id=? WHERE id=? AND calendar_event_id IS NOT ?", arguments: [best?.id, span.id, best?.id])
        }
    }

    /// CALE1: after the calendar copy changed (an event moved, was renamed or deleted, or the copy came
    /// back), every pendant conversation overlapping [lo, hi] re-checks its link, closed recaps
    /// included. Only the link moves: boundaries and recaps stay as they are, so a recap closed
    /// before the event moved never regroups or rewrites. Writes only links that change.
    static func relink(_ db: Database, from lo: Int64, to hi: Int64) throws {
        guard try db.tableExists("calendar_event") else { return }
        let spans = try Row.fetchAll(db, sql: "SELECT id,start_time,end_time FROM conversation WHERE state!='merged' AND import_id IS NULL AND start_time<? AND end_time>? ORDER BY start_time,id",
                                     arguments: [hi, lo]).map { (id: $0["id"] as Int64, start: $0["start_time"] as Int64, end: $0["end_time"] as Int64) }
        for span in spans { try link(db, spans: [span]) }
    }

    /// True when a call or calendar hint splits at the line starting at `start`: the model's
    /// "continues" may not join across it (the hint would split it again).
    static func splitsAt(_ db: Database, start: Int64) throws -> Bool {
        let chunks = try ConversationBuilder.chunks(db, from: start - ConversationRules.hardGap, to: start + ConversationRules.hardGap)
        guard let index = chunks.firstIndex(where: { $0.start == start }) else { return false }
        return try plan(db, chunks: chunks).splits.contains(index)
    }
}

/// CALB1: which phone-call changes become events. A call starts when it connects and ends when it
/// ends; a call that never connected (missed, declined, unanswered) records nothing.
/// CALL2: only an edge seen as it happens is a boundary, because its time is the time it was seen.
/// A call already connected when observing starts (a launch or relaunch mid-call) is adopted: its
/// end is a boundary, its start time is unknown. A connected call first seen already over (the
/// change arrived while the app was not running) is a `callUnseen` diagnostic, never a boundary.
struct PhoneCallTracker {
    private(set) var active: Set<UUID> = []
    private var finished: Set<UUID> = []
    /// Returns `callAdopted` when an ongoing call is taken over without a start.
    mutating func adopt(id: UUID, connected: Bool, ended: Bool) -> String? {
        guard connected, !ended, !finished.contains(id), active.insert(id).inserted else { return nil }
        return ConversationHints.callAdopted
    }
    mutating func update(id: UUID, connected: Bool, ended: Bool) -> String? {
        if ended {
            if active.remove(id) != nil { finished.insert(id); return ConversationHints.callEnd }
            return connected && finished.insert(id).inserted ? ConversationHints.callUnseen : nil
        }
        if connected, !finished.contains(id), active.insert(id).inserted { return ConversationHints.callStart }
        return nil
    }
}
