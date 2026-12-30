import Foundation

/// The on-device fallback's due dates, checked in Swift. A model's due date is kept only when
/// the lines its item cites say date words that can mean that day, resolved against the
/// CONVERSATION date the model was given.
///
/// The reading is deliberately generous: it lists every day the words can mean ("next Friday" is
/// the coming Friday or the one after, "next week" any of the following fourteen days), because it
/// only decides whether to keep the model's date, never writes one. What it removes is a date with
/// no date words behind it, and a due date before the conversation. English words only, as the
/// device prompt is English.
enum LocalSaidDates {
    private static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return calendar
    }()
    private static let secondsPerDay = 86_400

    /// Days since 1970-01-01 for a calendar date, or nil for an impossible one (2026-02-30).
    static func dayNumber(year: Int, month: Int, day: Int) -> Int? {
        guard let date = calendar.date(from: DateComponents(year: year, month: month, day: day)) else { return nil }
        let back = calendar.dateComponents([.year, .month, .day], from: date)
        guard back.year == year, back.month == month, back.day == day else { return nil }
        return Int(date.timeIntervalSince1970) / secondsPerDay
    }
    private static func components(_ number: Int) -> DateComponents {
        calendar.dateComponents([.year, .month, .day, .weekday], from: Date(timeIntervalSince1970: TimeInterval(number * secondsPerDay)))
    }
    /// "YYYY-MM-DD" as a day number; nil for anything else.
    static func dayNumber(_ text: String) -> Int? {
        let parts = text.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0].count == 4, parts[1].count == 2, parts[2].count == 2,
              let year = Int(parts[0]), let month = Int(parts[1]), let day = Int(parts[2]) else { return nil }
        return dayNumber(year: year, month: month, day: day)
    }

    /// The CONVERSATION date of a device header ("CONVERSATION Tue 2030-01-01 10:00-10:15").
    static func conversationDay(_ header: String) -> Int? {
        guard header.hasPrefix("CONVERSATION "),
              let range = header.range(of: "[0-9]{4}-[0-9]{2}-[0-9]{2}", options: .regularExpression) else { return nil }
        return dayNumber(String(header[range]))
    }

    /// Keeps `dueDate` (already a valid YYYY-MM-DD, or empty) only when the cited lines say date
    /// words that can mean it, said on `day`. With no conversation date nothing can be checked, so
    /// the date is dropped.
    static func kept(_ dueDate: String, cited: [String], on day: Int?) -> String {
        guard let day, let due = dayNumber(dueDate), due >= day else { return "" }
        return cited.contains { days(in: $0, on: day).contains { $0.contains(due) } } ? dueDate : ""
    }

    // MARK: - Reading date words

    private static let weekdays = ["sunday": 1, "monday": 2, "tuesday": 3, "wednesday": 4, "thursday": 5, "friday": 6, "saturday": 7,
                                   "tues": 3, "weds": 4, "thurs": 5]
    /// Full month names stand alone ("in December"); short ones only next to a day number, since
    /// "may", "mar" and "jan" are also ordinary words.
    private static let months = ["january": 1, "february": 2, "march": 3, "april": 4, "may": 5, "june": 6, "july": 7, "august": 8,
                                 "september": 9, "october": 10, "november": 11, "december": 12]
    private static let shortMonths = ["jan": 1, "feb": 2, "mar": 3, "apr": 4, "jun": 6, "jul": 7, "aug": 8, "sep": 9, "sept": 9,
                                      "oct": 10, "nov": 11, "dec": 12]
    private static let numberWords = ["a": 1, "an": 1, "one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "six": 6, "seven": 7,
                                      "eight": 8, "nine": 9, "ten": 10, "eleven": 11, "twelve": 12, "thirteen": 13, "fourteen": 14,
                                      "fifteen": 15, "sixteen": 16, "seventeen": 17, "eighteen": 18, "nineteen": 19, "twenty": 20,
                                      "thirty": 30, "forty": 40, "fifty": 50, "sixty": 60, "ninety": 90]
    private static let sameDay: Set<String> = ["today", "tonight", "noon", "eod", "morning", "afternoon", "evening", "later"]

    /// Every day (as ranges of day numbers, none before `day`) the date words in `text` can mean.
    static func days(in text: String, on day: Int) -> [ClosedRange<Int>] {
        let words = text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
        var found: [ClosedRange<Int>] = hasClockTime(text) ? [day...day] : []
        for index in words.indices {
            found += relative(words, index, on: day) + named(words, index, on: day) + amount(words, index, on: day)
        }
        found += numeric(text, on: day)
        return found.compactMap { range in range.upperBound < day ? nil : max(range.lowerBound, day)...range.upperBound }
    }

    /// Clock forms whose punctuation is lost by word tokenization: "5 p.m.", "17:00" and
    /// numeric or word-number "o'clock" expressions.
    private static func hasClockTime(_ text: String) -> Bool {
        let patterns = [
            #"\b(?:[1-9]|1[0-2])(?::[0-5][0-9])?\s*[ap]\.m\.(?=$|[^A-Za-z])"#,
            #"\b(?:[01]?[0-9]|2[0-3]):[0-5][0-9]\b"#,
            #"\b(?:[1-9]|1[0-2]|one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve)\s+o['’]?clock\b"#,
        ]
        return patterns.contains { text.range(of: $0, options: [.regularExpression, .caseInsensitive]) != nil }
    }

    private static func word(_ words: [String], _ index: Int) -> String { words.indices.contains(index) ? words[index] : "" }

    /// Today, tomorrow, a clock time, weekdays and the weekend, this or next week and month.
    private static func relative(_ words: [String], _ index: Int, on day: Int) -> [ClosedRange<Int>] {
        let current = words[index], previous = word(words, index - 1), next = word(words, index + 1)
        if previous == "last" || next == "ago" { return [] }
        if sameDay.contains(current) || current.range(of: "^[0-9]{1,2}(am|pm)$", options: .regularExpression) != nil
            || (["am", "pm"].contains(current) && Int(previous) != nil) || (current == "midnight") {
            return [day...(current == "midnight" ? day + 1 : day)]
        }
        if current == "tomorrow" { return previous == "after" ? [day + 1...day + 2] : [day + 1...day + 1] }
        if let weekday = weekdays[current] {
            // This one, the coming one, or the one after ("next Friday" means either).
            return (0...14).filter { components(day + $0).weekday == weekday }.map { day + $0...day + $0 }
        }
        if current == "weekend" || current == "weekends" {
            return (0...14).filter { [1, 7].contains(components(day + $0).weekday) }.map { day + $0...day + $0 }
        }
        if current == "week" { return [day...day + 14] }
        if current == "month" { return month(day, ahead: previous == "next" ? 1 : 0, through: 1) }
        if current == "year", ["this", "the", "next"].contains(previous) {
            let year = components(day).year ?? 0
            return dayNumber(year: year + (previous == "next" ? 2 : 1), month: 1, day: 1).map { [day...$0 - 1] } ?? []
        }
        return []
    }

    /// The whole of a calendar month `ahead` months after `day`'s, through `through` more months.
    private static func month(_ day: Int, ahead: Int, through: Int) -> [ClosedRange<Int>] {
        let now = components(day)
        guard let year = now.year, let month = now.month else { return [] }
        let first = (year * 12 + month - 1) + ahead, last = first + through
        guard let start = dayNumber(year: first / 12, month: first % 12 + 1, day: 1),
              let end = dayNumber(year: (last + 1) / 12, month: (last + 1) % 12 + 1, day: 1) else { return [] }
        return [start...end - 1]
    }

    private static func dayOfMonth(_ word: String) -> Int? {
        guard let match = word.range(of: "^[0-9]{1,2}(st|nd|rd|th)?$", options: .regularExpression), match == word.startIndex..<word.endIndex,
              let value = Int(word.prefix { $0.isNumber }), (1...31).contains(value) else { return nil }
        return value
    }

    /// A month name with or without a day ("December 5th", "5 Dec 2026", "the 5th of December",
    /// "in March"), or an ordinal day alone ("by the 15th").
    private static func named(_ words: [String], _ index: Int, on day: Int) -> [ClosedRange<Int>] {
        let current = words[index]
        let now = components(day)
        guard let thisYear = now.year, let thisMonth = now.month, let today = now.day else { return [] }
        func next(_ month: Int, _ date: Int, year: Int?) -> [ClosedRange<Int>] {
            let resolved = year ?? ((month, date) < (thisMonth, today) ? thisYear + 1 : thisYear)
            return dayNumber(year: resolved, month: month, day: date).map { [$0...$0] } ?? []
        }
        if let month = months[current] ?? shortMonths[current] {
            let after = dayOfMonth(word(words, index + 1))
            let before = dayOfMonth(word(words, index - 1)) ?? (word(words, index - 1) == "of" ? dayOfMonth(word(words, index - 2)) : nil)
            if let date = after ?? before {
                let yearWord = word(words, after == nil ? index + 1 : index + 2)
                let year = yearWord.count == 4 ? Int(yearWord) : nil
                return next(month, date, year: year)
            }
            guard months[current] != nil, current != "may" else { return [] }
            let ahead = month >= thisMonth ? month - thisMonth : month + 12 - thisMonth
            return self.month(day, ahead: ahead, through: 0)
        }
        // An ordinal on its own ("the 15th"), not one that belongs to a month name.
        if current.range(of: "^[0-9]{1,2}(st|nd|rd|th)$", options: .regularExpression) != nil, let date = dayOfMonth(current) {
            let neighbours = [word(words, index - 1), word(words, index + 1), word(words, index + 2)]
            guard !neighbours.contains(where: { months[$0] != nil || shortMonths[$0] != nil }) else { return [] }
            let month = date < today ? thisMonth % 12 + 1 : thisMonth
            return dayNumber(year: date < today && thisMonth == 12 ? thisYear + 1 : thisYear, month: month, day: date).map { [$0...$0] } ?? []
        }
        return []
    }

    /// "in thirty minutes", "in an hour", "in three days", "a couple of days", or "within a month".
    private static func amount(_ words: [String], _ index: Int, on day: Int) -> [ClosedRange<Int>] {
        let unit: Int
        switch words[index] {
        case "minute", "minutes": unit = -60 * 24
        case "hour", "hours": unit = -24
        case "day", "days": unit = 1
        case "week", "weeks": unit = 7
        case "month", "months": unit = 0
        default: return []
        }
        guard word(words, index + 1) != "ago" else { return [] }
        let previous = word(words, index - 1)
        let count: ClosedRange<Int>
        if let value = Int(previous) ?? numberWords[previous] { count = value...value }
        else if previous == "few" { count = 2...5 }
        else if previous == "of", word(words, index - 2) == "couple" { count = 2...3 }
        else { return [] }
        if unit == 0 {
            return count.compactMap { calendarMonth(day, ahead: $0).map { $0...$0 } }
        }
        if unit < 0 {
            let unitsPerDay = -unit
            // The header supplies a conversation day but not a dependable instant. Keep every
            // calendar day the elapsed amount can reach from some time on that day.
            return [day + count.lowerBound / unitsPerDay...day + (count.upperBound + unitsPerDay - 1) / unitsPerDay]
        }
        return [day + count.lowerBound * unit...day + count.upperBound * unit]
    }

    /// The same calendar day `ahead` months later, clamped to the target month's last day.
    private static func calendarMonth(_ day: Int, ahead: Int) -> Int? {
        let now = components(day)
        guard let year = now.year, let month = now.month, let date = now.day else { return nil }
        let target = year * 12 + month - 1 + ahead
        let targetYear = target / 12, targetMonth = target % 12 + 1
        guard let nextMonth = dayNumber(year: (target + 1) / 12, month: (target + 1) % 12 + 1, day: 1),
              let lastDay = components(nextMonth - 1).day else { return nil }
        return dayNumber(year: targetYear, month: targetMonth, day: min(date, lastDay))
    }

    /// "2026-12-05", and "12/5" or "12/5/26" read both month-first and day-first.
    private static func numeric(_ text: String, on day: Int) -> [ClosedRange<Int>] {
        var found: [ClosedRange<Int>] = []
        let now = components(day)
        guard let thisYear = now.year else { return [] }
        var searched = text.startIndex
        while let range = text.range(of: "[0-9]{4}-[0-9]{2}-[0-9]{2}", options: .regularExpression, range: searched..<text.endIndex) {
            if let number = dayNumber(String(text[range])) { found.append(number...number) }
            searched = range.upperBound
        }
        searched = text.startIndex
        while let range = text.range(of: "[0-9]{1,2}/[0-9]{1,2}(/[0-9]{2,4})?", options: .regularExpression, range: searched..<text.endIndex) {
            let parts = text[range].split(separator: "/").compactMap { Int($0) }
            searched = range.upperBound
            guard parts.count >= 2 else { continue }
            let years = parts.count == 3 ? [parts[2] < 100 ? 2000 + parts[2] : parts[2]] : [thisYear, thisYear + 1]
            for year in years {
                for (month, date) in [(parts[0], parts[1]), (parts[1], parts[0])] {
                    if let number = dayNumber(year: year, month: month, day: date) { found.append(number...number) }
                }
            }
        }
        return found
    }
}
