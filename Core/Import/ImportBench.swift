#if DEBUG
import Foundation
import AVFoundation
import SwiftUI
import UIKit

@_silgen_name("recap_import_footprint") private func benchFootprint() -> UInt64

/// Seeded, repeatable noise for the bench's synthetic speech (xorshift; a different name from every other generator in the module).
private struct BenchNoise {
    private var state: UInt64
    init(seed: UInt64) { state = seed == 0 ? 0x9E37_79B9_7F4A_7C15 : seed }
    mutating func next() -> Double {
        state ^= state << 13; state ^= state >> 7; state ^= state << 17
        return Double(state >> 11) / Double(1 << 53) * 2 - 1
    }
}

/// `-RecapImportBench <minutes>`: IM2's device bench for T40. It builds an AAC `.m4a` of the given length, runs it through the
/// real reader and converter, and writes one `result.json`. It opens no owner storage and leaves no audio behind.
enum ImportBench {
    /// `-RecapImportBench <minutes>` (a positive whole number), read the way `RecapLaunch.importScreen` is.
    static var requestedMinutes: Int? {
        NormalLaunch.benchMinutes(UserDefaults.standard.string(forKey: "RecapImportBench"))
    }
    static var defaultDirectory: URL { FileManager.default.temporaryDirectory.appendingPathComponent("import-bench") }

    private final class Meter: @unchecked Sendable {
        private let lock = NSLock()
        private(set) var peak: UInt64 = benchFootprint()
        private(set) var thermal: [String: Double] = ["nominal": 0, "fair": 0, "serious": 0, "critical": 0]
        private(set) var pauseSeconds = 0.0
        private var last = Date()
        func sample() {
            lock.lock(); defer { lock.unlock() }
            peak = max(peak, benchFootprint())
            let now = Date(), state = Self.name(ProcessInfo.processInfo.thermalState)
            thermal[state, default: 0] += now.timeIntervalSince(last); last = now
        }
        func paused(_ seconds: Double) { lock.lock(); pauseSeconds += seconds; lock.unlock() }
        static func name(_ state: ProcessInfo.ThermalState) -> String {
            switch state { case .nominal: return "nominal"; case .fair: return "fair"; case .serious: return "serious"; case .critical: return "critical"; @unknown default: return "critical" }
        }
    }

    enum BenchError: Error { case writer }

    /// Speech-like 48 kHz mono: a gliding voice with harmonics under a ~4 Hz syllable envelope and word gaps, plus seeded noise.
    private static func writeSource(to url: URL, minutes: Int) throws {
        let rate = 48_000.0
        let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1)!
        let file = try AVAudioFile(forWriting: url, settings: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: rate,
                                                              AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 64_000])
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(rate)) else { throw BenchError.writer }
        var noise = BenchNoise(seed: 0x1A2B_3C4D), phase = 0.0
        for second in 0..<(minutes * 60) {
            let samples = buffer.floatChannelData![0]
            buffer.frameLength = AVAudioFrameCount(rate)
            for i in 0..<Int(rate) {
                let t = (Double(second) * rate + Double(i)) / rate
                let f0 = 140 + 40 * sin(2 * .pi * 0.3 * t)
                phase += 2 * .pi * f0 / rate; if phase > 2 * .pi { phase -= 2 * .pi }
                var voice = 0.0
                for k in 1...5 { voice += sin(Double(k) * phase) / Double(k) }
                let syllable = max(0, sin(2 * .pi * 4 * t)), word = sin(2 * .pi * t / 2.3) > -0.4 ? 1.0 : 0.0
                samples[i] = Float(0.25 * voice * syllable * word + 0.02 * noise.next())
            }
            try file.write(from: buffer)
        }
    }

    /// Runs the bench and returns the `IM2-BENCH {json}` line it emitted. `baseDirectory` is the `import-bench` folder itself;
    /// only `result.json` is left in it. This blocks its caller (the reader does), so never call it on the main actor.
    @discardableResult
    static func run(minutes: Int, baseDirectory: URL = defaultDirectory, emit: (String) -> Void = { print($0) }) throws -> String {
        let manager = FileManager.default
        try? manager.removeItem(at: baseDirectory)
        try manager.createDirectory(at: baseDirectory, withIntermediateDirectories: true)
        let source = baseDirectory.appendingPathComponent("source.m4a"), output = baseDirectory.appendingPathComponent("out")
        defer { try? manager.removeItem(at: source); try? manager.removeItem(at: output) }

        let generationStart = Date()
        try writeSource(to: source, minutes: minutes)
        let generation = Date().timeIntervalSince(generationStart)

        let meter = Meter()
        let convertStart = Date()
        let result = try OutsideAudioConverter.convert(directory: output, start: 1_000_000, control: ImportControl(), streamID: 7,
            pause: { let begin = Date(); Thread.sleep(forTimeInterval: 0.25); meter.paused(Date().timeIntervalSince(begin)); meter.sample() },
            progress: { _ in meter.sample() }) { consume in try OutsideAudioReader.stream(url: source, consume: consume) }
        let wall = Date().timeIntervalSince(convertStart)
        meter.sample()

        var bytes: Int64 = 0
        for file in result.files { bytes += Int64((try manager.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.int64Value ?? 0) }
        var decodedAll = true
        for file in [result.files.first, result.files.last].compactMap({ $0 }) {
            let reader = try SegmentAudioReader(url: file)
            while let group = try reader.nextGroup() { for frame in group where frame.samples.count != 320 { decodedAll = false } }
        }
        var system = utsname(); uname(&system)
        let machine = withUnsafeBytes(of: &system.machine) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
        let os = ProcessInfo.processInfo.operatingSystemVersion
        let hours = Double(minutes) / 60
        let json: [String: Any] = [
            "minutes": minutes, "frames": result.frames, "files": result.files.count,
            "convertWallSeconds": wall, "timesRealTime": Double(minutes * 60) / max(wall, 0.001), "sourceGenerationSeconds": generation,
            "peakPhysFootprintBytes": meter.peak, "thermalSeconds": meter.thermal, "pauseSeconds": meter.pauseSeconds,
            "outputBytes": bytes, "bytesPerHour": Double(bytes) / hours, "bothDecodesAll320Samples": decodedAll,
            "machine": machine, "iOS": "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)", "configuration": "DEBUG"]
        let text = String(decoding: try JSONSerialization.data(withJSONObject: json, options: [.sortedKeys]), as: UTF8.self)
        try text.write(to: baseDirectory.appendingPathComponent("result.json"), atomically: true, encoding: .utf8)
        let line = "IM2-BENCH " + text
        emit(line)
        return line
    }
}

/// The root view for `-RecapImportBench`: awake screen, one status line, the run on a detached background task.
struct ImportBenchRoot: View {
    let minutes: Int
    @State private var status = "Starting"
    @State private var started = false
    var body: some View {
        VStack(spacing: 16) {
            Text("IM2 bench, \(minutes) min").font(.headline)
            Text(status).font(.body.monospaced()).multilineTextAlignment(.center)
        }
        .padding(16)
        .onAppear { DispatchQueue.main.async { UIApplication.shared.isIdleTimerDisabled = true } }
        .onDisappear { DispatchQueue.main.async { UIApplication.shared.isIdleTimerDisabled = false } }
        .task {
            guard !started else { return }
            started = true; status = "Running"
            let minutes = minutes
            let outcome: String = await Task.detached(priority: .userInitiated) {
                do { try ImportBench.run(minutes: minutes); return "IM2-BENCH done" }
                catch { print("IM2-BENCH failed \(type(of: error)) \((error as NSError).code)"); return "IM2-BENCH failed" }
            }.value
            status = outcome
        }
    }
}
#endif
