import Foundation

/// RUL-D: one line of the recording-rules firing log: a rule flipped recording, or tried to and was skipped.
/// The words are stored as written, so the log still reads right after the rule is edited or deleted.
struct RuleFiring: Codable, Equatable, Identifiable {
    /// Picks the tile; `what` carries the words.
    enum Kind: String, Codable {
        case paused, resumed, recording, bookmarked, keptPrivate, skipped
    }
    /// Why a rule's action did not run: the owner's own Pause or Resume got there first.
    enum Skip: Equatable {
        case youResumed, youPaused
        var text: String { self == .youResumed ? "Skipped: you resumed" : "Skipped: you paused" }
    }

    var id = UUID()
    /// Milliseconds since 1970, like every other capture time.
    var time: UInt64
    var kind: Kind
    /// "Paused", "Resumed", "Recording, bookmarked", "Skipped: you resumed".
    var what: String
    /// The trigger in words: "Arrived at Office", "Doctor event started".
    var why: String
    var ruleID: UUID?

    static func skipped(_ skip: Skip, why: String, at time: UInt64, rule: UUID? = nil) -> RuleFiring {
        RuleFiring(time: time, kind: .skipped, what: skip.text, why: why, ruleID: rule)
    }
}

/// The firing log's day groups: "Today", "Yesterday", then the date; newest first.
struct RuleFiringDay: Equatable, Identifiable {
    let day: Date
    let title: String
    let entries: [RuleFiring]
    var id: Date { day }

    static func groups(_ entries: [RuleFiring], now: Date, calendar: Calendar = .current, locale: Locale = .current) -> [RuleFiringDay] {
        let formatter = DateFormatter(); formatter.locale = locale; formatter.timeZone = calendar.timeZone
        formatter.setLocalizedDateFormatFromTemplate("EEEEMMMMd")
        var order: [Date] = []
        var byDay: [Date: [RuleFiring]] = [:]
        for entry in entries.sorted(by: { $0.time > $1.time }) {
            let day = calendar.startOfDay(for: RuleFiringDay.date(entry.time))
            if byDay[day] == nil { order.append(day) }
            byDay[day, default: []].append(entry)
        }
        return order.map { day in
            let title: String
            if calendar.isDate(day, inSameDayAs: now) { title = "Today" }
            else if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(day, inSameDayAs: yesterday) { title = "Yesterday" }
            else { title = formatter.string(from: day) }
            return RuleFiringDay(day: day, title: title, entries: byDay[day] ?? [])
        }
    }
    static func date(_ millis: UInt64) -> Date { Date(timeIntervalSince1970: Double(millis) / 1000) }
    /// "8:58 AM".
    static func clock(_ millis: UInt64, calendar: Calendar = .current, locale: Locale = .current) -> String {
        let formatter = DateFormatter(); formatter.locale = locale; formatter.timeZone = calendar.timeZone
        formatter.timeStyle = .short; formatter.dateStyle = .none
        return formatter.string(from: date(millis))
    }
}

enum RuleFiringWording {
    /// A rule's trigger as the log says it: "Arrived at Office", "Doctor event started", "9 AM–5 PM ended".
    /// `started` is true when the rule began to hold, false when it stopped.
    static func why(_ rule: RecordingRule, started: Bool, locale: Locale = .current) -> String {
        switch rule.trigger.thing {
        case .place(let place):
            let name = place.name.isEmpty ? "place" : place.name
            return started ? "Arrived at \(name)" : "Left \(name)"
        case .calendar(let match):
            let word = match.titleWords.count == 1 ? match.titleWords[0] : ""
            let subject = !word.isEmpty ? word.prefix(1).uppercased() + word.dropFirst()
                : match.calendarTitles.count == 1 ? match.calendarTitles[0] : ""
            return (subject.isEmpty ? "Event" : "\(subject) event") + (started ? " started" : " ended")
        case .time(let window):
            return "\(RecordingRuleWording.span(window, locale: locale)) " + (started ? "started" : "ended")
        case .focus(let focus): return "\(focus.name.isEmpty ? "Focus" : focus.name) turned " + (started ? "on" : "off")
        case .carPlay: return started ? "CarPlay connected" : "CarPlay disconnected"
        case .bluetooth(let device): return "\(device ?? "Bluetooth") " + (started ? "connected" : "disconnected")
        case .charging: return started ? "Charging started" : "Charging stopped"
        case .pendantCharging: return started ? "Pendant placed on charger" : "Pendant lifted off charger"
        case .pendantConnected: return started ? "Pendant connected" : "Pendant disconnected"
        case .phoneBattery(let below): return started ? "Battery below \(below)%" : "Battery back above \(below)%"
        case .pendantBattery(let below): return started ? "Pendant battery below \(below)%" : "Pendant battery back above \(below)%"
        case .recapWritten: return "Recap written"
        }
    }
}
