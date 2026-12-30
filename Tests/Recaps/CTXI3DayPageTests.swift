import XCTest
@testable import Recap

/// CTXI3: the day page's wake and sleep rows, and the switch deciding whether Health is read.
final class CTXI3DayPageTests: XCTestCase {
    private let zone = TimeZone(identifier: "America/New_York")!
    private let locale = Locale(identifier: "en_US")
    private let line = DayPageContent.Line(text: "Poured the footings", moment: nil)
    private var content: DayPageContent {
        DayPageContent(title: "Wednesday", meta: "Nov 18 · 3 conversations", paragraph: "A long day on site.",
                       sections: [DayPageContent.Section(title: "Work", lines: [line])])
    }

    private func time(_ hour: Int, _ minute: Int, dayOffset: Int = 0) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let midnight = calendar.date(byAdding: .day, value: dayOffset, to: RollupScopes.date("2026-11-18", timeZone: zone)!)!
        return calendar.date(bySettingHour: hour, minute: minute, second: 0, of: midnight)!
    }

    /// The switch decides through the loading path: on, Health's night becomes the page's wake row; turned off
    /// again, the next load reads nothing from Health and returns no sleep, so the page drops the rows it had.
    func testTurningTheSwitchOffStopsReadingHealthAndClearsTheRows() async throws {
        let settings = try AccountSettings(database: RecapDatabase(path: ":memory:"))
        let reads = ReadCounter()
        let night = [SleepWindow.Sample(start: time(23, 40, dayOffset: -1), end: time(7, 12), stage: .asleepCore)]
        let source = HealthSleepSource(available: true) { _ in reads.add(); return night }
        let noon = time(12, 0)

        settings.set(true, forKey: SleepPreferences.enabledKey)
        let on = await source.day("2026-11-18", settings: settings, timeZone: zone, now: noon)
        XCTAssertEqual(on?.wake, time(7, 12))
        XCTAssertEqual(reads.count, 1)
        XCTAssertEqual(kinds(DayPageElement.elements(content, sleep: on, timeZone: zone, locale: locale)), [.up])

        settings.set(false, forKey: SleepPreferences.enabledKey)
        let off = await source.day("2026-11-18", settings: settings, timeZone: zone, now: noon)
        XCTAssertNil(off)
        XCTAssertEqual(reads.count, 1, "with the switch off Health is not read")
        XCTAssertEqual(kinds(DayPageElement.elements(content, sleep: off, timeZone: zone, locale: locale)), [])
    }

    /// The stat line's items, if the page has one.
    private func kinds(_ elements: [DayPageElement]) -> [DayStatLine.Kind] {
        for element in elements { if case .stats(let line) = element { return line.items.map(\.kind) } }
        return []
    }
    private func stats(_ elements: [DayPageElement]) -> DayStatLine? {
        for element in elements { if case .stats(let line) = element { return line } }
        return nil
    }

    /// Health missing (an iPad) reads nothing even with the switch on.
    func testNoHealthReadsNothing() async throws {
        let settings = try AccountSettings(database: RecapDatabase(path: ":memory:"))
        settings.set(true, forKey: SleepPreferences.enabledKey)
        let reads = ReadCounter()
        let source = HealthSleepSource(available: false) { _ in reads.add(); return [] }
        let result = await source.day("2026-11-18", settings: settings, timeZone: zone, now: time(12, 0))
        XCTAssertNil(result)
        XCTAssertEqual(reads.count, 0)
    }

    /// Home refinement 2.1, 2.2: wake and sleep join the one stat line under the header, in that order and after the
    /// counts, instead of rows at either end of the page; the rest of the page is exactly as without them.
    func testWakeAndSleepJoinTheStatLineUnderTheHeader() {
        let sleep = SleepWindow.Day(wake: time(7, 12), sleep: time(23, 40))
        var counted = content
        counted.counts = DayLine.Counts(conversations: 3, minutes: 95, places: 2)
        let elements = DayPageElement.elements(counted, sleep: sleep, day: "2026-11-18", timeZone: zone, locale: locale)
        guard case .title = elements[0], case .stats(let line) = elements[1] else { return XCTFail("stat line out of place: \(elements)") }
        XCTAssertEqual(line.items.map(\.kind), [.conversations, .time, .places, .up, .asleep])
        // The times are the formatter's (iOS puts a narrow no-break space before AM/PM).
        let style = Date.FormatStyle(date: .omitted, time: .shortened, locale: locale, timeZone: zone)
        XCTAssertTrue(line.items[3].text.contains(time(7, 12).formatted(style)), line.items[3].text)
        XCTAssertTrue(line.items[4].text.contains(time(23, 40).formatted(style)), line.items[4].text)
        XCTAssertEqual(elements[1].accessibility.count, 1, "VoiceOver reads the line as one element")
        XCTAssertEqual(elements.filter { if case .stats = $0 { return true } else { return false } }.count, 1, "totals appear once")
        XCTAssertEqual(Array(elements.dropFirst(2)), Array(DayPageElement.elements(counted).dropFirst(2)))
    }

    func testOnlyTheTimeThatExistsShows() throws {
        XCTAssertEqual(kinds(DayPageElement.elements(content, sleep: SleepWindow.Day(wake: time(6, 5)), timeZone: zone, locale: locale)), [.up])
        let sleepOnly = DayPageElement.elements(content, sleep: SleepWindow.Day(sleep: time(1, 30, dayOffset: 1)), day: "2026-11-18",
                                                timeZone: zone, locale: locale)
        XCTAssertEqual(kinds(sleepOnly), [.asleep])
        // 1:30 AM on Nov 18's page is the night after: the spoken line says which night, the shown one stays short.
        let asleep = try XCTUnwrap(stats(sleepOnly)?.items.first)
        let weekday = time(1, 30, dayOffset: 1).formatted(Date.FormatStyle(locale: locale, timeZone: zone).weekday(.wide))
        XCTAssertTrue(asleep.spoken.contains(weekday), asleep.spoken)
        XCTAssertFalse(asleep.text.contains(weekday), asleep.text)
        // A day with nothing to count and no Health times has no stat line at all.
        XCTAssertNil(stats(DayPageElement.elements(content, timeZone: zone, locale: locale)))
    }

    /// With the switch off the reader returns nothing before touching Health, so the page draws no rows.
    func testSwitchOffReadsNoSleep() async throws {
        let settings = try AccountSettings(database: RecapDatabase(path: ":memory:"))
        let result = await HealthSleepSource.shared.day("2026-11-18", settings: settings, timeZone: zone)
        XCTAssertNil(result)
        XCTAssertFalse(settings.bool(forKey: SleepPreferences.enabledKey), "off by default")
    }
}

private final class ReadCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    var count: Int { lock.withLock { value } }
    func add() { lock.withLock { value += 1 } }
}
