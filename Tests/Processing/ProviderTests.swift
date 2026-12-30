import XCTest
@testable import Recap

final class ProviderTests: XCTestCase {
    private func input(_ provider: ProcessingProvider = .xai) -> StructuredRequest {
        StructuredRequest(model: provider.defaultModel, system: "Return fixture JSON", input: "Fixture words", schemaName: "fixture",
                          schema: .object(["type": .string("object"), "properties": .object([:]), "additionalProperties": .bool(false)]))
    }
    private func root(_ text: String) throws -> ProviderJSON { try JSONDecoder().decode(ProviderJSON.self, from: Data(text.utf8)) }
    private func xai(_ usage: String = "", status: String = "completed", text: String = "{}") -> Data {
        let escaped = String(data: try! JSONEncoder().encode(text), encoding: .utf8)!
        return Data("{\"id\":\"response-fixture\",\"status\":\"\(status)\",\"output\":[{\"type\":\"reasoning\",\"encrypted_content\":\"ignored\"},{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\(escaped)}]}]\(usage.isEmpty ? "" : ",\"usage\":\(usage)")}".utf8)
    }
    private func router(_ usage: String = "", finish: String = "stop", text: String = "{}") -> Data {
        let escaped = String(data: try! JSONEncoder().encode(text), encoding: .utf8)!
        return Data("{\"id\":\"gen-fixture\",\"choices\":[{\"finish_reason\":\"\(finish)\",\"message\":{\"role\":\"assistant\",\"content\":\(escaped)}}]\(usage.isEmpty ? "" : ",\"usage\":\(usage)")}".utf8)
    }
    /// Each session has its own fixture host token; no global mutable handler and no network fallback.
    private func send(_ request: URLRequest, data: Data, status: Int = 200, headers: [String: String] = [:]) async throws -> (Data, HTTPURLResponse, URLRequest) {
        let token = UUID().uuidString
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ProviderStub.self]
        ProviderStub.install(token: token, data: data, status: status, headers: headers)
        var request = request; request.setValue(token, forHTTPHeaderField: "X-Recap-Test")
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel(); ProviderStub.remove(token: token) }
        let (body, response) = try await session.data(for: request)
        return (body, try XCTUnwrap(response as? HTTPURLResponse), try XCTUnwrap(ProviderStub.captured(token: token)))
    }
    func testWireShapesAndSecretOnlyInAuthorization() async throws {
        // These fixtures exercise the two legacy response formats; Claude Messages is covered in ClaudeProviderTests.
        for provider in [ProcessingProvider.xai, .openrouter] {
            var input = input(provider); input.kind = .week
            input.supportedParameters = ["tools", "response_format", "reasoning"]
            let adapter: any ProviderAdapter = provider == .xai ? XAIProviderAdapter() : OpenRouterProviderAdapter()
            let key = TestProviderSecrets.value
            let request = try adapter.request(for: input, key: key)
            let (data, http, captured) = try await send(request, data: provider == .xai ? xai() : router())
            XCTAssertTrue(captured.value(forHTTPHeaderField: "Authorization") == "Bearer \(key)")
            XCTAssertFalse(captured.url!.absoluteString.contains(key))
            // URLSession exposes a stream to URLProtocol; the original request owns the exact same body bytes.
            let bodyData = try XCTUnwrap(request.httpBody)
            XCTAssertFalse(String(decoding: bodyData, as: UTF8.self).contains(key))
            XCTAssertEqual(request.allHTTPHeaderFields?.count, 2)
            let body = try root(String(decoding: bodyData, as: UTF8.self))
            XCTAssertEqual(body["reasoning"]?["effort"]?.string, "medium")
            XCTAssertEqual(body[provider == .xai ? "max_output_tokens" : "max_tokens"]?.integer, provider == .xai ? 4000 : 8000)
            if provider == .xai {
                XCTAssertEqual(captured.url?.path, "/v1/responses")
                XCTAssertEqual(body["store"], .bool(false)); XCTAssertEqual(body["stream"], .bool(false))
                XCTAssertEqual(body["text"]?["format"]?["strict"], .bool(true))
                XCTAssertEqual(body["text"]?["format"]?["schema"], input.schema)
                XCTAssertEqual(body["prompt_cache_key"]?.string, "recap-week-p1-s1")
                XCTAssertEqual(body["instructions"]?.string, input.system)
                XCTAssertEqual(body["input"]?.array?.first?["content"]?.string, input.input)
                XCTAssertNil(body["response_format"]); XCTAssertNil(body["messages"])
            } else {
                XCTAssertEqual(captured.url?.path, "/api/v1/chat/completions")
                XCTAssertEqual(body["response_format"]?["json_schema"]?["strict"], .bool(true))
                XCTAssertEqual(body["response_format"]?["json_schema"]?["schema"], input.schema)
                XCTAssertEqual(body["provider"]?["require_parameters"], .bool(true))
                XCTAssertEqual(body["messages"]?.array?.count, 2)
                XCTAssertEqual(body["session_id"]?.string, "recap-week-p1-s1")
                XCTAssertNil(body["store"]); XCTAssertNil(body["text"])
            }
            let result = try adapter.parse(status: http.statusCode, data: data, headers: [:], request: input, batch: false, now: Date())
            XCTAssertEqual(result.json, .object([:])); XCTAssertEqual(result.outcome, .completed)
        }
        let request = try OpenRouterProviderAdapter().request(for: input(.openrouter), key: TestProviderSecrets.value)
        XCTAssertEqual(try root(String(decoding: request.httpBody!, as: UTF8.self))["reasoning"]?["effort"]?.string, "low")
        var unknown = input(.openrouter); unknown.model = "fixture/unknown"
        let unknownRequest = try OpenRouterProviderAdapter().request(for: unknown, key: TestProviderSecrets.value)
        XCTAssertNil(try root(String(decoding: unknownRequest.httpBody!, as: UTF8.self))["reasoning"])
    }
    // MARK: - Ordered schema bytes (OFL 4)

    private func extractionRequest(_ provider: ProcessingProvider, schemaText: String? = ExtractionContract.schema) throws -> StructuredRequest {
        var request = StructuredRequest(model: provider.defaultModel, system: ExtractionContract.prompt, input: "Fixture words", schemaName: "recap_extraction",
                                        schema: try root(ExtractionContract.schema), kind: .extract)
        request.schemaText = schemaText
        return request
    }
    private func adapter(_ provider: ProcessingProvider) -> any ProviderAdapter { provider == .xai ? XAIProviderAdapter() : OpenRouterProviderAdapter() }
    /// The offsets of each name's first quoted occurrence inside the item properties of the schema text in `body`.
    private func itemPropertyOrder(in body: String, names: [String]) throws -> [Int] {
        let schema = try XCTUnwrap(body.range(of: ExtractionContract.schema))
        let itemsStart = try XCTUnwrap(body.range(of: "\"items\":{\"type\":\"array\",\"maxItems\":120", range: schema))
        let properties = try XCTUnwrap(body.range(of: "\"properties\":{", range: itemsStart.upperBound..<schema.upperBound))
        return try names.map { name in
            body.distance(from: body.startIndex, to: try XCTUnwrap(body.range(of: "\"\(name)\":", range: properties.upperBound..<schema.upperBound)).lowerBound)
        }
    }

    /// Catches sorted or hash-ordered schema keys on the wire: with `schemaText` the body holds the contract
    /// text exactly once, and `evidence` comes before every labelled field (xAI and OpenRouter).
    func testSchemaTextGoesOutAsWrittenWithEvidenceFirst() throws {
        // These fixtures exercise the two legacy response formats; Claude Messages is covered in ClaudeProviderTests.
        for provider in [ProcessingProvider.xai, .openrouter] {
            let body = String(decoding: try XCTUnwrap(try adapter(provider).request(for: extractionRequest(provider), key: TestProviderSecrets.value).httpBody), as: UTF8.self)
            XCTAssertEqual(body.components(separatedBy: ExtractionContract.schema).count - 1, 1, "\(provider): the schema text appears exactly once")
            let order = try itemPropertyOrder(in: body, names: ["evidence", "kind", "text", "direction", "chunks", "confidence"])
            XCTAssertEqual(order, order.sorted(), "\(provider): item properties in written order")
            XCTAssertEqual(Set(order).count, order.count)
            let top = try itemPropertyOrder(in: body, names: ["evidence"]).first
            XCTAssertNotNil(top)
            let title = try XCTUnwrap(body.range(of: "\"title\":{\"type\":\"string\",\"maxLength\":80")), gist = try XCTUnwrap(body.range(of: "\"gist\":{"))
            XCTAssertLessThan(title.lowerBound, gist.lowerBound, "\(provider): top-level properties keep their order too")
            // The same request without the text is today's sorted fallback, and the check above would fail on it.
            let sorted = String(decoding: try XCTUnwrap(try adapter(provider).request(for: extractionRequest(provider, schemaText: nil), key: TestProviderSecrets.value).httpBody), as: UTF8.self)
            XCTAssertFalse(sorted.contains(ExtractionContract.schema))
            let chunks = try XCTUnwrap(sorted.range(of: "\"chunks\":{")), evidence = try XCTUnwrap(sorted.range(of: "\"evidence\":{"))
            XCTAssertLessThan(chunks.lowerBound, evidence.lowerBound, "\(provider): the fallback sorts keys, which is what this test must not accept")
        }
    }

    /// Catches non-deterministic body bytes (P6 resends the stored bytes) and any change in meaning: two adapter
    /// instances give identical bytes, and the body parses equal to the sorted fallback.
    func testSchemaTextBodyIsDeterministicAndMeansWhatTheFallbackMeans() throws {
        // These fixtures exercise the two legacy response formats; Claude Messages is covered in ClaudeProviderTests.
        for provider in [ProcessingProvider.xai, .openrouter] {
            let a = try XCTUnwrap(try adapter(provider).request(for: extractionRequest(provider), key: TestProviderSecrets.value).httpBody)
            let b = try XCTUnwrap(try adapter(provider).request(for: extractionRequest(provider), key: TestProviderSecrets.value).httpBody)
            XCTAssertEqual(a, b, "\(provider)")
            let fallback = try XCTUnwrap(try adapter(provider).request(for: extractionRequest(provider, schemaText: nil), key: TestProviderSecrets.value).httpBody)
            let ordered = try JSONSerialization.jsonObject(with: a) as! NSDictionary, plain = try JSONSerialization.jsonObject(with: fallback) as! NSDictionary
            XCTAssertEqual(ordered, plain, "\(provider): only key order and whitespace inside the schema differ")
            XCTAssertNotEqual(a, fallback)
        }
    }

    /// Catches a second copy of the schema drifting from the first: a text that differs from `schema` by one
    /// `maxLength` (or is not an object) makes both adapters throw invalidRequest instead of sending it.
    func testSchemaTextThatDiffersFromTheSchemaIsRefused() throws {
        // These fixtures exercise the two legacy response formats; Claude Messages is covered in ClaudeProviderTests.
        for provider in [ProcessingProvider.xai, .openrouter] {
            let drifted = ExtractionContract.schema.replacingOccurrences(of: "\"maxLength\":80", with: "\"maxLength\":81")
            XCTAssertNotEqual(drifted, ExtractionContract.schema)
            for text in [drifted, "[1]", "not json"] {
                XCTAssertThrowsError(try adapter(provider).request(for: extractionRequest(provider, schemaText: text), key: TestProviderSecrets.value)) {
                    XCTAssertEqual($0 as? ProviderError, .invalidRequest, "\(provider)")
                }
            }
        }
    }
    func testOpenRouterDefaultEffortIsSentBeforeCatalogWasLoaded() throws {
        for kind in [ProcessingRequestKind.extract, .day, .week] {
            var request = input(.openrouter); request.kind = kind
            XCTAssertTrue(request.supportedParameters.isEmpty)
            let wire = try OpenRouterProviderAdapter().request(for: request, key: TestProviderSecrets.value)
            let body = try root(String(decoding: XCTUnwrap(wire.httpBody), as: UTF8.self))
            XCTAssertEqual(body["reasoning"]?["effort"]?.string, kind == .week ? "medium" : "low")
        }
    }
    func testXAIDocumentedInstructionsKeepsStaticSystemSeparateFromInput() throws {
        var request = input(); request.system = "Static schema rules first"; request.input = "Changing transcript fixture"
        let wire = try XAIProviderAdapter().request(for: request, key: TestProviderSecrets.value)
        let body = try root(String(decoding: XCTUnwrap(wire.httpBody), as: UTF8.self))
        XCTAssertEqual(body["instructions"]?.string, request.system)
        XCTAssertEqual(body["input"]?.array?.count, 1)
        XCTAssertEqual(body["input"]?.array?.first?["role"]?.string, "user")
        XCTAssertEqual(body["input"]?.array?.first?["content"]?.string, request.input)
        XCTAssertEqual(body["prompt_cache_key"]?.string, "recap-extract-p1-s1")
    }

    func testReportedCostAndExactTicksRounding() async throws {
        for (ticks, expected) in [("0", Int64(0)), ("4999", 0), ("5000", 1), ("14999", 1), ("15000", 2), ("9007199254745000", 900719925475), (String(Int64.max), 922337203685478)] {
            let request = try XAIProviderAdapter().request(for: input(), key: TestProviderSecrets.value)
            let (data, http, _) = try await send(request, data: xai("{\"cost_in_usd_ticks\":\(ticks)}"))
            let result = try XAIProviderAdapter().parse(status: http.statusCode, data: data, request: input())
            XCTAssertEqual(result.cost, ProviderCost(microUSD: expected, source: .provider))
        }
        for (cost, expected) in [("0", Int64(0)), ("0.00000049", 0), ("0.0000005", 1), ("0.1234565", 123457)] {
            let request = try OpenRouterProviderAdapter().request(for: input(.openrouter), key: TestProviderSecrets.value)
            let (data, http, _) = try await send(request, data: router("{\"cost\":\(cost),\"prompt_tokens\":100,\"completion_tokens\":5}"))
            let result = try OpenRouterProviderAdapter().parse(status: http.statusCode, data: data, request: input(.openrouter))
            XCTAssertEqual(result.cost, ProviderCost(microUSD: expected, source: .provider))
        }
    }
    func testPriceTableForAbsentOrNullTicksAndCorrectTierAndBatch() throws {
        let adapter = XAIProviderAdapter()
        let usage = "\"input_tokens\":1000,\"input_tokens_details\":{\"cached_tokens\":200},\"output_tokens\":100,\"output_tokens_details\":{\"reasoning_tokens\":80}"
        let result = try adapter.parse(status: 200, data: xai("{\(usage)}"), request: input())
        XCTAssertEqual(result.cost, ProviderCost(microUSD: 2300, source: .priceTable))
        XCTAssertEqual(result.usage.reasoningTokens, 80)
        XCTAssertEqual(try adapter.parse(status: 200, data: xai("{\(usage)}"), request: input(), batch: true).cost.microUSD, 1840)
        for invalid in ["-1", "1.5", "\"5000\"", "true", "9223372036854775808"] {
            XCTAssertEqual(try adapter.parse(status: 200, data: xai("{\(usage),\"cost_in_usd_ticks\":\(invalid)}"), request: input()).cost, .unknown)
        }
        XCTAssertEqual(try adapter.parse(status: 200, data: xai("{\(usage),\"cost_in_usd_ticks\":0}"), request: input()).cost.source, .provider)
        for (count, expected) in [(199999, Int64(399998)), (200000, 800000)] {
            XCTAssertEqual(try adapter.parse(status: 200, data: xai("{\"input_tokens\":\(count),\"output_tokens\":0}"), request: input()).cost.microUSD, expected)
        }
        // P4 fix 6: explicit null, like absence, means no cache hits; malformed values stay unknown.
        let cachedCases: [(String, ProviderCost)] = [
            ("2", .unknown), ("-1", .unknown), ("null", ProviderCost(microUSD: 8, source: .priceTable)),
            ("1.5", .unknown), ("true", .unknown)]
        for (cached, expected) in cachedCases {
            XCTAssertEqual(try adapter.parse(status: 200, data: xai("{\"input_tokens\":1,\"output_tokens\":1,\"input_tokens_details\":{\"cached_tokens\":\(cached)}}"), request: input()).cost, expected)
        }
        var unknown = input(); unknown.model = "unknown-model"
        XCTAssertEqual(try adapter.parse(status: 200, data: xai("{\(usage)}"), request: unknown).cost, .unknown)
        XCTAssertEqual(try OpenRouterProviderAdapter().parse(status: 200, data: router("{\"prompt_tokens\":100,\"completion_tokens\":5}"), request: input(.openrouter)).cost, .unknown)
        for cost in ["-1", "null", "true", "10000000000000"] {
            XCTAssertEqual(try OpenRouterProviderAdapter().parse(status: 200, data: router("{\"cost\":\(cost)}"), request: input(.openrouter)).cost, .unknown)
        }
    }
    func testHTTPAndEmbeddedErrorsAndRetryAfter() async throws {
        let now = Date(timeIntervalSince1970: 0)
        let cases: [(Int, String, [String: String], ProviderError)] = [
            (200, "{\"error\":{\"code\":429}}", ["Retry-After":"17"], .retry(after: 17)),
            (402, "{\"error\":{\"code\":402,\"metadata\":{\"limit_source\":\"openrouter_in_flight_budget\"}}}", ["retry-after":"31"], .retry(after: 31)),
            (402, "{\"error\":{\"metadata\":{\"limit_source\":\"openrouter_in_flight_budget\"}}}", [:], .credits),
            (402, "{\"error\":{\"metadata\":{\"limit_source\":\"openrouter_credits\"}}}", ["Retry-After":"31"], .credits),
            (402, "{}", [:], .credits), (401, "bad gateway", [:], .authentication), (403, "{}", [:], .authentication),
            (404, "{}", [:], .modelUnavailable), (400, "{}", [:], .modelUnavailable),
            (503, "bad gateway", ["Retry-After":"Thu, 01 Jan 1970 00:01:00 GMT"], .routingUnavailable(after: 60)),
            (500, "{}", ["Retry-After":"invalid"], .retry(after: nil)),
            (200, "{\"error\":{\"code\":401}}", [:], .authentication),
            (200, "{\"error\":null,\"choices\":[{\"finish_reason\":\"stop\",\"message\":{\"content\":\"{}\"},\"error\":{\"code\":503}}]}", ["Retry-After":"5"], .retry(after: 5)),
            (200, "{\"error\":{\"message\":\"fixture upstream secret\"}}", [:], .rejected(status: 0))
        ]
        for (status, body, headers, expected) in cases {
            let request = try OpenRouterProviderAdapter().request(for: input(.openrouter), key: TestProviderSecrets.value)
            let (data, http, _) = try await send(request, data: Data(body.utf8), status: status, headers: headers)
            do {
                _ = try OpenRouterProviderAdapter().parse(status: http.statusCode, data: data, headers: headers, request: input(.openrouter), now: now)
                XCTFail("Expected a typed provider failure")
            } catch let failure as ProviderFailure {
                XCTAssertEqual(failure.error, expected)
                XCTAssertFalse(failure.localizedDescription.contains("fixture upstream"))
            }
        }
        XCTAssertFalse(ProviderError.authentication.countsAttempt)
        XCTAssertTrue(ProviderError.credits.pausesProvider)
        XCTAssertEqual(ProviderErrorMapper.retryAfter(["Retry-After":"-1"], now: now), nil)
    }
    func testIncompleteAndMalformedKeepPaidUsage() throws {
        let usage = "{\"input_tokens\":100,\"output_tokens\":20,\"cost_in_usd_ticks\":15000}"
        let result = try XAIProviderAdapter().parse(status: 200, data: xai(usage, status: "incomplete", text: "{"), request: input())
        XCTAssertEqual(result.outcome, .incomplete); XCTAssertNil(result.json); XCTAssertEqual(result.cost.microUSD, 2)
        let incomplete = try OpenRouterProviderAdapter().parse(status: 200, data: router("{\"cost\":0.001}", finish: "length", text: "{"), request: input(.openrouter))
        XCTAssertEqual(incomplete.outcome, .incomplete); XCTAssertEqual(incomplete.cost.microUSD, 1000)
        do { _ = try XAIProviderAdapter().parse(status: 200, data: xai(usage, text: "invalid"), request: input()); XCTFail("Expected invalid JSON") }
        catch let failure as ProviderFailure { XCTAssertEqual(failure.error, .malformedResponse); XCTAssertEqual(failure.cost.microUSD, 2) }
        let error = Data("{\"error\":{\"code\":500},\"usage\":{\"cost\":0.002}}".utf8)
        do { _ = try OpenRouterProviderAdapter().parse(status: 200, data: error, request: input(.openrouter)); XCTFail("Expected embedded error") }
        catch let failure as ProviderFailure { XCTAssertEqual(failure.cost.microUSD, 2000) }
    }
    func testProviderSpecificRejectionsAndBudgetErrors() throws {
        let now = Date(timeIntervalSince1970: 0)
        // These fixtures exercise the two legacy response formats; Claude Messages is covered in ClaudeProviderTests.
        for provider in [ProcessingProvider.xai, .openrouter] {
            let adapter: any ProviderAdapter = provider == .xai ? XAIProviderAdapter() : OpenRouterProviderAdapter()
            for status in [400, 404, 422] {
                do {
                    _ = try adapter.parse(status: status, data: Data("{}".utf8), headers: [:], request: input(provider), batch: false, now: now)
                    XCTFail("Expected provider failure")
                } catch let failure as ProviderFailure {
                    XCTAssertEqual(failure.error, provider == .openrouter && status != 422 ? .modelUnavailable : .rejected(status: status))
                    XCTAssertTrue(failure.error.countsAttempt); XCTAssertFalse(failure.error.pausesProvider)
                }
            }
            for source in ["openrouter_guardrail_budget", "openrouter_workspace_budget", "openrouter_key_limit", "unknown"] {
                let data = Data("{\"error\":{\"code\":403,\"metadata\":{\"limit_source\":\"\(source)\"}},\"usage\":{\"cost\":0.001}}".utf8)
                do {
                    _ = try adapter.parse(status: 403, data: data, headers: [:], request: input(provider), batch: false, now: now)
                    XCTFail("Expected budget/authentication failure")
                } catch let failure as ProviderFailure {
                    let budget = provider == .openrouter && source != "unknown"
                    XCTAssertEqual(failure.error, budget ? .credits : .authentication)
                    XCTAssertEqual(failure.error.countsAttempt, budget)
                    XCTAssertTrue(failure.error.pausesProvider)
                }
            }
        }
    }
    func testEmbeddedStringErrorsRetryAndPreserveAccounting() throws {
        // These fixtures exercise the two legacy response formats; Claude Messages is covered in ClaudeProviderTests.
        for provider in [ProcessingProvider.xai, .openrouter] {
            let adapter: any ProviderAdapter = provider == .xai ? XAIProviderAdapter() : OpenRouterProviderAdapter()
            for code in ["server_error", "rate_limit_exceeded"] {
                for choiceError in [false, true] {
                    let error = "{\"code\":\"\(code)\"}"
                    let envelope = choiceError ? "\"choices\":[{\"error\":\(error)}]" : "\"status\":\"failed\",\"error\":\(error)"
                    let usage = provider == .xai ? "{\"cost_in_usd_ticks\":15000}" : "{\"cost\":0.000002}"
                    let data = Data("{\(envelope),\"usage\":\(usage)}".utf8)
                    do {
                        _ = try adapter.parse(status: 200, data: data, headers: ["Retry-After": "7"], request: input(provider), batch: false, now: Date())
                        XCTFail("Expected retry")
                    } catch let failure as ProviderFailure {
                        XCTAssertEqual(failure.error, .retry(after: 7)); XCTAssertTrue(failure.error.countsAttempt)
                        XCTAssertEqual(failure.cost.microUSD, 2)
                    }
                    // HTTP status still wins over a contradictory embedded retry.
                    XCTAssertEqual(ProviderErrorMapper.map(status: 401, root: try root(String(decoding: data, as: UTF8.self)), provider: provider, headers: [:], now: Date()), .authentication)
                }
            }
        }
    }
    // R67 approved-spec change: status alone determines incomplete; details are never interpreted.
    func testP4Fix5XAIIncompleteIgnoresEveryDiagnosticShape() throws {
        for detail in ["null", "{}", #"{"reason":"max_output_tokens"}"#, #"{"reason":"content_filter"}"#, #"{"reason":"unknown"}"#, "false", "[]"] {
            let data = Data("{\"status\":\"incomplete\",\"incomplete_details\":\(detail),\"usage\":{\"input_tokens\":100,\"cost_in_usd_ticks\":15000}}".utf8)
            do {
                let result = try XAIProviderAdapter().parse(status: 200, data: data, request: input())
                XCTAssertEqual(result.outcome, .incomplete); XCTAssertNil(result.json); XCTAssertEqual(result.cost.microUSD, 2)
                XCTAssertEqual(result.usage.inputTokens, 100)
            } catch { XCTFail("Incomplete diagnostic must not affect outcome: \(error)") }
        }
    }
    func testRetryAfterIsCappedAtSixHours() {
        let now = Date(timeIntervalSince1970: 0)
        for value in ["21600", "21601", "99999999999", "Fri, 02 Jan 1970 00:00:00 GMT"] {
            XCTAssertEqual(ProviderErrorMapper.retryAfter(["Retry-After": value], now: now), 21600)
        }
        XCTAssertEqual(ProviderErrorMapper.retryAfter(["Retry-After": "60"], now: now), 60)
        XCTAssertEqual(ProviderErrorMapper.retryAfter(["Retry-After": "Thu, 01 Jan 1970 01:00:00 GMT"], now: now), 3600)
        XCTAssertNil(ProviderErrorMapper.retryAfter(["Retry-After": "infinity"], now: now))
    }

    func testP4Fix5LengthMeansIncompleteAndKeepsPaidCost() throws {
        let result = try OpenRouterProviderAdapter().parse(status: 200, data: router(#"{"cost":0.001}"#, finish: "length", text: "{"), request: input(.openrouter))
        XCTAssertEqual(result.outcome, .incomplete); XCTAssertNil(result.json)
        XCTAssertEqual(result.cost, ProviderCost(microUSD: 1000, source: .provider))
    }
    func testP4Fix5CapsDoubleVisibleBudgetIncludingAskAndRetry() throws {
        for (kind, cap) in [(ProcessingRequestKind.extract, 8000), (.day, 4000), (.week, 4000), (.ask, 16000)] {
            var request = input(.openrouter); request.kind = kind
            for retry in [false, true] {
                request.outputCap = retry ? cap * 2 : nil
                let xai = try root(String(decoding: XCTUnwrap(XAIProviderAdapter().request(for: request, key: TestProviderSecrets.value).httpBody), as: UTF8.self))
                let router = try root(String(decoding: XCTUnwrap(OpenRouterProviderAdapter().request(for: request, key: TestProviderSecrets.value).httpBody), as: UTF8.self))
                XCTAssertEqual(xai["max_output_tokens"]?.integer, Int64(cap * (retry ? 2 : 1)))
                XCTAssertEqual(router["max_tokens"]?.integer, Int64(cap * (retry ? 4 : 2)))
            }
        }
        var overflow = input(.openrouter); overflow.outputCap = Int.max
        XCTAssertThrowsError(try OpenRouterProviderAdapter().request(for: overflow, key: TestProviderSecrets.value)) { error in
            XCTAssertEqual(error as? ProviderError, .invalidRequest)
        }
    }
    func testP4Fix5EveryOpenRouterInferenceBuilderRetainsDeny() throws {
        for kind in [ProcessingRequestKind.extract, .day, .week, .ask] {
            let capabilitySets: [Set<String>] = [[], ["reasoning"], ["tools", "response_format"]]
            for capabilities in capabilitySets {
                var request = input(.openrouter); request.kind = kind; request.supportedParameters = capabilities
                for cap in [8000, 16000] {
                    request.outputCap = cap
                    let body = try root(String(decoding: XCTUnwrap(OpenRouterProviderAdapter().request(for: request, key: TestProviderSecrets.value).httpBody), as: UTF8.self))
                    XCTAssertEqual(body["provider"]?["data_collection"], .string("deny"))
                    XCTAssertEqual(body["provider"]?["require_parameters"], .bool(true))
                }
            }
        }
    }
    func testP4Fix6RoutingDecisionCapsAtTwoRetries() {
        let now = Date(timeIntervalSince1970: 0)
        for retries in 0...4 {
            let delay = ProviderErrorMapper.retryAfter(["Retry-After": "99999999999"], now: now)
            XCTAssertEqual(OpenRouterRoutingPolicy.decision(retriesUsed: retries, retryAfter: delay), retries < 2 ? .retry(after: 21600) : .probeEndpoints)
        }
        XCTAssertEqual(OpenRouterRoutingPolicy.decision(retriesUsed: 0, retryAfter: nil), .retry(after: nil))
        // Retry budget belongs to the job, not a global/shared policy counter.
        XCTAssertEqual(OpenRouterRoutingPolicy.decision(retriesUsed: 0, retryAfter: 17), .retry(after: 17))
        XCTAssertEqual(OpenRouterRoutingPolicy.decision(retriesUsed: 2, retryAfter: 17), .probeEndpoints)
    }
    func testP4Fix5OnlyOpenRouter503IsRoutingMiss() throws {
        let now = Date(timeIntervalSince1970: 0)
        for status in [200, 503] {
            XCTAssertEqual(ProviderErrorMapper.map(status: status, root: try root(#"{"error":{"code":503}}"#), provider: .openrouter, headers: ["Retry-After": "12"], now: now), status == 503 ? .routingUnavailable(after: 12) : .retry(after: 12))
        }
        XCTAssertEqual(ProviderErrorMapper.map(status: 200, root: try root(#"{"choices":[{"error":{"code":503}}]}"#), provider: .openrouter, headers: ["Retry-After": "5"], now: now), .retry(after: 5))
        XCTAssertEqual(ProviderErrorMapper.map(status: 503, root: .object([:]), provider: .xai, headers: [:], now: now), .retry(after: nil))
        XCTAssertEqual(ProviderErrorMapper.map(status: 502, root: .object([:]), provider: .openrouter, headers: [:], now: now), .retry(after: nil))
    }
    func testP4Fix5EndpointProbeUsesFixedHostAndFullModelSlug() throws {
        let request = try OpenRouterRoutingPolicy.endpointRequest(model: "author/model/variant:free", key: TestProviderSecrets.value)
        XCTAssertEqual(request.url?.absoluteString, "https://openrouter.ai/api/v1/models/author/model/variant:free/endpoints")
        XCTAssertEqual(request.httpMethod, "GET"); XCTAssertNil(request.httpBody)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer \(TestProviderSecrets.value)")
        for invalid in ["", "noslash", "../escape", "author/../escape", "author/model?query", "author/model#fragment"] {
            XCTAssertThrowsError(try OpenRouterRoutingPolicy.endpointRequest(model: invalid, key: TestProviderSecrets.value))
        }
    }
    func testP4Fix5ProbePausesModelAndUsesExactPrivacyBanner() throws {
        let absent = OpenRouterRoutingPolicy.pauseReason(status: 200, data: Data(#"{"data":{"endpoints":[]}}"#.utf8))
        XCTAssertEqual(absent, .pause(.modelUnavailable))
        let present = OpenRouterRoutingPolicy.pauseReason(status: 200, data: Data(#"{"data":{"endpoints":[{"name":"fixture"}]}}"#.utf8))
        XCTAssertEqual(present, .pause(.dataCollectionDenied))
        guard case let .pause(absentReason) = absent, case let .pause(presentReason) = present else {
            return XCTFail("Successful probes must pause the model")
        }
        XCTAssertTrue(absentReason.pausesModel); XCTAssertTrue(presentReason.pausesModel)
        XCTAssertEqual(presentReason.errorDescription, "No provider for this model meets your setting to refuse providers that collect your data. Pick another model.")
        for malformed in ["{}", #"{"data":{}}"#, #"{"data":{"endpoints":null}}"#, #"{"data":{"endpoints":{}}}"#, "invalid"] {
            XCTAssertEqual(OpenRouterRoutingPolicy.pauseReason(status: 200, data: Data(malformed.utf8)), .reprobeLater)
        }
    }
    func testP4Fix5EffortUsesSupportedListAndMandatoryFloor() throws {
        let cases: [(ProcessingEffort, [ProcessingEffort]?, Bool, String?)] = [
            (.high, [.low, .high], false, "high"), (.high, [.minimal, .low, .xhigh], false, "low"),
            (.low, [.high, .xhigh], false, "high"), (.none, [.none, .low, .high], true, "low"),
            (.minimal, [.none, .medium], false, "none"), (.max, [.high, .xhigh], false, "xhigh"),
            (.xhigh, nil, true, "xhigh"), (.none, nil, true, "minimal"), (.none, nil, false, "none"),
            (.high, [], true, nil), (.none, [.none], true, nil)]
        for (configured, supported, mandatory, expected) in cases {
            var request = input(.openrouter); request.model = "fixture/model"; request.supportedParameters = ["reasoning"]
            request.effort = configured; request.reasoning = ProviderReasoning(supportedEfforts: supported, mandatory: mandatory)
            let body = try root(String(decoding: XCTUnwrap(OpenRouterProviderAdapter().request(for: request, key: TestProviderSecrets.value).httpBody), as: UTF8.self))
            XCTAssertEqual(body["reasoning"]?["effort"]?.string, expected)
        }
        // OpenRouter's broader effort vocabulary must not leak into xAI's Grok contract.
        for effort in [ProcessingEffort.none, .minimal, .max] {
            var request = input(); request.effort = effort
            XCTAssertThrowsError(try XAIProviderAdapter().request(for: request, key: TestProviderSecrets.value)) { error in
                XCTAssertEqual(error as? ProviderError, .invalidRequest)
            }
        }
        var unsupported = input(.openrouter); unsupported.supportedParameters = ["tools"]
        unsupported.reasoning = ProviderReasoning(supportedEfforts: nil, mandatory: true)
        let body = try root(String(decoding: XCTUnwrap(OpenRouterProviderAdapter().request(for: unsupported, key: TestProviderSecrets.value).httpBody), as: UTF8.self))
        XCTAssertNil(body["reasoning"])
    }
    func testP4Fix6Probe404PausesUnavailableModel() {
        XCTAssertEqual(OpenRouterRoutingPolicy.pauseReason(status: 404, data: Data("{}".utf8)), .pause(.modelUnavailable))
    }
    func testP4Fix6Probe500RequiresReprobe() {
        XCTAssertEqual(OpenRouterRoutingPolicy.pauseReason(status: 500, data: Data(#"{"data":{"endpoints":[]}}"#.utf8)), .reprobeLater)
    }
    func testP4Fix6MalformedSuccessfulProbeRequiresReprobe() {
        for data in ["invalid", "{}", #"{"data":{"endpoints":null}}"#] {
            XCTAssertEqual(OpenRouterRoutingPolicy.pauseReason(status: 200, data: Data(data.utf8)), .reprobeLater)
        }
    }
    func testP4Fix6TransportProbeFailureRequiresReprobe() {
        XCTAssertEqual(OpenRouterRoutingPolicy.pauseReason(status: nil, data: Data(#"{"data":{"endpoints":[]}}"#.utf8)), .reprobeLater)
    }
    func testP4Fix6MissingUnknownReasoningMetadataOmitsEffort() throws {
        var request = input(.openrouter); request.model = "fixture/model"; request.supportedParameters = ["reasoning"]
        let body = try root(String(decoding: XCTUnwrap(OpenRouterProviderAdapter().request(for: request, key: TestProviderSecrets.value).httpBody), as: UTF8.self))
        XCTAssertNil(body["reasoning"])
        XCTAssertEqual(body["provider"]?["data_collection"], .string("deny"))
    }
    func testP4Fix6BuiltInRequestCannotRelaxMandatoryReasoning() throws {
        var request = input(.openrouter); request.effort = ProcessingEffort.none; request.supportedParameters = ["reasoning"]
        request.reasoning = ProviderReasoning(supportedEfforts: [.none, .low], mandatory: false)
        let body = try root(String(decoding: XCTUnwrap(OpenRouterProviderAdapter().request(for: request, key: TestProviderSecrets.value).httpBody), as: UTF8.self))
        XCTAssertEqual(body["reasoning"]?["effort"], .string("low"))
        XCTAssertEqual(body["provider"]?["data_collection"], .string("deny"))
    }
    func testP4Fix6CachedTokenNullUsesZeroAndMalformedStaysUnknown() throws {
        for field in ["", #","input_tokens_details":{"cached_tokens":null}"#] {
            let usage = "{\"input_tokens\":1000,\"output_tokens\":100\(field)}"
            XCTAssertEqual(try XAIProviderAdapter().parse(status: 200, data: xai(usage), request: input()).cost,
                           ProviderCost(microUSD: 2600, source: .priceTable), field)
        }
        for cached in [#""200""#, "1.5", "false", "{}", "[]"] {
            let usage = "{\"input_tokens\":1000,\"output_tokens\":100,\"input_tokens_details\":{\"cached_tokens\":\(cached)}}"
            XCTAssertEqual(try XAIProviderAdapter().parse(status: 200, data: xai(usage), request: input()).cost, .unknown, cached)
        }
    }
    func testP4Fix5NullTicksUsesPriceTableForLiveAndBatch() throws {
        let usage = #"{"input_tokens":1000,"input_tokens_details":{"cached_tokens":200},"output_tokens":100,"cost_in_usd_ticks":null}"#
        for batch in [false, true] {
            let cost = try XAIProviderAdapter().parse(status: 200, data: xai(usage), request: input(), batch: batch).cost
            XCTAssertEqual(cost, ProviderCost(microUSD: batch ? 1840 : 2300, source: .priceTable))
        }
    }
    func testP4Fix5OpenRouterCreditsAreOneToOneUSDProviderCost() throws {
        let cost = try OpenRouterProviderAdapter().parse(status: 200, data: router(#"{"cost":1.25}"#), request: input(.openrouter)).cost
        XCTAssertEqual(cost, ProviderCost(microUSD: 1_250_000, source: .provider))
    }
    func testP4Fix5SessionMatchesPromptCacheKeyAcrossKindsAndVersions() throws {
        for kind in [ProcessingRequestKind.extract, .day, .week, .ask] {
            var request = input(.openrouter); request.kind = kind; request.promptVersion = 7; request.schemaVersion = 3
            let xai = try root(String(decoding: XCTUnwrap(XAIProviderAdapter().request(for: request, key: TestProviderSecrets.value).httpBody), as: UTF8.self))
            let router = try root(String(decoding: XCTUnwrap(OpenRouterProviderAdapter().request(for: request, key: TestProviderSecrets.value).httpBody), as: UTF8.self))
            XCTAssertEqual(router["session_id"], xai["prompt_cache_key"])
            XCTAssertEqual(router["session_id"]?.string, request.cacheKey)
        }
    }

}

final class ProviderStub: URLProtocol, @unchecked Sendable {
    private struct Fixture { let data: Data; let status: Int; let headers: [String: String]; var pages: [Int: Data] = [:]; var responses: [(Int, Data)] = []; var request: URLRequest?; var requests: [URLRequest] = [] }
    private static let lock = NSLock()
    private static var fixtures: [String: Fixture] = [:]
    static func install(token: String, data: Data, status: Int, headers: [String: String]) {
        lock.lock(); defer { lock.unlock() }; fixtures[token] = Fixture(data: data, status: status, headers: headers)
    }
    static func installResponses(token: String, responses: [(Int, Data)]) {
        lock.lock(); defer { lock.unlock() }
        fixtures[token] = Fixture(data: Data(), status: 200, headers: [:], responses: responses)
    }
    static func installPages(token: String, pages: [Int: Data]) {
        lock.lock(); defer { lock.unlock() }
        fixtures[token] = Fixture(data: Data(), status: 200, headers: [:], pages: pages)
    }
    static func remove(token: String) { lock.lock(); defer { lock.unlock() }; fixtures[token] = nil }
    static func captured(token: String) -> URLRequest? { lock.lock(); defer { lock.unlock() }; return fixtures[token]?.request }
    static func requests(token: String) -> [URLRequest] { lock.lock(); defer { lock.unlock() }; return fixtures[token]?.requests ?? [] }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let token = request.value(forHTTPHeaderField: "X-Recap-Test") ?? ""
        Self.lock.lock()
        var fixture = Self.fixtures[token]; fixture?.request = request; fixture?.requests.append(request)
        Self.fixtures[token] = fixture
        Self.lock.unlock()
        guard let fixture, let url = request.url else { client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL)); return }
        let index = fixture.requests.count - 1
        let scripted = fixture.responses.isEmpty ? nil : fixture.responses[min(index, fixture.responses.count - 1)]
        let response = HTTPURLResponse(url: url, statusCode: scripted?.0 ?? fixture.status, httpVersion: "HTTP/1.1", headerFields: fixture.headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        let offset = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "offset" })?.value.flatMap(Int.init) ?? 0
        client?.urlProtocol(self, didLoad: scripted?.1 ?? fixture.pages[offset] ?? fixture.data); client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() { }
}
