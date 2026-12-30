import Foundation

/// One reminder as Recap reads it from EventKit: only what matching and done-sync need.
struct ReminderSnapshot: Equatable, Sendable {
    let id: String
    let title: String
    let due: Date?
    let isCompleted: Bool
}

/// CTXI1: decides whether a follow-up is already a reminder the owner has. Pure, so it is tested
/// without EventKit.
enum ReminderMatcher {
    static let stopWords: Set<String> = ["a", "an", "the", "to"]
    static let threshold = 0.8

    /// Lowercased, punctuation and whitespace collapsed to single spaces.
    static func normalize(_ title: String) -> String {
        tokens(of: title, dropStopWords: false).joined(separator: " ")
    }
    static func tokens(of title: String, dropStopWords: Bool) -> [String] {
        let letters: [Character] = title.lowercased().unicodeScalars.map { scalar in
            CharacterSet.alphanumerics.contains(scalar) ? Character(scalar) : " "
        }
        let split = String(letters).split(separator: " ").map { String($0) }
        return dropStopWords ? split.filter { !stopWords.contains($0) } : split
    }
    /// Jaccard overlap of the word sets, ignoring stop words. 0 when either side has no words.
    static func overlap(_ first: String, _ second: String) -> Double {
        let a = Set(tokens(of: first, dropStopWords: true)), b = Set(tokens(of: second, dropStopWords: true))
        guard !a.isEmpty, !b.isEmpty else { return 0 }
        return Double(a.intersection(b).count) / Double(a.union(b).count)
    }
    static func isMatch(title: String, due: Date?, candidate: ReminderSnapshot, calendar: Calendar = .current) -> Bool {
        guard !candidate.isCompleted else { return false }
        // When both have a due date, they must fall on the same day; a different day is a different job.
        if let due, let other = candidate.due, !calendar.isDate(due, inSameDayAs: other) { return false }
        let wanted = normalize(title)
        guard !wanted.isEmpty else { return false }
        return wanted == normalize(candidate.title) || overlap(title, candidate.title) >= threshold
    }
    /// The best close match: an exact title wins over a fuzzy one.
    static func match(title: String, due: Date?, in candidates: [ReminderSnapshot], calendar: Calendar = .current) -> ReminderSnapshot? {
        let matches = candidates.filter { isMatch(title: title, due: due, candidate: $0, calendar: calendar) }
        let wanted = normalize(title)
        return matches.first { normalize($0.title) == wanted } ?? matches.first
    }
    /// A follow-up's stored due day ("yyyy-MM-dd", or empty) as a date in `calendar`.
    static func dueDate(_ text: String, calendar: Calendar = .current) -> Date? {
        guard !text.isEmpty else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = calendar.timeZone; formatter.dateFormat = "yyyy-MM-dd"; formatter.isLenient = false
        return formatter.date(from: text)
    }
}
