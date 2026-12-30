import XCTest
import UIKit
@testable import Recap

final class ColdLaunchRevealTests: XCTestCase {
    func testEveryColdLaunchLayerLoadsInLightAndDarkTraits() {
        let light = UITraitCollection(userInterfaceStyle: .light)
        let dark = UITraitCollection(userInterfaceStyle: .dark)
        for name in ColdLaunchRevealPolicy.assetNames {
            XCTAssertNotNil(UIImage(named: name, in: .main, compatibleWith: light), "\(name) light")
            XCTAssertNotNil(UIImage(named: name, in: .main, compatibleWith: dark), "\(name) dark")
        }
    }

    func testPolicyPlaysOnlyOnRealColdLaunchesUnlessForced() {
        XCTAssertTrue(ColdLaunchRevealPolicy.shouldPlay(
            normalLaunch: true, isSampleOrFixture: false, isRunningUnitTests: false, forceShow: false
        ))
        XCTAssertFalse(ColdLaunchRevealPolicy.shouldPlay(
            normalLaunch: false, isSampleOrFixture: false, isRunningUnitTests: false, forceShow: false
        ))
        XCTAssertFalse(ColdLaunchRevealPolicy.shouldPlay(
            normalLaunch: true, isSampleOrFixture: true, isRunningUnitTests: false, forceShow: false
        ))
        XCTAssertFalse(ColdLaunchRevealPolicy.shouldPlay(
            normalLaunch: true, isSampleOrFixture: false, isRunningUnitTests: true, forceShow: false
        ))
        XCTAssertTrue(ColdLaunchRevealPolicy.shouldPlay(
            normalLaunch: true, isSampleOrFixture: true, isRunningUnitTests: true, forceShow: true
        ))
    }

    func testBackgroundLaunchedProcessDoesNotPlayWhenBroughtForwardLater() {
        XCTAssertTrue(ColdLaunchRevealPolicy.isColdOpen(secondsFromLaunchToFirstActive: 0.4))
        XCTAssertTrue(ColdLaunchRevealPolicy.isColdOpen(secondsFromLaunchToFirstActive: ColdLaunchRevealPolicy.coldOpenWindow))
        XCTAssertFalse(ColdLaunchRevealPolicy.isColdOpen(secondsFromLaunchToFirstActive: 3600))
    }

    func testFullChoreographyProgressesFromBlankWashiThroughHoldToDissolve() {
        let start = ColdLaunchFrame.evaluate(at: 0, reduceMotion: false)
        XCTAssertEqual(start.washOpacity, 0, accuracy: 0.0001)
        XCTAssertEqual(start.waveOpacity, 0, accuracy: 0.0001)
        XCTAssertEqual(start.line2Opacity, 0, accuracy: 0.0001)
        XCTAssertEqual(start.line3Opacity, 0, accuracy: 0.0001)
        XCTAssertEqual(start.dotOpacity, 0, accuracy: 0.0001)
        XCTAssertEqual(start.overlayOpacity, 1, accuracy: 0.0001)
        XCTAssertFalse(start.isFinished)

        let midSweep = ColdLaunchFrame.evaluate(at: 0.52, reduceMotion: false)
        XCTAssertGreaterThan(midSweep.washOpacity, 0.5)
        XCTAssertEqual(midSweep.waveOpacity, 1, accuracy: 0.0001)
        XCTAssertGreaterThan(midSweep.waveLead, 0.2)
        XCTAssertLessThan(midSweep.waveLead, 0.9)
        XCTAssertEqual(midSweep.dotOpacity, 0, accuracy: 0.0001)

        let hold = ColdLaunchFrame.evaluate(at: 1.38, reduceMotion: false)
        XCTAssertEqual(hold.washOpacity, 1, accuracy: 0.0001)
        XCTAssertGreaterThanOrEqual(hold.waveLead, 1)
        XCTAssertGreaterThanOrEqual(hold.line2Lead, 1)
        XCTAssertGreaterThanOrEqual(hold.line3Lead, 1)
        XCTAssertEqual(hold.dotOpacity, 1, accuracy: 0.0001)
        XCTAssertEqual(hold.overlayOpacity, 1, accuracy: 0.0001)
        XCTAssertFalse(hold.isFinished)

        let done = ColdLaunchFrame.evaluate(at: ColdLaunchFrame.fullDuration, reduceMotion: false)
        XCTAssertEqual(done.overlayOpacity, 0, accuracy: 0.0001)
        XCTAssertGreaterThan(done.overlayScale, 1)
        XCTAssertTrue(done.isFinished)
    }

    func testReduceMotionUsesShortStationaryCrossFade() {
        let mid = ColdLaunchFrame.evaluate(at: 0.25, reduceMotion: true)
        XCTAssertEqual(mid.washScale, 1, accuracy: 0.0001)
        XCTAssertEqual(mid.dotScale, 1, accuracy: 0.0001)
        XCTAssertEqual(mid.overlayScale, 1, accuracy: 0.0001)
        XCTAssertEqual(mid.dotGlowOpacity, 0, accuracy: 0.0001)
        XCTAssertGreaterThanOrEqual(mid.waveLead, 1)

        let done = ColdLaunchFrame.evaluate(at: ColdLaunchFrame.reduceMotionDuration, reduceMotion: true)
        XCTAssertEqual(done.overlayOpacity, 0, accuracy: 0.0001)
        XCTAssertTrue(done.isFinished)
    }
}
