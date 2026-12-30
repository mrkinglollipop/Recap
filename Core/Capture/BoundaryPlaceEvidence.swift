import Foundation
import CoreLocation
import GRDB

/// Local capture context only. Times are Core Location event times in recording wall-clock ms,
/// never packet/download times. This store deliberately does not write R36 place_fix or group audio.
struct BoundaryPlaceObservation: Codable, Equatable {
    enum Kind: String, Codable { case fix, visitArrival, visitDeparture, savedPlaceState }
    let kind: Kind
    let time: Int64
    let latitude: Double
    let longitude: Double
    let accuracy: Double
    var reducedAccuracy = false
    var placeID: String? = nil
    var inside: Bool? = nil

    var id: String {
        "\(kind.rawValue):\(time):\(latitude):\(longitude):\(placeID ?? ""):\(inside.map(String.init) ?? "")"
    }
    var valid: Bool {
        time > 0 && accuracy.isFinite && accuracy >= 0 &&
        CLLocationCoordinate2DIsValid(.init(latitude: latitude, longitude: longitude))
    }
}

struct BoundaryPlaceDeparture: Equatable {
    enum Reason: String { case significantChange, visitDeparture, savedPlaceExit }
    let id: String
    let time: Int64
    let reason: Reason
}

enum BoundaryPlaceEvidence {
    static let didChange = Notification.Name("BoundaryPlaceEvidence.didChange")
    static func migrate(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE boundary_place_observation (
              id TEXT PRIMARY KEY NOT NULL, time INTEGER NOT NULL, received_at INTEGER NOT NULL, payload BLOB NOT NULL,
              source TEXT, kind TEXT NOT NULL);
            CREATE INDEX boundary_place_time ON boundary_place_observation(time);
            CREATE INDEX boundary_place_source_time ON boundary_place_observation(source,time);
            """)
    }
    @discardableResult static func save(_ value: BoundaryPlaceObservation, receivedAt: Int64, database: RecapDatabase) throws -> Bool {
        guard value.valid, value.time <= receivedAt else { return false }
        let data = try JSONEncoder().encode(value)
        let changed = try database.queue.write { db in
            try db.execute(sql: "INSERT OR IGNORE INTO boundary_place_observation VALUES(?,?,?,?,?,?)",
                           arguments: [value.id, value.time, receivedAt, data, value.placeID, value.kind.rawValue])
            return db.changesCount > 0
        }
        if changed { NotificationCenter.default.post(name: didChange, object: nil, userInfo: ["time": value.time]) }
        return changed
    }
    static func observations(database: RecapDatabase, from: Int64, through: Int64) throws -> [BoundaryPlaceObservation] {
        try database.queue.read { db in
            try Data.fetchAll(db, sql: "SELECT payload FROM boundary_place_observation WHERE time>=? AND time<=? ORDER BY time,id",
                              arguments: [from, through]).map { try JSONDecoder().decode(BoundaryPlaceObservation.self, from: $0) }
        }
    }
    /// A bounded event-time read is stable under duplicate and permuted late delivery. Motion and
    /// place remain one departure family; the fusion slice must corroborate interaction separately.
    static func departures(database: RecapDatabase, from: Int64, through: Int64) throws -> [BoundaryPlaceDeparture] {
        try database.queue.read { db in try departures(db, from: from, through: through) }
    }
    /// The same read inside a caller's transaction (BNDS6's builder drain).
    static func departures(_ db: Database, from: Int64, through: Int64) throws -> [BoundaryPlaceDeparture] {
        let lower = max(0, from - 600_000)
        // A saved-place stay can last hours: retain its last state before this bounded window.
        let values = try Data.fetchAll(db, sql: """
                SELECT payload FROM boundary_place_observation WHERE (time>=? AND time<=?) OR id IN (
                  SELECT id FROM (
                    SELECT id,row_number() OVER (PARTITION BY source ORDER BY time DESC,id DESC) AS n
                    FROM boundary_place_observation WHERE kind='savedPlaceState' AND time<?)
                  WHERE n=1) ORDER BY time,id
                """, arguments: [lower, through, lower]).map { try JSONDecoder().decode(BoundaryPlaceObservation.self, from: $0) }
        var previousFix: BoundaryPlaceObservation?
        var places: [String: BoundaryPlaceObservation] = [:]
        var result: [BoundaryPlaceDeparture] = []
        for value in values {
            var reason: BoundaryPlaceDeparture.Reason?
            switch value.kind {
            case .fix:
                if let prior = previousFix, value.time > prior.time, value.time - prior.time <= 600_000 {
                    let a = CLLocation(latitude: prior.latitude, longitude: prior.longitude)
                    let b = CLLocation(latitude: value.latitude, longitude: value.longitude)
                    // Distance must clear BOTH uncertainty circles plus R36's 150 m. Drift and
                    // approximate location are unknown unless their bounds still prove movement.
                    if a.distance(from: b) - prior.accuracy - value.accuracy > 150 { reason = .significantChange }
                }
                previousFix = value
            case .visitDeparture:
                // A coarse visit with kilometre-scale uncertainty cannot place a credible edge.
                if value.accuracy <= 150 { reason = .visitDeparture }
            case .visitArrival: break
            case .savedPlaceState:
                if let id = value.placeID {
                    if let prior = places[id], value.inside == false, prior.inside == true,
                       prior.latitude == value.latitude, prior.longitude == value.longitude,
                       prior.accuracy == value.accuracy { reason = .savedPlaceExit }
                    places[id] = value
                }
            }
            if let reason, value.time >= from {
                result.append(.init(id: value.id, time: value.time, reason: reason))
            }
        }
        return result
    }
    static func milliseconds(_ date: Date) -> Int64 { Int64((date.timeIntervalSince1970 * 1000).rounded()) }
}
