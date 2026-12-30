import XCTest

/// Run after setting the pinned simulator's physical hinge; no viewport or trait overrides.
@MainActor final class SB4UITests: XCTestCase {
    private var root: URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("build/sb4") }
    private func launch(_ extras: [String] = []) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        let speakerCount = extras.contains("-SB4Speakers") ? [] : ["-SB4Speakers", "3"]
        app.launchArguments = ["-recaps.sidebarShown", "YES", "-RecapSampleData", "YES", "-account.recordNow", "YES", "-processing.onDeviceOnly", "YES", "-RecapSampleOpen", "0"] + speakerCount + extras
        app.launch()
        XCTAssertTrue(app.staticTexts["Plans for the garden"].firstMatch.waitForExistence(timeout: 40), app.debugDescription)
        return app
    }
    private func hideSidebar(_ app: XCUIApplication) throws {
        let toggle = try XCTUnwrap(app.buttons.matching(identifier: "Hide Sidebar").allElementsBoundByIndex.last(where: { $0.isHittable }))
        toggle.tap()
    }
    private func capture(_ name: String, _ app: XCUIApplication) throws {
        let phase = (try? String(contentsOf: root.appendingPathComponent("phase")))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "after"
        let pose = app.windows.firstMatch.frame.width > 600 ? "unfolded" : "folded"
        let path = root.appendingPathComponent("\(phase)-\(pose)-\(name)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try app.debugDescription.write(to: path.appendingPathExtension("txt"), atomically: true, encoding: .utf8)
        let screen = pose == "unfolded" ? XCUIScreen.screens.last ?? .main : .main
        try screen.screenshot().pngRepresentation.write(to: path.appendingPathExtension("png"))
    }
    private func assertSidebar(_ shown: Bool, _ app: XCUIApplication, _ route: String) throws {
        guard app.windows.firstMatch.frame.width > 600 else { return }
        try capture(route, app)
        XCTAssertTrue(app.buttons[shown ? "Hide Sidebar" : "Show Sidebar"].waitForExistence(timeout: 8), "Sidebar choice lost after \(route): \(app.debugDescription)")
        if shown { XCTAssertTrue(app.buttons["Settings"].isHittable, "Sidebar must actually be on screen") }
    }
    func testSettingsCloseNestedBackSwipeAndTabsKeepSidebar() throws {
        let app = launch()
        guard app.windows.firstMatch.frame.width > 600 else { throw XCTSkip("Native unfolded display required") }
        try assertSidebar(true, app, "home-default")
        for route in ["close", "sidebar", "nested-back", "swipe", "pendant-return", "tab-return"] {
            if route == "pendant-return" {
                let pendant = app.buttons["Pendant, sample"]
                XCTAssertTrue(pendant.waitForExistence(timeout: 5), app.debugDescription)
                pendant.tap()
                XCTAssertTrue(app.navigationBars["Pendant"].waitForExistence(timeout: 8))
                app.buttons["Close"].firstMatch.tap()
            }
            app.buttons[route == "sidebar" ? "Processing is paused. Review Settings." : "Settings"].tap()
            XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 10), app.debugDescription)
            try capture("settings-" + route, app)
            if route == "nested-back" {
                let rules = app.buttons["recordingRules.settings"]
                if !rules.isHittable { app.collectionViews.firstMatch.swipeUp() }
                XCTAssertTrue(rules.waitForExistence(timeout: 5))
                rules.tap()
                XCTAssertTrue(app.navigationBars["Routines"].waitForExistence(timeout: 8))
                // Expanded Settings has persistent rows; a back swipe must not hide Home on dismissal.
                app.swipeRight()
            }
            if route == "swipe" {
                app.swipeDown()
                XCTAssertTrue(app.navigationBars["Settings"].exists, "Full-screen Settings closes with Close")
            }
            app.buttons["Close"].firstMatch.tap()
            if route == "tab-return" {
                app.buttons["People"].tap()
                app.buttons["Recaps"].tap()
            }
            try assertSidebar(true, app, "returned-" + route)
        }
        try hideSidebar(app)
        try assertSidebar(false, app, "owner-hidden")
        app.buttons["People"].tap()
        app.buttons["Recaps"].tap()
        try assertSidebar(false, app, "owner-hidden-tab-return")
    }
    func testOneSpeakerNativeRenderMatrix() throws { try renderSpeakers(count: 1) }
    func testThreeSpeakersNativeRenderMatrix() throws { try renderSpeakers(count: 3) }
    func testEightSpeakersNativeRenderMatrix() throws { try renderSpeakers(count: 8) }
    private func renderSpeakers(count: Int) throws {
        for long in [false, true] {
            for ax in [false, true] {
                let app = launch(["-SB4Speakers", String(count), "-SB4LongNames", long ? "YES" : "NO"] + (ax ? ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"] : []))
                let chips = app.buttons.matching(identifier: "recap.person.chip")
                if count == 1 {
                    XCTAssertFalse(chips.firstMatch.waitForExistence(timeout: 3))
                } else {
                    XCTAssertTrue(chips.firstMatch.waitForExistence(timeout: 10), app.debugDescription)
                    XCTAssertEqual(chips.count, count)
                    let frames = chips.allElementsBoundByIndex.map(\.frame)
                    let content = app.descendants(matching: .any).matching(identifier: "recap.pages").firstMatch.frame
                    XCTAssertEqual(frames[0].minX, content.minX, accuracy: 1, "Chips align with the content below")
                    for i in frames.indices {
                        XCTAssertGreaterThanOrEqual(frames[i].height, 43.5)
                        XCTAssertGreaterThanOrEqual(frames[i].minX, content.minX - 1)
                        XCTAssertLessThanOrEqual(frames[i].maxX, content.maxX + 1)
                        if i > 0, abs(frames[i].minY - frames[i - 1].minY) < 1 {
                            XCTAssertEqual(frames[i].minX - frames[i - 1].maxX, 8, accuracy: 1, "Chips keep consistent spacing")
                        }
                        for j in frames.indices where j > i {
                            XCTAssertFalse(frames[i].insetBy(dx: 1, dy: 1).intersects(frames[j]), "Chips \(i), \(j) overlap")
                        }
                    }
                    if long && ax {
                        XCTAssertGreaterThan(frames[1].height, frames[0].height + 20, "A long name wraps at AX5 instead of squeezing into one line")
                    }
                }
                let name = "chips-\(count)-\(long ? "long" : "short")-\(ax ? "AX5" : "default")"
                try capture(name, app)
                if count > 1 && ax {
                    let detail = app.scrollViews.containing(.button, identifier: "recap.person.chip").firstMatch
                    for page in 1...(count == 8 ? 8 : 4) {
                        detail.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.65))
                            .press(forDuration: 0.05, thenDragTo: detail.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.40)))
                        try capture(name + "-scrolled-\(page)", app)
                    }
                }
                app.terminate()
            }
        }
    }

    func testUnfoldedChipsUseDetailWidthWhenSidebarHidden() throws {
        let app = launch(["-SB4Speakers", "8"])
        guard app.windows.firstMatch.frame.width > 600 else { throw XCTSkip("Native unfolded display required") }
        try hideSidebar(app)
        let chips = app.buttons.matching(identifier: "recap.person.chip")
        XCTAssertTrue(chips.firstMatch.waitForExistence(timeout: 8))
        try capture("chips-8-short-sidebar-hidden", app)
        let frames = chips.allElementsBoundByIndex.map(\.frame)
        XCTAssertEqual(frames.count, 8)
        for frame in frames { XCTAssertEqual(frame.minY, frames[0].minY, accuracy: 1, "Eight short chips fit on the native full-width detail") }
    }
    func testSidebarToggleTabRoundTrip() throws {
        let app = launch()
        guard app.windows.firstMatch.frame.width > 600 else { throw XCTSkip("Native unfolded display required") }
        try hideSidebar(app)
        try assertSidebar(false, app, "tab-hidden")
        app.buttons["People"].tap()
        app.buttons["Recaps"].tap()
        try assertSidebar(false, app, "tab-returned")
    }

    func testZZFoldInSettingsThenReturnUnfoldedKeepsSidebar() throws {
        guard FileManager.default.fileExists(atPath: root.appendingPathComponent("native-fold-enabled").path) else {
            throw XCTSkip("Requires the native Device Hub hinge driver")
        }
        let app = launch()
        try assertSidebar(true, app, "before-fold-in-settings")
        app.buttons["Settings"].tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 10))
        try requestPose("fold")
        XCTAssertLessThan(app.windows.firstMatch.frame.width, 600)
        app.buttons["Close"].firstMatch.tap()
        try requestPose("unfold")
        XCTAssertGreaterThan(app.windows.firstMatch.frame.width, 600)
        try assertSidebar(true, app, "returned-from-fold-in-settings")
    }
    private func requestPose(_ pose: String) throws {
        let ready = root.appendingPathComponent(pose + ".ready")
        try? FileManager.default.removeItem(at: ready)
        try Data().write(to: root.appendingPathComponent(pose + ".request"))
        let deadline = Date().addingTimeInterval(90)
        while !FileManager.default.fileExists(atPath: ready.path), Date() < deadline { Thread.sleep(forTimeInterval: 0.1) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: ready.path), "Native hinge driver must apply \(pose)")
    }

    func testFileHandoffDoneKeepsSidebarChoice() throws {
        continueAfterFailure = false
        for shown in [true, false] {
            let app = XCUIApplication()
            app.launchArguments = ["-recaps.sidebarShown", "YES", "-RecapSampleData", "NO", "-account.recordNow", "YES", "-processing.onDeviceOnly", "YES"]
            app.launch()
            XCTAssertTrue(app.buttons["Settings"].waitForExistence(timeout: 40), app.debugDescription)
            guard app.windows.firstMatch.frame.width > 600 else { throw XCTSkip("Native unfolded display required") }
            if !shown { try hideSidebar(app) }
            try assertSidebar(shown, app, "handoff-before-\(shown)")
            // Deliberately unreadable audio reaches the real import failure's Done route without adding data.
            let file = root.appendingPathComponent("handoff-\(UUID().uuidString).wav")
            try Data("SB4 synthetic invalid audio".utf8).write(to: file)
            let processBefore = processID(app)
            if FileManager.default.fileExists(atPath: root.appendingPathComponent("native-file-driver-enabled").path) {
                let ready = root.appendingPathComponent("handoff.ready")
                try? FileManager.default.removeItem(at: ready)
                try file.path.write(to: root.appendingPathComponent("handoff.request"), atomically: true, encoding: .utf8)
                let delivered = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                    FileManager.default.fileExists(atPath: ready.path)
                }, object: nil)
                XCTAssertEqual(XCTWaiter.wait(for: [delivered], timeout: 30), .completed)
            } else { XCUIDevice.shared.system.open(file) }
            XCTAssertEqual(processID(app), processBefore, "This regression must return to the same Home session")
            let done = app.buttons["Done"].firstMatch
            XCTAssertTrue(done.waitForExistence(timeout: 20), app.debugDescription)
            try capture("handoff-done-\(shown)", app)
            done.tap()
            let close = app.buttons["Close"].firstMatch
            XCTAssertTrue(close.waitForExistence(timeout: 10), app.debugDescription)
            close.tap()
            try assertSidebar(shown, app, "handoff-returned-\(shown)")
            app.buttons["People"].tap()
            app.buttons["Recaps"].tap()
            XCTAssertFalse(app.buttons["Close"].exists, "Returning Home must not reopen a consumed file handoff")
            try assertSidebar(shown, app, "handoff-tab-returned-\(shown)")
            app.terminate()
        }
    }
    private func processID(_ app: XCUIApplication) -> String? {
        let text = app.debugDescription
        guard let range = text.range(of: "pid: [0-9]+", options: .regularExpression) else { return nil }
        return String(text[range])
    }
}
