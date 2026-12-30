import XCTest

/// Device/simulator smoothness gate. The xcresult is additionally checked by smooth-gate.sh;
/// Apple's hitch metric is expressed as milliseconds of hitch time per second of animation.
final class SmoothnessUITests: XCTestCase {
    private let maximumHitchMillisecondsPerSecond = 5.0

    @MainActor private func launch() -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-F5AskScenario", "perf1", "-RecapSampleData", "YES",
                               "-account.recordNow", "YES", "-processing.onDeviceOnly", "YES"]
        app.launch()
        XCTAssertTrue(app.buttons["recaps.card.1"].waitForExistence(timeout: 45), app.debugDescription)
        return app
    }

    private func options() -> XCTMeasureOptions {
        let value = XCTMeasureOptions(); value.iterationCount = 3; return value
    }

    @MainActor private func scroll(_ app: XCUIApplication, surface: String) {
        let scroll = app.scrollViews.firstMatch.exists ? app.scrollViews.firstMatch : app.collectionViews.firstMatch
        XCTAssertTrue(scroll.exists, "Missing scrolling surface: \(surface)")
        measure(metrics: [XCTOSSignpostMetric.scrollDecelerationMetric,
                          XCTOSSignpostMetric.scrollDraggingMetric,
                          XCTHitchMetric(application: app)], options: options()) {
            scroll.swipeUp(velocity: .fast); scroll.swipeUp(velocity: .fast)
            scroll.swipeDown(velocity: .fast); scroll.swipeDown(velocity: .fast)
        }
        print("SMOOTH-GATE \(surface) threshold=\(maximumHitchMillisecondsPerSecond)ms/s")
    }

    @MainActor func testHomeSidebarScroll() { let app = launch(); scroll(app, surface: "Home sidebar list") }
    @MainActor func testTodayScroll() {
        let app = launch(); app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'recaps.day.' AND label == 'Today'")).firstMatch.tap()
        XCTAssertTrue(app.navigationBars["Today"].waitForExistence(timeout: 15)); scroll(app, surface: "Today page")
    }
    @MainActor func testConversationSummaryScroll() {
        let app = launch(); app.buttons["recaps.card.1"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["recap.pages"].firstMatch.waitForExistence(timeout: 30))
        scroll(app, surface: "Conversation Summary")
    }
    @MainActor func testConversationTranscriptScroll() {
        let app = launch(); app.buttons["recaps.card.1"].tap(); app.buttons["Transcript"].firstMatch.tap()
        XCTAssertTrue(app.descendants(matching: .any)["recap.line.1"].firstMatch.waitForExistence(timeout: 45))
        scroll(app, surface: "Conversation Transcript")
    }
    @MainActor func testPeopleScroll() {
        let app = launch(); app.buttons["People"].firstMatch.tap()
        XCTAssertTrue(app.descendants(matching: .any)["person.Person 001"].firstMatch.waitForExistence(timeout: 30))
        scroll(app, surface: "People list")
    }
    @MainActor func testSettingsScroll() {
        // HOM3: Settings lives in the ⋯ menu.
        let app = launch(); app.descendants(matching: .any)["recaps.more"].firstMatch.tap()
        XCTAssertTrue(app.descendants(matching: .any)["recaps.settings"].firstMatch.waitForExistence(timeout: 10))
        app.descendants(matching: .any)["recaps.settings"].firstMatch.tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 20)); scroll(app, surface: "Settings root")
    }

    @MainActor func testConversationPushAndBack() {
        let app = launch()
        measure(metrics: [XCTOSSignpostMetric.navigationTransitionMetric, XCTHitchMetric(application: app)], options: options()) {
            app.buttons["recaps.card.1"].tap()
            XCTAssertTrue(app.descendants(matching: .any)["recap.pages"].firstMatch.waitForExistence(timeout: 30))
            // The Duo's system back button sits outside the navigation bar ("BackButton").
            let back = app.buttons["BackButton"]
            if back.exists { back.tap() } else { app.navigationBars.buttons.firstMatch.tap() }
            XCTAssertTrue(app.buttons["recaps.card.1"].waitForExistence(timeout: 20))
        }
        print("SMOOTH-GATE Conversation push/back threshold=\(maximumHitchMillisecondsPerSecond)ms/s")
    }

    @MainActor func testPendantAndIdentitySheets() throws {
        let app = launch()
        let pendant = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'Pendant' OR label CONTAINS[c] 'paired'" )).firstMatch
        XCTAssertTrue(pendant.waitForExistence(timeout: 15))
        measure(metrics: [XCTOSSignpostMetric.navigationTransitionMetric, XCTHitchMetric(application: app)], options: options()) {
            pendant.tap(); XCTAssertTrue(app.navigationBars["Pendant"].waitForExistence(timeout: 15))
            app.buttons["Done"].firstMatch.tap()
        }
        app.buttons["recaps.card.1"].tap()
        let speaker = app.descendants(matching: .any)["speaker.label"].firstMatch
        XCTAssertTrue(speaker.waitForExistence(timeout: 30), "Sample fixture must expose Is this you?")
        measure(metrics: [XCTOSSignpostMetric.navigationTransitionMetric, XCTHitchMetric(application: app)], options: options()) {
            speaker.tap(); XCTAssertTrue(app.staticTexts["Is This You?"].waitForExistence(timeout: 15))
            app.buttons["Cancel"].firstMatch.tap()
        }
        print("SMOOTH-GATE Pendant and Is-this-you sheets threshold=\(maximumHitchMillisecondsPerSecond)ms/s")
    }
}
