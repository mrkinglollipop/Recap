import XCTest
@testable import Recap

/// Heat and battery for the mirror's audio export: cool runs, fair spaces the chunks, serious or
/// critical waits until the iPhone cools, and off screen on battery waits for the batch or the charger.
final class MirrorExportPolicyTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private func conditions(_ thermal: ProcessInfo.ThermalState = .nominal, onScreen: Bool = true, charging: Bool = true,
                            lowPower: Bool = false, level: Float = 0.8, recording: Bool = false) -> MirrorExportPolicy.Conditions {
        .init(thermal: thermal, onScreen: onScreen, power: .init(charging: charging, lowPower: lowPower, batteryLevel: level),
              recording: recording)
    }
    private func decide(_ conditions: MirrorExportPolicy.Conditions, lastExportEnded: Date? = nil,
                        oldestWaitingSince: Date? = nil) -> MirrorExportPolicy.Decision {
        MirrorExportPolicy.decide(conditions, lastExportEnded: lastExportEnded, oldestWaitingSince: oldestWaitingSince, now: now)
    }

    func testACoolPhoneExportsEveryChunkAtOnce() {
        let justNow = now.addingTimeInterval(-1)
        XCTAssertEqual(decide(conditions(), lastExportEnded: justNow), .run)
        XCTAssertEqual(decide(conditions(onScreen: false), lastExportEnded: justNow), .run, "off screen on the charger")
        XCTAssertEqual(decide(conditions(charging: false), lastExportEnded: justNow), .run, "on screen on battery")
    }

    func testAWarmPhoneSpacesTheChunks() {
        XCTAssertEqual(decide(conditions(.fair)), .run, "the first chunk of a launch")
        let ended = now.addingTimeInterval(-10)
        XCTAssertEqual(decide(conditions(.fair), lastExportEnded: ended),
                       .waitUntil(ended.addingTimeInterval(MirrorExportPolicy.warmSpacing), .warm))
        XCTAssertEqual(decide(conditions(.fair, onScreen: false), lastExportEnded: ended),
                       .waitUntil(ended.addingTimeInterval(MirrorExportPolicy.warmSpacing), .warm), "the charger does not skip the spacing")
        XCTAssertEqual(decide(conditions(.fair), lastExportEnded: now.addingTimeInterval(-MirrorExportPolicy.warmSpacing)), .run)
    }

    func testAHotPhoneDefersUntilItCools() {
        let ended = now.addingTimeInterval(-3600)
        for state in [ProcessInfo.ThermalState.serious, .critical] {
            XCTAssertEqual(decide(conditions(state), lastExportEnded: ended), .waitForChange(.hot), "on screen on the charger")
            XCTAssertEqual(decide(conditions(state, onScreen: false, charging: false), oldestWaitingSince: ended), .waitForChange(.hot),
                           "heat comes before the battery batch")
        }
        XCTAssertEqual(decide(conditions(.fair), lastExportEnded: ended), .run, "cooled to fair")
        XCTAssertEqual(decide(conditions(.nominal), lastExportEnded: now), .run, "cooled to nominal")
    }

    func testOffScreenOnBatteryWaitsForTheBatch() {
        let battery = conditions(onScreen: false, charging: false)
        XCTAssertEqual(decide(battery), .waitUntil(now.addingTimeInterval(BackgroundPowerPolicy.batchInterval), .batch))
        let since = now.addingTimeInterval(-600)
        XCTAssertEqual(decide(battery, oldestWaitingSince: since),
                       .waitUntil(since.addingTimeInterval(BackgroundPowerPolicy.batchInterval), .batch))
        XCTAssertEqual(decide(battery, oldestWaitingSince: now.addingTimeInterval(-BackgroundPowerPolicy.batchInterval)), .run)
    }

    func testOffScreenInLowPowerOrLowBatteryWaitsForTheCharger() {
        let old = now.addingTimeInterval(-2 * BackgroundPowerPolicy.batchInterval)
        XCTAssertEqual(decide(conditions(onScreen: false, charging: false, lowPower: true), oldestWaitingSince: old), .waitForChange(.charger))
        XCTAssertEqual(decide(conditions(onScreen: false, charging: false, level: 0.2), oldestWaitingSince: old), .waitForChange(.charger))
        XCTAssertEqual(decide(conditions(charging: false, lowPower: true), oldestWaitingSince: old), .run, "on screen")
        XCTAssertEqual(decide(conditions(onScreen: false, lowPower: true, level: 0.2), oldestWaitingSince: old), .run, "on the charger")
    }

    func testRecordingOnBatteryWaitsForTheFileToClose() {
        XCTAssertEqual(decide(conditions(charging: false, recording: true)), .waitForChange(.recording))
        XCTAssertEqual(decide(conditions(recording: true)), .run, "on the charger")
    }
}
