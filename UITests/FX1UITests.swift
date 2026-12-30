import XCTest

/// Run on the assigned Duo twice, using Device Hub's physical Closed/Open controls.
/// Synthetic Ask/People fixtures never use a provider, saved key or owner database.
final class FX1UITests: XCTestCase {
    @MainActor private func launch(_ scenario: String = "pt1a", largest: Bool = false) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-F5AskScenario", scenario, "-RecapSampleData", "YES", "-account.recordNow", "YES", "-processing.onDeviceOnly", "YES",
                               "-UIPreferredContentSizeCategoryName", largest ? "UICTContentSizeCategoryAccessibilityXXXL" : "UICTContentSizeCategoryL"]
        app.launch()
        let later = app.buttons["Use Without an Account"]
        if later.waitForExistence(timeout: 3) { later.tap() }
        return app
    }
    @MainActor private func any(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.descendants(matching: .any)[id].firstMatch
    }
    @MainActor private func evidence(_ name: String, _ app: XCUIApplication) {
        let frame = app.windows.firstMatch.frame
        let pose = frame.width > 700 ? "unfolded" : "folded"
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let directory = root.appendingPathComponent("build/fx1-evidence")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let path = directory.appendingPathComponent(pose + "-" + name)
        try? ("Window: \(frame)\n" + app.debugDescription).write(to: path.appendingPathExtension("txt"), atomically: true, encoding: .utf8)
        let screen = pose == "unfolded" ? (XCUIScreen.screens.last ?? .main) : .main
        try? screen.screenshot().pngRepresentation.write(to: path.appendingPathExtension("png"))
        print("FX1 \(pose) \(name) window=\(frame)")
    }
    @MainActor func testWorkingDismissSwipeAndClose() throws { try dismissRunning("working") }
    @MainActor func testStreamingDismissSwipeAndClose() throws { try dismissRunning("streaming-held") }

    @MainActor private func dismissRunning(_ scenario: String) throws {
        let app = launch(scenario)
        let cancel = any(app, "ask.cancel")
        XCTAssertTrue(cancel.waitForExistence(timeout: 25), app.debugDescription)
        let input = any(app, "ask.question")
        XCTAssertTrue(input.waitForExistence(timeout: 5))
        input.tap(); input.typeText("Keep my draft")
        // Defocus the composer so the native grabber drag dismisses the sheet rather than just the keyboard.
        app.swipeDown()
        evidence(scenario + "-before-dismiss", app)
        let grabber = any(app, "Sheet Grabber")
        XCTAssertTrue(grabber.exists, app.debugDescription)
        for _ in 0..<2 where cancel.exists {
            grabber.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
                .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.98)))
        }
        XCTAssertTrue(cancel.waitForNonExistence(timeout: 5), "Sheet must dismiss from its native grabber: " + app.debugDescription)
        evidence(scenario + "-swipe-dismissed", app)
        let open = any(app, "ask.open")
        XCTAssertTrue(open.waitForExistence(timeout: 5), app.debugDescription)
        open.tap()
        XCTAssertTrue(cancel.waitForExistence(timeout: 5), "Request must still run after swipe dismissal")
        XCTAssertEqual(input.value as? String, "Keep my draft")
        XCTAssertTrue(app.staticTexts["Make a deck plan."].exists, "Same exchange")
        if scenario == "streaming-held" {
            XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Cedar boards")).firstMatch.waitForExistence(timeout: 8), "Streamed text survives dismissal")
        }
        evidence(scenario + "-swipe-reopened", app)
        any(app, "ask.close").tap()
        XCTAssertTrue(cancel.waitForNonExistence(timeout: 5), "Close dismisses without cancelling")
        evidence(scenario + "-close-dismissed", app)
        open.tap()
        XCTAssertTrue(cancel.waitForExistence(timeout: 5), "Request must still run after Close")
        XCTAssertEqual(input.value as? String, "Keep my draft")
        if scenario == "streaming-held" {
            XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Cedar boards")).firstMatch.exists, "Streamed text survives Close")
        }
        evidence(scenario + "-close-reopened", app)
        cancel.tap()
        XCTAssertTrue(cancel.waitForNonExistence(timeout: 8), "Only Cancel stops the request")
        XCTAssertTrue(any(app, "ask.kept").waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertEqual(input.value as? String, "Keep my draft")
        evidence(scenario + "-cancel-keeps-progress", app)
    }

    @MainActor func testSelectionRowBlankMiddleToggles() throws {
        let app = launch()
        for (tab, prefix, names) in [("People", "people", ["Dan", "Daniel"]), ("Topics", "topics", ["Deck rebuild", "Garden beds"])] {
            let tabButton = app.buttons[tab].firstMatch
            XCTAssertTrue(tabButton.waitForExistence(timeout: 20), app.debugDescription)
            tabButton.tap()
            any(app, prefix + ".select").tap()
            let merge = any(app, prefix + ".merge")
            XCTAssertFalse(merge.isEnabled)
            for (index, name) in names.enumerated() {
                let id = (tab == "People" ? "person." : "topic.") + name
                let row = any(app, id)
                XCTAssertTrue(row.waitForExistence(timeout: 5), app.debugDescription)
                // A real coordinate touch in the empty middle, away from text and circles.
                row.coordinate(withNormalizedOffset: CGVector(dx: 0.65, dy: 0.5)).tap()
                XCTAssertTrue(app.navigationBars["\(index + 1) selected"].waitForExistence(timeout: 3), app.debugDescription)
                XCTAssertEqual(merge.isEnabled, index == 1)
                evidence(prefix + "-middle-\(index + 1)", app)
            }
            let first = any(app, (tab == "People" ? "person." : "topic.") + names[0])
            first.coordinate(withNormalizedOffset: CGVector(dx: 0.65, dy: 0.5)).tap()
            XCTAssertTrue(app.navigationBars["1 selected"].waitForExistence(timeout: 3))
            XCTAssertFalse(merge.isEnabled)
            evidence(prefix + "-middle-deselected", app)
            app.buttons["Done"].tap()
        }
    }

    /// Settings › Pendant › Button: Tap and Double Tap show their default actions (Bookmark, Pause or Resume) and VoiceOver
    /// reads each row's title and chosen action; at the largest text size the rows use the stacked layout and still open
    /// the choices.
    @MainActor func testPendantButtonDefaultAndLargest() throws {
        for largest in [false, true] {
            let app = launch(largest: largest)
            XCTAssertTrue(app.buttons["Settings"].waitForExistence(timeout: 25), app.debugDescription)
            app.buttons["Settings"].tap()
            let pendant = app.buttons.matching(NSPredicate(format: "label == %@", "Pendant")).firstMatch
            XCTAssertTrue(pendant.waitForExistence(timeout: 15), app.debugDescription)
            pendant.tap()
            XCTAssertTrue(app.navigationBars["Pendant"].waitForExistence(timeout: 15), app.debugDescription)
            let form = app.collectionViews.firstMatch
            let tap = any(app, "pendant.button.1"), double = any(app, "pendant.button.2")
            for _ in 0..<45 {
                if double.exists && double.frame.minY > 85 && double.frame.maxY < app.windows.firstMatch.frame.maxY - 20 { break }
                form.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.75))
                    .press(forDuration: 0.05, thenDragTo: form.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.4)))
            }
            XCTAssertTrue(tap.exists && double.exists, app.debugDescription)
            evidence(largest ? "pendant-AX5" : "pendant-default", app)
            XCTAssertEqual(tap.label, "Tap")
            XCTAssertEqual(tap.value as? String, "Bookmark", "Tap defaults to Bookmark")
            XCTAssertEqual(double.label, "Double Tap")
            XCTAssertEqual(double.value as? String, "Pause or Resume", "Double tap defaults to Pause or Resume")
            if largest {
                let window = app.windows.firstMatch.frame
                XCTAssertGreaterThanOrEqual(double.frame.minX, window.minX, "The row fits the window at the largest size")
                XCTAssertLessThanOrEqual(double.frame.maxX, window.maxX, "The row fits the window at the largest size")
                XCTAssertGreaterThan(double.frame.minY, tap.frame.maxY - 1, "Tap and Double Tap do not overlap")
                double.tap()
                XCTAssertTrue(app.buttons["Bookmark"].waitForExistence(timeout: 5), app.debugDescription)
                XCTAssertTrue(app.buttons["New Conversation"].exists, app.debugDescription)
                evidence("pendant-AX5-choices", app)
            }
            app.terminate()
        }
    }
}
