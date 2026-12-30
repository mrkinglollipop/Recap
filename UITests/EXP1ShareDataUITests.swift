import XCTest

final class EXP1ShareDataUITests: XCTestCase {
    @MainActor func testSettingsExportOffersSaveToFilesAndCancels() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-RecapSampleData", "NO", "-account.recordNow", "YES", "-processing.onDeviceOnly", "YES"]
        app.launch()
        defer { app.terminate() }
        XCTAssertTrue(app.buttons["Settings"].waitForExistence(timeout: 25), app.debugDescription)
        app.buttons["Settings"].tap()
        // Settings redo, part 2: the row lives in Privacy & Data.
        let privacy = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Privacy & Data")).firstMatch
        for _ in 0..<8 where !(privacy.exists && privacy.isHittable) { app.collectionViews.firstMatch.swipeUp() }
        XCTAssertTrue(privacy.isHittable, app.debugDescription)
        privacy.tap()
        XCTAssertTrue(app.navigationBars["Privacy & Data"].waitForExistence(timeout: 8), app.debugDescription)
        let row = app.buttons["settings.shareData"]
        // Unfolded, the detail list follows the sidebar's.
        let form = app.collectionViews.allElementsBoundByIndex.last ?? app.collectionViews.firstMatch
        for _ in 0..<16 {
            if row.exists && row.isHittable && row.frame.minY > 85 && row.frame.maxY < app.windows.firstMatch.frame.maxY - 20 { break }
            form.swipeUp()
        }
        XCTAssertTrue(row.isHittable, app.debugDescription)
        row.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        let caption = app.otherElements["LP.CaptionBar.TopCaption"]
        XCTAssertTrue(caption.waitForExistence(timeout: 20), app.debugDescription)
        XCTAssertTrue(caption.label.hasPrefix("Recap-data-"), caption.label)
        var save = app.buttons["Save to Files"]
        for _ in 0..<5 {
            if save.isHittable { break }
            app.swipeUp()
            save = app.buttons["Save to Files"]
        }
        XCTAssertTrue(save.isHittable, app.debugDescription)
        // The owner's report: the sheet appeared, then went straight back to the app once the copy was ready.
        // By now the activity list has loaded and the "Preparing copy…" row is gone; the sheet must still be up.
        XCTAssertFalse(caption.waitForNonExistence(timeout: 3), "The share sheet dismissed itself")
        XCTAssertTrue(save.isHittable, app.debugDescription)
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("EXP1-shots")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try app.screenshot().pngRepresentation.write(to: root.appendingPathComponent("native-share-save-to-files.png"))
        // Cancel the system sheet; no file is sent or saved to a cloud account.
        let close = app.buttons["header.closeButton"]
        XCTAssertTrue(close.isHittable, app.debugDescription)
        close.tap()
        XCTAssertTrue(close.waitForNonExistence(timeout: 10))
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        XCTAssertTrue(row.isEnabled)
    }
}
