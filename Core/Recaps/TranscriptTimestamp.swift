import Foundation

/// Transcript chunks already carry start + offset as an absolute instant. Keep scrubber durations separate.
enum TranscriptTimestamp {
    private static let formatters: NSCache<NSString, DateFormatter> = {
        let cache = NSCache<NSString, DateFormatter>(); cache.countLimit = 32; return cache
    }()
    private static let localeChanges = NotificationCenter.default.addObserver(
        forName: NSLocale.currentLocaleDidChangeNotification, object: nil, queue: nil) { _ in
            formatters.removeAllObjects()
        }
    static func clock(_ date: Date, timeZone: TimeZone = .current, locale: Locale = .current) -> String {
        _ = localeChanges
        let key = (locale.identifier + "\u{1f}" + timeZone.identifier) as NSString
        if let formatter = formatters.object(forKey: key) { return formatter.string(from: date) }
        let formatter = DateFormatter()
        formatter.locale = locale; formatter.timeZone = timeZone
        formatter.dateStyle = .none; formatter.timeStyle = .short
        formatters.setObject(formatter, forKey: key)
        return formatter.string(from: date)
    }

    static func label(for line: TranscriptChunk, in conversation: RecapConversation,
                      timeZone: TimeZone = .current, locale: Locale = .current) -> String? {
        guard !conversation.estimated else { return nil }
        if !conversation.timeKnown {
            let seconds = max(0, Int(line.start - conversation.start.timeIntervalSince1970))
            return seconds >= 3600
                ? String(format: "%d:%02d:%02d", seconds / 3600, seconds % 3600 / 60, seconds % 60)
                : String(format: "%d:%02d", seconds / 60, seconds % 60)
        }
        return clock(Date(timeIntervalSince1970: line.start), timeZone: timeZone, locale: locale)
    }
}
