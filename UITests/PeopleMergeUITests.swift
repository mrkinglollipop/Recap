import XCTest
import UIKit

/// MRG1: native merge confirmation and Undo, plus four rendered accessibility proofs.
/// The host capture handshake selects the Duo's active display; XCTest can capture its inactive cover.
final class PeopleMergeUITests: XCTestCase {
    /// Add and Select are separate bar buttons at full width and items in the People ⋯ menu (`people.more`) when
    /// the list is the unfolded sidebar; this opens the menu first when that is where they are.
    @MainActor private func peopleAction(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        let item = app.descendants(matching: .any)[id].firstMatch
        let more = app.descendants(matching: .any)["people.more"].firstMatch
        if !item.waitForExistence(timeout: 3) && more.exists { more.tap(); _ = item.waitForExistence(timeout: 5) }
        return item
    }
    @MainActor private func element(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.descendants(matching: .any)[id].firstMatch
    }

    @MainActor private func launch(mode: String = "light-default", showMergeSheet: Bool = false) -> XCUIApplication {
        let app = XCUIApplication()
        let parts = mode.split(separator: "-")
        let category = mode.hasSuffix("largest") ? UIContentSizeCategory.accessibilityExtraExtraExtraLarge : .large
        app.launchArguments = ["-F5AskScenario", "mrg1", "-RecapSampleData", "YES", "-processing.onDeviceOnly", "YES",
                               "-MRG1Appearance", String(parts[0]), "-UIPreferredContentSizeCategoryName", category.rawValue]
        if showMergeSheet { app.launchArguments += ["-MRG1MergeSheet", "YES"] }
        app.launch()
        if showMergeSheet { return app }
        let later = app.buttons["Record now, set up later"]
        if later.waitForExistence(timeout: 3) { later.tap() }
        let people = app.buttons["People"].firstMatch
        XCTAssertTrue(people.waitForExistence(timeout: 15), app.debugDescription)
        people.tap()
        return app
    }

    @MainActor private func reveal(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        let row = element(app, id)
        for _ in 0..<6 {
            let clearOfBottom = !id.hasPrefix("person.") || (row.exists && row.frame.midY < app.frame.maxY - 150)
            if row.exists && row.isHittable && clearOfBottom { break }
            app.swipeUp()
        }
        XCTAssertTrue(row.waitForExistence(timeout: 5), app.debugDescription)
        return row
    }

    @MainActor func testPeopleMergeAndUndoKeepVoicePerson() {
        continueAfterFailure = false
        let app = launch()
        openSelection(app)
        confirmAndUndo(app)
    }

    @MainActor func testSuggestionMergeAndUndoKeepVoicePerson() {
        continueAfterFailure = false
        let app = launch()
        reveal(app, "person.Ky Demarko").tap()
        reveal(app, "person.duplicate.merge").tap()
        confirmAndUndo(app)
    }

    @MainActor func testPersonPageManualMergeDefaultsToVoicePerson() {
        continueAfterFailure = false
        let app = launch()
        reveal(app, "person.Ky Demarko").tap()
        element(app, "person.more").tap()
        app.buttons["Merge With…"].tap()
        let other = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Kai DeMarco")).firstMatch
        for _ in 0..<6 {
            if other.exists && other.isHittable && other.frame.midY < app.frame.maxY - 100 { break }
            app.swipeUp()
        }
        other.tap()
        XCTAssertTrue(app.navigationBars["Merge 2 people"].waitForExistence(timeout: 8), app.debugDescription)
        let confirmation = reveal(app, "merge.confirm")
        XCTAssertTrue(confirmation.label.contains("Kai DeMarco"), app.debugDescription)
    }

    @MainActor private func openSelection(_ app: XCUIApplication) {
        peopleAction(app, "people.select").tap()
        reveal(app, "person.Ky Demarko").tap()
        reveal(app, "person.Kai DeMarco").tap()
        XCTAssertTrue(element(app, "people.merge").isEnabled, app.debugDescription)
        element(app, "people.merge").tap()
    }

    @MainActor private func confirmAndUndo(_ app: XCUIApplication) {
        let confirmation = reveal(app, "merge.confirm")
        XCTAssertTrue(confirmation.label.contains("Kai DeMarco"), app.debugDescription)
        confirmation.tap()
        XCTAssertTrue(app.buttons["Undo"].waitForExistence(timeout: 5), app.debugDescription)
        app.buttons["Undo"].tap()
        XCTAssertTrue(reveal(app, "person.Ky Demarko").exists)
        XCTAssertTrue(reveal(app, "person.Kai DeMarco").exists)
    }

    @MainActor func testCaptureMergeSheetLightDarkAndLargestText() throws {
        continueAfterFailure = false
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let requests = root.appendingPathComponent("build/mrg1-ui-capture")
        guard FileManager.default.fileExists(atPath: requests.appendingPathComponent("active").path) else {
            throw XCTSkip("Start the MRG1 host screenshot helper before this capture-only test")
        }
        func request(_ name: String) throws {
            try Data().write(to: requests.appendingPathComponent(name + ".request"), options: .atomic)
            let ready = requests.appendingPathComponent(name + ".ready")
            let deadline = Date().addingTimeInterval(25)
            while !FileManager.default.fileExists(atPath: ready.path), Date() < deadline { Thread.sleep(forTimeInterval: 0.1) }
            XCTAssertTrue(FileManager.default.fileExists(atPath: ready.path), name)
        }
        for mode in ["light-default", "dark-default", "light-largest", "dark-largest"] {
            let app = launch(mode: mode, showMergeSheet: true)
            XCTAssertTrue(app.navigationBars["Merge 2 people"].waitForExistence(timeout: 8), app.debugDescription)
            try request("capture-" + mode)
            try app.debugDescription.write(to: root.appendingPathComponent("MRG1-shots/" + mode + "-tree.txt"), atomically: true, encoding: .utf8)
            let confirmation = reveal(app, "merge.confirm")
            XCTAssertTrue(confirmation.isHittable, "Confirmation remains reachable at \(mode)")
            XCTAssertTrue(confirmation.label.contains("Kai DeMarco"), app.debugDescription)
            try request("capture-" + mode + "-scrolled")
            app.terminate()
        }
    }
}
