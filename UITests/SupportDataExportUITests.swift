import XCTest

final class SupportDataExportUITests: XCTestCase {
    @MainActor func testDiagnosticsExportPresentsShareSheetAndCancels() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-RecapImportBench", "1", "-RecapSupportExportFixture", "-PND1State", "disconnected", "-processing.onDeviceOnly", "YES"]
        app.launch()
        XCTAssertTrue(app.buttons["Settings"].waitForExistence(timeout: 25))
        app.buttons["Settings"].tap()
        let about = app.buttons["About"]
        for _ in 0..<6 { if about.isHittable { break }; app.collectionViews.firstMatch.swipeUp() }
        XCTAssertTrue(about.isHittable); about.tap()
        app.buttons["Diagnostics"].tap()
        let transcription = app.buttons.matching(identifier: "Transcription").allElementsBoundByIndex
            .filter { $0.exists && $0.frame.width > 0 }.max { $0.frame.minX < $1.frame.minX }
        try XCTUnwrap(transcription).tap()
        XCTAssertTrue(app.navigationBars["Transcripts"].waitForExistence(timeout: 10))
        let export = app.buttons["Export Data for Support"]
        let transcriptList = try XCTUnwrap(app.collectionViews.allElementsBoundByIndex
            .filter { $0.exists && $0.frame.width > 0 }.max { $0.frame.minX < $1.frame.minX })
        for _ in 0..<8 { if export.isHittable { break }; transcriptList.swipeUp() }
        XCTAssertTrue(export.isHittable, app.debugDescription)
        transcriptList.swipeUp()
        XCTAssertTrue(app.staticTexts["A copy of your conversations, transcripts and settings, without audio. Share it only with people you trust."].exists)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "DBX1 Diagnostics export"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        export.tap()
        let caption = app.otherElements["LP.CaptionBar.TopCaption"]
        XCTAssertTrue(caption.waitForExistence(timeout: 20), app.debugDescription)
        XCTAssertTrue(caption.label.hasPrefix("Recap-data-"))
        let close = app.buttons["header.closeButton"]
        XCTAssertTrue(close.waitForExistence(timeout: 20), app.debugDescription)
        let share = XCTAttachment(screenshot: app.screenshot())
        share.name = "DBX1 system share sheet"
        share.lifetime = .keepAlways
        add(share)
        close.tap()
        XCTAssertTrue(close.waitForNonExistence(timeout: 10))
        XCTAssertTrue(export.waitForExistence(timeout: 10))
        XCTAssertTrue(export.isEnabled)
        XCTAssertTrue(export.isHittable)
    }
}
