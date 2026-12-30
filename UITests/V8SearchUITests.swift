import XCTest

final class V8SearchUITests: XCTestCase {
    @MainActor func testRecapsSearchAtTopEmptyNoResultsAndOpenLine() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-RecapSampleDay"]
        app.launch()
        let field = app.searchFields["Search recaps"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 15), app.debugDescription)
        XCTAssertTrue(field.isHittable, "The list exposes search without a round toolbar button")
        XCTAssertFalse(app.buttons["Search"].exists)
        capture(app, "native-recaps-search-field")
        field.tap()
        XCTAssertFalse(app.staticTexts["No Results"].exists, "nothing shows until there is a query")
        field.typeText("xylophone\n")
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "No Results")).firstMatch.waitForExistence(timeout: 5), app.debugDescription)
        capture(app, "native-recaps-no-results")
        field.tap()
        field.buttons["Clear text"].tap()
        field.typeText("cedar\n")
        XCTAssertTrue(app.staticTexts["2 conversations"].waitForExistence(timeout: 5), app.debugDescription)
        let line = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "search.hit.")).firstMatch
        XCTAssertTrue(line.waitForExistence(timeout: 5))
        capture(app, "native-recaps-results")
        line.tap()
        XCTAssertTrue(app.buttons["recap.more"].waitForExistence(timeout: 8), app.debugDescription)
        capture(app, "native-search-open-line")
    }

    /// A result's quote opens the line silently, and its time chip plays from there. On the folded Duo, Back restores
    /// the query and its results.
    @MainActor func testTimeChipPlaysAndBackKeepsTheQuery() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-RecapSampleDay", "-account.recordNow", "YES", "-processing.onDeviceOnly", "YES"]
        app.launch()
        // As the verify tour: a field on some layouts, a minimized search item on the folded Duo.
        let names = ["Search", "Search recaps"]
        let named = NSPredicate(format: "label IN %@ OR identifier IN %@ OR placeholderValue == %@", names, names, "Search recaps")
        let field = app.searchFields.matching(named).firstMatch
        let entry = app.descendants(matching: .any).matching(NSCompoundPredicate(andPredicateWithSubpredicates: [
            NSPredicate(format: "elementType == %lu OR elementType == %lu",
                        XCUIElement.ElementType.searchField.rawValue, XCUIElement.ElementType.button.rawValue), named
        ])).firstMatch
        XCTAssertTrue(entry.waitForExistence(timeout: 45), app.debugDescription)
        if entry.elementType != .searchField { entry.tap() }
        XCTAssertTrue(field.waitForExistence(timeout: 10), app.debugDescription)
        field.tap(); field.typeText("cedar")
        let keyboardSearch = app.keyboards.firstMatch.buttons["Search"].firstMatch
        XCTAssertTrue(keyboardSearch.waitForExistence(timeout: 5)); keyboardSearch.tap()
        let quote = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "search.hit.")).firstMatch
        XCTAssertTrue(quote.waitForExistence(timeout: 10), app.debugDescription)
        let play = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "search.play.")).firstMatch
        XCTAssertTrue(play.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(play.label.hasPrefix("Play from "), play.label)
        capture(app, "native-search-results-two-intents")
        quote.tap()
        XCTAssertTrue(app.buttons["recap.more"].waitForExistence(timeout: 10), app.debugDescription)
        capture(app, "native-search-quote-opened")
        let back = app.buttons["BackButton"].firstMatch
        if app.windows.firstMatch.frame.width < 700 {
            XCTAssertTrue(back.waitForExistence(timeout: 5), app.debugDescription)
            back.tap()
            XCTAssertTrue(quote.waitForExistence(timeout: 10), "query and results back after Back: \(app.debugDescription)")
            capture(app, "native-search-back-keeps-query")
        }
        XCTAssertTrue(play.waitForExistence(timeout: 5), app.debugDescription)
        play.tap()
        XCTAssertTrue(app.buttons["recap.more"].waitForExistence(timeout: 10), app.debugDescription)
        capture(app, "native-search-play-opened")
    }

    @MainActor func testFilesSearchFiltersAndClears() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-F5AskScenario", "files", "-RecapSampleData", "YES", "-processing.onDeviceOnly", "YES"]
        app.launch()
        let tab = app.buttons["Files"].firstMatch
        XCTAssertTrue(tab.waitForExistence(timeout: 15))
        tab.tap()
        // Organize part 1: the Files tab holds folders; what Ask made is its "Made by Ask" row.
        let madeByAsk = app.descendants(matching: .any)["files.madeByAsk"].firstMatch
        if app.descendants(matching: .any)["files.unfiled"].firstMatch.waitForExistence(timeout: 5) {
            for _ in 0..<4 where !(madeByAsk.exists && madeByAsk.isHittable) { app.swipeUp() }
            madeByAsk.tap()
        }
        let field = app.searchFields["Search files"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 10), app.debugDescription)
        field.tap(); field.typeText("deck\n")
        XCTAssertTrue(app.buttons["Actions for Deck plan"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Actions for Garden notes"].exists)
        capture(app, "native-files-filtered")
        field.tap(); field.buttons["Clear text"].tap(); field.typeText("xylophone\n")
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "No Results")).firstMatch.waitForExistence(timeout: 5), app.debugDescription)
        field.tap(); field.buttons["Clear text"].tap()
        let close = app.navigationBars.buttons["Close"].firstMatch
        XCTAssertTrue(close.waitForExistence(timeout: 3), app.debugDescription)
        close.tap()
        XCTAssertTrue(app.buttons["Actions for Garden notes"].waitForExistence(timeout: 5), app.debugDescription)
    }

    @MainActor private func capture(_ app: XCUIApplication, _ name: String) {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("V8-shots")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? app.screenshot().pngRepresentation.write(to: folder.appendingPathComponent(name + ".png"))
        try? app.debugDescription.write(to: folder.appendingPathComponent(name + "-tree.txt"), atomically: true, encoding: .utf8)
    }
}
