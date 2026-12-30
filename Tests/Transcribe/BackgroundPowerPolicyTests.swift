import XCTest
@testable import Recap

/// Battery: an off-screen pass starts at once on the charger, waits for the charger in Low Power
/// Mode or below 30%, and otherwise waits until the oldest audio has waited half an hour. On the
/// charger, audio still waiting gets another look about every 5 minutes, unless Low Power Mode is on
/// or the phone is hot.
final class BackgroundPowerPolicyTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private func battery(_ level: Float, lowPower: Bool = false) -> BackgroundPowerPolicy.Conditions {
        .init(charging: false, lowPower: lowPower, batteryLevel: level)
    }

    func testTheChargerRunsEveryPassAtOnce() {
        let charging = BackgroundPowerPolicy.Conditions(charging: true, lowPower: true, batteryLevel: 0.05)
        XCTAssertEqual(BackgroundPowerPolicy.decide(charging, oldestWaitingSince: nil, now: now), .runNow)
        XCTAssertEqual(BackgroundPowerPolicy.decide(charging, oldestWaitingSince: now, now: now), .runNow)
    }

    func testLowPowerModeWaitsForTheCharger() {
        let old = now.addingTimeInterval(-2 * BackgroundPowerPolicy.batchInterval)
        XCTAssertEqual(BackgroundPowerPolicy.decide(battery(0.9, lowPower: true), oldestWaitingSince: old, now: now), .waitForCharger)
    }

    func testALowBatteryWaitsForTheCharger() {
        let old = now.addingTimeInterval(-2 * BackgroundPowerPolicy.batchInterval)
        XCTAssertEqual(BackgroundPowerPolicy.decide(battery(0.29), oldestWaitingSince: old, now: now), .waitForCharger)
        XCTAssertEqual(BackgroundPowerPolicy.decide(battery(0), oldestWaitingSince: old, now: now), .waitForCharger)
        XCTAssertEqual(BackgroundPowerPolicy.decide(battery(BackgroundPowerPolicy.lowBattery), oldestWaitingSince: old, now: now), .runNow,
                       "30% itself is not low")
    }

    func testAnUnknownLevelIsNotLow() {
        let old = now.addingTimeInterval(-BackgroundPowerPolicy.batchInterval)
        XCTAssertEqual(BackgroundPowerPolicy.decide(battery(-1), oldestWaitingSince: old, now: now), .runNow)
        XCTAssertEqual(BackgroundPowerPolicy.decide(battery(-1), oldestWaitingSince: now, now: now),
                       .waitUntil(now.addingTimeInterval(BackgroundPowerPolicy.batchInterval)))
    }

    func testOnBatteryAudioWaitsHalfAnHourThenRuns() {
        let start = now
        let due = start.addingTimeInterval(BackgroundPowerPolicy.batchInterval)
        // Nothing waiting yet: this audio starts the wait.
        XCTAssertEqual(BackgroundPowerPolicy.decide(battery(0.8), oldestWaitingSince: nil, now: start), .waitUntil(due))
        // A later close keeps the first wait's due time.
        XCTAssertEqual(BackgroundPowerPolicy.decide(battery(0.8), oldestWaitingSince: start, now: start.addingTimeInterval(600)), .waitUntil(due))
        XCTAssertEqual(BackgroundPowerPolicy.decide(battery(0.8), oldestWaitingSince: start, now: due.addingTimeInterval(-1)), .waitUntil(due))
        XCTAssertEqual(BackgroundPowerPolicy.decide(battery(0.8), oldestWaitingSince: start, now: due), .runNow)
        XCTAssertEqual(BackgroundPowerPolicy.decide(battery(0.8), oldestWaitingSince: start, now: due.addingTimeInterval(3600)), .runNow)
    }

    func testOnTheChargerWaitingAudioIsLookedAtAboutEveryFiveMinutes() {
        XCTAssertEqual(BackgroundPowerPolicy.chargingInterval, 5 * 60)
        let charging = BackgroundPowerPolicy.Conditions(charging: true, lowPower: false, batteryLevel: 0.05)
        XCTAssertEqual(BackgroundPowerPolicy.chargingLook(charging, cool: true), BackgroundPowerPolicy.chargingInterval,
                       "battery level does not matter on the charger")
        XCTAssertLessThan(BackgroundPowerPolicy.chargingInterval, BackgroundPowerPolicy.batchInterval)
    }

    func testTheChargerNeverLooksEarlyInLowPowerModeOrWhenHot() {
        let lowPower = BackgroundPowerPolicy.Conditions(charging: true, lowPower: true, batteryLevel: 0.9)
        XCTAssertNil(BackgroundPowerPolicy.chargingLook(lowPower, cool: true))
        let charging = BackgroundPowerPolicy.Conditions(charging: true, lowPower: false, batteryLevel: 0.9)
        XCTAssertNil(BackgroundPowerPolicy.chargingLook(charging, cool: false))
    }

    func testUnpluggedThereIsNoTimedLookAndTheBatchStaysHalfAnHour() {
        for level: Float in [-1, 0.2, 0.8, 1] {
            XCTAssertNil(BackgroundPowerPolicy.chargingLook(battery(level), cool: true))
        }
        XCTAssertEqual(BackgroundPowerPolicy.batchInterval, 30 * 60)
        XCTAssertEqual(BackgroundPowerPolicy.decide(battery(0.8), oldestWaitingSince: nil, now: now),
                       .waitUntil(now.addingTimeInterval(BackgroundPowerPolicy.batchInterval)))
    }
}
