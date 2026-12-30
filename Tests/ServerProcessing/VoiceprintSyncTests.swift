import CryptoKit
import XCTest
import GRDB
@testable import Recap

/// The server's voiceprint routes as `server/recap_server/processing/voice_routes.py` answers them: revision wins, an
/// equal revision must be identical, one library per account unless replaced, enrollment audio never changes.
final class FakeVoiceServer: AccountHTTPTransport {
    var library: String?
    var profiles: [String: (revision: Int64, body: [String: Any])] = [:]
    var enrollments: [String: String] = [:]
    var forgottenEnrollments: Set<String> = []
    var requests: [(method: String, path: String, replace: Bool)] = []
    /// The next `failures` requests answer 503.
    var failures = 0
    /// The next `failingProfilePuts` profile PUTs answer 503 (the enrollment audio before them succeeds).
    var failingProfilePuts = 0
    /// Every profile PUT answers 503 (enrollment audio still goes up).
    var failProfilePuts = false
    /// Called with each request's method and path.
    var onRequest: ((String, String) -> Void)?
    private(set) var maxInFlight = 0
    private var inFlight = 0

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        inFlight += 1; maxInFlight = max(maxInFlight, inFlight)
        defer { inFlight -= 1 }
        for _ in 0..<3 { await Task.yield() }
        let path = request.url!.path, method = request.httpMethod!
        let replace = request.value(forHTTPHeaderField: "X-Recap-Library-Replace") == "1"
        requests.append((method, path, replace))
        onRequest?(method, path)
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Recap-Processing-Api"), "1")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer token")
        let (status, body) = answer(method: method, path: path, replace: replace, request: request)
        let data = try JSONSerialization.data(withJSONObject: body)
        return (data, HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }

    static func enrollmentIDs(_ body: [String: Any]) -> Set<String> {
        Set((body["samples"] as? [[String: Any]] ?? []).compactMap { ($0["enrollment"] as? [String: Any])?["enrollment_id"] as? String })
    }

    private func checkLibrary(_ incoming: String, replace: Bool) -> Bool {
        if let library, library != incoming {
            guard replace else { return false }
            profiles = [:]; enrollments = [:]
        }
        library = incoming
        return true
    }

    private func answer(method: String, path: String, replace: Bool, request: URLRequest) -> (Int, [String: Any]) {
        if failures > 0 { failures -= 1; return (503, ["error": "server"]) }
        let parts = path.split(separator: "/").map(String.init)
        if failProfilePuts, method == "PUT", parts.count == 5, parts[3] == "profiles" { return (503, ["error": "server"]) }
        if method == "GET", path == "/v1/processing/voices" {
            return (200, ["library_id": library as Any? ?? NSNull(),
                          "profiles": profiles.map { ["profile_key": $0.key, "revision": $0.value.revision] as [String: Any] }, "unrebuildable": 0])
        }
        if parts.count == 5, parts[3] == "profiles" {
            let key = parts[4]
            if method == "PUT", failingProfilePuts > 0 { failingProfilePuts -= 1; return (503, ["error": "server"]) }
            if method == "DELETE" { profiles[key] = nil; return (200, ["deleted": true]) }
            let body = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data())) as? [String: Any] ?? [:]
            guard checkLibrary(body["library_id"] as? String ?? "", replace: replace) else { return (409, ["error": "library-changed"]) }
            let revision = (body["revision"] as? NSNumber)?.int64Value ?? -1
            if let stored = profiles[key] {
                if revision < stored.revision { return (409, ["error": "stale"]) }
                if revision == stored.revision {
                    return NSDictionary(dictionary: stored.body).isEqual(to: body) ? (200, [:]) : (409, ["error": "conflict"])
                }
            }
            let dropped = Self.enrollmentIDs(profiles[key]?.body ?? [:]).subtracting(Self.enrollmentIDs(body))
            profiles[key] = (revision, body)
            // The server lets audio go once no document references it (voices.put_profile).
            let referenced = profiles.values.reduce(into: Set<String>()) { $0.formUnion(Self.enrollmentIDs($1.body)) }
            for id in dropped where !referenced.contains(id) { enrollments[id] = nil }
            return (200, ["profile": ["profile_key": key, "revision": revision] as [String: Any]])
        }
        if parts.count == 6, parts[3] == "enrollments", parts[5] == "audio" {
            let id = parts[4]
            if forgottenEnrollments.contains(id) { return (409, ["error": "segment-deleted"]) }
            guard checkLibrary(request.value(forHTTPHeaderField: "X-Recap-Library-Id")!, replace: replace) else { return (409, ["error": "library-changed"]) }
            let digest = request.value(forHTTPHeaderField: "X-Pcm-Sha256")!
            if let stored = enrollments[id], stored != digest { return (409, ["error": "conflict"]) }
            enrollments[id] = digest
            return (200, ["enrollment": ["enrollment_id": id]])
        }
        return (404, ["error": "not-found"])
    }
}

final class VoiceprintSyncTests: XCTestCase {
    /// What the sync reads through its closures: the local library id and whether a server mode is on.
    private final class Switches {
        var library = UUID().uuidString
        var enabled = true
    }
    private let switches = Switches()
    private var library: String { get { switches.library } set { switches.library = newValue } }
    private var enabled: Bool { get { switches.enabled } set { switches.enabled = newValue } }

    private func vector(_ axis: Int, toward: Int? = nil, cosine: Float = 1) -> [Float] {
        var v = [Float](repeating: 0, count: 256)
        v[axis] = cosine
        if let toward { v[toward] = (1 - cosine * cosine).squareRoot() }
        return v
    }

    private struct Fixture {
        let database: RecapDatabase
        let store: SpeakerStore
        let ann: Int64
        let annProfile: Int64
        let tv: Int64
        let segmentUID: String
        let turnStart: Int64
    }

    /// Ann: an owner-confirmed turn sample, an enrolled sample and a counter-example, with one rejected turn. A TV
    /// profile with no person. A pet whose profile must never be sent.
    private func fixture() throws -> Fixture {
        let database = try RecapDatabase(path: ":memory:")
        let people = PeopleTopicsStore(database: database)
        let ann = try people.addPerson(name: "Ann")
        return try database.queue.write { db in
            try db.execute(sql: "INSERT INTO segment(start_time,audio_path) VALUES(0,?)", arguments: ["v/1000-\(UUID().uuidString).opuslog"])
            let segment = db.lastInsertedRowID
            let uid = try String.fetchOne(db, sql: "SELECT uid FROM segment WHERE id=?", arguments: [segment])!
            try db.execute(sql: "INSERT INTO voice_profile(person_id,created_at,updated_at) VALUES(?,1,1)", arguments: [ann])
            let profile = db.lastInsertedRowID
            try db.execute(sql: """
                INSERT INTO speaker_turn(segment_id,start_time,end_time,batch_start,batch_label,embedding,loudness,person_id,assignment,confidence,owner_confirmed)
                VALUES(?,10000,16000,10000,'S1',?,-20,?,'owner',1,1)
                """, arguments: [segment, VoiceMath.encode(self.vector(0)), ann])
            let tagged = db.lastInsertedRowID
            try db.execute(sql: "INSERT INTO voice_sample(profile_id,turn_id,kind,embedding,weight,created_at) VALUES(?,?,'tagged',?,6,5)",
                           arguments: [profile, tagged, VoiceMath.encode(self.vector(0))])
            try db.execute(sql: """
                INSERT INTO speaker_turn(segment_id,start_time,end_time,batch_start,batch_label,embedding,loudness)
                VALUES(?,20000,25000,10000,'S2',?,-20)
                """, arguments: [segment, VoiceMath.encode(self.vector(3))])
            let other = db.lastInsertedRowID
            try db.execute(sql: "INSERT INTO voice_sample(profile_id,turn_id,kind,embedding,weight,created_at) VALUES(?,?,'negative',?,1,6)",
                           arguments: [profile, other, VoiceMath.encode(self.vector(3))])
            try db.execute(sql: "INSERT INTO voice_rejection(turn_id,person_id) VALUES(?,?)", arguments: [other, ann])
            let pcm = Data(repeating: 7, count: 10 * 32_000)
            let hash = SHA256.hash(data: pcm).map { String(format: "%02x", $0) }.joined()
            try db.execute(sql: """
                INSERT INTO voice_sample(profile_id,kind,embedding,weight,created_at,enrollment_id,enrollment_hash,audio_pcm,sample_seconds,recorded_start,recorded_end)
                VALUES(?,'tagged',?,40,7,'enroll-1',?,?,10,1000,11000)
                """, arguments: [profile, VoiceMath.encode(self.vector(0, toward: 1, cosine: 0.9)), hash, pcm])
            try db.execute(sql: "INSERT INTO voice_profile(person_id,kind,reason,created_at,updated_at) VALUES(NULL,'non_person','media',1,1)")
            let tv = db.lastInsertedRowID
            try db.execute(sql: "INSERT INTO voice_sample(profile_id,kind,embedding,weight,created_at) VALUES(?,'tagged',?,10,8)",
                           arguments: [tv, VoiceMath.encode(self.vector(20))])
            try db.execute(sql: "INSERT INTO person(name,aliases,kind) VALUES('Rex','[]','pet')")
            try db.execute(sql: "INSERT INTO voice_profile(person_id,created_at,updated_at) VALUES(?,1,1)", arguments: [db.lastInsertedRowID])
            try db.execute(sql: "INSERT INTO voice_sample(profile_id,kind,embedding,weight,created_at) VALUES(?,'tagged',?,10,9)",
                           arguments: [db.lastInsertedRowID, VoiceMath.encode(self.vector(30))])
            return Fixture(database: database, store: SpeakerStore(database: database), ann: ann, annProfile: profile, tv: tv,
                           segmentUID: uid, turnStart: 10_000)
        }
    }

    @MainActor private func makeSync(_ f: Fixture, _ server: FakeVoiceServer, defaults: UserDefaults,
                                     sleep: @escaping (TimeInterval) async throws -> Void = { _ in },
                                     now: @escaping () -> Date = Date.init) -> VoiceprintSync {
        VoiceprintSync(database: f.database, store: f.store, http: server, baseURL: URL(string: "https://recap.test")!,
                       session: { AccountSession(token: "token", accountID: "account", appleUser: "apple", created: false) },
                       libraryID: { [switches] _ in switches.library }, enabled: { [switches] in switches.enabled },
                       defaults: defaults, debounce: 0, sleep: sleep, now: now)
    }

    /// The waits a sync asked for, in order.
    private final class Waits: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [TimeInterval] = []
        func append(_ value: TimeInterval) { lock.lock(); values.append(value); lock.unlock() }
        var all: [TimeInterval] { lock.lock(); defer { lock.unlock() }; return values }
    }

    private func defaults() -> UserDefaults {
        let name = "voiceprint-tests-\(UUID().uuidString)"
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: name) }
        return UserDefaults(suiteName: name)!
    }

    private func span(_ value: Any?) -> [String] {
        guard let object = value as? [String: Any] else { return [] }
        return [object["segment_uid"] as? String ?? "", (object["start_ms"] as? NSNumber)?.stringValue ?? "", (object["end_ms"] as? NSNumber)?.stringValue ?? ""]
    }

    func testTheDocumentCarriesThePhonesOwnNumbersSamplesAndRejections() throws {
        let f = try fixture()
        let (documents, profiles) = try f.database.queue.read { db in
            (try VoiceprintDocument.read(db, libraryID: "lib", store: f.store), try f.store.profiles(db))
        }
        XCTAssertEqual(documents.map(\.profileKey), [String(f.annProfile), String(f.tv)], "the pet's profile is never sent")
        let ann = try XCTUnwrap(documents.first)
        let phone = try XCTUnwrap(profiles.first { $0.id == f.annProfile })
        XCTAssertEqual(ann.centroid, phone.centroid, "the server matches against the phone's own centroid")
        XCTAssertEqual(ann.negatives.map(VoiceMath.decode), phone.negatives)
        XCTAssertEqual(ann.kind, "person"); XCTAssertEqual(ann.personKey, String(f.ann))
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: ann.body()) as? [String: Any])
        let exact = try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(json["centroid_f32"] as? String)))
        XCTAssertEqual(exact, VoiceprintDocument.float32(phone.centroid!), "32-bit floats, bit for bit")
        let samples = try XCTUnwrap(json["samples"] as? [[String: Any]])
        XCTAssertEqual(samples.count, 3)
        let turnSample = try XCTUnwrap(samples.first { ($0["turn"] as? [String: Any]) != nil && $0["kind"] as? String == "tagged" })
        XCTAssertEqual(span(turnSample["turn"]), [f.segmentUID, "10000", "16000"])
        let enrolled = try XCTUnwrap(samples.first { ($0["enrollment"] as? [String: Any]) != nil })
        XCTAssertTrue(enrolled["turn"] is NSNull, "an enrolled sample has no turn")
        XCTAssertEqual((enrolled["enrollment"] as? [String: Any])?["enrollment_id"] as? String, "enroll-1")
        XCTAssertEqual((json["rejected_turns"] as? [Any])?.map(span), [[f.segmentUID, "20000", "25000"]])
        let tv = try XCTUnwrap(try JSONSerialization.jsonObject(with: documents[1].body()) as? [String: Any])
        XCTAssertEqual(tv["kind"] as? String, "non_person"); XCTAssertNil(tv["person_key"])
    }

    func testOnlyTheOwnersOwnVoiceIsMarkedIsSelf() throws {
        let f = try fixture()
        func bodies() throws -> [[String: Any]] {
            try f.database.queue.read { db in
                try VoiceprintDocument.read(db, libraryID: "lib", store: f.store).map {
                    try XCTUnwrap(try JSONSerialization.jsonObject(with: $0.body()) as? [String: Any])
                }
            }
        }
        XCTAssertTrue(try bodies().allSatisfy { $0["is_self"] == nil }, "absent unless the person is the owner")
        try f.database.queue.write { db in try db.execute(sql: "UPDATE person SET is_self=1 WHERE id=?", arguments: [f.ann]) }
        let marked = try bodies()
        XCTAssertEqual(marked[0]["is_self"] as? Bool, true)
        XCTAssertNil(marked[1]["is_self"], "a set-aside voice is never the owner")
    }

    @MainActor func testFirstPassSendsEverythingWithEnrollmentAudioFirstThenOnlyWhatChanged() async throws {
        let f = try fixture(), server = FakeVoiceServer(), store = defaults()
        let sync = makeSync(f, server, defaults: store)
        let first = try await sync.sync()
        XCTAssertEqual(first.sent, [String(f.annProfile), String(f.tv)])
        XCTAssertEqual(first.enrollments, ["enroll-1"])
        XCTAssertTrue(VoiceprintSync.hasServerCopy(defaults: store, account: "account"),
                      "a successful profile upload persists that this account has voiceprints on the server")
        let order = server.requests.map { "\($0.method) \($0.path)" }
        XCTAssertLessThan(try XCTUnwrap(order.firstIndex(of: "PUT /v1/processing/voices/enrollments/enroll-1/audio")),
                          try XCTUnwrap(order.firstIndex(of: "PUT /v1/processing/voices/profiles/\(f.annProfile)")))
        server.requests = []
        let again = try await sync.sync()
        XCTAssertEqual(again, VoiceprintSync.Report(), "nothing changed, nothing sent")
        XCTAssertTrue(server.requests.isEmpty)
        let added = VoiceMath.encode(vector(21)), tv = f.tv
        try await f.database.queue.write { db in
            try db.execute(sql: "INSERT INTO voice_sample(profile_id,kind,embedding,weight,created_at) VALUES(?,'tagged',?,10,10)",
                           arguments: [tv, added])
        }
        let changed = try await sync.sync()
        XCTAssertEqual(changed.sent, [String(f.tv)], "only the changed profile goes")
        XCTAssertGreaterThan(server.profiles[String(f.tv)]!.revision, server.profiles[String(f.annProfile)]!.revision)
        // A new sync object for the same account reads the receipt and sends nothing.
        server.requests = []
        let relaunched = try await makeSync(f, server, defaults: store).sync()
        XCTAssertEqual(relaunched, VoiceprintSync.Report())
    }

    @MainActor func testARemovedProfileIsDeletedOnTheServer() async throws {
        let f = try fixture(), server = FakeVoiceServer()
        let sync = makeSync(f, server, defaults: defaults())
        try await sync.sync()
        let tv = f.tv
        try await f.database.queue.write { db in try db.execute(sql: "DELETE FROM voice_profile WHERE id=?", arguments: [tv]) }
        let report = try await sync.sync()
        XCTAssertEqual(report.deleted, [String(f.tv)])
        XCTAssertEqual(Set(server.profiles.keys), [String(f.annProfile)])
    }

    @MainActor func testAFreshLibraryReplacesTheServersLibrary() async throws {
        let f = try fixture(), server = FakeVoiceServer()
        let sync = makeSync(f, server, defaults: defaults())
        try await sync.sync()
        server.profiles["99"] = (1, [:])  // another numbering's profile, left from the old library
        library = UUID().uuidString
        server.requests = []
        try await sync.sync()
        XCTAssertTrue(server.requests.contains { $0.method == "PUT" && $0.replace }, "the first PUT replaces the old library")
        XCTAssertEqual(server.library, library.lowercased())
        XCTAssertEqual(Set(server.profiles.keys), [String(f.annProfile), String(f.tv)])
    }

    @MainActor func testAServerHoldingAHigherRevisionGetsOneAboveIt() async throws {
        let f = try fixture(), server = FakeVoiceServer()
        server.library = library.lowercased()
        server.profiles[String(f.annProfile)] = (500, [:])  // e.g. before a Restore put an older change_seq back
        let sync = makeSync(f, server, defaults: defaults())
        try await sync.sync()
        XCTAssertEqual(server.profiles[String(f.annProfile)]?.revision, 501)
        XCTAssertEqual(server.profiles[String(f.annProfile)]?.body["person_key"] as? String, String(f.ann))
    }

    @MainActor func testThisIPhoneOnlySendsNothing() async throws {
        let f = try fixture(), server = FakeVoiceServer()
        enabled = false
        let report = try await makeSync(f, server, defaults: defaults()).sync()
        XCTAssertEqual(report, VoiceprintSync.Report())
        XCTAssertTrue(server.requests.isEmpty)
    }

    @MainActor func testAForgottenEnrollmentIsNotUploadedAgain() async throws {
        let f = try fixture(), server = FakeVoiceServer()
        server.forgottenEnrollments = ["enroll-1"]
        let report = try await makeSync(f, server, defaults: defaults()).sync()
        XCTAssertTrue(report.enrollments.isEmpty)
        XCTAssertNil(server.enrollments["enroll-1"])
        XCTAssertEqual(report.sent.count, 2, "the documents still go; the server masks the forgotten sample")
    }

    @MainActor func testANewServerEpochGetsEveryEnrollmentAgain() async throws {
        let f = try fixture(), server = FakeVoiceServer()
        let sync = makeSync(f, server, defaults: defaults())
        try await sync.sync()
        server.profiles = [:]; server.enrollments = [:]; server.library = nil  // the server was started fresh
        sync.noteEpoch("epoch-2")
        let report = try await sync.sync()
        XCTAssertEqual(report.enrollments, ["enroll-1"])
        XCTAssertNotNil(server.enrollments["enroll-1"])
        XCTAssertEqual(server.profiles.count, 2)
    }

    @MainActor func testAnEnrollmentMovingToAnotherProfileKeepsItsAudioOnTheServer() async throws {
        let f = try fixture(), server = FakeVoiceServer()
        let sync = makeSync(f, server, defaults: defaults())
        try await sync.sync()
        // A merge's Undo puts the enrollment on another profile; the old owner has the lower key and goes first.
        let tv = f.tv
        try await f.database.queue.write { db in
            try db.execute(sql: "UPDATE voice_sample SET profile_id=? WHERE enrollment_id='enroll-1'", arguments: [tv])
        }
        let report = try await sync.sync()
        XCTAssertEqual(report.sent, [String(f.annProfile), String(f.tv)])
        XCTAssertEqual(report.enrollments, ["enroll-1"], "sent again before the new owner's document")
        XCTAssertNotNil(server.enrollments["enroll-1"])
        XCTAssertEqual(FakeVoiceServer.enrollmentIDs(server.profiles[String(f.tv)]?.body ?? [:]), ["enroll-1"])
    }

    @MainActor func testPassesNeverOverlap() async throws {
        let f = try fixture(), server = FakeVoiceServer()
        let sync = makeSync(f, server, defaults: defaults())
        async let first = sync.sync()
        async let second = sync.sync()
        let reports = try await [first, second]
        XCTAssertEqual(server.maxInFlight, 1, "the second pass waits for the first")
        XCTAssertEqual(reports.map(\.sent.count).sorted(), [0, 2], "and then finds nothing left to send")
    }

    @MainActor func testInThisIPhoneOnlyADeletedProfileIsStillDeletedOnTheServer() async throws {
        let f = try fixture(), server = FakeVoiceServer()
        let sync = makeSync(f, server, defaults: defaults())
        try await sync.sync()
        enabled = false
        XCTAssertTrue(sync.wantsChanges(), "the server holds documents this phone sent")
        server.requests = []
        let unchanged = try await sync.sync()
        XCTAssertEqual(unchanged, VoiceprintSync.Report())
        XCTAssertTrue(server.requests.isEmpty, "switching to This iPhone only deletes nothing")
        let tv = f.tv
        try await f.database.queue.write { db in try db.execute(sql: "DELETE FROM voice_profile WHERE id=?", arguments: [tv]) }
        let report = try await sync.sync()
        XCTAssertEqual(report.deleted, [String(f.tv)])
        XCTAssertEqual(server.requests.map { "\($0.method) \($0.path)" }, ["DELETE /v1/processing/voices/profiles/\(f.tv)"],
                       "exactly one DELETE, nothing sent")
        XCTAssertEqual(Set(server.profiles.keys), [String(f.annProfile)])
    }

    @MainActor func testDeletingAProfileInvalidatesItsEnrollmentReceipt() async throws {
        let f = try fixture(), server = FakeVoiceServer()
        let sync = makeSync(f, server, defaults: defaults())
        try await sync.sync()
        XCTAssertEqual(sync.receipt.enrollmentOwners["enroll-1"], String(f.annProfile))
        enabled = false
        try await f.database.queue.write { db in
            try db.execute(sql: "DELETE FROM voice_profile WHERE id=?", arguments: [f.annProfile])
        }
        let report = try await sync.sync()
        XCTAssertEqual(report.deleted, [String(f.annProfile)])
        XCTAssertNil(sync.receipt.enrollments["enroll-1"], "Undo must upload the deleted profile's audio again")
        XCTAssertNil(sync.receipt.enrollmentOwners["enroll-1"])
    }

    /// The server sweeps enrollment audio no profile references after an hour, so audio whose profile PUT failed is not
    /// counted as sent: the next pass sends it again with its profile. Until then it is still a server copy.
    @MainActor func testEnrollmentAudioWhoseProfileFailedIsSentAgainWithItsProfile() async throws {
        let f = try fixture(), server = FakeVoiceServer(), store = defaults()
        server.failingProfilePuts = 1
        let sync = makeSync(f, server, defaults: store)
        do {
            _ = try await sync.sync()
            XCTFail("the profile PUT failed")
        } catch {}
        XCTAssertNotNil(server.enrollments["enroll-1"], "the audio went first")
        XCTAssertNil(sync.receipt.enrollments["enroll-1"], "but is not counted as sent without its profile")
        XCTAssertTrue(VoiceprintSync.hasServerCopy(defaults: store, account: "account"), "the server holds it until its sweep")
        server.enrollments = [:]  // the server's orphan sweep removed it
        let report = try await sync.sync()
        XCTAssertEqual(report.enrollments, ["enroll-1"])
        XCTAssertNotNil(server.enrollments["enroll-1"])
        XCTAssertEqual(server.profiles.count, 2)
        XCTAssertNil(sync.receipt.unconfirmed, "its document landed")
    }

    /// Audio whose document never landed stops counting as a server copy once the server has swept it.
    @MainActor func testUnconfirmedEnrollmentAudioStopsCountingAfterTheServerSweptIt() async throws {
        let f = try fixture(), server = FakeVoiceServer(), store = defaults(), clock = WallClock()
        server.failingProfilePuts = 1
        let sync = makeSync(f, server, defaults: store, now: { clock.now })
        do {
            _ = try await sync.sync()
            XCTFail("the profile PUT failed")
        } catch {}
        XCTAssertNotNil(sync.receipt.unconfirmed?["enroll-1"])
        let ann = f.annProfile, tv = f.tv
        try await f.database.queue.write { db in try db.execute(sql: "DELETE FROM voice_profile WHERE id IN (?,?)", arguments: [ann, tv]) }
        clock.now += VoiceprintSync.unconfirmedWindow - 1
        try await sync.sync()
        XCTAssertTrue(VoiceprintSync.hasServerCopy(defaults: store, account: "account"), "not swept yet")
        clock.now += 2
        try await sync.sync()
        XCTAssertNil(sync.receipt.unconfirmed)
        XCTAssertFalse(VoiceprintSync.hasServerCopy(defaults: store, account: "account"))
    }

    @MainActor func testAFailedPassIsTriedAgainWithBackoff() async throws {
        XCTAssertEqual([1, 2, 3, 4, 5, 6].map { VoiceprintSync.retryDelay(failures: $0) }, [30, 60, 120, 240, 300, 300])
        let f = try fixture(), server = FakeVoiceServer(), waits = Waits()
        server.failures = 1
        let sync = makeSync(f, server, defaults: defaults(), sleep: { waits.append($0); await Task.yield() })
        sync.noteChange()
        for _ in 0..<10_000 where sync.receipt.sent.count < 2 { await Task.yield() }  // main-actor state only
        XCTAssertEqual(server.profiles.count, 2, "the pass after the failure sent everything")
        XCTAssertEqual(waits.all, [0, 30], "the debounce, then 30 s after the failure")
    }

    @MainActor func testANewServerEpochSchedulesAFullPassWithoutAVoiceTableChange() async throws {
        let f = try fixture(), server = FakeVoiceServer()
        let sync = makeSync(f, server, defaults: defaults())
        try await sync.sync()
        var listings = 0
        let listed = expectation(description: "the full pass asks the server what it holds")
        server.onRequest = { method, path in
            guard method == "GET", path == "/v1/processing/voices" else { return }
            listings += 1
            if listings == 1 { listed.fulfill() }
        }
        sync.noteEpoch("epoch-2")  // the server's data was started fresh; nothing on the phone changed
        await fulfillment(of: [listed], timeout: 5)
        try await sync.sync()  // after the scheduled pass
        XCTAssertEqual(server.profiles.count, 2, "everything was sent again")
        XCTAssertEqual(listings, 1, "one full pass")
    }

    /// A wall clock the test moves by hand.
    private final class WallClock { var now = Date(timeIntervalSince1970: 1_800_000_000) }

    @MainActor func testTheNextEngineRoundRetriesAFailedPassOnceItsBackoffHasPassed() async throws {
        let f = try fixture(), server = FakeVoiceServer(), clock = WallClock()
        server.failures = 1
        // The retry timer never fires here (as in a suspended app): only `retryFailedPass()` can bring the pass back.
        let sync = makeSync(f, server, defaults: defaults(), sleep: { delay in
            if delay > 0 { try await Task.sleep(for: .seconds(3_600)) }
        }, now: { clock.now })
        sync.noteChange()
        for _ in 0..<10_000 where sync.failures == 0 { await Task.yield() }  // main-actor state only
        XCTAssertEqual(sync.failures, 1)
        let requests = server.requests.count

        clock.now += 29
        sync.retryFailedPass()  // what ServerVoiceprintLink.update does on every engine round
        for _ in 0..<1_000 { await Task.yield() }
        XCTAssertEqual(server.requests.count, requests, "a round inside the 30 s backoff does not retry")

        clock.now += 1
        sync.retryFailedPass()
        // `failures` goes back to 0 only once the whole pass has returned (the receipt fills in during it).
        for _ in 0..<10_000 where sync.failures != 0 { await Task.yield() }  // main-actor state only
        XCTAssertEqual(sync.failures, 0, "the pass finished without an error")
        XCTAssertEqual(server.profiles.count, 2, "the first round after the backoff runs the pass, without the timer")
    }

    @MainActor func testEnrollmentAudioAloneCountsAsVoiceprintsOnTheServerUntilItsDocumentIsDeleted() async throws {
        let f = try fixture(), server = FakeVoiceServer(), store = defaults()
        XCTAssertFalse(VoiceprintSync.hasServerCopy(defaults: store, account: "account"))
        server.failProfilePuts = true
        let sync = makeSync(f, server, defaults: store)
        do {
            _ = try await sync.sync()
            XCTFail("the profile upload fails")
        } catch { }
        XCTAssertEqual(Set(server.enrollments.keys), ["enroll-1"])
        XCTAssertTrue(sync.receipt.sent.isEmpty)
        XCTAssertTrue(VoiceprintSync.hasServerCopy(defaults: store, account: "account"),
                      "enrollment audio comes from a recording, so a Forget of its range has to reach the server")

        server.failProfilePuts = false
        try await sync.sync()
        enabled = false
        let ann = f.annProfile, tv = f.tv
        try await f.database.queue.write { db in try db.execute(sql: "DELETE FROM voice_profile WHERE id IN (?,?)", arguments: [ann, tv]) }
        let report = try await sync.sync()
        XCTAssertEqual(Set(report.deleted), [String(ann), String(tv)])
        XCTAssertFalse(VoiceprintSync.hasServerCopy(defaults: store, account: "account"),
                       "with every document deleted, the server dropped their enrollment audio too")
    }
}
