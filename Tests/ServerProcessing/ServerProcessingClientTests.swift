import XCTest
@testable import Recap

/// The `/v1/processing/` client: headers, routes, the server clock and what counts as "can't be reached" (contract 2.2).
final class ServerProcessingClientTests: XCTestCase {
    private final class FailingHTTP: AccountHTTPTransport {
        var requests = 0
        func data(for request: URLRequest) async throws -> (Data, URLResponse) { requests += 1; throw URLError(.notConnectedToInternet) }
    }
    private let base = URL(string: "https://processing.invalid")!
    private func client(_ http: AccountHTTPTransport, clock: @escaping () -> Int64 = { 1_000 }) -> ServerProcessingClient {
        ServerProcessingClient(http: http, baseURL: base, token: "fixture-token", clock: clock)
    }
    private let capabilities = #"{"api":1,"min_client_api":1,"result_formats":[1],"processing":true,"voices":false,"server_time_ms":6000}"#

    func testFirstRecapEnvelopeMatchesTheSharedServerFixture() throws {
        struct Metadata: Decodable, Equatable {
            let provider: String
            let endpoint: String
            let account: String?
            let headers: [String: String]
        }
        struct Fixture: Decodable {
            let provider: String
            let endpoint: String
            let account: String?
            let headers: [String: String]
            let body: Data
            let envelope: Data
            let batchLines: [Data]?
        }
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "first-recap-envelope", withExtension: "json"))
        let fixtures = try JSONDecoder().decode([Fixture].self, from: Data(contentsOf: url))
        XCTAssertEqual(Set(fixtures.map(\.provider)), ["anthropic", "google", "openai", "openrouter", "xai"])

        func unpack(_ frame: Data) throws -> (Metadata, Data) {
            let length = Int(try frame.integer(at: 0, as: UInt32.self, bigEndian: true))
            guard length <= frame.count - 4 else { throw WireError.invalidLength }
            let end = 4 + length
            return (try JSONDecoder().decode(Metadata.self, from: frame.subdata(in: 4..<end)),
                    frame.subdata(in: end..<frame.count))
        }
        func normalized(_ headers: [String: String]) -> [String: String] {
            Dictionary(uniqueKeysWithValues: headers.map { ($0.key.lowercased(), $0.value) })
        }

        for fixture in fixtures {
            let provider = try XCTUnwrap(ProcessingProvider(rawValue: fixture.provider))
            var request: URLRequest
            if let lines = fixture.batchLines {
                request = try AnthropicBatchWire.create(key: "fixture-provider-key", lines: lines)
                XCTAssertEqual(request.httpBody, fixture.body)
            } else {
                request = try ProcessingWire.request(provider: provider, key: "fixture-provider-key")
                request.httpBody = fixture.body
            }
            let originalHeaders = try XCTUnwrap(request.allHTTPHeaderFields)
            XCTAssertEqual(normalized(originalHeaders), normalized(fixture.headers), fixture.provider)
            let frame = try ServerFirstRecapRequest.envelope(request, provider: provider, account: fixture.account)
            let (actual, actualBody) = try unpack(frame)
            let (expected, expectedBody) = try unpack(fixture.envelope)
            XCTAssertEqual(expected, Metadata(provider: fixture.provider, endpoint: fixture.endpoint,
                                              account: fixture.account, headers: fixture.headers))
            // Preserve exactly the headers Foundation provided, including their casing.
            XCTAssertEqual(actual, Metadata(provider: expected.provider, endpoint: expected.endpoint,
                                            account: expected.account, headers: originalHeaders), fixture.provider)
            XCTAssertEqual(actualBody, expectedBody, fixture.provider)
            XCTAssertEqual(actualBody, fixture.body, fixture.provider)
        }
    }

    func testRequestsCarryTheTokenTheApiVersionAndTheResultFormat() async throws {
        let http = FakeAccountHTTP()
        http.responses = [(200, capabilities)]
        let api = client(http)
        let answer = try await api.capabilities()
        XCTAssertTrue(answer.processing)
        XCTAssertEqual(answer.resultFormats, [1])
        let request = try XCTUnwrap(http.requests.first)
        XCTAssertEqual(request.url?.path, "/v1/processing/capabilities")
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture-token")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Recap-Processing-Api"), "1")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Accept-Result-Format"), "1")
        XCTAssertNil(request.value(forHTTPHeaderField: "X-Recap-Processing-Scope"))
        XCTAssertEqual(request.timeoutInterval, 30)
        XCTAssertEqual(api.serverOffsetMilliseconds, 5_000, "server_time_ms minus the request's local midpoint")
    }

    func testHostedProcessingPinsAndMarksUploadPollingResultAndForget() async throws {
        let http = FakeAccountHTTP()
        let upload = #"{"upload":{"upload_id":"fixture-upload","state":"receiving","next_index":0}}"#
        http.responses = [(200, #"{"api":1,"processing":true,"hosted_audio_scope":true}"#), (200, upload), (200, upload), (200, "{}"),
                          (200, #"{"jobs":[{"job_id":"fixture-job","state":"retry_wait","hosted_pause":{"error":"quota-exceeded","reset_at_ms":1800000000000}}]}"#),
                          (200, "{}"), (204, ""), (204, ""), (200, #"{"forgets":[{"forget_id":"fixture-forget","state":"pending"}]}"#)]
        let api = ServerProcessingClient(http: http, baseURL: base, token: "fixture-hosted-token", hosted: true)
        let caps = try await api.capabilities()
        let bytes = Data([7])
        let manifest = ServerProcessingWire.Manifest(uploadId: "fixture-upload", libraryId: "fixture-library", process: true,
                                                      codec: 21, startMs: 1, endMs: 2, bytes: bytes.count,
                                                      sha256: ServerSegmentUploader.hex(bytes), chunkBytes: bytes.count,
                                                      chunkCount: 1, forgetRevision: 0, forgotten: [], private: [], recordedBy: "iPhone")
        _ = try await api.beginUpload(segmentUID: "fixture-segment", manifest: manifest, cellular: true)
        _ = try await api.putChunk(segmentUID: "fixture-segment", uploadID: manifest.uploadId, index: 0, bytes: bytes, cellular: true)
        _ = try await api.completeUpload(segmentUID: "fixture-segment", uploadID: manifest.uploadId, cellular: true)
        let jobs = try await api.jobs(after: 0, limit: 100)
        _ = try await api.result(jobID: "fixture-job")
        try await api.ack(jobID: "fixture-job", .init(outcome: "applied", code: nil, naming: nil))
        _ = try await api.release(jobID: "fixture-job", reason: "unreachable")
        let forgets = try await api.forgets([.init(forgetId: "fixture-forget", segmentUid: "fixture-segment", startMs: 1, endMs: 2)])

        XCTAssertEqual(caps.hostedAudioScope, true)
        XCTAssertEqual(jobs.jobs.first?.hostedPause, .init(error: "quota-exceeded", resetAtMs: 1_800_000_000_000))
        XCTAssertEqual(forgets.first?.state, "pending")
        XCTAssertEqual(http.requests.map { $0.url?.path }, [
            "/v1/processing/capabilities", "/v1/processing/segments/fixture-segment/uploads",
            "/v1/processing/segments/fixture-segment/uploads/fixture-upload/chunks/0",
            "/v1/processing/segments/fixture-segment/uploads/fixture-upload/complete", "/v1/processing/jobs",
            "/v1/processing/jobs/fixture-job/result", "/v1/processing/jobs/fixture-job/ack",
            "/v1/processing/jobs/fixture-job/release", "/v1/processing/forgets"
        ])
        XCTAssertTrue(http.requests.allSatisfy { $0.url?.host == base.host })
        XCTAssertTrue(http.requests.allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == "Bearer fixture-hosted-token" })
        XCTAssertTrue(http.requests.allSatisfy { $0.value(forHTTPHeaderField: "X-Recap-Processing-Scope") == "hosted" })
    }

    func testAChunkCarriesItsShaAndFollowsTheCellularChoice() async throws {
        let http = FakeAccountHTTP()
        http.responses = [(200, #"{"upload":{"upload_id":"u1","state":"receiving","next_index":1,"chunk_count":2}}"#)]
        let bytes = Data("chunk".utf8)
        let status = try await client(http).putChunk(segmentUID: "seg", uploadID: "u1", index: 0, bytes: bytes, cellular: false)
        XCTAssertEqual(status.upload.nextIndex, 1)
        let request = try XCTUnwrap(http.requests.first)
        XCTAssertEqual(request.url?.path, "/v1/processing/segments/seg/uploads/u1/chunks/0")
        XCTAssertEqual(request.httpMethod, "PUT")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Chunk-Sha256"), ServerSegmentUploader.hex(bytes))
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/octet-stream")
        XCTAssertEqual(request.httpBody, bytes)
        XCTAssertFalse(request.allowsCellularAccess)
    }

    func testNoNetworkFiveHundredsAndDiskLowAreUnreachableAndOtherAnswersAreAnswers() async throws {
        let failing = FailingHTTP()
        do { _ = try await client(failing).status(); XCTFail("no network") } catch let error as ServerProcessingError { XCTAssertEqual(error, .unreachable) }
        for (status, body) in [(500, "{}"), (503, #"{"error":"busy"}"#), (503, #"{"error":"processing-unavailable"}"#), (507, #"{"error":"disk-low"}"#)] {
            let http = FakeAccountHTTP()
            http.responses = [(status, body)]
            do { _ = try await client(http).status(); XCTFail("\(status)") } catch let error as ServerProcessingError {
                XCTAssertEqual(error, .unreachable, "\(status) \(body)")
            }
        }
        let answers: [(Int, String, ServerProcessingError)] = [
            (409, #"{"error":"conflict"}"#, .answer(status: 409, code: "conflict")),
            (426, #"{"error":"upgrade-required"}"#, .answer(status: 426, code: "upgrade-required")),
            (403, #"{"error":"not-writer"}"#, .answer(status: 403, code: "not-writer")),
            (404, "", .answer(status: 404, code: nil))
        ]
        for (status, body, expected) in answers {
            let http = FakeAccountHTTP()
            http.responses = [(status, body)]
            do { _ = try await client(http).status(); XCTFail("\(status)") } catch let error as ServerProcessingError {
                XCTAssertEqual(error, expected)
            }
        }
        XCTAssertTrue(ServerProcessingError.answer(status: 426, code: nil).meansUnavailable)
        XCTAssertTrue(ServerProcessingError.answer(status: 403, code: "not-writer").meansUnavailable)
        XCTAssertFalse(ServerProcessingError.answer(status: 409, code: "conflict").meansUnavailable)
        XCTAssertFalse(ServerProcessingError.unreachable.meansUnavailable)

        let http = FakeAccountHTTP()
        http.responses = [(200, "not json")]
        do { _ = try await client(http).status(); XCTFail("malformed") } catch let error as ServerProcessingError { XCTAssertEqual(error, .malformed) }
    }

    func testReleaseAnswers() async throws {
        let cases: [(Int, String, ServerProcessingWire.Release)] = [
            (200, "{}", .released),
            (409, #"{"error":"done"}"#, .done),
            (409, #"{"error":"leased","lease_expires_at":1700000060000}"#, .leased(1_700_000_060_000)),
            (409, #"{"error":"leased","job":{"lease_expires_at":1700000070000}}"#, .leased(1_700_000_070_000)),
            (404, #"{"error":"not-found"}"#, .gone)
        ]
        for (status, body, expected) in cases {
            let http = FakeAccountHTTP()
            http.responses = [(status, body)]
            let answer = try await client(http).release(jobID: "job-1", reason: "lease-expired")
            XCTAssertEqual(answer, expected, body)
            let request = try XCTUnwrap(http.requests.first)
            XCTAssertEqual(request.url?.path, "/v1/processing/jobs/job-1/release")
            let sent = try XCTUnwrap(try JSONSerialization.jsonObject(with: try XCTUnwrap(request.httpBody)) as? [String: String])
            XCTAssertEqual(sent, ["reason": "lease-expired"])
        }
        // A 409 `done` on any other route is an answer, not a release outcome.
        let http = FakeAccountHTTP()
        http.responses = [(409, #"{"error":"done"}"#)]
        do { try await client(http).requeue(jobID: "job-1"); XCTFail("409") } catch let error as ServerProcessingError {
            XCTAssertEqual(error, .answer(status: 409, code: "done"))
        }
        XCTAssertEqual(http.requests.first?.url?.path, "/v1/processing/jobs/job-1/requeue")
    }

    func testJobsAndForgetsUseTheContractsShapes() async throws {
        let http = FakeAccountHTTP()
        http.responses = [
            (200, #"{"jobs":[{"job_id":"job-1","segment_uid":"seg","kind":"process","state":"retry_wait","seq":4}],"cursor":4,"more":false}"#),
            (200, #"{"forgets":[{"forget_id":"fr-1-2-3","state":"pending"}]}"#)
        ]
        let api = client(http)
        let page = try await api.jobs(after: 3, limit: 100)
        XCTAssertEqual(page.jobs.map(\.state), ["retry_wait"])
        XCTAssertEqual(page.cursor, 4)
        let query = try XCTUnwrap(http.requests.first?.url?.query)
        XCTAssertTrue(query.contains("after=3") && query.contains("limit=100"), query)
        let states = try await api.forgets([.init(forgetId: "fr-1-2-3", segmentUid: "seg", startMs: 2, endMs: 3)])
        XCTAssertEqual(states.map(\.state), ["pending"])
        let sent = try XCTUnwrap(try JSONSerialization.jsonObject(with: try XCTUnwrap(http.requests.last?.httpBody)) as? [String: Any])
        let forget = try XCTUnwrap((sent["forgets"] as? [[String: Any]])?.first)
        XCTAssertEqual(forget["forget_id"] as? String, "fr-1-2-3")
        XCTAssertEqual(forget["segment_uid"] as? String, "seg")
        XCTAssertEqual((forget["start_ms"] as? NSNumber)?.int64Value, 2)
    }

    func testFirstRecapRequestsUseTheSignedInServerAndReturnTheOriginalProviderReply() async throws {
        let http = FakeAccountHTTP()
        http.responses = [
            (200, #"{"job":{"job_id":"fixture","state":"queued"}}"#),
            (200, #"{"stored":true}"#), (200, #"{"parts":1}"#),
            (200, #"{"jobs":[{"job_id":"fixture","state":"ready"}],"cursor":7,"more":false}"#),
            (404, #"{"error":"not-found"}"#),
            (200, #"{"status":429,"headers":{"retry-after":"8"},"body":"Zml4dHVyZQ=="}"#),
            (200, "{}"), (200, #"{"job":{"job_id":"fixture","state":"cancelled","cancelled_before_send":true}}"#)
        ]
        let api = client(http)
        let id = UUID()
        let reference = ServerFirstRecapReference(libraryID: UUID().uuidString.lowercased(), conversationID: 17,
                                                  inputSHA256: String(repeating: "a", count: 64))
        let job = try await api.submitFirstRecap(id, reference: reference)
        XCTAssertEqual(job.state, "queued")
        let envelope = Data("fixture envelope".utf8)
        try await api.putFirstRecapRequest(id, part: 1, envelope: envelope)
        try await api.completeFirstRecapUpload(id, parts: 1)
        let page = try await api.firstRecapJobs(after: 2, limit: 100)
        XCTAssertEqual(page.cursor, 7)
        let waiting = try await api.firstRecapReply(id, part: 1)
        XCTAssertNil(waiting)
        let reply = try await api.firstRecapReply(id, part: 1)
        XCTAssertEqual(reply?.body, Data("fixture".utf8))
        XCTAssertEqual(reply?.status, 429)
        XCTAssertEqual(reply?.headers["retry-after"], "8")
        try await api.acknowledgeFirstRecap(id)
        let cancelled = try await api.cancelFirstRecap(id)
        XCTAssertEqual(cancelled.cancelledBeforeSend, true)
        let path = "/v1/processing/first-recaps/" + id.uuidString.lowercased()
        XCTAssertEqual(http.requests.map { $0.url?.path }, [path, path + "/requests/1", path + "/requests/complete",
            "/v1/processing/first-recaps", path + "/result/1", path + "/result/1", path + "/ack", path])
        XCTAssertTrue(http.requests.allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == "Bearer fixture-token" })
        XCTAssertTrue(http.requests.allSatisfy { $0.url?.host == base.host })
        XCTAssertEqual(http.requests[1].httpBody, envelope)
        // A part with photos is megabytes: it gets far longer than a small request to arrive.
        XCTAssertGreaterThanOrEqual(http.requests[1].timeoutInterval, 300)
        XCTAssertEqual(http.requests[2].timeoutInterval, 30)
    }

    func testFirstRecapPurchasedMapsExpectedAndUnexpectedErrors() async throws {
        let failing = FailingHTTP()
        do {
            _ = try await client(failing).firstRecapPurchased(conversation: 17, library: "lib-1")
            XCTFail("no network")
        } catch let error as ServerProcessingError {
            XCTAssertEqual(error, .unreachable)
        }

        for status in [500, 503, 507] {
            let http = FakeAccountHTTP()
            http.responses = [(status, #"{"error":"busy"}"#)]
            do {
                _ = try await client(http).firstRecapPurchased(conversation: 17, library: "lib-1")
                XCTFail("\(status)")
            } catch let error as ServerProcessingError {
                XCTAssertEqual(error, .unreachable)
            }
        }

        for status in [404, 405] {
            let http = FakeAccountHTTP()
            http.responses = [(status, #"{"error":"not-found"}"#)]
            let answer = try await client(http).firstRecapPurchased(conversation: 17, library: "lib-1")
            XCTAssertTrue(answer)
        }

        let httpMalformed = FakeAccountHTTP()
        httpMalformed.responses = [(200, "not json")]
        do {
            _ = try await client(httpMalformed).firstRecapPurchased(conversation: 17, library: "lib-1")
            XCTFail("malformed")
        } catch let error as ServerProcessingError {
            XCTAssertEqual(error, .malformed)
        }

        let httpRefused = FakeAccountHTTP()
        httpRefused.responses = [(403, #"{"error":"forbidden"}"#)]
        do {
            _ = try await client(httpRefused).firstRecapPurchased(conversation: 17, library: "lib-1")
            XCTFail("403")
        } catch let error as ServerProcessingError {
            XCTAssertEqual(error, .answer(status: 403, code: "forbidden"))
        }

        let httpFalse = FakeAccountHTTP()
        httpFalse.responses = [(200, #"{"purchased":false}"#)]
        let negativeProof = try await client(httpFalse).firstRecapPurchased(conversation: 17, library: "lib-1")
        XCTAssertFalse(negativeProof)
    }
}
