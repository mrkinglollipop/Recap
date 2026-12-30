import Foundation
import GRDB

    /// Predecoded value-type indexes for `adjustedGroups`, avoiding per-chunk `GRDB.Row` column
    /// lookups and linear scans while preserving exact precedence, endpoints and dynamic updates.
extension ConversationBuilder {
    struct AdjustedGroupsIndex {
        enum DecisionKind {
            case split, combine, other
            init(_ raw: String) { self = raw == "split" ? .split : raw == "combine" ? .combine : .other }
        }
        enum DecisionOrigin {
            case manual, model, signal, other
            init(_ raw: String) { self = raw == "manual" ? .manual : raw == "model" ? .model : raw == "signal" ? .signal : .other }
        }
        struct ClosedCard { let id: Int64; let start: Int64; let end: Int64 }
        struct SpanRange { let start: Int64; let end: Int64 }
        struct Decision {
            let order: Int; let id: Int64; let kind: DecisionKind; let origin: DecisionOrigin
            let start: Int64; let end: Int64; let atTime: Int64?; let point: Int64?
            let createdAt: Int64?; let undoneAt: Int64?
        }

        let closed: [ClosedCard]
        let closedMaxEnd: [Int64]
        let closedByFinishedAt: [Int64: Int64]
        let closedAll: [ClosedCard]
        let closedAllMaxEnd: [Int64]
        let joins: [SpanRange]
        let joinsMaxEnd: [Int64]
        let separations: [Int64]
        let history: [SpanRange]
        let historyMaxEnd: [Int64]
        var nextOrder: Int
        var rawAtTimes: Set<Int64>
        var activePointSplits: [Decision]
        var activeRangeDecisions: [Decision]
        var activeRangeMaxEnd: [Int64]
        var pointDecisions: [Decision]
        var undoneCombines: [Decision]
        var undoneCombinesMaxEnd: [Int64]
        var undonePointSplits: [Decision]
        var undoneRangeSplits: [Decision]
        var undoneRangeSplitsMaxEnd: [Int64]
        var metrics = AdjustedGroupsMetrics()

        init(closedRows: [Row], existingRows: [Row], decisionRows: [Row], joinRows: [Row],
             separations: [Int64], historyRows: [Row], snapped: [Int64: Int64], publishedEnds: [Int64: Int64]) {
            var cards: [ClosedCard] = []; cards.reserveCapacity(closedRows.count)
            var byFinished: [Int64: Int64] = [:]
            for row in closedRows {
                let id: Int64 = row["id"]
                cards.append(ClosedCard(id: id, start: row["start_time"], end: publishedEnds[id] ?? row["end_time"]))
                if let stamp: Int64 = row["summary_finished_at"], byFinished[stamp] == nil { byFinished[stamp] = id }
            }
            closed = cards; closedMaxEnd = Self.prefixMaxEnd(cards.map(\.end)); closedByFinishedAt = byFinished

            let allClosed = existingRows.compactMap { row -> ClosedCard? in
                guard (row["state"] as String) == "closed" else { return nil }
                let id: Int64 = row["id"]
                return ClosedCard(id: id, start: row["start_time"], end: publishedEnds[id] ?? row["end_time"])
            }
            closedAll = allClosed; closedAllMaxEnd = Self.prefixMaxEnd(allClosed.map(\.end))

            let sortedJoins = joinRows.map { SpanRange(start: $0["start_time"], end: $0["end_time"]) }.sorted { $0.start < $1.start }
            joins = sortedJoins; joinsMaxEnd = Self.prefixMaxEnd(sortedJoins.map(\.end))
            self.separations = separations.sorted()

            let hist = historyRows.map { SpanRange(start: $0["start_time"], end: publishedEnds[$0["id"]] ?? $0["end_time"]) }
            history = hist; historyMaxEnd = Self.prefixMaxEnd(hist.map(\.end))

            var rawTimes = Set<Int64>()
            var actPoint: [Decision] = [], actRange: [Decision] = [], ptDecisions: [Decision] = []
            var undCombines: [Decision] = [], undPointSplits: [Decision] = [], undRangeSplits: [Decision] = []
            for (order, row) in decisionRows.enumerated() {
                let d = Self.decode(row, order: order, snapped: snapped)
                if let raw = d.atTime { rawTimes.insert(raw) }
                if d.kind == .combine || d.kind == .split, d.point != nil { ptDecisions.append(d) }
                if d.undoneAt == nil {
                    if d.kind == .split, d.point != nil { actPoint.append(d) } else { actRange.append(d) }
                } else if d.kind == .combine {
                    undCombines.append(d)
                } else if d.kind == .split {
                    if d.point != nil { undPointSplits.append(d) } else { undRangeSplits.append(d) }
                }
            }
            nextOrder = decisionRows.count; rawAtTimes = rawTimes
            activePointSplits = actPoint.sorted { ($0.point!, $0.order) < ($1.point!, $1.order) }
            activeRangeDecisions = actRange.sorted { ($0.start, $0.order) < ($1.start, $1.order) }
            activeRangeMaxEnd = Self.prefixMaxEnd(activeRangeDecisions.map(\.end))
            pointDecisions = ptDecisions.sorted { ($0.point!, $0.id) < ($1.point!, $1.id) }
            undoneCombines = undCombines.sorted { $0.start < $1.start }
            undoneCombinesMaxEnd = Self.prefixMaxEnd(undoneCombines.map(\.end))
            undonePointSplits = undPointSplits.sorted { $0.point! < $1.point! }
            undoneRangeSplits = undRangeSplits.sorted { $0.start < $1.start }
            undoneRangeSplitsMaxEnd = Self.prefixMaxEnd(undoneRangeSplits.map(\.end))
        }

        private static func decode(_ row: Row, order: Int, snapped: [Int64: Int64]) -> Decision {
            let atTime: Int64? = row["at_time"]
            return Decision(
                order: order, id: row["id"], kind: DecisionKind(row["kind"] as String),
                origin: DecisionOrigin(row["origin"] as String), start: row["start_time"], end: row["end_time"],
                atTime: atTime, point: atTime.map { snapped[$0] ?? $0 },
                createdAt: row["created_at"], undoneAt: row["undone_at"]
            )
        }

        private static func prefixMaxEnd(_ ends: [Int64]) -> [Int64] {
            var out: [Int64] = []; out.reserveCapacity(ends.count)
            var best = Int64.min
            for end in ends { if end > best { best = end }; out.append(best) }
            return out
        }

        private static func upperBound(_ count: Int, isLessOrEqual: (Int) -> Bool) -> Int {
            var low = 0, high = count
            while low < high {
                let mid = (low + high) / 2
                if isLessOrEqual(mid) { low = mid + 1 } else { high = mid }
            }
            return low
        }

        mutating func hasRawAtTime(_ time: Int64) -> Bool { rawAtTimes.contains(time) }

        mutating func append(_ row: Row, snapped: [Int64: Int64]) -> Decision {
            let d = Self.decode(row, order: nextOrder, snapped: snapped)
            nextOrder += 1
            if let raw = d.atTime { rawAtTimes.insert(raw) }
            if d.kind == .combine || d.kind == .split, let point = d.point {
                let pos = Self.upperBound(pointDecisions.count) { (pointDecisions[$0].point!, pointDecisions[$0].id) <= (point, d.id) }
                pointDecisions.insert(d, at: pos)
            }
            if d.undoneAt == nil {
                if d.kind == .split, let point = d.point {
                    let pos = Self.upperBound(activePointSplits.count) { (activePointSplits[$0].point!, activePointSplits[$0].order) <= (point, d.order) }
                    activePointSplits.insert(d, at: pos)
                } else {
                    let pos = Self.upperBound(activeRangeDecisions.count) { (activeRangeDecisions[$0].start, activeRangeDecisions[$0].order) <= (d.start, d.order) }
                    activeRangeDecisions.insert(d, at: pos)
                    activeRangeMaxEnd = Self.prefixMaxEnd(activeRangeDecisions.map(\.end))
                }
            }
            return d
        }

        mutating func lastActiveDecision(previousStart: Int64, chunkStart: Int64) -> Decision? {
            var best: Decision?
            let pLow = Self.upperBound(activePointSplits.count) { activePointSplits[$0].point! <= previousStart }
            let pHigh = Self.upperBound(activePointSplits.count) { activePointSplits[$0].point! <= chunkStart }
            if pLow < pHigh {
                for i in pLow..<pHigh {
                    metrics.decisionChecks += 1
                    let d = activePointSplits[i]
                    if best == nil || d.order > best!.order { best = d }
                }
            } else {
                metrics.decisionChecks += 1
            }
            let rHigh = Self.upperBound(activeRangeDecisions.count) { activeRangeDecisions[$0].start <= previousStart }
            var i = rHigh - 1
            while i >= 0 && activeRangeMaxEnd[i] > chunkStart {
                metrics.decisionChecks += 1
                let d = activeRangeDecisions[i]
                if chunkStart < d.end, best == nil || d.order > best!.order { best = d }
                i -= 1
            }
            return best
        }

        mutating func undoneOwnerPointState(previousStart: Int64, chunkStart: Int64) -> (combine: Bool, split: Bool) {
            let low = Self.upperBound(pointDecisions.count) { pointDecisions[$0].point! <= previousStart }
            let high = Self.upperBound(pointDecisions.count) { pointDecisions[$0].point! <= chunkStart }
            guard low < high else { metrics.pointDecisionChecks += 1; return (false, false) }
            var latest = pointDecisions[low]
            var hasUndoneSplit = latest.kind == .split && latest.undoneAt != nil
            metrics.pointDecisionChecks += 1
            for i in (low + 1)..<high {
                metrics.pointDecisionChecks += 1
                let d = pointDecisions[i]
                if d.id > latest.id { latest = d }
                if d.kind == .split && d.undoneAt != nil { hasUndoneSplit = true }
            }
            let undoneCombine = latest.kind == .combine && latest.origin == .manual && latest.undoneAt != nil && !hasUndoneSplit
            let undoneSplit = latest.kind == .split && latest.origin == .manual && latest.undoneAt != nil
                && latest.start <= previousStart && chunkStart < latest.end
            return (undoneCombine, undoneSplit)
        }

        mutating func publishedCard(at time: Int64) -> Int64? {
            let high = Self.upperBound(closed.count) { closed[$0].start <= time }
            var best: Int64?
            var i = high - 1
            while i >= 0 && closedMaxEnd[i] >= time {
                metrics.closedChecks += 1
                if time <= closed[i].end { best = closed[i].id }
                i -= 1
            }
            return best
        }

        mutating func hasDistinctPublishedCard(previousStart: Int64, chunkStart: Int64) -> Bool {
            let high = Self.upperBound(closed.count) { closed[$0].start <= chunkStart }
            var i = high - 1
            while i >= 0 && closedMaxEnd[i] >= chunkStart {
                metrics.closedChecks += 1
                let card = closed[i]
                if chunkStart <= card.end && !(card.start <= previousStart && previousStart <= card.end) { return true }
                i -= 1
            }
            return false
        }

        mutating func lastPublishedCard(previousStart: Int64, previousEnd: Int64) -> ClosedCard? {
            let high = Self.upperBound(closed.count) { closed[$0].start <= previousStart }
            let stopAt = min(previousStart, previousEnd)
            var i = high - 1
            while i >= 0 && closedMaxEnd[i] >= stopAt {
                metrics.closedChecks += 1
                let card = closed[i]
                if previousStart < card.end || previousEnd <= card.end { return card }
                i -= 1
            }
            return nil
        }

        mutating func firstClosedAllID(at time: Int64) -> Int64? {
            let high = Self.upperBound(closedAll.count) { closedAll[$0].start <= time }
            var best: Int64?
            var i = high - 1
            while i >= 0 && closedAllMaxEnd[i] >= time {
                metrics.closedAllChecks += 1
                if time <= closedAll[i].end { best = closedAll[i].id }
                i -= 1
            }
            return best
        }

        mutating func hasSeparation(after previousStart: Int64, through chunkStart: Int64) -> Bool {
            metrics.separationChecks += 1
            let idx = Self.upperBound(separations.count) { separations[$0] <= previousStart }
            return idx < separations.count && separations[idx] <= chunkStart
        }

        mutating func hasJoin(previousStart: Int64, chunkStart: Int64) -> Bool {
            let high = Self.upperBound(joins.count) { joins[$0].start <= previousStart }
            var i = high - 1
            while i >= 0 && joinsMaxEnd[i] > chunkStart {
                metrics.joinChecks += 1
                if chunkStart < joins[i].end { return true }
                i -= 1
            }
            metrics.joinChecks += 1
            return false
        }

        mutating func hasHistory(previousStart: Int64, chunkStart: Int64) -> Bool {
            let high = Self.upperBound(history.count) { history[$0].start <= previousStart }
            var i = high - 1
            while i >= 0 && historyMaxEnd[i] >= chunkStart {
                metrics.historyChecks += 1
                if chunkStart <= history[i].end { return true }
                i -= 1
            }
            return false
        }

        mutating func hasActiveSignalSplit(previousStart: Int64, chunkStart: Int64) -> Bool {
            let low = Self.upperBound(activePointSplits.count) { activePointSplits[$0].point! <= previousStart }
            let high = Self.upperBound(activePointSplits.count) { activePointSplits[$0].point! <= chunkStart }
            if low < high {
                for i in low..<high {
                    metrics.decisionChecks += 1
                    if activePointSplits[i].origin == .signal { return true }
                }
            }
            let rHigh = Self.upperBound(activeRangeDecisions.count) { activeRangeDecisions[$0].start <= previousStart }
            var i = rHigh - 1
            while i >= 0 && activeRangeMaxEnd[i] > chunkStart {
                metrics.decisionChecks += 1
                let d = activeRangeDecisions[i]
                if d.kind == .split && d.origin == .signal && chunkStart < d.end { return true }
                i -= 1
            }
            return false
        }

        mutating func hasUndoneCombine(previousStart: Int64, chunkStart: Int64) -> Bool {
            let high = Self.upperBound(undoneCombines.count) { undoneCombines[$0].start <= previousStart }
            var i = high - 1
            while i >= 0 && undoneCombinesMaxEnd[i] > chunkStart {
                metrics.decisionChecks += 1
                if chunkStart < undoneCombines[i].end { return true }
                i -= 1
            }
            return false
        }

        mutating func hasUndoneSplit(previousStart: Int64, chunkStart: Int64) -> Bool {
            let low = Self.upperBound(undonePointSplits.count) { undonePointSplits[$0].point! <= previousStart }
            if low < undonePointSplits.count && undonePointSplits[low].point! <= chunkStart {
                metrics.decisionChecks += 1
                return true
            }
            let rHigh = Self.upperBound(undoneRangeSplits.count) { undoneRangeSplits[$0].start <= previousStart }
            var i = rHigh - 1
            while i >= 0 && undoneRangeSplitsMaxEnd[i] > chunkStart {
                metrics.decisionChecks += 1
                if chunkStart < undoneRangeSplits[i].end { return true }
                i -= 1
            }
            return false
        }
    }
}
