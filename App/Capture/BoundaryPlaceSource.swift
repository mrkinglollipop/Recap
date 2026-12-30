import Foundation
import CoreLocation
import Combine
import UIKit

/// No standard/continuous location API exists on this seam.
protocol BoundaryLocationManager: AnyObject {
    var delegate: CLLocationManagerDelegate? { get set }
    var authorizationStatus: CLAuthorizationStatus { get }
    var accuracyAuthorization: CLAccuracyAuthorization { get }
    func startMonitoringSignificantLocationChanges()
    func stopMonitoringSignificantLocationChanges()
    func startMonitoringVisits()
    func stopMonitoringVisits()
}
extension CLLocationManager: BoundaryLocationManager {}

/// Process-lifetime, launch-restored low-power adapter. The approved future settings surface calls
/// setEnabledByOwner; constructing/restoring this object never requests permission. No UI added here.
final class BoundaryPlaceSource: NSObject, CLLocationManagerDelegate {
    static let enabledSinceKey = "boundary.place.enabledSince"
    /// LOC3: set when the owner turns Remember places off, so it never turns itself back on.
    static let ownerTurnedOffKey = "boundary.place.ownerTurnedOff"
    private let manager: BoundaryLocationManager
    private let database: RecapDatabase
    private let writeQueue: DispatchQueue?
    private let defaults: UserDefaults
    private let requestAuthorization: () -> Void
    private let cancelAuthorization: () -> Void
    private let available: () -> Bool
    private let now: () -> Date
    private var authorizationChange: AnyCancellable?
    private var foreground: NSObjectProtocol?
    private var running = false
    private(set) var lastError: String?
    var enabledSince: Int64? { (defaults.object(forKey: Self.enabledSinceKey) as? NSNumber)?.int64Value }
    /// BNDS6: the owner's place-context opt-in time, read by the conversation builder's evidence source.
    static func optedInSince(_ defaults: UserDefaults = .standard) -> Int64? {
        (defaults.object(forKey: Self.enabledSinceKey) as? NSNumber)?.int64Value
    }
    /// Fires on any write to this phone's standard defaults, where the opt-in lives; read `optedInSince()` again on it.
    /// Kept here so screens that show the opt-in do not reach into defaults themselves (AccountSettingsTests).
    static var optInMayHaveChanged: NotificationCenter.Publisher {
        NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
    }

    init(database: RecapDatabase, defaults: UserDefaults = .standard,
         manager: BoundaryLocationManager = CLLocationManager(),
         available: @escaping () -> Bool = { CLLocationManager.locationServicesEnabled() && CLLocationManager.significantLocationChangeMonitoringAvailable() },
         observeAuthorization: Bool = true, writeQueue: DispatchQueue? = nil, now: @escaping () -> Date = Date.init,
         requestAuthorization: @escaping () -> Void = { PlaceRuleAuthorization.shared.requestForCaptureContext() },
         cancelAuthorization: @escaping () -> Void = { PlaceRuleAuthorization.shared.cancelCaptureContextRequest() }) {
        self.database = database; self.defaults = defaults; self.manager = manager; self.writeQueue = writeQueue
        self.available = available; self.now = now; self.requestAuthorization = requestAuthorization
        self.cancelAuthorization = cancelAuthorization
        super.init()
        manager.delegate = self
        if observeAuthorization {
            authorizationChange = PlaceRuleAuthorization.shared.$state.dropFirst().sink { [weak self] _ in
                DispatchQueue.main.async { self?.restore() }
            }
            foreground = NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in self?.restore() }
        }
    }
    deinit { if let foreground { NotificationCenter.default.removeObserver(foreground) } }

    func setEnabledByOwner(_ enabled: Bool) {
        defaults.set(!enabled, forKey: Self.ownerTurnedOffKey)
        if enabled {
            if enabledSince == nil { defaults.set(BoundaryPlaceEvidence.milliseconds(now()), forKey: Self.enabledSinceKey) }
            requestAuthorization() // The existing explicit When In Use → Always flow, only here.
        } else {
            defaults.removeObject(forKey: Self.enabledSinceKey)
            cancelAuthorization()
        }
        restore()
    }
    func restore() {
        // LOC3: Remember places starts on once iOS allows Always, unless the owner turned it off. No prompt here.
        if enabledSince == nil, !defaults.bool(forKey: Self.ownerTurnedOffKey), manager.authorizationStatus == .authorizedAlways {
            defaults.set(BoundaryPlaceEvidence.milliseconds(now()), forKey: Self.enabledSinceKey)
        }
        let allowed = enabledSince != nil && manager.authorizationStatus == .authorizedAlways && available()
        if allowed && !running {
            manager.startMonitoringSignificantLocationChanges(); manager.startMonitoringVisits(); running = true
        } else if !allowed {
            // Also clear OS-persisted registration after a relaunch with opt-in revoked.
            manager.stopMonitoringSignificantLocationChanges(); manager.stopMonitoringVisits(); running = false
        }
    }
    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) { restore() }
    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        HeatTelemetry.wake(.location, .enter)
        defer { HeatTelemetry.wake(.location, .leave) }
        for location in locations {
            ingest(.init(kind: .fix, time: BoundaryPlaceEvidence.milliseconds(location.timestamp),
                         latitude: location.coordinate.latitude, longitude: location.coordinate.longitude,
                         accuracy: location.horizontalAccuracy, reducedAccuracy: self.manager.accuracyAuthorization == .reducedAccuracy))
        }
    }
    func locationManager(_ manager: CLLocationManager, didVisit visit: CLVisit) {
        HeatTelemetry.wake(.location, .enter)
        defer { HeatTelemetry.wake(.location, .leave) }
        receiveVisit(arrival: visit.arrivalDate, departure: visit.departureDate, coordinate: visit.coordinate, accuracy: visit.horizontalAccuracy)
    }
    func receiveVisit(arrival: Date, departure: Date, coordinate: CLLocationCoordinate2D, accuracy: Double) {
        for (kind, date) in [(BoundaryPlaceObservation.Kind.visitArrival, arrival), (.visitDeparture, departure)] {
            guard date != .distantPast, date != .distantFuture else { continue }
            ingest(.init(kind: kind, time: BoundaryPlaceEvidence.milliseconds(date), latitude: coordinate.latitude,
                         longitude: coordinate.longitude, accuracy: accuracy, reducedAccuracy: manager.accuracyAuthorization == .reducedAccuracy))
        }
    }
    /// Called beside the recording-rule callback, never instead of it. An initial outside state is
    /// not a departure; the evidence reader requires a preceding inside observation.
    func savedPlace(_ id: UUID, place: PlaceRule, inside: Bool, at date: Date) {
        ingest(.init(kind: .savedPlaceState, time: BoundaryPlaceEvidence.milliseconds(date), latitude: place.latitude,
                     longitude: place.longitude, accuracy: place.radius, placeID: id.uuidString, inside: inside))
    }
    private func ingest(_ value: BoundaryPlaceObservation) {
        guard let since = enabledSince, value.time >= since, manager.authorizationStatus == .authorizedAlways else { return }
        let receivedAt = BoundaryPlaceEvidence.milliseconds(now()), database = database
        if let writeQueue {
            writeQueue.async { [weak self] in
                do { _ = try HeatActivity.measure("place_save") { try BoundaryPlaceEvidence.save(value, receivedAt: receivedAt, database: database) } }
                catch {
                    DispatchQueue.main.async { [weak self] in self?.lastError = "Place context storage unavailable: \(error.localizedDescription)" }
                }
            }
        } else {
            do { _ = try HeatActivity.measure("place_save") { try BoundaryPlaceEvidence.save(value, receivedAt: receivedAt, database: database) } }
            catch { lastError = "Place context storage unavailable: \(error.localizedDescription)" }
        }
    }
    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        lastError = "Place context unavailable: \(error.localizedDescription)"
    }
}
