import Foundation
import CryptoKit

/// No source URL or filename is ever persisted. The scoped URL lives only in the picker session.
struct ImportTimeEvidence: Equatable {
    let start: Date
    let source: String
    var label: String {
        switch source {
        case "front_matter": return "From the transcript’s date."
        case "metadata": return "From the recording's date."
        case "file_created": return "From the file's creation date."
        case "file_modified": return "From when the file was last changed, minus its length."
        default: return "You chose this time."
        }
    }
    static var earliest: Date { floor(calendar: .current) }
    static func floor(calendar: Calendar) -> Date {
        calendar.date(from: DateComponents(year: 2001, month: 1, day: 1))!
    }
    static func candidate(metadata: Date?, metadataHasTime: Bool, created: Date?, modified: Date?, duration: TimeInterval, now: Date) -> Self? {
        var candidates: [(Date?, String)] = [(metadataHasTime ? metadata : nil, "metadata")]
        if !(created != nil && modified != nil && abs(created!.timeIntervalSince(modified!)) <= 5) {
            candidates += [(created, "file_created"), (modified?.addingTimeInterval(-duration), "file_modified")]
        }
        return candidates.compactMap { date, source -> Self? in
            guard let date, date >= earliest, date.addingTimeInterval(duration) <= now else { return nil }
            return Self(start: date, source: source)
        }.first
    }
    static func neededBytes(duration: TimeInterval) -> Int64 {
        let value = ceil(max(0, duration) * 5_250 * 1.1) + 2_000_000_000
        return value.isFinite && value < Double(Int64.max) ? Int64(value) : Int64.max
    }
    static func spaceMessage(duration: TimeInterval, available: Int64) -> String? {
        let needed = neededBytes(duration: duration)
        guard available < needed else { return nil }
        let format: (Int64) -> String = { String(format: "%.1f GB", Double($0) / 1_000_000_000) }
        return "Not enough space: this needs \(format(needed)), and \(format(available)) is free."
    }
}

enum OutsideImportError: LocalizedError {
    /// Only approved, fixed copy can reach a view; system descriptions may contain source names.
    static func failureText(_ error: Error) -> String {
        let mapped = failureReason(error)
        switch mapped {
        case .unreadable, .changed, .unavailable:
            return mapped.errorDescription! + " Nothing was added."
        default: return mapped.errorDescription!
        }
    }

    static func failureReason(_ error: Error) -> OutsideImportError {
        if let known = error as? OutsideImportError { return known }
        var current: NSError? = error as NSError
        var visited = Set<ObjectIdentifier>()
        var missing = false
        // Coordination can wrap the download failure in a generic read error.
        while let cocoa = current, visited.insert(ObjectIdentifier(cocoa)).inserted {
            if cocoa.domain == NSCocoaErrorDomain {
                if (NSUbiquitousFileErrorMinimum...NSUbiquitousFileErrorMaximum).contains(cocoa.code) { return .unavailable }
                if [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(cocoa.code) { missing = true }
            }
            current = cocoa.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return missing ? .changed : .unreadable
    }

    case unreadable, unavailable, protected, noAudio, empty, changed, future, space(String), busy, cancelled
    var errorDescription: String? {
        switch self {
        case .unavailable: return "This file isn't on this iPhone yet."
        case .protected: return "This recording is protected and can't be added."
        case .noAudio: return "This file has no audio track."
        case .empty: return "This recording has no audio."
        case .future: return "The end of this recording is in the future."
        case .space(let message): return message
        case .busy: return "You can add another when this one finishes."
        case .cancelled: return "Didn't finish. Nothing was added."
        default: return "Recap couldn't open that file."
        }
    }
}

/// Injection seams count scope ownership and all three coordinated reads in T38.
final class OutsideFileAccess {
    private let startAccess: (URL) -> Bool
    private let stopAccess: (URL) -> Void
    private let readAccess: (URL, () throws -> Void) throws -> Void
    init(start: @escaping (URL) -> Bool = { $0.startAccessingSecurityScopedResource() },
         stop: @escaping (URL) -> Void = { $0.stopAccessingSecurityScopedResource() },
         coordinate: @escaping (URL, () throws -> Void) throws -> Void = { url, body in
             var error: NSError?, result: Result<Void, Error>!
             NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &error) { _ in
                 result = Result { try body() }
             }
             if let error { throw error }
             guard let result else { throw OutsideImportError.unavailable }
             try result.get()
         }) {
        startAccess = start; stopAccess = stop; readAccess = coordinate
    }
    func session(_ url: URL, cleanup: (() -> Void)? = nil) -> OutsideFileSession { OutsideFileSession(url: url, access: self, started: startAccess(url), cleanup: cleanup) }
    fileprivate func stop(_ url: URL) { stopAccess(url) }
    func read<T>(_ url: URL, _ body: () throws -> T) throws -> T {
        var result: Result<T, Error>!
        try readAccess(url) { result = Result { try body() } }
        return try result.get()
    }
}
final class OutsideFileSession {
    let url: URL
    let access: OutsideFileAccess
    private var started: Bool
    private let lock = NSRecursiveLock()
    private var readers = 0
    private var closing = false
    private var cleanup: (() -> Void)?
    init(url: URL, access: OutsideFileAccess, started: Bool, cleanup: (() -> Void)? = nil) { self.url = url; self.access = access; self.started = started; self.cleanup = cleanup }
    private func finishIfClosed() {
        guard closing && readers == 0 else { return }
        if started { started = false; access.stop(url) }
        let release = cleanup; cleanup = nil; release?()
    }
    func close() {
        lock.lock(); defer { lock.unlock() }
        closing = true
        finishIfClosed()
    }
    func read<T>(_ body: () throws -> T) throws -> T {
        lock.lock()
        guard !closing else { lock.unlock(); throw OutsideImportError.cancelled }
        readers += 1; lock.unlock()
        defer { lock.lock(); readers -= 1; finishIfClosed(); lock.unlock() }
        return try access.read(url, body)
    }
    deinit { close() }
    func hash(cancelled: () -> Bool = { false }) throws -> String {
        try read {
            let handle = try FileHandle(forReadingFrom: url); defer { try? handle.close() }
            var hash = SHA256()
            while let data = try handle.read(upToCount: 1_048_576), !data.isEmpty {
                if cancelled() { throw OutsideImportError.cancelled }; hash.update(data: data)
            }
            return hash.finalize().map { String(format: "%02x", $0) }.joined()
        }
    }
}

/// Use short date headings in the owner's locale and time zone.
enum ImportDateText {
    static func day(_ date: Date, now: Date = .now, calendar: Calendar = .current, locale: Locale = .current) -> String {
        if calendar.isDate(date, inSameDayAs: now) { return "Today" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: yesterday) { return "Yesterday" }
        let formatter = DateFormatter(); formatter.calendar = calendar; formatter.timeZone = calendar.timeZone; formatter.locale = locale
        formatter.setLocalizedDateFormatFromTemplate(calendar.component(.year, from: date) == calendar.component(.year, from: now) ? "MMMd" : "yMMMd")
        return formatter.string(from: date)
    }
    static func heading(_ date: Date, now: Date = .now, calendar: Calendar = .current, locale: Locale = .current) -> String {
        let formatter = DateFormatter(); formatter.calendar = calendar; formatter.timeZone = calendar.timeZone; formatter.locale = locale
        formatter.dateStyle = .none; formatter.timeStyle = .short
        return day(date, now: now, calendar: calendar, locale: locale) + ", " + formatter.string(from: date)
    }
    static func range(start: Date, duration: TimeInterval) -> String {
        let end = start.addingTimeInterval(duration)
        let formatter = DateFormatter(); formatter.timeStyle = .short; formatter.dateStyle = .none
        var first = formatter.string(from: start)
        let last = formatter.string(from: end)
        // Elide only a shared trailing day period (2:10 to 3:04 PM); 24-hour locales stay intact.
        for period in [formatter.amSymbol, formatter.pmSymbol].compactMap({ $0 }) where !period.isEmpty {
            if first.hasSuffix(period), last.hasSuffix(period) {
                first = String(first.dropLast(period.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                break
            }
        }
        let day = day(start)
        if Calendar.current.isDate(start, inSameDayAs: end) { return "\(day), \(first) to \(last)" }
        return heading(start) + " to " + heading(end)
    }
}
