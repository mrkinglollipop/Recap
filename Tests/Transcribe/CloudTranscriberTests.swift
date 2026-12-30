import XCTest
import GRDB
@testable import Recap

final class CloudTranscriberTests: XCTestCase {
    private func client(_ json: String) -> (OpenRouterTranscriber, String) {
        let token = UUID().uuidString, config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ProviderStub.self]; config.httpAdditionalHeaders = ["X-Recap-Test": token]
        ProviderStub.install(token: token,data: Data(json.utf8),status: 200,headers: [:])
        addTeardownBlock { ProviderStub.remove(token: token) }
        return (OpenRouterTranscriber(configuration: config),token)
    }
    func testCloudPostsM4AToDocumentedSTTEndpoint() async throws {
        let (service,token) = client(#"{"text":"known words"}"#)
        let text = try await service.transcribe([0,0.5,-0.5],model: "openai/whisper-1",key: TestProviderSecrets.value,allowed: { true })
        XCTAssertEqual(text,"known words")
        let request = try XCTUnwrap(ProviderStub.captured(token: token))
        XCTAssertEqual(request.url?.absoluteString,"https://openrouter.ai/api/v1/audio/transcriptions")
        XCTAssertEqual(request.httpMethod,"POST")
        var data = request.httpBody
        if data == nil, let stream = request.httpBodyStream {
            stream.open(); defer { stream.close() }
            var bytes = [UInt8](repeating: 0,count: 4096), body = Data()
            while stream.hasBytesAvailable { let n = stream.read(&bytes,maxLength: bytes.count); if n <= 0 { break }; body.append(contentsOf: bytes.prefix(n)) }
            data = body
        }
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(data)) as? [String: Any])
        XCTAssertEqual(body["model"] as? String,"openai/whisper-1")
        XCTAssertEqual(body["response_format"] as? String, "verbose_json")
        XCTAssertEqual(body["timestamp_granularities"] as? [String], ["word"])
        let audio = try XCTUnwrap(body["input_audio"] as? [String: String])
        XCTAssertEqual(audio["format"],"m4a")
        let wav = try XCTUnwrap(Data(base64Encoded: XCTUnwrap(audio["data"])))
        XCTAssertEqual(String(decoding: wav.dropFirst(4).prefix(4),as: UTF8.self),"ftyp")
        XCTAssertGreaterThan(wav.count, 0)
    }
    func testOnPhoneSelectionCannotSendAnyAudio() async throws {
        let (service,token) = client(#"{"text":"must never be requested"}"#)
        do { _ = try await service.transcribe([0],model: "fixture",key: TestProviderSecrets.value,allowed: { false }); XCTFail("expected cancellation") }
        catch is CancellationError {}
        XCTAssertTrue(ProviderStub.requests(token: token).isEmpty)
    }
    func testCatalogFiltersToAudioTranscriptionModels() async throws {
        let (service,token) = client(#"{"data":[{"id":"stt","name":"Speech","architecture":{"input_modalities":["audio"],"output_modalities":["transcription"]}},{"id":"chat","architecture":{"input_modalities":["text"],"output_modalities":["text"]}},{"id":"audio-out","architecture":{"input_modalities":["text"],"output_modalities":["audio"]}}]}"#)
        let result = try await service.models(key: TestProviderSecrets.value)
        XCTAssertEqual(result.map(\.id),["stt"])
        XCTAssertEqual(ProviderStub.captured(token: token)?.url?.query,"output_modalities=transcription")
    }
    func testCloudFailureDoesNotBecomeTranscriptText() async throws {
        let (service,_) = client(#"{"error":{"message":"failed"}}"#)
        do { _ = try await service.transcribe([0],model: "fixture",key: TestProviderSecrets.value,allowed: { true }); XCTFail("expected malformed response") }
        catch ProviderError.malformedResponse {}
    }
}

extension CloudTranscriberTests {
    func testFailureClassifierPermanentAndTransient() {
        XCTAssertEqual(CloudFailureKind.classify(status: 402), .outOfCredit)
        XCTAssertEqual(CloudFailureKind.classify(status: 401), .keyRejected)
        XCTAssertEqual(CloudFailureKind.classify(status: 404), .modelMissing)
        XCTAssertEqual(CloudFailureKind.classify(status: 429), .rateLimited)
        XCTAssertEqual(CloudFailureKind.classify(status: 500), .providerDown)
        XCTAssertEqual(CloudFailureKind.classify(status: nil, error: URLError(.timedOut)), .other)
        XCTAssertEqual(CloudFailureKind.from(ProviderError.authentication), .keyRejected)
        XCTAssertTrue(CloudFailureKind.outOfCredit.isPermanent)
        XCTAssertFalse(CloudFailureKind.providerDown.isPermanent)
    }
    func testFailureReceiptKeepsSafeStatusKindAndMessage() async throws {
        let secret = "sk-supersecret123456789"
        let (service, database, _) = try metered(#"{"error":{"message":"out of funds sk-supersecret123456789"}}"#, status: 402)
        do { _ = try await service.transcribe([0], model: "fake", key: TestProviderSecrets.value, allowed: { true }); XCTFail("must fail") }
        catch { }
        let row = try await database.queue.read { try XCTUnwrap(Row.fetchOne($0, sql: "SELECT http_status,error_kind,error_message FROM transcription_attempt")) }
        XCTAssertEqual(row["http_status"] as Int?, 402)
        XCTAssertEqual(row["error_kind"] as String?, "out_of_credit")
        XCTAssertFalse((row["error_message"] as String? ?? "").contains(secret))
        XCTAssertTrue((row["error_message"] as String? ?? "").contains("[redacted]"))
    }
    private func metered(_ json: String, status: Int = 200, headers: [String: String] = [:]) throws -> (OpenRouterTranscriber, RecapDatabase, String) {
        let database = try RecapDatabase(path: ":memory:")
        let token = UUID().uuidString, config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ProviderStub.self]; config.httpAdditionalHeaders = ["X-Recap-Test": token]
        ProviderStub.install(token: token, data: Data(json.utf8), status: status, headers: headers)
        addTeardownBlock { ProviderStub.remove(token: token) }
        return (OpenRouterTranscriber(configuration: config, database: database, now: { t0 }), database, token)
    }
    func testCloudLedgerUsesGenerationHeaderAndExactProviderCostAndUsage() async throws {
        let (service, database, _) = try metered(#"{"text":"known words","usage":{"input_tokens":83,"output_tokens":30,"cost":0.000508}}"#, headers: ["X-Generation-Id": "gen-audio"])
        _ = try await service.transcribe([0], model: "fake", key: TestProviderSecrets.value, allowed: { true })
        let row = try await database.queue.read { try XCTUnwrap(Row.fetchOne($0, sql: "SELECT * FROM transcription_attempt")) }
        XCTAssertEqual(row["response_id"] as String?, "gen-audio")
        XCTAssertEqual(row["cost_microusd"] as Int64?, 508)
        XCTAssertEqual(row["cost_source"] as String, "provider")
        XCTAssertEqual(row["input_tokens"] as Int64?, 83)
        XCTAssertEqual(row["output_tokens"] as Int64?, 30)
        XCTAssertEqual(row["outcome"] as String, "ok")
    }
    func testPaidCloudErrorAndCancelledApplyStillKeepTheirReceipts() async throws {
        let (failed, database, _) = try metered(#"{"id":"gen-error","error":{"message":"failed"},"usage":{"cost":0.001}}"#, status: 500)
        do { _ = try await failed.transcribe([0], model: "fake", key: TestProviderSecrets.value, allowed: { true }); XCTFail("must fail") } catch { }
        let cost = try await database.queue.read { try Int64.fetchOne($0, sql: "SELECT cost_microusd FROM transcription_attempt") }
        XCTAssertEqual(cost, 1000)
        let (cancelled, other, _) = try metered(#"{"text":"paid reply","usage":{"cost":0.002}}"#, headers: ["X-Generation-Id": "gen-cancel"])
        // Cloud consent revoked (or the audio forgotten) while the paid reply was in flight.
        do {
            _ = try await cancelled.transcribe([0], model: "fake", key: TestProviderSecrets.value, allowed: { true }, keep: { false })
            XCTFail("must cancel apply")
        } catch is CancellationError { }
        let paid = try await other.queue.read { try Int64.fetchOne($0, sql: "SELECT cost_microusd FROM transcription_attempt") }
        XCTAssertEqual(paid, 2000)
    }
    /// COST1 audit: a route, model or key change after a paid 200 used to throw the text away, and
    /// the queue sent the same audio again and paid twice. The paid text is kept.
    func testPaidReplyIsKeptWhenTheSendGateFlipsAfterTheResponse() async throws {
        let (service, database, token) = try metered(#"{"text":"paid reply","usage":{"cost":0.002}}"#, headers: ["X-Generation-Id": "gen-keep"])
        let checks = Box(0)
        let text = try await service.transcribe([0], model: "fake", key: TestProviderSecrets.value,
                                                allowed: { checks.value += 1; return checks.value == 1 })
        XCTAssertEqual(text, "paid reply")
        XCTAssertEqual(checks.value, 1, "the send gate is not asked again after the paid response")
        XCTAssertEqual(ProviderStub.requests(token: token).count, 1)
        let row = try await database.queue.read { try XCTUnwrap(Row.fetchOne($0, sql: "SELECT outcome,cost_microusd FROM transcription_attempt")) }
        XCTAssertEqual(row["outcome"] as String, "ok")
        XCTAssertEqual(row["cost_microusd"] as Int64?, 2000)
    }
    func testMissingCloudCostRemainsUnknownAndDisabledCallCreatesNoAttempt() async throws {
        let (service, database, _) = try metered(#"{"text":"unknown cost"}"#)
        do { _ = try await service.transcribe([0], model: "fake", key: TestProviderSecrets.value, allowed: { false }); XCTFail("must cancel") } catch is CancellationError { }
        let zero = try await database.queue.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM transcription_attempt") }
        XCTAssertEqual(zero, 0)
        _ = try await service.transcribe([0], model: "fake", key: TestProviderSecrets.value, allowed: { true })
        let unknown = try await database.queue.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM transcription_attempt WHERE cost_microusd IS NULL AND cost_source='unknown' AND ended_at IS NOT NULL") }
        XCTAssertEqual(unknown, 1)
    }
}

extension CloudTranscriberTests {
    func testCOST1FormatRetryShowsCauseAndBothFailedAndSuccessfulBilledCosts() async throws {
        let (service, database, token) = try metered("{}")
        ProviderStub.installResponses(token: token, responses: [
            (415, Data(#"{"error":{"code":"unsupported_audio_format"},"usage":{"cost":0.001}}"#.utf8)),
            (200, Data(#"{"text":"Paid words","usage":{"cost":0.002}}"#.utf8))])
        let text = try await service.transcribe([0], model: "fixture-format-retry", key: TestProviderSecrets.value, allowed: { true })
        XCTAssertEqual(text, "Paid words")
        let rows = try await database.queue.read { try Row.fetchAll($0, sql: "SELECT outcome,cost_microusd FROM transcription_attempt ORDER BY id") }
        XCTAssertEqual(rows.map { $0["outcome"] as String }, ["error", "ok"])
        XCTAssertEqual(rows.map { $0["cost_microusd"] as Int64 }, [1000,2000])
        let kinds = try await database.queue.read { try SpendLedger.byKind($0, now: t0, timeZone: TimeZone(secondsFromGMT: 0)!) }
        let audio = try XCTUnwrap(kinds.first { $0.id == "Transcription" })
        XCTAssertEqual(audio.today, 3000)
        XCTAssertEqual(audio.todayCalls, 2)
        XCTAssertEqual(audio.retryCalls, 1)
    }
}
