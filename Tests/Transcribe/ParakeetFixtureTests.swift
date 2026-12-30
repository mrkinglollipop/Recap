import XCTest
import AVFoundation
import FluidAudio
@testable import Recap

/// Opt-in model download/inference, separate from the hermetic full oracle.
/// Run with a scheme environment variable ASR2_BENCHMARK=1.
final class ParakeetFixtureTests: XCTestCase {
    func testV3VersusUltraKnownScriptWER() async throws {
        guard ProcessInfo.processInfo.environment["ASR2_BENCHMARK"] == "1" else { throw XCTSkip("Model benchmark is opt-in (downloads v3 and Ultra).") }
        let bundle = Bundle(for: Self.self)
        let file = try AVAudioFile(forReading: XCTUnwrap(bundle.url(forResource: "asr2-known-script",withExtension: "wav")))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: buffer)
        let samples = Array(UnsafeBufferPointer(start: buffer.floatChannelData![0],count: Int(buffer.frameLength)))
        let reference = try String(contentsOf: XCTUnwrap(bundle.url(forResource: "asr2-known-script",withExtension: "txt")),encoding: .utf8)
        let base = FileManager.default.urls(for: .applicationSupportDirectory,in: .userDomainMask)[0].appendingPathComponent("ASR2Benchmark")
        var scores: [Double] = []
        for (label,version) in [("v3",AsrModelVersion.v3),("ultra",.ultra)] {
            let models = try await AsrModels.downloadAndLoad(to: base.appendingPathComponent(label),version: version)
            let manager = AsrManager(config: .default)
            try await manager.loadModels(models)
            let provenance = STTProvenance(engine: "parakeet",model: "parakeet-\(label)",quantization: "int8",version: "FluidAudio 0.18.3",rank: 20)
            let engine = ParakeetEngine(provenance: provenance) { audio in
                var state = TdtDecoderState.make(decoderLayers: await manager.decoderLayerCount)
                return try await manager.transcribe(audio,decoderState: &state).text
            }
            try await engine.ingest(.init(samples: samples.map { Int16(max(-32768,min(32767,$0 * 32768))) },sampleRate: 16000,startUnixMilliseconds: 0))
            try await engine.finish()
            var transcript = ""
            for try await result in engine.results { transcript += result.text }
            let score = Self.wer(reference,transcript)
            scores.append(score)
            print("ASR2 WER \(label): \(score) text: \(transcript)")
            await manager.cleanup()
            if label == "v3" {
                let runtime = ParakeetRuntime(directory: base.appendingPathComponent(label))
                try await runtime.prepare(wifi: false) { print("ASR2 cached status: \($0)") }
                let cachedText = try await runtime.transcribe(samples)
                let cachedWER = Self.wer(reference,cachedText)
                print("ASR2 cached/offline WER: \(cachedWER)")
                XCTAssertEqual(cachedWER,score,accuracy: 0.000001)
                await runtime.unload()
            }
            XCTAssertLessThan(score,0.15,"Known-script transcription regressed")
        }
        print("ASR2 PICK: \(scores[1] < scores[0] ? "ultra" : "v3") (ties retain phone-qualified v3)")
    }
    static func wer(_ reference: String, _ actual: String) -> Double {
        func words(_ s: String) -> [String] {
            s.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
        }
        let a = words(reference), b = words(actual)
        var previous = Array(0...b.count)
        for (i,x) in a.enumerated() {
            var next = [i + 1]
            for (j,y) in b.enumerated() { next.append(min(next[j] + 1,previous[j + 1] + 1,previous[j] + (x == y ? 0 : 1))) }
            previous = next
        }
        return Double(previous[b.count]) / Double(max(1,a.count))
    }
    func testWERCountsSubstitutionDeletionInsertion() { XCTAssertEqual(Self.wer("one two three","one four five six"),1) }
}
