import XCTest

/// Every Home route into Settings must land on its own page on every fresh start, not the Settings list.
final class EmptyHomeSettingsUITests: XCTestCase {
    private let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")

    @MainActor func testEveryHomeRouteOpensItsPageOnTenFreshStarts() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        var failures: [String] = []
        for launch in 1...10 {
            freshStart(app)
            let importRow = app.descendants(matching: .any)["recaps.imports.empty"].firstMatch
            _ = check(app, launch: launch, route: "empty-Home import", open: {
                importRow.tap()
            }, marker: app.buttons["Add a File"].firstMatch, failures: &failures)
            if !closeSettings(app) { failures.append("launch \(launch) empty-Home import: Settings did not close") }

            let aiSettings = app.descendants(matching: .any)["recaps.aiSettings"].firstMatch
            _ = check(app, launch: launch, route: "AI Settings", open: {
                aiSettings.tap()
            }, marker: app.descendants(matching: .any)["ai.firstRecap"].firstMatch, failures: &failures)
            if !closeSettings(app) { failures.append("launch \(launch) AI Settings: Settings did not close") }

            let more = app.descendants(matching: .any)["recaps.more"].firstMatch
            _ = check(app, launch: launch, route: "more menu import", open: {
                more.tap()
            }, marker: app.buttons["Add a File"].firstMatch, openOnly: { app.descendants(matching: .any)["recaps.imports"].firstMatch }, failures: &failures)
            if !closeSettings(app) { failures.append("launch \(launch) more menu import: Settings did not close") }
        }
        XCTAssertTrue(failures.isEmpty, failures.joined(separator: "\n"))
    }

    @MainActor private func freshStart(_ app: XCUIApplication) {
        app.terminate()
        app.launchArguments = ["-RecapSampleData", "NO", "-account.recordNow", "NO", "-processing.onDeviceOnly", "YES",
                               "-RecapAppearance", "light", "-recaps.sidebarShown", "YES", "-RecapTourNoAppleModel"]
        app.launch()
        dismissSystemAlerts()
        let start = app.buttons["Use Without an Account"].firstMatch
        XCTAssertTrue(start.waitForExistence(timeout: 20), "welcome screen never appeared")
        start.tap()
        let importRow = app.descendants(matching: .any)["recaps.imports.empty"].firstMatch
        XCTAssertTrue(waitUntil(timeout: 25, condition: { dismissSystemAlerts(); return importRow.exists }),
                      "empty Home import row never appeared")
    }

    @MainActor private func check(_ app: XCUIApplication, launch: Int, route: String, open: () -> Void,
                                  marker: XCUIElement, openOnly: (() -> XCUIElement)? = nil,
                                  failures: inout [String]) -> Bool {
        open()
        if let openOnly {
            let item = openOnly()
            guard item.waitForExistence(timeout: 8) else {
                failures.append("launch \(launch) \(route): menu item missing")
                return false
            }
            item.tap()
        }
        if marker.waitForExistence(timeout: 10) { return true }
        let navs = app.navigationBars.allElementsBoundByIndex.map(\.identifier).joined(separator: ",")
        failures.append("launch \(launch) \(route): landed outside its page (nav bars: \(navs))")
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "launch-\(launch)-\(route.replacingOccurrences(of: " ", with: "-"))"
        shot.lifetime = .keepAlways
        add(shot)
        return false
    }

    @MainActor private func closeSettings(_ app: XCUIApplication) -> Bool {
        let importRow = app.descendants(matching: .any)["recaps.imports.empty"].firstMatch
        func homeShown() -> Bool { importRow.exists && importRow.isHittable }
        for _ in 0..<4 {
            if homeShown() { return true }
            let close = app.buttons["Close"].firstMatch
            if close.exists && close.isHittable {
                close.tap()
                if waitUntil(timeout: 8, condition: homeShown) { return true }
            }
            let back = app.buttons["BackButton"].firstMatch
            if back.exists && back.isHittable { back.tap() }
            else if app.navigationBars.buttons.firstMatch.exists && app.navigationBars.buttons.firstMatch.isHittable {
                app.navigationBars.buttons.firstMatch.tap()
            } else { break }
            usleep(400_000)
        }
        return waitUntil(timeout: 8, condition: homeShown)
    }

    @MainActor private func dismissSystemAlerts() {
        for _ in 0..<4 {
            let alert = springboard.alerts.firstMatch
            guard alert.exists else { return }
            let buttons = alert.buttons.allElementsBoundByIndex
            if let button = buttons.first(where: { $0.label.localizedCaseInsensitiveContains("allow") })
                ?? buttons.first(where: { $0.label == "OK" }) {
                button.tap()
            } else { return }
            usleep(200_000)
        }
    }

    @MainActor private func waitUntil(timeout: TimeInterval, condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            usleep(200_000)
        }
        return condition()
    }
}
