import XCTest

/// Large-library performance gates. Run explicitly with -only-testing:RecapTextImportUITests/PERF1UITests.
final class PERF1UITests: XCTestCase {
    @MainActor private func launch() throws -> XCUIApplication {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchArguments = ["-F5AskScenario", "perf1", "-RecapSampleData", "YES", "-account.recordNow", "YES", "-processing.onDeviceOnly", "YES"]
        app.launch()
        XCTAssertTrue(app.buttons["recaps.card.1"].waitForExistence(timeout: 45), app.debugDescription)
        return app
    }
    @MainActor private func any(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.descendants(matching: .any)[id].firstMatch
    }
    @MainActor private func scroll(_ app: XCUIApplication) {
        let region = app.scrollViews.firstMatch.exists ? app.scrollViews.firstMatch : app.collectionViews.firstMatch
        region.swipeUp(velocity: .fast)
        region.swipeUp(velocity: .fast)
        region.swipeDown(velocity: .fast)
        region.swipeDown(velocity: .fast)
    }
    @MainActor private func snapshot(_ app: XCUIApplication, _ name: String) {
        let image = XCTAttachment(screenshot: app.screenshot()); image.name = "PERF1-" + name; image.lifetime = .keepAlways; add(image)
    }
    @MainActor private func options() -> XCTMeasureOptions {
        let options = XCTMeasureOptions(); options.iterationCount = 3; return options
    }
    @MainActor func testHomeFirstFrame() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-F5AskScenario", "perf1", "-RecapSampleData", "YES", "-account.recordNow", "YES", "-processing.onDeviceOnly", "YES"]
        measure(metrics: [XCTApplicationLaunchMetric()], options: options()) {
            app.terminate(); app.launch()
            XCTAssertTrue(app.buttons["recaps.card.1"].waitForExistence(timeout: 45))
        }
        app.terminate()
    }
    @MainActor func testHomeScroll() throws {
        let app = try launch()
        snapshot(app, "home")
        // Before: four swipes took 10–14 s including XCTest idle waits. Keep a 20 s ceiling.
        measure(metrics: [XCTOSSignpostMetric.scrollDecelerationMetric, XCTHitchMetric(application: app), XCTClockMetric()], options: options()) {
            let start = ContinuousClock.now
            scroll(app)
            XCTAssertLessThanOrEqual(start.duration(to: .now), .seconds(20), "Home scroll duration baseline")
        }
    }
    @MainActor func testSummaryScroll() throws {
        let app = try launch()
        let start = ContinuousClock.now
        app.buttons["recaps.card.1"].tap()
        XCTAssertTrue(any(app, "recap.pages").waitForExistence(timeout: 30), app.debugDescription)
        print("PERF1_OPEN recap \(start.duration(to: .now))")
        snapshot(app, "summary")
        measure(metrics: [XCTOSSignpostMetric.scrollDecelerationMetric, XCTHitchMetric(application: app)], options: options()) { scroll(app) }
    }
    @MainActor func testRecapOpen() throws {
        let app = try launch()
        let measured = options(); measured.invocationOptions = [.manuallyStart, .manuallyStop]
        measure(metrics: [XCTOSSignpostMetric.navigationTransitionMetric, XCTClockMetric(), XCTHitchMetric(application: app)], options: measured) {
            app.terminate(); app.launch()
            XCTAssertTrue(app.buttons["recaps.card.1"].waitForExistence(timeout: 45))
            startMeasuring()
            let start = ContinuousClock.now
            app.buttons["recaps.card.1"].tap()
            XCTAssertTrue(any(app, "recap.pages").waitForExistence(timeout: 30))
            // Before: 4.23 s in the explicit measured block; allow 50% automation variance.
            XCTAssertLessThanOrEqual(start.duration(to: .now), .seconds(6.5), "Recap open duration baseline")
            stopMeasuring()
        }
    }
    @MainActor func testTranscriptScroll() throws {
        let app = try launch()
        app.buttons["recaps.card.1"].tap()
        let start = ContinuousClock.now
        app.buttons["Transcript"].firstMatch.tap()
        XCTAssertTrue(any(app, "recap.line.1").waitForExistence(timeout: 60), app.debugDescription)
        print("PERF1_OPEN transcript \(start.duration(to: .now))")
        snapshot(app, "transcript")
        measure(metrics: [XCTOSSignpostMetric.scrollDecelerationMetric, XCTHitchMetric(application: app)], options: options()) { scroll(app) }
    }
    @MainActor func testPeopleScroll() throws { try list("People", ready: "person.Person 001") }
    @MainActor func testTopicsScroll() throws { try list("Topics", ready: "topic.Topic 001") }
    @MainActor private func list(_ tab: String, ready: String) throws {
        let app = try launch()
        let start = ContinuousClock.now
        app.buttons[tab].firstMatch.tap()
        XCTAssertTrue(any(app, ready).waitForExistence(timeout: 30), app.debugDescription)
        print("PERF1_OPEN \(tab) \(start.duration(to: .now))")
        snapshot(app, tab)
        measure(metrics: [XCTOSSignpostMetric.scrollDecelerationMetric, XCTHitchMetric(application: app)], options: options()) { scroll(app) }
    }
    @MainActor func testPersonScroll() throws {
        let app = try launch()
        app.buttons["People"].firstMatch.tap()
        let start = ContinuousClock.now
        any(app, "person.Person 001").tap()
        XCTAssertTrue(app.buttons["person.more"].waitForExistence(timeout: 30), app.debugDescription)
        print("PERF1_OPEN person \(start.duration(to: .now))")
        snapshot(app, "person")
        measure(metrics: [XCTOSSignpostMetric.scrollDecelerationMetric, XCTHitchMetric(application: app)], options: options()) { scroll(app) }
    }
    @MainActor func testAskScroll() throws {
        let app = try launch()
        let start = ContinuousClock.now
        app.buttons["ask.open"].firstMatch.tap()
        XCTAssertTrue(app.buttons["ask.close"].waitForExistence(timeout: 30), app.debugDescription)
        print("PERF1_OPEN Ask \(start.duration(to: .now))")
        snapshot(app, "ask")
        measure(metrics: [XCTOSSignpostMetric.scrollDecelerationMetric, XCTHitchMetric(application: app)], options: options()) { scroll(app) }
    }
    /// One app process for a targeted Instruments attachment across the complete route matrix.
    @MainActor func testProfileJourney() throws {
        guard ProcessInfo.processInfo.environment["PERF1_PROFILE"] == "1" else { throw XCTSkip("Run scripts/perf1-profile.sh for the Instruments journey") }
        let app = try launch()
        print("PERF1_PROFILE_READY"); fflush(stdout)
        Thread.sleep(forTimeInterval: 30) // Recorder attaches before the first interaction.
        print("PERF1_PROFILE_STEP Home"); scroll(app)
        print("PERF1_PROFILE_STEP recap"); app.buttons["recaps.card.1"].tap(); scroll(app)
        print("PERF1_PROFILE_STEP transcript"); app.buttons["Transcript"].firstMatch.tap(); scroll(app)
        let back = any(app, "BackButton")
        if back.exists { back.tap() } else { app.navigationBars.buttons.firstMatch.tap() }
        print("PERF1_PROFILE_STEP People"); app.buttons["People"].firstMatch.tap(); scroll(app)
        print("PERF1_PROFILE_STEP person"); any(app, "person.Person 001").tap(); scroll(app)
        print("PERF1_PROFILE_STEP Topics"); app.buttons["Topics"].firstMatch.tap(); scroll(app)
        print("PERF1_PROFILE_STEP Ask"); app.buttons["ask.open"].firstMatch.tap(); scroll(app); app.buttons["ask.close"].tap()
        print("PERF1_PROFILE_STEP sidebar")
        for tab in ["People", "Topics", "Files", "Recaps"] { app.buttons[tab].firstMatch.tap() }
    }
    @MainActor func testSidebarSwitching() throws {
        let app = try launch()
        measure(metrics: [XCTClockMetric(), XCTHitchMetric(application: app)], options: options()) {
            for tab in ["People", "Topics", "Files", "Recaps"] { app.buttons[tab].firstMatch.tap() }
        }
        snapshot(app, "switching")
    }
}

