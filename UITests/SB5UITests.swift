import XCTest

/// Uses the physical Duo hinge set by the runner; no viewport or trait override.
@MainActor final class SB5UITests: XCTestCase {
    private var root: URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("build/sb5") }
    private func launch(count: Int, ax: Bool = false, guesses: Bool = false) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-RecapSampleData", "YES", "-account.recordNow", "YES", "-processing.onDeviceOnly", "YES", "-RecapSampleOpen", "0", "-SB5Speakers", String(count)]
        if ax { app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"] }
        if guesses { app.launchArguments += ["-SB5Guesses"] }
        app.launch()
        XCTAssertTrue(app.staticTexts["Plans for the garden"].firstMatch.waitForExistence(timeout: 40), app.debugDescription)
        return app
    }
    private func capture(_ name: String, _ app: XCUIApplication) throws {
        let pose = app.windows.firstMatch.frame.width > 700 ? "unfolded" : "folded"
        let path = root.appendingPathComponent("\(pose)-\(name)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try app.debugDescription.write(to: path.appendingPathExtension("txt"), atomically: true, encoding: .utf8)
        let screen = pose == "unfolded" ? XCUIScreen.screens.last ?? .main : .main
        try screen.screenshot().pngRepresentation.write(to: path.appendingPathExtension("png"))
        let controls = app.buttons.matching(identifier: "recap.person.chip").allElementsBoundByIndex + app.buttons.matching(identifier: "recap.people.others").allElementsBoundByIndex
        let geometry: [[String: Any]] = controls.map { ["label": $0.label, "x": $0.frame.minX, "y": $0.frame.minY, "width": $0.frame.width, "height": $0.frame.height, "hittable": $0.isHittable] }
        try JSONSerialization.data(withJSONObject: ["screen": ["width": app.windows.firstMatch.frame.width, "height": app.windows.firstMatch.frame.height], "controls": geometry], options: [.prettyPrinted, .sortedKeys]).write(to: path.appendingPathExtension("json"))
    }
    func testOneVoiceNativeMatrix() throws { try matrix(1) }
    func testThreeVoicesNativeMatrix() throws { try matrix(3) }
    func testThirteenVoicesNativeMatrix() throws { try matrix(13) }
    private func matrix(_ count: Int) throws {
        for ax in [false, true] {
            let app = launch(count: count, ax: ax)
            let chips = app.buttons.matching(identifier: "recap.person.chip")
            if count == 1 { XCTAssertTrue(chips.firstMatch.waitForExistence(timeout: 10)) }
            else {
                XCTAssertTrue(chips.firstMatch.waitForExistence(timeout: 10), app.debugDescription)
                XCTAssertEqual(chips.allElementsBoundByIndex.map(\.label), count == 3 ? ["Me", "Dan"] : ["Me", "Dan"])
                let overflow = app.buttons["recap.people.others"]
                XCTAssertEqual(overflow.exists, true)
                if count == 13 { XCTAssertEqual(overflow.label, "11 unknown voices") }
                let controls = chips.allElementsBoundByIndex + (count == 13 ? [overflow] : [])
                let content = app.descendants(matching: .any).matching(identifier: "recap.pages").firstMatch.frame
                for (i, control) in controls.enumerated() {
                    let frame = control.frame
                    XCTAssertGreaterThanOrEqual(frame.height, 43.5)
                    XCTAssertGreaterThanOrEqual(frame.minX, content.minX - 1)
                    XCTAssertLessThanOrEqual(frame.maxX, content.maxX + 1)
                    for other in controls.dropFirst(i + 1) {
                        XCTAssertFalse(frame.insetBy(dx: 1, dy: 1).intersects(other.frame), "People controls overlap")
                        if abs(frame.minY - other.frame.minY) < 1 { XCTAssertGreaterThanOrEqual(other.frame.minX - frame.maxX, 7) }
                    }
                }
            }
            let name = "people-\(count)-\(ax ? "AX5" : "default")"
            try capture(name, app)
            if ax && count > 1 {
                let target = app.buttons["recap.people.others"]
                let scroll = app.scrollViews.containing(.button, identifier: "recap.person.chip").firstMatch
                for page in 1...4 {
                    if target.isHittable { break }
                    scroll.swipeUp()
                    try capture(name + "-scrolled-\(page)", app)
                }
                XCTAssertTrue(target.isHittable, "Every People control must be reachable at AX5")
            }
            app.terminate()
        }
    }
    func testOverflowOpensConversationReviewAndTinyVoiceCanBeNamed() throws {
        let app = launch(count: 13)
        let overflow = app.buttons["recap.people.others"]
        XCTAssertTrue(overflow.waitForExistence(timeout: 10)); overflow.tap()
        XCTAssertTrue(app.navigationBars["Voices in this conversation"].waitForExistence(timeout: 8))
        try capture("other-voices-review", app)
        let tiny = app.buttons["Voice 58"]
        for _ in 0..<8 { if tiny.isHittable { break }; app.collectionViews.firstMatch.swipeUp() }
        XCTAssertTrue(tiny.isHittable); tiny.tap()
        try capture("tiny-voice-after-tap", app)
        XCTAssertTrue(app.navigationBars["Voice 58"].waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(app.buttons["New Person"].exists)
        try capture("tiny-voice-name", app)
    }
    func testOwnerAndPersonYesNoActions() throws {
        for owner in [true, false] {
            for yes in [true, false] {
                let app = launch(count: 3, guesses: true)
                let name = owner ? "Me" : "Dan"
                let chip = app.buttons.matching(identifier: "recap.person.chip").matching(NSPredicate(format: "label == %@", name + ", not sure")).firstMatch
                XCTAssertTrue(chip.waitForExistence(timeout: 10)); chip.tap()
                let confirm = app.buttons["speaker.confirm"], reject = app.buttons["speaker.reject"]
                XCTAssertTrue(confirm.waitForExistence(timeout: 8)); XCTAssertTrue(reject.exists)
                XCTAssertEqual(confirm.label, owner ? "That’s Me" : "That’s Dan")
                XCTAssertEqual(reject.label, owner ? "Not Me" : "Not Dan")
                try capture("\(owner ? "owner" : "person")-\(yes ? "yes" : "no")-pending", app)
                (yes ? confirm : reject).tap()
                XCTAssertTrue(app.staticTexts[yes ? "Confirmed \(name)" : owner ? "Not me" : "Not Dan"].firstMatch.waitForExistence(timeout: 10), app.debugDescription)
                XCTAssertFalse(app.buttons.matching(identifier: "recap.person.chip").matching(NSPredicate(format: "label == %@", name + ", not sure")).firstMatch.exists)
                // The people bubbles show the owner only while unsure; Today never shows them.
                if yes && !owner { XCTAssertTrue(app.buttons.matching(identifier: "recap.person.chip").matching(NSPredicate(format: "label == %@", name)).firstMatch.exists) }
                else { XCTAssertTrue(app.buttons["recap.people.others"].exists) }
                try capture("\(owner ? "owner" : "person")-\(yes ? "yes" : "no")-resolved", app)
                app.terminate()
            }
        }
    }
}
