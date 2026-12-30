import XCTest
import AVFoundation
import GRDB
@testable import Recap

final class SKP1Tests: XCTestCase {
    private let cloud = OpenRouterTranscriber.provenance(model: "fixture")
    private func noise(_ count: Int = 96_000) -> [Int16] {
        var state: UInt64 = 42
        return (0..<count).map { _ in
            state = state &* 6364136223846793005 &+ 1
            return Int16(Int((state >> 32) % 4001) - 2000)
        }
    }
    func testSilenceAndConfidentSteadyNoiseSkipButUncertaintySends() {
        XCTAssertNotNil(CloudSpeechCheck.reason(Array(repeating: 0, count: 96_000)))
        let steady = noise()
        XCTAssertNotNil(CloudSpeechCheck.reason(steady, classify: { _ in .init(speech: 0.001, media: 0) }))
        XCTAssertNil(CloudSpeechCheck.reason(steady, classify: { _ in nil }))
        let tone = (0..<96_000).map { Int16(2000 * sin(2 * .pi * 440 * Double($0) / 16_000)) }
        XCTAssertNil(CloudSpeechCheck.reason(tone, classify: { _ in .init(speech: 0, media: 0) }), "Low speech alone cannot skip non-noise audio")
        XCTAssertNil(CloudSpeechCheck.reason(steady, classify: { _ in .init(speech: 0, media: 0.3) }), "Media is uncertain")
        XCTAssertNil(CloudSpeechCheck.reason(steady, classify: { _ in .init(speech: 0.06, media: 0) }))
        XCTAssertNil(CloudSpeechCheck.reason(steady, classify: { _ in .init(speech: 0, media: 0.8) }))
        XCTAssertNil(CloudSpeechCheck.reason(steady, classify: { _ in .init(speech: .nan, media: 0) }))
    }
    func testEveryWindowAndTailMustBeConfident() {
        var calls = 0
        XCTAssertNil(CloudSpeechCheck.reason(noise(16_000 * 15 + 320), classify: { _ in
            calls += 1
            return .init(speech: calls == 5 ? 0.8 : 0, media: 0)
        }))
        XCTAssertEqual(calls, 5, "Final overlapping tail is checked")
    }
    private func speech() throws -> [Int16] {
        let file = try AVAudioFile(forReading: XCTUnwrap(Bundle(for: Self.self).url(forResource: "asr3-known-script", withExtension: "wav")))
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let converter = try XCTUnwrap(AVAudioConverter(from: file.processingFormat, to: format))
        let source = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: source)
        let output = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 96_000))
        var supplied = false, error: NSError?
        converter.convert(to: output, error: &error) { _, status in
            if supplied { status.pointee = .endOfStream; return nil }
            supplied = true; status.pointee = .haveData; return source
        }
        if let error { throw error }
        return (0..<Int(output.frameLength)).map { Int16(clamping: Int(Double(output.floatChannelData![0][$0]) * 32768)) }
    }
    func testRealClassifierSpeechFixturesFalseSkipRateIsZero() async throws {
        let voice = try speech()
        let quiet = voice.map { Int16(Double($0) * 0.015) }
        // A synthetic musical phrase: changing triads with a pulsed envelope under the voice.
        let mixed = voice.enumerated().map { i, x -> Int16 in
            let time = Double(i) / 16_000
            let base = [261.63, 349.23, 392.0][Int(time) % 3]
            let chord = [1.0, 1.25, 1.5].reduce(0.0) { $0 + sin(2 * .pi * base * $1 * time) }
            let envelope = 0.3 + 0.7 * pow(sin(.pi * time * 2), 2)
            return Int16(clamping: Int(Double(x) * 0.7 + 2000 * chord * envelope))
        }
        // First spoken word of the known-script fixture, in otherwise digital silence.
        let word = Array(voice.prefix(8_000))
        let oneWord = Array(repeating: Int16(0), count: 32_000) + word + Array(repeating: Int16(0), count: 56_000)
        let midChunk = Array(repeating: Int16(0), count: 48_000) + Array(voice.prefix(48_000))
        let fixtures = [voice, quiet, mixed, oneWord, midChunk]
        var falseSkips = 0
        for samples in fixtures {
            XCTAssertGreaterThan(samples.map { abs(Int($0)) }.max() ?? 0, 1)
            let calls = CTX1Calls()
            let frames: [DecodedAudioFrame] = stride(from: 0, to: samples.count, by: 320).map { offset in
                .init(samples: Array(samples[offset..<min(offset + 320, samples.count)]),
                      wallMilliseconds: 100_000 + UInt64(offset / 16), consumedFrames: offset / 320 + 1)
            }
            let result = try await TranscriptionAudio.transcribe(frames, forgotten: [], compare: false) {
                ParakeetEngine(transcribeDetailed: { _ in calls.cloud += 1; return CloudTranscript(text: "speech") },
                               provenance: self.cloud, speechCheck: { CloudSpeechCheck.reason($0) })
            }
            if calls.cloud == 0 { falseSkips += 1 }
            XCTAssertNil((result.engine as? CloudSpeechChecking)?.checkedNoSpeech)
        }
        XCTAssertEqual(falseSkips, 0)
        // Exercise real inference even when the acoustic veto above can send immediately.
        let real = try XCTUnwrap(ConversationLearningAudio.soundScores(voice))
        XCTAssertGreaterThan(real.speech, 0.25)
        let steady = noise()
        let scores = try XCTUnwrap(ConversationLearningAudio.soundScores(steady))
        XCTAssertNotNil(CloudSpeechCheck.reason(steady), "Real steady broadband noise must skip")
        print("SKP1 fixtures speech=\(fixtures.count) false_skips=\(falseSkips) rate=\(Double(falseSkips)/Double(fixtures.count)) real_noise_scores=\(scores) real_noise_skip=\(String(describing: CloudSpeechCheck.reason(steady)))")
    }
    func testCloudSkipsAreDurableCompleteAndExplicitReplaySends() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("skp1-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try CaptureStore(directory: root)
        for i in 0..<100 { try store.append(.init(arrivalUnixMilliseconds: 100_000 + UInt64(i * 20), packetID: UInt16(i), source: .live, opus: CaptureSilence.packet)) }
        try store.close()
        let r = try TranscriptRepository(database: RecapDatabase(path: ":memory:"), root: root, rewriteAfterCommit: false)
        let url = try XCTUnwrap(store.segmentURLs().first)
        try r.register(url: url)
        let original = try Data(contentsOf: url)
        let calls = CTX1Calls()
        let provenance = cloud
        func engine() -> ParakeetEngine {
            ParakeetEngine(transcribeDetailed: { _ in calls.cloud += 1; return CloudTranscript(text: "Replayed") }, provenance: provenance,
                           speechCheck: { CloudSpeechCheck.reason($0) })
        }
        let draft = DraftTranscriber(database: r.database, engines: .init(route: { _ in CTX1Tests.route(.cloud) }, cloud: { _ in engine() }, parakeet: { nil }, apple: { XCTFail("Skipped Cloud must not fall back"); return engine() }))
        try await TranscriptionCoordinator(repository: r, draft: draft) { engine() }.catchUp()
        XCTAssertEqual(calls.cloud, 0)
        XCTAssertEqual(try Data(contentsOf: url), original, "Skipped audio stays local and intact")
        let checks = try await r.database.queue.read { try String.fetchAll($0, sql: "SELECT detail FROM connection_event WHERE kind='transcription_no_speech'") }
        XCTAssertEqual(checks.count, 1)
        XCTAssertTrue(checks[0].contains("checked=no_speech reason=silence"))
        let progress = try await TranscriptionProgressReader().read(repository: r, work: [:])
        XCTAssertEqual(progress.first?.progress.fraction, 1)
        XCTAssertEqual(progress.first?.pending, false)
        let pending = try r.hasPendingAudio(); XCTAssertFalse(pending)
        let queue = TranscriptionUpgradeQueue(repository: r, settle: nil, brief: nil) {
            .init(provenance: provenance, maxChunkSeconds: 30, makeEngines: { _ in { engine() } })
        }
        try await queue.catchUp()
        XCTAssertEqual(calls.cloud, 0, "Ordinary catch-up does not resend checked audio")
        try await queue.enqueueOldConversations(segmentIDs: [1])
        try await queue.catchUp()
        XCTAssertEqual(calls.cloud, 1, "Explicit transcribe again bypasses the check")
        let text = try await r.database.queue.read { try String.fetchAll($0, sql: "SELECT text FROM transcript_chunk") }
        XCTAssertEqual(text, ["Replayed"])
    }
    func testOffAndLocalModesSendEveryChunkWithoutScreening() async throws {
        for provenance in [cloud, .apple, .parakeet] {
            let calls = CTX1Calls()
            let engine = ParakeetEngine(transcribeDetailed: { _ in calls.cloud += 1; return CloudTranscript(text: "words") }, provenance: provenance,
                                       speechCheck: provenance == cloud ? nil : { _ in XCTFail("Local mode must not classify"); return "no speech" })
            engine.prepareSpeechCheck(raw: Array(repeating: 0, count: 320), forceSend: false)
            try await engine.ingest(.init(samples: Array(repeating: 0, count: 320), sampleRate: 16_000, startUnixMilliseconds: 0))
            try await engine.finish()
            XCTAssertEqual(calls.cloud, 1)
            XCTAssertNil(engine.checkedNoSpeech)
        }
    }
    @MainActor func testSpeechCheckDoesNotInheritTheSettingsMainActor() async throws {
        let engine = ParakeetEngine(transcribeDetailed: { _ in CloudTranscript(text: "speech") }, provenance: cloud,
                                   speechCheck: { _ in
            XCTAssertFalse(Thread.isMainThread, "SoundAnalysis must not block the settings/UI actor")
            return nil
        })
        engine.prepareSpeechCheck(raw: Array(repeating: 0, count: 320), forceSend: false)
        try await engine.ingest(.init(samples: Array(repeating: 0, count: 320), sampleRate: 16_000, startUnixMilliseconds: 0))
        try await engine.finish()
    }
    @MainActor func testToggleDefaultsOnAndPersistsOff() throws {
        let defaults = try AccountSettings(database: RecapDatabase(path: ":memory:"))
        let settings = TranscriberSettings(defaults: defaults, keys: FakeProviderKeys())
        XCTAssertTrue(settings.skipSilence)
        settings.skipSilence = false
        XCTAssertFalse(TranscriberSettings(defaults: defaults, keys: FakeProviderKeys()).skipSilence)
    }
}
