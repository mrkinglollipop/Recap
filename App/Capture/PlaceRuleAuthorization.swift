import Foundation
import Combine
import CoreLocation
import UIKit

struct PlaceAuthorizationState: Equatable {
    var status: CLAuthorizationStatus
    var precise: Bool
    var canLocate: Bool { status == .authorizedAlways || status == .authorizedWhenInUse }
    var editorAccuracyNotice: String? {
        canLocate && !precise ? "Precise Location is off for Recap, so this spot may be off by a few miles." : nil
    }
    var message: String? {
        if !canLocate { return "Allow Always location and Precise Location in Settings for automatic place rules." }
        if status != .authorizedAlways && !precise { return "Allow Always location and Precise Location in Settings for automatic place rules." }
        if status != .authorizedAlways { return "Allow Always location in Settings so place rules work when Recap is closed." }
        if !precise { return "Turn on Precise Location in Settings for place rules." }
        return nil
    }
}

/// The saved-place workflow is explicit: When In Use first, then one Always upgrade attempt.
/// No launch or view appearance asks for an upgrade. A denied/Allow Once choice stays the owner's choice.
struct PlaceAuthorizationFlow {
    enum Action: Equatable { case whenInUse, always, fullAccuracy }
    var requiresPrecise = true
    private var askedWhenInUse = false
    private var askedAlways = false
    private var askedAccuracy = false
    init(requiresPrecise: Bool = true) { self.requiresPrecise = requiresPrecise }
    mutating func next(_ state: PlaceAuthorizationState) -> Action? {
        switch state.status {
        case .notDetermined:
            guard !askedWhenInUse else { return nil }
            askedWhenInUse = true; return .whenInUse
        case .authorizedWhenInUse, .authorizedAlways:
            if requiresPrecise && !state.precise && !askedAccuracy { askedAccuracy = true; return .fullAccuracy }
            if state.status == .authorizedWhenInUse && !askedAlways { askedAlways = true; return .always }
            return nil
        default: return nil
        }
    }
}

/// The editor collects fresh fixes until one is useful at street level, or its deadline expires.
struct PlaceFixSelection {
    private(set) var best: CLLocation?
    mutating func accept(_ location: CLLocation, since start: Date) -> Bool {
        guard location.horizontalAccuracy >= 0, location.timestamp >= start,
              CLLocationCoordinate2DIsValid(location.coordinate) else { return false }
        if best == nil || location.horizontalAccuracy < best!.horizontalAccuracy { best = location }
        return location.horizontalAccuracy <= 65
    }
}

protocol PlaceLocationManager: AnyObject {
    var delegate: CLLocationManagerDelegate? { get set }
    var authorizationStatus: CLAuthorizationStatus { get }
    var accuracyAuthorization: CLAccuracyAuthorization { get }
    var desiredAccuracy: CLLocationAccuracy { get set }
    func requestWhenInUseAuthorization()
    func requestAlwaysAuthorization()
    func requestTemporaryFullAccuracyAuthorization(withPurposeKey: String, completion: (@Sendable (Error?) -> Void)?)
    func startUpdatingLocation()
    func stopUpdatingLocation()
}
extension CLLocationManager: PlaceLocationManager {}

/// Main-run-loop CLLocationManager used only for authorization and one-shot editor fixes.
final class PlaceRuleAuthorization: NSObject, ObservableObject, CLLocationManagerDelegate {
    static let shared = PlaceRuleAuthorization()
    static let accuracyPurpose = "RecordingPlaceRules"
    @Published private(set) var state: PlaceAuthorizationState
    private let manager: PlaceLocationManager
    private var flow: PlaceAuthorizationFlow?
    private var contextFlow = false
    private var foreground: NSObjectProtocol?
    private var locationReply: CheckedContinuation<CLLocation, Error>?
    private var locationTimeout: Task<Void, Never>?
    private var requestingFix = false
    private var requestingAccuracy = false
    private var fixSelection = PlaceFixSelection()
    private var fixStarted = Date()
    private let fixWait: Duration

    override convenience init() { self.init(manager: CLLocationManager()) }
    init(manager: PlaceLocationManager, fixWait: Duration = .seconds(8)) {
        self.manager = manager
        self.fixWait = fixWait
        state = PlaceAuthorizationState(status: manager.authorizationStatus, precise: manager.accuracyAuthorization == .fullAccuracy)
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBest
        foreground = NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            self?.refresh(); self?.advance()
        }
    }
    deinit { if let foreground { NotificationCenter.default.removeObserver(foreground) } }

    func requestForSavedPlace() {
        contextFlow = false
        refresh()
        flow = PlaceAuthorizationFlow()
        advance()
    }
    func requestForCaptureContext() {
        contextFlow = true
        refresh()
        flow = PlaceAuthorizationFlow(requiresPrecise: false)
        advance()
    }
    func cancelCaptureContextRequest() {
        if contextFlow { flow = nil; contextFlow = false }
    }
    func refresh() {
        state = PlaceAuthorizationState(status: manager.authorizationStatus, precise: manager.accuracyAuthorization == .fullAccuracy)
    }
    private func advance() {
        guard UIApplication.shared.applicationState == .active, !requestingAccuracy, flow != nil else { return }
        switch flow?.next(state) {
        case .whenInUse: manager.requestWhenInUseAuthorization()
        case .always: manager.requestAlwaysAuthorization()
        case .fullAccuracy:
            requestingAccuracy = true
            manager.requestTemporaryFullAccuracyAuthorization(withPurposeKey: Self.accuracyPurpose) { [weak self] _ in
                guard let self else { return }
                self.requestingAccuracy = false; self.refresh(); self.advance()
            }
        case nil: break
        }
    }
    @MainActor func currentLocation() async throws -> CLLocation {
        guard locationReply == nil else { throw CLError(.locationUnknown) }
        refresh()
        fixSelection = PlaceFixSelection()
        return try await withCheckedThrowingContinuation { reply in
            locationReply = reply
            locationTimeout = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: .seconds(25)) } catch { return }
                self?.finish(.failure(CLError(.locationUnknown)))
            }
            if state.status == .notDetermined { manager.requestWhenInUseAuthorization() }
            else { requestFixIfAllowed() }
        }
    }
    private func requestFixIfAllowed() {
        guard locationReply != nil, !requestingFix else { return }
        if state.canLocate {
            requestingFix = true
            if !state.precise {
                manager.requestTemporaryFullAccuracyAuthorization(withPurposeKey: Self.accuracyPurpose) { [weak self] _ in
                    self?.refresh(); self?.startFix()
                }
            } else { startFix() }
        }
        else if state.status != .notDetermined { finish(.failure(CLError(.denied))) }
    }
    private func startFix() {
        guard locationReply != nil else { return }
        fixSelection = PlaceFixSelection(); fixStarted = Date()
        manager.desiredAccuracy = kCLLocationAccuracyBest
        manager.startUpdatingLocation()
        locationTimeout?.cancel()
        locationTimeout = Task { @MainActor [weak self] in
            guard let self else { return }
            do { try await Task.sleep(for: self.fixWait) } catch { return }
            if let best = self.fixSelection.best { self.finish(.success(best)) }
            else { self.finish(.failure(CLError(.locationUnknown))) }
        }
    }
    private func finish(_ result: Result<CLLocation, Error>) {
        let reply = locationReply; locationReply = nil
        locationTimeout?.cancel(); locationTimeout = nil
        requestingFix = false; manager.stopUpdatingLocation()
        reply?.resume(with: result)
    }
    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        refresh(); requestFixIfAllowed(); advance()
    }
    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard locationReply != nil, requestingFix else { return }
        for location in locations {
            if fixSelection.accept(location, since: fixStarted) { finish(.success(location)); return }
        }
    }
    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        if (error as? CLError)?.code == .locationUnknown { return }
        if let best = fixSelection.best { finish(.success(best)) } else { finish(.failure(error)) }
    }
}
