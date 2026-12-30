import XCTest
import AVFoundation
import FluidAudio
import GRDB
@testable import Recap

/// Real local Core ML inference. Synthetic, known text only; no private recordings.
final class ASR3FixtureTests: XCTestCase {
    func testThreeModelsWithAndWithoutNameVocabulary() async throws {
        guard ProcessInfo.processInfo.environment["ASR3_BENCHMARK"] == "1" else {
            throw XCTSkip("Opt-in ASR3 six-way Core ML model benchmark")
        }
        let bundle = Bundle(for: Self.self)
        let file = try AVAudioFile(forReading: XCTUnwrap(bundle.url(forResource: "asr3-known-script", withExtension: "wav")))
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false))
        let converter = try XCTUnwrap(AVAudioConverter(from: file.processingFormat, to: format))
        let source = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: source)
        let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(file.length)))
        var supplied = false
        var error: NSError?
        converter.convert(to: pcm, error: &error) { _, status in
            if supplied { status.pointee = .endOfStream; return nil }
            supplied = true; status.pointee = .haveData; return source
        }
        if let error { throw error }
        let audio = Array(UnsafeBufferPointer(start: pcm.floatChannelData![0], count: Int(pcm.frameLength)))
        let reference = try String(contentsOf: XCTUnwrap(bundle.url(forResource: "asr3-known-script", withExtension: "txt")), encoding: .utf8)
        let names = ["Siobhan", "Quillan", "Saoirse", "Zephyr", "Kintsugi"]
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("ASR3Benchmark")
        _ = try await CtcModels.downloadAndLoad(to: base.appendingPathComponent(Repo.parakeetCtc110m.folderName))
        let database = try RecapDatabase(path: ":memory:")
        var rows: [[String: Any]] = []
        for model in ParakeetModel.allCases {
            do {
                try await database.queue.write { db in
                    try db.execute(sql: "DELETE FROM person")
                    try db.execute(sql: "DELETE FROM thread")
                }
                let directory = model.directory(in: base)
                _ = try await AsrModels.downloadAndLoad(to: directory, version: model.version)
                let runtime = ParakeetRuntime(directory: directory, database: database)
                try await runtime.prepare(model: model, wifi: false) { print("ASR3 \(model.rawValue): \($0)") }
                let raw = try await runtime.transcribe(audio)
                try await database.queue.write { db in
                    try db.execute(sql: "INSERT INTO person(name,aliases) VALUES('Siobhan','[]'),('Quillan','[\"Saoirse\"]'),('Zephyr','[]')")
                    try db.execute(sql: "INSERT INTO thread(title,owner_named) VALUES('Kintsugi',1)")
                }
                // Same loaded manager. A committed People/Topics edit must rebuild boosting.
                let boosted = try await runtime.transcribe(audio)
                let activeTerms = await runtime.vocabularyTermCount
                XCTAssertEqual(activeTerms, names.count, "CTC vocabulary must be loaded, never silently benchmark an unboosted fallback")
                func ordinaryWords(_ text: String) -> [String] {
                    text.lowercased().components(separatedBy: "before lunch")[0]
                        .components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
                }
                XCTAssertEqual(ordinaryWords(boosted), ordinaryWords(raw), "Name vocabulary must preserve the ordinary script before the injected names")
                XCTAssertLessThanOrEqual(ParakeetFixtureTests.wer(reference, boosted), ParakeetFixtureTests.wer(reference, raw))
                for (mode, text) in [("without", raw), ("with", boosted)] {
                    let wer = ParakeetFixtureTests.wer(reference, text)
                    let row: [String: Any] = ["model": model.rawValue, "vocabulary": mode, "wer": wer, "text": text,
                                              "nameHits": names.filter { text.localizedCaseInsensitiveContains($0) },
                                              "referenceWords": reference.split(whereSeparator: \.isWhitespace).count]
                    rows.append(row)
                    print("ASR3 WER \(model.rawValue) \(mode) vocabulary: \(wer) text: \(text)")
                    XCTAssertFalse(text.contains("<unk>"))
                    XCTAssertLessThan(wer, 0.20)
                }
                await runtime.unload()
            } catch {
                rows.append(["model": model.rawValue, "error": String(describing: error)])
                XCTFail("\(model.rawValue) benchmark failed: \(error)")
            }
        }
        let output = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("build/asr3-wer.json")
        try JSONSerialization.data(withJSONObject: rows, options: [.prettyPrinted, .sortedKeys]).write(to: output)
        XCTAssertEqual(rows.count, 6)
    }
}
