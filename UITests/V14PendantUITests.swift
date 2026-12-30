import XCTest

final class V14PendantUITests: XCTestCase {
    @MainActor func testSheetUsesPlainStatesAndDone() throws {
        for (fixture, title) in [("recording", "Recording"), ("paused", "Paused"), ("disconnected", "Not Connected"), ("unpaired", "Pair Your Pendant"), ("updating", "Updating")] {
            let app = XCUIApplication()
            app.launchArguments = ["-RecapImportBench", "1", "-PND1State", fixture]
            app.launch()
            let pendant = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Pendant, ")).firstMatch
            XCTAssertTrue(pendant.waitForExistence(timeout: 15)); pendant.tap()
            XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", title)).firstMatch.waitForExistence(timeout: 8), app.debugDescription)
            XCTAssertEqual(app.navigationBars.matching(identifier: "Pendant").count, 1)
            let done = app.buttons["Done"]
            XCTAssertTrue(done.exists)
            let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("V14-shots")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try app.screenshot().pngRepresentation.write(to: folder.appendingPathComponent("native-pendant-\(fixture).png"))
            try app.debugDescription.write(to: folder.appendingPathComponent("native-pendant-\(fixture).txt"), atomically: true, encoding: .utf8)
            if fixture != "updating" {
                done.tap(); XCTAssertTrue(pendant.waitForExistence(timeout: 5))
            }
            app.terminate()
        }
    }
}
