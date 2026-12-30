import XCTest
import AVFoundation
import CoreVideo
@testable import Recap

@_silgen_name("recap_import_footprint") private func importFootprint() -> UInt64

/// What IM-E left of IM2: compressed sources, the AVAssetReader fallback, truncation, the 3 h run, encoder read-back and the bench.
extension ImportFixture {
    /// An AAC `.m4a`: the same tone as `source`, written through an `AVAudioFile` with AAC settings.
    func compressedSource(seconds: Double, rate: Double = 48_000, channels: AVAudioChannelCount = 1, name: String = "source.m4a",
                          frequency: Double = 440, rightOnly: Bool = false) throws -> URL {
        let url = base.appendingPathComponent(name)
        let file = try AVAudioFile(forWriting: url, settings: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: rate,
                                                              AVNumberOfChannelsKey: Int(channels), AVEncoderBitRateKey: channels == 1 ? 64_000 : 128_000])
        let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(rate))!
        var offset = 0, remaining = Int((seconds * rate).rounded())
        while remaining > 0 {
            let n = min(remaining, Int(buffer.frameCapacity)); buffer.frameLength = AVAudioFrameCount(n)
            for channel in 0..<Int(channels) { for i in 0..<n {
                buffer.floatChannelData![channel][i] = rightOnly && channel == 0 ? 0 : Float(sin(2 * .pi * frequency * Double(offset + i) / rate) * 0.3)
            } }
            try file.write(from: buffer); remaining -= n; offset += n
        }
        return url
    }
    /// Passthrough `.mov` that holds each source as its own audio track.
    func movieWithTracks(_ sources: [URL], seconds: Double, name: String) async throws -> URL {
        let composition = AVMutableComposition()
        for source in sources {
            let asset = AVURLAsset(url: source), track = try await asset.loadTracks(withMediaType: .audio)[0]
            try composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)!
                .insertTimeRange(CMTimeRange(start: .zero, duration: CMTime(seconds: seconds, preferredTimescale: 16000)), of: track, at: .zero)
        }
        let url = base.appendingPathComponent(name), export = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough)!
        try await export.export(to: url, as: .mov)
        return url
    }
    /// A few H.264 frames and no audio input.
    func videoOnlyMovie(name: String = "video-only.mov") async throws -> URL {
        let url = base.appendingPathComponent(name), width = 320, height = 240
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height])
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? OutsideImportError.unreadable }
        writer.startSession(atSourceTime: .zero)
        for i in 0..<10 {
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(5)) }
            var buffer: CVPixelBuffer?
            CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &buffer)
            guard let buffer else { throw OutsideImportError.unreadable }
            CVPixelBufferLockBaseAddress(buffer, [])
            memset(CVPixelBufferGetBaseAddress(buffer)!, Int32(20 * i), CVPixelBufferGetBytesPerRow(buffer) * height)
            CVPixelBufferUnlockBaseAddress(buffer, [])
            guard adaptor.append(buffer, withPresentationTime: CMTime(value: Int64(i), timescale: 10)) else { throw writer.error ?? OutsideImportError.unreadable }
        }
        input.markAsFinished(); await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? OutsideImportError.unreadable }
        return url
    }
    /// `convert`, with the reader path chosen.
    func convertVia(_ url: URL, preferFile: Bool, start: Int64 = 1_000_000, progress: @escaping (Int64) -> Void = { _ in }) throws -> OutsideAudioConverter.Output {
        try OutsideAudioConverter.convert(directory: temporary.appendingPathComponent(UUID().uuidString), start: start, control: ImportControl(), streamID: 42,
                                          thermal: { .nominal }, pause: {}, progress: progress) { consume in try OutsideAudioReader.stream(url: url, preferFile: preferFile, consume: consume) }
    }
    func decodedPCM(_ output: OutsideAudioConverter.Output) throws -> [Int16] {
        let decoder = try OpusDecoder()
        return try packets(output.files).flatMap { try decoder.decode($0.opus) }
    }
}

final class AudioConverterTests: XCTestCase {
    private enum Injected: Error { case decoderFailed }

    /// Seeded noise and tones that are a pure function of the sample index, so a test can regenerate any frame.
    private static func mixIndex(_ index: Int) -> UInt64 {
        var z = UInt64(truncatingIfNeeded: index) &+ 0x9E37_79B9_7F4A_7C15
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9; z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    private static func pcm(at index: Int) -> Int16 {
        let t = Double(index) / 16_000
        let envelope = max(0, sin(2 * .pi * 3.7 * t)), voice = sin(2 * .pi * (120 + 25 * sin(2 * .pi * 0.4 * t)) * t) + 0.5 * sin(2 * .pi * 340 * t)
        let noise = Double(mixIndex(index) % 3001) - 1500
        return Int16(clamping: Int(7000 * envelope * voice + noise))
    }
    private static func frame(_ number: Int) -> [Int16] { (number * 320..<number * 320 + 320).map(pcm(at:)) }
    private static func block(second: Int) -> [Int16] { (second * 16_000..<(second + 1) * 16_000).map(pcm(at:)) }

    /// The T11 tone-energy method.
    private static func energy(_ pcm: [Int16], _ hz: Double) -> Double {
        let samples = Array(pcm.dropFirst(1000).prefix(16000))
        let re = samples.enumerated().reduce(0.0) { $0 + Double($1.element) * cos(2 * .pi * hz * Double($1.offset) / 16000) }
        let im = samples.enumerated().reduce(0.0) { $0 + Double($1.element) * sin(2 * .pi * hz * Double($1.offset) / 16000) }
        return hypot(re, im) / Double(samples.count)
    }
    private func probedFrames(_ f: ImportFixture, _ url: URL) throws -> Double { try OutsideAudioReader.probe(f.session(url)).duration * 50 }

    // MARK: Encoding

    func testAACPacketsAreSingleTwentyMillisecondFramesWithinTheLimit() throws {
        let f = try ImportFixture(), decoder = try OpusDecoder()
        for (rate, channels, right) in [(44_100.0, 1, false), (48_000, 1, false), (48_000, 2, true)] as [(Double, AVAudioChannelCount, Bool)] {
            let output = try f.convert(f.compressedSource(seconds: 3, rate: rate, channels: channels, name: "\(rate)-\(channels).m4a", rightOnly: right))
            let packets = try f.packets(output.files)
            XCTAssertGreaterThan(packets.count, 100)
            for frame in packets {
                XCTAssertLessThanOrEqual(frame.opus.count, 1275)
                XCTAssertEqual(try OpusTOC.sampleCount(frame.opus), 320); XCTAssertEqual(frame.opus[0] & 3, 0, "one frame per packet")
                XCTAssertEqual(try decoder.decode(frame.opus).count, 320)
            }
        }
    }
    func testFrameCountMatchesProbedDurationForWAVAACAndTwoTrackMovie() async throws {
        let f = try ImportFixture()
        let wav = try f.source(seconds: 3, rate: 44_100, name: "count.wav"), aac = try f.compressedSource(seconds: 3, name: "count.m4a")
        let movie = try await f.movieWithTracks([f.source(seconds: 3, name: "ta.wav", frequency: 400), f.source(seconds: 3, name: "tb.wav", frequency: 1000)], seconds: 3, name: "count.mov")
        var differences: [String: Double] = [:]
        for (label, url) in [("wav", wav), ("m4a", aac), ("mov", movie)] {
            let difference = Double(try f.convert(url).frames - 1) - (try probedFrames(f, url))
            differences[label] = difference
            print("IM2 frame-count difference (\(label)): \(difference)")
            XCTAssertLessThanOrEqual(abs(difference), label == "m4a" ? 3 : 1, "\(label) differs by \(difference) frames")
        }
        XCTAssertLessThanOrEqual(abs(differences["wav"]!), 1); XCTAssertLessThanOrEqual(abs(differences["mov"]!), 1)
    }
    func testAACWallTimesAreOneFramePerGroupWithoutConcealment() throws {
        let f = try ImportFixture(), output = try f.convert(f.compressedSource(seconds: 2, name: "walls.m4a"))
        let reader = try SegmentAudioReader(url: output.files[0]); var n = 0
        while let group = try reader.nextGroup() {
            XCTAssertEqual(group.count, 1); XCTAssertEqual(group[0].wallMilliseconds, 1_000_000 + UInt64(n * 20)); n += 1
        }
        XCTAssertEqual(n, output.frames)
        XCTAssertTrue(try f.packets(output.files).allSatisfy { $0.source == .ring })
    }
    func testEncoderSettingsReadBackExactlyAndSurviveReset() throws {
        let encoder = try OpusFrameEncoder()
        let expected = OpusEncoderSettings(bitrate: 32_000, vbr: 1, vbrConstraint: 0, complexity: 3, signal: 3001, dtx: 0, inbandFEC: 0, application: 2048, lookahead: 0)
        func check(_ label: String) throws {
            var settings = try encoder.settings()
            XCTAssertGreaterThan(settings.lookahead, 0, label); XCTAssertLessThan(settings.lookahead, 320, label)
            settings.lookahead = 0; XCTAssertEqual(settings, expected, label)
        }
        try check("new")
        _ = try encoder.encode(Self.frame(0)); try encoder.reset(); try check("after reset")
    }
    func testEncoderResetsExactlyAtTheRotationBoundary() throws {
        let f = try ImportFixture(), seconds = 601
        let output = try OutsideAudioConverter.convert(directory: f.temporary.appendingPathComponent(UUID().uuidString), start: 1_000_000, control: ImportControl(), streamID: 42,
                                                      thermal: { .nominal }, pause: {}) { consume in for s in 0..<seconds { try consume(Self.block(second: s)) } }
        XCTAssertEqual(output.frames, 30_051); XCTAssertEqual(output.files.count, 2)
        let first = try f.packets([output.files[0]]), second = try f.packets([output.files[1]])
        XCTAssertEqual(first.count, 30_000)
        XCTAssertEqual(first[0].opus, try OpusFrameEncoder().encode(Self.frame(0)))
        XCTAssertEqual(second[0].opus, try OpusFrameEncoder().encode(Self.frame(30_000)))
        let neverReset = try OpusFrameEncoder()
        for n in 0..<30_000 { _ = try neverReset.encode(Self.frame(n)) }
        XCTAssertNotEqual(try neverReset.encode(Self.frame(30_000)), second[0].opus, "the two cases must be distinguishable")
    }

    // MARK: Sources

    func testFallbackPathAgreesWithFilePathOnLengthAndToneEnergy() throws {
        let f = try ImportFixture()
        let sources = [try f.source(seconds: 3, rate: 16_000, name: "p16.wav"), try f.source(seconds: 3, rate: 44_100, name: "p44.wav"), try f.compressedSource(seconds: 3, name: "p48.m4a")]
        for url in sources {
            let file = try f.convertVia(url, preferFile: true), fallback = try f.convertVia(url, preferFile: false)
            let a = Self.energy(try f.decodedPCM(file), 440), b = Self.energy(try f.decodedPCM(fallback), 440)
            print("IM2 parity \(url.lastPathComponent): frames \(file.frames)/\(fallback.frames), energy \(a)/\(b)")
            XCTAssertLessThanOrEqual(abs(file.frames - fallback.frames), 1, url.lastPathComponent)
            XCTAssertGreaterThan(a, 1000); XCTAssertGreaterThan(b, 1000)
            XCTAssertEqual(b / a, 1, accuracy: 0.15, url.lastPathComponent)
        }
    }
    func testRightOnlyStereoSurvivesTheFallbackAndATwoTrackMovieKeepsBothParties() async throws {
        let f = try ImportFixture()
        for url in [try f.source(seconds: 3, rate: 48_000, channels: 2, name: "right.wav", rightOnly: true), try f.compressedSource(seconds: 3, channels: 2, name: "right.m4a", rightOnly: true)] {
            let fallback = try f.convertVia(url, preferFile: false), file = try f.convertVia(url, preferFile: true)
            let a = Self.energy(try f.decodedPCM(file), 440), b = Self.energy(try f.decodedPCM(fallback), 440)
            print("IM2 right-only \(url.lastPathComponent): file energy \(a), fallback energy \(b), frames \(file.frames)/\(fallback.frames)")
            XCTAssertGreaterThan(b, 500, "fallback lost the right channel in \(url.lastPathComponent)"); XCTAssertLessThanOrEqual(abs(file.frames - fallback.frames), 1)
        }
        let stereo = try f.source(seconds: 3, rate: 48_000, channels: 2, name: "a-stereo.wav", frequency: 400, rightOnly: true), mono = try f.source(seconds: 3, name: "b-mono.wav", frequency: 1000)
        let movie = try await f.movieWithTracks([stereo, mono], seconds: 3, name: "mixed.mov")
        let pcm = try f.decodedPCM(try f.convert(movie))
        print("IM2 stereo+mono movie energies: \(Self.energy(pcm, 400)) \(Self.energy(pcm, 1000))")
        XCTAssertGreaterThan(Self.energy(pcm, 400), 500); XCTAssertGreaterThan(Self.energy(pcm, 1000), 500)
    }
    func testRealVideoOnlyMovieIsRefusedByProbeAndStream() async throws {
        let f = try ImportFixture(), url = try await f.videoOnlyMovie()
        XCTAssertThrowsError(try OutsideAudioReader.probe(f.session(url))) { error in
            guard case OutsideImportError.noAudio = error else { return XCTFail("probe threw \(error)") }
        }
        XCTAssertThrowsError(try OutsideAudioReader.stream(url: url) { _ in }) { error in
            guard case OutsideImportError.noAudio = error else { return XCTFail("stream threw \(error)") }
        }
    }
    func testDecoderFailurePartWayThrowsAndIsNeverAShortImport() throws {
        let f = try ImportFixture()
        var delivered = 0
        XCTAssertThrowsError(try OutsideAudioConverter.convert(directory: f.temporary.appendingPathComponent(UUID().uuidString), start: 1_000_000, control: ImportControl(),
                                                               thermal: { .nominal }, pause: {}) { consume in
            for s in 0..<3 { try consume(Self.block(second: s)); delivered += 1 }
            throw Injected.decoderFailed
        }) { XCTAssertTrue($0 is Injected, "\($0)") }
        XCTAssertEqual(delivered, 3)
    }
    /// A cut `.m4a` keeps its length in the header and the decode fails with -50, so it throws. A cut WAV is different: CoreAudio clamps
    /// both the probe and `AVAudioFile.length` to the bytes that exist, so the file reads as a complete, shorter recording and nothing
    /// in AVFoundation can tell it apart from one (item 3's `file.length` check cannot fire). The WAV case therefore asserts only that
    /// probe and decode agree; the gap is in IM2-REPORT.md.
    func testTruncatedSourcesAreRefusedOrErrorOrDeliverTheFullLength() throws {
        let f = try ImportFixture(), seconds = 10.0
        for (name, original) in [("cut.m4a", try f.compressedSource(seconds: seconds, name: "full.m4a")), ("cut.wav", try f.source(seconds: seconds, rate: 16_000, name: "full.wav"))] {
            let data = try Data(contentsOf: original), cut = f.base.appendingPathComponent(name)
            try data.prefix(Int(Double(data.count) * 0.6)).write(to: cut)
            let probe: OutsideAudioProbe
            do { probe = try OutsideAudioReader.probe(f.session(cut)) } catch { print("IM2 truncated \(name): probe threw \(error)"); continue }
            var delivered = 0
            do { try OutsideAudioReader.stream(url: cut) { delivered += $0.count } } catch { print("IM2 truncated \(name): stream threw \(error)"); continue }
            let decoded = Double(delivered) / 16_000
            print("IM2 truncated \(name): probe \(probe.duration) s, delivered \(decoded) s of \(seconds) s")
            if name.hasSuffix(".wav") { XCTAssertEqual(decoded, probe.duration, accuracy: 0.05, "probe and decode disagree on the cut WAV"); continue }
            XCTAssertEqual(decoded, seconds, accuracy: 1, "\(name) became a quietly short import")
        }
    }

    // MARK: Limits

    // Deleted: this host-dependent render/size assertion pinned presentation details rather than user behavior.
    func testTenAndThirtyMinuteFilesHaveFlatPeakThroughTheFallback() throws {
        let f = try ImportFixture()
        var peaks: [UInt64] = []
        for minutes in [10, 30] {
            let url = try f.source(seconds: Double(minutes * 60), name: "fb\(minutes).wav")
            var peak = importFootprint()
            let result = try f.convertVia(url, preferFile: false, progress: { _ in peak = max(peak, importFootprint()) })
            XCTAssertLessThanOrEqual(abs(result.frames - (minutes * 3000 + 1)), 1); peaks.append(peak)
        }
        print("IM2 fallback phys_footprint peaks (10 min, 30 min): \(peaks)")
        XCTAssertLessThanOrEqual(abs(Int64(peaks[1]) - Int64(peaks[0])), 25 * 1024 * 1024, "fallback buffers without bound: \(peaks)")
    }

    // MARK: Bench

    func testBenchWritesOnlyItsResultAndTouchesNoOwnerStorage() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString), folder = base.appendingPathComponent("import-bench")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        func listing() -> [String]? {
            let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Recap")
            guard let walk = FileManager.default.enumerator(atPath: root.path) else { return nil }
            return (walk.allObjects as? [String])?.sorted()
        }
        let before = listing()
        var emitted: [String] = []
        let line = try ImportBench.run(minutes: 1, baseDirectory: folder, emit: { emitted.append($0) })
        print("IM2 bench 1 minute: \(line)")
        XCTAssertEqual(emitted, [line]); XCTAssertTrue(line.hasPrefix("IM2-BENCH "))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["result.json"])
        let text = try String(contentsOf: folder.appendingPathComponent("result.json"), encoding: .utf8)
        XCTAssertEqual(line, "IM2-BENCH " + text)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        for key in ["minutes", "frames", "files", "convertWallSeconds", "timesRealTime", "sourceGenerationSeconds", "peakPhysFootprintBytes", "thermalSeconds", "pauseSeconds",
                    "outputBytes", "bytesPerHour", "bothDecodesAll320Samples", "machine", "iOS", "configuration"] { XCTAssertNotNil(json[key], key) }
        XCTAssertEqual(json["minutes"] as? Int, 1); XCTAssertEqual(json["bothDecodesAll320Samples"] as? Bool, true)
        XCTAssertEqual(json["configuration"] as? String, "DEBUG"); XCTAssertEqual(json["files"] as? Int, 1)
        XCTAssertLessThanOrEqual(abs((json["frames"] as? Int ?? 0) - 3001), 3)
        XCTAssertEqual(Set((json["thermalSeconds"] as? [String: Double] ?? [:]).keys), ["nominal", "fair", "serious", "critical"])
        XCTAssertEqual(listing(), before)
    }
    func testBenchSourceNamesNoOwnerStorage() throws {
        let source = RepoFile.url("Core/Import/ImportBench.swift")
        guard let text = try? String(contentsOf: source, encoding: .utf8) else { throw XCTSkip("ImportBench.swift is not readable from the test host; run grep for the four names") }
        for name in ["RecapStorage", "RecapDatabase", "TranscriptRepository", "CaptureStore"] { XCTAssertFalse(text.contains(name), "ImportBench.swift names \(name)") }
    }

    // MARK: Launch path (fix 1)

    /// The one decision CaptureLaunch (through `CaptureBootstrap`) and the scene hand-off share.
    func testBenchLaunchIsNotANormalLaunchButEveryOtherLaunchIs() {
        for valid in ["1", "180"] { XCTAssertFalse(NormalLaunch.allows(benchArgument: valid), valid); XCTAssertEqual(NormalLaunch.benchMinutes(valid), Int(valid)) }
        for other in [nil, "", "0", "-5", "abc", "1.5"] as [String?] { XCTAssertTrue(NormalLaunch.allows(benchArgument: other), "\(String(describing: other))") }
        let defaults = UserDefaults.standard
        XCTAssertTrue(NormalLaunch.allowed); XCTAssertNil(ImportBench.requestedMinutes)
        defaults.set("180", forKey: "RecapImportBench"); defer { defaults.removeObject(forKey: "RecapImportBench") }
        XCTAssertFalse(NormalLaunch.allowed); XCTAssertEqual(ImportBench.requestedMinutes, 180, "the route and the suppression must agree")
    }
    /// Calls the real entry point `CaptureLaunch.m` calls. The unit-test host makes `CaptureRuntime.shared` inert, so the starter is the observable.
    func testStartCaptureRunsTheStarterOnceOnANormalLaunchAndNeverOnABenchLaunch() {
        let original = CaptureBootstrap.starter, defaults = UserDefaults.standard
        var started = 0
        CaptureBootstrap.starter = { started += 1 }
        defer { CaptureBootstrap.starter = original; defaults.removeObject(forKey: "RecapImportBench") }
        defaults.removeObject(forKey: "RecapImportBench")
        CaptureBootstrap.startCapture(); XCTAssertEqual(started, 1, "a normal launch starts capture once")
        for invalid in ["0", "abc", "-3"] { defaults.set(invalid, forKey: "RecapImportBench"); CaptureBootstrap.startCapture() }
        XCTAssertEqual(started, 4, "an invalid bench argument is a normal launch")
        defaults.set("180", forKey: "RecapImportBench")
        CaptureBootstrap.startCapture(); CaptureBootstrap.startCapture()
        XCTAssertEqual(started, 4, "a bench launch must never start capture or open storage")
    }
    @MainActor func testBenchLaunchIgnoresFileHandoffAndNeverSweepsStaging() throws {
        let f = try ImportFixture(), inbox = f.base.appendingPathComponent("Documents/Inbox")
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        let orphan = inbox.appendingPathComponent("orphan.wav"), handoff = f.base.appendingPathComponent("handoff.wav")
        func router(_ sample: (() -> Bool)? = nil) -> ImportURLRouter {
            let staging = ImportStaging(container: f.base), model: @MainActor () -> ImportsModel = { XCTFail("no import model may be built"); return ImportsModel(placement: f.placement) }
            return sample.map { ImportURLRouter(staging: staging, model: model, sample: $0) } ?? ImportURLRouter(staging: staging, model: model)
        }
        // Control: a normal launch sweeps the inbox, so the check below can tell the difference.
        try Data("x".utf8).write(to: orphan)
        router().connect([]); XCTAssertFalse(FileManager.default.fileExists(atPath: orphan.path), "control: a normal launch sweeps")
        let defaults = UserDefaults.standard
        defaults.set("180", forKey: "RecapImportBench"); defer { defaults.removeObject(forKey: "RecapImportBench") }
        try Data("x".utf8).write(to: orphan)
        let bench = router()
        bench.connect([(handoff, false)]); XCTAssertTrue(FileManager.default.fileExists(atPath: orphan.path))
        XCTAssertFalse(bench.open(handoff, openInPlace: false)); XCTAssertFalse(bench.openFromSwiftUI(handoff)); XCTAssertEqual(bench.request, 0)
        XCTAssertTrue(ImportURLRouter.suppressed()); XCTAssertFalse(ImportURLRouter.suppressed(sampleDay: false, normalLaunch: true))
    }
}
