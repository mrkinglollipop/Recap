import SwiftUI
import UIKit

/// PAUSE1: the pause choices the Pendant sheet and the pendant button's menu offer, and the words for their end
/// times. Pure values over a passed-in clock, calendar and locale, so the wording is testable across midnight.
enum PauseChoices {
    /// The one-tap lengths. "Until I resume" is its own row.
    static let lengths: [CapturePauseLength] = [.fifteenMinutes, .oneHour, .fourHours]
    /// A shortcut closer than this is left out: pausing for a few minutes is what 15 min is for.
    static let minimumLead: TimeInterval = 10 * 60

    static func shortTitle(_ length: CapturePauseLength) -> String {
        switch length {
        case .fifteenMinutes: return "15 min"
        case .oneHour: return "1 hour"
        case .fourHours: return "4 hours"
        case .untilResume: return "Until I resume"
        }
    }
    static func menuTitle(_ length: CapturePauseLength) -> String {
        switch length {
        case .fifteenMinutes: return "For 15 Minutes"
        case .oneHour: return "For 1 Hour"
        case .fourHours: return "For 4 Hours"
        case .untilResume: return "Until I Resume"
        }
    }
    static func end(of length: CapturePauseLength, from now: Date) -> Date? {
        length.milliseconds.map { now.addingTimeInterval(Double($0) / 1000) }
    }
    /// "until 3:00" under a length button: the clock time in the locale's hour cycle, without AM/PM.
    static func lengthEndLine(_ length: CapturePauseLength, now: Date, calendar: Calendar = .current, locale: Locale = .current) -> String? {
        guard let end = end(of: length, from: now) else { return nil }
        // The locale's own pattern with its AM/PM marker (and the space next to it) taken out: "h:mm a" → "h:mm".
        let pattern = DateFormatter.dateFormat(fromTemplate: "jmm", options: 0, locale: locale) ?? "h:mm a"
        let formatter = DateFormatter(); formatter.locale = locale; formatter.calendar = calendar; formatter.timeZone = calendar.timeZone
        formatter.dateFormat = pattern.replacingOccurrences(of: "a", with: "").trimmingCharacters(in: .whitespaces)
        return "until " + formatter.string(from: end)
    }

    // MARK: Until…

    struct Shortcut: Equatable, Identifiable {
        let title: String
        let date: Date
        var id: Date { date }
    }
    /// The next whole hour, 5:00 PM, Tonight 9:00 PM and the next 8:00 AM, in time order, without any that are past,
    /// less than ten minutes away, or the same time as one already listed.
    static func shortcuts(now: Date, calendar: Calendar = .current, locale: Locale = .current) -> [Shortcut] {
        var found: [Shortcut] = []
        func add(_ date: Date?, _ title: (Date) -> String) {
            guard let date, date.timeIntervalSince(now) >= minimumLead, !found.contains(where: { $0.date == date }) else { return }
            found.append(Shortcut(title: title(date), date: date))
        }
        let plain = { (date: Date) in capitalizedFirst(clock(date, now: now, calendar: calendar, locale: locale)) }
        add(calendar.nextDate(after: now, matching: DateComponents(minute: 0, second: 0), matchingPolicy: .nextTime), plain)
        add(today(17, now: now, calendar: calendar), plain)
        add(today(21, now: now, calendar: calendar)) { "Tonight, " + time($0, calendar: calendar, locale: locale) }
        add(calendar.nextDate(after: now, matching: DateComponents(hour: 8, minute: 0, second: 0), matchingPolicy: .nextTime), plain)
        return found.sorted { $0.date < $1.date }
    }
    /// The wheel picks a time of day; a time not after now means that time tomorrow.
    static func resolve(_ picked: Date, now: Date, calendar: Calendar = .current) -> Date {
        let parts = calendar.dateComponents([.hour, .minute], from: picked)
        guard let today = calendar.date(bySettingHour: parts.hour ?? 0, minute: parts.minute ?? 0, second: 0, of: now) else { return picked }
        if today > now { return today }
        return calendar.date(byAdding: .day, value: 1, to: today) ?? today.addingTimeInterval(86_400)
    }
    /// Where the wheel starts: the current end when changing it, otherwise an hour from now on a five-minute step.
    static func initialPick(now: Date, current deadline: Date?) -> Date {
        if let deadline, deadline > now { return deadline }
        let step: TimeInterval = 300
        return Date(timeIntervalSinceReferenceDate: (now.addingTimeInterval(3600).timeIntervalSinceReferenceDate / step).rounded(.up) * step)
    }

    // MARK: Words

    /// "5:00 PM" today, "tomorrow, 8:00 AM" tomorrow, "Tue 8:00 AM" further out.
    static func clock(_ date: Date, now: Date, calendar: Calendar = .current, locale: Locale = .current) -> String {
        if calendar.isDate(date, inSameDayAs: now) { return time(date, calendar: calendar, locale: locale) }
        if let tomorrow = calendar.date(byAdding: .day, value: 1, to: now), calendar.isDate(date, inSameDayAs: tomorrow) {
            return "tomorrow, " + time(date, calendar: calendar, locale: locale)
        }
        return format(date, template: "EEEjmm", calendar: calendar, locale: locale)
    }
    /// "2 h 15 min" (`short`) or "2 hours 15 minutes", rounded up to the minute so it never reads 0 before the end.
    static func remaining(from now: Date, to end: Date, short: Bool) -> String {
        let minutes = max(0, Int((end.timeIntervalSince(now) / 60).rounded(.up)))
        let hours = minutes / 60, rest = minutes % 60
        var parts: [String] = []
        if hours > 0 { parts.append(short ? "\(hours) h" : "\(hours) \(hours == 1 ? "hour" : "hours")") }
        if rest > 0 || hours == 0 { parts.append(short ? "\(rest) min" : "\(rest) \(rest == 1 ? "minute" : "minutes")") }
        return parts.joined(separator: " ")
    }
    static func time(_ date: Date, calendar: Calendar = .current, locale: Locale = .current) -> String {
        format(date, template: "jmm", calendar: calendar, locale: locale)
    }
    static func capitalizedFirst(_ text: String) -> String { text.prefix(1).uppercased() + text.dropFirst() }

    private static func format(_ date: Date, template: String, calendar: Calendar, locale: Locale) -> String {
        let formatter = DateFormatter(); formatter.locale = locale; formatter.calendar = calendar; formatter.timeZone = calendar.timeZone
        formatter.setLocalizedDateFormatFromTemplate(template)
        return formatter.string(from: date)
    }
    private static func today(_ hour: Int, now: Date, calendar: Calendar) -> Date? {
        calendar.date(bySettingHour: hour, minute: 0, second: 0, of: now)
    }
}

/// A time-of-day wheel in five-minute steps. SwiftUI's `DatePicker` has no minute interval, so this is UIKit's.
struct FiveMinuteTimeWheel: UIViewRepresentable {
    @Binding var date: Date
    func makeUIView(context: Context) -> UIDatePicker {
        let picker = UIDatePicker()
        picker.datePickerMode = .time
        picker.preferredDatePickerStyle = .wheels
        picker.minuteInterval = 5
        picker.date = date
        picker.addTarget(context.coordinator, action: #selector(Coordinator.changed(_:)), for: .valueChanged)
        picker.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return picker
    }
    func updateUIView(_ picker: UIDatePicker, context: Context) {
        context.coordinator.date = $date
        if abs(picker.date.timeIntervalSince(date)) >= 60 { picker.setDate(date, animated: true) }
    }
    func makeCoordinator() -> Coordinator { Coordinator(date: $date) }
    final class Coordinator: NSObject {
        var date: Binding<Date>
        init(date: Binding<Date>) { self.date = date }
        @objc func changed(_ picker: UIDatePicker) { date.wrappedValue = picker.date }
    }
}

/// PAUSE1: what a pause choice asks the session to do.
enum PendantPauseRequest: Equatable {
    /// Pause now for one of the lengths (`.untilResume`: no end).
    case length(CapturePauseLength)
    /// Pause now until this time.
    case until(Date)
    /// Move the open pause's end to this time, or drop it (until resumed) when nil.
    case changeEnd(Date?)
}

extension CaptureSession {
    /// Every pause choice goes through the same persisted pause path as Pause, Siri and the pendant button.
    @discardableResult
    func perform(_ request: PendantPauseRequest) -> Bool {
        switch request {
        case .length(let length): return pause(source: .app, length: length)
        case .until(let date): return pause(source: .app, until: Self.milliseconds(date))
        case .changeEnd(let date): return changePauseEnd(to: date.map(Self.milliseconds))
        }
    }
    static func milliseconds(_ date: Date) -> UInt64 { UInt64(max(0, date.timeIntervalSince1970 * 1000)) }
}

/// PAUSE1: the pendant button's press-and-hold menu. Nil when there is nothing to pause or resume.
struct PendantQuickMenu: Equatable {
    enum Item: Hashable {
        case length(CapturePauseLength)
        /// Opens the sheet on the Until… picker.
        case until
        case resumeNow
        /// Opens the sheet on the picker, starting at the current end.
        case changeEnd
        /// While paused: keep the pause but drop its end.
        case clearEnd
    }
    let header: String
    let items: [Item]

    static func make(pause: CapturePauseStatus?, connected: Bool, paired: Bool, now: Date,
                     calendar: Calendar = .current, locale: Locale = .current) -> PendantQuickMenu? {
        switch pause {
        case nil: return nil
        case .recording?:
            guard paired, connected else { return nil }
            return PendantQuickMenu(header: "Pause recording", items: PauseChoices.lengths.map(Item.length) + [.until, .length(.untilResume)])
        case .pausedUntilResumed?:
            return PendantQuickMenu(header: "Paused until you resume", items: [.resumeNow, .changeEnd])
        case .pausedUntil(let deadline)?:
            let end = Date(timeIntervalSince1970: Double(deadline) / 1000)
            return PendantQuickMenu(header: "Paused until " + PauseChoices.clock(end, now: now, calendar: calendar, locale: locale),
                                    items: [.resumeNow, .changeEnd, .clearEnd])
        }
    }
    static func title(_ item: Item) -> String {
        switch item {
        case .length(let length): return PauseChoices.menuTitle(length)
        case .until: return "Until…"
        case .resumeNow: return "Resume Now"
        case .changeEnd: return "Change End Time…"
        case .clearEnd: return "Until I Resume"
        }
    }
    static func symbol(_ item: Item) -> String {
        switch item {
        case .length, .clearEnd: return "pause.fill"
        case .until, .changeEnd: return "clock"
        case .resumeNow: return "play.fill"
        }
    }
}
