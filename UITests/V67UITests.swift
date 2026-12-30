import XCTest

@MainActor final class V67UITests: XCTestCase {
    func testTranscriptTapsAndOnePlayerRow() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-RecapSampleData", "YES", "-account.recordNow", "YES", "-processing.onDeviceOnly", "YES",
                               "-RecapSampleOpen", "0", "-SB5Speakers", "3"]
        app.launch()
        let transcript = app.buttons["Transcript"].firstMatch
        XCTAssertTrue(transcript.waitForExistence(timeout: 30), app.debugDescription)
        transcript.tap()
        let line = app.buttons["recap.line.1"]
        XCTAssertTrue(line.waitForExistence(timeout: 10), app.debugDescription)
        line.tap()
        let toggle = app.buttons["recap.playback.toggle"]
        XCTAssertEqual(toggle.label, "Pause audio")
        line.tap()
        XCTAssertEqual(toggle.label, "Play audio")
        line.tap()
        XCTAssertEqual(toggle.label, "Pause audio")
        let speed = app.buttons["recap.playback.speed"]
        let slider = app.sliders["Playback position"]
        XCTAssertTrue(toggle.isHittable)
        XCTAssertTrue(slider.isHittable)
        XCTAssertTrue(speed.isHittable)
        XCTAssertEqual(toggle.frame.midY, speed.frame.midY, accuracy: 2)
        XCTAssertEqual(toggle.frame.midY, slider.frame.midY, accuracy: 2)
        let y = toggle.frame.minY
        app.scrollViews.containing(.button, identifier: "recap.line.1").firstMatch.swipeUp()
        XCTAssertEqual(toggle.frame.minY, y, accuracy: 1)
        speed.tap()
        let faster = app.buttons["1.5×"].firstMatch
        XCTAssertTrue(faster.waitForExistence(timeout: 5), app.debugDescription)
        faster.tap()
        XCTAssertEqual(speed.value as? String, "1.5 times")
        slider.adjust(toNormalizedSliderPosition: 0.5)
        XCTAssertEqual(toggle.label, "Pause audio")
        toggle.tap()
        XCTAssertEqual(toggle.label, "Play audio")
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("V67-shots")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let pose = app.windows.firstMatch.frame.width > 700 ? "unfolded" : "folded"
        let screen = pose == "unfolded" ? XCUIScreen.screens.last ?? .main : .main
        try screen.screenshot().pngRepresentation.write(to: folder.appendingPathComponent("native-\(pose).png"))
        try app.debugDescription.write(to: folder.appendingPathComponent("native-\(pose).txt"), atomically: true, encoding: .utf8)
    }
}
