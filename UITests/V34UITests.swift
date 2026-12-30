import XCTest

final class V34UITests: XCTestCase {
    @MainActor func testDayHeadersOpenTheDayAndHomeHasNoSubtitle() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-RecapSampleDay"]
        app.launch()
        let today = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND label BEGINSWITH %@", "recaps.day.", "Today")).firstMatch
        XCTAssertTrue(today.waitForExistence(timeout: 15), app.debugDescription)
        XCTAssertFalse(app.staticTexts["Sample day"].exists)
        XCTAssertFalse(app.staticTexts["Updated just now"].exists)
        let pendant = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Pendant, ")).firstMatch
        XCTAssertTrue(pendant.isHittable, "Animated pendant remains a usable toolbar button")
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("V34-shots")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try app.screenshot().pngRepresentation.write(to: folder.appendingPathComponent("native-ui-home.png"))
        today.tap()
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label == %@", "Most of today went to the deck and the club. Dan settled the deck plan in the back yard, the science lab moved to Thursday, and you priced lumber for the raised beds.")).firstMatch.waitForExistence(timeout: 5), app.debugDescription)
        let back = app.navigationBars.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Recaps")).firstMatch
        // The Duo side column exposes the system back control by identifier, without a label.
        let systemBack = app.buttons["BackButton"]
        if systemBack.exists { systemBack.tap() }
        else if back.exists { back.tap() }
        else if app.buttons["Back to Recaps"].exists { app.buttons["Back to Recaps"].tap() }
        XCTAssertTrue(today.waitForExistence(timeout: 5), app.debugDescription)
        let yesterday = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND label BEGINSWITH %@", "recaps.day.", "Yesterday")).firstMatch
        for _ in 0..<4 { if yesterday.isHittable { break }; app.scrollViews.firstMatch.swipeUp() }
        XCTAssertTrue(yesterday.isHittable, app.debugDescription)
        yesterday.tap()
        XCTAssertTrue(app.staticTexts["day.pending"].waitForExistence(timeout: 5), app.debugDescription)
    }
}
