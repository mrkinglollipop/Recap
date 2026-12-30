import XCTest

/// Run on the pinned simulator at AX5. Value fixtures open no radio, account or provider.
final class FirmwareUpdateUITests: XCTestCase {
    @MainActor func testLargestTextWarningRemainsScrollableToExplicitLossAction() throws {
        let app = launch("legacy")
        XCTAssertTrue(app.staticTexts["Stored audio will be lost"].waitForExistence(timeout: 10))
        let button = app.buttons["Update anyway, stored audio will be lost"]
        for _ in 0..<4 { if button.isHittable { break }; app.scrollViews.firstMatch.swipeUp() }
        XCTAssertTrue(button.isHittable, app.debugDescription)
    }
    @MainActor func testCaptureLargestTextFolded() throws { try capture(pose: "folded") }
    @MainActor func testCapturePreparationFolded() throws { try capture(pose: "folded", names: ["prepare"]) }
    @MainActor func testRecaptureUnfoldedScrollStates() throws {
        try capture(pose: "unfolded", names: ["available", "legacy", "upload", "sync-error", "confirm-error", "battery", "bad-file", "offline", "install-error"])
    }
    @MainActor func testCaptureLargestTextUnfolded() throws { try capture(pose: "unfolded") }
    @MainActor private func launch(_ state: String) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-RecapImportBench", "1", "-FW1State", state]
        app.launch()
        return app
    }
    @MainActor private func capture(pose: String, names: [String] = ["idle", "checking", "current", "available", "legacy", "download", "sync", "prepare", "upload", "finish", "verify", "done", "cancelled", "battery", "offline", "bad-file", "sync-error", "install-error", "confirm-error"]) throws {
        continueAfterFailure = false
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("FW1-shots")
        for name in names {
            let app = launch(name)
            let scroll = app.scrollViews["firmware.update"]
            XCTAssertTrue(scroll.waitForExistence(timeout: 10))
            let texts = scroll.staticTexts.allElementsBoundByIndex
            let buttons = scroll.buttons.allElementsBoundByIndex
            let last = buttons.last ?? texts.last!
            // The scroll indicator describes the adjusted viewport; app.frame includes system chrome.
            // UIKit can place the rounded control edge one point below the indicator's end.
            let indicator = scroll.otherElements.matching(NSPredicate(format: "label BEGINSWITH %@", "Vertical scroll bar")).firstMatch
            let bottom = indicator.exists ? indicator.frame.maxY + 1 : scroll.frame.maxY
            var step = 0
            while last.frame.maxY > bottom + 0.5 && step < 4 {
                scroll.swipeUp(); step += 1
                let prefix = "\(pose)-AX5-\(name)-XCUI-scroll\(step)"
                if pose == "unfolded" {
                    // Both XCTest screen screenshot APIs return the inactive cover on this Duo runtime.
                    // The host helper captures explicit inner display 3 while this handshake holds the UI steady.
                    let requests = root.deletingLastPathComponent().appendingPathComponent("build/fw1-ui-capture")
                    guard FileManager.default.fileExists(atPath: requests.appendingPathComponent("active").path) else {
                        throw XCTSkip("Start scripts/fw1-ui-capture.py --udid <pinned simulator> for inner-display screenshots")
                    }
                    let request = requests.appendingPathComponent(prefix + ".request")
                    let ready = requests.appendingPathComponent(prefix + ".ready")
                    try Data().write(to: request, options: .atomic)
                    let deadline = Date().addingTimeInterval(20)
                    while !FileManager.default.fileExists(atPath: ready.path), Date() < deadline { Thread.sleep(forTimeInterval: 0.1) }
                    XCTAssertTrue(FileManager.default.fileExists(atPath: ready.path), "Inner-display screenshot must complete")
                } else {
                    try XCUIScreen.main.screenshot().pngRepresentation.write(to: root.appendingPathComponent(prefix + ".png"))
                }
                try app.debugDescription.write(to: root.appendingPathComponent(prefix + "-tree.txt"), atomically: true, encoding: .utf8)
            }
            XCTAssertLessThanOrEqual(last.frame.maxY, bottom + 0.5, "\(pose) \(name): bottom control or text must be reachable")
            if let button = buttons.last { XCTAssertTrue(button.isHittable, "\(pose) \(name)") }
        }
    }
}
