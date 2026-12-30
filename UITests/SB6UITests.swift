import XCTest

/// Real Duo display and lifecycle; no size-class or viewport overrides.
@MainActor final class SB6UITests: XCTestCase {
    private var root: URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("build/sb6") }
    private func launch() -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-RecapSampleData", "YES", "-account.recordNow", "YES", "-processing.onDeviceOnly", "YES", "-SB4Speakers", "3"]
        app.launch()
        XCTAssertTrue(app.buttons["Recaps"].firstMatch.waitForExistence(timeout: 40), app.debugDescription)
        XCTAssertGreaterThan(app.windows.firstMatch.frame.width, 600, "Requires native unfolded Duo")
        return app
    }
    private func assertSidebar(_ shown: Bool, _ app: XCUIApplication, _ name: String) throws {
        let toggle = app.buttons[shown ? "Hide Sidebar" : "Show Sidebar"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 10), "\(name): \(app.debugDescription)")
        if shown { XCTAssertTrue(app.buttons["Settings"].isHittable, name) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try app.debugDescription.write(to: root.appendingPathComponent(name + ".txt"), atomically: true, encoding: .utf8)
        try (XCUIScreen.screens.last ?? .main).screenshot().pngRepresentation.write(to: root.appendingPathComponent(name + ".png"))
    }
    private func choose(_ shown: Bool, _ app: XCUIApplication) throws {
        let opposite = app.buttons.matching(identifier: shown ? "Show Sidebar" : "Hide Sidebar").allElementsBoundByIndex.last(where: { $0.isHittable })
        opposite?.tap()
        try assertSidebar(shown, app, "chosen-\(shown)")
    }
    private func waitForWindow(_ app: XCUIApplication, tall: Bool) {
        let window = app.windows.firstMatch
        let settled = NSPredicate { _, _ in
            let frame = window.frame
            return frame.width == frame.width.rounded() && (tall ? frame.width < frame.height : frame.width > frame.height)
        }
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: settled, object: nil)], timeout: 15), .completed,
                       "The driver must actually rotate the window: \(window.frame)")
    }
    private func requestPose(_ pose: String) throws {
        let ready = root.appendingPathComponent(pose + ".ready")
        try? FileManager.default.removeItem(at: ready)
        try Data().write(to: root.appendingPathComponent(pose + ".request"))
        let done = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            FileManager.default.fileExists(atPath: ready.path)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [done], timeout: 30), .completed, "Native hinge driver: \(pose)")
    }
    func testChoicesSurviveFoldWhileBackgrounded() throws {
        let app = launch()
        for shown in [true, false] {
            try choose(true, app)
            app.staticTexts["Plans for the garden"].firstMatch.tap()
            app.buttons["Transcript"].tap()
            XCTAssertTrue(app.buttons["Transcript"].isSelected)
            try choose(shown, app)
            XCUIDevice.shared.press(.home)
            try requestPose("fold")
            app.activate()
            XCTAssertLessThan(app.windows.firstMatch.frame.width, 600)
            XCUIDevice.shared.press(.home)
            try requestPose("unfold")
            app.activate()
            XCTAssertGreaterThan(app.windows.firstMatch.frame.width, 600)
            try assertSidebar(shown, app, "unfold-foreground-\(shown)")
            XCTAssertTrue(app.buttons["Transcript"].isSelected, "Folding must preserve the open recap's page")
        }
        try choose(true, app)
    }
    /// The owner folds and unfolds with Recap on screen; no backgrounding in between.
    func testChoicesSurviveFoldWhileForeground() throws {
        let app = launch()
        for shown in [false, true] {
            try choose(true, app)
            app.staticTexts["Plans for the garden"].firstMatch.tap()
            try choose(shown, app)
            try requestPose("fold")
            XCTAssertLessThan(app.windows.firstMatch.frame.width, 600)
            try requestPose("unfold")
            XCTAssertGreaterThan(app.windows.firstMatch.frame.width, 600)
            try assertSidebar(shown, app, "active-unfold-\(shown)")
            app.terminate()
            app.launch()
            XCTAssertTrue(app.buttons["Recaps"].firstMatch.waitForExistence(timeout: 40))
            try assertSidebar(shown, app, "active-unfold-relaunch-\(shown)")
        }
    }
    /// Device rotation through the native driver, checked by the window's actual geometry.
    /// Rotating the unfolded Duo from wide to tall made UIKit write .detailOnly while active and regular.
    func testChoicesSurviveNativeRotation() throws {
        let app = launch()
        // On this Duo runtime the wide window needs XCTest's landscape plus the driver's pose;
        // true portrait (669 points wide) is the tall window.
        addTeardownBlock { XCUIDevice.shared.orientation = .portrait }
        XCUIDevice.shared.orientation = .landscapeLeft
        try requestPose("portrait")
        waitForWindow(app, tall: false)
        for shown in [false, true] {
            try choose(true, app)
            app.staticTexts["Plans for the garden"].firstMatch.tap()
            try choose(shown, app)
            try requestPose("rotate")
            waitForWindow(app, tall: true)
            try assertSidebar(shown, app, "native-tall-\(shown)")
            try requestPose("portrait")
            waitForWindow(app, tall: false)
            try assertSidebar(shown, app, "native-wide-\(shown)")
            app.terminate()
            app.launch()
            XCTAssertTrue(app.buttons["Recaps"].firstMatch.waitForExistence(timeout: 40))
            try assertSidebar(shown, app, "native-rotation-relaunch-\(shown)")
        }
    }
    func testOpenSidebarSurvivesBackgroundAndConversation() throws {
        let app = launch()
        try choose(true, app)
        XCUIDevice.shared.press(.home)
        app.activate()
        try assertSidebar(true, app, "open-foreground")
        app.staticTexts["Plans for the garden"].firstMatch.tap()
        try assertSidebar(true, app, "open-conversation")
        XCUIDevice.shared.press(.home)
        app.activate()
        try assertSidebar(true, app, "open-conversation-foreground")
    }
    func testClosedSidebarSurvivesBackgroundAndRelaunch() throws {
        let app = launch()
        try choose(false, app)
        XCUIDevice.shared.press(.home)
        app.activate()
        try assertSidebar(false, app, "closed-foreground")
        app.terminate()
        app.launchArguments += ["-RecapSampleOpen", "0"]
        app.launch()
        XCTAssertTrue(app.buttons["Recaps"].firstMatch.waitForExistence(timeout: 40))
        XCTAssertTrue(app.staticTexts["Plans for the garden"].firstMatch.waitForExistence(timeout: 10))
        try assertSidebar(false, app, "closed-relaunch")
        try choose(true, app)
    }
    func testOpenSidebarSurvivesRelaunch() throws {
        let app = launch()
        try choose(true, app)
        app.terminate()
        app.launch()
        XCTAssertTrue(app.buttons["Recaps"].firstMatch.waitForExistence(timeout: 40))
        try assertSidebar(true, app, "open-relaunch")
    }
    func testZZRotationPreservesBothChoices() throws {
        for shown in [false, true] {
            let app = launch()
            try choose(shown, app)
            XCUIDevice.shared.orientation = .landscapeLeft
            try assertSidebar(shown, app, "rotation-landscape-\(shown)")
            XCUIDevice.shared.orientation = .portrait
            try assertSidebar(shown, app, "rotation-portrait-\(shown)")
            app.terminate()
        }
    }

}
