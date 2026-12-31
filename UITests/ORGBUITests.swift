import XCTest

/// Explicit simulator fixture: four cards, one already in Kitchen remodel, and an empty Work folder tagged red; no owner
/// database or capture.
@MainActor final class ORGBUITests: XCTestCase {
    private func element(_ app: XCUIApplication, _ id: String) -> XCUIElement { app.descendants(matching: .any)[id].firstMatch }
    private func reveal(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        let card = element(app, id)
        // A page just pushed (a folder, Not in a Folder) is still animating in; give its cards a moment first.
        _ = card.waitForExistence(timeout: 5)
        for _ in 0..<8 {
            if card.exists && card.isHittable { return card }
            // Scroll in the list column only, leaving an open recap on the right alone.
            let scroll = app.scrollViews.firstMatch
            scroll.swipeUp()
        }
        XCTAssertTrue(card.exists, app.debugDescription)
        return card
    }
    private func launch() -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-F5AskScenario", "orgb", "-RecapSampleData", "YES", "-account.recordNow", "YES", "-processing.onDeviceOnly", "YES"]
        app.launch()
        let later = app.buttons["Use Without an Account"]
        if later.waitForExistence(timeout: 3) { later.tap() }
        // Home has no Select any more (it lives on Files pages), so wait for the fixture's first card instead.
        XCTAssertTrue(element(app, "recaps.card.10").waitForExistence(timeout: 20), app.debugDescription)
        return app
    }
    /// Files › Not in a Folder holds cards 10–12 (13 is already in Kitchen remodel); Select lives on that page.
    private func addThree(_ app: XCUIApplication) {
        openFiles(app)
        element(app, "files.unfiled").tap()
        XCTAssertTrue(element(app, "recaps.select").waitForExistence(timeout: 10), app.debugDescription)
        element(app, "recaps.select").tap()
        let action = element(app, "recaps.selection.action")
        XCTAssertFalse(action.isEnabled)
        for id in 10...12 { reveal(app, "recaps.card.\(id)").tap() }
        XCTAssertTrue(app.staticTexts["3 selected"].firstMatch.exists, app.debugDescription)
        action.tap()
        XCTAssertTrue(app.buttons["Kitchen remodel"].firstMatch.waitForExistence(timeout: 5))
        app.buttons["Kitchen remodel"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts["Filed 3 in Kitchen remodel"].firstMatch.waitForExistence(timeout: 3))
    }
    /// Organize part 1: folders live in the Files tab.
    private func openFiles(_ app: XCUIApplication) {
        let tab = app.buttons["Files"].firstMatch
        XCTAssertTrue(tab.waitForExistence(timeout: 5), app.debugDescription)
        tab.tap()
        // Already on a Files page (after addThree): go back to the Files list.
        let back = app.buttons["BackButton"].firstMatch
        if !element(app, "files.unfiled").waitForExistence(timeout: 3), back.exists { back.tap() }
        XCTAssertTrue(element(app, "files.unfiled").waitForExistence(timeout: 10), app.debugDescription)
    }
    private func openFolder(_ app: XCUIApplication, _ name: String, count: Int) {
        openFiles(app)
        let folder = app.buttons["\(name), \(count) \(count == 1 ? "conversation" : "conversations")"].firstMatch
        XCTAssertTrue(folder.waitForExistence(timeout: 5), app.debugDescription)
        folder.tap()
    }
    /// The hold menu's Colour row (a menu row is found by its title; its subtitle names the colours it has now).
    private func colourRow(_ app: XCUIApplication) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Color")).firstMatch
    }
    /// The hold menu's Colour row, then the colour in its sheet.
    private func tag(_ app: XCUIApplication, card id: Int, _ colour: String) {
        reveal(app, "recaps.card.\(id)").press(forDuration: 1.2)
        let row = colourRow(app)
        XCTAssertTrue(row.waitForExistence(timeout: 5), app.debugDescription)
        row.tap()
        let swatch = app.buttons[colour].firstMatch
        XCTAssertTrue(swatch.waitForExistence(timeout: 5), app.debugDescription)
        swatch.tap()
    }
    private func waitGone(_ element: XCUIElement, timeout: TimeInterval = 5) -> Bool {
        let gone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: element)
        return XCTWaiter().wait(for: [gone], timeout: timeout) == .completed
    }
    func testThreeSelectedCardsAppearInCollection() throws {
        let app = launch()
        addThree(app)
        openFolder(app, "Kitchen remodel", count: 4)
        for id in 10...13 { XCTAssertTrue(reveal(app, "recaps.card.\(id)").exists) }
        // Remove all three newly added cards, then Undo restores all three on this page.
        element(app, "recaps.select").tap()
        // Back to the top of the folder's list (a SwiftUI List is a collection view, not a scroll view).
        let list = app.collectionViews.firstMatch
        if list.exists { list.swipeDown() }
        for id in 10...12 { reveal(app, "recaps.card.\(id)").tap() }
        XCTAssertEqual(element(app, "recaps.selection.action").label, "Remove from Folder")
        element(app, "recaps.selection.action").tap()
        XCTAssertTrue(app.staticTexts["Removed 3 from Kitchen remodel"].firstMatch.waitForExistence(timeout: 3))
        app.buttons["Undo"].firstMatch.tap()
        for id in 10...13 { XCTAssertTrue(reveal(app, "recaps.card.\(id)").exists) }
    }
    func testAddUndoRemovesExactlyTheThreeNewMembers() throws {
        let app = launch()
        addThree(app)
        app.buttons["Undo"].firstMatch.tap()
        openFolder(app, "Kitchen remodel", count: 1)
        for id in 10...12 { XCTAssertFalse(element(app, "recaps.card.\(id)").exists) }
        XCTAssertTrue(reveal(app, "recaps.card.13").exists, "The original member stays")
    }
    /// A tag from the hold menu shows on the row (the dot is drawn; VoiceOver names it) and Undo takes it off.
    func testTagFromTheHoldMenuShowsOnTheRow() throws {
        let app = launch()
        let card = reveal(app, "recaps.card.10")
        XCTAssertFalse(card.label.contains("Tagged"), card.label)
        tag(app, card: 10, "Red")
        XCTAssertTrue(waitGone(app.buttons["Red"].firstMatch), "choosing a color closes the Color sheet")
        let tagged = NSPredicate(format: "label CONTAINS %@", "Tagged Red")
        XCTAssertTrue(XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: tagged, object: element(app, "recaps.card.10"))], timeout: 5) == .completed,
                      element(app, "recaps.card.10").label)
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "organize-tag-dot"; attachment.lifetime = .keepAlways; add(attachment)
        app.buttons["Undo"].firstMatch.tap()
        let untagged = NSPredicate(format: "NOT (label CONTAINS %@)", "Tagged")
        XCTAssertTrue(XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: untagged, object: element(app, "recaps.card.10"))], timeout: 5) == .completed)
    }
    /// The hold menu keeps every fix on one page and offers Colour. Its sheet has seven dots in one horizontal row:
    /// Red is fully visible first, and swiping (not tapping) brings Grey fully into the row's tappable area.
    func testHoldMenuColourSheetScrollsToGrey() throws {
        let app = launch()
        reveal(app, "recaps.card.10").press(forDuration: 1.2)
        let colour = colourRow(app)
        XCTAssertTrue(colour.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(app.buttons["Combine With…"].firstMatch.exists, "the fixes fit on the same menu page")
        XCTAssertTrue(app.buttons["Not a Conversation"].firstMatch.exists, "the final fix row fits on the same menu page")
        colour.tap()
        let row = element(app, "tags.row"), red = app.buttons["Red"].firstMatch, grey = app.buttons["Grey"].firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 5) && red.waitForExistence(timeout: 5) && grey.waitForExistence(timeout: 5),
                      app.debugDescription)
        let container = row.frame.insetBy(dx: -1, dy: -1)
        XCTAssertTrue(red.isHittable && container.contains(red.frame), "Red is not whole and tappable at the start: \(red.frame) in \(row.frame)")
        var swipes = 0
        repeat { row.swipeLeft(); swipes += 1 } while !(grey.isHittable && container.contains(grey.frame)) && swipes < 4
        XCTAssertTrue(row.exists, "a swipe on the colors closed the sheet: it acted as a tap")
        XCTAssertTrue(grey.isHittable && container.contains(grey.frame),
                      "Grey is not whole and tappable after \(swipes) swipes: \(grey.frame) in \(row.frame)")
        XCTAssertFalse(element(app, "recaps.card.10").label.contains("Tagged"), "a swipe tagged the card")
    }
    /// Filing from Not in a Folder takes the conversation off that list at once; Undo brings it back.
    func testFilingFromNotInAFolderRemovesItFromTheList() throws {
        let app = launch()
        openFiles(app)
        element(app, "files.unfiled").tap()
        XCTAssertTrue(reveal(app, "recaps.card.10").exists)
        XCTAssertFalse(element(app, "recaps.card.13").exists, "already in Kitchen remodel")
        element(app, "recaps.select").tap()
        reveal(app, "recaps.card.10").tap()
        element(app, "recaps.selection.action").tap()
        XCTAssertTrue(app.buttons["Kitchen remodel"].firstMatch.waitForExistence(timeout: 5))
        app.buttons["Kitchen remodel"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts["Filed 1 in Kitchen remodel"].firstMatch.waitForExistence(timeout: 3))
        XCTAssertTrue(waitGone(element(app, "recaps.card.10")), "a filed conversation leaves Not in a Folder")
        XCTAssertTrue(element(app, "recaps.card.11").exists)
        app.buttons["Undo"].firstMatch.tap()
        XCTAssertTrue(element(app, "recaps.card.10").waitForExistence(timeout: 5), "Undo puts it back on the list")
    }
    /// A folder tagged red contains whatever is tagged red, with nothing filed by hand.
    func testFolderTaggedRedContainsAConversationTaggedRed() throws {
        let app = launch()
        tag(app, card: 11, "Red")
        XCTAssertTrue(app.staticTexts["Tagged Red"].firstMatch.waitForExistence(timeout: 3), app.debugDescription)
        openFolder(app, "Work", count: 1)
        XCTAssertTrue(reveal(app, "recaps.card.11").exists, "tagged red, so it is in the red folder")
        XCTAssertFalse(element(app, "recaps.card.10").exists)
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "organize-red-folder"; attachment.lifetime = .keepAlways; add(attachment)
    }
}
