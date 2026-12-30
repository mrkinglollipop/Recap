import XCTest
import AVFoundation
import Darwin
import GRDB
@testable import Recap

final class BoundarySoundTests: XCTestCase {
    typealias Sound = BoundarySoundWindows
    private let pcm = Array(repeating: Int16(100), count: 96_000)

    func testSpeechOverMusicPreservesBothScores() {
        let sound = Sound { _ in .init(speech: 0.65, media: 0.7) }
        let result = sound.analyze(start: 100_000, samples: pcm, version: "1", coverageComplete: true)
        XCTAssertEqual(result.kind, .mixed)
        XCTAssertEqual(result.speech, 0.65)
        XCTAssertEqual(result.media, 0.7)
        XCTAssertEqual(result.start, 100_000)
        XCTAssertEqual(result.end, 106_000)
    }
    func testSongAndPodcastRemainSupportingEvidence() {
        // A song need not contain conversational speech; a podcast is speech-containing,
        // without claiming the speaker is present or is the owner.
        XCTAssertEqual(Sound { _ in .init(speech: 0.1, media: 0.9) }
            .analyze(start: 100_000, samples: pcm, version: "song", coverageComplete: true).kind, .music)
        XCTAssertEqual(Sound { _ in .init(speech: 0.9, media: 0.1) }
            .analyze(start: 100_000, samples: pcm, version: "podcast", coverageComplete: true).kind, .speech)
        XCTAssertEqual(Sound { _ in .init(speech: 0.1, media: 0.1) }
            .analyze(start: 100_000, samples: pcm, version: "quiet", coverageComplete: true).kind, .unknown)
    }
    func testUnknownCoverageNeverInvokesClassifier() {
        let sound = Sound { _ in XCTFail("Unknown PCM must not be classified"); return nil }
        XCTAssertEqual(sound.analyze(start: 100_000, samples: pcm, version: "1", coverageComplete: false).unknown, .coverage)
        XCTAssertEqual(sound.analyze(start: 100_000, samples: Array(pcm.dropLast()), version: "1", coverageComplete: true).unknown, .coverage)
        XCTAssertEqual(sound.analyze(start: 0, samples: pcm, version: "1", coverageComplete: true).unknown, .uncertain)
    }
    func testCacheInvalidatesForRevisionRewriteAndCoverage() {
        var calls = 0
        let sound = Sound { _ in calls += 1; return .init(speech: 0.8, media: 0) }
        _ = sound.analyze(start: 100_000, samples: pcm, version: "1", coverageComplete: true)
        _ = sound.analyze(start: 100_000, samples: pcm, version: "1", coverageComplete: true)
        XCTAssertEqual(calls, 1)
        _ = sound.analyze(start: 100_000, samples: pcm, version: "2", coverageComplete: true)
        var changed = pcm; changed[0] = 101
        _ = sound.analyze(start: 100_000, samples: changed, version: "2", coverageComplete: true)
        XCTAssertEqual(calls, 3)
        XCTAssertEqual(sound.analyze(start: 100_000, samples: changed, version: "2", coverageComplete: false).kind, .unknown)
        for index in 0...Sound.maximumCacheEntries {
            _ = sound.analyze(start: 200_000 + Int64(index * 6_000), samples: pcm, version: "1", coverageComplete: true)
        }
        _ = sound.analyze(start: 100_000, samples: pcm, version: "1", coverageComplete: true)
        XCTAssertEqual(calls, 69, "Oldest entries must be evicted")
    }
    func testClassifierFailureRetriesAndInvalidScoresStayUnknown() {
        var calls = 0
        let sound = Sound { _ in calls += 1; return calls == 1 ? nil : .init(speech: 0.8, media: 0.1) }
        XCTAssertEqual(sound.analyze(start: 100_000, samples: pcm, version: "1", coverageComplete: true).unknown, .classifier)
        XCTAssertEqual(sound.analyze(start: 100_000, samples: pcm, version: "1", coverageComplete: true).kind, .speech)
        XCTAssertEqual(Sound { _ in .init(speech: .nan, media: 0) }
            .analyze(start: 100_000, samples: pcm, version: "1", coverageComplete: true).unknown, .classifier)
    }
    func testCapturedPCMUsesRecordingTimeAndRejectsGapsCorruptionAndDeletion() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let capture = try CaptureStore(directory: root)
        // One complete window and one window with a missing real frame (PLC is not evidence).
        for index in 0..<600 where index != 400 {
            try capture.append(.init(arrivalUnixMilliseconds: 100_000 + UInt64(index * 20),
                                     packetID: UInt16(index), source: .live, opus: CaptureSilence.packet))
        }
        try capture.close()
        let url = try XCTUnwrap(capture.segmentURLs().first)
        let database = try RecapDatabase(path: ":memory:")
        try database.queue.write { try $0.execute(sql: "INSERT INTO segment(id,start_time,end_time,audio_path,uid) VALUES(1,100,112,?,'sound')", arguments: [url.lastPathComponent]) }
        var calls = 0
        let sound = Sound { _ in calls += 1; return .init(speech: 0.6, media: 0.6) }
        func read() throws -> [Sound.Window] { try database.queue.read { try sound.read($0, root: root, candidate: 160_000) } }
        let windows = try read()
        XCTAssertEqual(windows.count, 20)
        XCTAssertEqual(windows[0].start, 100_000)
        XCTAssertEqual(windows[0].kind, .mixed)
        XCTAssertEqual(windows[1].unknown, .coverage)
        XCTAssertEqual(windows[2].unknown, .coverage)
        _ = try read(); XCTAssertEqual(calls, 1)
        let unaligned = try database.queue.read { try sound.read($0, root: root, candidate: 160_003) }
        XCTAssertEqual(unaligned[0].start, 100_003)
        XCTAssertEqual(unaligned[0].kind, .mixed, "Trim packet edges at recording-time milliseconds")
        try database.queue.write { try $0.execute(sql: "INSERT INTO forgotten_range(segment_id,start_time,end_time) VALUES(1,100000,100020)") }
        XCTAssertEqual(try read()[0].kind, .unknown, "Masking changes invalidate cached evidence")
        try Data([0, 1, 2]).write(to: url)
        XCTAssertTrue(try read().allSatisfy { $0.unknown == .corrupt })
        try FileManager.default.removeItem(at: url)
        XCTAssertTrue(try read().allSatisfy { $0.kind == .unknown })
    }
    func testSegmentBudgetAndMissingPCM() throws {
        let database = try RecapDatabase(path: ":memory:")
        let root = FileManager.default.temporaryDirectory
        let sound = Sound { _ in XCTFail("No PCM"); return nil }
        XCTAssertTrue(try database.queue.read { try sound.read($0, root: root, candidate: 160_000) }.allSatisfy { $0.unknown == .coverage })
        try database.queue.write { db in
            for index in 1...5 { try db.execute(sql: "INSERT INTO segment(id,start_time,end_time,audio_path,uid) VALUES(?,100,220,?,?)", arguments: [index, "missing\(index)", "s\(index)"]) }
        }
        XCTAssertTrue(try database.queue.read { try sound.read($0, root: root, candidate: 160_000) }.allSatisfy { $0.unknown == .budget })
    }
    func testRealSoundAnalysisFixtureCPU() throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "asr3-known-script", withExtension: "wav"))
        let file = try AVAudioFile(forReading: url)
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
        XCTAssertEqual(output.frameLength, 96_000)
        let speech = (0..<96_000).map { Int16(max(-32768, min(32767, Double(output.floatChannelData![0][$0]) * 32768))) }
        let mixed = speech.enumerated().map { index, value in
            Int16(max(-32768, min(32767, Double(value) * 0.7 + 3000 * sin(2 * .pi * 440 * Double(index) / 16_000))))
        }
        func cpu() -> Double {
            var usage = rusage(); getrusage(RUSAGE_SELF, &usage)
            return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1_000_000
        }
        let sound = Sound()
        let beforeCPU = cpu(), beforeWall = Date()
        let result = sound.analyze(start: 100_000, samples: speech, version: "fixture", coverageComplete: true)
        let mix = sound.analyze(start: 106_000, samples: mixed, version: "fixture", coverageComplete: true)
        let elapsedCPU = cpu() - beforeCPU, elapsedWall = Date().timeIntervalSince(beforeWall)
        XCTAssertNotEqual(result.unknown, .classifier, "Real Apple classifier must run on the pinned simulator")
        XCTAssertEqual(result.kind, .speech, "Known speech fixture remains speech-containing")
        XCTAssertEqual(mix.kind, .mixed, "Real classifier must preserve both speech and media in the stress mix")
        let cachedCPU = cpu()
        XCTAssertEqual(sound.analyze(start: 100_000, samples: speech, version: "fixture", coverageComplete: true), result)
        print("BNDS4 CPU fixture=asr3-known-script first6s+tone-mix audio_seconds=12 cpu_seconds=\(elapsedCPU) wall_seconds=\(elapsedWall) cached_cpu_seconds=\(cpu() - cachedCPU) speech=\(String(describing: result.speech)) media=\(String(describing: result.media)) mixed_speech=\(String(describing: mix.speech)) mixed_media=\(String(describing: mix.media))")
    }
}
