import Foundation
import GRDB
import XCTest
@testable import Recap

/// P9: the wire, the expiry rules (R70), the result parser (R67, R69, R72) and the migration.
final class BatchClientTests: XCTestCase {
    private let key = TestProviderSecrets.value

    // MARK: Expiry formats (decision 7, R70)

    func testExpiryFormatsParseToMillisecondsAndTheDeadlineIsTheEarlierRule() {
        let noon: Int64 = 1_794_398_400_000 // 2026-11-11T12:00:00Z
        XCTAssertEqual(BatchExpiry.instant(.string("2026-11-11T12:00:00Z")), noon)
        XCTAssertEqual(BatchExpiry.instant(.string("2026-11-11T12:00:00.250Z")), noon + 250)
        XCTAssertEqual(BatchExpiry.instant(.string("2026-11-11T14:00:00+02:00")), noon)
        XCTAssertEqual(BatchExpiry.instant(.string("2026-11-11")), noon - 43_200_000, "date-only is 00:00 UTC")
        XCTAssertEqual(BatchExpiry.instant(.number(1_794_398_400)), noon, "seconds")
        XCTAssertEqual(BatchExpiry.instant(.number(Decimal(noon))), noon, "milliseconds")
        XCTAssertEqual(BatchExpiry.instant(.string("1794398400")), noon, "digits in a string")
        for bad: ProviderJSON in [.string("tomorrow"), .string("2026-13-45"), .string(""), .null, .bool(true), .object([:])] {
            XCTAssertNil(BatchExpiry.instant(bad), "\(bad)")
        }
        // Missing or unreadable: created + 24 h.
        XCTAssertEqual(BatchExpiry.expiresAt(nil, createdAt: noon), noon + 86_400_000)
        XCTAssertEqual(BatchExpiry.expiresAt(.string("soon"), createdAt: noon), noon + 86_400_000)
        // min(expiry − 6 h, created + 72 h).
        XCTAssertEqual(BatchExpiry.deadline(expiresAt: noon + 86_400_000, createdAt: noon), noon + 86_400_000 - 21_600_000)
        XCTAssertEqual(BatchExpiry.deadline(expiresAt: noon + 30 * 86_400_000, createdAt: noon), noon + 259_200_000)
        XCTAssertEqual(BatchExpiry.deadline(expiresAt: nil, createdAt: noon), noon + 64_800_000)
    }

    // MARK: Requests

    func testEveryRequestCarriesTheKeyOnlyInAuthorizationAndUsesTheDocumentedPaths() throws {
        let requests = try [
            XAIBatchWire.upload(key: key, boundary: "b"), XAIBatchWire.listFiles(key: key, token: "t1"), XAIBatchWire.deleteFile(key: key, id: "file-1"),
            XAIBatchWire.createBatch(key: key, name: "recap-a", fileID: "file-1"), XAIBatchWire.listBatches(key: key, token: nil),
            XAIBatchWire.getBatch(key: key, id: "batch-1"), XAIBatchWire.results(key: key, id: "batch-1", token: "t2"), XAIBatchWire.cancel(key: key, id: "batch-1"),
        ]
        XCTAssertEqual(requests.map { "\($0.httpMethod!) \($0.url!.path)" }, [
            "POST /v1/files", "GET /v1/files", "DELETE /v1/files/file-1", "POST /v1/batches", "GET /v1/batches",
            "GET /v1/batches/batch-1", "GET /v1/batches/batch-1/results", "POST /v1/batches/batch-1:cancel",
        ])
        for request in requests {
            XCTAssertEqual(request.url?.host, "api.x.ai")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer \(key)")
            XCTAssertFalse(request.url!.absoluteString.contains(key))
            XCTAssertFalse(String(decoding: request.httpBody ?? Data(), as: UTF8.self).contains(key))
            for (name, value) in request.allHTTPHeaderFields ?? [:] where name != "Authorization" { XCTAssertFalse(value.contains(key), name) }
        }
        XCTAssertEqual(try JSONSerialization.jsonObject(with: requests[3].httpBody!) as? [String: String], ["name": "recap-a", "input_file_id": "file-1"])
        XCTAssertTrue(requests[1].url!.query!.contains("pagination_token=t1"))
        XCTAssertTrue(requests[1].url!.query!.contains("limit=100"))
        // Ids outside the fixed set never enter a path.
        XCTAssertThrowsError(try XAIBatchWire.getBatch(key: key, id: "../files"))
        XCTAssertThrowsError(try XAIBatchWire.deleteFile(key: key, id: "a/b"))
        XCTAssertThrowsError(try XAIBatchWire.cancel(key: key, id: ""))
        XCTAssertThrowsError(try XAIBatchWire.createBatch(key: key, name: "recap a", fileID: "f"))
        XCTAssertThrowsError(try XAIBatchWire.getBatch(key: " \(key)", id: "batch-1"), "a key that is not normalized is refused before any request")
    }

    func testMultipartPutsExpiresAfterBeforeTheFileAndKeepsTheLinesVerbatim() throws {
        let jsonl = ProcessingQueue.batchLine(key: "k1", body: Data("{\"model\":\"grok-4.7\",\"input\":\"x\"}".utf8))
            + ProcessingQueue.batchLine(key: "k2", body: Data("{\"a\":1}".utf8))
        let form = XAIBatchWire.multipart(boundary: "BOUND", filename: "recap-x.jsonl", jsonl: jsonl)
        let text = String(decoding: form, as: UTF8.self)
        let expires = try XCTUnwrap(text.range(of: "name=\"expires_after\"\r\n\r\n259200\r\n"))
        let file = try XCTUnwrap(text.range(of: "name=\"file\"; filename=\"recap-x.jsonl\"\r\nContent-Type: application/jsonl"))
        XCTAssertLessThan(expires.lowerBound, file.lowerBound, "expires_after must come before file")
        XCTAssertTrue(text.hasSuffix("\r\n--BOUND--\r\n"))
        let parsed = try XCTUnwrap(FakeXAIBatch.parseMultipart(form, contentType: "multipart/form-data; boundary=BOUND"))
        XCTAssertEqual(parsed.filename, "recap-x.jsonl")
        XCTAssertEqual(parsed.jsonl, jsonl)
        let first = try JSONSerialization.jsonObject(with: Data(String(decoding: jsonl, as: UTF8.self).split(separator: "\n")[0].utf8)) as! [String: Any]
        XCTAssertEqual(first["custom_id"] as? String, "k1")
        XCTAssertEqual(first["method"] as? String, "POST")
        XCTAssertEqual(first["url"] as? String, "/v1/responses")
        XCTAssertEqual((first["body"] as? [String: Any])?["model"] as? String, "grok-4.7")
        XCTAssertEqual(XAIBatchWire.fileExpirySeconds, 259_200)
        // A stored body with the schema's line breaks (OFL 4) is still one line, meaning the same JSON.
        let formatted = Data("{\r\n  \"model\": \"grok-4.7\",\n  \"text\": {\"format\": {\"schema\": {\n    \"type\": \"object\"\n  }}}\n}".utf8)
        let line = ProcessingQueue.batchLine(key: "k3", body: formatted)
        XCTAssertEqual(line.filter { $0 == 0x0A }.count, 1)
        XCTAssertEqual(line.last, 0x0A)
        let oneLine = try JSONSerialization.jsonObject(with: line) as! [String: Any]
        XCTAssertEqual(oneLine["body"] as? NSDictionary, try JSONSerialization.jsonObject(with: formatted) as? NSDictionary)
    }

    func testListsEndOnAnEmptyTokenOrAShortFilePage() {
        let full = Data(("{\"data\":[" + (0..<100).map { "{\"id\":\"f\($0)\",\"filename\":\"a.jsonl\"}" }.joined(separator: ",") + "],\"pagination_token\":\"next\"}").utf8)
        XCTAssertEqual(XAIBatchWire.fileList(full)?.next, "next")
        XCTAssertEqual(XAIBatchWire.fileList(full)?.files.count, 100)
        XCTAssertNil(XAIBatchWire.fileList(Data("{\"data\":[{\"id\":\"f\",\"filename\":\"a\"}],\"pagination_token\":\"next\"}".utf8))?.next, "a short page is the last")
        XCTAssertNil(XAIBatchWire.batchList(Data("{\"batches\":[],\"pagination_token\":\"\"}".utf8))?.next)
        XCTAssertNil(XAIBatchWire.batchList(Data("{\"batches\":[],\"pagination_token\":null}".utf8))?.next)
        XCTAssertEqual(XAIBatchWire.batchList(Data("{\"batches\":[],\"pagination_token\":\"p2\"}".utf8))?.next, "p2")
        let batch = XAIBatchWire.batch(Data("""
            {"batch_id":"b1","name":"recap-a","create_time":"2025-11-11","expire_time":null,"expires_at":"2025-11-12T00:00:00Z",
             "cancel_by_xai_message":"Line 3 is invalid: private words","state":{"num_requests":3,"num_pending":0}}
            """.utf8))
        XCTAssertEqual(batch?.batchID, "b1")
        XCTAssertEqual(batch?.createTime, BatchExpiry.instant(.string("2025-11-11")))
        XCTAssertEqual(batch?.expiry, .string("2025-11-12T00:00:00Z"), "expires_at when expire_time is null")
        XCTAssertEqual(batch?.cancelledByXAI, true)
        XCTAssertFalse(String(describing: batch!).contains("private words"), "the message is presence only (R71)")
    }

    // MARK: Results (R67, R69, R72)

    func testResultsWithAndWithoutTicksAndEveryShape() throws {
        func outcome(_ line: ProviderJSON) -> BatchResultParser.Outcome { BatchResultParser.parse(line: line, model: "grok-4.7") }
        // With ticks: the provider's cost.
        guard case .body(.success(let ticked), .responses) = outcome(FakeXAIBatch.completedLine("a")) else { return XCTFail() }
        XCTAssertEqual(ticked.cost, ProviderCost(microUSD: 100_000, source: .provider))
        XCTAssertEqual(ticked.outcome, .completed)
        // Without ticks: the batch price table (0.8 of live).
        guard case .body(.success(let priced), _) = outcome(FakeXAIBatch.completedLine("a", body: FakeXAIBatch.responsesBody(FakeXAIBatch.validText, ticks: nil))) else { return XCTFail() }
        XCTAssertEqual(priced.cost.source, .priceTable)
        XCTAssertEqual(priced.cost.microUSD, ProviderCostParser.cost(provider: .xai, usage: nil, model: "grok-4.7",
                                                                     tokens: ProviderUsage(inputTokens: 100, cachedTokens: nil, outputTokens: 50, reasoningTokens: nil), batch: true).microUSD)
        XCTAssertLessThan(priced.cost.microUSD!, ProviderCostParser.cost(provider: .xai, usage: nil, model: "grok-4.7",
                                                                         tokens: ProviderUsage(inputTokens: 100, cachedTokens: nil, outputTokens: 50, reasoningTokens: nil), batch: false).microUSD!)
        // R67: incomplete by status.
        guard case .body(.success(let cut), _) = outcome(FakeXAIBatch.completedLine("a", body: FakeXAIBatch.responsesBody("{\"tr", status: "incomplete"))) else { return XCTFail() }
        XCTAssertEqual(cut.outcome, .incomplete)
        // An error line and an unknown line.
        guard case .error = outcome(FakeXAIBatch.errorLine("a")) else { return XCTFail() }
        guard case .error = outcome(.object(["custom_id": .string("a"), "error_message": .string("x")])) else { return XCTFail() }
        guard case .unknown = outcome(.object(["batch_request_id": .string("a"), "batch_result": .object(["response": .string("unknown")])])) else { return XCTFail() }
        guard case .unknown = outcome(.object(["batch_request_id": .string("a"), "batch_result": .object(["error": .string("")])])) else { return XCTFail() }
        guard case .unknown = outcome(.object(["batch_request_id": .string("a"), "batch_result": .object(["response": .object(["chat_get_completion": .object(["odd": .null])])])])) else { return XCTFail() }
        XCTAssertEqual(BatchResultParser.customID(.object(["custom_id": .string("c")])), "c")
        XCTAssertEqual(BatchResultParser.customID(.object(["batch_request_id": .string("b"), "custom_id": .string("c")])), "b")
    }

    func testAChatCompletionsBodyCountsReasoningAsOutputAndMapsFinishReasons() throws {
        func chat(_ finish: String, content: String = "{\\\"ok\\\":true}", refusal: String = "null", ticks: Bool = false) -> ProviderJSON {
            let usage = "\"prompt_tokens\":706,\"completion_tokens\":22,\"prompt_tokens_details\":{\"cached_tokens\":6},\"completion_tokens_details\":{\"reasoning_tokens\":99}"
                + (ticks ? ",\"cost_in_usd_ticks\":12345678" : "")
            return try! JSONDecoder().decode(ProviderJSON.self, from: Data("""
                {"id":"c1","choices":[{"finish_reason":"\(finish)","message":{"content":"\(content)","refusal":\(refusal)}}],"usage":{\(usage)}}
                """.utf8))
        }
        guard case .success(let done) = BatchResultParser.chat(chat("stop"), model: "grok-4.7") else { return XCTFail() }
        XCTAssertEqual(done.usage, ProviderUsage(inputTokens: 706, cachedTokens: 6, outputTokens: 121, reasoningTokens: 99))
        XCTAssertEqual(done.outcome, .completed)
        XCTAssertEqual(done.cost.source, .priceTable)
        guard case .success(let ticked) = BatchResultParser.chat(chat("stop", ticks: true), model: "grok-4.7") else { return XCTFail() }
        XCTAssertEqual(ticked.cost, ProviderCost(microUSD: 1_235, source: .provider))
        guard case .success(let cut) = BatchResultParser.chat(chat("length"), model: "grok-4.7") else { return XCTFail() }
        XCTAssertEqual(cut.outcome, .incomplete)
        guard case .failure(let refused) = BatchResultParser.chat(chat("stop", refusal: "\"no\""), model: "grok-4.7") else { return XCTFail() }
        XCTAssertEqual(refused.error, .rejected(status: 200))
        guard case .failure(let junk) = BatchResultParser.chat(chat("stop", content: "not json"), model: "grok-4.7") else { return XCTFail() }
        XCTAssertEqual(junk.error, .malformedResponse)
        guard case .body(_, .chat) = BatchResultParser.parse(line: .object(["batch_request_id": .string("a"), "batch_result": .object(["response": .object(["chat_get_completion": chat("stop")])])]), model: "grok-4.7") else { return XCTFail() }
    }

    // MARK: Migration

    func testBatchMembersMigrationLandsLastWithItsKeysAndChecks() throws {
        let database = try RecapDatabase(path: ":memory:")
        try database.queue.read { db in
            let applied = try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations ORDER BY rowid")
            try MigrationTestOrder.assertTail(applied, from: "imports-lanes")
            let recent = [
                          "scan1-rollup-touch", "fn1-footnote-links", "ast1-person-assistant",
                          "server-first-recap-incomplete-repair", "connector-recording-evidence", "pendant-rest-tail", "hosted-ask-exchanges", "ring-custody-recording-uid", "own-model-run-provider", "own-model-ask-exchanges"]
            XCTAssertEqual(Array(applied.suffix(recent.count)), recent)
            XCTAssertEqual(try db.columns(in: "batch_member").map(\.name), ["submission_id", "job_id", "attempt_id", "custom_id", "result_at", "body_sha", "dropped_at"])
            let batchTail = ["error", "missed_at", "creates", "last_create_at", "reconcile_until", "reconciled_at",
                             "gone_at", "xai_expires_at", "xai_done_at", "server_created", "server_context"]
            XCTAssertEqual(try db.columns(in: "batch_submission").suffix(batchTail.count).map(\.name), batchTail)
            XCTAssertEqual(try db.columns(in: "batch_duplicate").map(\.name), ["batch_id", "submission_id", "found_at", "cancelled_at", "settled_at",
                                                                               "gone_at", "xai_expires_at", "xai_done_at"])
            XCTAssertEqual(try db.columns(in: "batch_duplicate_line").map(\.name), ["batch_id", "custom_id", "started_at", "input_tokens", "cached_tokens",
                                                                               "output_tokens", "reasoning_tokens", "cost_microusd", "cost_source"])
            XCTAssertTrue(try String.fetchOne(db, sql: "SELECT sql FROM sqlite_master WHERE name='batch_duplicate_line'")!.contains("PRIMARY KEY(batch_id, custom_id)"))
            XCTAssertTrue(try String.fetchOne(db, sql: "SELECT sql FROM sqlite_master WHERE name='batch_duplicate'")!.contains("REFERENCES batch_submission(id)"))
            let sql = try String.fetchOne(db, sql: "SELECT sql FROM sqlite_master WHERE name='batch_member'")!
            for clause in ["REFERENCES batch_submission(id)", "REFERENCES job(id)", "REFERENCES job_attempt(id)", "PRIMARY KEY(submission_id, job_id)", "UNIQUE(submission_id, custom_id)"] {
                XCTAssertTrue(sql.contains(clause), clause)
            }
            XCTAssertTrue(try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type='index' AND tbl_name='batch_member'").contains("batch_member_job"))
            XCTAssertEqual(try Row.fetchAll(db, sql: "PRAGMA foreign_key_check"), [])
        }
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("p9-mig-\(UUID().uuidString).sqlite").path
        defer { for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: path + suffix) } }
        let old = try RecapDatabase(path: path, stopAfter: "imports-lanes")
        try old.queue.write { db in
            XCTAssertFalse(try db.tableExists("batch_member"))
            try db.execute(sql: "INSERT INTO batch_submission(id,name,state,created_at) VALUES(1,'recap-old','open',5)")
        }
        try old.queue.close()
        let migrated = try RecapDatabase(path: path)
        try migrated.queue.read { db in
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT name FROM batch_submission WHERE missed_at IS NULL AND creates IS NULL"), "recap-old")
            XCTAssertEqual(try String.fetchOne(db, sql: """
                SELECT name FROM batch_submission WHERE last_create_at IS NULL AND reconcile_until IS NULL AND reconciled_at IS NULL
                  AND gone_at IS NULL AND xai_expires_at IS NULL AND xai_done_at IS NULL
                """), "recap-old")
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM grdb_migrations WHERE identifier='batch-members'"), 1)
        }
        try migrated.queue.close()
        let again = try RecapDatabase(path: path)
        XCTAssertEqual(try again.queue.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM grdb_migrations WHERE identifier='batch-members'") }, 1)
        try again.queue.close()
    }
}
