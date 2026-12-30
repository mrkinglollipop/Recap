import XCTest
import UIKit

/// Live navigation proof on the assigned Duo. The driver sets its physical hinge before the run.
/// No credentials are supplied; the key must be absent before opening Spending.
final class SpendingUITests: XCTestCase {
    @MainActor func testSpendingNavigationAndOnDeviceImprove() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-RecapSampleData", "YES", "-account.recordNow", "YES", "-processing.onDeviceOnly", "YES"]
        app.launch()
        XCTAssertTrue(app.buttons["Recaps"].firstMatch.waitForExistence(timeout: 20))
        if app.buttons["Show Sidebar"].isHittable { app.buttons["Show Sidebar"].tap() }
        XCTAssertTrue(app.buttons["Settings"].waitForExistence(timeout: 20))
        app.buttons["Settings"].tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 15), app.debugDescription)
        let pose = app.windows.firstMatch.frame.width > 600 ? "unfolded" : "folded"
        let spending = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Spending")).firstMatch
        try reveal(spending, app: app, detail: false)
        snapshot("live-settings-" + pose, app)
        spending.tap()
        XCTAssertTrue(app.navigationBars["Spending"].waitForExistence(timeout: 12), app.debugDescription)
        snapshot("live-spending-" + pose, app)
        let systemBack = app.buttons.matching(identifier: "BackButton")
        let extraSettings = app.buttons.matching(NSPredicate(format: "label == %@", "Settings")).allElementsBoundByIndex.filter { $0.isHittable && $0.identifier != "BackButton" }
        XCTAssertEqual(extraSettings.count, 0, "Do not add a Settings arrow beside the system back control")
        if pose == "folded" { XCTAssertEqual(systemBack.allElementsBoundByIndex.filter { $0.isHittable }.count, 1) }
        else {
            XCTAssertTrue(spending.isHittable, "Unfolded Settings keeps its selected sidebar row visible")
            XCTAssertEqual(app.buttons.matching(NSPredicate(format: "label == %@", "Hide Sidebar")).allElementsBoundByIndex.filter { $0.isHittable }.count, 1, "Settings exposes the shared explicit sidebar toggle")
        }
        let limit = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Monthly Limit")).firstMatch
        try reveal(limit, app: app, detail: true)
        limit.tap()
        XCTAssertTrue(app.navigationBars["Monthly Limit"].waitForExistence(timeout: 10), app.debugDescription)
        snapshot("live-monthly-limit-" + pose, app)
        let other = app.buttons["Other Amount"]
        try reveal(other, app: app, detail: true)
        other.tap()
        let amount = app.textFields["Other amount in dollars"]
        XCTAssertTrue(amount.waitForExistence(timeout: 5)); amount.tap()
        let oldValue = amount.value as? String ?? ""
        amount.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: oldValue.count) + "75")
        XCTAssertTrue(app.buttons["Save"].isEnabled)
        snapshot("live-monthly-custom-" + pose, app)
        let cancel = app.buttons["Cancel"].firstMatch
        XCTAssertTrue(cancel.waitForExistence(timeout: 5)); cancel.tap()
        if pose == "folded" {
            XCTAssertTrue(systemBack.firstMatch.waitForExistence(timeout: 5))
            try XCTUnwrap(systemBack.allElementsBoundByIndex.first { $0.isHittable }).tap()
        }
        let ai = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "AI")).firstMatch
        try reveal(ai, app: app, detail: false)
        ai.tap()
        XCTAssertTrue(app.navigationBars["AI"].waitForExistence(timeout: 10), app.debugDescription)
        let improve = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Improve Recaps")).firstMatch
        try reveal(improve, app: app, detail: true)
        XCTAssertFalse(improve.isEnabled, "On-Device Only prevents sending recaps for cloud improvement")
        snapshot("live-improve-" + pose, app)
    }
    @MainActor private func reveal(_ element: XCUIElement, app: XCUIApplication, detail: Bool) throws {
        for _ in 0..<14 {
            if element.exists && element.isHittable { return }
            let forms = app.collectionViews.allElementsBoundByIndex.filter { $0.isHittable }
            let form = detail ? forms.last : forms.first
            guard let form else { break }
            form.swipeUp()
        }
        XCTAssertTrue(element.exists && element.isHittable, app.debugDescription)
    }
    @MainActor private func snapshot(_ name: String, _ app: XCUIApplication) {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let folder = root.appendingPathComponent("SP1-shots")
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let shots = XCUIScreen.screens.map { $0.screenshot() }
            for (index, shot) in shots.enumerated() {
                try shot.pngRepresentation.write(to: folder.appendingPathComponent(name + "-screen-\(index).png"))
            }
            let shot = app.windows.firstMatch.frame.width > 600
                ? shots.max(by: { $0.image.size.width < $1.image.size.width }) ?? app.screenshot()
                : app.screenshot()
            try shot.pngRepresentation.write(to: folder.appendingPathComponent(name + ".png"))
            try app.debugDescription.write(to: folder.appendingPathComponent(name + ".txt"), atomically: true, encoding: .utf8)
        } catch { XCTFail("Could not save UI evidence: \(error)") }
    }
}
