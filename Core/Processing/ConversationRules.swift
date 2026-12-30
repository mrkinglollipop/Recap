import Foundation
import GRDB

/// CS2 (R173): when a pause ends a pendant conversation, and when a candidate is not a
/// conversation at all. R34's hard 120 s split stays for imports' absence of gaps only; for
/// pendant audio a pause of 120 s to 10 min is a soft boundary the processing model decides.
enum ConversationRules {
    /// Under this much awake silence a pause never splits (R34's number, now the soft floor).
    static let softGap: Int64 = 120_000
    /// At or over this a pause always splits, unless the owner combined across it.
    static let hardGap: Int64 = 600_000
    /// R36: a place change splits only across a pause at least this long.
    static let placePause: Int64 = 30_000

    enum Boundary: Equatable {
        /// Same conversation; the model may still split it (looks_like_two).
        case join
        /// 120 s to 10 min of awake silence: split until the model says it continues.
        case soft
        /// Over 10 min, or the place changed.
        case split
    }

    /// The decision inputs for one pause. `slept` is the part of the pause the pendant's mic was
    /// asleep (MIC1): a sleeping mic is not the end of a conversation, so it does not count as
    /// silence. `placeChanged` is nil when no standing fix covers both sides.
    static func boundary(gap: Int64, slept: Int64 = 0, placeChanged: Bool? = nil) -> Boundary {
        if gap >= hardGap { return .split }
        if placeChanged == true && gap >= placePause { return .split }
        if gap - min(max(0, slept), gap) < softGap { return .join }
        return .soft
    }

    // MARK: - Settle before the cloud (SET1, CAL slice S1)

    /// When a pendant conversation is over and may leave the phone. It settles after `quiet` with
    /// no speech after its last line (the hard gap: after it later audio always splits, so it
    /// cannot change this conversation), or after `early` once the place has changed, (S2) a
    /// matched calendar event has ended, (BNDS6) a confirmed contextual or (stage ii) soft-maximum cut follows it or (END1)
    /// the owner pressed the pendant's New Conversation after it, and only once the audio up to
    /// then is drafted (R3). The quiet fallback never shortens: these signals only add early ends.
    /// Open candidates split only by pauses under the hard gap form one chain and settle
    /// together, and a soft pause joins instead of splitting: the model
    /// gets the whole talk once and may split it. Extraction then waits until the
    /// transcription upgrade of its segments has finished or failed twice.
    struct Settle {
        var quiet: Int64 = ConversationRules.hardGap
        var early: Int64 = 180_000
        /// S2 (CALB1): true when a calendar event matched to [start, end] ended at or before `limit`.
        var eventEnded: ((Database, _ start: Int64, _ end: Int64, _ limit: Int64) throws -> Bool)? = { db, start, end, limit in
            try ConversationHints.eventEnded(db, start: start, end: end, limit: limit)
        }
        /// What the transcription upgrade is aiming for (the app's queue keeps it current).
        var aim: () -> UpgradeAim = { UpgradeAim.current }
        /// Conversation ending, stage ii (brief §2e): the soft maximum an open chain may reach before it is cut at
        /// its best pause (`SoftMaximum`). It applies in every Conversation Ending mode. In tests, nil disables the cut.
        var softMaximum: SoftMaximum.Tuning? = SoftMaximum.Tuning()
        static let standard = Settle()
        /// On in the app; off in the unit-test host, whose fixtures close 120 s after the last
        /// line by design. SET1's tests pass `.standard` explicitly.
        static var automatic: Settle? {
            ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil ? .standard : nil
        }
    }

    /// A chain of open pendant conversations that settle together, in start order.
    /// `followingCut`: BNDS6, the next open conversation starts at a confirmed contextual cut or
    /// (END1) at the owner's New Conversation tap.
    /// `lastStart`: the latest member's start (END1 reads the owner's taps after it).
    struct Chain: Equatable {
        var ids: [Int64]; var start: Int64; var end: Int64; var followingCut: Int64?
        var lastStart: Int64
        var publishedEnd: Int64? = nil
        init(ids: [Int64], start: Int64, end: Int64, lastStart: Int64? = nil) {
            self.ids = ids; self.start = start; self.end = end; self.lastStart = lastStart ?? start
        }
    }

    /// Only boundary detection reads these additional chains. They keep the conversation's
    /// original start for scoring, but the published prefix cannot be cut or settled again.
    static func boundaryChains(_ db: Database, respectingCuts: Bool = true,
                               publishedEnds: [Int64: Int64]) throws -> [Chain] {
        var chains = try openChains(db, respectingCuts: respectingCuts)
        guard !publishedEnds.isEmpty else { return chains }
        for (id, publishedEnd) in publishedEnds {
            guard let row = try Row.fetchOne(db, sql: "SELECT start_time,end_time FROM conversation WHERE id=? AND state='closed' AND end_time>?",
                                             arguments: [id, publishedEnd]) else { continue }
            var chain = Chain(ids: [id], start: row["start_time"], end: row["end_time"])
            chain.publishedEnd = publishedEnd
            chains.append(chain)
        }
        return chains.sorted { ($0.start, $0.ids[0]) < ($1.start, $1.ids[0]) }
    }

    /// Open pendant candidates grouped into chains: consecutive ones less than the hard gap
    /// apart. A cut ends a chain, even at a zero gap, so right-side speech cannot keep the left side open:
    /// R36's place cut (`PlaceBoundary`, the owner moved to another place) and stage ii's soft-maximum cut
    /// (`SoftMaximum`) always; with `respectingCuts`, also BNDS6's confirmed contextual cut and (END1) the
    /// owner's New Conversation tap (R50), which the builder already splits at.
    static func openChains(_ db: Database, respectingCuts: Bool = true) throws -> [Chain] {
        let rows = try Row.fetchAll(db, sql: "SELECT id,start_time,end_time FROM conversation WHERE state='open' AND import_id IS NULL ORDER BY start_time,id")
        guard !rows.isEmpty else { return [] }
        let lo: Int64 = rows.first!["start_time"], hi = rows.map { $0["end_time"] as Int64 }.max()!
        var cuts = try ContextBoundary.cuts(db, from: lo, to: hi, prefix: PlaceBoundary.reasonPrefix)
            + ContextBoundary.cuts(db, from: lo, to: hi, prefix: SoftMaximum.reasonPrefix)
        if respectingCuts { try cuts += ContextBoundary.cuts(db, from: lo, to: hi) + separations(db, from: lo, to: hi) }
        cuts.sort()
        var chains: [Chain] = [], previousStart = Int64.min
        for row in rows {
            let id: Int64 = row["id"], start: Int64 = row["start_time"], end: Int64 = row["end_time"]
            let cut = cuts.first { previousStart < $0 && $0 <= start }
            if cut == nil, var last = chains.last, boundary(gap: max(0, start - last.end)) != .split {
                last.ids.append(id); last.end = max(last.end, end); last.lastStart = start
                chains[chains.count - 1] = last
            } else {
                if !chains.isEmpty { chains[chains.count - 1].followingCut = cut }
                chains.append(Chain(ids: [id], start: start, end: end))
            }
            previousStart = start
        }
        return chains
    }

    /// TDY1: where the owner's Separate (live, not undone) starts a conversation. Today never folds two
    /// open rows back into one card across one of these.
    static func ownerSplits(_ db: Database) throws -> [Int64] {
        try Int64.fetchAll(db, sql: """
            SELECT a.at_time FROM conversation_adjustment a
            WHERE a.kind='split' AND a.origin='manual' AND a.undone_at IS NULL AND a.at_time IS NOT NULL
              AND NOT EXISTS(SELECT 1 FROM conversation_adjustment c WHERE c.kind='combine' AND c.origin='manual'
                             AND c.undone_at IS NULL AND c.at_time=a.at_time AND c.id>a.id)
            UNION SELECT at_time FROM conversation_separation
            """)
    }
    /// True when an owner split lies after `previousEnd` and at or before `start`.
    /// A split at the earlier part's end counts: a Separate inside a chunk ends one part where the next starts.
    static func ownerSplit(_ splits: [Int64], after previousEnd: Int64, atOrBefore start: Int64) -> Bool {
        splits.contains { previousEnd <= $0 && $0 <= start }
    }

    /// Quiet must be known through `limit`. A Battery Saver rest cannot prove more quiet, but a
    /// confirmed end before the rest can finish its ordinary debounce while audio is missing later.
    static func settledChains(_ db: Database, limit: Int64, settle: Settle, knownEndSettleLimit: Int64? = nil) throws -> [Chain] {
        try openChains(db).filter { chain in
            if chain.end + settle.quiet <= limit { return true }
            guard chain.end <= limit, chain.end + settle.early <= (knownEndSettleLimit ?? limit) else { return false }
            // BNDS6: a confirmed encounter change, measured from the left side's last line.
            if let cut = chain.followingCut, knownEndSettleLimit == nil || cut <= limit { return true }
            // END1: the owner tapped New Conversation after the chain's last candidate began.
            if try !separations(db, from: chain.lastStart + 1, to: limit).isEmpty { return true }
            if try settle.eventEnded?(db, chain.start, chain.end, limit) == true { return true }
            // From the start of the line that ends the talk: a goodbye said walking out (the departure during that
            // line) counts too.
            let lastLine = try lastLineStart(db, from: chain.start, to: chain.end) ?? chain.end
            return try placeLeft(stops(db, from: lastLine - hardGap, to: limit), after: lastLine, by: limit)
        }
    }

    /// R50: the owner's New Conversation taps (pendant button) in [lo, hi].
    static func separations(_ db: Database, from lo: Int64, to hi: Int64) throws -> [Int64] {
        try Int64.fetchAll(db, sql: "SELECT at_time FROM conversation_separation WHERE at_time>=? AND at_time<=? ORDER BY at_time",
                           arguments: [lo, hi])
    }

    // MARK: - Mic sleep (MIC1 spans)

    struct Sleep: Equatable { let start: Int64; let end: Int64 }

    /// Sleep spans touching [lo, hi]. An unfinished span counts up to its last observed time,
    /// never to an unknown end.
    static func sleeps(_ db: Database, from lo: Int64, to hi: Int64) throws -> [Sleep] {
        guard try db.tableExists("mic1_sleep_span") else { return [] }
        return try Row.fetchAll(db, sql: """
            SELECT start_ms, COALESCE(end_ms, observed_until_ms) AS end_ms FROM mic1_sleep_span
            WHERE start_ms < ? AND COALESCE(end_ms, observed_until_ms) > ? ORDER BY start_ms
            """, arguments: [hi, lo]).map { Sleep(start: $0["start_ms"], end: $0["end_ms"]) }
    }
    /// Milliseconds of [lo, hi) the mic slept, overlapping spans counted once.
    static func slept(_ sleeps: [Sleep], from lo: Int64, to hi: Int64) -> Int64 {
        guard hi > lo else { return 0 }
        var cursor = lo, total: Int64 = 0
        for span in sleeps.sorted(by: { $0.start < $1.start }) where span.end > cursor && span.start < hi {
            let a = max(cursor, span.start), b = min(hi, span.end)
            if b > a { total += b - a; cursor = b }
        }
        return total
    }

    /// One transcript line's span in recording ms, as the automatic cuts read a chain (`PlaceBoundary`, `SoftMaximum`).
    struct Line: Equatable { let start: Int64; let end: Int64 }
    static func lines(_ db: Database, from lo: Int64, to hi: Int64) throws -> [Line] {
        try ConversationBuilder.chunks(db, from: lo, to: hi).map { Line(start: $0.start, end: $0.end) }
    }

    /// The start of the pendant line that ends last among those inside [lo, hi] (the earliest, when overlapping
    /// lines end together), however long it is; nil with none.
    static func lastLineStart(_ db: Database, from lo: Int64, to hi: Int64) throws -> Int64? {
        try Int64.fetchOne(db, sql: """
            SELECT CAST(round(t.start_time*1000) AS INTEGER) AS start_ms
            FROM transcript_chunk t JOIN segment s ON s.id=t.segment_id
            WHERE s.import_id IS NULL AND t.start_time >= (? - 1)/1000.0
              AND CAST(round(t.start_time*1000) AS INTEGER) >= ? AND CAST(round(t.end_time*1000) AS INTEGER) <= ?
            ORDER BY CAST(round(t.end_time*1000) AS INTEGER) DESC, start_ms LIMIT 1
            """, arguments: [lo, lo, hi])
    }

    // MARK: - Place (R36)

    /// R36's place evidence around [lo, hi]: the owner's stops, derived from the phone's place observations
    /// (`boundary_place_observation`: significant-change fixes and visits) by `PlaceStops`, as the day map shows
    /// them. Nothing writes the older `place_fix` table, so it is not read. Evidence up to `PlaceStore.lookback`
    /// either side is read, so a stay that began hours before a pause, or the fix that ends one, still counts.
    /// A run of fixes nothing has closed yet is a stop only once it has lasted 10 min by `now` (iOS reports a fix
    /// when the phone moves, so none since means the owner stayed); with no `now`, never: the owner may still be moving.
    static func stops(_ db: Database, from lo: Int64, to hi: Int64, now: Int64? = nil) throws -> [PlaceStop] {
        guard try db.tableExists("boundary_place_observation") else { return [] }
        let observations = try Data.fetchAll(db, sql: """
            SELECT payload FROM boundary_place_observation WHERE time>=? AND time<=? AND kind IN ('fix','visitArrival','visitDeparture') ORDER BY time,id
            """, arguments: [lo - PlaceStore.lookback, hi + PlaceStore.lookback])
            .compactMap { try? JSONDecoder().decode(BoundaryPlaceObservation.self, from: $0) }
        // `now` only measures how long an unclosed run of fixes has lasted; 0 keeps every such run out.
        return PlaceStops.derive(observations, now: now ?? 0)
    }

    /// One stop with its time span. A stop with no reported arrival starts where `PlaceStops.arrival` puts it (as
    /// the day map reads it); an open stop runs on.
    struct Stay: Equatable { let stop: PlaceStop; let from: Int64; let to: Int64 }
    static func stays(_ stops: [PlaceStop]) -> [Stay] {
        let times = stops.map { (start: $0.start, end: $0.end) }
        return stops.indices.compactMap { index in
            PlaceStops.arrival(index, in: times).map { Stay(stop: stops[index], from: $0, to: stops[index].end ?? .max) }
        }.sorted { $0.from < $1.from }
    }
    /// Where the owner stood just before `end`: the latest stop overlapping the 10 min up to it.
    private static func stay(before end: Int64, in stays: [Stay]) -> Stay? {
        stays.filter { $0.from <= end && $0.to >= end - hardGap }.max { $0.from < $1.from }
    }
    /// True when two stops are surely more than R36's 150 m apart: the distance clears both uncertainty circles too.
    static func moved(_ a: PlaceStop, _ b: PlaceStop) -> Bool {
        a.distance(to: b) - a.accuracy - b.accuracy > PlaceStops.mergeRadius
    }

    /// LEAVE1: a longer trip counts as a move only from a stop where the owner stayed at least this long,
    /// not from a brief stop along the way.
    static let longStay: Int64 = 1_800_000
    /// LEAVE1: the longest trip read as one move; past it the soft maximum and the pause rules decide.
    static let longTravel: Int64 = 10_800_000

    /// The owner went from one stop to another surely elsewhere: arriving within 10 min of leaving (R36's window),
    /// or within 3 h of leaving a stop where they stayed at least 30 min (LEAVE1). The next stop confirms they left;
    /// the cut is at departure (`PlaceBoundary.point`).
    /// `left`: when the first stop ended (iOS's departure, or the first position surely elsewhere); `arrived`: when
    /// iOS reported the next one began.
    struct Move: Equatable { let left: Int64; let arrived: Int64 }
    /// Stops not surely elsewhere than the one before them (a linger in the car park, a noisy second visit) belong to
    /// its run: the owner left when the run's last one ended, and the run's whole span is how long they stayed.
    static func moves(_ stops: [PlaceStop]) -> [Move] {
        let stays = Self.stays(stops)
        var moves: [Move] = []
        var index = 0
        while index < stays.count {
            let first = stays[index]
            var last = first
            var next = index + 1
            while next < stays.count, !moved(first.stop, stays[next].stop) { last = stays[next]; next += 1 }
            defer { index = next }
            guard next < stays.count, last.to != .max, let arrived = stays[next].stop.start else { continue }
            let travel = arrived - last.to
            guard travel <= hardGap || (travel <= longTravel && last.to - first.from >= longStay) else { continue }
            moves.append(Move(left: last.to, arrived: arrived))
        }
        return moves
    }

    /// R36: true when the owner stood at a stop in the 10 min before the pause and the first stop that begins after
    /// it (by 10 min after the talk resumes) is surely elsewhere. False when that stop is the same place, or when no
    /// new stop begins and the one before the pause still holds 10 min after it. Nil otherwise: no stop on a side
    /// (moving speech never splits on place) or positions too uncertain to tell.
    static func placeChanged(_ stops: [PlaceStop], before end: Int64, after start: Int64) -> Bool? {
        let stays = Self.stays(stops)
        guard let here = stay(before: end, in: stays) else { return nil }
        let arrivals = stays.filter { stay in stay.stop.start.map { $0 > end && $0 <= start + hardGap } ?? false }
        guard let next = arrivals.min(by: { $0.from < $1.from }) else { return here.to >= start + hardGap ? false : nil }
        if moved(here.stop, next.stop) { return true }
        return here.stop.distance(to: next.stop) <= PlaceStops.mergeRadius ? false : nil
    }

    /// True when the stop the owner stood at in the 10 min before `start` (the talk's last line start) ended after it
    /// and by `limit`: iOS reported the departure, a later position is surely elsewhere, or the next stop began. The
    /// owner left where they talked, during the last line or after it.
    static func placeLeft(_ stops: [PlaceStop], after start: Int64, by limit: Int64) -> Bool {
        guard let here = stay(before: start, in: stays(stops)) else { return false }
        return here.to > start && here.to <= limit
    }

    // MARK: - Not a conversation

    /// Why a candidate is hidden. Stored in `conversation.hidden_reason`; nil when the owner hid
    /// it ("Not a conversation") or for rows hidden before CS2.
    enum Reason: String, CaseIterable {
        case background, media, brief, alone
        /// The model's word for a real conversation.
        static let conversation = "conversation"
        var label: String {
            switch self {
            case .background: return "Background noise"
            case .media: return "TV or radio"
            case .brief: return "Brief exchange"
            case .alone: return "Talking alone or to an assistant"
            }
        }
        static func label(_ raw: String?) -> String { raw == "other" ? "Other" : (raw.flatMap(Reason.init(rawValue:))?.label ?? "Not a conversation") }

        /// TRV1: one conservative judgment for every window of a conversation (cloud, batch and
        /// device). A stretch is hidden only when every window was judged and each one says the
        /// same non-conversation reason. Any conversation vote, an unknown word, a missing window
        /// (`expected` larger than the judgments received) or mixed reasons keeps it visible (nil).
        static func aggregate(_ classifications: [String], expected: Int? = nil) -> Reason? {
            guard let first = classifications.first, classifications.count >= (expected ?? classifications.count),
                  let reason = Reason(rawValue: first) else { return nil }
            return classifications.allSatisfy { $0 == first } ? reason : nil
        }
    }

    /// Legacy configurable length filter. Kept for replay/calibration tests; automatic capture
    /// must classify the content instead of discarding useful short speech by length.
    struct Brief: Equatable {
        var minimumSpeech: Int64 = 15_000
        var minimumWords = 20
        /// TRV1: a candidate with actual human words goes to the normal extraction instead of a
        /// silent `brief` hide; only confirmed no-speech or all-non-person material is still hidden
        /// without a call. On for any newly injected filter.
        var salvagesSpeech = true
        /// The filter exactly as earlier builds ran it (hides by length alone), for replay and
        /// calibration tests.
        static let standard = Brief(salvagesSpeech: false)
        /// BAR1: a brief birthday plan can contain a decision in fewer than 20 words.
        /// Neither extraction nor transcription upgrade may suppress it to save a call.
        /// This is the same in production and tests; explicit legacy filters remain injectable.
        static let captureDefault: Brief? = nil
        static var automatic: Brief? { captureDefault }
        func isBrief(speech: Int64, words: Int) -> Bool { speech < minimumSpeech || words < minimumWords }
    }

    struct Stats: Equatable { let speech: Int64; let words: Int }

    /// Speech is the union of the pendant lines' spans (two captured streams count once).
    /// A chunk an owner's Separate cut inside counts only its words in the span (`TranscriptCut`).
    static func stats(_ db: Database, start: Int64, end: Int64, endExclusive: Bool = false) throws -> Stats {
        // The default span ends where the transcript reader's does: a zero-gap cut's shared clock
        // belongs to the right only (`ConversationTranscript.pendantEndExclusive`), so the pre-filter
        // and the learning baseline count the same lines the extraction reads.
        let spanEnd = try endExclusive ? end : ConversationTranscript.pendantEndExclusive(db, start: start, end: end)
        let owned = try TranscriptCut.ownedCuts(db, from: start - TranscriptCut.lookback, to: max(end, spanEnd))
        let rows = try Row.fetchAll(db, sql: """
            SELECT t.id, CAST(round(t.start_time*1000) AS INTEGER) AS lo, CAST(round(t.end_time*1000) AS INTEGER) AS hi, t.text, t.words, t.owner_edited
            FROM transcript_chunk t JOIN segment s ON s.id=t.segment_id
            WHERE s.import_id IS NULL AND t.start_time >= (? - 1)/1000.0 AND t.start_time < (? + 1)/1000.0
            ORDER BY t.start_time, t.id
            """, arguments: [start - TranscriptCut.lookback, spanEnd])
        var speech: Int64 = 0, words = 0, cursor = Int64.min
        for row in rows {
            var lo: Int64 = row["lo"], hi: Int64 = row["hi"]
            var text: String = row["text"]
            let chunkStart = lo, chunkEnd = hi
            let inside = TranscriptCut.inside(owned[row["id"] as Int64] ?? [], chunkStart: chunkStart, chunkEnd: chunkEnd)
            let timed = inside.contains(start) || inside.contains(spanEnd)
                ? TranscriptWordCodec.decode(row["words"], chunkStart: UInt64(clamping: chunkStart)) : nil
            let edited: Bool = row["owner_edited"]
            switch TranscriptCut.share(chunkStart: chunkStart, chunkEnd: chunkEnd, words: timed, text: text, ownerEdited: edited, start: start, end: spanEnd, cuts: inside) {
            case .outside: continue
            case .whole: break
            case .words(let range):
                guard let timed, let ranges = TranscriptCut.ranges(words: timed, text: text, ownerEdited: edited, chunkStart: chunkStart) else { continue }
                text = TranscriptCut.text(text, ranges: ranges, words: range)
                lo = TranscriptCut.clocks(timed, chunkStart: chunkStart)[range.lowerBound]
                if range.upperBound < timed.count { hi = Int64(clamping: timed[range.upperBound - 1].endUnixMilliseconds) }
            }
            words += text.split(whereSeparator: { $0.isWhitespace }).count
            let a = max(lo, cursor)
            let finish = endExclusive ? min(end, hi) : hi
            if finish > a { speech += finish - a; cursor = finish }
        }
        return Stats(speech: speech, words: words)
    }

    // MARK: - Durable hide state

    /// Effective (hidden, reason) after replaying the adjustment history (CS1 `applyAmbient`):
    /// the owner's latest active decision wins; otherwise the latest active automatic one
    /// (model or pre-filter); otherwise the first recorded baseline.
    /// An ambient decision covers a conversation whose first line starts inside the stretch it was made for, its end
    /// excluded: a card that starts the very millisecond the card before ends is not under that card's decision. A
    /// decision over a single instant covers that instant.
    static func ambientCovers(decision: (start: Int64, end: Int64), _ point: Int64) -> Bool {
        decision.start <= point && (point < decision.end || point == decision.start)
    }
    /// `ambientCovers` in SQL, for the decision row `alias` (none: the table itself) and `point`, a column or `?`.
    /// A `?` point takes three arguments, all the same value.
    static func ambientCovers(_ point: String, decision alias: String = "") -> String {
        let row = alias.isEmpty ? "" : alias + "."
        return "\(row)start_time<=\(point) AND (\(row)end_time>\(point) OR \(row)start_time=\(point))"
    }
    static func effective(_ history: [Row], start: Int64) -> (applies: Bool, hidden: Bool, reason: String?) {
        let applicable = history.filter { ambientCovers(decision: (start: $0["start_time"], end: $0["end_time"]), start) }
        guard let first = applicable.first else { return (false, false, nil) }
        let active = applicable.filter { ($0["undone_at"] as Int64?) == nil }
        let manual = active.last { ($0["origin"] as String) == "manual" }
        guard let decision = manual ?? active.last else { return (true, (first["previous_value"] as Int?) == 1, nil) }
        let hidden = (decision["value"] as Int?) == 1
        return (true, hidden, hidden ? decision["reason"] : nil)
    }

    // MARK: - One-time reprocess after install (R173)

    /// `PRAGMA user_version` holds this while the one-time reprocess waits. The CS2 migration
    /// sets it only on a database that already holds pendant conversations, so a new install or
    /// a restore never reprocesses.
    static let reprocessPending = 173
    /// Today and the 7 days before it.
    static let reprocessDays = 7
}
