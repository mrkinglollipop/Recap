import XCTest
import UIKit
@testable import Recap

final class PendantIconTests: XCTestCase {
    func testRenderedPendantBodiesLoad() {
        for name in ["PendantBody", "PendantBodyDock", "PendantBodyHolder"] {
            XCTAssertNotNil(UIImage(named: name), name)
        }
    }

    @MainActor func testStatesAndVariantChooseTheApprovedBody() {
        let connected = PendantIconState.live(state: "Connected", connected: true)
        let charging = PendantIconState.live(state: "Capturing", connected: true, charging: true, battery: 50)
        let charged = PendantIconState.live(state: "Capturing", connected: true, charging: true, battery: 100)
        XCTAssertEqual(PendantIcon(state: connected).bodyAssetName, "PendantBody")
        XCTAssertEqual(PendantIcon(state: charging).bodyAssetName, "PendantBodyDock")
        XCTAssertEqual(PendantIcon(state: charged).bodyAssetName, "PendantBodyDock")
        XCTAssertEqual(PendantIcon(state: charging, variant: .holder).bodyAssetName, "PendantBodyHolder")
    }

    func testEveryRenderedLightPositionIsInsideItsBody() {
        XCTAssertTrue(PendantArtworkGeometry.bare.containsLight)
        XCTAssertTrue(PendantArtworkGeometry.dock.containsLight)
        XCTAssertTrue(PendantArtworkGeometry.holder.containsLight)
    }
    func testRecordingBreathesBlueOnAThreeSecondCycle() {
        let state = PendantIconState.live(state: "Capturing", connected: true)
        XCTAssertEqual(state.status, .recording); XCTAssertEqual(state.light, .blue)
        XCTAssertEqual(state.motion, .breathe); XCTAssertEqual(state.accessibilityLabel, "Pendant, recording")
        let rest = state.frame(at: 0, reduceMotion: false), peak = state.frame(at: 1.5, reduceMotion: false)
        XCTAssertLessThan(rest.glow, peak.glow); XCTAssertLessThan(rest.spread, peak.spread)
        XCTAssertEqual(state.frame(at: 3, reduceMotion: false).glow, rest.glow, accuracy: 0.0001)
        XCTAssertEqual(PendantIconState.breath(at: 0.75), 0.5, accuracy: 0.0001)
        // Breath changes opacity and radius only: colour and body stay put.
        XCTAssertEqual(rest.core, peak.core); XCTAssertEqual(rest.bodyDimmed, peak.bodyDimmed); XCTAssertNil(peak.sweep)
    }
    func testDimRecordingIsTheSameBreathLower() {
        let normal = PendantIconState.live(state: "Capturing", connected: true)
        let dim = PendantIconState.live(state: "Capturing", connected: true, dimRatio: PendantLight.dimRatio)
        XCTAssertEqual(dim.motion, .breathe)
        for t in [0.0, 0.7, 1.5, 2.2] {
            XCTAssertLessThan(dim.frame(at: t, reduceMotion: false).glow, normal.frame(at: t, reduceMotion: false).glow)
            XCTAssertEqual(dim.frame(at: t, reduceMotion: false).spread, normal.frame(at: t, reduceMotion: false).spread)
        }
    }
    func testPauseDrawsTwoBarsWithNoLightOnAFullBody() {
        let state = PendantIconState.live(state: "Capturing", connected: true, paused: true, battery: 5)
        XCTAssertEqual(state.status, .paused); XCTAssertEqual(state.light, .off); XCTAssertFalse(state.animates)
        XCTAssertEqual(state.accessibilityLabel, "Pendant, paused")
        let frame = state.frame(at: 0, reduceMotion: false)
        XCTAssertEqual(frame.glow, 0); XCTAssertEqual(frame.core, .off); XCTAssertEqual(frame.mark, .pause)
        // HDR1: paused while away from the pendant still draws the body at full strength, so the bars read.
        let offline = PendantIconState.live(state: "Waiting for Omi", connected: false, paused: true).frame(at: 0, reduceMotion: false)
        XCTAssertEqual(offline.mark, .pause); XCTAssertFalse(offline.bodyDimmed); XCTAssertEqual(offline.core, .off)
    }
    func testNeedsAttentionOutranksPauseAndWearsTheBadge() {
        let state = PendantIconState.live(state: "Capturing", connected: true, paused: true, warning: "Recording is still paused")
        XCTAssertEqual(state.status, .error); XCTAssertEqual(state.accessibilityLabel, "Pendant, needs attention")
        let frame = state.frame(at: 0, reduceMotion: false)
        XCTAssertEqual(frame.mark, .attention); XCTAssertEqual(frame.core, .gray); XCTAssertFalse(state.animates)
        // Shapes, not motion: Reduce Motion draws the same marks.
        XCTAssertEqual(state.frame(at: 0, reduceMotion: true).mark, .attention)
        XCTAssertEqual(PendantIconState.live(state: "Capturing", connected: true, paused: true).frame(at: 0, reduceMotion: true).mark, .pause)
        // Nothing else wears a mark.
        for other in [PendantIconState.live(state: "Capturing", connected: true), .live(state: "Waiting for Omi", connected: false),
                      .live(state: "Capturing", connected: true, battery: 5), .live(state: "Capturing", connected: true, charging: true)] {
            XCTAssertNil(other.frame(at: 0, reduceMotion: true).mark, "\(other.status)")
        }
    }
    func testChargingAlternatesEachSecondAndFullThresholdIs98() {
        let state = PendantIconState.live(state: "Capturing", connected: true, charging: true, battery: 97)
        XCTAssertEqual(state.status, .charging); XCTAssertEqual(state.motion, .alternate)
        XCTAssertEqual(state.frame(at: 0.9, reduceMotion: false).core, .green)
        XCTAssertEqual(state.frame(at: 1, reduceMotion: false).core, .blue)
        XCTAssertEqual(state.frame(at: 2, reduceMotion: false).core, .green)
        let full = PendantIconState.live(state: "Capturing", connected: true, charging: true, battery: 98)
        XCTAssertEqual(full.status, .charged); XCTAssertEqual(full.light, .green); XCTAssertFalse(full.animates)
    }
    func testReduceMotionIsSteadyForEveryState() {
        let states: [PendantIconState] = [
            .live(state: "Capturing", connected: true),
            .live(state: "Capturing", connected: true, dimRatio: 10),
            .live(state: "Capturing", connected: true, charging: true),
            .live(state: "Waiting for Omi", connected: false, connecting: true),
            .live(state: "Updating firmware", connected: true, updating: true),
            .live(state: "Capturing", connected: true, paused: true),
            .live(state: "Capturing", connected: true, warning: "Storage unavailable")]
        for state in states {
            let first = state.frame(at: 0, reduceMotion: true)
            for t in [0.4, 1.0, 1.5, 2.9, 100.0] { XCTAssertEqual(state.frame(at: t, reduceMotion: true), first, "\(state.status)") }
        }
        // Charging still reads as charging, not charged: green light with a blue halo.
        let charging = PendantIconState.live(state: "Capturing", connected: true, charging: true).frame(at: 0, reduceMotion: true)
        XCTAssertEqual(charging.core, .green); XCTAssertEqual(charging.halo, .blue)
    }
    func testDisconnectSuppressesStaleBatteryAndChargingLight() {
        let state = PendantIconState.live(state: "Waiting for Omi", connected: false, charging: true, battery: 1)
        XCTAssertEqual(state.status, .disconnected); XCTAssertEqual(state.light, .off)
        let frame = state.frame(at: 0, reduceMotion: false)
        XCTAssertTrue(frame.bodyDimmed); XCTAssertEqual(frame.core, .off); XCTAssertEqual(frame.glow, 0)
    }
    func testConnectingAndUpdatingSweep() {
        let offline = PendantIconState.live(state: "Waiting for Omi", connected: false, connecting: true)
        XCTAssertEqual(offline.status, .connecting); XCTAssertEqual(offline.motion, .sweep)
        let a = offline.frame(at: 0, reduceMotion: false), b = offline.frame(at: 0.6, reduceMotion: false)
        XCTAssertEqual(a.core, .off); XCTAssertEqual(a.halo, .blue); XCTAssertNotEqual(a.sweep, b.sweep)
        XCTAssertEqual(offline.frame(at: 2.4, reduceMotion: false).sweep!, a.sweep!, accuracy: 0.0001)
        let online = PendantIconState.live(state: "Preparing capture", connected: true)
        XCTAssertEqual(online.status, .connecting); XCTAssertEqual(online.frame(at: 0, reduceMotion: false).core, .blue)
        let updating = PendantIconState.live(state: "Updating firmware", connected: true, updating: true)
        XCTAssertEqual(updating.light, .violet); XCTAssertEqual(updating.motion, .sweep)
    }
    func testLowBatteryIsAmber() {
        XCTAssertEqual(PendantIconState.live(state: "Capturing", connected: true, battery: 10).status, .lowBattery)
        XCTAssertEqual(PendantIconState.live(state: "Capturing", connected: true, battery: 11).status, .recording)
        XCTAssertEqual(PendantIconState.live(state: "Capturing", connected: true, battery: 1).light, .amber)
        XCTAssertEqual(PendantIconState.live(state: "Capturing", connected: true, battery: nil).status, .recording)
    }
    func testUpdatingWinsPauseAndWarningEvenDuringDisconnect() {
        let state = PendantIconState.live(state: "Waiting for Omi", connected: false, connecting: true,
            paused: true, updating: true, warning: "Link closed")
        XCTAssertEqual(state.status, .updating)
        XCTAssertEqual(state.frame(at: 0, reduceMotion: false).core, .off)
    }
    func testErrorIsGreyEvenWhenDisconnected() {
        let state = PendantIconState.live(state: "Capturing", connected: true, warning: "Storage unavailable")
        XCTAssertEqual(state.status, .error); XCTAssertEqual(state.light, .gray)
        let offline = PendantIconState.live(state: "Connection failed", connected: false)
        XCTAssertEqual(offline.status, .error); XCTAssertEqual(offline.frame(at: 0, reduceMotion: false).core, .gray)
        XCTAssertTrue(offline.frame(at: 0, reduceMotion: false).bodyDimmed)
    }
    func testEveryStatusLooksDifferentInAStill() {
        let states: [PendantIconState] = [
            .live(state: "Capturing", connected: true), .live(state: "Capturing", connected: true, dimRatio: 10),
            .live(state: "Connected", connected: true), .live(state: "Capturing", connected: true, paused: true),
            .live(state: "Waiting for Omi", connected: false, connecting: true), .live(state: "Waiting for Omi", connected: false),
            .live(state: "Capturing", connected: true, charging: true), .live(state: "Capturing", connected: true, charging: true, battery: 100),
            .live(state: "Capturing", connected: true, battery: 8), .live(state: "Updating firmware", connected: true, updating: true),
            .live(state: "Connection failed", connected: false)]
        let frames = states.map { $0.frame(at: 0, reduceMotion: true) }
        XCTAssertEqual(Set(frames.map { "\($0)" }).count, states.count)
    }
    func testFirmwareCheckingDoesNotMasqueradeAsInstalling() {
        XCTAssertFalse(FirmwareUpdateState.checking.pendantUpdating)
        for state in [FirmwareUpdateState.downloading(0.5), .savingAudio, .preparing, .uploading(0.2), .finishing, .verifying] {
            XCTAssertTrue(state.pendantUpdating)
        }
        XCTAssertFalse(FirmwareUpdateState.done("3.0.21").pendantUpdating)
        XCTAssertEqual(FirmwareUpdateState.failed("Update failed").pendantError, "Update failed")
    }
    func testDimRatioPerceptualLevelAndClamp() {
        let normal = PendantIconState.live(state: "Capturing", connected: true, dimRatio: 50)
        let dim = PendantIconState.live(state: "Capturing", connected: true, dimRatio: 10)
        XCTAssertLessThan(dim.brightness, normal.brightness)
        XCTAssertEqual(PendantIconState.live(state: "Capturing", connected: true, dimRatio: 0).brightness, 0)
        XCTAssertEqual(PendantIconState.live(state: "Capturing", connected: true, dimRatio: 255).brightness, 1)
    }
    func testRealSessionAdapterTracksConnectionBatteryChargeAndMaintenance() {
        let transport = ScriptedTransport(), clock = ManualScheduler()
        let defaults = UserDefaults(suiteName: "PND1.\(UUID())")!
        let session = CaptureSession(transport: transport, persistence: MemoryPersistence(), scheduler: clock, preferences: defaults)
        let date = Date(timeIntervalSince1970: Double(clock.now) / 1000)
        XCTAssertEqual(PendantIconState(session: session, at: date).status, .disconnected)
        session.start(); transport.emit(.power(true))
        let device = UUID(); session.select(device)
        XCTAssertEqual(PendantIconState(session: session, at: date).status, .connecting)
        transport.emit(.connected(device)); transport.emit(.subscribed(OmiGATT.audioData))
        XCTAssertEqual(PendantIconState(session: session, at: date).status, .recording)
        XCTAssertEqual(PendantIconState(session: session, at: date, firmwareState: .verifying).status, .updating)
        XCTAssertEqual(PendantIconState(session: session, at: date, firmwareState: .failed("Update failed")).status, .error)
        transport.emit(.value(OmiGATT.battery, Data([7])))
        XCTAssertEqual(PendantIconState(session: session, at: date).status, .lowBattery)
        transport.emit(.value(OmiGATT.chargingStatus, Data([1])))
        XCTAssertEqual(PendantIconState(session: session, at: date).light, .charging)
        XCTAssertNil(PendantIconState(session: session, at: date).dimRatio)
        session.selectPendantLight(.dimWhileRecording)
        XCTAssertEqual(PendantIconState(session: session, at: date).dimRatio, PendantLight.dimRatio)
        session.holdForFirmwareUpdate()
        XCTAssertEqual(PendantIconState(session: session, at: date).status, .updating)
    }
}
