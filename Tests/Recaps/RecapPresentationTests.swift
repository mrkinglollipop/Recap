import XCTest
@testable import Recap

final class RecapPresentationTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func pendant(connected: Bool = true, age: TimeInterval? = nil, battery: UInt8? = nil) -> PendantPresentation {
        PendantPresentation.live(connected: connected, secondsSinceLastAudio: age, battery: battery)
    }

    func testRecordingRecencyIncludesZeroButExcludesThreeSecondsAndFutureAudio() {
        for age in [0.0, 2.999] {
            let state = pendant(age: age)
            XCTAssertEqual(state.text, "Rec")
            XCTAssertEqual(state.accessibilityLabel, "Pendant, recording")
            XCTAssertTrue(state.recording)
        }
        for age in [-1.0, 3.0, 3.001, 30.0] {
            let state = pendant(age: age)
            XCTAssertEqual(state.text, "Ready")
            XCTAssertEqual(state.accessibilityLabel, "Pendant, connected")
            XCTAssertFalse(state.recording)
        }
    }

    func testNilAudioIsConnectedAndReady() {
        XCTAssertEqual(pendant(), PendantPresentation(text: "Ready", accessibilityLabel: "Pendant, connected", battery: nil, recording: false))
    }

    func testBatteryOnlyAppearsWhenConnected() {
        for age in [nil, 0.0, 3.0] as [TimeInterval?] {
            let connected = pendant(age: age, battery: 82)
            XCTAssertEqual(connected.battery, 82)
            XCTAssertEqual(connected.accessibilityLabel, age == 0 ? "Pendant, recording, battery 82 percent" : "Pendant, connected, battery 82 percent")
            let disconnected = pendant(connected: false, age: age, battery: 82)
            XCTAssertEqual(disconnected, PendantPresentation(text: "Offline", accessibilityLabel: "Pendant, disconnected", battery: nil, recording: false))
        }
        XCTAssertEqual(pendant(age: 0, battery: 0).accessibilityLabel, "Pendant, recording, battery 0 percent")
        XCTAssertEqual(pendant(battery: 100).accessibilityLabel, "Pendant, connected, battery 100 percent")
        XCTAssertEqual(pendant(connected: false).accessibilityLabel, "Pendant, disconnected")
    }

    func testUnavailableAndSamplePresentations() {
        XCTAssertEqual(PendantPresentation.unavailable, PendantPresentation(text: "Unavailable", accessibilityLabel: "Pendant, unavailable", battery: nil, recording: false))
        XCTAssertEqual(PendantPresentation.sample, PendantPresentation(text: "Sample", accessibilityLabel: "Pendant, sample", battery: nil, recording: false))
    }

    func testUpdateWordingBoundaries() {
        let cases: [(TimeInterval, String)] = [
            (0, "Updated just now"), (59, "Updated just now"),
            (60, "Updated 1 min ago"), (59 * 60, "Updated 59 min ago"),
            (60 * 60, "Updated 1 hr ago"), (23 * 3600, "Updated 23 hr ago")
        ]
        for (age, expected) in cases {
            XCTAssertEqual(RecapUpdateWording.text(updatedAt: now.addingTimeInterval(-age), now: now), expected)
        }
    }

    func testUpdateDateAtTwentyFourHoursAndTwoDaysUsesExplicitLocale() {
        let locale = Locale(identifier: "en_US_POSIX")
        let zone = TimeZone(secondsFromGMT: 0)!
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.timeZone = zone
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        for age in [86400.0, 2 * 86400.0] {
            let date = now.addingTimeInterval(-age)
            XCTAssertEqual(RecapUpdateWording.text(updatedAt: date, now: now, locale: locale, timeZone: zone), "Updated \(formatter.string(from: date))")
        }
    }

    func testUpdateSpecialStatesAndFutureDate() {
        XCTAssertEqual(RecapUpdateWording.text(updatedAt: nil, now: now), "Updating…")
        XCTAssertEqual(RecapUpdateWording.text(updatedAt: nil, now: now, sample: true), "Sample day")
        XCTAssertEqual(RecapUpdateWording.text(updatedAt: now, now: now, sample: true), "Sample day")
        XCTAssertEqual(RecapUpdateWording.text(updatedAt: nil, now: now, incomplete: true), "Update incomplete")
        XCTAssertEqual(RecapUpdateWording.text(updatedAt: now, now: now, sample: true, incomplete: true), "Update incomplete")
        XCTAssertEqual(RecapUpdateWording.text(updatedAt: now.addingTimeInterval(30), now: now), "Updated just now")
    }
}
