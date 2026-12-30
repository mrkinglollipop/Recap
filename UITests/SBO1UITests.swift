import XCTest

@MainActor final class SBO1UITests: XCTestCase {
    func testRestoredRecapLaunchForegroundAndSettings() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-RecapSampleData", "YES", "-account.recordNow", "YES",
                               "-processing.onDeviceOnly", "YES", "-RecapSampleOpen", "0", "-SB4Speakers", "3"]
        app.launch()
        XCTAssertTrue(app.staticTexts["Plans for the garden"].firstMatch.waitForExistence(timeout: 30))
        guard app.windows.firstMatch.frame.width > 600 else { throw XCTSkip("Unfolded Duo required") }
        // Establish the starting choice with the actual control, never a defaults launch override.
        if app.buttons["Show Sidebar"].isHittable { app.buttons["Show Sidebar"].tap() }
        try shown(app, "launch")
        app.buttons["Hide Sidebar"].tap()
        XCTAssertTrue(app.buttons["Show Sidebar"].waitForExistence(timeout: 8))
        XCUIApplication(bundleIdentifier: "com.apple.Preferences").activate()
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 10), "Recap must really leave the foreground on the inner display")
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
        try hidden(app, "foreground-after-manual-hide")
        app.buttons["Show Sidebar"].tap()
        try shown(app, "explicitly-reopened")
        app.buttons["Settings"].tap()
        XCTAssertTrue(app.buttons["Close"].firstMatch.waitForExistence(timeout: 10))
        try XCTUnwrap(app.buttons.matching(identifier: "Hide Sidebar").allElementsBoundByIndex.last(where: { $0.isHittable })).tap()
        XCTAssertTrue(app.buttons["Show Sidebar"].firstMatch.waitForExistence(timeout: 8))
        XCUIApplication(bundleIdentifier: "com.apple.Preferences").activate()
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 10), "Recap must really leave the foreground on the inner display")
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
        app.buttons["Close"].firstMatch.tap()
        try hidden(app, "foreground-then-settings-dismissed")
        app.terminate()
        app.launch()
        try hidden(app, "relaunch-hidden")
        app.buttons["Show Sidebar"].tap()
        try shown(app, "explicitly-reopened-after-relaunch")
        app.terminate()
        app.launch()
        try shown(app, "relaunch-shown")
    }

    private func hidden(_ app: XCUIApplication, _ name: String) throws {
        XCTAssertTrue(app.buttons["Show Sidebar"].waitForExistence(timeout: 12), app.debugDescription)
        XCTAssertFalse(app.buttons["Settings"].isHittable, "The owner hid the sidebar")
        try capture(app, name)
    }
    private func shown(_ app: XCUIApplication, _ name: String) throws {
        XCTAssertTrue(app.buttons["Hide Sidebar"].waitForExistence(timeout: 12), app.debugDescription)
        XCTAssertTrue(app.buttons["Settings"].isHittable, "Sidebar must actually be visible")
        try capture(app, name)
    }
    private func capture(_ app: XCUIApplication, _ name: String) throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("build/sbo1-evidence")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try app.debugDescription.write(to: root.appendingPathComponent(name + ".txt"), atomically: true, encoding: .utf8)
        try (XCUIScreen.screens.last ?? .main).screenshot().pngRepresentation.write(to: root.appendingPathComponent(name + ".png"))
    }
}
