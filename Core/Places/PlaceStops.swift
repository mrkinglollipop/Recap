import Foundation
import CoreLocation

/// MAP1: one stop of a day, derived from the low-power place evidence (`boundary_place_observation`).
/// Times are wall-clock ms. `start` is nil when iOS reported only the departure; `end` is nil while the
/// owner is still there.
struct PlaceStop: Equatable {
    var start: Int64?
    var end: Int64?
    var latitude: Double
    var longitude: Double
    var accuracy: Double

    /// The time a stop sorts and is stored by.
    var key: Int64 { start ?? end ?? 0 }
    func distance(to other: PlaceStop) -> Double {
        PlaceStops.distance(latitude, longitude, other.latitude, other.longitude)
    }
}

/// Pure rules for MAP1's stops. Visits come first; significant-change fixes fill in only where no visit
/// covers the time. Stops never become a route: they are points with time spans.
enum PlaceStops {
    /// R36's radius: two positions this close are one place, so a repeat visit reuses its pin.
    static let mergeRadius: Double = 150
    /// A position less certain than this cannot put a pin on a street.
    static let maximumAccuracy: Double = 500
    /// A run of fixes counts as a stop only when the owner stayed at least this long.
    static let minimumFixDwell: Int64 = 10 * 60_000

    static func distance(_ latitudeA: Double, _ longitudeA: Double, _ latitudeB: Double, _ longitudeB: Double) -> Double {
        CLLocation(latitude: latitudeA, longitude: longitudeA).distance(from: CLLocation(latitude: latitudeB, longitude: longitudeB))
    }

    /// The day's stops in arrival order. `now` closes nothing; it only measures how long an open fix run has lasted.
    static func derive(_ observations: [BoundaryPlaceObservation], now: Int64) -> [PlaceStop] {
        let usable = observations.filter { $0.valid && $0.accuracy <= maximumAccuracy }
            .sorted { ($0.time, $0.id) < ($1.time, $1.id) }
        let fixes = usable.filter { $0.kind == .fix }
        var visits = self.visits(usable.filter { $0.kind == .visitArrival || $0.kind == .visitDeparture })
        // A visit iOS never closed ends where a later position proves the owner left.
        for index in visits.indices where visits[index].end == nil {
            let visit = visits[index]
            let left = fixes.first { fix in
                fix.time > visit.key && distance(visit.latitude, visit.longitude, fix.latitude, fix.longitude) > mergeRadius + fix.accuracy
            }
            let next = visits.indices.contains(index + 1) ? visits[index + 1].key : nil
            let ends = [left?.time, next].compactMap { $0 }
            visits[index].end = ends.min()
        }
        var stops = visits + fixStops(fixes, outside: visits, now: now)
        stops.sort { $0.key < $1.key }
        return separated(merged(stops))
    }

    /// One person is at one place at a time. iOS can report one stop twice with coordinates far apart (a coarse
    /// first report while driving up, then the refined one), which reads as two overlapping stops. Keep the one the
    /// owner stayed at longer (the drive-past report is the shorter), else the more precise, spanning both.
    private static func separated(_ stops: [PlaceStop]) -> [PlaceStop] {
        var result: [PlaceStop] = []
        for stop in stops {
            guard let last = result.last, let lastEnd = last.end, let start = stop.start, start < lastEnd else {
                result.append(stop); continue
            }
            func length(_ value: PlaceStop) -> Int64 { (value.end ?? .max) - (value.start ?? value.end ?? 0) }
            let keepLast = length(last) != length(stop) ? length(last) > length(stop) : last.accuracy <= stop.accuracy
            var kept = keepLast ? last : stop
            kept.start = [last.start, stop.start].compactMap { $0 }.min()
            kept.end = stop.end.map { max(lastEnd, $0) }
            result[result.count - 1] = kept
        }
        return result
    }

    /// Arrival and departure reports paired into visits. iOS can report an arrival twice (once on arrival,
    /// again with its departure), sometimes with a refined coordinate: a second arrival near an open one is the same visit.
    private static func visits(_ reports: [BoundaryPlaceObservation]) -> [PlaceStop] {
        var result: [PlaceStop] = []
        for report in reports {
            let point = PlaceStop(start: nil, end: nil, latitude: report.latitude, longitude: report.longitude, accuracy: report.accuracy)
            switch report.kind {
            case .visitArrival:
                if let open = result.lastIndex(where: { $0.end == nil && $0.start != nil && $0.distance(to: point) <= mergeRadius }) {
                    result[open].start = min(result[open].start ?? report.time, report.time)
                } else {
                    var visit = point; visit.start = report.time
                    result.append(visit)
                }
            case .visitDeparture:
                if let open = result.lastIndex(where: { $0.end == nil && ($0.start ?? .max) <= report.time && $0.distance(to: point) <= mergeRadius }) {
                    result[open].end = report.time
                } else if !result.contains(where: { $0.end == report.time && $0.distance(to: point) <= mergeRadius }) {
                    var visit = point; visit.end = report.time
                    result.append(visit)
                }
            default: break
            }
        }
        return result.sorted { $0.key < $1.key }
    }

    /// Runs of nearby fixes outside every visit, kept when the owner stayed long enough.
    private static func fixStops(_ fixes: [BoundaryPlaceObservation], outside visits: [PlaceStop], now: Int64) -> [PlaceStop] {
        func covered(_ time: Int64) -> Bool {
            visits.contains { (($0.start ?? $0.end ?? .max) <= time) && time <= ($0.end ?? .max) }
        }
        // No free fix lies inside a visit, so a visit between two of them starts (or is reported) between them.
        func visitStarts(between earlier: Int64, and later: Int64) -> Bool {
            visits.contains { visit in visit.key > earlier && visit.key < later }
        }
        let free = fixes.filter { !covered($0.time) }
        var result: [PlaceStop] = []
        var index = 0
        while index < free.count {
            let first = free[index]
            var last = index
            // A run ends where the owner went somewhere else: a far fix, or a visit between two of its fixes.
            while last + 1 < free.count,
                  !visitStarts(between: free[last].time, and: free[last + 1].time),
                  distance(first.latitude, first.longitude, free[last + 1].latitude, free[last + 1].longitude) <= max(mergeRadius, free[last + 1].accuracy) {
                last += 1
            }
            let leftAt = free.indices.contains(last + 1) ? free[last + 1].time : nil
            let nextVisit = visits.compactMap { $0.start ?? $0.end }.filter { $0 > first.time }.min()
            let end = [leftAt, nextVisit].compactMap { $0 }.min()
            if (end ?? now) - first.time >= minimumFixDwell {
                let run = free[index...last]
                let best = run.min { $0.accuracy < $1.accuracy } ?? first
                result.append(PlaceStop(start: first.time, end: end, latitude: best.latitude, longitude: best.longitude, accuracy: best.accuracy))
            }
            index = last + 1
        }
        return result
    }

    /// When an open stop stored before the re-derived window ended, or nil while nothing shows the owner left.
    /// Its own departure (a departure-only stop at the same spot) closes it and is used up; otherwise the next
    /// stop, or the first position far from it, does.
    static func close(_ open: PlaceStop, stops: inout [PlaceStop], observations: [BoundaryPlaceObservation]) -> Int64? {
        guard let since = open.start, open.end == nil else { return nil }
        let later = stops.indices.filter { stops[$0].key > since }
        if let next = later.min(by: { stops[$0].key < stops[$1].key }),
           stops[next].start == nil, let end = stops[next].end, stops[next].distance(to: open) <= mergeRadius {
            stops.remove(at: next)
            return end
        }
        let nextStop = later.map { stops[$0].key }.min()
        let left = observations.first { value in
            value.valid && value.kind == .fix && value.accuracy <= maximumAccuracy && value.time > since
                && distance(open.latitude, open.longitude, value.latitude, value.longitude) > mergeRadius + value.accuracy
        }?.time
        return [nextStop, left].compactMap { $0 }.min()
    }

    /// Back-to-back stops at the same spot are one stay (a visit and the fixes beside it).
    private static func merged(_ stops: [PlaceStop]) -> [PlaceStop] {
        var result: [PlaceStop] = []
        for stop in stops {
            // Only a stay with no time away: a gap longer than a fix dwell means the owner left and came back.
            if let last = result.last, last.distance(to: stop) <= mergeRadius,
               last.end.map({ stop.key - $0 <= minimumFixDwell }) ?? true {
                var joined = last
                joined.start = [last.start, stop.start].compactMap { $0 }.min()
                joined.end = last.end == nil || stop.end == nil ? nil : max(last.end ?? 0, stop.end ?? 0)
                if stop.accuracy < last.accuracy { joined.latitude = stop.latitude; joined.longitude = stop.longitude; joined.accuracy = stop.accuracy }
                result[result.count - 1] = joined
            } else {
                result.append(stop)
            }
        }
        return result
    }

    /// The saved place within the merge radius of a stop, nearest first; nil means the stop needs a new place.
    static func match(_ stop: PlaceStop, places: [(id: Int64, latitude: Double, longitude: Double)]) -> Int64? {
        let near = places.map { ($0.id, distance(stop.latitude, stop.longitude, $0.latitude, $0.longitude)) }
            .filter { $0.1 <= mergeRadius }
        return near.min { $0.1 < $1.1 }?.0
    }

    /// When a stop began, for matching. A stop iOS reported only the departure of (its arrival came before places
    /// were on, or was never reported) ran from the end of the stop before it in `stops`, else for as long as one
    /// stay can last. `PlaceStore.inferredArrivalSQL` reads it the same way.
    static func arrival(_ index: Int, in stops: [(start: Int64?, end: Int64?)]) -> Int64? {
        if let start = stops[index].start { return start }
        guard let end = stops[index].end else { return nil }
        return stops[..<index].compactMap { $0.end ?? $0.start }.max() ?? (end - PlaceStore.longestStay)
    }

    /// The stop that covers most of a conversation's span; nil when none covers more than half of it.
    /// An open stop runs to `now`. Returns the index into `stops`, which are in time order.
    static func covering(start: Int64, end: Int64, stops: [(start: Int64?, end: Int64?)], now: Int64) -> Int? {
        let length = max(1, end - start)
        var best: (index: Int, overlap: Int64)?
        for (index, stop) in stops.enumerated() {
            guard let from = arrival(index, in: stops) else { continue }
            let to = stop.end ?? max(now, end)
            let overlap = min(end, to) - max(start, from)
            if overlap > 0, overlap > (best?.overlap ?? 0) { best = (index, overlap) }
        }
        // An instant conversation (start == end) counts when a stop contains it.
        if end <= start {
            for (index, stop) in stops.enumerated() {
                guard let from = arrival(index, in: stops) else { continue }
                if from <= start && start <= (stop.end ?? max(now, end)) { return index }
            }
            return nil
        }
        guard let best, best.overlap * 2 > length else { return nil }
        return best.index
    }
}
