import Foundation
import MapKit
import CoreLocation

/// LOC6: what Apple Maps said about a spot. `failed` (no network, throttled) is not an answer: the place is asked
/// again later, a bounded number of times, rather than settled on a street address.
enum PlaceNameAnswer: Equatable, Sendable { case found(String), none, failed }

/// LOC6: a business Apple Maps lists near a stop.
struct PlaceBusiness: Identifiable, Equatable {
    var id: String { "\(name)|\(latitude)|\(longitude)" }
    let name: String
    let latitude: Double
    let longitude: Double
    /// Metres from the stop.
    let distance: Double
}

/// LOC6: names a stop after the business there through Apple Maps (no Claude, no cost). Only the stop's coordinate
/// goes to Apple, as with the street-address names before (R36).
@MainActor enum PlaceBusinessLookup {
    /// A business this close to a stop is taken as where the owner was. Farther ones are only offered in Change Place.
    static let nameRadius: CLLocationDistance = 60
    /// How far Change Place looks for businesses to offer.
    static let offerRadius: CLLocationDistance = 250
    /// Points of interest that are never where someone "was".
    static let excluded: [MKPointOfInterestCategory] = [.parking, .atm, .evCharger, .restroom, .publicTransport]

    /// The name a new place shows: the nearest business within `nameRadius`, else Apple Maps' street address.
    /// Nil defers the lookup without using an attempt if privacy or foreground permission changes.
    static func name(latitude: Double, longitude: Double, canContinue: () -> Bool) async -> PlaceNameAnswer? {
        guard let nearby = await businesses(latitude: latitude, longitude: longitude, radius: nameRadius) else { return .failed }
        if let business = nearby.first { return .found(business.name) }
        guard canContinue() else { return nil }
        guard let request = MKReverseGeocodingRequest(location: CLLocation(latitude: latitude, longitude: longitude)) else { return PlaceNameAnswer.none }
        do {
            let name = try await request.mapItems.first?.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return name.isEmpty ? PlaceNameAnswer.none : .found(name)
        } catch { return .failed }
    }

    /// Businesses near a stop, nearest first; nil when Apple Maps could not be asked.
    static func businesses(latitude: Double, longitude: Double, radius: CLLocationDistance = offerRadius) async -> [PlaceBusiness]? {
        let center = CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
        let request = MKLocalPointsOfInterestRequest(center: center, radius: radius)
        request.pointOfInterestFilter = MKPointOfInterestFilter(excluding: excluded)
        do {
            let items = try await MKLocalSearch(request: request).start().mapItems
            return ranked(items, latitude: latitude, longitude: longitude, radius: radius)
        } catch let error as MKError where error.code == .placemarkNotFound {
            return []
        } catch { return nil }
    }

    /// Businesses matching what the owner typed, near the stop first.
    static func search(_ query: String, latitude: Double, longitude: Double) async -> [PlaceBusiness] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = trimmed
        request.resultTypes = .pointOfInterest
        request.region = MKCoordinateRegion(center: CLLocationCoordinate2D(latitude: latitude, longitude: longitude), latitudinalMeters: 5_000, longitudinalMeters: 5_000)
        guard let items = try? await MKLocalSearch(request: request).start().mapItems else { return [] }
        return ranked(items, latitude: latitude, longitude: longitude, radius: .greatestFiniteMagnitude)
    }

    private static func ranked(_ items: [MKMapItem], latitude: Double, longitude: Double, radius: CLLocationDistance) -> [PlaceBusiness] {
        var seen = Set<String>()
        return items.compactMap { item -> PlaceBusiness? in
            guard let name = item.name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { return nil }
            let coordinate = item.location.coordinate
            let distance = PlaceStops.distance(latitude, longitude, coordinate.latitude, coordinate.longitude)
            guard distance <= radius else { return nil }
            return PlaceBusiness(name: name, latitude: coordinate.latitude, longitude: coordinate.longitude, distance: distance)
        }
        .sorted { ($0.distance, $0.name) < ($1.distance, $1.name) }
        .filter { seen.insert($0.name.lowercased()).inserted }
    }
}
