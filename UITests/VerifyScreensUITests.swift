import XCTest

final class VerifyScreensUITests: XCTestCase {
    private var captured = Set<String>()
    /// Every stop, in ci/verify-scope.py's FULL order; RECAP_VERIFY_SCREENS narrows it to the changed screens.
    private static let tour = ["home", "home-cloud-failure", "today", "recap-summary", "recap-wand", "recap-wand-menu", "recap-write-failure", "recap-improving", "recap-cloud-failure",
                               "transcript", "transcript-line", "transcript-cloud-failure", "player", "recap-menu", "separate", "files", "folder",
                               "folder-picker", "folder-picker-selection", "color-picker", "people", "people-footnote", "people-footnote-swipe", "topics", "settings",
                               "settings-transcription", "settings-where", "settings-pendant", "settings-pendant-feedback", "settings-charging",
                               "settings-rule-charging", "settings-sources", "settings-privacy", "settings-ai", "settings-first-recap", "settings-templates", "pendant", "ask", "search", "family", "shared",
                               "profile", "profile-type", "profile-source", "profile-edit", "profile-pet", "profile-person",
                               "profile-conversations", "places", "week", "rules", "rules-new", "rules-trigger", "rules-focus", "rules-editor", "recap-prose", "recap-prose-apa", "quiet", "looks", "account-setup", "demo"]
    private var wanted: Set<String> {
        // Empty or an unexpanded "${...}" (Xcode Cloud, no stops in the branch name) means the full tour.
        let value = ProcessInfo.processInfo.environment["RECAP_VERIFY_SCREENS"] ?? ""
        return Set((value.isEmpty || value.hasPrefix("$") ? Self.tour.joined(separator: ",") : value).split(separator: ",").map(String.init))
    }

    /// `within` limits the covered-control check to an overlay such as an alert, whose page behind it is dimmed.
    /// `pose` names the screenshot when one stop takes several (the "looks" stop: dark and largest text).
    @MainActor private func inspect(_ app: XCUIApplication, screen: String, number: Int, ready: XCUIElement, within: XCUIElement? = nil,
                                    pose: String? = nil) {
        guard wanted.contains(screen) else { return }
        let isReady = ready.waitForExistence(timeout: 15)
        if !isReady { dumpTree(app, "\(screen) never became ready") }
        XCTAssertTrue(isReady, "\(screen) never became ready")
        let window = app.windows.firstMatch
        let windowFrame = window.frame
        let container = within ?? app.sheets.allElementsBoundByIndex.last ?? window
        let foreground = container.frame
        let bars = [app.navigationBars, app.toolbars, app.tabBars, app.keyboards]
        let obscurers: [CGRect] = bars.flatMap { query in query.allElementsBoundByIndex.map { $0.frame } }
        for kind in [XCUIElement.ElementType.button, .slider, .switch] {
            for element in container.descendants(matching: kind).allElementsBoundByIndex {
                let frame = element.frame
                let center = CGPoint(x: frame.midX, y: frame.midY)
                guard !frame.isEmpty, windowFrame.contains(center), foreground.contains(center),
                      !obscurers.contains(where: { $0.contains(center) }) else { continue }
                let name = element.identifier.isEmpty ? element.label : element.identifier
                let hittable = element.isHittable
                XCTAssertTrue(hittable, "Visible \(kind) '\(name)' is covered on \(screen)")
            }
        }
        // Use the app's screenshot rather than choosing an XCUIScreen. The Duo's active display depends on its pose,
        // and display order varies across Macs, so `screens.last` may be inactive.
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = String(format: "verify-%02d-%@", number, pose.map { "\(screen)-\($0)" } ?? screen)
        attachment.lifetime = .keepAlways
        add(attachment)
        captured.insert(screen)
    }

    /// Prints the accessibility tree between markers so ci/verify.sh can show it in the job log; XCTest keeps
    /// only the first line of a multi-line assertion message there, and the result bundle isn't always reachable.
    @MainActor private func dumpTree(_ app: XCUIApplication, _ stop: String) {
        print("VERIFY-TREE-BEGIN \(stop)\n\(app.debugDescription)\nVERIFY-TREE-END")
    }

    @MainActor private func require(_ element: XCUIElement, screen: String, message: String) -> Bool {
        guard wanted.contains(screen) else { return false }
        XCTAssertTrue(element.waitForExistence(timeout: 15), message)
        return element.exists
    }

    /// Audit F3: the main screens in dark mode and at the largest text size (AX5), which the light, default-size tour
    /// never showed (the AX5 word splits, P11, went unnoticed). Home, an open recap, Settings and Today on one launch of
    /// the sample day, then People and Topics on a second, so no pose goes back from the day page or through the Recaps
    /// tab (both unreliable on the folded Duo). Numbers 81-86 dark, 101-106 largest text.
    @MainActor private func lookScreens(_ app: XCUIApplication, _ cards: XCUIElementQuery) {
        for (pose, appearance, size, base) in [("dark", "dark", "UICTContentSizeCategoryL", 81),
                                               ("ax5", "light", "UICTContentSizeCategoryAccessibilityXXXL", 101)] {
            func relaunch() -> Bool {
                app.terminate()
                app.launchArguments = ["-RecapSampleDay", "-account.recordNow", "YES", "-processing.onDeviceOnly", "YES",
                                       "-RecapAppearance", appearance, "-UIPreferredContentSizeCategoryName", size, "-RecapTourDiagnostics",
                                       // Unfolded, a stray tap on the sidebar toggle is remembered (`recaps.sidebarShown`);
                                       // start every pose with the list showing.
                                       "-recaps.sidebarShown", "YES"]
                ScreenTourSupport.launch(app)
                guard cards.firstMatch.waitForExistence(timeout: 45) else { XCTFail("Home never showed a recap card (\(pose))"); return false }
                return true
            }
            guard relaunch() else { continue }
            inspect(app, screen: "looks", number: base, ready: cards.firstMatch, pose: "\(pose)-home")
            cards.firstMatch.tap()
            let pages = app.descendants(matching: .any)["recap.pages"].firstMatch
            inspect(app, screen: "looks", number: base + 1, ready: pages, pose: "\(pose)-recap")
            // Folded, the recap replaces the list: go back. Unfolded, the list stays in the sidebar and the first
            // navigation-bar button is the sidebar toggle, which back() would tap and hide the list.
            if !cards.firstMatch.isHittable { ScreenTourSupport.back(app) }
            let more = app.descendants(matching: .any)["recaps.more"].firstMatch
            if more.waitForExistence(timeout: 15) {
                more.tap()
                let settings = app.descendants(matching: .any)["recaps.settings"].firstMatch
                if settings.waitForExistence(timeout: 15) {
                    settings.tap()
                    inspect(app, screen: "looks", number: base + 5, ready: app.navigationBars["Settings"].firstMatch, pose: "\(pose)-settings")
                    ScreenTourSupport.dismissSheet(app)
                } else { XCTFail("Settings entry is missing (\(pose))") }
            } else { XCTFail("More entry is missing (\(pose))") }
            let today = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'recaps.day.' AND label BEGINSWITH 'Today'")).firstMatch
            if today.waitForExistence(timeout: 15) {
                today.tap()
                let day = app.descendants(matching: .any).matching(
                    NSPredicate(format: "identifier BEGINSWITH 'day.recap.' OR identifier == 'day.date'")).firstMatch
                inspect(app, screen: "looks", number: base + 2, ready: day, pose: "\(pose)-today")
            } else { XCTFail("Today entry is missing (\(pose))") }
            guard relaunch() else { continue }
            for (offset, tab) in [(3, "People"), (4, "Topics")] {
                let button = app.buttons[tab].firstMatch
                guard button.waitForExistence(timeout: 15) else { XCTFail("\(tab) tab is missing (\(pose))"); continue }
                button.tap()
                inspect(app, screen: "looks", number: base + offset, ready: app.navigationBars.firstMatch, pose: "\(pose)-\(tab.lowercased())")
            }
        }
    }

    /// Starts from a fresh Home: back navigation from the day page is unreliable on the folded Duo.
    @MainActor private func relaunchHome(_ app: XCUIApplication, _ cards: XCUIElementQuery) {
        app.terminate()
        ScreenTourSupport.launch(app)
        XCTAssertTrue(cards.firstMatch.waitForExistence(timeout: 45), "Home never showed a recap card after relaunch")
    }

    /// The recap's ⋯ menu, opened and then scrolled the way a person flicks through it, and the ⋯ button dragged
    /// upward with the menu closed. On the Duo the toolbar sits in the system side column, so both gestures land there.
    @MainActor private func organizationScreens(_ app: XCUIApplication) {
        let screens: Set<String> = ["recap-menu", "files", "folder", "folder-picker", "folder-picker-selection", "color-picker"]
        guard !wanted.isDisjoint(with: screens) else { return }
        // ORGB supplies the full production menu, including Folder and Colour (the seven colours in its sheet).
        app.terminate(); app.launchArguments = ["-F5AskScenario", "orgb", "-RecapSampleData", "YES",
                                                "-account.recordNow", "YES", "-processing.onDeviceOnly", "YES"]
        app.launch()
        defer { app.terminate(); app.launchArguments = [] }
        let card = app.descendants(matching: .any)["recaps.card.10"].firstMatch
        XCTAssertTrue(card.waitForExistence(timeout: 20), "The ORGB recap card is missing")
        card.tap()
        // Query the control itself. A broad `.any` query can resolve the labelled content inside the toolbar
        // Menu rather than the Menu button; on the Duo that child shares the compact top-button group and a tap
        // can land on Bookmark. `recap.more` belongs to the button which presents the production recap menu.
        let more = app.buttons["recap.more"].firstMatch
        XCTAssertTrue(more.waitForExistence(timeout: 10), "The recap's More menu is missing")
        XCTAssertTrue(more.isHittable, "The recap's More menu is covered")
        let outside = app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: 0.08))
        more.tap()
        let item = app.buttons["Fix"].firstMatch
        let open = item.waitForExistence(timeout: 10)
        if !open { dumpTree(app, "recap-menu") }
        XCTAssertTrue(open, "The recap's More menu did not open")
        // UIKit builds the menu rows from each item's title: SwiftUI's accessibilityLabel and accessibilityIdentifier on
        // a Button inside a Menu or context menu do not reach the row, so query the titles the menu shows ("Folder",
        // "Color"), as ORGBUITests does.
        let addToFolder = app.buttons["Folder"].firstMatch
        let colourRow = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Color")).firstMatch
        XCTAssertTrue(addToFolder.waitForExistence(timeout: 5), "Folder is missing from the recap menu")
        XCTAssertTrue(colourRow.waitForExistence(timeout: 5), "Color is missing from the recap menu")
        // This tour does not expose a `.menu` element, so use the full-width "Fix" row to locate the menu edges.
        // Colour has its own row and sheet because a menu palette cannot scroll: a swipe there selects a dot.
        let menuRow = item.frame.insetBy(dx: -1, dy: -1)
        XCTAssertTrue(colourRow.isHittable && menuRow.minX <= colourRow.frame.minX && colourRow.frame.maxX <= menuRow.maxX,
                      "Color is not a tappable row of the recap menu: \(colourRow.frame) in a menu row \(item.frame)")
        // MENU2: the full menu, including Rename, Select Lines and Delete, fits from top to bottom without scrolling under
        // a held finger. Use the full menu so the tour catches overflow.
        let screen = app.windows.firstMatch.frame
        for title in ["Bookmark", "Rename", "Select Lines", "Delete"] {
            let row = app.buttons[title].firstMatch
            XCTAssertTrue(row.waitForExistence(timeout: 5), "\(title) is missing from the recap menu")
            XCTAssertTrue(screen.contains(row.frame), "\(title) is off screen at \(row.frame) in \(screen): the recap menu scrolls")
        }
        attach(app, "recap-menu", name: "recap-menu-open")
        if open {
            // MENU1: hold on the open menu and drag it around, as a person does; it must fit and stay still.
            let start = item.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            start.press(forDuration: 0.4, thenDragTo: outside, withVelocity: .slow, thenHoldForDuration: 0.8)
            attach(app, "recap-menu", name: "recap-menu-dragged-up")
            if item.exists {
                start.press(forDuration: 0.4, thenDragTo: outside, withVelocity: .slow, thenHoldForDuration: 0.8)
                attach(app, "recap-menu", name: "recap-menu-dragged-down")
            }
            if app.buttons["Fix"].firstMatch.exists { outside.tap() }
        }
        // With the menu closed: hold the ⋯ button itself and drag up.
        let button = more.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        // End outside the menu. Releasing 120 points above ⋯ landed on a menu row and silently changed card 10
        // while this test was only exercising menu motion.
        button.press(forDuration: 0.4, thenDragTo: outside, withVelocity: .slow, thenHoldForDuration: 0.8)
        attach(app, "recap-menu", name: "recap-more-held-dragged")
        if app.buttons["Fix"].firstMatch.exists { outside.tap() }
        inspect(app, screen: "recap-menu", number: 12, ready: more)

        // The Colour sheet has seven dots in one horizontal row. Red is fully visible at first. Swiping without tapping
        // keeps the sheet open and the card untagged, and brings Grey fully into the row's tappable area.
        if !wanted.isDisjoint(with: ["recap-menu", "color-picker"]) {
            more.tap()
            XCTAssertTrue(colourRow.waitForExistence(timeout: 10), "Color is missing from the recap menu")
            colourRow.tap()
            let sheet = app.descendants(matching: .any)["tags.sheet"].firstMatch
            let row = app.descendants(matching: .any)["tags.row"].firstMatch
            let red = app.buttons["Red"].firstMatch, grey = app.buttons["Grey"].firstMatch
            let shown = row.waitForExistence(timeout: 10) && red.waitForExistence(timeout: 5) && grey.waitForExistence(timeout: 5)
            if !shown { dumpTree(app, "color-sheet") }
            XCTAssertTrue(shown, "The Color sheet did not open with its row of dots")
            let current = app.descendants(matching: .any)["tags.current"].firstMatch
            let tagsBefore = current.exists ? current.label : ""
            let container = row.frame.insetBy(dx: -1, dy: -1)
            XCTAssertTrue(red.isHittable && container.contains(red.frame),
                          "Red is not whole and tappable in the color row at the start: \(red.frame) in \(row.frame)")
            attach(app, "recap-menu", name: "recap-menu-palette-start")
            var swipes = 0
            repeat { row.swipeLeft(); swipes += 1 } while !(grey.isHittable && container.contains(grey.frame)) && swipes < 4
            attach(app, "recap-menu", name: "recap-menu-palette-swiped")
            XCTAssertTrue(row.exists, "A swipe on the colors closed the sheet: it acted as a tap")
            XCTAssertEqual(current.exists ? current.label : "", tagsBefore, "A swipe on the colors changed the card's tags")
            XCTAssertTrue(grey.isHittable, "Grey is not tappable after \(swipes) swipes on the color row")
            XCTAssertTrue(container.contains(grey.frame),
                          "Grey is clipped by the color row after \(swipes) swipes: \(grey.frame) in \(row.frame)")
            inspect(app, screen: "color-picker", number: 25, ready: row, within: sheet.exists ? sheet : row)
            let done = app.buttons["tags.done"].firstMatch
            if done.exists { done.tap() }
            XCTAssertTrue(XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: row)],
                                           timeout: 5) == .completed, "Done did not close the Color sheet")
        }

        // Reuse this already-open ORGB recap for the folder picker. The old tour launched the same fixture
        // independently for each stop, which pushed the two-pose run beyond its 40-minute job limit.
        if wanted.contains("folder-picker") {
            more.tap()
            XCTAssertTrue(addToFolder.waitForExistence(timeout: 10), "Folder is missing from the recap menu")
            addToFolder.tap()
            let summary = app.descendants(matching: .any)["folders.picker.summary"].firstMatch
            inspect(app, screen: "folder-picker", number: 23, ready: summary)
        }

        // Return to this fixture's Home in place. Selecting the already-selected Recaps tab does not pop its
        // navigation stack, which left the folded tour on the recap and failed "The organize fixture did not
        // return Home". Pop only when the compact layout has replaced the list; unfolded already shows the
        // cards in its sidebar. This keeps the reset deterministic without another application launch.
        let closePicker = app.buttons["Close"].firstMatch
        if closePicker.exists { closePicker.tap() }
        else if app.buttons["Fix"].firstMatch.exists { outside.tap() }

        // Tagging a card populates both the red tag row and Work, so the remaining journey captures Files,
        // Work and multi-selection without another application launch.
        let taggedCard = app.descendants(matching: .any)["recaps.card.11"].firstMatch
        if !taggedCard.waitForExistence(timeout: 2) {
            XCTAssertTrue(tapBack(app), "The recap has no Back button to return to the organize fixture")
        }
        XCTAssertTrue(taggedCard.waitForExistence(timeout: 20), "The organize fixture did not return Home")
        XCTAssertFalse(app.descendants(matching: .any)["recaps.card.10"].firstMatch.label.contains("Tagged"),
                       "The recap menu's drags or the color swipes changed the fixture's color tag")
        taggedCard.press(forDuration: 1.2)
        let holdColour = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Color")).firstMatch
        XCTAssertTrue(holdColour.waitForExistence(timeout: 5), "Color is missing from the hold menu")
        holdColour.tap()
        let red = app.buttons["Red"].firstMatch
        XCTAssertTrue(red.waitForExistence(timeout: 5), "The Color sheet did not open from the hold menu")
        red.tap()
        // The Files tab is not hittable while the sheet is still up: a tap on a colour closes it; close it if it stays.
        let closed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: red)
        if XCTWaiter().wait(for: [closed], timeout: 3) != .completed {
            dumpTree(app, "color-sheet-after-tag")
            let done = app.buttons["tags.done"].firstMatch
            if done.exists { done.tap() } else { outside.tap() }
        }
        // Tagging shows an 8-second "Tagged Red" toast with Undo. Folded, it floats over the whole stack, and when it
        // left halfway through the Files check that walks every button, the walk failed on a button that had gone.
        let undo = app.buttons["toast.undo"].firstMatch
        XCTAssertTrue(XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: undo)],
                                       timeout: 12) == .completed, "The Tagged Red toast did not leave")
        let filesTab = app.buttons["Files"].firstMatch
        XCTAssertTrue(filesTab.waitForExistence(timeout: 5), "The Files tab is missing")
        filesTab.tap()
        // Tap the row button itself. A broad descendant query can resolve CollectionRow's label
        // child, which receives the identifier but does not perform the folder navigation action.
        let folder = app.buttons["files.folder.2"].firstMatch
        let tag = app.descendants(matching: .any)["files.tag.red"].firstMatch
        XCTAssertTrue(folder.waitForExistence(timeout: 10) && tag.waitForExistence(timeout: 10),
                      "Files must show a non-empty folder and color tag")
        inspect(app, screen: "files", number: 21, ready: tag)
        if wanted.contains("folder") {
            folder.tap()
            let member = app.descendants(matching: .any)["recaps.card.11"].firstMatch
            if !member.waitForExistence(timeout: 10) { dumpTree(app, "folder") }
            inspect(app, screen: "folder", number: 22, ready: member)
            if wanted.contains("folder-picker-selection") {
                XCTAssertTrue(tapBack(app), "The folder page has no Back button to return to Files")
            }
        }

        if wanted.contains("folder-picker-selection") {
            // Select lives on Files pages, not Home. In a folder its action is Remove from Folder, so the Add to Folder
            // picker is reached from Not in a Folder, which holds cards 10 and 12 once 11 is tagged red (Work).
            let unfiled = app.buttons["files.unfiled"].firstMatch
            XCTAssertTrue(unfiled.waitForExistence(timeout: 10), "Not in a Folder is missing from Files")
            unfiled.tap()
            let select = app.buttons["recaps.select"].firstMatch
            XCTAssertTrue(select.waitForExistence(timeout: 10), "Select is missing from Not in a Folder")
            select.tap()
            for id in [10, 12] {
                let row = app.descendants(matching: .any)["recaps.card.\(id)"].firstMatch
                XCTAssertTrue(row.waitForExistence(timeout: 5), "Selection row \(id) is missing")
                row.tap()
            }
            // RDO1: the day heading's Select / Deselect, and the wand that redoes the checked recaps (disabled on sample data).
            let redo = app.descendants(matching: .any)["recaps.selection.redo"].firstMatch
            XCTAssertTrue(redo.waitForExistence(timeout: 5), "The wand is missing while selecting")
            let daySelect = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "recaps.day.select.")).firstMatch
            XCTAssertTrue(daySelect.waitForExistence(timeout: 5), "The day heading has no Select / Deselect while selecting")
            let selectionShot = XCTAttachment(screenshot: app.screenshot())
            selectionShot.name = "verify-24-selection-redo"
            selectionShot.lifetime = .keepAlways
            add(selectionShot)
            app.descendants(matching: .any)["recaps.selection.action"].firstMatch.tap()
            inspect(app, screen: "folder-picker-selection", number: 24,
                    ready: app.descendants(matching: .any)["folders.picker.summary"].firstMatch)
        }
    }

    /// A wand menu row. Its label also carries the detail line ("Opus 5.5, Improve Model · Default"), so match the start.
    @MainActor private func wandModelButton(_ app: XCUIApplication, _ title: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", title)).firstMatch
    }

    /// Waits for an element the tour must tap; prints the tree when it never comes.
    @MainActor private func found(_ app: XCUIApplication, _ element: XCUIElement, _ message: String) -> Bool {
        let exists = element.waitForExistence(timeout: 15)
        if !exists { dumpTree(app, message) }
        XCTAssertTrue(exists, message)
        return exists
    }

    /// Relaunches on the PRF1 profile fixture (`-F5AskScenario prf1`) and opens one name from the People tab.
    @MainActor private func openProfile(_ app: XCUIApplication, _ name: String) -> Bool {
        app.terminate()
        app.launchArguments = ["-F5AskScenario", "prf1", "-RecapSampleData", "YES", "-account.recordNow", "YES",
                               "-processing.onDeviceOnly", "YES", "-RecapAppearance", "light"]
        ScreenTourSupport.launch(app)
        let later = app.buttons["Use Without an Account"]
        if later.waitForExistence(timeout: 3) { later.tap() }
        let tab = app.buttons["People"].firstMatch
        guard found(app, tab, "People entry is missing on the profile fixture") else { return false }
        tab.tap()
        return openPerson(app, name)
    }

    /// Opens one name from the People list already on screen. Folded, a person page replaces the list, so Back
    /// returns to it first; unfolded, the list stays in the sidebar and there is no Back to tap.
    @MainActor private func openPerson(_ app: XCUIApplication, _ name: String) -> Bool {
        popToRoot(app)
        let rows = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'person.'"))
        guard found(app, rows.firstMatch, "The People list never loaded on the profile fixture") else { return false }
        // Pets are the last section; scroll the list itself (unfolded, the window's middle is the detail column, and
        // after Theo's page it holds a list too): the one holding a fixture name's row, else the first.
        let row = app.descendants(matching: .any)["person.\(name)"].firstMatch
        let lists = ["Theo Marsh", "Jordan", "Theo Marsch", "Ray", "Marcus"].map { app.collectionViews.containing(.any, identifier: "person.\($0)").firstMatch }
        var scrolls = 0
        while !(row.exists && row.isHittable) && scrolls < 5 {
            let list = lists.first(where: { $0.exists }) ?? app.collectionViews.firstMatch
            if list.exists { list.swipeUp() } else { app.swipeUp() }
            scrolls += 1
        }
        guard found(app, row, "\(name) is missing from People on the profile fixture") else { return false }
        row.tap()
        return true
    }

    /// Taps the system Back button until there is none (at most three pages). Only the system button: a split view's
    /// detail at its root has no Back, and the first navigation-bar button there is something else.
    /// The Duo can hold more than one (a hidden column's), so only a hittable one is tapped, as SettingsNavigationUITests does.
    @MainActor private func popToRoot(_ app: XCUIApplication) {
        for _ in 0..<3 { guard tapBack(app) else { return } }
    }
    @discardableResult @MainActor private func tapBack(_ app: XCUIApplication) -> Bool {
        guard let back = app.buttons.matching(identifier: "BackButton").allElementsBoundByIndex.first(where: { $0.isHittable }) else { return false }
        back.tap()
        return true
    }

    /// Swipes up on the first of `handles` that is on screen until `target` is, so the swipe scrolls the list that
    /// holds them, not whichever column is under the window's middle.
    @MainActor private func scrollUntilHittable(_ target: XCUIElement, handles: [XCUIElement]) {
        var scrolls = 0
        while !(target.exists && target.isHittable) && scrolls < 4 {
            guard let handle = handles.first(where: { $0.exists && $0.isHittable }) else { break }
            handle.swipeUp(); scrolls += 1
        }
    }

    /// Swipes down on the first visible handle (a row of the same list) until `target` exists; lazy rows above the
    /// current scroll position are not in the tree, so `waitForExistence` alone never finds them.
    @MainActor private func scrollUntilExists(_ target: XCUIElement, handles: [XCUIElement]) {
        var scrolls = 0
        while !(target.exists && target.isHittable) && scrolls < 4 {
            guard let handle = handles.first(where: { $0.exists && $0.isHittable }) else { break }
            handle.swipeDown(); scrolls += 1
        }
    }

    @MainActor private func element(_ app: XCUIApplication, _ identifier: String) -> XCUIElement {
        app.descendants(matching: .any)[identifier].firstMatch
    }
    @MainActor private func labelled(_ app: XCUIApplication, beginningWith prefix: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", prefix)).firstMatch
    }

    /// P11: unfolded, Home's bottom-bar search field floats over the sidebar list. At the end of the list, the last card
    /// must rest above the field, not under it. Scroll back up for the stops that follow.
    @MainActor private func lastCardClearsSearch(_ app: XCUIApplication) {
        let bar = app.searchFields.firstMatch
        guard bar.exists else { return }
        let list = app.collectionViews.containing(NSPredicate(format: "identifier BEGINSWITH 'recaps.'")).firstMatch
        for _ in 0..<6 { list.swipeUp() }
        let cards = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'recaps.card.'"))
        let lowest = cards.allElementsBoundByIndex.filter { $0.exists && !$0.frame.isEmpty }
            .max { $0.frame.maxY < $1.frame.maxY }
        attach(app, "home", name: "verify-01-home-list-end")
        if let lowest {
            XCTAssertLessThanOrEqual(lowest.frame.maxY, bar.frame.minY + 1,
                                     "At the end of Home's list the last card still sits under the search field")
        }
        for _ in 0..<6 { list.swipeDown() }
    }

    /// The last sample card sits partly under the floating search field in the unfolded sidebar, where a tap on its
    /// covered part lands on the field. Scroll the list clear of the bar the way the recap-summary stop does (HDR5),
    /// which passes on the same layout, then tap.
    @MainActor private func tapClearOfBottomBar(_ app: XCUIApplication, _ card: XCUIElement) {
        let cards = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'recaps.card.'"))
        let bar = app.searchFields.firstMatch
        var scrolls = 0
        while bar.exists && card.frame.maxY > bar.frame.minY && scrolls < 3 { cards.firstMatch.swipeUp(); scrolls += 1 }
        card.tap()
    }

    /// The OpenRouter refusal is spoken as the accessibility value (the Home card, the recap's progress line), never as
    /// a label, so a label check for it can never pass. `identifier` pins the check to that element.
    @MainActor private func valued(_ app: XCUIApplication, identifier: String, containing text: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSCompoundPredicate(andPredicateWithSubpredicates: [
            NSPredicate(format: "identifier BEGINSWITH %@", identifier),
            NSPredicate(format: "value CONTAINS %@", text)
        ])).firstMatch
    }

    /// PRF1: Jordan's page with details from conversations and typed ones, Profile type with its voice-tags warning,
    /// a detail's sources, the detail editor; then Theo Marsh's busier page; then Biscuit, a pet (pet details, no voice section).
    @MainActor private func profiles(_ app: XCUIApplication) {
        let jordanScreens: Set<String> = ["profile", "profile-type", "profile-source", "profile-edit"]
        defer { app.launchArguments = [] }
        if !wanted.isDisjoint(with: jordanScreens), openProfile(app, "Jordan") {
            let employer = app.descendants(matching: .any)["profile.fact.employer"].firstMatch
            if found(app, employer, "Jordan's Employer detail is missing") {
                inspect(app, screen: "profile", number: 14, ready: employer)
                if wanted.contains("profile-type") { profileType(app) }
                if !wanted.isDisjoint(with: ["profile-source", "profile-edit"]) { profileSources(app, employer) }
            }
        }
        // Theo Marsh and Biscuit share one launch: Biscuit is opened from the same People list after Theo's page.
        let theoWanted = !wanted.isDisjoint(with: ["profile-person", "profile-conversations"])
        let petWanted = wanted.contains("profile-pet")
        guard theoWanted || petWanted, openProfile(app, theoWanted ? "Theo Marsh" : "Biscuit") else { return }
        if theoWanted {
            personPage(app)
            guard petWanted, openPerson(app, "Biscuit") else { return }
        }
        let breed = app.descendants(matching: .any)["profile.fact.breed"].firstMatch
        inspect(app, screen: "profile-pet", number: 18, ready: breed)
        profilePet(app, breed)
    }

    /// Theo Marsh (PRF1 fixture): the first screen with the likely-duplicate card, the About paragraph as the lede and
    /// Recent capped at three; the ⋯ menu open; Recent's "All 5" row; the All conversations page by month; then the one
    /// profile card with "All 8 details".
    @MainActor private func personPage(_ app: XCUIApplication) {
        let lede = element(app, "profile.summary.about")
        guard found(app, lede, "Theo's About paragraph is missing") else { return }
        let merge = element(app, "person.duplicate.merge")
        let recentAll = element(app, "person.conversations.all")
        XCTAssertTrue(merge.waitForExistence(timeout: 10), "Theo's page does not offer the likely duplicate")
        inspect(app, screen: "profile-person", number: 26, ready: lede)
        if wanted.contains("profile-person") {
            let more = element(app, "person.more")
            if found(app, more, "The person page's More menu is missing") {
                more.tap()
                let typeItem = element(app, "person.type")
                // Checked within the open menu: the page behind it is partly covered by design.
                inspect(app, screen: "profile-person", number: 27, ready: typeItem, within: typeItem)
                // Close it by tapping the page itself, on the lede's leading edge: the menu opens from the trailing ⋯ and
                // never reaches there in either pose, and the lede has no action. A fixed window point does not work:
                // unfolded, the window's top left is the People sidebar, and a tap there left the menu open (run 44665240638).
                lede.coordinate(withNormalizedOffset: CGVector(dx: 0.05, dy: 0.5)).tap()
                XCTAssertTrue(typeItem.waitForNonExistence(timeout: 5), "The person's More menu did not close")
            }
        }
        // "All 5" comes after the header, the duplicate card, the lede and three rows, so it is below the first screen in
        // both poses, and the List builds a row only once it scrolls in: it is looked for after scrolling to it.
        scrollUntilHittable(recentAll, handles: [lede, merge, app.collectionViews.containing(.any, identifier: "profile.summary.about").firstMatch])
        if found(app, recentAll, "Recent has no All row for five conversations") {
            XCTAssertTrue(recentAll.label.hasSuffix("5 conversations"), "Recent's All row reads \(recentAll.label), not all 5 conversations")
            if wanted.contains("profile-conversations") {
                recentAll.tap()
                // The oldest conversation, 52 days back, is only on the All page, under an earlier month. With their gist
                // lines the rows are about 122 pt tall, so folded it is below the first screen and, the List building rows
                // only as they scroll in, not in the tree until scrolled to (run 44673772846); unfolded it fits, no swipe.
                // The swipe handles are the rows above it, lowest first: the List's own collection view fills the window
                // and is never hittable, so swiping on it never ran (run 44675905198).
                func row(_ title: String) -> XCUIElement {
                    app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", title)).firstMatch
                }
                let newest = row("Bike fitting at Cascade")
                let oldest = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "Borrowing the tile saw")).firstMatch
                if found(app, newest, "The All conversations page has no rows") {
                    scrollUntilHittable(oldest, handles: [row("Trail run on the ridge"), row("Nora’s first ride"),
                                                          row("Block party planning"), newest])
                }
                inspect(app, screen: "profile-conversations", number: 28, ready: oldest)
                let wentBack = tapBack(app)
                XCTAssertTrue(wentBack, "The All conversations page has no Back")
                XCTAssertTrue(recentAll.waitForExistence(timeout: 10), "Back did not return to Theo's page")
            }
        }
        if wanted.contains("profile-person") {
            let allDetails = element(app, "profile.all")
            scrollUntilHittable(allDetails, handles: [element(app, "profile.fact.birthday"), recentAll, lede, merge])
            inspect(app, screen: "profile-person", number: 29, ready: allDetails)
        }
    }

    /// Biscuit, a pet: the line under the name is the breed, the page has no Voice or Contact, and ⋯ has no Link Contact.
    @MainActor private func profilePet(_ app: XCUIApplication, _ breed: XCUIElement) {
        guard found(app, breed, "Biscuit's breed line is missing") else { return }
        XCTAssertTrue(breed.label.contains("Golden retriever"), "The pet's header line is its breed, not \(breed.label)")
        let list = app.collectionViews.firstMatch
        for _ in 0..<3 where list.exists { list.swipeUp() }
        XCTAssertFalse(app.staticTexts["Voice"].exists, "A pet's page shows the Voice row")
        XCTAssertFalse(app.descendants(matching: .any)["person.voice.review"].exists, "A pet's page offers voice review")
        XCTAssertFalse(app.staticTexts["Contact"].exists, "A pet's page shows a Contact section")
        let more = app.descendants(matching: .any)["person.more"].firstMatch
        guard found(app, more, "The pet page's More menu is missing") else { return }
        more.tap()
        guard found(app, app.descendants(matching: .any)["person.type"].firstMatch, "Profile Type is missing from the pet's More menu") else { return }
        XCTAssertFalse(app.descendants(matching: .any)["person.contact.link"].exists, "A pet can be linked to a contact")
        // Close the menu without choosing anything: tap the navigation bar area above it.
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.06)).tap()
    }

    /// ⋯ › Profile type on Jordan, who has voice-tagged clips: the sheet warns they will clear. Closed without changing.
    @MainActor private func profileType(_ app: XCUIApplication) {
        let more = app.descendants(matching: .any)["person.more"].firstMatch
        guard found(app, more, "The person page's More menu is missing") else { return }
        more.tap()
        let typeItem = app.descendants(matching: .any)["person.type"].firstMatch
        guard found(app, typeItem, "Profile type is missing from the person's More menu") else { return }
        typeItem.tap()
        let warning = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "voice tags")).firstMatch
        inspect(app, screen: "profile-type", number: 15, ready: warning)
        let choice = app.descendants(matching: .any)["profile.type.pet"].firstMatch
        app.swipeDown()
        XCTAssertTrue(choice.waitForNonExistence(timeout: 5), "Profile type did not close")
    }

    /// Employer, a detail learned from two conversations: its sources, then Correct Detail › Edit, cancelled.
    @MainActor private func profileSources(_ app: XCUIApplication, _ employer: XCUIElement) {
        employer.tap()
        let sentence = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "on the data team")).firstMatch
        guard found(app, sentence, "The Employer detail did not show its sources") else { return }
        inspect(app, screen: "profile-source", number: 16, ready: sentence)
        guard wanted.contains("profile-edit") else { return }
        let correct = app.descendants(matching: .any)["profile.correct"].firstMatch
        guard found(app, correct, "Correct Detail is missing") else { return }
        correct.tap()
        let edit = app.buttons["Edit"].firstMatch
        guard found(app, edit, "Edit is missing from Correct Detail") else { return }
        edit.tap()
        let alert = app.alerts.firstMatch
        inspect(app, screen: "profile-edit", number: 17, ready: alert, within: alert)
        let cancel = alert.buttons["Cancel"].firstMatch
        if cancel.exists { cancel.tap() }
    }

    /// Settings › Pendant (hero, Tap and Double Tap, then Microphone Gain under Light & Sound), Sources, and AI with
    /// Manage Accounts, in one visit to the open Settings. Unfolded, Settings is a split view: the root list is the
    /// 320 pt sidebar beside the page, so the root list itself is scrolled, never the window. Folded, a page replaces
    /// the list and Back returns to it.
    @MainActor private func settingsPages(_ app: XCUIApplication) {
        if wanted.contains("settings-pendant"), openSettingsRow(app, "Pendant") {
            let doubleTap = labelled(app, beginningWith: "Double Tap")
            inspect(app, screen: "settings-pendant", number: 21, ready: doubleTap)
            let gain = labelled(app, beginningWith: "Microphone Gain")
            let page = app.collectionViews["settings.pendant.list"].firstMatch
            XCTAssertTrue(page.waitForExistence(timeout: 15), "Pendant settings list is missing")
            var scrolls = 0
            while !(gain.exists && gain.isHittable) && scrolls < 6 {
                page.swipeUp()
                scrolls += 1
            }
            XCTAssertTrue(gain.exists && gain.isHittable, "Microphone Gain is not visible in Settings › Pendant")
            inspect(app, screen: "settings-pendant", number: 22, ready: gain)

        }
        if wanted.contains("settings-pendant-feedback") || wanted.contains("settings-charging") {
            app.terminate()
            app.launchArguments = ["-RecapSampleDay", "-account.recordNow", "YES", "-processing.onDeviceOnly", "YES",
                                   "-RecapAppearance", "light", "-capture.device", "11111111-1111-1111-1111-111111111111",
                                   "-capture.intent", "YES", "-RecapTourPendant"]
                + (wanted.contains("settings-charging") ? ["-RecapTourCharging"] : [])
            ScreenTourSupport.launch(app)
            let cards = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'recaps.card.'"))
            XCTAssertTrue(cards.firstMatch.waitForExistence(timeout: 45))
            let more = app.descendants(matching: .any)["recaps.more"].firstMatch
            more.tap(); app.descendants(matching: .any)["recaps.settings"].firstMatch.tap()
            if openSettingsRow(app, "Pendant") {
                let feedback = app.descendants(matching: .any)["settings.pendant.feedback"].firstMatch
                var swipes = 0
                let list = app.collectionViews["settings.pendant.list"].firstMatch
                while !(feedback.exists && feedback.isHittable) && swipes < 4 { list.swipeUp(); swipes += 1 }
                inspect(app, screen: "settings-pendant-feedback", number: 26, ready: feedback)
                let chargingStatus = app.descendants(matching: .any).matching(NSCompoundPredicate(
                    andPredicateWithSubpredicates: [
                        NSPredicate(format: "identifier == %@", "settings.pendant.status"),
                        NSPredicate(format: "label == %@", "Paused while charging")
                    ])).firstMatch
                swipes = 0
                while !(chargingStatus.exists && chargingStatus.isHittable) && swipes < 6 { list.swipeDown(); swipes += 1 }
                inspect(app, screen: "settings-charging", number: 27,
                        ready: chargingStatus)
            }
        }
        if wanted.contains("settings-rule-charging"), openSettingsRow(app, "Routines") {
            let add = app.buttons["recordingRules.add"].firstMatch
            XCTAssertTrue(add.waitForExistence(timeout: 15)); add.tap()
            // New Routine opens the builder; Add Step opens the trigger list.
            let addStep = app.buttons["routine.addStep"].firstMatch
            XCTAssertTrue(addStep.waitForExistence(timeout: 15), "The routine builder has no Add Step"); addStep.tap()
            // Triggers that don't work yet (Pendant Charging while #452 hides it, conversation triggers, Tags...) are not listed at all.
            let triggers = app.collectionViews["recordingRules.triggerList"].firstMatch
            XCTAssertTrue(triggers.waitForExistence(timeout: 15), "New Rule trigger list is missing")
            XCTAssertTrue(app.buttons["Time of Day"].firstMatch.waitForExistence(timeout: 15), "A working trigger is missing")
            for hidden in ["Pendant Charging", "A Conversation Ends", "A Tag Is Added"] {
                XCTAssertFalse(app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", hidden)).firstMatch.exists,
                               "\(hidden) is not live and must not be listed")
            }
            inspect(app, screen: "settings-rule-charging", number: 28, ready: triggers)
            // Two sheets: the trigger list, then the routine builder under it. The top sheet's Cancel is the last match.
            let cancels = app.descendants(matching: .any).matching(NSPredicate(format: "identifier == 'Cancel' OR label == 'Cancel'"))
            cancels.allElementsBoundByIndex.last?.tap()
            XCTAssertTrue(triggers.waitForNonExistence(timeout: 10), "Cancel did not close the trigger list")
            if addStep.waitForExistence(timeout: 5) { cancels.allElementsBoundByIndex.last?.tap() }
            XCTAssertTrue(addStep.waitForNonExistence(timeout: 10), "The routine builder stayed open")

        }
        if wanted.contains("settings-sources"), openSettingsRow(app, "Sources") {
            inspect(app, screen: "settings-sources", number: 23, ready: app.navigationBars["Sources"].firstMatch)
        }
        if wanted.contains("settings-privacy"), openSettingsRow(app, "Privacy & Data") {
            // DIAG1: the Let Claude Request Diagnostics switch and its "Last sent" footer, at the bottom of the page.
            let toggle = element(app, "privacy.claudeDiagnostics")
            scrollUntilHittable(toggle, handles: [element(app, "privacy.onDeviceOnly"), element(app, "privacy.sources"),
                                                  element(app, "settings.shareData"), app.collectionViews.firstMatch])
            inspect(app, screen: "settings-privacy", number: 47, ready: toggle)
        }
        if wanted.contains("settings-ai"), openSettingsRow(app, "AI") {
            let add = element(app, "ai.addAccount")
            // Ready on the top row: Add Account sits below the fold once Dictation is in the list.
            inspect(app, screen: "settings-ai", number: 24, ready: element(app, "ai.firstRecap"))
            // The Other Uses page (a model list per AI step), one row on from Recaps, then back to the list.
            let otherUses = element(app, "ai.otherUses")
            // Other Uses sits in the last section, below Accounts and Your Recaps.
            scrollUntilHittable(otherUses, handles: [element(app, "ai.firstRecap"), element(app, "ai.improveWith"), add,
                                                     app.collectionViews.containing(.any, identifier: "ai.firstRecap").firstMatch])
            if found(app, otherUses, "Other Uses is missing from Settings › AI") {
                otherUses.tap()
                inspect(app, screen: "settings-ai", number: 34, ready: app.navigationBars["Other Uses"].firstMatch)
                // One use's page: its Effort picker, then the models it can run on (every company's).
                let links = element(app, "ai.use.links")
                if found(app, links, "Related Links is missing from Other Uses") {
                    links.tap()
                    inspect(app, screen: "settings-ai", number: 35, ready: app.navigationBars["Related Links"].firstMatch)
                    tapBack(app)
                }
                tapBack(app)
            }
            let manage = element(app, "ai.manageAccounts")
            // Anchor on rows that are on screen at the top of the list: on the small PR-screens simulator Add Account
            // sits on the bottom edge (not hittable), and a swipe on anything outside the list scrolls nothing.
            // Back from Other Uses the list sits at its bottom, so Manage Accounts is above; scroll back up to it first.
            scrollUntilExists(manage, handles: [element(app, "ai.otherUses"), element(app, "ai.dictation")])
            scrollUntilHittable(manage, handles: [element(app, "ai.firstRecap"), add,
                                                  app.collectionViews.containing(.any, identifier: "ai.addAccount").firstMatch])
            if found(app, manage, "Manage Accounts is missing from Settings › AI") {
                manage.tap()
                inspect(app, screen: "settings-ai", number: 25, ready: app.navigationBars["Accounts"].firstMatch)
            }
        }
        if wanted.contains("settings-first-recap"), openSettingsRow(app, "AI") {
            let picker = app.buttons["ai.firstRecap"].firstMatch
            // Unfolded, the AI page stays in the detail column with the scroll it had when the AI stop left it at
            // Manage Accounts, so First Recap (the top row, lazy) is off the top and not in the tree. Folded, the page
            // is made fresh. A person scrolls back up to it; the tour does the same.
            scrollUntilExists(picker, handles: [element(app, "ai.manageAccounts"), element(app, "ai.otherUses"),
                                                element(app, "ai.addAccount")])
            if found(app, picker, "First Recap is missing from Settings › AI") {
                picker.tap()
                inspect(app, screen: "settings-first-recap", number: 26, ready: app.navigationBars["First Recap"].firstMatch)
            }
        }
        if wanted.contains("settings-templates"), openSettingsRow(app, "Templates") {
            // FMT1: the Recap Style picker (Turabian or APA) under New Recaps Use.
            inspect(app, screen: "settings-templates", number: 27, ready: element(app, "template.recapStyle"))
        }
        // Last, so the New Rule sheet it opens and closes cannot leave a split-view selection behind for the pages above.
        let desiredRules: Set<String> = ["rules", "rules-new", "rules-trigger", "rules-focus", "rules-editor"]
        if !wanted.isDisjoint(with: desiredRules) { rulesScreens(app) }
        // Back to the root, where Close is folded; unfolded, Close is on the page in the detail column.
        popToRoot(app)
    }

    /// From Add Step's trigger list: A Recap Is Written, its step editor, the Add Action list and the Send Commitments to
    /// Reminders action with its Only Mine / Mine and Owed to Me token. Ends on the routine builder (the New Step sheet closed).
    @MainActor private func remindersAction(_ app: XCUIApplication) {
        let written = app.buttons["A Recap Is Written"].firstMatch
        if !written.exists { app.swipeUp() }
        guard found(app, written, "New Step has no A Recap Is Written trigger") else { return }
        written.tap()
        let trigger = app.navigationBars["A Recap Is Written"].firstMatch
        guard found(app, trigger, "A Recap Is Written did not open its trigger screen") else { return }
        let next = app.buttons["Next"].firstMatch
        guard found(app, next, "The A Recap Is Written screen has no Next button") else { return }
        next.tap()
        let editor = app.navigationBars["Step"].firstMatch
        guard found(app, editor, "A Recap Is Written did not open the step editor") else { return }
        let addAction = app.buttons["Add Action"].firstMatch
        guard found(app, addAction, "The step editor has no Add Action") else { return }
        addAction.tap()
        inspect(app, screen: "rules-editor", number: 37, ready: app.navigationBars["Add Action"].firstMatch)
        let send = app.buttons["Send Commitments to Reminders"].firstMatch
        guard found(app, send, "Add Action has no Send Commitments to Reminders") else { return }
        send.tap()
        // The action asks for Reminders access once, as Notify Me asks for notifications. Decline it so the picture is the editor.
        let access = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.firstMatch
        if access.waitForExistence(timeout: 4) { access.buttons.element(boundBy: 0).tap() }
        inspect(app, screen: "rules-editor", number: 38, ready: app.staticTexts["Send commitments to Reminders:"].firstMatch)
        let back = app.descendants(matching: .any).matching(identifier: "BackButton")
        guard found(app, back.firstMatch, "The step editor has no Back button") else { return }
        back.allElementsBoundByIndex.last?.tap()
        guard found(app, trigger, "Back did not return to the A Recap Is Written screen") else { return }
        let cancel = app.descendants(matching: .any).matching(NSPredicate(format: "identifier == 'Cancel' OR label == 'Cancel'"))
        guard found(app, cancel.firstMatch, "The A Recap Is Written screen has no Cancel button") else { return }
        cancel.allElementsBoundByIndex.last?.tap()
        XCTAssertTrue(trigger.waitForNonExistence(timeout: 10), "Cancel did not close the New Step sheet")
    }

    /// From Add Step's trigger list: A Recap Is Written, its step editor with Send to Agent added, the action's own
    /// sheet (agent, what to send, instructions) and the Add Agent form. Ends on the routine builder.
    @MainActor private func agentAction(_ app: XCUIApplication) {
        let written = app.buttons["A Recap Is Written"].firstMatch
        if !written.exists { app.swipeUp() }
        guard found(app, written, "New Step has no A Recap Is Written trigger") else { return }
        written.tap()
        let trigger = app.navigationBars["A Recap Is Written"].firstMatch
        guard found(app, trigger, "A Recap Is Written did not open its trigger screen") else { return }
        let next = app.buttons["Next"].firstMatch
        guard found(app, next, "The A Recap Is Written screen has no Next button") else { return }
        next.tap()
        guard found(app, app.navigationBars["Step"].firstMatch, "A Recap Is Written did not open the step editor") else { return }
        let addAction = app.buttons["Add Action"].firstMatch
        guard found(app, addAction, "The step editor has no Add Action") else { return }
        addAction.tap()
        let send = app.buttons["Send to Agent"].firstMatch
        if !send.exists { app.swipeUp() }
        guard found(app, send, "Add Action has no Send to Agent") else { return }
        send.tap()
        inspect(app, screen: "rules-editor", number: 49, ready: app.staticTexts["Send to"].firstMatch)
        let token = app.buttons["Send to agent"].firstMatch
        guard found(app, token, "Send to Agent has no agent token") else { return }
        token.tap()
        let sheet = app.navigationBars["Send to Agent"].firstMatch
        inspect(app, screen: "rules-editor", number: 50, ready: sheet)
        let addAgent = app.buttons["Add Agent"].firstMatch
        guard found(app, addAgent, "Send to Agent has no Add Agent") else { return }
        addAgent.tap()
        inspect(app, screen: "rules-editor", number: 51, ready: app.navigationBars["Add Agent"].firstMatch)
        let back = app.descendants(matching: .any).matching(identifier: "BackButton")
        guard found(app, back.firstMatch, "Add Agent has no Back button") else { return }
        back.allElementsBoundByIndex.last?.tap()
        let done = app.buttons["Done"].firstMatch
        guard found(app, done, "Send to Agent has no Done button") else { return }
        done.tap()
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 10), "Done did not close Send to Agent")
        let stepBack = app.descendants(matching: .any).matching(identifier: "BackButton")
        guard found(app, stepBack.firstMatch, "The step editor has no Back button") else { return }
        stepBack.allElementsBoundByIndex.last?.tap()
        guard found(app, trigger, "Back did not return to the A Recap Is Written screen") else { return }
        let cancel = app.descendants(matching: .any).matching(NSPredicate(format: "identifier == 'Cancel' OR label == 'Cancel'"))
        guard found(app, cancel.firstMatch, "The A Recap Is Written screen has no Cancel button") else { return }
        cancel.allElementsBoundByIndex.last?.tap()
        XCTAssertTrue(trigger.waitForNonExistence(timeout: 10), "Cancel did not close the New Step sheet")
    }

    /// From Add Step's trigger list: the Focus trigger's page (its Focus picker and the filter footer), then Back to
    /// the list, so the Time of Day stops after it run as before.
    @MainActor private func focusTrigger(_ app: XCUIApplication) {
        let list = XCTAttachment(screenshot: app.screenshot())
        list.name = "verify-34-rules-step-list"
        list.lifetime = .keepAlways
        add(list)
        let focus = app.buttons["Focus"].firstMatch
        if !focus.exists { app.swipeUp() }
        guard found(app, focus, "New Step has no Focus trigger") else { return }
        focus.tap()
        let page = app.navigationBars["Focus"].firstMatch
        inspect(app, screen: "rules-focus", number: 34, ready: page)
        let back = app.descendants(matching: .any).matching(identifier: "BackButton")
        guard found(app, back.firstMatch, "The Focus page has no Back button") else { return }
        back.allElementsBoundByIndex.last?.tap()
        XCTAssertTrue(page.waitForNonExistence(timeout: 10), "Back did not leave the Focus page")
    }

    /// Settings › Routines: Ideas and routine cards, the routine builder, then Add Step's trigger list, a Time trigger,
    /// and the step editor.
    @MainActor private func rulesScreens(_ app: XCUIApplication) {
        guard openSettingsRow(app, "Routines") else { return }
        let ideas = app.staticTexts["Ideas"].firstMatch
        inspect(app, screen: "rules", number: 30, ready: ideas)
        // Holding a card lifts only that card: the hold menu's own screenshot (not checked for covered controls,
        // since the menu covers the page on purpose), then a tap outside closes it.
        let held = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'routines.idea.'")).firstMatch
        if wanted.contains("rules"), held.waitForExistence(timeout: 5) {
            held.press(forDuration: 1.2)
            if app.buttons["Not Interested"].firstMatch.waitForExistence(timeout: 5) {
                let attachment = XCTAttachment(screenshot: app.screenshot())
                attachment.name = "verify-30-rules-hold"
                attachment.lifetime = .keepAlways
                add(attachment)
            } else {
                XCTFail("Holding an idea did not show Not Interested")
            }
            // Tap the Ideas header to close the menu. Near the top edge, the tap can miss the sheet and close Settings
            // when unfolded.
            let notInterested = app.buttons["Not Interested"].firstMatch
            ideas.tap()
            XCTAssertTrue(notInterested.waitForNonExistence(timeout: 5), "The hold menu did not close")
        }
        let add = element(app, "recordingRules.add")
        guard found(app, add, "Routines has no New Routine button") else { return }
        add.tap()
        let addStep = element(app, "routine.addStep")
        guard found(app, addStep, "The routine builder has no Add Step") else { return }
        inspect(app, screen: "rules-new", number: 31, ready: addStep)
        if wanted.contains("rules-new") { routineKeyboard(app) }
        addStep.tap()
        let newRule = app.navigationBars["New Step"].firstMatch
        guard found(app, newRule, "Add Step did not open the trigger list") else { return }
        if wanted.contains("rules-focus") {
            focusTrigger(app)
            // Back leaves New Step scrolled where the Focus stop left it (Time of Day, its first row, is then off
            // screen unfolded) and, folded, the first tap on a row right after Back did nothing (run 46456600538:
            // the row was hittable, a second tap navigated). Open a fresh New Step instead of tapping into that.
            // Folded, Cancel sits in the toolbar rail, not the navigation bar, and the builder under the sheet has its
            // own Cancel: the one that can be tapped is the sheet's.
            let cancels = app.buttons.matching(NSPredicate(format: "label == 'Cancel'"))
            guard found(app, cancels.firstMatch, "New Step has no Cancel after the Focus stop"),
                  let cancelStep = cancels.allElementsBoundByIndex.first(where: { $0.isHittable }) else {
                XCTFail("No hittable Cancel on New Step after the Focus stop"); return
            }
            cancelStep.tap()
            guard found(app, addStep, "The routine builder has no Add Step after the Focus stop") else { return }
            addStep.tap()
            guard found(app, newRule, "Add Step did not reopen the trigger list") else { return }
        }
        if wanted.contains("rules-editor") {
            remindersAction(app)
            guard found(app, addStep, "The routine builder has no Add Step after the Reminders stop") else { return }
            addStep.tap()
            guard found(app, newRule, "Add Step did not reopen the trigger list after the Reminders stop") else { return }
            agentAction(app)
            guard found(app, addStep, "The routine builder has no Add Step after the agent stop") else { return }
            addStep.tap()
            guard found(app, newRule, "Add Step did not reopen the trigger list after the agent stop") else { return }
        }
        let time = app.buttons["Time of Day"].firstMatch
        guard found(app, time, "New Rule has no Time of Day trigger") else { return }
        time.tap()
        let trigger = app.navigationBars["Time of Day"].firstMatch
        inspect(app, screen: "rules-trigger", number: 32, ready: trigger)
        let next = app.buttons["Next"].firstMatch
        guard found(app, next, "The trigger screen has no Next button") else { return }
        next.tap()
        let editor = app.navigationBars["Step"].firstMatch
        inspect(app, screen: "rules-editor", number: 33, ready: editor)
        // Add Condition works from the editor itself: its menu adds the condition and opens that condition's page.
        // The row's text, inside the menu's own button (the list cell is a separate, outer button).
        let addCondition = app.staticTexts["Add Condition"].firstMatch
        guard found(app, addCondition, "The rule editor has no Add Condition button") else { return }
        addCondition.tap()
        let busy = app.buttons["During an Event"].firstMatch
        guard found(app, busy, "Add Condition did not offer During an Event") else { return }
        busy.tap()
        let conditionPage = app.navigationBars["During an Event"].firstMatch
        guard found(app, conditionPage, "Add Condition did not open the new condition") else { return }
        let conditionBack = app.descendants(matching: .any).matching(identifier: "BackButton")
        guard found(app, conditionBack.firstMatch, "The condition page has no Back button") else { return }
        conditionBack.allElementsBoundByIndex.last?.tap()
        XCTAssertTrue(conditionPage.waitForNonExistence(timeout: 10), "Back did not leave the condition page")
        guard found(app, editor, "Back did not return to the rule editor") else { return }
        // The editor offers only Back and Save; leave the way the screen does: Back, then the trigger screen's Cancel.
        // Folded, bar buttons sit in a toolbar beside the navigation bar (and can read as Other), and the Rules page
        // under the sheet has its own Back at the same spot, so the sheet's control is the last match in the tree.
        let back = app.descendants(matching: .any).matching(identifier: "BackButton")
        guard found(app, back.firstMatch, "The rule editor has no Back button") else { return }
        back.allElementsBoundByIndex.last?.tap()
        guard found(app, trigger, "Back did not return to the trigger screen") else { return }
        let cancel = app.descendants(matching: .any).matching(NSPredicate(format: "identifier == 'Cancel' OR label == 'Cancel'"))
        guard found(app, cancel.firstMatch, "The trigger screen has no Cancel button") else { return }
        cancel.allElementsBoundByIndex.last?.tap()
        XCTAssertTrue(trigger.waitForNonExistence(timeout: 10), "Cancel did not close the New Step sheet")
        // Then the builder's own Cancel.
        guard found(app, addStep, "Cancel did not return to the routine builder") else { return }
        let cancelRoutine = app.descendants(matching: .any).matching(NSPredicate(format: "identifier == 'Cancel' OR label == 'Cancel'"))
        cancelRoutine.allElementsBoundByIndex.last?.tap()
        XCTAssertTrue(addStep.waitForNonExistence(timeout: 10), "Cancel did not close the routine builder")
    }

    /// The routine builder dismisses the keyboard via Done when iOS shows it, and always via a tap outside the field.
    @MainActor private func routineKeyboard(_ app: XCUIApplication) {
        let name = app.textFields["routine.name"].firstMatch
        guard found(app, name, "The routine builder has no name field") else { return }
        name.tap()
        guard app.keyboards.firstMatch.waitForExistence(timeout: 5) else { XCTFail("Tapping the name gave no keyboard"); return }
        name.typeText("Gym")
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "verify-31-rules-keyboard"
        attachment.lifetime = .keepAlways
        add(attachment)
        let done = app.toolbars.buttons["Done"].firstMatch
        if done.exists && done.isHittable {
            done.tap()
            XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5), "Done above the keyboard did not put it away")
            name.tap()
            _ = app.keyboards.firstMatch.waitForExistence(timeout: 5)
        } else {
            print("Routine builder: no Done button above the keyboard")
        }
        // Tap the builder's title above the field. The footer can sit under the keyboard when unfolded, so use the same
        // tap above the keyboard in either pose.
        let title = app.navigationBars.staticTexts["Gym"].firstMatch // the title follows the typed name
        guard found(app, title, "The routine builder has no title to tap outside the name") else { return }
        title.tap()
        let away = app.keyboards.firstMatch.waitForNonExistence(timeout: 5)
        XCTAssertTrue(away, "A tap outside the name did not put the keyboard away")
    }

    /// One Settings root row, found in the root list (scrolled itself) and tapped at its centre: the Duo's inner display
    /// sometimes gives a visible row no activation point (SettingsNavigationUITests taps the same way).
    @MainActor private func openSettingsRow(_ app: XCUIApplication, _ title: String) -> Bool {
        popToRoot(app)
        // Any root row anchors the list: the Settings rows are lazy, so one that has scrolled off no longer matches
        // (Routines sits above Sources, and an earlier stop can leave the list scrolled past it).
        let anchor = NSPredicate(format: "identifier IN {'settings.sources', 'recordingRules.settings'} OR label == 'About'")
        let root = app.collectionViews.containing(anchor).firstMatch
        guard found(app, root, "Settings' root list is missing") else { return false }
        // The Routines row carries an identifier (#656), which replaces its title as the name a button is found by.
        let row = root.buttons[title == "Routines" ? "recordingRules.settings" : title].firstMatch
        // Back to the top first, then down, so a row above the current scroll position is found too.
        var scrolls = 0
        while !(row.exists && row.isHittable) && scrolls < 2 { root.swipeDown(); scrolls += 1 }
        scrolls = 0
        while !(row.exists && row.isHittable) && scrolls < 4 { root.swipeUp(); scrolls += 1 }
        guard found(app, row, "\(title) is missing from Settings") else { return false }
        clearOfBars(row, in: root)
        print("Settings row \(title): frame \(row.frame) in list \(root.frame)")
        row.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        return true
    }

    /// Drags a row into the middle of its list when it sits in the bottom quarter (or the top sliver). The bottom of the
    /// Settings list lies under the floating Search Settings bar and its scroll-edge blur: unfolded, the bar's region
    /// starts about 120 pt above the bottom (y 547 of 669), so AI (y 514-574) took a tap at its centre into the bar and
    /// Templates (y 574-634) sat under the field itself (run 46472198492), though XCUITest called both hittable. A person
    /// scrolls such a row up before tapping it. The drag starts in the list's middle, never on the row: a press on the
    /// row's centre goes to the bar too, so it scrolled nothing (run 46479737854). It holds at the end so the list does
    /// not coast past.
    @MainActor private func clearOfBars(_ row: XCUIElement, in list: XCUIElement) {
        for _ in 0..<2 {
            let area = list.frame, frame = row.frame
            guard frame.maxY > area.minY + area.height * 0.75 || frame.minY < area.minY + area.height * 0.15 else { return }
            print("Settings row drag: row \(frame) in list \(area)")
            let shift = frame.midY - area.midY
            let end = min(max(area.height / 2 - shift, area.height * 0.05), area.height * 0.95)
            let middle = list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            middle.press(forDuration: 0.1, thenDragTo: list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: end / area.height)),
                         withVelocity: .slow, thenHoldForDuration: 0.5)
        }
    }

    /// ⋯ › Fix › Separate… on the ORGB recap (the production menu, with Fix): the Separate transcript as it opens,
    /// then with one cut tapped, so the bar's count and title and the cut row show.
    @MainActor private func separateScreens(_ app: XCUIApplication) {
        guard wanted.contains("separate") else { return }
        app.terminate(); app.launchArguments = ["-F5AskScenario", "orgb", "-RecapSampleData", "YES",
                                                "-account.recordNow", "YES", "-processing.onDeviceOnly", "YES"]
        app.launch()
        defer { app.terminate(); app.launchArguments = [] }
        let card = app.descendants(matching: .any)["recaps.card.10"].firstMatch
        XCTAssertTrue(card.waitForExistence(timeout: 20), "The ORGB recap card is missing")
        card.tap()
        let more = app.buttons["recap.more"].firstMatch
        XCTAssertTrue(more.waitForExistence(timeout: 10), "The recap's More menu is missing")
        more.tap()
        let fix = app.buttons["Fix"].firstMatch
        XCTAssertTrue(fix.waitForExistence(timeout: 10), "The recap's Fix menu is missing")
        fix.tap()
        let separate = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Separate")).firstMatch
        guard separate.waitForExistence(timeout: 10) else { dumpTree(app, "separate"); XCTFail("Separate… is missing from Fix"); return }
        separate.tap()
        let hint = app.descendants(matching: .any)["separate.hint"].firstMatch
        inspect(app, screen: "separate", number: 48, ready: hint)
        // A line past the first (the first cannot start a new conversation): tapping it adds one cut.
        let lines = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH %@", "recap.line."))
        guard lines.count > 2 else { dumpTree(app, "separate lines"); return }
        let line = lines.element(boundBy: 2)
        if line.isHittable { line.tap() } else { line.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap() }
        let confirm = app.descendants(matching: .any)["separate.confirm"].firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: 5), "The Separate button is missing")
        XCTAssertTrue(confirm.label.hasPrefix("Separate at") || confirm.label.hasPrefix("Separate into"),
                      "One tapped line did not make a cut: \(confirm.label)")
        attach(app, "separate", name: "verify-49-separate-one-cut")
        // SEP6: further down, the departure, pause and calendar notes, the suggested cut and the next place's header.
        app.swipeUp()
        attach(app, "separate", name: "verify-50-separate-landmarks")
    }

    @MainActor private func attach(_ app: XCUIApplication, _ screen: String, name: String) {
        guard wanted.contains(screen) else { return }
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name; attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// Cloud stage 1: an account whose Recap server is ready, in Server only (the default): Transcription's
    /// "Where Recap Does Its Work" row, then its three choices.
    @MainActor private func serverProcessingScreens(_ app: XCUIApplication, _ cards: XCUIElementQuery) {
        captureServerProcessingScreens(app, cards, firstRecaps: false)
        captureServerProcessingScreens(app, cards, firstRecaps: true)
    }

    @MainActor private func captureServerProcessingScreens(_ app: XCUIApplication, _ cards: XCUIElementQuery, firstRecaps: Bool) {
        app.terminate()
        let serverArguments = ["-RecapSampleDay", "-RecapSampleServerProcessing", "-account.recordNow", "YES",
                               "-RecapAppearance", "light"]
        app.launchArguments = serverArguments + (firstRecaps ? ["-RecapSampleFirstRecaps", "YES"] : [])
        ScreenTourSupport.launch(app)
        XCTAssertTrue(cards.firstMatch.waitForExistence(timeout: 45), "Home never showed a recap card with the server fixture")
        let more = element(app, "recaps.more")
        XCTAssertTrue(more.waitForExistence(timeout: 15), "More entry is missing on the server fixture")
        more.tap(); let settings = element(app, "recaps.settings")
        XCTAssertTrue(settings.waitForExistence(timeout: 15), "Settings entry is missing on the server fixture")
        settings.tap()
        if openSettingsRow(app, "Transcription") {
            let row = element(app, "transcription.where")
            let fallback = app.switches["transcription.firstRecapPhoneFallback"].firstMatch
            if firstRecaps {
                inspect(app, screen: "settings-where", number: 72, ready: fallback)
                XCTAssertEqual(fallback.value as? String, "0")
            } else {
                inspect(app, screen: "settings-where", number: 42, ready: row)
                XCTAssertFalse(fallback.exists)
            }
            if !firstRecaps, found(app, row, "Where Recap Does Its Work is missing from Transcription") {
                row.tap()
                inspect(app, screen: "settings-where", number: 43, ready: element(app, "where.server_only"))
            }
        }
        app.terminate(); app.launchArguments = []
        ScreenTourSupport.launch(app)
        XCTAssertTrue(cards.firstMatch.waitForExistence(timeout: 45), "Home did not return after the server fixture")
    }

    @MainActor private func serverRecapStatusScreens(_ app: XCUIApplication) {
        app.terminate()
        app.launchArguments = ["-RecapSampleDay", "-RecapWandFixture", "server-waiting",
                               "-account.recordNow", "YES", "-RecapAppearance", "light"]
        ScreenTourSupport.launch(app)
        let card = app.buttons["recaps.card.sample-4"].firstMatch
        inspect(app, screen: "recap-write-failure", number: 66, ready: card)
        XCTAssertTrue(card.label.contains("Waiting for Recap server"))
        if found(app, card, "The waiting conversation is missing") {
            tapClearOfBottomBar(app, card)
            let writing = element(app, "recap.writing")
            inspect(app, screen: "recap-write-failure", number: 67, ready: writing)
            XCTAssertTrue(writing.label.contains("Waiting for Recap server"))
        }

        for (fixture, stop) in [("server-failure", 68), ("failure", 73)] {
            app.terminate()
            app.launchArguments = ["-RecapSampleDay", "-RecapWandFixture", fixture,
                                   "-account.recordNow", "YES", "-RecapAppearance", "light"]
            ScreenTourSupport.launch(app)
            let failedCard = app.buttons["recaps.card.sample-4"].firstMatch
            inspect(app, screen: "recap-write-failure", number: stop, ready: failedCard)
            XCTAssertTrue(failedCard.label.contains("couldn’t be written"))
            guard found(app, failedCard, "The failed conversation is missing") else { continue }
            tapClearOfBottomBar(app, failedCard)
            inspect(app, screen: "recap-write-failure", number: stop + 1, ready: element(app, "recap.failure"))
            XCTAssertFalse(element(app, "recap.writing").exists)
            let wand = element(app, "recap.wand")
            if found(app, wand, "Write With is unavailable after a recap failure") {
                wand.tap()
                let model = wandModelButton(app, "Opus 5.5")
                inspect(app, screen: "recap-write-failure", number: stop + 2, ready: model)
                XCTAssertTrue(model.isEnabled)
            }
        }
    }

    /// LT1: holding a line of a voice set aside as mixed (the fictional SB4 recap, its last voice mixed) offers
    /// "Who Said This?"; the hold menu's own screenshot, then the sheet.
    @MainActor private func transcriptLineScreens(_ app: XCUIApplication, _ cards: XCUIElementQuery) {
        app.terminate()
        app.launchArguments = ["-RecapSampleData", "YES", "-account.recordNow", "YES", "-processing.onDeviceOnly", "YES",
                               "-RecapSampleOpen", "0", "-SB4Speakers", "3", "-SB4Mixed", "YES", "-RecapAppearance", "light"]
        ScreenTourSupport.launch(app)
        let transcript = app.buttons["Transcript"].firstMatch
        guard found(app, transcript, "The mixed-voice recap has no Transcript entry") else { return }
        transcript.tap()
        let line = element(app, "recap.line.3")
        guard found(app, line, "The mixed voice's line is missing") else { return }
        line.press(forDuration: 1.2)
        let who = app.buttons["Who Said This?"].firstMatch
        guard found(app, who, "Holding a mixed voice's line did not offer Who Said This?") else { return }
        let menu = XCTAttachment(screenshot: app.screenshot())
        menu.name = "verify-06-transcript-line-hold"
        menu.lifetime = .keepAlways
        add(menu)
        who.tap()
        inspect(app, screen: "transcript-line", number: 6, ready: app.navigationBars["Who Said This?"].firstMatch)
        app.terminate(); app.launchArguments = []
        ScreenTourSupport.launch(app)
        XCTAssertTrue(cards.firstMatch.waitForExistence(timeout: 45), "Home did not return after the mixed-voice recap")
    }

    /// DEMO1: the fictional demo library (`-F5AskScenario demo`, no real names or data) for marketing screenshots, in
    /// light and dark: Home, the written recap (top, further down, transcript), Today, People and Priya's page, Ask
    /// answered, and search. Each screen is kept as `demo-NN-<screen>-<appearance>`, even when its check fails, so a
    /// broken screen shows. Not in the Mac tour's full run (ci/verify-scope.py DEFERRED): a PR touching App/Demo runs it.
    @MainActor private func demoScreens(_ app: XCUIApplication, _ cards: XCUIElementQuery) {
        let base = ["-F5AskScenario", "demo", "-RecapSampleData", "YES", "-account.recordNow", "YES", "-processing.onDeviceOnly", "YES"]
        func launch(_ appearance: String, _ extra: [String] = []) {
            app.terminate(); app.launchArguments = base + extra + ["-RecapAppearance", appearance]
            ScreenTourSupport.launch(app)
            let later = app.buttons["Use Without an Account"]
            if later.waitForExistence(timeout: 3) { later.tap() }
        }
        func shot(_ name: String, _ appearance: String) { attach(app, "demo", name: "demo-\(name)-\(appearance)") }
        let hero = app.buttons["recaps.card.1"].firstMatch
        for appearance in ["light", "dark"] {
            launch(appearance)
            _ = found(app, hero, "The demo library's cards are missing")
            shot("01-home", appearance)
            // The written recap: its top, a screen further down, then the transcript.
            launch(appearance, ["-RecapSampleOpen", "4"])
            if found(app, element(app, "recap.pages"), "The demo recap did not open") {
                let summary = app.buttons["Summary"].firstMatch
                if summary.waitForExistence(timeout: 5) { summary.tap() }
                shot("02-recap", appearance)
                app.scrollViews.firstMatch.swipeUp()
                shot("03-recap-more", appearance)
                let transcript = app.buttons["Transcript"].firstMatch
                if found(app, transcript, "The demo recap has no Transcript") { transcript.tap(); shot("04-transcript", appearance) }
            }
            launch(appearance, ["-RecapSampleOpenDay", "YES"])
            _ = found(app, app.descendants(matching: .any).matching(
                NSPredicate(format: "identifier BEGINSWITH 'day.recap.' OR identifier == 'day.date'")).firstMatch, "The demo Today page did not open")
            shot("05-today", appearance)
            launch(appearance)
            let people = app.buttons["People"].firstMatch
            if found(app, people, "People entry is missing on the demo library") {
                people.tap()
                _ = found(app, element(app, "person.Priya Nair"), "Priya is missing from the demo People list")
                shot("06-people", appearance)
                if openPerson(app, "Priya Nair") {
                    // Her About paragraph leads the page; the detail rows sit below it, past the first screen.
                    _ = found(app, element(app, "profile.summary.about"), "Priya's About paragraph is missing")
                    shot("07-person", appearance)
                }
            }
            // TOP1: the Topics tab, the baseline for topic mockups.
            launch(appearance)
            let topics = app.buttons["Topics"].firstMatch
            if found(app, topics, "Topics entry is missing on the demo library") {
                topics.tap()
                _ = found(app, element(app, "topic.Website launch"), "Website launch is missing from the demo Topics list")
                shot("10-topics", appearance)
            }
            launch(appearance, ["-DemoAsk", "YES"])
            _ = found(app, app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "homepage copy")).firstMatch,
                      "The demo Ask answer never showed")
            shot("08-ask", appearance)
            launch(appearance, ["-RecapSampleSearch", "launch"])
            _ = found(app, app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'search.hit.'")).firstMatch, "The demo search found nothing")
            shot("09-search", appearance)
        }
        launch("light")
        inspect(app, screen: "demo", number: 90, ready: hero)
        app.terminate(); app.launchArguments = []; ScreenTourSupport.launch(app)
        XCTAssertTrue(cards.firstMatch.waitForExistence(timeout: 45), "Home did not return after the demo library")
    }

    /// Two quiet conversations collapse to their count on both surfaces. Each compact row opens its own recap (QTAP1).
    @MainActor private func quietScreens(_ app: XCUIApplication, _ cards: XCUIElementQuery) {
        let arguments = ["-RecapSampleDay", "-RecapSampleQuiet", "-account.recordNow", "YES", "-processing.onDeviceOnly", "YES",
                         "-RecapAppearance", "light", "-RecapTourDiagnostics"]
        func relaunch(extra: [String] = []) {
            app.terminate(); app.launchArguments = arguments + extra; ScreenTourSupport.launch(app)
            XCTAssertTrue(cards.firstMatch.waitForExistence(timeout: 45), "Home never showed the quiet fixture's cards")
        }
        // isHittable stays true under the floating tab bar and Ask button, where a tap never arrives and a shot shows nothing.
        func clear(_ element: XCUIElement) -> Bool {
            let floating = [app.tabBars.firstMatch, app.buttons["ask.open"].firstMatch, app.searchFields.firstMatch]
            return element.exists && element.isHittable && !floating.contains { $0.exists && $0.frame.intersects(element.frame) }
        }
        // Unfolded, swipe on the list itself rather than the detail beside it to reveal Home's lazy rows.
        func reveal(_ element: XCUIElement, in scroller: XCUIElement) {
            var scrolls = 0
            while !clear(element) && scrolls < 12 {
                if scrolls < 6 { scroller.swipeUp() } else { scroller.swipeDown() }
                scrolls += 1
            }
        }
        func openQuietLine(_ line: XCUIElement, prefix: String, in scroller: XCUIElement, number: Int, pose: String) -> XCUIElement? {
            let first = app.buttons["\(prefix).quietRow.sample-7"]
            let second = app.buttons["\(prefix).quietRow.sample-6"]
            let cardPrefix = prefix == "day" ? "day.recap" : "recaps.card"
            let fullCard = app.buttons["\(cardPrefix).sample-6"]
            reveal(line, in: scroller)
            guard found(app, line, "\(prefix): quiet line is missing") else { return nil }
            XCTAssertEqual(line.value as? String, "Folded")
            XCTAssertFalse(first.exists || second.exists || fullCard.exists, "\(prefix): closed should show only the count")
            inspect(app, screen: "quiet", number: number, ready: line, pose: "\(pose)-closed")

            line.tap()
            reveal(second, in: scroller)
            guard found(app, second, "\(prefix): the second quiet conversation must have its own compact button") else { return nil }
            XCTAssertEqual(line.value as? String, "Shown")
            XCTAssertTrue(first.exists, "\(prefix): the first quiet conversation was missing")
            XCTAssertFalse(fullCard.exists, "\(prefix): opening the quiet line must not turn its rows into cards")
            inspect(app, screen: "quiet", number: number + 1, ready: second, pose: "\(pose)-open")

            reveal(line, in: scroller)
            line.tap()
            XCTAssertTrue(second.waitForNonExistence(timeout: 5), "\(prefix): tapping again should hide the compact rows")
            XCTAssertFalse(first.exists || fullCard.exists, "\(prefix): closing left a quiet conversation visible")
            XCTAssertEqual(line.value as? String, "Folded")

            line.tap()
            reveal(second, in: scroller)
            return found(app, second, "\(prefix): compact rows must return on reopening") ? second : nil
        }
        let list = app.collectionViews.containing(NSPredicate(format: "identifier BEGINSWITH 'recaps.'")).firstMatch
        let pages = element(app, "recap.pages")
        func besideList(_ page: XCUIElement) -> Bool { page.frame.minX > app.windows.firstMatch.frame.width / 4 }
        // Only accept the title in the recap, not one that is still visible in the sidebar.
        func recapOpened() -> Bool {
            guard pages.waitForExistence(timeout: 10) else { return false }
            let titles = app.staticTexts.matching(NSPredicate(format: "label == %@", "Coffee order at the counter"))
            return titles.allElementsBoundByIndex.contains { title in
                title.isHittable && (!besideList(pages) || title.frame.midX > app.windows.firstMatch.frame.width / 2)
            }
        }

        relaunch()
        let line = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'recaps.quiet.'")).firstMatch
        if let row = openQuietLine(line, prefix: "recaps", in: list, number: 91, pose: "home") {
            XCTAssertFalse(pages.exists, "A recap was already open before tapping its compact row")
            row.tap()
            let homeOpened = recapOpened()
            attach(app, "quiet", name: "verify-93-quiet-home-tapped")
            XCTAssertTrue(homeOpened, "Tapping the second compact row on Home did not open its recap")
            if homeOpened, besideList(pages) {
                XCTAssertTrue(row.exists && line.exists, "The selected row left the quiet line beside its recap")
                XCTAssertEqual(line.value as? String, "Shown", "Opening a recap closed its quiet group")

                // The same quiet conversation opened at launch is outside QTAP1 and must stay visible as a card.
                relaunch(extra: ["-RecapSampleOpen", "4"])
                XCTAssertTrue(recapOpened(), "The direct-open fixture did not open the same recap")
                let card = app.buttons["recaps.card.sample-6"]
                reveal(card, in: list)
                XCTAssertTrue(card.exists, "A quiet recap opened outside the group did not stay visible as a card")
            }
        }

        // Folded, conversations are inside the day page. Unfolded, the same control is in the Home list beside Today,
        // already captured above; there must not be a second quiet line on the day page.
        relaunch()
        let today = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'recaps.day.' AND label BEGINSWITH 'Today'")).firstMatch
        if found(app, today, "Today entry is missing on the quiet fixture") {
            today.tap()
            let page = element(app, "day.date")
            if found(app, page, "The quiet fixture's day page did not open") {
                if besideList(page) {
                    XCTAssertFalse(app.buttons["day.quiet"].exists, "Unfolded Today duplicated the sidebar's quiet group")
                } else {
                    let conversations = app.buttons["day.conversations"].firstMatch
                    reveal(conversations, in: app)
                    if found(app, conversations, "The day page's conversations are missing") {
                        conversations.tap()
                        let dayLine = app.buttons["day.quiet"]
                        if let row = openQuietLine(dayLine, prefix: "day", in: app, number: 95, pose: "day") {
                            row.tap()
                            let dayOpened = recapOpened()
                            attach(app, "quiet", name: "verify-97-quiet-day-tapped")
                            XCTAssertTrue(dayOpened, "Tapping the second compact row on the day page did not open its recap")
                            let back = app.buttons["recap.backToDay"].firstMatch
                            if dayOpened, found(app, back, "The recap cannot return to its day") {
                                back.tap()
                                reveal(row, in: app)
                                XCTAssertTrue(row.exists, "Returning to the day hid the compact row that opened the recap")
                                XCTAssertEqual(dayLine.value as? String, "Shown")
                                reveal(dayLine, in: app)
                                dayLine.tap()
                                XCTAssertTrue(row.waitForNonExistence(timeout: 5), "The returned quiet group did not close")
                                XCTAssertTrue(dayLine.exists, "Closing the quiet group also closed the day's conversations")
                            }
                        }
                    }
                }
            }
        }
        app.terminate(); app.launchArguments = []; ScreenTourSupport.launch(app)
        XCTAssertTrue(cards.firstMatch.waitForExistence(timeout: 45), "Home did not return after the quiet fixture")
    }

    /// The first-launch sign-in page (Account setup), light and dark: a launch that has not chosen Use Without an Account.
    @MainActor private func accountSetupScreens(_ app: XCUIApplication, _ cards: XCUIElementQuery) {
        for (pose, appearance, number) in [("light", "light", 120), ("dark", "dark", 121)] {
            app.terminate()
            app.launchArguments = ["-RecapSampleDay", "-account.recordNow", "NO", "-processing.onDeviceOnly", "YES",
                                   "-RecapAppearance", appearance]
            ScreenTourSupport.launch(app)
            inspect(app, screen: "account-setup", number: number, ready: app.buttons["Use Without an Account"].firstMatch, pose: pose)
            // Use Your Own Server: the address sheet, then the message when nothing answers (".invalid" never resolves).
            guard pose == "light" else { continue }
            let own = app.buttons["account.ownServer"].firstMatch
            guard own.waitForExistence(timeout: 10) else { XCTFail("Use Your Own Server is missing"); continue }
            own.tap()
            let field = app.textFields["server.address"].firstMatch
            inspect(app, screen: "account-setup", number: 122, ready: field, pose: "server-sheet")
            field.typeText("recap.example.invalid\n")
            inspect(app, screen: "account-setup", number: 123, ready: app.staticTexts["server.problem"].firstMatch, pose: "server-problem")
            ScreenTourSupport.dismissSheet(app)
        }
        app.terminate(); app.launchArguments = []
        ScreenTourSupport.launch(app)
        XCTAssertTrue(cards.firstMatch.waitForExistence(timeout: 45), "Home did not return after the sign-in page")
    }

    @MainActor func testChangedScreens() {
        let app = XCUIApplication(); ScreenTourSupport.launch(app)
        let cards = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'recaps.card.'"))
        XCTAssertTrue(cards.firstMatch.waitForExistence(timeout: 45), "Home never showed a recap card")
        inspect(app, screen: "home", number: 1, ready: cards.firstMatch)
        if wanted.contains("home") { lastCardClearsSearch(app) }
        if wanted.contains("demo") { demoScreens(app, cards) }
        if wanted.contains("quiet") { quietScreens(app, cards) }
        if wanted.contains("account-setup") { accountSetupScreens(app, cards) }
        if wanted.contains("settings-charging") {
            // Spell out the sample-day arguments: launch(_:) adds them only to an empty list, so `+=` alone
            // would start the real app with just -RecapTourCharging and Home would never show a card.
            app.terminate()
            app.launchArguments = ["-RecapSampleDay", "-account.recordNow", "YES", "-processing.onDeviceOnly", "YES",
                                   "-RecapAppearance", "light", "-RecapTourCharging"]
            ScreenTourSupport.launch(app)
            // Home shows the pause as the "recaps.status" row (a button whose label is the text), not a static text.
            let homeStatus = app.descendants(matching: .any).matching(NSCompoundPredicate(
                andPredicateWithSubpredicates: [
                    NSPredicate(format: "identifier == %@", "recaps.status"),
                    NSPredicate(format: "label == %@", "Paused while charging")
                ])).firstMatch
            inspect(app, screen: "settings-charging", number: 20, ready: homeStatus)
            app.terminate(); app.launchArguments = []
            ScreenTourSupport.launch(app)
            XCTAssertTrue(cards.firstMatch.waitForExistence(timeout: 45))
        }

        let failureScreens: Set<String> = ["home-cloud-failure", "recap-cloud-failure", "transcript-cloud-failure", "settings-transcription"]
        if !wanted.isDisjoint(with: failureScreens) {
            app.terminate()
            let failureArguments = ["-RecapSampleDay", "-RecapSampleTranscribing", "YES", "-RecapSampleCloudFailure",
                                    "-account.recordNow", "YES", "-processing.onDeviceOnly", "NO", "-transcriber.choice", "cloud",
                                    "-RecapAppearance", "light"]
            app.launchArguments = failureArguments
            ScreenTourSupport.launch(app)
            let failedCards = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'recaps.card.'"))
            let refusal = "OpenRouter is out of credit"
            // While this iPhone works around the provider, a card says only "Transcribing · N%"; the reason shows once,
            // on the conversation page (HomeTranscription.detail), which recap-cloud-failure checks below.
            let transcribing = app.buttons.matching(NSPredicate(
                format: "identifier BEGINSWITH 'recaps.card.' AND label CONTAINS 'Transcribing'")).firstMatch
            inspect(app, screen: "home-cloud-failure", number: 30, ready: transcribing)
            if wanted.contains("settings-transcription") {
                let more = element(app, "recaps.more")
                XCTAssertTrue(more.waitForExistence(timeout: 15), "More entry is missing on the cloud-failure fixture")
                more.tap(); let settings = element(app, "recaps.settings")
                XCTAssertTrue(settings.waitForExistence(timeout: 15), "Settings entry is missing on the cloud-failure fixture")
                settings.tap()
                if openSettingsRow(app, "Transcription") {
                    let failure = app.descendants(matching: .any).matching(NSPredicate(
                        format: "identifier == %@ AND label BEGINSWITH %@",
                        "transcription.active", "OpenRouter is out of credit"
                    )).firstMatch
                    inspect(app, screen: "settings-transcription", number: 30, ready: failure)
                }
                // Folded, Settings is a pushed page that a swipe down does not leave (the recap stops then tapped the
                // wrong thing), so start the fixture again rather than depend on how this layout closes it.
                app.terminate(); app.launchArguments = failureArguments
                ScreenTourSupport.launch(app)
                XCTAssertTrue(failedCards.firstMatch.waitForExistence(timeout: 45),
                              "Cloud-failure Home did not return after Transcription settings")
            }
            if !wanted.isDisjoint(with: ["recap-cloud-failure", "transcript-cloud-failure"]) {
                XCTAssertTrue(failedCards.firstMatch.waitForExistence(timeout: 15), "Cloud-failure recap is missing")
                failedCards.firstMatch.tap()
                let pages = element(app, "recap.pages")
                inspect(app, screen: "recap-cloud-failure", number: 31, ready: valued(app, identifier: "transcription.progress", containing: refusal))
                let transcript = app.buttons["Transcript"].firstMatch
                if require(transcript, screen: "transcript-cloud-failure", message: "Cloud-failure Transcript entry is missing") {
                    transcript.tap()
                    XCTAssertTrue(pages.exists, "Cloud-failure recap pages disappeared on Transcript")
                    inspect(app, screen: "transcript-cloud-failure", number: 32,
                            ready: valued(app, identifier: "transcription.progress", containing: refusal))
                }
            }
            app.terminate(); app.launchArguments = []
            ScreenTourSupport.launch(app)
            XCTAssertTrue(cards.firstMatch.waitForExistence(timeout: 45), "Home did not return after cloud-failure captures")
        }

        if wanted.contains("settings-where") { serverProcessingScreens(app, cards) }

        let today = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'recaps.day.' AND label BEGINSWITH 'Today'" )).firstMatch
        if require(today, screen: "today", message: "Today entry is missing") {
            today.tap()
            let dayPage = app.descendants(matching: .any).matching(
                NSPredicate(format: "identifier BEGINSWITH 'day.recap.' OR identifier == 'day.date'")
            ).firstMatch
            inspect(app, screen: "today", number: 2, ready: dayPage)
            // People on Today: the bubbles opened past "+N" (folded, where they do not all fit), then one person's sheet.
            if wanted.contains("today") {
                let more = app.buttons["day.people.more"].firstMatch
                if more.waitForExistence(timeout: 5) {
                    more.tap()
                    inspect(app, screen: "today", number: 44, ready: app.buttons["day.person.8"].firstMatch)
                }
                let dan = app.buttons["day.person.2"].firstMatch
                if found(app, dan, "The sample day's people bubbles are missing") {
                    dan.tap()
                    let done = app.buttons["day.person.done"].firstMatch
                    if found(app, done, "A person's sheet did not open") {
                        inspect(app, screen: "today", number: 45, ready: done, within: app.scrollViews["day.person.sheet"].firstMatch)
                        done.tap()
                        XCTAssertTrue(done.waitForNonExistence(timeout: 10), "A person's sheet did not close")
                    }
                }
            }
            // Week look-back: the day page's This Week row, then the week it opens, then Back to the day.
            if wanted.contains("week") {
                let row = app.buttons["day.week"].firstMatch
                var scrolls = 0
                while row.exists && !row.isHittable && scrolls < 4 { app.swipeUp(); scrolls += 1 }
                if require(row, screen: "week", message: "The day page's This Week row is missing") {
                    row.tap()
                    let firstDay = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'week.day.'")).firstMatch
                    inspect(app, screen: "week", number: 46, ready: firstDay)
                    let back = app.buttons["week.back"].firstMatch
                    if found(app, back, "The week has no Back") {
                        back.tap()
                        XCTAssertTrue(row.waitForExistence(timeout: 10), "Back from the week did not return to the day")
                    }
                }
            }
            // LOC6: Places, then Change Place on the sample's pickup.
            if wanted.contains("places") {
                let pickup = app.buttons["day.place.-12"].firstMatch
                var scrolls = 0
                while pickup.exists && !pickup.isHittable && scrolls < 4 { app.swipeUp(); scrolls += 1 }
                if require(pickup, screen: "places", message: "The sample's Places rows are missing") {
                    pickup.tap()
                    let change = app.buttons["day.place.change"].firstMatch
                    scrolls = 0
                    while change.waitForExistence(timeout: 5) && !change.isHittable && scrolls < 4 { app.swipeUp(); scrolls += 1 }
                    if found(app, change, "Change Place is missing on a selected place") {
                        inspect(app, screen: "places", number: 19, ready: change)
                        change.tap()
                        let cancel = app.buttons["placeChoice.cancel"].firstMatch
                        XCTAssertTrue(cancel.waitForExistence(timeout: 10), "Change Place did not open")
                        inspect(app, screen: "places", number: 20, ready: cancel)
                        cancel.tap()
                    }
                }
            }
            relaunchHome(app, cards)
        }

        let recapScreens: Set<String> = ["recap-summary", "player", "transcript", "recap-menu", "separate"]
        if !wanted.isDisjoint(with: recapScreens) {
            // sample-4 has the full recap. Unfolded, the sidebar's bottom bar (search) covers its lower half.
            let preferred = app.buttons["recaps.card.sample-4"]
            let card = preferred.exists ? preferred : cards.firstMatch
            XCTAssertTrue(card.exists, "A recap card is required for \(wanted.intersection(recapScreens).sorted())")
            // HDR5: scroll it clear of the bar first, as a person would. The bar takes taps on the card's covered
            // part (XCUITest still calls the card hittable), and its top edge can be under the bar too.
            let bar = app.searchFields.firstMatch
            var scrolls = 0
            while bar.exists && card.frame.maxY > bar.frame.minY && scrolls < 3 { cards.firstMatch.swipeUp(); scrolls += 1 }
            card.tap()
            let pages = app.descendants(matching: .any)["recap.pages"].firstMatch
            let opened = pages.waitForExistence(timeout: 30)
            if !opened { dumpTree(app, "recap") }
            XCTAssertTrue(opened, "The recap did not open")
            let play = app.buttons["recap.playback.toggle"].firstMatch
            let speed = app.buttons["recap.playback.speed"].firstMatch
            if !wanted.isDisjoint(with: ["player", "recap-summary"]) {
                let waveform = app.buttons["ask.open"].firstMatch
                XCTAssertTrue(play.waitForExistence(timeout: 10) && play.isHittable, "Play is covered on the open recap")
                XCTAssertTrue(speed.waitForExistence(timeout: 10) && speed.isHittable, "Playback speed is covered on the open recap")
                XCTAssertTrue(waveform.waitForExistence(timeout: 10), "Floating waveform button is missing")
                XCTAssertFalse(play.frame.intersects(waveform.frame), "Floating waveform button overlaps Play")
                XCTAssertFalse(speed.frame.intersects(waveform.frame), "Floating waveform button overlaps Playback speed")
            }
            inspect(app, screen: "recap-summary", number: 3, ready: pages)
            inspect(app, screen: "player", number: 4, ready: play)
            let transcript = app.buttons["Transcript"].firstMatch
            if require(transcript, screen: "transcript", message: "Transcript entry is missing") {
                transcript.tap(); inspect(app, screen: "transcript", number: 5, ready: pages)
            }
            organizationScreens(app)
            separateScreens(app)
            if !wanted.isDisjoint(with: ["recap-menu", "separate", "files", "folder", "folder-picker", "folder-picker-selection", "color-picker"]) {
                ScreenTourSupport.launch(app); XCTAssertTrue(cards.firstMatch.waitForExistence(timeout: 45))
            }
            else { relaunchHome(app, cards) }
        }

        if wanted.contains("transcript-line") { transcriptLineScreens(app, cards) }

        if wanted.contains("recap-write-failure") { serverRecapStatusScreens(app) }

        let wandScreens: [(String, String)] = [("recap-wand", "written"), ("recap-write-failure", "failure"),
                                                ("recap-improving", "improving")]
        for (screen, fixture) in wandScreens where wanted.contains(screen) {
            app.terminate()
            app.launchArguments = ["-RecapSampleDay", "-RecapSampleOpen", "3", "-RecapWandFixture", fixture,
                                   "-account.recordNow", "YES", "-processing.onDeviceOnly", "YES", "-RecapAppearance", "light"]
            ScreenTourSupport.launch(app)
            let wand = element(app, "recap.wand")
            inspect(app, screen: screen, number: 40, ready: wand)
            if screen == "recap-wand", wanted.contains("recap-wand-menu") {
                wand.tap()
                inspect(app, screen: "recap-wand-menu", number: 41, ready: wandModelButton(app, "Opus 5.5"))
                // REDO2: once the menu opens, the top row must rewrite with the original model.
                XCTAssertTrue(wandModelButton(app, "Rewrite with Claude Sonnet 5.5").waitForExistence(timeout: 30), "The wand has no same-model rewrite row")
            }
        }
        if wanted.contains("recap-wand-menu") && !wanted.contains("recap-wand") {
            app.terminate()
            app.launchArguments = ["-RecapSampleDay", "-RecapSampleOpen", "3", "-RecapWandFixture", "written",
                                   "-account.recordNow", "YES", "-processing.onDeviceOnly", "YES", "-RecapAppearance", "light"]
            ScreenTourSupport.launch(app)
            let wand = element(app, "recap.wand")
            XCTAssertTrue(wand.waitForExistence(timeout: 30)); wand.tap()
            inspect(app, screen: "recap-wand-menu", number: 41, ready: wandModelButton(app, "Opus 5.5"))
            // REDO2: once the menu opens, the top row must rewrite with the original model.
            XCTAssertTrue(wandModelButton(app, "Rewrite with Claude Sonnet 5.5").waitForExistence(timeout: 30), "The wand has no same-model rewrite row")
        }
        // FMT1: a recap whose sections are written as prose, in each Recap Style (the CTX2 sample, which has prose).
        let proseScreens: [(String, String, Int)] = [("recap-prose", "turabian", 42), ("recap-prose-apa", "apa", 43)]
        for (screen, style, number) in proseScreens where wanted.contains(screen) {
            app.terminate()
            app.launchArguments = ["--ctx2-sample", "-RecapStyleFixture", style, "-RecapAppearance", "light"]
            ScreenTourSupport.launch(app)
            let card = app.buttons["recaps.card.105"].firstMatch
            guard found(app, card, "The prose sample's recap card is missing") else { continue }
            card.tap()
            let pages = app.descendants(matching: .any)["recap.pages"].firstMatch
            let opened = pages.waitForExistence(timeout: 30)
            if !opened { dumpTree(app, screen) }
            XCTAssertTrue(opened, "The prose sample did not open")
            // The sample can open on Transcript; the prose is on Summary. Scroll the page itself, not the picker.
            let summary = app.buttons["Summary"].firstMatch
            if summary.waitForExistence(timeout: 10) { summary.tap() }
            // WR1: the top of the page first, for the people row (you first, then alphabetical, voices last).
            let top = XCTAttachment(screenshot: app.screenshot())
            top.name = String(format: "verify-%02d-%@-top", number, screen)
            top.lifetime = .keepAlways
            add(top)
            let page = app.scrollViews.firstMatch
            page.swipeUp()
            inspect(app, screen: screen, number: number, ready: pages)
            // The rest of the recap, a screen further down.
            page.swipeUp()
            let more = XCTAttachment(screenshot: app.screenshot())
            more.name = String(format: "verify-%02d-%@-more", number, screen)
            more.lifetime = .keepAlways
            add(more)
        }
        if !wanted.isDisjoint(with: proseScreens.map(\.0)) {
            app.terminate(); app.launchArguments = []; ScreenTourSupport.launch(app)
            XCTAssertTrue(cards.firstMatch.waitForExistence(timeout: 45))
        }
        if !wanted.isDisjoint(with: Set(wandScreens.map(\.0) + ["recap-wand-menu"])) {
            app.terminate(); app.launchArguments = []; ScreenTourSupport.launch(app)
            XCTAssertTrue(cards.firstMatch.waitForExistence(timeout: 45))
        }

        if wanted.contains("ask") {
            let ask = app.buttons["ask.open"].firstMatch
            XCTAssertTrue(ask.waitForExistence(timeout: 10), "Ask entry is missing")
            ask.tap(); let close = app.buttons["ask.close"].firstMatch
            inspect(app, screen: "ask", number: 10, ready: close); close.tap()
        }
        if wanted.contains("search") {
            relaunchHome(app, cards)
            // Home's system search (.toolbar placement) is a field on some layouts and, on the folded Duo, a
            // minimized search item in the side column's bottom group. The system names that item from the
            // prompt or "Search" and may expose the field only through its placeholder, so match all of those.
            let names = ["Search", "Search recaps"]
            let named = NSPredicate(format: "label IN %@ OR identifier IN %@ OR placeholderValue == %@", names, names, "Search recaps")
            let search = app.searchFields.matching(named).firstMatch
            let entry = app.descendants(matching: .any).matching(NSCompoundPredicate(andPredicateWithSubpredicates: [
                NSPredicate(format: "elementType == %lu OR elementType == %lu",
                            XCUIElement.ElementType.searchField.rawValue, XCUIElement.ElementType.button.rawValue),
                named
            ])).firstMatch
            let entryExists = entry.waitForExistence(timeout: 10)
            if !entryExists { dumpTree(app, "search") }
            XCTAssertTrue(entryExists, "Search entry is missing on Home:\n\(app.debugDescription)")
            // Without an entry there is nothing to tap: skip only the rest of this stop. "search" stays out of
            // `captured`, so the final assertion still reports it missing.
            if entryExists {
                if entry.elementType != .searchField { entry.tap() }
                XCTAssertTrue(search.waitForExistence(timeout: 10), "Search field did not appear:\n\(app.debugDescription)")
                search.tap(); search.typeText("cedar")
                let keyboard = app.keyboards.firstMatch
                let keyboardSearch = keyboard.buttons["Search"].firstMatch
                XCTAssertTrue(keyboardSearch.waitForExistence(timeout: 5), "Search keyboard action is missing")
                keyboardSearch.tap()
                XCTAssertTrue(keyboard.waitForNonExistence(timeout: 5), "Search keyboard did not dismiss")
                let hit = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'search.hit.'")).firstMatch
                inspect(app, screen: "search", number: 11, ready: hit)
                relaunchHome(app, cards)
            }
        }
        if !cards.firstMatch.exists { relaunchHome(app, cards) }
        let people = app.buttons["People"].firstMatch
        if require(people, screen: "people", message: "People entry is missing") {
            people.tap(); inspect(app, screen: "people", number: 6, ready: app.navigationBars.firstMatch)
            let recaps = app.buttons["Recaps"].firstMatch
            XCTAssertTrue(recaps.waitForExistence(timeout: 15), "Recaps tab is missing")
            recaps.tap()
            XCTAssertTrue(cards.firstMatch.waitForExistence(timeout: 15), "Home did not return after the Recaps tab")
        }
        // Audit F3: the Topics tab, a main screen the tour had skipped.
        let topics = app.buttons["Topics"].firstMatch
        if require(topics, screen: "topics", message: "Topics entry is missing") {
            topics.tap(); inspect(app, screen: "topics", number: 7, ready: app.navigationBars.firstMatch)
            let recaps = app.buttons["Recaps"].firstMatch
            XCTAssertTrue(recaps.waitForExistence(timeout: 15), "Recaps tab is missing")
            recaps.tap()
            XCTAssertTrue(cards.firstMatch.waitForExistence(timeout: 15), "Home did not return after the Recaps tab")
        }
        let settingsScreens = ["settings", "settings-pendant", "settings-pendant-feedback", "settings-charging",
                               "settings-rule-charging", "settings-sources", "settings-privacy", "settings-ai", "settings-first-recap", "settings-templates", "rules", "rules-new",
                               "rules-trigger", "rules-focus", "rules-editor"]
        if !wanted.isDisjoint(with: settingsScreens) {
            let more = app.descendants(matching: .any)["recaps.more"].firstMatch
            let moreExists = more.waitForExistence(timeout: 15)
            if !moreExists { dumpTree(app, "settings") }
            XCTAssertTrue(moreExists, "More entry is missing")
            more.tap(); let settings = app.descendants(matching: .any)["recaps.settings"].firstMatch
            XCTAssertTrue(settings.waitForExistence(timeout: 15), "Settings entry is missing")
            settings.tap(); inspect(app, screen: "settings", number: 8, ready: app.navigationBars["Settings"].firstMatch)
            settingsPages(app)
            ScreenTourSupport.dismissSheet(app)
        }
        if wanted.contains("family") {
            // SHR1: Settings › Family, signed in to the sample day's family (one member, Nora).
            if !cards.firstMatch.exists { relaunchHome(app, cards) }
            let more = app.descendants(matching: .any)["recaps.more"].firstMatch
            XCTAssertTrue(more.waitForExistence(timeout: 15), "More entry is missing")
            more.tap(); let settings = app.descendants(matching: .any)["recaps.settings"].firstMatch
            XCTAssertTrue(settings.waitForExistence(timeout: 15), "Settings entry is missing")
            settings.tap()
            let family = app.buttons["Family"].firstMatch
            // Scroll Settings' own list. Unfolded, Settings is a split view: the root list is the 320 pt sidebar
            // and the window's middle is the Account & Backup detail, so swiping the app scrolled the wrong column
            // and the lazy list never built the Family row (it stopped at Spending).
            let root = app.collectionViews.containing(.button, identifier: "settings.sources").firstMatch
            XCTAssertTrue(root.waitForExistence(timeout: 15), "Settings did not open")
            var scrolls = 0
            while !(family.exists && family.isHittable) && scrolls < 4 { root.swipeUp(); scrolls += 1 }
            if !family.exists { dumpTree(app, "family") }
            XCTAssertTrue(family.waitForExistence(timeout: 10), "Family entry is missing in Settings")
            family.tap()
            inspect(app, screen: "family", number: 12, ready: app.staticTexts["Nora"].firstMatch)
            relaunchHome(app, cards)
        }
        if wanted.contains("shared") {
            // SHR1: Home › Shared with You, then the shared recap as the person it was shared with reads it.
            if !cards.firstMatch.exists { relaunchHome(app, cards) }
            let entry = app.descendants(matching: .any)["recaps.shared"].firstMatch
            var scrolls = 0
            while !(entry.exists && entry.isHittable) && scrolls < 6 { cards.firstMatch.swipeUp(); scrolls += 1 }
            if !entry.exists { dumpTree(app, "shared") }
            XCTAssertTrue(entry.waitForExistence(timeout: 15), "Shared with You is missing on Home")
            entry.tap()
            let row = app.descendants(matching: .any)["shared.row"].firstMatch
            XCTAssertTrue(row.waitForExistence(timeout: 15), "The shared recap is missing from Shared with You")
            row.tap()
            inspect(app, screen: "shared", number: 13, ready: app.staticTexts["Kitchen cabinet quotes"].firstMatch)
            relaunchHome(app, cards)
        }
        let pendant = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Pendant' OR label CONTAINS[c] 'paired'" )).firstMatch
        if require(pendant, screen: "pendant", message: "Pendant entry is missing") {
            pendant.tap(); inspect(app, screen: "pendant", number: 9, ready: app.navigationBars["Pendant"]); ScreenTourSupport.dismissSheet(app)
        }
        profiles(app)
        if !wanted.isDisjoint(with: ["people-footnote", "people-footnote-swipe"]) { footnotePeople(app) }
        if wanted.contains("looks") { lookScreens(app, cards) }
        XCTAssertEqual(captured, wanted, "Every requested screen must produce a screenshot")
        app.terminate()
    }

    /// Footnote voices (`-F5AskScenario fn1`): Sam, named in Footnote, in People with the arrival toast, then Sam's
    /// row swiped open (Merge and Delete). The covered-control check is limited to the toast and the row's actions,
    /// since the toast floats over the list's lower rows by design.
    @MainActor private func footnotePeople(_ app: XCUIApplication) {
        defer { app.launchArguments = [] }
        app.terminate()
        app.launchArguments = ["-F5AskScenario", "fn1", "-RecapSampleData", "YES", "-account.recordNow", "YES",
                               "-processing.onDeviceOnly", "YES", "-RecapAppearance", "light"]
        ScreenTourSupport.launch(app)
        let later = app.buttons["Use Without an Account"]
        if later.waitForExistence(timeout: 3) { later.tap() }
        let tab = app.buttons["People"].firstMatch
        guard found(app, tab, "People entry is missing on the Footnote fixture") else { return }
        tab.tap()
        // Sam has no conversations yet, so the row sorts last: scroll the list to it (lazy rows below are not in the tree).
        let row = app.descendants(matching: .any)["person.Sam"].firstMatch
        let list = app.collectionViews.containing(.any, identifier: "person.Dan").firstMatch
        var scrolls = 0
        while !(row.exists && row.isHittable) && scrolls < 5 {
            if list.exists { list.swipeUp() } else { app.swipeUp() }
            scrolls += 1
        }
        guard found(app, row, "Sam is missing from People on the Footnote fixture") else { return }
        let toast = app.descendants(matching: .any)["edit.toast"].firstMatch
        if wanted.contains("people-footnote"), found(app, toast, "The Footnote arrival toast never showed") {
            inspect(app, screen: "people-footnote", number: 73, ready: toast, within: toast)
        }
        guard wanted.contains("people-footnote-swipe") else { return }
        row.swipeLeft()
        let merge = app.buttons["Merge"].firstMatch
        guard found(app, merge, "Sam's swipe has no Merge") else { return }
        inspect(app, screen: "people-footnote-swipe", number: 74, ready: merge, within: row)
    }
}
