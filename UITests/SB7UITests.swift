import XCTest

/// The native unfolded Duo must keep the sidebar until its toggle is tapped.
@MainActor final class SB7UITests: XCTestCase {
    private let app = XCUIApplication()
    private var shots: URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("SB7-shots") }

    private func capture(_ name: String) throws {
        try FileManager.default.createDirectory(at: shots, withIntermediateDirectories: true)
        try app.debugDescription.write(to: shots.appendingPathComponent(name + ".txt"), atomically: true, encoding: .utf8)
        try (XCUIScreen.screens.last ?? .main).screenshot().pngRepresentation.write(to: shots.appendingPathComponent(name + ".png"))
    }
    private func sidebar(_ shown: Bool, _ name: String) throws {
        try capture(name)
        let label = shown ? "Hide Sidebar" : "Show Sidebar"
        let visible = NSPredicate { _, _ in
            self.app.buttons.matching(identifier: label).allElementsBoundByIndex.contains(where: { $0.isHittable })
        }
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: visible, object: nil)], timeout: 10), .completed, app.debugDescription)
        XCTAssertEqual(app.buttons["Settings"].isHittable, shown)
    }
    private func toggle(to shown: Bool) throws {
        let label = shown ? "Show Sidebar" : "Hide Sidebar"
        if let button = app.buttons.matching(identifier: label).allElementsBoundByIndex.last(where: { $0.isHittable }) { button.tap() }
        try sidebar(shown, "chosen-\(shown)")
    }
    private func request(_ name: String) throws {
        let signals = shots.deletingLastPathComponent().appendingPathComponent("build/sb7")
        let ready = signals.appendingPathComponent(name + ".ready")
        try? FileManager.default.removeItem(at: ready)
        try Data().write(to: signals.appendingPathComponent(name + ".request"))
        let delivered = NSPredicate { _, _ in FileManager.default.fileExists(atPath: ready.path) }
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: delivered, object: nil)], timeout: 30), .completed)
    }
    private func pose(_ tall: Bool) throws {
        XCUIDevice.shared.orientation = .landscapeLeft
        try request(tall ? "tall" : "wide")
        let matches = NSPredicate { _, _ in
            let frame = self.app.windows.firstMatch.frame
            return frame.width > 600 && (tall ? frame.width < frame.height : frame.width > frame.height)
        }
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: matches, object: nil)], timeout: 15), .completed,
                       "Requires actual native unfolded geometry: \(app.windows.firstMatch.frame)")
        if tall { XCTAssertEqual(app.windows.firstMatch.frame.width, 669, accuracy: 1) }
    }
    private func exercise(startTall: Bool) throws {
        continueAfterFailure = false
        app.launchArguments = ["-RecapSampleData", "YES", "-account.recordNow", "YES", "-processing.onDeviceOnly", "YES", "-SB4Speakers", "3"]
        app.launch()
        XCTAssertTrue(app.buttons["Recaps"].firstMatch.waitForExistence(timeout: 40))
        try pose(startTall)
        try toggle(to: true)
        app.staticTexts["Plans for the garden"].firstMatch.tap()
        try sidebar(true, "\(startTall)-row")
        // In portrait this control is in the uncovered recap, to the right of the sidebar.
        let transcript = app.buttons["Transcript"]
        XCTAssertTrue(transcript.isHittable, app.debugDescription)
        transcript.tap()
        XCTAssertTrue(transcript.isSelected, "The uncovered recap receives the first tap")
        try sidebar(true, "\(startTall)-recap-tap")
        let window = app.windows.firstMatch
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.70))
            .press(forDuration: 0.05, thenDragTo: window.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.45)))
        try sidebar(true, "\(startTall)-recap-scroll")
        for tall in [!startTall, startTall] {
            if app.windows.firstMatch.frame.width > app.windows.firstMatch.frame.height {
                app.buttons["Summary"].tap()
            }
            try pose(tall)
            try sidebar(true, "\(startTall)-rotated-\(tall)")
            if !tall { app.buttons["Summary"].tap() }
            transcript.tap()
            XCTAssertTrue(transcript.isSelected)
            try sidebar(true, "\(startTall)-retapped-\(tall)")
        }
        app.terminate(); app.launch()
        XCTAssertTrue(app.buttons["Recaps"].firstMatch.waitForExistence(timeout: 40))
        try sidebar(true, "\(startTall)-relaunch-open")
        try toggle(to: false)
        app.terminate(); app.launch()
        XCTAssertTrue(app.buttons["Recaps"].firstMatch.waitForExistence(timeout: 40))
        try sidebar(false, "\(startTall)-relaunch-closed")
        try toggle(to: true)
        let poseName = startTall ? "portrait" : "landscape"
        for style in ["light", "dark"] {
            try request(style)
            try pose(startTall)
            app.staticTexts["Plans for the garden"].firstMatch.tap()
            try sidebar(true, "\(poseName)-open-\(style)")
            try toggle(to: false)
            try sidebar(false, "\(poseName)-closed-\(style)")
            try toggle(to: true)
        }
        try request("light")
        try pose(false)
    }
    func testPortraitRecapTapRotationAndRelaunchRequireToggle() throws { try exercise(startTall: true) }
    func testLandscapeRecapTapRotationAndRelaunchRequireToggle() throws { try exercise(startTall: false) }
}
