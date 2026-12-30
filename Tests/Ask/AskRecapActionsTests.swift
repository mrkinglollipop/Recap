import XCTest
import GRDB
@testable import Recap

final class AskRecapActionsTests: XCTestCase {
    final class Fixture {
        let queue: QueueFixture
        let defaults: AccountSettings
        let exchange: AskService.ExchangeID
        var registry: AskRecapActions { AskRecapActions(database: queue.database, defaults: defaults, keys: Keys(), onDeviceOnly: { false }, now: { self.queue.now }) }
        /// `onDisk`: a real file opens a DatabasePool, as on the phone, whose reads never wait for the writer.
        init(onDisk: Bool = false) throws {
            let queue = try QueueFixture(onDisk: onDisk)
            self.queue = queue
            defaults = try AccountSettings(database: queue.database)
            try FileManager.default.createDirectory(at: queue.uploads, withIntermediateDirectories: true)
            exchange = try queue.database.queue.write { db in
                let value = try AskStore(database: queue.database).beginExchange(db, threadID: nil, question: "Redo this", scope: .everything, scopeLabel: "")
                return .init(threadID: value.threadID, id: value.exchangeID, uid: value.exchangeUID)
            }
            queue.settings = registry.settings
        }
        func action(_ name: AskRecapAction, _ args: [String: String]) throws -> AskAction {
            // Exercise the domain adapter directly; Ask's screen-only boundary is covered by AskScreenRoutesTests.
            if name == .redo {
                let uid = try registry.propose(name, arguments: args, exchangeID: exchange.id, exchangeUID: exchange.uid)
                return try XCTUnwrap(AskActionStore(database: queue.database).action(uid: uid))
            }
            var state = AskTools.State()
            let tools = AskTools(database: queue.database, asks: AskStore(database: queue.database), recapActions: registry)
            let output = try tools.run(call: .init(callID: "test", name: name.rawValue, arguments: AskTools.json(args)), exchangeID: exchange.id, exchangeUID: exchange.uid, state: &state)
            let object = try AskToolFixture.object(Data(output.utf8))
            XCTAssertEqual(object["status"] as? String, name.isImmediateOwnerAction ? "done" : "proposed", output)
            return try XCTUnwrap(AskActionStore(database: queue.database).action(uid: XCTUnwrap(object["uid"] as? String)))
        }
        func saved(_ action: AskAction) throws -> AskAction { try XCTUnwrap(AskActionStore(database: queue.database).action(uid: action.uid)) }
        func extract(_ id: Int64, _ text: String) throws {
            let job = try XCTUnwrap(queue.desired(id).first { $0.state == "queued" })
            let prepared = try queue.prepare(job)
            let response = ClaudeProviderTests.response(content: [["type": "text", "text": text]], model: job.model)
            XCTAssertEqual(try queue.queue.receive(prepared, .response(status: 200, data: response, headers: [:]), pauses: queue.pauses), .received)
            try queue.queue.applyReady()
        }
        func completed() throws -> Int64 {
            let id = try queue.conversation([("hello",t0,t0+10_000),("second talk",t0+50_000,t0+60_000)])
            try extract(id, extraction(items: [XItem(text: "original fact", chunks: ["c1"])]))
            return id
        }
    }
    func testImmediateGistEditMarksOwnerQueuesNothingAndUndoRestores() throws {
        let f=try Fixture(),id=try f.completed(),jobs=try f.queue.count("SELECT count(*) FROM job")
        let before=try f.queue.store.summary(scope:"conversation",key:String(id))!.body
        let action=try f.action(.editRecap,["conversation_id":String(id),"field":"gist","value":"Owner gist"])
        let row=try f.queue.database.queue.read { try Row.fetchOne($0,sql:"SELECT body,gist_owner_edited FROM summary WHERE scope='conversation' AND scope_key=?",arguments:[String(id)])! }
        XCTAssertEqual((row["gist_owner_edited"] as Int64),1); XCTAssertTrue((row["body"] as String).contains("Owner gist"))
        XCTAssertEqual(try f.queue.count("SELECT count(*) FROM job"),jobs); XCTAssertEqual(action.state,"added")
        try f.registry.undo(uid:action.uid)
        let restored=try f.queue.database.queue.read { try Row.fetchOne($0,sql:"SELECT body,gist_owner_edited FROM summary WHERE scope='conversation' AND scope_key=?",arguments:[String(id)])! }
        XCTAssertEqual(restored["body"] as String,before); XCTAssertEqual(restored["gist_owner_edited"] as Int64,0)
    }
    func testAskUndoJournalsCancellationAndReplayKeepsOldGist() throws {
        let f=try Fixture(),id=try f.completed()
        let before=try f.queue.store.summary(scope:"conversation",key:String(id))!.body
        let action=try f.action(.editRecap,["conversation_id":String(id),"field":"gist","value":"Temporary gist"])
        try f.registry.undo(uid:action.uid)
        XCTAssertEqual(try f.queue.count("SELECT count(*) FROM owner_action WHERE uid='\(action.uid):undo' AND payload LIKE '%mcp4_undo%'"),1)
        try f.queue.database.queue.write { db in
            try db.execute(sql:"UPDATE owner_action SET replayed_at=NULL WHERE uid IN (?,?)",arguments:[action.uid,action.uid+":undo"])
        }
        let repository=try TranscriptRepository(database:f.queue.database,root:f.queue.uploads,rewriteAfterCommit:false)
        let store=ProcessingStore(database:f.queue.database)
        let builder=ConversationBuilder(store:store,coverage:{ try repository.coverage(in:$0) },settings:{ .current() })
        try OwnerJournal(database:f.queue.database,repository:repository,builder:builder,store:store,settings:{ .current() }).retryPending()
        XCTAssertEqual(try f.queue.store.summary(scope:"conversation",key:String(id))?.body,before)
    }
    func testAskTopicsUndoRefusesAfterOwnerReplacement() throws {
        let f=try Fixture(),id=try f.completed()
        try f.queue.database.queue.write { db in try db.execute(sql:"INSERT INTO thread(id,title) VALUES(901,'Claude'),(902,'Owner')") }
        let action=try f.action(.editTopics,["conversation_id":String(id),"topic_ids":"901"])
        try PeopleTopicsStore(database:f.queue.database).setTopics(conversation:id,to:[902])
        try f.registry.undo(uid:action.uid)
        let saved=try f.saved(action)
        XCTAssertEqual(saved.state,"added"); XCTAssertTrue(saved.detail.contains("left it as you made it"))
        XCTAssertEqual(try f.queue.database.queue.read { try Int64.fetchAll($0,sql:"SELECT thread_id FROM conversation_thread WHERE conversation_id=?",arguments:[id]) },[902])
    }
    func testAskCreateFollowUpNormalizesEmptyOptionalFields() throws {
        let f=try Fixture(),id=try f.completed()
        let action=try f.action(.addFollowUp,["conversation_id":String(id),"text":"Call back","owner":"","person_id":"","due":"","status":""])
        let row=try f.queue.database.queue.read { try Row.fetchOne($0,sql:"SELECT follow_up_status,direction,follow_up_owner,person_id FROM item WHERE uid=?",arguments:["mcp-follow-up:"+action.uid])! }
        XCTAssertEqual(row["follow_up_status"] as String,"open"); XCTAssertEqual(row["direction"] as String,"none")
        XCTAssertNil(row["follow_up_owner"] as String?); XCTAssertNil(row["person_id"] as Int64?)
    }
    func testAskCannotMarkACommitmentDone() throws {
        let f=try Fixture(),id=try f.completed()
        let added=try f.action(.addFollowUp,["conversation_id":String(id),"text":"Call back","owner":"","person_id":"","due":"","status":"done"])
        let uid="mcp-follow-up:"+added.uid
        XCTAssertEqual(try f.queue.database.queue.read { try String.fetchOne($0,sql:"SELECT follow_up_status FROM item WHERE uid=?",arguments:[uid]) },"open")
        XCTAssertThrowsError(try f.registry.propose(.editFollowUp,arguments:["item_id":uid,"field":"status","value":"done"],exchangeID:f.exchange.id,exchangeUID:f.exchange.uid)) { XCTAssertTrue($0.localizedDescription.contains("no open or done state")) }
        XCTAssertEqual(try f.queue.database.queue.read { try String.fetchOne($0,sql:"SELECT follow_up_status FROM item WHERE uid=?",arguments:[uid]) },"open")
    }
    func testItemAndTranscriptEditsUseSharedGuardedUndo() throws {
        let f=try Fixture(),id=try f.completed()
        let item=try f.queue.database.queue.read { try Row.fetchOne($0,sql:"SELECT uid,text FROM item WHERE conversation_id=? AND kind!='promise'",arguments:[id])! }
        let itemAction=try f.action(.editItem,["item_id":item["uid"],"text":"Changed fact"])
        XCTAssertEqual(try f.queue.database.queue.read { try String.fetchOne($0,sql:"SELECT text FROM item WHERE uid=?",arguments:[item["uid"] as String]) },"Changed fact")
        try f.registry.undo(uid:itemAction.uid)
        XCTAssertEqual(try f.queue.database.queue.read { try String.fetchOne($0,sql:"SELECT text FROM item WHERE uid=?",arguments:[item["uid"] as String]) },item["text"] as String)
        let transcriptAction=try f.action(.fixTranscript,["conversation_id":String(id),"line":"1","text":"Corrected words"])
        XCTAssertTrue(try f.queue.database.queue.read { try String.fetchOne($0,sql:"SELECT text FROM transcript_chunk ORDER BY id LIMIT 1",arguments:[]) }?.contains("Corrected words") == true)
        try f.registry.undo(uid:transcriptAction.uid)
        XCTAssertTrue(try f.queue.database.queue.read { try String.fetchOne($0,sql:"SELECT text FROM transcript_chunk ORDER BY id LIMIT 1",arguments:[]) }?.contains("hello") == true)
    }
    struct Keys: ProviderKeyStoring {
        var available = true
        func read(for provider: ProcessingProvider) throws -> String? { nil }
        func contains(_ provider: ProcessingProvider) throws -> Bool { available }
        func save(_ key: String, for provider: ProcessingProvider) throws {}
        func delete(for provider: ProcessingProvider) throws {}
        func containsClaude(account: String) throws -> Bool { available }
    }
    func testMigrationKeepsExistingJobsInputsReceiptsAndPhoneCards() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("askr-upgrade-" + UUID().uuidString + ".sqlite").path
        defer { for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: path + suffix) } }
        let old = try RecapDatabase(path: path, stopAfter: "rule1-processing-intervals")
        try old.queue.write { db in
            try db.execute(sql: "INSERT INTO job(id,job_key,generation,kind,target,input_rev,reason,route,state,provider,model,effort,prompt_version,schema_version,created_at,updated_at) VALUES(1,'key','generation','extract','1',1,'new','live','done','anthropic','claude-opus-5-5','medium',1,1,1,1)")
            try db.execute(sql: "INSERT INTO job_input(job_id,start_time,end_time) VALUES(1,100,200)")
            try db.execute(sql: "INSERT INTO job_attempt(job_id,started_at,outcome,cost_microusd) VALUES(1,1,'ok',40000)")
            try db.execute(sql: "INSERT INTO run(job_id,kind,target,input_rev,provider,model,prompt_version,schema_version,origin,finished_at) VALUES(1,'extract','1',1,'anthropic','claude-opus-5-5',1,1,'cloud',1)")
            let exchange = try AskStore(database: old).beginExchange(db, threadID: nil, question: "Plan", scope: .everything, scopeLabel: "")
            try db.execute(sql: "INSERT INTO ask_action(uid,exchange_id,kind,title) VALUES('existing',?,'reminder','Kept')", arguments: [exchange.exchangeID])
        }
        try old.queue.close()
        let current = try RecapDatabase(path: path)
        try current.queue.write { db in
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT job_id FROM run"), 1)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM job_input WHERE job_id=1"), 1)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT cost_microusd FROM job_attempt WHERE job_id=1"), 40000)
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT title FROM ask_action WHERE uid='existing'"), "Kept")
            try db.execute(sql: "UPDATE job SET reason='ask' WHERE id=1")
            XCTAssertTrue(try Row.fetchAll(db, sql: "PRAGMA foreign_key_check").isEmpty)
        }
        try current.queue.close()
    }
    func testRegistrySchemasAndWriteDispatch() throws {
        for action in AskRecapAction.allCases {
            let definition = try XCTUnwrap(AskTools.definitions.first { $0.name == action.rawValue })
            XCTAssertTrue(AskTools.writes(definition.name))
            XCTAssertEqual(definition.parameters["additionalProperties"], .bool(false))
            XCTAssertEqual(definition.parameters["required"]?.array?.count, action.peopleAction?.fields.count ?? action.editFields?.count ?? action.topicFields?.count ?? (action == .saveTemplate ? 3 : [.separate, .combine].contains(action) ? 2 : 1))
        }
        XCTAssertTrue(AskPrompt.instructions.contains("ask one question"))
        XCTAssertTrue(AskPrompt.instructions.contains("never everything"))
    }
    func testSettingsRejectsRetiredPersistedModelLikeTheModelPicker() throws {
        let f = try Fixture()
        f.defaults.set("claude-retired", forKey: "processing.model.anthropic")
        XCTAssertEqual(f.registry.settings.model, ProcessingProvider.anthropic.defaultModel)
        XCTAssertEqual(f.registry.settings.model, ClaudePreferences.model(f.defaults))
    }
    func testCurrentRecapProposesWithoutQueuingThenTapQueuesAskLiveAndUndoRestores() throws {
        let f = try Fixture(), id = try f.completed()
        let before = try f.queue.count("SELECT count(*) FROM job")
        let summary = try f.queue.store.summary(scope: "conversation", key: String(id))?.body
        let action = try f.action(.redo, ["conversation_id": String(id)])
        XCTAssertEqual(try f.queue.count("SELECT count(*) FROM job"), before)
        XCTAssertEqual(try f.queue.desired(id).count, 0)
        try f.registry.apply(uid: action.uid)
        let job = try XCTUnwrap(f.queue.desired(id).first)
        XCTAssertEqual(job.reason, "ask"); XCTAssertEqual(job.route, "live"); XCTAssertEqual(job.provider, "anthropic")
        XCTAssertEqual(try f.saved(action).state, "running")
        try f.registry.apply(uid: action.uid)
        XCTAssertEqual(try f.queue.desired(id).count, 1)
        // Runtime's ordinary provider reconciliation must preserve the explicitly requested Claude call.
        _ = try f.queue.queue.replaceGenerations(settings: .init(provider: "openrouter", model: "another", effort: "low"))
        XCTAssertEqual(try f.queue.desired(id).first?.provider, "anthropic")
        try f.extract(id, extraction(people: [("np1", "New person")], threads: [("nt1", "New topic")], items: [XItem(text: "replacement", chunks: ["c2"], person: "np1", thread: "nt1")]))
        try f.registry.refresh()
        XCTAssertEqual(try f.saved(action).state, "added")
        XCTAssertEqual(f.registry.results(try f.saved(action)), [id])
        try f.registry.undo(uid: action.uid)
        XCTAssertEqual(try f.saved(action).state, "undone")
        XCTAssertEqual(try f.queue.store.summary(scope: "conversation", key: String(id))?.body, summary)
        XCTAssertEqual(try f.queue.items(id).map(\.text), ["original fact"])
    }
    func testRedoIgnoresScrubbedCancelledRedoReceipt() throws {
        let f = try Fixture(), id = try f.completed()
        let cancelled = try f.action(.redo, ["conversation_id": String(id)])
        try AskActionStore(database: f.queue.database).finish(uid: cancelled.uid, state: "cancelled")
        XCTAssertEqual(try f.saved(cancelled).target, "{}")

        let active = try f.action(.redo, ["conversation_id": String(id)])
        XCTAssertNoThrow(try f.registry.apply(uid: active.uid))
        XCTAssertEqual(try f.saved(active).state, "running")
    }
    func testRedoDoesNotApplyUnconfirmedModelBoundaryChanges() throws {
        let f = try Fixture(), id = try f.completed()
        let action = try f.action(.redo, ["conversation_id": String(id)])
        try f.registry.apply(uid: action.uid)
        var result = try AskToolFixture.object(Data(extraction(items: []).utf8))
        result["looks_like_two"] = true; result["split_at_line"] = 2
        try f.extract(id, AskTools.json(result))
        XCTAssertEqual(try f.queue.store.conversations().count, 1)
        XCTAssertEqual(try f.queue.count("SELECT count(*) FROM conversation_adjustment"), 0)
    }
    func testConfirmedRedoUsesClaudeActiveAccountThroughLiveTransport() async throws {
        let f = try Fixture(), id = try f.completed()
        f.defaults.set("2", forKey: "processing.claude.active")
        let action = try f.action(.redo, ["conversation_id": String(id)])
        try f.registry.apply(uid: action.uid)
        let http = FakeProcessingHTTP { _, _ in XCTFail("Expected Claude Messages transport"); return (Data(),500,[:]) }
        http.probe = { wire in
            XCTAssertEqual(wire.url?.host, "api.anthropic.com")
            return (ClaudeProviderTests.response(content: [["type":"text", "text":extraction(items: [])]]), 200)
        }
        let transport = ProcessingTransport(queue: f.queue.queue, http: http, keys: ClaudeFixtureKeys(), pauses: f.queue.pauses, isOnDeviceOnly: { false },
            settings: { .init(provider: "openrouter", model: "another", effort: "low") }, now: { f.queue.now }, defaults: f.defaults)
        try await transport.launch()
        try f.registry.refresh()
        // RC6: on Xcode Cloud this stays "running" with an attempt on account 2; say where the
        // job stopped so the next run's report shows the cause.
        let jobs = try f.queue.rows("SELECT id,reason,state,route,provider,model,error,attempts,next_attempt_at FROM job WHERE target=? ORDER BY id", [String(id)])
        let attempts = try f.queue.rows("SELECT job_id,outcome,account_id FROM job_attempt ORDER BY id")
        // Round 2: the attempt was "lost" with no account, so `ClaudeAccounts.send` threw before or
        // instead of answering. Show whether the fake was reached and which accounts it would walk.
        let accounts = ClaudeAccounts(defaults: f.defaults, keys: ClaudeFixtureKeys())
        XCTAssertEqual(try f.saved(action).state, "added", "jobs: \(jobs.map(\.description)) attempts: \(attempts.map(\.description)) now: \(f.queue.now) probes: \(http.probes.map { $0.url?.absoluteString ?? "" }) uploads: \(http.uploads.count) ids: \(accounts.ids) inUse: \(accounts.inUse ?? "nil") order: \(accounts.sendOrder) list: \(String(describing: f.defaults.object(forKey: ClaudeAccounts.listKey)))")
        XCTAssertEqual(try f.queue.rows("SELECT account_id FROM job_attempt ORDER BY id DESC LIMIT 1").first?["account_id"] as String?, "2")
    }
    func testUndoQueuedRedoStopsItBeforeSend() throws {
        let f = try Fixture(), id = try f.completed()
        let action = try f.action(.redo, ["conversation_id": String(id)])
        try f.registry.apply(uid: action.uid)
        try f.registry.undo(uid: action.uid)
        XCTAssertEqual(try f.queue.desired(id).count, 0)
        XCTAssertEqual(try f.saved(action).state, "undone")
    }
    func testOnDeviceAndMissingClaudeRefuseWithoutAction() throws {
        let f = try Fixture(), id = try f.completed()
        var registry = f.registry
        registry.onDeviceOnly = { true }
        XCTAssertThrowsError(try registry.propose(.redo, arguments: ["conversation_id": String(id)], exchangeID: f.exchange.id, exchangeUID: f.exchange.uid)) { XCTAssertTrue($0.localizedDescription.contains("On-device only")) }
        registry.onDeviceOnly = { false }; registry.keys = Keys(available: false)
        XCTAssertThrowsError(try registry.propose(.redo, arguments: ["conversation_id": String(id)], exchangeID: f.exchange.id, exchangeUID: f.exchange.uid)) { XCTAssertTrue($0.localizedDescription.contains("Claude key")) }
        XCTAssertEqual(try f.queue.count("SELECT count(*) FROM ask_action"), 0)
    }
    func testGateIsReadAgainAtConfirmation() throws {
        let f = try Fixture(), id = try f.completed()
        let action = try f.action(.redo, ["conversation_id": String(id)])
        var registry = f.registry; registry.onDeviceOnly = { true }
        XCTAssertThrowsError(try registry.apply(uid: action.uid))
        XCTAssertEqual(try f.queue.desired(id).count, 0)
        XCTAssertEqual(try f.saved(action).state, "proposed")
    }
    func testSettingsChangeUpdatesCardAndNeedsAnotherTap() throws {
        let f = try Fixture(), id = try f.completed()
        let action = try f.action(.redo, ["conversation_id": String(id)])
        f.defaults.set(ClaudeAPI.models[1], forKey: "processing.model.anthropic")
        try f.registry.apply(uid: action.uid)
        XCTAssertEqual(try f.saved(action).state, "proposed")
        XCTAssertTrue(try f.saved(action).detail.contains("Plan changed"))
        XCTAssertEqual(try f.queue.desired(id).count, 0)
        try f.registry.apply(uid: action.uid)
        XCTAssertEqual(try f.queue.desired(id).first?.model, ClaudeAPI.models[1])
    }
    func testInvisibleEstimateDriftDoesNotBounceTheRedoCard() throws {
        let f = try Fixture(), id = try f.completed()
        let action = try f.action(.redo, ["conversation_id": String(id)])
        // Another Claude extraction lands between the card and the tap, nudging the rolling average.
        try f.queue.database.queue.write { db in
            let row = try XCTUnwrap(Row.fetchOne(db, sql: "SELECT job_id,input_tokens,cached_tokens,cache_write_tokens,output_tokens FROM job_attempt WHERE outcome='ok' ORDER BY id DESC LIMIT 1"))
            try db.execute(sql: "INSERT INTO job_attempt(job_id,started_at,outcome,input_tokens,cached_tokens,cache_write_tokens,output_tokens) VALUES(?,?,'ok',?,?,?,?)",
                           arguments: [row["job_id"] as Int64, f.queue.now, (row["input_tokens"] as Int64) + 2, row["cached_tokens"] as Int64?, row["cache_write_tokens"] as Int64?, row["output_tokens"] as Int64])
        }
        let shown = try JSONDecoder().decode(AskRecapPlan.self, from: Data(action.target.utf8))
        let fresh = try f.queue.database.queue.read { try f.registry.plan($0, action: .redo, arguments: ["conversation_id": String(id)]).1 }
        XCTAssertNotEqual(fresh.estimate, shown.estimate, "precondition: the estimate moved")
        XCTAssertEqual(fresh.change, shown.change, "precondition: the card would show the same thing")
        try f.registry.apply(uid: action.uid)
        let tapped = try f.saved(action)
        XCTAssertEqual(tapped.state, "running", tapped.detail)
        XCTAssertEqual(try f.queue.desired(id).count, 1)
    }
    func testSeparateAndCombineApplyImmediatelyAndUndoRestoresSpans() throws {
        let f = try Fixture()
        let id = try f.queue.conversation([("first",t0,t0+10_000),("hello again",t0+50_000,t0+60_000)])
        let original = try f.queue.store.conversations().map { [$0.startTime,$0.endTime] }
        let split = try f.action(.separate, ["conversation_id": String(id), "line": "2"])
        // PPL5 (#112): Separate applies at once, so the card reads "Separated"; the plan it applied
        // still describes the split point, gap and cost.
        XCTAssertEqual(split.detail, "Separated")
        XCTAssertTrue(try JSONDecoder().decode(AskRecapPlan.self, from: Data(split.target.utf8)).change.contains("40 s gap"))
        XCTAssertEqual(try f.queue.store.conversations().count, 2)
        XCTAssertEqual(try f.queue.count("SELECT count(*) FROM conversation_adjustment WHERE origin='manual'"), 1)
        XCTAssertEqual(f.registry.results(try f.saved(split)).count, 2)
        let right = try XCTUnwrap(f.queue.store.conversations().last).id
        let combine = try f.action(.combine, ["a": String(id), "b": String(right)])
        XCTAssertEqual(try f.queue.store.conversations().map { [$0.startTime,$0.endTime] }, original)
        try f.registry.undo(uid: combine.uid)
        XCTAssertEqual(try f.queue.store.conversations().map(\.id), [id,right])
        try f.registry.undo(uid: split.uid)
        XCTAssertEqual(try f.queue.store.conversations().map { [$0.startTime,$0.endTime] }, original)
    }
    /// One timed chunk that two voices share: its second line is a speaker piece, not a chunk boundary.
    /// Since Separate cuts at the tapped sentence (#257), Ask can split there too.
    private func sharedChunk(_ f: Fixture) throws {
        try f.queue.database.queue.write { db in
            try db.execute(sql: "INSERT OR IGNORE INTO segment(id,start_time,uid) VALUES(1,0,'00000000-0000-0000-0000-000000000001')")
            let words = [TimedTranscript.Word(startUnixMilliseconds: UInt64(t0 + 1_000), endUnixMilliseconds: UInt64(t0 + 9_000), text: "first part"),
                         TimedTranscript.Word(startUnixMilliseconds: UInt64(t0 + 13_000), endUnixMilliseconds: UInt64(t0 + 19_000), text: "second voice")]
            try db.execute(sql: "INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine,words) VALUES(1,?,?,'first part second voice','fixture',?)",
                           arguments: [Double(t0) / 1000, Double(t0 + 20_000) / 1000, try TranscriptWordCodec.encode(words, chunkStart: UInt64(t0))])
            try db.execute(sql: "INSERT INTO transcript_change(segment_id,kind,start_time,end_time,words_changed,created_at) VALUES(1,'added',?,?,1,0)", arguments: [t0, t0 + 20_000])
            let owner = try XCTUnwrap(Int64.fetchOne(db, sql: "SELECT id FROM person WHERE is_self=1"))
            try db.execute(sql: "INSERT INTO speaker_turn(segment_id,start_time,end_time,batch_start,batch_label,person_id,assignment,confidence) VALUES(1,?,?,?,'S1',?,'owner',1)",
                           arguments: [t0, t0 + 12_000, t0, owner])
            try db.execute(sql: "INSERT INTO speaker_turn(segment_id,start_time,end_time,batch_start,batch_label) VALUES(1,?,?,?,'S2')", arguments: [t0 + 12_000, t0 + 20_000, t0])
        }
    }
    private func separate(_ f: Fixture, line: Int) throws -> (id: Int64, lines: [ProcessingStore.TranscriptLine], output: [String: Any]) {
        try f.queue.builder.drain()
        let id = try XCTUnwrap(f.queue.database.queue.read { try Int64.fetchOne($0, sql: "SELECT id FROM conversation WHERE state!='merged' AND start_time<=? AND end_time>=?", arguments: [t0 + 1_000, t0 + 1_000]) })
        let lines = try XCTUnwrap(f.queue.database.queue.read { try ConversationTranscript.read($0, conversationID: id, store: f.queue.store) }).lines
        var state = AskTools.State()
        let tools = AskTools(database: f.queue.database, asks: AskStore(database: f.queue.database), recapActions: f.registry)
        let output = try tools.run(call: .init(callID: "separate", name: "separate_conversation", arguments: AskTools.json(["conversation_id":String(id),"line":String(line)])), exchangeID: f.exchange.id, exchangeUID: f.exchange.uid, state: &state)
        return (id, lines, try AskToolFixture.object(Data(output.utf8)))
    }
    func testSeparateInsideASharedChunkSplitsAtThatLine() throws {
        let f = try Fixture()
        try sharedChunk(f)
        let result = try separate(f, line: 2)
        XCTAssertEqual(result.lines.count, 2, "precondition: the shared chunk reads as two speaker lines")
        XCTAssertEqual(result.lines.last?.wordRange?.lowerBound, 1, "precondition: line 2 starts inside its chunk")
        XCTAssertNil(result.output["error"], "a split at a speaker piece is exact since #257")
        XCTAssertEqual(try f.queue.count("SELECT count(*) FROM ask_action WHERE kind='separate_conversation' AND state='added'"), 1)
        XCTAssertEqual(try f.queue.store.conversations().count, 2)
    }
    func testRefusedSeparateCancelsCardAndReturnsReason() throws {
        let f = try Fixture()
        try sharedChunk(f)
        // A second stream's chunk starts before line 2's words but is read after the shared chunk (lines
        // follow chunk starts). The plan accepts line 2 (it starts after line 1 ends); the owner
        // operation then refuses it, because the builder would keep that chunk on the left.
        try f.queue.database.queue.write { db in
            try db.execute(sql: "INSERT OR IGNORE INTO segment(id,start_time,uid) VALUES(2,0,'00000000-0000-0000-0000-000000000002')")
            try db.execute(sql: "INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine) VALUES(2,?,?,'other stream','fixture')",
                           arguments: [Double(t0 + 12_500) / 1000, Double(t0 + 12_900) / 1000])
            try db.execute(sql: "INSERT INTO transcript_change(segment_id,kind,start_time,end_time,words_changed,created_at) VALUES(2,'added',?,?,1,0)", arguments: [t0 + 12_500, t0 + 12_900])
        }
        let result = try separate(f, line: 2)
        XCTAssertEqual(result.lines.map(\.text), ["first part", "second voice", "other stream"], "precondition: the other stream reads after the shared chunk")
        let reason = try XCTUnwrap(result.output["error"] as? String)
        XCTAssertFalse(reason.isEmpty)
        XCTAssertEqual(try f.queue.count("SELECT count(*) FROM ask_action WHERE state='proposed'"), 0)
        XCTAssertEqual(try f.queue.database.queue.read { try String.fetchOne($0, sql: "SELECT detail FROM ask_action WHERE state='cancelled'") }, reason)
        XCTAssertEqual(try f.queue.store.conversations().map(\.id), [result.id], "a refused split changes nothing")
    }
    func testDayScopeNeverQueuesOtherDaysAndAlwaysUsesLive() throws {
        let f = try Fixture(), id = try f.completed()
        let other = try f.queue.conversation([("tomorrow",t0+86_400_000,t0+86_410_000)])
        try f.extract(other, extraction(items: []))
        let day = try XCTUnwrap(f.queue.store.conversations().first { $0.id == id }).day
        let action = try f.action(.redo, ["conversation_id": "day:" + day])
        try f.registry.apply(uid: action.uid)
        XCTAssertEqual(try f.queue.desired(id).first?.route, "live")
        XCTAssertTrue(try f.queue.desired(other).isEmpty)
    }
    func testReadIncludesOneBasedLineTimesGapsAndPlace() throws {
        let f = try Fixture(), id = try f.completed()
        var state = AskTools.State()
        let tools = AskTools(database: f.queue.database, asks: AskStore(database: f.queue.database))
        let output = try tools.run(call: .init(callID: "r", name: "read", arguments: AskTools.json(["what":"conversation","id":String(id),"parts":["transcript"],"page":""])), exchangeID: f.exchange.id, exchangeUID: f.exchange.uid, state: &state)
        let lines = try XCTUnwrap(AskToolFixture.object(Data(output.utf8))["lines"] as? [[String:Any]])
        XCTAssertEqual(lines[1]["line"] as? Int, 2)
        XCTAssertEqual(lines[1]["gap_seconds"] as? Double, 40)
        XCTAssertEqual(lines[1]["start_time"] as? Int64, t0+50_000)
        XCTAssertNotNil(lines[1]["end_time"]); XCTAssertNotNil(lines[1]["place"])
    }
}
