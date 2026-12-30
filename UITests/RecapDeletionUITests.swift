import XCTest

/// Real system-control taps. The companion unit tests cover the production storage action and range values.
final class RecapDeletionUITests: XCTestCase {
    @MainActor func testFoldedDefaultDeleteFlows() throws { try checkFlows(label: "folded-default") }
    @MainActor func testFoldedLargestDeleteFlows() throws { try checkFlows(label: "folded-largest") }
    @MainActor func testUnfoldedDefaultDeleteFlows() throws { try checkFlows(label: "unfolded-default") }
    @MainActor func testUnfoldedLargestDeleteFlows() throws { try checkFlows(label: "unfolded-largest") }

    @MainActor private func checkFlows(label: String) throws {
        let app = XCUIApplication()
        app.launchArguments = ["-RecapSampleData", "YES", "-DL1DeleteSample", "YES"]
        app.launch()
        let garden = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Garden plans,")).firstMatch
        XCTAssertTrue(garden.waitForExistence(timeout: 15), app.debugDescription)
        reveal(garden, in: app, identifier: nil)
        garden.press(forDuration: 0.8)
        capture(app, label + "-card-menu")
        app.buttons["Delete"].firstMatch.tap()
        let alert = app.alerts.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 5), app.debugDescription)
        capture(app, label + "-recording-confirm")
        alert.buttons["Cancel"].tap()
        XCTAssertTrue(garden.exists, "Cancel retains the recording")
        garden.press(forDuration: 0.8)
        app.buttons["Delete"].firstMatch.tap()
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        alert.buttons["Delete"].tap()
        XCTAssertTrue(garden.waitForNonExistence(timeout: 5), "Delete removes the chosen recording")

        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Deck plans,")).firstMatch.tap()
        let select = app.buttons["Select Lines"].firstMatch
        app.buttons["recap.more"].tap()
        XCTAssertTrue(select.waitForExistence(timeout: 5), app.debugDescription)
        select.tap()
        let second = app.buttons["recap.line.2"].firstMatch
        reveal(second, in: app, identifier: "recap.line.2")
        second.tap()
        XCTAssertTrue(app.buttons["recap.line.1"].firstMatch.isSelected)
        XCTAssertTrue(second.isSelected)
        XCTAssertFalse(app.buttons["recap.line.3"].firstMatch.isSelected)
        capture(app, label + "-range-selection")
        deleteSelectedLines(app)
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        XCTAssertTrue(alert.staticTexts["Delete 2 lines?"].exists)
        capture(app, label + "-range-confirm")
        alert.buttons["Cancel"].tap()
        XCTAssertTrue(app.buttons["recap.line.1"].firstMatch.exists)
        XCTAssertTrue(app.buttons["recap.line.2"].firstMatch.exists)
        app.buttons["recap.more"].tap()
        XCTAssertTrue(app.buttons["Cancel Selection"].firstMatch.exists, "Cancelling confirmation keeps the selection")
        app.buttons["Cancel Selection"].firstMatch.tap()
        XCTAssertFalse(app.buttons["Delete selected lines"].exists)
        XCTAssertTrue(app.buttons["recap.line.1"].firstMatch.exists, "Cancelling selection retains the words")
        app.buttons["recap.more"].tap()
        select.tap()
        second.tap()
        deleteSelectedLines(app)
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        alert.buttons["Delete"].tap()
        XCTAssertTrue(app.buttons["recap.line.1"].firstMatch.waitForNonExistence(timeout: 5))
        XCTAssertFalse(app.buttons["recap.line.2"].firstMatch.exists)
        XCTAssertTrue(app.buttons["recap.line.3"].firstMatch.exists, "Unselected words survive")
        XCTAssertFalse(app.buttons["Cancel Selection"].exists)
        capture(app, label + "-remaining-line")
    }

    @MainActor private func deleteSelectedLines(_ app: XCUIApplication) {
        // v5-audit: Delete is the selection's only action; it must sit in the bar, not behind a second "More".
        let action = app.buttons["Delete selected lines"].firstMatch
        XCTAssertTrue(action.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(action.isHittable, app.debugDescription)
        XCTAssertFalse(app.buttons["BottomOverflowBarButtonItem"].exists, "Selection must not push Delete into an overflow menu")
        action.tap()
    }

    @MainActor private func reveal(_ element: XCUIElement, in app: XCUIApplication, identifier: String?) {
        for _ in 0..<4 where !element.isHittable {
            let scroll = identifier.map { app.scrollViews.containing(.button, identifier: $0).firstMatch } ?? app.scrollViews.firstMatch
            scroll.swipeUp()
        }
        XCTAssertTrue(element.isHittable, app.debugDescription)
    }

    @MainActor private func capture(_ app: XCUIApplication, _ name: String) {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("DL1-shots")
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            // The main screen is the inactive cover after unfolding; the last active screen is the inner display.
            let screen = name.hasPrefix("unfolded") ? (XCUIScreen.screens.last ?? .main) : .main
            try screen.screenshot().pngRepresentation.write(to: folder.appendingPathComponent("native-" + name + ".png"))
            try app.debugDescription.write(to: folder.appendingPathComponent("native-" + name + "-tree.txt"), atomically: true, encoding: .utf8)
        } catch { XCTFail("Could not save native evidence: \(error)") }
    }
}
