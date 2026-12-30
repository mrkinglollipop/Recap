import XCTest
import opus
@testable import Recap

private final class AudioProbeEngine: STTEngine {
    let results: AsyncThrowingStream<TimedTranscript, Error>
    let continuation: AsyncThrowingStream<TimedTranscript, Error>.Continuation
    var samples: [Int16] = []
    let text: String
    init(_ text: String = "probe") {
        self.text = text
        let pair = AsyncThrowingStream<TimedTranscript, Error>.makeStream()
        results = pair.stream; continuation = pair.continuation
    }
    func ingest(_ pcm: PCMChunk) async throws { samples += pcm.samples }
    func finish() async throws {
        continuation.yield(.init(startUnixMilliseconds: 0, endUnixMilliseconds: UInt64(samples.count / 16),
                                 text: text, engine: "probe", isFinal: true))
        continuation.finish()
    }
}

final class TranscriptionAudioTests: XCTestCase {
    private func tone(_ hz: Double = 300, amplitude: Double = 0.1, seconds: Int = 1) -> [Int16] {
        (0..<16_000 * seconds).map { Int16((sin(2 * .pi * hz * Double($0) / 16_000) * amplitude * 32767).rounded()) }
    }
    /// Match the pendant's CELT low-delay mode, not the outside-import VOIP encoder.
    private func packets(_ input: [Int16]) throws -> [Data] {
        var error: Int32 = 0
        let encoder = try XCTUnwrap(opus_encoder_create(16_000, 1, OPUS_APPLICATION_RESTRICTED_LOWDELAY, &error))
        defer { opus_encoder_destroy(encoder) }
        XCTAssertEqual(error, OPUS_OK)
        return try stride(from: 0, to: input.count, by: 320).map { offset in
            let frame = Array(input[offset..<offset + 320])
            var packet = [UInt8](repeating: 0, count: 1275)
            let count = frame.withUnsafeBufferPointer { opus_encode(encoder, $0.baseAddress!, 320, &packet, 1275) }
            guard count > 0 else { throw OpusDecodeError.codec(count) }
            return Data(packet.prefix(Int(count)))
        }
    }
    private func rms(_ samples: [Double]) -> Double { sqrt(samples.reduce(0) { $0 + $1 * $1 } / Double(samples.count)) }
    private func level(_ samples: [Int16]) -> Double { 20 * log10(rms(samples.map { Double($0) / 32768 })) }
    private func frames(_ samples: [Int16], pendant: Bool = true) -> [DecodedAudioFrame] {
        stride(from: 0, to: samples.count, by: 320).map {
            DecodedAudioFrame(samples: Array(samples[$0..<min($0 + 320, samples.count)]),
                              wallMilliseconds: UInt64(100_000 + $0 / 16), consumedFrames: $0 / 320 + 1, isPendantAudio: pendant)
        }
    }
    func testHighPassRejectsHumAndKeepsSpeechBand() {
        // Skip startup transient; test the filter before normalization, which
        // deliberately restores a lone low-frequency tone's overall RMS.
        let hum = rms(Array(TranscriptionAudio.highPass(tone(50)).dropFirst(1600)))
        let speech = rms(Array(TranscriptionAudio.highPass(tone(300)).dropFirst(1600)))
        let reference = rms(tone().map { Double($0) / 32768 })
        XCTAssertLessThan(20 * log10(hum / reference), -16)
        XCTAssertEqual(20 * log10(speech / reference), 0, accuracy: 0.1)
        let mixed = zip(tone(50), tone(300)).map { $0 + $1 }
        let clean = TranscriptionAudio.process(mixed)
        func magnitude(_ hz: Double) -> Double {
            let data = Array(clean.dropFirst(1600))
            var real = 0.0, imaginary = 0.0
            for (i, value) in data.enumerated() {
                let phase = 2 * .pi * hz * Double(i) / 16_000
                real += Double(value) * cos(phase); imaginary += Double(value) * sin(phase)
            }
            return hypot(real, imaginary)
        }
        XCTAssertLessThan(magnitude(50) / magnitude(300), 0.16)
    }
    func testQuietAndLoudChunksReachTargetWithoutGainHistory() {
        let quiet = tone(amplitude: 0.01), loud = tone(amplitude: 0.8)
        let first = TranscriptionAudio.process(quiet)
        let second = TranscriptionAudio.process(loud)
        XCTAssertEqual(level(first), -20, accuracy: 0.02)
        XCTAssertEqual(level(second), -20, accuracy: 0.02)
        XCTAssertEqual(level(first), level(second), accuracy: 0.02)
        XCTAssertEqual(TranscriptionAudio.process(quiet), first)
        XCTAssertEqual(TranscriptionAudio.process([]), [])
        XCTAssertTrue(TranscriptionAudio.process(Array(repeating: 0, count: 16000)).allSatisfy { $0 == 0 })
    }
    func testPeakLimiterHandlesHighCrestFactorAndFullScale() {
        var input = tone(amplitude: 0.002, seconds: 2)
        input[8000] = .max; input[8001] = .min
        let output = TranscriptionAudio.process(input)
        XCTAssertEqual(output.count, input.count)
        XCTAssertLessThanOrEqual(output.map { abs(Int($0)) }.max()!, 29205)
        XCTAssertGreaterThan(output.map { abs(Int($0)) }.max()!, 29000, "the limiter should use the available headroom")
        // The one loud frame is left out of the gain: the tone gets the full +30 dB, not about +1 dB.
        XCTAssertEqual(level(Array(output[..<7000])), level(Array(input[..<7000])) + 30, accuracy: 0.1)
        let fullScale = TranscriptionAudio.process((0..<16000).map { $0 % 2 == 0 ? Int16.max : Int16.min })
        XCTAssertLessThanOrEqual(fullScale.map { abs(Int($0)) }.max()!, 29205)
    }
    func testGainStopsAt30DB() {
        let input = tone(amplitude: 0.0005)
        XCTAssertEqual(level(TranscriptionAudio.process(input)), level(input) + 30, accuracy: 0.1)
    }
    func testOneLoudSoundDoesNotHoldQuietSpeechDown() {
        // 30 s of quiet tone with a 100 ms near-full-scale clap: the old -1 dBFS peak cap allowed about +1 dB.
        var input = tone(amplitude: 0.005, seconds: 30)
        for index in 0..<1600 { input[15 * 16_000 + index] = index % 2 == 0 ? 32_400 : -32_400 }
        let output = TranscriptionAudio.process(input)
        XCTAssertEqual(level(Array(output[..<(14 * 16_000)])), TranscriptionAudio.targetDBFS, accuracy: 0.5)
        XCTAssertLessThanOrEqual(output.map { abs(Int($0)) }.max()!, 29205)
    }
    func testLevelLeavesOutTheLoudestOnePercentOfFrames() {
        var input = [Double](repeating: 0.01, count: 500 * 320)
        for index in 0..<(5 * 320) { input[index] = 0.5 }
        let measured = TranscriptionAudio.level(input)
        XCTAssertEqual(measured.rms, 0.01, accuracy: 1e-9)
        XCTAssertEqual(measured.peak, 0.01, accuracy: 1e-9)
        XCTAssertEqual(TranscriptionAudio.level(Array(input[..<(99 * 320)])).peak, 0.5, accuracy: 1e-9, "under 100 frames none are left out")
    }
    func testLimiterIsLinearToTheKneeAndNeverPassesTheCeiling() {
        let knee = pow(10, TranscriptionAudio.kneeDBFS / 20), ceiling = pow(10, TranscriptionAudio.ceilingDBFS / 20)
        for value in [0.1, -0.3, knee] { XCTAssertEqual(TranscriptionAudio.limit(value), value) }
        let curve = [knee, 0.7, 2.0, 100.0].map { abs(TranscriptionAudio.limit($0)) }
        XCTAssertTrue(curve.allSatisfy { $0 <= ceiling })
        XCTAssertEqual(curve, curve.sorted())
        XCTAssertEqual(TranscriptionAudio.limit(-2.0), -TranscriptionAudio.limit(2.0))
    }
    func testOutsideImportsAreUnchangedAndForgottenFramesStayZero() {
        let input = tone()
        XCTAssertEqual(TranscriptionAudio.samples(frames(input, pendant: false), forgotten: []), input)
        let forgotten = [ForgottenRange(start: 100_020, end: 100_040)]
        let clean = TranscriptionAudio.samples(frames(input), forgotten: forgotten)
        XCTAssertTrue(clean[320..<640].allSatisfy { $0 == 0 })
        XCTAssertEqual(clean.count, input.count)
    }
    func testMissingPacketUsesNonSilentDecoderPLCAndRetainsStoredAudio() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let writer = try CaptureStore(directory: root)
        let source = try packets(tone(amplitude: 0.3))
        for index in 0..<50 {
            let packet = source[index]
            if index != 25 {
                try writer.append(.init(arrivalUnixMilliseconds: UInt64(100_000 + index * 20),
                                        packetID: UInt16(index), source: .live, opus: packet))
            }
        }
        try writer.close()
        let url = try XCTUnwrap(writer.segmentURLs().first), before = try Data(contentsOf: url)
        let reader = try SegmentAudioReader(url: url)
        var decoded: [DecodedAudioFrame] = []
        while let group = try reader.nextGroup() { decoded += group }
        XCTAssertEqual(decoded.count, 50)
        XCTAssertEqual(decoded[25].wallMilliseconds, 100_500)
        XCTAssertEqual(decoded[25].consumedFrames, 25)
        XCTAssertGreaterThan(rms(decoded[25].samples.map(Double.init)), 100, "a warm decoder must conceal loss, not insert silence")
        _ = TranscriptionAudio.samples(decoded, forgotten: [])
        XCTAssertEqual(try Data(contentsOf: url), before)
    }
    /// TX-2: a pass that resumes after a cursor keeps exactly the frames a full read would keep (same frame
    /// counts, wall times and loss concealment), but decodes only a warm-up before the cursor, not the whole prefix.
    func testResumedReaderKeepsTheSameFramesAndDecodesOnlyTheWarmUp() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let writer = try CaptureStore(directory: root)
        let source = try packets(tone(amplitude: 0.3, seconds: 6))
        for index in 0..<source.count where index != 260 {
            try writer.append(.init(arrivalUnixMilliseconds: UInt64(100_000 + index * 20), packetID: UInt16(index), source: .live, opus: source[index]))
        }
        try writer.close()
        let url = try XCTUnwrap(writer.segmentURLs().first)
        let cursor = 200
        func kept(_ reader: SegmentAudioReader) throws -> [DecodedAudioFrame] {
            var frames: [DecodedAudioFrame] = []
            while let group = try reader.nextGroup() {
                guard let last = group.last, last.consumedFrames > cursor else { continue }
                frames += group
            }
            return frames
        }
        var fullDecodes = 0, resumedDecodes = 0
        let full = try SegmentAudioReader(url: url, onDecode: { fullDecodes += 1 })
        let resumed = try SegmentAudioReader(url: url, resumingAfterFrame: cursor, onDecode: { resumedDecodes += 1 })
        let expected = try kept(full), actual = try kept(resumed)
        XCTAssertEqual(actual.map(\.consumedFrames), expected.map(\.consumedFrames))
        XCTAssertEqual(actual.map(\.wallMilliseconds), expected.map(\.wallMilliseconds))
        XCTAssertEqual(actual.first?.consumedFrames, cursor + 1)
        XCTAssertEqual(resumed.completeByteCount, full.completeByteCount)
        let concealed = try XCTUnwrap(actual.first { $0.wallMilliseconds == 100_000 + 260 * 20 })
        XCTAssertGreaterThan(rms(concealed.samples.map(Double.init)), 100, "the warm-up must leave the decoder warm for concealment")
        XCTAssertEqual(fullDecodes, source.count)
        XCTAssertEqual(resumedDecodes, source.count - cursor + SegmentAudioReader.resumeWarmupFrames + 1, "the warm-up, every later stored frame and one concealed frame")
    }
    /// Older ring files can hold a record's stale tail as if it were a frame (Omi 3.0.21). The fixture uses genuine
    /// packets followed by the size byte of a packet that does not fit, leaving stale bytes to the exact record end.
    func testStoredRingBoundaryMarkerIsCountedNotDecoded() throws {
        let fixture = try Data(contentsOf: XCTUnwrap(Bundle(for: Self.self).url(forResource: "known-speech", withExtension: "frames")))
        var packets: [Data] = [], offset = 0
        while offset < fixture.count {
            let size = Int(try fixture.integer(at: offset, as: UInt16.self))
            packets.append(fixture.subdata(in: (offset + 2)..<(offset + 2 + size))); offset += 2 + size
        }
        var first: [Data] = [], second: [Data] = [], stale = Data()
        for start in packets.indices {
            var used = 0, next = start
            while next < packets.count, used + 1 + packets[next].count <= RingRecord.payloadBytes - 1 { used += 1 + packets[next].count; next += 1 }
            let need = RingRecord.payloadBytes - 1 - used
            guard let follow = packets.indices.first(where: { $0 >= next && packets[$0].count == need }), follow + 3 <= packets.count else { continue }
            first = Array(packets[start..<next]); second = Array(packets[follow..<(follow + 3)])
            stale = Data([0xb4]) + Data((1..<need).map { UInt8(truncatingIfNeeded: $0) })
            break
        }
        XCTAssertFalse(first.isEmpty, "the fixture has a packet that exactly fills a record")
        // The record as the pendant sent it: the parser now keeps only its real packets.
        var record = Data(); record.appendInteger(UInt32(1_795_444_292), bigEndian: true)
        for packet in first + [stale] { record.append(UInt8(packet.count)); record.append(packet) }
        XCTAssertEqual(record.count, RingRecord.size)
        XCTAssertEqual(try RingRecord(record).frames, first)
        // The file as the old parser stored it: one record's frames share its sequence as packet ID.
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let writer = try CaptureStore(directory: root.appendingPathComponent("audio/ring"))
        let stored = (first + [stale]).map { (UInt16(300), $0) } + second.map { (UInt16(301), $0) }
        for (index, item) in stored.enumerated() {
            try writer.append(CapturedFrame(arrivalUnixMilliseconds: 1_795_444_292_000 + UInt64(index * 20), packetID: item.0,
                                            streamID: 9, source: .ring, opus: item.1))
        }
        try writer.close()
        var reported = false
        let reader = try SegmentAudioReader(url: XCTUnwrap(writer.segmentURLs().first), onUndecodable: { reported = true })
        var decoded: [DecodedAudioFrame] = []
        while let group = try reader.nextGroup() { decoded += group }
        XCTAssertFalse(reported, "a stored boundary marker is never decoded, so nothing is concealed")
        XCTAssertEqual(decoded.count, first.count + second.count)
        // Counted in place, so a frame cursor saved before the fix still names the same audio.
        XCTAssertEqual(decoded[first.count].consumedFrames, first.count + 2)
        XCTAssertEqual(decoded.last?.consumedFrames, stored.count)
    }
    func testReaderRecognizesOutsideImportAndRingPendant() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        for (directory, expected) in [(root.appendingPathComponent("audio/external/import-id"), false),
                                      (root.appendingPathComponent("audio/ring"), true)] {
            let writer = try CaptureStore(directory: directory)
            try writer.append(.init(arrivalUnixMilliseconds: 100_000, packetID: 0, source: .ring, opus: CaptureSilence.packet))
            try writer.close()
            let reader = try SegmentAudioReader(url: XCTUnwrap(writer.segmentURLs().first))
            XCTAssertEqual(try reader.next()?.isPendantAudio, expected)
        }
    }
    func testABRunsSeparateEnginesWithSameTimingAndLogsPairedText() async throws {
        let input = tone(amplitude: 0.01)
        var engines: [AudioProbeEngine] = [], log: [String] = []
        let output = try await TranscriptionAudio.transcribe(frames(input), forgotten: [], compare: true, log: { log.append($0) }) {
            let engine = AudioProbeEngine(engines.isEmpty ? "clean transcript" : "raw transcript")
            engines.append(engine); return engine
        }
        XCTAssertEqual(engines.count, 2)
        XCTAssertEqual(engines[0].samples, TranscriptionAudio.process(input))
        XCTAssertEqual(engines[1].samples, input)
        XCTAssertEqual(output.results.map(\.text), ["clean transcript"])
        XCTAssertEqual(log.count, 1)
        XCTAssertTrue(log[0].contains("\"raw\":[\"raw transcript\"]"))
        XCTAssertTrue(log[0].contains("\"preprocessed\":[\"clean transcript\"]"))
    }
    func testBatcherUsesPreprocessingAndOutsideImportBypass() async throws {
        for pendant in [true, false] {
            let input = tone(amplitude: 0.01), engine = AudioProbeEngine()
            _ = try await SegmentBatcher.transcribe(frames(input, pendant: pendant), makeEngine: { engine }, forgotten: [])
            XCTAssertEqual(engine.samples, pendant ? TranscriptionAudio.process(input) : input)
        }
    }
    func testSimulatorCostPerMinute() throws {
        let packets = try packets(tone(amplitude: 0.1))
        var times: [Double] = []
        for _ in 0..<3 {
            let start = ProcessInfo.processInfo.systemUptime
            let decoder = try OpusDecoder()
            var samples: [Int16] = []; samples.reserveCapacity(60 * 16000)
            for frame in 0..<3000 { samples += try decoder.decode(frame % 100 == 99 ? nil : packets[frame % 50]) }
            let output = TranscriptionAudio.process(samples)
            times.append((ProcessInfo.processInfo.systemUptime - start) * 1000)
            XCTAssertEqual(output.count, 60 * 16000)
        }
        print("AUD1_BENCH decode+PLC+highpass+normalize ms/min: \(times); median=\(times.sorted()[1]); 16kHz mono, 1% PLC, Debug simulator")
    }
}
