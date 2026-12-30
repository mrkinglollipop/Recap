import XCTest
import CoreLocation
import MapKit
@testable import Recap

final class EditorLocationManager: PlaceLocationManager {
    var delegate: CLLocationManagerDelegate?
    var authorizationStatus: CLAuthorizationStatus = .authorizedWhenInUse
    var accuracyAuthorization: CLAccuracyAuthorization = .reducedAccuracy
    var desiredAccuracy: CLLocationAccuracy = 0
    var calls: [String] = []
    var accuracyReply: (@Sendable (Error?) -> Void)?
    func requestWhenInUseAuthorization() { calls.append("whenInUse") }
    func requestAlwaysAuthorization() { calls.append("always") }
    func requestTemporaryFullAccuracyAuthorization(withPurposeKey key: String, completion: (@Sendable (Error?) -> Void)?) {
        calls.append(key); accuracyReply = completion
    }
    func startUpdatingLocation() { calls.append("start") }
    func stopUpdatingLocation() { calls.append("stop") }
}

@MainActor final class PlaceEditorLocationTests: XCTestCase {
    private func fix(_ accuracy: Double, date: Date = Date()) -> CLLocation {
        CLLocation(coordinate: .init(latitude: 40.33, longitude: -78.92), altitude: 0,
                   horizontalAccuracy: accuracy, verticalAccuracy: -1, timestamp: date)
    }
    func testReducedRequestsTemporaryAccuracyBeforeCollectingAndReturnsBestAtDeadline() async throws {
        let manager = EditorLocationManager()
        let authorization = PlaceRuleAuthorization(manager: manager, fixWait: .milliseconds(80))
        let task = Task { try await authorization.currentLocation() }
        await Task.yield()
        XCTAssertEqual(manager.calls, [PlaceRuleAuthorization.accuracyPurpose])
        manager.accuracyReply?(nil) // Owner can keep approximate access.
        XCTAssertEqual(manager.calls.last, "start")
        XCTAssertEqual(manager.desiredAccuracy, kCLLocationAccuracyBest)
        let callback = CLLocationManager()
        authorization.locationManager(callback, didUpdateLocations: [fix(900), fix(120), fix(300)])
        let result = try await task.value
        XCTAssertEqual(result.horizontalAccuracy, 120)
        XCTAssertEqual(manager.calls.last, "stop")
    }
    func testFirstFixWithin65MetersFinishesWithoutWaitingForDeadline() async throws {
        let manager = EditorLocationManager(); manager.accuracyAuthorization = .fullAccuracy
        let authorization = PlaceRuleAuthorization(manager: manager)
        let task = Task { try await authorization.currentLocation() }
        await Task.yield()
        authorization.locationManager(CLLocationManager(), didUpdateLocations: [fix(100), fix(65), fix(5)])
        let result = try await task.value
        XCTAssertEqual(result.horizontalAccuracy, 65)
        XCTAssertEqual(manager.calls, ["start", "stop"])
    }
    func testStaleAndInvalidFixesCannotWin() {
        var gate = PlaceFixSelection(); let start = Date()
        XCTAssertFalse(gate.accept(fix(1, date: start.addingTimeInterval(-1)), since: start))
        XCTAssertFalse(gate.accept(fix(-1), since: start))
        XCTAssertNil(gate.best)
        XCTAssertTrue(gate.accept(fix(30), since: start))
    }
    func testNewCameraUsesCurrentLocationAt300MetersWithoutSelectingAPlace() async throws {
        let lookup = FakePlaceLookup()
        let selection = PlaceRuleSelection(place: .init(name: "", latitude: .nan, longitude: .nan, radius: 200), lookup: lookup)
        await selection.open(authorized: true)
        let camera = try XCTUnwrap(selection.cameraRegion)
        XCTAssertEqual(camera.center.latitude, lookup.current.latitude)
        XCTAssertEqual(camera.span.latitudeDelta, MKCoordinateRegion(center: lookup.current, latitudinalMeters: 300, longitudinalMeters: 300).span.latitudeDelta, accuracy: 0.000001)
        XCTAssertFalse(selection.canSave)
        await selection.useCurrent()
        XCTAssertTrue(selection.canSave)
        XCTAssertEqual(try XCTUnwrap(selection.cameraRegion).span.latitudeDelta,
                       MKCoordinateRegion(center: lookup.current, latitudinalMeters: 200, longitudinalMeters: 200).span.latitudeDelta, accuracy: 0.000001)
    }
    func testExistingCameraKeepsSavedPlaceAndFitsRadius() async throws {
        let selection = PlaceRuleSelection(place: .init(name: "Home", latitude: 40, longitude: -79, radius: 1000), lookup: FakePlaceLookup())
        await selection.open(authorized: true)
        let camera = try XCTUnwrap(selection.cameraRegion)
        XCTAssertEqual(camera.center.latitude, 40)
        XCTAssertEqual(camera.center.longitude, -79)
        XCTAssertEqual(camera.span.latitudeDelta, MKCoordinateRegion(center: camera.center, latitudinalMeters: 2500, longitudinalMeters: 2500).span.latitudeDelta, accuracy: 0.000001)
    }
    func testReducedNoticeOnlyWhenAuthorizedAndApproximate() {
        let expected = "Precise Location is off for Recap, so this spot may be off by a few miles."
        for status in [CLAuthorizationStatus.authorizedWhenInUse, .authorizedAlways] {
            XCTAssertEqual(PlaceAuthorizationState(status: status, precise: false).editorAccuracyNotice, expected)
            XCTAssertNil(PlaceAuthorizationState(status: status, precise: true).editorAccuracyNotice)
        }
        XCTAssertNil(PlaceAuthorizationState(status: .denied, precise: false).editorAccuracyNotice)
    }
}
