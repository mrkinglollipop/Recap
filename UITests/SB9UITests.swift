import XCTest

/// SB9 on the native unfolded Duo (no simulated size classes): People and Recaps keep an open
/// sidebar through background/foreground, rotation, fold/unfold, and a real delivered notification
/// (banner while foreground, then opened from the banner). Run beside scripts/sb9-native-driver.mjs.
@MainActor final class SB9UITests: XCTestCase {
    private let app = XCUIApplication()
    private let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
    private var root: URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent() }
    private var shots: URL { root.appendingPathComponent("SB9-shots") }
    private var signals: URL { root.appendingPathComponent("build/sb9") }

    private func capture(_ name: String) throws {
        try FileManager.default.createDirectory(at: shots, withIntermediateDirectories: true)
        try app.debugDescription.write(to: shots.appendingPathComponent(name + ".txt"), atomically: true, encoding: .utf8)
        try (XCUIScreen.screens.last ?? .main).screenshot().pngRepresentation.write(to: shots.appendingPathComponent(name + ".png"))
    }
    private func request(_ name: String, payload: Data = Data()) throws {
        let ready = signals.appendingPathComponent(name + ".ready")
        try? FileManager.default.removeItem(at: ready)
        try payload.write(to: signals.appendingPathComponent(name + ".request"))
        let delivered = NSPredicate { _, _ in FileManager.default.fileExists(atPath: ready.path) }
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: delivered, object: nil)], timeout: 45), .completed, "driver: \(name)")
    }
    private func pose(tall: Bool) throws {
        XCUIDevice.shared.orientation = .landscapeLeft
        try request(tall ? "tall" : "wide")
        let geometry = NSPredicate { _, _ in
            let frame = self.app.windows.firstMatch.frame
            return frame.width > 600 && (tall ? frame.height > frame.width : frame.width > frame.height)
        }
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: geometry, object: nil)], timeout: 15), .completed)
    }
    private func launch(_ extras: [String] = []) throws {
        continueAfterFailure = false
        app.launchArguments = ["-RecapSampleData", "YES", "-account.recordNow", "YES", "-processing.onDeviceOnly", "YES",
                               "-recaps.sidebarShown", "YES"] + extras
        app.launch()
        XCTAssertTrue(app.buttons["Recaps"].firstMatch.waitForExistence(timeout: 40))
        try request("unfold")
        try pose(tall: true)
    }
    private func hittable(_ label: String) -> XCUIElement? {
        app.buttons.matching(identifier: label).allElementsBoundByIndex.last(where: { $0.isHittable })
    }
    /// The sidebar is open: its Hide button sits in the actual primary column, and the column's own
    /// content is on screen.
    private func open(_ primary: @escaping () -> XCUIElement, _ name: String) throws {
        let visible = NSPredicate { _, _ in self.hittable("Hide Sidebar") != nil && primary().isHittable }
        let result = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: visible, object: nil)], timeout: 12)
        try capture(name)
        XCTAssertEqual(result, .completed, "\(name): the sidebar closed on its own\n\(app.debugDescription)")
        if let toggle = hittable("Hide Sidebar") { XCTAssertLessThan(toggle.frame.maxX, 425, "\(name): Hide sits in the sidebar") }
        XCTAssertNil(hittable("Show Sidebar"), name)
    }
    private func backgroundAndReturn() {
        // On the unfolded Duo the Home button alone does not reliably background Recap (SBO1);
        // switching to another app does.
        XCUIApplication(bundleIdentifier: "com.apple.Preferences").activate()
        let away = NSPredicate { _, _ in [.runningBackground, .runningBackgroundSuspended].contains(self.app.state) }
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: away, object: nil)], timeout: 15), .completed,
                       "Recap actually left the foreground")
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 20))
    }
    /// The Evening Recap switch asks for notification permission once, so simctl's notification is shown.
    private var authorized = false
    private func allowNotifications() throws {
        app.buttons["Settings"].firstMatch.tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 10))
        let row = app.buttons["Notifications"].firstMatch
        for _ in 0..<8 where !row.isHittable { app.collectionViews.firstMatch.swipeUp() }
        row.tap()
        let toggle = app.switches["Evening Recap"].firstMatch
        XCTAssertTrue(toggle.waitForExistence(timeout: 10), app.debugDescription)
        if toggle.value as? String != "1" {
            toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
            let allow = springboard.buttons["Allow"].firstMatch
            if allow.waitForExistence(timeout: 8) { allow.tap() }
            _ = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == '1'"), object: toggle)], timeout: 10)
        }
        try capture("notification-permission")
        authorized = toggle.value as? String == "1"
        print("SB9 notification permission granted: \(authorized)")
        app.buttons["Close"].firstMatch.tap()
        XCTAssertTrue(app.buttons["Recaps"].firstMatch.waitForExistence(timeout: 10))
    }
    /// A real notification through simctl while Recap is in front: the banner (with its sound/haptic)
    /// is presented over the open screen.
    @discardableResult private func deliverNotification(_ title: String) throws -> XCUIElement? {
        let formatter = DateFormatter(); formatter.dateFormat = "yyyy-MM-dd"; formatter.locale = Locale(identifier: "en_US_POSIX")
        let payload: [String: Any] = ["aps": ["alert": ["title": title, "body": "Fictional SB9 acceptance notification"], "sound": "default",
                                              "category": "evening-recap"], "day": formatter.string(from: Date())]
        // simctl refuses to deliver to an app without notification permission ("Source is not authorized").
        guard authorized else { print("SB9 notification not delivered: no permission in this simulator"); return nil }
        try request("notification", payload: try JSONSerialization.data(withJSONObject: payload))
        let banner = springboard.staticTexts[title].firstMatch
        XCTAssertTrue(banner.waitForExistence(timeout: 20), "The notification banner is shown over Recap")
        return banner
    }
    private func lifecycle(_ screen: String, _ primary: @escaping () -> XCUIElement) throws {
        try open(primary, "\(screen)-initial")
        backgroundAndReturn()
        try open(primary, "\(screen)-background-return")
        for appearance in ["dark", "light"] {
            try request(appearance)
            backgroundAndReturn()
            try open(primary, "\(screen)-background-return-\(appearance)")
        }
        try pose(tall: false)
        try open(primary, "\(screen)-wide")
        try pose(tall: true)
        try open(primary, "\(screen)-tall")
        try request("fold")
        let folded = NSPredicate { _, _ in self.app.windows.firstMatch.frame.width < 600 }
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: folded, object: nil)], timeout: 15), .completed)
        try request("unfold")
        try pose(tall: true)
        try open(primary, "\(screen)-unfold")
        try deliverNotification("SB9 \(screen) banner")
        try open(primary, "\(screen)-notification-banner")
    }

    func testPeopleSidebarStaysOpen() throws {
        try launch(["-F5AskScenario", "pt1a"])
        try allowNotifications()
        app.buttons["People"].firstMatch.tap()
        let people = { self.app.navigationBars["People"].firstMatch }
        try lifecycle("people", people)
        // Opening the notification from its banner routes to the day: Recaps comes forward, still open.
        if let banner = try deliverNotification("SB9 people open") {
            banner.tap()
            XCTAssertTrue(app.wait(for: .runningForeground, timeout: 20))
            try open({ self.app.buttons["Settings"].firstMatch }, "people-notification-opened")
            app.buttons["People"].firstMatch.tap()
        }
        try open(people, "people-after-notification")
    }
    func testRecapsSidebarStaysOpen() throws {
        try launch(["-SB4Speakers", "3"])
        try allowNotifications()
        let primary = { self.app.buttons["Settings"].firstMatch }
        try lifecycle("recaps", primary)
        app.staticTexts["Plans for the garden"].firstMatch.tap()
        try open(primary, "recaps-selection")
        if let banner = try deliverNotification("SB9 recaps open") {
            banner.tap()
            XCTAssertTrue(app.wait(for: .runningForeground, timeout: 20))
        }
        try open(primary, "recaps-notification-opened")
    }
}
