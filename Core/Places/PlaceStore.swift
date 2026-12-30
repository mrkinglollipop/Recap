import Foundation
import GRDB

/// MAP1: the owner's places, their stops (`place_visit`) and which place each conversation happened at
/// (`conversation.place_id`). Coordinates stay in this database and the encrypted snapshot (R36): only a place's
/// shown name (`displayNameSQL`) reaches an extraction or Ask request, and the stored recap is never touched.
enum PlaceStore {
    static let didChange = Notification.Name("PlaceStore.didChange")
    /// How far back each refresh re-derives stops. Older stops are kept as stored.
    static let window: Int64 = 48 * 3_600_000
    /// The longest an open stop can pull the re-derived window back.
    static let longestStay: Int64 = 14 * 24 * 3_600_000
    /// Observations before the window that still help pair a visit's departure with its arrival.
    static let lookback: Int64 = 12 * 3_600_000
    static let maximumNameAttempts = 3

    static func migrate(_ db: Database) throws {
        try db.execute(sql: """
            ALTER TABLE place ADD COLUMN map_name TEXT;                     -- MAP1: Apple Maps' name for the spot, once; the owner's name wins
            ALTER TABLE place ADD COLUMN map_name_attempts INTEGER NOT NULL DEFAULT 0;
            ALTER TABLE place_visit ADD COLUMN place_id INTEGER REFERENCES place(id);  -- MAP1: the place this stop reuses
            CREATE INDEX place_visit_place ON place_visit(place_id);
            CREATE INDEX conversation_place ON conversation(place_id);
            """)
    }

    // MARK: Stops

    /// Re-derives the recent stops from the place evidence, reuses a place within 150 m (or makes one), and sets
    /// `conversation.place_id` for pendant conversations in that window. Returns whether anything changed.
    @discardableResult
    static func refresh(_ db: Database, now: Int64) throws -> Bool {
        let openSince = try Int64.fetchOne(db, sql: "SELECT MIN(arrival) FROM place_visit WHERE departure IS NULL AND arrival IS NOT NULL") ?? now
        let lower = max(now - longestStay, min(now - window, openSince))
        let observations = try Data.fetchAll(db, sql: """
            SELECT payload FROM boundary_place_observation WHERE time>=? AND time<=? AND kind IN ('fix','visitArrival','visitDeparture') ORDER BY time,id
            """, arguments: [lower - lookback, now]).compactMap { try? JSONDecoder().decode(BoundaryPlaceObservation.self, from: $0) }
        var stops = PlaceStops.derive(observations, now: now).filter { $0.key >= lower }
        // An open stop older than the window is not re-derived, and its arrival may have dropped out of the
        // evidence read here: close it from the newer evidence, or it stays open on every later day.
        // A departure that already closes a stop stored before the window belongs to that stop: re-derived
        // without its arrival, it is not a new departure-only stop.
        let closedEarlier = try Row.fetchAll(db, sql: "SELECT departure,lat,lon FROM place_visit WHERE arrival<? AND departure>=?", arguments: [lower, lower])
        stops.removeAll { stop in
            stop.start == nil && closedEarlier.contains { row in
                (row["departure"] as Int64?) == stop.end && PlaceStops.distance(row["lat"], row["lon"], stop.latitude, stop.longitude) <= PlaceStops.mergeRadius
            }
        }
        var closedOld = false
        for row in try Row.fetchAll(db, sql: "SELECT id,arrival,lat,lon,accuracy FROM place_visit WHERE departure IS NULL AND arrival IS NOT NULL AND arrival<?",
                                    arguments: [lower]) {
            let open = PlaceStop(start: row["arrival"], end: nil, latitude: row["lat"], longitude: row["lon"], accuracy: row["accuracy"])
            if let end = PlaceStops.close(open, stops: &stops, observations: observations) {
                try db.execute(sql: "UPDATE place_visit SET departure=? WHERE id=?", arguments: [end, row["id"] as Int64])
                closedOld = true
            }
        }

        let before = try Row.fetchAll(db, sql: "SELECT arrival,departure,place_id FROM place_visit WHERE COALESCE(arrival,departure)>=? ORDER BY COALESCE(arrival,departure),id", arguments: [lower])
        try db.execute(sql: "DELETE FROM place_visit WHERE COALESCE(arrival,departure)>=?", arguments: [lower])
        var places = try Row.fetchAll(db, sql: "SELECT id,lat,lon FROM place").map { (id: $0["id"] as Int64, latitude: $0["lat"] as Double, longitude: $0["lon"] as Double) }
        var placed: [(start: Int64?, end: Int64?, place: Int64)] = []
        for stop in stops {
            let id: Int64
            if let match = PlaceStops.match(stop, places: places) { id = match }
            else {
                try db.execute(sql: "INSERT INTO place(lat,lon,created_at) VALUES(?,?,?)", arguments: [stop.latitude, stop.longitude, now])
                id = db.lastInsertedRowID
                places.append((id: id, latitude: stop.latitude, longitude: stop.longitude))
            }
            try db.execute(sql: """
                INSERT OR IGNORE INTO place_visit(arrival,departure,lat,lon,accuracy,received_at,evaluated,place_id) VALUES(?,?,?,?,?,?,1,?)
                """, arguments: [stop.start, stop.end, stop.latitude, stop.longitude, stop.accuracy, now, id])
            placed.append((start: stop.start, end: stop.end, place: id))
        }
        var changed = closedOld || before.count != placed.count || zip(before, placed).contains { row, stop in
            (row["arrival"] as Int64?) != stop.start || (row["departure"] as Int64?) != stop.end || (row["place_id"] as Int64?) != stop.place
        }

        // Conversation → place: the stop covering most of its span. Only the place column moves; the recap
        // and its extraction are never re-run (WRITE1).
        let all = try Row.fetchAll(db, sql: "SELECT arrival,departure,place_id FROM place_visit WHERE COALESCE(departure,?)>=? ORDER BY COALESCE(arrival,departure),id",
                                   arguments: [Int64.max, lower - longestStay])
        let spans = all.map { (start: $0["arrival"] as Int64?, end: $0["departure"] as Int64?) }
        let conversations = try Row.fetchAll(db, sql: """
            SELECT id,start_time,end_time,place_id FROM conversation WHERE import_id IS NULL AND state!='merged' AND end_time>=? AND start_time<=?
            """, arguments: [lower, now])
        for conversation in conversations {
            let index = PlaceStops.covering(start: conversation["start_time"], end: conversation["end_time"], stops: spans, now: now)
            let place: Int64? = index.map { all[$0]["place_id"] }
            if place != (conversation["place_id"] as Int64?) {
                try db.execute(sql: "UPDATE conversation SET place_id=? WHERE id=?", arguments: [place, conversation["id"] as Int64])
                changed = true
            }
        }
        return changed
    }

    // MARK: Names

    struct Unnamed: Equatable { let id: Int64; let latitude: Double; let longitude: Double }
    /// Places whose name Apple Maps still has to give, oldest first: never named yet, or named before LOC6 looked
    /// for the business there (so a street address can become "Pizza Place"). The owner's own name always wins.
    static func unnamed(_ db: Database, limit: Int = 8) throws -> [Unnamed] {
        try Row.fetchAll(db, sql: """
            SELECT id,lat,lon FROM place WHERE (name IS NULL OR trim(name)='')
              AND map_name_attempts<? AND (map_name IS NULL OR map_business_checked=0) ORDER BY id LIMIT ?
            """, arguments: [maximumNameAttempts, limit]).map { Unnamed(id: $0["id"], latitude: $0["lat"], longitude: $0["lon"]) }
    }
    /// Caches Apple Maps' name. A nil name counts an attempt, so a spot with no name is not asked forever; a place
    /// that already has a name keeps it.
    static func setMapName(_ db: Database, place: Int64, name: String?) throws {
        let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let trimmed, !trimmed.isEmpty {
            try db.execute(sql: "UPDATE place SET map_name=?,map_business_checked=1 WHERE id=?", arguments: [trimmed, place])
        } else {
            try db.execute(sql: """
                UPDATE place SET map_name_attempts=map_name_attempts+(map_name IS NULL),
                  map_business_checked=(map_name IS NOT NULL OR map_name_attempts+1>=?) WHERE id=?
                """, arguments: [maximumNameAttempts, place])
        }
    }
    /// LOC6: Apple Maps could not be asked (no network, throttled). Counts an attempt and settles nothing, so the
    /// place is asked again later, at most `maximumNameAttempts` times in all.
    static func lookupFailed(_ db: Database, place: Int64) throws {
        try db.execute(sql: "UPDATE place SET map_name_attempts=map_name_attempts+1 WHERE id=?", arguments: [place])
    }
    /// The name the app shows: the owner's, else Apple Maps', else nil.
    static let displayNameSQL = "COALESCE(NULLIF(trim(p.name),''),p.map_name)"

    // MARK: Settings

    struct Saved: Identifiable, Equatable {
        let id: Int64
        let name: String?
        let ownerNamed: Bool
        let visits: Int
        /// Small additions F: where the place is, so its page can find the Place rule that covers it.
        var latitude: Double? = nil
        var longitude: Double? = nil
    }
    /// Every place with at least one stop, most visited first.
    static func saved(_ db: Database) throws -> [Saved] {
        try Row.fetchAll(db, sql: """
            SELECT p.id,\(displayNameSQL) AS shown,NULLIF(trim(p.name),'') IS NOT NULL AS owner_named,COUNT(v.id) AS visits,p.lat,p.lon
            FROM place p LEFT JOIN place_visit v ON v.place_id=p.id GROUP BY p.id HAVING COUNT(v.id)>0
            ORDER BY owner_named DESC,visits DESC,p.id
            """).map { Saved(id: $0["id"], name: $0["shown"], ownerNamed: $0["owner_named"], visits: $0["visits"], latitude: $0["lat"], longitude: $0["lon"]) }
    }
    /// The owner's own name; empty clears it back to Apple Maps' name.
    static func rename(_ db: Database, place: Int64, to name: String) throws {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let before = try String.fetchOne(db, sql: "SELECT \(displayNameSQL) FROM place p WHERE p.id=?", arguments: [place])
        try db.execute(sql: "UPDATE place SET name=? WHERE id=?", arguments: [trimmed.isEmpty ? nil : trimmed, place])
        if let before, let after = try String.fetchOne(db, sql: "SELECT \(displayNameSQL) FROM place p WHERE p.id=?", arguments: [place]) {
            try RoutineFiling.placeRenamed(db, from: before, to: after)
        }
    }
    /// Forgets one place: its stops, its conversations' link, and the raw positions that built its stops or lie
    /// near it, so the next refresh does not make it again.
    static func delete(_ db: Database, place: Int64) throws {
        guard let row = try Row.fetchOne(db, sql: "SELECT lat,lon FROM place WHERE id=?", arguments: [place]) else { return }
        let latitude: Double = row["lat"], longitude: Double = row["lon"]
        // Each stop's own span. An open stop runs to the next stop (of any place), or on.
        let spans = try Row.fetchAll(db, sql: """
            SELECT COALESCE(v.arrival,v.departure) AS start,v.departure,
              (SELECT MIN(COALESCE(n.arrival,n.departure)) FROM place_visit n WHERE COALESCE(n.arrival,n.departure)>COALESCE(v.arrival,v.departure)) AS next
            FROM place_visit v WHERE v.place_id=? AND COALESCE(v.arrival,v.departure) IS NOT NULL
            """, arguments: [place]).map { span -> (from: Int64, to: Int64?) in
                (from: span["start"], to: (span["departure"] as Int64?) ?? (span["next"] as Int64?))
            }
        // A fix run ends at the first fix somewhere else, which belongs to the next stop, so evidence counts up to
        // a stop's end but not at it; only the stop's own departure report is at its end.
        func built(_ value: BoundaryPlaceObservation) -> Bool {
            spans.contains { span in
                guard value.time >= span.from else { return false }
                guard let to = span.to else { return true }
                return value.time < to || (value.time == to && value.kind == .visitDeparture)
            }
        }
        var forgotten: [String] = []
        for evidence in try Row.fetchAll(db, sql: "SELECT id,payload FROM boundary_place_observation WHERE kind IN ('fix','visitArrival','visitDeparture')") {
            guard let value = try? JSONDecoder().decode(BoundaryPlaceObservation.self, from: evidence["payload"] as Data) else { continue }
            if built(value) || PlaceStops.distance(latitude, longitude, value.latitude, value.longitude) <= PlaceStops.mergeRadius {
                forgotten.append(evidence["id"])
            }
        }
        for id in forgotten { try db.execute(sql: "DELETE FROM boundary_place_observation WHERE id=?", arguments: [id]) }
        try db.execute(sql: "UPDATE conversation SET place_id=NULL WHERE place_id=?", arguments: [place])
        try db.execute(sql: "DELETE FROM place_visit WHERE place_id=?", arguments: [place])
        try db.execute(sql: "DELETE FROM place WHERE id=?", arguments: [place])
    }
    /// Forget All Places: every place, stop, fix and raw position. Saved recording-rule places live elsewhere.
    static func forgetAll(_ db: Database) throws {
        try db.execute(sql: """
            UPDATE conversation SET place_id=NULL WHERE place_id IS NOT NULL;
            DELETE FROM place_visit; DELETE FROM place_fix; DELETE FROM place;
            DELETE FROM boundary_place_observation WHERE kind IN ('fix','visitArrival','visitDeparture');
            """)
    }

    // MARK: Day page

    struct Voice: Equatable { let personID: Int64; let isSelf: Bool; let milliseconds: Int64 }
    struct DayStop: Identifiable, Equatable {
        /// The `place_visit` row.
        let id: Int64
        /// The pin: places numbered by first arrival that day, so a repeat visit shares its pin.
        let number: Int
        let placeID: Int64
        let name: String?
        let latitude: Double
        let longitude: Double
        let start: Int64?
        let end: Int64?
        let conversationIDs: [Int64]
        let voices: [Voice]
        /// LOC5: every stay at this place that day, in order. One stay per stop from `day`; `byPlace` gathers them.
        var stays: [Stay] = []
    }
    struct Stay: Equatable { let start: Int64?; let end: Int64? }
    struct Pin: Identifiable, Equatable {
        var id: Int { number }
        let number: Int
        let placeID: Int64
        let latitude: Double
        let longitude: Double
    }

    /// LOC4: when a stop began, in SQL over `place_visit v`. A stop iOS reported only the departure of ran from the
    /// stop before it, else for as long as one stay can last (`longestStay`), as `PlaceStops.arrival` reads it.
    static let inferredArrivalSQL = """
        COALESCE(v.arrival,(SELECT MAX(COALESCE(n.departure,n.arrival)) FROM place_visit n
          WHERE n.id!=v.id AND COALESCE(n.departure,n.arrival)<v.departure),v.departure-\(longestStay))
        """

    /// The day's stops in arrival order, each with the counted conversations it covers.
    static func day(_ db: Database, day: String, now: Int64, timeZone: TimeZone = .current) throws -> [DayStop] {
        guard let bounds = DayLine.dayBounds(day, timeZone: timeZone) else { return [] }
        let rows = try Row.fetchAll(db, sql: """
            SELECT v.id,v.arrival,v.departure,v.place_id,p.lat,p.lon,\(displayNameSQL) AS shown FROM place_visit v JOIN place p ON p.id=v.place_id
            WHERE \(inferredArrivalSQL)<? AND COALESCE(v.departure,?)>=? ORDER BY COALESCE(v.arrival,v.departure),v.id
            """, arguments: [bounds.upperBound, max(now, bounds.lowerBound), bounds.lowerBound])
        guard !rows.isEmpty else { return [] }
        let conversations = try Row.fetchAll(db, sql: """
            SELECT c.id,c.start_time,c.end_time,c.place_id FROM conversation c
            WHERE \(DayLine.countedConversation) AND c.place_id IS NOT NULL AND c.start_time>=? AND c.start_time<? ORDER BY c.start_time,c.id
            """, arguments: [bounds.lowerBound, bounds.upperBound])
        var byStop: [Int64: [Int64]] = [:]
        for conversation in conversations {
            let place: Int64 = conversation["place_id"]
            let candidates = rows.filter { ($0["place_id"] as Int64) == place }
            let spans = candidates.map { (start: $0["arrival"] as Int64?, end: $0["departure"] as Int64?) }
            let start: Int64 = conversation["start_time"], end: Int64 = conversation["end_time"]
            let index = PlaceStops.covering(start: start, end: end, stops: spans, now: now)
                ?? Self.nearest(start: start, spans: spans)
            if let index { byStop[candidates[index]["id"], default: []].append(conversation["id"]) }
        }
        var numbers: [Int64: Int] = [:]
        return try rows.map { row in
            let place: Int64 = row["place_id"]
            let number = numbers[place] ?? (numbers.count + 1)
            numbers[place] = number
            let ids = byStop[row["id"], default: []]
            return DayStop(id: row["id"], number: number, placeID: place, name: row["shown"], latitude: row["lat"], longitude: row["lon"],
                           start: row["arrival"], end: row["departure"], conversationIDs: ids, voices: try voices(db, conversations: ids),
                           stays: [Stay(start: row["arrival"], end: row["departure"])])
        }
    }
    /// LOC5: the Places list shows each place once, in first-arrival order (its pin number), with every stay and
    /// every conversation there: Home before and after a quick stop elsewhere is one Home row.
    static func byPlace(_ stops: [DayStop]) -> [DayStop] {
        var order: [Int64] = []
        var grouped: [Int64: [DayStop]] = [:]
        for stop in stops {
            if grouped[stop.placeID] == nil { order.append(stop.placeID) }
            grouped[stop.placeID, default: []].append(stop)
        }
        return order.compactMap { place in
            guard let rows = grouped[place], let first = rows.first, let last = rows.last else { return nil }
            guard rows.count > 1 else { return first }
            var spoken: [Int64: (isSelf: Bool, milliseconds: Int64)] = [:]
            for voice in rows.flatMap(\.voices) {
                spoken[voice.personID] = (voice.isSelf, (spoken[voice.personID]?.milliseconds ?? 0) + voice.milliseconds)
            }
            let voices = spoken.map { Voice(personID: $0.key, isSelf: $0.value.isSelf, milliseconds: $0.value.milliseconds) }
                .sorted { ($0.milliseconds, $1.personID) > ($1.milliseconds, $0.personID) }
            return DayStop(id: first.id, number: first.number, placeID: place, name: first.name, latitude: first.latitude, longitude: first.longitude,
                           start: first.start, end: last.end, conversationIDs: rows.flatMap(\.conversationIDs), voices: voices,
                           stays: rows.flatMap(\.stays))
        }
    }
    /// The candidate stop whose start is closest to the conversation's, so a conversation at a place always lands on one of its rows.
    private static func nearest(start: Int64, spans: [(start: Int64?, end: Int64?)]) -> Int? {
        spans.indices.min { abs((spans[$0].start ?? spans[$0].end ?? 0) - start) < abs((spans[$1].start ?? spans[$1].end ?? 0) - start) }
    }
    /// The day's pins: one per place, in first-arrival order.
    static func pins(_ stops: [DayStop]) -> [Pin] {
        var seen = Set<Int64>()
        return stops.compactMap { stop in
            guard seen.insert(stop.placeID).inserted else { return nil }
            return Pin(number: stop.number, placeID: stop.placeID, latitude: stop.latitude, longitude: stop.longitude)
        }
    }
    /// Who spoke, and for how long, across a stop's pendant conversations: the row's voice line.
    static func voices(_ db: Database, conversations: [Int64]) throws -> [Voice] {
        guard !conversations.isEmpty else { return [] }
        var totals: [Int64: (isSelf: Bool, milliseconds: Int64)] = [:]
        for id in conversations {
            let rows = try Row.fetchAll(db, sql: """
                SELECT st.person_id,p.is_self,SUM(st.end_time-st.start_time) AS spoken FROM conversation c
                JOIN speaker_turn st ON st.start_time>=c.start_time AND st.start_time<c.end_time
                JOIN segment seg ON seg.id=st.segment_id AND seg.import_id IS NULL
                JOIN person p ON p.id=st.person_id
                WHERE c.id=? AND st.suppressed_profile_id IS NULL GROUP BY st.person_id
                """, arguments: [id])
            for row in rows {
                let person: Int64 = row["person_id"]
                let spoken = (row["spoken"] as Int64?) ?? 0
                let isSelf: Bool = row["is_self"]
                let earlier = totals[person]?.milliseconds ?? 0
                totals[person] = (isSelf: isSelf, milliseconds: earlier + max(0, spoken))
            }
        }
        return totals.map { Voice(personID: $0.key, isSelf: $0.value.isSelf, milliseconds: $0.value.milliseconds) }
            .filter { $0.milliseconds > 0 }
            .sorted { ($0.milliseconds, $1.personID) > ($1.milliseconds, $0.personID) }
    }

    // MARK: Recap page

    struct ConversationPlace: Equatable {
        let placeID: Int64
        let name: String?
        let latitude: Double
        let longitude: Double
        let start: Int64?
        let end: Int64?
    }
    /// The one place a conversation happened at, with the stop that covers it; nil when Recap doesn't know.
    static func conversation(_ db: Database, id: Int64, now: Int64) throws -> ConversationPlace? {
        guard let row = try Row.fetchOne(db, sql: """
            SELECT c.start_time,c.end_time,p.id,p.lat,p.lon,\(displayNameSQL) AS shown FROM conversation c JOIN place p ON p.id=c.place_id WHERE c.id=?
            """, arguments: [id]) else { return nil }
        let place: Int64 = row["id"]
        let visits = try Row.fetchAll(db, sql: "SELECT arrival,departure FROM place_visit WHERE place_id=? ORDER BY COALESCE(arrival,departure),id", arguments: [place])
        let spans = visits.map { (start: $0["arrival"] as Int64?, end: $0["departure"] as Int64?) }
        let start: Int64 = row["start_time"], end: Int64 = row["end_time"]
        let index = PlaceStops.covering(start: start, end: end, stops: spans, now: now) ?? nearest(start: start, spans: spans)
        return ConversationPlace(placeID: place, name: row["shown"], latitude: row["lat"], longitude: row["lon"],
                                 start: index.flatMap { spans[$0].start }, end: index.flatMap { spans[$0].end })
    }

    /// CTX2: the shortest stay that can place part of a conversation.
    static let partialStay: Int64 = 10 * 60_000
    /// CTX2: a conversation no stop covers most of (a drive, then an appointment) still shows the one stored stop it
    /// spent at least ten minutes at, so the recap can put the map by that part. Nothing when it spent that long at
    /// no stop or at more than one: Recap never guesses. Only stored stops count; nothing is looked up.
    static func partialVisit(_ db: Database, id: Int64, now: Int64) throws -> ConversationPlace? {
        guard let conversation = try Row.fetchOne(db, sql: """
            SELECT start_time,end_time FROM conversation WHERE id=? AND import_id IS NULL AND place_id IS NULL AND state!='merged'
            """, arguments: [id]) else { return nil }
        let start: Int64 = conversation["start_time"], end: Int64 = conversation["end_time"]
        let rows = try Row.fetchAll(db, sql: """
            SELECT v.arrival,v.departure,\(inferredArrivalSQL) AS since,p.id,p.lat,p.lon,\(displayNameSQL) AS shown
            FROM place_visit v JOIN place p ON p.id=v.place_id
            WHERE \(inferredArrivalSQL)<? AND COALESCE(v.departure,?)>? ORDER BY COALESCE(v.arrival,v.departure),v.id
            """, arguments: [end, max(now, end), start])
        let stays = rows.filter { row in
            let departure: Int64? = row["departure"]
            // LOC4: a stop with no reported arrival counts only from the stop before it.
            let from: Int64 = row["since"], to = departure ?? max(now, end)
            return min(end, to) - max(start, from) >= partialStay
        }
        guard stays.count == 1, let row = stays.first else { return nil }
        return ConversationPlace(placeID: row["id"], name: row["shown"], latitude: row["lat"], longitude: row["lon"],
                                 start: row["arrival"], end: row["departure"])
    }
}

extension PlaceStore.ConversationPlace {
    /// CTX2: the stop's own time; an arrival or departure iOS did not report leaves that side open.
    var stay: ClosedRange<Int64> {
        let from = start ?? .min
        return from...max(from, end ?? .max)
    }
}
