import XCTest
@testable import Recap

final class AwakeCPUProbeTests: XCTestCase {
    func testEdgesAccountForCPUFromGoneAndNewThreadsWithoutAssigningItToTheWrongThread() throws {
        var timeline = AwakeCPUProbe.Timeline()
        let date = Date(timeIntervalSince1970: 2_000_000_000)
        let entry = AwakeCPUProbe.Snapshot(elapsedTicks: 10, cpuNanoseconds: 12_000_000,
                                           wakeups: [5, 2, 1, 1],
                                           threads: [1: .init(nanoseconds: 4_000_000, name: "main"),
                                                     2: .init(nanoseconds: 7_000_000, name: "other")])
        let baseline = timeline.record(entry, source: .background, edge: .lifecycle, background: true,
                                       at: date, pid: 42, elapsed: { $0 })
        XCTAssertEqual(baseline["baseline"] as? Bool, true)
        XCTAssertEqual(baseline["cpu_ms"] as? Double, 12)

        let wake = AwakeCPUProbe.Snapshot(elapsedTicks: 1_000_010, cpuNanoseconds: 16_000_000,
                                          wakeups: [8, 3, 1, 3],
                                          threads: [1: .init(nanoseconds: 5_000_000, name: "main"),
                                                    3: .init(nanoseconds: 3_000_000, name: "other")])
        let mark = timeline.record(wake, source: .bluetooth(OmiGATT.battery), edge: .enter, background: true,
                                   at: date, pid: 42, elapsed: { $0 })
        XCTAssertEqual(mark["wake"] as? String, "bluetooth")
        XCTAssertEqual(mark["detail"] as? String, "battery")
        XCTAssertEqual(mark["from_detail"] as? String, "background")
        XCTAssertEqual(mark["elapsed_ms"] as? Double, 1)
        XCTAssertEqual(mark["cpu_ms"] as? Double, 4)
        XCTAssertEqual(mark["other_cpu_ms"] as? Double, 3)
        XCTAssertEqual(mark["wakeups"] as? [UInt64], [3, 1, 0, 2])
        let threads = try XCTUnwrap(mark["threads"] as? [[String: Any]])
        XCTAssertEqual(threads.count, 1)
        XCTAssertEqual(threads.first?["name"] as? String, "main")
        XCTAssertEqual(threads.first?["cpu_ms"] as? Double, 1)
    }

    func testTimerCannotConsumeBluetoothSampleAndRapidTrafficDoesNotResample() {
        var gate = AwakeCPUProbe.BurstGate()
        XCTAssertTrue(gate.take(.timer, at: 10, interval: 30))
        XCTAssertTrue(gate.take(.bluetooth(OmiGATT.battery), at: 11, interval: 30))
        XCTAssertFalse(gate.take(.bluetoothAudio, at: 12, interval: 30))
        XCTAssertFalse(gate.take(.timer, at: 39, interval: 30))
        XCTAssertTrue(gate.take(.timer, at: 40, interval: 30))
        XCTAssertTrue(gate.take(.bluetoothLink, at: 41, interval: 30))
    }

    func testAttributionOnlyExportsKnownLabels() {
        XCTAssertEqual(AwakeCPUProbe.Source.bluetooth(UUID()).detail, "other_characteristic")
        XCTAssertEqual(AwakeCPUProbe.threadRole("queue containing private text"), "other")
        XCTAssertEqual(AwakeCPUProbe.threadRole("com.apple.CFNetwork.private text"), "CFNetwork")
    }

    func testCheckpointWritesBackgroundEdgeAndCostOnlyWindowToOutbox() throws {
        let files = FileManager.default
        let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: directory) }
        var buffer = HeatMarkBuffer()
        let costs: [String: (nanoseconds: UInt64, count: Int)] = ["awake_cpu_probe": (40_000, 2)]
        XCTAssertNil(HeatTelemetry.writeWindow(&buffer, costs: [:], build: "1", to: directory, files: files))

        buffer.add(subsystem: "processing_refresh", state: "start", at: Date())
        XCTAssertEqual(HeatTelemetry.writeWindow(&buffer, costs: [:], build: "1", to: directory, files: files), true)
        XCTAssertTrue(buffer.isEmpty)
        XCTAssertEqual(HeatTelemetry.writeWindow(&buffer, costs: costs, build: "1", to: directory, files: files), true)

        let marks = try HeatOutbox.pending(in: directory, files: files).flatMap { url -> [[String: Any]] in
            let envelope = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
            let payload = try XCTUnwrap(envelope["payload"] as? [String: Any])
            return try XCTUnwrap(payload["marks"] as? [[String: Any]])
        }
        XCTAssertEqual(marks.first { $0["subsystem"] as? String == "processing_refresh" }?["state"] as? String, "start")
        XCTAssertEqual(marks.first { $0["subsystem"] as? String == "cost.awake_cpu_probe" }?["count"] as? Int, 2)
    }

    func testRealMachSampleCanReadThisProcessAndItsThreads() throws {
        let probe = AwakeCPUProbe()
        let first = try XCTUnwrap(probe.edge(.launch, .enter))
        let second = try XCTUnwrap(probe.edge(.launch, .leave))
        XCTAssertEqual(first["baseline"] as? Bool, true)
        XCTAssertEqual(second["sample"] as? Int, 2)
        XCTAssertGreaterThan(try XCTUnwrap(second["threads_seen"] as? Int), 0)
    }

    func testFullWindowOfThreadSamplesFitsExistingUploadLimit() throws {
        var timeline = AwakeCPUProbe.Timeline()
        let threads = Dictionary(uniqueKeysWithValues: (0..<10).map { index in
            (UInt64.max - UInt64(index), AwakeCPUProbe.ThreadCPU(nanoseconds: 100_000_000_000, name: "UIKit-eventfetch"))
        })
        let date = Date(timeIntervalSince1970: 2_000_000_000)
        let earlier = AwakeCPUProbe.Snapshot(elapsedTicks: 0, cpuNanoseconds: 0, wakeups: [0, 0, 0, 0],
                                            threads: threads.mapValues { .init(nanoseconds: 0, name: $0.name) })
        let later = AwakeCPUProbe.Snapshot(elapsedTicks: 3_600_000_000_000, cpuNanoseconds: 1_000_000_000_000,
                                          wakeups: [100_000, 100_000, 100_000, 100_000], threads: threads)
        _ = timeline.record(earlier, source: .transcription, edge: .leave, background: true, at: date, pid: 100_000, elapsed: { $0 })
        let mark = timeline.record(later, source: .snapshot, edge: .enter, background: true, at: date, pid: 100_000, elapsed: { $0 })
        let payload = ["marks": Array(repeating: mark, count: HeatOutbox.marksPerFile)]
        let encoded = try JSONSerialization.data(withJSONObject: payload)
        XCTAssertLessThan(encoded.count, 512_000)
    }
}
