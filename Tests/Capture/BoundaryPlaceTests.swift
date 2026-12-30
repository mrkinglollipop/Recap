import XCTest
import CoreLocation
import GRDB
import UIKit
@testable import Recap

private final class BoundaryTestLocationManager: BoundaryLocationManager {
    var delegate: CLLocationManagerDelegate?
    var authorizationStatus: CLAuthorizationStatus = .authorizedAlways
    var accuracyAuthorization: CLAccuracyAuthorization = .fullAccuracy
    var calls: [String] = []
    func startMonitoringSignificantLocationChanges() { calls.append("significant.start") }
    func stopMonitoringSignificantLocationChanges() { calls.append("significant.stop") }
    func startMonitoringVisits() { calls.append("visits.start") }
    func stopMonitoringVisits() { calls.append("visits.stop") }
}

@MainActor final class BoundaryPlaceTests: XCTestCase {
    private let base: Int64 = 1_800_000_000_000
    private var defaults: UserDefaults!
    private var defaultsName: String!
    override func setUp() {
        super.setUp()
        defaultsName = "BoundaryPlaceTests.\(UUID())"
        defaults = UserDefaults(suiteName: defaultsName)!
    }
    override func tearDown() {
        defaults.removePersistentDomain(forName: defaultsName)
        super.tearDown()
    }
    private func date(_ offset: Int64) -> Date { Date(timeIntervalSince1970: Double(base + offset) / 1000) }
    private func make(_ db: RecapDatabase, _ manager: BoundaryTestLocationManager, available: Bool = true,
                      prompt: @escaping () -> Void = {}, cancel: @escaping () -> Void = {}) -> BoundaryPlaceSource {
        BoundaryPlaceSource(database: db, defaults: defaults, manager: manager, available: { available },
                            observeAuthorization: false, now: { self.date(3_600_000) }, requestAuthorization: prompt, cancelAuthorization: cancel)
    }
    private func enable() { defaults.set(base, forKey: BoundaryPlaceSource.enabledSinceKey) }
    private func fix(_ offset: Int64, latitude: Double = 40, accuracy: Double = 20, reduced: Bool = false) -> BoundaryPlaceObservation {
        .init(kind: .fix, time: base + offset, latitude: latitude, longitude: -74, accuracy: accuracy, reducedAccuracy: reduced)
    }
    private func save(_ value: BoundaryPlaceObservation, _ db: RecapDatabase) throws {
        try BoundaryPlaceEvidence.save(value, receivedAt: base + 3_600_000, database: db)
    }
    private func departures(_ db: RecapDatabase, from: Int64 = 0) throws -> [BoundaryPlaceDeparture] {
        try BoundaryPlaceEvidence.departures(database: db, from: base + from, through: base + 3_600_000)
    }
    func testDefaultOffAndDeniedRestrictedOrWhenInUseNeverStartOrIngest() throws {
        let db = try RecapDatabase(path: ":memory:")
        let manager = BoundaryTestLocationManager()
        manager.authorizationStatus = .notDetermined
        let source = make(db, manager)
        source.restore()
        XCTAssertFalse(manager.calls.contains("visits.start")); XCTAssertNil(source.enabledSince)
        enable()
        for status in [CLAuthorizationStatus.notDetermined, .denied, .restricted, .authorizedWhenInUse] {
            manager.authorizationStatus = status; source.restore()
            source.receiveVisit(arrival: date(1), departure: date(2), coordinate: .init(latitude: 40, longitude: -74), accuracy: 20)
        }
        XCTAssertFalse(manager.calls.contains("significant.start"))
        XCTAssertTrue(try BoundaryPlaceEvidence.observations(database: db, from: base, through: base + 100).isEmpty)
    }
    /// LOC3: Remember places starts on by itself once iOS allows Always, with no prompt, and stays off once the owner turns it off.
    func testStartsOnWithAlwaysUnlessTheOwnerTurnedItOff() throws {
        let db = try RecapDatabase(path: ":memory:"), manager = BoundaryTestLocationManager()
        manager.authorizationStatus = .authorizedWhenInUse
        var prompts = 0
        let source = make(db, manager, prompt: { prompts += 1 })
        source.restore()
        XCTAssertNil(source.enabledSince, "When In Use: stays off")
        manager.authorizationStatus = .authorizedAlways; source.restore()
        XCTAssertEqual(source.enabledSince, base + 3_600_000); XCTAssertEqual(prompts, 0)
        XCTAssertTrue(manager.calls.contains("visits.start"))
        source.setEnabledByOwner(false); source.restore()
        XCTAssertNil(source.enabledSince, "the owner's off sticks")
        XCTAssertNil(make(db, manager).enabledSince); make(db, manager).restore()
        XCTAssertNil(BoundaryPlaceSource.optedInSince(defaults), "and survives a relaunch")
    }

    func testOnlyExplicitEnableRequestsExistingFlowAndDisableStopsPersistedServices() throws {
        let db = try RecapDatabase(path: ":memory:"), manager = BoundaryTestLocationManager()
        var prompts = 0, cancellations = 0
        let source = make(db, manager, prompt: { prompts += 1 }, cancel: { cancellations += 1 })
        source.restore(); XCTAssertEqual(prompts, 0)
        source.setEnabledByOwner(true)
        XCTAssertEqual(prompts, 1); XCTAssertEqual(source.enabledSince, base + 3_600_000)
        XCTAssertEqual(Array(manager.calls.suffix(2)), ["significant.start", "visits.start"])
        source.setEnabledByOwner(false)
        XCTAssertNil(source.enabledSince); XCTAssertEqual(cancellations, 1)
        XCTAssertEqual(Array(manager.calls.suffix(2)), ["significant.stop", "visits.stop"])
    }
    func testContextAuthorizationAllowsReducedAccuracyWithoutTemporaryPrecisePrompt() {
        var flow = PlaceAuthorizationFlow(requiresPrecise: false)
        XCTAssertEqual(flow.next(.init(status: .notDetermined, precise: false)), .whenInUse)
        XCTAssertEqual(flow.next(.init(status: .authorizedWhenInUse, precise: false)), .always)
        XCTAssertNil(flow.next(.init(status: .authorizedAlways, precise: false)))
    }
    func testUnavailableNeverFallsBackAndAuthorizationRevocationStops() throws {
        enable()
        let db = try RecapDatabase(path: ":memory:"), manager = BoundaryTestLocationManager()
        let unavailable = make(db, manager, available: false); unavailable.restore()
        XCTAssertFalse(manager.calls.contains("visits.start"))
        let source = make(db, manager); source.restore(); source.restore()
        XCTAssertEqual(manager.calls.filter { $0 == "significant.start" }.count, 1)
        manager.authorizationStatus = .denied
        source.locationManagerDidChangeAuthorization(CLLocationManager())
        XCTAssertEqual(Array(manager.calls.suffix(2)), ["significant.stop", "visits.stop"])
    }
    func testRelaunchRestoresBeforeSceneWithoutPermissionAndDurablyDeduplicates() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let db = try RecapDatabase(path: folder.appendingPathComponent("place.sqlite").path)
        enable()
        let first = make(db, BoundaryTestLocationManager())
        first.receiveVisit(arrival: .distantPast, departure: date(1000), coordinate: .init(latitude: 40, longitude: -74), accuracy: 20)
        let reopened = try RecapDatabase(path: folder.appendingPathComponent("place.sqlite").path)
        let manager = BoundaryTestLocationManager(); var prompts = 0
        let relaunched = make(reopened, manager, prompt: { prompts += 1 })
        let priorStarter = CaptureBootstrap.starter
        defer { CaptureBootstrap.starter = priorStarter }
        CaptureBootstrap.starter = { relaunched.restore() }
        let delegate = RecapAppDelegate(); delegate.startLaunchServices = {}
        XCTAssertTrue(delegate.application(UIApplication.shared, didFinishLaunchingWithOptions: [.location: true]))
        relaunched.receiveVisit(arrival: .distantPast, departure: date(1000), coordinate: .init(latitude: 40, longitude: -74), accuracy: 20)
        XCTAssertEqual(prompts, 0); XCTAssertTrue(manager.calls.contains("visits.start"))
        XCTAssertEqual(try departures(reopened).map(\.time), [base + 1000])
    }
    func testFixDelegateKeepsRecordingTimeAndNeverPopulatesGroupingTables() throws {
        enable()
        let db = try RecapDatabase(path: ":memory:"), manager = BoundaryTestLocationManager()
        let source = make(db, manager)
        let locations = [(Int64(1000), 40.0), (Int64(2000), 40.01)].map {
            CLLocation(coordinate: .init(latitude: $0.1, longitude: -74), altitude: 0,
                       horizontalAccuracy: 20, verticalAccuracy: -1, timestamp: date($0.0))
        }
        source.locationManager(CLLocationManager(), didUpdateLocations: Array(locations.reversed()))
        XCTAssertEqual(try departures(db).map(\.time), [base + 2000], "No audio pause is required")
        try db.queue.read { db in
            for table in ["place_fix", "place_visit", "capture_pause", "conversation"] {
                XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM \(table)"), 0)
            }
        }
    }
    func testDriftAndOverlappingUncertaintyCirclesAreUnknown() throws {
        let db = try RecapDatabase(path: ":memory:")
        try save(fix(1000, accuracy: 100), db)
        try save(fix(2000, latitude: 40.001, accuracy: 100), db)
        XCTAssertTrue(try departures(db).isEmpty)
    }
    func testReducedAccuracyUsableOnlyWhenBoundsProveDistance() throws {
        let db = try RecapDatabase(path: ":memory:")
        try save(fix(1000, accuracy: 3000, reduced: true), db)
        try save(fix(2000, latitude: 40.01, accuracy: 3000, reduced: true), db)
        XCTAssertTrue(try departures(db).isEmpty)
        try save(fix(3000, latitude: 40.1, accuracy: 3000, reduced: true), db)
        XCTAssertEqual(try departures(db).map(\.time), [base + 3000])
    }
    func testMissingOrStaleFixCannotManufactureDeparture() throws {
        let db = try RecapDatabase(path: ":memory:")
        try save(fix(1000), db); try save(fix(602_000, latitude: 41), db)
        XCTAssertTrue(try departures(db).isEmpty)
    }
    func testUnknownVisitEdgesAndCoarseVisitAreNotCredibleDepartures() throws {
        enable()
        let db = try RecapDatabase(path: ":memory:"), source = make(db, BoundaryTestLocationManager())
        let coordinate = CLLocationCoordinate2D(latitude: 40, longitude: -74)
        source.receiveVisit(arrival: .distantPast, departure: .distantFuture, coordinate: coordinate, accuracy: 20)
        source.receiveVisit(arrival: date(1000), departure: .distantFuture, coordinate: coordinate, accuracy: 20)
        XCTAssertTrue(try departures(db).isEmpty)
        source.receiveVisit(arrival: .distantPast, departure: date(2000), coordinate: coordinate, accuracy: 3000)
        XCTAssertTrue(try departures(db).isEmpty)
        source.receiveVisit(arrival: date(1000), departure: date(3000), coordinate: coordinate, accuracy: 20)
        XCTAssertEqual(try departures(db).map(\.time), [base + 3000])
    }
    func testDuplicateLatePermutedDeliveryProducesSameEventTimeEvidence() throws {
        let a = try RecapDatabase(path: ":memory:"), b = try RecapDatabase(path: ":memory:")
        let values = [fix(1000), fix(2000, latitude: 40.01), fix(3000, latitude: 40.02)]
        for value in values { try save(value, a) }
        for value in [values[2], values[0], values[1], values[2]] { try save(value, b) }
        XCTAssertEqual(try departures(a), try departures(b))
        XCTAssertEqual(try departures(a).map(\.time), [base + 2000, base + 3000])
    }
    func testSavedPlaceInitialOutsideUnknownAndDuplicateExitDoNotInventTransitions() throws {
        enable()
        let db = try RecapDatabase(path: ":memory:"), source = make(db, BoundaryTestLocationManager())
        let id = UUID(), place = PlaceRule(name: "Home", latitude: 40, longitude: -74, radius: 200)
        source.savedPlace(id, place: place, inside: false, at: date(1000))
        XCTAssertTrue(try departures(db).isEmpty)
        source.savedPlace(id, place: place, inside: true, at: date(2000))
        source.savedPlace(id, place: place, inside: false, at: date(3_000_000))
        source.savedPlace(id, place: place, inside: false, at: date(3_000_000))
        source.savedPlace(id, place: place, inside: false, at: date(3_001_000))
        XCTAssertEqual(try departures(db, from: 2_999_999).map(\.time), [base + 3_000_000], "Long stays retain the prior inside state")
    }
    func testMonitorFansOutEvidenceWithoutReplacingRuleEvents() async throws {
        enable()
        let db = try RecapDatabase(path: ":memory:"), source = make(db, BoundaryTestLocationManager())
        let fake = FakeConditionMonitor(), id = UUID()
        let place = PlaceRule(name: "Library", latitude: 40, longitude: -74, radius: 200)
        fake.places[id.uuidString] = place
        fake.events[id.uuidString] = .init(identifier: id.uuidString, inside: true, date: date(1000))
        let monitor = LocationRulePlaces(authorization: { .init(status: .authorizedAlways, precise: true) },
                                         manageSession: false, factory: { fake })
        var ruleEvents: [Bool] = []
        monitor.onEvent = { _, inside, _ in ruleEvents.append(inside) }
        monitor.onContext = { id, place, inside, date in source.savedPlace(id, place: place, inside: inside, at: date) }
        monitor.watch([id: place]); await monitor.waitUntilWatching()
        fake.continuation.yield(.init(identifier: id.uuidString, inside: nil, date: date(1500)))
        fake.continuation.yield(.init(identifier: id.uuidString, inside: false, date: date(2000)))
        for _ in 0..<100 where ruleEvents.count < 2 { await Task.yield() }
        XCTAssertEqual(ruleEvents, [true, false])
        XCTAssertEqual(try departures(db).map(\.time), [base + 2000])
        fake.continuation.finish()
    }
    func testProspectiveOptInRejectsOldOrFutureEventsAndInvalidFixes() throws {
        enable()
        let db = try RecapDatabase(path: ":memory:"), source = make(db, BoundaryTestLocationManager())
        source.receiveVisit(arrival: date(-1000), departure: date(-1), coordinate: .init(latitude: 40, longitude: -74), accuracy: 20)
        XCTAssertFalse(try BoundaryPlaceEvidence.save(fix(4_000_000), receivedAt: base + 1000, database: db))
        XCTAssertFalse(try BoundaryPlaceEvidence.save(fix(1000, latitude: 100), receivedAt: base + 1000, database: db))
        XCTAssertFalse(try BoundaryPlaceEvidence.save(fix(1000, accuracy: -1), receivedAt: base + 1000, database: db))
        XCTAssertTrue(try departures(db).isEmpty)
    }
    func testBackgroundCapabilityAndPermissionExplanationExist() {
        XCTAssertTrue((Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String])?.contains("location") == true)
        let copy = Bundle.main.object(forInfoDictionaryKey: "NSLocationAlwaysAndWhenInUseUsageDescription") as? String
        XCTAssertTrue(copy?.contains("conversation") == true)
    }
}
