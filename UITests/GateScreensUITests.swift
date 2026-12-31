import UIKit
import XCTest

/// Screenshot tour of the real app with the sample day (-RecapSampleDay: the deck, club and
/// carpool conversations, a written Today page), in Light and Dark (-RecapAppearance). The
/// RecapScreens scheme runs it on Xcode Cloud's "Recap screens" workflow on an iPhone and an iPad
/// (the app is iPhone-only, so the iPad shows compatibility mode); Drive Xcode Cloud's
/// attachments command brings the shots back. Names are gate-<device>-<NN-screen>-<appearance>.
/// A missing screen fails its check but the tour goes on.
final class GateScreensUITests: XCTestCase {
    override func setUp() { continueAfterFailure = true }

    @MainActor private func shoot(_ name: String, _ appearance: String) {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        let device = UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"
        shot.name = "gate-\(device)-\(name)-\(appearance)"
        shot.lifetime = .keepAlways
        add(shot)
    }

    /// Waits for the screen's own element instead of sleeping; a missing one fails the check, the tour goes on.
    @MainActor private func ready(_ element: XCUIElement, _ screen: String) {
        XCTAssertTrue(element.waitForExistence(timeout: 15), "\(screen) never became ready")
    }

    @MainActor private func tour(_ label: String) {
        let app = XCUIApplication()
        // Sample day behind the account gate: Use Without an Account is pre-chosen so Home shows, not onboarding.
        app.launchArguments = ["-RecapSampleDay", "-account.recordNow", "YES", "-processing.onDeviceOnly", "YES",
                               "-RecapAppearance", label]
        ScreenTourSupport.launch(app)
        let deck = app.buttons["recaps.card.sample-4"]
        let anyCard = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'recaps.card.'")).firstMatch
        XCTAssertTrue(anyCard.waitForExistence(timeout: 45), "Home never showed a recap card")
        ready(anyCard, "home")
        shoot("01-home", label)

        // Today's day header is the way to its page (there is no separate Today row).
        let todayRow = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'recaps.day.' AND label BEGINSWITH 'Today'")).firstMatch
        if todayRow.waitForExistence(timeout: 10) {
            todayRow.tap()
            ready(app.descendants(matching: .any).matching(
                NSPredicate(format: "identifier BEGINSWITH 'day.recap.' OR identifier == 'day.date'")).firstMatch, "today")
            shoot("02-today", label)
            ScreenTourSupport.back(app)
        } else { XCTFail("No Today entry") }

        let card = deck.waitForExistence(timeout: 15) ? deck : anyCard
        if card.waitForExistence(timeout: 15) {
            card.tap()
            XCTAssertTrue(app.descendants(matching: .any)["recap.pages"].firstMatch.waitForExistence(timeout: 30), "Recap didn't open")
            shoot("03-recap-summary", label)
            let transcript = app.buttons["Transcript"].firstMatch
            if transcript.waitForExistence(timeout: 10) {
                transcript.tap()
                ready(app.descendants(matching: .any)["recap.pages"].firstMatch, "transcript")
                shoot("04-recap-transcript", label)
            } else { XCTFail("No Transcript tab") }
            let speaker = app.descendants(matching: .any)["speaker.label"].firstMatch
            if speaker.waitForExistence(timeout: 10) {
                speaker.tap()
                ready(app.sheets.firstMatch, "speaker sheet")
                shoot("05-speaker-sheet", label)
                ScreenTourSupport.dismissSheet(app)
            }
            ScreenTourSupport.back(app)
        } else { XCTFail("No recap card") }

        let people = app.buttons["People"].firstMatch
        if people.waitForExistence(timeout: 15) {
            people.tap()
            ready(app.navigationBars.firstMatch, "people")
            shoot("06-people", label)
            let recaps = app.buttons["Recaps"].firstMatch
            if recaps.exists { recaps.tap() } else { ScreenTourSupport.back(app) }
        } else { XCTFail("No People entry") }

        // HOM3: Settings lives in the ⋯ menu.
        let more = app.descendants(matching: .any)["recaps.more"].firstMatch
        if more.waitForExistence(timeout: 15) {
            more.tap()
            let settings = app.descendants(matching: .any)["recaps.settings"].firstMatch
            if settings.waitForExistence(timeout: 10) {
                settings.tap()
                ready(app.navigationBars["Settings"], "settings")
                shoot("07-settings", label)
                if app.buttons["Done"].firstMatch.exists { app.buttons["Done"].firstMatch.tap() } else { ScreenTourSupport.back(app) }
            } else { XCTFail("No Settings in the More menu") }
        } else { XCTFail("No More menu") }

        let pendant = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Pendant' OR label CONTAINS[c] 'paired'")).firstMatch
        if pendant.waitForExistence(timeout: 15) {
            pendant.tap()
            ready(app.navigationBars["Pendant"], "pendant")
            shoot("08-pendant", label)
            ScreenTourSupport.dismissSheet(app)
        } else { XCTFail("No pendant button") }
        app.terminate()
    }

    @MainActor func testScreensLight() { tour("light") }
    @MainActor func testScreensDark() { tour("dark") }
}
