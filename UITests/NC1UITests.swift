import XCTest

/// Real native controls in the isolated DEBUG sample. Storage, training and queue behavior
/// use real database tests in NC1Tests; no account, audio capture or provider is started here.
final class NC1UITests: XCTestCase {
    @MainActor private func launch() -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication(); app.launchArguments = ["--nc1-sample"]; app.launch()
        XCTAssertTrue(card(app).waitForExistence(timeout: 15), app.debugDescription)
        return app
    }
    @MainActor private func card(_ app: XCUIApplication) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "A discussion to keep,")).firstMatch
    }
    @MainActor private func choose(_ reason: String, in app: XCUIApplication) {
        let choice = app.buttons[reason].firstMatch
        XCTAssertTrue(choice.waitForExistence(timeout: 5), app.debugDescription)
        choice.tap()
        XCTAssertTrue(app.buttons["toast.undo"].waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(app.staticTexts["Hidden from Recaps"].exists)
    }
    @MainActor private func undo(_ app: XCUIApplication) {
        app.buttons["toast.undo"].tap()
        XCTAssertTrue(card(app).waitForExistence(timeout: 5), app.debugDescription)
    }
    @MainActor private func swipePicker(_ app: XCUIApplication) {
        card(app).swipeLeft()
        let action = app.buttons["conversation.hide-reason"]
        XCTAssertTrue(action.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertEqual(action.label, "Not a Conversation")
        action.tap()
    }
    @MainActor func testContextPickerAndUndo() throws {
        let app = launch()
        card(app).press(forDuration: 0.8)
        app.buttons["Not a Conversation"].firstMatch.tap()
        for reason in ["TV or media", "Background noise", "Brief exchange", "Just me talking", "Other"] {
            XCTAssertTrue(app.buttons[reason].firstMatch.waitForExistence(timeout: 5), app.debugDescription)
        }
        capture(app, "context-picker")
        choose("TV or media", in: app); capture(app, "context-hidden-undo"); undo(app)
    }
    @MainActor func testSwipeReasonsShowAgainUndoAndDetail() throws {
        let app = launch()
        for reason in ["TV or media", "Background noise", "Brief exchange", "Just me talking", "Other"] {
            swipePicker(app)
            capture(app, "swipe-picker-" + reason.replacingOccurrences(of: " ", with: "-"))
            choose(reason, in: app); undo(app)
        }
        swipePicker(app); choose("TV or media", in: app)
        let show = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Show hidden")).firstMatch
        XCTAssertTrue(show.waitForExistence(timeout: 5), app.debugDescription); show.tap()
        let hidden = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Not a conversation,")).firstMatch
        XCTAssertTrue(hidden.waitForExistence(timeout: 5), app.debugDescription); hidden.tap()
        let more = app.buttons["recap.more"]
        XCTAssertTrue(more.waitForExistence(timeout: 5), app.debugDescription)
        more.tap(); app.buttons["Fix"].firstMatch.tap(); app.buttons["Show in Recaps"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts["Back in Recaps"].waitForExistence(timeout: 5), app.debugDescription)
        capture(app, "shown-again")
        app.buttons["toast.undo"].tap()
        more.tap(); app.buttons["Fix"].firstMatch.tap()
        XCTAssertTrue(app.buttons["Show in Recaps"].firstMatch.waitForExistence(timeout: 5), app.debugDescription)
        app.buttons["Show in Recaps"].firstMatch.tap()
        more.tap(); app.buttons["Fix"].firstMatch.tap(); app.buttons["Not a Conversation"].firstMatch.tap()
        XCTAssertTrue(app.buttons["Background noise"].firstMatch.waitForExistence(timeout: 5), app.debugDescription)
        capture(app, "detail-picker"); choose("Background noise", in: app)
        app.buttons["toast.undo"].tap()
        more.tap(); app.buttons["Fix"].firstMatch.tap()
        XCTAssertTrue(app.buttons["Not a Conversation"].firstMatch.waitForExistence(timeout: 5), app.debugDescription)
    }
    @MainActor private func capture(_ app: XCUIApplication, _ name: String) {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("NC1-shots")
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try XCUIScreen.main.screenshot().pngRepresentation.write(to: folder.appendingPathComponent("native-" + name + ".png"))
            try app.debugDescription.write(to: folder.appendingPathComponent("native-" + name + ".txt"), atomically: true, encoding: .utf8)
        } catch { XCTFail("Could not save screenshot: \(error)") }
    }
}
