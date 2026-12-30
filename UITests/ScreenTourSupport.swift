import XCTest

@MainActor
enum ScreenTourSupport {
    static func launch(_ app: XCUIApplication) {
        if app.launchArguments.isEmpty {
            app.launchArguments = ["-RecapSampleDay", "-account.recordNow", "YES", "-processing.onDeviceOnly", "YES", "-RecapAppearance", "light",
                                   "-RecapTourDiagnostics"]
        }
        app.launch()
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        // firstMatch: iOS 27.3 exposes the motion alert's Allow button twice (nested), and a
        // plain subscript query then fails with "Multiple matching elements found".
        for title in ["Allow", "OK", "Allow While Using App"] {
            let button = springboard.alerts.buttons[title].firstMatch
            if button.waitForExistence(timeout: 3) { button.tap(); return }
        }
    }

    static func back(_ app: XCUIApplication) {
        let system = app.buttons["BackButton"]
        if system.exists { system.tap(); return }
        let bar = app.navigationBars.buttons.firstMatch
        if bar.exists { bar.tap() }
    }

    static func dismissSheet(_ app: XCUIApplication) {
        for label in ["Done", "Close", "Cancel"] where app.buttons[label].firstMatch.exists {
            app.buttons[label].firstMatch.tap(); return
        }
        app.swipeDown()
    }
}
