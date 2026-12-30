import XCTest
import GRDB
@testable import Recap

/// SHR1: what a shared recap carries, and the requests the app sends.
final class RecapSharingTests: XCTestCase {
    private final class RecordingHTTP: AccountHTTPTransport {
        var requests: [URLRequest] = []
        var status = 200
        var body = Data("{}".utf8)
        func data(for request: URLRequest) async throws -> (Data, URLResponse) {
            requests.append(request)
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
            return (body, response)
        }
    }

    private func line(_ text: String, speaker: String?, at start: Int64) -> ProcessingStore.TranscriptLine {
        ProcessingStore.TranscriptLine(segmentID: 1, segmentUID: "s", startTime: start, endTime: start + 1000, text: text, speaker: speaker)
    }

    func testTranscriptNamesTheOwnerAndDropsBlankLines() {
        let lines = [line("Footings Friday.", speaker: "Me", at: 1_000), line("  ", speaker: "Dan", at: 2_000),
                     line("Sounds good.", speaker: "Dan", at: 3_000)]
        let shared = SharedRecapBuilder.transcript(lines, start: 500, ownerName: "Marcus")
        XCTAssertEqual(shared, [SharedTranscriptLine(speaker: "Marcus", text: "Footings Friday.", startMs: 500),
                                SharedTranscriptLine(speaker: "Dan", text: "Sounds good.", startMs: 2_500)])
    }

    // Audit 2: a Forget, hide or delete must reach family phones at once, not when a new recap is written.
    func testHiddenStopsAndARemovedRecapGoesOutAsUpdating() {
        XCTAssertEqual(SharedRecapSync.plan(hidden: true, hasFinalRecap: true, isRewriting: false), .stop)
        XCTAssertEqual(SharedRecapSync.plan(hidden: true, hasFinalRecap: false, isRewriting: false), .stop)
        // A Forget deletes the recap: the family's copy is replaced now.
        XCTAssertEqual(SharedRecapSync.plan(hidden: false, hasFinalRecap: false, isRewriting: false), .updating)
        XCTAssertEqual(SharedRecapSync.plan(hidden: false, hasFinalRecap: false, isRewriting: true), .updating)
        // A Redo keeps the readable recap until the new one replaces it.
        XCTAssertEqual(SharedRecapSync.plan(hidden: false, hasFinalRecap: true, isRewriting: true), .keep)
        XCTAssertEqual(SharedRecapSync.plan(hidden: false, hasFinalRecap: true, isRewriting: false), .recap)
    }

    // Codex P2 on #249: a temporary payload never changes the choices the server stores for the share.
    func testATranscriptShareAlwaysSendsATranscript() {
        let line = SharedTranscriptLine(speaker: nil, text: "x", startMs: 0)
        XCTAssertEqual(SharedRecapSync.transcript(nil, included: true), [])
        XCTAssertEqual(SharedRecapSync.transcript([line], included: true), [line])
        XCTAssertNil(SharedRecapSync.transcript([line], included: false))
    }

    func testUpdatingDocumentKeepsNoRecapText() {
        var card = RecapConversation(id: "c", startMilliseconds: 1_000, endMilliseconds: 61_000, lines: [])
        card.aiTitle = "Surprise party for Dan"; card.aiGist = "Keep the party a secret."
        let document = SharedRecapBuilder.updating(card, placeName: "Home")
        XCTAssertEqual(document.title, "Updating recap…")
        XCTAssertEqual(document.updating, true)  // the server serves no audio for it
        XCTAssertNil(document.gist)
        XCTAssertEqual(document.sections, [])
        XCTAssertEqual(document.startedAt, 1_000); XCTAssertEqual(document.endedAt, 61_000); XCTAssertEqual(document.placeName, "Home")
    }

    func testSharedRecapNamesWhoseRecapItIs() {
        let recap = SharedRecap(id: "1", from: "Marcus", memberId: "m", sharedAt: 1, updatedAt: 2,
                                document: SharedRecapDocument(title: "Deck", startedAt: 1, endedAt: 2, timeKnown: true),
                                transcript: nil, audio: false)
        XCTAssertEqual(recap.ownerLine, "Marcus’s recap")
        XCTAssertTrue(SharedRecapView.meta(recap, includePlace: false).hasPrefix("Marcus’s recap · "))
    }

    func testStopSharingSendsNoContent() async throws {
        let http = RecordingHTTP()
        let transport = RecapSharingHTTP(baseURL: URL(string: "https://recap.example")!, http: http)
        let document = SharedRecapDocument(title: "Deck", startedAt: 1, endedAt: 2, timeKnown: true)
        try await transport.share(conversationID: "42", members: [], document: document,
                                  transcript: [SharedTranscriptLine(speaker: nil, text: "x", startMs: 0)], audio: true, token: "t")
        let request = try XCTUnwrap(http.requests.first)
        XCTAssertEqual(request.httpMethod, "PUT")
        XCTAssertEqual(request.url?.path, "/v1/shares/42")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer t")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(request.httpBody)) as? [String: Any])
        XCTAssertEqual(body["members"] as? [String], [])
        XCTAssertNil(body["document"]); XCTAssertNil(body["transcript"])
        XCTAssertEqual(body["audio"] as? Bool, false)
    }

    func testRenameSendsTheNameToEveryLink() async throws {
        let http = RecordingHTTP()
        let transport = RecapSharingHTTP(baseURL: URL(string: "https://recap.example")!, http: http)
        try await transport.rename(name: "Marcus", token: "t")
        let request = try XCTUnwrap(http.requests.first)
        XCTAssertEqual(request.httpMethod, "PUT")
        XCTAssertEqual(request.url?.path, "/v1/family/name")
        let data = try XCTUnwrap(request.httpBody)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(body["name"] as? String, "Marcus")
    }

    func testOnlyDigitsAndUUIDsBecomePaths() async {
        let http = RecordingHTTP()
        let transport = RecapSharingHTTP(baseURL: URL(string: "https://recap.example")!, http: http)
        do {
            try await transport.share(conversationID: "../me", members: [], document: nil, transcript: nil, audio: false, token: "t")
            XCTFail("A non-numeric id must not be sent")
        } catch { XCTAssertEqual(error as? SharingError, .notFound) }
        do {
            try await transport.remove(member: "../../me", token: "t")
            XCTFail("A non-UUID member must not be sent")
        } catch { XCTAssertEqual(error as? SharingError, .notFound) }
        XCTAssertTrue(http.requests.isEmpty)
    }

    func testJoinErrorsAreNamed() async {
        let http = RecordingHTTP()
        let transport = RecapSharingHTTP(baseURL: URL(string: "https://recap.example")!, http: http)
        http.status = 404; http.body = Data(#"{"error":"invite-not-found"}"#.utf8)
        do { _ = try await transport.join(code: "ABCD2345", name: "S", token: "t"); XCTFail("expected a refusal") }
        catch { XCTAssertEqual(error as? SharingError, .inviteNotFound) }
        http.status = 409; http.body = Data(#"{"error":"own-invite"}"#.utf8)
        do { _ = try await transport.join(code: "ABCD2345", name: "S", token: "t"); XCTFail("expected a refusal") }
        catch { XCTAssertEqual(error as? SharingError, .ownInvite) }
    }

    func testSharedRecapDecodesTheServerShape() throws {
        let json = #"""
        {"shared":[{"id":"6f1c7d4e-8a52-4a3b-9c1e-2d3f4a5b6c7d","from":"Marcus","memberId":"1b2c3d4e-5f60-4718-9a0b-c1d2e3f4a5b6",
          "sharedAt":1,"updatedAt":2,"audio":false,"transcript":null,
          "document":{"title":"Deck plans","startedAt":1768006800000,"endedAt":1768007800000,"timeKnown":true,"gist":"Footings **Friday**.",
                      "sections":[{"title":"To do: Marcus","points":[{"text":"Order lumber","subpoints":[]}]}]}}]}
        """#
        struct Incoming: Decodable { let shared: [SharedRecap] }
        let recap = try XCTUnwrap(JSONDecoder().decode(Incoming.self, from: Data(json.utf8)).shared.first)
        XCTAssertEqual(recap.from, "Marcus")
        XCTAssertEqual(recap.document.sections.first?.title, "To do: Marcus")
        XCTAssertNil(recap.transcript)
        XCTAssertEqual(SharedAudioPlayer.fileExtension("audio/mp4"), "m4a")
    }

    func testOneUnreadableShareDoesNotHideTheOthers() async throws {
        let http = RecordingHTTP()
        http.body = Data(#"""
        {"shared":[{"id":"6f1c7d4e-8a52-4a3b-9c1e-2d3f4a5b6c7d","from":"Marcus","memberId":"1b2c3d4e-5f60-4718-9a0b-c1d2e3f4a5b6",
          "sharedAt":1,"updatedAt":2,"audio":false,"document":{"title":"Broken","startedAt":1}},
         {"id":"7f1c7d4e-8a52-4a3b-9c1e-2d3f4a5b6c7d","from":"Marcus","memberId":"1b2c3d4e-5f60-4718-9a0b-c1d2e3f4a5b6",
          "sharedAt":1,"updatedAt":2,"audio":false,
          "document":{"title":"Deck plans","startedAt":1,"endedAt":2,"timeKnown":true,"sections":[]}}]}
        """#.utf8)
        let transport = RecapSharingHTTP(baseURL: URL(string: "https://recap.example")!, http: http)
        let shared = try await transport.incoming(token: "t")
        XCTAssertEqual(shared.map(\.document.title), ["Deck plans"])
    }
}

/// Your Name reaches family links once the server accepts it, even when it was changed offline before a relaunch.
@MainActor final class RecapSharingNameTests: XCTestCase {
    private final class FamilyServer: SharingTransport {
        var online = true
        var gateRenames = false
        var renames: [String] = []
        var invites: [(name: String, token: String)] = []
        var joins: [(code: String, name: String, token: String)] = []
        var shares: [(conversationID: String, members: [String], document: SharedRecapDocument?, transcript: [SharedTranscriptLine]?, token: String)] = []
        private var entered: [Int: CheckedContinuation<Void, Never>] = [:]
        private var releases: [Int: CheckedContinuation<Void, Error>] = [:]
        let member = FamilyMember(id: "m1", name: "Nora", since: 1)
        func family(token: String) async throws -> [FamilyMember] { [member] }
        func invite(name: String, token: String) async throws -> FamilyInvite {
            invites.append((name, token))
            return FamilyInvite(code: "ABCD1234", expiresAt: 100)
        }
        func join(code: String, name: String, token: String) async throws -> FamilyMember {
            joins.append((code, name, token))
            return member
        }
        func remove(member: String, token: String) async throws {}
        func rename(name: String, token: String) async throws {
            renames.append(name)
            let call = renames.count
            if gateRenames {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    releases[call] = continuation
                    entered.removeValue(forKey: call)?.resume()
                }
                return
            }
            guard online else { throw URLError(.notConnectedToInternet) }
        }
        func waitForRename(_ call: Int) async {
            if releases[call] != nil { return }
            await withCheckedContinuation { entered[call] = $0 }
        }
        func finishRename(_ call: Int, error: Error? = nil) {
            guard let continuation = releases.removeValue(forKey: call) else { return }
            if let error { continuation.resume(throwing: error) } else { continuation.resume() }
        }
        func outgoing(token: String) async throws -> [OutgoingShare] { [] }
        func share(conversationID: String, members: [String], document: SharedRecapDocument?,
                   transcript: [SharedTranscriptLine]?, audio: Bool, token: String) async throws {
            shares.append((conversationID, members, document, transcript, token))
        }
        func incoming(token: String) async throws -> [SharedRecap] { [] }
        func audioManifest(share: String, token: String) async throws -> SharedAudioManifest { throw SharingError.notFound }
        func audioSegment(share: String, index: Int, token: String) async throws -> Data { throw SharingError.notFound }
    }

    private struct WriterHold {
        let release: DispatchSemaphore
        let finished: DispatchSemaphore
    }

    private final class WriteController: @unchecked Sendable {
        private let lock = NSLock()
        private let settings: AccountSettings
        private var shouldFail: (String, String) -> Bool = { _, _ in false }
        private var attemptCount = 0
        private var gatedCall: Int?
        private var entered = DispatchSemaphore(value: 0)
        private var release = DispatchSemaphore(value: 0)
        private var gatedResult = true

        init(settings: AccountSettings) {
            self.settings = settings
        }

        var attempts: Int {
            lock.lock(); defer { lock.unlock() }
            return attemptCount
        }

        func setFailure(_ predicate: @escaping (String, String) -> Bool) {
            lock.lock(); shouldFail = predicate; lock.unlock()
        }

        func gate(call: Int) {
            lock.lock()
            gatedCall = call
            entered = DispatchSemaphore(value: 0)
            release = DispatchSemaphore(value: 0)
            lock.unlock()
        }

        func waitForGate() -> Bool {
            lock.lock(); let sem = entered; lock.unlock()
            return sem.wait(timeout: .now() + .seconds(5)) == .success
        }

        func releaseGate(succeed: Bool) {
            lock.lock()
            gatedResult = succeed
            let sem = release
            lock.unlock()
            sem.signal()
        }

        func write(_ value: String, forKey key: String) -> Bool {
            lock.lock()
            attemptCount += 1
            let call = attemptCount
            let isGated = gatedCall == call
            let fail = shouldFail(value, key)
            let enteredSem = entered
            let releaseSem = release
            lock.unlock()
            if isGated {
                enteredSem.signal()
                _ = releaseSem.wait(timeout: .now() + .seconds(5))
                lock.lock()
                let allow = gatedResult
                lock.unlock()
                if !allow { return false }
            }
            if fail { return false }
            return settings.set(value, forKey: key)
        }
    }

    private let session = AccountSession(token: "fixture-session", accountID: "fixture-account", appleUser: "fixture", created: false)
    private let refreshedSession = AccountSession(token: "fresh-session", accountID: "fixture-account", appleUser: "fixture", created: false)
    private let otherSession = AccountSession(token: "other-session", accountID: "other-account", appleUser: "other", created: false)

    private func makeDiskDatabase() throws -> (URL, RecapDatabase) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sharing-name-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let database = try RecapDatabase(path: directory.appendingPathComponent("recap.sqlite").path)
        let queue = database.queue
        addTeardownBlock {
            try? queue.close()
            try? FileManager.default.removeItem(at: directory)
        }
        return (directory, database)
    }

    private func holdWriter(on database: RecapDatabase) async -> WriterHold {
        let release = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        await withCheckedContinuation { (entered: CheckedContinuation<Void, Never>) in
            database.queue.asyncWriteWithoutTransaction { _ in
                entered.resume()
                // Bounded wait so a synchronous main-thread write fails the assertion instead of deadlocking.
                _ = release.wait(timeout: .now() + .seconds(5))
                finished.signal()
            }
        }
        return WriterHold(release: release, finished: finished)
    }

    /// A fresh model over the same stored account, as after a relaunch, with one family link. `name` is typed into
    /// Your Name first; nil keeps the name already stored.
    private func launch(_ database: RecapDatabase, _ settings: AccountSettings, _ server: FamilyServer,
                        root: URL = FileManager.default.temporaryDirectory, typing name: String? = nil) async throws -> RecapSharingModel {
        let model = RecapSharingModel(database: database, root: root, transport: server,
                                      defaults: settings, fixedSession: session)
        model.bind(nil)
        if let name { model.yourName = name }
        _ = try await model.join(code: "K7QM4XRT")
        return model
    }

    func testANameChangedOfflineIsSentAfterARelaunch() async throws {
        let database = try RecapDatabase(path: ":memory:")
        let settings = try AccountSettings(database: database)
        let server = FamilyServer()

        let first = try await launch(database, settings, server, typing: "Marcus")
        server.online = false
        await first.saveName()
        XCTAssertEqual(server.renames, ["Marcus"])
        XCTAssertNotNil(first.message)

        server.online = true
        let second = try await launch(database, settings, server)
        XCTAssertEqual(second.yourName, "Marcus")
        await second.saveName()
        XCTAssertEqual(server.renames, ["Marcus", "Marcus"])

        // Accepted: neither leaving the screen again nor another launch sends it again.
        await second.saveName()
        let third = try await launch(database, settings, server)
        await third.saveName()
        XCTAssertEqual(server.renames, ["Marcus", "Marcus"])
    }

    func testYourNameSetterDoesNotBlockMainThreadWhileWriterIsHeld() async throws {
        let (root, database) = try makeDiskDatabase()
        let settings = try AccountSettings(database: database)
        let server = FamilyServer()
        let model = try await launch(database, settings, server, root: root, typing: "Dana")

        let hold = await holdWriter(on: database)
        model.yourName = "  Nora  "
        model.yourName = "No"
        model.yourName = "Nor"
        model.yourName = "  Nora Lee\n"
        let writerWasStillHeld = hold.finished.wait(timeout: .now()) == .timedOut
        let visibleName = model.yourName
        hold.release.signal()

        XCTAssertTrue(writerWasStillHeld, "Typing Your Name must not wait for the database writer")
        XCTAssertEqual(visibleName, "Nora Lee")

        await model.saveName()
        XCTAssertEqual(settings.string(forKey: "sharing.name.\(session.accountID)"), "Nora Lee")
        XCTAssertEqual(settings.string(forKey: "sharing.nameSent.\(session.accountID)"), "Nora Lee")
        XCTAssertEqual(server.renames, ["Nora Lee"])

        let relaunched = try await launch(database, settings, server, root: root)
        XCTAssertEqual(relaunched.yourName, "Nora Lee")
        await relaunched.saveName()
        XCTAssertEqual(server.renames, ["Nora Lee"])
    }

    func testClearingYourNameFallsBackToProfileWhileWriterIsHeldAndAfterSave() async throws {
        let (root, database) = try makeDiskDatabase()
        let accountID = session.accountID
        try await database.queue.write { db in
            try db.execute(sql: "INSERT INTO profile(id,uid,display_name,color,created_at,account_id) VALUES(1,'fixture-profile','Dana','Cyan',0,?)",
                           arguments: [accountID])
        }
        let settings = try AccountSettings(database: database)
        settings.set("Nora", forKey: "sharing.name.\(session.accountID)")
        let server = FamilyServer()
        let model = RecapSharingModel(database: database, root: root, transport: server, defaults: settings, fixedSession: session)
        model.bind(nil)

        let hold = await holdWriter(on: database)
        model.yourName = "   \n  "
        let writerWasStillHeld = hold.finished.wait(timeout: .now()) == .timedOut
        let fallbackName = model.yourName
        hold.release.signal()

        XCTAssertTrue(writerWasStillHeld)
        XCTAssertEqual(fallbackName, "Dana")

        await model.saveName()
        XCTAssertEqual(settings.string(forKey: "sharing.name.\(session.accountID)"), "")
        XCTAssertTrue(server.renames.isEmpty)

        let second = RecapSharingModel(database: database, root: root, transport: server, defaults: settings, fixedSession: session)
        second.bind(nil)
        XCTAssertEqual(second.yourName, "Dana")

        let holdAgain = await holdWriter(on: database)
        second.yourName = "  Ivy  "
        let heldAgain = holdAgain.finished.wait(timeout: .now()) == .timedOut
        let overrideName = second.yourName
        holdAgain.release.signal()

        XCTAssertTrue(heldAgain)
        XCTAssertEqual(overrideName, "Ivy")
        await second.saveName()
        XCTAssertEqual(settings.string(forKey: "sharing.name.\(session.accountID)"), "Ivy")
    }

    func testAccountSwitchKeepsPendingEditsScopedToTheirAccount() async throws {
        let (root, database) = try makeDiskDatabase()
        let accountID = session.accountID
        try await database.queue.write { db in
            try db.execute(sql: "INSERT INTO profile(id,uid,display_name,color,created_at,account_id) VALUES(1,'fixture-profile','Dana','Cyan',0,?)",
                           arguments: [accountID])
        }
        let settings = try AccountSettings(database: database)
        let server = FamilyServer()
        var current: AccountSession? = session
        let model = RecapSharingModel(database: database, root: root, transport: server, defaults: settings,
                                      sessionSource: { current })
        model.bind(session)

        let hold = await holdWriter(on: database)
        model.yourName = "Nora"
        current = otherSession
        model.bind(otherSession)
        let otherBeforeEdit = model.yourName
        model.yourName = "Ivy"
        let otherAfterEdit = model.yourName
        current = nil
        model.bind(nil)
        let signedOutName = model.yourName
        let writerWasStillHeld = hold.finished.wait(timeout: .now()) == .timedOut
        hold.release.signal()

        XCTAssertTrue(writerWasStillHeld)
        XCTAssertEqual(otherBeforeEdit, "")
        XCTAssertEqual(otherAfterEdit, "Ivy")
        XCTAssertEqual(signedOutName, "")

        current = session
        model.bind(session)
        await model.saveName()
        XCTAssertEqual(settings.string(forKey: "sharing.name.\(session.accountID)"), "Nora")
        XCTAssertEqual(settings.string(forKey: "sharing.name.\(otherSession.accountID)"), "Ivy")
        XCTAssertEqual(model.yourName, "Nora")

        current = otherSession
        model.bind(otherSession)
        XCTAssertEqual(model.yourName, "Ivy")
    }

    func testAccountSwitchDuringInFlightRenameRecordsAckOnlyForCapturedAccount() async throws {
        let (root, database) = try makeDiskDatabase()
        let settings = try AccountSettings(database: database)
        let server = FamilyServer()
        var current: AccountSession? = session
        let model = RecapSharingModel(database: database, root: root, transport: server, defaults: settings,
                                      sessionSource: { current })
        model.bind(session)
        model.yourName = "Nora"
        _ = try await model.join(code: "K7QM4XRT")

        server.gateRenames = true
        let saving = Task { await model.saveName() }
        await server.waitForRename(1)

        current = otherSession
        model.bind(otherSession)
        model.yourName = "Ivy"
        server.finishRename(1)
        await saving.value

        XCTAssertEqual(settings.string(forKey: "sharing.name.\(session.accountID)"), "Nora")
        XCTAssertEqual(settings.string(forKey: "sharing.name.\(otherSession.accountID)"), "Ivy")
        XCTAssertEqual(settings.string(forKey: "sharing.nameSent.\(session.accountID)"), "Nora")
        XCTAssertNil(settings.string(forKey: "sharing.nameSent.\(otherSession.accountID)"))
        XCTAssertEqual(model.yourName, "Ivy")
        XCTAssertNil(model.message)
    }

    func testAccountEraseClearsPendingWriteWithoutLeakingIntoNewDatabase() async throws {
        let (rootA, databaseA) = try makeDiskDatabase()
        let settingsA = try AccountSettings(database: databaseA)
        let server = FamilyServer()
        var current: AccountSession? = session
        let modelA = RecapSharingModel(database: databaseA, root: rootA, transport: server, defaults: settingsA,
                                       sessionSource: { current })
        modelA.bind(session)
        try databaseA.queue.close()

        modelA.yourName = "Nora"
        current = nil
        modelA.bind(nil)
        await modelA.saveName()
        XCTAssertEqual(modelA.yourName, "")

        let (rootB, databaseB) = try makeDiskDatabase()
        let settingsB = try AccountSettings(database: databaseB)
        let modelB = RecapSharingModel(database: databaseB, root: rootB, transport: server, defaults: settingsB, fixedSession: session)
        modelB.bind(nil)
        XCTAssertEqual(modelB.yourName, "")
        XCTAssertNil(settingsB.string(forKey: "sharing.name.\(session.accountID)"))
    }

    func testForcedWriteFailureKeepsPendingEditAndBlocksRenameUntilRecovery() async throws {
        let (root, database) = try makeDiskDatabase()
        let settings = try AccountSettings(database: database)
        let controller = WriteController(settings: settings)
        let server = FamilyServer()
        let model = RecapSharingModel(database: database, root: root, transport: server, defaults: settings,
                                      fixedSession: session, persistSetting: { controller.write($0, forKey: $1) })
        model.bind(nil)
        model.yourName = "Old"
        _ = try await model.join(code: "K7QM4XRT")
        await model.saveName()
        let baselineAttempts = controller.attempts
        XCTAssertEqual(server.renames, ["Old"])

        controller.setFailure { _, _ in true }
        controller.gate(call: baselineAttempts + 1)
        model.yourName = "  Nora  "
        let entered = await Task.detached { controller.waitForGate() }.value
        XCTAssertTrue(entered)

        let firstSave = Task { await model.saveName() }
        await Task.yield()
        controller.releaseGate(succeed: false)
        await firstSave.value

        XCTAssertEqual(controller.attempts, baselineAttempts + 1, "Failed write must not spin-retry")
        XCTAssertEqual(server.renames, ["Old"], "Server rename must not run before local persistence succeeds")
        XCTAssertEqual(model.yourName, "Nora")
        XCTAssertNotNil(model.message)
        XCTAssertEqual(settings.string(forKey: "sharing.name.\(session.accountID)"), "Old")

        await model.saveName()
        XCTAssertEqual(controller.attempts, baselineAttempts + 2, "Each explicit retry should try once without spinning")
        XCTAssertEqual(server.renames, ["Old"])

        controller.setFailure { _, _ in false }
        await model.saveName()
        XCTAssertEqual(controller.attempts, baselineAttempts + 4)
        XCTAssertEqual(server.renames, ["Old", "Nora"])
        XCTAssertEqual(settings.string(forKey: "sharing.name.\(session.accountID)"), "Nora")
        XCTAssertEqual(settings.string(forKey: "sharing.nameSent.\(session.accountID)"), "Nora")

        let relaunched = try await launch(database, settings, server, root: root)
        XCTAssertEqual(relaunched.yourName, "Nora")
        await relaunched.saveName()
        XCTAssertEqual(server.renames, ["Old", "Nora"])
    }

    func testStaleSessionWhileWaitingToPersistDoesNotSendRenameOrKeepFailedWrite() async throws {
        let (root, database) = try makeDiskDatabase()
        let settings = try AccountSettings(database: database)
        let controller = WriteController(settings: settings)
        let server = FamilyServer()
        var current: AccountSession? = session
        let model = RecapSharingModel(database: database, root: root, transport: server, defaults: settings,
                                      sessionSource: { current }, persistSetting: { controller.write($0, forKey: $1) })
        model.bind(session)
        model.yourName = "Seed"
        _ = try await model.join(code: "K7QM4XRT")
        await model.saveName()
        let baselineRenames = server.renames

        controller.gate(call: controller.attempts + 1)
        model.yourName = "Nora"
        let firstEntered = await Task.detached { controller.waitForGate() }.value
        XCTAssertTrue(firstEntered)

        let savingFirst = Task { await model.saveName() }
        await Task.yield()
        current = refreshedSession
        model.bind(refreshedSession)
        controller.releaseGate(succeed: false)
        await savingFirst.value

        XCTAssertEqual(server.renames, baselineRenames)
        XCTAssertNil(model.message)
        XCTAssertEqual(model.yourName, "Seed")

        current = session
        model.bind(session)
        _ = try await model.join(code: "K7QM4XRT")
        controller.gate(call: controller.attempts + 1)
        model.yourName = "Ivy"
        let secondEntered = await Task.detached { controller.waitForGate() }.value
        XCTAssertTrue(secondEntered)

        let savingSecond = Task { await model.saveName() }
        await Task.yield()
        current = refreshedSession
        model.bind(refreshedSession)
        controller.releaseGate(succeed: true)
        await savingSecond.value

        XCTAssertEqual(server.renames, baselineRenames, "A stale session must not call rename after persistence finishes")
        XCTAssertNil(model.message)
    }

    func testNewerEditWhileFirstRenameInFlightIsRetainedIfItsWriteFails() async throws {
        let (root, database) = try makeDiskDatabase()
        let settings = try AccountSettings(database: database)
        let controller = WriteController(settings: settings)
        let server = FamilyServer()
        let model = RecapSharingModel(database: database, root: root, transport: server, defaults: settings,
                                      fixedSession: session, persistSetting: { controller.write($0, forKey: $1) })
        model.bind(nil)
        model.yourName = "First"
        _ = try await model.join(code: "K7QM4XRT")

        server.gateRenames = true
        let saving = Task { await model.saveName() }
        await server.waitForRename(1)
        XCTAssertEqual(settings.string(forKey: "sharing.name.\(session.accountID)"), "First")

        controller.setFailure { value, _ in value == "Second" }
        model.yourName = "Second"
        server.finishRename(1)
        await saving.value

        XCTAssertEqual(settings.string(forKey: "sharing.name.\(session.accountID)"), "First")
        XCTAssertEqual(settings.string(forKey: "sharing.nameSent.\(session.accountID)"), "First")
        XCTAssertEqual(model.yourName, "Second")
        XCTAssertNotNil(model.message)

        server.gateRenames = false
        controller.setFailure { _, _ in false }
        await model.saveName()
        XCTAssertEqual(server.renames, ["First", "Second"])
        XCTAssertEqual(settings.string(forKey: "sharing.name.\(session.accountID)"), "Second")
        XCTAssertEqual(settings.string(forKey: "sharing.nameSent.\(session.accountID)"), "Second")
    }

    func testOverlappingSaveNamePreservesAcknowledgementOrderAndLatestEdit() async throws {
        let (root, database) = try makeDiskDatabase()
        let settings = try AccountSettings(database: database)
        let server = FamilyServer()
        let model = try await launch(database, settings, server, root: root, typing: "First")

        server.gateRenames = true
        let firstSave = Task { await model.saveName() }
        await server.waitForRename(1)

        model.yourName = "Second"
        let secondSave = Task { await model.saveName() }
        await Task.yield()
        XCTAssertEqual(server.renames, ["First"], "The second rename must wait for the first to finish")

        server.finishRename(1)
        await server.waitForRename(2)
        XCTAssertEqual(settings.string(forKey: "sharing.name.\(session.accountID)"), "Second")
        XCTAssertEqual(settings.string(forKey: "sharing.nameSent.\(session.accountID)"), "First")

        server.finishRename(2)
        await firstSave.value
        await secondSave.value
        XCTAssertEqual(server.renames, ["First", "Second"])
        XCTAssertEqual(settings.string(forKey: "sharing.name.\(session.accountID)"), "Second")
        XCTAssertEqual(settings.string(forKey: "sharing.nameSent.\(session.accountID)"), "Second")
    }

    func testDuplicateSaveNameWhileOfflineSendsOnceAndPersistsForRelaunch() async throws {
        let (root, database) = try makeDiskDatabase()
        let settings = try AccountSettings(database: database)
        let server = FamilyServer()
        let model = try await launch(database, settings, server, root: root, typing: "  Nora  ")

        server.gateRenames = true
        let firstSave = Task { await model.saveName() }
        let duplicateSave = Task { await model.saveName() }
        await server.waitForRename(1)
        server.finishRename(1, error: URLError(.notConnectedToInternet))
        await firstSave.value
        await duplicateSave.value

        XCTAssertEqual(server.renames, ["Nora"])
        XCTAssertNotNil(model.message)
        XCTAssertEqual(settings.string(forKey: "sharing.name.\(session.accountID)"), "Nora")
        XCTAssertNil(settings.string(forKey: "sharing.nameSent.\(session.accountID)"))

        server.gateRenames = false
        server.online = true
        let relaunched = try await launch(database, settings, server, root: root)
        XCTAssertEqual(relaunched.yourName, "Nora")
        await relaunched.saveName()
        XCTAssertEqual(server.renames, ["Nora", "Nora"])
        XCTAssertEqual(settings.string(forKey: "sharing.nameSent.\(session.accountID)"), "Nora")
    }

    func testNameChangedOfflineWhileWriterHeldIsPersistedForRelaunchRetry() async throws {
        let (root, database) = try makeDiskDatabase()
        let settings = try AccountSettings(database: database)
        let server = FamilyServer()
        let model = try await launch(database, settings, server, root: root, typing: "Dana")

        let hold = await holdWriter(on: database)
        model.yourName = "  Nora  "
        let writerWasStillHeld = hold.finished.wait(timeout: .now()) == .timedOut
        XCTAssertTrue(writerWasStillHeld)
        XCTAssertEqual(model.yourName, "Nora")

        server.online = false
        let saving = Task { await model.saveName() }
        hold.release.signal()
        await saving.value

        XCTAssertEqual(server.renames, ["Nora"])
        XCTAssertNotNil(model.message)
        XCTAssertEqual(settings.string(forKey: "sharing.name.\(session.accountID)"), "Nora")
        XCTAssertNil(settings.string(forKey: "sharing.nameSent.\(session.accountID)"))

        server.online = true
        let relaunched = try await launch(database, settings, server, root: root)
        XCTAssertEqual(relaunched.yourName, "Nora")
        await relaunched.saveName()
        XCTAssertEqual(server.renames, ["Nora", "Nora"])
    }

    func testInviteAndJoinUseVisibleNameAfterFailedSave() async throws {
        let (root, database) = try makeDiskDatabase()
        let settings = try AccountSettings(database: database)
        let server = FamilyServer()
        let key = "sharing.name.\(session.accountID)"
        XCTAssertTrue(settings.set("Nora", forKey: key))
        let model = RecapSharingModel(database: database, root: root, transport: server, defaults: settings,
                                      fixedSession: session, persistSetting: { value, key in
                                          value != "Ivy" && settings.set(value, forKey: key)
                                      })
        model.bind(nil)
        model.yourName = "  Ivy  "
        await model.saveName()
        XCTAssertEqual(settings.string(forKey: key), "Nora")
        XCTAssertEqual(model.yourName, "Ivy")

        let invite = try await model.invite()
        let member = try await model.join(code: "K7QM4XRT")
        XCTAssertEqual(invite.code, "ABCD1234")
        XCTAssertEqual(member.id, server.member.id)
        XCTAssertEqual(server.invites.map(\.name), ["Ivy"])
        XCTAssertEqual(server.invites.map(\.token), [session.token])
        XCTAssertEqual(server.joins.map(\.code), ["K7QM4XRT"])
        XCTAssertEqual(server.joins.map(\.name), ["Ivy"])
        XCTAssertEqual(server.joins.map(\.token), [session.token])
    }

    func testFailedNameWriteDoesNotBlockNarrowingAShare() async throws {
        let (root, database) = try makeDiskDatabase()
        let settings = try AccountSettings(database: database)
        let controller = WriteController(settings: settings)
        let server = FamilyServer()
        try await database.queue.write { db in
            try db.execute(sql: "INSERT INTO segment(id,start_time,uid) VALUES(1,1.0,'00000000-0000-0000-0000-000000000001')")
            try db.execute(sql: "INSERT INTO conversation(id,start_time,end_time,day,state) VALUES(42,1000,61000,'2026-01-10','closed')")
            try db.execute(sql: "INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine) VALUES(1,1.0,2.0,'Me: Footings Friday.','fixture')")
        }
        let model = RecapSharingModel(database: database, root: root, transport: server, defaults: settings,
                                      fixedSession: session, persistSetting: { controller.write($0, forKey: $1) })
        model.bind(nil)
        var card = RecapConversation(id: "c-42", startMilliseconds: 1_000, endMilliseconds: 61_000, lines: [])
        card.conversationID = 42
        card.aiTitle = "Deck plans"

        let key = "sharing.name.\(session.accountID)"
        XCTAssertTrue(settings.set("Nora", forKey: key))
        try await model.setShare(card, members: ["m1", "m2"], transcript: true, audio: true)

        controller.setFailure { value, _ in value == "Dana" }
        model.yourName = "  Dana  "
        await model.saveName()
        XCTAssertEqual(settings.string(forKey: key), "Nora")
        XCTAssertEqual(model.yourName, "Dana")

        try await model.setShare(card, members: ["m1"], transcript: true, audio: false)
        let outgoing = try XCTUnwrap(model.share(for: card))
        XCTAssertEqual(outgoing.members, ["m1"])
        XCTAssertFalse(outgoing.audio)
        let sent = try XCTUnwrap(server.shares.last)
        XCTAssertEqual(sent.members, ["m1"])
        XCTAssertEqual(sent.transcript?.first?.speaker, "Dana")
    }

    /// Bugbot review on #1172: a failed Your Name write must never block Forget (`.updating`) sync from erasing
    /// forgotten recap text on family phones, and must use the durable name rather than the unpersisted edit.
    func testForgetSyncProceedsWithDurableNameWhenYourNameWriteFails() async throws {
        let (root, database) = try makeDiskDatabase()
        let settings = try AccountSettings(database: database)
        let controller = WriteController(settings: settings)
        let server = FamilyServer()
        try await database.queue.write { db in
            try db.execute(sql: "INSERT INTO segment(id,start_time,uid) VALUES(1,1.0,'00000000-0000-0000-0000-000000000001')")
            try db.execute(sql: "INSERT INTO conversation(id,start_time,end_time,day,state) VALUES(42,1000,61000,'2026-01-10','closed')")
            try db.execute(sql: "INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine) VALUES(1,1.0,2.0,'Me: Footings Friday.','fixture')")
        }
        var card = RecapConversation(id: "c-42", startMilliseconds: 1_000, endMilliseconds: 61_000, lines: [])
        card.conversationID = 42
        card.aiTitle = "Deck plans"
        card.aiGist = "Original summary before Forget."
        let model = RecapSharingModel(database: database, root: root, transport: server, defaults: settings,
                                      fixedSession: session, persistSetting: { controller.write($0, forKey: $1) },
                                      cardsSource: { [card] })
        model.bind(nil)
        XCTAssertTrue(settings.set("Nora", forKey: "sharing.name.\(session.accountID)"))
        try await model.setShare(card, members: ["m1"], transcript: true, audio: false)
        XCTAssertEqual(server.shares.count, 1)
        XCTAssertEqual(server.shares[0].transcript?.first?.speaker, "Nora")

        // Fail a subsequent Your Name write; model displays "Ivy" while durable setting remains "Nora".
        controller.setFailure { value, _ in value == "Ivy" }
        controller.gate(call: controller.attempts + 1)
        model.yourName = "Ivy"
        let entered = await Task.detached { controller.waitForGate() }.value
        XCTAssertTrue(entered)
        controller.releaseGate(succeed: false)
        await model.saveName()
        XCTAssertEqual(model.yourName, "Ivy")
        XCTAssertEqual(settings.string(forKey: "sharing.name.\(session.accountID)"), "Nora")

        // Forget clears the recap while keeping the card in place (plan == .updating).
        card.aiTitle = nil
        card.aiGist = nil
        await model.syncOutgoing()

        XCTAssertEqual(server.shares.count, 2, "Forget sync must go out immediately even when Your Name persistence failed")
        XCTAssertEqual(server.shares[1].document?.updating, true)
        XCTAssertEqual(server.shares[1].document?.title, "Updating recap…")
        XCTAssertEqual(server.shares[1].transcript?.first?.speaker, "Nora",
                       "Forget sync must use the durable name, never the unpersisted failed edit")
    }
}
