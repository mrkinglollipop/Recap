import XCTest

final class DNAV2UITests: XCTestCase {
    @MainActor func testDeviceScreenshotsAndCalendarSelection() throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("DNAV2-shots")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let formatter = DateFormatter(); formatter.locale = Locale(identifier: "en_US")
        formatter.setLocalizedDateFormatFromTemplate("EEEEMMMMd")
        let yesterday = Calendar.current.date(byAdding: .day, value: -1, to: .now)!
        let yesterdayLabel = formatter.string(from: yesterday)
        // Capture the simulator's current appearance; the caller runs once in Light and once in Dark.
        for (size, category) in [("default", "UICTContentSizeCategoryL"), ("AX5", "UICTContentSizeCategoryAccessibilityXXXL")] {
            let app = XCUIApplication()
            app.launchArguments = ["-RecapSampleDay", "-RecapSampleOpenDay", "YES",
                                   "-UIPreferredContentSizeCategoryName", category]
            app.launch()
            let previous = app.buttons["day.previous"], next = app.buttons["day.next"], date = app.buttons["day.date"]
            XCTAssertTrue(previous.waitForExistence(timeout: 15), app.debugDescription)
            XCTAssertFalse(next.isEnabled)
            let suffix = "current-" + size
            try app.screenshot().pngRepresentation.write(to: folder.appendingPathComponent("device-day-" + suffix + ".png"))
            previous.tap()
            XCTAssertTrue(app.staticTexts["day.pending"].waitForExistence(timeout: 5), app.debugDescription)
            XCTAssertTrue(app.buttons["day.recap.sample-5"].exists || app.buttons["recaps.card.sample-5"].exists, "the unwritten day's recap is on the page (folded) or in the list beside it")
            XCTAssertFalse(previous.isEnabled); XCTAssertTrue(next.isEnabled)
            try app.screenshot().pngRepresentation.write(to: folder.appendingPathComponent("device-unwritten-" + suffix + ".png"))
            next.tap(); XCTAssertFalse(next.isEnabled)
            date.tap()
            XCTAssertTrue(app.navigationBars["Choose a day"].waitForExistence(timeout: 5), app.debugDescription)
            try app.debugDescription.write(to: folder.appendingPathComponent("device-picker-" + suffix + ".txt"), atomically: true, encoding: .utf8)
            try app.screenshot().pngRepresentation.write(to: folder.appendingPathComponent("device-picker-" + suffix + ".png"))
            let recordingDate = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", yesterdayLabel)).firstMatch
            XCTAssertTrue(recordingDate.waitForExistence(timeout: 5), app.debugDescription)
            recordingDate.tap()
            XCTAssertTrue(app.staticTexts["day.pending"].waitForExistence(timeout: 5), app.debugDescription)
            XCTAssertFalse(previous.isEnabled); XCTAssertTrue(next.isEnabled)
            app.terminate()
        }
    }

    @MainActor func testHomeDayPreviousNextSwipeAndPicker() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-RecapSampleDay"]
        app.launch()
        let heading = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND label BEGINSWITH %@", "recaps.day.", "Today")).firstMatch
        XCTAssertTrue(heading.waitForExistence(timeout: 15), app.debugDescription)
        XCTAssertTrue(app.staticTexts["Day summary"].firstMatch.exists)
        heading.tap()
        let previous = app.buttons["day.previous"], next = app.buttons["day.next"]
        XCTAssertTrue(previous.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(previous.isEnabled); XCTAssertFalse(next.isEnabled)
        previous.tap()
        XCTAssertTrue(app.staticTexts["day.pending"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["day.recap.sample-5"].exists || app.buttons["recaps.card.sample-5"].exists, "An unwritten day exposes its recap")
        XCTAssertFalse(previous.isEnabled); XCTAssertTrue(next.isEnabled)
        XCTAssertTrue(next.label.hasPrefix("Next day, "))
        next.tap()
        XCTAssertTrue(previous.waitForExistence(timeout: 5)); XCTAssertFalse(next.isEnabled)
        // Swipe the header, avoiding Home's split-view sidebar and vertical recap scrolling.
        let header = app.buttons["day.date"]
        header.swipeRight()
        XCTAssertTrue(app.staticTexts["day.pending"].waitForExistence(timeout: 5), app.debugDescription)
        header.swipeLeft()
        XCTAssertFalse(next.isEnabled)
        header.tap()
        XCTAssertTrue(app.navigationBars["Choose a day"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Dots mark days with recordings."].exists)
        app.buttons["Close"].tap()
        XCTAssertTrue(header.waitForExistence(timeout: 5))
        app.buttons["day.back"].tap()
        let days = app.buttons["recaps.days"]
        XCTAssertTrue(days.waitForExistence(timeout: 5)); days.tap()
        XCTAssertTrue(header.waitForExistence(timeout: 5)); XCTAssertFalse(next.isEnabled)
    }
}
