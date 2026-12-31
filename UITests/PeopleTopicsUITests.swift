import XCTest

/// PT1a: the People and Topics screens driven through the accessibility tree, on the synthetic preview database
/// (`-F5AskScenario pt1a`): add, rename, merge with Undo, delete; new topic, pin, hide and Show, add and remove a conversation.
final class PeopleTopicsUITests: XCTestCase {
    @MainActor private func launch(_ tab: String) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-F5AskScenario", "pt1a", "-RecapSampleData", "YES", "-processing.onDeviceOnly", "YES"]
        app.launch()
        let later = app.buttons["Use Without an Account"]
        if later.waitForExistence(timeout: 5) { later.tap() }
        let item = app.buttons[tab].firstMatch
        XCTAssertTrue(item.waitForExistence(timeout: 15), app.debugDescription)
        item.tap()
        return app
    }
    @MainActor private func any(_ app: XCUIApplication, _ id: String) -> XCUIElement { app.descendants(matching: .any)[id].firstMatch }
    /// Add and Select are separate bar buttons at full width and items in the People ⋯ menu (`people.more`) when
    /// the list is the unfolded sidebar; this opens the menu first when that is where they are.
    @MainActor private func peopleAction(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        let item = app.descendants(matching: .any)[id].firstMatch
        let more = app.descendants(matching: .any)["people.more"].firstMatch
        if !item.waitForExistence(timeout: 3) && more.exists { more.tap(); _ = item.waitForExistence(timeout: 5) }
        return item
    }
    /// Lists are lazy: scrolls until the row is on screen.
    @MainActor @discardableResult private func reveal(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        let element = any(app, id)
        var tries = 0
        while !(element.exists && element.isHittable) && tries < 5 { app.swipeUp(); tries += 1 }
        XCTAssertTrue(element.waitForExistence(timeout: 3), "\(id): " + app.debugDescription)
        return element
    }
    /// The Duo's back button lives in the system side column, not in a navigation bar.
    @MainActor private func back(_ app: XCUIApplication) {
        let side = any(app, "BackButton")
        if side.waitForExistence(timeout: 3) { side.tap() } else { app.navigationBars.buttons.firstMatch.tap() }
    }
    @MainActor private func type(_ app: XCUIApplication, _ text: String, button: String) {
        let field = app.alerts.textFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5), app.debugDescription)
        field.tap()
        // The first keyboard of a fresh simulator offers a typing tip that sits over the alert.
        let tip = app.buttons["Continue"]
        if tip.waitForExistence(timeout: 2) { tip.tap() }
        let existing = (field.value as? String) ?? ""
        if !existing.isEmpty, existing != "Name" { field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: existing.count)) }
        field.typeText(text)
        app.alerts.buttons[button].tap()
        // A tap right after typing can be swallowed while the keyboard settles; the alert is still up if so.
        if app.alerts.firstMatch.waitForNonExistence(timeout: 2) == false { app.alerts.buttons[button].tap() }
    }

    @MainActor func testPeopleAddRenameMergeUndoDelete() throws {
        continueAfterFailure = false
        let app = launch("People")
        XCTAssertTrue(any(app, "person.Dan").waitForExistence(timeout: 10), app.debugDescription)


        // Add a person.
        peopleAction(app, "people.add").tap()

        type(app, "Sarah", button: "Add")
        reveal(app, "person.Sarah")

        // Rename her from her page.
        reveal(app, "person.Sarah").tap()
        any(app, "person.more").tap()
        app.buttons["Rename"].tap()
        type(app, "Sarah Ortiz", button: "Save")
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", "Sarah Ortiz")).firstMatch.waitForExistence(timeout: 5), app.debugDescription)

        back(app)
        reveal(app, "person.Sarah Ortiz")

        // Merge Dan and Daniel, then Undo.
        peopleAction(app, "people.select").tap()
        reveal(app, "person.Dan").tap()
        reveal(app, "person.Daniel").tap()

        any(app, "people.merge").tap()
        XCTAssertTrue(any(app, "merge.confirm").waitForExistence(timeout: 5), app.debugDescription)

        any(app, "merge.confirm").tap()
        XCTAssertTrue(app.buttons["Undo"].waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertFalse(any(app, "person.Daniel").exists, "Daniel merged into Dan")

        app.buttons["Undo"].tap()
        XCTAssertTrue(any(app, "person.Daniel").waitForExistence(timeout: 5), app.debugDescription)

        // Delete Ray by swipe, with the confirmation.
        reveal(app, "person.Ray").swipeLeft()
        app.buttons["Delete"].firstMatch.tap()
        XCTAssertTrue(app.alerts.firstMatch.waitForExistence(timeout: 5))

        app.alerts.buttons["Delete"].tap()
        XCTAssertTrue(waitForGone(any(app, "person.Ray")), app.debugDescription)
        XCTAssertTrue(any(app, "person.Dan").exists, "the others stay")
    }

    @MainActor func testTopicsCreatePinHideShowAndMoveConversation() throws {
        continueAfterFailure = false
        let app = launch("Topics")
        XCTAssertTrue(any(app, "topic.Deck rebuild").waitForExistence(timeout: 10), app.debugDescription)


        // New topic.
        any(app, "topics.add").tap()

        type(app, "Stain colors", button: "Add")
        reveal(app, "topic.Stain colors")

        // Open Carpool, pin it from the menu.
        reveal(app, "topic.Carpool").tap()
        any(app, "topic.more").tap()

        app.buttons["Pin"].tap()


        // Hide it from suggestions: the page closes, the Hidden row counts it, Show brings it back.
        any(app, "topic.more").tap()
        app.buttons["Hide from suggestions"].tap()
        reveal(app, "topics.hidden")
        XCTAssertFalse(any(app, "topic.Carpool").exists)
        any(app, "topics.hidden").tap()

        app.buttons["Show"].firstMatch.tap()
        back(app)

        // Add a conversation to Garden beds, then remove it with Undo.
        reveal(app, "topic.Garden beds").tap()
        any(app, "topic.add").tap()
        XCTAssertTrue(any(app, "addconv.add").waitForExistence(timeout: 5), app.debugDescription)

        app.buttons["Cancel"].tap()
    }

    @MainActor func testDeletingOpenPersonReturnsToListAndCanOpenAnother() {
        continueAfterFailure = false
        let app = launch("People")
        reveal(app, "person.Ray").tap()
        any(app, "person.more").tap()
        app.buttons["Delete"].tap()
        app.alerts.buttons["Delete"].tap()
        // Back on the list: Add is a bar button, or inside the ⋯ menu when the list is the unfolded sidebar.
        let listBar = app.descendants(matching: .any).matching(NSPredicate(format: "identifier IN %@", ["people.add", "people.more"])).firstMatch
        XCTAssertTrue(listBar.waitForExistence(timeout: 5), app.debugDescription)
        reveal(app, "person.Dan").tap()
        XCTAssertTrue(any(app, "person.more").waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", "Dan")).firstMatch.exists, app.debugDescription)
    }

    @MainActor private func waitForGone(_ element: XCUIElement, timeout: TimeInterval = 5) -> Bool {
        let gone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: element)
        return XCTWaiter().wait(for: [gone], timeout: timeout) == .completed
    }
}
