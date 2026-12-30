import XCTest
import GRDB
@testable import Recap

/// The engine's wiring of track 1.5's `VoiceprintSync`: the setting and the stored `/v1/me` epoch reach it every round,
/// and the voice tables are watched in server modes plus the deletions-only pass in This iPhone only.
@MainActor final class ServerVoiceprintLinkTests: XCTestCase {
    private final class Recorder { var calls: [(ServerProcessingMode, String?)] = [] }

    func testEveryRoundHandsTheVoiceprintSyncTheSettingAndTheStoredEpoch() async throws {
        let recorder = Recorder()
        let f = try ServerProcessingFixture(test: self, mode: .iphone, voiceprints: { recorder.calls.append(($0, $1)) })
        _ = await f.engine.tick()
        XCTAssertEqual(f.server.calls, [], "This iPhone only: still no server call")
        try f.execute("INSERT OR REPLACE INTO profile(id,uid,display_name,color,created_at,upload_on_cellular,server_epoch) VALUES(1,'fixture-profile','Recap','Cyan',0,1,'epoch-2')")
        try f.setMode(.serverOnly)
        _ = await f.engine.tick()
        XCTAssertEqual(recorder.calls.map { $0.0 }, [.iphone, .serverOnly])
        XCTAssertEqual(recorder.calls.map { $0.1 }, [nil, "epoch-2"])
    }

    func testAfterARelaunchInThisIPhoneOnlyTheEngineStillRunsTheDeletionsOnlyPass() async throws {
        let f = try ServerProcessingFixture(test: self, mode: .iphone)
        let server = FakeVoiceServer(), suite = "link-\(UUID().uuidString)"
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        // An earlier launch sent profile 7 in a server mode; the setting is now This iPhone only and the app restarted,
        // so the link starts out nil. The phone no longer has profile 7.
        store.set(try JSONEncoder().encode(VoiceprintSync.Receipt(sent: ["7": 1])), forKey: "voiceprints.account")
        let deleted = expectation(description: "the deletions-only pass deletes profile 7 on the server")
        server.onRequest = { method, path in
            if method == "DELETE", path == "/v1/processing/voices/profiles/7" { deleted.fulfill() }
        }
        let update = ServerVoiceprintLink.updater(database: f.database, session: { nil }, makeSync: {
            VoiceprintSync(database: f.database, http: server, baseURL: URL(string: "https://recap.test")!,
                           session: { AccountSession(token: "token", accountID: "account", appleUser: "apple", created: false) },
                           enabled: { false }, defaults: store, debounce: 0, sleep: { _ in })
        })
        update(.iphone, nil)  // the engine's first round after the relaunch
        await fulfillment(of: [deleted], timeout: 5)
        XCTAssertEqual(server.requests.map { "\($0.method) \($0.path)" }, ["DELETE /v1/processing/voices/profiles/7"],
                       "This iPhone only: the DELETE and nothing else")
    }

    func testThisIPhoneOnlyWatchesVoiceDeletesOnlyWhileSyncWantsChanges() async throws {
        let f = try ServerProcessingFixture(test: self, mode: .iphone)
        let sync = VoiceprintSync(database: f.database, http: FakeAccountHTTP(), baseURL: URL(string: "https://recap.invalid")!,
                                  session: { ServerProcessingFixture.session }, enabled: { false }, defaults: f.defaults,
                                  debounce: 0, sleep: { _ in })
        var wantsChanges = true
        var changes = 0
        // GRDB delivers observed changes from its own queue: each step waits for the delivery itself.
        var delivered: XCTestExpectation?
        let link = ServerVoiceprintLink(database: f.database, sync: sync, wantsChanges: { wantsChanges },
                                        noteChange: { changes += 1; delivered?.fulfill(); delivered = nil })
        try f.execute("INSERT INTO voice_profile(kind,reason,created_at,updated_at) VALUES('non_person','media',1,1)")
        let first = expectation(description: "the observation's first value")
        delivered = first
        link.update(mode: .iphone, epoch: "epoch-1")
        XCTAssertTrue(link.watching, "the deletions-only pass must keep its voice-table observation")
        XCTAssertNil(sync.receipt.epoch, "This iPhone only passes nothing on")
        await fulfillment(of: [first], timeout: 5)
        let deleted = expectation(description: "the delete reaches noteChange")
        delivered = deleted
        try f.execute("DELETE FROM voice_profile")
        await fulfillment(of: [deleted], timeout: 5)
        XCTAssertEqual(changes, 2)

        wantsChanges = false
        let running = try XCTUnwrap(link.observation)
        link.update(mode: .iphone, epoch: "epoch-1")
        XCTAssertFalse(link.watching)
        await running.value  // the watch has ended: nothing is left that could call noteChange
        try f.execute("INSERT INTO voice_profile(kind,reason,created_at,updated_at) VALUES('non_person','media',2,2)")
        try f.execute("DELETE FROM voice_profile")
        XCTAssertEqual(changes, 2, "without a pending deletions-only pass, voice changes do nothing")

        wantsChanges = true
        link.update(mode: .serverFallback, epoch: "epoch-1")
        XCTAssertTrue(link.watching)
        XCTAssertEqual(sync.receipt.epoch, "epoch-1")
        link.update(mode: .serverOnly, epoch: "epoch-1")
        XCTAssertTrue(link.watching)
        link.update(mode: .iphone, epoch: "epoch-1")
        XCTAssertTrue(link.watching, "switching to This iPhone only keeps watching while the deletions-only pass wants changes")
        wantsChanges = false
        link.update(mode: .iphone, epoch: "epoch-1")
        XCTAssertFalse(link.watching, "and stops once it no longer does")
    }
}
