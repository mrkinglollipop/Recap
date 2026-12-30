import CryptoKit
import XCTest
import GRDB
@testable import Recap

/// Routines action "Send to Agent": one request per routine and conversation, ever; new recaps only; never a private
/// conversation; a lost reply is never resent; the key goes only in its header, over HTTPS.
@MainActor final class RoutineAgentSendTests: XCTestCase {
    final class Store: AgentConnectionStoring {
        var connections: [String: AgentConnection] = [:]
        var keys: [String: String] = [:]
        func all() throws -> [AgentConnection] { Array(connections.values) }
        func key(for id: String) throws -> String? { keys[id] }
        func save(_ connection: AgentConnection, key: String) throws { connections[connection.id] = connection; keys[connection.id] = key }
        func delete(id: String) throws { connections[id] = nil; keys[id] = nil }
    }
    final class Transport: AgentTransport {
        var requests: [URLRequest] = []
        var answers: [Result<Int, Error>] = []
        func send(_ request: URLRequest) async throws -> HTTPURLResponse {
            requests.append(request)
            let answer = answers.isEmpty ? .success(200) : answers.removeFirst()
            let code = try answer.get()
            return HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: nil)!
        }
    }
    private let now: Int64 = 1_800_000_000_000
    private let hour: Int64 = 3_600_000
    private let secret = "sk-ant-oat01-SECRET-TOKEN"

    nonisolated private func database() throws -> RecapDatabase {
        let database = try RecapDatabase(path: ":memory:")
        try database.queue.write { db in
            try db.execute(sql: "INSERT INTO run(id,kind,target,input_rev,provider,model,prompt_version,schema_version,origin,finished_at) VALUES(1,'extract','1',0,'journal','test',1,1,'journal',1)")
        }
        return database
    }
    nonisolated private func conversation(_ db: Database, id: Int64, start: Int64) throws {
        try db.execute(sql: "INSERT INTO conversation(id,start_time,end_time,day,state) VALUES(?,?,?,'2027-01-15','closed')",
                       arguments: [id, start, start + 600_000])
        try db.execute(sql: "INSERT INTO summary(scope,scope_key,body,input_rev,run_id) VALUES('conversation',?,?,0,1)",
                       arguments: [String(id), #"{"title":"Lease plans","gist":"Dana and I went over the lease."}"#])
    }
    nonisolated private func item(_ db: Database, uid: String, conversation: Int64, text: String, direction: String = "i_owe") throws {
        try db.execute(sql: "INSERT INTO item(uid,conversation_id,run_id,kind,text,direction,confidence) VALUES(?,?,1,'promise',?,?,'high')",
                       arguments: [uid, conversation, text, direction])
    }
    private func store(_ kind: AgentKind = .claude, url: String = "https://api.anthropic.com/v1/claude_code/routines/trig_01/fire", key: String? = nil) throws -> (Store, AgentConnection) {
        let store = Store()
        let connection = try store.save(name: "Claude", kind: kind, url: url, key: key ?? secret)
        return (store, connection)
    }
    private func routine(_ connection: String, content: AgentContent = .recap, instructions: String = "Suggest reminders for my commitments.") -> RecordingRule {
        RecordingRule(trigger: RuleTrigger(thing: .recapWritten(ConversationMatch()), moment: .ends),
                      actions: [.sendToAgent(AgentSend(connection: connection, content: content, instructions: instructions))])
    }
    nonisolated private func save(_ db: Database, _ rule: RecordingRule, at: Int64) throws {
        try db.execute(sql: "INSERT INTO rule(id,position,enabled,body,created_at,updated_at) VALUES(?,0,1,?,?,?)",
                       arguments: [rule.id.uuidString.lowercased(), try JSONEncoder().encode(rule), at, at])
        try RoutineAgentSend.syncSince(db, rules: [rule], now: at)
    }
    /// One pass of the runner: file, then send what is waiting.
    @discardableResult
    private func pass(_ database: RecapDatabase, _ store: Store, _ transport: Transport, at: Int64) async throws -> [String] {
        try await database.queue.write { _ = try RoutineFiling.run($0, now: at) }
        let jobs = try await database.queue.write { try RoutineAgentSend.pendingJobs($0, now: at) }
        var states: [String] = []
        for job in jobs {
            states.append(await RoutineAgentSend.run(job, database: database, store: store, transport: transport,
                                                     now: { Date(timeIntervalSince1970: Double(at) / 1000) }))
        }
        return states
    }
    private func state(_ database: RecapDatabase, _ rule: RecordingRule, conversation: Int64) async throws -> String? {
        let raw = try await database.queue.read {
            try String.fetchOne($0, sql: "SELECT changes FROM routine_filed WHERE rule_id=? AND conversation_id=?",
                                arguments: [rule.id.uuidString.lowercased(), conversation])
        }
        guard let raw else { return nil }
        return try JSONDecoder().decode(RoutineFiling.Changes.self, from: Data(raw.utf8)).agent
    }

    func testNewRecapIsSentOnceToClaudeWithInstructionsAndNeverAgain() async throws {
        let database = try database(), transport = Transport()
        let (store, connection) = try store()
        let rule = routine(connection.id)
        try await database.queue.write { db in
            try save(db, rule, at: now - 5 * hour)
            try conversation(db, id: 7, start: now - hour)
            try item(db, uid: "a", conversation: 7, text: "Send Dana the signed lease")
        }
        let first = try await pass(database, store, transport, at: now)
        XCTAssertEqual(first, [RoutineAgentSend.done])
        try await pass(database, store, transport, at: now + hour)
        try await pass(database, store, transport, at: now + 2 * hour)
        XCTAssertEqual(transport.requests.count, 1, "one request per routine and conversation, ever")

        let request = try XCTUnwrap(transport.requests.first)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url?.scheme, "https")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer \(secret)")
        XCTAssertEqual(request.value(forHTTPHeaderField: "anthropic-version"), "2023-06-01")
        XCTAssertEqual(request.value(forHTTPHeaderField: "anthropic-beta"), "experimental-cc-routine-2026-04-01")
        let body = try XCTUnwrap(request.httpBody)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(Array(json.keys), ["text"], "Claude's fire endpoint takes only text")
        let text = try XCTUnwrap(json["text"] as? String)
        XCTAssertTrue(text.contains("Suggest reminders for my commitments."))
        XCTAssertTrue(text.contains("Send Dana the signed lease"))
        XCTAssertTrue(text.contains("Recap connector ID: 7"))
        XCTAssertFalse(String(decoding: body, as: UTF8.self).contains(secret), "the key goes only in its header")
        let status = try await database.queue.read { try RoutineAgentSend.status($0, rule: rule.id) }
        XCTAssertEqual(status.line, "1 recap sent so far.")
    }

    /// Hunt 3 SET-3: On-device Only turns off automatic sends to routine agents.
    func testOnDeviceOnlySendsNothingToTheAgent() async throws {
        let database = try database(), transport = Transport()
        let (store, connection) = try store()
        let rule = routine(connection.id)
        try await database.queue.write { db in
            try save(db, rule, at: now - 5 * hour)
            try conversation(db, id: 7, start: now - hour)
            try item(db, uid: "a", conversation: 7, text: "Send Dana the signed lease")
        }
        try await database.queue.write { _ = try RoutineFiling.run($0, now: now) }
        let jobs = try await database.queue.write { try RoutineAgentSend.pendingJobs($0, now: now, onDeviceOnly: true) }
        XCTAssertEqual(jobs, [])
        let closed = try await state(database, rule, conversation: 7)
        XCTAssertEqual(closed, RoutineAgentSend.skipped)
        try await pass(database, store, transport, at: now + hour)
        XCTAssertEqual(transport.requests.count, 0, "a send closed while On-device Only was on is never sent later")
    }
    /// The setting is read again just before each request, from the database the claim writes to (never by opening
    /// the shared settings inside a transaction): turned on after the job was read, nothing goes.
    func testOnDeviceOnlyTurnedOnAfterTheJobWasReadSendsNothing() async throws {
        let database = try database(), transport = Transport()
        let (store, connection) = try store()
        let rule = routine(connection.id)
        try await database.queue.write { db in
            try save(db, rule, at: now - 5 * hour)
            try conversation(db, id: 7, start: now - hour)
            try item(db, uid: "a", conversation: 7, text: "Send Dana the signed lease")
        }
        try await database.queue.write { _ = try RoutineFiling.run($0, now: now) }
        let jobs = try await database.queue.write { try RoutineAgentSend.pendingJobs($0, now: now, onDeviceOnly: false) }
        XCTAssertEqual(jobs.count, 1)
        try await database.queue.write { try AccountSettings.set($0, value: true, forKey: "processing.onDeviceOnly") }
        let at = now
        for job in jobs {
            let left = await RoutineAgentSend.run(job, database: database, store: store, transport: transport,
                                                  now: { Date(timeIntervalSince1970: Double(at) / 1000) })
            XCTAssertEqual(left, RoutineAgentSend.skipped)
        }
        XCTAssertEqual(transport.requests.count, 0)
    }

    /// A job is read once and sent later; turning the routine off in between must stop it, not just the next pass.
    func testARoutineTurnedOffAfterTheJobWasReadSendsNothing() async throws {
        let database = try database(), transport = Transport()
        let (store, connection) = try store()
        let rule = routine(connection.id)
        try await database.queue.write { db in
            try save(db, rule, at: now - 5 * hour)
            try conversation(db, id: 7, start: now - hour)
            try item(db, uid: "a", conversation: 7, text: "Send Dana the signed lease")
        }
        try await database.queue.write { _ = try RoutineFiling.run($0, now: now) }
        let jobs = try await database.queue.write { try RoutineAgentSend.pendingJobs($0, now: now) }
        XCTAssertEqual(jobs.count, 1)
        try await database.queue.write { try $0.execute(sql: "UPDATE rule SET enabled=0") }
        for job in jobs {
            await RoutineAgentSend.run(job, database: database, store: store, transport: transport,
                                       now: { Date(timeIntervalSince1970: Double(self.now) / 1000) })
        }
        XCTAssertTrue(transport.requests.isEmpty, "a routine the owner turned off must not send what was already read")
        let again = try await pass(database, store, transport, at: now + hour)
        XCTAssertTrue(again.isEmpty); XCTAssertTrue(transport.requests.isEmpty)
        let left = try await state(database, rule, conversation: 7)
        XCTAssertEqual(left, RoutineAgentSend.skipped)
    }

    func testEarlierPrivateAndApplyToEarlierNeverSend() async throws {
        let database = try database(), transport = Transport()
        let (store, connection) = try store()
        let rule = routine(connection.id)
        try await database.queue.write { db in
            try conversation(db, id: 1, start: now - 10 * hour)   // before the routine
            try save(db, rule, at: now - 5 * hour)
            try conversation(db, id: 2, start: now - hour)        // new, but kept private
            try db.execute(sql: "INSERT INTO rule_processing_interval(rule_id,start_time,end_time,private_level,priority) VALUES('p',?,?,'noCloudAI',0)",
                           arguments: [now - hour - 1, now])
        }
        try await pass(database, store, transport, at: now)
        _ = try await database.queue.write { db in
            try RoutineFiling.applyToPast(db, rule: rule, conversations: [1], now: now)
        }
        try await pass(database, store, transport, at: now + hour)
        XCTAssertEqual(transport.requests.count, 0)
        let earlier = try await state(database, rule, conversation: 1)
        XCTAssertEqual(earlier, RoutineAgentSend.skipped)
    }

    func testBacklogRechecksPrivacyBeforeEachSend() async throws {
        let database = try database(), transport = Transport()
        let (store, connection) = try store()
        let rule = routine(connection.id)
        let second = now - 2 * hour
        try await database.queue.write { db in
            try save(db, rule, at: now - 5 * hour)
            try conversation(db, id: 2, start: second)
            try conversation(db, id: 3, start: now - hour)
            try conversation(db, id: 1, start: now - 3 * hour)
            _ = try RoutineFiling.run(db, now: now)
        }
        let jobs = try await database.queue.write { try RoutineAgentSend.pendingJobs($0, now: now) }
        XCTAssertEqual(jobs.map(\.conversationID), [1, 2, 3])
        let first = try XCTUnwrap(jobs.first)
        let clock = Date(timeIntervalSince1970: Double(now) / 1000)
        let sent = await RoutineAgentSend.run(first, database: database, store: store, transport: transport, now: { clock })
        XCTAssertEqual(sent, RoutineAgentSend.done)
        try await database.queue.write { db in
            try db.execute(sql: "INSERT INTO rule_processing_interval(rule_id,start_time,end_time,private_level,priority) VALUES('private',?,?,'noCloudAI',0)",
                           arguments: [second, second + 600_000])
        }
        var results: [String] = []
        for job in jobs.dropFirst() {
            results.append(await RoutineAgentSend.run(job, database: database, store: store, transport: transport, now: { clock }))
        }
        XCTAssertEqual(results, [RoutineAgentSend.skipped, RoutineAgentSend.done])
        let privateState = try await state(database, rule, conversation: 2)
        XCTAssertEqual(privateState, RoutineAgentSend.skipped)
        try await pass(database, store, transport, at: now + hour)
        XCTAssertEqual(transport.requests.count, 2)
    }

    func testALostReplyIsNeverSentAgain() async throws {
        let database = try database(), transport = Transport()
        transport.answers = [.failure(URLError(.timedOut))]
        let (store, connection) = try store()
        let rule = routine(connection.id)
        try await database.queue.write { db in
            try save(db, rule, at: now - 5 * hour)
            try conversation(db, id: 3, start: now - hour)
        }
        let first = try await pass(database, store, transport, at: now)
        XCTAssertEqual(first, [RoutineAgentSend.unsure])
        try await pass(database, store, transport, at: now + hour)
        XCTAssertEqual(transport.requests.count, 1)
    }

    func testAnAmbiguousWebhookResponseStaysVisibleAndIsNeverRetried() async throws {
        let database = try database(), transport = Transport()
        transport.answers = [.success(502), .success(202)]
        let (store, connection) = try store(.webhook, url: "https://agent.example.com/recap")
        let rule = routine(connection.id)
        try await database.queue.write { db in
            try save(db, rule, at: now - 5 * hour)
            try conversation(db, id: 3, start: now - hour)
        }
        let first = try await pass(database, store, transport, at: now)
        XCTAssertEqual(first, [RoutineAgentSend.unsure])
        try await database.queue.write { db in
            try conversation(db, id: 4, start: now)
        }
        _ = try await pass(database, store, transport, at: now + hour)
        let status = try await database.queue.read { try RoutineAgentSend.status($0, rule: rule.id) }
        XCTAssertEqual(status.sent, 1)
        XCTAssertEqual(status.lastProblem, RoutineAgentSend.unsure)
        XCTAssertEqual(transport.requests.count, 2)
    }

    func testAgentBusyResponsesRetryOnALaterPassWithServerRecapsOff() async throws {
        for busy in [429, 503] {
            let database = try database(), transport = Transport()
            transport.answers = [.success(busy), .success(202)]
            let (store, connection) = try store(.webhook, url: "https://agent.example.com/recap")
            let rule = routine(connection.id)
            try await database.queue.write { db in
                try save(db, rule, at: now - 5 * hour)
                try conversation(db, id: 3, start: now - hour)
            }
            let first = try await pass(database, store, transport, at: now)
            XCTAssertEqual(first, [RoutineAgentSend.pending])
            XCTAssertEqual(transport.requests.count, 1)
            let second = try await pass(database, store, transport, at: now + hour)
            XCTAssertEqual(second, [RoutineAgentSend.done])
            let after = try await pass(database, store, transport, at: now + 2 * hour)
            XCTAssertTrue(after.isEmpty)
            XCTAssertEqual(transport.requests.count, 2)
        }
    }

    func testAnUnreachableAgentWaitsThenSendsOnce() async throws {
        let database = try database(), transport = Transport()
        transport.answers = [.failure(URLError(.notConnectedToInternet)), .success(202)]
        let (store, connection) = try store(.grokBot, url: "https://bot.example.com/hooks/abc", key: "grok-key")
        let rule = routine(connection.id)
        try await database.queue.write { db in
            try save(db, rule, at: now - 5 * hour)
            try conversation(db, id: 4, start: now - hour)
        }
        let first = try await pass(database, store, transport, at: now)
        XCTAssertEqual(first, [RoutineAgentSend.pending])
        let second = try await pass(database, store, transport, at: now + 1)
        XCTAssertEqual(second, [RoutineAgentSend.done])
        try await pass(database, store, transport, at: now + 3)
        XCTAssertEqual(transport.requests.count, 2)
        let request = try XCTUnwrap(transport.requests.last)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer grok-key")
        let grokBody = try XCTUnwrap(request.httpBody)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: grokBody) as? [String: Any])
        XCTAssertEqual(json["conversation_id"] as? String, "4")
        XCTAssertEqual(json["source"] as? String, "recap")
    }

    func testAMissingConnectionWaitsWithoutSending() async throws {
        let database = try database(), transport = Transport(), store = Store()
        let rule = routine("gone")
        try await database.queue.write { db in
            try save(db, rule, at: now - 5 * hour)
            try conversation(db, id: 5, start: now - hour)
        }
        let first = try await pass(database, store, transport, at: now)
        XCTAssertEqual(first, [RoutineAgentSend.pending])
        XCTAssertEqual(transport.requests.count, 0)
        let status = try await database.queue.read { try RoutineAgentSend.status($0, rule: rule.id) }
        XCTAssertEqual(status.note, RoutineAgentSend.noConnection)
    }

    func testCommitmentsOnlyWithNoneIsNotSent() async throws {
        let database = try database(), transport = Transport()
        let (store, connection) = try store()
        let rule = routine(connection.id, content: .commitments)
        try await database.queue.write { db in
            try save(db, rule, at: now - 5 * hour)
            try conversation(db, id: 6, start: now - hour)
        }
        let first = try await pass(database, store, transport, at: now)
        XCTAssertEqual(first, [RoutineAgentSend.skipped])
        XCTAssertEqual(transport.requests.count, 0)
    }

    func testSignedGrokRequestFollowsStandardWebhooks() throws {
        let raw = Data((0..<32).map { UInt8($0) })
        let connection = AgentConnection(id: "c", name: "Grok", kind: .grokSigned, url: "https://hooks.example.com/t/1")
        let payload = RoutineAgentSend.Payload(conversationID: 9, title: "Plans", start: now, end: now + 600_000, routine: "Work",
                                               content: .recap, instructions: "", body: "- One")
        let request = try RoutineAgentSend.request(payload, connection: connection, key: "whsec_" + raw.base64EncodedString(),
                                                   deliveryID: "msg_1", now: Date(timeIntervalSince1970: 1_800_000_000))
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        XCTAssertEqual(request.value(forHTTPHeaderField: "webhook-id"), "msg_1")
        XCTAssertEqual(request.value(forHTTPHeaderField: "webhook-timestamp"), "1800000000")
        let body = try XCTUnwrap(request.httpBody)
        var signed = Data("msg_1.1800000000.".utf8); signed.append(body)
        let expected = "v1," + Data(HMAC<SHA256>.authenticationCode(for: signed, using: SymmetricKey(data: raw))).base64EncodedString()
        XCTAssertEqual(request.value(forHTTPHeaderField: "webhook-signature"), expected)
    }

    func testOnlyHTTPSAddressesAndCleanKeysAreSaved() throws {
        let store = Store()
        XCTAssertThrowsError(try store.save(name: "A", kind: .webhook, url: "http://example.com/hook", key: "k"))
        XCTAssertThrowsError(try store.save(name: "A", kind: .webhook, url: "https://user:pw@example.com/hook", key: "k"))
        XCTAssertThrowsError(try store.save(name: "A", kind: .webhook, url: "https://example.com/hook", key: "two words"))
        let saved = try store.save(name: "A", kind: .webhook, url: "https://example.com/hook", key: "Bearer abc123")
        XCTAssertEqual(try store.key(for: saved.id), "abc123", "a pasted full header keeps only the key")
        XCTAssertEqual(store.connections.count, 1)
    }

    func testRenamingThroughTheAgentDraftKeepsItsConnectionIDAndKey() throws {
        // Exercise the real draft and save(id:) validation without requiring a signed unit-test host.
        let store = Store()
        let existing = try store.save(name: "Cedar", kind: .grokBot, url: "https://agent.example/test", key: "fixture-only-key")
        let rule = routine(existing.id)
        var draft = AgentConnectionDraft(connection: existing)
        XCTAssertEqual(draft.name, existing.name)
        XCTAssertEqual(draft.kind, existing.kind)
        XCTAssertEqual(draft.url, existing.url)
        XCTAssertTrue(draft.key.isEmpty, "The saved key is not loaded into the editor")
        draft.name = "Cedar Agent"
        XCTAssertTrue(draft.canSave)
        let renamed = try draft.save(to: store)
        XCTAssertEqual(renamed.id, existing.id)
        XCTAssertEqual(try store.all(), [renamed], "Rename updates rather than creates a second connection")
        XCTAssertEqual(try store.key(for: renamed.id), "fixture-only-key")
        XCTAssertEqual(RoutineAgentSend.send(of: rule)?.connection, renamed.id)
    }

    func testSameHostPathChangeKeepsTheSavedKey() throws {
        let (store, existing) = try store(.grokBot, url: "https://hooks.example.test/old", key: "fixture-only-key")
        var draft = AgentConnectionDraft(connection: existing)
        draft.url = "  HTTPS://HOOKS.Example.Test/new  "
        XCTAssertTrue(draft.canSave)
        let updated = try draft.save(to: store)
        XCTAssertEqual(updated.id, existing.id)
        XCTAssertEqual(AgentConnection.validURL(updated.url)?.path, "/new")
        XCTAssertEqual(try store.key(for: existing.id), "fixture-only-key")
    }

    func testEditingToAnotherHostRequiresAReplacementKey() throws {
        let (store, existing) = try store(.grokBot, url: "https://hooks.example.test/old", key: "fixture-only-key")
        var draft = AgentConnectionDraft(connection: existing)
        draft.url = "https://hooks.example.test.other.example/new"
        XCTAssertFalse(draft.canSave)
        XCTAssertThrowsError(try draft.save(to: store)) { XCTAssertEqual($0 as? AgentConnectionError, .key) }
        XCTAssertEqual(try store.all(), [existing])
        XCTAssertEqual(try store.key(for: existing.id), "fixture-only-key")
        draft.key = "replacement-key"
        XCTAssertTrue(draft.canSave)
        let updated = try draft.save(to: store)
        XCTAssertEqual(updated.id, existing.id)
        XCTAssertEqual(updated.url, draft.url)
        XCTAssertEqual(try store.key(for: existing.id), "replacement-key")
    }

    func testChangingAgentKindRequiresAReplacementKeyEvenOnTheSameHost() throws {
        let (store, existing) = try store(.grokBot, url: "https://hooks.example.test/old", key: "fixture-only-key")
        var draft = AgentConnectionDraft(connection: existing)
        draft.kind = .webhook
        XCTAssertFalse(draft.canSave)
        XCTAssertThrowsError(try store.save(id: existing.id, name: existing.name, kind: .webhook,
                                            url: existing.url, key: " \n ")) {
            XCTAssertEqual($0 as? AgentConnectionError, .key)
        }
        XCTAssertEqual(try store.all(), [existing])
        XCTAssertEqual(try store.key(for: existing.id), "fixture-only-key")
        draft.key = "replacement-key"
        XCTAssertTrue(draft.canSave)
        let updated = try draft.save(to: store)
        XCTAssertEqual(updated.id, existing.id)
        XCTAssertEqual(updated.kind, .webhook)
        XCTAssertEqual(try store.key(for: existing.id), "replacement-key")
    }

    func testActionRoundTripsAndKeepsNoKey() throws {
        let action = RuleAction.sendToAgent(AgentSend(connection: "c1", content: .keyDetails, instructions: "Draft a reply"))
        let data = try JSONEncoder().encode(action)
        XCTAssertEqual(try JSONDecoder().decode(RuleAction.self, from: data), action)
        let empty = try JSONDecoder().decode(RuleAction.self, from: Data(#"{"sendToAgent":{}}"#.utf8))
        XCTAssertEqual(empty, .sendToAgent(AgentSend()))
    }
}
