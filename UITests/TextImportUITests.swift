import XCTest
import UIKit

/// The real app and system PasteButton, with synthetic text on the simulator clipboard.
final class TextImportUITests: XCTestCase {
    @MainActor func testV2ImportsLightKeepsAddActionReachable() throws {
        try captureV2Imports(mode: "light")
    }
    @MainActor func testV2ImportsDarkKeepsAddActionReachable() throws {
        try captureV2Imports(mode: "dark")
    }

    /// The runner sets the pinned simulator appearance before selecting the matching test.
    @MainActor private func captureV2Imports(mode: String) throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-RecapSampleData", "YES", "-RecapImportScreen", "imports"]
        app.launch()
        let add = app.buttons["Add a File"]
        XCTAssertTrue(add.waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertTrue(add.isEnabled)
        XCTAssertTrue(add.isHittable)
        let shot = XCUIScreen.main.screenshot()
        let attachment = XCTAttachment(screenshot: shot)
        attachment.name = "V2 Imports " + mode
        attachment.lifetime = .keepAlways
        self.add(attachment)
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("V15-shots/native")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try shot.pngRepresentation.write(to: folder.appendingPathComponent("native-imports-" + mode.lowercased() + ".png"))
        app.terminate()
    }

    @MainActor func testPasteImportsIntoRecaps() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-RecapSampleData", "NO"]
        app.launch()
        // Settings redo, part 2: Imports moved from Settings to Home's More menu; the page it opens is unchanged.
        let more = app.descendants(matching: .any)["recaps.more"].firstMatch
        XCTAssertTrue(more.waitForExistence(timeout: 15), app.debugDescription)
        more.tap()
        let imports = app.descendants(matching: .any)["recaps.imports"].firstMatch
        XCTAssertTrue(imports.waitForExistence(timeout: 10), app.debugDescription)
        imports.tap()
        UIPasteboard.general.string = "Mark: IMT native clipboard passage. We will bring the garden forms on Saturday."
        let paste = app.buttons["Paste"]
        XCTAssertTrue(paste.waitForExistence(timeout: 10), app.debugDescription)
        attach("imports")
        XCTAssertTrue(paste.isEnabled, "The synthetic clipboard fixture must enable Paste. " + app.debugDescription)
        paste.tap()
        let add = app.buttons["Add"].firstMatch
        XCTAssertTrue(add.waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertEqual(app.buttons.matching(identifier: "Cancel").count, 1, "Check has one Cancel action")
        attach("check")
        add.tap()
        let done = app.buttons["Done"].firstMatch
        XCTAssertTrue(done.waitForExistence(timeout: 10), app.debugDescription)
        attach("added")
        done.tap()
        // Settings owns a system sheet. Dismissing it returns to the Recaps list.
        if !app.buttons["Close"].firstMatch.exists {
            let back = app.buttons["BackButton"].firstMatch
            if back.exists { back.tap() }
        }
        let settingsDone = app.buttons["Close"].firstMatch
        XCTAssertTrue(settingsDone.waitForExistence(timeout: 3), app.debugDescription)
        settingsDone.tap()
        let passage = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "IMT native clipboard")).firstMatch
        XCTAssertTrue(passage.waitForExistence(timeout: 10), app.debugDescription)
        attach("recaps")
        passage.tap()
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "IMT native clipboard")).firstMatch.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertFalse(app.buttons["Play audio"].exists)
        attach("recap-detail")
    }
    @MainActor private func attach(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = "imt-" + name; attachment.lifetime = .keepAlways
        add(attachment)
    }
}
