import XCTest

/// PRF1 slice 3, on the synthetic preview database (`-F5AskScenario pt1a`): a detail added from ⋯ appears on the
/// page, touch and hold › Remove takes it away and Undo brings it back; Mark as Pet files the profile under Pets
/// and Mark as Person returns it to People.
final class PRF1ProfileUITests: XCTestCase {
    @MainActor private func launch() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-F5AskScenario", "pt1a", "-RecapSampleData", "YES", "-processing.onDeviceOnly", "YES"]
        app.launch()
        let later = app.buttons["Use Without an Account"]
        if later.waitForExistence(timeout: 5) { later.tap() }
        let item = app.buttons["People"].firstMatch
        XCTAssertTrue(item.waitForExistence(timeout: 15), app.debugDescription)
        item.tap()
        return app
    }
    @MainActor private func any(_ app: XCUIApplication, _ id: String) -> XCUIElement { app.descendants(matching: .any)[id].firstMatch }
    @MainActor @discardableResult private func reveal(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        let element = any(app, id)
        var tries = 0
        while !(element.exists && element.isHittable) && tries < 5 { app.swipeUp(); tries += 1 }
        XCTAssertTrue(element.waitForExistence(timeout: 3), "\(id): " + app.debugDescription)
        return element
    }
    @MainActor private func back(_ app: XCUIApplication) {
        let side = any(app, "BackButton")
        if side.waitForExistence(timeout: 3) { side.tap() } else { app.navigationBars.buttons.firstMatch.tap() }
    }
    @MainActor private func fill(_ field: XCUIElement, _ text: String, in app: XCUIApplication) {
        field.tap()
        let tip = app.buttons["Continue"]
        if tip.waitForExistence(timeout: 2) { tip.tap() }
        field.typeText(text)
    }

    @MainActor func testAddRemoveUndoDetail() throws {
        continueAfterFailure = false
        let app = launch()
        reveal(app, "person.Ray").tap()
        any(app, "person.more").tap()
        app.buttons["Add Detail"].tap()
        let fields = app.alerts.textFields
        XCTAssertTrue(fields.element(boundBy: 1).waitForExistence(timeout: 5), app.debugDescription)
        fill(fields.element(boundBy: 0), "Coffee", in: app)
        fill(fields.element(boundBy: 1), "Oat milk", in: app)
        app.alerts.buttons["Add"].tap()

        let row = reveal(app, "profile.fact.coffee")
        row.press(forDuration: 1.2)
        app.buttons["Remove"].firstMatch.tap()
        XCTAssertTrue(any(app, "profile.fact.coffee").waitForNonExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(any(app, "profile.add").exists, "an empty profile offers Add detail")

        app.buttons["Undo"].tap()
        XCTAssertTrue(any(app, "profile.fact.coffee").waitForExistence(timeout: 5), app.debugDescription)
    }

    @MainActor func testMarkAsPetFilesUnderPetsAndMarkAsPersonReturns() throws {
        continueAfterFailure = false
        let app = launch()
        reveal(app, "person.Ray").tap()
        any(app, "person.more").tap()
        any(app, "person.type").tap()
        any(app, "profile.type.pet").tap()
        XCTAssertTrue(app.buttons["Undo"].waitForExistence(timeout: 5), app.debugDescription)
        back(app)
        XCTAssertTrue(app.staticTexts["Pets"].waitForExistence(timeout: 5), app.debugDescription)
        reveal(app, "person.Ray")

        reveal(app, "person.Ray").tap()
        any(app, "person.more").tap()
        any(app, "person.type").tap()
        any(app, "profile.type.person").tap()
        back(app)
        XCTAssertTrue(app.staticTexts["Pets"].waitForNonExistence(timeout: 5), app.debugDescription)
    }
}
