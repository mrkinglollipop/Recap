import XCTest
import GRDB
@testable import Recap

/// A photo library with fixed assets, for Core tests (no Photos framework).
final class FixturePhotoLibrary: PhotoLibraryReading, @unchecked Sendable {
    var photos: [PhotoCandidate]
    var canRead: Bool
    var images: [String: Data]
    private(set) var requested: [String] = []
    init(_ photos: [PhotoCandidate], canRead: Bool = true, images: [String: Data] = [:]) {
        self.photos = photos; self.canRead = canRead; self.images = images
    }
    func candidates(from: Int64, to: Int64) -> [PhotoCandidate] { photos.filter { $0.created >= from && $0.created <= to } }
    func jpeg(for id: String, longEdge: Int) async -> Data? { requested.append(id); return images[id] }
}

/// CTXI2: which photos belong to a conversation, which six Claude sees, and what Recap stores.
final class CTXI2PhotosTests: XCTestCase {
    private let start: Int64 = 1_794_405_720_000
    private let minute: Int64 = 60_000
    // An arbitrary city spot; 0.00225° of latitude is about 250 m, 0.0036° about 400 m.
    private let lat = 40.6782, lon = -73.9442

    private func photo(_ id: String, at time: Int64, lat: Double? = nil, lon: Double? = nil, kind: PhotoCandidate.Kind = .photo,
                       burst: String? = nil, key: Bool = false) -> PhotoCandidate {
        PhotoCandidate(id: id, created: time, latitude: lat, longitude: lon, kind: kind, burstID: burst, isBurstKey: key)
    }

    // MARK: Matching

    func testWindowEdgesAreTwoMinutesBeforeAndFiveAfter() {
        let span = PhotoMatcher.Span(id: 1, start: start, end: start + 30 * minute)
        let photos = [
            photo("early-out", at: start - 2 * minute - 1),
            photo("early-in", at: start - 2 * minute),
            photo("during", at: start + 10 * minute),
            photo("late-in", at: start + 35 * minute),
            photo("late-out", at: start + 35 * minute + 1)
        ]
        XCTAssertEqual(PhotoMatcher.photos(for: span, others: [], from: photos).map(\.id), ["early-in", "during", "late-in"])
    }

    func testPlaceRuleIs300MetresAndAPhotoWithoutLocationMatchesOnTime() {
        let span = PhotoMatcher.Span(id: 1, start: start, end: start + 30 * minute, latitude: lat, longitude: lon)
        let photos = [
            photo("near", at: start + minute, lat: lat + 0.00225, lon: lon),
            photo("far", at: start + 2 * minute, lat: lat + 0.0036, lon: lon),
            photo("no-location", at: start + 3 * minute)
        ]
        XCTAssertEqual(PhotoMatcher.photos(for: span, others: [], from: photos).map(\.id), ["near", "no-location"])
        let placeless = PhotoMatcher.Span(id: 2, start: start, end: start + 30 * minute)
        XCTAssertEqual(PhotoMatcher.photos(for: placeless, others: [], from: photos).map(\.id), ["near", "far", "no-location"],
                       "a conversation with no known place matches on time alone")
    }

    func testScreenshotsScreenRecordingsVideosAndBurstExtrasNeverMatch() {
        let span = PhotoMatcher.Span(id: 1, start: start, end: start + 30 * minute)
        let photos = [
            photo("still", at: start + minute),
            photo("screenshot", at: start + 2 * minute, kind: .screenshot),
            photo("recording", at: start + 3 * minute, kind: .screenRecording),
            photo("video", at: start + 4 * minute, kind: .video),
            photo("burst-key", at: start + 5 * minute, burst: "b1", key: true),
            photo("burst-other", at: start + 5 * minute + 100, burst: "b1")
        ]
        XCTAssertEqual(PhotoMatcher.photos(for: span, others: [], from: photos).map(\.id), ["still", "burst-key"])
    }

    func testOnePhotoGoesToOneConversation() {
        let first = PhotoMatcher.Span(id: 1, start: start, end: start + 10 * minute)
        let second = PhotoMatcher.Span(id: 2, start: start + 13 * minute, end: start + 30 * minute)
        let photos = [
            // In both windows (first's +5, second's -2): the second's span contains it.
            photo("inside-second", at: start + 13 * minute),
            // In both windows and in neither span: the nearer conversation takes it.
            photo("nearer-first", at: start + 11 * minute),
            photo("nearer-second", at: start + 12 * minute + minute / 2)
        ]
        let assigned = PhotoMatcher.assign(photos, to: [second, first])
        XCTAssertEqual(assigned[1]?.map(\.id), ["nearer-first"])
        XCTAssertEqual(assigned[2]?.map(\.id), ["nearer-second", "inside-second"])
        let all = (assigned[1] ?? []) + (assigned[2] ?? [])
        XCTAssertEqual(Set(all.map(\.id)).count, all.count, "no photo is in two recaps")
    }

    func testStripCapIsTwelveWithPlusNOnTheLastTile() {
        XCTAssertEqual(PhotoMatcher.strip(count: 0).shown, 0)
        XCTAssertEqual(PhotoMatcher.strip(count: 4).shown, 4)
        XCTAssertEqual(PhotoMatcher.strip(count: 12).shown, 12)
        XCTAssertEqual(PhotoMatcher.strip(count: 12).more, 0)
        XCTAssertEqual(PhotoMatcher.strip(count: 13).shown, 11)
        XCTAssertEqual(PhotoMatcher.strip(count: 13).more, 2, "11 tiles, and the 12th reads +2")
        XCTAssertEqual(PhotoMatcher.strip(count: 40).more, 29)
    }

    // MARK: Claude's six

    func testClaudeSeesSixSpreadEvenlyAcrossTheConversation() {
        // One photo a minute for an hour: the six picked sit near each tenth-of-an-hour slice's middle.
        let photos = (0..<60).map { photo("p\($0)", at: start + Int64($0) * minute) }
        let picked = PhotoMatcher.spread(photos, start: start, end: start + 60 * minute)
        XCTAssertEqual(picked.map(\.id), ["p5", "p15", "p25", "p35", "p45", "p55"])
    }

    func testClaudeGetsEveryPhotoWhenSixOrFewerAndSixDistinctFromACluster() {
        let few = (0..<4).map { photo("f\($0)", at: start + Int64($0) * minute) }
        XCTAssertEqual(PhotoMatcher.spread(few, start: start, end: start + 60 * minute).map(\.id), ["f0", "f1", "f2", "f3"])
        // Ten photos in one minute at the start of an hour: six distinct ones, in the order taken.
        let cluster = (0..<10).map { photo("c\($0)", at: start + Int64($0) * 1000) }
        let picked = PhotoMatcher.spread(cluster, start: start, end: start + 60 * minute)
        XCTAssertEqual(picked.count, 6)
        XCTAssertEqual(Set(picked.map(\.id)).count, 6)
        XCTAssertEqual(picked.map(\.created), picked.map(\.created).sorted())
    }

    // MARK: Storage

    private func database() throws -> RecapDatabase {
        let database = try RecapDatabase(path: ":memory:")
        try database.queue.write { db in
            try db.execute(sql: "INSERT INTO place(id,lat,lon,created_at) VALUES(1,?,?,1)", arguments: [lat, lon])
            try db.execute(sql: "INSERT INTO conversation(id,start_time,end_time,day,state,place_id) VALUES(1,?,?,'2026-11-18','closed',1)",
                           arguments: [start, start + 30 * minute])
            try db.execute(sql: "INSERT INTO conversation(id,start_time,end_time,day,state) VALUES(2,?,?,'2026-11-18','closed')",
                           arguments: [start + 33 * minute, start + 50 * minute])
            try db.execute(sql: "INSERT INTO run(id,kind,target,input_rev,provider,model,prompt_version,schema_version,origin,finished_at) VALUES(1,'extract','1',0,'journal','test',1,1,'journal',1)")
            try db.execute(sql: "INSERT INTO summary(scope,scope_key,body,input_rev,run_id) VALUES('conversation','1',?,0,1)", arguments: ["{\"title\":\"First\",\"gist\":\"Original\"}"])
        }
        return database
    }

    func testMigrationAddsIdentifierColumnsOnly() throws {
        let database = try database()
        try database.queue.read { db in
            XCTAssertTrue(try db.columns(in: "summary").map(\.name).contains("photo_ids"))
            XCTAssertTrue(try db.columns(in: "summary").map(\.name).contains("hidden_photo_ids"))
            XCTAssertTrue(try db.columns(in: "recap_version").map(\.name).contains("photo_ids"))
            XCTAssertEqual(try ConversationPhotos.sent(db, conversation: 1), [])
            XCTAssertEqual(try ConversationPhotos.hidden(db, conversation: 1), [])
        }
    }

    func testMatchedUsesThePlaceTheNeighbourAndHiddenPhotos() throws {
        let database = try database()
        let library = FixturePhotoLibrary([
            photo("A/L0/001", at: start + minute, lat: lat, lon: lon),
            photo("far/L0/001", at: start + 2 * minute, lat: lat + 0.0036, lon: lon),
            photo("B/L0/001", at: start + 3 * minute),
            // Between the two: the second conversation is nearer and has no place.
            photo("C/L0/001", at: start + 32 * minute + minute / 2),
            photo("shot/L0/001", at: start + 4 * minute, kind: .screenshot)
        ])
        try database.queue.write { db in
            XCTAssertEqual(try ConversationPhotos.matched(db, conversation: 1, library: library).map(\.id), ["A/L0/001", "B/L0/001"])
            XCTAssertEqual(try ConversationPhotos.matched(db, conversation: 2, library: library).map(\.id), ["C/L0/001"],
                           "the 400 m photo matches neither; the one between them goes to the nearer conversation")
            XCTAssertTrue(try ConversationPhotos.hide(db, conversation: 1, photo: "A/L0/001"))
            XCTAssertEqual(try ConversationPhotos.hidden(db, conversation: 1), ["A/L0/001"])
            XCTAssertEqual(try ConversationPhotos.matched(db, conversation: 1, library: library).map(\.id), ["B/L0/001"])
            XCTAssertEqual(try ConversationPhotos.forClaude(db, conversation: 1, library: library).map(\.id), ["B/L0/001"], "a hidden photo never goes to Claude")
            library.canRead = false
            XCTAssertEqual(try ConversationPhotos.matched(db, conversation: 1, library: library), [], "access off: no strip")
        }
    }

    func testSentPhotosStayWithTheirRecapVersion() throws {
        let database = try database()
        try database.queue.write { db in
            try db.execute(sql: "UPDATE summary SET photo_ids=? WHERE scope='conversation' AND scope_key='1'", arguments: [ConversationPhotos.encode(["A/L0/001"])])
            try RecapVersionStore.saveCurrent(db, conversationID: 1, source: "Redo", now: 10)
            try db.execute(sql: "UPDATE summary SET body=?,photo_ids=NULL WHERE scope='conversation' AND scope_key='1'", arguments: ["{\"title\":\"Second\",\"gist\":\"Changed\"}"])
            XCTAssertEqual(try ConversationPhotos.sent(db, conversation: 1), [])
        }
        let store = RecapVersionStore(database: database)
        let original = try XCTUnwrap(store.versions(conversationID: 1).first)
        try store.restore(original.id, conversationID: 1)
        let sent = try database.queue.read { try ConversationPhotos.sent($0, conversation: 1) }
        XCTAssertEqual(sent, ["A/L0/001"])
    }
}
