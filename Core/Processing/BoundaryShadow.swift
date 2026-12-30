import Foundation
import GRDB
import os

/// Conversation ending, stage 0: record what the current rules would decide from the minute labels in the
/// capture event log (`connection_event`, kind `boundary_shadow`, detail starting `bs0 `) for review. It never
/// changes a conversation: the app starts it after a drain has handed off (didDrain, recap sends), on a utility
/// task nobody awaits, only while Recap is on screen; it reads outside any write, then writes only
/// `boundary_observation` and its own lines in one short transaction. Nothing that groups, settles, hides or
/// recaps reads either of them.
///
/// Export a day from the phone: Settings > Share data (`SupportDataExport`) gives a database copy; then
/// `sqlite3 Recap-data-….sqlite "SELECT datetime(time,'unixepoch','localtime'),detail FROM connection_event
///  WHERE kind='boundary_shadow' ORDER BY time"` (and `SELECT * FROM boundary_observation` for the minutes).
/// `bs0 cost` lines give each hour's passes, milliseconds and clips.
enum BoundaryShadow {
    static let kind = "boundary_shadow"
    /// One `connection_event` line per Off (`clear`), holding nothing but its time. Its id is the clear mark: a pass
    /// or a memory built before the latest clear is stale, the way `forgetMark` tells a pass a Forget raced it.
    static let clearedKind = "boundary_shadow_cleared"
    static let prefix = "bs0"
    /// At most this many log lines a day, and per pass.
    static let linesPerDay = 300
    static let linesPerPass = 20
    static let clipsPerPass = 4
    /// An open chain's labels are evaluated over at most its last 24 hours.
    static let maximumSpan: Int64 = 24 * 3_600_000
    /// Minutes freshly observed per chain and per pass; a longer backlog continues on the next passes.
    static let minutesPerPass = 120
    /// How far back undiarized minutes (and clip retries) are re-observed.
    static let recheckWindow: Int64 = 48 * 3_600_000
    /// Separate stretches of such minutes re-observed per pass.
    static let pendingRanges = 6

    typealias Minute = BoundaryObservation.Minute
    typealias Label = BoundaryObservation.Label

    enum Rule: String {
        /// (a) A media or quiet stretch of 10 min or more between live lines: stage i would cut.
        case quietMedia = "quiet_media"
        /// (a) Media after the last live line: stage i would settle from the last live line.
        case quietTail = "quiet_tail"
        /// (b) A mode change held 5 min either side: stage iii.
        case mode
        /// (c) The identified other voices replaced: stage iii.
        case people
        /// (e) Past the soft maximum: stage ii would write up what has happened so far (owner's answer 2).
        case length
        /// A conversation the current rules closed: provisional while minutes wait for diarization, then final.
        case close
        /// An hour of shadow passes: how many, how long, how many clips.
        case cost
    }
    enum Verdict: String {
        case wouldCut = "would_cut", wouldSettle = "would_settle", wouldWriteUp = "would_write_up"
        case held, pending, summary, final
    }
    struct Decision: Equatable {
        let rule: Rule
        let at: Int64
        let verdict: Verdict
        /// What the current rules do here.
        let current: String
        /// Why, as short tokens.
        let why: String
        /// The time the decision's evidence covers (labels, counts, gaps), written as `ev_lo=`/`ev_hi=` so a Forget of
        /// any of it removes the line (`BoundaryObservation.migrate`). Nil for the close summary (its own `until=`)
        /// and the hourly cost line.
        var evidenceFrom: Int64? = nil
        var evidenceUntil: Int64? = nil
    }

    struct Tuning: Equatable {
        var quiet: Int64 = ConversationRules.hardGap
        /// A media stretch shorter than this is not worth a "held" line.
        var candidateRun: Int64 = 5 * 60_000
        var modeHold: Int64 = 5 * 60_000
        var aside: Int64 = 2 * 60_000
        var peopleWindow: Int64 = 10 * 60_000
        var peopleSpeech: Int64 = 30_000
        var softMaximum: Int64 = 3 * 3_600_000
        var labels = BoundaryObservation.Tuning()
        /// Minutes freshly observed per chain (and re-checked) per pass.
        var minutesPerPass = BoundaryShadow.minutesPerPass
        /// Only for the clock times in log lines.
        var timeZone = TimeZone.current
    }

    // MARK: - The evaluator (pure)

    struct Labelled: Equatable {
        let start: Int64
        let label: Label
        /// First line start and last line end of the lines starting in the minute.
        let first: Int64?
        let last: Int64?
    }

    /// Every minute in [start, end]; a minute never observed is `unknown` (counts as speech, confirms nothing).
    static func labelled(start: Int64, end: Int64, minutes: [Minute], tuning: BoundaryObservation.Tuning = .init()) -> [Labelled] {
        var byStart: [Int64: Minute] = [:]
        for m in minutes { byStart[m.start] = m }
        let first = BoundaryObservation.minuteStart(start), last = BoundaryObservation.minuteStart(max(start, end - 1))
        return stride(from: first, through: last, by: Int(BoundaryObservation.minute)).map { time -> Labelled in
            guard let m = byStart[time] else { return Labelled(start: time, label: .unknown, first: nil, last: nil) }
            return Labelled(start: time, label: m.label(tuning), first: m.lineFirst, last: m.lineLast)
        }
    }

    /// Rules (a), (b) and (e) over a chain's minutes. Linear in the minutes given.
    static func evaluate(chainStart: Int64, start: Int64, end: Int64, minutes: [Minute], now: Int64, open: Bool,
                         tuning: Tuning = .init()) -> [Decision] {
        let rows = labelled(start: start, end: end, minutes: minutes, tuning: tuning.labels)
        guard !rows.isEmpty else { return [] }
        let minute = BoundaryObservation.minute
        // Prefix: the latest live line end and the latest line end before each minute; suffix: the next live line start.
        var liveEndBefore = [Int64?](repeating: nil, count: rows.count + 1)
        var anyEndBefore = [Int64?](repeating: nil, count: rows.count + 1)
        var liveStartFrom = [Int64?](repeating: nil, count: rows.count + 1)
        for (i, row) in rows.enumerated() {
            liveEndBefore[i + 1] = maxOptional(liveEndBefore[i], row.label.isLive ? row.last : nil)
            anyEndBefore[i + 1] = maxOptional(anyEndBefore[i], row.last)
        }
        for i in rows.indices.reversed() {
            let here = rows[i].label.isLive ? rows[i].first : nil
            liveStartFrom[i] = [liveStartFrom[i + 1], here].compactMap { $0 }.min()
        }
        var decisions: [Decision] = []

        // (a) Effective quiet: runs of media or quiet minutes holding at least one media minute.
        var index = 0
        while index < rows.count {
            guard rows[index].label == .media || rows[index].label == .quiet else { index += 1; continue }
            var stop = index, mediaMinutes = 0
            while stop < rows.count, rows[stop].label == .media || rows[stop].label == .quiet {
                if rows[stop].label == .media { mediaMinutes += 1 }
                stop += 1
            }
            let runStart = rows[index].start, runEnd = rows[stop - 1].start + minute
            let previous = liveEndBefore[index], next = liveStartFrom[stop]
            index = stop
            guard mediaMinutes > 0 else { continue }
            guard let next else {
                // Media after the last live line: the quiet rule would measure from that line.
                let effectiveEnd = previous ?? start
                guard end > effectiveEnd else { continue }
                let shadowSettle = effectiveEnd + tuning.quiet, currentSettle = end + tuning.quiet
                decisions.append(Decision(rule: .quietTail, at: effectiveEnd,
                                          verdict: !open || now >= shadowSettle ? .wouldSettle : .pending,
                                          current: open ? "open_until=" + stamp(currentSettle, tuning.timeZone) : "closed",
                                          why: "earlier=\(span(currentSettle - shadowSettle)) media=\(mediaMinutes)m",
                                          evidenceFrom: min(effectiveEnd, runStart), evidenceUntil: max(end, runEnd)))
                continue
            }
            let gap = next - (previous ?? start)
            let nextIndex = Int((BoundaryObservation.minuteStart(next) - rows[0].start) / minute)
            let actual = next - (anyEndBefore[min(max(0, nextIndex), rows.count)] ?? start)
            let evidenceFrom = min(previous ?? start, runStart), evidenceUntil = max(next, runEnd)
            if gap >= tuning.quiet {
                decisions.append(Decision(rule: .quietMedia, at: next, verdict: .wouldCut, current: "join",
                                          why: "gap=\(span(gap)) actual_gap=\(span(actual)) media=\(mediaMinutes)m",
                                          evidenceFrom: evidenceFrom, evidenceUntil: evidenceUntil))
            } else if runEnd - runStart >= tuning.candidateRun {
                decisions.append(Decision(rule: .quietMedia, at: next, verdict: .held, current: "join",
                                          why: "gap=\(span(gap))<\(span(tuning.quiet)) media=\(mediaMinutes)m",
                                          evidenceFrom: evidenceFrom, evidenceUntil: evidenceUntil))
            }
        }

        // (b) Mode change: media, dictation, people; quiet and unknown minutes are neutral; asides drop.
        struct Run { var mode: Label; var first: Int64; var firstLine: Int64?; var count: Int64; var last: Int64 }
        var runs: [Run] = []
        for row in rows where row.label == .media || row.label == .dictation || row.label == .people {
            if var last = runs.last, last.mode == row.label { last.count += 1; last.last = row.start; runs[runs.count - 1] = last }
            else { runs.append(Run(mode: row.label, first: row.start, firstLine: row.first, count: 1, last: row.start)) }
        }
        var kept: [Run] = []
        for run in runs where run.count * minute >= tuning.aside {
            if var last = kept.last, last.mode == run.mode { last.count += run.count; last.last = run.last; kept[kept.count - 1] = last }
            else { kept.append(run) }
        }
        for (offset, pair) in zip(kept, kept.dropFirst()).enumerated() {
            let (older, newer) = pair
            let before = older.count * minute, after = newer.count * minute
            let verdict: Verdict
            if before >= tuning.modeHold && after >= tuning.modeHold { verdict = .wouldCut }
            else if open && offset == kept.count - 2 && after < tuning.modeHold { verdict = .pending }
            else { verdict = .held }
            decisions.append(Decision(rule: .mode, at: newer.firstLine ?? newer.first, verdict: verdict, current: "join",
                                      why: "from=\(older.mode.rawValue):\(span(before)) to=\(newer.mode.rawValue):\(span(after))",
                                      evidenceFrom: older.first, evidenceUntil: newer.last + minute))
        }

        // (e) The soft maximum: stays one conversation; stage ii would write up what has happened so far.
        // Pinned to the chain's start, so a long chain logs it once.
        if end - chainStart >= tuning.softMaximum {
            decisions.append(Decision(rule: .length, at: chainStart, verdict: .wouldWriteUp,
                                      current: open ? "open" : "closed", why: "past=\(span(tuning.softMaximum))",
                                      evidenceFrom: chainStart, evidenceUntil: end))
        }
        return decisions.sorted { ($0.at, $0.rule.rawValue) < ($1.at, $1.rule.rawValue) }
    }

    private static func maxOptional(_ a: Int64?, _ b: Int64?) -> Int64? {
        guard let a else { return b }
        guard let b else { return a }
        return max(a, b)
    }

    /// Rule (c) at each minute boundary in `points`: the identified other voices in the window before and the
    /// window after share nobody, and each side has at least `peopleSpeech` of them. One sliding window, so
    /// linear in the points. `others` must cover a window before the first point; `observedEnd` is where the
    /// evidence stops; `ready` holds the minutes that are diarized or have no words.
    static func participantChanges(points: [Int64], others: [Int64: [String: Int64]], ready: Set<Int64>, observedEnd: Int64,
                                   lineStart: [Int64: Int64], tuning: Tuning = .init()) -> [Decision] {
        guard let first = points.first else { return [] }
        let minute = BoundaryObservation.minute, window = tuning.peopleWindow
        func add(_ total: inout [String: Int64], _ time: Int64, _ sign: Int64) {
            for (key, ms) in others[time] ?? [:] {
                let value = total[key, default: 0] + sign * ms
                total[key] = value > 0 ? value : nil
            }
        }
        var before: [String: Int64] = [:], after: [String: Int64] = [:]
        for time in stride(from: first - window, to: first, by: Int(minute)) { add(&before, time, 1) }
        for time in stride(from: first, to: first + window, by: Int(minute)) { add(&after, time, 1) }
        var decisions: [Decision] = [], quietUntil = Int64.min, previous = first
        for point in points {
            while previous < point {
                add(&before, previous, 1); add(&before, previous - window, -1)
                add(&after, previous, -1); add(&after, previous + window, 1)
                previous += minute
            }
            guard point >= quietUntil, !before.isEmpty, !after.isEmpty, Set(before.keys).isDisjoint(with: after.keys) else { continue }
            let beforeMs = before.values.reduce(0, +), afterMs = after.values.reduce(0, +)
            guard beforeMs >= tuning.peopleSpeech, afterMs >= tuning.peopleSpeech else { continue }
            let complete = point + window <= observedEnd
                && stride(from: point - window, to: point + window, by: Int(minute)).allSatisfy { ready.contains($0) }
            decisions.append(Decision(rule: .people, at: lineStart[point] ?? point, verdict: complete ? .wouldCut : .pending, current: "join",
                                      why: "before=\(before.count)v:\(span(beforeMs)) after=\(after.count)v:\(span(afterMs))",
                                      evidenceFrom: point - window, evidenceUntil: point + window))
            quietUntil = point + window
        }
        return decisions
    }

    /// Rule (c)'s evidence without media voices. An unmatched cluster heard in a minute whose clip says media, and in
    /// no minute whose clip says otherwise, is a singing or TV voice (as `BoundaryObservation.classify` treats it), not
    /// a participant: all of its speech is left out, so a change of singers or actors is never a change of people. A
    /// cluster also heard in a minute scored as not media is a live voice and keeps all of its speech; minutes with no
    /// score settle nothing either way. Matched people never speak in a media minute and are always kept.
    static func participantEvidence(_ observed: BoundaryObservation.Observed,
                                    tuning: BoundaryObservation.Tuning = .init()) -> [Int64: [String: Int64]] {
        var byStart: [Int64: Minute] = [:]
        for m in observed.minutes { byStart[m.start] = m }
        var overMedia = Set<String>(), live = Set<String>()
        for (time, voices) in observed.others {
            guard let m = byStart[time] else { continue }
            let media = m.mediaSound(tuning), scored = m.soundState == "scored"
            for key in voices.keys where key.hasPrefix(BoundaryObservation.clusterPrefix) {
                if media { overMedia.insert(key) } else if scored { live.insert(key) }
            }
        }
        let mediaVoices = overMedia.subtracting(live)
        guard !mediaVoices.isEmpty else { return observed.others }
        var kept: [Int64: [String: Int64]] = [:]
        for (time, voices) in observed.others {
            let rest = voices.filter { !mediaVoices.contains($0.key) }
            if !rest.isEmpty { kept[time] = rest }
        }
        return kept
    }

    /// The minutes rule (c) may rest on: diarized (or without words) and, while sound checks run, with no clip still
    /// to come that could show their voices are media.
    static func participantReady(_ minutes: [Minute], clips: Bool, tuning: BoundaryObservation.Tuning = .init()) -> Set<Int64> {
        Set(minutes.filter { ($0.diarized || $0.lineMs == 0) && !(clips && $0.soundPending(tuning)) }.map(\.start))
    }

    /// One line for a conversation the current rules closed: provisional (`summary`) while some of its minutes
    /// with words wait for diarization, were never observed (`unobserved`) or, with sound checks on, wait for a clip
    /// (`makePlan` decides `settled`), `final` once none do. `decisions`
    /// holds rules (a), (b) and (c) over the conversation.
    static func summary(start: Int64, end: Int64, minutes: [Minute], decisions: [Decision], settled: Bool, unobserved: Int = 0,
                        tuning: Tuning = .init()) -> Decision {
        let rows = labelled(start: start, end: end, minutes: minutes, tuning: tuning.labels)
        let counts = Label.allCases.map { label in "\(label.code)=\(rows.filter { $0.label == label }.count)" }.joined(separator: ",")
        func count(_ rule: Rule) -> Int { decisions.filter { $0.rule == rule && $0.verdict == .wouldCut }.count }
        let tail = decisions.first(where: { $0.rule == .quietTail && $0.verdict == .wouldSettle })
        let earlier = tail.flatMap { $0.why.split(separator: " ").first.map(String.init) } ?? "earlier=0m"
        let waiting = minutes.filter { $0.lineMs > 0 && !$0.diarized }.count
        return Decision(rule: .close, at: start, verdict: settled ? .final : .summary, current: "closed len=\(span(end - start))",
                        why: "until=\(end) a=\(count(.quietMedia)) b=\(count(.mode)) c=\(count(.people)) \(earlier) undiarized=\(waiting) unobserved=\(unobserved) minutes=\(counts)")
    }

    // MARK: - Formatting

    static func stamp(_ time: Int64, _ timeZone: TimeZone) -> String {
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = timeZone
        let parts = calendar.dateComponents([.hour, .minute], from: Date(timeIntervalSince1970: Double(time) / 1000))
        return String(format: "%02d:%02d", parts.hour ?? 0, parts.minute ?? 0)
    }
    static func span(_ ms: Int64) -> String {
        let minutes = max(0, ms) / 60_000
        return minutes >= 60 ? "\(minutes / 60)h\(minutes % 60)m" : "\(minutes)m"
    }
    /// The labels 15 min either side of `at`, run-length coded (`D3M18Q2`).
    static func window(_ rows: [Labelled], around at: Int64) -> String {
        var out = "", last: Label?, count = 0
        for row in rows where row.start >= at - 15 * 60_000 && row.start < at + 15 * 60_000 {
            if row.label == last { count += 1; continue }
            if let last { out += last.code + String(count) }
            last = row.label; count = 1
        }
        if let last { out += last.code + String(count) }
        return out.isEmpty ? "-" : out
    }
    static func key(_ rule: Rule, _ at: Int64) -> String { "\(prefix) \(rule.rawValue) @\(at) " }
    static func detail(_ decision: Decision, labels: String, mode: BoundaryObservation.Mode, timeZone: TimeZone = .current) -> String {
        var evidence = ""
        if let from = decision.evidenceFrom, let until = decision.evidenceUntil { evidence = " ev_lo=\(from) ev_hi=\(until)" }
        return key(decision.rule, decision.at)
            + "\(decision.verdict.rawValue) t=\(stamp(decision.at, timeZone)) cur=\(decision.current) \(decision.why)\(evidence) labels=\(labels) m=\(mode.rawValue)"
    }

    // MARK: - The log

    /// What the log already says (rule and point to verdict), loaded once from the database and kept in memory,
    /// and the running cost of the passes. One pass at a time uses it (`BoundaryShadowRunner`).
    final class Memory: @unchecked Sendable {
        struct Cost: Equatable { var hour: Int64 = -1; var passes = 0; var ms = 0; var minutes = 0; var clips = 0; var clipMs = 0 }
        private(set) var logged: [String: String] = [:]
        private var loaded = false
        /// The clear mark the log was loaded under. A later clear (Off) deleted what `logged` remembers.
        private var loadedMark: Int64 = 0
        var cost = Cost()
        /// Where the next pass's pending selection continues (newest first, below this); nil starts at the newest.
        var pendingBefore: Int64?
        init() {}
        /// Loads the log once, and again after every clear: the database is then the truth, not what was remembered,
        /// so a pass after Off and back on rebuilds the deleted labels, lines and close summaries.
        func load(_ db: Database) throws {
            let mark = try clearMark(db)
            guard !loaded || mark != loadedMark else { return }
            logged = [:]; pendingBefore = nil
            for detail in try String.fetchAll(db, sql: "SELECT detail FROM connection_event WHERE kind=? ORDER BY time,id", arguments: [kind]) {
                let tokens = detail.split(separator: " ", maxSplits: 4)
                guard tokens.count >= 4 else { continue }
                logged[tokens[0...2].joined(separator: " ") + " "] = String(tokens[3])
            }
            loadedMark = mark; loaded = true
        }
        func verdict(_ key: String) -> String? { logged[key] }
        func remember(_ key: String, _ verdict: String) { logged[key] = verdict }
        /// The finished hour's cost line, once the clock has moved past it. Changes nothing: the tally starts
        /// over only once the pass's write has committed (`closeHour`).
        func costDecision(now: Int64) -> Decision? {
            let hour = now / 3_600_000
            guard cost.hour >= 0, cost.hour != hour, cost.passes > 0 else { return nil }
            return Decision(rule: .cost, at: cost.hour * 3_600_000, verdict: .summary, current: "-",
                            why: "passes=\(cost.passes) ms=\(cost.ms) minutes=\(cost.minutes) clips=\(cost.clips) clip_ms=\(cost.clipMs)")
        }
        func closeHour(now: Int64) {
            let hour = now / 3_600_000
            if cost.hour != hour { cost = Cost(hour: hour) }
        }
    }

    /// Appends a line unless the same rule at the same point last said the same thing, or the pass's or the
    /// day's budget is spent. Pending verdicts are not logged. Returns true when a line was written.
    static func log(_ db: Database, _ decision: Decision, labels: String, mode: BoundaryObservation.Mode, now: Int64, budget: inout Int,
                    memory: Memory, timeZone: TimeZone = .current) throws -> Bool {
        var written: [String: String] = [:]
        let wrote = try log(db, decision, labels: labels, mode: mode, now: now, budget: &budget, memory: memory, written: &written, timeZone: timeZone)
        for (lineKey, verdict) in written { memory.remember(lineKey, verdict) }
        return wrote
    }
    /// The pass's form: what it wrote goes to `written`, and into `memory` only once the transaction has committed.
    static func log(_ db: Database, _ decision: Decision, labels: String, mode: BoundaryObservation.Mode, now: Int64, budget: inout Int,
                    memory: Memory, written: inout [String: String], timeZone: TimeZone = .current) throws -> Bool {
        guard decision.verdict != .pending, budget > 0 else { return false }
        let lineKey = key(decision.rule, decision.at)
        guard (written[lineKey] ?? memory.verdict(lineKey)) != decision.verdict.rawValue else { return false }
        try db.execute(sql: "INSERT INTO connection_event(time,kind,detail,app_state) VALUES(?,?,?,'active')",
                       arguments: [Double(now) / 1000, kind, detail(decision, labels: labels, mode: mode, timeZone: timeZone)])
        written[lineKey] = decision.verdict.rawValue
        budget -= 1
        return true
    }

    // MARK: - The pass

    struct Report: Equatable {
        var observed = 0
        var written = 0
        var logged = 0
        var clips = 0
        /// A Forget committed between the read and the write: nothing was written; the next pass redoes it.
        var raced = false
        var decisions: [Decision] = []
    }

    private struct Target { let lo: Int64; let hi: Int64; let pointsFrom: Int64 }
    private struct Plan {
        var mark: [Int64] = []
        /// `clearMark` when the plan was read.
        var cleared: Int64 = 0
        var pendingBefore: Int64?
        var budget = 0
        var observed = 0
        var changed: [Minute] = []
        var lines: [(decision: Decision, labels: String)] = []
        var clips: [BoundaryObservation.ClipRequest] = []
        /// Minutes that wanted a clip but have no pendant audio to take one from.
        var clipless: [Int64] = []
    }

    /// The read half of a pass: no write lock is held (the on-disk database is a pool).
    private static func makePlan(_ db: Database, now: Int64, clips wantClips: Bool, evidence: BoundaryObservation.Evidence,
                             memory: Memory, tuning: Tuning) throws -> Plan {
        var plan = Plan()
        let minute = BoundaryObservation.minute
        plan.mark = try BoundaryObservation.forgetMark(db)
        plan.cleared = try clearMark(db)
        try memory.load(db)
        let today = try Int.fetchOne(db, sql: "SELECT count(*) FROM connection_event WHERE kind=? AND time>=?",
                                     arguments: [kind, Double(now - 86_400_000) / 1000]) ?? 0
        plan.budget = min(linesPerPass, max(0, linesPerDay - today))
        if let cost = memory.costDecision(now: now) { plan.lines.append((decision: cost, labels: "-")) }

        // What to observe: each open chain from just before its last observed minute (bounded per pass), and
        // minutes anywhere in the last 48 h whose words still wait for diarization (or whose clip may retry).
        let chains = try ConversationRules.openChains(db)
        var targets: [Target] = []
        for chain in chains {
            let lo = BoundaryObservation.minuteStart(max(chain.start, chain.end - maximumSpan))
            let hi = BoundaryObservation.minuteStart(max(chain.start, chain.end - 1)) + minute
            let last = try Int64.fetchOne(db, sql: "SELECT MAX(minute_start) FROM boundary_observation WHERE minute_start>=? AND minute_start<?",
                                          arguments: [lo, hi])
            let from = max(lo, (last ?? lo) - 2 * minute), to = min(hi, from + Int64(tuning.minutesPerPass) * minute)
            targets.append(Target(lo: from, hi: to, pointsFrom: max(lo + minute, from - tuning.peopleWindow)))
        }
        // Newest first, continuing below where the last pass stopped, so minutes that never get diarized or
        // never get a clip cannot keep later ones out; the clip clause is `Minute.wantsSound`.
        var sql = "SELECT minute_start FROM boundary_observation WHERE minute_start>=? AND minute_start<? AND line_ms>0 AND (diarized=0"
        var values: [(any DatabaseValueConvertible)?] = [now - recheckWindow, memory.pendingBefore ?? Int64.max]
        if wantClips {
            sql += " OR ((sound_state IS NULL OR sound_state='failed') AND sound_tries<? AND COALESCE(sound_at,0)<=? AND person_voices=0 AND (owner_ms=0 OR cluster_voices>0))"
            values += [tuning.labels.clipTries, now - tuning.labels.clipRetryAfter]
        }
        sql += ") ORDER BY minute_start DESC LIMIT ?"
        values.append(tuning.minutesPerPass)
        let fetched = try Int64.fetchAll(db, sql: sql, arguments: StatementArguments(values))
        let pending = fetched.filter { time in !targets.contains(where: { $0.lo <= time && time < $0.hi }) }.sorted()
        // Contiguous runs of pending minutes, the newest `pendingRanges` per pass (each reads 20 min more for rule c).
        let runs = contiguous(pending)
        let taken = Array(runs.suffix(pendingRanges))
        targets += taken
        if runs.count > taken.count, let oldest = taken.first { plan.pendingBefore = oldest.lo }
        else if fetched.count >= tuning.minutesPerPass { plan.pendingBefore = fetched.last }

        // Conversations the current rules closed in the last two days with no final line yet, and the minutes of each
        // never observed (it ran and closed while Recap was off screen, or past one pass's batch): observed here, at
        // most `minutesPerPass` of them per pass in all, so a summary is final only once every minute was read.
        let closed = try recentlyClosed(db, now: now, memory: memory)
        var neverObserved: [Int64: [Int64]] = [:], backfill: [Int64] = []
        for conversation in closed {
            let missing = try BoundaryObservation.unobserved(db, from: conversation.start, to: conversation.end)
            neverObserved[conversation.start] = missing
            let room = max(0, tuning.minutesPerPass - backfill.count)
            backfill += missing.filter { time in !targets.contains(where: { $0.lo <= time && time < $0.hi }) }.prefix(room)
        }
        targets += contiguous(backfill)

        var fresh: [Int64: Minute] = [:]
        for target in targets where target.hi > target.lo {
            let observed = try BoundaryObservation.read(db, from: target.lo - 2 * tuning.peopleWindow, to: target.hi,
                                                        evidence: evidence, tuning: tuning.labels)
            var existing: [Int64: Minute] = [:]
            for m in try BoundaryObservation.stored(db, from: target.lo, to: target.hi) { existing[m.start] = m }
            for m in observed.minutes where m.start >= target.lo && m.start < target.hi {
                fresh[m.start] = m
                plan.observed += 1
                if existing[m.start] != m { plan.changed.append(m) }
            }
            let ready = participantReady(observed.minutes, clips: wantClips, tuning: tuning.labels)
            var lineStart: [Int64: Int64] = [:]
            for m in observed.minutes { if let first = m.lineFirst { lineStart[m.start] = first } }
            let points = target.pointsFrom < target.hi ? Array(stride(from: target.pointsFrom, to: target.hi, by: Int(minute))) : []
            plan.lines += participantChanges(points: points, others: participantEvidence(observed, tuning: tuning.labels), ready: ready,
                                             observedEnd: target.hi,
                                             lineStart: lineStart, tuning: tuning).map { (decision: $0, labels: "-") }
        }
        // Forgotten time keeps no minute row, however the range got there (added, or widened by an update).
        let kept = try Set(BoundaryObservation.unforgotten(db, Array(fresh.values)).map(\.start))
        fresh = fresh.filter { kept.contains($0.key) }
        plan.changed = plan.changed.filter { kept.contains($0.start) }
        func merged(_ lo: Int64, _ hi: Int64) throws -> [Minute] {
            var byStart: [Int64: Minute] = [:]
            for m in try BoundaryObservation.stored(db, from: lo, to: hi) { byStart[m.start] = m }
            for (time, m) in fresh where time >= BoundaryObservation.minuteStart(lo) && time < hi { byStart[time] = m }
            return byStart.values.sorted { $0.start < $1.start }
        }

        // Their summaries: provisional, then final once every minute was observed, none waits for diarization and,
        // while sound checks run, none waits for a clip (scored later in `run`; a final summary is never revisited).
        // A clip that cannot be made spends its attempts (`failClips`, `saveSounds`), so that wait ends too.
        // Only while the log has room (a summary it cannot write is not worth the read for rule c).
        for (start, end) in closed where plan.budget > 0 {
            let prior = memory.verdict(key(.close, start))
            let minutes = try merged(start, end)
            guard !minutes.isEmpty else { continue }
            let missing = (neverObserved[start] ?? []).filter { fresh[$0] == nil }.count
            // A clip is retried only within `recheckWindow`, so an older minute's pending clip holds nothing.
            let waiting = missing > 0 || minutes.contains { m in
                (m.lineMs > 0 && !m.diarized) || (wantClips && m.start >= now - recheckWindow && m.soundPending(tuning.labels))
            }
            if prior != nil && waiting { continue }
            let people = try conversationParticipantChanges(db, start: start, end: end, clips: wantClips, tuning: tuning)
            let decisions = evaluate(chainStart: start, start: start, end: end, minutes: minutes, now: now, open: false, tuning: tuning) + people
            let line = summary(start: start, end: end, minutes: minutes, decisions: decisions, settled: !waiting, unobserved: missing, tuning: tuning)
            plan.lines.insert((decision: line, labels: "-"), at: 0)
        }
        for chain in chains {
            let lo = max(chain.start, chain.end - maximumSpan)
            let minutes = try merged(lo, chain.end)
            let rows = labelled(start: lo, end: chain.end, minutes: minutes, tuning: tuning.labels)
            plan.lines += evaluate(chainStart: chain.start, start: lo, end: chain.end, minutes: minutes, now: now, open: true, tuning: tuning)
                .map { (decision: $0, labels: window(rows, around: $0.at)) }
        }
        if wantClips {
            for m in fresh.values.sorted(by: { $0.start < $1.start })
            where plan.clips.count < clipsPerPass && plan.clipless.count < tuning.minutesPerPass && m.wantsSound(now: now, tuning: tuning.labels) {
                if let request = try BoundaryObservation.clipRequest(db, minute: m) { plan.clips.append(request) }
                else { plan.clipless.append(m.start) }
            }
        }
        return plan
    }

    /// Contiguous runs of the given minute starts (sorted), one target each.
    private static func contiguous(_ times: [Int64]) -> [Target] {
        let minute = BoundaryObservation.minute
        var runs: [Target] = []
        for time in times.sorted() {
            if let last = runs.last, last.hi == time { runs[runs.count - 1] = Target(lo: last.lo, hi: time + minute, pointsFrom: last.lo) }
            else { runs.append(Target(lo: time, hi: time + minute, pointsFrom: time)) }
        }
        return runs
    }

    /// At most this many closed conversations are caught up per pass.
    static let closedPerPass = 5

    /// The newest `closedPerPass` conversations the current rules closed in the last two days that have no final
    /// summary line yet. Finished ones are skipped before the limit, so the catch-up moves on through a backlog.
    private static func recentlyClosed(_ db: Database, now: Int64, memory: Memory) throws -> [(start: Int64, end: Int64)] {
        let rows = try Row.fetchAll(db, sql: """
            SELECT start_time,end_time FROM conversation WHERE state='closed' AND import_id IS NULL AND end_time>=? AND end_time<=?
            ORDER BY end_time DESC
            """, arguments: [now - recheckWindow, now])
        let unfinished = rows
            .map { (start: $0["start_time"] as Int64, end: $0["end_time"] as Int64) }
            .filter { memory.verdict(key(.close, $0.start)) != Verdict.final.rawValue }
        return Array(unfinished.prefix(closedPerPass))
    }

    /// Rule (c) over a closed conversation, for its summary: its own unforgotten minutes only (time outside it holds
    /// none of its voices and waits for nothing), over at most its last `maximumSpan`. No motion or place reads.
    private static func conversationParticipantChanges(_ db: Database, start: Int64, end: Int64, clips: Bool, tuning: Tuning) throws -> [Decision] {
        let minute = BoundaryObservation.minute, window = tuning.peopleWindow
        let lo = BoundaryObservation.minuteStart(max(start, end - maximumSpan))
        let hi = BoundaryObservation.minuteStart(max(lo, end - 1)) + minute
        let observed = try BoundaryObservation.read(db, from: lo, to: hi, tuning: tuning.labels)
        let kept = try Set(BoundaryObservation.unforgotten(db, observed.minutes).map(\.start))
        var ready = participantReady(observed.minutes, clips: clips, tuning: tuning.labels)
        ready.formUnion(stride(from: lo - window, to: lo, by: Int(minute)))
        ready.formUnion(stride(from: hi, to: hi + window, by: Int(minute)))
        var lineStart: [Int64: Int64] = [:]
        for m in observed.minutes { if let first = m.lineFirst { lineStart[m.start] = first } }
        let points = Array(stride(from: lo + minute, to: hi, by: Int(minute)))
        return participantChanges(points: points, others: participantEvidence(observed, tuning: tuning.labels).filter { kept.contains($0.key) }, ready: ready,
                                  observedEnd: hi + window, lineStart: lineStart, tuning: tuning)
    }

    /// One observation pass. `off` returns at once: no transaction, no read. Shadow and on (identical in stage 0)
    /// read and plan without a write lock, then write the changed minutes and new lines in one short transaction,
    /// then (clips on) score at most `clipsPerPass` clips with one reused SoundAnalysis request. A cancelled task
    /// (`BoundaryShadowRunner.stop`) throws `CancellationError` before each write. `afterRead` is a test seam: it
    /// runs between the read and the write, where a Forget can commit.
    @discardableResult
    static func run(database: RecapDatabase, root: URL?, mode: BoundaryObservation.Mode, clips: Bool, now: Int64,
                    evidence: BoundaryObservation.Evidence = .init(), memory: Memory = Memory(),
                    makeScorer: () -> (([Int16]) -> ConversationLearningAudio.SoundScores?)? = {
                        BoundaryObservation.Scorer().map { scorer in { scorer.score($0) } }
                    },
                    tuning: Tuning = .init(), stillObserving: () -> Bool = { true },
                    afterRead: () throws -> Void = {}) throws -> Report {
        guard mode.observes else { return Report() }
        let started = Date()
        let wantClips = clips && root != nil
        let plan = try database.queue.read { db in try makePlan(db, now: now, clips: wantClips, evidence: evidence, memory: memory, tuning: tuning) }
        try afterRead()
        var report = Report()
        report.observed = plan.observed
        report.decisions = plan.lines.map { $0.decision }
        try Task.checkCancellation()
        var remembered: [String: String] = [:]
        var switchedOff = false
        try database.queue.write { db in
            // The owner turned the log off after this pass started: off keeps nothing, so write nothing. Checked
            // inside the transaction, so either this write lands before the Off clear (which deletes it) or not at all.
            guard stillObserving() else { switchedOff = true; return }
            // Off and back on since the read: the plan rests on what the clear deleted. Write nothing; the next pass
            // reloads the memory and rebuilds from the cleared database.
            guard try clearMark(db) == plan.cleared else { switchedOff = true; return }
            // A Forget between the read and now (a range added, widened or removed): write nothing; the next pass reads again.
            guard try BoundaryObservation.forgetMark(db) == plan.mark else { report.raced = true; return }
            try BoundaryObservation.prune(db, now: now)
            try db.execute(sql: "DELETE FROM connection_event WHERE kind=? AND time<?", arguments: [kind, Double(now - BoundaryObservation.retention) / 1000])
            let changed = try BoundaryObservation.unforgotten(db, plan.changed)
            try BoundaryObservation.write(db, changed, now: now, tuning: tuning.labels)
            report.written = changed.count
            try BoundaryObservation.failClips(db, minutes: plan.clipless, now: now)
            var budget = plan.budget
            for line in plan.lines {
                let wrote = try log(db, line.decision, labels: line.labels, mode: mode, now: now, budget: &budget, memory: memory,
                                    written: &remembered, timeZone: tuning.timeZone)
                if wrote { report.logged += 1 }
            }
        }
        // Committed: only now does the memory learn what the log says, and the hour's tally start over.
        if switchedOff { return report }
        if !report.raced {
            for (lineKey, verdict) in remembered { memory.remember(lineKey, verdict) }
            memory.closeHour(now: now)
            memory.pendingBefore = plan.pendingBefore
        }
        var clipMs = 0
        if wantClips, !report.raced, let root, !plan.clips.isEmpty, let score = makeScorer() {
            let clipStarted = Date()
            var results: [(request: BoundaryObservation.ClipRequest, scores: ConversationLearningAudio.SoundScores?)] = []
            var exhausted: Set<Int64> = []
            for request in plan.clips {
                try Task.checkCancellation()
                switch BoundaryObservation.clipResult(request, root: root) {
                case .success(let samples):
                    results.append((request: request, scores: score(samples)))
                case .failure(let failure):
                    results.append((request: request, scores: nil))
                    if failure == .final { exhausted.insert(request.minute) }
                }
            }
            try Task.checkCancellation()
            try database.queue.write { db in
                guard stillObserving(), try clearMark(db) == plan.cleared else { return }
                try BoundaryObservation.saveSounds(db, results, exhausted: exhausted, now: now, tuning: tuning.labels)
            }
            report.clips = results.count
            clipMs = Int(Date().timeIntervalSince(clipStarted) * 1000)
        }
        memory.cost.passes += 1
        memory.cost.ms += Int(Date().timeIntervalSince(started) * 1000)
        memory.cost.minutes += report.observed
        memory.cost.clips += report.clips
        memory.cost.clipMs += clipMs
        return report
    }

    private static let logger = Logger(subsystem: RecapIdentity.logSubsystem, category: "ConversationEnding")

    /// The app's pass. Never throws: a failure is logged and the next pass tries again.
    static func runQuietly(database: RecapDatabase, root: URL?, mode: BoundaryObservation.Mode, clips: Bool, memory: Memory) {
        let heatCost = HeatActivity.begin()
        defer { HeatActivity.end("boundary_shadow", heatCost, scheduleFlush: false) }
        do {
            try run(database: database, root: root, mode: mode, clips: clips, now: Int64((Date().timeIntervalSince1970 * 1000).rounded()),
                    evidence: .init(source: ContextBoundary.Source.builderDefault), memory: memory,
                    stillObserving: { ConversationEndingSettings.shared.mode.observes })
        } catch is CancellationError {
            return
        } catch {
            logger.error("Conversation-ending shadow pass failed: \((error as NSError).code, privacy: .public)")
        }
    }

    /// Deletes every kept minute label and every shadow log line. The owner turned the shadow log off, and off
    /// keeps nothing (`ConversationEndingDiagnosticsScreen`). Other capture log lines stay. The same transaction
    /// adds a clear mark, so a pass that read before it writes nothing and every `Memory` reloads from the
    /// emptied log: back on, the next pass rebuilds what was deleted.
    static func clear(database: RecapDatabase, now: Int64) throws {
        try database.queue.write { db in
            try db.execute(sql: "DELETE FROM boundary_observation")
            try db.execute(sql: "DELETE FROM connection_event WHERE kind=?", arguments: [kind])
            try db.execute(sql: "INSERT INTO connection_event(time,kind,detail,app_state) VALUES(?,?,'off','active')",
                           arguments: [Double(now) / 1000, clearedKind])
        }
    }

    /// The id of the latest clear line, 0 before any.
    static func clearMark(_ db: Database) throws -> Int64 {
        try Int64.fetchOne(db, sql: "SELECT max(id) FROM connection_event WHERE kind=?", arguments: [clearedKind]) ?? 0
    }

    /// Deletes kept labels and log lines older than the retention: once at every launch whatever the switch says
    /// (`TranscriptsModel.configure`).
    static func prune(database: RecapDatabase, now: Int64) throws {
        try database.queue.write { db in
            try BoundaryObservation.prune(db, now: now)
            try db.execute(sql: "DELETE FROM connection_event WHERE kind=? AND time<?", arguments: [kind, Double(now - BoundaryObservation.retention) / 1000])
            // The close-timing lines (`CloseTiming`) are kept as long, also whatever the switch says.
            try CloseTiming.prune(db, now: now)
        }
    }
}

/// One shadow pass at a time, on a utility-priority detached task the caller never awaits, and none started
/// within `spacing` of the last one. `stop` (account deletion) cancels and awaits the running pass and the
/// launch prune; nothing starts after it.
final class BoundaryShadowRunner: @unchecked Sendable {
    private let lock = NSLock()
    private var running = false
    private var stopped = false
    private var lastStart = Date.distantPast
    private var current: Task<Void, Never>?
    private var pruning: Task<Void, Never>?
    let spacing: TimeInterval
    init(spacing: TimeInterval = 20) { self.spacing = spacing }

    @discardableResult
    func launch(_ work: @escaping @Sendable () -> Void) -> Task<Void, Never>? {
        lock.lock(); defer { lock.unlock() }
        guard !stopped, !running, Date().timeIntervalSince(lastStart) >= spacing else { return nil }
        running = true; lastStart = Date()
        let task = Task.detached(priority: .utility) { [self] in
            work()
            self.finish()
        }
        current = task
        return task
    }
    /// The launch prune: its own utility task, outside the pass spacing, still stopped by `stop`.
    @discardableResult
    func prune(_ work: @escaping @Sendable () -> Void) -> Task<Void, Never>? {
        lock.lock(); defer { lock.unlock() }
        guard !stopped else { return nil }
        let task = Task.detached(priority: .utility) { work() }
        pruning = task
        return task
    }
    func stop() async {
        let tasks = markStopped()
        for task in tasks { task.cancel() }
        for task in tasks { await task.value }
    }
    private func markStopped() -> [Task<Void, Never>] {
        lock.lock(); defer { lock.unlock() }
        stopped = true
        return [current, pruning].compactMap { $0 }
    }
    private func finish() { lock.lock(); running = false; lock.unlock() }
}
