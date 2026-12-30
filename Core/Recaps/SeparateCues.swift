import Foundation
import GRDB

/// SEP2: the landmarks Separate shows inside a long transcript, so the owner can tell where they are and pick a cut:
/// place arrivals and departures, a linked calendar event's start and end, and long quiet stretches. Place changes and
/// calendar edges are also offered as suggested cuts, each snapped to the line that starts after the strongest pause
/// near it. Nothing here cuts anything; the owner still picks the line and presses Separate.
enum SeparateCues {
    enum Kind: Equatable {
        case arrived(String)
        case left(String)
        case eventStarts(String)
        case eventEnds(String)
        /// Minutes of silence between two lines.
        case quiet(Int)
    }
    struct Cue: Equatable, Identifiable {
        /// Wall clock, milliseconds.
        let at: Int64
        let kind: Kind
        /// The line a cut here would start at (an index into the lines passed in); nil when the cue is not a suggested cut.
        var cutLine: Int?
        var id: String { "\(at).\(kind)" }
    }
    struct Stay: Equatable { let name: String; let arrival: Int64?; let departure: Int64? }
    struct Event: Equatable { let title: String; let start: Int64; let end: Int64 }
    struct Line: Equatable { let start: Int64; let end: Int64 }

    /// A silence at least this long between two lines is shown.
    static let quietMinimum: Int64 = 3 * 60_000
    /// A landmark this close to either end of the conversation is not shown: there is nothing to cut there.
    static let edgeMargin: Int64 = 2 * 60_000
    /// How far a suggested cut looks either side for the pause it snaps to.
    static let snapWindow: Int64 = 5 * 60_000
    /// Landmarks each closer than this to the one before are one moment: leaving, arriving and the event starting.
    static let mergeWindow: Int64 = 10 * 60_000

    /// The cues for a conversation's lines (sorted by start), in time order.
    static func build(lines: [Line], stays: [Stay], events: [Event]) -> [Cue] {
        guard let first = lines.first, let last = lines.map(\.end).max() else { return [] }
        let span = (first.start + edgeMargin)...(max(first.start + edgeMargin, last - edgeMargin))
        var cues: [Cue] = []
        var suggestions: [(at: Int64, rank: Int)] = []
        for stay in stays {
            let name = stay.name.isEmpty ? "a place" : stay.name
            if let at = stay.arrival, span.contains(at) {
                cues.append(Cue(at: at, kind: .arrived(name))); suggestions.append((at, 0))
            }
            if let at = stay.departure, span.contains(at) {
                cues.append(Cue(at: at, kind: .left(name))); suggestions.append((at, 1))
            }
        }
        for event in events {
            let title = event.title.isEmpty ? "Calendar event" : event.title
            if span.contains(event.start) { cues.append(Cue(at: event.start, kind: .eventStarts(title))); suggestions.append((event.start, 2)) }
            if span.contains(event.end) { cues.append(Cue(at: event.end, kind: .eventEnds(title))); suggestions.append((event.end, 2)) }
        }
        for index in lines.indices.dropFirst() {
            let gap = lines[index].start - lines[index - 1].end
            if gap >= quietMinimum { cues.append(Cue(at: lines[index - 1].end, kind: .quiet(Int(gap / 60_000)))) }
        }
        cues.sort { ($0.at, order($0.kind)) < ($1.at, order($1.kind)) }
        // One suggestion per moment: the best-ranked landmark in each cluster (an arrival beats the departure before
        // it, and both beat a calendar edge), snapped to a line.
        var picked: [(at: Int64, rank: Int)] = []
        var previous: Int64?
        for suggestion in suggestions.sorted(by: { ($0.at, $0.rank) < ($1.at, $1.rank) }) {
            if let previous, suggestion.at - previous < mergeWindow, let best = picked.last {
                if suggestion.rank < best.rank { picked[picked.count - 1] = suggestion }
            } else { picked.append(suggestion) }
            previous = suggestion.at
        }
        var usedLines = Set<Int>()
        for suggestion in picked {
            guard let line = snap(suggestion.at, lines: lines), line > 0, usedLines.insert(line).inserted,
                  let cue = cues.firstIndex(where: { $0.at == suggestion.at && rank($0.kind) == suggestion.rank }) else { continue }
            cues[cue].cutLine = line
        }
        return cues
    }

    /// SEP4: how the Separate transcript is laid out around its landmarks, worked out once for its rows (lines, or
    /// sentences in Separate, sorted by start).
    struct Guide: Equatable {
        /// A stretch of rows at one place; its header stays pinned while it scrolls. `name` is nil before the first
        /// stored place.
        struct Section: Equatable, Identifiable {
            let name: String?
            let first: Int
            let last: Int
            var id: Int { first }
        }
        var sections: [Section] = []
        /// The landmarks drawn below each row (by row index), in time order. An arrival is its section's header instead.
        var notesAfter: [Int: [Cue]] = [:]
        /// Rows a suggested cut starts at.
        var suggested: Set<Int> = []
        var events: [Event] = []
        var cues: [Cue] = []

        func section(startingAt row: Int) -> Section? { sections.first { $0.first == row } }
        /// The section a row is in.
        func section(of row: Int) -> Section? { sections.last { $0.first <= row } }
        /// A landmark starts a new turn, so a note or a header never sits inside one speaker's card.
        func opensTurn(_ row: Int) -> Bool {
            suggested.contains(row) || notesAfter[row - 1] != nil || sections.contains { $0.first == row && row > 0 }
        }
    }

    static func guide(lines: [Line], stays: [Stay], events: [Event]) -> Guide {
        let cues = build(lines: lines, stays: stays, events: events)
        guard let first = lines.first else { return Guide() }
        var guide = Guide(events: events, cues: cues)
        guide.suggested = Set(cues.compactMap(\.cutLine))
        // Sections: where the owner was at the first line (a stay already under way, or one starting within the edge),
        // then a new one at each arrival, starting at the line its cut would start at.
        let opening = stays.first { ($0.arrival ?? .min) <= first.start + edgeMargin && first.start < ($0.departure ?? .max) }
        var starts: [(row: Int, name: String?)] = [(0, opening.flatMap { $0.name.isEmpty ? nil : $0.name })]
        for cue in cues {
            guard case .arrived(let name) = cue.kind, let row = cue.cutLine ?? snap(cue.at, lines: lines), row > 0,
                  let last = starts.last, row >= last.row else { continue }
            if row == last.row { starts[starts.count - 1].name = name } else { starts.append((row, name)) }
        }
        if starts.count > 1 || starts[0].name != nil {
            guide.sections = starts.indices.map { index in
                Guide.Section(name: starts[index].name, first: starts[index].row,
                              last: index + 1 < starts.count ? starts[index + 1].row - 1 : lines.count - 1)
            }
        }
        for cue in cues {
            if case .arrived = cue.kind, !guide.sections.isEmpty { continue }
            // Below the last row before the moment, so "Left Home" reads before the next place's header.
            guard let next = lines.firstIndex(where: { $0.start >= cue.at }), next > 0 else { continue }
            guide.notesAfter[next - 1, default: []].append(cue)
        }
        return guide
    }

    /// The line a cut near `at` starts at: the line after the longest pause within the snap window, else the first
    /// line that starts at or after `at`.
    static func snap(_ at: Int64, lines: [Line]) -> Int? {
        var best: (index: Int, gap: Int64)?
        for index in lines.indices.dropFirst() where abs(lines[index].start - at) <= snapWindow {
            let gap = lines[index].start - lines[index - 1].end
            if gap > 0, gap > (best?.gap ?? 0) { best = (index, gap) }
        }
        return best?.index ?? lines.firstIndex { $0.start >= at }
    }

    private static func order(_ kind: Kind) -> Int {
        switch kind {
        case .left: 0
        case .quiet: 1
        case .arrived: 2
        case .eventEnds: 3
        case .eventStarts: 4
        }
    }
    private static func rank(_ kind: Kind) -> Int {
        switch kind {
        case .arrived: 0
        case .left: 1
        case .eventStarts, .eventEnds: 2
        case .quiet: 3
        }
    }

    // MARK: Reading

    /// The stored stops and linked calendar events across a conversation's span. Only stored data; nothing is looked up.
    static func load(_ db: Database, from start: Int64, to end: Int64) throws -> (stays: [Stay], events: [Event]) {
        var stays: [Stay] = []
        if try db.tableExists("place_visit"), try db.tableExists("place") {
            stays = try Row.fetchAll(db, sql: """
                SELECT v.arrival,v.departure,\(PlaceStore.displayNameSQL) AS shown FROM place_visit v JOIN place p ON p.id=v.place_id
                WHERE COALESCE(v.arrival,v.departure)<=? AND COALESCE(v.departure,v.arrival)>=? ORDER BY COALESCE(v.arrival,v.departure),v.id
                """, arguments: [end, start]).map { Stay(name: $0["shown"] ?? "", arrival: $0["arrival"], departure: $0["departure"]) }
        }
        var events: [Event] = []
        if try db.tableExists("calendar_event") {
            events = try Row.fetchAll(db, sql: """
                SELECT title,start_time,end_time FROM calendar_event WHERE unlinked=0 AND start_time<? AND end_time>? ORDER BY start_time,id
                """, arguments: [end, start]).map { Event(title: $0["title"] ?? "", start: $0["start_time"], end: $0["end_time"]) }
        }
        return (stays, events)
    }
}
