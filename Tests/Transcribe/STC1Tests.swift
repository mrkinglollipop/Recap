import XCTest
import AVFoundation
import GRDB
@testable import Recap

final class STC1Tests: XCTestCase {
    func testCloudUploadTimeoutScalesWithDurationAndBase64Payload() {
        XCTAssertEqual(OpenRouterTranscriber.requestTimeout(audioBytes: 1, duration: 1), 60)
        XCTAssertEqual(OpenRouterTranscriber.requestTimeout(audioBytes: 1, duration: 120), 240)
        XCTAssertGreaterThan(OpenRouterTranscriber.requestTimeout(audioBytes: 4_000_000, duration: 1), 120)
    }
    private func fixture(_ responses: [(Int, String)]) throws -> (OpenRouterTranscriber, RecapDatabase, String) {
        let database = try RecapDatabase(path: ":memory:")
        let token = UUID().uuidString
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ProviderStub.self]
        configuration.httpAdditionalHeaders = ["X-Recap-Test": token]
        ProviderStub.installResponses(token: token, responses: responses.map { ($0.0, Data($0.1.utf8)) })
        addTeardownBlock { ProviderStub.remove(token: token) }
        return (OpenRouterTranscriber(configuration: configuration, database: database), database, token)
    }
    private func body(_ request: URLRequest) throws -> [String: Any] {
        var data = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open(); defer { stream.close() }
            var bytes = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&bytes, maxLength: bytes.count)
                guard count > 0 else { break }
                data.append(contentsOf: bytes.prefix(count))
            }
        }
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
    func testSixtySecondsAACIsDecodableMonoAndFiveTimesSmallerWithNoTemporaryFile() throws {
        let fixtureURL = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "asr3-known-script", withExtension: "wav"))
        let source = try AVAudioFile(forReading: fixtureURL)
        XCTAssertEqual(source.processingFormat.sampleRate, 16_000)
        let sourceBuffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: source.processingFormat, frameCapacity: AVAudioFrameCount(source.length)))
        try source.read(into: sourceBuffer)
        let sourceSamples = try XCTUnwrap(sourceBuffer.floatChannelData?[0])
        let samples = (0..<(60 * 16_000)).map { sourceSamples[$0 % Int(sourceBuffer.frameLength)] }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let m4a = try OpenRouterTranscriber.m4a(samples, temporaryDirectory: directory)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
        let wavBytes = OpenRouterTranscriber.wav(samples).count
        XCTAssertLessThanOrEqual(m4a.count * 5, wavBytes)
        let url = directory.appendingPathComponent("decode.m4a")
        try m4a.write(to: url)
        let decoded = try AVAudioFile(forReading: url)
        XCTAssertEqual(decoded.processingFormat.channelCount, 1)
        XCTAssertEqual(decoded.processingFormat.sampleRate, 16_000)
        XCTAssertEqual(Double(decoded.length) / decoded.processingFormat.sampleRate, 60, accuracy: 0.15)
        let decodedBuffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: decoded.processingFormat, frameCapacity: AVAudioFrameCount(decoded.length)))
        try decoded.read(into: decodedBuffer)
        XCTAssertGreaterThan(decodedBuffer.frameLength, 59 * 16_000)
        print("STC1_CODEC wav=\(wavBytes) m4a=\(m4a.count) ratio=\(Double(wavBytes) / Double(m4a.count)) seconds=\(Double(decoded.length) / 16000)")
    }
    func testFormatFailureRetriesWavOnceCachesPerModelAndKeepsEveryReceipt() async throws {
        let (service, database, token) = try fixture([(415, #"{"error":{"code":"unsupported_audio_format","message":"Unsupported m4a format"},"usage":{"cost":0.001}}"#),
            (200, #"{"text":"retry","usage":{"cost":0.002}}"#), (200, #"{"text":"cached"}"#), (200, #"{"text":"other model"}"#)])
        let first = try await service.transcribe([0, 0.5, -0.5], model: "a", key: TestProviderSecrets.value, allowed: { true })
        let second = try await service.transcribe([0], model: "a", key: TestProviderSecrets.value, allowed: { true })
        let other = try await service.transcribe([0], model: "b", key: TestProviderSecrets.value, allowed: { true })
        XCTAssertEqual([first, second, other], ["retry", "cached", "other model"])
        let formats = try ProviderStub.requests(token: token).map { try XCTUnwrap(body($0)["input_audio"] as? [String: String])["format"] }
        XCTAssertEqual(formats, ["m4a", "wav", "wav", "m4a"])
        let receipts = try await database.queue.read { try Row.fetchAll($0, sql: "SELECT * FROM transcription_attempt ORDER BY id") }
        XCTAssertEqual(receipts.count, 4)
        XCTAssertEqual(receipts.map { $0["outcome"] as String }, ["error", "ok", "ok", "ok"])
        XCTAssertEqual(receipts[0]["cost_microusd"] as Int64?, 1000)
        XCTAssertEqual(receipts[1]["cost_microusd"] as Int64?, 2000)
    }
    func testRepeatedFormatFailureAndGeneric400EachUseOnlyTheirCompatibilityRetries() async throws {
        let (service, database, token) = try fixture([(400, #"{"error":{"message":"Unsupported audio format"}}"#), (415, #"{"error":{"message":"Unsupported audio format"}}"#)])
        do { _ = try await service.transcribe([0], model: "a", key: TestProviderSecrets.value, allowed: { true }); XCTFail("must fail") }
        catch CloudTranscriptionError.http(let status, let message) { XCTAssertEqual(status, 415); XCTAssertEqual(message, "Unsupported audio format") }
        XCTAssertEqual(ProviderStub.requests(token: token).count, 2, "a format refusal is checked first, so it moves to WAV and keeps word timings")
        let count = try await database.queue.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM transcription_attempt WHERE ended_at IS NOT NULL") }
        XCTAssertEqual(count, 2)
        let (generic, _, other) = try fixture([(400, #"{"error":{"message":"Invalid model"}}"#)])
        do { _ = try await generic.transcribe([0], model: "a", key: TestProviderSecrets.value, allowed: { true }); XCTFail("must fail") }
        catch CloudTranscriptionError.http(let status, let message) { XCTAssertEqual(status, 400); XCTAssertEqual(message, "Invalid model") }
        XCTAssertEqual(ProviderStub.requests(token: other).count, 2)
    }
    func testFormatRetryRechecksPermissionAndRetainsFirstReceipt() async throws {
        let (service, database, token) = try fixture([(415, #"{"error":{"message":"Unsupported audio format"},"usage":{"cost":0.001}}"#)])
        let checks = Box(0)
        do {
            _ = try await service.transcribe([0], model: "a", key: TestProviderSecrets.value, allowed: { checks.value += 1; return checks.value == 1 })
            XCTFail("cancelled")
        } catch is CancellationError { }
        XCTAssertEqual(ProviderStub.requests(token: token).count, 1)
        let cost = try await database.queue.read { try Int64.fetchOne($0, sql: "SELECT cost_microusd FROM transcription_attempt") }
        XCTAssertEqual(cost, 1000)
    }
    func testVerboseWordFailureRetriesWithoutFieldsAndCachesPerModel() async throws {
        let (service, database, token) = try fixture([
            (400, #"{"error":{"message":"response_format verbose_json is not supported"},"usage":{"cost":0.001}}"#),
            (200, #"{"text":"fallback","usage":{"cost":0.002}}"#),
            (200, #"{"text":"cached"}"#)])
        let first = try await service.transcribe([0], model: "a", key: TestProviderSecrets.value, allowed: { true })
        XCTAssertEqual(first, "fallback")
        let second = try await service.transcribe([0], model: "a", key: TestProviderSecrets.value, allowed: { true })
        XCTAssertEqual(second, "cached")
        let bodies = try ProviderStub.requests(token: token).map(body)
        XCTAssertEqual(bodies[0]["response_format"] as? String, "verbose_json")
        XCTAssertEqual(bodies[0]["timestamp_granularities"] as? [String], ["word"])
        XCTAssertNil(bodies[1]["response_format"]); XCTAssertNil(bodies[1]["timestamp_granularities"])
        XCTAssertNil(bodies[2]["response_format"]); XCTAssertNil(bodies[2]["timestamp_granularities"])
        let receipts = try await database.queue.read { try Row.fetchAll($0, sql: "SELECT outcome FROM transcription_attempt ORDER BY id") }
        XCTAssertEqual(receipts.map { $0["outcome"] as String }, ["error", "ok", "ok"])
    }
    func testCatalogPricesOnlyTranscriptionModelsAndSkipsMissingPrice() async throws {
        let (service, _, _) = try fixture([(200, #"{"data":[{"id":"grok","name":"Grok STT","architecture":{"input_modalities":["audio"],"output_modalities":["transcription"]},"pricing":{"prompt":"0.0000277777777778"}},{"id":"no-price","architecture":{"input_modalities":["audio"],"output_modalities":["transcription"]}},{"id":"chat","architecture":{"input_modalities":["audio","text"],"output_modalities":["text"]},"pricing":{"prompt":"1"}},{"id":"tts","architecture":{"input_modalities":["text"],"output_modalities":["audio"]}}]}"#)])
        let models = try await service.models(key: TestProviderSecrets.value)
        XCTAssertEqual(Set(models.map(\.id)), ["grok", "no-price"])
        XCTAssertEqual(models.first { $0.id == "grok" }?.hourlyPrice, "$0.10 / hour")
        XCTAssertNil(models.first { $0.id == "no-price" }?.hourlyPrice)
    }
    @MainActor func testFreshAndNoExplicitChoiceUseGrokWhileExplicitPreferencesSurvive() throws {
        let defaults = try AccountSettings(database: RecapDatabase(path: ":memory:"))
        defaults.set(ParakeetModel.ultra.rawValue, forKey: "transcriber.phoneModel")
        let keys = FakeProviderKeys()
        try keys.save(TestProviderSecrets.value, for: .openrouter)
        let settings = TranscriberSettings(defaults: defaults, keys: keys)
        XCTAssertEqual(settings.choice, .cloud)
        XCTAssertEqual(settings.model, "x-ai/grok-stt-2.0")
        XCTAssertEqual(settings.phoneModel, .ultra)
        for choice in TranscriberSettings.Choice.allCases {
            defaults.set(choice.rawValue, forKey: "transcriber.choice")
            defaults.set("explicit/model", forKey: "transcriber.model")
            let restored = TranscriberSettings(defaults: defaults)
            XCTAssertEqual(restored.choice, choice)
            XCTAssertEqual(restored.model, "explicit/model")
        }
    }
    @MainActor func testCloudFallbackCanUseCachedParakeetWithoutChangingChoice() async throws {
        let settings = TranscriberSettings(defaults: try AccountSettings(database: RecapDatabase(path: ":memory:")))
        settings.configureDownloads(cached: { $0 == .standard }, fetch: { _ in XCTFail("must not download") }, remove: { _ in })
        settings.choice = .cloud
        try await settings.ensureDownloaded(.standard, wifi: false, allowCloudFallback: true)
        XCTAssertEqual(settings.choice, .cloud)
        do { try await settings.ensureDownloaded(.ultra, wifi: false, allowCloudFallback: true); XCTFail("must reject another model") } catch is CancellationError { }
    }
    func testProviderHintsFollowBatchWallClockAndCheckpointRoundTrip() throws {
        let hint = TimedTranscript.ProviderSpeakerHint(startUnixMilliseconds: 20, endUnixMilliseconds: 40,
            text: "there", speaker: "1", source: "words")
        let piece = TimedTranscript(startUnixMilliseconds: 0, endUnixMilliseconds: 40, text: "Hello there",
            engine: "cloud", isFinal: true, providerSpeakerHints: [hint])
        let frames = [DecodedAudioFrame(samples: Array(repeating: 0, count: 320), wallMilliseconds: 100000, consumedFrames: 1),
                      DecodedAudioFrame(samples: Array(repeating: 0, count: 320), wallMilliseconds: 100080, consumedFrames: 2)]
        let mapped = try SegmentBatcher.map([piece], frames: frames, forgotten: [])
        XCTAssertEqual(mapped.first?.providerSpeakerHints?.first?.startUnixMilliseconds, 100080)
        XCTAssertEqual(mapped.first?.providerSpeakerHints?.first?.endUnixMilliseconds, 100100)
        let checkpoint = TranscriptionCheckpoint(frames: 2, through: 100100, pieces: mapped)
        let restored = try JSONDecoder().decode(TranscriptionCheckpoint.self, from: JSONEncoder().encode(checkpoint))
        XCTAssertEqual(restored.pieces, mapped)
    }
    func testProviderHintsTravelWithEngineAndPersistBesideTranscriptWithoutLocalSpeakerRows() async throws {
        let response = #"{"text":"Hello there","segments":[{"start":0,"end":0.02,"text":"Hello there","speaker":0}],"words":[{"start":0,"end":0.01,"word":"Hello","speaker":0},{"start":0.01,"end":0.02,"text":"there","speaker":1},{"start":-1,"end":0,"word":"bad","speaker":true}]}"#
        let (service, database, _) = try fixture([(200, response)])
        let engine = ParakeetEngine(transcribeDetailed: {
            try await service.transcribeDetailed($0, model: "a", key: TestProviderSecrets.value, allowed: { true })
        }, provenance: OpenRouterTranscriber.provenance(model: "a"))
        try await engine.ingest(.init(samples: Array(repeating: 0, count: 320), sampleRate: 16000, startUnixMilliseconds: 100000))
        try await engine.finish()
        var pieces: [TimedTranscript] = []
        for try await result in engine.results { pieces.append(result) }
        let hints = try XCTUnwrap(pieces.first?.providerSpeakerHints)
        XCTAssertEqual(hints.map(\.speaker), ["0", "0", "1"])
        XCTAssertEqual(hints.map(\.source), ["segments", "words", "words"])
        XCTAssertEqual(hints[2].startUnixMilliseconds, 100010)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let repository = try TranscriptRepository(database: database, root: directory, rewriteAfterCommit: false)
        try await database.queue.write { try $0.execute(sql: "INSERT INTO segment(id,start_time,audio_path) VALUES(1,100,'fixture.opuslog')") }
        try repository.commit(segment: 1, frameCount: 1, results: pieces, provenance: OpenRouterTranscriber.provenance(model: "a"))
        let restored = try repository.resolve(.init(segmentID: 1, start: 100000, end: 100020, quote: "Hello there"))
        XCTAssertEqual(restored.first?.providerSpeakerHints, hints)
        let local = try await database.queue.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM speaker_turn") }
        XCTAssertEqual(local, 0)
    }
}
