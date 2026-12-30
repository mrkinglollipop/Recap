import Foundation

/// CTXI3: the "Use sleep from Health" switch, owned by Core beside the photo and contact switches.
enum SleepPreferences {
    /// Off until the owner turns it on. Sleep times are read live for the day page and never stored.
    static let enabledKey = "health.useSleep"
}

/// CTXI3: when the owner woke up and went to sleep on a day, from Health's sleep samples. Pure, with no
/// HealthKit type, so Core and its tests never import HealthKit: the App's `HealthSleepSource` reads the
/// samples, this decides.
///
/// - Only asleep samples count (unspecified, core, deep, REM); in bed and awake are ignored.
/// - Samples from every source merge into one session while the gap between them is under 45 minutes.
/// - A session shorter than 3 hours never counts, so naps are left out.
/// - Wake for day D: the end of the longest session that ends from 03:00 to before 14:00 on D.
/// - Sleep for day D: the start of the longest session that starts from 18:00 on D to before 06:00 on D+1,
///   and only once it has started.
/// - Clock times are local in the given time zone, the same one the day keys use.
enum SleepWindow {
    static let mergeGap: TimeInterval = 45 * 60
    static let minimumSession: TimeInterval = 3 * 60 * 60

    /// Health's sleep stages, mirrored so Core needs no HealthKit type.
    enum Stage: Sendable {
        case inBed, awake, asleepUnspecified, asleepCore, asleepDeep, asleepREM
        var isAsleep: Bool {
            switch self {
            case .asleepUnspecified, .asleepCore, .asleepDeep, .asleepREM: return true
            case .inBed, .awake: return false
            }
        }
    }

    /// One sleep sample, from any source.
    struct Sample: Equatable, Sendable {
        var start: Date
        var end: Date
        var stage: Stage
    }

    /// Asleep time merged across samples and sources.
    struct Session: Equatable, Sendable {
        var start: Date
        var end: Date
        var length: TimeInterval { end.timeIntervalSince(start) }
    }

    /// The day page's two times; either can be missing.
    struct Day: Equatable, Sendable {
        var wake: Date?
        var sleep: Date?
        var isEmpty: Bool { wake == nil && sleep == nil }
    }

    /// The span to read samples for: wide enough that a session reaching into either window is whole.
    static func readWindow(_ day: String, timeZone: TimeZone) -> DateInterval? {
        guard let start = RollupScopes.date(day, timeZone: timeZone) else { return nil }
        let calendar = calendar(timeZone)
        guard let from = calendar.date(byAdding: .hour, value: -12, to: start),
              let next = calendar.date(byAdding: .day, value: 1, to: start),
              let to = calendar.date(byAdding: .hour, value: 18, to: next) else { return nil }
        return DateInterval(start: from, end: to)
    }

    /// Asleep samples merged into sessions, in start order. Overlapping samples (two sources) merge too.
    static func sessions(_ samples: [Sample]) -> [Session] {
        let asleep = samples.filter { $0.stage.isAsleep && $0.end > $0.start }.sorted { ($0.start, $0.end) < ($1.start, $1.end) }
        var result: [Session] = []
        for sample in asleep {
            if let last = result.last, sample.start.timeIntervalSince(last.end) < mergeGap {
                result[result.count - 1].end = max(last.end, sample.end)
            } else {
                result.append(Session(start: sample.start, end: sample.end))
            }
        }
        return result
    }

    /// Day D's wake and sleep times. `now` keeps a sleep that hasn't started off the page.
    static func day(_ day: String, samples: [Sample], timeZone: TimeZone, now: Date = .now) -> Day {
        guard let start = RollupScopes.date(day, timeZone: timeZone) else { return Day() }
        let calendar = calendar(timeZone)
        guard let next = calendar.date(byAdding: .day, value: 1, to: start),
              let wakeFrom = at(3, on: start, calendar), let wakeTo = at(14, on: start, calendar),
              let sleepFrom = at(18, on: start, calendar), let sleepTo = at(6, on: next, calendar) else { return Day() }
        let nights = sessions(samples).filter { $0.length >= minimumSession }
        let woke = longest(nights.filter { $0.end >= wakeFrom && $0.end < wakeTo })?.end
        let slept = longest(nights.filter { $0.start >= sleepFrom && $0.start < sleepTo && $0.start <= now })?.start
        return Day(wake: woke, sleep: slept)
    }

    /// The longest session; on a tie, the earlier one.
    private static func longest(_ sessions: [Session]) -> Session? {
        var best: Session?
        for session in sessions where session.length > (best?.length ?? -1) { best = session }
        return best
    }

    private static func calendar(_ timeZone: TimeZone) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar
    }

    /// The clock time `hour`:00 on the day that starts at `midnight`; on a clock-change day, the hour as the clock shows it.
    private static func at(_ hour: Int, on midnight: Date, _ calendar: Calendar) -> Date? {
        calendar.date(bySettingHour: hour, minute: 0, second: 0, of: midnight)
    }
}
