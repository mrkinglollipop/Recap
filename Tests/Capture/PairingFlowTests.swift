import XCTest
import SwiftUI
import AccessorySetupKit
import CoreBluetooth
@testable import Recap

/// Stands in for AccessorySetupKit: records what the Pair flow asked of it.
final class FakePairing: PairingStrategy {
    var onSelection: ((UUID) -> Void)?
    var onRemoval: ((UUID) -> Void)?
    var onError: ((Error) -> Void)?
    var authorizedIdentifiers: [UUID]?
    var removalError: Error?
    var calls: [String] = []
    func start() { calls.append("start") }
    func pair() { calls.append("picker") }
    func forget(_ identifier: UUID, completion: @escaping (Error?) -> Void) {
        calls.append("remove")
        if removalError == nil { authorizedIdentifiers?.removeAll { $0 == identifier }; onRemoval?(identifier) }
        completion(removalError)
    }
}

final class PairingFlowTests: XCTestCase {
    private let device = UUID(uuidString: "22222222-2222-2222-2222-222222222222")!
    private let other = UUID(uuidString: "33333333-3333-3333-3333-333333333333")!
    private var transport: ScriptedTransport!
    private var defaults: UserDefaults!
    private var session: CaptureSession!
    private var pairing: FakePairing!

    override func setUp() {
        transport = ScriptedTransport(); pairing = FakePairing()
        defaults = UserDefaults(suiteName: "PairingFlowTests.\(UUID().uuidString)")!
        session = CaptureSession(transport: transport, persistence: MemoryPersistence(), scheduler: ManualScheduler(), preferences: defaults)
        pairing.onSelection = { [weak session] in session?.select($0) }
        pairing.onRemoval = { [weak session] id in if session?.device == id { session?.forget() } }
        pairing.onError = { [weak session] in session?.pairingFailed($0) }
        session.start(); transport.emit(.power(true))
    }

    /// A remembered pendant whose connection request is outstanding and never completes (the owner's report).
    private func rememberStuckPendant() {
        session.select(device)
        XCTAssertTrue(session.connectOutstanding)
        transport.commands.removeAll()
    }
    private func tap() { PairingFlow.pair(session: session, pairing: pairing) }

    func testDecisionTableLeadsSomewhereWheneverNotConnected() {
        func action(connected: Bool = false, device: UUID?, unreachable: Bool = false, retrying: Bool = false, authorized: [UUID]?) -> PairAction {
            PairDecision.action(connected: connected, device: device, unreachable: unreachable, retrying: retrying, authorized: authorized)
        }
        XCTAssertEqual(action(connected: true, device: device, authorized: [device]), .none)
        XCTAssertEqual(action(device: device, authorized: [device]), .reconnect)
        XCTAssertEqual(action(device: device, authorized: nil), .reconnect)
        XCTAssertEqual(action(device: device, retrying: true, authorized: [device]), .pairAgain)
        XCTAssertEqual(action(device: device, unreachable: true, authorized: nil), .pairAgain)
        XCTAssertEqual(action(device: device, authorized: []), .pairAgain)
        XCTAssertEqual(action(device: device, authorized: [other]), .pairAgain)
        XCTAssertEqual(action(device: nil, authorized: [other]), .adopt(other))
        XCTAssertEqual(action(device: nil, authorized: []), .picker)
        XCTAssertEqual(action(device: nil, authorized: nil), .picker)
    }

    func testFirstTapOnStuckPendantReconnectsAndSecondTapPairsAgain() {
        pairing.authorizedIdentifiers = [device]
        rememberStuckPendant()
        tap()
        XCTAssertEqual(transport.commands, ["connect"], "the first tap asks the radio again")
        XCTAssertEqual(pairing.calls, [])
        XCTAssertTrue(session.pairRetryPending)
        XCTAssertTrue(PendantStatusModel(session: session, at: Date()).pairAgain)
        tap()
        XCTAssertEqual(pairing.calls, ["remove", "picker"], "the second tap removes the authorization, then shows the picker")
        XCTAssertNil(session.device)
        XCTAssertFalse(session.pairRetryPending)
        // The picker's choice is accepted: nothing outstanding blocks select.
        pairing.onSelection?(other)
        XCTAssertEqual(session.device, other)
        XCTAssertTrue(session.connectOutstanding)
    }

    func testReconnectThatConnectsClearsTheRetry() {
        pairing.authorizedIdentifiers = [device]
        rememberStuckPendant()
        tap()
        transport.emit(.connected(device))
        XCTAssertFalse(session.pairRetryPending)
        XCTAssertFalse(PendantStatusModel(session: session, at: Date()).pairAgain)
        tap()
        XCTAssertEqual(pairing.calls, [], "connected: Pair neither removes nor shows the picker")
    }

    func testReconnectRestartsAfterConnectionStoppedAfterFiveFailures() {
        pairing.authorizedIdentifiers = [device]
        session.select(device)
        for _ in 0..<5 { transport.emit(.failed("timeout")) }
        XCTAssertEqual(session.state, "Connection stopped after 5 failures")
        transport.commands.removeAll()
        tap()
        XCTAssertEqual(transport.commands, ["connect"])
        XCTAssertEqual(session.state, "Waiting for Omi")
    }

    /// Catches the sheet losing its way back after capture stops trying: past the failure limits nothing reconnects until
    /// the app returns to the foreground, and the sheet showed only a disabled Pause and Sync. It offers Try Again (mock 12, Not Connected), which
    /// restarts the connection; a connected pendant, Bluetooth off and an unpaired phone offer none.
    func testSheetOffersReconnectOnceCaptureStopsTrying() {
        pairing.authorizedIdentifiers = [device]
        session.select(device)
        XCTAssertEqual(PendantStatusModel(session: session, at: Date()).reconnectTitle, "Try Again", "a stuck connect can be retried")
        for _ in 0..<5 { transport.emit(.failed("timeout")) }
        XCTAssertFalse(session.connectOutstanding, "capture has stopped asking the radio")
        XCTAssertEqual(PendantStatusModel(session: session, at: Date()).reconnectTitle, "Try Again")
        transport.commands.removeAll()
        tap()
        XCTAssertEqual(transport.commands, ["connect"])
        XCTAssertEqual(PendantStatusModel(session: session, at: Date()).reconnectTitle, "Pair Again", "a second tap pairs again")
        transport.emit(.connected(device))
        XCTAssertNil(PendantStatusModel(session: session, at: Date()).reconnectTitle)
        transport.emit(.power(false))
        XCTAssertNil(PendantStatusModel(session: session, at: Date()).reconnectTitle, "Bluetooth off: a tap cannot help")
        var unpaired = PendantStatusModel(session: session, at: Date()); unpaired.paired = false
        XCTAssertNil(unpaired.reconnectTitle)
    }

    /// Catches "Still on the Pendant" keeping its last connected value ("Up to date", "Syncing stored audio") after the
    /// pendant drops: offline it is unknown, so the sheet says it is waiting for the pendant.
    func testStillOnThePendantIsNotStaleAfterADisconnect() {
        session.select(device); transport.emit(.connected(device))
        transport.emit(.characteristics([OmiGATT.audioData], primary: true))
        transport.emit(.characteristics([], primary: false))
        XCTAssertEqual(PendantStatusModel(session: session, at: Date()).storageStatus, "Pendant storage unavailable")
        transport.emit(.disconnected("Lost link"))
        XCTAssertEqual(session.storageStatus, "Pendant storage unavailable", "the session keeps its last line")
        XCTAssertEqual(PendantStatusModel(session: session, at: Date()).storageStatus, "Waiting for pendant")
    }

    func testStaleRememberedPendantGoesStraightToThePicker() {
        pairing.authorizedIdentifiers = []
        rememberStuckPendant()
        tap()
        XCTAssertEqual(pairing.calls, ["remove", "picker"])
        XCTAssertNil(session.device)
    }

    func testUnreachablePendantPairsAgainEvenBeforeAuthorizationIsKnown() {
        pairing.authorizedIdentifiers = nil
        session.select(device)
        transport.emit(.unavailable("Paired peripheral is unavailable"))
        XCTAssertTrue(PendantStatusModel(session: session, at: Date()).pairAgain)
        tap()
        XCTAssertEqual(pairing.calls, ["remove", "picker"])
    }

    func testNoRememberedPendantAdoptsAnAuthorizedOneOrShowsThePicker() {
        pairing.authorizedIdentifiers = [other]
        tap()
        XCTAssertEqual(session.device, other)
        XCTAssertEqual(transport.commands.last, "connect")
        XCTAssertEqual(pairing.calls, [])
        session.forget(); pairing.authorizedIdentifiers = []
        tap()
        XCTAssertEqual(pairing.calls, ["picker"])
    }

    func testFailedRemovalShowsPlainWordsAndKeepsThePendant() {
        pairing.authorizedIdentifiers = [device]
        pairing.removalError = ASError(.connectionFailed)
        rememberStuckPendant()
        tap(); tap()
        XCTAssertEqual(pairing.calls, ["remove"])
        XCTAssertEqual(session.device, device)
        XCTAssertEqual(session.warning, "Couldn't reach the pendant. Hold it near this iPhone and try again.")
    }

    func testPickerErrorsReadAsPlainWordsAndCancelSaysNothing() {
        XCTAssertNil(PairingMessage.text(for: ASError(.userCancelled)))
        XCTAssertNil(PairingMessage.text(for: ASError(.pickerAlreadyActive)))
        XCTAssertEqual(PairingMessage.text(for: ASError(.discoveryTimeout)), "No pendant found. Turn it on, hold it near this iPhone and try again.")
        XCTAssertEqual(PairingMessage.text(for: ASError(.activationFailed)), "Bluetooth setup didn't start. Try again.")
        XCTAssertEqual(PairingMessage.text(for: PairingProblem.setupDidNotStart), "Bluetooth setup didn't start. Try again.")
        XCTAssertEqual(PairingMessage.text(for: ASError(.invalidRequest)), "Pairing failed (error 450). Try again.")
        pairing.onError?(ASError(.userCancelled))
        XCTAssertNil(session.warning)
        pairing.onError?(ASError(.discoveryTimeout))
        XCTAssertEqual(session.warning, "No pendant found. Turn it on, hold it near this iPhone and try again.")
    }

    func testDescriptorMatchesWhatTheCV1Advertises() {
        let descriptor = AccessoryPairingStrategy.descriptor()
        XCTAssertEqual(descriptor.bluetoothServiceUUID, CBUUID(string: "19B10000-E8F2-537E-4F6C-D104768A1214"))
        XCTAssertEqual(descriptor.bluetoothNameSubstring, "Omi")
        XCTAssertTrue(descriptor.bluetoothNameSubstringCompareOptions.contains(.caseInsensitive))
        let names = Bundle.main.object(forInfoDictionaryKey: "NSAccessorySetupBluetoothNames") as? [String]
        let services = Bundle.main.object(forInfoDictionaryKey: "NSAccessorySetupBluetoothServices") as? [String]
        XCTAssertEqual(names, ["Omi"], "the name in the descriptor must be declared in Info.plist")
        XCTAssertEqual(services, ["19B10000-E8F2-537E-4F6C-D104768A1214"])
    }

    // MARK: Rendered states

    @MainActor func testPairAgainAndPairingWarningRender() async throws {
        for (name, size) in [("folded", CGSize(width: 466, height: 678)), ("unfolded", CGSize(width: 951, height: 669))] {
            var calls = 0
            let retry = PendantStatusModel(state: "Waiting for Omi", connected: false, battery: nil, lastPacket: nil,
                                           storageStatus: "Waiting for pendant", warning: nil, pause: .recording,
                                           pauseLength: .oneHour, pauseOutcome: nil, now: 0, paired: true, pairAgain: true)
            try await LiveAccessibility.host(NavigationStack { PendantStatus(model: retry, pair: { calls += 1 }).navigationTitle("Pendant") }, size: size) { view in
                let nodes = LiveAccessibility.elements(in: view)
                let button = try XCTUnwrap(nodes.first { $0.label == "Pair Again" && $0.isButton })
                XCTAssertFalse(nodes.contains { $0.label == "Pair or resume pendant" })
                XCTAssertTrue(button.object.accessibilityActivate())
                XCTAssertEqual(calls, 1)
                try save(view, size: size, name: "pendant-pair-again-\(name)")
            }
            let failed = PendantStatusModel(state: "Ready to pair", connected: false, battery: nil, lastPacket: nil,
                                            storageStatus: "Waiting for pendant",
                                            warning: "No pendant found. Turn it on, hold it near this iPhone and try again.",
                                            pause: nil, pauseLength: .untilResume, pauseOutcome: nil, now: 0, paired: false)
            try await LiveAccessibility.host(NavigationStack { PendantStatus(model: failed).navigationTitle("Pendant") }, size: size) { view in
                let nodes = LiveAccessibility.elements(in: view)
                XCTAssertTrue(nodes.contains { $0.label.contains("The pendant could not connect; try pairing it again.") })
                XCTAssertFalse(nodes.contains { $0.label.contains("No pendant found") })
                XCTAssertTrue(nodes.contains { $0.label == "Pair Pendant" && $0.isButton })
                try save(view, size: size, name: "pendant-pairing-error-\(name)")
            }
        }
    }

    @MainActor private func save(_ view: UIView, size: CGSize, name: String) throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("PAIR-shots")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let image = UIGraphicsImageRenderer(size: size).image { _ in
            XCTAssertTrue(view.drawHierarchy(in: CGRect(origin: .zero, size: size), afterScreenUpdates: true))
        }
        try XCTUnwrap(image.pngData()).write(to: folder.appendingPathComponent("\(name).png"))
        try LiveAccessibility.elements(in: view).map { "\($0.description) frame=\($0.object.accessibilityFrame)" }.joined(separator: "\n")
            .write(to: folder.appendingPathComponent("\(name)-tree.txt"), atomically: true, encoding: .utf8)
    }
}
