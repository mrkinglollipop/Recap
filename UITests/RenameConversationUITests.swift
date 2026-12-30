import XCTest

/// Small additions A: Rename from Home's hold menu and from the recap's ⋯ menu, in the isolated DEBUG sample
/// (`--nc1-sample`). The journaled edit, its Undo and its survival across rewrites are covered by real database
/// tests in `ConversationRenameTests`; no account, capture or provider is started here.
final class RenameConversationUITests: XCTestCase {
    @MainActor private func launch() -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication(); app.launchArguments = ["--nc1-sample"]; app.launch()
        XCTAssertTrue(card(app, "A discussion to keep").waitForExistence(timeout: 15), app.debugDescription)
        return app
    }
    @MainActor private func card(_ app: XCUIApplication, _ title: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", title + ",")).firstMatch
    }
    @MainActor private func replaceTitle(in app: XCUIApplication, with title: String) {
        let alert = app.alerts["Rename Conversation"]
        XCTAssertTrue(alert.waitForExistence(timeout: 5), app.debugDescription)
        let field = alert.textFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertEqual(field.value as? String, "A discussion to keep", "the field starts with the current title")
        field.tap()
        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 30))
        XCTAssertFalse(alert.buttons["Rename"].isEnabled, "an empty title cannot be saved")
        field.typeText(title)
        alert.buttons["Rename"].tap()
    }

    @MainActor func testRenameFromHoldMenuShowsNewTitleAndUndoRestoresIt() throws {
        let app = launch()
        card(app, "A discussion to keep").press(forDuration: 0.8)
        let rename = app.buttons["conversation.rename"].firstMatch
        XCTAssertTrue(rename.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertEqual(rename.label, "Rename…")
        rename.tap()
        replaceTitle(in: app, with: "Kitchen plans")
        XCTAssertTrue(app.staticTexts["Renamed"].waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(card(app, "Kitchen plans").waitForExistence(timeout: 5), app.debugDescription)
        capture(app, "renamed-undo")
        app.buttons["toast.undo"].tap()
        XCTAssertTrue(card(app, "A discussion to keep").waitForExistence(timeout: 5), app.debugDescription)
    }

    @MainActor func testRenameIsFirstInItsSectionOfTheRecapMenu() throws {
        let app = launch()
        card(app, "A discussion to keep").tap()
        let more = app.buttons["recap.more"]
        XCTAssertTrue(more.waitForExistence(timeout: 5), app.debugDescription)
        more.tap()
        let rename = app.buttons["conversation.rename"].firstMatch
        XCTAssertTrue(rename.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertEqual(rename.label, "Rename")
        let combine = app.buttons["Fix"].firstMatch
        XCTAssertTrue(combine.exists, app.debugDescription)
        XCTAssertLessThan(rename.frame.minY, combine.frame.minY, "Rename leads the recap section, above the fixes")
        capture(app, "recap-more-rename")
        rename.tap()
        replaceTitle(in: app, with: "Kitchen plans")
        XCTAssertTrue(app.staticTexts["Renamed"].waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(app.staticTexts["Kitchen plans"].firstMatch.waitForExistence(timeout: 5), app.debugDescription)
    }

    @MainActor private func capture(_ app: XCUIApplication, _ name: String) {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("RENAME-shots")
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try XCUIScreen.main.screenshot().pngRepresentation.write(to: folder.appendingPathComponent(name + ".png"))
        } catch { XCTFail("Could not save screenshot: \(error)") }
    }
}
