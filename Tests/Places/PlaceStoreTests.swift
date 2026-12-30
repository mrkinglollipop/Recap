import XCTest
import GRDB
@testable import Recap

/// MAP1: stops from the low-power place evidence, one place per spot, and the conversation each stop covers.
final class PlaceStoreTests: XCTestCase {
    private let base: Int64 = 1_800_000_000_000 // 2027-01-15 08:00 UTC
    private let minute: Int64 = 60_000
    private let utc = TimeZone(identifier: "UTC")!
    private let home = 40.0, library = 40.01, cafe = 40.02

    private func at(_ minutes: Int64) -> Int64 { base + minutes * minute }
    private func save(_ kind: BoundaryPlaceObservation.Kind, _ minutes: Int64, _ latitude: Double, accuracy: Double = 20, _ db: RecapDatabase) throws {
        let value = BoundaryPlaceObservation(kind: kind, time: at(minutes), latitude: latitude, longitude: -74, accuracy: accuracy)
        try BoundaryPlaceEvidence.save(value, receivedAt: max(at(10_000), at(minutes)), database: db)
    }
    private func conversation(_ from: Int64, _ to: Int64, importID: Int64? = nil, _ db: RecapDatabase) throws -> Int64 {
        try db.queue.write { db in
            if let importID {
                try db.execute(sql: "INSERT INTO outside_import(id,uid,kind,door,recorded_at,time_source,state,created_at) VALUES(?,?,'audio','picker',0,'owner','ready',0)", arguments: [importID, "import-\(importID)"])
            }
            try db.execute(sql: "INSERT INTO conversation(start_time,end_time,day,state,import_id) VALUES(?,?,'2027-01-15','closed',?)",
                           arguments: [at(from), at(to), importID])
            return db.lastInsertedRowID
        }
    }
    private func place(of id: Int64, _ db: RecapDatabase) throws -> Int64? {
        try db.queue.read { try Int64.fetchOne($0, sql: "SELECT place_id FROM conversation WHERE id=?", arguments: [id]) }
    }
    /// A stay at Home, one at the library, then another at Home.
    private func day(_ db: RecapDatabase) throws {
        try save(.visitArrival, 0, home, db); try save(.visitDeparture, 90, home, db)
        try save(.visitArrival, 115, library, db); try save(.visitDeparture, 280, library, db)
        try save(.visitArrival, 600, home + 0.0005, db)
    }

    func testRepeatVisitWithinMergeRadiusReusesItsPlaceAndPin() throws {
        let db = try RecapDatabase(path: ":memory:")
        try day(db)
        XCTAssertTrue(try db.queue.write { try PlaceStore.refresh($0, now: self.at(700)) })
        let stops = try db.queue.read { try PlaceStore.day($0, day: "2027-01-15", now: self.at(700), timeZone: self.utc) }
        XCTAssertEqual(stops.count, 3, "the evening at Home is its own stop")
        guard stops.count == 3 else { return }
        XCTAssertEqual(stops.first?.placeID, stops.last?.placeID, "55 m from the morning's Home is the same place")
        XCTAssertNotEqual(stops.first?.placeID, stops[1].placeID)
        XCTAssertEqual(stops.map(\.number), [1, 2, 1], "the repeat visit shares pin 1")
        XCTAssertEqual(PlaceStore.pins(stops).count, 2)
        XCTAssertNil(stops.last?.end, "still there")
        XCTAssertEqual(try db.queue.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM place") }, 2)
        // A second refresh over the same evidence changes nothing.
        XCTAssertFalse(try db.queue.write { try PlaceStore.refresh($0, now: self.at(700)) })
    }

    func testSpotsFartherThanTheMergeRadiusAreDifferentPlaces() throws {
        let db = try RecapDatabase(path: ":memory:")
        try save(.visitArrival, 0, home, db); try save(.visitDeparture, 60, home, db)
        // About 220 m north: another place.
        try save(.visitArrival, 80, home + 0.002, db); try save(.visitDeparture, 140, home + 0.002, db)
        try db.queue.write { _ = try PlaceStore.refresh($0, now: self.at(200)) }
        let stops = try db.queue.read { try PlaceStore.day($0, day: "2027-01-15", now: self.at(200), timeZone: self.utc) }
        XCTAssertEqual(Set(stops.map(\.placeID)).count, 2)
    }

    func testFixesFillInWhereNoVisitWasReportedAndPassingThroughIsNotAStop() throws {
        let db = try RecapDatabase(path: ":memory:")
        try save(.fix, 300, cafe, db); try save(.fix, 305, cafe + 0.0004, db)
        try save(.fix, 350, cafe + 0.03, db) // left after 50 minutes
        try save(.fix, 352, cafe + 0.04, db) // two minutes: driving past
        try save(.visitArrival, 360, home, db)
        try db.queue.write { _ = try PlaceStore.refresh($0, now: self.at(400)) }
        let stops = try db.queue.read { try PlaceStore.day($0, day: "2027-01-15", now: self.at(400), timeZone: self.utc) }
        XCTAssertEqual(stops.count, 2, "the café from fixes, then Home; the minutes driving past are not stops")
        XCTAssertEqual(stops.first?.start, at(300))
        XCTAssertEqual(stops.first?.end, at(350))
        XCTAssertFalse(stops.contains { $0.start == at(352) })
    }

    func testConversationTakesTheStopCoveringMostOfItsSpanAndTheRecapIsNotRewritten() throws {
        let db = try RecapDatabase(path: ":memory:")
        try day(db)
        let atLibrary = try conversation(120, 200, db)
        let mostlyLibrary = try conversation(100, 160, db) // 15 min travelling, 45 at the library
        let travelling = try conversation(85, 125, db)     // 5 at Home, 10 at the library: neither covers most
        let evening = try conversation(650, 660, db)
        let imported = try conversation(120, 200, importID: 7, db)
        let counts = "SELECT (SELECT COUNT(*) FROM job),(SELECT COUNT(*) FROM run),(SELECT COUNT(*) FROM summary)"
        let before = try db.queue.read { try Row.fetchOne($0, sql: counts) }
        try db.queue.write { _ = try PlaceStore.refresh($0, now: self.at(700)) }
        let stops = try db.queue.read { try PlaceStore.day($0, day: "2027-01-15", now: self.at(700), timeZone: self.utc) }
        XCTAssertEqual(stops.count, 3)
        guard stops.count == 3 else { return }
        XCTAssertEqual(try place(of: atLibrary, db), stops[1].placeID)
        XCTAssertEqual(try place(of: mostlyLibrary, db), stops[1].placeID)
        XCTAssertNil(try place(of: travelling, db))
        XCTAssertEqual(try place(of: evening, db), stops[0].placeID, "the evening at Home is Home")
        XCTAssertNil(try place(of: imported, db), "imports never get a place")
        XCTAssertEqual(stops[1].conversationIDs.sorted(), [atLibrary, mostlyLibrary].sorted())
        XCTAssertEqual(stops[2].conversationIDs, [evening], "the evening's conversation lands on the evening row, not the morning's")
        // WRITE1: only the place column moved; no extraction is queued or run.
        let after = try db.queue.read { try Row.fetchOne($0, sql: counts) }
        XCTAssertEqual(after, before)
        let place = try db.queue.read { try PlaceStore.conversation($0, id: atLibrary, now: self.at(700)) }
        XCTAssertEqual(place?.start, at(115))
        XCTAssertEqual(place?.end, at(280))
    }

    /// LOC4: if Places is enabled during a stay, only the departure may be recorded. The conversation still
    /// belongs to that stay, and a later stay at the same place still gets its own row.
    func testAStopWithOnlyItsDepartureStillHoldsTheConversationsBeforeIt() throws {
        let db = try RecapDatabase(path: ":memory:")
        try save(.visitDeparture, 200, home, db)
        try save(.visitArrival, 205, cafe, db); try save(.visitDeparture, 212, cafe, db)
        try save(.visitArrival, 216, home + 0.0005, db)
        let afternoon = try conversation(0, 213, db)     // 200 of 213 min at Home, then a drive
        let evening = try conversation(220, 300, db)
        try db.queue.write { _ = try PlaceStore.refresh($0, now: self.at(300)) }
        let stops = try db.queue.read { try PlaceStore.day($0, day: "2027-01-15", now: self.at(300), timeZone: self.utc) }
        XCTAssertEqual(stops.map(\.number), [1, 2, 1])
        guard stops.count == 3 else { return }
        XCTAssertEqual(try place(of: afternoon, db), stops[0].placeID)
        XCTAssertEqual(stops[0].conversationIDs, [afternoon], "the Home row \"until\" its departure holds the afternoon")
        XCTAssertEqual(stops[2].conversationIDs, [evening])

        // LOC5: Places shows Home once with both stays and all its conversations, then the other stop.
        // The day line counts that stop even without a conversation there.
        let rows = PlaceStore.byPlace(stops)
        XCTAssertEqual(rows.map(\.number), [1, 2])
        XCTAssertEqual(rows.first?.conversationIDs, [afternoon, evening])
        XCTAssertEqual(rows.first?.stays, [PlaceStore.Stay(start: nil, end: at(200)), PlaceStore.Stay(start: at(216), end: nil)])
        XCTAssertEqual(rows.last?.stays, [PlaceStore.Stay(start: at(205), end: at(212))])
        try db.queue.write { db in
            try db.execute(sql: "UPDATE place SET name='Home' WHERE id=?", arguments: [stops[0].placeID])
            try db.execute(sql: "UPDATE place SET map_name='Pizza Place' WHERE id=?", arguments: [stops[1].placeID])
        }
        XCTAssertEqual(try db.queue.read { try DayLine.counts($0, day: "2027-01-15", timeZone: self.utc) }.places, 2)
    }

    /// LOC4: a Home departure the next morning, with no arrival, still shows on the evening before, with its conversation;
    /// a departure-only stop right after another stop counts only from that stop's departure.
    func testAnOvernightDepartureOnlyStopShowsOnTheDayBeforeAndPartialVisitsAreBounded() throws {
        let db = try RecapDatabase(path: ":memory:")
        try save(.visitDeparture, 24 * 60, home, db)
        let evening = try conversation(600, 700, db)
        try db.queue.write { _ = try PlaceStore.refresh($0, now: self.at(24 * 60 + 10)) }
        let stops = try db.queue.read { try PlaceStore.day($0, day: "2027-01-15", now: self.at(24 * 60 + 10), timeZone: self.utc) }
        XCTAssertEqual(stops.count, 1)
        XCTAssertEqual(stops.first?.conversationIDs, [evening])

        let other = try RecapDatabase(path: ":memory:")
        try save(.visitArrival, 0, library, other); try save(.visitDeparture, 60, library, other)
        try save(.visitDeparture, 65, cafe, other)
        let drive = try conversation(55, 100, other)
        try other.queue.write { _ = try PlaceStore.refresh($0, now: self.at(200)) }
        XCTAssertNil(try place(of: drive, other))
        XCTAssertNil(try other.queue.read { try PlaceStore.partialVisit($0, id: drive, now: self.at(200)) }, "at most 5 minutes at the cafe")
    }

    /// LOC4: iOS may report a stop twice with the same arrival, once coarsely on the road and once more precisely.
    /// The coarse report folds into the stop, which keeps its place.
    func testOverlappingReportsOfOneStopAreOneStop() throws {
        let db = try RecapDatabase(path: ":memory:")
        try save(.visitArrival, 100, library, accuracy: 120, db); try save(.visitArrival, 100, cafe, db)
        try save(.visitDeparture, 105, library, accuracy: 120, db); try save(.visitDeparture, 107, cafe, db)
        try db.queue.write { _ = try PlaceStore.refresh($0, now: self.at(200)) }
        let stops = try db.queue.read { try PlaceStore.day($0, day: "2027-01-15", now: self.at(200), timeZone: self.utc) }
        XCTAssertEqual(stops.count, 1)
        XCTAssertEqual(stops.first?.latitude, cafe)
        XCTAssertEqual(stops.first?.start, at(100)); XCTAssertEqual(stops.first?.end, at(107))
    }

    /// CTX2: a conversation spans a stop and a drive. No stop covers most of it, so show the time at a
    /// stop only when exactly one stop holds at least ten minutes of it.
    func testPartialVisitNeedsExactlyOneStopOfTenMinutes() throws {
        let db = try RecapDatabase(path: ":memory:")
        try day(db)
        let driveThenLibraryEnd = try conversation(260, 400, db)  // 20 min at the library, then away
        let homeThenLibrary = try conversation(60, 140, db)       // 30 min at Home, 25 at the library
        let briefly = try conversation(275, 400, db)              // 5 min at the library
        let atLibrary = try conversation(120, 200, db)            // the library covers it: the header row
        try db.queue.write { _ = try PlaceStore.refresh($0, now: self.at(700)) }
        let library = try db.queue.read { try PlaceStore.conversation($0, id: atLibrary, now: self.at(700)) }
        let partial = try db.queue.read { try PlaceStore.partialVisit($0, id: driveThenLibraryEnd, now: self.at(700)) }
        XCTAssertNil(try place(of: driveThenLibraryEnd, db), "no stop covers most of it")
        XCTAssertEqual(partial?.placeID, library?.placeID)
        XCTAssertEqual(partial?.start, at(115))
        XCTAssertEqual(partial?.end, at(280))
        XCTAssertNil(try db.queue.read { try PlaceStore.partialVisit($0, id: homeThenLibrary, now: self.at(700)) }, "two stops: never guess")
        XCTAssertNil(try db.queue.read { try PlaceStore.partialVisit($0, id: briefly, now: self.at(700)) }, "five minutes is passing by")
        XCTAssertNil(try db.queue.read { try PlaceStore.partialVisit($0, id: atLibrary, now: self.at(700)) }, "a placed conversation keeps its header row")
    }

    /// LOC6: a place named by street address is asked once more and keeps its address if no business is found.
    /// An unnamed place is asked at most three times; a name set by the owner is never asked over.
    func testPlacesNamedByAddressAreAskedOnceMoreForTheirBusiness() throws {
        let db = try RecapDatabase(path: ":memory:")
        try day(db)
        try db.queue.write { _ = try PlaceStore.refresh($0, now: self.at(700)) }
        let ids = try db.queue.read { try PlaceStore.unnamed($0) }.map(\.id)
        XCTAssertEqual(ids.count, 2)
        guard ids.count == 2 else { return }
        try db.queue.write { db in
            // Named before LOC6: an address, and not yet checked for a business.
            try db.execute(sql: "UPDATE place SET map_name='214 W Elm St',map_business_checked=0 WHERE id=?", arguments: [ids[0]])
        }
        XCTAssertEqual(try db.queue.read { try PlaceStore.unnamed($0) }.map(\.id), ids, "the address is asked again for its business")
        try db.queue.write { try PlaceStore.lookupFailed($0, place: ids[0]) }
        XCTAssertEqual(try db.queue.read { try PlaceStore.unnamed($0) }.map(\.id), ids, "a failed lookup settles nothing")
        try db.queue.write { try PlaceStore.setMapName($0, place: ids[0], name: nil) }
        let kept = try db.queue.read { try String.fetchOne($0, sql: "SELECT map_name FROM place WHERE id=?", arguments: [ids[0]]) }
        XCTAssertEqual(kept, "214 W Elm St", "no business found keeps the address")
        XCTAssertEqual(try db.queue.read { try PlaceStore.unnamed($0) }.map(\.id), [ids[1]])

        for _ in 0..<PlaceStore.maximumNameAttempts { try db.queue.write { try PlaceStore.setMapName($0, place: ids[1], name: nil) } }
        XCTAssertEqual(try db.queue.read { try PlaceStore.unnamed($0) }, [], "a spot with no name is not asked forever")

        try db.queue.write { db in
            try db.execute(sql: "UPDATE place SET map_business_checked=0 WHERE id=?", arguments: [ids[0]])
            try PlaceStore.rename(db, place: ids[0], to: "Pizza Place")
        }
        XCTAssertEqual(try db.queue.read { try PlaceStore.unnamed($0) }, [], "the owner's name is never asked over")
    }

    func testRenameDeleteAndForgetAll() throws {
        let db = try RecapDatabase(path: ":memory:")
        try day(db)
        let atLibrary = try conversation(120, 200, db)
        try db.queue.write { _ = try PlaceStore.refresh($0, now: self.at(700)) }
        let ids = try db.queue.read { try PlaceStore.saved($0) }.map(\.id)
        XCTAssertEqual(ids.count, 2)
        guard let libraryID = try place(of: atLibrary, db), let homeID = ids.first(where: { $0 != libraryID }) else { return XCTFail("no places") }

        try db.queue.write { db in
            try PlaceStore.setMapName(db, place: libraryID, name: "Hillside Library")
            try PlaceStore.rename(db, place: homeID, to: "  Home ")
        }
        let saved = try db.queue.read { try PlaceStore.saved($0) }
        XCTAssertEqual(saved.first { $0.id == homeID }?.name, "Home")
        XCTAssertEqual(saved.first { $0.id == homeID }?.ownerNamed, true)
        XCTAssertEqual(saved.first { $0.id == libraryID }?.ownerNamed, false)
        XCTAssertTrue(try db.queue.read { try PlaceStore.unnamed($0) }.isEmpty, "each place is named once")

        // Deleting the library forgets its evidence too, so the next refresh doesn't make it again.
        try db.queue.write { try PlaceStore.delete($0, place: libraryID) }
        try db.queue.write { _ = try PlaceStore.refresh($0, now: self.at(700)) }
        XCTAssertNil(try place(of: atLibrary, db))
        XCTAssertEqual(try db.queue.read { try PlaceStore.saved($0) }.map(\.id), [homeID])
        let stops = try db.queue.read { try PlaceStore.day($0, day: "2027-01-15", now: self.at(700), timeZone: self.utc) }
        XCTAssertEqual(stops.count, 2, "Home morning and evening stay separate stays")

        try db.queue.write { try PlaceStore.forgetAll($0) }
        try db.queue.write { _ = try PlaceStore.refresh($0, now: self.at(700)) }
        try db.queue.read { db in
            for table in ["place", "place_visit", "place_fix"] {
                XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM \(table)"), 0, table)
            }
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM boundary_place_observation WHERE kind!='savedPlaceState'"), 0)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM conversation WHERE place_id IS NOT NULL"), 0)
        }
    }

    func testAnOpenStopOlderThanTheRefreshWindowClosesAtItsDeparture() throws {
        let db = try RecapDatabase(path: ":memory:")
        let oneDay: Int64 = 24 * 60
        try save(.visitArrival, 0, home, db)
        try db.queue.write { _ = try PlaceStore.refresh($0, now: self.at(60)) }
        // 15 days at Home, then the library: the arrival is now older than the 14-day window and its lookback.
        try save(.visitDeparture, 15 * oneDay, home, db)
        try save(.visitArrival, 15 * oneDay + 20, library, db)
        let atLibrary = try conversation(15 * oneDay + 30, 15 * oneDay + 50, db)
        XCTAssertTrue(try db.queue.write { try PlaceStore.refresh($0, now: self.at(15 * oneDay + 60)) })
        let rows = try db.queue.read { try Row.fetchAll($0, sql: "SELECT arrival,departure,place_id FROM place_visit ORDER BY COALESCE(arrival,departure)") }
        XCTAssertEqual(rows.count, 2, "the departure closes the old stop instead of making a departure-only stop")
        guard rows.count == 2 else { return }
        XCTAssertEqual(rows[0]["arrival"] as Int64?, at(0))
        XCTAssertEqual(rows[0]["departure"] as Int64?, at(15 * oneDay))
        let libraryID = try db.queue.read { try Int64.fetchOne($0, sql: "SELECT place_id FROM place_visit WHERE arrival=?", arguments: [self.at(15 * oneDay + 20)]) }
        XCTAssertNotNil(libraryID)
        XCTAssertEqual(try place(of: atLibrary, db), libraryID, "the closed Home stop no longer takes later conversations")
        let later = try db.queue.read { try PlaceStore.day($0, day: "2027-02-01", now: self.at(17 * oneDay), timeZone: self.utc) }
        XCTAssertFalse(later.contains { $0.start == self.at(0) }, "the old stop is not on later days' maps")
        XCTAssertFalse(try db.queue.write { try PlaceStore.refresh($0, now: self.at(15 * oneDay + 60)) })
    }

    func testFixesAtOnePlaceSplitAtAVisitElsewhereInBetween() throws {
        let db = try RecapDatabase(path: ":memory:")
        try save(.fix, 0, home, db)
        try save(.visitArrival, 20, library, db); try save(.visitDeparture, 60, library, db)
        try save(.fix, 80, home, db)
        let back = try conversation(90, 100, db)
        try db.queue.write { _ = try PlaceStore.refresh($0, now: self.at(120)) }
        let stops = try db.queue.read { try PlaceStore.day($0, day: "2027-01-15", now: self.at(120), timeZone: self.utc) }
        XCTAssertEqual(stops.map(\.start), [at(0), at(20), at(80)], "Home, the library, Home again")
        XCTAssertEqual(stops.map(\.end), [at(20), at(60), nil])
        XCTAssertEqual(stops.map(\.number), [1, 2, 1])
        XCTAssertEqual(stops.last?.conversationIDs, [back])
    }

    @MainActor
    func testAConversationChangeReloadsTheDayPlacesEvenWhenNoStopMoved() async throws {
        let db = try RecapDatabase(path: ":memory:")
        try day(db)
        let atLibrary = try conversation(120, 200, db)
        let now = at(700), zone = utc
        _ = try await db.queue.write { db in try PlaceStore.refresh(db, now: now) }
        let shown = try await db.queue.read { db in try PlaceStore.day(db, day: "2027-01-15", now: now, timeZone: zone) }
        XCTAssertEqual(shown.map(\.conversationIDs), [[], [atLibrary], []])
        // Not a conversation: no stop or place link moves, but the day's row must drop it.
        try await db.queue.write { db in try db.execute(sql: "UPDATE conversation SET ambient=1 WHERE id=?", arguments: [atLibrary]) }
        let hidden = try await db.queue.read { db in try PlaceStore.day(db, day: "2027-01-15", now: now, timeZone: zone) }
        XCTAssertEqual(hidden.map(\.conversationIDs), [[], [], []])

        let service = PlacesService(database: db, name: { _, _ in PlaceNameAnswer.none }, canName: { false })
        await service.refresh().value
        let settled = service.revision
        await service.refresh().value
        XCTAssertEqual(service.revision, settled, "a refresh that changes nothing does not reload pages")
        await service.conversationsChanged().value
        XCTAssertEqual(service.revision, settled + 1, "a conversation edit always reloads the day's places")
    }

    @MainActor
    func testPlaceNamingWaitsUntilOnDeviceOnlyIsTurnedOff() async throws {
        let db = try RecapDatabase(path: ":memory:")
        let settings = try AccountSettings(database: db)
        let provider = ProviderSettings(defaults: settings, keys: FakeProviderKeys())
        provider.onDeviceOnly = true
        // A recently completed visit creates a place eligible for automatic naming.
        let now = BoundaryPlaceEvidence.milliseconds(Date())
        for (kind, age) in [(BoundaryPlaceObservation.Kind.visitArrival, 240_000), (.visitDeparture, 60_000)] {
            let visit = BoundaryPlaceObservation(kind: kind, time: now - Int64(age), latitude: library, longitude: -74, accuracy: 20)
            try BoundaryPlaceEvidence.save(visit, receivedAt: now, database: db)
        }
        let named = expectation(description: "Pending place reaches the name lookup when privacy is turned off")
        var lookups = 0
        let service = PlacesService(database: db, settings: settings, name: { _, _ in
            lookups += 1
            named.fulfill()
            return .found("Cedar Hill Library")
        }, canName: { true })
        service.start()
        await service.refresh().value
        XCTAssertEqual(lookups, 0)
        let pending = try await db.queue.read { try PlaceStore.unnamed($0) }
        XCTAssertEqual(pending.count, 1)
        guard lookups == 0 else { return }

        provider.onDeviceOnly = false
        await fulfillment(of: [named], timeout: 3)
        await service.refresh().value
        let saved = await service.saved()
        XCTAssertEqual(saved.first?.name, "Cedar Hill Library")
        XCTAssertEqual(lookups, 1)
    }

    func testDeletingAPlaceForgetsEveryPositionThatBuiltItsStops() throws {
        let db = try RecapDatabase(path: ":memory:")
        try save(.visitArrival, 0, home, db); try save(.visitDeparture, 60, home, db)
        // Later, fixes about 110 m and 220 m north: the stop sits on the 110 m fix, so it reuses Home.
        try save(.fix, 100, home + 0.001, accuracy: 10, db)
        try save(.fix, 105, home + 0.002, accuracy: 30, db)
        try save(.fix, 160, cafe, db) // left
        try db.queue.write { _ = try PlaceStore.refresh($0, now: self.at(165)) }
        let saved = try db.queue.read { try PlaceStore.saved($0) }
        XCTAssertEqual(saved.count, 1)
        XCTAssertEqual(saved.first?.visits, 2, "the visit and the fix stop are both Home")
        guard let homeID = saved.first?.id else { return }

        try db.queue.write { try PlaceStore.delete($0, place: homeID) }
        try db.queue.write { _ = try PlaceStore.refresh($0, now: self.at(165)) }
        XCTAssertEqual(try db.queue.read { try PlaceStore.saved($0) }, [], "the 220 m fix does not rebuild the deleted place")
        let left = try db.queue.read { try Int64.fetchAll($0, sql: "SELECT time FROM boundary_place_observation ORDER BY time") }
        XCTAssertEqual(left, [at(160)], "the next stop's first fix stays")
    }

    func testMigrationKeepsPlacesVisitsAndConversationLinks() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("map1-migration-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("recap.sqlite").path
        let old = try RecapDatabase(path: path, stopAfter: "ask1-error-detail")
        try old.queue.write { db in
            try db.execute(sql: "INSERT INTO place(id,name,lat,lon,created_at) VALUES(1,'Home',40,-74,0)")
            try db.execute(sql: "INSERT INTO place_visit(arrival,departure,lat,lon,accuracy,received_at) VALUES(1,2,40,-74,20,3)")
            try db.execute(sql: "INSERT INTO conversation(start_time,end_time,day,state,place_id) VALUES(1,2,'1970-01-01','closed',1)")
        }
        let migrated = try RecapDatabase(path: path)
        try migrated.queue.read { db in
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT name FROM place WHERE id=1"), "Home")
            XCTAssertNil(try String.fetchOne(db, sql: "SELECT map_name FROM place WHERE id=1"))
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT map_name_attempts FROM place WHERE id=1"), 0)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM place_visit WHERE place_id IS NULL"), 1, "old rows keep their data")
            XCTAssertEqual(try Int64.fetchOne(db, sql: "SELECT place_id FROM conversation"), 1)
        }
    }
}
