import Foundation
import Combine
import MapKit
import CoreLocation

struct RulePlaceResult: Identifiable, Equatable {
    let id = UUID()
    let name: String
    let latitude: Double
    let longitude: Double
    var coordinate: CLLocationCoordinate2D { CLLocationCoordinate2D(latitude: latitude, longitude: longitude) }
}

@MainActor protocol RulePlaceLookup {
    func search(_ query: String, near: CLLocationCoordinate2D?) async throws -> [RulePlaceResult]
    func currentLocation() async throws -> CLLocationCoordinate2D
    func name(at coordinate: CLLocationCoordinate2D) async -> String?
}

@MainActor struct AppleRulePlaceLookup: RulePlaceLookup {
    /// Searches places and addresses, biased toward `near` when the map has a position. Without a region Apple Maps
    /// searches the whole world and returns little for a name like "Costco". "No match" is an empty list, not an error.
    func search(_ query: String, near: CLLocationCoordinate2D?) async throws -> [RulePlaceResult] {
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = query
        request.resultTypes = [.pointOfInterest, .address]
        if let near, CLLocationCoordinate2DIsValid(near) {
            request.region = MKCoordinateRegion(center: near, latitudinalMeters: 50_000, longitudinalMeters: 50_000)
        }
        let response: MKLocalSearch.Response
        do { response = try await MKLocalSearch(request: request).start() }
        catch let error as MKError where error.code == .placemarkNotFound { return [] }
        return response.mapItems.map { RulePlaceResult(name: $0.name ?? query, latitude: $0.location.coordinate.latitude, longitude: $0.location.coordinate.longitude) }
    }
    func currentLocation() async throws -> CLLocationCoordinate2D { try await PlaceRuleAuthorization.shared.currentLocation().coordinate }
    func name(at coordinate: CLLocationCoordinate2D) async -> String? {
        guard let request = MKReverseGeocodingRequest(location: CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)) else { return nil }
        return try? await request.mapItems.first?.name
    }
}

/// The sheet and its tests use the same selection actions. A coordinate enables Save immediately;
/// reverse geocoding is optional enrichment and can never strand a valid pin behind a disabled checkmark.
@MainActor final class PlaceRuleSelection: ObservableObject {
    @Published var place: PlaceRule
    @Published var query = ""
    @Published private(set) var results: [RulePlaceResult] = []
    @Published private(set) var message: String?
    @Published private(set) var searching = false
    @Published private(set) var locating = false
    @Published private(set) var pinRevision = 0
    @Published private(set) var cameraRegion: MKCoordinateRegion?
    @Published private(set) var cameraRevision = 0
    private var opened = false
    private let lookup: RulePlaceLookup
    private var defaultName: String?
    private var selection = 0
    private var searchRevision = 0
    var canSave: Bool { CLLocationCoordinate2DIsValid(CLLocationCoordinate2D(latitude: place.latitude, longitude: place.longitude)) }
    var center: CLLocationCoordinate2D? { canSave ? CLLocationCoordinate2D(latitude: place.latitude, longitude: place.longitude) : nil }
    init(place: PlaceRule, lookup: RulePlaceLookup? = nil) { self.place = place; self.lookup = lookup ?? AppleRulePlaceLookup() }

    func open(authorized: Bool) async {
        guard !opened else { return }
        opened = true
        if let center { moveCamera(to: center, meters: max(300, place.radius * 2.5)); return }
        guard authorized else { opened = false; return }
        locating = true
        defer { locating = false }
        let revision = selection
        guard let coordinate = try? await lookup.currentLocation(), revision == selection else { return }
        moveCamera(to: coordinate, meters: 300)
    }
    private func moveCamera(to coordinate: CLLocationCoordinate2D, meters: Double) {
        cameraRegion = MKCoordinateRegion(center: coordinate, latitudinalMeters: meters, longitudinalMeters: meters)
        cameraRevision += 1
    }
    func search() async {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { results = []; return }
        searchRevision += 1; let revision = searchRevision; let selected = selection
        searching = true; message = nil
        defer { if revision == searchRevision { searching = false } }
        do {
            let found = try await lookup.search(query, near: center ?? cameraRegion?.center)
            guard revision == searchRevision, selected == selection, query == self.query.trimmingCharacters(in: .whitespacesAndNewlines) else { return }
            results = found.filter { CLLocationCoordinate2DIsValid($0.coordinate) }
            if let first = results.first { select(first, clearResults: false) }
            else { message = "No places found. Try an address or pick a point on the map." }
        } catch {
            guard revision == searchRevision, selected == selection, query == self.query.trimmingCharacters(in: .whitespacesAndNewlines) else { return }
            message = "Search unavailable. Try again or pick a point on the map."
        }
    }
    func select(_ result: RulePlaceResult, clearResults: Bool = true) {
        selection += 1
        set(result.coordinate, name: result.name.isEmpty ? "Selected place" : result.name)
        if clearResults { results = [] }
    }
    func pick(_ coordinate: CLLocationCoordinate2D, fallback: String = "Selected place", cameraMeters: Double = 1500) async {
        guard CLLocationCoordinate2DIsValid(coordinate) else { return }
        selection += 1; let revision = selection
        set(coordinate, name: fallback, cameraMeters: cameraMeters)
        let name = await lookup.name(at: coordinate)
        guard revision == selection, let name, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        set(coordinate, name: name, cameraMeters: cameraMeters)
    }
    func useCurrent() async {
        guard !locating else { return }
        locating = true; message = nil
        selection += 1; let revision = selection
        defer { locating = false }
        do {
            let coordinate = try await lookup.currentLocation()
            guard revision == selection else { return }
            await pick(coordinate, fallback: "Current location", cameraMeters: 200)
        } catch {
            guard revision == selection else { return }
            message = (error as? CLError)?.code == .denied
                ? "Location is off for Recap. Allow location in Settings, or search for a place."
                : "Location unavailable. Try again, search, or pick a point on the map."
        }
    }
    private func set(_ coordinate: CLLocationCoordinate2D, name: String, cameraMeters: Double = 1500) {
        guard CLLocationCoordinate2DIsValid(coordinate) else { return }
        place.latitude = coordinate.latitude; place.longitude = coordinate.longitude
        if place.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || place.name == defaultName {
            place.name = name; defaultName = name
        }
        moveCamera(to: coordinate, meters: cameraMeters)
        pinRevision += 1; message = nil
    }
}
