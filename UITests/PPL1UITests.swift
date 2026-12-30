import XCTest

@MainActor final class PPL1UITests: XCTestCase {
    private func launch(_ mixed: Bool = false) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-RecapSampleData", "YES", "-account.recordNow", "YES", "-processing.onDeviceOnly", "YES", "-RecapSampleOpen", "0", "-F5AskScenario", "pt1a", "-SB5Speakers", mixed ? "11" : "3", "-SB5Guesses"] + (mixed ? ["-PPL1People"] : [])
        app.launch()
        return app
    }
    private func guess(_ app: XCUIApplication) -> XCUIElement {
        app.buttons.matching(identifier: "recap.person.chip").matching(NSPredicate(format: "label == %@", "Me, not sure")).firstMatch
    }
    private func capture(_ app: XCUIApplication, _ name: String) throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("PPL1-shots")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let unfolded = app.windows.firstMatch.frame.width > 700
        let screen = unfolded ? XCUIScreen.screens.last ?? .main : .main
        let file = "native-" + (unfolded ? "unfolded-" : "folded-") + name
        try screen.screenshot().pngRepresentation.write(to: folder.appendingPathComponent(file + ".png"))
        try app.debugDescription.write(to: folder.appendingPathComponent(file + "-tree.txt"), atomically: true, encoding: .utf8)
    }
    func testNativeToolbarDoesNotCoverSummary() throws {
        let app = launch()
        XCTAssertTrue(guess(app).waitForExistence(timeout: 15))
        let summary = app.staticTexts["Cedar, stairs and footings."].firstMatch
        XCTAssertTrue(summary.waitForExistence(timeout: 8))
        try capture(app, "toolbar")
        for identifier in ["recap.share", "recap.more"] {
            let control = app.buttons[identifier].firstMatch
            XCTAssertTrue(control.isHittable)
            XCTAssertFalse(control.frame.insetBy(dx: 1, dy: 1).intersects(summary.frame), "Native toolbar overlaps summary")
        }
    }
    func testGuessOpensConfirmationSheet() throws {
        let app = launch()
        XCTAssertTrue(guess(app).waitForExistence(timeout: 15)); guess(app).tap()
        XCTAssertTrue(app.buttons["speaker.confirm"].waitForExistence(timeout: 5))
        try capture(app, "guess-sheet")
        app.buttons["speaker.confirm"].tap()
        XCTAssertTrue(app.staticTexts["Confirmed Me"].firstMatch.waitForExistence(timeout: 8))
    }
    func testLongPressOtherAndDismissUndo() throws {
        for dismiss in [false, true] {
            let app = launch()
            XCTAssertTrue(guess(app).waitForExistence(timeout: 15)); guess(app).press(forDuration: 1.2)
            try capture(app, dismiss ? "dismiss-menu" : "not-person-menu")
            if dismiss { app.buttons["Dismiss"].firstMatch.tap() }
            else {
                app.buttons["Not a Person"].firstMatch.tap()
                app.buttons["Other"].firstMatch.tap()
            }
            XCTAssertTrue(app.staticTexts[dismiss ? "Voice dismissed" : "Other"].firstMatch.waitForExistence(timeout: 8))
            app.buttons["Undo"].firstMatch.tap()
            XCTAssertTrue(guess(app).waitForExistence(timeout: 8))
            app.terminate()
        }
    }
    func testDismissAllUnknownsReopenFromChipAndMoreAndRestore() throws {
        let app = launch(true)
        let chip = app.buttons["recap.people.others"]
        XCTAssertTrue(chip.waitForExistence(timeout: 15)); chip.press(forDuration: 1.2)
        app.buttons["Dismiss"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts["6 voices · Dismissed"].firstMatch.waitForExistence(timeout: 8))
        XCTAssertEqual(chip.label, "6 other voices")
        try capture(app, "handled-chip")
        chip.tap()
        XCTAssertTrue(app.navigationBars["Voices in this conversation"].waitForExistence(timeout: 8))
        for _ in 0..<5 {
            if app.buttons["Restore voice"].firstMatch.isHittable { break }
            app.collectionViews.firstMatch.swipeUp()
        }
        XCTAssertTrue(app.buttons["Restore voice"].firstMatch.exists)
        app.buttons["Cancel"].tap()
        app.buttons["recap.more"].tap()
        app.buttons["Voices in this conversation"].firstMatch.tap()
        XCTAssertTrue(app.navigationBars["Voices in this conversation"].waitForExistence(timeout: 8))
        for _ in 0..<5 {
            if app.buttons["Restore voice"].firstMatch.isHittable { break }
            app.collectionViews.firstMatch.swipeUp()
        }
        try capture(app, "reopened-handled-voices")
        app.buttons["Restore voice"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts["Voice restored"].firstMatch.waitForExistence(timeout: 8))
        app.buttons["Undo"].firstMatch.tap()
        XCTAssertTrue(app.buttons["Restore voice"].firstMatch.waitForExistence(timeout: 8))
    }
    func testOtherAppliesToUnnamedVoiceAndListUpdatesImmediately() throws {
        let app = launch(true)
        let chip = app.buttons["recap.people.others"]
        XCTAssertTrue(chip.waitForExistence(timeout: 15)); chip.tap()
        XCTAssertTrue(app.navigationBars["Voices in this conversation"].waitForExistence(timeout: 8))
        let voice = app.buttons["Voice 69"].firstMatch
        for _ in 0..<5 {
            if voice.isHittable { break }
            app.collectionViews.firstMatch.swipeUp()
        }
        XCTAssertTrue(voice.isHittable); voice.press(forDuration: 1.2)
        app.buttons["Not a Person"].firstMatch.tap()
        app.buttons["Other"].firstMatch.tap()
        let other = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Other")).firstMatch
        XCTAssertTrue(other.waitForExistence(timeout: 8))
        XCTAssertFalse(app.buttons["Voice 69"].exists)
        try capture(app, "other-voice-updated")
        app.buttons["Mark as Person"].firstMatch.tap()
        XCTAssertTrue(voice.waitForExistence(timeout: 8))
        app.buttons["toast.undo"].firstMatch.tap()
        XCTAssertTrue(other.waitForExistence(timeout: 8))
    }
    func testUnknownChipOpensReview() throws {
        let app = launch(true)
        let chip = app.buttons["recap.people.others"]
        XCTAssertTrue(chip.waitForExistence(timeout: 15)); XCTAssertEqual(chip.label, "6 unknown voices")
        try capture(app, "people-row")
        chip.tap()
        XCTAssertTrue(app.navigationBars["Voices in this conversation"].waitForExistence(timeout: 8))
    }
}
