import XCTest

/// Synthetic F5 fixture only. These exercise the system menu/alerts and real navigation stack.
final class FilesUITests: XCTestCase {
    @MainActor private func launch() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-F5AskScenario", "files", "-RecapSampleData", "YES", "-processing.onDeviceOnly", "YES"]
        app.launch()
        let tab = app.buttons["Files"].firstMatch
        XCTAssertTrue(tab.waitForExistence(timeout: 15), app.debugDescription)
        tab.tap()
        // Organize part 1: the Files tab holds folders; what Ask made is its "Made by Ask" row.
        let madeByAsk = app.descendants(matching: .any)["files.madeByAsk"].firstMatch
        if app.descendants(matching: .any)["files.unfiled"].firstMatch.waitForExistence(timeout: 5) {
            // The last row of the list; at large text sizes it can start below the fold.
            for _ in 0..<4 where !(madeByAsk.exists && madeByAsk.isHittable) { app.swipeUp() }
            madeByAsk.tap()
        }
        XCTAssertTrue(app.buttons["Actions for Deck plan"].waitForExistence(timeout: 10), app.debugDescription)
        return app
    }
    @MainActor func testRenameCancelSaveDeleteCancelConfirmAndSource() throws {
        continueAfterFailure = false
        let app = launch()
        app.buttons["Actions for Deck plan"].tap()
        app.buttons["Rename"].tap()
        XCTAssertTrue(app.textFields["ask.file.rename.name"].waitForExistence(timeout: 3))

        app.buttons["Cancel"].tap()
        XCTAssertTrue(app.buttons["Actions for Deck plan"].exists)
        app.buttons["Actions for Deck plan"].tap(); app.buttons["Rename"].tap()
        let field = app.textFields["ask.file.rename.name"]
        field.tap()
        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: "Deck plan".count) + "Cedar plan")
        app.buttons["Save"].tap()
        XCTAssertTrue(app.buttons["Actions for Cedar plan"].waitForExistence(timeout: 5), app.debugDescription)

        let source = app.buttons["From Deck: planning and costs"].firstMatch
        XCTAssertTrue(source.exists, app.debugDescription)
        source.tap()
        XCTAssertTrue(app.staticTexts["Cedar, stairs and footings."].waitForExistence(timeout: 10), app.debugDescription)

        app.buttons["BackButton"].tap()
        XCTAssertTrue(app.buttons["Actions for Cedar plan"].waitForExistence(timeout: 5), app.debugDescription)
        app.buttons["Actions for Cedar plan"].tap(); app.buttons["Delete"].tap()

        app.buttons["Cancel"].tap()
        XCTAssertTrue(app.buttons["Actions for Cedar plan"].exists)
        app.buttons["Actions for Cedar plan"].tap(); app.buttons["Delete"].tap(); app.alerts.buttons["Delete"].tap()
        XCTAssertFalse(app.buttons["Actions for Cedar plan"].waitForExistence(timeout: 2))
        XCTAssertTrue(app.buttons["Actions for Garden notes"].exists)

    }
    @MainActor func testCaptureFilesAndActionsAtCurrentPoseAndTextSize() {
        continueAfterFailure = false
        let app = launch()
        capture(app, "files")
        app.swipeUp()
        XCTAssertTrue(app.staticTexts["Earlier"].exists, app.debugDescription)
        capture(app, "earlier")
        app.swipeDown()
        app.buttons["Actions for Deck plan"].tap()
        XCTAssertTrue(app.buttons["Rename"].waitForExistence(timeout: 3), app.debugDescription)
        XCTAssertTrue(app.buttons["Delete"].exists)
        capture(app, "actions")
        app.buttons["Rename"].tap()
        XCTAssertTrue(app.textFields["ask.file.rename.name"].waitForExistence(timeout: 3))
        capture(app, "rename")
        app.buttons["Cancel"].tap()
        app.buttons["Actions for Deck plan"].tap(); app.buttons["Delete"].tap()
        capture(app, "delete")
        app.buttons["Cancel"].tap()
    }
    @MainActor func testFileOpensDetailAndBackReturnsToRows() {
        continueAfterFailure = false
        let app = launch()
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Open file: Deck plan")).firstMatch.tap()
        XCTAssertTrue(app.staticTexts["Deck plan"].firstMatch.waitForExistence(timeout: 5), app.debugDescription)
        let previewText = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "Seal in spring.")).firstMatch
        let previewLoaded = previewText.waitForExistence(timeout: 10)
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "v9-native-file-preview"; attachment.lifetime = .keepAlways; add(attachment)
        XCTAssertTrue(previewLoaded, app.debugDescription)
        let back = app.buttons["BackButton"].firstMatch
        if back.exists { back.tap() } else { app.navigationBars.buttons.firstMatch.tap() }
        XCTAssertTrue(app.buttons["Actions for Deck plan"].waitForExistence(timeout: 5), app.debugDescription)
    }

    @MainActor private func capture(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = "fl1-" + name; attachment.lifetime = .keepAlways; add(attachment)
        let tree = XCTAttachment(string: app.debugDescription)
        tree.name = "fl1-" + name + "-tree"; tree.lifetime = .keepAlways; add(tree)
    }
}
