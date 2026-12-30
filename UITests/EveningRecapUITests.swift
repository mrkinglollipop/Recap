import XCTest
import UIKit

/// Native interaction proof; no keys or providers are used.
final class EveningRecapUITests: XCTestCase {
    @MainActor func testEveningRecapSetting() throws { try checkSetting(orientation: .portrait) }
    @MainActor func testEveningRecapSettingUnfolded() throws { try checkSetting(orientation: .landscapeLeft) }

    @MainActor private func checkSetting(orientation: UIDeviceOrientation) throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = orientation
        let app = XCUIApplication()
        app.launchArguments = ["-RecapSampleData", "NO"]
        app.launch()
        let settings = app.buttons["Settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 15), app.debugDescription)
        settings.tap()
        let toggle = app.switches["Evening recap"]
        for _ in 0..<24 {
            if toggle.exists && toggle.isHittable && toggle.frame.maxY < app.windows.firstMatch.frame.maxY - 40 && toggle.frame.minY > 80 { break }
            let form = app.collectionViews.firstMatch
            let down = toggle.exists && toggle.frame.minY < 80
            let start = form.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: down ? 0.5 : 0.65))
            let end = form.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: down ? 0.65 : 0.5))
            start.press(forDuration: 0.05, thenDragTo: end)
        }
        XCTAssertTrue(toggle.exists, app.debugDescription)
        XCTAssertTrue(toggle.isHittable, app.debugDescription)
        XCTAssertLessThan(toggle.frame.maxY, app.windows.firstMatch.frame.maxY - 40, "Scroll the complete switch into view before tapping")
        snapshot("evening-before", app)
        let wasOn = toggle.value as? String == "1"
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let allow = springboard.alerts.buttons["Allow"]
        if allow.waitForExistence(timeout: 3) {
            snapshot("permission", springboard)
            allow.tap()
        }
        let expected = wasOn ? "0" : "1"
        let changed = NSPredicate(format: "value == %@", expected)
        expectation(for: changed, evaluatedWith: toggle)
        waitForExpectations(timeout: 8)
        snapshot("evening-after", app)
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        expectation(for: NSPredicate(format: "value == %@", wasOn ? "1" : "0"), evaluatedWith: toggle)
        waitForExpectations(timeout: 8)
        // Leave the feature enabled for notification acceptance checks.
        if toggle.value as? String == "0" { toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap() }
        snapshot("evening-enabled", app)
        print("NT1-AX-BEGIN\n\(app.debugDescription)\nNT1-AX-END")
    }
    @MainActor private func snapshot(_ name: String, _ app: XCUIApplication) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name; attachment.lifetime = .keepAlways
        add(attachment)
    }
}
