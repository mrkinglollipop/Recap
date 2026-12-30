import XCTest
import Combine
import GRDB
import BackgroundTasks
@testable import Recap

@MainActor final class FakeClaudeFeed: ClaudeFeedTransport {
    var items: [ClaudeFeedItem] = []
    var pulls: [Int64] = []
    var acks: [(Int64,String,String?)] = []
    var tokens: [(String,String)] = []
    var registeredSessions: [(token: String, environment: String, session: AccountSession)] = []
    var ackError = false
    var consumeBeforeAckError = false
    var consume = true
    var pageSize = 100
    var beforePull: (() async -> Void)?
    var beforeRegister: ((String, AccountSession) async -> Void)?
    func pull(after: Int64, session: AccountSession) async throws -> ClaudeFeedPage {
        pulls.append(after); await beforePull?()
        let remaining = items.filter { $0.id > after }
        let page = Array(remaining.prefix(pageSize))
        return ClaudeFeedPage(items:page,next_after:page.last?.id ?? after,has_more:remaining.count > page.count)
    }
    func acknowledge(id: Int64, state: String, reason: String?, session: AccountSession) async throws {
        acks.append((id,state,reason))
        if consumeBeforeAckError { items.removeAll { $0.id == id } }
        if ackError { throw URLError(.networkConnectionLost) }
        if consume { items.removeAll { $0.id == id } }
    }
    func register(token: String, environment: String, session: AccountSession) async throws {
        await beforeRegister?(token, session)
        tokens.append((token,environment))
        registeredSessions.append((token, environment, session))
    }
}
final class FakeClaudeDownload: ClaudeAudioDownloading {
    let source: URL
    var count = 0
    var error: Error?
    init(source: URL) { self.source = source }
    func download(_ url: URL, maxBytes: Int64) async throws -> URL {
        count += 1
        if let error { throw error }
        let target = source.deletingLastPathComponent().appendingPathComponent(UUID().uuidString).appendingPathExtension("wav")
        try FileManager.default.copyItem(at:source,to:target); return target
    }
}
final class ClaudeFeedTests: XCTestCase {
    @MainActor func testScheduleSubmitsRefreshWithoutAccount() async throws {
        var submitted: [BGTaskRequest] = []
        await ClaudeFeedRuntime.schedule(account:nil) { submitted.append($0) }
        let request = try XCTUnwrap(submitted.first as? BGAppRefreshTaskRequest)
        XCTAssertEqual(submitted.count,1)
        XCTAssertEqual(request.identifier,ClaudeFeedRuntime.identifier)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(request.earliestBeginDate).timeIntervalSinceNow,14*60)
    }
    @MainActor final class Fixture {
        let local: ImportFixture
        let wire = FakeClaudeFeed()
        let downloader: FakeClaudeDownload
        let applier: ClaudeFeedApplier
        let client: ClaudeFeedClient
        let session = AccountSession(token:"fake-token",accountID:"fake-account",appleUser:"fake-apple",created:false)
        init(changed: @escaping () async -> Void = {}) throws {
            local = try ImportFixture()
            downloader = FakeClaudeDownload(source:try local.source())
            let local = local
            applier = ClaudeFeedApplier(repository:local.repository,downloader:downloader,now:{ local.now })
            client = ClaudeFeedClient(transport:wire,applier:applier,changed:changed)
        }
        func start(_ items: [ClaudeFeedItem]) async { wire.items = items; await client.bind(session) }
        func count(_ table: String) throws -> Int64 { try local.scalar("SELECT count(*) FROM \(table)") }
    }
    static func item(_ id: Int64, _ kind: String = "import_transcript", title: String = "Garden planning") -> ClaudeFeedItem {
        var payload = ClaudeFeedPayload(title:title,text:"Alex: Bring the garden forms.",date:"2026-01-10T14:00:00.000Z")
        if kind == "save_to_recap" { payload.markdown = "# Decisions\nPlant lavender"; payload.people = ["Alex"]; payload.topics = ["Garden"] }
        if kind == "import_audio" { payload.url = "https://fixture.invalid/audio.wav"; payload.max_bytes = 536_870_912; payload.content_type = "audio/wav" }
        return ClaudeFeedItem(id:id,kind:kind,payload:payload)
    }
    @MainActor func testInterruptedAudioRetriesWholeBeforeAcknowledgingExactlyOnce() async throws {
        let f = try Fixture(), source = try f.local.source(seconds: 30)
        var interrupt = true
        // Use the real placement/converter with a deterministic expiration during decode.
        f.applier.handlers["import_audio"] = { _, key, control in
            let interrupted = interrupt, local = f.local
            return .addition(try await Task.detached {
                let session = local.session(source)
                let probe = try OutsideAudioReader.probe(session, now: local.now)
                return try local.placement.add(session: session, probe: probe, hash: key, evidence: nil,
                    control: control, capacity: { 100_000_000_000 }) { milliseconds in
                        if interrupted && milliseconds >= 10_000 { control.cancel() }
                    }
            }.value)
        }
        await f.start([Self.item(1, "import_audio")])
        let first = await f.client.refresh()
        XCTAssertFalse(first)
        XCTAssertTrue(f.wire.acks.isEmpty)
        XCTAssertNil(try f.applier.store.outcome(account: f.session.accountID, id: 1))
        XCTAssertEqual(try f.local.scalar("SELECT count(*) FROM outside_import WHERE state='ready'"), 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path), "The complete source remains available for retry")

        interrupt = false
        let retried = await f.client.refresh()
        XCTAssertTrue(retried)
        let row = try XCTUnwrap(f.local.placement.imports().first { $0.state == "ready" })
        XCTAssertGreaterThanOrEqual(row.duration, 30_000)
        XCTAssertLessThanOrEqual(row.duration, 30_040)
        XCTAssertEqual(try f.local.scalar("SELECT count(*) FROM outside_import WHERE state='ready'"), 1)
        XCTAssertEqual(try f.count("claude_feed_application"), 1)
        XCTAssertEqual(f.wire.acks.map(\.0), [1])
        let again = await f.client.refresh()
        XCTAssertTrue(again)
        XCTAssertEqual(try f.local.scalar("SELECT count(*) FROM outside_import WHERE state='ready'"), 1)
        XCTAssertEqual(try f.count("owner_action"), 1)
    }

    @MainActor func testUnavailableAudioReportsRejectionButNetworkFailureStaysRetryable() async throws {
        let f = try Fixture()
        await f.start([Self.item(1, "import_audio")])
        f.downloader.error = URLError(.networkConnectionLost)
        let interrupted = await f.client.refresh()
        XCTAssertFalse(interrupted)
        XCTAssertTrue(f.wire.acks.isEmpty)
        XCTAssertNotNil(f.client.message)
        XCTAssertNil(try f.applier.store.outcome(account: f.session.accountID, id: 1))

        // The real downloader rejects non-success HTTP responses, including expired links.
        let reason = "The download wasn’t supported audio within the 512 MiB limit."
        f.downloader.error = ClaudeFeedRejection(reason: reason)
        let rejected = await f.client.refresh()
        XCTAssertTrue(rejected)
        XCTAssertEqual(f.wire.acks.map(\.1), ["rejected"])
        XCTAssertEqual(f.wire.acks.first?.2, reason, "The source receives the rejection, not an applied acknowledgment")
        XCTAssertEqual(try f.applier.store.outcome(account: f.session.accountID, id: 1)?.state, "rejected")
        XCTAssertEqual(try f.count("outside_import"), 0)
    }

    @MainActor func testEveryKindDeliveredTwiceAppliesOnceAcknowledgesAndAdvances() async throws {
        let f = try Fixture(); f.wire.consume = false
        await f.start([Self.item(1,"save_to_recap"),Self.item(2),Self.item(3,"import_audio")])
        let outcome1 = await f.client.refresh(); XCTAssertTrue(outcome1)
        let outcome2 = await f.client.refresh(); XCTAssertTrue(outcome2)
        XCTAssertEqual(try f.count("outside_import"),3); XCTAssertEqual(try f.count("claude_feed_application"),3)
        XCTAssertEqual(f.downloader.count,1); XCTAssertEqual(f.wire.acks.map(\.0),[1,2,3,1,2,3])
        XCTAssertEqual(try f.applier.store.cursor(account:f.session.accountID),3)
        XCTAssertTrue(f.wire.acks.allSatisfy { $0.1 == "applied" })
        let actions = try await f.local.storage.database.queue.read { try String.fetchAll($0,sql:"SELECT payload FROM owner_action WHERE kind='import'") }
        XCTAssertEqual(actions.count,3)
        for action in actions {
            let payload = try XCTUnwrap(JSONSerialization.jsonObject(with:Data(action.utf8)) as? [String:Any])
            XCTAssertEqual(payload["by"] as? String,"Claude"); XCTAssertNotNil(payload["change_id"])
        }
        let cards = try f.local.repository.recapConversations()
        XCTAssertEqual(cards.count,2, "FIX1: the audio import waits for transcript words")
        XCTAssertTrue(cards.allSatisfy { !$0.lines.isEmpty })
        let audioID = try f.local.scalar("SELECT id FROM outside_import WHERE kind='audio'")
        XCTAssertFalse(cards.contains { $0.importID == audioID })
        let progress = try await TranscriptionProgressReader().read(repository: f.local.repository)
        XCTAssertTrue(progress.contains { $0.importID == audioID && $0.pending })
        XCTAssertTrue(cards.allSatisfy(\.fromClaude)); XCTAssertTrue(cards.allSatisfy { $0.importLabel == "From Claude" })
        let mirror = try await f.local.storage.database.queue.read { try MirrorDocument.readAll($0,store:ProcessingStore(database:f.local.storage.database)) }
        XCTAssertEqual(mirror.documents.count,2); XCTAssertEqual(mirror.processed.count,3)
        let save = try XCTUnwrap(mirror.documents.values.compactMap { try? JSONSerialization.jsonObject(with:$0) as? [String:Any] }.first { $0["gist"] as? String == "# Decisions\nPlant lavender" })
        XCTAssertEqual(save["title"] as? String,"Garden planning")
        XCTAssertEqual((save["people"] as? [[String:Any]])?.first?["name"] as? String,"Alex")
        XCTAssertEqual((save["topics"] as? [[String:Any]])?.first?["name"] as? String,"Garden")
    }
    @MainActor func testSavedRecapDoesNotCreatePeopleFromSpeakerLabels() async throws {
        let f = try Fixture()
        try await f.local.storage.database.queue.write { db in
            try db.execute(sql: "INSERT INTO person(name) VALUES('Other speaker 2')")
        }
        var payload = Self.item(1, "save_to_recap").payload
        payload.people = ["Other speaker", "Other speaker 2", "Speaker 1", "Dana Whitfield"]
        await f.start([.init(id: 1, kind: "save_to_recap", payload: payload)])
        let applied = await f.client.refresh()
        XCTAssertTrue(applied)
        let names = try await f.local.storage.database.queue.read { db in
            try String.fetchAll(db, sql: "SELECT name FROM person WHERE is_self=0 ORDER BY name")
        }
        XCTAssertEqual(names, ["Dana Whitfield", "Other speaker 2"], "the preexisting row is not changed")
        XCTAssertEqual(try f.local.scalar("""
            SELECT count(*) FROM conversation_person cp JOIN person p ON p.id=cp.person_id WHERE p.name='Dana Whitfield'
            """), 1)
        XCTAssertEqual(try f.count("conversation_person"), 1)
    }

    /// Codex P2 on #244: an import naming an existing model-made topic keeps that thread and marks it an owner choice.
    @MainActor func testImportedTopicReusingModelThreadBecomesOwnerChoice() async throws {
        let f = try Fixture()
        try await f.local.storage.database.queue.write { try $0.execute(sql:"INSERT INTO thread(id,title,owner_named) VALUES(70,'Garden',0)") }
        await f.start([Self.item(1,"save_to_recap")])
        let outcome = await f.client.refresh(); XCTAssertTrue(outcome)
        XCTAssertEqual(try f.local.scalar("SELECT count(*) FROM thread WHERE title='Garden'"),1)
        XCTAssertEqual(try f.local.scalar("SELECT owner_named FROM thread WHERE id=70"),1)
        XCTAssertEqual(try f.local.scalar("SELECT count(*) FROM conversation_thread WHERE thread_id=70"),1)
    }
    @MainActor func testFailedApplyDoesNotAckOrAdvanceOrSkipNextAndRetries() async throws {
        let f = try Fixture(); let original = try XCTUnwrap(f.applier.handlers["import_transcript"])
        var fail = true
        f.applier.handlers["import_transcript"] = { item,key,control in
            if fail { throw URLError(.cannotWriteToFile) }
            return try await original(item,key,control)
        }
        await f.start([Self.item(5),Self.item(9)])
        let outcome3 = await f.client.refresh(); XCTAssertFalse(outcome3); XCTAssertEqual(f.wire.acks.count,0)
        XCTAssertEqual(try f.count("outside_import"),0); XCTAssertEqual(try f.applier.store.cursor(account:f.session.accountID),0)
        fail = false
        let outcome4 = await f.client.refresh(); XCTAssertTrue(outcome4); XCTAssertEqual(f.wire.acks.map(\.0),[5,9]); XCTAssertEqual(try f.count("outside_import"),2)
        XCTAssertEqual(try f.applier.store.cursor(account:f.session.accountID),9)
    }
    @MainActor func testLostAckAndRelaunchReplayReceiptWithoutReimport() async throws {
        let f = try Fixture(); await f.start([Self.item(12)]); f.wire.ackError = true; f.wire.consumeBeforeAckError = true
        let outcome5 = await f.client.refresh(); XCTAssertFalse(outcome5)
        XCTAssertEqual(try f.count("outside_import"),1); XCTAssertEqual(try f.applier.store.cursor(account:f.session.accountID),0)
        XCTAssertTrue(f.wire.items.isEmpty)
        let waitingMirror = try await f.local.storage.database.queue.read { try MirrorDocument.readAll($0,store:ProcessingStore(database:f.local.storage.database)) }
        XCTAssertTrue(waitingMirror.documents.isEmpty)
        let new = ClaudeFeedClient(transport:f.wire,applier:ClaudeFeedApplier(repository:f.local.repository,now:{ f.local.now }))
        await new.bind(f.session); f.wire.ackError = false
        let outcome6 = await new.refresh(); XCTAssertTrue(outcome6); XCTAssertEqual(try f.count("outside_import"),1)
        XCTAssertEqual(try f.applier.store.cursor(account:f.session.accountID),12)
        XCTAssertEqual(f.wire.acks.map(\.0),[12,12])
        let acknowledgedMirror = try await f.local.storage.database.queue.read { try MirrorDocument.readAll($0,store:ProcessingStore(database:f.local.storage.database)) }
        XCTAssertEqual(acknowledgedMirror.documents.count,1)
    }
    @MainActor func testCrashAfterImporterCommitAdoptsExistingImport() async throws {
        let f = try Fixture(), item = Self.item(42)
        _ = try ImportStore(repository:f.local.repository,now:{ f.local.now }).commitText(TranscriptParser.parse(pastedText:item.payload.text!),confirmedTime:f.local.now,door:"paste",contentHash:ClaudeFeedApplier.key(account:f.session.accountID,id:42),bytes:30)
        await f.start([item]); let outcome7 = await f.client.refresh(); XCTAssertTrue(outcome7)
        XCTAssertEqual(try f.count("outside_import"),1); XCTAssertEqual(try f.count("claude_feed_application"),1)
    }
    @MainActor func testCursorChangesOnlyAfterApplicationAndAckAndPagesUseExclusiveCursor() async throws {
        let f = try Fixture(); f.wire.pageSize = 1
        let original = try XCTUnwrap(f.applier.handlers["import_transcript"])
        f.applier.handlers["import_transcript"] = { item,key,control in
            XCTAssertEqual(try f.applier.store.cursor(account:f.session.accountID),item.id == 10 ? 0 : 10)
            XCTAssertFalse(f.wire.acks.contains { $0.0 == item.id })
            return try await original(item,key,control)
        }
        await f.start([Self.item(10),Self.item(20)]); let outcome8 = await f.client.refresh(); XCTAssertTrue(outcome8)
        XCTAssertEqual(f.wire.pulls,[0,10]); XCTAssertEqual(try f.applier.store.cursor(account:f.session.accountID),20)
    }
    @MainActor func testPermanentInvalidTextRejectedButTransientFailureRemainsPending() async throws {
        let f = try Fixture(); var item = Self.item(1); item = ClaudeFeedItem(id:1,kind:item.kind,payload:ClaudeFeedPayload(title:"Empty",text:""))
        await f.start([item,Self.item(2)]); let outcome9 = await f.client.refresh(); XCTAssertTrue(outcome9)
        XCTAssertEqual(f.wire.acks.map(\.1),["rejected","applied"]); XCTAssertEqual(f.wire.acks.first?.2,"Nothing to import.")
        XCTAssertEqual(try f.count("outside_import"),1)
    }
    @MainActor func testFutureOwnerActionHandlerUsesSameReceiptAndAckWithoutImporting() async throws {
        let f = try Fixture()
        f.applier.handlers["update_recap"] = { _,_,_ in
            .ownerAction(title:"Changed title",apply:{ db in
                try db.execute(sql:"INSERT INTO connection_event(time,kind,detail,app_state) VALUES(1,'mcp4-fixture','applied','active')")
            })
        }
        f.wire.consume = false; await f.start([Self.item(1,"update_recap")])
        let first = await f.client.refresh(); let second = await f.client.refresh()
        XCTAssertTrue(first); XCTAssertTrue(second); XCTAssertEqual(try f.count("outside_import"),0)
        XCTAssertEqual(try f.local.scalar("SELECT count(*) FROM connection_event WHERE kind='mcp4-fixture'"),1)
        XCTAssertEqual(f.wire.acks.map(\.0),[1,1])
    }
    @MainActor func testUnknownFutureKindWaitsForNewHandlerWithoutSkipping() async throws {
        let f = try Fixture(); await f.start([Self.item(1,"future_unknown_kind"),Self.item(2)])
        let outcome10 = await f.client.refresh(); XCTAssertFalse(outcome10); XCTAssertTrue(f.wire.acks.isEmpty); XCTAssertEqual(try f.count("outside_import"),0)
        XCTAssertEqual(f.client.message,"Update Recap to receive this change from Claude.")
    }
    @MainActor func testConcurrentWakeCoalescesAndSwitchOffDoesNotPull() async throws {
        let f = try Fixture(); await f.start([Self.item(1)])
        f.wire.beforePull = { try? await Task.sleep(for:.milliseconds(50)) }
        async let first = f.client.refresh(); async let second = f.client.refresh()
        let results = await [first,second]; XCTAssertEqual(results,[true,true]); XCTAssertEqual(f.wire.pulls.count,1)
        let off = ClaudeFeedClient(transport:f.wire,applier:f.applier,enabled:{ false })
        await off.bind(f.session); let outcome11 = await off.refresh(); XCTAssertTrue(outcome11); XCTAssertEqual(f.wire.pulls.count,1)
        await f.client.bind(nil); let outcome12 = await f.client.refresh(); XCTAssertTrue(outcome12); XCTAssertTrue(f.client.activity.isEmpty)
    }
    @MainActor func testAccountReceiptsAreIndependent() async throws {
        let f = try Fixture(); await f.start([Self.item(1)]); let outcome13 = await f.client.refresh(); XCTAssertTrue(outcome13)
        let other = AccountSession(token:"other",accountID:"other-account",appleUser:"other",created:false)
        await f.client.bind(other); f.wire.items = [Self.item(1)]
        let outcome14 = await f.client.refresh(); XCTAssertTrue(outcome14); XCTAssertEqual(try f.count("outside_import"),2)
        XCTAssertEqual(f.client.activity.count,1)
    }
    @MainActor func testUndoDeletesProcessedAdditionAndMirrorAndReplayDoesNotRecreateIt() async throws {
        let f = try Fixture(); f.wire.consume = false
        await f.start([Self.item(1,"save_to_recap")]); let outcome15 = await f.client.refresh(); XCTAssertTrue(outcome15)
        let mirrorHTTP = ControlledMirrorHTTP()
        let defaults = UserDefaults(suiteName:"mcp7-"+UUID().uuidString)!
        let mirror = MirrorUploader(database:f.local.storage.database,http:mirrorHTTP,readPriority:.userInitiated,defaults:defaults)
        defer { mirror.stop() }
        await mirror.bind(f.session); mirror.setEnabled(true)
        for _ in 0..<200 { if mirrorHTTP.wire.requests.recaps.count == 1 && !mirror.busy { break }; try await Task.sleep(for:.milliseconds(10)) }
        XCTAssertEqual(mirrorHTTP.wire.requests.recaps.map(\.httpMethod),["PUT"])
        let activity = try XCTUnwrap(f.client.activity.first)
        // Real derived row, so Undo must work after extraction, too.
        try await f.local.storage.database.queue.write { db in
            let conversation = try Int64.fetchOne(db,sql:"SELECT id FROM conversation")!
            let run = try Int64.fetchOne(db,sql:"SELECT id FROM run LIMIT 1")!
            try db.execute(sql:"INSERT INTO item(uid,conversation_id,run_id,kind,text,owner_state,confidence) VALUES('fixture-item',?,?,'fact','Plant lavender','none','high')",arguments:[conversation,run])
        }
        await f.client.undo(activity)
        XCTAssertNil(f.client.message); XCTAssertEqual(try f.count("outside_import"),0); XCTAssertEqual(try f.count("conversation"),0); XCTAssertEqual(try f.count("item"),0)
        await mirror.refresh()
        for _ in 0..<200 { if mirrorHTTP.wire.requests.recaps.count == 2 && !mirror.busy { break }; try await Task.sleep(for:.milliseconds(10)) }
        XCTAssertEqual(mirrorHTTP.wire.requests.recaps.map(\.httpMethod),["PUT","DELETE"])
        let outcome16 = await f.client.refresh(); XCTAssertTrue(outcome16); XCTAssertEqual(try f.count("outside_import"),0)
        XCTAssertTrue(try XCTUnwrap(f.client.activity.first).undone)
        let foreignKeys = try await f.local.storage.database.queue.read { try Row.fetchAll($0,sql:"PRAGMA foreign_key_check") }; XCTAssertEqual(foreignKeys,[])
    }
    @MainActor func testUndoingAnAdditionTwiceDoesNotRunDeletionAgain() async throws {
        let f = try Fixture()
        await f.start([Self.item(1,"save_to_recap")]); let refreshed = await f.client.refresh(); XCTAssertTrue(refreshed)
        let activity = try XCTUnwrap(f.client.activity.first)
        try await f.applier.undo(activity,account:f.session.accountID)
        let forgets = try f.local.scalar("SELECT count(*) FROM owner_action WHERE kind='forget'")
        // A stale activity row is an idempotent no-op: the import is already gone, so no second
        // delete or rollup rebuild is attempted.
        try await f.applier.undo(activity,account:f.session.accountID)
        XCTAssertEqual(try f.local.scalar("SELECT count(*) FROM owner_action WHERE kind='forget'"),forgets)
    }
    @MainActor func testRecoveryScanFindsPendingRowsBelowStoredCursorThenPullsNewRowsAfterIt() async throws {
        let f = try Fixture(); try f.applier.store.advance(account:f.session.accountID,id:20)
        await f.start([Self.item(1),Self.item(30)])
        let result = await f.client.refresh(); XCTAssertTrue(result)
        XCTAssertEqual(f.wire.pulls,[0,20]); XCTAssertEqual(f.wire.acks.map(\.0),[1,30])
        XCTAssertEqual(try f.applier.store.cursor(account:f.session.accountID),30)
    }
    @MainActor func testSwitchingAccountDuringPullCancelsOldApplication() async throws {
        let f = try Fixture(); await f.start([Self.item(1)])
        f.wire.beforePull = { try? await Task.sleep(for:.seconds(5)) }
        let work = Task { await f.client.refresh() }
        for _ in 0..<100 {
            if f.wire.pulls.count == 1 { break }
            try await Task.sleep(for:.milliseconds(5))
        }
        await f.client.bind(nil)
        let result = await work.value; XCTAssertFalse(result)
        XCTAssertEqual(try f.count("outside_import"),0); XCTAssertTrue(f.wire.acks.isEmpty)
    }
    @MainActor func testPushTokenRegistrationUsesExactHexAndWriterSession() async throws {
        let f = try Fixture(); await f.start([])
        await f.client.receivedPushToken(Data([0,15,255]))
        XCTAssertEqual(f.wire.tokens.first?.0,"000fff"); XCTAssertEqual(f.wire.tokens.first?.1,ClaudeFeedRuntime.pushEnvironment)
        let outcome17 = await f.client.refresh(); XCTAssertTrue(outcome17); XCTAssertEqual(f.wire.tokens.count,1)
    }
    func testAudioBoundsUseActualBytesAndReturnedContentType() {
        let url = URL(string:"https://fixture.invalid/audio")!
        func response(_ type: String, length: String = "100") -> HTTPURLResponse { HTTPURLResponse(url:url,statusCode:200,httpVersion:nil,headerFields:["Content-Type":type,"Content-Length":length])! }
        XCTAssertTrue(ClaudeAudioDownload.accepts(response("audio/mp4; charset=binary"),bytes:100,limit:100))
        XCTAssertFalse(ClaudeAudioDownload.accepts(response("audio/mp4"),bytes:101,limit:100))
        XCTAssertFalse(ClaudeAudioDownload.accepts(response("audio/mp4",length:"101"),bytes:1,limit:100))
        XCTAssertFalse(ClaudeAudioDownload.accepts(response("text/html"),bytes:100,limit:100))
        for status in [403, 404, 410] {
            let expired = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil,
                                          headerFields: ["Content-Type": "audio/mp4", "Content-Length": "100"])!
            XCTAssertFalse(ClaudeAudioDownload.accepts(expired, bytes: 100, limit: 100))
        }
    }
    /// Audit 2 #20: the iPhone checks the address itself when it fetches the audio link.
    func testAudioLinkMustResolveToAPublicAddressAtFetchTime() async throws {
        for text in ["93.184.216.34", "8.8.8.8", "2606:4700::6810:84e5", "64:ff9b::808:808", "::ffff:8.8.8.8"] {
            XCTAssertTrue(ClaudeAudioAddress.isPublic(try XCTUnwrap(ClaudeAudioAddress.bytes(text))), text)
        }
        for text in ["127.0.0.1", "10.0.0.5", "172.20.1.1", "192.168.1.1", "169.254.169.254", "100.64.0.1", "0.0.0.0",
                     "224.0.0.1", "255.255.255.255", "::1", "::", "fe80::1", "fd00::1", "ff02::1", "::ffff:192.168.1.1",
                     "64:ff9b::a00:1", "2002:c0a8:101::1", "2001:db8::1"] {
            XCTAssertFalse(ClaudeAudioAddress.isPublic(try XCTUnwrap(ClaudeAudioAddress.bytes(text))), text)
        }
        // Refused before any request: a name or literal that resolves to this iPhone or the local network.
        for link in ["https://127.0.0.1/a.m4a", "https://localhost/a.m4a", "https://[::1]/a.m4a", "https://192.168.1.1/a.m4a"] {
            do { _ = try await ClaudeAudioDownload().download(URL(string: link)!, maxBytes: 100); XCTFail(link) }
            catch let error as ClaudeFeedRejection { XCTAssertEqual(error.reason, ClaudeAudioAddress.rejection.reason, link) }
        }
    }
    func testHTTPEnvelopeACKTokenWireAndErrors() async throws {
        let http = FakeAccountHTTP(), session = AccountSession(token:"wire-token",accountID:"a",appleUser:"u",created:false)
        http.responses = [(200,"{\"items\":[{\"id\":7,\"kind\":\"import_transcript\",\"payload\":{\"title\":\"Garden\",\"date\":null,\"text\":\"Hello\",\"speakers\":[]},\"created_at\":1,\"state\":\"pending\",\"reason\":null,\"operation_id\":\"x\"}],\"next_after\":7,\"has_more\":false}"),(200,"{}"),(200,"{}"),(409,"{\"error\":\"not-writer\"}"),(401,"{}")]
        let wire = ClaudeFeedHTTP(http:http,baseURL:URL(string:"https://fixture.invalid")!)
        let page = try await wire.pull(after:4,session:session); XCTAssertEqual(page.items.first?.id,7)
        try await wire.acknowledge(id:7,state:"applied",reason:nil,session:session)
        try await wire.register(token:"00ff",environment:"sandbox",session:session)
        XCTAssertEqual(http.requests[0].url?.query,"after=4"); XCTAssertEqual(http.requests[0].value(forHTTPHeaderField:"Authorization"),"Bearer wire-token")
        XCTAssertEqual(http.requests[1].url?.path,"/v1/feed/7/ack"); XCTAssertEqual(http.requests[1].httpMethod,"POST")
        XCTAssertEqual(try JSONSerialization.jsonObject(with:try XCTUnwrap(http.requests[1].httpBody)) as? [String:String],["state":"applied"])
        XCTAssertEqual(http.requests[2].httpMethod,"PUT")
        do { _ = try await wire.pull(after:0,session:session); XCTFail("expected writer refusal") } catch ClaudeFeedError.writer { }
        do { _ = try await wire.pull(after:0,session:session); XCTFail("expected signed-out") } catch ClaudeFeedError.signedOut { }
    }

    private nonisolated static func isMainThread() -> Bool { Thread.isMainThread }

    private final class OnceFlag {
        private let lock = NSLock()
        private var fired = false

        func claim() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard !fired else { return false }
            fired = true
            return true
        }
    }

    private final class HeldReaders {
        private let release = DispatchSemaphore(value: 0)
        private let enteredGate = AsyncGate()
        private let finishedGate = AsyncGate()
        private let count: Int
        private let lock = NSLock()
        private var remainingEntered: Int
        private var remainingFinished: Int
        private var released = false

        private init(count: Int) {
            self.count = count
            remainingEntered = count
            remainingFinished = count
        }

        static func hold(database: RecapDatabase) async -> HeldReaders {
            let pool = database.queue as? DatabasePool
            let holdCount = pool?.configuration.maximumReaderCount ?? 1
            let holder = HeldReaders(count: holdCount)
            for _ in 0..<holdCount {
                DispatchQueue.global(qos: .userInitiated).async {
                    defer { holder.markFinished() }
                    do {
                        try database.queue.read { _ in
                            holder.markEntered()
                            _ = holder.release.wait(timeout: .now() + .seconds(5))
                        }
                    } catch {
                        holder.markEntered()
                        XCTFail("Failed to hold database reader: \(error)")
                    }
                }
            }
            await holder.enteredGate.wait()
            return holder
        }

        private func markEntered() {
            lock.lock()
            remainingEntered -= 1
            let done = remainingEntered == 0
            lock.unlock()
            if done { enteredGate.open() }
        }

        private func markFinished() {
            lock.lock()
            remainingFinished -= 1
            let done = remainingFinished == 0
            lock.unlock()
            if done { finishedGate.open() }
        }

        var isStillHeld: Bool {
            lock.lock()
            defer { lock.unlock() }
            return remainingFinished > 0
        }

        func releaseAll() {
            lock.lock()
            defer { lock.unlock() }
            guard !released else { return }
            released = true
            for _ in 0..<count {
                release.signal()
            }
        }

        func waitFinished() async {
            releaseAll()
            await finishedGate.wait()
        }
    }

    private final class AsyncGate {
        private let lock = NSLock()
        private var waiters: [CheckedContinuation<Void, Never>] = []
        private var opened = false

        func wait() async {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                lock.lock()
                if opened {
                    lock.unlock()
                    continuation.resume()
                    return
                }
                waiters.append(continuation)
                lock.unlock()
            }
        }

        func open() {
            lock.lock()
            opened = true
            let pending = waiters
            waiters.removeAll()
            lock.unlock()
            for continuation in pending {
                continuation.resume()
            }
        }
    }

    private final class BlockGate {
        private let group = DispatchGroup()
        private let lock = NSLock()
        private var opened = false

        init() { group.enter() }

        func wait() {
            _ = group.wait(timeout: .now() + .seconds(5))
        }

        func open() {
            lock.lock()
            defer { lock.unlock() }
            guard !opened else { return }
            opened = true
            group.leave()
        }
    }

    private static func seedActivity(
        _ f: Fixture,
        account: String,
        id: Int64,
        kind: String = "update_recap",
        title: String = "Updated recap",
        importID: Int64? = nil,
        undone: Bool = false,
        undoJSON: String? = nil,
        undoReason: String? = nil,
        state: String = "applied"
    ) async throws {
        try await f.local.storage.database.queue.write { db in
            try db.execute(
                sql: """
                    INSERT INTO claude_feed_application
                      (account_id,change_id,kind,title,import_id,state,undone,undo_json,undo_reason)
                    VALUES(?,?,?,?,?,?,?,?,?)
                    """,
                arguments: [account, id, kind, title, importID, state, undone, undoJSON, undoReason]
            )
        }
    }

    @MainActor func testBindWithHeldDatabaseReadersDoesNotBlockMainActorAndClearsOnRebindToNil() async throws {
        let f = try Fixture()
        try await Self.seedActivity(f, account: f.session.accountID, id: 1, title: "First account change")
        let entered = expectation(description: "activity reader entered")
        let enteredOnce = OnceFlag()
        var ranOffMain = false
        let offMainLock = NSLock()
        let client = ClaudeFeedClient(
            transport: f.wire,
            applier: f.applier,
            activityReader: { store, account in
                let offMain = !Self.isMainThread()
                offMainLock.lock()
                ranOffMain = offMain
                offMainLock.unlock()
                if enteredOnce.claim() { entered.fulfill() }
                return try store.activity(account: account)
            }
        )
        let readers = await HeldReaders.hold(database: f.local.storage.database)
        defer { readers.releaseAll() }

        let bindTask = Task { await client.bind(f.session) }
        await fulfillment(of: [entered], timeout: 5)
        await client.bind(nil)
        XCTAssertTrue(readers.isStillHeld, "Rebinding to nil must finish without waiting for held database readers")
        XCTAssertTrue(client.activity.isEmpty)
        XCTAssertNil(client.message)

        await readers.waitFinished()
        await bindTask.value
        offMainLock.lock()
        let observedOffMain = ranOffMain
        offMainLock.unlock()
        XCTAssertTrue(observedOffMain, "Activity reload must run off the main thread")
        XCTAssertTrue(client.activity.isEmpty, "Stale completion after bind(nil) must not restore old activity")
        XCTAssertNil(client.message)
    }

    @MainActor func testBindClearsPriorActivityBeforeWaitingForPreviousWorker() async throws {
        let f = try Fixture()
        let other = AccountSession(token: "other-token", accountID: "other-account", appleUser: "other-apple", created: false)
        await f.start([Self.item(1)])
        let initial = await f.client.refresh()
        XCTAssertTrue(initial)
        XCTAssertEqual(f.client.activity.count, 1)

        f.wire.items = [Self.item(2)]
        let pullEntered = expectation(description: "pull entered")
        let pullOnce = OnceFlag()
        let releasePull = AsyncGate()
        defer { releasePull.open() }
        var pullHeld = true
        f.wire.beforePull = {
            if pullOnce.claim() { pullEntered.fulfill() }
            await releasePull.wait()
            pullHeld = false
        }

        let refreshTask = Task { await f.client.refresh() }
        await fulfillment(of: [pullEntered], timeout: 5)

        let cleared = expectation(description: "prior activity cleared before worker finished")
        let clearedOnce = OnceFlag()
        let cancellable = f.client.$activity.dropFirst().sink { items in
            if items.isEmpty, clearedOnce.claim() {
                cleared.fulfill()
            }
        }
        defer { cancellable.cancel() }

        let rebindTask = Task { await f.client.bind(other) }
        await fulfillment(of: [cleared], timeout: 5)
        XCTAssertTrue(pullHeld, "Prior activity must clear while the previous worker is still suspended")
        XCTAssertTrue(f.client.activity.isEmpty)

        releasePull.open()
        await rebindTask.value
        _ = await refreshTask.value
        XCTAssertTrue(f.client.activity.isEmpty)
        XCTAssertNil(f.client.message)
    }

    @MainActor func testRebindBackToOldAccountDuringSwitchDoesNotRepopulateOldActivity() async throws {
        let f = try Fixture()
        let other = AccountSession(token: "other-token", accountID: "other-account", appleUser: "other-apple", created: false)
        try await Self.seedActivity(f, account: f.session.accountID, id: 1, title: "Account A change")
        try await Self.seedActivity(f, account: other.accountID, id: 2, title: "Account B change")
        let lock = NSLock()
        var switchHeld = false
        var readsDuringSwitch = 0
        let client = ClaudeFeedClient(
            transport: f.wire,
            applier: f.applier,
            activityReader: { store, account in
                lock.lock()
                if switchHeld { readsDuringSwitch += 1 }
                lock.unlock()
                return try store.activity(account: account)
            }
        )
        await client.bind(f.session)
        XCTAssertEqual(client.activity.map(\.id), [1])

        let pullEntered = expectation(description: "pull entered")
        let pullOnce = OnceFlag()
        let releasePull = AsyncGate()
        defer { releasePull.open() }
        f.wire.beforePull = {
            if pullOnce.claim() { pullEntered.fulfill() }
            await releasePull.wait()
        }
        let refreshTask = Task { await client.refresh() }
        await fulfillment(of: [pullEntered], timeout: 5)

        let cleared = expectation(description: "old activity cleared")
        let clearedOnce = OnceFlag()
        var repopulatedDuringSwitch = false
        let cancellable = client.$activity.dropFirst().sink { items in
            if items.isEmpty, clearedOnce.claim() {
                cleared.fulfill()
            } else if !items.isEmpty {
                lock.lock()
                if switchHeld { repopulatedDuringSwitch = true }
                lock.unlock()
            }
        }
        defer { cancellable.cancel() }

        let rebindB = Task { await client.bind(other) }
        await fulfillment(of: [cleared], timeout: 5)
        lock.lock()
        switchHeld = true
        lock.unlock()

        let rebindA = Task { await client.bind(f.session) }
        await Task.yield()
        lock.lock()
        let observedReads = readsDuringSwitch
        let observedRepopulated = repopulatedDuringSwitch
        switchHeld = false
        lock.unlock()
        XCTAssertEqual(observedReads, 0, "Old session must not trigger an activity read while switching")
        XCTAssertFalse(observedRepopulated, "Old session must not repopulate activity while switching")
        XCTAssertTrue(client.activity.isEmpty)

        releasePull.open()
        await rebindB.value
        await rebindA.value
        _ = await refreshTask.value
        XCTAssertEqual(client.activity.map(\.id), [1], "Latest bind back to account A should win after worker exits")
        XCTAssertNil(client.message)
    }

    @MainActor func testBindNilDuringAccountSwitchSupersedesPendingBind() async throws {
        let f = try Fixture()
        let other = AccountSession(token: "other-token", accountID: "other-account", appleUser: "other-apple", created: false)
        try await Self.seedActivity(f, account: f.session.accountID, id: 1, title: "Account A change")
        try await Self.seedActivity(f, account: other.accountID, id: 2, title: "Account B change")
        let lock = NSLock()
        var otherReads = 0
        let client = ClaudeFeedClient(
            transport: f.wire,
            applier: f.applier,
            activityReader: { store, account in
                if account == other.accountID {
                    lock.lock()
                    otherReads += 1
                    lock.unlock()
                }
                return try store.activity(account: account)
            }
        )
        await client.bind(f.session)
        XCTAssertEqual(client.activity.map(\.id), [1])

        let pullEntered = expectation(description: "pull entered")
        let pullOnce = OnceFlag()
        let releasePull = AsyncGate()
        defer { releasePull.open() }
        f.wire.beforePull = {
            if pullOnce.claim() { pullEntered.fulfill() }
            await releasePull.wait()
        }
        let refreshTask = Task { await client.refresh() }
        await fulfillment(of: [pullEntered], timeout: 5)

        let cleared = expectation(description: "activity cleared")
        let clearedOnce = OnceFlag()
        let cancellable = client.$activity.dropFirst().sink { items in
            if items.isEmpty, clearedOnce.claim() { cleared.fulfill() }
        }
        defer { cancellable.cancel() }

        let rebindB = Task { await client.bind(other) }
        await fulfillment(of: [cleared], timeout: 5)
        let rebindNil = Task { await client.bind(nil) }
        await Task.yield()

        releasePull.open()
        await rebindB.value
        await rebindNil.value
        _ = await refreshTask.value
        lock.lock()
        let observedOtherReads = otherReads
        lock.unlock()
        XCTAssertEqual(observedOtherReads, 0, "bind(nil) during switch must supersede the pending bind")
        XCTAssertTrue(client.activity.isEmpty)
        XCTAssertNil(client.message)
    }

    @MainActor func testStaleAccountLoadDoesNotOverwriteReboundAccount() async throws {
        let f = try Fixture()
        let other = AccountSession(token: "other-token", accountID: "other-account", appleUser: "other-apple", created: false)
        try await Self.seedActivity(f, account: f.session.accountID, id: 1, title: "Account A change")
        try await Self.seedActivity(f, account: other.accountID, id: 2, title: "Account B change")
        let firstEntered = expectation(description: "account A load entered")
        let firstOnce = OnceFlag()
        let releaseFirst = BlockGate()
        defer { releaseFirst.open() }
        let client = ClaudeFeedClient(
            transport: f.wire,
            applier: f.applier,
            activityReader: { store, account in
                if account == f.session.accountID {
                    if firstOnce.claim() { firstEntered.fulfill() }
                    releaseFirst.wait()
                }
                return try store.activity(account: account)
            }
        )

        let bindA = Task { await client.bind(f.session) }
        await fulfillment(of: [firstEntered], timeout: 5)
        await client.bind(other)
        XCTAssertEqual(client.activity.map(\.id), [2])
        XCTAssertEqual(client.activity.map(\.title), ["Account B change"])

        releaseFirst.open()
        await bindA.value
        XCTAssertEqual(client.activity.map(\.id), [2], "Stale account A load must not overwrite account B activity")
        XCTAssertEqual(client.activity.map(\.title), ["Account B change"])
        XCTAssertNil(client.message)
    }

    @MainActor func testStaleSameSessionReloadAndErrorDoNotOverwriteNewerActivity() async throws {
        let f = try Fixture()
        try await Self.seedActivity(f, account: f.session.accountID, id: 1, title: "Original change")
        let lock = NSLock()
        var calls = 0
        let firstEntered = expectation(description: "first reload entered")
        let firstOnce = OnceFlag()
        let releaseFirst = BlockGate()
        defer { releaseFirst.open() }
        let client = ClaudeFeedClient(
            transport: f.wire,
            applier: f.applier,
            activityReader: { store, account in
                lock.lock()
                calls += 1
                let call = calls
                lock.unlock()
                if call == 1 {
                    if firstOnce.claim() { firstEntered.fulfill() }
                    releaseFirst.wait()
                    return [ClaudeActivity(id: 1, kind: "update_recap", title: "Stale snapshot", importID: nil, undone: false)]
                }
                return try store.activity(account: account)
            }
        )

        let staleSuccess = Task { await client.bind(f.session) }
        await fulfillment(of: [firstEntered], timeout: 5)
        try await Self.seedActivity(f, account: f.session.accountID, id: 2, title: "Newer change")
        await client.bind(f.session)
        XCTAssertEqual(client.activity.map(\.id), [2, 1])

        releaseFirst.open()
        await staleSuccess.value
        XCTAssertEqual(client.activity.map(\.id), [2, 1], "Stale same-session success must not revert newer activity")
        XCTAssertNil(client.message)

        var errorCalls = 0
        let secondEntered = expectation(description: "second reload entered")
        let secondOnce = OnceFlag()
        let releaseSecond = BlockGate()
        defer { releaseSecond.open() }
        let errorClient = ClaudeFeedClient(
            transport: f.wire,
            applier: f.applier,
            activityReader: { store, account in
                lock.lock()
                errorCalls += 1
                let call = errorCalls
                lock.unlock()
                if call == 1 {
                    if secondOnce.claim() { secondEntered.fulfill() }
                    releaseSecond.wait()
                    throw URLError(.cannotLoadFromNetwork)
                }
                return try store.activity(account: account)
            }
        )
        let staleError = Task { await errorClient.bind(f.session) }
        await fulfillment(of: [secondEntered], timeout: 5)
        await errorClient.bind(f.session)
        XCTAssertEqual(errorClient.activity.map(\.id), [2, 1])

        releaseSecond.open()
        await staleError.value
        XCTAssertEqual(errorClient.activity.map(\.id), [2, 1])
        XCTAssertNil(errorClient.message, "Stale reload error must not overwrite newer activity or show an error")
    }

    @MainActor func testCancelSuppressesInFlightActivityResultAndError() async throws {
        let f = try Fixture()
        try await Self.seedActivity(f, account: f.session.accountID, id: 1, title: "Old change")
        let entered = expectation(description: "activity load entered")
        let enteredOnce = OnceFlag()
        let release = BlockGate()
        defer { release.open() }
        let client = ClaudeFeedClient(
            transport: f.wire,
            applier: f.applier,
            activityReader: { _, _ in
                if enteredOnce.claim() { entered.fulfill() }
                release.wait()
                throw URLError(.cannotLoadFromNetwork)
            }
        )

        let bindTask = Task { await client.bind(f.session) }
        await fulfillment(of: [entered], timeout: 5)
        client.cancel()
        release.open()
        await bindTask.value
        XCTAssertTrue(client.activity.isEmpty)
        XCTAssertNil(client.message, "Cancelled activity load must not publish an error message")
    }

    @MainActor func testBindToNilDuringScanActivityReloadDoesNotWaitForHeldReader() async throws {
        let f = try Fixture()
        f.wire.items = [Self.item(1)]
        let entered = expectation(description: "scan activity reload entered")
        let enteredOnce = OnceFlag()
        let release = BlockGate()
        defer { release.open() }
        let client = ClaudeFeedClient(
            transport: f.wire,
            applier: f.applier,
            activityReader: { store, account in
                let loaded = try store.activity(account: account)
                if !loaded.isEmpty {
                    if enteredOnce.claim() { entered.fulfill() }
                    release.wait()
                }
                return loaded
            }
        )
        await client.bind(f.session)

        let refreshTask = Task { await client.refresh() }
        await fulfillment(of: [entered], timeout: 5)
        await client.bind(nil)
        XCTAssertTrue(client.activity.isEmpty)
        XCTAssertNil(client.message)
        release.open()
        _ = await refreshTask.value
        XCTAssertTrue(client.activity.isEmpty)
        XCTAssertNil(client.message)
        XCTAssertEqual(f.wire.acks.map(\.0), [1])
        XCTAssertEqual(try f.applier.store.cursor(account: f.session.accountID), 1)
    }

    @MainActor func testActivityPreservesMissingCorruptAndUndoSemantics() async throws {
        let f = try Fixture()
        try await f.local.storage.database.queue.write { db in
            try db.execute(sql: "INSERT INTO conversation(id,start_time,end_time,day,state) VALUES(50,1000,2000,'2026-01-10','closed')")
        }
        let missingUndo = String(decoding: try JSONEncoder().encode(ClaudeEditUndo(conversationID: 999)), as: UTF8.self)
        let existingUndo = String(decoding: try JSONEncoder().encode(ClaudeEditUndo(conversationID: 50)), as: UTF8.self)
        let pendingExternalUndo = String(decoding: try JSONEncoder().encode(ClaudeEditUndo(externalRemovalPending: true)), as: UTF8.self)
        try await Self.seedActivity(f, account: f.session.accountID, id: 1, kind: "delete_conversation", title: "Deleted missing receipt", undoJSON: nil)
        try await Self.seedActivity(f, account: f.session.accountID, id: 2, kind: "delete_conversation", title: "Deleted corrupt receipt", undoJSON: "{not-json")
        try await Self.seedActivity(f, account: f.session.accountID, id: 3, kind: "update_recap", title: "Corrupt edit receipt", undoJSON: "{not-json", undoReason: "Stored reason")
        try await Self.seedActivity(f, account: f.session.accountID, id: 4, kind: "update_recap", title: "Corrupt statements field", undoJSON: #"{"conversationID":999,"statements":"not-an-array"}"#, undoReason: "Stored reason")
        try await Self.seedActivity(f, account: f.session.accountID, id: 5, kind: "update_recap", title: "Missing conversation edit", undoJSON: missingUndo)
        try await Self.seedActivity(f, account: f.session.accountID, id: 6, kind: "update_recap", title: "Existing conversation edit", undoJSON: existingUndo)
        try await Self.seedActivity(f, account: f.session.accountID, id: 7, kind: "create_reminder", title: "Pending external removal", undone: true, undoJSON: pendingExternalUndo)
        try await Self.seedActivity(f, account: f.session.accountID, id: 8, kind: "import_transcript", title: "Removed import", importID: nil)
        try await Self.seedActivity(f, account: f.session.accountID, id: 9, kind: "update_recap", title: "Still applying", state: "applying")
        try await Self.seedActivity(f, account: "other-account", id: 10, kind: "update_recap", title: "Other account")

        let loaded = try f.applier.store.activity(account: f.session.accountID)
        XCTAssertEqual(loaded.map(\.id), [8, 7, 6, 5, 4, 3, 2, 1])

        let byID = Dictionary(uniqueKeysWithValues: loaded.map { ($0.id, $0) })
        XCTAssertEqual(byID[1]?.undoReason, ClaudeEditUndo.missingAudio)
        XCTAssertEqual(byID[1]?.undone, false)
        XCTAssertEqual(byID[2]?.undoReason, ClaudeEditUndo.missingAudio)
        XCTAssertEqual(byID[2]?.undone, false)
        XCTAssertEqual(byID[3]?.undoReason, "Stored reason")
        XCTAssertEqual(byID[4]?.undoReason, "Stored reason")
        XCTAssertEqual(byID[5]?.undoReason, "Can’t undo: the conversation no longer exists on this iPhone.")
        XCTAssertNil(byID[6]?.undoReason)
        XCTAssertEqual(byID[7]?.undone, false)
        XCTAssertEqual(byID[8]?.undone, true)
    }

    /// Release finding #1171-1: a prior session's push-token registration finishing after cancellation/rebind
    /// must not leave a receipt that causes the new session to skip registering the same APNs token, while
    /// same-session refreshes still deduplicate.
    @MainActor func testLateRegisterCompletionAcrossRebindDoesNotSkipNewWriterAndSameSessionDeduplicates() async throws {
        let f = try Fixture()
        let sessionA = f.session
        let sessionB = AccountSession(token: "token-b", accountID: "account-b", appleUser: "apple-b", created: false)
        await f.client.bind(sessionA)

        var enteredContinuation: CheckedContinuation<Void, Never>?
        var releaseContinuation: CheckedContinuation<Void, Never>?
        var entered = false
        f.wire.beforeRegister = { _, session in
            guard session == sessionA else { return }
            entered = true
            enteredContinuation?.resume()
            enteredContinuation = nil
            // Deliberately complete normally even after task cancellation, simulating an HTTP reply arriving at cancel.
            await withCheckedContinuation { continuation in
                releaseContinuation = continuation
            }
        }

        let tokenData = Data([0xab, 0xcd, 0xef])
        let registerA = Task { await f.client.receivedPushToken(tokenData) }
        if !entered {
            await withCheckedContinuation { continuation in
                if entered { continuation.resume() } else { enteredContinuation = continuation }
            }
        }

        let bindB = Task { await f.client.bind(sessionB) }
        await Task.yield()
        await Task.yield()

        // Release session A's in-flight registration after bind(sessionB) has cancelled A's worker.
        releaseContinuation?.resume()
        releaseContinuation = nil
        await bindB.value
        await registerA.value

        let firstB = await f.client.refresh()
        XCTAssertTrue(firstB)
        XCTAssertEqual(f.wire.registeredSessions.count, 2, "Session B must register the same device token under session B")
        XCTAssertEqual(f.wire.registeredSessions.map(\.token), ["abcdef", "abcdef"])
        XCTAssertEqual(f.wire.registeredSessions.map(\.session), [sessionA, sessionB])

        let secondB = await f.client.refresh()
        XCTAssertTrue(secondB)
        XCTAssertEqual(f.wire.registeredSessions.count, 2, "Same-session refresh must still deduplicate an unchanged token")
    }
}
