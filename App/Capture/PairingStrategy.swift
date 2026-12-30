import Foundation
import AccessorySetupKit
import CoreBluetooth
import UIKit

protocol PairingStrategy: AnyObject {
    var onSelection: ((UUID) -> Void)? { get set }
    var onRemoval: ((UUID) -> Void)? { get set }
    var onError: ((Error) -> Void)? { get set }
    /// Pendants this app may use right now, or nil when that cannot be known
    /// (a scan build, or before the accessory session activates).
    var authorizedIdentifiers: [UUID]? { get }
    func start()
    func pair()
    func forget(_ identifier: UUID, completion: @escaping (Error?) -> Void)
}

/// What one tap on Pair does. Every case leads somewhere the owner can see.
enum PairAction: Equatable {
    /// Already connected: nothing to pair.
    case none
    /// The remembered pendant is still authorized: start a fresh connection to it.
    case reconnect
    /// No remembered pendant, but the system already authorizes one for Recap: use it.
    case adopt(UUID)
    /// The remembered pendant is stale or never connects: drop it (and its authorization), then show the picker.
    case pairAgain
    case picker
}

enum PairDecision {
    static func action(connected: Bool, device: UUID?, unreachable: Bool, retrying: Bool, authorized: [UUID]?) -> PairAction {
        if connected { return .none }
        guard let device else { return authorized?.first.map(PairAction.adopt) ?? .picker }
        if let authorized, !authorized.contains(device) { return .pairAgain }
        return unreachable || retrying ? .pairAgain : .reconnect
    }
}

/// The one Pair entry point, shared by the Pendant sheet and Capture diagnostics.
enum PairingFlow {
    static func pair(session: CaptureSession, pairing: PairingStrategy) {
        switch PairDecision.action(connected: session.connected, device: session.device, unreachable: session.unreachable,
                                   retrying: session.pairRetryPending, authorized: pairing.authorizedIdentifiers) {
        case .none: session.resume()
        case .reconnect: session.reconnect()
        case .adopt(let identifier): session.select(identifier)
        case .picker: pairing.pair()
        case .pairAgain:
            guard let device = session.device else { pairing.pair(); return }
            // ASK hides a pendant that is already authorized, so remove its authorization before the picker.
            pairing.forget(device) { [weak session, weak pairing] error in
                if let error { session?.pairingFailed(error); return }
                session?.forget(); pairing?.pair()
            }
        }
    }
}

/// Pairing failures of our own, beside AccessorySetupKit's errors.
enum PairingProblem: Error { case setupDidNotStart }

/// Picker and removal errors in plain words. Nil means say nothing (the owner cancelled, or the picker is already up).
enum PairingMessage {
    static func text(for error: Error) -> String? {
        if error is PairingProblem { return "Bluetooth setup didn't start. Try again." }
        guard let error = error as? ASError else { return error.localizedDescription }
        switch error.code {
        case .userCancelled, .pickerAlreadyActive: return nil
        case .discoveryTimeout: return "No pendant found. Turn it on, hold it near this iPhone and try again."
        case .connectionFailed: return "Couldn't reach the pendant. Hold it near this iPhone and try again."
        case .pickerRestricted: return "Open Recap to pair the pendant."
        case .userRestricted: return "Recap isn't allowed to use accessories. Check Settings › Privacy & Security › Accessories."
        case .activationFailed, .invalidated: return "Bluetooth setup didn't start. Try again."
        default: return "Pairing failed (error \(error.code.rawValue)). Try again."
        }
    }
}

final class AccessoryPairingStrategy: PairingStrategy {
    var onSelection: ((UUID) -> Void)?
    var onRemoval: ((UUID) -> Void)?
    var onError: ((Error) -> Void)?
    private var session = ASAccessorySession()
    private var activated = false
    private var invalidated = false
    private var pendingPicker = false
    private var pendingGeneration = 0
    /// How long a Pair tap waits for the session to activate before saying so.
    var activationTimeout: TimeInterval = 10
    var authorizedIdentifiers: [UUID]? { activated ? session.accessories.compactMap(\.bluetoothIdentifier) : nil }
    func start() {
        let current = session
        current.activate(on: .main) { [weak self] event in
            guard let self, current === self.session else { return }
            if let error = event.error { self.onError?(error) }
            switch event.eventType {
            case .activated:
                self.activated = true
                if self.pendingPicker { self.pendingPicker = false; self.pair() }
            case .accessoryAdded:
                if let identifier = event.accessory?.bluetoothIdentifier { self.onSelection?(identifier) }
            case .accessoryRemoved:
                if let identifier = event.accessory?.bluetoothIdentifier { self.onRemoval?(identifier) }
            case .invalidated:
                // A dead session never activates: a waiting Pair tap must hear about it, and the next tap starts a new one.
                self.activated = false; self.invalidated = true
                if self.pendingPicker {
                    self.pendingPicker = false
                    if event.error == nil { self.onError?(PairingProblem.setupDidNotStart) }
                }
            default: break
            }
        }
    }
    func pair() {
        if invalidated { invalidated = false; session = ASAccessorySession(); start() }
        guard activated else {
            pendingPicker = true; pendingGeneration += 1
            let generation = pendingGeneration
            DispatchQueue.main.asyncAfter(deadline: .now() + activationTimeout) { [weak self] in
                guard let self, self.pendingPicker, generation == self.pendingGeneration else { return }
                self.pendingPicker = false; self.onError?(PairingProblem.setupDidNotStart)
            }
            return
        }
        let item = ASPickerDisplayItem(name: "Omi pendant", productImage: UIImage(systemName: "waveform.circle.fill")!,
                                       descriptor: Self.descriptor())
        session.showPicker(for: [item]) { [weak self] error in
            if let error { DispatchQueue.main.async { self?.onError?(error) } }
        }
    }
    /// ASK needs the service UUID plus a name (Omi advertises no manufacturer or service data). The CV1 puts the
    /// audio service in its advertisement and its name, "Omi" unless renamed in the Omi app, in the scan response.
    static func descriptor() -> ASDiscoveryDescriptor {
        let descriptor = ASDiscoveryDescriptor()
        descriptor.bluetoothServiceUUID = BluetoothUUID.coreBluetooth(OmiGATT.audioService)
        descriptor.bluetoothNameSubstring = "Omi"
        descriptor.bluetoothNameSubstringCompareOptions = [.caseInsensitive]
        return descriptor
    }
    func forget(_ identifier: UUID, completion: @escaping (Error?) -> Void) {
        guard let accessory = session.accessories.first(where: { $0.bluetoothIdentifier == identifier }) else { completion(nil); return }
        session.removeAccessory(accessory) { error in DispatchQueue.main.async { completion(error) } }
    }
}

/// This strategy only runs in a build whose processed Info.plist omits ASK declarations.
/// Apple restricts CoreBluetooth scans in ASK apps to already-authorized accessories.
final class ScanPairingStrategy: PairingStrategy {
    var onSelection: ((UUID) -> Void)?
    var onRemoval: ((UUID) -> Void)?
    var onError: ((Error) -> Void)?
    var authorizedIdentifiers: [UUID]? { nil }
    private let transport: BluetoothCaptureTransport
    init(transport: BluetoothCaptureTransport) { self.transport = transport }
    func start() { transport.onScanSelection = { [weak self] in self?.onSelection?($0) } }
    func pair() { transport.scan() }
    func forget(_ identifier: UUID, completion: @escaping (Error?) -> Void) { transport.stopScan(); completion(nil) }
}
