import XCTest
@testable import Recap

/// CTXI3: which of Health's sleep counts as a day's wake and sleep times. Plain samples, no HealthKit.
final class CTXI3SleepTests: XCTestCase {
    private let newYork = TimeZone(identifier: "America/New_York")!

    /// A local clock time: `day` is a day key, `hour` may pass 24 for the next morning.
    private func time(_ day: String, _ hour: Int, _ minute: Int = 0, in zone: TimeZone? = nil) -> Date {
        let zone = zone ?? newYork
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let midnight = RollupScopes.date(day, timeZone: zone)!
        let base = calendar.date(byAdding: .day, value: hour / 24, to: midnight)!
        return calendar.date(bySettingHour: hour % 24, minute: minute, second: 0, of: base)!
    }

    private func sample(_ start: Date, _ end: Date, _ stage: SleepWindow.Stage = .asleepCore) -> SleepWindow.Sample {
        SleepWindow.Sample(start: start, end: end, stage: stage)
    }

    private func day(_ key: String, _ samples: [SleepWindow.Sample], zone: TimeZone? = nil, now: Date? = nil) -> SleepWindow.Day {
        SleepWindow.day(key, samples: samples, timeZone: zone ?? newYork, now: now ?? time("2026-11-30", 12))
    }

    func testNormalNightGivesThatMorningsWakeAndTheEveningBeforesSleep() {
        let night = [
            sample(time("2026-11-17", 23, 40), time("2026-11-18", 1), .asleepCore),
            sample(time("2026-11-18", 1), time("2026-11-18", 2, 30), .asleepDeep),
            sample(time("2026-11-18", 2, 30), time("2026-11-18", 3), .asleepREM),
            sample(time("2026-11-18", 3), time("2026-11-18", 7, 12), .asleepCore),
            sample(time("2026-11-17", 23, 10), time("2026-11-18", 7, 30), .inBed),
            sample(time("2026-11-18", 7, 12), time("2026-11-18", 7, 30), .awake)
        ]
        XCTAssertEqual(day("2026-11-18", night).wake, time("2026-11-18", 7, 12), "in bed and awake don't count")
        XCTAssertNil(day("2026-11-18", night).sleep, "that night hasn't been recorded")
        XCTAssertEqual(day("2026-11-17", night).sleep, time("2026-11-17", 23, 40))
        XCTAssertNil(day("2026-11-17", night).wake)
    }

    func testAGapUnderFortyFiveMinutesMergesAndALongerOneSplits() {
        let first = sample(time("2026-11-17", 23), time("2026-11-18", 3))
        let merged = [first, sample(time("2026-11-18", 3, 40), time("2026-11-18", 5, 30))]
        XCTAssertEqual(day("2026-11-18", merged).wake, time("2026-11-18", 5, 30), "a 40-minute gap is one session")
        let split = [first, sample(time("2026-11-18", 3, 50), time("2026-11-18", 5, 30))]
        XCTAssertEqual(day("2026-11-18", split).wake, time("2026-11-18", 3),
                       "a 50-minute gap splits the night, and the 1 h 40 min after it is too short to count")
        XCTAssertEqual(SleepWindow.sessions(split).count, 2)
    }

    func testNapsUnderThreeHoursNeverCount() {
        let samples = [
            sample(time("2026-11-18", 0), time("2026-11-18", 6)),
            sample(time("2026-11-18", 9), time("2026-11-18", 11, 30)),
            sample(time("2026-11-18", 19), time("2026-11-18", 21, 30)),
            sample(time("2026-11-18", 23, 30), time("2026-11-18", 31))
        ]
        let result = day("2026-11-18", samples)
        XCTAssertEqual(result.wake, time("2026-11-18", 6), "the morning nap is not the wake")
        XCTAssertEqual(result.sleep, time("2026-11-18", 23, 30), "the evening nap is not the sleep")
        XCTAssertNil(day("2026-11-19", [sample(time("2026-11-19", 4), time("2026-11-19", 6, 59))]).wake, "2 h 59 min is a nap")
    }

    func testTwoSourcesOverlappingMergeIntoOneNight() {
        let samples = [
            sample(time("2026-11-17", 23, 10), time("2026-11-18", 6, 50), .asleepCore),
            sample(time("2026-11-17", 23), time("2026-11-18", 7, 5), .asleepUnspecified)
        ]
        XCTAssertEqual(SleepWindow.sessions(samples), [SleepWindow.Session(start: time("2026-11-17", 23), end: time("2026-11-18", 7, 5))])
        XCTAssertEqual(day("2026-11-18", samples).wake, time("2026-11-18", 7, 5))
        XCTAssertEqual(day("2026-11-17", samples).sleep, time("2026-11-17", 23))
    }

    func testNoDataShowsNothing() {
        XCTAssertTrue(day("2026-11-18", []).isEmpty)
        XCTAssertTrue(day("2026-11-18", [sample(time("2026-11-17", 23), time("2026-11-18", 7), .inBed)]).isEmpty, "in bed alone is no sleep")
    }

    func testWakingAtOrAfterTwoPMIsNoWake() {
        XCTAssertNil(day("2026-11-18", [sample(time("2026-11-18", 5), time("2026-11-18", 14, 30))]).wake)
        XCTAssertNil(day("2026-11-18", [sample(time("2026-11-18", 5), time("2026-11-18", 14))]).wake)
        XCTAssertEqual(day("2026-11-18", [sample(time("2026-11-18", 5), time("2026-11-18", 13, 59))]).wake, time("2026-11-18", 13, 59))
    }

    func testGoingToSleepAfterMidnightCountsForThePreviousDay() {
        let samples = [sample(time("2026-11-18", 1, 30), time("2026-11-18", 9))]
        XCTAssertEqual(day("2026-11-17", samples).sleep, time("2026-11-18", 1, 30))
        XCTAssertNil(day("2026-11-18", samples).sleep)
        XCTAssertEqual(day("2026-11-18", samples).wake, time("2026-11-18", 9))
        XCTAssertNil(day("2026-11-17", [sample(time("2026-11-18", 6), time("2026-11-18", 12))]).sleep, "06:00 belongs to the morning")
    }

    func testSleepShowsOnlyOnceItHasStarted() {
        let samples = [sample(time("2026-11-18", 23), time("2026-11-18", 31))]
        XCTAssertNil(day("2026-11-18", samples, now: time("2026-11-18", 22)).sleep)
        XCTAssertEqual(day("2026-11-18", samples, now: time("2026-11-18", 23, 1)).sleep, time("2026-11-18", 23))
    }

    func testTheDeviceTimeZoneDecidesTheDayBoundaries() {
        let losAngeles = TimeZone(identifier: "America/Los_Angeles")!
        let utc = TimeZone(identifier: "UTC")!
        // 22:00 to 06:30 in Los Angeles is 01:00 to 09:30 in New York and 06:00 to 14:30 in UTC.
        let samples = [sample(time("2026-11-17", 22, in: losAngeles), time("2026-11-18", 6, 30, in: losAngeles))]
        XCTAssertEqual(day("2026-11-17", samples, zone: losAngeles).sleep, time("2026-11-17", 22, in: losAngeles))
        XCTAssertEqual(day("2026-11-18", samples, zone: losAngeles).wake, time("2026-11-18", 6, 30, in: losAngeles))
        XCTAssertEqual(day("2026-11-17", samples, zone: newYork).sleep, time("2026-11-18", 1), "after midnight in New York: still the 17th")
        XCTAssertEqual(day("2026-11-18", samples, zone: newYork).wake, time("2026-11-18", 9, 30))
        XCTAssertNil(day("2026-11-18", samples, zone: utc).wake, "14:30 in UTC is past the wake window")
        XCTAssertNil(day("2026-11-17", samples, zone: utc).sleep, "06:00 on the 18th in UTC is past the sleep window")
        XCTAssertNil(day("2026-11-18", samples, zone: utc).sleep)
    }

    func testClockChangeNightUsesTheLocalClock() {
        // New York springs forward at 02:00 on 2026-03-08.
        let samples = [sample(time("2026-03-07", 23), time("2026-03-08", 7))]
        XCTAssertEqual(day("2026-03-08", samples).wake, time("2026-03-08", 7))
        XCTAssertEqual(day("2026-03-07", samples).sleep, time("2026-03-07", 23))
    }

    func testReadWindowCoversTheEveningBeforeToTheAfternoonAfter() throws {
        let window = try XCTUnwrap(SleepWindow.readWindow("2026-11-18", timeZone: newYork))
        XCTAssertEqual(window.start, time("2026-11-17", 12))
        XCTAssertEqual(window.end, time("2026-11-19", 18))
    }
}
