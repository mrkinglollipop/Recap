import XCTest

/// Existing OS entry points; stored Home is used so the real notification router consumes requests.
@MainActor final class SB6IncomingUITests: XCTestCase {
    private var root: URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("build/sb6") }
    private func launch() -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-RecapSampleData", "NO", "-account.recordNow", "YES", "-processing.onDeviceOnly", "YES"]
        app.launch()
        XCTAssertTrue(app.buttons["Recaps"].firstMatch.waitForExistence(timeout: 40))
        XCTAssertGreaterThan(app.windows.firstMatch.frame.width, 600)
        return app
    }
    private func capture(_ app: XCUIApplication, _ name: String) throws {
        try app.debugDescription.write(to: root.appendingPathComponent(name + ".txt"), atomically: true, encoding: .utf8)
        try (XCUIScreen.screens.last ?? .main).screenshot().pngRepresentation.write(to: root.appendingPathComponent(name + ".png"))
    }
    private func assertSidebar(_ shown: Bool, _ app: XCUIApplication, _ name: String) throws {
        try capture(app, name)
        let label = shown ? "Hide Sidebar" : "Show Sidebar"
        XCTAssertTrue(app.buttons[label].waitForExistence(timeout: 10), app.debugDescription)
        let hittable = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            app.buttons.matching(identifier: label).allElementsBoundByIndex.contains(where: { $0.isHittable })
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [hittable], timeout: 10), .completed)
        XCTAssertEqual(app.buttons["Settings"].isHittable, shown)
    }
    private func choose(_ shown: Bool, _ app: XCUIApplication) throws {
        app.buttons.matching(identifier: shown ? "Show Sidebar" : "Hide Sidebar").allElementsBoundByIndex.last(where: { $0.isHittable })?.tap()
        try assertSidebar(shown, app, "incoming-chosen-\(shown)")
    }
    private func eveningSwitch(_ app: XCUIApplication) -> XCUIElement {
        let toggle = app.switches["Evening recap"]
        for _ in 0..<24 {
            if toggle.exists && toggle.isHittable && toggle.frame.maxY < app.windows.firstMatch.frame.maxY - 40 && toggle.frame.minY > 80 { break }
            app.collectionViews.firstMatch.swipeUp()
        }
        XCTAssertTrue(toggle.exists, app.debugDescription)
        XCTAssertTrue(toggle.isHittable)
        return toggle
    }
    func testNotificationOpenKeepsBothChoices() throws {
        let app = launch()
        try choose(true, app)
        app.buttons["Settings"].tap()
        let toggle = eveningSwitch(app)
        let wasOn = toggle.value as? String == "1"
        if !wasOn {
            toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
            let allow = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.buttons["Allow"]
            if allow.waitForExistence(timeout: 5) { allow.tap() }
            XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == '1'"), object: toggle)], timeout: 10), .completed)
        }
        app.buttons["Close"].firstMatch.tap()
        for shown in [true, false] {
            try choose(shown, app)
            XCUIDevice.shared.press(.home)
            let title = "SB6 sidebar notification \(shown)"
            let formatter = DateFormatter(); formatter.dateFormat = "yyyy-MM-dd"; formatter.locale = Locale(identifier: "en_US_POSIX")
            let payload: [String: Any] = ["aps": ["alert": ["title": title, "body": "Fictional local acceptance notification"], "category": "evening-recap"], "day": formatter.string(from: Date())]
            let ready = root.appendingPathComponent("notification.ready")
            try? FileManager.default.removeItem(at: ready)
            try JSONSerialization.data(withJSONObject: payload).write(to: root.appendingPathComponent("notification.request"))
            let delivered = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in FileManager.default.fileExists(atPath: ready.path) }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [delivered], timeout: 30), .completed)
            let notification = XCUIApplication(bundleIdentifier: "com.apple.springboard").staticTexts[title].firstMatch
            XCTAssertTrue(notification.waitForExistence(timeout: 20))
            notification.tap()
            XCTAssertTrue(app.wait(for: .runningForeground, timeout: 20))
            try capture(app, "notification-arrival-\(shown)")
            try assertSidebar(shown, app, "notification-sidebar-\(shown)")
            XCTAssertTrue(app.staticTexts["day.pending"].firstMatch.waitForExistence(timeout: 15), "The actual evening-recap callback must open the day page")
            try assertSidebar(shown, app, "notification-open-\(shown)")
        }
        try choose(true, app)
        if !wasOn {
            app.buttons["Settings"].tap()
            eveningSwitch(app).coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
            app.buttons["Close"].firstMatch.tap()
        }
    }
    func testSiriAppOpenKeepsBothChoices() throws {
        let app = launch()
        for shown in [true, false] {
            try choose(shown, app)
            XCUIDevice.shared.press(.home)
            XCUIDevice.shared.siriService.activate(voiceRecognitionText: "Open Recap")
            XCTAssertTrue(app.wait(for: .runningForeground, timeout: 30), XCUIDevice.shared.siriService.debugDescription)
            try capture(app, "siri-arrival-\(shown)")
            try XCUIDevice.shared.siriService.debugDescription.write(to: root.appendingPathComponent("siri-service-\(shown).txt"), atomically: true, encoding: .utf8)
            XCUIDevice.shared.siriService.activate(voiceRecognitionText: "Cancel")
            XCTAssertTrue(app.wait(for: .runningForeground, timeout: 15))
            try assertSidebar(shown, app, "siri-open-\(shown)")
        }
        try choose(true, app)
    }
}
