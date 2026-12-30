import XCTest

@MainActor final class V10UITests: XCTestCase {
    func testReadingKeepsOnePlayerAndSidebarChoice() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-RecapSampleData", "YES", "-account.recordNow", "YES", "-processing.onDeviceOnly", "YES",
                               "-RecapSampleOpen", "0", "-SB5Speakers", "3"]
        app.launch()
        let transcript = app.buttons["Transcript"].firstMatch
        XCTAssertTrue(transcript.waitForExistence(timeout: 30), app.debugDescription)
        let wide = app.windows.firstMatch.frame.width >= 760
        if wide { app.buttons["Hide Sidebar"].tap() }
        transcript.tap()
        let line = app.buttons["recap.line.1"]
        XCTAssertTrue(line.waitForExistence(timeout: 10), app.debugDescription)
        line.tap()
        let toggle = app.buttons["recap.playback.toggle"]
        XCTAssertEqual(app.buttons.matching(identifier: "recap.playback.toggle").count, 1)
        XCTAssertEqual(toggle.label, "Pause audio")
        XCTAssertEqual(toggle.frame.midY, app.buttons["recap.playback.speed"].frame.midY, accuracy: 2)
        if wide {
            app.buttons["Show Sidebar"].tap()
            XCTAssertTrue(app.buttons["Transcript"].firstMatch.waitForExistence(timeout: 10))
            XCTAssertEqual(toggle.label, "Pause audio")
        }
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("V10-shots")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try XCUIScreen.main.screenshot().pngRepresentation.write(to: folder.appendingPathComponent("native-reading.png"))
        try app.debugDescription.write(to: folder.appendingPathComponent("native-reading.txt"), atomically: true, encoding: .utf8)
    }
}
