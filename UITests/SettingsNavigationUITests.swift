import XCTest
import UIKit

/// Runs against the real Home presentation, with no account, key, or provider request.
/// Set the pinned Duo's hinge before running this class in Debug or Release.
final class SettingsNavigationUITests: XCTestCase {
    /// Calendar layout is checked in the real scene: synthetic folded/unfolded windows do not
    /// relocate iPhone Duo's system toolbar to their invented geometry.
    /// Settings redo, part 2: Use Calendar moved from Rules to Sources. At the largest type the switch and
    /// its explanation stay clear of the navigation bar, and Rules keeps only rules.
    @MainActor func testCalendarContextInSourcesClearsTheNavigationBar() throws {
        let app = try launchSettings(extraArguments: ["-UIPreferredContentSizeCategoryName", UIContentSizeCategory.accessibilityExtraExtraExtraLarge.rawValue])
        try tapRow("Sources", app)
        XCTAssertTrue(app.navigationBars["Sources"].waitForExistence(timeout: 8), app.debugDescription)
        let calendar = app.switches["calendar.useForConversations"]
        XCTAssertTrue(calendar.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertGreaterThan(calendar.frame.width, 0)
        let bar = app.navigationBars["Sources"].frame
        XCTAssertFalse(bar.intersects(calendar.frame), "The navigation bar must not cover Use Calendar")
        let footer = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Recap reads only what you turn on")).firstMatch
        XCTAssertTrue(footer.exists, app.debugDescription)
        evidence("calendar-context", app)
        try backToSettingsIfFolded(app)
        try tapRow("Routines", app)
        XCTAssertTrue(app.navigationBars["Routines"].waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertFalse(app.switches["calendar.useForConversations"].exists, "Use Calendar lives only in Sources")
        app.terminate()
    }

    @MainActor func testHomeSidebarChoiceAndRelaunch() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-RecapSampleData", "NO", "-account.recordNow", "YES", "-processing.onDeviceOnly", "YES"]
        app.launch()
        XCTAssertTrue(app.buttons["Recaps"].firstMatch.waitForExistence(timeout: 25))
        if app.windows.firstMatch.frame.width > 600 {
            if app.buttons["Show Sidebar"].isHittable { app.buttons["Show Sidebar"].tap() }
            let hide = app.buttons["Hide Sidebar"]
            XCTAssertTrue(hide.waitForExistence(timeout: 8), app.debugDescription)
            evidence("home-default", app)
            hide.tap()
            XCTAssertTrue(app.buttons["Show Sidebar"].waitForExistence(timeout: 8), app.debugDescription)
            app.activate()
            XCTAssertTrue(app.buttons["Show Sidebar"].exists, "Keep the owner's choice for this session")
            evidence("home-hidden", app)
            app.terminate()
            app.launch()
            XCTAssertTrue(app.buttons["Show Sidebar"].waitForExistence(timeout: 15), "Relaunch keeps the owner's hidden choice")
            XCTAssertFalse(app.buttons["Settings"].isHittable)
            evidence("home-relaunched-hidden", app)
            app.buttons["Show Sidebar"].tap()
            XCTAssertTrue(app.buttons["Settings"].waitForExistence(timeout: 8))
            app.terminate()
            app.launch()
            XCTAssertTrue(app.buttons["Hide Sidebar"].waitForExistence(timeout: 15), "Relaunch also keeps the owner's shown choice")
            XCTAssertTrue(app.buttons["Settings"].isHittable)
            evidence("home-relaunched-shown", app)
        } else {
            XCTAssertTrue(app.buttons["Settings"].exists)
            XCTAssertFalse(app.buttons["Hide Sidebar"].exists)
            evidence("home-default", app)
        }
    }

    @MainActor func testSmallScreensAndRepeatedListSelection() throws {
        let app = try launchSettings()
        for title in ["Privacy & Data", "Notifications", "Reminders", "About", "Spending", "Sources", "Privacy & Data"] {
            try tapRow(title, app)
            observe(title, app)
            if title == "Privacy & Data" { XCTAssertTrue(app.switches["privacy.onDeviceOnly"].exists) }
            if title == "Notifications" { XCTAssertTrue(app.switches["Evening Recap"].exists) }
            if title == "Reminders" { XCTAssertTrue(app.buttons["None"].exists) }
            if title == "About" { XCTAssertTrue(app.buttons["Diagnostics"].exists) }
            try backToSettingsIfFolded(app)
        }
        app.buttons["Close"].firstMatch.tap()
        app.buttons["Settings"].tap()
        try tapRow("About", app)
        observe("About", app)
    }

    @MainActor func testRulesThenAIThenSources() throws {
        let app = try launchSettings()
        try openPlace(app)
        try backToSettingsIfFolded(app)
        // Imports left Settings for Home's More menu (TextImportUITests opens it there).
        XCTAssertFalse(app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Imports")).firstMatch.exists)
        for title in ["AI", "Transcription", "Sources"] {
            try tapRow(title, app)
            observe(title, app)
            try backToSettingsIfFolded(app)
        }
    }

    @MainActor func testAboutDiagnosticsDestinations() throws {
        let app = try launchSettings()
        try tapRow("About", app)
        app.buttons["Diagnostics"].tap()
        XCTAssertTrue(app.navigationBars["Diagnostics"].waitForExistence(timeout: 8), app.debugDescription)
        let navigationBarCount = app.navigationBars.count
        for (row, title) in [("Capture", "Capture"), ("Microphone", "Microphone"), ("Transcription", "Transcripts"), ("Smoothness", "Smoothness")] {
            let destination = app.buttons.matching(identifier: row).allElementsBoundByIndex
                .filter { $0.exists && $0.frame.width > 0 }.max { $0.frame.minX < $1.frame.minX }
            try XCTUnwrap(destination, app.debugDescription).tap()
            XCTAssertTrue(app.navigationBars[title].waitForExistence(timeout: 8), app.debugDescription)
            XCTAssertEqual(app.navigationBars.count, navigationBarCount, "Diagnostics uses the Settings navigation stack")
            evidence("diagnostics-" + row, app)
            let back = app.buttons.matching(identifier: "BackButton").allElementsBoundByIndex.first { $0.isHittable }
            try XCTUnwrap(back, app.debugDescription).tap()
            XCTAssertTrue(app.navigationBars["Diagnostics"].waitForExistence(timeout: 8), app.debugDescription)
        }
    }

    @MainActor private func launchSettings(extraArguments: [String] = []) throws -> XCUIApplication {
        continueAfterFailure = true
        let app = XCUIApplication()
        app.launchArguments = ["-RecapSampleData", "NO", "-account.recordNow", "YES", "-processing.onDeviceOnly", "YES"] + extraArguments
        app.launch()
        XCTAssertTrue(app.buttons["Recaps"].firstMatch.waitForExistence(timeout: 25))
        if app.buttons["Show Sidebar"].isHittable { app.buttons["Show Sidebar"].tap() }
        XCTAssertTrue(app.buttons["Settings"].waitForExistence(timeout: 25), app.debugDescription)
        evidence("home", app)
        app.buttons["Settings"].tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 12), app.debugDescription)
        return app
    }

    @MainActor private func openPlace(_ app: XCUIApplication) throws {
        try tapRow("Routines", app)
        XCTAssertTrue(app.navigationBars["Routines"].waitForExistence(timeout: 8), app.debugDescription)
        app.buttons["recordingRules.add"].tap()
        // New Routine opens the builder; Add Step opens the trigger list.
        XCTAssertTrue(app.buttons["routine.addStep"].waitForExistence(timeout: 8), app.debugDescription)
        app.buttons["routine.addStep"].tap()
        app.buttons["Place"].tap()
        XCTAssertTrue(app.navigationBars["Place"].waitForExistence(timeout: 8), app.debugDescription)
        evidence("place-editor", app)
        app.buttons["Cancel"].firstMatch.tap()
        XCTAssertTrue(app.buttons["routine.addStep"].waitForExistence(timeout: 8), app.debugDescription)
        app.buttons["Cancel"].firstMatch.tap()
        evidence("place-dismissed", app)
    }

    @MainActor private func tapRow(_ title: String, _ app: XCUIApplication) throws {
        let row = title == "Routines" ? app.buttons["recordingRules.settings"]
            : title == "Sources" ? app.buttons["settings.sources"]
            : app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", title)).firstMatch
        let window = app.windows.firstMatch.frame
        for _ in 0..<16 {
            if row.exists && row.frame.width > 0 && row.frame.minY > 85 && row.frame.maxY < window.maxY - 20 { break }
            let form = app.collectionViews.firstMatch
            guard form.exists else { break }
            let down = row.exists ? row.frame.minY < 85 : title == "Routines"
            form.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.55))
                .press(forDuration: 0.05, thenDragTo: form.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: down ? 0.78 : 0.32)))
        }
        guard row.exists, row.frame.width > 0, row.frame.minY > 85, row.frame.maxY < window.maxY - 20 else {
            XCTFail("Row \(title) is not fully visible: \(app.debugDescription)"); return
        }
        XCTAssertTrue(row.isEnabled, "\(title) should not be disabled without an import flow")
        // Duo's inner display sometimes has no AX activation point despite a valid visible frame.
        // Tap the actual row's center with XCTest; the destination-title assertions still prove the touch worked.
        row.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
    }

    @MainActor private func backToSettingsIfFolded(_ app: XCUIApplication) throws {
        if app.windows.firstMatch.frame.width < 600 {
            let back = app.buttons.matching(identifier: "BackButton").allElementsBoundByIndex.first { $0.isHittable }
            try XCTUnwrap(back, app.debugDescription).tap()
        }
    }

    @MainActor private func observe(_ title: String, _ app: XCUIApplication) {
        let shown = app.navigationBars[title].waitForExistence(timeout: 5)
        evidence("after-" + title, app)
        XCTAssertTrue(shown, "Expected \(title) to replace the detail: \(app.debugDescription)")
        XCTAssertTrue(app.navigationBars[title].exists, "The detail must stay open")
    }

    @MainActor private func evidence(_ name: String, _ app: XCUIApplication) {
        let pose = app.windows.firstMatch.frame.width > 600 ? "unfolded" : "folded"
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let directory = root.appendingPathComponent("SOA-shots/native")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let path = directory.appendingPathComponent(pose + "-" + name.replacingOccurrences(of: " ", with: "-") + "-" + UUID().uuidString)
        try? app.debugDescription.write(to: path.appendingPathExtension("txt"), atomically: true, encoding: .utf8)
        let screen = pose == "unfolded" ? (XCUIScreen.screens.last ?? .main) : .main
        try? screen.screenshot().pngRepresentation.write(to: path.appendingPathExtension("png"))
        print("SOA \(pose) \(name): \(app.navigationBars.allElementsBoundByIndex.map(\.identifier))")
    }
}
