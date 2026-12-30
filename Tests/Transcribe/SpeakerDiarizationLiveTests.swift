import XCTest
@testable import Recap

/// The real FluidAudio pipeline in this simulator over the decoded fixture: the models download
/// once into the test host's Application Support (skipped when they cannot be fetched).
/// Prints `DZ1-METRIC` lines with speed and memory for the report.
final class SpeakerDiarizationLiveTests: XCTestCase {
    static func footprint() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return result == KERN_SUCCESS ? info.phys_footprint : 0
    }
    func decoded(_ name: String) throws -> [Float] {
        let data = try Data(contentsOf: XCTUnwrap(Bundle(for: Self.self).url(forResource: name, withExtension: "frames")))
        let decoder = try OpusDecoder()
        var samples: [Float] = [], offset = 0
        while offset + 2 <= data.count {
            let size = Int(data[offset]) | Int(data[offset + 1]) << 8
            samples += try decoder.decode(data.subdata(in: (offset + 2)..<(offset + 2 + size))).map { Float($0) / 32_768 }
            offset += 2 + size
        }
        return samples
    }
    func testRealDiarizerFindsBothVoicesAndMeasuresItself() async throws {
        let diarizer = FluidSpeakerDiarizer()
        let baseline = Self.footprint()
        let loadStart = Date()
        do { try await diarizer.prepare() } catch { throw XCTSkip("FluidAudio models unavailable here: \(error)") }
        let loadSeconds = Date().timeIntervalSince(loadStart)
        let loaded = Self.footprint()
        final class Peak: @unchecked Sendable { let lock = NSLock(); var value: UInt64 = 0
            func note(_ v: UInt64) { lock.lock(); value = max(value, v); lock.unlock() } }
        let peak = Peak(); peak.note(loaded)
        let sampler = Task.detached { while !Task.isCancelled { peak.note(Self.footprint()); try? await Task.sleep(nanoseconds: 20_000_000) } }
        let audio = try decoded("speakers-a")
        let start = Date()
        let turns = try await diarizer.turns(in: audio)
        let embeddings = try await diarizer.embeddings(in: audio, spans: turns.map { $0.start..<$0.end })
        let seconds = Date().timeIntervalSince(start)
        // 10 minutes, the longest batch (the fixture repeated): about 75 s in the simulator, so only on request:
        // TEST_RUNNER_DZ1_MEASURE=1 xcodebuild test ... -only-testing:RecapTests/SpeakerDiarizationLiveTests
        let measureLong = ProcessInfo.processInfo.environment["DZ1_MEASURE"] == "1"
        let long = measureLong ? Array(repeating: audio, count: 20).flatMap { $0 } : []
        let longStart = Date()
        let longTurns = measureLong ? try await diarizer.turns(in: long) : []
        if measureLong { _ = try await diarizer.embeddings(in: long, spans: longTurns.filter { $0.end - $0.start >= 1 }.map { $0.start..<$0.end }) }
        let longSeconds = Date().timeIntervalSince(longStart)
        sampler.cancel()
        diarizer.release()
        let mb = { (bytes: UInt64) in String(format: "%.0f MB", Double(bytes) / 1_048_576) }
        print("DZ1-METRIC load \(String(format: "%.2f", loadSeconds)) s; footprint before \(mb(baseline)), loaded \(mb(loaded)), peak \(mb(peak.value))")
        print("DZ1-METRIC \(String(format: "%.1f", Double(audio.count) / 16_000)) s audio diarized+embedded in \(String(format: "%.2f", seconds)) s")
        if measureLong { print("DZ1-METRIC \(String(format: "%.0f", Double(long.count) / 16_000)) s audio diarized+embedded in \(String(format: "%.2f", longSeconds)) s (\(longTurns.count) turns, \(Set(longTurns.map(\.label)).count) voices)") }
        print("DZ1-METRIC turns: " + turns.map { "\($0.label) \(String(format: "%.2f-%.2f", $0.start, $0.end))" }.joined(separator: ", "))
        XCTAssertEqual(Set(turns.map(\.label)).count, 2)
        XCTAssertGreaterThanOrEqual(turns.count, 4)
        XCTAssertEqual(embeddings.count, turns.count)
        XCTAssertEqual(embeddings.first?.count, 256)
        // Alternating voices: consecutive turns differ.
        XCTAssertTrue(zip(turns, turns.dropFirst()).allSatisfy { $0.label != $1.label })
    }
}
