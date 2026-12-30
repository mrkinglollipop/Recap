import XCTest
import UIKit

/// Run on each native iPhone Duo pose with a job simulator and no real agent credentials.
@MainActor final class RoutineAgentResumeUITests: XCTestCase {
    private let app = XCUIApplication()
    private let preferences = XCUIApplication(bundleIdentifier: "com.apple.Preferences")

    func testSavedRoutineKeepsAddAgentDraftWhenSwitchingApps() {
        continueAfterFailure = false
        switchAppsAndResume(cycles: 1)
    }

    /// Repeated foreground transitions are a stress check, not retries: every cycle must pass.
    func testSavedRoutineKeepsAddAgentDraftThroughTenAppSwitches() {
        continueAfterFailure = false
        switchAppsAndResume(cycles: 10)
    }

    private func switchAppsAndResume(cycles: Int) {
        let suffix = UUID().uuidString.prefix(6)
        let original = "Grok Bot \(suffix)"
        let draftName = "Other Webhook \(suffix)"
        openSavedRoutine(agent: original, routine: "Agent routine \(suffix)")
        fillDraft(name: draftName)
        capture("before-switch")

        for cycle in 1...cycles {
            preferences.activate()
            let away = NSPredicate { _, _ in [.runningBackground, .runningBackgroundSuspended].contains(self.app.state) }
            XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: away, object: nil)], timeout: 15), .completed,
                           "Recap must actually leave the foreground, without terminating")
            app.activate()
            XCTAssertTrue(app.wait(for: .runningForeground, timeout: 15))
            assertDraft(draftName, after: "app switch \(cycle)")
            if cycle == cycles { capture("after-switch") }
            print("Routine agent draft survived app switch \(cycle)/\(cycles)")
        }
        tap(agentSaveButton)
        XCTAssertTrue(revealAgentRow(draftName).exists, "The saved draft is listed")
        capture("after-save")
        XCTAssertTrue(revealAgentRow(original, towardStart: true).exists, "Saving does not displace the old agent")
        tap(app.buttons["Done"].firstMatch)
        XCTAssertEqual(agentToken.value as? String, draftName, "Saving selects the new agent in this routine")
        tap(app.buttons["routine.save"].firstMatch)
        XCTAssertTrue(app.navigationBars["Routines"].firstMatch.waitForExistence(timeout: 10), "Settings remains on Routines")
    }

    /// Run unfolded, where rotating the Duo changes the actual width while Recap remains open.
    func testSavedRoutineKeepsAddAgentDraftWhenResizing() {
        continueAfterFailure = false
        let suffix = UUID().uuidString.prefix(6)
        let device = XCUIDevice.shared
        let originalOrientation = device.orientation
        defer { device.orientation = originalOrientation }
        openSavedRoutine(agent: "Grok Bot \(suffix)", routine: "Agent resize \(suffix)")
        let draftName = "Other Webhook \(suffix)"
        fillDraft(name: draftName)
        capture("before-resize")
        let width = app.windows.firstMatch.frame.width
        let next: UIDeviceOrientation = device.orientation.isLandscape ? .portrait : .landscapeLeft
        device.orientation = next
        let changed = NSPredicate { _, _ in abs(self.app.windows.firstMatch.frame.width - width) > 20 }
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: changed, object: nil)], timeout: 12), .completed,
                       "The resize test must change the real app window width")
        capture("after-resize")
        assertDraft(draftName, after: "resize")
        tap(agentSaveButton)
        XCTAssertTrue(revealAgentRow(draftName).exists, "The resized draft can still be saved")
        capture("after-resize-save")
    }

    func testEditingSavedAgentKeepsTheRoutineSelection() {
        continueAfterFailure = false
        let suffix = UUID().uuidString.prefix(6)
        let original = "Grok Bot \(suffix)"
        let renamed = original + " Cedar"
        openSavedRoutine(agent: original, routine: "Agent rename \(suffix)")
        let edit = app.buttons["Edit \(original)"].firstMatch
        XCTAssertEqual(edit.label, "Edit \(original)")
        capture("agent-list-with-edit")
        tap(edit)
        XCTAssertTrue(app.navigationBars["Edit Agent"].firstMatch.waitForExistence(timeout: 10))
        XCTAssertEqual(app.buttons["BackButton"].firstMatch.label, "Back")
        XCTAssertEqual(field("Name").value as? String, original)
        XCTAssertEqual(field("The Webhook’s “POST to” address").value as? String, "https://old-agent.example/test")
        let key = app.secureTextFields.firstMatch
        XCTAssertTrue(key.exists)
        let displayedKey = key.value as? String
        XCTAssertTrue(displayedKey == nil || displayedKey == key.placeholderValue, "Edit never loads the saved key into the field")
        XCTAssertTrue(agentSaveButton.isEnabled, "An existing agent does not require a replacement key")
        capture("edit-agent")
        replaceName(with: renamed)
        tap(agentSaveButton)
        let updated = revealAgentRow(renamed)
        XCTAssertTrue(updated.exists, "Edit updates the existing row")
        let old = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@ AND NOT (label BEGINSWITH %@)", original, renamed)).firstMatch
        XCTAssertFalse(old.exists, "Rename does not leave a second selectable agent")
        updated.swipeLeft()
        XCTAssertTrue(app.buttons["Remove"].firstMatch.waitForExistence(timeout: 10))
        tap(app.buttons["Edit"].firstMatch)
        XCTAssertTrue(app.navigationBars["Edit Agent"].firstMatch.waitForExistence(timeout: 10), "Edit is also available by swiping")
        tap(app.buttons["BackButton"].firstMatch)
        tap(app.buttons["Done"].firstMatch)
        XCTAssertEqual(agentToken.value as? String, renamed, "The same routine still points to the renamed agent")
    }

    private func openSavedRoutine(agent: String, routine routineName: String) {
        // Start from the same orientation even when a preceding run left the simulator rotated.
        XCUIDevice.shared.orientation = .portrait
        app.launchArguments = ["-RecapSampleDay", "-account.recordNow", "YES", "-processing.onDeviceOnly", "YES", "-RecapAppearance", "light"]
        ScreenTourSupport.launch(app)
        XCTAssertTrue(app.buttons["Recaps"].firstMatch.waitForExistence(timeout: 25))
        if app.buttons["Show Sidebar"].firstMatch.isHittable { app.buttons["Show Sidebar"].firstMatch.tap() }
        tap(app.descendants(matching: .any)["recaps.more"].firstMatch)
        tap(app.descendants(matching: .any)["recaps.settings"].firstMatch)
        let settings = app.collectionViews.containing(.any, identifier: "recordingRules.settings").firstMatch
        let routines = app.buttons["recordingRules.settings"].firstMatch
        tap(routines, scrolling: settings.exists ? settings : app.collectionViews.firstMatch)

        // Create, save and reopen a routine already pointing at an agent, as in the reported flow.
        tap(app.buttons["recordingRules.add"].firstMatch)
        let routineField = app.textFields["routine.name"].firstMatch
        tap(routineField)
        routineField.typeText(routineName + "\n")
        tap(app.buttons["routine.addStep"].firstMatch)
        tap(app.buttons["A Recap Is Written"].firstMatch, scrolling: app.collectionViews["recordingRules.triggerList"].firstMatch)
        tap(app.buttons["Next"].firstMatch)
        tap(app.buttons["Add Action"].firstMatch)
        // On the inner display the Add Action search keyboard covers the lower rows. Search for the
        // action to bring it into the visible part of the sheet rather than tapping through the keyboard.
        if app.windows.firstMatch.frame.width > 600 {
            let search = app.searchFields["Search Actions"].firstMatch
            tap(search)
            search.typeText("Send to Agent")
        }
        tap(app.buttons["Send to Agent"].firstMatch, scrolling: app.collectionViews.allElementsBoundByIndex.last)
        tap(agentToken)
        tapAddAgent()
        chooseKind("Grok Bot")
        replaceName(with: agent)
        fillAddress("https://old-agent.example/test", field: "The Webhook’s “POST to” address")
        fillKey()
        tap(agentSaveButton)
        XCTAssertTrue(revealAgentRow(agent).exists, "A successful Save must list the new agent")
        tap(app.buttons["Done"].firstMatch)
        tap(app.buttons.matching(NSPredicate(format: "label == %@ AND identifier != %@", "Save", "routine.save")).firstMatch)
        tap(app.buttons["routine.save"].firstMatch)
        let routine = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", routineName + ",")).firstMatch
        tap(routine, scrolling: app.scrollViews.allElementsBoundByIndex.first)
        tap(agentToken)
        XCTAssertTrue(revealAgentRow(agent).exists, "Reopening reads the saved connection")
    }

    private var agentToken: XCUIElement { app.buttons["Send to agent"].firstMatch }
    private var agentSaveButton: XCUIElement { app.buttons["agent.connection.save"].firstMatch }
    private var agentList: XCUIElement { app.collectionViews["agent.connections"].firstMatch }

    private func revealAgentRow(_ name: String, towardStart: Bool = false) -> XCUIElement {
        let row = agentList.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", name + ",")).firstMatch
        guard agentList.waitForExistence(timeout: 10) else { return row }
        for _ in 0..<5 where !row.isHittable {
            if towardStart { agentList.swipeDown() } else { agentList.swipeUp() }
        }
        return row
    }

    private func chooseKind(_ title: String) {
        let kind = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Kind")).firstMatch
        tap(kind)
        tap(app.buttons[title].firstMatch)
    }

    private func fillDraft(name: String) {
        tapAddAgent()
        chooseKind("Other Webhook")
        replaceName(with: name)
        fillAddress("https://new-agent.example/test", field: "https://…")
        fillKey()
        XCTAssertTrue(agentSaveButton.isEnabled, "All required fields are filled before leaving the form")
    }

    private func tapAddAgent() {
        tap(agentList.buttons["Add Agent"].firstMatch, scrolling: agentList)
    }

    private func assertDraft(_ name: String, after event: String) {
        XCTAssertTrue(app.navigationBars["Add Agent"].firstMatch.waitForExistence(timeout: 10),
                      "Lost Add Agent after \(event); visible bars: \(app.navigationBars.allElementsBoundByIndex.map(\.identifier))")
        XCTAssertFalse(app.alerts["Save Password?"].exists, "The key field is not an iOS login after \(event)")
        XCTAssertEqual(field("Name").value as? String, name)
        XCTAssertEqual(field("https://…").value as? String, "https://new-agent.example/test", "Address and non-default kind survived")
        XCTAssertTrue(agentSaveButton.isEnabled, "The secure field kept its value without reading the key")
    }

    private func replaceName(with text: String) {
        let name = field("Name")
        tap(name, at: CGVector(dx: 0.95, dy: 0.5))
        let count = (name.value as? String)?.count ?? 0
        name.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: count) + text)
        XCTAssertEqual(name.value as? String, text, "The name field contains the intended test draft")
    }

    private func fillAddress(_ address: String, field: String) {
        let text = self.field(field)
        tap(text)
        text.typeText(address)
    }

    private func field(_ placeholder: String) -> XCUIElement {
        app.textFields.matching(NSPredicate(format: "placeholderValue == %@", placeholder)).firstMatch
    }

    private func fillKey() {
        let key = app.secureTextFields.firstMatch
        tap(key)
        key.typeText("fixture-only-key")
    }

    private func tap(_ element: XCUIElement, scrolling scroll: XCUIElement? = nil, at point: CGVector = .init(dx: 0.5, dy: 0.5)) {
        if let scroll {
            for _ in 0..<5 where !element.isHittable { scroll.swipeUp() }
        }
        XCTAssertTrue(element.waitForExistence(timeout: 10), "Missing \(element)\n\(app.debugDescription)")
        element.coordinate(withNormalizedOffset: point).tap()
    }

    private func capture(_ name: String) {
        let pose = app.windows.firstMatch.frame.width > 600 ? "unfolded" : "folded"
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "\(pose)-\(name)"
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }
}
