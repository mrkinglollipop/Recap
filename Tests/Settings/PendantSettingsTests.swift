import XCTest
import SwiftUI
@testable import Recap

final class PendantSettingsTests: XCTestCase {
    /// PAUSE1 took the picker out of Settings; Siri's Pause Recording still reads the stored length (one hour unset).
    @MainActor func testStoredPauseLengthStillPersistsForSiri() throws {
        let database = try RecapDatabase(path: ":memory:")
        let settings = try AccountSettings(database: database)
        XCTAssertEqual(CapturePauseLength.preferred(in: settings), .oneHour)
        for choice in CapturePauseLength.allCases {
            XCTAssertTrue(settings.set(choice.rawValue, forKey: CapturePauseLength.preferenceKey))
            XCTAssertEqual(CapturePauseLength.preferred(in: try AccountSettings(database: database)), choice)
        }
    }
    func testConnectionAndLightFooters() {
        var model = PendantSettingsModel(paired: true, connected: true, battery: 82, lightAvailable: true)
        XCTAssertEqual(model.hero().summary.status, .connected)
        XCTAssertEqual(model.hero().summary.battery, 82)
        XCTAssertNil(model.lightReason)
        model.lightAvailable = false
        XCTAssertEqual(model.lightReason, "This firmware has no light control.")
        model.connected = false
        XCTAssertEqual(model.hero().summary.status, .disconnected)
        XCTAssertNil(model.hero().summary.battery, "An old reading is not the pendant's battery now")
        XCTAssertEqual(model.lightReason, "Connect your pendant to check light control.")
    }

    /// The hero without a session: not paired offers Pair Pendant instead of the battery, last audio and firmware strip.
    func testHeroStateWithoutASession() {
        let unpaired = PendantSettingsModel(paired: false, connected: false, battery: 82, firmware: "3.0.24").hero()
        XCTAssertEqual(unpaired.summary.status, .notPaired)
        XCTAssertFalse(unpaired.paired)
        XCTAssertNil(unpaired.firmware)
        let paired = PendantSettingsModel(paired: true, connected: true, battery: 82, firmware: "3.0.24").hero()
        XCTAssertTrue(paired.paired)
        XCTAssertEqual(paired.firmware, "3.0.24")
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let heard = PendantHeroState(summary: paired.summary, icon: paired.icon, lastAudio: 1_800_000_000_000 - 5_000,
                                     firmware: nil, now: now)
        XCTAssertNotEqual(heard.lastAudioText, paired.lastAudioText, "Last audio shows an age once there is audio")
    }
    /// V14 moves firmware configuration into Settings; only an active update appears on the sheet.
    @MainActor func testSheetShowsActiveProgressAndCancelWithoutFirmwareNavigation() async throws {
        var model = PendantPauseUIReviewTests.fixture("recording")
        model.firmwareState = .uploading(0.42)
        var cancelled = false
        try await LiveAccessibility.host(NavigationStack {
            PendantStatus(model: model, cancelUpdate: { cancelled = true })
        }, size: CGSize(width: 466, height: 678)) { view in
            let nodes = LiveAccessibility.elements(in: view)
            XCTAssertTrue(nodes.contains { $0.label.contains("Updating") })
            XCTAssertTrue(nodes.contains { $0.label.contains("Installing Update") })
            XCTAssertFalse(nodes.contains { $0.label == "Firmware" || $0.label == "Firmware Row" })
            let cancel = try XCTUnwrap(nodes.first { $0.isButton && $0.label.contains("Cancel") })
            XCTAssertTrue(cancel.object.accessibilityActivate())
            for _ in 0..<20 where !cancelled { try await Task.sleep(for: .milliseconds(50)) }
            XCTAssertTrue(cancelled)
        }
    }
}
