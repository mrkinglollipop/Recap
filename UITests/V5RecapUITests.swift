import XCTest

@MainActor final class V5RecapUITests: XCTestCase {
    /// A recap with 3+ titled sections offers a Sections menu; picking one scrolls its heading into view.
    func testSectionsMenuJumpsToHeading() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--ctx2-sample", "-account.recordNow", "YES", "-processing.onDeviceOnly", "YES"]
        app.launch()
        let card = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'recaps.card.'")).firstMatch
        XCTAssertTrue(card.waitForExistence(timeout: 45), app.debugDescription)
        card.tap()
        let menu = app.descendants(matching: .any)["recap.sections"].firstMatch
        XCTAssertTrue(menu.waitForExistence(timeout: 15), app.debugDescription)
        XCTAssertEqual(menu.label, "Sections")
        menu.tap()
        let title = "Kitchen showroom visit"
        let pick = app.buttons[title].firstMatch
        XCTAssertTrue(pick.waitForExistence(timeout: 5), app.debugDescription)
        pick.tap()
        let heading = app.staticTexts[title].firstMatch
        // No screen capture here: unfolded, the shared helper picks the outer display, which the simulator can report inactive.
        let window = app.windows.firstMatch.frame
        let arrived = NSPredicate { _, _ in heading.exists && heading.isHittable && heading.frame.minY < window.minY + window.height * 0.45 }
        XCTAssertEqual(XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: arrived, object: nil)], timeout: 5), .completed,
                       "heading near the top after the jump: \(heading.frame) in \(window)")
    }

    func testHeaderBookmarkAndFixedMoreOrder() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--nc1-sample"]
        app.launch()
        let card = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "A discussion to keep,")).firstMatch
        XCTAssertTrue(card.waitForExistence(timeout: 15), app.debugDescription)
        card.tap()
        let share = app.buttons["recap.share"].firstMatch
        let more = app.buttons["recap.more"]
        XCTAssertTrue(share.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(more.isHittable)
        // The header shows the bookmark only once set; this sample isn't bookmarked.
        XCTAssertFalse(app.buttons["conversation.bookmark"].firstMatch.exists, app.debugDescription)
        XCTAssertFalse(app.buttons["recap.topics"].exists)
        try capture(app, "native-header")
        more.tap()
        let menu = app.collectionViews.containing(.button, identifier: "Fix").firstMatch
        XCTAssertTrue(menu.waitForExistence(timeout: 5), app.debugDescription)
        let file = menu.buttons["Bookmark"].firstMatch
        let combine = menu.buttons["Fix"].firstMatch
        // MENU1: Share has its own button beside ⋯, so the menu doesn't repeat it, and the whole menu fits on screen.
        XCTAssertFalse(menu.buttons["Share"].firstMatch.exists, app.debugDescription)
        for action in [file, combine] { XCTAssertTrue(action.exists, app.debugDescription) }
        XCTAssertLessThan(file.frame.minY, combine.frame.minY)
        try capture(app, "native-more-menu")
        combine.tap()
        app.buttons["Not a Conversation"].firstMatch.tap()
        XCTAssertTrue(app.buttons["Background noise"].firstMatch.waitForExistence(timeout: 5))
    }

    private func capture(_ app: XCUIApplication, _ name: String) throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("V5-shots")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let unfolded = app.windows.firstMatch.frame.width > 700
        let screen = unfolded ? XCUIScreen.screens.last ?? .main : .main
        let filename = name + (unfolded ? "-unfolded" : "-folded")
        try screen.screenshot().pngRepresentation.write(to: folder.appendingPathComponent(filename + ".png"))
        try app.debugDescription.write(to: folder.appendingPathComponent(filename + "-tree.txt"), atomically: true, encoding: .utf8)
    }
}
