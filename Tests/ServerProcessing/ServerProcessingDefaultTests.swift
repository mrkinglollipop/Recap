import XCTest
import GRDB
@testable import Recap

/// "Where Recap does its work" defaults to Server only, which never falls back to the iPhone after server setup.
final class ServerProcessingDefaultTests: XCTestCase {
    private let start = Int64(ServerProcessingFixture.start)
    private var account: String { ServerProcessingFixture.session.accountID }

    /// A fixture whose owner never chose: no `processing.where` row at all, as on every phone before this setting.
    private func neverChose() throws -> ServerProcessingFixture {
        let f = try ServerProcessingFixture(test: self, mode: .iphone)
        try f.execute("DELETE FROM setting WHERE key=?", [ServerProcessingMode.settingKey])
        return f
    }
    private func storedSetting(_ f: ServerProcessingFixture) throws -> String? {
        try f.database.queue.read { try AccountSettings.object($0, forKey: ServerProcessingMode.settingKey) as? String }
    }

    func testHostedAccountDoesNotUseTheLegacyRecordingUploadMode() throws {
        let f = try neverChose()
        var hosted = ServerProcessingFixture.session
        hosted.issuingOrigin = URL(string: "https://cloud.example.org")
        f.defaults.set(true, forKey: ServerProcessingEngine.readyKey(account))
        let hostedMode = try f.write { db in
            try ServerProcessingEngine.modeInForce(db, defaults: f.defaults, session: { hosted })
        }
        let ordinaryMode = try f.write { db in
            try ServerProcessingEngine.modeInForce(db, defaults: f.defaults, session: { ServerProcessingFixture.session })
        }
        XCTAssertEqual(hostedMode, .iphone)
        XCTAssertEqual(ordinaryMode, .serverOnly)
    }

    func testTheRule() {
        XCTAssertEqual(ServerProcessingMode.resolved(nil, serverReady: false, onDeviceOnly: false), .iphone, "no choice, no ready server: as today")
        XCTAssertEqual(ServerProcessingMode.resolved(nil, serverReady: true, onDeviceOnly: false), .serverOnly, "no choice, ready server")
        XCTAssertEqual(ServerProcessingMode.resolved(nil, serverReady: true, onDeviceOnly: true), .iphone, "On-Device Only is a choice")
        XCTAssertEqual(ServerProcessingMode.resolved("iphone", serverReady: true, onDeviceOnly: false), .iphone, "an explicit iPhone choice wins")
        XCTAssertEqual(ServerProcessingMode.resolved("server_only", serverReady: false, onDeviceOnly: false), .serverOnly)
        XCTAssertEqual(ServerProcessingMode.resolved("server_only", serverReady: true, onDeviceOnly: true), .iphone,
                       "On-Device Only wins over a mode chosen in Where Recap Does Its Work (STT-3)")
        XCTAssertEqual(ServerProcessingMode.resolved("server_fallback", serverReady: true, onDeviceOnly: true), .iphone)
        XCTAssertEqual(ServerProcessingMode.resolved("server_fallback", serverReady: true, onDeviceOnly: false), .serverFallback)
        XCTAssertEqual(ServerProcessingMode.resolved("a-later-mode", serverReady: true, onDeviceOnly: false), .iphone, "an unknown choice never uploads")
        XCTAssertNil(ServerProcessingMode.choice(nil))
    }

    /// On-Device Only is the owner's explicit privacy choice: an owner who never chose gets This iPhone only, even with a
    /// server that has been ready here, and nothing goes to the server: no ask, no claim, no upload. Turning it off
    /// brings the default back.
    func testNoChoiceWithOnDeviceOnlyStaysOnThisIPhoneAndUploadsNothing() async throws {
        let f = try neverChose()
        try f.write { try AccountSettings.set($0, value: true, forKey: ServerProcessingMode.onDeviceOnlyKey) }
        _ = await f.engine.tick()
        XCTAssertEqual(try f.engine.configuredMode(), .iphone)
        XCTAssertEqual(f.server.calls, [], "the server is not even asked whether it is ready")
        XCTAssertFalse(ServerProcessingEngine.serverReady(defaults: f.defaults, account: account))

        // A server that was ready here before On-Device Only went on changes nothing either.
        f.defaults.set(true, forKey: ServerProcessingEngine.readyKey(account))
        f.defaults.set(true, forKey: ServerProcessingEngine.availableKey(account))
        _ = await f.engine.tick()
        XCTAssertEqual(try f.engine.configuredMode(), .iphone)
        XCTAssertEqual(try f.int("SELECT COUNT(*) FROM server_processing"), 0, "nothing claimed")
        XCTAssertFalse(f.server.calls.contains("begin"), "nothing uploaded")
        let presence = ServerProcessingEngine.presence(database: f.database, account: account, defaults: f.defaults, now: f.clock)
        XCTAssertEqual(presence.mode, .iphone, "Settings ticks This iPhone only")
        XCTAssertEqual(presence.state, .iphone)
        XCTAssertNil(presence.choice, "the default is never written")
        let inForce = try f.write { db in // the fixture's synchronous transaction (an async test would pick GRDB's async read)
            try ServerProcessingEngine.modeInForce(db, defaults: f.defaults, session: { ServerProcessingFixture.session })
        }
        XCTAssertEqual(inForce, .iphone, "the phone's voice pass follows it too")
        try await f.coordinator.catchUp()
        XCTAssertEqual(try f.chunkEngines(), ["fake"], "this iPhone transcribes, as today")

        try f.write { try AccountSettings.set($0, value: false, forKey: ServerProcessingMode.onDeviceOnlyKey) }
        XCTAssertEqual(try f.engine.configuredMode(), .serverOnly, "with On-Device Only off, the default is Server only again")
        XCTAssertNil(try storedSetting(f))
    }

    func testNoChoiceAndAReadyServerMeansServerOnlyWithoutWritingTheSetting() async throws {
        let f = try neverChose()
        XCTAssertEqual(try f.engine.configuredMode(), .iphone, "before the server has answered: as today")

        _ = await f.engine.tick()

        XCTAssertTrue(ServerProcessingEngine.serverReady(defaults: f.defaults, account: account))
        XCTAssertEqual(try f.engine.configuredMode(), .serverOnly)
        XCTAssertNil(try storedSetting(f), "the default is never written: the owner still never chose")
        XCTAssertEqual(try f.processingState(), "queued", "the recording went to the server in the same round")
        XCTAssertEqual(f.server.settingsModes, ["server_only"], "the server learns the mode")
        try await f.coordinator.catchUp()
        XCTAssertEqual(try f.chunkEngines(), [])
        XCTAssertEqual(f.phoneEngines, 0, "the phone's speech model never loaded")
    }

    func testNoChoiceAndAnUnavailableServerStaysOnThisIPhone() async throws {
        let f = try neverChose()
        f.server.capabilitiesAnswer.processing = false
        _ = await f.engine.tick()
        XCTAssertEqual(try f.engine.configuredMode(), .iphone)
        XCTAssertEqual(try f.int("SELECT COUNT(*) FROM server_processing"), 0)
        XCTAssertFalse(f.server.calls.contains("begin"))
        try await f.coordinator.catchUp()
        XCTAssertEqual(try f.chunkEngines(), ["fake"], "exactly as today")
    }

    /// `processing: true` only says the server holds its key; a worker that is down does not make the server ready.
    func testNoChoiceAndADownWorkerStaysOnThisIPhoneAndAsksAgain() async throws {
        let f = try neverChose()
        f.server.worker = "down"
        _ = await f.engine.tick()
        XCTAssertEqual(try f.engine.configuredMode(), .iphone)
        XCTAssertEqual(try f.int("SELECT COUNT(*) FROM server_processing"), 0)

        f.server.worker = "idle"
        _ = await f.engine.tick()
        XCTAssertEqual(f.server.calls.filter { $0 == "status" }.count, 2, "a down worker is asked again next round")
        XCTAssertEqual(try f.engine.configuredMode(), .serverOnly)
    }

    func testNoChoiceAndNoServerAnswerStaysOnThisIPhone() async throws {
        let f = try neverChose()
        f.server.down = true
        _ = await f.engine.tick()
        XCTAssertEqual(try f.engine.configuredMode(), .iphone)
        XCTAssertFalse(ServerProcessingEngine.serverReady(defaults: f.defaults, account: account))
        f.state.signedIn = false
        f.server.down = false
        _ = await f.engine.tick()
        XCTAssertEqual(try f.engine.configuredMode(), .iphone, "no account, no server: as today")
    }

    func testAnExplicitIPhoneChoiceWinsOverAReadyServer() async throws {
        let f = try ServerProcessingFixture(test: self, mode: .iphone)
        f.defaults.set(true, forKey: ServerProcessingEngine.readyKey(account))
        XCTAssertEqual(try f.engine.configuredMode(), .iphone)
        _ = await f.engine.tick()
        XCTAssertEqual(f.server.calls, [], "This iPhone only, chosen: no server call")
        XCTAssertEqual(try storedSetting(f), "iphone", "never rewritten")
        try await f.coordinator.catchUp()
        XCTAssertEqual(try f.chunkEngines(), ["fake"])
    }

    func testAnExplicitServerOnlyChoiceStaysWhateverTheServerSays() async throws {
        let f = try ServerProcessingFixture(test: self, mode: .serverOnly)
        XCTAssertEqual(try f.engine.configuredMode(), .serverOnly)
        _ = await f.engine.tick()
        XCTAssertEqual(try storedSetting(f), "server_only")
        XCTAssertEqual(try f.processingState(), "queued")
        XCTAssertTrue(ServerProcessingEngine.serverReady(defaults: f.defaults, account: account),
                      "a chosen server mode learns that the server is ready too")

        // The server later says it does not process now: a chosen Server only keeps waiting, as the default does.
        f.server.capabilitiesAnswer.processing = false
        let relaunched = ServerProcessingEngine(repository: f.repository, defaults: f.defaults,
                                                session: { ServerProcessingFixture.session }, makeAPI: { _ in f.server },
                                                clock: { f.clock }, sleep: { _ in }, autoRun: false)
        _ = await relaunched.tick()
        XCTAssertEqual(try f.processingState(), "queued")
        XCTAssertEqual(f.server.releases.count, 0)
        try await f.coordinator.catchUp()
        XCTAssertEqual(try f.chunkEngines(), [])
    }

    /// Once the server has been ready here, Server only (the default) waits through every kind of outage and refusal and
    /// never processes on the phone: no network for hours, a lease long expired, a server that says it does not process
    /// now, a busy worker. The recording goes to the server when it answers again.
    func testServerOnlyNeverFallsBackOnceTheServerWasReady() async throws {
        let f = try neverChose()
        _ = await f.engine.tick()
        let job = try f.job()

        f.server.down = true
        for _ in 0..<6 {
            f.advance(minutes: 30)
            _ = await f.engine.tick()
            try await f.coordinator.catchUp()
        }
        XCTAssertEqual(try f.processingState(), "queued", "three hours unreachable, lease long past: still the server's")
        let presence = ServerProcessingEngine.presence(database: f.database, account: account, defaults: f.defaults, now: f.clock)
        XCTAssertEqual(presence.state, .waiting, "Settings and Home say it is waiting")
        XCTAssertEqual(presence.waiting, 1)

        // The server answers again but says it does not process now (its key missing): still waiting, not the phone's.
        f.server.down = false
        f.server.capabilitiesAnswer.processing = false
        let relaunched = ServerProcessingEngine(repository: f.repository, defaults: f.defaults,
                                                session: { ServerProcessingFixture.session }, makeAPI: { _ in f.server },
                                                clock: { f.clock }, sleep: { _ in }, autoRun: false)
        _ = await relaunched.tick()
        XCTAssertEqual(try relaunched.configuredMode(), .serverOnly, "the default does not flip back once the server was ready")
        XCTAssertEqual(try f.processingState(), "queued")
        XCTAssertEqual(f.server.releases.count, 0, "nothing is taken back")
        try await f.coordinator.catchUp()
        XCTAssertEqual(try f.chunkEngines(), [])
        XCTAssertEqual(f.phoneEngines, 0)

        // A busy server finishes later: its text lands, the phone never transcribed.
        f.server.event(job, "done")
        f.server.results[job] = try f.resultBody(job: job, pieces: [(start + 100, start + 2_000, "server words")])
        _ = await f.engine.tick()
        XCTAssertEqual(try f.chunkTexts(), ["server words"])
        XCTAssertEqual(try f.chunkEngines(), ["recap-server"])
    }

    /// A recording that closes while the server is down still goes to it (claimed, then waiting), never to the phone.
    /// STT-3: On-Device Only takes over the server's work and stops uploads. It preserves the previous
    /// choice so that turning it off restores the selected server mode.
    func testOnDeviceOnlyWinsOverAChosenServerMode() async throws {
        let f = try ServerProcessingFixture(test: self, mode: .serverOnly)
        _ = await f.engine.tick()
        let job = try f.job()
        XCTAssertEqual(try f.processingState(), "queued")

        try f.write { try AccountSettings.set($0, value: true, forKey: ServerProcessingMode.onDeviceOnlyKey) }
        XCTAssertEqual(try f.engine.configuredMode(), .iphone)
        let inForce = try f.write { db in
            try ServerProcessingEngine.modeInForce(db, defaults: f.defaults, session: { ServerProcessingFixture.session })
        }
        XCTAssertEqual(inForce, .iphone, "the phone's voice pass and server recaps follow it too")
        _ = await f.engine.tick()
        XCTAssertEqual(f.server.releases.map { $0.job }, [job])
        XCTAssertEqual(f.server.releases.map { $0.reason }, ["mode-change"])
        try await f.coordinator.catchUp()
        XCTAssertEqual(try f.chunkEngines(), ["fake"], "this iPhone transcribes it")
        let begins = f.server.calls.filter { $0 == "begin" }.count
        let later = try f.addSegment(after: 3_600_000)  // a new recording while the switch is on
        _ = await f.engine.tick()
        XCTAssertEqual(f.server.calls.filter { $0 == "begin" }.count, begins, "nothing more is uploaded")
        XCTAssertNil(try f.string("SELECT state FROM server_processing WHERE segment_id=?", [later.segment]), "not claimed for the server")
        let presence = ServerProcessingEngine.presence(database: f.database, account: account, defaults: f.defaults, now: f.clock)
        XCTAssertEqual(presence.choice, .serverOnly, "the choice is kept")
        XCTAssertEqual(presence.mode, .iphone, "Settings ticks This iPhone only")
        XCTAssertNotNil(ServerProcessingWording.unavailableNotice(presence), "and says why")
        XCTAssertEqual(try storedSetting(f), "server_only")

        try f.write { try AccountSettings.set($0, value: false, forKey: ServerProcessingMode.onDeviceOnlyKey) }
        XCTAssertEqual(try f.engine.configuredMode(), .serverOnly, "with On-Device Only off, the choice is back")
    }

    func testServerOnlyClaimsNewRecordingsWhileTheServerIsDown() async throws {
        let f = try neverChose()
        f.defaults.set(true, forKey: ServerProcessingEngine.readyKey(account))
        f.defaults.set(false, forKey: ServerProcessingEngine.availableKey(account))
        f.server.down = true
        _ = await f.engine.tick()
        XCTAssertEqual(try f.processingState(), "uploading")
        try await f.coordinator.catchUp()
        XCTAssertEqual(try f.chunkEngines(), [], "the phone leaves it for the server")
    }

    /// The phone's voice pass and the recap's speaker wait follow the default too: in Server only the voices of the
    /// server's text wait for the server, and a first recap does not wait an hour for labels that never come.
    func testTheDefaultReachesTheDiarizationCondition() throws {
        let defaults = UserDefaults(suiteName: "srv-default-" + UUID().uuidString)!
        let database = try RecapDatabase(path: ":memory:")
        let session: () -> AccountSession? = { ServerProcessingFixture.session }
        try database.queue.read { db in
            XCTAssertEqual(try ServerProcessingEngine.modeInForce(db, defaults: defaults, session: session), .iphone)
        }
        defaults.set(true, forKey: ServerProcessingEngine.readyKey(account))
        try database.queue.read { db in
            XCTAssertEqual(try ServerProcessingEngine.modeInForce(db, defaults: defaults, session: session), .serverOnly)
            XCTAssertEqual(try ServerProcessingEngine.modeInForce(db, defaults: defaults, session: { nil }), .iphone, "no account")
        }
        XCTAssertTrue(ServerProcessingSchema.diarizationCondition(segment: "s.id", mode: .serverOnly).contains("voices_waiting"))
        XCTAssertFalse(ServerProcessingSchema.diarizationCondition(segment: "s.id", mode: .serverFallback).contains("voices_waiting"))
    }
}
