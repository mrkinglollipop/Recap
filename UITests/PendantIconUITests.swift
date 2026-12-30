import XCTest

final class PendantIconUITests: XCTestCase {
    @MainActor func testCaptureFoldedStates() throws { try capture(pose: "folded") }
    @MainActor func testCaptureUnfoldedStates() throws { try capture(pose: "unfolded") }
    @MainActor func testCaptureFoldedAccessibility() throws {
        try capture(pose: "folded", names: ["recording", "charging"], suffix: "-accessibility", flags: ["-PND1ReduceMotion", "YES", "-PND1Tint", "YES"])
    }
    @MainActor func testCaptureUnfoldedAccessibility() throws {
        try capture(pose: "unfolded", names: ["recording", "charging"], suffix: "-accessibility", flags: ["-PND1ReduceMotion", "YES", "-PND1Tint", "YES"])
    }
    @MainActor private func capture(pose: String,
        names: [String] = ["recording", "dim", "paused", "connecting", "disconnected", "charging", "charged", "low-battery", "updating", "error"],
        suffix: String = "", flags: [String] = []) throws {
        continueAfterFailure = false
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let requests = root.appendingPathComponent("build/pnd1-ui-capture")
        guard FileManager.default.fileExists(atPath: requests.appendingPathComponent("active").path) else {
            throw XCTSkip("Start scripts/pnd1-ui-capture.py before this visual proof test")
        }
        for name in names {
            let app = XCUIApplication()
            app.launchArguments = ["-RecapImportBench", "1", "-PND1State", name] + flags
            let prefix = pose + "-" + name + suffix
            app.launch()
            let button = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Pendant, ")).firstMatch
            XCTAssertTrue(button.waitForExistence(timeout: 15), app.debugDescription)
            XCTAssertTrue(button.isHittable)
            try shot(prefix + "-home", requests: requests, app: app)
            button.tap()
            XCTAssertTrue(app.buttons["Done"].waitForExistence(timeout: 8), app.debugDescription)
            try shot(prefix + "-sheet", requests: requests, app: app)
            if name == "charging" && flags.isEmpty {
                for phase in 0..<4 {
                    Thread.sleep(forTimeInterval: 0.65)
                    try shot(prefix + "-sheet-phase-\(phase)", requests: requests, app: app)
                }
            }
            if !flags.isEmpty {
                if name == "charging" {
                    Thread.sleep(forTimeInterval: 1.2)
                    try shot(prefix + "-sheet-steady", requests: requests, app: app)
                }
                let diagnostics = app.buttons["Pendant Settings"]
                for _ in 0..<5 { if diagnostics.isHittable { break }; app.collectionViews.firstMatch.swipeUp() }
                XCTAssertTrue(diagnostics.isHittable, "Large text must leave Pendant Settings reachable")
                try shot(prefix + "-sheet-bottom", requests: requests, app: app)
            }
            app.buttons["Done"].tap()
            XCTAssertTrue(button.waitForExistence(timeout: 5))
            app.terminate()
        }
    }
    @MainActor private func shot(_ name: String, requests: URL, app: XCUIApplication) throws {
        try app.debugDescription.write(to: requests.appendingPathComponent(name + "-tree.txt"), atomically: true, encoding: .utf8)
        let ready = requests.appendingPathComponent(name + ".ready")
        if FileManager.default.fileExists(atPath: ready.path) { try FileManager.default.removeItem(at: ready) }
        try Data().write(to: requests.appendingPathComponent(name + ".request"), options: .atomic)
        let deadline = Date().addingTimeInterval(25)
        while !FileManager.default.fileExists(atPath: ready.path), Date() < deadline { Thread.sleep(forTimeInterval: 0.1) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: ready.path), "Host must capture the active display: \(name)")
    }
}
