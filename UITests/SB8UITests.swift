import XCTest

/// Actual native Duo geometry and lifecycle. No simulated size classes.
@MainActor final class SB8UITests: XCTestCase {
    private let app = XCUIApplication()
    private var settingsPrimary = false
    private var root: URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent() }
    private var shots: URL { root.appendingPathComponent("SB8-shots") }
    private func capture(_ name: String) throws {
        try FileManager.default.createDirectory(at: shots, withIntermediateDirectories: true)
        try app.debugDescription.write(to: shots.appendingPathComponent(name + ".txt"), atomically: true, encoding: .utf8)
        try (XCUIScreen.screens.last ?? .main).screenshot().pngRepresentation.write(to: shots.appendingPathComponent(name + ".png"))
    }
    private func request(_ pose: String) throws {
        let signals = root.appendingPathComponent("build/sb8")
        let ready = signals.appendingPathComponent(pose + ".ready")
        try? FileManager.default.removeItem(at: ready)
        try Data().write(to: signals.appendingPathComponent(pose + ".request"))
        let delivered = NSPredicate { _, _ in FileManager.default.fileExists(atPath: ready.path) }
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: delivered, object: nil)], timeout: 45), .completed)
    }
    private func pose(tall: Bool) throws {
        XCUIDevice.shared.orientation = .landscapeLeft
        try request(tall ? "tall" : "wide")
        let geometry = NSPredicate { _, _ in
            let frame = self.app.windows.firstMatch.frame
            return frame.width > 600 && (tall ? frame.height > frame.width : frame.width > frame.height)
        }
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: geometry, object: nil)], timeout: 15), .completed)
    }
    private func launch(_ extras: [String] = []) throws {
        continueAfterFailure = false
        app.launchArguments = ["-RecapSampleData", "YES", "-account.recordNow", "YES", "-processing.onDeviceOnly", "YES"] + extras
        app.launch()
        XCTAssertTrue(app.buttons["Recaps"].firstMatch.waitForExistence(timeout: 40))
        try request("unfold")
        try pose(tall: true)
    }
    private func button(_ label: String) -> XCUIElement? {
        app.buttons.matching(identifier: label).allElementsBoundByIndex.last(where: { $0.isHittable })
    }
    private func sidebar(_ shown: Bool, _ name: String) throws {
        let label = shown ? "Hide Sidebar" : "Show Sidebar"
        let visible = NSPredicate { _, _ in self.button(label) != nil }
        let result = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: visible, object: nil)], timeout: 12)
        try capture(name)
        XCTAssertEqual(result, .completed, app.debugDescription)
        XCTAssertEqual(settingsPrimary ? app.navigationBars["Settings"].isHittable : app.buttons["Settings"].isHittable, shown,
                       "The primary column must actually match the saved choice")
        // The toggle must be in the actual primary column when open, and in detail when hidden.
        if let toggle = button(label), shown { XCTAssertLessThan(toggle.frame.maxX, 425) }
    }
    private func choose(_ shown: Bool, _ name: String) throws {
        button(shown ? "Show Sidebar" : "Hide Sidebar")?.tap()
        try sidebar(shown, name)
    }
    private func lifecycle(_ name: String) throws {
        for shown in [true, false] {
            try choose(shown, "\(name)-chosen-\(shown)")
            XCUIDevice.shared.press(.home); app.activate()
            try sidebar(shown, "\(name)-return-\(shown)")
            try pose(tall: false)
            try sidebar(shown, "\(name)-wide-\(shown)")
            try pose(tall: true)
            try sidebar(shown, "\(name)-tall-\(shown)")
            try request("fold")
            let folded = NSPredicate { _, _ in self.app.windows.firstMatch.frame.width < 600 }
            XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: folded, object: nil)], timeout: 15), .completed)
            try request("unfold")
            try pose(tall: true)
            try sidebar(shown, "\(name)-unfold-\(shown)")
        }
        try choose(true, name + "-toggle-open")
    }
    func testRecapsAndDayPage() throws {
        try launch(["-SB4Speakers", "3"])
        try choose(true, "recaps-initial")
        app.staticTexts["Plans for the garden"].firstMatch.tap()
        try sidebar(true, "recaps-selection")
        app.buttons["Transcript"].tap()
        XCTAssertTrue(app.buttons["Transcript"].isSelected)
        try sidebar(true, "recaps-detail-tap")
        try lifecycle("recaps")
        app.buttons["Pendant, sample"].tap()
        XCTAssertTrue(app.navigationBars["Pendant"].waitForExistence(timeout: 10))
        app.buttons["Close"].firstMatch.tap()
        try sidebar(true, "recaps-sheet-return")
        for shown in [true, false] {
            try choose(shown, "recaps-before-relaunch-\(shown)")
            app.terminate(); app.launch()
            XCTAssertTrue(app.buttons["Recaps"].firstMatch.waitForExistence(timeout: 40))
            try sidebar(shown, "recaps-relaunch-\(shown)")
        }
        app.terminate()
        try launch(["-RecapSampleOpenDay", "YES"])
        try choose(true, "day-initial")
        XCTAssertTrue(app.buttons["day.share"].waitForExistence(timeout: 15), app.debugDescription)
        app.buttons["ask.open"].firstMatch.tap()
        XCTAssertTrue(app.buttons["ask.close"].waitForExistence(timeout: 10))
        app.buttons["ask.close"].tap()
        try sidebar(true, "day-sheet-return")
        try lifecycle("day")
    }
    func testSettingsAndImportsShareTheChoice() throws {
        try launch()
        try choose(true, "settings-home")
        app.buttons["Settings"].tap()
        settingsPrimary = true
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 10))
        try lifecycle("settings")
        let rules = app.buttons["recordingRules.settings"]
        if !rules.isHittable { app.collectionViews.firstMatch.swipeUp() }
        XCTAssertTrue(rules.isHittable)
        rules.tap()
        try sidebar(true, "settings-selection")
        app.buttons["recordingRules.add"].tap()
        XCTAssertTrue(app.buttons["Cancel"].firstMatch.waitForExistence(timeout: 10))
        app.buttons["Cancel"].firstMatch.tap()
        try sidebar(true, "settings-sheet-return")
        // Closing Settings must retain a choice made in its own split, including in Recaps.
        try choose(false, "settings-hidden")
        app.buttons["Close"].firstMatch.tap()
        settingsPrimary = false
        try sidebar(false, "settings-hidden-shared-with-home")
        try choose(true, "settings-home-shown")
        app.terminate()
        try launch(["-RecapImportScreen", "list"])
        settingsPrimary = true
        try lifecycle("imports")
        app.buttons["Add a file"].tap()
        XCTAssertTrue(app.buttons["Cancel"].firstMatch.waitForExistence(timeout: 15))
        app.buttons["Cancel"].firstMatch.tap()
        try sidebar(true, "imports-picker-return")
    }
    // Keep these acceptance failures explicit: this pinned SB7 base has stacks for these tabs,
    // whereas the owner's reported build has split screens. Do not silently skip coverage.
    private func missingSplit(_ tab: String) throws {
        try launch(["-F5AskScenario", "pt1a"])
        try choose(true, tab + "-before")
        app.buttons[tab].firstMatch.tap()
        try sidebar(true, tab + "-required-sidebar")
    }
    func testPeopleHasRequiredSidebar() throws { try missingSplit("People") }
    func testTopicsHasRequiredSidebar() throws { try missingSplit("Topics") }
    func testFilesHasRequiredSidebar() throws { try missingSplit("Files") }
}
